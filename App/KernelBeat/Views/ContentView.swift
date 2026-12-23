import KBProtocol
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("glass") private var style = GlassStyle()
    @AppStorage("drawer") private var drawer = true
    @Binding var connect: Bool
    @State private var hover: ChartHover?

    var body: some View {
        let inset = drawer ? 24 + DrawerPlate.width + 24 : 40
        let asking = connect || (model.ready && [.disconnected, .expired].contains(model.snapshot.link) && model.jobs.isEmpty)
        GlassStage(style: plateStyle) {
            Group {
                switch model.page {
                case .metrics: MetricsView(inset: inset, hover: $hover)
                case .logs: LogsView(inset: inset)
                case .results: ResultsView(inset: inset)
                case .images: ImagesView(inset: inset)
                case .files: FilesView(inset: inset)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Palette.surface)
        } plates: {
            GeometryReader { proxy in
                ZStack(alignment: .topLeading) {
                    VStack(spacing: 10) {
                        StatusPlate()
                        if let note { Text(note).font(.system(size: 12)).foregroundStyle(Palette.secondary).lineLimit(2).multilineTextAlignment(.center) }
                    }
                    .frame(maxWidth: .infinity).padding(.top, 18)
                    if drawer { DrawerPlate().padding(.leading, 24).padding(.top, 88) }
                    TabsPlate().frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom).padding(.bottom, 20)
                    // 탭은 늘 같은 자리에 있어야 하므로 화면별 옵션은 오른쪽 끝에 따로 둔다.
                    VStack(alignment: .trailing, spacing: 14) {
                        if model.page == .files, !model.files.transfers.isEmpty { TransfersPlate() }
                        if model.page == .files { FilesPlate() }
                        if model.page == .logs { LogSearchPlate() }
                        if model.page == .metrics, !model.series.isEmpty { ChartOptionsPlate() }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing).padding(.bottom, 24).padding(.trailing, 24)
                    if let hover, model.page == .metrics, !hover.rows.isEmpty {
                        let left = hover.x > proxy.size.width - 300
                        TooltipPlate(hover: hover)
                            .alignmentGuide(.leading) { d in left ? d.width + 18 - hover.x : -18 - hover.x }
                            .offset(y: max(84, hover.y - 96))
                            .allowsHitTesting(false)
                    }
                    if asking {
                        ConnectPlate(close: connect ? { connect = false } : nil)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
        .ignoresSafeArea()
        .foregroundStyle(Palette.ink)
        .filePrompts(model.files)
        .dropDestination(for: URL.self) { urls, _ in
            let local = urls.filter(\.isFileURL)
            guard model.page == .files, model.files.folder?.writable == true, !local.isEmpty else { return false }
            model.files.upload(local)
            return true
        }
        .onChange(of: model.snapshot.link) { _, link in if link == .online { connect = false } }
        .onChange(of: model.page) { hover = nil }
        .task(id: model.jobs.first?.status) {
            repeat { await model.updateSteps(); try? await Task.sleep(for: .seconds(2)) }
            while !Task.isCancelled && model.jobs.contains(where: \.isActive)
        }
    }

    /// 글이 유리 밑으로 지나가는 화면에서는 가운데를 거의 비워 유리 위 글자를 읽을 수 있게 한다. 가장자리 굴절은 그대로다.
    private var plateStyle: GlassStyle {
        var out = style
        if model.page != .metrics { out.veil = max(style.veil, 0.94) }
        return out
    }

    private var note: String? {
        if !connect, let failure = model.failure { return failure }
        if model.page == .files, let failure = model.files.failure { return failure }
        if let message = model.snapshot.message { return message }
        if let idle = model.snapshot.idleSince, Date().timeIntervalSince1970 - idle > 900 {
            return tr("Idle since \(Date(timeIntervalSince1970: idle).formatted(date: .omitted, time: .shortened)). The session is being kept alive and uses your quota.",
                      "\(Date(timeIntervalSince1970: idle).formatted(date: .omitted, time: .shortened))부터 유휴 상태입니다. 세션을 유지하는 동안 할당량이 소모됩니다.")
        }
        return nil
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("glass") private var style = GlassStyle()
    @AppStorage("appearance") private var appearance = "auto"

    var body: some View {
        Form {
            Section(tr("General", "일반")) {
                Picker(tr("Language", "언어"), selection: bind(\.language)) {
                    Text("English").tag(Language.en)
                    Text("한국어").tag(Language.ko)
                }
                Picker(tr("Appearance", "화면 모드"), selection: $appearance) {
                    Text(tr("Automatic", "자동")).tag("auto")
                    Text(tr("Light", "밝게")).tag("light")
                    Text(tr("Dark", "어둡게")).tag("dark")
                }
                Toggle(tr("Keep this Mac awake while connected", "연결 중에는 잠자기 방지"), isOn: bind(\.preventSleep))
                Picker(tr("Stop keeping an idle session alive after", "유휴 세션 유지 중지"), selection: bind(\.idleStopMinutes)) {
                    Text(tr("Never", "안 함")).tag(Int?.none)
                    ForEach([30, 60, 120, 240], id: \.self) { Text(tr("\($0) minutes", "\($0)분 뒤")).tag(Int?.some($0)) }
                }
            }
            Section(tr("Glass", "유리")) {
                slider(tr("Bezel width", "굴절 띠 폭"), $style.bezel, 6...60)
                slider(tr("Thickness", "두께"), $style.depth, 0...80)
                slider(tr("Refractive index", "굴절률"), $style.index, 1...2.2)
                slider(tr("Dispersion", "색 분산"), $style.dispersion, 0...0.25)
                slider(tr("Contrast behind text", "글자 뒤 대비 낮춤"), $style.veil, 0...1)
                Button(tr("Reset", "기본값으로")) { style = GlassStyle() }
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
    }

    private func bind<T>(_ path: WritableKeyPath<KBProtocol.Settings, T>) -> Binding<T> {
        Binding { model.settings[keyPath: path] } set: { var next = model.settings; next[keyPath: path] = $0; model.apply(next) }
    }

    private func slider(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        LabeledContent(name) { Slider(value: value, in: range).frame(width: 200) }
    }
}
