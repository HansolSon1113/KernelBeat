import Foundation
import KBProtocol
import Synchronization

/// 유닉스 소켓으로 들어온 요청을 엔진과 저장소에 넘긴다.
public final class Daemon: Sendable {
    private struct Client { var connection: LineConnection; var subscribed = false; var watching = false }

    private let store: Store
    private let engine: Engine
    private let files: FileService
    private let clients: Clients
    private let server: LineServer

    private final class Clients: Sendable {
        let list = Mutex<[Int: Client]>([:])
        let next = Mutex(0)
        func broadcast(_ event: String, _ body: JSONValue) {
            let targets = list.withLock { $0.values.filter(\.subscribed).map(\.connection) }
            targets.forEach { $0.send(WireReply(result: body, event: event)) }
        }
    }

    public init() throws {
        try KBPaths.prepare()
        let clients = Clients()
        self.clients = clients
        store = try Store(path: KBPaths.home.appending(path: "kernelbeat.sqlite").path)
        engine = Engine(store: store, secrets: SecretStore()) { clients.broadcast($0, $1) }
        files = FileService(engine: engine) { clients.broadcast($0, $1) }
        server = try LineServer(path: KBPaths.socket)
    }

    public func start() {
        server.start { [self] connection in
            let id = clients.next.withLock { n in n += 1; return n }
            clients.list.withLock { $0[id] = Client(connection: connection) }
            connection.start { [self] line in
                guard let request = try? JSONDecoder().decode(WireRequest.self, from: line) else { return }
                Task {
                    do {
                        connection.send(WireReply(id: request.id, result: try await handle(request, client: id)))
                    } catch {
                        connection.send(WireReply(id: request.id, error: Endpoint.redactURLs(error.localizedDescription)))
                    }
                }
            } onClose: { [self] in
                let client = clients.list.withLock { $0.removeValue(forKey: id) }
                Task {
                    if client?.watching == true { await engine.watch(-1) }
                    await leaveIfUnused()
                }
            }
        }
        Task { await engine.resume() }
    }

    private func text(_ p: JSONValue, _ key: String) throws -> String {
        guard let value = p[key]?.stringValue, !value.isEmpty else { throw KBError(tr("\(key) is required", "\(key)가 필요합니다")) }
        return value
    }

    /// 연결된 커널도 쓰는 앱도 없으면 뒤에 남아 있을 이유가 없다.
    /// CLI를 잇달아 부를 때마다 다시 뜨지 않도록 잠시 기다렸다가 끝낸다.
    private func leaveIfUnused() async {
        let wait = ProcessInfo.processInfo.environment["KBEAT_IDLE_EXIT"].flatMap(Double.init) ?? 10
        try? await Task.sleep(for: .seconds(wait))
        guard clients.list.withLock({ $0.isEmpty }), await engine.status(fresh: false).link == .disconnected else { return }
        server.stop()
        exit(0)
    }

    private func handle(_ request: WireRequest, client: Int) async throws -> JSONValue {
        let p = request.params
        switch request.method {
        case "status": return try .encode(await engine.status(fresh: p["fresh"]?.boolValue ?? false))
        case "connect":
            guard let url = p["url"]?.stringValue else { throw KBError(tr("url is required", "url이 필요합니다")) }
            try await engine.connect(url: url)
        case "disconnect": await engine.disconnect()
        case "colab.status": return try .encode(await engine.colabStatus())
        case "colab.connect": try await engine.connectColab(id: p["id"]?.stringValue, create: p["create"]?.stringValue)
        case "colab.release": try await engine.releaseColab()
        case "colab.script": try ColabAdapter.writeScript()
        case "run": return try .encode(await engine.run(p.decode(RunRequest.self)))
        case "wait":
            return try .encode(await engine.wait(job: p["job"]?.stringValue, until: p["until"]?.stringValue,
                                                 timeout: p["timeout"]?.doubleValue ?? 300))
        case "control":
            try await engine.control(p["action"]?.stringValue ?? "", job: p["job"]?.stringValue)
        case "query":
            guard let name = p["name"]?.stringValue else { throw KBError(tr("name is required", "name이 필요합니다")) }
            return try .encode(await engine.query(name, args: p["args"]?.objectValue ?? [:], workspace: p["workspace"]?.stringValue))
        case "probes": return try .encode(await engine.probes())
        case "blocks": return try .encode(await engine.blocks(workspace: p["workspace"]?.stringValue))
        case "records": return try .encode(store.records(p.decode(RecordQuery.self)))
        case "series": return try .encode(store.series(p.decode(SeriesQuery.self)))
        case "jobs": return try .encode(store.jobs(limit: p["limit"]?.intValue ?? 100))
        case "fetch":
            guard let ref = p["ref"]?.stringValue else { throw KBError(tr("ref is required", "ref가 필요합니다")) }
            return .string(try await engine.fetch(ref))
        case "files.list": return try .encode(await files.list(p["path"]?.stringValue))
        case "files.delete":
            guard let paths = p["paths"]?.arrayValue?.compactMap(\.stringValue), !paths.isEmpty else { throw KBError(tr("paths is required", "paths가 필요합니다")) }
            try await files.delete(paths)
        case "files.rename": try await files.rename(try text(p, "path"), to: try text(p, "to"))
        case "files.mkdir": try await files.makeFolder(try text(p, "path"))
        case "files.download":
            return try .encode(await files.download(try text(p, "path"), into: try text(p, "folder"), name: p["name"]?.stringValue,
                                                    overwrite: p["overwrite"]?.boolValue ?? false))
        case "files.upload":
            return try .encode(await files.upload(try text(p, "path"), into: try text(p, "folder"), overwrite: p["overwrite"]?.boolValue ?? false))
        case "files.wait": return try .encode(await files.wait(try text(p, "id"), timeout: p["timeout"]?.doubleValue ?? 300))
        case "files.cancel": await files.cancel(try text(p, "id"))
        case "files.clear": await files.clear()
        case "transfers": return try .encode(await files.all())
        case "settings":
            if p["preventSleep"] != nil { try await engine.apply(p.decode(Settings.self)) }
            return try .encode(await engine.currentSettings())
        case "subscribe":
            // watching: 사용자가 화면을 보고 있는지. 조회 주기를 결정한다.
            let watching = p["watching"]?.boolValue ?? false
            let before = clients.list.withLock { list in
                defer { list[client]?.subscribed = true; list[client]?.watching = watching }
                return list[client]?.watching ?? false
            }
            if watching != before { await engine.watch(watching ? 1 : -1) }
            return try .encode(await engine.status(fresh: false))
        case "shutdown":
            Task { try? await Task.sleep(for: .milliseconds(100)); server.stop(); exit(0) }
        default: throw KBError(tr("Unknown request: \(request.method)", "모르는 요청입니다: \(request.method)"))
        }
        return .bool(true)
    }
}
