#include <metal_stdlib>
#include <SwiftUI/SwiftUI_Metal.h>
using namespace metal;

// Loom's first-launch light: a shuttle of light, then warp threads unrolling down the window's frame from its
// centre out, then weft threads shot across them row by row, over and under, until the cloth tightens into the
// window and a glint crosses it. Everything is light: the colour is the Mac's accent, tone-mapped onto clear.
// `pos` and every length are in points, with the carrier's centre at the window's centre.

static float smoothRange(float a, float b, float t) {
    float x = clamp((t - a) / (b - a), 0.0, 1.0);
    return x * x * (3.0 - 2.0 * x);
}

static float easeOut(float x) {
    x = clamp(x, 0.0, 1.0);
    return 1.0 - pow(1.0 - x, 3.0);
}

// Distance to the window's outline, centred on the origin, half-size `h`: macOS draws its corners as a continuous
// curve, not a circle, so each corner is a superellipse (reach `r`, exponent `n`), measured off a real window.
static float windowShape(float2 p, float2 h, float r, float n) {
    float2 q = abs(p) - h + r;
    float2 c = max(q, 0.0);
    float corner = c.x > 0.0 && c.y > 0.0 ? pow(pow(c.x, n) + pow(c.y, n), 1.0 / n) : max(c.x, c.y);
    return corner + min(max(q.x, q.y), 0.0) - r;
}

[[ stitchable ]] half4 weave(float2 pos, half4 color, float2 size, float t, float2 box, float radius, half4 accent, float fade) {
    float2 p = pos - size * 0.5;
    box = max(box, float2(1.0));
    // About 22 pt between threads, fitted to the window on each axis so the cloth ends on whole cells.
    float2 s = box / max(round(box / 22.0), 1.0);
    float edge = windowShape(p, box, radius, 4.6);
    // No line is drawn at the edge: the threads fade out over its last points and the window, coming in under
    // the cloth, is the only crisp edge.
    float feather = smoothstep(0.0, 18.0, -edge);

    float core = 0.0;   // thin bright thread centres
    float glow = 0.0;   // soft light around them

    // The shuttle: a point of light gathering at the centre, giving way to the threads.
    float gather = smoothRange(0.0, 0.7, t) * (1.0 - smoothRange(0.9, 1.5, t));
    float sigma = 2.0 + 14.0 * easeOut(t / 0.9);
    float r2 = dot(p, p);
    core += gather * exp(-r2 / (2.0 * 4.0 * 4.0)) * 1.6;
    glow += gather * exp(-r2 / (2.0 * sigma * sigma)) * 1.2;

    // Warp: vertical threads, centre first, unrolling up and down while they sway taut.
    float iNear = round(p.x / s.x);
    float jNear = round(p.y / s.y);
    float warpCore = 0.0;
    float warpGlow = 0.0;
    for (int k = -1; k <= 1; k++) {
        float i = iNear + float(k);
        float x = i * s.x;
        if (abs(x) > box.x - 0.5 * s.x) continue;  // none on the edge itself
        float start = 0.55 + 0.85 * abs(x) / box.x;
        float grow = easeOut((t - start) / 0.55);
        if (grow <= 0.0) continue;
        float slack = 1.0 - smoothRange(start, start + 1.1, t);
        float sway = sin(p.y * 0.021 + t * 3.1 + i * 1.7) * 7.0 * slack;
        float d = abs(p.x - x - sway);
        float reach = box.y * grow;
        float along = 1.0 - smoothstep(reach - 10.0, reach, abs(p.y));
        warpCore += exp(-d * d / 0.9) * along;
        warpGlow += exp(-d / 5.0) * along * 0.22;
    }

    // Weft: horizontal threads shot across by a bright shuttle, from the middle row outwards, alternating sides.
    float weftCore = 0.0;
    float weftGlow = 0.0;
    for (int k = -1; k <= 1; k++) {
        float j = jNear + float(k);
        float y = j * s.y;
        if (abs(y) > box.y - 0.5 * s.y) continue;
        float start = 1.15 + 1.25 * abs(y) / box.y;
        float run = (t - start) / 0.42;
        if (run <= 0.0) continue;
        float travel = run * run * (3.0 - 2.0 * min(run, 1.0));
        float dir = (int(abs(j)) % 2 == 0) ? 1.0 : -1.0;
        float span = box.x;
        float head = mix(-span, span, min(travel, 1.0)) * dir;
        float behind = dir * (head - p.x);           // > 0 where the thread is already laid
        float laid = smoothstep(-2.0, 2.0, behind) * (1.0 - smoothstep(span - 1.0, span + 1.0, abs(p.x)));
        float d = abs(p.y - y);
        weftCore += exp(-d * d / 0.9) * laid;
        weftGlow += exp(-d / 5.0) * laid * 0.22;
        // The shuttle itself, bright at the head while it flies.
        float flying = 1.0 - smoothRange(0.85, 1.0, run);
        float2 h = p - float2(head, y);
        core += exp(-dot(h, h) / (2.0 * 3.0 * 3.0)) * flying * 1.4 * feather;
        glow += exp(-dot(h, h) / (2.0 * 14.0 * 14.0)) * flying * 0.6 * feather;
    }

    // Over and under: at each crossing the thread underneath dips into shadow.
    bool warpOver = (int(abs(iNear) + abs(jNear)) % 2) == 0;
    float wc = warpCore * (warpOver ? 1.0 : 1.0 - 0.75 * clamp(weftCore, 0.0, 1.0));
    float fc = weftCore * (warpOver ? 1.0 - 0.75 * clamp(warpCore, 0.0, 1.0) : 1.0);
    // Then the threads melt into one smooth sheet of light: the cloth becomes the window's glass.
    float melt = smoothRange(2.85, 3.55, t);
    core += (wc + fc) * feather * (1.0 - melt);
    glow += (warpGlow + weftGlow) * feather * (1.0 - melt);

    // The cloth fills into a soft sheet as the window comes in under it, with only a faint bloom past the edge;
    // the glint (105°) crosses it; then the sheet thins away.
    float fill = smoothRange(2.6, 3.3, t) * (1.0 - smoothRange(3.2, 4.1, t));
    glow += smoothstep(0.0, 10.0, -edge) * fill * 0.3;
    float cloth = smoothRange(1.6, 2.6, t) * (1.0 - smoothRange(3.3, 4.2, t));
    glow += exp(-max(edge, 0.0) / 30.0) * smoothstep(-12.0, 12.0, edge) * cloth * 0.08;  // no seam at the edge
    float angle = 105.0 * M_PI_F / 180.0;
    float2 dirv = float2(cos(angle), -sin(angle));
    float reachAll = dot(abs(dirv), box);
    float sweep = mix(-reachAll - 90.0, reachAll + 90.0, smoothRange(2.75, 3.45, t));  // from fully outside
    float band = dot(p, dirv) - sweep;
    core += exp(-band * band / (2.0 * 28.0 * 28.0)) * 0.5 * feather * step(2.75, t) * (1.0 - smoothRange(3.35, 3.5, t));

    // Light to colour: ink in the glow, white at the hottest centres; premultiplied onto clear.
    float3 ink = max(float3(accent.rgb), 0.0);  // a wide-gamut accent can go negative
    float3 light = ink * glow * 0.95 + (ink * 0.36 + 0.64) * core;
    float3 c = 1.0 - exp(-light * 1.6);
    float a = max(c.r, max(c.g, c.b));
    return half4(half3(c * fade), half(a * fade));
}
