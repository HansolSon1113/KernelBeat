import KBProtocol
import QuickLook
import SwiftUI

/// 원격 폴더의 파일 목록. 보이는 줄만 만들어 항목이 많아도 가볍다.
struct FilesView: View {
    @Environment(AppModel.self) private var model
    var inset: Double
    @State private var offset = 0.0

    static let rowHeight = 30.0, top = 168.0, bottom = 110.0

    var body: some View {
        let files = model.files, entries = files.entries
        GeometryReader { proxy in
            let size = proxy.size
            let height = Self.top + Double(entries.count) * Self.rowHeight + Self.bottom
            let limit = max(0, height - size.height), y = min(offset, limit)
            let first = max(0, Int((y - Self.top) / Self.rowHeight))
            let last = min(entries.count, max(first, Int((y + size.height - Self.top) / Self.rowHeight) + 1))

            ZStack(alignment: .topLeading) {
                Color.clear.contentShape(.rect).onTapGesture { files.selection = [] }
                ForEach(first < last ? Array(entries[first..<last].enumerated()) : [], id: \.element.name) { i, file in
                    FileRow(file: file).frame(height: Self.rowHeight)
                        .offset(y: Self.top + Double(first + i) * Self.rowHeight - y)
                }
                .padding(.leading, inset).padding(.trailing, 36)
                header.padding(.leading, inset).padding(.trailing, 36).frame(width: size.width, height: Self.top - 6, alignment: .bottom)
                    .background(Palette.surface)
                if let note = note(entries.isEmpty) {
                    Text(note).font(.system(size: 13)).foregroundStyle(Palette.secondary).padding(.leading, inset).padding(.top, Self.top + 12)
                }
            }
            .clipped()
            .overlay(alignment: .topTrailing) { ScrollMark(offset: y, height: height, viewport: size.height) }
            .onWheel { offset = min(max(0, y + $0), limit) }
        }
        .onChange(of: files.folder?.path) { offset = 0 }
        .task(id: model.snapshot.runtime?.boot) {
            if model.snapshot.link == .online { files.open(files.folder?.path) } else if model.snapshot.link != .reconnecting { files.reset() }
        }
    }

