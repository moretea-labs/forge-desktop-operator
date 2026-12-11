import Darwin
import Foundation

public final class UnixSocketServer: @unchecked Sendable {
    private let path: String
    private let runtime: PluginRuntime
    private let stateLock = NSLock()
    private var serverDescriptor: Int32 = -1
    private var lockDescriptor: Int32 = -1
    private var ownsSocketPath = false
    private var stopped = false
    private let clientQueue = DispatchQueue(label: "com.moretea.forge.desktop-operator.clients", attributes: .concurrent)
    static let defaultMaxRequestBytes = 16 * 1_024 * 1_024
    private let maxRequestBytes: Int

    public init(path: String, runtime: PluginRuntime) {
        self.path = path
        self.runtime = runtime
        self.maxRequestBytes = Self.defaultMaxRequestBytes
    }

    init(path: String, runtime: PluginRuntime, maxRequestBytes: Int) {
        self.path = path
        self.runtime = runtime
        self.maxRequestBytes = max(1, maxRequestBytes)
    }

    deinit { stop() }

    public func run() throws {
        try PluginPaths.ensureRuntimeDirectories()
        try FileManager.default.createDirectory(atPath: URL(fileURLWithPath: path).deletingLastPathComponent().path, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        stateLock.lock()
        stopped = false
        stateLock.unlock()

        try acquireInstanceLock()
        defer { stop() }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw socketError("socket") }
        stateLock.lock()
        serverDescriptor = descriptor
        stateLock.unlock()

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else {
            throw PluginError(code: "SOCKET_PATH_TOO_LONG", message: "Unix socket path exceeds sockaddr_un capacity", domain: "transport")
        }
        withUnsafeMutablePointer(to: &address.sun_path) { pointer in
            let destination = UnsafeMutableRawPointer(pointer).assumingMemoryBound(to: CChar.self)
            for (index, byte) in bytes.enumerated() { destination[index] = byte }
        }

        // Only unlink a stale socket path after holding the exclusive instance lock.
        unlink(path)
        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.bind(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else { throw socketError("bind") }
        stateLock.lock()
        ownsSocketPath = true
        stateLock.unlock()

        chmod(path, 0o600)
        guard listen(descriptor, 16) == 0 else { throw socketError("listen") }

        while !runtime.shutdownRequested {
            let listenFD: Int32 = stateLock.withLock {
                stopped ? -1 : serverDescriptor
            }
            guard listenFD >= 0 else { break }

            let client = accept(listenFD, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                let exiting = stateLock.withLock { stopped || serverDescriptor < 0 }
                if exiting || runtime.shutdownRequested { break }
                throw socketError("accept")
            }
            var noSigPipe: Int32 = 1
            guard setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                Darwin.close(client)
                continue
            }
            clientQueue.async { [self] in
                handleClient(client)
            }
        }
    }

    public func stop() {
        stateLock.withLock {
            stopped = true
            let fd = serverDescriptor
            let lockFD = lockDescriptor
            let shouldUnlink = ownsSocketPath
            serverDescriptor = -1
            lockDescriptor = -1
            ownsSocketPath = false
            if fd >= 0 {
                _ = Darwin.shutdown(fd, SHUT_RDWR)
                Darwin.close(fd)
            }
            // Unlink only if this instance actually bound the socket path, and always
            // unlink BEFORE releasing the exclusive flock so a racing successor's socket
            // can never be removed. Holding stateLock across teardown ensures run()'s
            // defer { stop() } cannot return until unlink() and flock(LOCK_UN) finish.
            if shouldUnlink {
                unlink(path)
            }
            if lockFD >= 0 {
                flock(lockFD, LOCK_UN)
                Darwin.close(lockFD)
            }
        }
    }

    private func handleClient(_ descriptor: Int32) {
        defer { Darwin.close(descriptor) }
        var pending = Data()
        var chunk = [UInt8](repeating: 0, count: 8_192)

        while !runtime.shutdownRequested {
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            if count == 0 { return }
            if count < 0 {
                if errno == EINTR { continue }
                return
            }
            pending.append(contentsOf: chunk.prefix(count))
            if pending.count > maxRequestBytes {
                let overflowResponse = RPCResponse(
                    id: "unknown",
                    error: PluginError(
                        code: "REQUEST_TOO_LARGE",
                        message: "Request exceeded maximum frame size of \(maxRequestBytes) bytes",
                        retryable: false,
                        domain: "transport"
                    )
                )
                if var encoded = try? JSONEncoder.desktopOperator.encode(overflowResponse) {
                    encoded.append(0x0A)
                    try? writeAll(encoded, to: descriptor)
                }
                return
            }

            while let newline = pending.firstIndex(of: 0x0A) {
                let line = Data(pending[..<newline])
                pending.removeSubrange(...newline)
                guard !line.isEmpty else { continue }

                let response: RPCResponse
                do {
                    let request = try JSONDecoder.desktopOperator.decode(RPCRequest.self, from: line)
                    response = runtime.handle(request)
                } catch {
                    response = RPCResponse(id: "unknown", error: PluginError(code: "INVALID_REQUEST", message: error.localizedDescription, domain: "protocol"))
                }

                do {
                    var encoded = try JSONEncoder.desktopOperator.encode(response)
                    encoded.append(0x0A)
                    try writeAll(encoded, to: descriptor)
                } catch {
                    if runtime.shutdownRequested { stop() }
                    return
                }
                if runtime.shutdownRequested {
                    stop()
                    return
                }
            }
        }
    }

    private func acquireInstanceLock() throws {
        let lockPath = path + ".lock"
        let fd = open(lockPath, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw socketError("lock_open") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw PluginError(code: "SOCKET_ALREADY_ACTIVE", message: "Another desktop-operator instance owns \(path)", retryable: true, domain: "transport")
        }
        stateLock.withLock {
            lockDescriptor = fd
        }
    }

    private func writeAll(_ data: Data, to descriptor: Int32) throws {
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return Darwin.write(descriptor, base.advanced(by: offset), data.count - offset)
            }
            if written < 0 {
                if errno == EINTR { continue }
                throw socketError("write")
            }
            if written == 0 {
                throw PluginError(code: "SOCKET_WRITE_CLOSED", message: "Socket closed while writing response", retryable: true, domain: "transport")
            }
            offset += written
        }
    }

    private func socketError(_ operation: String) -> PluginError {
        PluginError(code: "SOCKET_\(operation.uppercased())_FAILED", message: String(cString: strerror(errno)), retryable: true, domain: "transport")
    }
}
