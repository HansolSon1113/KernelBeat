#include <metal_stdlib>
#include <SwiftUI/SwiftUI.h>
using namespace metal;

// 유리 요소 하나: 중심 xy, 반크기 xy, 모서리 반지름, 두께 배율(누르면 줄어든다), 글자 뒤 대비를 낮추는 하한
constant int kStride = 7;

// 모서리가 둥근 사각형까지의 부호 있는 거리. 안쪽이 음수.
static float roundedBox(float2 p, float2 halfSize, float r) {
    float2 q = abs(p) - halfSize + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

// 판 가장자리의 볼록한 단면. t는 가장자리(0)에서 평평한 면(1)까지.
static float profile(float t) {
    float u = 1.0 - clamp(t, 0.0, 1.0);
    return pow(1.0 - u * u * u * u, 0.25);
}

// 수직으로 들어온 빛이 굴절되어 바닥에서 옆으로 벗어나는 거리.
static float bend(float slope, float height, float index) {
    float3 normal = normalize(float3(-slope, 0.0, 1.0));
    float3 ray = refract(float3(0.0, 0.0, -1.0), normal, 1.0 / index);
    return ray.x / max(-ray.z, 0.05) * height;
}

// SwiftUI는 단색 배경을 투명으로 넘기기도 하므로 바탕색 위에 합성해 읽는다.
static half3 read(SwiftUI::Layer layer, float2 p, half3 surface) {
    half4 c = layer.sample(p);
    return c.rgb + surface * (1.0h - c.a);
}

[[ stitchable ]] half4 glass(float2 position, SwiftUI::Layer layer, device const float *shapes, int count,
                             float bezel, float depth, float index, float dispersion, float veil,
                             float dark, half4 surface) {
    float nearest = 1e6;
    int hit = -1;
    float shadow = 0.0;
    for (int i = 0; i + kStride <= count; i += kStride) {
        float2 center = float2(shapes[i], shapes[i + 1]), halfSize = float2(shapes[i + 2], shapes[i + 3]);
        float d = roundedBox(position - center, halfSize, shapes[i + 4]);
        if (d < nearest) { nearest = d; hit = i; }
        // 바닥에 닿은 자리의 얇은 그림자와, 조금 떨어진 옅은 그림자
        float below = roundedBox(position - center - float2(0.0, 5.0), halfSize, shapes[i + 4]);
        shadow = max(shadow, 0.22 * exp(-max(d, 0.0) / 1.3) + 0.055 * exp(-max(below, 0.0) / 5.0));
    }
    half3 base = read(layer, position, surface.rgb);
    if (hit < 0) { return half4(base, 1.0h); }
    if (nearest > 0.0) { return half4(base * half(1.0 - shadow * (1.0 + dark)), 1.0h); }

    float2 center = float2(shapes[hit], shapes[hit + 1]), halfSize = float2(shapes[hit + 2], shapes[hit + 3]);
    float radius = shapes[hit + 4], press = shapes[hit + 5];
    float2 p = position - center;
    float e = 0.5;
    float2 outward = float2(roundedBox(p + float2(e, 0), halfSize, radius) - roundedBox(p - float2(e, 0), halfSize, radius),
                            roundedBox(p + float2(0, e), halfSize, radius) - roundedBox(p - float2(0, e), halfSize, radius));
    outward = length(outward) > 1e-4 ? normalize(outward) : float2(0.0, -1.0);

    float inside = -nearest;
    float width = min(bezel, min(halfSize.x, halfSize.y));
    float t = clamp(inside / width, 0.0, 1.0);
    float thick = depth * press;
    float dt = 0.01;
    float slope = (profile(t + dt) - profile(max(t - dt, 0.0))) / (t < dt ? t + dt : 2.0 * dt) * thick / width;
    slope = min(slope, 6.0);
    float height = profile(t) * thick + thick * 0.35;

    // 색마다 굴절률이 조금씩 달라 가장자리에서만 색이 갈라진다.
    half3 color;
    for (int c = 0; c < 3; c++) {
        float shift = bend(slope, height, index + (float(c) - 1.0) * dispersion);
        color[c] = read(layer, position - outward * abs(shift), surface.rgb)[c];
    }
    // 글자가 놓이는 평평한 면에서만 뒤의 대비를 낮춘다. 색은 입히지 않는다.
    color = mix(color, surface.rgb, half(max(veil, shapes[hit + 6]) * smoothstep(0.55, 1.0, t)));

    // 윤곽: 빛이 오는 쪽과 맞은편 모서리에 맺히는 하이라이트, 옆면의 옅은 어두움
    float2 light = normalize(float2(-0.55, -0.84));
    float facing = dot(outward, light);
    float rim = exp(-pow((inside - 1.0) / 1.0, 2.0));
    float glow = exp(-inside / (width * 0.28));
    float bright = pow(max(facing, 0.0), 1.6) + 0.55 * pow(max(-facing, 0.0), 2.6);
    float shade = (1.0 - 0.75 * bright) * (mix(0.26, 0.30, dark) * exp(-inside / 2.0) + mix(0.07, 0.0, dark) * exp(-inside / (width * 0.45)));
    color *= half(1.0 - shade);
    color += half3(half(bright * (0.85 * rim + 0.16 * glow) * mix(1.0, 0.62, dark)));
    return half4(min(color, half3(1.0)), 1.0);
}
