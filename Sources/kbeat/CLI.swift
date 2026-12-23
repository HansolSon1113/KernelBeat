import Foundation
import KBProtocol

@main
struct CLI {
    static var usage: String {
        tr("""
        Usage: kbeat <command> [name=value ...]

          connect              connect to a kernel; prompts for the URL (input is hidden)
          colab ...            setup, login, list, connect [id], new [T4|L4|A100|CPU], release
          disconnect           disconnect and forget the saved URL
          status               current state
          run block=NAME       run a block (or code=..., command=...; parameters as params.NAME=VALUE)
          wait                 wait for the job to end (job=, until="loss<0.3", timeout=)
          logs                 logs (job=, search=, level=, lines=)
          metrics              metrics (jobs=j1,j2 key=)
          query name=NAME      run a probe (args.NAME=VALUE)
          blocks               list blocks and probes
          files                list the working folder (path=), or
                               files action=download path=REMOTE to=LOCAL_FOLDER
                               files action=upload path=LOCAL to=REMOTE_FOLDER (overwrite=true)
          control action=...   cancel, interrupt, restart
          language [en|ko]     show or change the display language
          mcp                  run as an MCP server (called by AI clients)
          down                 stop the daemon
        """, """
        사용법: kbeat <명령> [이름=값 ...]

          connect              주소를 입력받아 커널에 연결 (입력 내용은 화면에 보이지 않음)
          colab ...            setup, login, list, connect [id], new [T4|L4|A100|CPU], release
          disconnect           연결을 끊고 저장된 주소 삭제
          status               현재 상태
          run block=이름       블록 실행 (code=..., command=... 도 가능, 파라미터는 params.이름=값)
          wait                 작업이 끝날 때까지 대기 (job=, until="loss<0.3", timeout=)
          logs                 로그 (job=, search=, level=, lines=)
          metrics              지표 (jobs=j1,j2 key=)
          query name=이름      프로브 실행 (args.이름=값)
          blocks               블록과 프로브 목록
          files                작업 폴더 목록 (path=), 또는
                               files action=download path=원격경로 to=받을폴더
                               files action=upload path=올릴파일 to=원격폴더 (overwrite=true)
          control action=...   cancel, interrupt, restart
          language [en|ko]     표시 언어 확인 또는 변경
          mcp                  MCP 서버로 실행 (AI 클라이언트가 호출)
          down                 데몬 종료
        """)
    }

    static func main() async {
        do {
            try await run(Array(CommandLine.arguments.dropFirst()))
        } catch {
            FileHandle.standardError.write(Data(tr("Error: \(error.localizedDescription)\n", "오류: \(error.localizedDescription)\n").utf8))
            exit(1)
        }
    }

    static func run(_ arguments: [String]) async throws {
        guard let command = arguments.first, !["help", "-h", "--help"].contains(command) else { print(usage); return }
        let tools = Tools()
        switch command {
        case "mcp": try await serveMCP()
        case "connect":
            // 주소에 토큰이 들어 있어 인자로 받지 않는다. 인자는 셸 기록과 프로세스 목록에 남는다.
            let url: String
            if isatty(STDIN_FILENO) == 1 {
                guard let typed = getpass(tr("Paste Jupyter URL: ", "Jupyter 주소 붙여넣기: ")) else { throw KBError(tr("Could not read input", "입력을 읽지 못했습니다")) }
                url = String(cString: typed)
            } else {
                url = readLine() ?? ""
            }
            _ = try await tools.call("connect", ["url": .string(url)])
            try await ready(tools)
        case "colab": try await colab(tools, Array(arguments.dropFirst()))
        case "language":
            var settings = try await tools.call("settings").decode(Settings.self)
            if arguments.count > 1 {
                guard let language = Language(rawValue: arguments[1]) else { throw KBError(tr("Choose en or ko", "en 또는 ko를 골라 주세요")) }
                settings.language = language
                _ = try await tools.call("settings", .encode(settings))
            }
            print(settings.language.rawValue)
        case "disconnect":
            _ = try await tools.call("disconnect")
            print(tr("Disconnected", "연결을 끊었습니다"))
        case "down":
            guard let client = try? await DaemonClient.connect(launch: false) else { print(tr("The daemon is not running", "데몬이 실행 중이 아닙니다")); return }
            _ = try await client.call("shutdown")
            print(tr("Daemon stopped", "데몬을 종료했습니다"))
        default:
            print(try await tools.perform(command, try parse(Array(arguments.dropFirst()))))
        }
    }

