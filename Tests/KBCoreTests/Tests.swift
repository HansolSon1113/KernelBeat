import Foundation
import KBProtocol
import Testing

@testable import KBCore

@Suite struct EndpointTests {
    @Test func kaggle() throws {
        let e = try Endpoint(pasted: " https://kkb-production.jupyter-proxy.kaggle.net/k/123/eyJabc.def/proxy \n")
        #expect(e.provider == .kaggle)
        #expect(e.base.path == "/k/123/eyJabc.def/proxy")
        #expect(e.displayHost == "kkb-production.jupyter-proxy.kaggle.net")
        #expect(e.request("api/kernels").url?.absoluteString.hasSuffix("/proxy/api/kernels") == true)
        #expect(e.redact("fail \(e.base)") == "fail https://kkb-production.jupyter-proxy.kaggle.net/k/•••/proxy")
    }

    @Test func channelsURL() throws {
        let e = try Endpoint(pasted: "wss://kkb-production.jupyter-proxy.kaggle.net/k/1/tok/proxy/api/kernels/ab-12/channels?session_id=x")
        #expect(e.kernelID == "ab-12")
        #expect(e.base.absoluteString == "https://kkb-production.jupyter-proxy.kaggle.net/k/1/tok/proxy")
        #expect(e.channels(kernel: "ab-12", session: "s").url?.absoluteString ==
            "wss://kkb-production.jupyter-proxy.kaggle.net/k/1/tok/proxy/api/kernels/ab-12/channels?session_id=s")
    }

    @Test func jupyter() throws {
        let e = try Endpoint(pasted: "http://localhost:8888/lab?token=abc123")
        #expect(e.base.absoluteString == "http://localhost:8888")
        #expect(e.token == "abc123")
        #expect(e.redact("token abc123") == "token •••")
        #expect(e.request("api/kernels").url?.absoluteString == "http://localhost:8888/api/kernels")
    }

    @Test func colabTokenStaysOutOfMessages() throws {
        var e = Endpoint(provider: .colab, base: URL(string: "https://8080-gpu.example.com")!)
        e.headers = ["X-Colab-Runtime-Proxy-Token": "tok+en/1"]
        e.query = ["colab-runtime-proxy-token": "tok+en/1"]
        let request = e.channels(kernel: "k", session: "s")
        #expect(request.value(forHTTPHeaderField: "X-Colab-Runtime-Proxy-Token") == "tok+en/1")
        #expect(request.url?.absoluteString.contains("session_id=s") == true)
        #expect(!e.redact("bad tok+en/1 \(request.url!)").contains("tok+en"))
        #expect(try JSONDecoder().decode(Endpoint.self, from: JSONEncoder().encode(e)) == e)
    }

    @Test(arguments: ["", "hello", "http://example.com/", "ftp://localhost/"])
    func rejects(_ text: String) { #expect(throws: KBError.self) { try Endpoint(pasted: text) } }
}

@Suite struct BlockTests {
    @Test func header() throws {
        let b = try Block(name: "t", source: """
            # 일반 주석
            # kb: desc=한글 설명, 쉼표=포함
            # kb: needs=a,b   provides=x params=lr:1e-3,name:adam,flag:True mode=process
            code = 1  # kb: needs=zzz
            """)
        #expect(b.desc == "한글 설명, 쉼표=포함")
        #expect(b.needs == ["a", "b"] && b.provides == ["x"] && b.mode == "process")
        #expect(b.params == ["lr": 0.001, "name": "adam", "flag": true])
        #expect(try Block(name: "t", source: "# kb: params={\"dims\": [1, 2]}").params == ["dims": [1, 2]])
        #expect(throws: KBError.self) { try Block(name: "t", source: "# kb: wat=1") }
        #expect(throws: KBError.self) { try Block(name: "t", source: "# kb: mode=gpu") }
    }

    private let set = BlockSet(blocks: [
        try! Block(name: "a", source: "# kb: params=n:1"), try! Block(name: "b", source: "# kb: needs=a"),
        try! Block(name: "c", source: "# kb: needs=a"), try! Block(name: "d", source: "# kb: needs=b,c"),
    ])

    @Test func order() throws {
        #expect(try set.chain("d").map(\.name) == ["a", "b", "c", "d"])
        #expect(try set.chain("b").map(\.name) == ["a", "b"])
    }

