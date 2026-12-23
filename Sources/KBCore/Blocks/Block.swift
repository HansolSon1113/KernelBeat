import CryptoKit
import Foundation
import KBProtocol

/// `blocks/이름.py` 파일 하나. 머리의 `# kb:` 주석이 의존성과 파라미터를 알려 준다.
public struct Block: Sendable, Equatable {
    public var name: String
    public var desc = ""
    public var needs: [String] = []
    public var provides: [String] = []
    public var params: [String: JSONValue] = [:]
    public var mode = "thread"
    public var source: String

    public init(name: String, source: String) throws {
        self.name = name
        self.source = source
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || (text.hasPrefix("#") && !text.hasPrefix("# kb:")) { continue }
            guard text.hasPrefix("# kb:") else { break }
            try read(text.dropFirst(5).trimmingCharacters(in: .whitespaces))
        }
        guard mode == "thread" || mode == "process" else { throw KBError(tr("\(name): mode must be thread or process", "\(name): mode는 thread 또는 process여야 합니다")) }
    }

    private mutating func read(_ header: String) throws {
        var rest = Substring(header)
        while !rest.isEmpty {
            guard let equals = rest.firstIndex(of: "=") else { throw KBError(tr("\(name): cannot read header: \(rest)", "\(name): 머리글을 읽을 수 없습니다: \(rest)")) }
            let key = rest[..<equals].trimmingCharacters(in: .whitespaces)
            rest = rest[rest.index(after: equals)...]
            if key == "desc" {                          // 설명은 줄 끝까지
                desc = rest.trimmingCharacters(in: .whitespaces)
                return
            }
            if key == "params", rest.hasPrefix("{") {   // 복잡한 값은 JSON으로
                guard let object = try? JSONDecoder().decode([String: JSONValue].self, from: Data(rest.utf8)) else {
                    throw KBError(tr("\(name): params is not valid JSON", "\(name): params의 JSON이 올바르지 않습니다"))
                }
                params = object
                return
            }
            let end = rest.firstIndex(where: \.isWhitespace) ?? rest.endIndex
            let items = rest[..<end].split(separator: ",").map(String.init)
            rest = rest[end...].drop(while: \.isWhitespace)
            switch key {
            case "needs": needs = items
            case "provides": provides = items
            case "mode": mode = items.first ?? "thread"
            case "params":
                for item in items {
                    let pair = item.split(separator: ":", maxSplits: 1).map(String.init)
                    guard pair.count == 2 else { throw KBError(tr("\(name): params must be name:value: \(item)", "\(name): params는 이름:값 형식이어야 합니다: \(item)")) }
                    params[pair[0]] = Self.scalar(pair[1])
                }
            default: throw KBError(tr("\(name): unknown header key: \(key)", "\(name): 모르는 항목입니다: \(key)"))
            }
        }
    }

    static func scalar(_ text: String) -> JSONValue {
        switch text {
        case "True", "true": return .bool(true)
        case "False", "false": return .bool(false)
        case "None", "null": return .null
        default: break
        }
        if let v = Int(text) { return .int(v) }
        if let v = Double(text) { return .double(v) }
        return .string(text.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")))
    }
}

/// 작업 폴더의 블록 전체와 실행 계획.
public struct BlockSet: Sendable {
    public private(set) var blocks: [String: Block] = [:]
    public private(set) var broken: [String: String] = [:]

    public init(blocks: [Block]) { for block in blocks { self.blocks[block.name] = block } }

    public init(workspace: URL) {
        let folder = workspace.appending(path: "blocks")
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "py" {
            let name = file.deletingPathExtension().lastPathComponent
            do {
                blocks[name] = try Block(name: name, source: String(contentsOf: file, encoding: .utf8))
            } catch {
                broken[name] = error.localizedDescription
            }
        }
    }

    /// `target`에 필요한 블록을 실행 순서대로 돌려준다.
    public func chain(_ target: String) throws -> [Block] {
        var order: [Block] = [], done: Set<String> = [], path: [String] = []
        func visit(_ name: String) throws {
            if done.contains(name) { return }
            if path.contains(name) { throw KBError(tr("Blocks depend on each other: \((path + [name]).joined(separator: " → "))", "블록이 서로를 필요로 합니다: \((path + [name]).joined(separator: " → "))")) }
            if let reason = broken[name] { throw KBError(reason) }
            guard let block = blocks[name] else {
                let from = path.last.map { tr(" (needed by \($0))", " (\($0)에서 필요)") } ?? ""
                throw KBError(tr("Block not found: \(name)\(from)", "블록을 찾을 수 없습니다: \(name)\(from)"))
            }
            path.append(name)
            for need in block.needs { try visit(need) }
            path.removeLast()
            done.insert(name)
            order.append(block)
        }
        try visit(target)
        return order
    }

    /// 코드, 파라미터, 상위 블록이 모두 같을 때만 같은 해시.
    public func hashes(_ chain: [Block], overrides: [String: JSONValue] = [:]) -> [String: String] {
        var out: [String: String] = [:]
        for block in chain {
            let params = block.params.merging(overrides.filter { block.params[$0.key] != nil }) { $1 }
            let parts = [block.source, JSONValue.object(params).jsonString, block.mode] + block.needs.map { out[$0] ?? "" }
            out[block.name] = SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8)).prefix(8)
                .map { String(format: "%02x", $0) }.joined()
        }
        return out
    }

    /// 커널의 실행 기록과 비교해 그대로 쓸 수 있는 블록을 고른다.
    public static func fresh(_ chain: [Block], hashes: [String: String], runs: [String: BlockRun]) -> Set<String> {
        var out: Set<String> = []
        for block in chain {
            guard let run = runs[block.name], run.hash == hashes[block.name], run.missing.isEmpty else { continue }
            // 상위 블록이 다시 실행됐다면 이 블록이 들고 있는 값은 옛것이다.
            let current = block.needs.allSatisfy { out.contains($0) && run.deps[$0] == runs[$0]?.job }
            if current { out.insert(block.name) }
        }
        return out
    }
}
