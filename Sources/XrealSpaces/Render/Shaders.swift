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

// Signed distance to a rounded rectangle in width units (aspect = height / width), < 0 inside.
static float roundedRect(float2 uv, float aspect, float r) {
    float2 p = (uv - 0.5) * float2(1.0, aspect);
    float2 q = abs(p) - float2(0.5, 0.5 * aspect) + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

fragment float4 screen_fragment(VOut in [[stage_in]],
                                constant Uniforms &u [[buffer(1)]],
                                texture2d<float> tex [[texture(0)]],
                                sampler s [[sampler(0)]]) {
    // Chrome drawn from distance fields (crisp at any size): 2 filled pill/circle/rounded rect,
    // 3 corner arc (quarter ring around the item's corner; pad = -1 left, +1 right), 4 outline.
    if (u.hasTexture == 2 || u.hasTexture == 4) {
        float d = roundedRect(in.uv, u.aspect, u.radius);
        float aa = max(fwidth(d), 1e-5);
        float a;
        if (u.hasTexture == 2) {
            a = 1.0 - smoothstep(-aa, aa, d);
        } else {
            float w = 0.006;                                   // stroke, in width units
            a = 1.0 - smoothstep(w * 0.5 - aa, w * 0.5 + aa, abs(d + w * 0.5));
        }
        a *= u.tint.a;
        return float4(u.tint.rgb * a, a);
    }
    if (u.hasTexture == 3) {
        // The item's corner sits at (0.5 - side * 0.125, 0.375) in this square (Chrome.cornerSize/Overlap).
        float side = float(u.pad);
        float2 corner = float2(0.5 - side * 0.125, 0.375);
        float2 v = in.uv - corner;
        float ring = abs(length(v) - u.radius) - 0.045;         // ring half-thickness
        // Only the outward quadrant (away from the item: sideways and down), with round ends.
        float2 dir = float2(side * v.x, v.y);
        float gate = max(-dir.x, -dir.y);
        float d = max(ring, gate);
        float cap = length(float2(abs(length(v) - u.radius), min(dir.x, dir.y))) - 0.045;
        d = min(d, max(cap, -max(dir.x, dir.y)));
        float aa = max(fwidth(d), 1e-5);
        float a = (1.0 - smoothstep(-aa, aa, d)) * u.tint.a;
        return float4(u.tint.rgb * a, a);
    }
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
    float d = roundedRect(in.uv, u.aspect, u.radius);
    float aa = max(fwidth(d), 1e-5);
    float mask = 1.0 - smoothstep(-aa, aa, d);
    float rim = (1.0 - smoothstep(0.0, 1.5 * aa, abs(d + 1.2 * aa))) * 0.22 * float(u.pad == 0);
    c.rgb = c.rgb + rim;
    float a = mask * u.tint.a;
    if (u.hasTexture == 1 && u.pad == 1) {                           // premultiplied panel texture (UI)
        return float4(c.rgb * u.tint.rgb * mask * u.tint.a, c.a * mask * u.tint.a);
    }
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
