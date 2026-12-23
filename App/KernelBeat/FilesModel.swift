import AppKit
import KBProtocol
import SwiftUI

/// 원격 폴더 하나와 전송 목록.
@Observable
final class FilesModel {
    enum Sort { case name, size, modified }
    enum Prompt: Identifiable {
        case newFolder, rename(RemoteFile), delete([String]), replace([URL], names: [String])
        var id: String {
            switch self {
            case .newFolder: "new"
            case .rename(let f): "rename-\(f.name)"
            case .delete: "delete"
            case .replace: "replace"
            }
        }
    }

    private(set) var folder: RemoteFolder?
    private(set) var loading = false
    private(set) var transfers: [Transfer] = []
    var selection: Set<String> = []
    var sort = Sort.name { didSet { if sort == oldValue { ascending.toggle() } else { ascending = sort == .name } } }
    private(set) var ascending = true
    var prompt: Prompt?
    var text = ""
    var preview: URL?
    var failure: String?
    private var anchor: String?
    @ObservationIgnored var client: () -> DaemonClient? = { nil }

    static let previewLimit = 50_000_000

    var entries: [RemoteFile] {
        let all = folder?.entries ?? []
        let sorted: [RemoteFile] = switch sort {
        case .name: all.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .size: all.sorted { $0.bytes < $1.bytes }
        case .modified: all.sorted { $0.modified < $1.modified }
        }
        let ordered = ascending ? sorted : sorted.reversed()
        return ordered.filter(\.dir) + ordered.filter { !$0.dir }
    }

    var selected: [RemoteFile] { entries.filter { selection.contains($0.name) } }

    func reset() { folder = nil; selection = []; failure = nil }

    func receive(_ new: [Transfer]) {
        let finished = Set(new.filter { $0.direction == .upload && $0.state == .done }.map(\.id))
            .subtracting(transfers.filter { $0.state == .done }.map(\.id))
        transfers = new.filter { !$0.local.hasPrefix(Self.previewFolder.path) }
        if !finished.isEmpty { open(folder?.path) }
    }

    // MARK: 탐색

    func open(_ path: String?) {
        loading = true
        Task {
            defer { loading = false }
            guard let client = client() else { return }
            do {
                let new = try await client.call("files.list", path.map { ["path": .string($0)] } ?? [:]).decode(RemoteFolder.self)
                if new.path != folder?.path { selection = [] }
                folder = new
                selection.formIntersection(new.entries.map(\.name))
                failure = nil
            } catch { failure = error.localizedDescription }
        }
    }

    func click(_ file: RemoteFile, flags: NSEvent.ModifierFlags) {
        if flags.contains(.command) {
            if selection.remove(file.name) == nil { selection.insert(file.name) }
        } else if flags.contains(.shift), let anchor {
            let names = entries.map(\.name)
            if let a = names.firstIndex(of: anchor), let b = names.firstIndex(of: file.name) { selection = Set(names[min(a, b)...max(a, b)]) }
            return
        } else { selection = [file.name] }
        anchor = file.name
    }

    func activate(_ file: RemoteFile) {
        guard let folder else { return }
        if file.dir { open(folder.path(of: file.name)) } else { show(file) }
    }

    // MARK: 동작

    private func perform(refresh: Bool = true, _ action: @escaping (DaemonClient) async throws -> Void) {
        Task {
            guard let client = client() else { return }
            do { failure = nil; try await action(client) } catch { failure = error.localizedDescription }
            if refresh { let keep = failure; open(folder?.path); if let keep { try? await Task.sleep(for: .milliseconds(400)); failure = keep } }
        }
    }

    func makeFolder(_ name: String) {
        guard let folder, valid(name) else { return }
        perform { try await $0.call("files.mkdir", ["path": .string(folder.path(of: name))]) }
    }

    func rename(_ file: RemoteFile, to name: String) {
        guard let folder, name != file.name, valid(name) else { return }
        perform { try await $0.call("files.rename", ["path": .string(folder.path(of: file.name)), "to": .string(folder.path(of: name))]) }
    }

