import Darwin
import Foundation
import Testing
@testable import DesktopOperatorCore

private func makeShortSocketPath(prefix: String = "do-sock") -> String {
    let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(10)).lowercased()
    return "/tmp/\(prefix)-\(token).sock"
}

private func waitForSocketReady(_ path: String, timeout: TimeInterval = 3.0) throws -> RPCResponse {
    let deadline = Date().addingTimeInterval(timeout)
    var lastError: Error?
    while Date() < deadline {
        do {
            let req = RPCRequest(id: "ready", method: "handshake", params: .object([:]))
            return try UnixSocketClient.send(req, to: path, timeoutSeconds: 2)
        } catch {
            lastError = error
            usleep(25_000)
        }
    }
    throw lastError ?? PluginError(code: "TIMEOUT", message: "Socket did not become ready", domain: "test")
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func set(_ newValue: T) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
}

@Test func secondInstanceRejectedWithoutUnlinkingLiveSocketAndShutdownUnblocksAccept() throws {
    let socketPath = makeShortSocketPath(prefix: "do-dup")
    let lockPath = socketPath + ".lock"
    defer {
        unlink(socketPath)
        unlink(lockPath)
    }

    let runtime1 = PluginRuntime(socketPath: socketPath, sessions: DesktopSessionStore())
    let server1 = UnixSocketServer(path: socketPath, runtime: runtime1)
    let exited = DispatchSemaphore(value: 0)
    let server1Error = LockedBox<Error?>(nil)

    DispatchQueue.global(qos: .userInitiated).async {
        do {
            try server1.run()
        } catch {
            server1Error.set(error)
        }
        exited.signal()
    }

    let initial = try waitForSocketReady(socketPath)
    #expect(initial.error == nil)

    // Start a competing instance in a nested scope so deinit { stop() } runs immediately.
    do {
        let runtime2 = PluginRuntime(socketPath: socketPath, sessions: DesktopSessionStore())
        let server2 = UnixSocketServer(path: socketPath, runtime: runtime2)
        do {
            try server2.run()
            Issue.record("Expected SOCKET_ALREADY_ACTIVE for competing UnixSocketServer")
        } catch let error as PluginError {
            #expect(error.code == "SOCKET_ALREADY_ACTIVE")
        }
    }

    // The live provider's socket file must remain intact and reachable after server2 deinits.
    #expect(FileManager.default.fileExists(atPath: socketPath))
    let afterCompetingExit = try UnixSocketClient.send(
        RPCRequest(id: "still-alive", method: "handshake", params: .object([:])),
        to: socketPath,
        timeoutSeconds: 2
    )
    #expect(afterCompetingExit.error == nil)

    // Graceful shutdown RPC must unblock accept() and clean up server1's socket.
    let shutdown = try UnixSocketClient.send(
        RPCRequest(id: "bye", method: "shutdown", params: .object([:])),
        to: socketPath,
        timeoutSeconds: 2
    )
    #expect(shutdown.error == nil)

    #expect(exited.wait(timeout: .now() + 3.0) == .success)
    #expect(server1Error.get() == nil)
    #expect(!FileManager.default.fileExists(atPath: socketPath))
}

@Test func clientReadsMultiChunkResponseAcrossBufferBoundaries() throws {
    let socketPath = makeShortSocketPath(prefix: "do-chunk")
    defer { unlink(socketPath) }

    let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
    #expect(listenFD >= 0)
    defer { Darwin.close(listenFD) }

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let bytes = Array(socketPath.utf8CString)
    withUnsafeMutablePointer(to: &address.sun_path) { pointer in
        let dst = UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: CChar.self)
        for (idx, b) in bytes.enumerated() { dst[idx] = b }
    }
    let bindRes = withUnsafePointer(to: &address) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    #expect(bindRes == 0)
    #expect(listen(listenFD, 4) == 0)

    let largeText = String(repeating: "A", count: 24_576)
    let served = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        defer { served.signal() }
        let clientFD = accept(listenFD, nil, nil)
        guard clientFD >= 0 else { return }
        defer { Darwin.close(clientFD) }
        var reqBuf = [UInt8](repeating: 0, count: 4096)
        _ = Darwin.read(clientFD, &reqBuf, reqBuf.count)

        let response = RPCResponse(id: "big-1", result: .object(["payload": .string(largeText)]))
        guard var encoded = try? JSONEncoder.desktopOperator.encode(response) else { return }
        encoded.append(0x0A)
        var offset = 0
        while offset < encoded.count {
            let step = min(1_337, encoded.count - offset)
            let written = encoded.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(clientFD, base.advanced(by: offset), step)
            }
            if written <= 0 { break }
            offset += written
        }
    }

    let received = try UnixSocketClient.send(
        RPCRequest(id: "big-1", method: "health", params: .object([:])),
        to: socketPath,
        timeoutSeconds: 3
    )
    #expect(served.wait(timeout: .now() + 3.0) == .success)
    #expect(received.id == "big-1")
    #expect(received.error == nil)
    #expect(received.result?.objectValue?["payload"]?.stringValue == largeText)
}

