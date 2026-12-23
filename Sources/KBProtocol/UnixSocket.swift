import Foundation
import Synchronization

/// 줄바꿈으로 구분한 JSON을 주고받는 유닉스 소켓 연결. 읽기는 전용 스레드가 맡는다.
public final class LineConnection: Sendable {
    private let fd: Int32
    private let closed = Mutex(false)
    private let writeQueue = DispatchQueue(label: "kbeat.socket.write")

    init(fd: Int32) {
        self.fd = fd
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw KBError(tr("Socket path is too long: \(path)", "소켓 경로가 너무 깁니다: \(path)"))
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    public static func connect(path: String) throws -> LineConnection {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = try address(path)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else {
            Darwin.close(fd)
            throw KBError(tr("Cannot connect to the daemon", "데몬에 연결할 수 없습니다"))
        }
        return LineConnection(fd: fd)
    }

    public func start(onLine: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable () -> Void) {
        let thread = Thread { [self] in
            var buffer = Data()
            var chunk = [UInt8](repeating: 0, count: 65536)
            while true {
                let count = read(fd, &chunk, chunk.count)
                if count < 0, errno == EINTR { continue }
                if count <= 0 { break }
                var rest = chunk[0..<count]
                while let newline = rest.firstIndex(of: 10) {
                    buffer.append(contentsOf: rest[..<newline])
                    onLine(buffer)
                    buffer = Data()
                    rest = rest[(newline + 1)...]
                }
                buffer.append(contentsOf: rest)
            }
            close()
            onClose()
            // 쓰기 대기열이 빈 뒤에 닫아야 재사용된 디스크립터에 쓰지 않는다.
            writeQueue.async { Darwin.close(self.fd) }
        }
        thread.name = "kbeat.socket.read"
        thread.start()
    }

    public func send(_ value: some Encodable) {
        guard var data = try? JSONEncoder().encode(value) else { return }
        data.append(10)
        writeQueue.async { [self, data] in
            guard !closed.withLock({ $0 }) else { return }
            data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let count = write(fd, raw.baseAddress! + offset, raw.count - offset)
                    if count < 0, errno == EINTR { continue }
                    if count <= 0 { close(); return }
                    offset += count
                }
            }
        }
    }

    public func close() {
        let first = closed.withLock { done in defer { done = true }; return !done }
        if first { shutdown(fd, SHUT_RDWR) }
    }
}

/// 데몬 쪽 수신 소켓. 같은 사용자의 연결만 받는다.
public final class LineServer: Sendable {
    private let fd: Int32
    private let path: String

    public init(path: String) throws {
        self.path = path
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = try LineConnection.address(path)
        unlink(path)
        let old = umask(0o177)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        umask(old)
        guard result == 0, listen(fd, 16) == 0 else { throw KBError(tr("Cannot open socket: \(path)", "소켓을 열 수 없습니다: \(path)")) }
    }

    public func start(onAccept: @escaping @Sendable (LineConnection) -> Void) {
        let thread = Thread { [fd] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { if errno == EINTR || errno == ECONNABORTED { continue } else { return } }
                var uid = uid_t(), gid = gid_t()
                guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else { Darwin.close(client); continue }
                onAccept(LineConnection(fd: client))
            }
        }
        thread.name = "kbeat.socket.accept"
        thread.start()
    }

    public func stop() {
        Darwin.close(fd)
        unlink(path)
    }
}
