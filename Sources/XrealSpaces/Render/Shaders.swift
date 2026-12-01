/// Compiled at runtime with `device.makeLibrary(source:)` so SwiftPM needs no Metal build step.
let shaderSource = """
#include <metal_stdlib>
using namespace metal;

struct Vertex { float4 position; float2 uv; };
struct Uniforms { float4x4 mvp; float4 tint; float radius; float aspect; int hasTexture; int pad; };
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
                                texture2d<float> tex [[texture(0)]],
                                sampler s [[sampler(0)]]) {
    float4 c;
    if (u.hasTexture != 0) {
        // Mipmapped, trilinear + anisotropic: stable text under sub-pixel motion.
        c = tex.sample(s, in.uv);
    } else {
        // Placeholder: dark panel with a grid so layout and tracking are visible without capture.
        float2 g = abs(fract(in.uv * float2(16, 9)) - 0.5);
        float line = step(0.47, max(g.x, g.y));
        c = mix(float4(0.08, 0.09, 0.12, 1), float4(0.3, 0.35, 0.45, 1), line);
    }
    // Rounded corners with an anti-aliased edge (signed distance in screen-width units, smoothed over one
    // pixel via derivatives), and a faint light rim so dark content still has a visible edge on the glasses.
    float2 p = (in.uv - 0.5) * float2(1.0, u.aspect);
    float2 halfSize = float2(0.5, 0.5 * u.aspect);
    float r = u.radius;
    float2 q = abs(p) - halfSize + r;
    float d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;      // < 0 inside
    float aa = max(fwidth(d), 1e-5);
    float mask = 1.0 - smoothstep(-aa, aa, d);
    float rim = (1.0 - smoothstep(0.0, 1.5 * aa, abs(d + 1.2 * aa))) * 0.22;
    c.rgb = c.rgb + rim;
    float a = mask * u.tint.a;
    return float4(c.rgb * u.tint.rgb * a, a);                         // premultiplied
}

// Flat-coloured overlays: handles, pointer, room grid.
struct CVertex { float4 position; float4 color; };
struct COut { float4 position [[position]]; float4 color; };

vertex COut solid_vertex(const device CVertex *verts [[buffer(0)]],
                         constant float4x4 &mvp [[buffer(1)]],
                         uint vid [[vertex_id]]) {
    COut o;
    o.position = mvp * verts[vid].position;
    o.color = verts[vid].color;
    return o;
}

fragment float4 solid_fragment(COut in [[stage_in]]) {
    return in.color;
}
"""
