import Foundation

/// KBP/1 레코드. 모든 로그가 같은 봉투를 쓴다. 규격은 docs/protocol.md 참고.
public struct LogRecord: Codable, Sendable, Identifiable, Hashable {
    /// 로컬 저장소의 행 번호. 커널에서 막 받은 레코드는 0이다.
    public var id: Int64
    public var boot: String?
    public var seq: Int
    public var ts: Double
    public var job: String?
    public var type: String
    public var src: String?
    public var level: String?
    public var step: Int?
    public var total: Int?
    public var tags: [String: JSONValue]?
    public var data: [String: JSONValue]

    public init(
        id: Int64 = 0, boot: String? = nil, seq: Int = 0, ts: Double = Date().timeIntervalSince1970,
        job: String? = nil, type: String, src: String? = nil, level: String? = nil, step: Int? = nil,
        total: Int? = nil, tags: [String: JSONValue]? = nil, data: [String: JSONValue] = [:]
    ) {
        self.id = id; self.boot = boot; self.seq = seq; self.ts = ts; self.job = job; self.type = type
        self.src = src; self.level = level; self.step = step; self.total = total; self.tags = tags; self.data = data
    }

    enum CodingKeys: String, CodingKey { case id, boot, seq, ts, job, type, src, level, step, total, tags, data }

    /// 선택 필드의 타입이 어긋나도 레코드를 버리지 않는다. 레코드 하나 때문에 조회 전체가 실패하면 안 된다.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func loose(_ key: CodingKeys) -> JSONValue? {
            guard let v = try? c.decode(JSONValue.self, forKey: key), v != .null else { return nil }
            return v
        }
        id = (try? c.decode(Int64.self, forKey: .id)) ?? 0
        boot = loose(.boot)?.display
        seq = loose(.seq)?.intValue ?? 0
        ts = loose(.ts)?.doubleValue ?? 0
        job = loose(.job)?.display
        type = loose(.type)?.stringValue ?? "x.unknown"
        src = loose(.src)?.display
        level = loose(.level)?.stringValue
        step = loose(.step)?.intValue
        total = loose(.total)?.intValue
        tags = loose(.tags)?.objectValue
        data = loose(.data)?.objectValue ?? [:]
    }

    public var date: Date { Date(timeIntervalSince1970: ts) }

    /// 로그 창과 검색에 쓰는 한 줄 표현.
    public var line: String {
        if let text = data["text"]?.stringValue { return type == "phase" ? "▸ \(text)" : text }
        let name = src.map { "[\($0)] " } ?? ""
        let position = step.map { s in total.map { "\(s)/\($0) " } ?? "\(s) " } ?? ""
        switch type {
        case "error":
            return "\(data["name"]?.display ?? "Error"): \(data["message"]?.display ?? "")"
        case "job":
            return "\(data["name"]?.stringValue ?? job ?? "job") \(data["status"]?.display ?? "")"
        case "progress":
            return "\(name)\(data["n"]?.display ?? "?")/\(data["total"]?.display ?? "?")"
        case "table":
            return "\(name)table, \(data["count"]?.display ?? "?") rows"
        case "image":
            return "\(name)image"
        default:
            return name + position + data.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.display)" }
                .joined(separator: " ")
        }
    }
}

public struct JobInfo: Codable, Sendable, Identifiable, Hashable {
    public var id: String
    public var name: String?
    public var block: String?
    public var mode: String?
    public var status: String
    public var created: Double?
    public var start: Double?
    public var end: Double?
    public var error: String?
    public var boot: String?

    public init(id: String, name: String? = nil, block: String? = nil, mode: String? = nil, status: String,
                created: Double? = nil, start: Double? = nil, end: Double? = nil, error: String? = nil,
                boot: String? = nil) {
        self.id = id; self.name = name; self.block = block; self.mode = mode; self.status = status
        self.created = created; self.start = start; self.end = end; self.error = error; self.boot = boot
    }

    public var isActive: Bool { status == "running" || status == "queued" }
    public var title: String { name ?? block ?? id }
    public func seconds(now: Double = Date().timeIntervalSince1970) -> Double? { start.map { (end ?? now) - $0 } }
}

public struct ProbeInfo: Codable, Sendable, Hashable {
    public var name: String
    public var every: Double?
    public var desc: String
}

public struct BlockRun: Codable, Sendable, Hashable {
    public var hash: String?
    public var job: String
    public var deps: [String: String]
    public var missing: [String]
    public var changed: [String]
    public init(hash: String?, job: String, deps: [String: String] = [:], missing: [String] = [], changed: [String] = []) {
        self.hash = hash; self.job = job; self.deps = deps; self.missing = missing; self.changed = changed
    }
}

/// 커널 런타임이 조회 때마다 알려 주는 현재 상태.
public struct RuntimeState: Codable, Sendable, Hashable {
    public var boot: String
    public var uptime: Double
    public var seq: Int
    public var job: String?
    public var queued: Int
    public var jobs: [JobInfo]
    public var blocks: [String: BlockRun]
    public var probes: [ProbeInfo]
    public var system: JSONValue
    public var full: Bool
    public var time: Double
}

/// `<<KB1 {...} KB1>>` 응답 하나.
public struct Frame: Decodable, Sendable {
    public var kind: String
    public var boot: String?
    public var to: Int?
    public var more: Bool?
    public var state: RuntimeState?
    public var records: [LogRecord]?
    public var value: JSONValue?
    public var base64: String?
    public var size: Int?

    public enum Failure: Error, Equatable { case missing, corrupt }

    /// 셀 출력에서 마지막 응답을 골라낸다. 다른 출력이 섞여 있어도 된다.
    public static func parse(_ output: String) throws -> Frame {
        guard let line = output.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix("<<KB1") }) else {
            throw Failure.missing
        }
        let body: Data
        if line.hasPrefix("<<KB1z "), line.hasSuffix(" KB1z>>") {
            guard let packed = Data(base64Encoded: String(line.dropFirst(7).dropLast(7))),
                  let raw = try? (packed as NSData).decompressed(using: .zlib) else { throw Failure.corrupt }
            body = raw as Data
        } else if line.hasPrefix("<<KB1 "), line.hasSuffix(" KB1>>") {
            body = Data(line.dropFirst(6).dropLast(6).utf8)
        } else {
            throw Failure.corrupt
        }
        do { return try JSONDecoder().decode(Frame.self, from: body) } catch { throw Failure.corrupt }
    }
}
