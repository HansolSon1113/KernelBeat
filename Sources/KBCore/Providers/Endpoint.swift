import Foundation
import KBProtocol

/// Jupyter 서버 한 곳의 접속 정보. 제공자별 차이는 이 값을 만드는 데까지만 있다.
public struct Endpoint: Sendable, Equatable, Codable {
    public enum Provider: String, Codable, Sendable { case kaggle, colab, jupyter }

    public var provider: Provider
    /// `/api/kernels` 앞까지의 주소. 캐글은 경로에 토큰이 들어 있어 전체가 비밀값이다.
    public var base: URL
    public var token: String?
    public var headers: [String: String] = [:]
    public var kernelID: String?
    /// WebSocket 주소에 덧붙이는 값(Colab 토큰).
    public var query: [String: String] = [:]
    /// Colab 런타임 id와 토큰 만료 시각. 다시 접속할 때 새 토큰을 받는 데 쓴다.
    public var runtime: String?
    public var expires: Date?

    public init(provider: Provider, base: URL, token: String? = nil, headers: [String: String] = [:], kernelID: String? = nil) {
        self.provider = provider; self.base = base; self.token = token; self.headers = headers; self.kernelID = kernelID
    }

    /// 사용자가 붙여넣은 주소를 해석한다. 캐글의 VS Code용 URL, 채널 WebSocket 주소,
    /// `?token=`이 붙은 일반 Jupyter 주소를 모두 받는다.
    public init(pasted text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var parts = URLComponents(string: trimmed), let host = parts.host, !host.isEmpty,
              let scheme = parts.scheme?.lowercased() else {
            throw KBError(tr("Not a valid URL. Paste an address that starts with https://.", "주소 형식이 올바르지 않습니다. https://로 시작하는 주소를 붙여넣어 주세요."))
        }
        switch scheme {
        case "http", "https": break
        case "ws": parts.scheme = "http"
        case "wss": parts.scheme = "https"
        default: throw KBError(tr("Unsupported URL scheme: \(scheme)", "지원하지 않는 주소입니다: \(scheme)"))
        }
        let local = ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)
        guard parts.scheme == "https" || local else {
            throw KBError(tr("Unencrypted http URLs are only allowed for localhost.", "암호화되지 않은 http 주소는 이 컴퓨터(localhost)에서만 쓸 수 있습니다."))
        }
        token = parts.queryItems?.first { $0.name == "token" }?.value
        if token?.isEmpty == true { token = nil }
        parts.query = nil
        parts.fragment = nil
        var path = parts.percentEncodedPath
        if let range = path.range(of: #"/api/kernels/([^/]+)"#, options: .regularExpression) {
            kernelID = String(path[range].dropFirst("/api/kernels/".count))
            path = String(path[..<range.lowerBound])
        }
        if host.hasSuffix("kaggle.net"), let range = path.range(of: #"^/k/[^/]+/[^/]+/proxy"#, options: .regularExpression) {
            path = String(path[range])
        }
        for suffix in ["/lab", "/tree", "/api"] where path.hasSuffix(suffix) { path.removeLast(suffix.count) }
        while path.hasSuffix("/") { path.removeLast() }
        parts.percentEncodedPath = path
        guard let url = parts.url else { throw KBError(tr("Not a valid URL.", "주소 형식이 올바르지 않습니다.")) }
        base = url
        provider = host.hasSuffix("kaggle.net") ? .kaggle : .jupyter
    }

    /// 토큰이 드러나지 않는 표시용 주소.
    public var displayHost: String {
        (base.host() ?? "") + (base.port.map { ":\($0)" } ?? "")
    }

    func request(_ path: String, method: String = "GET", body: Data? = nil) -> URLRequest {
        var request = URLRequest(url: base.appending(path: path), timeoutInterval: 20)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        authorize(&request)
        return request
    }

    func channels(kernel: String, session: String) -> URLRequest {
        var parts = URLComponents(url: base.appending(path: "api/kernels/\(kernel)/channels"), resolvingAgainstBaseURL: false)!
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.queryItems = [URLQueryItem(name: "session_id", value: session)] + query.map { URLQueryItem(name: $0.key, value: $0.value) }
        var request = URLRequest(url: parts.url!, timeoutInterval: 20)
        authorize(&request)
        return request
    }

    private func authorize(_ request: inout URLRequest) {
        if let token { request.setValue("token \(token)", forHTTPHeaderField: "Authorization") }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
    }

    /// 오류 메시지 등에 섞인 비밀값을 가린다.
    public func redact(_ text: String) -> String {
        var out = text
        for secret in [token].compactMap({ $0 }) + Array(headers.values) + Array(query.values) where secret.count > 3 {
            out = out.replacingOccurrences(of: secret, with: "•••")
        }
        return Self.redactURLs(out)
    }

    public static func redactURLs(_ text: String) -> String {
        text.replacingOccurrences(of: #"/k/[^/\s]+/[^/\s]+/proxy"#, with: "/k/•••/proxy", options: .regularExpression)
            .replacingOccurrences(of: #"token=[^&\s"']+"#, with: "token=•••", options: .regularExpression)
    }
}