    private func valid(_ name: String) -> Bool {
        if name.isEmpty || name.contains("/") || name == "." || name == ".." {
            failure = tr("That name cannot be used", "쓸 수 없는 이름입니다")
            return false
        }
        return true
    }

    func delete(_ names: [String]) {
        guard let folder else { return }
        perform { try await $0.call("files.delete", ["paths": .array(names.map { .string(folder.path(of: $0)) })]) }
    }

    func chooseUpload() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = tr("Upload", "올리기")
        if panel.runModal() == .OK { upload(panel.urls) }
    }

    func upload(_ urls: [URL], replacing: Bool = false) {
        guard let folder, !urls.isEmpty else { return }
        let existing = Set(folder.entries.map(\.name))
        let clash = urls.map { $0.lastPathComponent.precomposedStringWithCanonicalMapping }.filter(existing.contains)
        if !replacing, !clash.isEmpty { prompt = .replace(urls, names: clash); return }
        perform(refresh: false) { client in
            for url in urls {
                try await client.call("files.upload", ["path": .string(url.path), "folder": .string(folder.path), "overwrite": .bool(replacing)])
            }
        }
    }

    func download() {
        guard let folder else { return }
        let files = selected
        if files.count == 1, let file = files.first {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = file.name
            guard panel.runModal() == .OK, let url = panel.url else { return }      // 덮어쓰기는 패널이 묻는다
            fetch([(folder.path(of: file.name), url.lastPathComponent)], into: url.deletingLastPathComponent(), overwrite: true)
        } else if !files.isEmpty {
            let panel = NSOpenPanel()
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.canCreateDirectories = true
            panel.prompt = tr("Download Here", "여기에 받기")
            guard panel.runModal() == .OK, let target = panel.url else { return }
            // 이미 있는 이름은 건드리지 않고 번호를 붙인다.
            let list = files.map { (folder.path(of: $0.name), Self.freeName($0.name, in: target)) }
            fetch(list, into: target, overwrite: false)
        }
    }

    private static func freeName(_ name: String, in folder: URL) -> String {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var candidate = name, n = 2
        while FileManager.default.fileExists(atPath: folder.appending(path: candidate).path) {
            candidate = "\(base) \(n)" + (ext.isEmpty ? "" : ".\(ext)")
            n += 1
        }
        return candidate
    }

    private func fetch(_ list: [(remote: String, name: String)], into folder: URL, overwrite: Bool) {
        perform(refresh: false) { client in
            for item in list {
                try await client.call("files.download", ["path": .string(item.remote), "folder": .string(folder.path),
                                                         "name": .string(item.name), "overwrite": .bool(overwrite)])
            }
        }
    }

    func cancel(_ id: String) { perform(refresh: false) { try await $0.call("files.cancel", ["id": .string(id)]) } }
    func clear() { perform(refresh: false) { try await $0.call("files.clear") } }

    // MARK: 미리보기

    private static var previewFolder: URL { KBPaths.home.appending(path: "preview") }

    /// 원격 파일은 믿을 수 없으므로 앱으로 열지 않고 훑어보기(Quick Look)로만 보여 준다.
    func show(_ file: RemoteFile) {
        guard let folder else { return }
        guard file.bytes <= Self.previewLimit else {
            failure = tr("Too large to preview. Download it instead.", "미리보기에는 너무 큽니다. 내려받아 확인해 주세요.")
            return
        }
        let target = Self.previewFolder.appending(path: UUID().uuidString)
        perform(refresh: false) { [self] client in
            try? FileManager.default.removeItem(at: Self.previewFolder)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let t = try await client.call("files.download", ["path": .string(folder.path(of: file.name)), "folder": .string(target.path)]).decode(Transfer.self)
            let r = try await client.call("files.wait", ["id": .string(t.id), "timeout": 120]).decode(Transfer.self)
            guard r.state == .done else { throw KBError(r.error ?? tr("Could not load the preview", "미리보기를 불러오지 못했습니다")) }
            preview = URL(filePath: r.local)
        }
    }
}
