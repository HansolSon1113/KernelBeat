import KBProtocol
import SwiftUI

/// 유리 위의 아이콘 버튼. 누르는 영역은 그림보다 넓다.
struct IconButton: View {
    var icon: String
    var help: String
    var action: () -> Void
    @State private var over = false
    @Environment(\.isEnabled) private var enabled

    static let size = 28.0

    var body: some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(over && enabled ? Palette.ink : Palette.secondary)
                .frame(width: Self.size, height: Self.size)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .opacity(enabled ? 1 : 0.35)
        .onHover { over = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}

/// 연결 상태, 자원, 현재 작업. 창 위쪽 가운데에 놓인다.
struct StatusPlate: View {
    @Environment(AppModel.self) private var model
    @State private var askRestart = false

    var body: some View {
        let s = model.snapshot
        HStack(spacing: 18) {
            HStack(spacing: 8) {
                Circle().fill(dot).frame(width: 7, height: 7)
                Text(title).fontWeight(.semibold)
            }
            if s.link == .online, let system = s.runtime?.system {
                ForEach(gauges(system), id: \.self) { Text($0).monospacedDigit() }
            }
            HStack(spacing: 4) {
                if s.isBlocked {
                    IconButton(icon: "stop.circle", help: tr("Interrupt the cell running in the notebook", "노트북에서 실행 중인 셀 중단")) { model.interrupt() }
                }
                IconButton(icon: "stop.fill", help: tr("Stop job", "작업 중단")) { model.cancel() }
                    .disabled(s.runtime?.job == nil)
                IconButton(icon: "arrow.clockwise", help: s.canRestart ? tr("Restart kernel", "커널 재시작")
                    : tr("This server does not allow restarting", "이 서버는 재시작을 허용하지 않습니다")) { askRestart = true }
                    .disabled(s.link != .online || !s.canRestart)
            }
            // 아이콘 그림은 버튼 칸 가운데 있어 칸의 빈 폭만큼 바깥으로 민다. 그래야 양 끝 여백이 같아 보인다.
            .padding(.trailing, -(IconButton.size - 12) / 2)
        }
        .font(.system(size: 13))
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 26)
        .frame(height: 52)
        .glassPlate("status", radius: 26)
        .confirmationDialog(tr("Restart the kernel?", "커널을 재시작할까요?"), isPresented: $askRestart) {
            Button(tr("Restart", "재시작"), role: .destructive) { model.restart() }
        } message: {
            Text(tr("All variables are lost. Blocks rerun automatically the next time you run one.",
                    "모든 변수가 사라집니다. 블록은 다음에 실행할 때 자동으로 다시 실행됩니다."))
        }
    }

    private var dot: Color {
        switch model.snapshot.link {
        case .online: model.snapshot.isBlocked ? Palette.series[3] : Palette.series[5]
        case .connecting, .reconnecting: Palette.series[3]
        case .expired: Palette.error
        case .disconnected: Palette.secondary
        }
    }

    private var title: String {
        let s = model.snapshot
        let name = ["kaggle": "Kaggle", "colab": "Colab", "jupyter": "Jupyter"][s.provider ?? ""] ?? tr("Kernel", "커널")
        switch s.link {
        case .online: return s.isBlocked ? tr("\(name), busy with another cell", "\(name), 다른 셀 실행 중") : name
        case .connecting: return tr("Connecting to \(name)", "\(name)에 연결 중")
        case .reconnecting: return tr("Reconnecting to \(name)", "\(name)에 재접속 중")
        case .expired: return tr("Session ended", "세션 종료됨")
        case .disconnected: return tr("Not connected", "연결 안 됨")
        }
    }

    private func gauges(_ system: JSONValue) -> [String] {
        func pair(_ used: JSONValue?, _ total: JSONValue?) -> String? {
            guard let used = used?.doubleValue, let total = total?.doubleValue else { return nil }
            return String(format: "%.1f / %.1f GB", used / 1024, total / 1024)
        }
        let gpus = system["gpus"]?.arrayValue ?? []
        if gpus.isEmpty { return [pair(system["ram_used_mb"], system["ram_total_mb"]).map { "RAM " + $0 }].compactMap { $0 } }
        let use = gpus.map { ($0["util"]?.display ?? "?") + "%" }.joined(separator: " ")
        let memory = gpus.count == 1 ? pair(gpus[0]["mem_used_mb"], gpus[0]["mem_total_mb"])
            : gpus.compactMap { $0["mem_used_mb"]?.doubleValue }.map { String(format: "%.1f", $0 / 1024) }.joined(separator: " + ") + " GB"
        return ["GPU " + use, memory].compactMap { $0 }
    }
}

