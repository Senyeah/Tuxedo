/* SPDX-License-Identifier: GPL-2.0-or-later */
// The Vulkan commands of the virtio GPU (VENUS=1) with the real renderer and a real driver, no guest: blobs, the host window,
// a triangle whose Venus commands go through the control queue and a ring in the window, the memory cap, a blob as the
// scanout, a pause, a broken context, a reset, and random input. See make test-vgpu-venus.
//   test_vgpu_venus                     the checks, then a short run of random commands
//   test_vgpu_venus commands N SEED     N random control-queue requests
//   test_vgpu_venus stream N SEED       N triangles with damaged Venus commands. A driver may end the process here
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

#include <IOSurface/IOSurfaceRef.h>
#include <virgl/virglrenderer.h>

#include "guest_ram.h"
#include "venus_client.h"
#include "vgpu_virgl.h"
#include "virt.h"
#include "virtio_gpu.h"
#include "vkprobe.h"

#ifdef VGPU_VENUS_EMBED // inside the phone probe (tools/gfx/venus/probe): lines go to its log, and nothing may run as code
#include <stdarg.h>
#include <sys/mman.h>
static void (*embed_log)(const char *);
__attribute__((format(printf, 1, 2))) static int embed_say(const char *fmt, ...) {
    char l[700];
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(l, sizeof l, fmt, ap);
    va_end(ap);
    l[strcspn(l, "\n")] = 0;
    embed_log(l);
    return n;
}
#define printf embed_say
#endif

static int checks, failures;
static void check(const char *what, uint64_t got, uint64_t want) {
    checks++;
    if (got != want) {
        printf("  FAIL %s: %llx, expected %llx\n", what, (unsigned long long)got, (unsigned long long)want);
        failures++;
    }
}

static HvMachine m;
static HvCpu cpus[1];
static HvVirt b;
static HvDisk root = {.fd = -1, .wfd = -1};
static HvVgpuVirgl *rend;
static char dir[512];

#define GPU_SLOT 7
#define GPU_CFG (VIRT_PCIE_ECAM + ((uint64_t)GPU_SLOT << 15))
#define GPU_BAR (VIRT_PCIE_MMIO + 0x100000)
#define WIN (VIRT_PCIE_MMIO + 0x10000000)
#define RINGS (VIRT_MEM + 0x100000)
#define REQ(h) (VIRT_MEM + 0x200000 + (uint64_t)(h) * 0x1000)
#define RESP(h) (VIRT_MEM + 0x400000 + (uint64_t)(h) * 0x800)
#define PAGES (VIRT_MEM + 0x1000000)
#define Q 128
#define CTX 5
#define MEM_MB 96

enum { OK = 0x1100, OK_CAPSET_INFO = 0x1102, OK_CAPSET = 0x1103, OK_MAP_INFO = 0x1106, UNSPEC = 0x1200, NOMEM, BAD_SCANOUT, BAD_RES, BAD_CTX, BAD_PARAM };

static uint8_t *ram(uint64_t pa) { return hv_phys_ptr(&m, pa, 1); }
static void wr8(uint64_t pa, uint8_t v) { hv_phys_write(&m, pa, &v, 1); }
static void wr16(uint64_t pa, uint16_t v) { hv_phys_write(&m, pa, &v, 2); }
static void wr32(uint64_t pa, uint32_t v) { hv_phys_write(&m, pa, &v, 4); }
static void wr64(uint64_t pa, uint64_t v) { hv_phys_write(&m, pa, &v, 8); }
static uint32_t rd32(uint64_t pa) { uint32_t v = 0; hv_phys_read(&m, pa, &v, 4); return v; }
static uint64_t now_ms(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC) / 1000000; }

static uint16_t next_desc, avail_n, seen;
static uint8_t done_head[Q];
static uint8_t rq[4096];
static uint32_t rq_len;

