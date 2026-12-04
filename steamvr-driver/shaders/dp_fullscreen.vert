#version 450

// Fullscreen triangle vertex shader (3 vertices, no vertex buffer required).
// Produces top-left origin UVs matching Vulkan & D3D11 framebuffer coordinates.
layout(location = 0) out vec2 out_uv;

void main() {
    vec2 uv = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
    out_uv = uv;
    gl_Position = vec4(uv * 2.0 - 1.0, 0.0, 1.0);
}
