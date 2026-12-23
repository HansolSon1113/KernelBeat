import Foundation
import KBProtocol

struct JupyterAPI: Sendable {
    struct Kernel: Decodable, Sendable {
        var id: String
        var name: String?
        var last_activity: String?
    }

    enum Failure: Error { case rejected(Int), unreachable(String) }

    let endpoint: Endpoint
    let session: URLSession

    @discardableResult
    private func send(_ path: String, method: String = "GET", body: Data? = nil) async throws -> Data {
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: endpoint.request(path, method: method, body: body))
        } catch let error as URLError {
            throw Failure.unreachable(endpoint.redact(error.localizedDescription))
        }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw Failure.rejected(code) }
        return data
    }

    func kernels() async throws -> [Kernel] {
        let data = try await send("api/kernels")
        guard let list = try? JSONDecoder().decode([Kernel].self, from: data) else {
            throw Failure.unreachable(tr("This is not a Jupyter server", "Jupyter 서버의 응답이 아닙니다"))
        }
        return list
    }

    func create() async throws -> Kernel {
        try JSONDecoder().decode(Kernel.self, from: await send("api/kernels", method: "POST", body: Data("{}".utf8)))
    }

    func restart(_ id: String) async throws { try await send("api/kernels/\(id)/restart", method: "POST", body: Data("{}".utf8)) }
    func interrupt(_ id: String) async throws { try await send("api/kernels/\(id)/interrupt", method: "POST", body: Data("{}".utf8)) }
}
