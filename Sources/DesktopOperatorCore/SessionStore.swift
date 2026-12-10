import AppKit
import ApplicationServices
import Foundation

public struct DesktopSessionRecord: Codable, Equatable, Sendable {
    public let interactionId: String
    public var pid: Int32
    public let bundleIdentifier: String?
    public let appName: String
    public let createdAt: Date
    public var lastObservedAt: Date?
    public var snapshotRevision: Int
    public var applicationOwnership: DesktopApplicationLaunchOwnership = .preexisting
    public var ownedProcessIdentifier: Int32? = nil
}

public struct DesktopVisualEvidence: Equatable, Sendable {
    public let revision: Int
    public let windowId: UInt32
    public let frame: DesktopFrame
    public let capturedAt: Date
}

public final class DesktopSessionState {
    public var record: DesktopSessionRecord
    public var elements: [String: AXUIElement] = [:]
    /// Ephemeral observation-local element -> AX window ref binding. Never persisted.
    public var elementWindowRefs: [String: String] = [:]
    /// Exact bounds captured with each observation ref. Never refreshed during an action.
    public var elementFrames: [String: DesktopFrame] = [:]
    public var lastRootElement: AXUIElement?
    public var visualRevision: Int = 0
    public var lastVisualEvidence: DesktopVisualEvidence?
    /// Only sessions opened with an explicit PID may never silently migrate to a sibling app.
    public var exactProcessIdentifier: Int32?
    public var exactBundlePath: String?
    private let lock = NSRecursiveLock()

    public init(record: DesktopSessionRecord) {
        self.record = record
    }

    public func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}

/// Process-local provider bindings only. Forge owns durable Computer target/session authority.
/// Restart intentionally drops every interaction id, AX handle and visual evidence binding.
public final class DesktopSessionStore {
    public typealias ApplicationResolver = (DesktopSessionRecord) throws -> DesktopSessionRecord?

    private var sessions: [String: DesktopSessionState] = [:]
    private let lock = NSLock()
    private let applicationResolver: ApplicationResolver

    public init(
        applicationResolver: @escaping ApplicationResolver = DesktopSessionStore.resolveLiveApplication
    ) {
        self.applicationResolver = applicationResolver
    }

    public var count: Int {
        lock.lock(); defer { lock.unlock() }
        return sessions.count
    }

    public func create(
        application: NSRunningApplication,
        pid: Int32? = nil,
        reuseExisting: Bool = true,
        applicationOwnership: DesktopApplicationLaunchOwnership = .preexisting,
        ownedProcessIdentifier: Int32? = nil,
        exactProcessIdentifier: Int32? = nil,
        exactBundlePath: String? = nil
    ) throws -> DesktopSessionState {
        guard !application.isTerminated else {
            throw PluginError(code: "APP_TERMINATED", message: "The selected application is no longer running", retryable: true)
        }
        let resolvedPID = pid ?? application.processIdentifier
        guard resolvedPID > 0 else {
            throw PluginError(
                code: "APP_PID_INVALID",
                message: "Desktop session requires a positive process identifier (got \(resolvedPID))",
                retryable: true,
                domain: "session"
            )
        }
        lock.lock()
        defer { lock.unlock() }
        if let exactProcessIdentifier, exactProcessIdentifier != resolvedPID {
            throw PluginError(code: "APP_PROCESS_IDENTITY_MISMATCH", message: "Exact process selector differs from the selected application", retryable: false, domain: "session")
        }
        if reuseExisting, let existing = reusableSessionLocked(application: application, pid: resolvedPID) {
            existing.withLock {
                existing.exactProcessIdentifier = exactProcessIdentifier
                existing.exactBundlePath = exactBundlePath
                existing.record.pid = resolvedPID
                existing.elements.removeAll(keepingCapacity: false)
                existing.elementWindowRefs.removeAll(keepingCapacity: false)
                existing.elementFrames.removeAll(keepingCapacity: false)
                existing.lastRootElement = nil
            }
            return existing
        }
        if applicationOwnership == .providerLaunched, ownedProcessIdentifier != resolvedPID {
            throw PluginError(code: "APP_LAUNCH_PROVENANCE_INVALID", message: "Provider-launched session ownership requires the exact launched process identifier", retryable: false, domain: "session")
        }
        if applicationOwnership == .preexisting, ownedProcessIdentifier != nil {
            throw PluginError(code: "APP_LAUNCH_PROVENANCE_INVALID", message: "Preexisting application sessions cannot claim an owned process identifier", retryable: false, domain: "session")
        }
        let id = "desk_\(UUID().uuidString.lowercased())"
        let record = DesktopSessionRecord(
            interactionId: id,
            pid: resolvedPID,
            bundleIdentifier: application.bundleIdentifier,
            appName: application.localizedName ?? application.bundleIdentifier ?? "Unknown",
            createdAt: Date(),
            lastObservedAt: nil,
            snapshotRevision: 0,
            applicationOwnership: applicationOwnership,
            ownedProcessIdentifier: ownedProcessIdentifier
        )
        let state = DesktopSessionState(record: record)
        state.exactProcessIdentifier = exactProcessIdentifier
        state.exactBundlePath = exactBundlePath
        sessions[id] = state
        return state
    }

