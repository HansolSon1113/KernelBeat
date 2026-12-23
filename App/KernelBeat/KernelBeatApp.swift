import KBProtocol
import SwiftUI
import UserNotifications

/// macOS 기본 메뉴(File, Edit 등)도 시스템 언어가 아니라 앱의 언어를 따르게 한다.
/// 메뉴는 앱이 뜰 때 만들어지므로 그 전에 정한다.
@main
enum Launcher {
    static func main() {
        UserDefaults.standard.set([Language.current.rawValue], forKey: "AppleLanguages")
        KernelBeatApp.main()
    }
}

/// 창을 닫으면 앱을 바로 끝낸다. 커널에 연결되어 있으면 데몬은 남아 세션을 유지한다.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }
}

struct KernelBeatApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = AppModel()
    @State private var connect = false
    @AppStorage("drawer") private var drawer = true
    @AppStorage("appearance") private var appearance = "auto"

    var body: some Scene {
        Window("KernelBeat", id: "main") {
            ContentView(connect: $connect)
                .environment(model)
                .id(model.settings.language)        // 언어를 바꾸면 모든 문구를 다시 만든다
                .preferredColorScheme(appearance == "dark" ? .dark : appearance == "light" ? .light : nil)
                .frame(minWidth: 1080, minHeight: 620)
                .task { await model.run() }
                .task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { note in
                    // 창이 가려지면 조회 주기를 늦춰 커널을 덜 건드린다.
                    if let window = note.object as? NSWindow, window.identifier?.rawValue == "main" {
                        model.setWatching(window.occlusionState.contains(.visible))
                    }
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1240, height: 780)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button(tr("Connect a Kernel…", "커널 연결…")) { connect = true }.keyboardShortcut("k")
                Button(tr("Open Selected File", "선택한 파일 열기")) { model.files.selected.first.map(model.files.activate) }
                    .keyboardShortcut("o").disabled(model.page != .files || model.files.selection.count != 1)
                Button(tr("Enclosing Folder", "상위 폴더")) { model.files.open(model.files.folder?.parent) }
                    .keyboardShortcut(.upArrow).disabled(model.page != .files || model.files.folder == nil)
                Button(tr("Disconnect", "연결 끊기")) { model.disconnect() }.disabled(model.snapshot.link == .disconnected)
                if model.snapshot.provider == "colab" { Button(tr("Release Colab Runtime", "Colab 런타임 반납")) { model.releaseColab() } }
            }
            CommandGroup(before: .toolbar) {
                ForEach(Page.allCases, id: \.self) { page in
                    Button(page.title) { model.page = page }.keyboardShortcut(KeyEquivalent(Character("\(page.rawValue + 1)")))
                }
                Toggle(tr("Jobs and Blocks", "작업과 블록"), isOn: $drawer).keyboardShortcut("b")
                Divider()
            }
            CommandMenu(tr("Kernel", "커널")) {
                Button(tr("Stop Job", "작업 중단")) { model.cancel() }.keyboardShortcut(".").disabled(model.snapshot.runtime?.job == nil)
                Divider()
                Button(tr("Quit and Stop Daemon", "종료하고 데몬도 끄기")) { model.stopDaemon() }
            }
        }
        SwiftUI.Settings { SettingsView().environment(model) }
    }
}