    @Test func freshness() throws {
        let chain = try set.chain("d"), h = set.hashes(chain)
        func run(_ n: String, _ job: String, _ deps: [String: String] = [:], missing: [String] = []) -> BlockRun {
            BlockRun(hash: h[n], job: job, deps: deps, missing: missing)
        }
        var runs = ["a": run("a", "1"), "b": run("b", "2", ["a": "1"]), "c": run("c", "3", ["a": "1"]),
                    "d": run("d", "4", ["b": "2", "c": "3"])]
        #expect(BlockSet.fresh(chain, hashes: h, runs: runs).count == 4)
        // 파라미터가 바뀌면 모두 다시 실행해야 한다.
        #expect(BlockSet.fresh(chain, hashes: set.hashes(chain, overrides: ["n": 2]), runs: runs).isEmpty)
        // 같은 코드라도 상위 블록이 다시 실행됐으면 하위는 옛것이다.
        runs["b"] = run("b", "9", ["a": "1"])
        #expect(BlockSet.fresh(chain, hashes: h, runs: runs) == ["a", "b", "c"])
        runs["a"] = run("a", "1", missing: ["x"])
        #expect(BlockSet.fresh(chain, hashes: h, runs: runs).isEmpty)
    }
}

@Suite struct ProtocolTests {
    @Test func frames() throws {
        let f = try Frame.parse("다른 출력\n<<KB1 {\"kind\":\"reply\",\"value\":\"a KB1>> b\"} KB1>>\n")
        #expect(f.value == "a KB1>> b")
        #expect(throws: Frame.Failure.missing) { try Frame.parse("없음") }
        #expect(throws: Frame.Failure.corrupt) { try Frame.parse("<<KB1 {\"kind\":") }
        #expect(throws: Frame.Failure.corrupt) { try Frame.parse("<<KB1z !!! KB1z>>") }
    }

    @Test func looseRecord() throws {
        let r = try JSONDecoder().decode(LogRecord.self, from: Data(#"{"seq":1,"ts":2,"type":"x.new","step":3.0,"src":7,"level":[],"data":5}"#.utf8))
        #expect(r.type == "x.new" && r.step == 3 && r.src == "7" && r.level == nil && r.data.isEmpty)
    }

    @Test func conditions() throws {
        let r = LogRecord(type: "metric", src: "res.net", step: 500, data: ["val/acc": 0.9, "loss": "NaN"])
        for (text, expected) in [("val/acc>=0.9", true), ("res.net.val/acc>0.9", false), ("step>=500", true),
                                 ("loss<1", false), ("other.val/acc>=0.1", false), ("val/acc < 1e0", true)] {
            #expect(try Condition(text).matches(r) == expected, "\(text)")
        }
        #expect(throws: KBError.self) { try Condition("loss") }
    }

    @Test func reduceKeepsSpikes() {
        var points = (0..<10000).map { SeriesPoint(x: Double($0), y: 1) }
        points[7777].y = 99
        let out = Store.reduce(points, to: 100)
        #expect(out.count <= 100 && out.contains { $0.y == 99 } && out.first?.x == 0 && out.last?.x == 9999)
        #expect(zip(out, out.dropFirst()).allSatisfy { $0.x < $1.x })
    }
}

@Suite struct StoreTests {
    @Test func searchAndDuplicates() throws {
        let store = try Store(path: FileManager.default.temporaryDirectory.appending(path: "\(UUID()).sqlite").path)
        let rows = (1...5).map { LogRecord(seq: $0, job: "j1", type: "log", level: $0 == 3 ? "error" : "info", data: ["text": .string("50% 줄_\($0)")]) }
        #expect(try store.insert(rows, boot: "b").count == 5)
        #expect(try store.insert(rows, boot: "b").isEmpty)
        #expect(try store.insert(rows, boot: "c").count == 5)
        #expect(try store.records(RecordQuery(level: "warn")).count == 2)
        #expect(try store.records(RecordQuery(search: "0% 줄_4")).count == 2)
        #expect(try store.records(RecordQuery(search: "%4")).isEmpty)
        #expect(try store.records(RecordQuery(limit: 2)).map(\.seq) == [4, 5])
        #expect(try store.records(RecordQuery(after: 2, limit: 2)).map(\.id) == [3, 4])
        #expect(try store.lastSeq(boot: "b") == 5)
    }

    @Test func gapsInMetrics() throws {
        let store = try Store(path: FileManager.default.temporaryDirectory.appending(path: "\(UUID()).sqlite").path)
        let values: [JSONValue] = [1, "NaN", 3]
        _ = try store.insert(values.enumerated().map { LogRecord(seq: $0 + 1, job: "j", type: "metric", src: "m", step: $0, data: ["l": $1]) }, boot: "b")
        let s = try store.series(SeriesQuery(jobs: ["j"]))
        #expect(s.count == 1 && s[0].points.map(\.y) == [1, 3] && s[0].last == 3)
    }
}
