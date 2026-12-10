import AppKit
import ApplicationServices
import Darwin
import Foundation

struct BrowserAutomationCommandResult: Equatable {
    let status: Int32
    let stdout: String
    let stderr: String

    init(status: Int32, stdout: String = "", stderr: String = "") {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }
}

struct BrowserAutomationTrustedInputCommand: Equatable {
    let kind: String
    let x: Double?
    let y: Double?
    let fromX: Double?
    let fromY: Double?
    let toX: Double?
    let toY: Double?
    let deltaX: Double?
    let deltaY: Double?
    let button: String?
    let clickCount: Int?
    let steps: Int?
    let key: String?
    let text: String?
}

final class BrowserAutomationBroker {
    typealias CommandRunner = (_ executable: String, _ arguments: [String], _ timeoutMs: Int) throws -> BrowserAutomationCommandResult
    typealias ChromeProcessProbe = () throws -> [ChromeProcessRoot]

    struct ChromeProcessRoot: Equatable {
        let pid: Int32
        let headless: Bool
        let automationOwned: Bool

        init(pid: Int32, headless: Bool, automationOwned: Bool = false) {
            self.pid = pid
            self.headless = headless
            self.automationOwned = automationOwned
        }
    }
    typealias TrustedInputPerformer = (BrowserAutomationTrustedInputCommand) throws -> Void

    private struct BrowserDefinition {
        let appName: String
        let bundleIdentifier: String
    }

    private struct TabRef {
        let windowId: String
        let tabId: String
    }

    private struct ViewportGeometry {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    static let supportedActions = [
        "metadata",
        "list_tabs",
        "create_tab",
        "close_tab",
        "navigate",
        "reload",
        "execute_javascript",
        "read_text",
        "activate",
        "trusted_input",
        "capture_region",
    ]
    private static let defaultTimeoutMs = 5_000
    private static let maxTimeoutMs = 30_000
    private static let terminateGraceMs = 250
    private static let forcedKillGraceMs = 750
    private static let maxURLBytes = 65_536
    private static let maxJavaScriptBytes = 768 * 1_024
    private static let maxCaptureBytes = 3 * 1_048_576
    private static let browsers: [String: BrowserDefinition] = [
        "chrome": BrowserDefinition(appName: "Google Chrome", bundleIdentifier: "com.google.Chrome"),
        "vivaldi": BrowserDefinition(appName: "Vivaldi", bundleIdentifier: "com.vivaldi.Vivaldi"),
    ]

    private let runner: CommandRunner
    private let frontmostBundleIdentifier: () -> String?
    private let trustedInputPerformer: TrustedInputPerformer
    private let chromeProcessProbe: ChromeProcessProbe
    private let useProcessBoundChrome: Bool

    init() {
        self.runner = Self.runCommand
        self.frontmostBundleIdentifier = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier }
        self.trustedInputPerformer = Self.performTrustedInput
        self.chromeProcessProbe = Self.liveChromeProcessRoots
        self.useProcessBoundChrome = true
    }

    init(
        runner: @escaping CommandRunner,
        frontmostBundleIdentifier: @escaping () -> String? = { NSWorkspace.shared.frontmostApplication?.bundleIdentifier },
        chromeProcessProbe: @escaping ChromeProcessProbe = { [ChromeProcessRoot(pid: 1, headless: false)] }
    ) {
        self.runner = runner
        self.frontmostBundleIdentifier = frontmostBundleIdentifier
        self.trustedInputPerformer = Self.performTrustedInput
        self.chromeProcessProbe = chromeProcessProbe
        // A supplied runner is a test-only mock; production never sends
        // name-addressed Chrome AppleScript after PID selection.
        self.useProcessBoundChrome = false
    }

    init(
        runner: @escaping CommandRunner,
        frontmostBundleIdentifier: @escaping () -> String?,
        trustedInputPerformer: @escaping TrustedInputPerformer,
        chromeProcessProbe: @escaping ChromeProcessProbe = { [ChromeProcessRoot(pid: 1, headless: false)] }
    ) {
        self.runner = runner
        self.frontmostBundleIdentifier = frontmostBundleIdentifier
        self.trustedInputPerformer = trustedInputPerformer
        self.chromeProcessProbe = chromeProcessProbe
        self.useProcessBoundChrome = false
    }