static void driver_setup(void) {
    wr32(GPU_CFG + 0x18, (uint32_t)WIN), wr32(GPU_CFG + 0x1c, 0);
    wr32(GPU_CFG + 0x20, (uint32_t)GPU_BAR), wr32(GPU_CFG + 0x24, 0);
    wr16(GPU_CFG + 0x04, 0x6);
    wr8(GPU_BAR + 0x14, 0);
    wr8(GPU_BAR + 0x14, 1 | 2);
    wr32(GPU_BAR + 0x08, 0), wr32(GPU_BAR + 0x0c, 1 | 1 << 3 | 1 << 4); // VIRGL, RESOURCE_BLOB, CONTEXT_INIT
    wr32(GPU_BAR + 0x08, 1), wr32(GPU_BAR + 0x0c, 1);
    wr8(GPU_BAR + 0x14, 1 | 2 | 8);
    memset(ram(RINGS), 0, 0x4000);
    wr16(GPU_BAR + 0x16, 0), wr16(GPU_BAR + 0x18, Q);
    wr64(GPU_BAR + 0x20, RINGS), wr64(GPU_BAR + 0x28, RINGS + 0x1000), wr64(GPU_BAR + 0x30, RINGS + 0x2000);
    wr16(GPU_BAR + 0x1c, 1);
    wr8(GPU_BAR + 0x14, 1 | 2 | 8 | 4);
    next_desc = avail_n = seen = 0;
}

static void q_hdr(uint32_t type, uint32_t ctx) {
    memset(rq, 0, sizeof rq);
    memcpy(rq, &type, 4), memcpy(rq + 16, &ctx, 4);
}
static void q32(unsigned off, uint32_t v) { memcpy(rq + off, &v, 4); }
static void q64(unsigned off, uint64_t v) { memcpy(rq + off, &v, 8); }
static void q_fence(uint64_t id, int ring) { // ring -1: the global timeline
    q32(4, ring < 0 ? 1 : 3), q64(8, id);
    if (ring >= 0) rq[20] = (uint8_t)ring;
}

static int post(uint32_t resp_len) {
    if (next_desc + 2 > Q) next_desc = 0;
    int h = next_desc;
    next_desc += 2;
    done_head[h] = 0;
    memcpy(ram(REQ(h)), rq, rq_len);
    memset(ram(RESP(h)), 0, resp_len);
    struct { uint64_t a; uint32_t l; uint16_t f, n; } d[2] = {{REQ(h), rq_len, 1, (uint16_t)(h + 1)}, {RESP(h), resp_len, 2, 0}};
    memcpy(ram(RINGS + 16u * (unsigned)h), d, 32);
    uint16_t *avail = (uint16_t *)(void *)ram(RINGS + 0x1000);
    avail[2 + avail_n++ % Q] = (uint16_t)h;
    __atomic_store_n(&avail[1], avail_n, __ATOMIC_RELEASE);
    wr16(GPU_BAR + 0x3000, 0);
    return h;
}
static void reap(void) {
    hv_virtio_gpu_poll(b.gpu);
    uint16_t *used = (uint16_t *)(void *)ram(RINGS + 0x2000);
    while (seen != __atomic_load_n(&used[1], __ATOMIC_ACQUIRE)) {
        uint32_t id = rd32(RINGS + 0x2000 + 4 + 8u * (seen++ % Q));
        if (id < Q) done_head[id] = 1;
    }
}
static int wait_for(int h) {
    for (uint64_t t0 = now_ms(); reap(), !done_head[h]; usleep(20))
        if (now_ms() - t0 > (getenv("FUZZ_ABORT") ? 3000 : 30000)) return getenv("FUZZ_ABORT") ? abort(), 0 : 0; // a debugger sees the state
    return 1;
}
static int last;
static uint32_t cmd(uint32_t len) {
    rq_len = len;
    last = post(256);
    if (wait_for(last)) return rd32(RESP(last));
    printf("  FAIL request 0x%x was never answered\n", *(uint32_t *)(void *)rq);
    failures++;
    return 0xdead;
}

