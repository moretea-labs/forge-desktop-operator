import AppKit
import Foundation
import Testing
@testable import DesktopOperatorCore

@Test func nonPositivePIDIsRejectedAcrossLivenessActivationTerminationAndWindows() throws {
    #expect(!ApplicationDriver.processIsAlive(0))
    #expect(!ApplicationDriver.processIsAlive(-1))
    #expect(!ApplicationDriver.processIsAlive(Int32.min))
    #expect(!ApplicationDriver.foregroundMatches(pid: -1, frontmostPID: -1))
    #expect(!ApplicationDriver.foregroundMatches(pid: 0, frontmostPID: 0))
    #expect(ApplicationDriver.parseLaunchServicesFrontmostPID("pid = -1\n") == nil)
    #expect(ApplicationDriver.parseLaunchServicesFrontmostPID("pid = 0\n") == nil)
    #expect(ApplicationDriver.parseLaunchServicesFrontmostPID("pid = 4242\n") == 4242)
    #expect(ApplicationDriver.windows(pid: 0).isEmpty)
    #expect(ApplicationDriver.windows(pid: -1).isEmpty)

    do {
        _ = try ApplicationDriver.terminateExact(pid: -1, bundleIdentifier: "com.apple.dt.Devices", appName: "Devices")
        Issue.record("Expected APP_PID_INVALID for terminateExact(-1)")
    } catch let error as PluginError {
        #expect(error.code == "APP_PID_INVALID")
    }

    do {
        _ = try ApplicationDriver.terminateExact(pid: 0, bundleIdentifier: "com.apple.dt.Devices", appName: "Devices")
        Issue.record("Expected APP_PID_INVALID for terminateExact(0)")
    } catch let error as PluginError {
        #expect(error.code == "APP_PID_INVALID")
    }

    if let running = NSWorkspace.shared.runningApplications.first(where: { !$0.isTerminated && $0.processIdentifier > 0 }) {
        do {
            try ApplicationDriver.activate(running, pid: -1, timeoutSeconds: 0.2)
            Issue.record("Expected APP_PID_INVALID for activate with pid -1")
        } catch let error as PluginError {
            #expect(error.code == "APP_PID_INVALID")
        }
    }
}

@Test func enclosingAppBundlePathSelectsInnermostNestedAppBundle() {
    let devicesExec = "/Applications/Xcode.app/Contents/Developer/Applications/Devices.app/Contents/MacOS/Devices"
    #expect(
        ApplicationDriver.enclosingAppBundlePath(forExecutablePath: devicesExec)
            == "/Applications/Xcode.app/Contents/Developer/Applications/Devices.app"
    )
    #expect(ApplicationDriver.enclosingAppBundlePath(forExecutablePath: "/usr/bin/env") == nil)
}

@Test func resolvePositivePIDKeepsNormalPositivePIDPathUnchanged() throws {
    var windowServerQueried = false
    let candidate = AppKitApplicationCandidate(
        pid: 4321,
        bundleIdentifier: "com.example.App",
        localizedName: "Example",
        bundlePath: "/Applications/Example.app",
        executablePath: "/Applications/Example.app/Contents/MacOS/Example"
    )
    let resolved = try ApplicationDriver.resolvePositivePID(
        for: candidate,
        expectedBundleIdentifier: "com.example.App",
        expectedAppName: "Example",
        windowOwners: {
            windowServerQueried = true
            return []
        },
        processEvidence: { _ in nil },
        isAlive: { $0 == 4321 }
    )
    #expect(resolved == 4321)
    #expect(!windowServerQueried)
}

@Test func resolvePositivePIDResolvesXcodeDeviceHubFromMultipleWindowsOfSamePositivePID() throws {
    let devicesBundle = "/Applications/Xcode.app/Contents/Developer/Applications/Devices.app"
    let devicesExec = "\(devicesBundle)/Contents/MacOS/Devices"
    let xcodeExec = "/Applications/Xcode.app/Contents/MacOS/Xcode"

    let candidate = AppKitApplicationCandidate(
        pid: -1,
        bundleIdentifier: "com.apple.dt.Devices",
        localizedName: "Devices",
        bundlePath: devicesBundle,
        executablePath: devicesExec
    )
    let owners = [
        WindowOwnerCandidate(pid: 1001, ownerName: "Xcode"),
        WindowOwnerCandidate(pid: 8821, ownerName: "Devices"),
        WindowOwnerCandidate(pid: 8821, ownerName: "Devices"), // Second Duo window owned by the same PID
        WindowOwnerCandidate(pid: -1, ownerName: "Invalid")
    ]
    let evidenceByPID: [Int32: ProcessBundleEvidence] = [
        1001: ProcessBundleEvidence(
            pid: 1001,
            executablePath: xcodeExec,
            bundlePath: "/Applications/Xcode.app",
            bundleIdentifier: "com.apple.dt.Xcode"
        ),
        8821: ProcessBundleEvidence(
            pid: 8821,
            executablePath: devicesExec,
            bundlePath: devicesBundle,
            bundleIdentifier: "com.apple.dt.Devices"
        )
    ]

    let resolved = try ApplicationDriver.resolvePositivePID(
        for: candidate,
        expectedBundleIdentifier: "com.apple.dt.Devices",
        expectedAppName: "Devices",
        windowOwners: { owners },
        processEvidence: { evidenceByPID[$0] },
        isAlive: { $0 > 0 }
    )
    #expect(resolved == 8821)
}

