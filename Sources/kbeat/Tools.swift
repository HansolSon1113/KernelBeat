import Foundation
import KBProtocol

/// MCP 도구와 CLI가 함께 쓰는 동작. 결과는 모두 짧은 텍스트다.
actor Tools {
    private var client: DaemonClient?
    let workspace: String?
    let confined: Bool
    static let budget = 2000

    init(confined: Bool = false) {
        self.confined = confined
        let env = ProcessInfo.processInfo.environment["KBEAT_WORKSPACE"]
        let folder = env ?? FileManager.default.currentDirectoryPath
        workspace = folder == "/" ? nil : folder
    }

    func call(_ method: String, _ params: JSONValue = [:]) async throws -> JSONValue {
        if let client {
            do { return try await client.call(method, params) }
            catch let error as KBError where error.isDisconnect { self.client = nil }
        }
        let fresh = try await DaemonClient.connect()
        client = fresh
        return try await fresh.call(method, params)
    }

    private func records(_ q: RecordQuery) async throws -> [LogRecord] {
        try await call("records", .encode(q)).decode([LogRecord].self)
    }

    func perform(_ tool: String, _ a: [String: JSONValue]) async throws -> String {
        switch tool {
        case "status": return try await status()
        case "run": return try await run(a)
        case "wait":
            let timeout = min(a["timeout"]?.doubleValue ?? 300, 3600)
            var p: [String: JSONValue] = ["timeout": .double(timeout)]
            p["job"] = a["job"]
            p["until"] = a["until"]
            let r = try await call("wait", .object(p)).decode(WaitResult.self)
            let head = ["finished": tr("finished", "끝남"), "matched": tr("condition met", "조건 충족"), "timeout": tr("not finished within \(Report.duration(timeout))", "\(Report.duration(timeout)) 안에 끝나지 않음")][r.reason] ?? r.reason
            return head + "\n" + (try await outcome(r.job))
        case "query":
            guard let name = a["name"]?.stringValue else { throw KBError(tr("name is required", "name이 필요합니다")) }
            var p: [String: JSONValue] = ["name": .string(name), "args": a["args"] ?? [:]]
            p["workspace"] = workspace.map { .string($0) }
            let r = try await call("query", .object(p)).decode(ProbeResult.self)
            return Report.logs(r.records, limit: a["max_chars"]?.intValue ?? Self.budget)
        case "logs":
            let q = RecordQuery(
                types: a["types"]?.arrayValue?.compactMap(\.stringValue) ?? ["log", "error", "text", "phase", "job", "params", "table", "image"],
                job: a["job"]?.stringValue, src: a["src"]?.stringValue, level: a["level"]?.stringValue,
                search: a["search"]?.stringValue, before: a["before"]?.intValue.map(Int64.init),
                limit: min(a["lines"]?.intValue ?? 60, 1000))
            _ = try await call("status", ["fresh": true])
            let text = Report.logs(try await records(q), limit: a["max_chars"]?.intValue ?? Self.budget)
            return text.isEmpty ? tr("No matching logs", "해당하는 로그가 없습니다") : text
        case "metrics":
            _ = try await call("status", ["fresh": true])
            var jobs = a["jobs"]?.arrayValue?.compactMap(\.stringValue)
            if jobs == nil {        // 지정하지 않으면 지표가 있는 가장 최근 작업
                jobs = try await records(RecordQuery(types: ["metric"], limit: 1)).compactMap(\.job)
            }
            let q = SeriesQuery(jobs: jobs, src: a["src"]?.stringValue, key: a["key"]?.stringValue, points: a["points"]?.intValue ?? 12)
            let series = try await call("series", .encode(q)).decode([Series].self)
            return Report.series(series, limit: a["max_chars"]?.intValue ?? Self.budget)
        case "blocks":
            let s = try await call("status", ["fresh": true]).decode(Snapshot.self)
            let list = try await call("blocks", workspace.map { ["workspace": .string($0)] } ?? [:]).decode([BlockStatus].self)
            return Report.blocks(list, probes: s.runtime?.probes ?? [])
        case "files": return try await files(a)
        case "control":
            guard let action = a["action"]?.stringValue else { throw KBError(tr("action is required: cancel, interrupt, restart", "action이 필요합니다: cancel, interrupt, restart")) }
            var p: [String: JSONValue] = ["action": .string(action)]
            p["job"] = a["job"]
            _ = try await call("control", .object(p))
            return ["cancel": tr("Cancel requested", "중단을 요청했습니다"), "restart": tr("Kernel restarted. Blocks rerun automatically on the next run.", "커널을 재시작했습니다. 블록은 다음 run에서 자동으로 다시 실행됩니다."),
                    "interrupt": tr("Interrupt sent to the external cell", "외부 셀에 인터럽트를 보냈습니다")][action] ?? tr("Done", "완료")
        default: throw KBError(tr("Unknown tool: \(tool)", "모르는 도구입니다: \(tool)"))
        }
    }

    private func status() async throws -> String {
        let s = try await call("status", ["fresh": true]).decode(Snapshot.self)
        guard let job = s.runtime?.job else { return Report.status(s, metrics: [], progress: []) }
        return Report.status(s, metrics: try await records(RecordQuery(types: ["metric"], job: job, limit: 100)),
                             progress: try await records(RecordQuery(types: ["progress"], job: job, limit: 20)))
    }

    private func run(_ a: [String: JSONValue]) async throws -> String {
        let request = RunRequest(workspace: workspace, block: a["block"]?.stringValue, code: a["code"]?.stringValue,
                                 command: a["command"]?.stringValue, name: a["name"]?.stringValue, mode: a["mode"]?.stringValue,
                                 params: a["params"]?.objectValue, force: a["force"]?.boolValue)
        let r = try await call("run", .encode(request)).decode(RunResult.self)
        var lines: [String] = []
        if !r.fresh.isEmpty { lines.append(tr("fresh, skipped: \(r.fresh.joined(separator: ", "))", "최신이라 건너뜀: \(r.fresh.joined(separator: ", "))")) }
        if !r.before.isEmpty { lines.append(tr("running first: \(r.before.joined(separator: ", "))", "먼저 실행: \(r.before.joined(separator: ", "))")) }
        guard let job = r.job else { return (lines + [tr("Nothing to run. Use force=true to rerun.", "실행할 것이 없습니다. 다시 실행하려면 force=true")]).joined(separator: "\n") }
        let seconds = min(a["wait"]?.doubleValue ?? 10, 3600)
        let w = try await call("wait", ["job": .string(job), "timeout": .double(seconds)]).decode(WaitResult.self)
        lines.append(try await outcome(w.job))
        if w.reason == "timeout" { lines.append(tr("Still running. To wait for the end: wait(job=\"\(job)\")", "계속 실행 중입니다. 끝까지 기다리려면 wait(job=\"\(job)\")")) }
        return lines.joined(separator: "\n")
    }

    /// 작업의 현재 상태와 마지막 출력.
    private func outcome(_ job: JobInfo?) async throws -> String {
        guard let job else { return "" }
        var lines = [Report.job(job)]
        var show = job.id
        if job.status == "skipped" || job.status == "queued" {
            // 앞선 블록이 실패해 건너뛰었다면 원인이 된 작업의 출력을 보여 준다.
            let jobs = try await call("jobs", ["limit": 30]).decode([JobInfo].self)
            if let cause = jobs.first(where: { $0.id != job.id && ["failed", "cancelled", "running"].contains($0.status) }) {
                lines.append(Report.job(cause))
                show = cause.id
            }
        }
        lines += Report.latest(try await records(RecordQuery(types: ["metric"], job: show, limit: 100)), [])
        let types = ["log", "error", "text", "params", "table", "image", "artifact"]
        let tail = Report.logs(try await records(RecordQuery(types: types, job: show, limit: 40)), limit: 1500)
        if !tail.isEmpty { lines.append(tail) }
        return lines.joined(separator: "\n")
    }
}