static uint32_t c_ctx(uint32_t id, uint32_t capset) { q_hdr(0x200, id), q32(24, 4), q32(28, capset), memcpy(rq + 32, "test", 4); return cmd(96); }
static uint32_t c_ctx_destroy(uint32_t id) { q_hdr(0x201, id); return cmd(24); }
static uint32_t c_blob(uint32_t ctx, uint32_t res, uint64_t blob_id, uint64_t size) { q_hdr(0x10c, ctx), q32(24, res), q32(28, 2), q32(32, 1), q64(40, blob_id), q64(48, size); return cmd(56); }
static uint32_t c_map(uint32_t res, uint64_t off) { q_hdr(0x208, 0), q32(24, res), q64(32, off); return cmd(40); }
static uint32_t c_unmap(uint32_t res) { q_hdr(0x209, 0), q32(24, res); return cmd(32); }
static uint32_t c_unref(uint32_t res) { q_hdr(0x102, 0), q32(24, res); return cmd(32); }
static uint32_t c_attach(uint32_t ctx, uint32_t res) { q_hdr(0x202, ctx), q32(24, res); return cmd(32); }
static uint32_t c_submit(uint32_t ctx, const void *data, uint32_t n) { q_hdr(0x207, ctx), q32(24, n), memcpy(rq + 32, data, n); return cmd(32 + n); }
static uint32_t c_scanout_blob(uint32_t res, uint32_t w, uint32_t h, uint32_t stride, uint32_t offset) {
    q_hdr(0x10d, 0), q32(32, w), q32(36, h), q32(44, res), q32(48, w), q32(52, h), q32(56, 1), q32(64, stride), q32(80, offset);
    return cmd(96);
}

/* ---- the Venus client's way to the server: requests in the queue, buffers at the guest's address ---- */

#define SLOTS 64
#define SLOT_MB 4
static uint32_t slot_res[SLOTS];
static void *dev_blob(uint32_t ctx, uint32_t res, uint64_t blob_id, uint64_t size) {
    for (uint32_t i = 0; i < SLOTS && size <= (uint64_t)SLOT_MB << 20; i++) {
        if (slot_res[i]) continue;
        uint64_t off = (uint64_t)i * SLOT_MB << 20;
        if (c_blob(ctx, res, blob_id, size) != OK) return NULL;
        if (c_attach(ctx, res) != OK || c_map(res, off) != OK_MAP_INFO) return c_unref(res), NULL;
        slot_res[i] = res;
        return hv_phys_ptr(&m, WIN + off, size);
    }
    return NULL;
}
static void dev_unblob(uint32_t ctx, uint32_t res) {
    (void)ctx;
    for (uint32_t i = 0; i < SLOTS; i++)
        if (slot_res[i] == res) slot_res[i] = 0, c_unmap(res), c_unref(res);
}
static int dev_submit(uint32_t ctx, const void *data, size_t n) { return c_submit(ctx, data, (uint32_t)n) == OK ? 0 : 5; }
static const VncTransport way = {dev_blob, dev_unblob, dev_submit};

static uint8_t caps[1024];
static uint32_t caps_len;

static int triangle(uint32_t ctx, int close_it, char *why, size_t n) {
    if (c_ctx(ctx, 4) != OK) return snprintf(why, n, "no context"), -1;
    int r = vnc_open(ctx, caps, caps_len, &way);
    if (r) return snprintf(why, n, "vnc_open gave %d", r), -1;
    r = tux_vkprobe_draw(vnc_get_proc_addr, close_it, why, n);
    if (vnc_broken()) snprintf(why, n, "the server refused a command");
    if (close_it) vnc_close();
    return r;
}

/* ---- the checks ---- */

static void test_caps(void) {
    q_hdr(0x108, 0), q32(24, 2);
    check("capset info 2", cmd(32), OK_CAPSET_INFO);
    check("the third capability set is Venus", rd32(RESP(last) + 24), 4);
    caps_len = rd32(RESP(last) + 32);
    check("its size", caps_len > 0 && caps_len <= 200, 1);
    q_hdr(0x109, 0), q32(24, 4);
    check("the capability set", cmd(32), OK_CAPSET);
    hv_phys_read(&m, RESP(last) + 24, caps, caps_len);
}

