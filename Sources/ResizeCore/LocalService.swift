import Foundation
import Darwin

public struct LocalRPCRequest: Codable, Sendable {
    public var token: String
    public var method: String
    public var body: Data?
    public init(token: String, method: String, body: Data? = nil) { self.token = token; self.method = method; self.body = body }
}
public struct LocalRPCResponse: Codable, Sendable {
    public var body: Data?
    public var error: ResizeError?
    public init(body: Data? = nil, error: ResizeError? = nil) { self.body = body; self.error = error }
}

public enum LocalFrames {
    public static let limit = 1_048_576
    /// How long a reply may take: most calls answer at once.
    public static let replySeconds = 4
    public static func configure(_ fd: Int32) throws {
        var timeout = timeval(tv_sec: replySeconds, tv_usec: 0)
        var yes: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0,
              setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0 else {
            throw ResizeError("Cannot configure local IPC timeouts.")
        }
    }
    /// Sets how long the next reads may wait.
    public static func setReplyTimeout(_ fd: Int32, seconds: Int) throws {
        var timeout = timeval(tv_sec: seconds, tv_usec: 0)
        guard setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0 else {
            throw ResizeError("Cannot configure local IPC timeouts.")
        }
    }
    public static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        let bytes = Array(path.utf8) + [0]
        guard bytes.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw ResizeError("Local socket path is too long.") }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes + Array(repeating: 0, count: $0.count - bytes.count)) }
        return address
    }
    public static func write(_ data: Data, to fd: Int32) throws {
        guard data.count <= limit else { throw ResizeError("Local IPC message exceeds the limit.") }
        let size = UInt32(data.count)
        let prefix = Data([UInt8(truncatingIfNeeded: size >> 24), UInt8(truncatingIfNeeded: size >> 16), UInt8(truncatingIfNeeded: size >> 8), UInt8(truncatingIfNeeded: size)])
        try (prefix + data).withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                let n = Darwin.write(fd, buffer.baseAddress!.advanced(by: written), buffer.count - written)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw ResizeError("Local helper connection closed while sending.") }
                written += n
            }
        }
    }
    public static func read(from fd: Int32) throws -> Data {
        let header = try exact(4, fd: fd)
        let size = header.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard size > 0, size <= limit else { throw ResizeError("Invalid local IPC frame size.") }
        return try exact(Int(size), fd: fd)
    }
    private static func exact(_ count: Int, fd: Int32) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            var received = 0
            while received < count {
                let n = Darwin.read(fd, buffer.baseAddress!.advanced(by: received), count - received)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw ResizeError("Local helper connection closed or timed out.") }
                received += n
            }
        }
        return data
    }
}

private final class LocalSocketTransport: @unchecked Sendable {
    private let directory: URL
    private let queue = DispatchQueue(label: "resize.ipc.client", qos: .userInitiated)
    private var fd: Int32 = -1
    private var token: String?
    private let elevate: LocalSocketResizeService.Elevation?
    init(directory: URL, elevate: LocalSocketResizeService.Elevation?) { self.directory = directory; self.elevate = elevate }
    deinit { if fd >= 0 { Darwin.close(fd) } }

