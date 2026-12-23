import CryptoKit
import Foundation
import KBProtocol

/// 커널 하나와의 연결을 책임진다. 주기적으로 `kb.poll()`을 실행해 새 기록을 저장하고 알린다.
public actor Engine {
    public typealias Event = @Sendable (_ name: String, _ body: JSONValue) -> Void

    private let store: Store
    private let secrets: SecretStore
    private var urlSession = Engine.freshSession()
    private let onEvent: Event
    private let colab = ColabAdapter()

    private var snapshot = Snapshot()
    private var settings: Settings
    private var endpoint: Endpoint?
    private var kernelID: String?
    private var socket: KernelSocket?
    private var supervisor: Task<Void, Never>?
    private var generation = 0
    /// 접속이 어느 단계까지 갔는지. 실패 기록에 쓴다.
    private var stage = "start"

    private var boot: String?
    private var cursor = 0
    private var pollTask: Task<Void, Error>?
    private var sleeper: Task<Void, Never>?
    private var inflight = 0
    private var watchers = 0
    private var conditions: [UUID: (condition: Condition, job: String?, matched: Bool)] = [:]
    private var waiters = 0

    private var probeFiles: [String: String] = [:]
    private var probeRuns: [String: Double] = [:]
    private var probeResults: [String: ProbeResult] = [:]
    private var lastSystem = 0.0
    private var activity: NSObjectProtocol?

    static let activeInterval = 2.0, jobInterval = 10.0, idleInterval = 300.0

    public init(store: Store, secrets: SecretStore, onEvent: @escaping Event) {
        self.store = store
        self.secrets = secrets
        self.onEvent = onEvent
        settings = (try? JSONDecoder().decode(Settings.self, from: Data(contentsOf: Settings.file))) ?? Settings()
        snapshot.workspace = try? String(contentsOf: Self.workspaceFile, encoding: .utf8)
    }

    /// 연결마다 새로 만든다. 이전 서버의 로그인 쿠키가 남으면 다른 토큰으로도 통과한다.
    private static func freshSession() -> URLSession { URLSession(configuration: .ephemeral) }

    private static var workspaceFile: URL { KBPaths.home.appending(path: "workspace") }

    // MARK: 연결

    public func resume() {
        if let saved = secrets.load() { start(saved) }
    }

    public func connect(url: String) async throws {
        let endpoint = try Endpoint(pasted: url)
        // 잘못된 주소를 저장하기 전에 한 번 확인한다.
        do { _ = try await JupyterAPI(endpoint: endpoint, session: Self.freshSession()).kernels() }
        catch let error as JupyterAPI.Failure { throw KBError(Self.explain(error, endpoint)) }
        try secrets.save(endpoint)
        start(endpoint)
    }

    public func disconnect() async {
        generation += 1
        supervisor?.cancel()
        sleeper?.cancel()
        await socket?.close()
        socket = nil
        endpoint = nil
        kernelID = nil
        boot = nil
        secrets.clear()
        let workspace = snapshot.workspace
        snapshot = Snapshot()
        snapshot.workspace = workspace
        changed()
    }

    private func start(_ endpoint: Endpoint) {
        generation += 1
        let mine = generation
        supervisor?.cancel()
        sleeper?.cancel()
        let old = socket
        socket = nil
        Task { await old?.close() }
        self.endpoint = endpoint
        urlSession = Self.freshSession()
        kernelID = endpoint.kernelID
        boot = nil
        cursor = 0
        probeFiles = [:]
        probeResults = [:]
        let workspace = snapshot.workspace
        snapshot = Snapshot()
        snapshot.workspace = workspace
        snapshot.provider = endpoint.provider.rawValue
        snapshot.host = endpoint.displayHost
        snapshot.link = .connecting
        changed()
        supervisor = Task { await supervise(mine) }
    }

    private func supervise(_ mine: Int) async {
        var attempt = 0, refused = 0
        while mine == generation, !Task.isCancelled {
            do {
                try await establish(mine)
                attempt = 0
                refused = 0
                while mine == generation { try await cycle() }
            } catch {
                guard mine == generation else { return }
                socket = nil
                if case JupyterAPI.Failure.rejected(let code) = error, [401, 403, 404, 410].contains(code) { refused += 1 }
                if refused >= 3 {
                    snapshot.link = .expired
                    snapshot.message = tr("The session has ended. Connect again with a new URL.", "세션이 끝났습니다. 새 주소로 다시 연결해 주세요.")
                    try? store.markLost(exceptBoot: nil)
                    changed()
                    return
                }
                snapshot.link = attempt == 0 && snapshot.lastPoll == nil ? .connecting : .reconnecting
                if let failure = error as? JupyterAPI.Failure, let endpoint { snapshot.message = Self.explain(failure, endpoint) }
                else if case KernelSocket.Failure.refused(let status, let reason) = error {
                    let detail = status.map { "HTTP \($0)" } ?? endpoint?.redact(reason) ?? reason
                    snapshot.message = tr("The server did not open the kernel channel (\(detail)). Retrying.", "서버가 커널 채널을 열어 주지 않았습니다 (\(detail)). 다시 시도합니다.")
                }
                else { snapshot.message = tr("Connection lost, reconnecting", "연결이 끊겨 다시 접속하는 중입니다") }
                // 화면의 한 줄로 부족할 때 원인을 찾을 수 있게 남긴다. 주소와 토큰은 가린다.
                print("\(Date().ISO8601Format()) connect attempt \(attempt + 1) failed at \(stage): \(endpoint?.redact("\(error)") ?? Endpoint.redactURLs("\(error)"))")
                changed()
                try? await Task.sleep(for: .seconds(min(60, pow(2, Double(attempt)) * 0.5)))
                attempt += 1
            }
        }
    }

    private static func explain(_ failure: JupyterAPI.Failure, _ endpoint: Endpoint) -> String {
        switch failure {
        case .rejected(let code) where [401, 403].contains(code): tr("Access denied (\(code)). The token in the URL may have expired.", "접속이 거부되었습니다 (\(code)). 주소의 토큰이 만료되었을 수 있습니다.")
        case .rejected(404): tr("No kernel found on the server (404). Check that the session is running.", "서버에서 커널을 찾을 수 없습니다 (404). 세션이 켜져 있는지 확인해 주세요.")
        case .rejected(let code): tr("The server returned an error (\(code))", "서버가 오류를 돌려주었습니다 (\(code))")
        case .unreachable(let reason): endpoint.redact(reason)
        }
    }

    /// Colab 토큰은 약 1시간이면 만료된다. 이미 열린 연결은 유지되므로 새로 접속할 때만 갱신하면 된다.
    private func renew() async throws {
        guard let current = endpoint, let id = current.runtime, let expires = current.expires,
              expires.timeIntervalSinceNow < 300 else { return }
        do {
            guard let found = try await colab.list().first(where: { $0.id == id }) else { throw JupyterAPI.Failure.rejected(404) }
            guard endpoint == current else { return }
            endpoint = try found.endpoint()
            try? secrets.save(endpoint!)
        } catch let failure as ColabAdapter.Failure { throw JupyterAPI.Failure.unreachable(Self.explain(failure).message) }
        catch let failure as KBError { throw JupyterAPI.Failure.unreachable(failure.message) }
    }

    private static func explain(_ failure: ColabAdapter.Failure) -> KBError {
        switch failure {
        case .notInstalled: KBError(tr("Colab support is not set up. Run `kbeat colab setup` in a terminal.", "Colab 지원이 설치되지 않았습니다. 터미널에서 `kbeat colab setup`을 실행해 주세요."))
        case .needsLogin: KBError(tr("Sign in to Colab: run `kbeat colab login` in a terminal.", "Colab 로그인이 필요합니다. 터미널에서 `kbeat colab login`을 실행해 주세요."))
        }
    }

    public func colabStatus() async throws -> ColabStatus {
        do { return ColabStatus(state: "ready", runtimes: try await colab.list().map { ColabRuntime(id: $0.id, accelerator: $0.accelerator) }) }
        catch ColabAdapter.Failure.notInstalled { return ColabStatus(state: "setup") }
        catch ColabAdapter.Failure.needsLogin { return ColabStatus(state: "login") }
    }

    /// 열려 있는 런타임에 붙는다. `create`를 주면 새 런타임을 만들며, 이때부터 컴퓨팅 단위가 소모된다.
    public func connectColab(id: String?, create accelerator: String?) async throws {
        do {
            let runtime: ColabAdapter.Runtime
            if let accelerator { runtime = try await colab.create(accelerator) }
            else {
                let all = try await colab.list()
                guard let found = id == nil ? (all.count == 1 ? all.first : nil) : all.first(where: { $0.id == id }) else {
                    throw KBError(all.isEmpty ? tr("No Colab runtime is open", "열려 있는 Colab 런타임이 없습니다")
                        : tr("Choose which Colab runtime to connect", "연결할 Colab 런타임을 골라 주세요"))
                }
                runtime = found
            }
            let endpoint = try runtime.endpoint()
            try secrets.save(endpoint)
            start(endpoint)
        } catch let failure as ColabAdapter.Failure { throw Self.explain(failure) }
    }

    /// 지금 연결된 Colab 런타임을 반납한다.
    public func releaseColab() async throws {
        guard let id = endpoint?.runtime else { throw KBError(tr("Not connected to Colab", "Colab에 연결되어 있지 않습니다")) }
        do { try await colab.stop(id) } catch let failure as ColabAdapter.Failure { throw Self.explain(failure) }
        await disconnect()
    }

    private func establish(_ mine: Int) async throws {
        stage = "token"
        try await renew()
        guard mine == generation else { return }
        guard let endpoint else { throw KernelSocket.Failure.closed }
        let api = JupyterAPI(endpoint: endpoint, session: urlSession)
        stage = "kernel list"
        let kernels = try await api.kernels()
        stage = "kernel choice (\(kernels.count) running)"
        let kernel = if let same = kernels.first(where: { $0.id == kernelID }) { same }
            else if let recent = kernels.max(by: { ($0.last_activity ?? "") < ($1.last_activity ?? "") }) { recent }
            else { try await api.create() }
        guard mine == generation else { return }
        kernelID = kernel.id
        let session = UUID().uuidString
        let socket = KernelSocket(request: endpoint.channels(kernel: kernel.id, session: session), session: session,
                                  using: urlSession) { [weak self] in Task { await self?.sleeper?.cancel() } }
        stage = "channel"
        try await socket.open()
        stage = "online"
        guard mine == generation else { await socket.close(); return }
        self.socket = socket
        snapshot.link = .online
        snapshot.message = nil
        changed()
    }

    // MARK: 조회

    private func cycle() async throws {
        do {
            try await pollOnce()
            await runDueProbes()
        } catch KernelSocket.Failure.raised(let name, let message) {
            snapshot.message = tr("Poll failed: \(name): \(message)", "조회 실패: \(name): \(message)")
            changed()
        } catch let failure as Frame.Failure {
            snapshot.message = tr("Could not read the poll response (\(failure))", "조회 응답을 읽지 못했습니다 (\(failure))")
            changed()
        }
        if let limit = settings.idleStopMinutes, let since = snapshot.idleSince,
           Date().timeIntervalSince1970 - since > Double(limit) * 60 {
            snapshot.message = tr("Idle for over \(limit) min, polling stopped. The session may end soon.", "유휴 시간이 \(limit)분을 넘어 조회를 멈췄습니다. 세션이 곧 종료될 수 있습니다.")
            changed()
            await nap(86400)
        } else {
            await nap(interval)
        }
    }

    private var interval: Double {
        if watchers > 0 || waiters > 0 { return Self.activeInterval }
        return snapshot.idleSince == nil ? Self.jobInterval : Self.idleInterval
    }

    private func nap(_ seconds: Double) async {
        let task = Task { _ = try? await Task.sleep(for: .seconds(seconds)) }
        sleeper = task
        await task.value
    }

    /// 겹치는 조회 요청은 진행 중인 조회 하나로 합친다. 커널의 대기열에 조회가 쌓이지 않는다.
    private func pollOnce() async throws {
        if let pollTask { return try await pollTask.value }
        let task = Task { try await poll() }
        pollTask = task
        defer { pollTask = nil }
        try await task.value
    }

    private func poll() async throws {
        let started = Date()
        while true {
            // 처음에는 기록 없이 상태만 받아 어느 부팅의 어디까지 저장했는지 확인한다.
            let frame = try await execute(RuntimeCode.poll(cursor: boot == nil ? 1 << 50 : cursor, boot: boot))
            guard let state = frame.state else { throw Frame.Failure.corrupt }
            if boot == nil {
                boot = state.boot
                cursor = try store.lastSeq(boot: state.boot)
                try store.markLost(exceptBoot: state.boot)
                if cursor < state.seq { continue }
            } else {
                try ingest(frame.records ?? [], boot: boot!)
                cursor = max(cursor, frame.to ?? cursor)
                if frame.more == true { continue }
                if boot != state.boot {         // 재시작 전 기록을 모두 읽었으니 새 부팅으로 넘어간다
                    try store.markLost(exceptBoot: state.boot)
                    boot = state.boot
                    cursor = try store.lastSeq(boot: state.boot)
                    probeFiles = [:]
                    if cursor < state.seq { continue }
                }
            }
            try store.update(state.jobs, boot: state.boot)
            let now = Date().timeIntervalSince1970
            snapshot.runtime = state
            snapshot.lastPoll = now
            snapshot.latency = Date().timeIntervalSince(started)
            snapshot.message = state.full ? tr("The kernel journal is full; new logs are not recorded", "커널의 기록 저장소가 가득 차 새 로그가 남지 않습니다") : nil
            snapshot.idleSince = state.job == nil && state.queued == 0 ? snapshot.idleSince ?? now : nil
            recordSystem(state.system, now)
            changed()
            return
        }
    }

    private func ingest(_ records: [LogRecord], boot: String) throws {
        let added = try store.insert(records, boot: boot)
        guard !added.isEmpty else { return }
        for (id, entry) in conditions where !entry.matched {
            if added.contains(where: { (entry.job == nil || $0.job == entry.job) && entry.condition.matches($0) }) {
                conditions[id]?.matched = true
            }
        }
        if let body = try? JSONValue.encode(added) { onEvent("records", body) }
        let images = added.filter { $0.type == "image" }.compactMap { $0.data["ref"]?.stringValue }
        if !images.isEmpty {                    // 세션이 끝나면 사라지므로 바로 받아 둔다
            Task { for ref in images { _ = try? await fetch(ref) } }
        }
    }

    private func recordSystem(_ system: JSONValue, _ now: Double) {
        guard now - lastSystem >= 9 else { return }
        lastSystem = now
        var values: [String: Double] = [:]
        for key in ["ram_used_mb", "load"] { values[key] = system[key]?.doubleValue }
        for gpu in system["gpus"]?.arrayValue ?? [] {
            let index = gpu["index"]?.display ?? "0"
            values["gpu\(index)/util"] = gpu["util"]?.doubleValue
            values["gpu\(index)/mem_mb"] = gpu["mem_used_mb"]?.doubleValue
        }
        try? store.addSystem(values, ts: now)
    }

    /// 코드를 실행하고 응답 하나를 받는다. 런타임이 없으면 주입한 뒤 다시 실행한다.
    private func execute(_ code: String) async throws -> Frame {
        try Frame.parse(await raw(code))
    }

    private func raw(_ code: String) async throws -> String {
        guard let socket else { throw KernelSocket.Failure.closed }
        inflight += 1
        if inflight == 1 {
            snapshot.pendingSince = Date().timeIntervalSince1970
            Task { try? await Task.sleep(for: .seconds(7)); if self.snapshot.isBlocked { self.changed() } }
        }
        defer {
            inflight -= 1
            if inflight == 0 { snapshot.pendingSince = nil }
        }
        do {
            return try await socket.execute(code)
        } catch KernelSocket.Failure.raised(let name, let message)
            where (name == "ModuleNotFoundError" || name == "ImportError") && message.contains("'kb'") {
            _ = try await socket.execute(RuntimeCode.install)
            return try await socket.execute(code)
        }
    }

    /// 여러 번 실행해도 안전한 요청을 연결이 잠시 끊겨도 끝까지 보낸다.
    private func reliably(_ code: String) async throws -> Frame {
        let deadline = Date().addingTimeInterval(60)
        while true {
            do { return try await execute(code) }
            catch KernelSocket.Failure.closed {
                guard Date() < deadline, snapshot.link != .disconnected, snapshot.link != .expired else {
                    throw KBError(snapshot.link == .disconnected ? tr("No kernel connected", "연결된 커널이 없습니다") : snapshot.message ?? tr("Not connected to a kernel", "커널에 연결되어 있지 않습니다"))
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            catch KernelSocket.Failure.raised(let name, let message) { throw KBError("\(name): \(message)") }
            catch is Frame.Failure { throw KBError(tr("Could not read the kernel response", "커널의 응답을 읽지 못했습니다")) }
        }
    }

    // MARK: 파일 서비스가 쓰는 통로

    /// `reliably`와 같지만 응답이 버려진 경우(`Frame.Failure`)를 그대로 알려 다시 요청할 수 있게 한다.
    func call(_ code: String) async throws -> Frame {
        do { return try await execute(code) }
        catch let failure as Frame.Failure { throw failure }
        catch { return try await reliably(code) }
    }

    func bootID() -> String? { boot }

    func http() async -> (Endpoint, URLSession)? {
        try? await renew()
        return endpoint.map { ($0, urlSession) }
    }

    // MARK: 요청

    public func status(fresh: Bool) async -> Snapshot {
        if fresh, snapshot.link == .online {
            // 커널이 다른 셀로 막혀 있으면 기다리지 않고 마지막 상태를 돌려준다.
            await withTaskGroup(of: Void.self) { group in
                let poll = Task { try? await self.pollOnce() }
                let done = AsyncStream<Void> { c in Task { await poll.value; c.finish() } }
                group.addTask { for await _ in done {} }
                group.addTask { try? await Task.sleep(for: .seconds(8)) }
                await group.next()
                group.cancelAll()
            }
        }
        return snapshot
    }

    public func run(_ request: RunRequest) async throws -> RunResult {
        let kinds = [request.block, request.code, request.command].compactMap { $0 }
        guard kinds.count == 1 else { throw KBError(tr("Give exactly one of block, code, command", "block, code, command 중 하나만 지정해 주세요")) }
        guard snapshot.link != .disconnected else { throw KBError(tr("No kernel connected. Connect first in the app or with `kbeat connect`.", "연결된 커널이 없습니다. 앱이나 `kbeat connect`로 먼저 연결해 주세요.")) }
        if let workspace = request.workspace { remember(workspace) }
        if let mode = request.mode, mode != "thread", mode != "process" { throw KBError(tr("mode must be thread or process", "mode는 thread 또는 process여야 합니다")) }

        var specs: [JSONValue] = [], before: [String] = [], fresh: [String] = [], target: String?
        if let name = request.block {
            guard let workspace = snapshot.workspace else { throw KBError(tr("No workspace folder set", "작업 폴더가 정해지지 않았습니다")) }
            let set = BlockSet(workspace: URL(filePath: workspace))
            let chain = try set.chain(name)
            let overrides = request.params ?? [:]
            for key in overrides.keys where !chain.contains(where: { $0.params[key] != nil }) {
                throw KBError(tr("\(name) and the blocks it needs have no parameter '\(key)'", "\(name)과 상위 블록에 '\(key)' 파라미터가 없습니다"))
            }
            let hashes = set.hashes(chain, overrides: overrides)
            _ = try await reliablyPoll()
            let active = snapshot.runtime?.jobs.first { job in job.isActive && chain.contains { $0.name == job.block } }
            if let active { throw KBError(tr("Block \(active.title) is already running (\(active.id)). Wait for it to finish or cancel it.", "\(active.title) 블록이 이미 실행 중입니다 (\(active.id)). 끝난 뒤 다시 실행하거나 중단해 주세요.")) }
            var done = BlockSet.fresh(chain, hashes: hashes, runs: snapshot.runtime?.blocks ?? [:])
            if request.force == true { done.remove(name) }
            fresh = chain.map(\.name).filter(done.contains)
            for block in chain where !done.contains(block.name) {
                let params = block.params.merging(overrides.filter { block.params[$0.key] != nil }) { $1 }
                let id = try store.addJob(name: block.name, block: block.name, mode: block.mode, code: block.source)
                specs.append([
                    "id": .string(id), "name": .string(block.name), "block": .string(block.name), "code": .string(block.source),
                    "mode": .string(block.mode), "params": .object(params), "hash": .string(hashes[block.name] ?? ""),
                    "needs": .array(block.needs.map { .string($0) }), "provides": .array(block.provides.map { .string($0) }),
                ])
                if block.name == name { target = id } else { before.append(block.name) }
            }
        } else {
            let mode = request.command != nil ? "process" : request.mode ?? "thread"
            let name = request.name ?? (request.command != nil ? "command" : "inline")
            let id = try store.addJob(name: name, block: nil, mode: mode, code: request.code ?? request.command ?? "")
            var spec: [String: JSONValue] = ["id": .string(id), "name": .string(name), "mode": .string(mode),
                                             "params": .object(request.params ?? [:])]
            if let command = request.command { spec["command"] = .string(command) } else { spec["code"] = .string(request.code!) }
            specs = [.object(spec)]
            target = id
        }
        if !specs.isEmpty {
            _ = try await reliably(RuntimeCode.submit(specs))
            sleeper?.cancel()
            _ = try? await reliablyPoll()
        }
        return RunResult(job: target, before: before, fresh: fresh)
    }

    private func reliablyPoll() async throws {
        let deadline = Date().addingTimeInterval(60)
        while true {
            do { return try await pollOnce() }
            catch KernelSocket.Failure.closed where Date() < deadline && snapshot.link != .expired {
                try await Task.sleep(for: .milliseconds(300))
            }
            catch KernelSocket.Failure.closed { throw KBError(snapshot.message ?? tr("Not connected to a kernel", "커널에 연결되어 있지 않습니다")) }
            catch KernelSocket.Failure.raised(let name, let message) { throw KBError("\(name): \(message)") }
        }
    }

    public func wait(job: String?, until: String?, timeout: Double) async throws -> WaitResult {
        let job = try job ?? snapshot.runtime?.job ?? store.jobs(limit: 1).first?.id
        let condition = try until.map { try Condition($0) }
        let id = UUID()
        waiters += 1
        if let condition {
            // 이미 조건을 넘긴 상태면 기다리지 않는다.
            let latest = try store.records(RecordQuery(types: ["metric"], job: job, limit: 50))
            conditions[id] = (condition, job, latest.last(where: { $0.data[condition.key] != nil || condition.key == "step" })
                .map(condition.matches) ?? false)
        }
        defer { waiters -= 1; conditions[id] = nil }
        sleeper?.cancel()
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let info = try job.flatMap { try store.job($0) }
            if conditions[id]?.matched == true { return WaitResult(reason: "matched", job: info) }
            if let info, !info.isActive { return WaitResult(reason: "finished", job: info) }
            if info == nil && condition == nil { throw KBError(tr("No job to wait for", "기다릴 작업이 없습니다")) }
            if snapshot.link == .expired || snapshot.link == .disconnected { throw KBError(snapshot.message ?? tr("Not connected to a kernel", "커널에 연결되어 있지 않습니다")) }
            if Date() >= deadline { return WaitResult(reason: "timeout", job: info) }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    public func control(_ action: String, job: String?) async throws {
        switch action {
        case "cancel":
            let frame = try await reliably(RuntimeCode.cancel(job))
            if frame.value?.boolValue != true { throw KBError(tr("No job to cancel", "중단할 작업이 없습니다")) }
            sleeper?.cancel()
        case "restart", "interrupt":
            try? await renew()
            guard let endpoint, let kernelID else { throw KBError(tr("No kernel connected", "연결된 커널이 없습니다")) }
            let api = JupyterAPI(endpoint: endpoint, session: urlSession)
            do {
                if action == "interrupt" { try await api.interrupt(kernelID); return }
                try await api.restart(kernelID)
            } catch JupyterAPI.Failure.rejected(let code) {
                if action == "restart" { snapshot.canRestart = false; changed() }
                throw KBError(tr("This server does not allow remote \(action) (\(code))", "이 서버는 원격 \(action == "restart" ? "재시작" : "인터럽트")을 허용하지 않습니다 (\(code))"))
            } catch let failure as JupyterAPI.Failure { throw KBError(Self.explain(failure, endpoint)) }
            await socket?.close()               // 새로 접속하면서 런타임을 다시 주입한다
        default: throw KBError(tr("Unknown action: \(action)", "모르는 동작입니다: \(action)"))
        }
    }

    // MARK: 블록과 프로브

    public func blocks(workspace: String?) -> [BlockStatus] {
        if let workspace { remember(workspace) }
        guard let folder = snapshot.workspace else { return [] }
        let set = BlockSet(workspace: URL(filePath: folder))
        let runs = snapshot.runtime?.blocks ?? [:]
        var out = set.blocks.values.map { block -> BlockStatus in
            var status = BlockStatus(state: "new", name: block.name, desc: block.desc, needs: block.needs,
                                     params: block.params, mode: block.mode)
            do {
                let chain = try set.chain(block.name)
                let fresh = BlockSet.fresh(chain, hashes: set.hashes(chain), runs: runs)
                if fresh.contains(block.name) { status.state = "fresh" } else if runs[block.name] != nil { status.state = "stale" }
                if let run = runs[block.name] {
                    if !run.missing.isEmpty { status.note = tr("missing variables: ", "사라진 변수: ") + run.missing.joined(separator: ", ") }
                    else if !run.changed.isEmpty { status.note = tr("changed variables: ", "바뀐 변수: ") + run.changed.joined(separator: ", ") }
                }
            } catch { status.state = "broken"; status.note = error.localizedDescription }
            return status
        }
        out += set.broken.map { BlockStatus(state: "broken", name: $0.key, desc: "", needs: [], params: [:], mode: "thread", note: $0.value) }
        return out.sorted { $0.name < $1.name }
    }

    private func remember(_ workspace: String) {
        guard workspace != snapshot.workspace else { return }
        snapshot.workspace = workspace
        try? workspace.write(to: Self.workspaceFile, atomically: true, encoding: .utf8)
        changed()
    }

    public func query(_ name: String, args: [String: JSONValue], workspace: String?) async throws -> ProbeResult {
        if let workspace { remember(workspace) }
        try await syncProbes()
        let frame = try await reliably(RuntimeCode.query(name, args))
        let result = ProbeResult(name: name, ts: Date().timeIntervalSince1970, records: frame.records ?? [])
        if args.isEmpty { publish(result) }
        return result
    }

    private func publish(_ result: ProbeResult) {
        probeResults[result.name] = result
        if let body = try? JSONValue.encode(result) { onEvent("probe", body) }
    }

    public func probes() -> [ProbeResult] { probeResults.values.sorted { $0.name < $1.name } }

    /// `probes/*.py`를 커널에 등록한다. 내용이 바뀐 파일만 다시 보낸다.
    private func syncProbes() async throws {
        guard let workspace = snapshot.workspace, snapshot.link == .online else { return }
        let folder = URL(filePath: workspace).appending(path: "probes")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files.sorted(by: { $0.path < $1.path }) where file.pathExtension == "py" {
            guard let source = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let hash = SHA256.hash(data: Data(source.utf8)).description
            guard probeFiles[file.path] != hash else { continue }
            do { _ = try await raw("import kb\n" + source) }
            catch KernelSocket.Failure.raised(let name, let message) {
                throw KBError(tr("Could not register probes/\(file.lastPathComponent): \(name): \(message)", "probes/\(file.lastPathComponent) 등록 실패: \(name): \(message)"))
            } catch { throw KBError(tr("Not connected to a kernel", "커널에 연결되어 있지 않습니다")) }
            probeFiles[file.path] = hash
        }
    }

    private func runDueProbes() async {
        guard watchers > 0 else { return }
        do { try await syncProbes() } catch { snapshot.message = error.localizedDescription; changed() }
        let now = Date().timeIntervalSince1970
        for probe in snapshot.runtime?.probes ?? [] {
            guard let every = probe.every, now - (probeRuns[probe.name] ?? 0) >= every else { continue }
            probeRuns[probe.name] = now
            if let frame = try? await execute(RuntimeCode.query(probe.name, [:])) {
                publish(ProbeResult(name: probe.name, ts: now, records: frame.records ?? []))
            }
        }
    }

    /// 첨부 파일을 로컬에 받아 경로를 돌려준다.
    public func fetch(_ ref: String) async throws -> String {
        let name = URL(filePath: ref).lastPathComponent
        let folder = KBPaths.home.appending(path: "files")
        let file = folder.appending(path: name)
        if FileManager.default.fileExists(atPath: file.path) { return file.path }
        var data = Data()
        var misses = 0
        while true {
            let frame: Frame
            do { frame = try await call(RuntimeCode.fetch(name, offset: data.count)) }
            catch is Frame.Failure where misses < 5 {       // 출력 속도 제한에 걸려 버려진 응답
                misses += 1
                try await Task.sleep(for: .seconds(3))
                continue
            }
            guard let chunk = frame.base64.flatMap({ Data(base64Encoded: $0) }), let size = frame.size else {
                throw KBError(tr("Could not download file: \(name)", "파일을 받지 못했습니다: \(name)"))
            }
            data += chunk
            if data.count >= size || chunk.isEmpty { break }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return file.path
    }

    // MARK: 설정과 알림

    public func watch(_ delta: Int) {
        watchers += delta
        if delta > 0 { sleeper?.cancel() }
    }

    public func currentSettings() -> Settings { settings }

    public func apply(_ new: Settings) throws {
        settings = new
        Language.current = new.language
        try JSONEncoder().encode(new).write(to: Settings.file, options: .atomic)
        sleeper?.cancel()
        if let body = try? JSONValue.encode(new) { onEvent("settings", body) }
        changed()
    }

    private func changed() {
        let awake = settings.preventSleep && [.online, .reconnecting].contains(snapshot.link)
        if awake, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled, reason: "Keep the kernel session alive")
        } else if !awake, let current = activity {
            ProcessInfo.processInfo.endActivity(current)
            activity = nil
        }
        if let body = try? JSONValue.encode(snapshot) { onEvent("snapshot", body) }
    }
}