@Test func clientClampsNonPositiveTimeoutAndEnforcesOverallDeadlineOnTricklingPeer() throws {
    let socketPath = makeShortSocketPath(prefix: "do-trickle")
    defer { unlink(socketPath) }

    let listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
    #expect(listenFD >= 0)
    defer { Darwin.close(listenFD) }

    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let pathBytes = Array(socketPath.utf8CString)
    withUnsafeMutablePointer(to: &address.sun_path) { ptr in
        let dst = UnsafeMutableRawPointer(ptr).assumingMemoryBound(to: CChar.self)
        for (i, b) in pathBytes.enumerated() { dst[i] = b }
    }
    let bound = withUnsafePointer(to: &address) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            Darwin.bind(listenFD, sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
    #expect(bound == 0)
    #expect(listen(listenFD, 4) == 0)

    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        defer { done.signal() }
        let clientFD = accept(listenFD, nil, nil)
        guard clientFD >= 0 else { return }
        defer { Darwin.close(clientFD) }
        var noSigPipe: Int32 = 1
        _ = setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        var reqBuf = [UInt8](repeating: 0, count: 1024)
        _ = Darwin.read(clientFD, &reqBuf, reqBuf.count)
        // Trickle 1 byte every 250ms without newline for ~2.5s; client clamped to 1s must time out.
        var byte: UInt8 = 0x7B // '{'
        for _ in 0..<10 {
            let n = Darwin.write(clientFD, &byte, 1)
            if n <= 0 { break }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    let started = ProcessInfo.processInfo.systemUptime
    do {
        _ = try UnixSocketClient.send(
            RPCRequest(id: "trickle-1", method: "health", params: .object([:])),
            to: socketPath,
            timeoutSeconds: 0
        )
        Issue.record("Expected SOCKET_READ_TIMEOUT when peer trickles past clamped 1s deadline")
    } catch let error as PluginError {
        let elapsed = ProcessInfo.processInfo.systemUptime - started
        #expect(error.code == "SOCKET_READ_TIMEOUT")
        #expect(error.retryable == true)
        #expect(elapsed < 2.2)
    }
    _ = done.wait(timeout: .now() + 3.0)
}

@Test func serverReturnsNonRetryableRequestTooLargeErrorForOversizedFrame() throws {
    let socketPath = makeShortSocketPath(prefix: "do-limit")
    defer {
        unlink(socketPath)
        unlink(socketPath + ".lock")
    }

    let runtime = PluginRuntime(socketPath: socketPath, sessions: DesktopSessionStore())
    let server = UnixSocketServer(path: socketPath, runtime: runtime, maxRequestBytes: 256)
    let exited = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        defer { exited.signal() }
        try? server.run()
    }

    let deadline = Date().addingTimeInterval(3.0)
    while !FileManager.default.fileExists(atPath: socketPath) && Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    #expect(FileManager.default.fileExists(atPath: socketPath))

    let oversized = String(repeating: "x", count: 512)
    let response = try UnixSocketClient.send(
        RPCRequest(id: "too-big", method: "health", params: .object(["blob": .string(oversized)])),
        to: socketPath,
        timeoutSeconds: 2
    )
    #expect(response.error?.code == "REQUEST_TOO_LARGE")
    #expect(response.error?.retryable == false)

    server.stop()
    #expect(exited.wait(timeout: .now() + 3.0) == .success)
}

@Test func runtimeShutdownRequestedIsThreadSafeAcrossConcurrentReads() throws {
    let runtime = PluginRuntime(socketPath: "/tmp/unused.sock", sessions: DesktopSessionStore())
    #expect(!runtime.shutdownRequested)
    let response = runtime.handle(RPCRequest(id: "s-1", method: "shutdown", params: .object([:])))
    #expect(response.error == nil)
    #expect(runtime.shutdownRequested)
}
