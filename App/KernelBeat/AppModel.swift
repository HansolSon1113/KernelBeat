import AppKit
import KBProtocol
import SwiftUI
import UserNotifications

enum Page: Int, CaseIterable {
    case metrics, logs, results, images, files
    var title: String {
        switch self {
        case .metrics: tr("Metrics", "지표")
        case .logs: tr("Logs", "로그")
        case .results: tr("Results", "결과")
        case .images: tr("Images", "이미지")
        case .files: tr("Files", "파일")
        }
    }
}

/// 데몬이 보내는 이벤트를 받아 화면 상태로 유지한다.
@Observable
final class AppModel {
    private(set) var snapshot = Snapshot()
    private(set) var jobs: [JobInfo] = []
    private(set) var blocks: [BlockStatus] = []
    private(set) var series: [Series] = []
    private(set) var logs: [LogRecord] = []
    private(set) var results: [LogRecord] = []
    private(set) var images: [LogRecord] = []
    private(set) var probes: [ProbeResult] = []
    private(set) var progress: [String: LogRecord] = [:]
    private(set) var settings = KBProtocol.Settings()
    private(set) var ready = false
    let files = FilesModel()
    var failure: String?
    var connecting = false

    var page = Page.metrics
    /// 비어 있으면 가장 최근 작업을 따라간다.
    private(set) var picked: [String] = []
    var search = "" { didSet { if search != oldValue { reloadLogs(delay: true) } } }
    var errorsOnly = false { didSet { reloadLogs() } }
    var smoothing = 0.0
    var logScale = false
    var focus: String?

    private var client: DaemonClient?
    private var slots: [String: Int] = [:]
    private var watching = true
    private var seriesTask: Task<Void, Never>?
    private var logTask: Task<Void, Never>?
    private var announced: Set<String>?

    // MARK: 연결

