import SwiftUI

/// 유리의 물성. 설정 창에서 바꿀 수 있다.
struct GlassStyle: Codable, Equatable, RawRepresentable {
    var bezel = 24.0
    var depth = 38.0
    var index = 1.52
    var dispersion = 0.09
    var veil = 0.55

    init() {}

    // AppStorage에 문자열로 저장하기 위한 변환
    init?(rawValue: String) {
        let parts = rawValue.split(separator: ",").compactMap { Double($0) }
        guard parts.count == 5 else { return nil }
        (bezel, depth, index, dispersion, veil) = (parts[0], parts[1], parts[2], parts[3], parts[4])
    }
    var rawValue: String { [bezel, depth, index, dispersion, veil].map { String($0) }.joined(separator: ",") }
}

struct GlassShape: Equatable {
    var frame: CGRect
    var radius: Double
    var press: Double
    var veil: Double
}

struct GlassShapes: PreferenceKey {
    static let defaultValue: [String: GlassShape] = [:]
    static func reduce(value: inout [String: GlassShape], nextValue: () -> [String: GlassShape]) {
        value.merge(nextValue()) { $1 }
    }
}

extension View {
    /// 이 뷰의 자리에 유리판을 놓는다. `veil`은 글자 뒤 대비를 낮추는 정도의 하한이다. 실제 그림은 `GlassStage`가 바탕을 굴절시켜 만든다.
    func glassPlate(_ id: String, radius: Double = 22, pressed: Bool = false, veil: Double = 0) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(key: GlassShapes.self, value: [
                    id: GlassShape(frame: proxy.frame(in: .named("glass")), radius: radius, press: pressed ? 0.45 : 1, veil: veil),
                ])
            }
        }
        .contentShape(.rect(cornerRadius: radius))
    }
}
