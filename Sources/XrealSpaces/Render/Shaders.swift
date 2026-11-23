/// Compiled at runtime with `device.makeLibrary(source:)` so SwiftPM needs no Metal build step.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Vertex { float4 position; float2 uv; };
struct Uniforms { float4x4 mvp; float4 tint; float edgeSoftness; int hasTexture; };
struct VOut { float4 position [[position]]; float2 uv; };

vertex VOut screen_vertex(const device Vertex *verts [[buffer(0)]],
                          constant Uniforms &u [[buffer(1)]],
                          uint vid [[vertex_id]]) {
    VOut o;
    o.position = u.mvp * verts[vid].position;
    o.uv = verts[vid].uv;
    return o;
}

fragment float4 screen_fragment(VOut in [[stage_in]],
                                constant Uniforms &u [[buffer(1)]],
                                texture2d<float> tex [[texture(0)]]) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float4 c;
    if (u.hasTexture != 0) {
        // The captured texture is usually ~2x larger than its footprint on the glasses.
        // A 4-tap rotated-grid filter across the pixel footprint reduces text shimmer.
        float2 dx = dfdx(in.uv) * 0.25, dy = dfdy(in.uv) * 0.25;
        c = (tex.sample(s, in.uv + dx + dy * 0.5) + tex.sample(s, in.uv - dx - dy * 0.5)
           + tex.sample(s, in.uv + dy - dx * 0.5) + tex.sample(s, in.uv - dy + dx * 0.5)) * 0.25;
    } else {
        // Placeholder: dark panel with a grid so layout and tracking are visible without capture.
        float2 g = abs(fract(in.uv * float2(16, 9)) - 0.5);
        float line = step(0.47, max(g.x, g.y));
        c = mix(float4(0.08, 0.09, 0.12, 1), float4(0.3, 0.35, 0.45, 1), line);
    }
    // Thin bright border so screen edges are easy to see on additive displays.
    float2 e = min(in.uv, 1 - in.uv);
    float border = 1 - smoothstep(0.0, u.edgeSoftness, min(e.x, e.y));
    c.rgb = mix(c.rgb, float3(0.35, 0.55, 0.9), border * 0.6);
    return float4(c.rgb * u.tint.rgb, 1);
}
"""
