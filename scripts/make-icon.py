"""앱 아이콘의 벡터 레이어를 만든다. 선이 렌즈 가장자리에서 퍼지는 모양은 Glass.metal과 같은 굴절 공식으로 계산한다.

    python3 scripts/make-icon.py
"""
import math
import pathlib

OUT = pathlib.Path(__file__).parents[1] / "App/KernelBeat/AppIcon.icon/Assets"
C, R, BEZEL, DEPTH, INDEX, HALF = 512, 326, 104, 236, 1.52, 20


def profile(t):
    u = 1 - min(max(t, 0), 1)
    return (1 - u ** 4) ** 0.25


def shift(inside):
    t, dt = min(inside / BEZEL, 1), 0.01
    slope = min((profile(t + dt) - profile(max(t - dt, 0))) / (t + dt if t < dt else 2 * dt) * DEPTH / BEZEL, 6)
    enter = math.atan(slope)
    leave = math.asin(math.sin(enter) / INDEX)
    return math.tan(enter - leave) * (profile(t) * DEPTH + DEPTH * 0.35)


def flare(side):
    """렌즈 축 위의 선은 휘지 않고 가장자리로 갈수록 두꺼워 보인다."""
    top = []
    for i in range(0, 61):
        inside = BEZEL * i / 60
        r = R - inside
        scale = r / max(r - shift(inside), 1)
        top.append((C + side * r, HALF * scale))
    points = [(x, C - h) for x, h in top] + [(x, C + h) for x, h in reversed(top)]
    return "M" + "L".join("%.1f %.1f" % p for p in points) + "Z"


def segment(a, b):
    dx, dy = b[0] - a[0], b[1] - a[1]
    n = math.hypot(dx, dy)
    ox, oy = -dy / n * HALF, dx / n * HALF
    quad = [(a[0] + ox, a[1] + oy), (b[0] + ox, b[1] + oy), (b[0] - ox, b[1] - oy), (a[0] - ox, a[1] - oy)]
    return "M" + "L".join("%.1f %.1f" % p for p in quad) + "Z"


inner = R - BEZEL
beat = [(C - inner - 1, C), (386, C), (452, 356), (564, 668), (630, C), (C + inner + 1, C)]
shapes = ['<path d="%s"/>' % segment(a, b) for a, b in zip(beat, beat[1:])]
shapes += ['<circle cx="%d" cy="%d" r="%d"/>' % (x, y, HALF) for x, y in beat[1:-1]]
shapes += ['<path d="%s"/>' % flare(-1), '<path d="%s"/>' % flare(1)]
shapes += ['<rect x="0" y="%d" width="%d" height="%d"/>' % (C - HALF, C - R + 1, 2 * HALF),
           '<rect x="%d" y="%d" width="%d" height="%d"/>' % (C + R - 1, C - HALF, C - R + 1, 2 * HALF)]
svg = '<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">%s</svg>\n'
(OUT / "beat.svg").write_text(svg % ("<g fill=\"#000\">" + "".join(shapes) + "</g>"))
(OUT / "lens.svg").write_text(svg % ('<circle cx="%d" cy="%d" r="%d" fill="#fff"/>' % (C, C, R)))