    public func get(_ id: String) throws -> DesktopSessionState {
        lock.lock()
        defer { lock.unlock() }
        guard let state = sessions[id] else {
            throw PluginError(code: "SESSION_NOT_FOUND", message: "Desktop provider binding \(id) was not found; rebind through Forge after provider restart", retryable: true, domain: "session")
        }
        let current = state.withLock { state.record }
        if let exactProcessIdentifier = state.exactProcessIdentifier {
            // Exact preview bindings must not follow another process of the same bundle after restart.
            _ = try ApplicationDriver.ensureRunningWithProvenance(
                bundleIdentifier: current.bundleIdentifier,
                appName: current.bundleIdentifier == nil ? current.appName : nil,
                launch: false,
                exactProcessIdentifier: exactProcessIdentifier,
                exactBundlePath: state.exactBundlePath
            )
            return state
        }
        guard let rebound = try applicationResolver(current) else {
            throw PluginError(
                code: "SESSION_TARGET_NOT_RUNNING",
                message: "Desktop provider binding \(id) targets an application that is no longer running",
                retryable: true,
                domain: "session"
            )
        }
        guard rebound.pid > 0 else {
            throw PluginError(
                code: "APP_PID_INVALID",
                message: "Desktop provider binding \(id) resolved to an invalid process identifier (\(rebound.pid))",
                retryable: true,
                domain: "session"
            )
        }
        if rebound.pid != current.pid {
            let replacement = restoredState(from: rebound, invalidateApplicationOwnership: true)
            sessions[id] = replacement
            return replacement
        }
        return state
    }

    @discardableResult
    public func remove(_ id: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sessions.removeValue(forKey: id) != nil
    }

    public func records() -> [DesktopSessionRecord] {
        lock.lock(); defer { lock.unlock() }
        return sessions.values.map { state in
            state.withLock { state.record }
        }.sorted { $0.createdAt < $1.createdAt }
    }

    public static func stableApplicationKey(_ record: DesktopSessionRecord) -> String {
        if let bundleIdentifier = record.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines), !bundleIdentifier.isEmpty {
            return "bundle:\(bundleIdentifier.lowercased())"
        }
        return "name:\(record.appName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())"
    }

    public static func resolveLiveApplication(_ record: DesktopSessionRecord) throws -> DesktopSessionRecord? {
        guard let resolved = try ApplicationDriver.findRunningResolved(
            bundleIdentifier: record.bundleIdentifier,
            appName: record.appName
        ) else { return nil }
        guard resolved.pid > 0 else {
            throw PluginError(
                code: "APP_PID_INVALID",
                message: "Resolved application process identifier must be positive (got \(resolved.pid))",
                retryable: true,
                domain: "session"
            )
        }
        var rebound = record
        rebound.pid = resolved.pid
        rebound.lastObservedAt = nil
        rebound.snapshotRevision = 0
        return rebound
    }

    private func reusableSessionLocked(application: NSRunningApplication, pid: Int32) -> DesktopSessionState? {
        let candidate = DesktopSessionRecord(
            interactionId: "candidate",
            pid: pid,
            bundleIdentifier: application.bundleIdentifier,
            appName: application.localizedName ?? application.bundleIdentifier ?? "Unknown",
            createdAt: Date(),
            lastObservedAt: nil,
            snapshotRevision: 0
        )
        let key = Self.stableApplicationKey(candidate)
        return sessions.values
            .filter { state in state.withLock { Self.stableApplicationKey(state.record) == key } }
            .sorted { left, right in
                left.withLock { left.record.createdAt } < right.withLock { right.record.createdAt }
            }
            .first
    }

    private func restoredState(from record: DesktopSessionRecord, invalidateApplicationOwnership: Bool = false) -> DesktopSessionState {
        var reset = record
        reset.lastObservedAt = nil
        reset.snapshotRevision = 0
        if invalidateApplicationOwnership {
            reset.applicationOwnership = .preexisting
            reset.ownedProcessIdentifier = nil
        }
        return DesktopSessionState(record: reset)
    }
}