/// 작업 기록과 블록.
struct DrawerPlate: View {
    @Environment(AppModel.self) private var model
    static let width = 236.0

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            VStack(alignment: .leading, spacing: 13) {
                if model.jobs.isEmpty { Text(tr("No jobs yet", "아직 작업이 없습니다")).foregroundStyle(Palette.secondary) }
                ForEach(model.jobs.prefix(6)) { JobRow(job: $0) }
            }
            if !model.blocks.isEmpty {
                VStack(alignment: .leading, spacing: 9) { ForEach(model.blocks.prefix(10)) { BlockRow(block: $0) } }
            }
        }
        .font(.system(size: 13))
        .padding(22)
        .frame(width: Self.width, alignment: .leading)
        .glassPlate("drawer", radius: 30)
    }
}

private struct JobRow: View {
    @Environment(AppModel.self) private var model
    var job: JobInfo

    var body: some View {
        let shown = model.shownJobs.contains(job.id)
        let colors = shown ? keys : []
        Button {
            model.pick(job.id, adding: NSEvent.modifierFlags.contains(.command))
        } label: {
            TimelineView(.periodic(from: .now, by: job.isActive ? 1 : 3600)) { _ in
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(job.title).fontWeight(shown ? .semibold : .regular).foregroundStyle(shown ? Palette.ink : Palette.secondary)
                        Spacer(minLength: 4)
                        if colors.count == 1 { key(colors[0].color) }
                    }
                    Text(note).font(.system(size: 11)).monospacedDigit().foregroundStyle(job.status == "failed" ? Palette.error : Palette.secondary)
                    if colors.count > 1 {
                        ForEach(colors, id: \.name) { item in
                            HStack(spacing: 7) { key(item.color); Text(item.name).font(.system(size: 11)) }
                        }
                    }
                    if job.isActive, let p = model.progress(of: job) {
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Palette.grid)
                                Capsule().fill(Palette.ink).frame(width: max(3, g.size.width * p.fraction))
                            }
                        }
                        .frame(height: 3).padding(.top, 3)
                    }
                }
            }
            .lineLimit(1)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(tr("Command-click to compare jobs", "⌘-클릭으로 여러 작업 비교"))
        .accessibilityAddTraits(shown ? .isSelected : [])
        .contextMenu {
            if job.isActive { Button(tr("Stop job", "작업 중단")) { model.cancel(job.id) } }
            Button(tr("Show logs", "로그 보기")) { model.pick(job.id, adding: false); model.page = .logs }
        }
    }

    private func key(_ color: Color) -> some View { Capsule().fill(color).frame(width: 14, height: 3) }

    private var keys: [(name: String, color: Color)] {
        var seen: Set<String> = []
        return model.series.filter { $0.job == job.id && seen.insert($0.src + $0.tags).inserted }.prefix(6)
            .map { ($0.src.isEmpty ? $0.job : $0.src, model.color(for: $0)) }
    }

    private var note: String {
        let time = job.seconds().map(clock) ?? ""
        switch job.status {
        case "running":
            guard let p = model.progress(of: job) else { return tr("Running, \(time)", "실행 중, \(time)") }
            let left = p.remaining.map { tr(", \(clock($0)) left", ", \(clock($0)) 남음") } ?? ""
            return "\(Int(p.fraction * 100))%\(left)"
        case "queued": return tr("Queued", "대기 중")
        case "done": return tr("Done, \(time)", "완료, \(time)")
        case "failed": return tr("Failed: \(job.error ?? "")", "실패: \(job.error ?? "")")
        case "cancelled": return tr("Stopped, \(time)", "중단됨, \(time)")
        case "skipped": return tr("Skipped", "건너뜀")
        case "lost": return tr("Lost, kernel ended", "커널 종료로 유실")
        default: return job.status
        }
    }
}

private struct BlockRow: View {
    @Environment(AppModel.self) private var model
    var block: BlockStatus
    @State private var over = false

