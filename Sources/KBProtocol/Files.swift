import Foundation

public struct RemoteFile: Codable, Sendable, Hashable, Identifiable {
    public var name: String
    public var dir: Bool
    public var bytes: Int
    public var modified: Double
    public var link: Bool
    public var id: String { name }
}

/// 커널의 폴더 하나.
public struct RemoteFolder: Codable, Sendable, Equatable {
    public var path: String
    public var parent: String
    public var entries: [RemoteFile]
    /// 자르기 전의 항목 수.
    public var count: Int
    public var writable: Bool
    public var free: Int
    /// 자주 쓰는 위치(작업 폴더, 입력 데이터 등).
    public var places: [String]
    public func path(of name: String) -> String { (path as NSString).appendingPathComponent(name) }
}

public struct Transfer: Codable, Sendable, Identifiable, Equatable {
    public enum Direction: String, Codable, Sendable { case download, upload }
    public enum State: String, Codable, Sendable { case waiting, running, done, failed, cancelled }
    public var id: String
    public var direction: Direction
    public var name: String
    public var remote: String
    public var local: String
    public var state = State.waiting
    public var total = 0
    public var done = 0
    public var files = 1
    public var error: String?
    /// 초당 바이트.
    public var speed: Double?
    public init(id: String, direction: Direction, name: String, remote: String, local: String) {
        self.id = id; self.direction = direction; self.name = name; self.remote = remote; self.local = local
    }
    public var isActive: Bool { state == .waiting || state == .running }
    public var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : state == .done ? 1 : 0 }
}

public func formatBytes(_ bytes: Int) -> String {
    if bytes < 1000 { return "\(bytes) B" }
    var value = Double(bytes), unit = 0
    let units = ["B", "KB", "MB", "GB", "TB"]
    while value >= 999.5, unit < units.count - 1 { value /= 1000; unit += 1 }
    return String(format: value < 10 ? "%.1f %@" : "%.0f %@", value, units[unit])
}
