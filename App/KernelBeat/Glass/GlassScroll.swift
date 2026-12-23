import AppKit
import SwiftUI

/// `layerEffect`는 시스템 스크롤 뷰(NSScrollView)를 그리지 못한다. 유리 아래에서 굴절되어야 하는
/// 바탕면은 이 스크롤을 쓴다. 트랙패드 관성은 시스템이 보내는 이벤트에 이미 들어 있다.
struct GlassScroll<Content: View>: View {
    @ViewBuilder var content: Content
    @State private var offset = 0.0
    @State private var height = 0.0

    var body: some View {
        GeometryReader { proxy in
            let limit = max(0, height - proxy.size.height)
            content
                .fixedSize(horizontal: false, vertical: true)
                .frame(width: proxy.size.width, alignment: .topLeading)
                .onGeometryChange(for: Double.self) { $0.size.height } action: { height = $0 }
                .offset(y: -min(offset, limit))
                .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                .clipped()
                .contentShape(.rect)
                .overlay(alignment: .topTrailing) { ScrollMark(offset: min(offset, limit), height: height, viewport: proxy.size.height) }
                .onWheel { offset = min(max(0, min(offset, limit) + $0), limit) }
                .accessibilityScrollAction { edge in
                    offset = min(max(0, offset + (edge == .top ? -1 : 1) * proxy.size.height * 0.8), limit)
                }
        }
    }
}

/// 지금 위치를 알려 주는 얇은 막대.
struct ScrollMark: View {
    var offset: Double
    var height: Double
    var viewport: Double
    var body: some View {
        if height > viewport + 1 {
            let track = viewport - 180, size = max(30, track * viewport / height)
            Capsule().fill(Palette.secondary.opacity(0.45)).frame(width: 4, height: size)
                .offset(x: -8, y: 90 + (track - size) * offset / (height - viewport))
                .allowsHitTesting(false).accessibilityHidden(true)
        }
    }
}

extension View {
    /// 본 창의 세로 휠 이동량. 아래로 갈수록 양수. 바탕면은 창 전체를 덮으므로 위치는 따지지 않는다.
    func onWheel(_ action: @escaping (Double) -> Void) -> some View { modifier(Wheel(action: action)) }
}

/// 효과 안에 NSView를 넣으면 금지 표시가 대신 그려지므로 이벤트 감시만으로 휠을 받는다.
private struct Wheel: ViewModifier {
    var action: (Double) -> Void
    @State private var monitor = Monitor()

    final class Monitor {
        var action: ((Double) -> Void)?
        var token: Any?
    }

    func body(content: Content) -> some View {
        monitor.action = action
        return content
            .onAppear {
                guard monitor.token == nil else { return }
                monitor.token = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [monitor] event in
                    guard event.window?.identifier?.rawValue == "main" else { return event }
                    monitor.action?(-event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1 : 16))
                    return nil
                }
            }
            .onDisappear {
                if let token = monitor.token { NSEvent.removeMonitor(token) }
                monitor.token = nil
            }
    }
}
