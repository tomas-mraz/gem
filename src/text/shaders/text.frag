#version 450

layout(set = 0, binding = 0) uniform sampler2D atlas; // MTSDF: rgb = MSDF, a = true SDF

layout(push_constant) uniform Push {
    mat4 transform;
    vec4 outline_color;
    vec4 params; // x: atlas px range, y: outline width (normalized), z: srgb target, w: unused
} pc;

layout(location = 0) in vec2 v_uv;
layout(location = 1) in vec4 v_color;
layout(location = 2) in vec4 v_outline_color;

layout(location = 0) out vec4 out_color;

float median(float r, float g, float b) {
    return max(min(r, g), min(max(r, g), b));
}

// How many screen pixels one unit of normalized distance spans. Derived
// from the UV derivatives, so it holds for any scale and 3D perspective.
float screenPxRange() {
    vec2 unit_range = vec2(pc.params.x) / vec2(textureSize(atlas, 0));
    vec2 screen_tex_size = vec2(1.0) / fwidth(v_uv);
    return max(0.5 * dot(unit_range, screen_tex_size), 1.0);
}

void main() {
    vec4 mtsdf = texture(atlas, v_uv);
    float px_range = screenPxRange();

    float sd = median(mtsdf.r, mtsdf.g, mtsdf.b);
    float fill = clamp(px_range * (sd - 0.5) + 0.5, 0.0, 1.0);
    vec4 color = vec4(v_color.rgb, v_color.a * fill);

    // The field only reaches px_range/2 atlas texels beyond the outline; keep
    // the outline inside it or the quad's border becomes visible.
    float outline_width = min(pc.params.y, 0.5 - 1.0 / px_range);
    if (outline_width > 0.0) {
        // The true SDF (alpha) has rounded corners, which looks right for
        // outlines and stays artifact-free far from the edge.
        float outer = clamp(px_range * (mtsdf.a - 0.5 + outline_width) + 0.5, 0.0, 1.0);
        vec4 outline = vec4(v_outline_color.rgb, v_outline_color.a * outer);
        // fill over outline
        float a = color.a + outline.a * (1.0 - color.a);
        vec3 rgb = (color.rgb * color.a + outline.rgb * outline.a * (1.0 - color.a)) / max(a, 1e-5);
        color = vec4(rgb, a);
    }

    if (color.a <= 0.0) discard;
    out_color = color;
}
