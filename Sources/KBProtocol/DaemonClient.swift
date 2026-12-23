import Foundation
import Synchronization

/// 앱과 CLI가 함께 쓰는 데몬 클라이언트. 데몬이 꺼져 있으면 시작한다.
public final class DaemonClient: Sendable {
    private struct State {
        var next = 1
        var pending: [Int: CheckedContinuation<JSONValue, Error>] = [:]
        var closed = false
    }

    private let connection: LineConnection
    private let state = Mutex(State())
    /// 데몬이 먼저 보내는 이벤트. 연결이 끊기면 끝난다.
    public let events: AsyncStream<WireReply>

    private init(connection: LineConnection) {
        self.connection = connection
        let (stream, continuation) = AsyncStream.makeStream(of: WireReply.self)
        events = stream
        connection.start { [weak self] line in
            guard let reply = try? JSONDecoder().decode(WireReply.self, from: line) else { return }
            guard let id = reply.id else { continuation.yield(reply); return }
            let waiter = self?.state.withLock { $0.pending.removeValue(forKey: id) }
            if let error = reply.error { waiter?.resume(throwing: KBError(error)) }
            else { waiter?.resume(returning: reply.result ?? .null) }
        } onClose: { [weak self] in
            continuation.finish()
            let waiters = self?.state.withLock { s in
                s.closed = true
                defer { s.pending = [:] }
                return Array(s.pending.values)
            }
            waiters?.forEach { $0.resume(throwing: KBError(tr("Lost connection to the daemon", "데몬과의 연결이 끊겼습니다"), isDisconnect: true)) }
        }
    }

    deinit { connection.close() }

    public func close() { connection.close() }

    public static func connect(launch: Bool = true) async throws -> DaemonClient {
        if let connection = try? LineConnection.connect(path: KBPaths.socket) { return DaemonClient(connection: connection) }
        guard launch else { throw KBError(tr("The daemon is not running", "데몬이 실행 중이 아닙니다")) }
        try launchDaemon()
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(100))
            if let connection = try? LineConnection.connect(path: KBPaths.socket) {
                return DaemonClient(connection: connection)
            }
        }
        throw KBError(tr("Could not start the daemon. Log: \(KBPaths.home.path)/kbeatd.log", "데몬을 시작하지 못했습니다. 로그: \(KBPaths.home.path)/kbeatd.log"))
    }

    private static func launchDaemon() throws {
        var candidates: [URL] = []
        if let custom = ProcessInfo.processInfo.environment["KBEAT_DAEMON"] { candidates.append(URL(filePath: custom)) }
        if let own = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            candidates.append(own.deletingLastPathComponent().appending(path: "kbeatd"))
        }
        candidates.append(Bundle.main.bundleURL.appending(path: "Contents/Helpers/kbeatd"))
        guard let url = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw KBError(tr("Cannot find the kbeatd executable", "kbeatd 실행 파일을 찾을 수 없습니다"))
        }
        try KBPaths.prepare()
        let log = KBPaths.home.appending(path: "kbeatd.log")
        if !FileManager.default.fileExists(atPath: log.path) {
            FileManager.default.createFile(atPath: log.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: log)
        try handle.seekToEnd()
        let process = Process()
        process.executableURL = url
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
    }

    @discardableResult
    public func call(_ method: String, _ params: JSONValue = .object([:])) async throws -> JSONValue {
        try await withCheckedThrowingContinuation { continuation in
            let id: Int? = state.withLock { s in
                guard !s.closed else { return nil }
                defer { s.next += 1 }
                s.pending[s.next] = continuation
                return s.next
            }
            guard let id else { continuation.resume(throwing: KBError(tr("Lost connection to the daemon", "데몬과의 연결이 끊겼습니다"), isDisconnect: true)); return }
            connection.send(WireRequest(id: id, method: method, params: params))
        }
    }

    public func call<T: Decodable>(_ method: String, _ params: some Encodable, as type: T.Type) async throws -> T {
        try await call(method, JSONValue.encode(params)).decode(type)
    }
}