    var body: some View {
        HStack(spacing: 6) {
            Text(block.name).lineLimit(1)
            Spacer(minLength: 4)
            if over, block.state != "broken", !model.jobs.contains(where: { $0.block == block.name && $0.isActive }) {
                Button(block.state == "fresh" ? tr("Rerun", "재실행") : tr("Run", "실행")) { model.run(block: block.name, force: block.state == "fresh") }
                    .buttonStyle(.plain).fontWeight(.semibold)
                    .disabled(model.snapshot.link != .online)
            } else {
                Text(label).foregroundStyle(block.state == "broken" ? Palette.error : block.state == "stale" ? Palette.ink : Palette.secondary)
            }
        }
        .frame(height: 17)
        .contentShape(.rect)
        .onHover { over = $0 }
        .help([block.desc, block.note ?? "", block.needs.isEmpty ? "" : tr("Needs ", "필요: ") + block.needs.joined(separator: ", ")]
            .filter { !$0.isEmpty }.joined(separator: "\n"))
        .contextMenu {
            Button(tr("Run", "실행")) { model.run(block: block.name, force: false) }
            Button(tr("Rerun even if fresh", "최신이어도 다시 실행")) { model.run(block: block.name, force: true) }
        }
        .accessibilityElement(children: .combine)
    }

    private var label: String {
        if let job = model.jobs.first(where: { $0.block == block.name && $0.isActive }) {
            return job.status == "queued" ? tr("Queued", "대기 중") : tr("Running", "실행 중")
        }
        return switch block.state {
        case "fresh": tr("Fresh", "최신")
        case "stale": tr("Stale", "바뀜")
        case "broken": tr("Broken", "오류")
        default: tr("Not run", "미실행")
        }
    }
}

struct TabsPlate: View {
    @Environment(AppModel.self) private var model
    @State private var pressed = false

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Page.allCases, id: \.self) { page in
                Button { model.page = page } label: {
                    Text(page.title)
                        .fontWeight(model.page == page ? .semibold : .regular)
                        .foregroundStyle(model.page == page ? Palette.ink : Palette.secondary)
                        .frame(width: 72, height: 48).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(model.page == page ? .isSelected : [])
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10)
        .glassPlate("tabs", radius: 24, pressed: pressed)
        .simultaneousGesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in if !pressed { withAnimation(.easeOut(duration: 0.12)) { pressed = true } } }
            .onEnded { _ in withAnimation(.spring(duration: 0.35)) { pressed = false } })
    }
}

/// 지표 화면의 보기 옵션.
struct ChartOptionsPlate: View {
    @Environment(AppModel.self) private var model
    var body: some View {
        @Bindable var model = model
        HStack(spacing: 14) {
            Text(tr("Smooth", "스무딩"))
            Slider(value: $model.smoothing, in: 0...0.98).controlSize(.mini).tint(Palette.secondary).frame(width: 84)
                .accessibilityLabel(tr("Smoothing", "스무딩"))
            Button { model.logScale.toggle() } label: {
                Text(tr("Log", "로그 축")).fontWeight(model.logScale ? .semibold : .regular)
                    .foregroundStyle(model.logScale ? Palette.ink : Palette.secondary)
                    .frame(height: 40).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(model.logScale ? .isSelected : [])
        }
        .font(.system(size: 12))
        .padding(.horizontal, 20).frame(height: 40)
        .glassPlate("options", radius: 20)
    }
}

struct LogSearchPlate: View {
    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool
    var body: some View {
        @Bindable var model = model
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass").foregroundStyle(Palette.secondary)
            TextField(tr("Search logs", "로그 검색"), text: $model.search).textFieldStyle(.plain).focused($focused).frame(width: 170)
            Button { model.errorsOnly.toggle() } label: {
                Text(tr("Errors", "오류만")).fontWeight(model.errorsOnly ? .semibold : .regular)
                    .foregroundStyle(model.errorsOnly ? Palette.error : Palette.secondary)
                    .frame(height: 40).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(model.errorsOnly ? .isSelected : [])
            IconButton(icon: "square.and.arrow.down", help: tr("Save logs as a file", "로그를 파일로 저장")) { model.exportLogs() }
                .padding(.trailing, -8)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 20).frame(height: 40)
        .glassPlate("search", radius: 20)
        .background { Button("") { focused = true }.keyboardShortcut("f").opacity(0).accessibilityHidden(true) }
    }
}

struct TooltipPlate: View {
    var hover: ChartHover
    var body: some View {
        let split = Set(hover.rows.map(\.key)).count > 1
        VStack(alignment: .leading, spacing: 5) {
            Text(tr("Step", "스텝") + " " + hover.step.formatted(.number.precision(.fractionLength(0...2))))
                .font(.system(size: 11)).foregroundStyle(Palette.secondary)
            ForEach(Array(hover.rows.prefix(8).enumerated()), id: \.offset) { _, row in
                HStack(spacing: 7) {
                    Capsule().fill(row.color).frame(width: 12, height: 3)
                    Text(formatNumber(row.value)).fontWeight(.semibold)
                    Text(split ? "\(row.name) \(row.key)" : row.name).foregroundStyle(Palette.secondary)
                }
            }
        }
        .font(.system(size: 13)).monospacedDigit().lineLimit(1)
        .padding(.horizontal, 20).padding(.vertical, 15)
        .fixedSize()
        .glassPlate("tooltip", radius: 24, veil: 0.86)
    }
}

/// 연결 창. 주소는 비밀값이라 입력한 내용을 가린다.
struct ConnectPlate: View {
    @Environment(AppModel.self) private var model
    var close: (() -> Void)?
    @State private var url = ""
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(tr("Connect a kernel", "커널 연결")).font(.system(size: 20, weight: .semibold))
            Text(tr("In a running Kaggle notebook, open Run, Kaggle Jupyter Server, then copy the VS Code compatible URL. Any Jupyter URL with a token also works.",
                    "실행 중인 캐글 노트북에서 Run, Kaggle Jupyter Server를 차례로 열고 VS Code용 URL을 복사하세요. 토큰이 든 일반 Jupyter 주소도 됩니다."))
                .foregroundStyle(Palette.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 14) {
                SecureField(tr("Paste URL", "URL 붙여넣기"), text: $url).textFieldStyle(.plain).focused($focused).onSubmit(connect)
                    .font(.system(size: 14))
                Button(action: connect) {
                    Text(model.connecting ? tr("Connecting", "연결 중") : tr("Connect", "연결")).fontWeight(.semibold).frame(height: 36).contentShape(.rect)
                }
                .buttonStyle(.plain).disabled(url.isEmpty || model.connecting).opacity(url.isEmpty || model.connecting ? 0.4 : 1)
                .keyboardShortcut(.defaultAction)
            }
            colab.padding(.top, 8)
            if let failure = model.failure {
                Text(failure).foregroundStyle(Palette.error).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 32).padding(.vertical, 28)
        .frame(width: 440, alignment: .leading)
        .glassPlate("connect", radius: 34, veil: 0.9)
        .overlay(alignment: .topTrailing) {
            if let close { IconButton(icon: "xmark", help: tr("Close", "닫기"), action: close).padding(16) }
        }
        .onAppear { focused = true }
    }

