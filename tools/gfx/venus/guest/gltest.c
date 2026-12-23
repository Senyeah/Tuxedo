// SPDX-License-Identifier: GPL-2.0-or-later
// In the guest: desktop OpenGL off screen. The highest core version, what the next one lacks, and drawings with checked pixels.
// Usage: gltest out.ppm
#define GL_GLEXT_PROTOTYPES 1
#include <EGL/egl.h>
#include <EGL/eglext.h>
#include <GL/glcorearb.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define W 256
#define H 256
static int fails;
static uint8_t px[W * H * 4];

static GLuint prog(const char *vs, const char *tc, const char *te, const char *gs, const char *fs) {
    GLuint p = glCreateProgram();
    const struct { GLenum t; const char *s; } k[] = {{GL_VERTEX_SHADER, vs}, {GL_TESS_CONTROL_SHADER, tc}, {GL_TESS_EVALUATION_SHADER, te}, {GL_GEOMETRY_SHADER, gs}, {GL_FRAGMENT_SHADER, fs}};
    char log[2048];
    GLint ok;
    for (int i = 0; i < 5; i++) {
        if (!k[i].s) continue;
        GLuint s = glCreateShader(k[i].t);
        glShaderSource(s, 1, &k[i].s, NULL);
        glCompileShader(s);
        glGetShaderiv(s, GL_COMPILE_STATUS, &ok);
        if (!ok) { glGetShaderInfoLog(s, sizeof log, NULL, log); printf("  compile: %s\n", log); return 0; }
        glAttachShader(p, s);
    }
    glLinkProgram(p);
    glGetProgramiv(p, GL_LINK_STATUS, &ok);
    if (!ok) { glGetProgramInfoLog(p, sizeof log, NULL, log); printf("  link: %s\n", log); return 0; }
    return p;
}
static void expect(const char *what, int x, int y, int r, int g, int b) {
    uint8_t *p = px + (y * W + x) * 4;
    int ok = abs(p[0] - r) < 4 && abs(p[1] - g) < 4 && abs(p[2] - b) < 4;
    if (!ok) fails++;
    printf("%s %s at %d,%d: %d %d %d, want %d %d %d\n", ok ? "PASS" : "FAIL", what, x, y, p[0], p[1], p[2], r, g, b);
}
static void begin(void) { glClearColor(0, 0, 1, 1); glClear(GL_COLOR_BUFFER_BIT); }
static void end(const char *what) {
    glReadPixels(0, 0, W, H, GL_RGBA, GL_UNSIGNED_BYTE, px);
    GLenum e = glGetError();
    if (e) printf("FAIL %s: GL error 0x%x\n", what, e), fails++;
}
static int has(const char *e) {
    GLint n = 0;
    glGetIntegerv(GL_NUM_EXTENSIONS, &n);
    for (int i = 0; i < n; i++) if (!strcmp((const char *)glGetStringi(GL_EXTENSIONS, i), e)) return 1;
    return 0;
}

static const char *VS = "#version 150\nvoid main() { vec2 p[3] = vec2[](vec2(-.8,-.8), vec2(.8,-.8), vec2(0,.8)); gl_Position = vec4(p[gl_VertexID], 0, 1); }";
static const char *FS = "#version 150\nout vec4 o; void main() { o = vec4(1, .5, 0, 1); }";