static void test_blobs(void) {
    const uint64_t MB = 1 << 20;
    check("ctx", c_ctx(1, 4), OK);
    check("blob", c_blob(1, 10, 0, 3 * 4096), OK);
    check("the same id again", c_blob(1, 10, 0, 4096), BAD_RES);
    check("a blob of 0 bytes", c_blob(1, 11, 0, 0), BAD_PARAM);
    check("a blob of 1 GB and 1 byte", c_blob(1, 11, 0, 1024 * MB + 1), BAD_PARAM);
    check("a blob on no context", c_blob(77, 11, 0, 4096), BAD_CTX);
    check("a blob of memory that is not there", c_blob(1, 11, 0x123456, 4096) >= UNSPEC, 1);
    check("map inside a page", c_map(10, 100), BAD_PARAM);
    check("map past the window", c_map(10, 256 * MB), BAD_PARAM);
    check("map that overflows", c_map(10, UINT64_MAX - 16383), BAD_PARAM);
    check("map of no resource", c_map(99, 0), BAD_RES);
    check("unmap before a map", c_unmap(10), UNSPEC);
    uint8_t *w = b.gpu->win;
    check("the window is zero", w[MB], 0);
    check("map", c_map(10, MB), OK_MAP_INFO);
    check("the guest's address is the window", hv_phys_ptr(&m, WIN + MB, 16384) == w + MB, 1);
    check("map twice", c_map(10, 2 * MB), UNSPEC);
    check("a new blob is zero", w[MB + 5], 0);
    memset(w + MB, 0xab, 12288);
    check("unmap", c_unmap(10), OK);
    check("after an unmap the window is zero", w[MB + 5], 0);
    w[MB + 5] = 9; // a late guest write lands in the zero pages
    check("map elsewhere", c_map(10, 0), OK_MAP_INFO);
    check("the blob kept its bytes", w[5], 0xab);
    check("unref while mapped", c_unref(10), OK);
    check("the window is zero again", w[5], 0);
    check("the memory went back", virgl_renderer_get_memory_used() < 65536, 1);

    // The cap: MEM_MB in all, then no more; what is freed can be used again.
    int n = 0;
    uint32_t st = OK;
    for (; n < 40 && st == OK; n += st == OK) st = c_blob(1, 100 + (uint32_t)n, 0, 16 * MB);
    check("blobs of 16 MB until the cap", (uint64_t)n, MEM_MB / 16 - 1); // the context's own page is in it
    check("past the cap", st >= UNSPEC, 1);
    check("in use", virgl_renderer_get_memory_used() <= MEM_MB * MB, 1);
    check("a freed one", c_unref(100), OK);
    check("makes room", c_blob(1, 100, 0, 16 * MB), OK);
    for (int i = 0; i < n; i++) c_unref(100 + (uint32_t)i);
    check("ctx destroy", c_ctx_destroy(1), OK);
}

static void test_triangle(void) {
    char why[500] = "";
    uint64_t t = now_ms();
    int r = triangle(CTX, 1, why, sizeof why);
    printf("  triangle through the queue: %s%s, %llu commands, %llu ms\n", r ? "FAIL " : "correct", why, (unsigned long long)vnc_commands(), (unsigned long long)(now_ms() - t));
    check("every pixel of the triangle", r != 0, 0);
    check("ctx destroy", c_ctx_destroy(CTX), OK);
}

static void test_scanout(void) {
    enum { W = 64, H = 32, STRIDE = 512, OFF = 4096 };
    check("ctx", c_ctx(2, 4), OK);
    check("blob", c_blob(2, 20, 0, 32768), OK);
    check("map", c_map(20, 0), OK_MAP_INFO);
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) memcpy(b.gpu->win + OFF + y * STRIDE + x * 4, &(uint32_t){0xff000000u | (uint32_t)(y << 8 | x)}, 4);
    check("a scanout past the blob", c_scanout_blob(20, W, 64, STRIDE, OFF), BAD_PARAM);
    check("a stride below the width", c_scanout_blob(20, W, H, 100, 0), BAD_PARAM);
    check("the blob as the scanout", c_scanout_blob(20, W, H, STRIDE, OFF), OK);
    check("the device shows it", b.gpu->scanout3d_res, 20);
    uint64_t serial = 0;
    IOSurfaceRef s = hv_vgpu_virgl_scanout_ops()->blit(rend, 20, (HvGpu3dBox){.w = W, .h = H, .d = 1}, W, H, &serial);
    int bad = s == NULL;
    if (s) {
        IOSurfaceLock(s, kIOSurfaceLockReadOnly, NULL);
        const uint8_t *p = IOSurfaceGetBaseAddress(s);
        for (int y = 0; y < H; y++)
            for (int x = 0; x < W; x++) bad += *(const uint32_t *)(const void *)(p + (size_t)y * IOSurfaceGetBytesPerRow(s) + x * 4) != (0xff000000u | (uint32_t)(y << 8 | x));
        IOSurfaceUnlock(s, kIOSurfaceLockReadOnly, NULL);
        CFRelease(s);
    }
    check("wrong pixels on the screen", (uint64_t)bad, 0);
    check("unref of the scanout", c_unref(20), OK);
    check("ctx destroy", c_ctx_destroy(2), OK);
}