    func run() async {
        while !Task.isCancelled {
            do {
                let client = try await DaemonClient.connect()
                self.client = client
                try await reload()
                failure = nil
                ready = true
                for await event in client.events { handle(event) }
            } catch { failure = error.localizedDescription }
            client = nil
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private func reload() async throws {
        guard let client else { return }
        settings = try await client.call("settings").decode(KBProtocol.Settings.self)
        Language.current = settings.language
        snapshot = try await client.call("subscribe", ["watching": .bool(watching)]).decode(Snapshot.self)
        jobs = try await client.call("jobs", ["limit": 40]).decode([JobInfo].self)
        files.client = { [weak self] in self?.client }
        files.receive(try await client.call("transfers").decode([Transfer].self))
        probes = try await client.call("probes").decode([ProbeResult].self)
        blocks = try await client.call("blocks").decode([BlockStatus].self)
        refreshShown()
    }

    func setWatching(_ value: Bool) {
        guard value != watching else { return }
        watching = value
        Task { try? await client?.call("subscribe", ["watching": .bool(value)]) }
    }

    private func handle(_ event: WireReply) {
        guard let body = event.result else { return }
        switch event.event {
        case "snapshot":
            guard let new = try? body.decode(Snapshot.self) else { return }
            let old = snapshot
            snapshot = new
            if old.runtime?.jobs != new.runtime?.jobs { refreshJobs() }
            if old.runtime?.blocks != new.runtime?.blocks || old.workspace != new.workspace { refreshBlocks() }
        case "transfers":
            guard let new = try? body.decode([Transfer].self) else { return }
            files.receive(new)
        case "settings":
            guard let new = try? body.decode(KBProtocol.Settings.self) else { return }
            Language.current = new.language
            settings = new
        case "records":
            guard let new = try? body.decode([LogRecord].self) else { return }
            receive(new)
        case "probe":
            guard let new = try? body.decode(ProbeResult.self) else { return }
            probes.removeAll { $0.name == new.name }
            probes.append(new)
            probes.sort { $0.name < $1.name }
        default: break
        }
    }

    private func receive(_ new: [LogRecord]) {
        for record in new where record.type == "progress" { progress[record.job ?? ""] = record }
        let shown = Set(shownJobs)
        let mine = new.filter { shown.contains($0.job ?? "") }
        if mine.contains(where: { $0.type == "metric" }) { refreshSeries() }
        if search.isEmpty {
            logs += mine.filter { Self.logTypes.contains($0.type) && (!errorsOnly || $0.type == "error" || $0.level == "error") }
            if logs.count > 6000 { logs.removeFirst(logs.count - 5000) }
        }
        results += mine.filter { Self.resultTypes.contains($0.type) }
        images += mine.filter { $0.type == "image" }
    }

    // MARK: 표시할 작업

    private static let logTypes = ["log", "error", "phase", "job", "text"]
    private static let resultTypes = ["table", "params", "text", "artifact"]

    var shownJobs: [String] { picked.isEmpty ? Array(jobs.prefix(1).map(\.id)) : picked }

    func pick(_ id: String, adding: Bool) {
        if adding {
            var next = shownJobs
            if let i = next.firstIndex(of: id) { if next.count > 1 { next.remove(at: i) } } else { next.append(id) }
            picked = next
        } else {
            picked = id == jobs.first?.id ? [] : [id]
        }
        refreshShown()
    }

    private func refreshShown() {
        reloadLogs()
        refreshSeries()
        let ids = shownJobs
        Task {
            var found: [LogRecord] = [], pictures: [LogRecord] = []
            for id in ids {
                found += await records(RecordQuery(types: Self.resultTypes, job: id, limit: 200))
                pictures += await records(RecordQuery(types: ["image"], job: id, limit: 100))
                if let bar = await records(RecordQuery(types: ["progress"], job: id, limit: 1)).last { progress[id] = bar }
            }
            guard ids == shownJobs else { return }
            results = found
            images = pictures
        }
    }

    private func records(_ query: RecordQuery) async -> [LogRecord] {
        guard let client else { return [] }
        return (try? await client.call("records", query, as: [LogRecord].self)) ?? []
    }

    private func refreshJobs() {
        Task {
            guard let client, let new = try? await client.call("jobs", ["limit": 40]).decode([JobInfo].self) else { return }
            let before = shownJobs
            jobs = new
            announce()
            if before != shownJobs { refreshShown() }
        }
    }

    private func refreshBlocks() {
        Task {
            guard let client, let new = try? await client.call("blocks").decode([BlockStatus].self) else { return }
            blocks = new
        }
    }

    /// 새 점이 몰려와도 0.4초에 한 번만 다시 읽는다.
    private func refreshSeries() {
        guard seriesTask == nil else { return }
        seriesTask = Task {
            let ids = shownJobs
            if let client, let new = try? await client.call("series", SeriesQuery(jobs: ids, points: 1200), as: [Series].self),
               ids == shownJobs { series = new }
            try? await Task.sleep(for: .milliseconds(400))
            seriesTask = nil
            if ids != shownJobs { refreshSeries() }
        }
    }

    func reloadLogs(delay: Bool = false) {
        logTask?.cancel()
        logTask = Task {
            if delay { try? await Task.sleep(for: .milliseconds(200)) }
            guard !Task.isCancelled else { return }
            let new = await fetchLogs(before: nil)
            if !Task.isCancelled { logs = new }
        }
    }

    func loadEarlier() async {
        guard let first = logs.first?.id else { return }
        let older = await fetchLogs(before: first)
        if logs.first?.id == first { logs = older + logs }
    }

    private func fetchLogs(before: Int64?) async -> [LogRecord] {
        var out: [LogRecord] = []
        for id in shownJobs {
            out += await records(RecordQuery(types: Self.logTypes, job: id, level: errorsOnly ? "error" : nil,
                                             search: search.isEmpty ? nil : search, before: before, limit: 1000))
        }
        return out.sorted { $0.id < $1.id }
    }

    // MARK: 지표

    struct Line: Identifiable {
        var series: Series
        var color: Color
        /// 같은 그래프에 검증 지표가 함께 있으면 학습 지표는 옅게 그린다.
        var quiet: Bool
        var id: String { series.id }
        var name: String {
            let base = series.src.isEmpty ? series.job : series.src
            return series.tags.isEmpty ? base : base + " " + series.tags.filter { !"{}\"".contains($0) }
        }
    }

    /// `val/loss`와 `loss`를 한 그래프로 묶는다. 점이 많은 지표가 먼저 온다.
    var groups: [(name: String, lines: [Line])] {
        let grouped = Dictionary(grouping: series) { $0.key.split(separator: "/").last.map(String.init) ?? $0.key }
        return grouped.map { name, all in
            let split = Set(all.map(\.key)).count > 1
            return (name, all.map { s in
                Line(series: s, color: color(for: s), quiet: split && !s.key.contains("/"))
            })
        }
        .sorted { a, b in rank(a.name) == rank(b.name) ? a.name < b.name : rank(a.name) < rank(b.name) }
    }

    private func rank(_ name: String) -> Int {
        if name.contains("loss") { return 0 }
        if ["lr", "learning_rate", "epoch", "grad_norm"].contains(name) { return 2 }
        return 1
    }

    /// 색은 순위가 아니라 대상(작업과 모델)을 따라간다. 목록이 바뀌어도 같은 선은 같은 색이다.
    func color(for s: Series) -> Color {
        let key = "\(s.job)|\(s.src)|\(s.tags)"
        if let slot = slots[key] { return slot < Palette.series.count ? Palette.series[slot] : Palette.secondary }
        let live = Set(series.map { "\($0.job)|\($0.src)|\($0.tags)" })
        let used = Set(slots.filter { live.contains($0.key) }.values)
        let slot = (0..<Palette.series.count).first { !used.contains($0) } ?? Palette.series.count
        slots[key] = slot
        return slot < Palette.series.count ? Palette.series[slot] : Palette.secondary
    }

    /// 진행률(0...1)과 남은 시간(초).
    func progress(of job: JobInfo) -> (fraction: Double, remaining: Double?)? {
        var done: Double?, total: Double?
        if let bar = progress[job.id] {
            done = bar.data["n"]?.doubleValue
            total = bar.data["total"]?.doubleValue
        }
        if let metric = lastStep(job.id) { (done, total) = metric }
        guard let done, let total, total > 0 else { return nil }
        let fraction = min(done / total, 1)
        let remaining = job.isActive && fraction > 0.01 ? job.seconds().map { $0 * (1 - fraction) / fraction } : nil
        return (fraction, remaining)
    }

    private var steps: [String: (Double, Double)] = [:]
    private func lastStep(_ job: String) -> (Double, Double)? { steps[job] }

    func updateSteps() async {
        for job in jobs.prefix(6) where job.isActive || steps[job.id] == nil {
            if let last = await records(RecordQuery(types: ["metric"], job: job.id, limit: 1)).last,
               let step = last.step, let total = last.total { steps[job.id] = (Double(step), Double(total)) }
        }
    }

    // MARK: 동작

    private func perform(_ action: @escaping (DaemonClient) async throws -> Void) {
        Task {
            guard let client else { failure = tr("The daemon is not running", "데몬이 실행 중이 아닙니다"); return }
            do { try await action(client) } catch { failure = error.localizedDescription }
        }
    }

    func connect(url: String) {
        connecting = true
        perform { [self] client in
            defer { connecting = false }
            try await client.call("connect", ["url": .string(url)])
            failure = nil
        }
    }

    private(set) var colab: ColabStatus?

    func loadColab() {
        connecting = true
        perform { [self] client in
            defer { connecting = false }
            colab = try await client.call("colab.status").decode(ColabStatus.self)
        }
    }

    func connectColab(id: String? = nil, create: String? = nil) {
        connecting = true
        perform { [self] client in
            defer { connecting = false }
            try await client.call("colab.connect", .object(["id": id.map { .string($0) } ?? .null, "create": create.map { .string($0) } ?? .null]))
            failure = nil
        }
    }

    func releaseColab() { perform { try await $0.call("colab.release") } }

    func disconnect() { perform { try await $0.call("disconnect") } }
    func cancel(_ job: String? = nil) {
        perform { try await $0.call("control", .object(["action": "cancel", "job": job.map { .string($0) } ?? .null])) }
    }
    func restart() { perform { try await $0.call("control", ["action": "restart"]) } }
    func interrupt() { perform { try await $0.call("control", ["action": "interrupt"]) } }
    func run(block: String, force: Bool) {
        picked = []
        perform { _ = try await $0.call("run", RunRequest(block: block, force: force), as: RunResult.self) }
    }
    func apply(_ new: KBProtocol.Settings) {
        settings = new
        Language.current = new.language
        perform { try await $0.call("settings", .encode(new)) }
    }
    func stopDaemon() {
        perform { try await $0.call("shutdown") }
        Task { try? await Task.sleep(for: .milliseconds(300)); NSApp.terminate(nil) }
    }

    func imageURL(_ ref: String) async -> URL? {
        guard let path = try? await client?.call("fetch", ["ref": .string(ref)]).stringValue else { return nil }
        return URL(filePath: path)
    }

    func exportLogs() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(shownJobs.joined(separator: "-")).log"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let ids = shownJobs
        perform { client in
            var lines: [String] = []
            for id in ids {
                var after: Int64 = 0
                while true {
                    let page = try await client.call("records", RecordQuery(types: Self.logTypes, job: id, after: after, limit: 5000), as: [LogRecord].self)
                    lines += page.map { $0.data["traceback"]?.stringValue ?? $0.line }
                    guard page.count == 5000, let last = page.last?.id else { break }
                    after = last
                }
            }
            try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // MARK: 알림

    /// 앱을 켜 둔 동안 끝난 작업만 알린다.
    private func announce() {
        let ended = Set(jobs.filter { ["done", "failed", "lost"].contains($0.status) }.map(\.id))
        defer { announced = ended }
        guard let before = announced, !NSApp.isActive else { return }
        for job in jobs where ended.contains(job.id) && !before.contains(job.id) && (job.seconds() ?? 0) > 30 {
            let content = UNMutableNotificationContent()
            content.title = job.status == "done" ? tr("\(job.title) finished", "\(job.title) 완료") : tr("\(job.title) failed", "\(job.title) 실패")
            content.body = job.error ?? job.seconds().map(clock) ?? ""
            UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: job.id, content: content, trigger: nil))
        }
    }
}

/// 3m 12s, 1h 04m
nonisolated func clock(_ seconds: Double) -> String {
    let s = Int(seconds.rounded())
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m \(String(format: "%02d", s % 60))s" }
    return "\(s / 3600)h \(String(format: "%02d", s % 3600 / 60))m"
}
