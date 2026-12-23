import Foundation
import KBProtocol

/// `files` 도구: 커널 폴더 목록과 파일 전송.
extension Tools {
    func files(_ a: [String: JSONValue]) async throws -> String {
        let path = a["path"]?.stringValue
        var p: [String: JSONValue] = ["overwrite": .bool(a["overwrite"]?.boolValue ?? false)]
        switch a["action"]?.stringValue ?? "list" {
        case "list":
            let f = try await call("files.list", path.map { ["path": .string($0)] } ?? [:]).decode(RemoteFolder.self)
            return Report.folder(f, limit: a["max_chars"]?.intValue ?? Self.budget)
        case "download":
            let folder = try local(a["to"]?.stringValue ?? ".")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            p["path"] = .string(try required(path))
            p["folder"] = .string(folder.path)
            return try await finish(try await call("files.download", .object(p)).decode(Transfer.self), a)
        case "upload":
            p["path"] = .string(try local(try required(path)).path)
            p["folder"] = .string(a["to"]?.stringValue ?? ".")
            return try await finish(try await call("files.upload", .object(p)).decode(Transfer.self), a)
        case let other:
            throw KBError(tr("Unknown action: \(other) (list, download, upload)", "모르는 동작입니다: \(other) (list, download, upload)"))
        }
    }

    private func required(_ path: String?) throws -> String {
        guard let path, !path.isEmpty else { throw KBError(tr("path is required", "path가 필요합니다")) }
        return path
    }

    /// AI가 부를 때는 이 맥의 작업 폴더 밖 파일을 읽거나 쓰지 못하게 한다. 사용자가 직접 쓰는 CLI는 제한하지 않는다.
    private func local(_ text: String) throws -> URL {
        let base = URL(filePath: workspace ?? FileManager.default.currentDirectoryPath, directoryHint: .isDirectory)
        let url = URL(filePath: (text as NSString).expandingTildeInPath, relativeTo: base).standardizedFileURL
        guard confined else { return url }
        guard workspace != nil else { throw KBError(tr("No workspace folder set", "작업 폴더가 정해지지 않았습니다")) }
        // 심볼릭 링크로 빠져나가는 경우까지 막기 위해 실제 경로로 비교한다.
        let real = url.resolvingSymlinksInPath().path, root = base.standardizedFileURL.resolvingSymlinksInPath().path
        guard real == root || real.hasPrefix(root + "/") else {
            throw KBError(tr("Only files inside the workspace folder can be transferred: \(root)", "작업 폴더 안의 파일만 주고받을 수 있습니다: \(root)"))
        }
        return url
    }

    private func finish(_ t: Transfer, _ a: [String: JSONValue]) async throws -> String {
        let seconds = min(a["timeout"]?.doubleValue ?? 300, 3600)
        let r = try await call("files.wait", ["id": .string(t.id), "timeout": .double(seconds)]).decode(Transfer.self)
        switch r.state {
        case .done:
            return "\(r.remote) \(r.direction == .download ? "→" : "←") \(r.local) (\(formatBytes(r.total))\(r.files > 1 ? ", \(r.files) files" : ""))"
        case .failed: throw KBError(r.error ?? "failed")
        case .cancelled: throw KBError(tr("Transfer was cancelled", "전송이 취소되었습니다"))
        default: return tr("Still transferring", "아직 전송 중입니다") + ": \(formatBytes(r.done)) / \(formatBytes(r.total))"
        }
    }
}

extension Report {
    static func folder(_ f: RemoteFolder, limit: Int) -> String {
        var lines = ["\(f.path) (\(f.count) items, \(formatBytes(f.free)) free\(f.writable ? "" : ", read-only"))"], size = 0
        let date = DateFormatter()
        date.locale = Locale(identifier: "en_US_POSIX")
        date.dateFormat = "MM-dd HH:mm"
        for (i, e) in f.entries.enumerated() {
            let line = e.dir ? "\(e.name)/" : "\(e.name)  \(formatBytes(e.bytes))  \(date.string(from: Date(timeIntervalSince1970: e.modified)))"
            size += line.count + 1
            if size > limit { lines.append(tr("… \(f.count - i) more", "… \(f.count - i)개 더 있음")); break }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}