int main(int argc, char **argv) {
    EGLDisplay d = eglGetPlatformDisplay(EGL_PLATFORM_SURFACELESS_MESA, EGL_DEFAULT_DISPLAY, NULL);
    if (!eglInitialize(d, NULL, NULL)) { printf("FAIL eglInitialize 0x%x\n", eglGetError()); return 1; }
    eglBindAPI(EGL_OPENGL_API);
    static const int vers[] = {46, 45, 44, 43, 42, 41, 40, 33, 32};
    EGLContext c = EGL_NO_CONTEXT;
    for (int i = 0; i < 9 && !c; i++) {
        EGLint a[] = {EGL_CONTEXT_MAJOR_VERSION, vers[i] / 10, EGL_CONTEXT_MINOR_VERSION, vers[i] % 10, EGL_CONTEXT_OPENGL_PROFILE_MASK, EGL_CONTEXT_OPENGL_CORE_PROFILE_BIT, EGL_NONE};
        c = eglCreateContext(d, EGL_NO_CONFIG_KHR, EGL_NO_CONTEXT, a);
    }
    if (!c || !eglMakeCurrent(d, EGL_NO_SURFACE, EGL_NO_SURFACE, c)) { printf("FAIL no core context 0x%x\n", eglGetError()); return 1; }
    printf("GL_VERSION %s\nGL_RENDERER %s\nGLSL %s\n", glGetString(GL_VERSION), glGetString(GL_RENDERER), glGetString(GL_SHADING_LANGUAGE_VERSION));
    // What Mesa's compute_version asks of each level, by extension name.
    static const char *need[] = {"3.3", "GL_ARB_blend_func_extended", "GL_ARB_explicit_attrib_location", "GL_ARB_instanced_arrays", "GL_ARB_shader_bit_encoding",
        "GL_ARB_texture_rgb10_a2ui", "GL_ARB_timer_query", "GL_ARB_vertex_type_2_10_10_10_rev", "GL_ARB_texture_swizzle", "4.0", "GL_ARB_draw_buffers_blend",
        "GL_ARB_draw_indirect", "GL_ARB_gpu_shader5", "GL_ARB_gpu_shader_fp64", "GL_ARB_sample_shading", "GL_ARB_tessellation_shader", "GL_ARB_texture_buffer_object_rgb32",
        "GL_ARB_texture_cube_map_array", "GL_ARB_texture_query_lod", "GL_ARB_transform_feedback2", "GL_ARB_transform_feedback3", "4.1", "GL_ARB_ES2_compatibility",
        "GL_ARB_shader_precision", "GL_ARB_vertex_attrib_64bit", "GL_ARB_viewport_array", "4.2", "GL_ARB_base_instance", "GL_ARB_conservative_depth",
        "GL_ARB_shader_atomic_counters", "GL_ARB_shader_image_load_store", "GL_ARB_texture_compression_bptc", "GL_ARB_transform_feedback_instanced", "4.3",
        "GL_ARB_compute_shader", "GL_ARB_copy_image", "GL_ARB_fragment_layer_viewport", "GL_ARB_framebuffer_no_attachments", "GL_ARB_robust_buffer_access_behavior",
        "GL_ARB_shader_image_size", "GL_ARB_shader_storage_buffer_object", "GL_ARB_stencil_texturing", "GL_ARB_texture_buffer_range", "GL_ARB_texture_view", "4.4",
        "GL_ARB_buffer_storage", "GL_ARB_enhanced_layouts", "GL_ARB_query_buffer_object", "GL_ARB_texture_mirror_clamp_to_edge", "GL_ARB_texture_stencil8",
        "GL_ARB_vertex_type_10f_11f_11f_rev", "4.5", "GL_ARB_clip_control", "GL_ARB_conditional_render_inverted", "GL_ARB_cull_distance", "GL_ARB_derivative_control",
        "GL_ARB_shader_texture_image_samples", "GL_ARB_texture_barrier", "4.6", "GL_ARB_gl_spirv", "GL_ARB_indirect_parameters", "GL_ARB_polygon_offset_clamp",
        "GL_ARB_shader_atomic_counter_ops", "GL_ARB_shader_draw_parameters", "GL_ARB_shader_group_vote", "GL_ARB_texture_filter_anisotropic", "GL_ARB_transform_feedback_overflow_query"};
    const char *lvl = "";
    for (size_t i = 0; i < sizeof need / sizeof *need; i++)
        if (need[i][0] != 'G') lvl = need[i];
        else if (!has(need[i])) printf("missing for %s: %s\n", lvl, need[i]);
    GLint ma[4];
    glGetIntegerv(GL_MAX_TEXTURE_SIZE, ma), glGetIntegerv(GL_MAX_ARRAY_TEXTURE_LAYERS, ma + 1), glGetIntegerv(GL_MAX_VERTEX_UNIFORM_BLOCKS, ma + 2), glGetIntegerv(GL_MAX_3D_TEXTURE_SIZE, ma + 3);
    printf("max texture %d, layers %d, 3D %d, vertex uniform blocks %d\n", ma[0], ma[1], ma[3], ma[2]);

    GLuint fbo, tex, vao;
    glGenTextures(1, &tex), glBindTexture(GL_TEXTURE_2D, tex);
    glTexImage2D(GL_TEXTURE_2D, 0, GL_RGBA8, W, H, 0, GL_RGBA, GL_UNSIGNED_BYTE, NULL);
    glGenFramebuffers(1, &fbo), glBindFramebuffer(GL_FRAMEBUFFER, fbo);
    glFramebufferTexture2D(GL_FRAMEBUFFER, GL_COLOR_ATTACHMENT0, GL_TEXTURE_2D, tex, 0);
    glGenVertexArrays(1, &vao), glBindVertexArray(vao);
    glViewport(0, 0, W, H);

    GLuint p = prog(VS, NULL, NULL, NULL, FS);
    begin();
    if (p) glUseProgram(p), glDrawArrays(GL_TRIANGLES, 0, 3);
    end("triangle");
    expect("triangle inside", 128, 100, 255, 128, 0);
    expect("triangle outside", 5, 250, 0, 0, 255);
    FILE *f = argc > 1 ? fopen(argv[1], "wb") : NULL;
    if (f) {
        fprintf(f, "P6\n%d %d\n255\n", W, H);
        for (int y = H - 1; y >= 0; y--) for (int x = 0; x < W; x++) fwrite(px + (y * W + x) * 4, 1, 3, f);
        fclose(f);
    }
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    for (int i = 0; i < 300; i++) { begin(); glDrawArrays(GL_TRIANGLES, 0, 3); glFinish(); }
    clock_gettime(CLOCK_MONOTONIC, &t1);
    printf("clear, draw and glFinish: %.3f ms each over 300\n", ((t1.tv_sec - t0.tv_sec) * 1e3 + (t1.tv_nsec - t0.tv_nsec) / 1e6) / 300);

    // A geometry shader: a point becomes a square.
    p = prog("#version 150\nvoid main() { gl_Position = vec4(0, 0, 0, 1); }", NULL, NULL,
             "#version 150\nlayout(points) in; layout(triangle_strip, max_vertices = 4) out;\nvoid main() { for (int i = 0; i < 4; i++) { gl_Position = gl_in[0].gl_Position + vec4(i % 2 == 0 ? -.5 : .5, i < 2 ? -.5 : .5, 0, 0); EmitVertex(); } EndPrimitive(); }",
             "#version 150\nout vec4 o; void main() { o = vec4(0, 1, 0, 1); }");
    begin();
    if (p) glUseProgram(p), glDrawArrays(GL_POINTS, 0, 1);
    end("geometry");
    expect("geometry shader inside", 128, 128, 0, 255, 0);
    expect("geometry shader outside", 20, 20, 0, 0, 255);

    if (has("GL_ARB_tessellation_shader")) {
        p = prog("#version 150\nvoid main() { vec2 p[4] = vec2[](vec2(-.6,-.6), vec2(.6,-.6), vec2(.6,.6), vec2(-.6,.6)); gl_Position = vec4(p[gl_VertexID], 0, 1); }",
                 "#version 150\n#extension GL_ARB_tessellation_shader : require\nlayout(vertices = 4) out;\nvoid main() { gl_out[gl_InvocationID].gl_Position = gl_in[gl_InvocationID].gl_Position; for (int i = 0; i < 4; i++) gl_TessLevelOuter[i] = 4.0; gl_TessLevelInner[0] = gl_TessLevelInner[1] = 4.0; }",
                 "#version 150\n#extension GL_ARB_tessellation_shader : require\nlayout(quads) in;\nvoid main() { gl_Position = mix(mix(gl_in[0].gl_Position, gl_in[1].gl_Position, gl_TessCoord.x), mix(gl_in[3].gl_Position, gl_in[2].gl_Position, gl_TessCoord.x), gl_TessCoord.y); }",
                 NULL, "#version 150\nout vec4 o; void main() { o = vec4(1, 0, 1, 1); }");
        begin();
        if (p) glUseProgram(p), glPatchParameteri(GL_PATCH_VERTICES, 4), glDrawArrays(GL_PATCHES, 0, 4);
        end("tessellation");
        expect("tessellation inside", 128, 128, 255, 0, 255);
        expect("tessellation outside", 10, 10, 0, 0, 255);
    }
    if (has("GL_ARB_compute_shader")) {
        const char *cs = "#version 150\n#extension GL_ARB_compute_shader : require\n#extension GL_ARB_shader_storage_buffer_object : require\n#extension GL_ARB_shading_language_420pack : require\nlayout(local_size_x = 64) in; layout(std430, binding = 0) buffer B { uint v[]; };\nvoid main() { v[gl_GlobalInvocationID.x] = gl_GlobalInvocationID.x * 3u; }";
        GLuint s = glCreateShader(GL_COMPUTE_SHADER), b;
        GLint ok;
        glShaderSource(s, 1, &cs, NULL), glCompileShader(s);
        p = glCreateProgram(), glAttachShader(p, s), glLinkProgram(p), glGetProgramiv(p, GL_LINK_STATUS, &ok);
        glGenBuffers(1, &b), glBindBufferBase(GL_SHADER_STORAGE_BUFFER, 0, b), glBufferData(GL_SHADER_STORAGE_BUFFER, 4096, NULL, GL_DYNAMIC_READ);
        if (ok) glUseProgram(p), glDispatchCompute(16, 1, 1), glMemoryBarrier(GL_BUFFER_UPDATE_BARRIER_BIT);
        static GLuint v[1024];
        glGetBufferSubData(GL_SHADER_STORAGE_BUFFER, 0, 4096, v);
        int bad = !ok;
        char log[1024] = "";
        if (!ok) glGetShaderInfoLog(s, sizeof log, NULL, log), printf("  compute: %s\n", log);
        for (GLuint i = 0; i < 1024; i++) bad |= v[i] != i * 3;
        printf("%s compute shader\n", bad ? "FAIL" : "PASS"), fails += bad;
    }
    printf("%s: %d failed\n", fails ? "FAIL" : "PASS", fails);
    return fails != 0;
}
