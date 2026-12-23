import Foundation
import GRDB
import KBProtocol

/// 커널에서 받은 기록의 로컬 사본. 커널이 사라져도 남는다.
public final class Store: Sendable {
    private let db: DatabasePool

    public init(path: String) throws {
        db = try DatabasePool(path: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE records (
                    id INTEGER PRIMARY KEY, boot TEXT NOT NULL, seq INTEGER NOT NULL, ts REAL NOT NULL,
                    job TEXT, type TEXT NOT NULL, src TEXT, rank INTEGER NOT NULL, line TEXT NOT NULL, json BLOB NOT NULL,
                    UNIQUE (boot, seq));
                CREATE INDEX records_job ON records (job, type, id);
                CREATE INDEX records_type ON records (type, id);
                CREATE TABLE points (
                    id INTEGER PRIMARY KEY, job TEXT NOT NULL, src TEXT NOT NULL, key TEXT NOT NULL,
                    tags TEXT NOT NULL, step REAL, ts REAL NOT NULL, value REAL);
                CREATE INDEX points_series ON points (job, src, key, tags, id);
                CREATE TABLE jobs (
                    n INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, boot TEXT, name TEXT, block TEXT, mode TEXT,
                    status TEXT NOT NULL, created REAL, start REAL, end REAL, error TEXT, code TEXT);
                """)
        }
        try migrator.migrate(db)
    }

    static let ranks = ["debug": 0, "info": 1, "warn": 2, "error": 3]

    /// 새로 저장된 레코드만 행 번호를 붙여 돌려준다. 이미 있는 (boot, seq)는 무시한다.
    public func insert(_ records: [LogRecord], boot: String) throws -> [LogRecord] {
        guard !records.isEmpty else { return [] }
        return try db.write { db in
            let encoder = JSONEncoder()
            let add = try db.makeStatement(sql: """
                INSERT OR IGNORE INTO records (boot, seq, ts, job, type, src, rank, line, json)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """)
            let point = try db.makeStatement(sql: """
                INSERT INTO points (job, src, key, tags, step, ts, value) VALUES (?, ?, ?, ?, ?, ?, ?)
                """)
            var out: [LogRecord] = []
            for var record in records {
                record.boot = boot
                let rank = record.type == "error" ? 3 : Self.ranks[record.level ?? "info"] ?? 1
                try add.execute(arguments: [boot, record.seq, record.ts, record.job, record.type, record.src, rank,
                                            String(record.line.prefix(4000)), encoder.encode(record)])
                guard db.changesCount > 0 else { continue }
                record.id = db.lastInsertedRowID
                out.append(record)
                if record.type == "metric" {
                    let tags = record.tags.map { JSONValue.object($0).jsonString } ?? ""
                    for (key, value) in record.data {
                        let isGap = ["NaN", "Infinity", "-Infinity"].contains(value.stringValue)
                        guard value.doubleValue != nil || isGap else { continue }
                        try point.execute(arguments: [record.job ?? "", record.src ?? "", key, tags,
                                                      record.step.map(Double.init), record.ts, value.doubleValue])
                    }
                }
            }
            return out
        }
    }

    public func addSystem(_ values: [String: Double], ts: Double) throws {
        try db.write { db in
            for (key, value) in values {
                try db.execute(sql: "INSERT INTO points (job, src, key, tags, step, ts, value) VALUES ('', '@system', ?, '', ?, ?, ?)",
                               arguments: [key, ts, ts, value])
            }
            try db.execute(sql: "DELETE FROM points WHERE job = '' AND src = '@system' AND ts < ?", arguments: [ts - 86400])
        }
    }

    public func lastSeq(boot: String) throws -> Int {
        try db.read { try Int.fetchOne($0, sql: "SELECT MAX(seq) FROM records WHERE boot = ?", arguments: [boot]) ?? 0 }
    }

    public func records(_ q: RecordQuery) throws -> [LogRecord] {
        var conditions: [String] = [], arguments = StatementArguments()
        func add(_ sql: String, _ value: (any DatabaseValueConvertible)?) {
            guard let value else { return }
            conditions.append(sql)
            arguments += [value]
        }
        if let types = q.types, !types.isEmpty {
            conditions.append("type IN (\(types.map { _ in "?" }.joined(separator: ",")))")
            arguments += StatementArguments(types)
        }
        add("job = ?", q.job)
        add("src = ?", q.src)
        add("rank >= ?", q.level.map { Self.ranks[$0] ?? 1 })
        add("id > ?", q.after)
        add("id < ?", q.before)
        if let search = q.search, !search.isEmpty {
            let escaped = search.replacing("\\", with: "\\\\").replacing("%", with: "\\%").replacing("_", with: "\\_")
            conditions.append("line LIKE ? ESCAPE '\\'")
            arguments += ["%\(escaped)%"]
        }
        let filter = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
        // `after`만 있으면 그 지점부터 앞으로, 아니면 가장 최근 것부터 고른다. 결과는 항상 시간순이다.
        let forward = q.after != nil && q.before == nil
        let sql = "SELECT id, json FROM records \(filter) ORDER BY id \(forward ? "ASC" : "DESC") LIMIT \(min(q.limit ?? 200, 5000))"
        let rows = try db.read { db in
            try Row.fetchAll(db, sql: sql, arguments: arguments).map { ($0["id"] as Int64, $0["json"] as Data) }
        }
        let decoder = JSONDecoder()
        let out = rows.compactMap { id, json -> LogRecord? in
            guard var record = try? decoder.decode(LogRecord.self, from: json) else { return nil }
            record.id = id
            return record
        }
        return forward ? out : out.reversed()
    }

    public func series(_ q: SeriesQuery) throws -> [Series] {
        var conditions = ["1"], arguments = StatementArguments()
        if let jobs = q.jobs {
            conditions.append("job IN (\(jobs.map { _ in "?" }.joined(separator: ",")))")
            arguments += StatementArguments(jobs)
        }
        if let src = q.src { conditions.append("src = ?"); arguments += [src] } else { conditions.append("src != '@system'") }
        if let key = q.key { conditions.append("key = ?"); arguments += [key] }
        let sql = "SELECT job, src, key, tags, step, value FROM points WHERE \(conditions.joined(separator: " AND ")) ORDER BY job, src, key, tags, id"
        return try db.read { db in
            var out: [Series] = [], points: [SeriesPoint] = []
            var current: (job: String, src: String, key: String, tags: String)?
            func finish() {
                guard let c = current, let last = points.last else { return }
                out.append(Series(job: c.job, src: c.src, key: c.key, tags: c.tags, count: points.count, last: last.y,
                                  min: points.lazy.map(\.y).min()!, max: points.lazy.map(\.y).max()!,
                                  points: Self.reduce(points, to: q.points ?? 600)))
            }
            let rows = try Row.fetchCursor(db, sql: sql, arguments: arguments)
            while let row = try rows.next() {
                let id = (job: row[0] as String, src: row[1] as String, key: row[2] as String, tags: row[3] as String)
                if current == nil || current! != id { finish(); current = id; points = [] }
                guard let value = row[5] as Double? else { continue }
                points.append(SeriesPoint(x: row[4] as Double? ?? Double(points.count), y: value))
            }
            finish()
            return out
        }
    }

    /// 구간마다 최솟값과 최댓값을 남겨 튀는 값이 사라지지 않게 줄인다.
    public static func reduce(_ points: [SeriesPoint], to limit: Int) -> [SeriesPoint] {
        guard points.count > limit, limit >= 4 else { return points }
        let buckets = (limit - 2) / 2
        let inner = points[1..<(points.count - 1)]
        var out = [points[0]]
        for b in 0..<buckets {
            let from = inner.startIndex + inner.count * b / buckets, to = inner.startIndex + inner.count * (b + 1) / buckets
            guard from < to else { continue }
            let slice = inner[from..<to]
            let low = slice.indices.min { slice[$0].y < slice[$1].y }!, high = slice.indices.max { slice[$0].y < slice[$1].y }!
            out.append(points[min(low, high)])
            if low != high { out.append(points[max(low, high)]) }
        }
        out.append(points[points.count - 1])
        return out
    }

    // MARK: 작업

    public func addJob(name: String?, block: String?, mode: String, code: String) throws -> String {
        try db.write { db in
            let n = (try Int.fetchOne(db, sql: "SELECT MAX(n) FROM jobs") ?? 0) + 1
            let id = "j\(n)"
            try db.execute(sql: "INSERT INTO jobs (n, id, name, block, mode, status, created, code) VALUES (?, ?, ?, ?, ?, 'queued', ?, ?)",
                           arguments: [n, id, name, block, mode, Date().timeIntervalSince1970, code])
            return id
        }
    }

    public func update(_ jobs: [JobInfo], boot: String) throws {
        try db.write { db in
            for job in jobs {
                try db.execute(sql: """
                    UPDATE jobs SET boot = ?, status = ?, start = ?, end = ?, error = ? WHERE id = ? AND
                    (boot IS NOT ? OR status IS NOT ? OR start IS NOT ? OR end IS NOT ?)
                    """, arguments: [boot, job.status, job.start, job.end, job.error, job.id, boot, job.status, job.start, job.end])
            }
        }
    }

    /// 커널이 사라져 결과를 알 수 없게 된 작업을 정리한다.
    public func markLost(exceptBoot boot: String?) throws {
        try db.write { db in
            try db.execute(sql: """
                UPDATE jobs SET status = 'lost', error = 'kernel restarted or ended', end = ?
                WHERE status IN ('queued', 'running') AND boot IS NOT ? AND (boot IS NOT NULL OR created < ?)
                """, arguments: [Date().timeIntervalSince1970, boot, Date().timeIntervalSince1970 - 60])
        }
    }

    public func jobs(limit: Int = 100) throws -> [JobInfo] {
        try db.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM jobs ORDER BY n DESC LIMIT ?", arguments: [limit]).map(Self.job)
        }
    }

    public func job(_ id: String) throws -> JobInfo? {
        try db.read { try Row.fetchOne($0, sql: "SELECT * FROM jobs WHERE id = ?", arguments: [id]).map(Self.job) }
    }

    private static func job(_ row: Row) -> JobInfo {
        JobInfo(id: row["id"], name: row["name"], block: row["block"], mode: row["mode"], status: row["status"],
                created: row["created"], start: row["start"], end: row["end"], error: row["error"], boot: row["boot"])
    }
}