    private func note(_ empty: Bool) -> String? {
        if model.files.folder == nil {
            return model.snapshot.link == .online ? tr("Loading files", "파일을 불러오는 중") : tr("Connect a kernel to see its files.", "커널을 연결하면 파일이 표시됩니다.")
        }
        return empty ? tr("This folder is empty. Drop files here to upload them.", "빈 폴더입니다. 파일을 끌어다 놓으면 올라갑니다.") : nil
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let folder = model.files.folder {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    ForEach(Array(crumbs(folder.path).enumerated()), id: \.offset) { i, crumb in
                        if i > 0 { Text("/").foregroundStyle(Palette.secondary) }
                        Button(crumb.name) { model.files.open(crumb.path) }.buttonStyle(.plain)
                            .foregroundStyle(crumb.path == folder.path ? Palette.ink : Palette.secondary)
                    }
                    Spacer(minLength: 20)
                    ForEach(folder.places.filter { $0 != folder.path }, id: \.self) { place in
                        Button((place as NSString).lastPathComponent) { model.files.open(place) }.buttonStyle(.plain)
                            .font(.system(size: 12)).foregroundStyle(Palette.secondary).help(place).padding(.leading, 10)
                    }
                }
                .font(.system(size: 19, weight: .semibold)).lineLimit(1)
                HStack(spacing: 16) {
                    column(tr("Name", "이름"), .name).frame(maxWidth: .infinity, alignment: .leading)
                    column(tr("Size", "크기"), .size).frame(width: 90, alignment: .trailing)
                    column(tr("Modified", "수정 시각"), .modified).frame(width: 130, alignment: .trailing)
                }
                .font(.system(size: 11)).padding(.horizontal, 10)
            }
        }
        .padding(.bottom, 4)
    }

    private func column(_ title: String, _ sort: FilesModel.Sort) -> some View {
        Button { model.files.sort = sort } label: {
            Text(title + (model.files.sort == sort ? (model.files.ascending ? " ↑" : " ↓") : "")).foregroundStyle(Palette.secondary).contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    /// 긴 경로는 마지막 네 단계만 보여 준다.
    private func crumbs(_ path: String) -> [(name: String, path: String)] {
        var out: [(String, String)] = [], current = path
        while current != "/", !current.isEmpty {
            out.insert(((current as NSString).lastPathComponent, current), at: 0)
            current = (current as NSString).deletingLastPathComponent
        }
        if out.count > 4 { return [("…", out[out.count - 5].1)] + out.suffix(4) }
        return [("/", "/")] + out
    }
}

private struct FileRow: View {
    @Environment(AppModel.self) private var model
    var file: RemoteFile

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    var body: some View {
        let files = model.files, chosen = files.selection.contains(file.name)
        HStack(spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: file.dir ? "folder.fill" : icon).font(.system(size: 13)).frame(width: 18)
                    .foregroundStyle(file.dir ? Palette.ink : Palette.secondary)
                Text(file.name).lineLimit(1).truncationMode(.middle)
                if file.link { Text(tr("link", "링크")).font(.system(size: 11)).foregroundStyle(Palette.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(file.dir ? "" : formatBytes(file.bytes)).foregroundStyle(Palette.secondary).frame(width: 90, alignment: .trailing)
            Text(Self.stamp.string(from: Date(timeIntervalSince1970: file.modified)))
                .foregroundStyle(Palette.secondary).frame(width: 130, alignment: .trailing)
        }
        .font(.system(size: 13)).monospacedDigit()
        .padding(.horizontal, 10)
        .frame(maxHeight: .infinity)
        .background(chosen ? Palette.grid : .clear, in: .rect(cornerRadius: 8))
        .contentShape(.rect)
        .onTapGesture { files.click(file, flags: NSEvent.modifierFlags) }
        .simultaneousGesture(TapGesture(count: 2).onEnded { files.activate(file) })
        .contextMenu {
            Button(file.dir ? tr("Open", "열기") : tr("Preview", "미리보기")) { files.activate(file) }
            Button(tr("Download…", "내려받기…")) { pick(); files.download() }
            Button(tr("Rename…", "이름 변경…")) { files.text = file.name; files.prompt = .rename(file) }
            Button(tr("Copy Path", "경로 복사")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(files.folder?.path(of: file.name) ?? file.name, forType: .string)
            }
            Divider()
            Button(tr("Delete…", "삭제…"), role: .destructive) { pick(); files.prompt = .delete(files.selected.map(\.name)) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(chosen ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { files.click(file, flags: []) }
        .accessibilityAction(named: Text(file.dir ? tr("Open", "열기") : tr("Preview", "미리보기"))) { files.activate(file) }
    }

    /// 고르지 않은 항목에서 메뉴를 열면 그 항목만 대상으로 삼는다.
    private func pick() { if !model.files.selection.contains(file.name) { model.files.selection = [file.name] } }

    private var icon: String {
        switch (file.name as NSString).pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "tiff": "photo"
        case "csv", "tsv", "parquet", "xlsx", "feather": "tablecells"
        case "zip", "gz", "tar", "bz2", "7z", "xz": "archivebox"
        case "py", "ipynb", "json", "yaml", "yml", "toml", "sh": "chevron.left.forwardslash.chevron.right"
        case "pt", "pth", "ckpt", "safetensors", "h5", "onnx", "pkl", "bin", "npz", "npy": "shippingbox"
        default: "doc"
        }
    }
}

/// 파일 동작 버튼. 고른 항목이 없으면 쓸 수 없는 버튼은 흐려진다.
struct FilesPlate: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let files = model.files, chosen = files.selected
        HStack(spacing: 6) {
            Text(summary(files, chosen)).font(.system(size: 12)).monospacedDigit().foregroundStyle(Palette.secondary).padding(.trailing, 8)
            IconButton(icon: "arrow.up", help: tr("Upload files or folders", "파일이나 폴더 올리기")) { files.chooseUpload() }
                .disabled(files.folder?.writable != true)
            IconButton(icon: "arrow.down", help: tr("Download", "내려받기")) { files.download() }.disabled(chosen.isEmpty)
            IconButton(icon: "folder.badge.plus", help: tr("New folder", "새 폴더")) { files.text = ""; files.prompt = .newFolder }
                .disabled(files.folder?.writable != true)
            IconButton(icon: "trash", help: tr("Delete", "삭제")) { files.prompt = .delete(chosen.map(\.name)) }.disabled(chosen.isEmpty)
        }
        .lineLimit(1).fixedSize()
        .padding(.leading, 20).padding(.trailing, 12).frame(height: 40)
        .glassPlate("files", radius: 20)
    }

    private func summary(_ files: FilesModel, _ chosen: [RemoteFile]) -> String {
        guard let folder = files.folder else { return "" }
        if chosen.isEmpty { return tr("\(formatBytes(folder.free)) free", "\(formatBytes(folder.free)) 남음") }
        let bytes = chosen.reduce(0) { $0 + $1.bytes }
        return tr("\(chosen.count) selected", "\(chosen.count)개 선택") + (bytes > 0 ? ", \(formatBytes(bytes))" : "")
    }
}

/// 진행 중이거나 막 끝난 전송.
struct TransfersPlate: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        let files = model.files
        VStack(alignment: .leading, spacing: 12) {
            ForEach(files.transfers.suffix(4)) { t in
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Image(systemName: t.direction == .upload ? "arrow.up" : "arrow.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(Palette.secondary)
                        Text(t.name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 6)
                        if t.isActive { IconButton(icon: "xmark", help: tr("Cancel", "취소")) { files.cancel(t.id) }.frame(height: 14) }
                    }
                    if t.state == .running {
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Palette.grid)
                                Capsule().fill(Palette.ink).frame(width: max(3, g.size.width * t.fraction))
                            }
                        }
                        .frame(height: 3)
                    }
                    Text(note(t)).font(.system(size: 11)).monospacedDigit().foregroundStyle(t.state == .failed ? Palette.error : Palette.secondary).lineLimit(2)
                }
                .accessibilityElement(children: .combine)
            }
            if !files.transfers.contains(where: \.isActive) {
                Button(tr("Clear", "목록 지우기")) { files.clear() }.buttonStyle(.plain).foregroundStyle(Palette.secondary)
            }
        }
        .font(.system(size: 12))
        .padding(20).frame(width: 270, alignment: .leading)
        .glassPlate("transfers", radius: 26, veil: 0.94)
    }

    private func note(_ t: Transfer) -> String {
        switch t.state {
        case .waiting: return tr("Waiting", "대기 중")
        case .running:
            let speed = t.speed.map { ", \(formatBytes(Int($0)))/s" } ?? ""
            let left = t.speed.flatMap { $0 > 0 ? Double(t.total - t.done) / $0 : nil }.map { ", \(clock($0))" } ?? ""
            return "\(formatBytes(t.done)) / \(formatBytes(t.total))\(speed)\(left)"
        case .done: return tr("Done, \(formatBytes(t.total))", "완료, \(formatBytes(t.total))")
        case .failed: return t.error ?? tr("Failed", "실패")
        case .cancelled: return tr("Cancelled", "취소됨")
        }
    }
}

