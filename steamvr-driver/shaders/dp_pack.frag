#version 450

// PICO Space Pro DP-VR Eye Packing Shader
// Ported directly from official PICO Connect v20.6.7.8 `VideoProcessDPWindows` DXBC shader:
//   dp_mode == 1 : 1:1 linear mapping (2800x2588 per eye)
//   dp_mode == 2 : fixed-foveated AADT warp (4200x3882 per eye)
//   dp_mode == 3 : eye-tracked dynamic foveated AADT warp (5600x5176 per eye)
//   rotation     : 0 = 90 deg CW, 1 = 90 deg CCW, 2 = 0 deg, 3 = 180 deg

layout(set = 0, binding = 0) uniform sampler2D u_eye_tex;

layout(push_constant) uniform DpPackPush {
    vec4 bounds;      // uMin, uMax, vMin, vMax
    vec2 gaze;        // normalized 0..1 gaze point (used when dp_mode == 3)
    int dp_mode;      // 1, 2, or 3
    int rotation;     // 0=90CW, 1=90CCW, 2=0, 3=180
    int encode_srgb;  // 1 = apply Linear->sRGB OETF when writing to UNORM swapchain
} pc;

layout(location = 0) in vec2 in_uv;
layout(location = 0) out vec4 out_color;

float warp_fixed_aadt(float v) {
    if (v <= 0.125) {
        return sqrt(max(v * 0.5, 0.0));
    } else if (v <= 0.875) {
        return (v - 0.125) * 0.6666666865348816 + 0.25;
    } else {
        return 1.0 - sqrt(max((1.0 - v) * 0.5, 0.0));
    }
}

float warp_et_aadt(float v, float g) {
    float edge_lo = g - 0.4583333432674408;
    if (v < edge_lo) {
        return v * 3.0;
    }
    float c_lo = g - 0.25;
    float c_hi = g + 0.25;
    float edge_hi = g + 0.4583333432674408;
    float base0 = edge_lo * 3.0 + 0.25;
    float base1 = edge_lo * 3.0 + 0.50;
    float base2 = edge_lo * 3.0 + 0.75;
    if (v < c_lo) {
        float d = c_lo - v;
        return base0 - (d * d * 3.359999895095825 + d * 0.5);
    } else if (v <= c_hi) {
        return base0 + (v - c_lo) * 0.5;
    } else if (v <= edge_hi) {
        float d = v - c_hi;
        return base1 + (d * d * 3.359999895095825 + d * 0.5);
    } else {
        return base2 + (v - edge_hi) * 3.0;
    }
}

void main() {
    vec2 uv = in_uv;
    if (pc.rotation == 0) {
        // 90 deg CW: landscape eye (2800x2588) packed into portrait half-frame (2588x2800)
        uv = vec2(in_uv.y, 1.0 - in_uv.x);
    } else if (pc.rotation == 1) {
        // 90 deg CCW
        uv = vec2(1.0 - in_uv.y, in_uv.x);
    } else if (pc.rotation == 3) {
        // 180 deg
        uv = vec2(1.0 - in_uv.x, 1.0 - in_uv.y);
    }

    vec2 warped = uv;
    if (pc.dp_mode == 2) {
        warped = vec2(warp_fixed_aadt(uv.x), warp_fixed_aadt(uv.y));
    } else if (pc.dp_mode == 3) {
        vec2 g = clamp(pc.gaze, vec2(0.45833334), vec2(0.54166666));
        warped = vec2(warp_et_aadt(uv.x, g.x), warp_et_aadt(uv.y, g.y));
    }

    vec2 sample_uv = vec2(
        mix(pc.bounds.x, pc.bounds.y, clamp(warped.x, 0.0, 1.0)),
        mix(pc.bounds.z, pc.bounds.w, clamp(warped.y, 0.0, 1.0))
    );
    vec4 col = texture(u_eye_tex, sample_uv);
    vec3 rgb = clamp(col.rgb, vec3(0.0), vec3(1.0));
    if (pc.encode_srgb != 0) {
        vec3 lo = rgb * 12.92;
        vec3 hi = 1.055 * pow(rgb, vec3(1.0 / 2.4)) - 0.055;
        rgb = mix(lo, hi, step(vec3(0.0031308), rgb));
    }
    out_color = vec4(rgb, 1.0);
}
