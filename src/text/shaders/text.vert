#version 450

// Per-instance glyph quad (layout.GlyphInstance).
layout(location = 0) in vec4 in_rect;  // x0, y0, x1, y1 (layout space, y down)
layout(location = 1) in vec4 in_uv;    // u0, v0, u1, v1
layout(location = 2) in vec4 in_color; // RGBA8 UNORM, sRGB-encoded

layout(push_constant) uniform Push {
    mat4 transform;      // layout space -> clip space
    vec4 outline_color;  // sRGB-encoded
    vec4 params;         // x: atlas px range, y: outline width (normalized), z: srgb target (1/0), w: unused
} pc;

layout(location = 0) out vec2 v_uv;
layout(location = 1) out vec4 v_color;
layout(location = 2) out vec4 v_outline_color;

vec3 srgbToLinear(vec3 c) {
    return mix(c / 12.92, pow((c + 0.055) / 1.055, vec3(2.4)), step(0.04045, c));
}

void main() {
    // Triangle strip corners: (0,0) (1,0) (0,1) (1,1).
    vec2 corner = vec2(gl_VertexIndex & 1, gl_VertexIndex >> 1);
    vec2 pos = mix(in_rect.xy, in_rect.zw, corner);
    v_uv = mix(in_uv.xy, in_uv.zw, corner);

    v_color = in_color;
    v_outline_color = pc.outline_color;
    if (pc.params.z > 0.5) {
        v_color.rgb = srgbToLinear(v_color.rgb);
        v_outline_color.rgb = srgbToLinear(v_outline_color.rgb);
    }
    gl_Position = pc.transform * vec4(pos, 0.0, 1.0);
}
