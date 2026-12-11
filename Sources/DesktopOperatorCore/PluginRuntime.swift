import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public final class PluginRuntime {
    public let startedAt = Date()
    public let sessions: DesktopSessionStore
    public let accessibility = AccessibilityDriver()
    private let computerProvider: ComputerProviderRuntime
    private let consoleUnlock = ConsoleUnlockCoordinator()
    private let shutdownLock = NSLock()
    private var _shutdownRequested = false
    public var shutdownRequested: Bool {
        shutdownLock.withLock { _shutdownRequested }
    }
    public let socketPath: String
    private let physicalInputLock = NSRecursiveLock()

    public init(
        socketPath: String = PluginPaths.defaultSocketPath,
        sessions: DesktopSessionStore = DesktopSessionStore()
    ) {
        self.socketPath = socketPath
        self.computerProvider = ComputerProviderRuntime(browserAutomation: BrowserAutomationBroker())
        self.sessions = sessions
    }

    init(
        socketPath: String = PluginPaths.defaultSocketPath,
        browserAutomation: BrowserAutomationBroker,
        sessions: DesktopSessionStore = DesktopSessionStore()
    ) {
        self.socketPath = socketPath
        self.computerProvider = ComputerProviderRuntime(browserAutomation: browserAutomation)
        self.sessions = sessions
    }

    static func requestPermissionIfNeeded(granted: Bool, request: () -> Bool) -> Bool {
        if granted { return true }
        return request()
    }

    public func handle(_ request: RPCRequest) -> RPCResponse {
        do {
            return RPCResponse(id: request.id, result: try dispatch(request))
        } catch let error as PluginError {
            return RPCResponse(id: request.id, error: error)
        } catch {
            return RPCResponse(id: request.id, error: PluginError(code: "INTERNAL_ERROR", message: error.localizedDescription, retryable: false, domain: "runtime"))
        }
    }

    public func health() -> HealthResult {
        var warnings: [String] = []
        if !accessibility.trusted { warnings.append("Accessibility permission is not granted") }
        if !ScreenshotDriver.screenRecordingGranted { warnings.append("Screen Recording permission is not granted") }
        return HealthResult(
            state: warnings.isEmpty ? "ready" : "degraded",
            checkedAt: Date(),
            platform: "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
            accessibilityTrusted: accessibility.trusted,
            screenRecordingGranted: ScreenshotDriver.screenRecordingGranted,
            activeSessionCount: sessions.count,
            socketPath: socketPath,
            providerBundleIdentifier: DesktopOperatorIdentity.bundleIdentifier,
            providerApplicationPath: DesktopOperatorIdentity.bundlePath,
            permissions: [
                DesktopPermissions.accessibility(granted: accessibility.trusted),
                DesktopPermissions.screenRecording(granted: ScreenshotDriver.screenRecordingGranted),
            ],
            computerCapabilities: computerProvider.capabilities,
            internalCapabilities: [LegacyBrowserAutomationProtocol.capability],
            browserAutomationProtocolVersion: LegacyBrowserAutomationProtocol.protocolVersion,
            browserAutomationActions: BrowserAutomationBroker.supportedActions,
            warnings: warnings
        )
    }

    public func execute(action: String, arguments: JSONValue) throws -> JSONValue {
        let object = try requireObject(arguments, name: "arguments")
        switch action {
        case "desktop_status":
            return try JSONValue.encode([
                "health": try JSONValue.encode(health()),
                "sessions": try JSONValue.encode(sessions.records()),
                "applications": .array(ApplicationDriver.runningApplicationSummaries(limit: object["limit"]?.intValue ?? 100))
            ] as [String: JSONValue])
        case "desktop_permissions_request":
            return try withPhysicalInputLock {
                let values = object["services"]?.arrayValue ?? [.string("accessibility"), .string("screen_recording")]
                guard !values.isEmpty, values.count <= 2 else {
                    throw PluginError.invalidArguments("desktop_permissions_request supports 1 or 2 services")
                }
                let services = try values.map { value -> String in
                    guard let service = value.stringValue else { throw PluginError.invalidArguments("services must contain strings") }
                    guard ["accessibility", "screen_recording"].contains(service) else {
                        throw PluginError.invalidArguments("unsupported desktop permission service: \(service)")
                    }
                    return service
                }
                guard Set(services).count == services.count else { throw PluginError.invalidArguments("desktop permission services must be unique") }
                var requested: [String: JSONValue] = [:]
                for service in services {
                    if service == "accessibility" {
                        requested[service] = .bool(Self.requestPermissionIfNeeded(granted: accessibility.trusted) {
                            AccessibilityDriver.requestTrustPrompt()
                        })
                    } else {
                        requested[service] = .bool(Self.requestPermissionIfNeeded(granted: ScreenshotDriver.screenRecordingGranted) {
                            ScreenshotDriver.requestScreenRecordingAccess()
                        })
                    }
                }
                let current = health()
                return .object([
                    "requested": .object(requested),
                    "permissions": try JSONValue.encode(current.permissions),
                    "health": try JSONValue.encode(current),
                ])
            }
        case "desktop_session_open":
            let bundleId = object["bundle_id"]?.stringValue
            let appName = object["app_name"]?.stringValue
            let exactProcessId = object["process_id"]?.intValue
            if object["process_id"] != nil {
                guard let exactProcessId, exactProcessId > 0, exactProcessId <= Int(Int32.max) else {
                    throw PluginError.invalidArguments("process_id must be a positive 32-bit application PID")
                }
            }
            let exactBundlePath = object["bundle_path"]?.stringValue
            if object["bundle_path"] != nil && (exactBundlePath == nil || exactBundlePath!.isEmpty) {
                throw PluginError.invalidArguments("bundle_path must be a nonempty absolute path")
            }
            let launch = object["launch"]?.boolValue ?? (exactProcessId == nil)
            let activate = object["activate"]?.boolValue ?? false
            let reuseExisting = object["reuse_existing"]?.boolValue ?? true
            let openSession: () throws -> JSONValue = {
                let launchResult = try ApplicationDriver.ensureRunningWithProvenance(
                    bundleIdentifier: bundleId,
                    appName: appName,
                    launch: launch,
                    exactProcessIdentifier: exactProcessId.map(Int32.init),
                    exactBundlePath: exactBundlePath
                )
                if activate {
                    try ApplicationDriver.activate(launchResult.application, pid: launchResult.pid)
                }
                let record = try JSONValue.encode(self.sessions.create(
                    application: launchResult.application,
                    pid: launchResult.pid,
                    reuseExisting: reuseExisting,
                    applicationOwnership: launchResult.ownership,
                    ownedProcessIdentifier: launchResult.ownedProcessIdentifier,
                    exactProcessIdentifier: exactProcessId.map(Int32.init),
                    exactBundlePath: exactBundlePath
                ).record)
                guard let exactProcessId, case var .object(fields) = record else { return record }
                // A verified receipt prevents an older native provider from silently ignoring a PID/path selector.
                fields["exactProcessId"] = .number(Double(exactProcessId))
                fields["exactBundlePathVerified"] = .bool(exactBundlePath != nil)
                return .object(fields)
            }
            return try activate ? withPhysicalInputLock(openSession) : openSession()
        case "desktop_observe":
            let session = try session(from: object)
            let rootSelector = object["root_selector"] == nil ? nil : try parseSelector(object["root_selector"])
            let focused = rootSelector != nil
            // Focused observations are a payload/latency fast path. Action names and
            // CGWindow enumeration are not required for selector resolution or later
            // press/type calls, so skip those IPCs unless the caller opts back in.
            let includeActions = object["include_actions"]?.boolValue ?? !focused
            let includeWindows = object["include_windows"]?.boolValue ?? !focused
            let result: JSONValue = try session.withLock {
                let snapshot = try accessibility.snapshot(
                    session: session,
                    maxDepth: object["max_depth"]?.intValue ?? 8,
                    maxNodes: object["max_nodes"]?.intValue ?? 500,
                    includeValues: object["include_values"]?.boolValue ?? true,
                    includeActions: includeActions,
                    rootSelector: rootSelector
                )
                let windows = includeWindows ? ApplicationDriver.windows(pid: session.record.pid) : []
                return .object([
                    "snapshot": try JSONValue.encode(snapshot),
                    "windows": try JSONValue.encode(windows)
                ])
            }
            return result
        case "desktop_press":
            let session = try session(from: object)
            let selector = try parseSelector(object["selector"])
            let forceCoordinate = object["force_coordinate"]?.boolValue ?? false
            let perform: () throws -> JSONValue = {
                try session.withLock {
                    try self.accessibility.press(
                        session: session,
                        selector: selector,
                        coordinateFallback: object["coordinate_fallback"]?.boolValue ?? false,
                        forceCoordinate: forceCoordinate,
                        semanticAction: object["semantic_action"]?.stringValue ?? "press"
                    )
                }
            }
            return try forceCoordinate ? withPhysicalInputLock(perform) : perform()
        case "desktop_select_rows":
            let session = try session(from: object)
            let selector = try parseSelector(object["selector"])
            guard let startIndex = object["start_index"]?.intValue else {
                throw PluginError.invalidArguments("desktop_select_rows requires start_index")
            }
            let endIndex = object["end_index"]?.intValue
            return try session.withLock {
                try accessibility.selectRows(
                    session: session,
                    selector: selector,
                    startIndex: startIndex,
                    endIndex: endIndex
                )
            }
        case "desktop_pointer_click":
            let session = try session(from: object)
            let windowId = try requiredWindowId(object["window_id"], name: "window_id")
            guard let visualRevision = object["visual_revision"]?.intValue, visualRevision >= 1 else {
                throw PluginError.invalidArguments("desktop_pointer_click requires a positive visual_revision")
            }
            let x = try requiredNumber(object["x"], name: "x")
            let y = try requiredNumber(object["y"], name: "y")
            let button = object["button"]?.stringValue?.lowercased() ?? "left"
            guard ["left", "middle", "right"].contains(button) else {
                throw PluginError.invalidArguments("desktop_pointer_click button must be left, middle, or right")
            }
            return try withPhysicalInputLock {
                try session.withLock {
                    guard ApplicationDriver.isActive(pid: session.record.pid) else {
                        throw PluginError(
                            code: "FOREGROUND_POINTER_INPUT_REQUIRES_ACTIVE_APP",
                            message: "Pointer input is allowed only while the target application is already foreground; Forge Desktop Operator will not activate it automatically.",
                            retryable: true,
                            domain: "input"
                        )
                    }
                    let currentWindow = ApplicationDriver.windows(pid: session.record.pid).first { $0.windowId == windowId }
                    let validatedFrame = try Self.validatePointerClickEvidence(
                        evidence: session.lastVisualEvidence,
                        requestedRevision: visualRevision,
                        requestedWindowId: windowId,
                        x: x,
                        y: y,
                        currentWindow: currentWindow
                    )
                    let immediateWindow = ApplicationDriver.windows(pid: session.record.pid).first { $0.windowId == windowId }
                    guard immediateWindow?.onScreen == true, immediateWindow?.frame == validatedFrame else {
                        throw PluginError(code: "POINTER_CLICK_WINDOW_CHANGED", message: "Target window changed after validation; capture a fresh window screenshot before clicking.", retryable: true, domain: "input")
                    }
                    try InputDriver.click(x: x, y: y, button: button, clickCount: 1)
                    return .object([
                        "clicked": .bool(true),
                        "method": .string("CGEvent_pointer"),
                        "button": .string(button),
                        "interaction_id": .string(session.record.interactionId),
                        "window_id": .number(Double(windowId)),
                        "visual_revision": .number(Double(visualRevision)),
                        "x": .number(x),
                        "y": .number(y)
                    ])
                }
            }
        case "desktop_pointer_drag":
            let session = try session(from: object)
            let windowId = try requiredWindowId(object["window_id"], name: "window_id")
            guard let visualRevision = object["visual_revision"]?.intValue, visualRevision >= 1 else {
                throw PluginError.invalidArguments("desktop_pointer_drag requires a positive visual_revision")
            }
            let fromX = try requiredNumber(object["from_x"], name: "from_x")
            let fromY = try requiredNumber(object["from_y"], name: "from_y")
            let toX = try requiredNumber(object["to_x"], name: "to_x")
            let toY = try requiredNumber(object["to_y"], name: "to_y")
            guard fromX != toX || fromY != toY else {
                throw PluginError.invalidArguments("desktop_pointer_drag requires distinct source and destination points")
            }
            let button = object["button"]?.stringValue?.lowercased() ?? "left"
            guard ["left", "middle", "right"].contains(button) else {
                throw PluginError.invalidArguments("desktop_pointer_drag button must be left, middle, or right")
            }
            let steps = object["steps"]?.intValue ?? 10
            guard (1...100).contains(steps) else {
                throw PluginError.invalidArguments("desktop_pointer_drag steps must be between 1 and 100")
            }
            return try withPhysicalInputLock {
                try session.withLock {
                    guard ApplicationDriver.isActive(pid: session.record.pid) else {
                        throw PluginError(
                            code: "FOREGROUND_POINTER_INPUT_REQUIRES_ACTIVE_APP",
                            message: "Pointer input is allowed only while the target application is already foreground; Forge Desktop Operator will not activate it automatically.",
                            retryable: true,
                            domain: "input"
                        )
                    }
                    let currentWindow = ApplicationDriver.windows(pid: session.record.pid).first { $0.windowId == windowId }
                    let validatedFrame = try Self.validatePointerEvidence(
                        evidence: session.lastVisualEvidence,
                        requestedRevision: visualRevision,
                        requestedWindowId: windowId,
                        points: [(x: fromX, y: fromY), (x: toX, y: toY)],
                        currentWindow: currentWindow,
                        errorCodePrefix: "POINTER_DRAG"
                    )
                    let immediateWindow = ApplicationDriver.windows(pid: session.record.pid).first { $0.windowId == windowId }
                    guard immediateWindow?.onScreen == true, immediateWindow?.frame == validatedFrame else {
                        throw PluginError(code: "POINTER_DRAG_WINDOW_CHANGED", message: "Target window changed after validation; capture a fresh window screenshot before dragging.", retryable: true, domain: "input")
                    }
                    try InputDriver.drag(fromX: fromX, fromY: fromY, toX: toX, toY: toY, button: button, steps: steps)
                    return .object([
                        "dragged": .bool(true),
                        "method": .string("CGEvent_pointer_drag"),
                        "button": .string(button),
                        "steps": .number(Double(steps)),
                        "interaction_id": .string(session.record.interactionId),
                        "window_id": .number(Double(windowId)),
                        "visual_revision": .number(Double(visualRevision)),
                        "from_x": .number(fromX),
                        "from_y": .number(fromY),
                        "to_x": .number(toX),
                        "to_y": .number(toY)
                    ])
                }
            }
        case "desktop_type_text":
            let session = try session(from: object)
            let selector = try parseSelector(object["selector"])
            guard let text = object["text"]?.stringValue else { throw PluginError.invalidArguments("desktop_type_text requires text") }
            return try session.withLock {
                try accessibility.typeText(session: session, selector: selector, text: text, replaceExisting: object["replace"]?.boolValue ?? true)
            }
        case "desktop_key":
            guard let values = object["keys"]?.arrayValue else { throw PluginError.invalidArguments("desktop_key requires keys") }
            let keys = try values.map { value -> String in
                guard let key = value.stringValue else { throw PluginError.invalidArguments("keys must contain strings") }
                return key
            }
            guard let interactionId = object["interaction_id"]?.stringValue else {
                throw PluginError(code: "DESKTOP_KEY_REQUIRES_INTERACTION_ID", message: "Silent key input requires an explicit desktop session and never targets the user's current foreground app implicitly.", retryable: false, domain: "input")
            }
            let session = try sessions.get(interactionId)
            return try withPhysicalInputLock {
                try session.withLock {
                    guard ApplicationDriver.isActive(pid: session.record.pid) else {
                        throw PluginError(code: "BACKGROUND_SAFE_KEY_INPUT_UNAVAILABLE", message: "Synthetic key events require the target application to already be foreground; Forge Desktop Operator will not activate it automatically.", retryable: true, domain: "input")
                    }
                    try InputDriver.press(keys: keys)
                    return .object(["pressed": .array(keys.map(JSONValue.string))])
                }
            }
        case "desktop_clipboard_read":
            return .object([
                "has_text": .bool(ClipboardDriver.readText() != nil),
                "text": ClipboardDriver.readText().map(JSONValue.string) ?? .null
            ])
        case "desktop_clipboard_write":
            guard let text = object["text"]?.stringValue else { throw PluginError.invalidArguments("desktop_clipboard_write requires text") }
            guard ClipboardDriver.writeText(text) else {
                throw PluginError(code: "CLIPBOARD_WRITE_FAILED", message: "Could not write plain text to the system clipboard", retryable: true, domain: "clipboard")
            }
            return .object(["written": .bool(true), "character_count": .number(Double(text.count))])
        case "desktop_copy":
            guard let interactionId = object["interaction_id"]?.stringValue else { throw PluginError.invalidArguments("desktop_copy requires interaction_id") }
            let session = try sessions.get(interactionId)
            return try withPhysicalInputLock {
                try session.withLock {
                    guard ApplicationDriver.isActive(pid: session.record.pid) else {
                        throw PluginError(code: "BACKGROUND_SAFE_COPY_UNAVAILABLE", message: "Copy requires the target application to already be foreground; silent mode will not activate it.", retryable: true, domain: "input")
                    }
                    try InputDriver.press(keys: ["command", "c"])
                    return .object(["copied": .bool(true)])
                }
            }
        case "desktop_paste":
            guard let interactionId = object["interaction_id"]?.stringValue else { throw PluginError.invalidArguments("desktop_paste requires interaction_id") }
            let session = try sessions.get(interactionId)
            return try withPhysicalInputLock {
                try session.withLock {
                    guard ApplicationDriver.isActive(pid: session.record.pid) else {
                        throw PluginError(code: "BACKGROUND_SAFE_PASTE_UNAVAILABLE", message: "Paste requires the target application to already be foreground; silent mode will not activate it.", retryable: true, domain: "input")
                    }
                    try InputDriver.press(keys: ["command", "v"])
                    return .object(["pasted": .bool(true)])
                }
            }
        case "desktop_open_url":
            guard let url = object["url"]?.stringValue else { throw PluginError.invalidArguments("desktop_open_url requires url") }
            return try withPhysicalInputLock {
                try ApplicationDriver.openURL(url)
                return .object(["opened": .string(url)])
            }
        case "desktop_screenshot":
            let scope = object["scope"]?.stringValue ?? "display"
            let requestedWindowId = object["window_id"] == nil ? nil : try requiredWindowId(object["window_id"], name: "window_id")
            if scope == "window", let interactionId = object["interaction_id"]?.stringValue, let windowId = requestedWindowId {
                let session = try sessions.get(interactionId)
                return try session.withLock {
                    guard let before = ApplicationDriver.windows(pid: session.record.pid).first(where: { $0.windowId == windowId }),
                          before.onScreen, let beforeFrame = before.frame, beforeFrame.width > 0, beforeFrame.height > 0 else {
                        throw PluginError(code: "SCREENSHOT_WINDOW_UNAVAILABLE", message: "The requested session window is missing, off-screen, or has invalid bounds.", retryable: true, domain: "capture")
                    }
                    let result = try ScreenshotDriver.capture(scope: scope, windowId: windowId, label: object["label"]?.stringValue)
                    guard let after = ApplicationDriver.windows(pid: session.record.pid).first(where: { $0.windowId == windowId }),
                          after.onScreen, after.frame == beforeFrame else {
                        throw PluginError(code: "SCREENSHOT_WINDOW_CHANGED_DURING_CAPTURE", message: "The target window moved, resized, or disappeared during capture; retry before pointer input.", retryable: true, domain: "capture")
                    }
                    session.visualRevision += 1
                    let evidence = DesktopVisualEvidence(revision: session.visualRevision, windowId: windowId, frame: beforeFrame, capturedAt: result.capturedAt)
                    session.lastVisualEvidence = evidence
                    guard var payload = (try JSONValue.encode(result)).objectValue else {
                        throw PluginError(code: "SCREENSHOT_RESULT_INVALID", message: "Screenshot result could not be encoded as an object.", retryable: false, domain: "capture")
                    }
                    payload["interaction_id"] = .string(interactionId)
                    payload["visual_revision"] = .number(Double(evidence.revision))
                    payload["window_frame"] = try JSONValue.encode(evidence.frame)
                    return .object(payload)
                }
            }
            var windowId = requestedWindowId
            if windowId == nil, let interactionId = object["interaction_id"]?.stringValue {
                let session = try sessions.get(interactionId)
                windowId = ApplicationDriver.windows(pid: session.record.pid).first?.windowId
            }
            return try JSONValue.encode(ScreenshotDriver.capture(scope: scope, windowId: windowId, label: object["label"]?.stringValue))
        case "desktop_batch":
            return try executeBatch(object)
        case "desktop_session_close":
            guard let interactionId = object["interaction_id"]?.stringValue else { throw PluginError.invalidArguments("desktop_session_close requires interaction_id") }
            let terminateOwnedPid = object["terminate_owned_pid"]?.intValue
            if let terminateOwnedPid, terminateOwnedPid <= 0 || terminateOwnedPid > Int(Int32.max) {
                throw PluginError.invalidArguments("terminate_owned_pid must be a positive 32-bit process identifier")
            }
            var terminationOutcome = "not_requested"
            if let terminateOwnedPid {
                do {
                    let session = try sessions.get(interactionId)
                    let record = session.withLock { session.record }
                    if record.pid == Int32(terminateOwnedPid) {
                        terminationOutcome = try ApplicationDriver.terminateExact(
                            pid: record.pid,
                            bundleIdentifier: record.bundleIdentifier,
                            appName: record.appName
                        ).rawValue
                    } else {
                        terminationOutcome = "pid_mismatch"
                    }
                } catch let error as PluginError where error.code == "SESSION_NOT_FOUND" || error.code == "SESSION_TARGET_NOT_RUNNING" {
                    terminationOutcome = "session_absent"
                }
            }
            return .object([
                "closed": .bool(try sessions.remove(interactionId)),
                "interaction_id": .string(interactionId),
                "termination_outcome": .string(terminationOutcome)
            ])
        default:
            throw PluginError.unsupported("Unknown action \(action)")
        }
    }

    private func dispatch(_ request: RPCRequest) throws -> JSONValue {
        switch request.method {
        case "handshake":
            return try JSONValue.encode(HandshakeResult(
                protocolVersion: PluginManifest.current.protocolVersion,
                supportedProtocolVersions: [PluginManifest.current.protocolVersion],
                pluginId: PluginManifest.current.id,
                pluginVersion: PluginManifest.current.version,
                processId: getpid(),
                startedAt: startedAt,
                computerCapabilities: computerProvider.capabilities,
                internalCapabilities: [LegacyBrowserAutomationProtocol.capability],
                browserAutomationProtocolVersion: LegacyBrowserAutomationProtocol.protocolVersion,
                browserAutomationActions: BrowserAutomationBroker.supportedActions
            ))
        case "manifest":
            return try JSONValue.encode(PluginManifest.current)
        case "health":
            return try JSONValue.encode(health())
        case "execute":
            guard let paramsValue = request.params else { throw PluginError.invalidArguments("execute requires params") }
            let params = try decode(ExecuteParams.self, from: paramsValue)
            return try execute(action: params.action, arguments: params.arguments)
        case ComputerProviderProtocol.executionMethod:
            guard let paramsValue = request.params else { throw PluginError.invalidArguments("computer_execute requires params") }
            return try computerProvider.execute(
                decode(ComputerExecuteParams.self, from: paramsValue),
                nativeAction: { [self] action, arguments in
                    try execute(action: action, arguments: arguments)
                },
                elementObserve: { [self] arguments in
                    try executeComputerElementObserve(arguments)
                },
                elementAction: { [self] arguments in
                    try executeComputerElementAction(arguments)
                },
                consoleUnlock: { [self] arguments in
                    try withPhysicalInputLock {
                        try consoleUnlock.execute(arguments)
                    }
                }
            )
        case LegacyBrowserAutomationProtocol.method:
            guard let paramsValue = request.params else { throw PluginError.invalidArguments("macos_browser_automation requires params") }
            return try computerProvider.executeLegacyBrowserAutomation(paramsValue)
        case "shutdown":
            shutdownLock.withLock { _shutdownRequested = true }
            return .object(["shutting_down": .bool(true)])
        default:
            throw PluginError.unsupported("Unknown RPC method \(request.method)")
        }
    }


    private func withPhysicalInputLock<T>(_ body: () throws -> T) rethrows -> T {
        physicalInputLock.lock()
        defer { physicalInputLock.unlock() }
        return try body()
    }

    private func executeBatch(_ object: [String: JSONValue]) throws -> JSONValue {
        guard let steps = object["steps"]?.arrayValue else { throw PluginError.invalidArguments("desktop_batch requires steps") }
        guard !steps.isEmpty, steps.count <= 50 else { throw PluginError.invalidArguments("desktop_batch supports 1 through 50 steps") }
        let onError = object["on_error"]?.stringValue ?? "stop"
        guard ["stop", "continue"].contains(onError) else { throw PluginError.invalidArguments("on_error must be stop or continue") }
        var results: [JSONValue] = []
        var stoppedAt: Int?
        for (index, value) in steps.enumerated() {
            do {
                let step = try requireObject(value, name: "step")
                guard let action = step["action"]?.stringValue else { throw PluginError.invalidArguments("batch step requires action") }
                guard action != "desktop_batch" else { throw PluginError.invalidArguments("nested desktop_batch is not supported") }
                let result = try execute(action: action, arguments: step["arguments"] ?? .object([:]))
                results.append(.object(["index": .number(Double(index)), "action": .string(action), "ok": .bool(true), "result": result]))
            } catch let error as PluginError {
                results.append(.object(["index": .number(Double(index)), "ok": .bool(false), "error": (try? JSONValue.encode(error.payload)) ?? .string(error.description)]))
                if onError == "stop" { stoppedAt = index; break }
            } catch {
                let wrapped = PluginError(code: "INTERNAL_ERROR", message: error.localizedDescription, retryable: false, domain: "runtime")
                results.append(.object(["index": .number(Double(index)), "ok": .bool(false), "error": (try? JSONValue.encode(wrapped.payload)) ?? .string(wrapped.description)]))
                if onError == "stop" { stoppedAt = index; break }
            }
        }
        return .object([
            "completed": .bool(stoppedAt == nil),
            "stopped_at": stoppedAt.map { .number(Double($0)) } ?? .null,
            "results": .array(results)
        ])
    }

    static func validatePointerEvidence(
        evidence: DesktopVisualEvidence?,
        requestedRevision: Int,
        requestedWindowId: UInt32,
        points: [(x: Double, y: Double)],
        currentWindow: DesktopWindow?,
        errorCodePrefix: String,
        now: Date = Date(),
        maxAgeSeconds: TimeInterval = 15
    ) throws -> DesktopFrame {
        guard !points.isEmpty else {
            throw PluginError.invalidArguments("Pointer evidence validation requires at least one point")
        }
        guard let evidence else {
            throw PluginError(code: "\(errorCodePrefix)_VISUAL_EVIDENCE_REQUIRED", message: "Capture the explicit target window before pointer input.", retryable: true, domain: "input")
        }
        guard evidence.revision == requestedRevision, evidence.windowId == requestedWindowId else {
            throw PluginError(code: "\(errorCodePrefix)_STALE_VISUAL_REVISION", message: "visual_revision does not match the latest screenshot evidence for this session and window.", retryable: true, domain: "input")
        }
        let age = now.timeIntervalSince(evidence.capturedAt)
        guard age >= 0, age <= maxAgeSeconds else {
            throw PluginError(code: "\(errorCodePrefix)_STALE_VISUAL_REVISION", message: "Window screenshot evidence is too old for pointer input; capture the window again.", retryable: true, domain: "input")
        }
        guard let currentWindow, currentWindow.onScreen, let frame = currentWindow.frame, frame.width > 0, frame.height > 0 else {
            throw PluginError(code: "\(errorCodePrefix)_WINDOW_UNAVAILABLE", message: "Target window is missing, off-screen, or has invalid bounds.", retryable: true, domain: "input")
        }
        guard frame == evidence.frame else {
            throw PluginError(code: "\(errorCodePrefix)_WINDOW_CHANGED", message: "Target window moved or resized since the screenshot; capture a fresh window screenshot.", retryable: true, domain: "input")
        }
        guard points.allSatisfy({ point in
            point.x >= frame.x && point.x < frame.x + frame.width && point.y >= frame.y && point.y < frame.y + frame.height
        }) else {
            throw PluginError(code: "\(errorCodePrefix)_OUTSIDE_WINDOW", message: "Pointer coordinates are outside the authorized target window bounds.", retryable: false, domain: "input")
        }
        return frame
    }

    static func validatePointerClickEvidence(
        evidence: DesktopVisualEvidence?,
        requestedRevision: Int,
        requestedWindowId: UInt32,
        x: Double,
        y: Double,
        currentWindow: DesktopWindow?,
        now: Date = Date(),
        maxAgeSeconds: TimeInterval = 15
    ) throws -> DesktopFrame {
        try validatePointerEvidence(
            evidence: evidence,
            requestedRevision: requestedRevision,
            requestedWindowId: requestedWindowId,
            points: [(x: x, y: y)],
            currentWindow: currentWindow,
            errorCodePrefix: "POINTER_CLICK",
            now: now,
            maxAgeSeconds: maxAgeSeconds
        )
    }

    private func requiredNumber(_ value: JSONValue?, name: String) throws -> Double {
        guard case .number(let number)? = value, number.isFinite else {
            throw PluginError.invalidArguments("\(name) must be a finite number")
        }
        return number
    }

    private func requiredWindowId(_ value: JSONValue?, name: String) throws -> UInt32 {
        guard let integer = value?.intValue, integer >= 0, integer <= Int(UInt32.max) else {
            throw PluginError.invalidArguments("\(name) must be an unsigned 32-bit integer")
        }
        return UInt32(integer)
    }

    private func executeComputerElementObserve(_ arguments: JSONValue) throws -> JSONValue {
        let params = try decode(ComputerElementObserveParams.self, from: arguments)
        let session = try sessions.get(params.interactionId)
        let snapshot = try session.withLock {
            try accessibility.normalizedSnapshot(
                session: session,
                maxDepth: params.maxDepth ?? 8,
                maxNodes: params.maxNodes ?? 500,
                includeValues: params.includeValues ?? true,
                rootSelector: params.rootSelector
            )
        }
        return try JSONValue.encode(snapshot)
    }

    private func executeComputerElementAction(_ arguments: JSONValue) throws -> JSONValue {
        let params = try decode(ComputerElementActionParams.self, from: arguments)
        let session = try sessions.get(params.target.interactionId)
        let perform = {
            try session.withLock {
                try Self.performObservedElementMutation(session: session) {
                    try self.accessibility.performElementAction(
                        session: session,
                        ref: params.ref,
                        target: params.target,
                        action: params.action,
                        value: params.value
                    )
                }
            }
        }
        if params.action == "click" {
            return try withPhysicalInputLock(perform)
        }
        return try perform()
    }

    static func performObservedElementMutation(
        session: DesktopSessionState,
        perform: () throws -> JSONValue
    ) throws -> JSONValue {
        do {
            let result = try perform()
            retireObservedElementEpoch(session)
            return result
        } catch let error as PluginError {
            // A mutation of unknown outcome cannot be sent again with the same ref.
            if error.code == "COMPUTER_ELEMENT_MUTATION_OUTCOME_UNKNOWN" {
                retireObservedElementEpoch(session)
            }
            throw error
        }
    }

    /// An applied or outcome-unknown mutation invalidates its authorizing observation epoch.
    /// The next semantic action must come from a fresh observation epoch; no coordinate fallback is implied.
    static func retireObservedElementEpoch(_ session: DesktopSessionState) {
        session.elements.removeAll(keepingCapacity: false)
        session.elementWindowRefs.removeAll(keepingCapacity: false)
        session.elementFrames.removeAll(keepingCapacity: false)
        session.lastRootElement = nil
        session.record.snapshotRevision += 1
        session.record.lastObservedAt = nil
    }

    private func session(from object: [String: JSONValue]) throws -> DesktopSessionState {
        guard let id = object["interaction_id"]?.stringValue else { throw PluginError.invalidArguments("interaction_id is required") }
        return try sessions.get(id)
    }

    private func parseSelector(_ value: JSONValue?) throws -> ElementSelector {
        guard let object = value?.objectValue else { throw PluginError.invalidArguments("selector is required") }
        let selector = ElementSelector(
            ref: object["ref"]?.stringValue,
            role: object["role"]?.stringValue,
            title: object["title"]?.stringValue,
            identifier: object["identifier"]?.stringValue
        )
        guard selector.ref != nil || selector.role != nil || selector.title != nil || selector.identifier != nil else {
            throw PluginError.invalidArguments("selector requires ref, role, title, or identifier")
        }
        return selector
    }

    private func requireObject(_ value: JSONValue, name: String) throws -> [String: JSONValue] {
        guard let object = value.objectValue else { throw PluginError.invalidArguments("\(name) must be an object") }
        return object
    }

    private func decode<T: Decodable>(_ type: T.Type, from value: JSONValue) throws -> T {
        let data = try JSONEncoder.desktopOperator.encode(value)
        return try JSONDecoder.desktopOperator.decode(type, from: data)
    }
}
