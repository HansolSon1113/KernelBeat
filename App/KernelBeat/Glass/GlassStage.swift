import SwiftUI

/// 바탕(`base`) 위에 유리 요소(`plates`)를 띄운다.
struct GlassStage<Base: View, Plates: View>: View {
    var style: GlassStyle
    @ViewBuilder var base: Base
    @ViewBuilder var plates: Plates

    @State private var shapes: [String: GlassShape] = [:]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var opaque

    var body: some View {
        ZStack {
            // 합치지 않으면 효과가 하위 그림마다 따로 걸려 서로를 덮는다.
            base.compositingGroup().layerEffect(shader, maxSampleOffset: CGSize(width: 120, height: 120), isEnabled: Self.compiled && !shapes.isEmpty)
            plates.onPreferenceChange(GlassShapes.self) { new in
                MainActor.assumeIsolated { shapes = new }
            }
        }
        .coordinateSpace(.named("glass"))
    }

    /// 셰이더 없이 빌드된 경우 바탕이 사라지지 않도록 효과를 끈다.
    private static var compiled: Bool { Bundle.main.url(forResource: "default", withExtension: "metallib") != nil }

    private var shader: Shader {
        let values = shapes.sorted { $0.key < $1.key }.flatMap { _, s -> [Float] in
            [Float(s.frame.midX), Float(s.frame.midY), Float(s.frame.width / 2), Float(s.frame.height / 2),
             Float(min(s.radius, min(s.frame.width, s.frame.height) / 2)), Float(s.press), Float(s.veil)]
        }
        return ShaderLibrary.glass(
            .floatArray(values), .float(style.bezel), .float(style.depth), .float(style.index),
            .float(style.dispersion), .float(opaque ? 1 : style.veil), .float(scheme == .dark ? 1 : 0),
            .color(Palette.surface))
    }
}
