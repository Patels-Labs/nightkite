// SPDX-License-Identifier: Apache-2.0
#include <metal_stdlib>
using namespace metal;

// One instance per cell, drawn twice: backgrounds as cell quads, then glyphs as their own quads
// (so wide characters and overhangs aren't clipped to the cell). Layout matches `Instance` in Renderer.swift.
struct Instance {
    ushort2 cell;
    ushort2 atlas;
    ushort2 size;    // glyph bitmap size in px; 0 = no glyph
    short2 offset;   // bitmap top-left relative to the pen at the baseline
    uchar4 fg;
    uchar4 bg;
};

struct Uniforms {
    float2 viewport;
    float2 cellSize;
    float2 origin;
    float baseline;
    float atlasSize;
};

struct Fragment {
    float4 position [[position]];
    float4 color;
    float2 uv;
};

static float4 clip(float2 p, float2 viewport) {
    return float4(p.x / viewport.x * 2 - 1, 1 - p.y / viewport.y * 2, 0, 1);
}

vertex Fragment background(uint v [[vertex_id]], uint i [[instance_id]],
                           constant Instance *cells [[buffer(0)]], constant Uniforms &u [[buffer(1)]]) {
    Instance c = cells[i];
    float2 corner = float2(v & 1, v >> 1);
    Fragment f;
    f.position = clip(u.origin + (float2(c.cell) + corner) * u.cellSize, u.viewport);
    f.color = float4(c.bg) / 255;
    f.uv = 0;
    return f;
}

vertex Fragment glyph(uint v [[vertex_id]], uint i [[instance_id]],
                      constant Instance *cells [[buffer(0)]], constant Uniforms &u [[buffer(1)]]) {
    Instance c = cells[i];
    float2 corner = float2(v & 1, v >> 1);
    float2 pen = u.origin + float2(c.cell) * u.cellSize + float2(0, u.baseline);
    Fragment f;
    f.position = clip(pen + float2(c.offset) + corner * float2(c.size), u.viewport);
    f.color = float4(c.fg) / 255;
    f.uv = (float2(c.atlas) + corner * float2(c.size)) / u.atlasSize;
    return f;
}

// Underlines and strikeouts: a bar `size.y` px thick, `offset.y` px down the cell, `size.x` cells wide.
vertex Fragment decoration(uint v [[vertex_id]], uint i [[instance_id]],
                           constant Instance *cells [[buffer(0)]], constant Uniforms &u [[buffer(1)]]) {
    Instance c = cells[i];
    float2 corner = float2(v & 1, v >> 1);
    float2 top = u.origin + float2(c.cell) * u.cellSize + float2(0, c.offset.y);
    Fragment f;
    f.position = clip(top + corner * float2(u.cellSize.x * c.size.x, c.size.y), u.viewport);
    f.color = float4(c.fg) / 255;
    f.uv = 0;
    return f;
}

fragment float4 fill(Fragment f [[stage_in]]) {
    return f.color;
}

fragment float4 text(Fragment f [[stage_in]], texture2d<float> atlas [[texture(0)]], texture2d<float> colors [[texture(1)]]) {
    constexpr sampler pixel(coord::normalized, filter::nearest);
    if (f.color.a == 0) return colors.sample(pixel, f.uv);  // a colour glyph (emoji): its own colours, premultiplied
    float coverage = atlas.sample(pixel, f.uv).r;
    return float4(f.color.rgb, 1) * coverage;  // premultiplied
}
