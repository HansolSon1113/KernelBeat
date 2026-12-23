import Foundation
import KBProtocol

/// 파이썬 어댑터를 잠깐 실행해 Colab 런타임의 접속 정보를 얻는다.
struct ColabAdapter: Sendable {
    struct Runtime: Decodable, Sendable {
        var id: String
        var accelerator: String
        var url: String
        var token: String
        var expires_in: Double

        func endpoint() throws -> Endpoint {
            guard let base = URL(string: url.hasSuffix("/") ? String(url.dropLast()) : url), base.scheme != nil else {
                throw KBError(tr("Colab returned an invalid address", "Colab이 잘못된 주소를 돌려주었습니다"))
            }
            var e = Endpoint(provider: .colab, base: base)
            e.headers = ["X-Colab-Runtime-Proxy-Token": token, "X-Colab-Client-Agent": "kernelbeat"]
            e.query = ["colab-runtime-proxy-token": token]
            e.runtime = id
            e.expires = Date().addingTimeInterval(expires_in)
            return e
        }
    }

    private struct Answer: Decodable { var runtimes: [Runtime]?; var error: String?; var message: String? }
    enum Failure: Error { case notInstalled, needsLogin }

    /// 테스트에서 가짜 어댑터로 바꿀 수 있다.
    private var custom: String? { ProcessInfo.processInfo.environment["KBEAT_COLAB"] }

    func list() async throws -> [Runtime] { try await run(["list"]).runtimes ?? [] }
    func create(_ accelerator: String) async throws -> Runtime {
        guard let made = try await run(["new", accelerator]).runtimes?.first else {
            throw KBError(tr("Colab did not return a runtime", "Colab이 런타임을 돌려주지 않았습니다"))
        }
        return made
    }
    func stop(_ id: String) async throws { _ = try await run(["stop", id]) }

    static func writeScript() throws {
        try KBPaths.prepare()
        try Data(PackageResources.colab_adapter_py).write(to: ColabPaths.script, options: .atomic)
    }

    private func run(_ arguments: [String]) async throws -> Answer {
        let process = Process()
        if let custom {
            process.executableURL = URL(filePath: custom)
            process.arguments = arguments
        } else {
            guard FileManager.default.isExecutableFile(atPath: ColabPaths.python.path) else { throw Failure.notInstalled }
            try Self.writeScript()
            process.executableURL = ColabPaths.python
            process.arguments = ["-I", ColabPaths.script.path] + arguments
        }
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let data = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Data, Error>) in
            do {
                try process.run()
                DispatchQueue.global().async {
                    let data = output.fileHandleForReading.readDataToEndOfFile()
                    process.waitUntilExit()
                    c.resume(returning: data)
                }
            } catch { c.resume(throwing: error) }
        }
        guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else {
            throw KBError(tr("The Colab adapter failed to start. Run `kbeat colab setup` again.", "Colab 어댑터를 실행하지 못했습니다. `kbeat colab setup`을 다시 실행해 주세요."))
        }
        switch answer.error {
        case nil: return answer
        case "login": throw Failure.needsLogin
        case "too_many": throw KBError(tr("Colab's limit on open runtimes is reached. Close one and try again.", "Colab에서 열 수 있는 런타임 수를 넘었습니다. 하나를 닫고 다시 시도해 주세요."))
        default: throw KBError("Colab: \(answer.message ?? "")")
        }
    }
}