    /// `replySeconds`: how long the helper may take to answer this call.
    func exchange<T: Decodable>(_ method: String, body: Data?, replySeconds: Int = LocalFrames.replySeconds,
                                completion: @escaping ServiceCompletion<T>) {
        queue.async { [self] in
            do {
                try connectIfNeeded()
                try LocalFrames.write(JSONEncoder().encode(LocalRPCRequest(token: token!, method: method, body: body)), to: fd)
                if replySeconds != LocalFrames.replySeconds { try LocalFrames.setReplyTimeout(fd, seconds: replySeconds) }
                let reply = try LocalFrames.read(from: fd)
                if replySeconds != LocalFrames.replySeconds { try LocalFrames.setReplyTimeout(fd, seconds: LocalFrames.replySeconds) }
                let response = try JSONDecoder().decode(LocalRPCResponse.self, from: reply)
                if let error = response.error {
                    if error.message == "Invalid local helper credentials." { token = nil }
                    throw error
                }
                guard let payload = response.body else { throw ResizeError("The privileged helper returned an empty result.") }
                let value = try JSONDecoder().decode(T.self, from: payload)
                completion(.success(value))
            } catch {
                if fd >= 0 { Darwin.close(fd); fd = -1 }
                // Never replay a frame, especially a start request. A later
                // snapshot may establish a fresh connection and inspect state.
                completion(.failure(error))
            }
        }
    }
    /// After any request already queued.
    func disconnect() {
        queue.async { [self] in
            if fd >= 0 { Darwin.close(fd); fd = -1 }
        }
    }
    private func connectIfNeeded() throws {
        guard fd < 0 else { return }
        guard let elevate else { return try open() }
        var failure: Error?
        elevate { do { try self.open() } catch { failure = error } }
        if let failure { throw failure }
        guard fd >= 0 else { throw ResizeError("The storage helper cannot be reached yet.") }
    }
    private func open() throws {
        if token == nil {
            guard let value = try? String(contentsOf: directory.appendingPathComponent("client.token"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines), value.count == 64 else {
                throw ResizeError("The privileged helper has not published its local connection credentials yet.")
            }
            token = value
        }
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw ResizeError("Cannot open a local helper connection.") }
        do {
            _ = fcntl(socket, F_SETFD, FD_CLOEXEC)
            try LocalFrames.configure(socket)
            var address = try LocalFrames.address(directory.appendingPathComponent("helper.sock").path)
            let connected = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(socket, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connected == 0 else { throw ResizeError("The privileged helper is not connected. Boot the custom overlay and try opening the app again.") }
            fd = socket
        } catch { Darwin.close(socket); throw error }
    }
}

public struct LocalSocketResizeService: ResizeService {
    public let directory: URL
    private let transport: LocalSocketTransport
    /// Runs its argument where the helper's socket can be opened, and returns after it.
    public typealias Elevation = @Sendable (() -> Void) -> Void
    /// `elevate`: for an app that only reaches the helper's folder as root and outside its
    /// sandbox (the app without DFU, Access/StorageAccess.swift). Reading the credentials and
    /// connecting happen inside it; the open connection is used outside.
    public init(directory: URL = URL(fileURLWithPath: "/var/run/resize-apfs"), elevate: Elevation? = nil) {
        self.directory = directory
        transport = LocalSocketTransport(directory: directory, elevate: elevate)
    }
    public func snapshot(completion: @escaping ServiceCompletion<ServiceSnapshot>) { transport.exchange("snapshot", body: nil, completion: completion) }
    public func plan(_ request: PlanRequest, completion: @escaping ServiceCompletion<ResizePlan>) { call("plan", encoding: request, completion: completion) }
    public func start(_ request: StartRequest, completion: @escaping ServiceCompletion<ServiceSnapshot>) { call("start", encoding: request, completion: completion) }
    public func disconnect() { transport.disconnect() }
    public func stop(_ request: StopRequest, completion: @escaping ServiceCompletion<ServiceSnapshot>) { call("stop", encoding: request, completion: completion) }
    public func acknowledge(_ request: AcknowledgeRequest, completion: @escaping ServiceCompletion<ServiceSnapshot>) { call("acknowledge", encoding: request, completion: completion) }
    public func configureMock(_ request: ScenarioRequest, completion: @escaping ServiceCompletion<ServiceSnapshot>) {
        completion(.failure(ResizeError("Mock configuration is not available on a device.")))
    }

    // A snapshot change remounts, changes the snapshot and inspects the disk again,
    // including APFS's minimum query: on nyg's J71 that outlasted the usual 4 s
    // (resize-apfs#28), and the app reported a closed connection while it succeeded.
    public static let snapshotReplySeconds = 120
    public func removeSnapshot(_ request: SnapshotRequest, completion: @escaping ServiceCompletion<ServiceSnapshot>) {
        call("removeSnapshot", encoding: request, replySeconds: Self.snapshotReplySeconds, completion: completion)
    }
    public func takeSnapshot(_ request: SnapshotRequest, completion: @escaping ServiceCompletion<ServiceSnapshot>) {
        call("takeSnapshot", encoding: request, replySeconds: Self.snapshotReplySeconds, completion: completion)
    }
    public func renameSnapshot(_ request: SnapshotRequest, completion: @escaping ServiceCompletion<ServiceSnapshot>) {
        call("renameSnapshot", encoding: request, replySeconds: Self.snapshotReplySeconds, completion: completion)
    }

    private func call<T: Decodable, B: Encodable>(_ method: String, encoding body: B, replySeconds: Int = LocalFrames.replySeconds,
                                                  completion: @escaping ServiceCompletion<T>) {
        let data: Data
        do { data = try JSONEncoder().encode(body) } catch { completion(.failure(error)); return }
        transport.exchange(method, body: data, replySeconds: replySeconds, completion: completion)
    }
}