    private static func ready(_ tools: Tools) async throws {
        for _ in 0..<60 {
            if try await tools.call("status").decode(Snapshot.self).runtime != nil { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        print(try await tools.perform("status", [:]))
    }

    private static func colab(_ tools: Tools, _ arguments: [String]) async throws {
        switch arguments.first {
        case "setup":
            print(tr("Installing \(ColabPaths.package) into \(ColabPaths.environment.path)", "\(ColabPaths.environment.path)에 \(ColabPaths.package)을 설치합니다"))
            try KBPaths.prepare()
            try terminal("/usr/bin/env", ["python3", "-m", "venv", ColabPaths.environment.path])
            try terminal(ColabPaths.python.path, ["-m", "pip", "install", "--quiet", "--disable-pip-version-check", ColabPaths.package])
            print(tr("Done. Next: kbeat colab login", "완료했습니다. 다음: kbeat colab login"))
        case "login":
            guard FileManager.default.isExecutableFile(atPath: ColabPaths.python.path) else {
                throw KBError(tr("Run `kbeat colab setup` first", "먼저 `kbeat colab setup`을 실행해 주세요"))
            }
            _ = try await tools.call("colab.script")
            try terminal(ColabPaths.python.path, ["-I", ColabPaths.script.path, "login"])
        case "list", nil:
            let s = try await tools.call("colab.status").decode(ColabStatus.self)
            switch s.state {
            case "setup": print(tr("Not set up. Run: kbeat colab setup", "설치되지 않았습니다. 실행: kbeat colab setup"))
            case "login": print(tr("Not signed in. Run: kbeat colab login", "로그인이 필요합니다. 실행: kbeat colab login"))
            default:
                print(s.runtimes.isEmpty ? tr("No open runtimes", "열려 있는 런타임이 없습니다") : s.runtimes.map { "\($0.id)  \($0.title)" }.joined(separator: "\n"))
            }
        case "connect":
            var p: [String: JSONValue] = [:]
            if arguments.count > 1 { p["id"] = .string(arguments[1]) }
            _ = try await tools.call("colab.connect", .object(p))
            try await ready(tools)
        case "new":
            let kind = arguments.count > 1 ? arguments[1].uppercased() : "T4"
            _ = try await tools.call("colab.connect", ["create": .string(kind == "CPU" ? "NONE" : kind)])
            try await ready(tools)
        case "release":
            _ = try await tools.call("colab.release")
            print(tr("Runtime released", "런타임을 반납했습니다"))
        default: throw KBError(tr("Use: kbeat colab setup|login|list|connect [id]|new [T4|L4|A100|CPU]|release", "사용법: kbeat colab setup|login|list|connect [id]|new [T4|L4|A100|CPU]|release"))
        }
    }

    /// 사용자의 터미널을 그대로 물려줘 실행한다.
    private static func terminal(_ path: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(filePath: path)
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw KBError(tr("Command failed (\(process.terminationStatus))", "명령이 실패했습니다 (\(process.terminationStatus))")) }
    }

    /// `block=train params.lr=0.01 jobs=j1,j2`를 도구 인자로 바꾼다.
    static func parse(_ items: [String]) throws -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for item in items {
            guard let equals = item.firstIndex(of: "=") else { throw KBError(tr("Expected name=value: \(item)", "이름=값 형식이어야 합니다: \(item)")) }
            let key = String(item[..<equals]), text = String(item[item.index(after: equals)...])
            let numeric = ["wait", "timeout", "lines", "before", "points", "max_chars"]
            if let dot = key.firstIndex(of: "."), ["params", "args"].contains(String(key[..<dot])) {
                let group = String(key[..<dot]), name = String(key[key.index(after: dot)...])
                var object = out[group]?.objectValue ?? [:]
                object[name] = (try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))) ?? .string(text)
                out[group] = .object(object)
            } else if ["jobs", "types"].contains(key) {
                out[key] = .array(text.split(separator: ",").map { .string(String($0)) })
            } else if numeric.contains(key) {
                guard let number = Double(text) else { throw KBError(tr("\(key) must be a number", "\(key)는 숫자여야 합니다")) }
                out[key] = .double(number)
            } else if key == "force" || key == "overwrite" {
                out[key] = .bool(text == "true" || text == "1")
            } else {
                out[key] = .string(text)
            }
        }
        return out
    }
}
