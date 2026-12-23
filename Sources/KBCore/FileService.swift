import Foundation
import KBProtocol

/// 원격 커널의 파일을 다룬다. 전송은 한 번에 하나씩 순서대로 한다.
///
/// Jupyter는 커널 출력을 초당 1MB로 제한하고 넘치면 버린다. 그래서 내려받기는 서버의 HTTP 파일 전송을 먼저 쓰고,
/// 프록시가 막으면 제한에 맞춰 천천히 커널 출력으로 받는다. 올리기는 제한이 없는 커널 입력으로 나눠 보낸다.
public actor FileService {
    private let engine: Engine
    private let onEvent: Engine.Event
    private var transfers: [Transfer] = []
    private var tail: Task<Void, Never>?
    private var cancelled: Set<String> = []
    private var nextID = 1
    private var lastEvent = Date.distantPast
    /// 커널 부팅별 Jupyter 루트 폴더. nil이 저장돼 있으면 HTTP를 쓸 수 없다는 뜻이다.
    private var roots: [String: String?] = [:]

    static let writeChunk = 2 * 1024 * 1024, readChunk = 512 * 1024
    /// base64로 부풀어도 초당 1MB를 넘지 않는 속도.
    static let readRate = 620_000.0

    public init(engine: Engine, onEvent: @escaping Engine.Event) {
        self.engine = engine
        self.onEvent = onEvent
    }

    // MARK: 폴더

    private func ask<T: Decodable>(_ action: String, _ args: [JSONValue], as type: T.Type = JSONValue.self) async throws -> T {
        let value = try await engine.call(RuntimeCode.files(action, args)).value
        if let error = value?["error"]?.stringValue { throw KBError(error) }
        return try (value?["ok"] ?? .null).decode(type)
    }

    public func list(_ path: String?) async throws -> RemoteFolder {
        try await ask("list", [path.map { .string($0) } ?? .null], as: RemoteFolder.self)
    }
    public func delete(_ paths: [String]) async throws { _ = try await ask("delete", [.array(paths.map { .string($0) })]) }
    public func rename(_ path: String, to: String) async throws { _ = try await ask("rename", [.string(path), .string(to)]) }
    public func makeFolder(_ path: String) async throws { _ = try await ask("mkdir", [.string(path)]) }

    // MARK: 전송

    public func all() -> [Transfer] { transfers }

    public func clear() { transfers.removeAll { !$0.isActive }; announce(force: true) }

    public func cancel(_ id: String) {
        guard let i = transfers.firstIndex(where: { $0.id == id }), transfers[i].isActive else { return }
        cancelled.insert(id)
        if transfers[i].state == .waiting { transfers[i].state = .cancelled }
        announce(force: true)
    }

    /// 원격 파일이나 폴더를 `folder` 안으로 내려받는다. `name`을 주면 그 이름으로 저장한다.
    public func download(_ remote: String, into folder: String, name: String?, overwrite: Bool) throws -> Transfer {
        let title = name ?? (remote as NSString).lastPathComponent
        guard Self.safe(title) else { throw KBError(tr("Invalid file name: \(title)", "쓸 수 없는 파일 이름입니다: \(title)")) }
        let local = URL(filePath: folder).appending(path: title).path
        if !overwrite, FileManager.default.fileExists(atPath: local) {
            throw KBError(tr("Already exists on this Mac: \(local)", "이 맥에 이미 있습니다: \(local)"))
        }
        return enqueue(Transfer(id: newID(), direction: .download, name: title, remote: remote, local: local))
    }

    public func upload(_ local: String, into folder: String, overwrite: Bool) async throws -> Transfer {
        let url = URL(filePath: local), name = Self.composed(url.lastPathComponent)
        guard FileManager.default.isReadableFile(atPath: local) else { throw KBError(tr("Cannot read \(local)", "\(local)을 읽을 수 없습니다")) }
        let remote = (folder as NSString).appendingPathComponent(name)
        if !overwrite, !(try await ask("check", [[.string(remote)]], as: [String].self)).isEmpty {
            throw KBError(tr("Already exists on the kernel: \(remote)", "커널에 이미 있습니다: \(remote)"))
        }
        return enqueue(Transfer(id: newID(), direction: .upload, name: name, remote: remote, local: local))
    }

    /// 끝난 전송의 결과를 기다린다.
    public func wait(_ id: String, timeout: Double) async -> Transfer? {
        let deadline = Date().addingTimeInterval(timeout)
        while let t = transfers.first(where: { $0.id == id }), t.isActive, Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
        return transfers.first { $0.id == id }
    }

    private func newID() -> String { defer { nextID += 1 }; return "t\(nextID)" }

    private func enqueue(_ transfer: Transfer) -> Transfer {
        transfers.append(transfer)
        if transfers.count > 50 { transfers.removeAll { !$0.isActive && $0.id != transfer.id } }
        announce(force: true)
        let before = tail
        tail = Task { await before?.value; await self.perform(transfer.id) }
        return transfer
    }

    private struct Stopped: Error {}

    private func perform(_ id: String) async {
        guard let t = transfers.first(where: { $0.id == id }), t.state == .waiting else { return }
        update(id) { $0.state = .running }
        do {
            switch t.direction {
            case .download: try await receive(t)
            case .upload: try await send(t)
            }
            update(id) { $0.state = .done; $0.done = $0.total }
        } catch is Stopped {
            update(id) { $0.state = .cancelled }
        } catch {
            update(id) { $0.state = .failed; $0.error = Endpoint.redactURLs(error.localizedDescription) }
        }
        cancelled.remove(id)
        announce(force: true)
    }

    private func update(_ id: String, _ change: (inout Transfer) -> Void) {
        if let i = transfers.firstIndex(where: { $0.id == id }) { change(&transfers[i]) }
    }

    private func progress(_ id: String, base: Int, done: Int, since: Date) throws {
        if cancelled.contains(id) { throw Stopped() }
        update(id) {
            $0.done = base + done
            let seconds = Date().timeIntervalSince(since)
            if seconds > 0.5 { $0.speed = Double(done) / seconds }
        }
        announce(force: false)
    }

    private func announce(force: Bool) {
        guard force || Date().timeIntervalSince(lastEvent) > 0.25 else { return }
        lastEvent = Date()
        if let body = try? JSONValue.encode(transfers) { onEvent("transfers", body) }
    }

    // MARK: 내려받기

    private struct Walk: Decodable { var path: String; var dir: Bool; var files: [RemoteFile] }

    /// 원격이 알려 준 이름이 저장 폴더 밖을 가리키지 못하게 한다.
    static func safe(_ relative: String) -> Bool {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false)
        return !relative.isEmpty && parts.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }
    }

    private func receive(_ t: Transfer) async throws {
        let walk = try await ask("walk", [.string(t.remote)], as: Walk.self)
        let total = walk.files.reduce(0) { $0 + $1.bytes }
        update(t.id) { $0.total = total; $0.files = walk.files.count }
        let target = URL(filePath: t.local)
        if let free = try? target.deletingLastPathComponent().resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage,
           Int64(total) > free {
            throw KBError(tr("Not enough space on this Mac (\(formatBytes(total)) needed)", "이 맥의 저장 공간이 부족합니다 (\(formatBytes(total)) 필요)"))
        }
        // 다 받을 때까지는 임시 이름으로 둬서 반쯤 받은 파일을 완성된 것으로 착각하지 않게 한다.
        let staging = target.deletingLastPathComponent().appending(path: ".\(target.lastPathComponent).\(t.id)-\(UUID().uuidString.prefix(6)).kbpart")
        defer { try? FileManager.default.removeItem(at: staging) }
        var base = 0
        if walk.dir {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
            for file in walk.files {
                guard Self.safe(file.name) else { throw KBError(tr("Invalid file name: \(file.name)", "쓸 수 없는 파일 이름입니다: \(file.name)")) }
                let local = staging.appending(path: file.name)
                try FileManager.default.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
                try await receive((walk.path as NSString).appendingPathComponent(file.name), size: file.bytes, to: local, t.id, base: base)
                base += file.bytes
            }
        } else {
            try await receive(walk.path, size: walk.files.first?.bytes ?? 0, to: staging, t.id, base: 0)
        }
        if FileManager.default.fileExists(atPath: target.path) { _ = try FileManager.default.replaceItemAt(target, withItemAt: staging) }
        else { try FileManager.default.moveItem(at: staging, to: target) }
    }

    private func receive(_ path: String, size: Int, to local: URL, _ id: String, base: Int) async throws {
        if cancelled.contains(id) { throw Stopped() }
        // 작은 파일은 커널로 바로 받는 편이 빠르다.
        if size > 200_000, let root = await httpRoot(), path.hasPrefix(root + "/") || root == "/" {
            let relative = String(path.dropFirst(root == "/" ? 1 : root.count + 1))
            let hidden = relative.split(separator: "/").contains { $0.hasPrefix(".") }
            if !hidden, try await receiveHTTP(relative, size: size, to: local, id, base: base) { return }
        }
        try await receiveKernel(path, to: local, id, base: base)
    }

    /// 성공하면 참. 서버가 거절하거나 크기가 맞지 않으면 거짓을 돌려줘 다른 방법을 쓰게 한다.
    private func receiveHTTP(_ relative: String, size: Int, to local: URL, _ id: String, base: Int) async throws -> Bool {
        guard let (endpoint, session) = await engine.http() else { return false }
        var request = endpoint.request("files/" + relative)
        request.timeoutInterval = 60
        let since = Date()
        let box = DownloadBox()
        let task = session.downloadTask(with: request) { url, response, _ in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
            // 완료 처리기가 끝나면 임시 파일이 지워지므로 여기서 옮긴다.
            box.finish(ok && url.map { (try? FileManager.default.moveItem(at: $0, to: local)) != nil } == true)
        }
        task.resume()
        while true {
            if let ok = box.result {
                let got = (try? FileManager.default.attributesOfItem(atPath: local.path)[.size] as? Int) ?? nil
                if ok, got == size { return true }
                try? FileManager.default.removeItem(at: local)
                return false
            }
            do { try progress(id, base: base, done: Int(task.countOfBytesReceived), since: since) }
            catch { task.cancel(); throw error }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private func receiveKernel(_ path: String, to local: URL, _ id: String, base: Int) async throws {
        guard FileManager.default.createFile(atPath: local.path, contents: nil) else { throw KBError(tr("Cannot write \(local.path)", "\(local.path)에 쓸 수 없습니다")) }
        let handle = try FileHandle(forWritingTo: local)
        defer { try? handle.close() }
        let since = Date()
        var offset = 0, size: Int?, misses = 0
        while size == nil || offset < size! {
            if cancelled.contains(id) { throw Stopped() }
            let frame: Frame
            do { frame = try await engine.call(RuntimeCode.read(path, offset: offset, limit: Self.readChunk)) }
            catch Frame.Failure.missing where misses < 5 {      // 다른 출력과 겹쳐 제한에 걸린 경우
                misses += 1
                try await Task.sleep(for: .seconds(3))
                continue
            }
            if let error = frame.value?["error"]?.stringValue { throw KBError(error) }
            guard let chunk = frame.base64.flatMap({ Data(base64Encoded: $0) }), let now = frame.size else {
                throw KBError(tr("Could not read \(path)", "\(path)을 읽지 못했습니다"))
            }
            if let size, size != now { throw KBError(tr("The file changed while downloading", "내려받는 동안 파일이 바뀌었습니다")) }
            size = now
            misses = 0
            try handle.write(contentsOf: chunk)
            offset += chunk.count
            if chunk.isEmpty && offset < now { throw KBError(tr("The file changed while downloading", "내려받는 동안 파일이 바뀌었습니다")) }
            try progress(id, base: base, done: offset, since: since)
            // 처음 1.5MB는 여유분으로 바로 받고, 그 뒤로는 제한 속도에 맞춘다.
            let ahead = Double(offset - 1_500_000) / Self.readRate - Date().timeIntervalSince(since)
            if ahead > 0, offset < now { try await Task.sleep(for: .seconds(ahead)) }
        }
    }

    /// Jupyter가 HTTP로 내주는 루트 폴더를 알아낸다. 커널의 절대 경로와 서버 경로의 관계는 제공자마다 다르다.
    private func httpRoot() async -> String? {
        guard ProcessInfo.processInfo.environment["KBEAT_NO_HTTP_FILES"] == nil, let boot = await engine.bootID() else { return nil }
        if let known = roots[boot] { return known }
        var found: String?
        if let marker = try? await ask("marker", [true], as: String.self), let (endpoint, session) = await engine.http() {
            var folder = (marker as NSString).deletingLastPathComponent
            while true {
                let relative = String(marker.dropFirst(folder == "/" ? 1 : folder.count + 1))
                if let (data, response) = try? await session.data(for: endpoint.request("files/" + relative)),
                   (response as? HTTPURLResponse)?.statusCode == 200, data == Data(boot.utf8) { found = folder; break }
                if folder == "/" { break }
                folder = (folder as NSString).deletingLastPathComponent
            }
            _ = try? await ask("marker", [false])
        }
        roots[boot] = .some(found)
        return found
    }

    // MARK: 올리기

    /// macOS는 한글 이름을 자모로 풀어 돌려준다. 그대로 보내면 리눅스에서 다른 이름이 되므로 합쳐서 보낸다.
    static func composed(_ name: String) -> String { name.precomposedStringWithCanonicalMapping }

    private func send(_ t: Transfer) async throws {
        let source = URL(filePath: t.local)
        var files: [(url: URL, remote: String, size: Int)] = []
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        let info = try source.resourceValues(forKeys: keys)
        if info.isDirectory == true {
            guard let walker = FileManager.default.enumerator(at: source.standardizedFileURL, includingPropertiesForKeys: Array(keys),
                                                               options: .producesRelativePathURLs) else {
                throw KBError(tr("Cannot read \(t.local)", "\(t.local)을 읽을 수 없습니다"))
            }
            while let url = walker.nextObject() as? URL {
                let v = try url.resourceValues(forKeys: keys)
                guard v.isRegularFile == true, url.lastPathComponent != ".DS_Store" else { continue }
                files.append((url, (t.remote as NSString).appendingPathComponent(Self.composed(url.relativePath)), v.fileSize ?? 0))
            }
            if files.isEmpty { throw KBError(tr("The folder is empty", "폴더가 비어 있습니다")) }
        } else { files = [(source, t.remote, info.fileSize ?? 0)] }

        let total = files.reduce(0) { $0 + $1.size }
        update(t.id) { $0.total = total; $0.files = files.count }
        let since = Date()
        var base = 0
        for file in files {
            let handle = try FileHandle(forReadingFrom: file.url)
            defer { try? handle.close() }
            let token = String(UUID().uuidString.prefix(8))
            var offset = 0
            do {
                repeat {
                    if cancelled.contains(t.id) { throw Stopped() }
                    let chunk = try handle.read(upToCount: Self.writeChunk) ?? Data()
                    guard !chunk.isEmpty || file.size == 0 else { throw KBError(tr("The file changed while uploading", "올리는 동안 파일이 바뀌었습니다")) }
                    offset = try await ask("write", [.string(file.remote), .string(token), .int(offset), .string(chunk.base64EncodedString()), .int(file.size)], as: Int.self)
                    try progress(t.id, base: 0, done: base + min(offset, file.size), since: since)
                } while offset < file.size
            } catch {
                _ = try? await ask("discard", [.string(file.remote), .string(token)])
                throw error
            }
            base += file.size
        }
    }
}

private final class DownloadBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool?
    var result: Bool? { lock.withLock { value } }
    func finish(_ ok: Bool) { lock.withLock { value = ok } }
}