static double cpu_s(void) {
    struct rusage u;
    getrusage(RUSAGE_SELF, &u);
    return (double)(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + (u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6;
}

static void test_pause(void) {
    char why[500] = "";
    check("a pause with no context", (uint64_t)hv_vgpu_virgl_quiesce(rend, 1500), 0);
    check("the triangle, its device left open", triangle(CTX, 0, why, sizeof why) != 0, 0);
    uint64_t t = now_ms();
    check("a pause with a live device", (uint64_t)hv_vgpu_virgl_quiesce(rend, 1500), 0);
    printf("  pause with a live device: %llu ms\n", (unsigned long long)(now_ms() - t));
    // A guest that stopped in the middle of a command: the ring never gets quiet, so the pause must give up in time.
    uint32_t junk[2] = {0xffffffff, 0xffffffff};
    check("a second context", c_ctx(6, 4), OK);
    check("junk for it", c_submit(6, junk, 8), OK);
    // A fence on a ring of a queue that is not there must not wait for good.
    q_hdr(0x207, CTX), q32(24, 8), q32(32, 178), q32(36, 0), q_fence(900, 7);
    check("a fence on an absent queue is answered", cmd(40) != 0xdead, 1);
    double c0 = cpu_s();
    usleep(600000);
    double used = cpu_s() - c0;
    printf("  CPU of 0.6 s with a broken context: %.3f s\n", used);
    check("a broken context does not spin", used < 0.3, 1);
    t = now_ms();
    (void)hv_vgpu_virgl_quiesce(rend, 1500);
    check("a pause with a broken context ends in time", now_ms() - t < 1700, 1);
    check("destroy the broken one", c_ctx_destroy(6), OK);
}

static void test_reset(void) {
    // The open device, the ring and its blobs of test_pause are still there.
    check("blobs before the reset", virgl_renderer_get_memory_used() > 0, 1);
    uint64_t t = now_ms();
    wr8(GPU_BAR + 0x14, 0);
    check("a reset with a live device is quick", now_ms() - t < 3000, 1);
    memset(slot_res, 0, sizeof slot_res);
    for (int i = 0; i < 200 && virgl_renderer_get_memory_used(); i++) usleep(10000);
    check("no blob memory stays", virgl_renderer_get_memory_used(), 0);
    check("the window is zero", *(uint32_t *)(void *)(b.gpu->win + 4096), 0);
    driver_setup();
}

/* ---- random input ---- */

static uint64_t rng;
static uint32_t rnd(void) { return rng ^= rng << 13, rng ^= rng >> 7, rng ^= rng << 17, (uint32_t)(rng >> 16); }
static uint64_t odd(void) {
    static const uint64_t v[] = {0, 1, 2, 3, 4, 63, 64, 4095, 4096, 16383, 16384, 65536, 1u << 20, 256u << 20, (256u << 20) - 16384, 1u << 30, UINT32_MAX, UINT32_MAX - 1,
                                 1ull << 32, 1ull << 52, UINT64_MAX, UINT64_MAX - 16383, VIRT_MEM, PAGES, WIN, WIN + 16384};
    return rnd() % 4 ? v[rnd() % (sizeof v / sizeof *v)] : rnd();
}

static void fuzz_commands(int count) {
    static const uint32_t types[] = {0x102, 0x103, 0x104, 0x106, 0x107, 0x109, 0x10c, 0x10c, 0x10c, 0x10d, 0x200, 0x200, 0x201, 0x202, 0x203, 0x204, 0x207, 0x208, 0x208, 0x209};
    int lost = 0, ok = 0, open_heads[32], nopen = 0;
    for (int i = 0; i < count && !lost; i++) {
        uint32_t type = types[rnd() % (sizeof types / sizeof *types)], ctx = rnd() % 5;
        q_hdr(type, ctx);
        for (unsigned off = 24; off < 160; off += 4)
            if (rnd() % 3) q32(off, (uint32_t)odd());
        q32(24, rnd() % 12); // ids that meet
        rq_len = 160;
        switch (type) {
        case 0x10c: // mostly well formed, so that it gets past the device
            q32(28, 1 + rnd() % 3), q32(32, rnd() % 8);
            if (rnd() % 4) q64(48, 1 + rnd() % 100000);
            if (rnd() % 4) q64(40, rnd() % 2 ? 0 : 0x1000 + rnd() % 64);
            if (rnd() % 2) q32(36, 0), q32(28, 2);
            else q32(36, 1), q64(56, PAGES + rnd() % 4096), q32(64, 4096 * (1 + rnd() % 30));
            break;
        case 0x208: if (rnd() % 4) q64(32, (uint64_t)(rnd() % 16384) << 14); break;
        case 0x10d: q32(24, 0), q32(28, 0), q32(32, 16 + rnd() % 64), q32(36, 16 + rnd() % 64), q32(40, 0), q32(44, rnd() % 12), q32(48, 128), q32(52, 128), q32(56, 1), q32(64, 512), q32(80, (uint32_t)odd()); break;
        case 0x200: q32(16, ctx), q32(24, 4), q32(28, rnd() % 4 ? 4 : (uint32_t)odd()); break;
        case 0x207: q32(24, 4 * (rnd() % 32)); break;
        default: break;
        }
        if (rnd() % 3 == 0) q_fence(rnd(), (int)(rnd() % 6) - 1);
        open_heads[nopen++] = post(256);
        if (nopen == 32 || rnd() % 8 == 0 || i + 1 == count) {
            for (int k = 0; k < nopen; k++) {
                if (!wait_for(open_heads[k])) lost++, printf("  request 0x%x lost\n", rd32(REQ(open_heads[k])));
                else ok += rd32(RESP(open_heads[k])) < UNSPEC;
            }
            nopen = 0;
        }
        if (rnd() % 512 == 0) hv_vgpu_virgl_quiesce(rend, 300);
        if (rnd() % 2048 == 0) wr8(GPU_BAR + 0x14, 0), driver_setup(), nopen = 0; // what was open is gone
    }
    printf("  random commands: %d sent, %d accepted\n", count, ok);
    check("every random command is answered", (uint64_t)lost, 0);
    wr8(GPU_BAR + 0x14, 0);
    memset(slot_res, 0, sizeof slot_res);
    for (int i = 0; i < 300 && virgl_renderer_get_memory_used(); i++) usleep(10000);
    check("no blob memory stays after random commands", virgl_renderer_get_memory_used(), 0);
    driver_setup();
}

static int damage_from, seen_cmds, damaged;
static void damage(void *data, size_t n) {
    if (seen_cmds++ < damage_from || damaged > 3 || rnd() % 4) return;
    uint8_t *p = data;
    size_t at = n > 8 && rnd() % 8 ? 8 + rnd() % (n - 8) : rnd() % n;
    static int say = -1;
    if (say < 0) say = getenv("FUZZ_SAY") != NULL;
    uint8_t old = p[at];
    if (rnd() % 2) p[at] ^= (uint8_t)(1u << rnd() % 8);
    else {
        uint32_t v = (uint32_t)odd();
        at &= ~(size_t)3;
        memcpy(p + at, &v, n - at < 4 ? n - at : 4);
    }
    damaged++;
    if (say) printf("    command %u (number %d, %zu bytes): byte %zu, was %02x is %02x\n", *(uint32_t *)data, seen_cmds, n, at, old, p[at]);
}
static void fuzz_stream(int count) {
    int fine = 0;
    vnc_answer_s = 2;
    char why[500];
    for (int i = 0; i < count; i++) {
        seen_cmds = 0, damaged = 0, damage_from = (int)(rnd() % 90);
        vnc_tap = damage;
        fine += triangle(CTX, 0, why, sizeof why) == 0;
        vnc_tap = NULL;
        if (rnd() % 4 == 0) hv_vgpu_virgl_quiesce(rend, 200);
        vnc_close();
        c_ctx_destroy(CTX);
    }
    printf("  damaged streams: %d, of which %d still drew the triangle\n", count, fine);
    check("the triangle after them", triangle(CTX, 1, why, sizeof why) != 0, 0);
    c_ctx_destroy(CTX);
}

static int run(int argc, char **argv) {
    checks = failures = 0;
    if (!getenv("VKR_VULKAN_LIBRARY")) return printf("test_vgpu_venus: VKR_VULKAN_LIBRARY names no driver\n"), 1;
    int n = argc > 2 ? atoi(argv[2]) : 0;
    rng = argc > 3 ? strtoull(argv[3], NULL, 0) * 0x9e3779b97f4a7c15ull + 1 : 0x1234567;
    const char *tmp = getenv("TMPDIR");
    snprintf(dir, sizeof dir, "%s/tux-vgpu-venus-XXXXXX", tmp ? tmp : "/tmp");
    if (!mkdtemp(dir)) return 1;
    setenv("HV_RAM_NO_LEDGER", "1", 1), setenv("HV_NO_SOUND", "1", 1), setenv("HV_GL_CACHE", "off", 1);
    setenv("HV_GPU_VENUS", "1", 1), setenv("MVK_CONFIG_LOG_LEVEL", "0", 0);
    char mb[16], path[600];
    snprintf(mb, sizeof mb, "%d", MEM_MB);
    setenv("HV_VENUS_MEM_MB", mb, 1);
    snprintf(path, sizeof path, "%s/root", dir);
    int fd = open(path, O_CREAT | O_TRUNC | O_RDWR, 0600);
    if (fd < 0 || ftruncate(fd, 1 << 20)) return 1;
    close(fd);
    static const uint8_t mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
    memset(&b, 0, sizeof b);
#ifdef VGPU_VENUS_EMBED
    static uint8_t *code; // no CPU runs here, so plain pages do
    if (!code) code = mmap(NULL, 4 << 20, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    int made = hv_machine_init_jit(&m, code, code, 4 << 20);
#else
    int made = hv_machine_init(&m, 4 << 20);
#endif
    if (hv_disk_open(&root, path, 0, 0) != 0 || made != 0 || hv_virt_create(&b, &m, cpus, 1, 64ull << 20, &root, mac, 0) != 0)
        return printf("cannot build the board\n"), 1;
    hv_virt_reset(&b);
    if (!(rend = hv_vgpu_virgl_create())) return printf("no renderer\n"), 1;
    wr8(GPU_BAR + 0x14, 0);
    check("set_3d with the renderer", (uint64_t)hv_virtio_gpu_set_3d(b.gpu, hv_vgpu_virgl_ops(), rend), 0);
    driver_setup();
    check("the driver took blobs and context types", b.gpu->vio.driver_features & 0x19, 0x19);
    test_caps();
    if (argc > 1 && !strcmp(argv[1], "commands")) fuzz_commands(n);
    else if (argc > 1 && !strcmp(argv[1], "stream")) fuzz_stream(n);
    else {
        test_blobs();
        test_triangle();
        test_scanout();
        test_pause();
        test_reset();
        test_triangle(); // the next guest
        fuzz_commands(4000);
        test_triangle();
    }
    check("a context left live for the teardown", c_ctx(9, 4), OK);
    check("a mapped blob too", c_blob(9, 90, 0, 65536) == OK && c_map(90, 0) == OK_MAP_INFO, 1);
    hv_virt_destroy(&b);
    hv_vgpu_virgl_destroy(rend);
    check("no blob memory stays after the machine", virgl_renderer_get_memory_used(), 0);
    hv_machine_free(&m);
    hv_disk_close(&root);
    unlink(path), rmdir(dir);
    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}

#ifdef VGPU_VENUS_EMBED
int tux_vkprobe_device(const char *driver, void (*log)(const char *line)) {
    static const char *const keys[] = {"HV_RAM_NO_LEDGER", "HV_NO_SOUND", "HV_GL_CACHE", "HV_GPU_VENUS", "HV_VENUS_MEM_MB"};
    char *argv[] = {"device", NULL};
    embed_log = log;
    setenv("VKR_VULKAN_LIBRARY", driver, 1);
    int bad = run(1, argv);
    for (size_t i = 0; i < sizeof keys / sizeof *keys; i++) unsetenv(keys[i]); // a machine may start in this process later
    return bad;
}
#else
int main(int argc, char **argv) {
    setvbuf(stdout, NULL, _IONBF, 0);
    alarm(600);
    return run(argc, argv);
}
#endif
