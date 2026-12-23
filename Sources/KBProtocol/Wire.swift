import Foundation

/// 데몬과 앱/CLI 사이의 줄 단위 JSON 메시지.
public struct WireRequest: Codable, Sendable {
    public var id: Int
    public var method: String
    public var params: JSONValue
}

public struct WireReply: Codable, Sendable {
    /// 응답이면 요청 번호, 서버가 먼저 보내는 이벤트면 nil.
    public var id: Int?
    public var result: JSONValue?
    public var error: String?
    public var event: String?

    public init(id: Int? = nil, result: JSONValue? = nil, error: String? = nil, event: String? = nil) {
        self.id = id; self.result = result; self.error = error; self.event = event
    }
}

public struct KBError: Error, LocalizedError, Sendable, Equatable {
    public var message: String
    /// 데몬과의 연결 자체가 끊긴 경우. 다시 연결해 재시도할 수 있다.
    public var isDisconnect: Bool
    public init(_ message: String, isDisconnect: Bool = false) { self.message = message; self.isDisconnect = isDisconnect }
    public var errorDescription: String? { message }
}

public enum Link: String, Codable, Sendable {
    case disconnected, connecting, online, reconnecting, expired
}

public struct Snapshot: Codable, Sendable, Equatable {
    public var link: Link = .disconnected
    public var provider: String?
    /// 토큰을 뺀 표시용 주소.
    public var host: String?
    public var message: String?
    public var lastPoll: Double?
    public var latency: Double?
    /// 아직 응답이 없는 조회를 보낸 시각. 오래되면 커널이 다른 셀로 막힌 것이다.
    public var pendingSince: Double?
    public var idleSince: Double?
    public var canRestart = true
    public var runtime: RuntimeState?
    public var workspace: String?

    public init() {}

    public var isBlocked: Bool {
        pendingSince.map { Date().timeIntervalSince1970 - $0 > 6 } ?? false
    }
    public var currentJob: JobInfo? { runtime?.jobs.first { $0.id == runtime?.job } }
}

public struct RunRequest: Codable, Sendable {
    public var workspace: String?
    public var block: String?
    public var code: String?
    public var command: String?
    public var name: String?
    public var mode: String?
    public var params: [String: JSONValue]?
    public var force: Bool?
    public init(workspace: String? = nil, block: String? = nil, code: String? = nil, command: String? = nil,
                name: String? = nil, mode: String? = nil, params: [String: JSONValue]? = nil, force: Bool? = nil) {
        self.workspace = workspace; self.block = block; self.code = code; self.command = command
        self.name = name; self.mode = mode; self.params = params; self.force = force
    }
}

public struct RunResult: Codable, Sendable {
    /// 사용자가 요청한 작업. 이미 최신인 블록이면 nil.
    public var job: String?
    /// 먼저 실행하는 상위 블록.
    public var before: [String]
    /// 최신이라 건너뛴 블록.
    public var fresh: [String]
    public init(job: String?, before: [String], fresh: [String]) { self.job = job; self.before = before; self.fresh = fresh }
}

public struct RecordQuery: Codable, Sendable {
    public var types: [String]?
    public var job: String?
    public var src: String?
    /// 이 수준 이상만: debug < info < warn < error
    public var level: String?
    public var search: String?
    public var after: Int64?
    public var before: Int64?
    public var limit: Int?
    public init(types: [String]? = nil, job: String? = nil, src: String? = nil, level: String? = nil,
                search: String? = nil, after: Int64? = nil, before: Int64? = nil, limit: Int? = nil) {
        self.types = types; self.job = job; self.src = src; self.level = level; self.search = search
        self.after = after; self.before = before; self.limit = limit
    }
}

public struct SeriesQuery: Codable, Sendable {
    public var jobs: [String]?
    public var src: String?
    public var key: String?
    public var points: Int?
    public init(jobs: [String]? = nil, src: String? = nil, key: String? = nil, points: Int? = nil) {
        self.jobs = jobs; self.src = src; self.key = key; self.points = points
    }
}

public struct SeriesPoint: Codable, Sendable, Hashable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
    public init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        x = try c.decode(Double.self); y = try c.decode(Double.self)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(x); try c.encode(y)
    }
}

public struct Series: Codable, Sendable, Hashable, Identifiable {
    public var job: String
    public var src: String
    public var key: String
    public var tags: String
    public var count: Int
    public var last: Double
    public var min: Double
    public var max: Double
    public var points: [SeriesPoint]
    public var id: String { "\(job)|\(src)|\(key)|\(tags)" }
    public init(job: String, src: String, key: String, tags: String, count: Int, last: Double, min: Double,
                max: Double, points: [SeriesPoint]) {
        self.job = job; self.src = src; self.key = key; self.tags = tags; self.count = count
        self.last = last; self.min = min; self.max = max; self.points = points
    }
}

public struct BlockStatus: Codable, Sendable, Hashable, Identifiable {
    /// fresh(최신), stale(바뀜), new(이 커널에서 실행 안 됨), broken(파일 오류)
    public var state: String
    public var name: String
    public var desc: String
    public var needs: [String]
    public var params: [String: JSONValue]
    public var mode: String
    public var note: String?
    public var id: String { name }
    public init(state: String, name: String, desc: String, needs: [String], params: [String: JSONValue], mode: String,
                note: String? = nil) {
        self.state = state; self.name = name; self.desc = desc; self.needs = needs; self.params = params
        self.mode = mode; self.note = note
    }
}

public struct WaitResult: Codable, Sendable {
    /// finished, matched, timeout
    public var reason: String
    public var job: JobInfo?
    public init(reason: String, job: JobInfo?) { self.reason = reason; self.job = job }
}

public struct ProbeResult: Codable, Sendable, Hashable, Identifiable {
    public var name: String
    public var ts: Double
    public var records: [LogRecord]
    public var id: String { name }
    public init(name: String, ts: Double, records: [LogRecord]) { self.name = name; self.ts = ts; self.records = records }
}

public struct Settings: Codable, Sendable, Equatable {
    public var preventSleep = true
    /// 유휴 상태가 이만큼 이어지면 조회를 멈춘다(분). nil이면 계속한다.
    public var idleStopMinutes: Int?
    public var language = Language.en
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        preventSleep = try c.decodeIfPresent(Bool.self, forKey: .preventSleep) ?? true
        idleStopMinutes = try c.decodeIfPresent(Int.self, forKey: .idleStopMinutes)
        language = try c.decodeIfPresent(Language.self, forKey: .language) ?? .en
    }

    public static var file: URL { KBPaths.home.appending(path: "settings.json") }
}

public enum KBPaths {
    public static var home: URL {
        if let custom = ProcessInfo.processInfo.environment["KBEAT_HOME"] { return URL(filePath: custom) }
        return URL.applicationSupportDirectory.appending(path: "KernelBeat")
    }
    public static var socket: String { home.appending(path: "kbeatd.sock").path }
    public static func prepare() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }
}