    func execute(params: JSONValue) throws -> JSONValue {
        guard let object = params.objectValue else { throw invalid("BROWSER_AUTOMATION_PARAMS_INVALID") }
        guard let action = object["action"]?.stringValue else { throw invalid("BROWSER_AUTOMATION_ACTION_UNSUPPORTED") }
        let timeoutMs = boundedTimeout(object["timeoutMs"]?.intValue)

        if action == "capture_region" {
            return .object(["base64": .string(try captureRegion(object["region"], timeoutMs: timeoutMs))])
        }

        guard let product = object["product"]?.stringValue, let browser = Self.browsers[product] else {
            throw invalid("BROWSER_AUTOMATION_PRODUCT_INVALID")
        }
        let target = try optionalRef(object["ref"])
        // AppleScript application-name addressing cannot prove a specific PID.
        // Even a headless CDP Chrome root may answer instead of the user's GUI.
        if product == "chrome" && Self.supportedActions.contains(action) {
            let pid = try requireExactGuiChromeRoot()
            if useProcessBoundChrome {
                if action == "trusted_input" {
                    guard let target else { throw invalid("BROWSER_AUTOMATION_TAB_REF_REQUIRED") }
                    return try trustedInput(object["input"], browser: browser, target: target,
                                            timeoutMs: timeoutMs, chromePID: pid)
                }
                let scriptURL = ["create_tab", "navigate"].contains(action)
                    ? try boundedString(object["url"], field: "URL", maxBytes: Self.maxURLBytes) : nil
                let source: String?
                if action == "read_text" {
                    guard target != nil, object["source"] == nil else { throw invalid("BROWSER_AUTOMATION_READ_TEXT_INVALID") }
                    source = try Self.readTextJavaScript(try boundedString(object["selector"] ?? .string(""), field: "SELECTOR", maxBytes: 8_192))
                } else {
                    source = action == "execute_javascript"
                        ? try boundedString(object["source"], field: "JAVASCRIPT", maxBytes: Self.maxJavaScriptBytes) : nil
                }
                let raw = try ChromePidBoundAutomation.execute(
                    pid: pid, action: action, windowId: target?.windowId, tabId: target?.tabId,
                    url: scriptURL, javascript: source, timeoutMs: timeoutMs,
                    frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
                if action == "create_tab" { return try createTabResult(raw, requestedURL: scriptURL!, acceptedBy: "chrome_process_bound_url_set") }
                return valueResult(raw)
            }
        }

        switch action {
        case "metadata":
            return valueResult(authoritativeMetadata(
                try runAppleScript(metadataScript(browser.appName, target), args: [], timeoutMs: timeoutMs),
                browser: browser
            ))
        case "list_tabs":
            guard target == nil else { throw invalid("BROWSER_AUTOMATION_TAB_REF_UNSUPPORTED") }
            return valueResult(try runAppleScript(listTabsScript(browser.appName), args: [], timeoutMs: timeoutMs))
        case "create_tab":
            let url = try boundedString(object["url"], field: "URL", maxBytes: Self.maxURLBytes)
            let output = try runAppleScript(createTabScript(browser.appName), args: [url], timeoutMs: timeoutMs)
            return try createTabResult(output, requestedURL: url)
        case "close_tab":
            guard let target else { throw invalid("BROWSER_AUTOMATION_TAB_REF_REQUIRED") }
            return try valueResult(runAppleScript(closeTabScript(browser.appName, target), args: [], timeoutMs: timeoutMs))
        case "navigate":
            let url = try boundedString(object["url"], field: "URL", maxBytes: Self.maxURLBytes)
            return try valueResult(runAppleScript(navigateScript(browser.appName, target), args: [url], timeoutMs: timeoutMs))
        case "reload":
            return try valueResult(runAppleScript(reloadScript(browser.appName, target), args: [], timeoutMs: timeoutMs))
        case "execute_javascript":
            let source = try boundedString(object["source"], field: "JAVASCRIPT", maxBytes: Self.maxJavaScriptBytes)
            return try valueResult(runAppleScript(executeJavaScriptScript(browser.appName, target), args: [source], timeoutMs: timeoutMs))
        case "read_text":
            guard target != nil, object["source"] == nil else { throw invalid("BROWSER_AUTOMATION_READ_TEXT_INVALID") }
            let selector = try boundedString(object["selector"] ?? .string(""), field: "SELECTOR", maxBytes: 8_192)
            let source = try Self.readTextJavaScript(selector)
            return try valueResult(runAppleScript(executeJavaScriptScript(browser.appName, target), args: [source], timeoutMs: timeoutMs))
        case "activate":
            return try valueResult(runAppleScript(activateScript(browser.appName, target), args: [], timeoutMs: timeoutMs))
        case "trusted_input":
            guard let target else { throw invalid("BROWSER_AUTOMATION_TAB_REF_REQUIRED") }
            return try trustedInput(object["input"], browser: browser, target: target, timeoutMs: timeoutMs)
        default:
            throw invalid("BROWSER_AUTOMATION_ACTION_UNSUPPORTED")
        }
    }

    private func trustedInput(_ value: JSONValue?, browser: BrowserDefinition, target: TabRef,
                              timeoutMs: Int, chromePID: pid_t? = nil) throws -> JSONValue {
        let rawMetadata: String
        if let chromePID {
            rawMetadata = try ChromePidBoundAutomation.execute(
                pid: chromePID, action: "metadata", windowId: target.windowId, tabId: target.tabId,
                url: nil, javascript: nil, timeoutMs: timeoutMs,
                frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        } else {
            rawMetadata = authoritativeMetadata(
                try runAppleScript(metadataScript(browser.appName, target), args: [], timeoutMs: timeoutMs),
                browser: browser)
        }
        let metadata = rawMetadata.components(separatedBy: String(UnicodeScalar(30)!))
        guard metadata.count >= 10,
              metadata[0].lowercased() == "true",
              metadata[9].lowercased() == "true" else {
            throw PluginError(
                code: "BROWSER_AUTOMATION_FOREGROUND_REQUIRED",
                message: "Trusted browser input requires the exact saved tab to already be active in the frontmost browser window.",
                retryable: true,
                domain: "browser"
            )
        }
        guard let input = value?.objectValue, let kind = input["kind"]?.stringValue else {
            throw invalid("BROWSER_AUTOMATION_TRUSTED_INPUT_INVALID")
        }

        let pointerKinds: Set<String> = ["click", "move", "wheel", "drag"]
        let geometry = pointerKinds.contains(kind) ? try viewportGeometry(browser: browser, target: target, timeoutMs: timeoutMs, chromePID: chromePID) : nil
        let button = input["button"]?.stringValue ?? "left"
        guard ["left", "middle", "right"].contains(button) else { throw invalid("BROWSER_AUTOMATION_TRUSTED_INPUT_INVALID") }

        func finite(_ key: String, min: Double? = nil, max: Double? = nil) throws -> Double {
            guard case .number(let number) = input[key], number.isFinite,
                  min.map({ number >= $0 }) ?? true,
                  max.map({ number <= $0 }) ?? true else {
                throw invalid("BROWSER_AUTOMATION_TRUSTED_INPUT_INVALID")
            }
            return number
        }
        func point(_ xKey: String, _ yKey: String) throws -> (Double, Double) {
            guard let geometry else { throw invalid("BROWSER_AUTOMATION_TRUSTED_INPUT_INVALID") }
            let x = try finite(xKey, min: 0, max: geometry.width)
            let y = try finite(yKey, min: 0, max: geometry.height)
            return (geometry.x + x, geometry.y + y)
        }

        let command: BrowserAutomationTrustedInputCommand
        switch kind {
        case "click":
            let (x, y) = try point("x", "y")
            let clickCount = input["clickCount"]?.intValue ?? 1
            guard (1...3).contains(clickCount) else { throw invalid("BROWSER_AUTOMATION_TRUSTED_INPUT_INVALID") }
            command = BrowserAutomationTrustedInputCommand(kind: kind, x: x, y: y, fromX: nil, fromY: nil, toX: nil, toY: nil, deltaX: nil, deltaY: nil, button: button, clickCount: clickCount, steps: nil, key: nil, text: nil)
        case "move":
            let (x, y) = try point("x", "y")
            let steps = input["steps"]?.intValue ?? 1
            guard (1...100).contains(steps) else { throw invalid("BROWSER_AUTOMATION_TRUSTED_INPUT_INVALID") }
            command = BrowserAutomationTrustedInputCommand(kind: kind, x: x, y: y, fromX: nil, fromY: nil, toX: nil, toY: nil, deltaX: nil, deltaY: nil, button: nil, clickCount: nil, steps: steps, key: nil, text: nil)
        case "wheel":
            guard let geometry else { throw invalid("BROWSER_AUTOMATION_TRUSTED_INPUT_INVALID") }
            let deltaX = try finite("deltaX", min: -100_000, max: 100_000)
            let deltaY = try finite("deltaY", min: -100_000, max: 100_000)
            command = BrowserAutomationTrustedInputCommand(kind: kind, x: geometry.x + geometry.width / 2, y: geometry.y + geometry.height / 2, fromX: nil, fromY: nil, toX: nil, toY: nil, deltaX: deltaX, deltaY: deltaY, button: nil, clickCount: nil, steps: nil, key: nil, text: nil)
        case "drag":
            let (fromX, fromY) = try point("fromX", "fromY")
            let (toX, toY) = try point("toX", "toY")
            let steps = input["steps"]?.intValue ?? 10
            guard (1...100).contains(steps) else { throw invalid("BROWSER_AUTOMATION_TRUSTED_INPUT_INVALID") }
            command = BrowserAutomationTrustedInputCommand(kind: kind, x: nil, y: nil, fromX: fromX, fromY: fromY, toX: toX, toY: toY, deltaX: nil, deltaY: nil, button: button, clickCount: nil, steps: steps, key: nil, text: nil)
        case "key":
            let key = try boundedString(input["key"], field: "TRUSTED_INPUT_KEY", maxBytes: 100)
            guard !key.isEmpty else { throw invalid("BROWSER_AUTOMATION_TRUSTED_INPUT_INVALID") }
            command = BrowserAutomationTrustedInputCommand(kind: kind, x: nil, y: nil, fromX: nil, fromY: nil, toX: nil, toY: nil, deltaX: nil, deltaY: nil, button: nil, clickCount: nil, steps: nil, key: key, text: nil)
        case "text":
            let text = try boundedString(input["text"], field: "TRUSTED_INPUT_TEXT", maxBytes: 40_000)
            guard text.count <= 10_000 else { throw invalid("BROWSER_AUTOMATION_TRUSTED_INPUT_INVALID") }
            command = BrowserAutomationTrustedInputCommand(kind: kind, x: nil, y: nil, fromX: nil, fromY: nil, toX: nil, toY: nil, deltaX: nil, deltaY: nil, button: nil, clickCount: nil, steps: nil, key: nil, text: text)
        default:
            throw invalid("BROWSER_AUTOMATION_TRUSTED_INPUT_INVALID")
        }
        try trustedInputPerformer(command)
        return .object(["performed": .bool(true)])
    }

    private func viewportGeometry(browser: BrowserDefinition, target: TabRef,
                                  timeoutMs: Int, chromePID: pid_t? = nil) throws -> ViewportGeometry {
        let source = "JSON.stringify({screenX:window.screenX,screenY:window.screenY,outerWidth:window.outerWidth,outerHeight:window.outerHeight,innerWidth:window.innerWidth,innerHeight:window.innerHeight})"
        let raw: String
        if let chromePID {
            raw = try ChromePidBoundAutomation.execute(
                pid: chromePID, action: "execute_javascript", windowId: target.windowId, tabId: target.tabId,
                url: nil, javascript: source, timeoutMs: timeoutMs,
                frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        } else {
            raw = try runAppleScript(executeJavaScriptScript(browser.appName, target), args: [source], timeoutMs: timeoutMs)
        }
        guard let data = raw.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: NSNumber],
              let screenX = object["screenX"]?.doubleValue,
              let screenY = object["screenY"]?.doubleValue,
              let outerWidth = object["outerWidth"]?.doubleValue,
              let outerHeight = object["outerHeight"]?.doubleValue,
              let innerWidth = object["innerWidth"]?.doubleValue,
              let innerHeight = object["innerHeight"]?.doubleValue,
              innerWidth >= 1, innerHeight >= 1 else {
            throw PluginError(code: "BROWSER_AUTOMATION_VIEWPORT_UNAVAILABLE", message: "Could not resolve browser viewport geometry for trusted input.", retryable: true, domain: "browser")
        }
        let sideInset = max(0, (outerWidth - innerWidth) / 2)
        let topInset = max(0, outerHeight - innerHeight)
        return ViewportGeometry(x: screenX + sideInset, y: screenY + topInset, width: innerWidth, height: innerHeight)
    }

    private func boundedTimeout(_ value: Int?) -> Int {
        min(max(value ?? Self.defaultTimeoutMs, 100), Self.maxTimeoutMs)
    }


    private func optionalRef(_ value: JSONValue?) throws -> TabRef? {
        guard let value else { return nil }
        guard let object = value.objectValue,
              let windowId = object["windowId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              let tabId = object["tabId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !windowId.isEmpty, !tabId.isEmpty,
              windowId.count <= 128, tabId.count <= 128 else {
            throw invalid("BROWSER_AUTOMATION_TAB_REF_INVALID")
        }
        return TabRef(windowId: windowId, tabId: tabId)
    }

    private func boundedString(_ value: JSONValue?, field: String, maxBytes: Int) throws -> String {
        guard let value = value?.stringValue, value.utf8.count <= maxBytes else {
            throw invalid("BROWSER_AUTOMATION_\(field)_INVALID")
        }
        return value
    }

    private func valueResult(_ value: String) -> JSONValue {
        .object(["value": .string(value)])
    }

    private func createTabResult(_ value: String, requestedURL: String, acceptedBy: String = "chrome_applescript_url_set") throws -> JSONValue {
        let separator = String(UnicodeScalar(30)!)
        let parts = value.components(separatedBy: separator)
        guard parts.count == 4, !parts[0].isEmpty, !parts[1].isEmpty, parts[2] == requestedURL else {
            throw PluginError(code: "BROWSER_AUTOMATION_CREATE_TAB_PROVENANCE_INVALID", message: "create_tab did not return stable identity and exact requested-URL assignment proof", retryable: true, domain: "browser")
        }
        let legacyValue = [parts[0], parts[1]].joined(separator: separator)
        return .object([
            "value": .string(legacyValue),
            "ref": .object(["windowId": .string(parts[0]), "tabId": .string(parts[1])]),
            "navigation": .object([
                "provenanceVersion": .number(1),
                "requestedUrl": .string(requestedURL),
                "assignmentAccepted": .bool(true),
                "acceptedBy": .string(acceptedBy),
                "observedUrlAfterAssignment": .string(parts[3]),
            ]),
        ])
    }

    private func authoritativeMetadata(_ value: String, browser: BrowserDefinition) -> String {
        let separator = String(UnicodeScalar(30)!)
        var parts = value.components(separatedBy: separator)
        guard !parts.isEmpty else { return value }
        parts[0] = frontmostBundleIdentifier() == browser.bundleIdentifier ? "true" : "false"
        return parts.joined(separator: separator)
    }

    static func chromeProcessRoots(psOutput: String) -> [ChromeProcessRoot] {
        var roots: [ChromeProcessRoot] = []
        let executableMarker = "/Contents/MacOS/Google Chrome"
        for line in psOutput.split(separator: "\n") {
            let fields = line.trimmingCharacters(in: .whitespaces)
                .split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
            guard fields.count == 2, let pid = Int32(fields[0]), pid > 0 else { continue }
            let command = String(fields[1])
            guard let marker = command.range(of: executableMarker) else { continue }
            let path = command[..<marker.lowerBound]
            let arguments = command[marker.upperBound...]
            guard path.hasSuffix("/Google Chrome.app"),
                  arguments.isEmpty || arguments.first?.isWhitespace == true else { continue }
            // Helper/renderer paths cannot match the exact main executable.
            let flags = arguments.split(whereSeparator: { $0.isWhitespace })
            let headless = flags.contains { $0 == "--headless" || $0.hasPrefix("--headless=") }
            // Forge's persistent Playwright browser is a separate Chrome root,
            // launched with a debugging pipe and an isolated profile. It is
            // automation-owned, not a second user-facing GUI Chrome process.
            let userDataDir = flags.first(where: { $0.hasPrefix("--user-data-dir=") })
                .map { String($0.dropFirst("--user-data-dir=".count)) } ?? ""
            let forgeRepositories = FileManager.default.homeDirectoryForCurrentUser.path
                + "/.forge/controller/repositories/"
            let automationOwned = flags.contains("--remote-debugging-pipe")
                && userDataDir.hasPrefix(forgeRepositories)
                && userDataDir.contains("/browser/profiles/isolated/")
            roots.append(ChromeProcessRoot(pid: pid, headless: headless, automationOwned: automationOwned))
        }
        return roots
    }

    private static func liveChromeProcessRoots() throws -> [ChromeProcessRoot] {
        let result = try runCommand("/bin/ps", ["-axo", "pid=,command="], 3_000)
        guard result.status == 0, !result.stdout.isEmpty,
              result.stdout.utf8.count < 8 * 1_048_576 else {
            throw PluginError(code: "BROWSER_AUTOMATION_PROCESS_PROBE_UNAVAILABLE",
                              message: "Cannot establish the Chrome process roots before Apple Events.",
                              retryable: true, domain: "browser")
        }
        return chromeProcessRoots(psOutput: result.stdout)
    }

    private func requireExactGuiChromeRoot() throws -> pid_t {
        let roots: [ChromeProcessRoot]
        do { roots = try chromeProcessProbe() }
        catch {
            throw PluginError(code: "BROWSER_AUTOMATION_PROCESS_PROBE_UNAVAILABLE",
                              message: "Cannot establish Chrome process identity; refusing Apple Events.",
                              retryable: true, domain: "browser")
        }
        let guiRoots = roots.filter { !$0.headless && !$0.automationOwned }
        guard guiRoots.count == 1, let gui = guiRoots.first else {
            throw PluginError(code: "BROWSER_AUTOMATION_PROCESS_TARGET_AMBIGUOUS",
                              message: "No unique GUI Chrome process root exists; refusing to select a PID.",
                              retryable: false, domain: "browser",
                              details: .object([
                                  "chromeRootCount": .number(Double(roots.count)),
                                  "headlessRootCount": .number(Double(roots.filter { $0.headless }.count)),
                                  "automationOwnedRootCount": .number(Double(roots.filter { $0.automationOwned }.count)),
                              ]))
        }
        return gui.pid
    }

    private func runAppleScript(_ script: String, args: [String], timeoutMs: Int) throws -> String {
        let result = try runner("/usr/bin/osascript", ["-e", script, "--"] + args, timeoutMs)
        guard result.status == 0 else {
            let message = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw failed(message.isEmpty ? "osascript exited with status \(result.status)" : String(message.suffix(2_000)))
        }
        return result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func captureRegion(_ value: JSONValue?, timeoutMs: Int) throws -> String {
        guard let object = value?.objectValue,
              let x = object["x"]?.intValue,
              let y = object["y"]?.intValue,
              let width = object["width"]?.intValue,
              let height = object["height"]?.intValue,
              width >= 1, height >= 1, width <= 20_000, height <= 20_000 else {
            throw invalid("BROWSER_AUTOMATION_REGION_INVALID")
        }
        guard ScreenshotDriver.screenRecordingGranted else {
            throw PluginError(
                code: "SCREEN_RECORDING_NOT_GRANTED",
                message: "Grant Screen & System Audio Recording access to Forge Desktop Operator (com.moretea.forge.desktop-operator) in System Settings > Privacy & Security",
                retryable: true,
                domain: "tcc",
                details: try? JSONValue.encode(DesktopPermissions.screenRecording(granted: false))
            )
        }
        let bytes = try ScreenshotDriver.captureRegionPNG(x: x, y: y, width: width, height: height)
        guard bytes.count <= Self.maxCaptureBytes else { throw invalid("BROWSER_AUTOMATION_CAPTURE_TOO_LARGE") }
        return bytes.base64EncodedString()
    }

    private func metadataScript(_ appName: String, _ target: TabRef?) -> String {
        if let target {
            return tell(appName, """
            \(targetPreamble(target))
            set windowBounds to bounds of targetWindow
            set separator to ASCII character 30
            set targetIsActive to ((id of active tab of targetWindow) is (id of targetTab))
            return (frontmost as text) & separator & (URL of targetTab as text) & separator & "" & separator & ((item 1 of windowBounds) as text) & separator & ((item 2 of windowBounds) as text) & separator & ((item 3 of windowBounds) as text) & separator & ((item 4 of windowBounds) as text) & separator & ((id of targetWindow) as text) & separator & ((id of targetTab) as text) & separator & (targetIsActive as text) & separator & (loading of targetTab as text)
            """)
        }
        return tell(appName, """
        if (count of windows) is 0 then error "FORGE_NO_BROWSER_WINDOW"
        set targetWindow to front window
        set targetTab to active tab of targetWindow
        set windowBounds to bounds of targetWindow
        set separator to ASCII character 30
        return (frontmost as text) & separator & (URL of targetTab as text) & separator & (title of targetTab as text) & separator & ((item 1 of windowBounds) as text) & separator & ((item 2 of windowBounds) as text) & separator & ((item 3 of windowBounds) as text) & separator & ((item 4 of windowBounds) as text)
        """)
    }

    private func listTabsScript(_ appName: String) -> String {
        """
        on replaceText(sourceText, needle, replacement)
          set previousDelimiters to AppleScript's text item delimiters
          set AppleScript's text item delimiters to needle
          set sourceItems to every text item of sourceText
          set AppleScript's text item delimiters to replacement
          set resultText to sourceItems as text
          set AppleScript's text item delimiters to previousDelimiters
          return resultText
        end replaceText

        on cleanField(sourceText, recordSeparator, fieldSeparator)
          set cleaned to my replaceText(sourceText as text, recordSeparator, " ")
          return my replaceText(cleaned, fieldSeparator, " ")
        end cleanField

        \(tell(appName, """
        set recordSeparator to ASCII character 30
        set fieldSeparator to ASCII character 31
        set maxTabs to 256
        set returnedCount to 0
        set truncatedInventory to false
        set outputText to "false"
        repeat with candidateWindow in windows
          set activeTabId to ""
          try
            set activeTabId to ((id of active tab of candidateWindow) as text)
          end try
          repeat with candidateTab in tabs of candidateWindow
            if returnedCount is greater than or equal to maxTabs then
              set truncatedInventory to true
              exit repeat
            end if
            set candidateWindowId to ((id of candidateWindow) as text)
            set candidateTabId to ((id of candidateTab) as text)
            set candidateURL to my cleanField((URL of candidateTab as text), recordSeparator, fieldSeparator)
            set candidateTitle to my cleanField((title of candidateTab as text), recordSeparator, fieldSeparator)
            set candidateActive to (candidateTabId is activeTabId)
            set outputText to outputText & recordSeparator & candidateWindowId & fieldSeparator & candidateTabId & fieldSeparator & (candidateActive as text) & fieldSeparator & candidateURL & fieldSeparator & candidateTitle
            set returnedCount to returnedCount + 1
          end repeat
          if truncatedInventory then exit repeat
        end repeat
        if truncatedInventory then
          set outputText to "true" & text 6 thru -1 of outputText
        end if
        return outputText
        """))
        """
    }

    private func createTabScript(_ appName: String) -> String {
        """
        on run argv
        set targetUrl to item 1 of argv
        \(tell(appName, """
        if (count of windows) is 0 then error "FORGE_NO_BROWSER_WINDOW"
        set targetWindow to front window
        set originalActiveTabId to ((id of active tab of targetWindow) as text)
        set targetTab to make new tab at end of tabs of targetWindow
        set targetTabId to id of targetTab
        set URL of targetTab to targetUrl
        set observedUrlAfterAssignment to (URL of targetTab as text)
        set activeTabIdAfterCreate to ((id of active tab of targetWindow) as text)
        if activeTabIdAfterCreate is (targetTabId as text) then
          set candidateIndex to 1
          repeat with candidateTab in tabs of targetWindow
            if ((id of candidateTab) as text) is originalActiveTabId then
              set active tab index of targetWindow to candidateIndex
              exit repeat
            end if
            set candidateIndex to candidateIndex + 1
          end repeat
        end if
        set separator to ASCII character 30
        return ((id of targetWindow) as text) & separator & (targetTabId as text) & separator & targetUrl & separator & observedUrlAfterAssignment
        """))
        end run
        """
    }

    private func closeTabScript(_ appName: String, _ target: TabRef) -> String {
        tell(appName, """
        try
        \(targetPreamble(target))
        close targetTab
        end try
        """)
    }

    private func navigateScript(_ appName: String, _ target: TabRef?) -> String {
        let body = target.map { "\(targetPreamble($0))\nset URL of targetTab to targetUrl\nreturn targetUrl" }
            ?? "if (count of windows) is 0 then error \"FORGE_NO_BROWSER_WINDOW\"\nset URL of active tab of front window to targetUrl\nreturn targetUrl"
        return "on run argv\nset targetUrl to item 1 of argv\n\(tell(appName, body))\nend run"
    }

    private func reloadScript(_ appName: String, _ target: TabRef?) -> String {
        tell(appName, target.map { "\(targetPreamble($0))\nreload targetTab" }
            ?? "if (count of windows) is 0 then error \"FORGE_NO_BROWSER_WINDOW\"\nreload active tab of front window")
    }

    // Only a CSS selector is accepted from the caller; arbitrary JavaScript
    // never crosses the read-only bypass of the mutation serialization lock.
    static func readTextJavaScript(_ selector: String) throws -> String {
        let quoted = String(decoding: try JSONEncoder().encode(selector), as: UTF8.self)
        return """
        (() => {
          try {
            const selector = \(quoted);
            const el = selector ? document.querySelector(selector) : document.body;
            const value = String(el ? (el.innerText || el.textContent || '') : (selector ? '' : (document.documentElement?.textContent || '')));
            return JSON.stringify({ok:true,value,page:{url:String(document.location.href || ''),title:String(document.title || '')}});
          } catch (error) { return JSON.stringify({ok:false,error:String(error)}); }
        })()
        """
    }

    private func executeJavaScriptScript(_ appName: String, _ target: TabRef?) -> String {
        let body = target.map { "\(targetPreamble($0))\nreturn execute targetTab javascript javascriptSource" }
            ?? "if (count of windows) is 0 then error \"FORGE_NO_BROWSER_WINDOW\"\nreturn execute active tab of front window javascript javascriptSource"
        return "on run argv\nset javascriptSource to item 1 of argv\n\(tell(appName, body))\nend run"
    }

    private func activateScript(_ appName: String, _ target: TabRef?) -> String {
        guard let target else { return tell(appName, "activate") }
        return tell(appName, """
        \(targetPreamble(target))
        set targetTabIndex to 1
        repeat with candidateTab in tabs of targetWindow
          if ((id of candidateTab) as text) is ((id of targetTab) as text) then exit repeat
          set targetTabIndex to targetTabIndex + 1
        end repeat
        set active tab index of targetWindow to targetTabIndex
        set index of targetWindow to 1
        activate
        """)
    }

    private func targetPreamble(_ target: TabRef) -> String {
        """
        set targetTabId to \(quoted(target.tabId))
        set targetWindow to missing value
        set targetTab to missing value
        try
          set hintedWindow to first window whose id is \(quoted(target.windowId))
          set hintedTab to first tab of hintedWindow whose id is targetTabId
          set targetWindow to hintedWindow
          set targetTab to hintedTab
        end try
        if targetTab is missing value then
          repeat with candidateWindow in windows
            repeat with candidateTab in tabs of candidateWindow
              if ((id of candidateTab) as text) is targetTabId then
                set targetWindow to candidateWindow
                set targetTab to candidateTab
                exit repeat
              end if
            end repeat
            if targetTab is not missing value then exit repeat
          end repeat
        end if
        if targetTab is missing value then error "FORGE_BROWSER_TAB_NOT_FOUND:" & targetTabId
        """
    }

    private func tell(_ appName: String, _ body: String) -> String {
        "tell application \(quoted(appName))\n\(body)\nend tell"
    }

    private func quoted(_ value: String) -> String {
        if let data = try? JSONEncoder().encode(value) {
            return String(decoding: data, as: UTF8.self)
        }
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private func invalid(_ code: String) -> PluginError {
        PluginError(code: code, message: code, retryable: false, domain: "browser")
    }

    private func failed(_ message: String) -> PluginError {
        PluginError(code: "BROWSER_AUTOMATION_ACTION_FAILED", message: String(message.prefix(2_000)), retryable: true, domain: "browser")
    }

    private static func performTrustedInput(_ command: BrowserAutomationTrustedInputCommand) throws {
        guard AXIsProcessTrusted() else {
            throw PluginError(
                code: "ACCESSIBILITY_NOT_GRANTED",
                message: "Grant Accessibility access to Forge Desktop Operator before using trusted browser input.",
                retryable: true,
                domain: "tcc"
            )
        }
        switch command.kind {
        case "click":
            guard let x = command.x, let y = command.y else {
                throw PluginError.invalidArguments("Trusted click requires x and y coordinates")
            }
            try InputDriver.click(x: x, y: y, button: command.button ?? "left", clickCount: command.clickCount ?? 1)
        case "move":
            guard let x = command.x, let y = command.y else {
                throw PluginError.invalidArguments("Trusted move requires x and y coordinates")
            }
            try InputDriver.move(x: x, y: y, steps: command.steps ?? 1)
        case "wheel":
            guard let x = command.x, let y = command.y, let deltaX = command.deltaX, let deltaY = command.deltaY else {
                throw PluginError.invalidArguments("Trusted wheel requires x, y, deltaX, and deltaY")
            }
            try InputDriver.wheel(x: x, y: y, deltaX: deltaX, deltaY: deltaY)
        case "drag":
            guard let fromX = command.fromX, let fromY = command.fromY, let toX = command.toX, let toY = command.toY else {
                throw PluginError.invalidArguments("Trusted drag requires fromX, fromY, toX, and toY")
            }
            try InputDriver.drag(fromX: fromX, fromY: fromY, toX: toX, toY: toY, button: command.button ?? "left", steps: command.steps ?? 10)
        case "key":
            try InputDriver.press(keys: (command.key ?? "").split(separator: "+").map(String.init))
        case "text":
            try InputDriver.typeUnicode(command.text ?? "", replaceExisting: false)
        default:
            throw PluginError.invalidArguments("Unsupported trusted input kind: \(command.kind)")
        }
    }

    static let defaultMaxCommandOutputBytes = 4 * 1024 * 1024

    static func runCommand(_ executable: String, _ arguments: [String], _ timeoutMs: Int) throws -> BrowserAutomationCommandResult {
        try runCommand(executable, arguments, timeoutMs, maxOutputBytes: Self.defaultMaxCommandOutputBytes)
    }

    static func runCommand(
        _ executable: String,
        _ arguments: [String],
        _ timeoutMs: Int,
        maxOutputBytes: Int
    ) throws -> BrowserAutomationCommandResult {
        let clampedTimeoutMs = max(0, timeoutMs)
        let startedAt = Date()
        let deadline = startedAt.addingTimeInterval(Double(clampedTimeoutMs) / 1_000)
        let deadlineUptime = ProcessInfo.processInfo.systemUptime + Double(clampedTimeoutMs) / 1_000
        let tempRoot = FileManager.default.temporaryDirectory
        let stdoutURL = tempRoot.appendingPathComponent("forge-desktop-broker-stdout-\(UUID().uuidString)")
        let stderrURL = tempRoot.appendingPathComponent("forge-desktop-broker-stderr-\(UUID().uuidString)")
        let secureAttributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        FileManager.default.createFile(atPath: stdoutURL.path, contents: nil, attributes: secureAttributes)
        FileManager.default.createFile(atPath: stderrURL.path, contents: nil, attributes: secureAttributes)
        defer {
            try? FileManager.default.removeItem(at: stdoutURL)
            try? FileManager.default.removeItem(at: stderrURL)
        }
        let stdoutHandle = try FileHandle(forWritingTo: stdoutURL)
        let stderrHandle = try FileHandle(forWritingTo: stderrURL)
        defer {
            try? stdoutHandle.close()
            try? stderrHandle.close()
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = stdoutHandle
        process.standardError = stderrHandle
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = environment
        try process.run()
        while process.isRunning && ProcessInfo.processInfo.systemUptime < deadlineUptime { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning {
            let pid = process.processIdentifier
            process.terminate()
            let terminateDeadlineUptime = ProcessInfo.processInfo.systemUptime + Double(Self.terminateGraceMs) / 1_000
            while process.isRunning && ProcessInfo.processInfo.systemUptime < terminateDeadlineUptime { Thread.sleep(forTimeInterval: 0.01) }

            var forcedKill = false
            if process.isRunning && pid > 0 {
                forcedKill = true
                _ = Darwin.kill(pid, SIGKILL)
                let killDeadlineUptime = ProcessInfo.processInfo.systemUptime + Double(Self.forcedKillGraceMs) / 1_000
                while process.isRunning && ProcessInfo.processInfo.systemUptime < killDeadlineUptime { Thread.sleep(forTimeInterval: 0.01) }
            }
            let processExited = !process.isRunning
            if processExited { process.waitUntilExit() }
            let formatter = ISO8601DateFormatter()
            throw PluginError(
                code: "BROWSER_AUTOMATION_TIMEOUT",
                message: "Browser automation command exceeded its deadline; bounded termination completed",
                retryable: true,
                domain: "browser",
                details: .object([
                    "owner": .string("process:\(pid)"),
                    "started_at": .string(formatter.string(from: startedAt)),
                    "deadline": .string(formatter.string(from: deadline)),
                    "timeout_ms": .number(Double(clampedTimeoutMs)),
                    "forced_kill": .bool(forcedKill),
                    "process_exited": .bool(processExited),
                ])
            )
        }
        process.waitUntilExit()
        try stdoutHandle.synchronize()
        try stderrHandle.synchronize()
        let stdout = Self.readBoundedUTF8(from: stdoutURL, maxBytes: maxOutputBytes)
        let stderr = Self.readBoundedUTF8(from: stderrURL, maxBytes: maxOutputBytes)
        return BrowserAutomationCommandResult(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    private static func readBoundedUTF8(from url: URL, maxBytes: Int) -> String {
        guard maxBytes > 0, let handle = try? FileHandle(forReadingFrom: url) else {
            return ""
        }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxBytes)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}