@Test func resolvePositivePIDFailsClosedWhenZeroOrWrongBundleWindowOwnersMatch() {
    let devicesBundle = "/Applications/Xcode.app/Contents/Developer/Applications/Devices.app"
    let candidate = AppKitApplicationCandidate(
        pid: -1,
        bundleIdentifier: "com.apple.dt.Devices",
        localizedName: "Devices",
        bundlePath: devicesBundle,
        executablePath: nil
    )
    let owners = [WindowOwnerCandidate(pid: 1001, ownerName: "Devices")]
    let wrongBundle = ProcessBundleEvidence(
        pid: 1001,
        executablePath: "/Applications/Xcode.app/Contents/MacOS/Xcode",
        bundlePath: "/Applications/Xcode.app",
        bundleIdentifier: "com.apple.dt.Xcode"
    )

    do {
        _ = try ApplicationDriver.resolvePositivePID(
            for: candidate,
            expectedBundleIdentifier: "com.apple.dt.Devices",
            expectedAppName: "Devices",
            windowOwners: { owners },
            processEvidence: { _ in wrongBundle },
            isAlive: { $0 > 0 }
        )
        Issue.record("Expected APP_PID_UNRESOLVED when only wrong bundle process owns windows")
    } catch let error as PluginError {
        #expect(error.code == "APP_PID_UNRESOLVED")
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test func resolvePositivePIDFailsClosedOnAmbiguousDuplicateWindowOwners() {
    let devicesBundle = "/Applications/Xcode.app/Contents/Developer/Applications/Devices.app"
    let devicesExec = "\(devicesBundle)/Contents/MacOS/Devices"
    let candidate = AppKitApplicationCandidate(
        pid: -1,
        bundleIdentifier: "com.apple.dt.Devices",
        localizedName: "Devices",
        bundlePath: devicesBundle,
        executablePath: devicesExec
    )
    let owners = [
        WindowOwnerCandidate(pid: 8821, ownerName: "Devices"),
        WindowOwnerCandidate(pid: 8822, ownerName: "Devices")
    ]
    let evidence: (Int32) -> ProcessBundleEvidence? = { pid in
        ProcessBundleEvidence(
            pid: pid,
            executablePath: devicesExec,
            bundlePath: devicesBundle,
            bundleIdentifier: "com.apple.dt.Devices"
        )
    }

    do {
        _ = try ApplicationDriver.resolvePositivePID(
            for: candidate,
            expectedBundleIdentifier: "com.apple.dt.Devices",
            expectedAppName: "Devices",
            windowOwners: { owners },
            processEvidence: evidence,
            isAlive: { $0 > 0 }
        )
        Issue.record("Expected APP_PID_AMBIGUOUS when multiple live PIDs match the same bundle")
    } catch let error as PluginError {
        #expect(error.code == "APP_PID_AMBIGUOUS")
        #expect(error.message.contains("8821"))
        #expect(error.message.contains("8822"))
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test func resolvePositivePIDFailsClosedWhenIdentityIsUnverifiable() {
    let candidate = AppKitApplicationCandidate(
        pid: -1,
        bundleIdentifier: nil,
        localizedName: "Devices",
        bundlePath: nil,
        executablePath: nil
    )
    do {
        _ = try ApplicationDriver.resolvePositivePID(
            for: candidate,
            expectedBundleIdentifier: nil,
            expectedAppName: "Devices",
            windowOwners: { [WindowOwnerCandidate(pid: 8821, ownerName: "Devices")] },
            processEvidence: { _ in nil },
            isAlive: { $0 > 0 }
        )
        Issue.record("Expected APP_PID_RESOLUTION_UNVERIFIABLE when no bundle identity or path exists")
    } catch let error as PluginError {
        #expect(error.code == "APP_PID_RESOLUTION_UNVERIFIABLE")
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test func desktopSessionStoreRejectsNonPositivePIDOnCreateAndRebind() throws {
    guard let application = NSWorkspace.shared.runningApplications.first(where: { !$0.isTerminated && $0.processIdentifier > 0 }) else {
        return
    }
    let invalidCreateStore = DesktopSessionStore(applicationResolver: { $0 })
    do {
        _ = try invalidCreateStore.create(application: application, pid: -1, reuseExisting: false)
        Issue.record("Expected APP_PID_INVALID when creating session with pid -1")
    } catch let error as PluginError {
        #expect(error.code == "APP_PID_INVALID")
    }

    var reboundPID: Int32 = application.processIdentifier
    var rebindError: PluginError?
    let rebindStore = DesktopSessionStore { record in
        if let rebindError { throw rebindError }
        var updated = record
        updated.pid = reboundPID
        return updated
    }
    let state = try rebindStore.create(application: application, pid: application.processIdentifier, reuseExisting: false)
    #expect(state.record.pid > 0)

    reboundPID = -1
    do {
        _ = try rebindStore.get(state.record.interactionId)
        Issue.record("Expected APP_PID_INVALID when rebind returns pid -1")
    } catch let error as PluginError {
        #expect(error.code == "APP_PID_INVALID")
    }

    rebindError = PluginError(code: "APP_PID_AMBIGUOUS", message: "Ambiguous rebind owners", retryable: false, domain: "application")
    do {
        _ = try rebindStore.get(state.record.interactionId)
        Issue.record("Expected APP_PID_AMBIGUOUS to propagate on rebind")
    } catch let error as PluginError {
        #expect(error.code == "APP_PID_AMBIGUOUS")
    }
}
