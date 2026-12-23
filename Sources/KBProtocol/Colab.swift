import Foundation

/// Colab 어댑터가 설치되는 자리. 파이썬은 이 폴더의 전용 가상환경에만 설치한다.
public enum ColabPaths {
    public static let package = "google-colab-cli==0.8.1"
    public static var environment: URL { KBPaths.home.appending(path: "colab-venv") }
    public static var python: URL { environment.appending(path: "bin/python") }
    public static var script: URL { KBPaths.home.appending(path: "colab_adapter.py") }
}

/// 앱과 CLI에 보여 주는 런타임. 토큰은 데몬 밖으로 내보내지 않는다.
public struct ColabRuntime: Codable, Sendable, Hashable, Identifiable {
    public var id: String
    public var accelerator: String
    public init(id: String, accelerator: String) { self.id = id; self.accelerator = accelerator }
    public var title: String { accelerator == "NONE" ? "CPU" : accelerator }
}

public struct ColabStatus: Codable, Sendable {
    /// setup(미설치), login(로그인 필요), ready
    public var state: String
    public var runtimes: [ColabRuntime]
    public init(state: String, runtimes: [ColabRuntime] = []) { self.state = state; self.runtimes = runtimes }
}