extension View {
    /// 파일 화면의 확인 창, 이름 입력, 훑어보기. 유리 효과 바깥에 붙여야 한다.
    func filePrompts(_ files: FilesModel) -> some View { modifier(FilePrompts(files: files)) }
}

private struct FilePrompts: ViewModifier {
    @Bindable var files: FilesModel

    func body(content: Content) -> some View {
        content
            .quickLookPreview($files.preview)
            .alert(title, isPresented: shown { if case .newFolder = $0 { true } else if case .rename = $0 { true } else { false } }, presenting: files.prompt) { prompt in
                TextField(tr("Name", "이름"), text: $files.text)
                Button(tr("Cancel", "취소"), role: .cancel) {}
                switch prompt {
                case .rename(let file): Button(tr("Rename", "변경")) { files.rename(file, to: files.text) }
                default: Button(tr("Create", "만들기")) { files.makeFolder(files.text) }
                }
            }
            .confirmationDialog(title, isPresented: shown { if case .delete = $0 { true } else if case .replace = $0 { true } else { false } }, presenting: files.prompt) { prompt in
                switch prompt {
                case .delete(let names): Button(tr("Delete", "삭제"), role: .destructive) { files.delete(names) }
                case .replace(let urls, _): Button(tr("Replace", "바꾸기"), role: .destructive) { files.upload(urls, replacing: true) }
                default: EmptyView()
                }
            } message: { prompt in
                switch prompt {
                case .delete: Text(tr("This removes it from the kernel and cannot be undone.", "커널에서 지워지며 되돌릴 수 없습니다."))
                case .replace(_, let names): Text(names.prefix(5).joined(separator: ", "))
                default: EmptyView()
                }
            }
    }

    private var title: String {
        switch files.prompt {
        case .newFolder: tr("New Folder", "새 폴더")
        case .rename: tr("Rename", "이름 변경")
        case .delete(let names): names.count == 1 ? tr("Delete “\(names[0])”?", "‘\(names[0])’을(를) 삭제할까요?") : tr("Delete \(names.count) items?", "\(names.count)개를 삭제할까요?")
        case .replace: tr("Replace files on the kernel?", "커널의 파일을 바꿀까요?")
        case nil: ""
        }
    }

    private func shown(_ matches: @escaping (FilesModel.Prompt) -> Bool) -> Binding<Bool> {
        Binding { files.prompt.map(matches) ?? false } set: { if !$0 { files.prompt = nil } }
    }
}
