import Foundation
import KBProtocol

/// 커널 채널 WebSocket. 코드를 실행하고 그 실행이 낸 출력만 모아 돌려준다.
actor KernelSocket {
    enum Failure: Error {
        case closed
        case raised(name: String, message: String)
        /// 서버가 WebSocket 연결을 받아 주지 않았다. HTTP 상태를 알 수 있으면 함께 담는다.
        case refused(status: Int?, reason: String)
    }

    private struct Execution {
        var output = ""
        var failure: Failure?
        var replied = false
        var idle = false
        var continuation: CheckedContinuation<String, Error>
    }

    private let task: URLSessionWebSocketTask
    private let session: String
    private var running: [String: Execution] = [:]
    private var closed = false
    private let onClose: @Sendable () -> Void
    private let opening = Opening()
    /// ping에 답하지 않는 프록시(캐글 등)가 있다. 한 번이라도 답한 서버에서만 ping을 생존 확인에 쓴다.
    private var answersPing = false

    init(request: URLRequest, session: String, using urlSession: URLSession, onClose: @escaping @Sendable () -> Void) {
        self.session = session
        self.onClose = onClose
        task = urlSession.webSocketTask(with: request)
        task.maximumMessageSize = 64 * 1024 * 1024
    }

    func open() async throws {
        task.delegate = opening
        task.resume()
        do { try await opening.wait(seconds: 30) }
        catch {
            closed = true
            task.cancel(with: .goingAway, reason: nil)
            let status = (task.response as? HTTPURLResponse)?.statusCode
            throw Failure.refused(status: status == 101 ? nil : status, reason: error.localizedDescription)
        }
        Task { await receive() }
        Task { await heartbeat() }
    }

    /// 응답이 오면 참, 15초 안에 오지 않으면 거짓. 연결 오류는 던진다.
    private func ping() async throws -> Bool {
        let task = task
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Bool, Error>) in
            // URLSession이 콜백을 두 번 부르는 경우가 있어 한 번만 이어 준다.
            let once = Once()
            task.sendPing { error in
                guard once.first() else { return }
                if let error { c.resume(throwing: error) } else { c.resume(returning: true) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
                if once.first() { c.resume(returning: false) }
            }
        }
    }

    /// 노트북이 잠들었다 깨면 소켓이 끊긴 줄 모르고 남을 수 있어 주기적으로 확인한다.
    private func heartbeat() async {
        while !closed {
            do {
                if try await ping() { answersPing = true } else if answersPing { close(); return }
            } catch { close(); return }
            try? await Task.sleep(for: .seconds(20))
        }
    }

    private func receive() async {
        while !closed {
            do {
                switch try await task.receive() {
                case .string(let text): handle(Data(text.utf8))
                case .data(let data): handle(data)
                @unknown default: break
                }
            } catch {
                close()
                return
            }
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        task.cancel(with: .goingAway, reason: nil)
        let waiting = running.values
        running = [:]
        waiting.forEach { $0.continuation.resume(throwing: Failure.closed) }
        onClose()
    }

    func execute(_ code: String) async throws -> String {
        guard !closed else { throw Failure.closed }
        let id = UUID().uuidString
        let message: JSONValue = [
            "header": [
                "msg_id": .string(id), "session": .string(session), "username": "kernelbeat", "version": "5.3",
                "msg_type": "execute_request", "date": .string(Date().ISO8601Format()),
            ],
            "parent_header": [:], "metadata": [:], "channel": "shell", "buffers": [],
            "content": [
                "code": .string(code), "silent": false, "store_history": false, "user_expressions": [:],
                "allow_stdin": false, "stop_on_error": false,
            ],
        ]
        let text = String(decoding: try JSONEncoder().encode(message), as: UTF8.self)
        return try await withCheckedThrowingContinuation { continuation in
            running[id] = Execution(continuation: continuation)
            Task {
                do { try await task.send(.string(text)) } catch { close() }
            }
        }
    }

    private struct Message: Decodable {
        struct Header: Decodable { var msg_id: String?; var msg_type: String? }
        struct Content: Decodable {
            var text: String?
            var name: String?
            var status: String?
            var ename: String?
            var evalue: String?
            var execution_state: String?
        }
        var header: Header
        var parent_header: Header?
        var content: Content
    }

    private func handle(_ data: Data) {
        guard let message = try? JSONDecoder().decode(Message.self, from: data),
              let parent = message.parent_header?.msg_id, var execution = running[parent] else { return }
        switch message.header.msg_type {
        case "stream" where message.content.name == "stdout":
            execution.output += message.content.text ?? ""
        case "execute_reply":
            execution.replied = true
            if message.content.status != "ok" {
                execution.failure = .raised(name: message.content.ename ?? message.content.status ?? "Error",
                                            message: message.content.evalue ?? "")
            }
        case "status" where message.content.execution_state == "idle":
            execution.idle = true
        default: return
        }
        // 응답과 출력은 다른 채널로 오므로 둘 다 끝나야 출력이 모두 도착한 것이다.
        if execution.replied && execution.idle {
            running[parent] = nil
            if let failure = execution.failure { execution.continuation.resume(throwing: failure) }
            else { execution.continuation.resume(returning: execution.output) }
        } else {
            running[parent] = execution
        }
    }
}

private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    func first() -> Bool { lock.withLock { defer { used = true }; return !used } }
}

/// WebSocket 연결이 승인되거나 거절된 순간을 알려 준다.
private final class Opening: NSObject, URLSessionWebSocketDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Void, Error>?
    private var waiter: CheckedContinuation<Void, Error>?

    private func finish(_ new: Result<Void, Error>) {
        let resume = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            guard result == nil else { return nil }
            result = new
            defer { waiter = nil }
            return waiter
        }
        resume?.resume(with: new)
    }

    func wait(seconds: Double) async throws {
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { self.finish(.failure(URLError(.timedOut))) }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let ready = lock.withLock { () -> Result<Void, Error>? in
                if result == nil { waiter = c }
                return result
            }
            if let ready { c.resume(with: ready) }
        }
    }

    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didOpenWithProtocol protocol: String?) { finish(.success(())) }
    func urlSession(_ session: URLSession, webSocketTask: URLSessionWebSocketTask, didCloseWith code: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        finish(.failure(URLError(.networkConnectionLost)))
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        finish(.failure(error ?? URLError(.networkConnectionLost)))
    }
}
