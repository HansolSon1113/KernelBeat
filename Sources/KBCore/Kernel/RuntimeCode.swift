import CryptoKit
import Foundation
import KBProtocol

/// 커널에서 실행할 파이썬 코드 조각을 만든다. 값은 base64 JSON으로 넘겨 따옴표 문제를 피한다.
enum RuntimeCode {
    static let source = Data(PackageResources.kb_runtime_py)
    static let hash = SHA256.hash(data: source).prefix(8).map { String(format: "%02x", $0) }.joined()

    static let install: String = {
        let packed = (try? (source as NSData).compressed(using: .zlib) as Data) ?? Data()
        return """
        import sys, types, zlib, base64
        if getattr(sys.modules.get("kb"), "_hash", None) != "\(hash)":
            _s = zlib.decompress(base64.b64decode("\(packed.base64EncodedString())"), -15).decode()
            _m = types.ModuleType("kb"); _m.__file__ = "<kb>"; _m._hash = "\(hash)"
            sys.modules["kb"] = _m
            exec(compile(_s, "<kb>", "exec"), _m.__dict__)
            _m._install(_s)
            del _s, _m
        """
    }()

    static func literal(_ value: JSONValue) -> String {
        #"__import__("json").loads(__import__("base64").b64decode("\#(Data(value.jsonString.utf8).base64EncodedString())"))"#
    }

    static func poll(cursor: Int, boot: String?) -> String {
        "import kb; kb.poll(\(cursor)\(boot.map { ", boot=\"\($0)\"" } ?? ""))"
    }
    static func submit(_ jobs: [JSONValue]) -> String { "import kb; kb.reply(kb.submit(\(literal(.array(jobs)))))" }
    static func cancel(_ job: String?) -> String {
        "import kb; kb.reply(kb.cancel(\(job.map { literal(.string($0)) } ?? "")))"
    }
    static func query(_ name: String, _ args: [String: JSONValue]) -> String {
        "import kb; kb.query(\(literal(.string(name))), **\(literal(.object(args))))"
    }
    static func files(_ action: String, _ args: [JSONValue]) -> String {
        "import kb; kb.files(\"\(action)\", *\(literal(.array(args))))"
    }
    static func read(_ path: String, offset: Int, limit: Int) -> String {
        "import kb; kb.read(\(literal(.string(path))), \(offset), \(limit))"
    }
    static func fetch(_ ref: String, offset: Int) -> String { "import kb; kb.fetch(\(literal(.string(ref))), \(offset))" }
}