    @ViewBuilder private var colab: some View {
        switch model.colab?.state {
        case nil:
            link(tr("Use Google Colab instead", "Google Colab 사용")) { model.loadColab() }
        case "setup":
            instruction(tr("To add Colab support, run this in Terminal:", "Colab을 쓰려면 터미널에서 실행하세요:"), "kbeat colab setup")
        case "login":
            instruction(tr("To sign in to Colab, run this in Terminal:", "Colab에 로그인하려면 터미널에서 실행하세요:"), "kbeat colab login")
        default:
            VStack(alignment: .leading, spacing: 10) {
                Text(tr("Colab runtimes", "Colab 런타임")).fontWeight(.semibold)
                ForEach(model.colab?.runtimes ?? []) { runtime in
                    HStack {
                        Text(runtime.title)
                        Text(runtime.id).foregroundStyle(Palette.secondary).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        link(tr("Connect", "연결")) { model.connectColab(id: runtime.id) }
                    }
                }
                HStack(spacing: 16) {
                    Text(tr("Start new:", "새로 시작:")).foregroundStyle(Palette.secondary)
                    ForEach(["T4", "L4", "A100"], id: \.self) { kind in link(kind) { model.connectColab(create: kind) } }
                }
                Text(tr("A new runtime uses compute units until it is released.", "새 런타임은 반납할 때까지 컴퓨팅 단위를 사용합니다."))
                    .font(.system(size: 11)).foregroundStyle(Palette.secondary)
            }
        }
    }

    private func link(_ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).fontWeight(.semibold).contentShape(.rect) }.buttonStyle(.plain).disabled(model.connecting)
    }

    private func instruction(_ text: String, _ command: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(text).foregroundStyle(Palette.secondary)
            HStack(spacing: 14) {
                Text(command).font(.system(size: 13, design: .monospaced)).textSelection(.enabled)
                link(tr("Check again", "다시 확인")) { model.loadColab() }
            }
        }
    }

    private func connect() {
        guard !url.isEmpty else { return }
        model.connect(url: url)
        url = ""                // 화면에 토큰을 남기지 않는다
    }
}
