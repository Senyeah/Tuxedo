/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "vm.h"
#include "linux_boot.h"
#include "vgpu_metal.h"
#include "virt.h"
#ifdef HV_GFX
#include "vgpu_virgl.h"
#endif

#include <TargetConditionals.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <math.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <signal.h>
#include <sys/ucontext.h>
#include <stdio.h>
#include <time.h>

#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "additions.h"
#include "power.h"
#include "hoststat.h"
#include "insights.h"
#include "audio_mac.h"
#include "sound.h"
#include "dispatch.h"
#include "probe.h"
#include "net_slirp.h"
#include "status.h"

static HvMachine m;
static HvCpu cpus[HV_MAX_CPUS]; /* the board takes them as an array */
static int ncpus = 1;
static HvVirt virt = {.mem.fd = -1};
static HvBoardDevs devs;
static _Atomic int input_stopping = 1;
static void stop_pointer(void);
/* UI display changes may arrive before or during the background machine creation. */
static os_unfair_lock display_lock = OS_UNFAIR_LOCK_INIT;
static CFTypeRef display_layer;
static int display_layer_set;
static HvVgpuFrameSink display_sink; /* under display_lock */
static void *display_sink_opaque;
static HvVgpuCursorSink cursor_sink; /* under display_lock */
static void *cursor_sink_opaque;
static uint32_t display_w, display_h;
static int display_mode_set;
static _Atomic int touch_mode, pointer_hidden; /* pointer_hidden changes under display_lock */
static double display_scale = 1; /* only reported to the guest, not used for drawing */
static _Atomic(const HvBoardDevs *) display_devs; /* published only when the board is ready */
typedef struct VgpuDisplay { HvVirtioGpu *gpu; HvVgpuMetal *presenter; } VgpuDisplay;
static VgpuDisplay vgpu;
#ifdef HV_GFX
static HvVgpuVirgl *virgl; /* the renderer behind vgpu.gpu (--gpu-accel) */
#endif
static HvDisk disk = {.fd = -1, .wfd = -1};
static void insights_set_live(int on);
static HvDisk swap_disk = {.fd = -1, .wfd = -1};
static uint64_t swap_mb;
static int machine_created, signals_installed;
static int net_on;
static void (*exit_cb)(int);
static pthread_t secondary_threads[HV_MAX_CPUS], kicker;
static int secondary_started[HV_MAX_CPUS], kicker_started;
static _Atomic int kicker_stopped;
static pthread_t primary_thread;
static int primary_started;
static void sound_stopped(void);
/* hv_vm_pause: one caller at a time; the kicker sleeps meanwhile. */
static pthread_mutex_t pause_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t pause_cv = PTHREAD_COND_INITIALIZER;
static _Atomic int vm_paused, in_background;
static int gpu_held, gpu_gone = 1; /* under pause_mu; gone: no machine with a GPU */

HvMachine *hv_vm_machine(void) { return &m; }
HvVirt *hv_vm_virt(void) { return machine_created ? &virt : NULL; }
const HvBoardDevs *hv_vm_devs(void) { return &devs; }
HvCpu *hv_vm_cpu(int index) { return index >= 0 && index < ncpus ? &cpus[index] : NULL; }
int hv_vm_ncpus(void) { return ncpus; }

/* The virtio GPU and its presenter, which is NULL without Metal. */
static void vgpu_set_layer(void *d, void *layer) { hv_vgpu_metal_set_layer(((VgpuDisplay *)d)->presenter, layer); }
static uint64_t vgpu_frames(void *d) { return hv_vgpu_metal_frames(((VgpuDisplay *)d)->presenter); }
static int vgpu_snapshot(void *d, uint8_t *bgra, uint32_t w, uint32_t h) {
    return hv_vgpu_metal_snapshot(((VgpuDisplay *)d)->presenter, bgra, w, h);
}
static int vgpu_pointer(void *d, int *x, int *y) {
    HvVirtioGpu *g = ((VgpuDisplay *)d)->gpu;
    pthread_mutex_lock(&g->mu);
    int shown = g->cursor.resource != 0;
    /* The cursor's position is its image's top left; the pointer is at the hot spot. */
    if (shown) *x = g->cursor.x + (int)g->cursor.hot_x, *y = g->cursor.y + (int)g->cursor.hot_y;
    pthread_mutex_unlock(&g->mu);
    return shown ? 0 : -1;
}
static void vgpu_set_mode(void *d, uint32_t w, uint32_t h) { hv_virtio_gpu_set_mode(((VgpuDisplay *)d)->gpu, w, h); }
static void vgpu_hide_cursor(void *d, int hidden) { hv_vgpu_metal_hide_cursor(((VgpuDisplay *)d)->presenter, hidden); }
static void vgpu_set_sink(void *d, HvVgpuFrameSink sink, void *opaque) { hv_vgpu_metal_set_sink(((VgpuDisplay *)d)->presenter, sink, opaque); }
static void vgpu_set_cursor_sink(void *d, HvVgpuCursorSink sink, void *opaque) { hv_vgpu_metal_set_cursor_sink(((VgpuDisplay *)d)->presenter, sink, opaque); }
static const HvDisplayOps vgpu_display = {vgpu_set_layer, vgpu_frames, vgpu_snapshot, vgpu_pointer, vgpu_set_mode,
                                          vgpu_hide_cursor, vgpu_set_sink, vgpu_set_cursor_sink};

static const HvBoardDevs *shown_display(void) { return atomic_load_explicit(&display_devs, memory_order_acquire); }

const char *hv_vm_reason_name(int r) {
    switch (r) {
    case HV_EXIT_HALT: return "halt";
    case HV_EXIT_WFI: return "wfi with nothing to wake it";
    case HV_EXIT_UNSUPPORTED: return "unsupported";
    case HV_EXIT_FAULT_LOOP: return "fault on the exception vector";
    default: return "other";
    }
}

/* Console input waits here until the UART's 64-byte FIFO has room. Lock order: device lock, then this. */
static os_unfair_lock console_lock = OS_UNFAIR_LOCK_INIT;
static uint8_t *console_queue;
static size_t console_head, console_len, console_cap;
static void (*console_out)(void *opaque, uint8_t c);
static void *console_out_opaque;
static void (*uart_own_out)(void *opaque, uint8_t c);
static void *uart_own_opaque;

/* Under the device lock. */
static void console_apply_output(void) {
    if (!devs.uart) return;
    devs.uart->output = console_out ? console_out : uart_own_out;
    devs.uart->output_opaque = console_out ? console_out_opaque : uart_own_opaque;
}

static void console_attach(void) {
    if (!devs.uart) return;
    uart_own_out = devs.uart->output, uart_own_opaque = devs.uart->output_opaque;
    console_apply_output();
}

void hv_vm_console_set_output(void (*out)(void *opaque, uint8_t c), void *opaque) {
    int live = machine_created && devs.uart;
    if (live) hv_dev_lock(&m);
    console_out = out, console_out_opaque = opaque;
    if (live) console_apply_output();
    if (live) hv_dev_unlock(&m);
}

void hv_vm_console_input(const uint8_t *bytes, size_t n) {
    if (!n) return;
    os_unfair_lock_lock(&console_lock);
    if (console_head && console_len + n > console_cap) {
        memmove(console_queue, console_queue + console_head, console_len - console_head);
        console_len -= console_head, console_head = 0;
    }
    if (console_len + n > console_cap) {
        size_t cap = console_cap ? console_cap : 4096;
        while (cap < console_len + n) cap *= 2;
        uint8_t *grown = realloc(console_queue, cap);
        if (!grown) {
            os_unfair_lock_unlock(&console_lock);
            return;
        }
        console_queue = grown, console_cap = cap;
    }
    memcpy(console_queue + console_len, bytes, n);
    console_len += n;
    os_unfair_lock_unlock(&console_lock);
    if (!atomic_load(&input_stopping)) hv_machine_wake(&m); /* a CPU in WFI ticks only when woken */
}

/* Under the device lock, from the board's tick. */
static void console_pump(void) {
    if (!devs.uart) return;
    os_unfair_lock_lock(&console_lock);
    while (console_head < console_len && hv_pl011_receive(devs.uart, console_queue[console_head])) console_head++;
    if (console_head == console_len) console_head = console_len = 0;
    os_unfair_lock_unlock(&console_lock);
}

static void console_reset(void) {
    console_out = NULL, console_out_opaque = NULL;
    uart_own_out = NULL, uart_own_opaque = NULL;
    os_unfair_lock_lock(&console_lock);
    free(console_queue);
    console_queue = NULL;
    console_head = console_len = console_cap = 0;
    os_unfair_lock_unlock(&console_lock);
}

/* Host-side device work on CPU 0's thread each tick. */
/* Under the device lock (or before the guest runs): the device's status into the virt board. */
static unsigned status_gen;
static void status_apply(void) {
    HvStatusView v;
    hv_status_get(&v);
    hv_virt_set_battery(&virt, v.battery_level, v.battery_state, v.current_ma, v.to_empty_min, v.to_full_min);
    hv_virt_set_temperatures(&virt, v.temp_cdeg);
    if (v.volume >= 0) hv_virtio_snd_set_volume(virt.snd, (int)lround(v.volume * 100));
}

static void guest_backlight(void *opaque, uint8_t value) {
    (void)opaque;
    hv_status_guest_brightness(value);
}

static void guest_volume(void *opaque, int percent, int muted) {
    (void)opaque;
    hv_status_guest_volume(percent, muted);
}

static void board_poll(void) {
    if (hv_status_devices_changed(&status_gen)) status_apply();
    if (net_on) hv_net_poll();
    console_pump();
}

static int fail(char *err, size_t n, const char *msg) {
    if (err && n) snprintf(err, n, "%s", msg);
    return -1;
}

/* A branch landing where no translation is (an illegal instruction, or a fault
   fetching one): say where, and which direct branches in translated code lead
   there, for a crash report cannot. */
static struct sigaction prior_ill, prior_bus, prior_segv;
static void on_ill(int sig, siginfo_t *info, void *ctx) {
    if (hv_probe_signal(sig, ctx)) return; /* the engine asked the CPU about a word */
    ucontext_t *uc = ctx;
    uint64_t pc = uc->uc_mcontext->__ss.__pc, rx = (uint64_t)(uintptr_t)m.jit.base, size = (uint64_t)m.jit.capacity * 4;
    uint64_t used = (uint64_t)m.jit.used * 4;
    int in_rx = pc >= rx && pc < rx + size;
    int fetch = (uint64_t)(uintptr_t)info->si_addr == pc;
    if (sig == SIGILL || in_rx || fetch) {
        fprintf(stderr, "tuxvm: signal %d in translated code: pc %llx (rx %llx size %llx used %llx, pc is rx%+lld), full flushes %llu, lr %llx, addr %p\n",
                sig, (unsigned long long)pc, (unsigned long long)rx, (unsigned long long)size, (unsigned long long)used, (long long)(pc - rx),
                (unsigned long long)m.stats.block_flushes, (unsigned long long)uc->uc_mcontext->__ss.__lr, info->si_addr);
        for (int i = 0; i < 29; i++) fprintf(stderr, "x%d=%llx%c", i, (unsigned long long)uc->uc_mcontext->__ss.__x[i], i % 6 == 5 ? '\n' : ' ');
        fprintf(stderr, "\n");
        fprintf(stderr, "sp=%llx ram %llx size %llx\n", (unsigned long long)uc->uc_mcontext->__ss.__sp, (unsigned long long)(uintptr_t)devs.ram, (unsigned long long)devs.ram_size);
        {
            uint64_t x7 = uc->uc_mcontext->__ss.__x[7], x28 = uc->uc_mcontext->__ss.__x[28];
            if (x7 >= x28 && x7 < x28 + sizeof(HvCpu)) {
                const uint64_t *ent = (const uint64_t *)(uintptr_t)(x7 + 0x500);
                fprintf(stderr, "tlb entry at +%llx:", (unsigned long long)(x7 - x28));
                for (int i = 0; i < 16; i++) fprintf(stderr, " %llx", (unsigned long long)ent[i]);
                fprintf(stderr, "\n");
            }
        }
        for (int i = 0; i < ncpus; i++)
            fprintf(stderr, "  cpu %d: guest pc %llx el%u miss site %llx\n", i, (unsigned long long)cpus[i].pc, cpus[i].el, (unsigned long long)cpus[i].miss_site);
        if (in_rx) { /* the code it ran up to here, as it stands */
            uint64_t from = pc - 0x300 < rx ? rx : pc - 0x300;
            fprintf(stderr, "  words from rx+%llx:", (unsigned long long)(from - rx));
            for (uint64_t at = from; at < pc + 0x600 && at < rx + size; at += 4) {
                if (((at - from) & 0x1f) == 0) fprintf(stderr, "\n   ");
                fprintf(stderr, " %08x", *(const uint32_t *)(uintptr_t)at);
            }
            fprintf(stderr, "\n");
        }
        { /* x15 after a chained exit's check: the literal it loaded. Which exits, and where do they go now? */
            uint64_t x15 = uc->uc_mcontext->__ss.__x[15];
            const uint32_t *w15 = (const uint32_t *)(uintptr_t)rx;
            uint64_t n15 = used / 4 < m.jit.capacity ? used / 4 : m.jit.capacity;
            int shown = 0;
            for (uint64_t k = 0; k + 8 < n15 && shown < 12; k++) {
                if ((w15[k] & 0xff00001fu) != 0x5800000fu) continue; /* ldr x15, literal */
                int64_t lo = (int64_t)(int32_t)(w15[k] << 8) >> 13;
                uint64_t at = k + (uint64_t)lo;
                if (at + 1 >= n15) continue;
                uint64_t lit = w15[at] | (uint64_t)w15[at + 1] << 32;
                if (lit != x15) continue;
                /* eor x6; orr; cbnz; B */
                uint32_t b = w15[k + 4];
                if ((b & 0xfc000000u) != 0x14000000u) continue;
                int64_t off = (int64_t)(b << 6) >> 6;
                fprintf(stderr, "  exit at rx+%llx: B word %08x to rx+%llx\n", (unsigned long long)(k + 4) * 4, b, (unsigned long long)((int64_t)(k + 4) + off) * 4);
                shown++;
            }
        }
        if (!in_rx || pc >= rx + used) {
            /* Who branches there? */
            const uint32_t *w = (const uint32_t *)(uintptr_t)rx;
            int found = 0;
            uint64_t words = used / 4 < m.jit.capacity ? used / 4 : m.jit.capacity;
            for (uint64_t k = 0; k < words && found < 8; k++) {
                uint32_t i = w[k];
                int64_t off;
                if ((i & 0x7c000000u) == 0x14000000u) off = (int64_t)(i << 6) >> 6;
                else if ((i & 0xff000010u) == 0x54000000u || (i & 0x7e000000u) == 0x34000000u) off = (int64_t)(int32_t)(i << 8) >> 13;
                else if ((i & 0x7e000000u) == 0x36000000u) off = (int64_t)(int32_t)(i << 13) >> 18;
                else continue;
                if (rx + k * 4 + (uint64_t)(off * 4) != pc && rx + k * 4 + (uint64_t)(off * 4) != pc - 4) continue;
                found++;
                fprintf(stderr, "  branch at rx+%llx (word %08x) leads there; around it:", (unsigned long long)k * 4, i);
                for (int64_t d = -6; d <= 3; d++)
                    if ((int64_t)k + d >= 0 && (uint64_t)((int64_t)k + d) < words) fprintf(stderr, " %08x", w[k + d]);
                fprintf(stderr, "\n");
            }
            if (!found) fprintf(stderr, "  no direct branch in %llu MB of code leads there\n", (unsigned long long)(used >> 20));
            /* Which slot or cache entry holds it? */
            for (uint32_t k = 0; k < m.max_slots; k++)
                if (m.slots && m.slots[k] == pc) fprintf(stderr, "  chain slot %u holds it\n", k);
        }
        fflush(stderr);
    }
    struct sigaction *prior = sig == SIGILL ? &prior_ill : sig == SIGBUS ? &prior_bus : &prior_segv;
    sigaction(sig, prior, NULL);
}

void (*hv_prof_register)(void);

void hv_vm_set_display_layer(void *layer) {
    CFTypeRef retained = layer ? CFRetain(layer) : NULL;
    os_unfair_lock_lock(&display_lock);
    CFTypeRef previous = display_layer;
    display_layer = retained;
    display_layer_set = 1;
    const HvBoardDevs *shown = shown_display();
    if (shown && shown->display) shown->display->set_layer(shown->display_opaque, layer);
    os_unfair_lock_unlock(&display_lock);
    if (previous) CFRelease(previous);
}

void hv_vm_set_display_sink(HvVgpuFrameSink sink, void *opaque) {
    os_unfair_lock_lock(&display_lock);
    display_sink = sink, display_sink_opaque = opaque;
    const HvBoardDevs *shown = shown_display();
    if (shown && shown->display) shown->display->set_sink(shown->display_opaque, sink, opaque);
    os_unfair_lock_unlock(&display_lock);
}

void hv_vm_set_cursor_sink(HvVgpuCursorSink sink, void *opaque) {
    os_unfair_lock_lock(&display_lock);
    cursor_sink = sink, cursor_sink_opaque = opaque;
    const HvBoardDevs *shown = shown_display();
    if (shown && shown->display) shown->display->set_cursor_sink(shown->display_opaque, sink, opaque);
    os_unfair_lock_unlock(&display_lock);
}

HvVmGpuCounts hv_vm_gpu_cursor_counts(void) {
    HvVmGpuCounts c = {0};
    HvVirtioGpu *g = vgpu.gpu;
    if (!g) return c;
    pthread_mutex_lock(&g->mu);
    c.cursor_updates = g->cursor.updates, c.cursor_images = g->cursor.image_updates, c.flushes = g->flushes;
    pthread_mutex_unlock(&g->mu);
    HvVgpuStats s;
    hv_vgpu_metal_stats(vgpu.presenter, &s);
    c.presents = s.pulls;
    return c;
}

uint64_t hv_vm_gpu_frames(void) {
    const HvBoardDevs *shown = shown_display();
    return shown && shown->display ? shown->display->frames(shown->display_opaque) : 0;
}

void hv_vm_set_display_mode(uint32_t width, uint32_t height) {
    os_unfair_lock_lock(&display_lock);
    display_w = width, display_h = height, display_mode_set = 1;
    const HvBoardDevs *shown = shown_display();
    if (shown && shown->display) shown->display->set_mode(shown->display_opaque, width, height);
    os_unfair_lock_unlock(&display_lock);
}

void hv_vm_set_display_scale(double scale) {
    os_unfair_lock_lock(&display_lock);
    display_scale = scale > 0 ? scale : 1;
    os_unfair_lock_unlock(&display_lock);
}

int hv_vm_display(uint32_t *w, uint32_t *h, double *scale) {
    os_unfair_lock_lock(&display_lock);
    int set = display_mode_set;
    if (set) *w = display_w, *h = display_h, *scale = display_scale;
    os_unfair_lock_unlock(&display_lock);
    return set;
}

static void publish_display(void) {
    // The setters and publication share this lock: an older preboot target can
    // never overwrite a monitor change made while the board was being built.
    os_unfair_lock_lock(&display_lock);
    const HvDisplayOps *ops = devs.display;
    if (ops && display_mode_set) ops->set_mode(devs.display_opaque, display_w, display_h);
    if (ops && display_layer_set) ops->set_layer(devs.display_opaque, (void *)display_layer);
    if (ops) ops->hide_cursor(devs.display_opaque, atomic_load(&pointer_hidden));
    if (ops && display_sink) ops->set_sink(devs.display_opaque, display_sink, display_sink_opaque);
    if (ops && cursor_sink) ops->set_cursor_sink(devs.display_opaque, cursor_sink, cursor_sink_opaque);
    atomic_store_explicit(&display_devs, &devs, memory_order_release);
    os_unfair_lock_unlock(&display_lock);
}

/* A folder that cannot be opened is left out and logged: the machine still boots. */
static void set_folders(const HvVmConfig *c) {
    hv_fs_folders_clear();
    for (int i = 0; i < c->nfolders && i < HV_FS_MAX_FOLDERS; i++) {
        const HvVmFolder *f = &c->folders[i];
        if (!f->name) continue; /* a hole: indexes stay the folders' own */
        if (hv_fs_folder_set(i, f->id, f->name, f->path, f->mode) != 0)
            fprintf(stderr, "tuxvm: folder %s: %s\n", f->name ? f->name : "?", strerror(errno));
    }
}

/* HV_SWAP_FILE and HV_SWAP_MB (the most): a swap disk, after guest RAM and the JIT region have their address space.
   A swap disk that does not fit is left out: the machine starts without it. */
static void add_swap(void) {
    swap_mb = 0;
    const char *path = getenv("HV_SWAP_FILE"), *mb = getenv("HV_SWAP_MB");
    if (!path || !*path || !mb || atoll(mb) <= 0) return;
    uint64_t want = (uint64_t)atoll(mb) << 20;
    if (hv_disk_open_swap(&swap_disk, path, want, 256ull << 20) != 0) {
        fprintf(stderr, "tuxvm: swap disk: no room for 256 MB (asked %s MB)\n", mb);
        return;
    }
    if (hv_virt_add_swap(&virt, &swap_disk) != 0) {
        fprintf(stderr, "tuxvm: swap disk: the device was not added\n");
        hv_disk_close(&swap_disk);
        return;
    }
    swap_mb = swap_disk.size >> 20;
    fprintf(stderr, "tuxvm: swap disk %llu MB (asked %s MB)\n", (unsigned long long)swap_mb, mb);
}

uint64_t hv_vm_swap_mb(void) { return swap_mb; }

static int create_virt(const HvVmConfig *c, uint64_t ram_size, char *err, size_t errlen) {
    static const uint8_t mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56}; /* QEMU's default */
    set_folders(c);
    hv_additions_reset(); /* a new machine has no media, job or events */
    hv_power_reset();
    if (hv_virt_create(&virt, &m, cpus, ncpus, ram_size, c->disk ? &disk : NULL, mac, c->nfolders > 0 || c->fs_always) != 0)
        return fail(err, errlen, "Cannot create the board or map the guest RAM.");
    /* Before the tree: it holds the backlight's level at boot. */
    HvStatusView st;
    hv_status_get(&st);
    hv_status_devices_changed(&status_gen);
    status_apply();
    hv_virt_set_backlight(&virt, st.brightness >= 0 ? (uint8_t)lround(st.brightness * 255) : 255);
    virt.backlight.on_brightness = guest_backlight;
    if (virt.snd) virt.snd->on_control = guest_volume;
    hv_sound_reset();
    for (int i = 0; i < HV_SND_DEVICES; i++) {
        HvVirtioSnd *d = virt.sound[i];
        if (!d) continue;
        hv_sound_set_slot(i, d->vio.pci.slot);
        HvSoundView sv;
        hv_sound_get(&sv);
        hv_virtio_snd_set_present(d, sv.present[i]);
        hv_virtio_snd_apply_present(d); /* a card plugged before boot is there when the guest scans the bus */
    }
    if (c->rom) {
        if (hv_virt_load_firmware(&virt, c->rom) != 0) return fail(err, errlen, "Cannot read the firmware (at most 64 MB).");
        uint32_t size = 0;
        uint8_t *fdt = hv_virt_build_fdt(&virt, NULL, 0, 0, &size);
        int placed = hv_virt_place_fdt(&virt, fdt, size);
        free(fdt);
        if (placed != 0) return fail(err, errlen, "Cannot build the device tree.");
    }
    hv_virt_reset(&virt);
    if (c->kernel && hv_linux_boot(&virt, c->kernel, c->initrd, c->cmdline, NULL, err, errlen) != 0) return -1;
    devs = (HvBoardDevs){.gic = virt.gic, .uart = virt.uart, .gpio = virt.gpio, .usb = virt.usb,
                         .keyboard = virt.keyboard, .mouse = virt.mouse, .touch = virt.touch, .pointer = virt.pointer, .net = virt.net, .snd = virt.snd,
                         .balloon = virt.balloon, .blk = virt.blk,
                         .ram = virt.mem.host, .ram_pa = VIRT_MEM, .ram_size = virt.mem.size};
    virt.poll = board_poll;
    if (c->codec_ops && hv_virt_add_hvcodec(&virt, c->codec_ops, NULL) != 0)
        return fail(err, errlen, "Cannot add the video codec device.");
    add_swap();
    const char *report = getenv("HV_MEM_REPORT");
    if (report && atoi(report) && hv_virt_add_memory_report(&virt) == 0) devs.balloon = virt.balloon;
    if (virt.gpu) {
        vgpu = (VgpuDisplay){.gpu = virt.gpu, .presenter = hv_vgpu_metal_create(virt.gpu)};
        pthread_mutex_lock(&pause_mu);
        gpu_gone = 0, gpu_held = 0;
        pthread_mutex_unlock(&pause_mu);
        devs.display = &vgpu_display, devs.display_opaque = &vgpu;
        if (c->accel) {
#ifdef HV_GFX
            /* Before the guest runs: the driver must not have bound yet. */
            hv_vgpu_virgl_set_video(c->video);
            virgl = hv_vgpu_virgl_create();
            if (!virgl || hv_virtio_gpu_set_3d(virt.gpu, hv_vgpu_virgl_ops(), virgl) != 0)
                return fail(err, errlen, "Graphics acceleration is unavailable (ANGLE or virglrenderer refused to start, or a renderer from an earlier machine is stuck).");
            hv_vgpu_metal_set_3d(vgpu.presenter, hv_vgpu_virgl_scanout_ops(), virgl);
#else
            return fail(err, errlen, "This build has no graphics acceleration (build with GFX=1).");
#endif
        }
    } else if (c->accel) {
        return fail(err, errlen, "Graphics acceleration needs the virtio GPU.");
    }
    publish_display();
    return 0;
}

int hv_vm_create(const HvVmConfig *c, char *err, size_t errlen) {
    if (machine_created) return fail(err, errlen, "The previous machine has not been released.");
    if (primary_started) {
        pthread_join(primary_thread, NULL);
        primary_started = 0;
    }
    if (c->kernel && c->rom) return fail(err, errlen, "A kernel boots directly, without firmware.");
    if ((c->initrd || c->cmdline) && !c->kernel) return fail(err, errlen, "An initrd or a command line needs a kernel.");
    insights_set_live(0);
    machine_created = 1;
    struct sigaction ill = {.sa_flags = SA_SIGINFO | SA_ONSTACK};
    ill.sa_sigaction = on_ill;
    if (!signals_installed) {
        sigaction(SIGILL, &ill, &prior_ill);
        sigaction(SIGBUS, &ill, &prior_bus);
        sigaction(SIGSEGV, &ill, &prior_segv);
        signals_installed = 1;
        hv_probe_enable(on_ill);
    }
    signal(SIGPIPE, SIG_IGN); /* a guest connection closing at the far end must not end the machine */
    if (c->disk && hv_disk_open(&disk, c->disk, 0, 0) != 0) return fail(err, errlen, "Cannot open the disk image.");
    size_t jit = c->jit_bytes ? c->jit_bytes : (size_t)768 << 20;
    int r = c->jit_rx ? hv_machine_init_jit(&m, c->jit_rx, c->jit_rw, jit) : hv_machine_init(&m, jit);
    if (r != 0) return fail(err, errlen, "Cannot set up the JIT region.");
    m.log = c->log;
    m.gen_checks = getenv("HV_JIT_POISON") != NULL;
    if (getenv("HV_SLOW_MEM")) m.slow_mem = 1; /* debugging: every load and store through the helper */
    ncpus = c->ncpus < 1 ? 1 : c->ncpus > HV_MAX_CPUS ? HV_MAX_CPUS : c->ncpus;
    m.big_lock_on = ncpus > 1 && getenv("HV_BIG_LOCK"); /* debugging: one CPU in guest code at a time */
    uint64_t ram_size = (c->ram_mb ? c->ram_mb : 2048) << 20;
    if (create_virt(c, ram_size, err, errlen) != 0) return -1;
    if (devs.net && !c->no_net) {
        if (hv_net_attach(&m, devs.net) != 0) fprintf(stderr, "tuxvm: user-mode network unavailable\n");
        else net_on = 1;
    }
    if (!c->no_sound)
        for (int i = 0; i < HV_SND_DEVICES; i++)
            if (virt.sound[i]) hv_audio_attach(virt.sound[i]);
    hv_audio_stopped = sound_stopped;
    console_attach();
    atomic_store(&input_stopping, 0);
    return 0;
}

void hv_vm_destroy(void) {
    if (primary_started && !pthread_equal(primary_thread, pthread_self())) {
        pthread_join(primary_thread, NULL);
        primary_started = 0;
    }
    if (!machine_created) return;
    insights_set_live(0);
    /* The bridge excludes readers. Unpublish the display before draining
       queued GPU work; completion callbacks still need the GIC and RAM. */
    os_unfair_lock_lock(&display_lock);
    atomic_store_explicit(&display_devs, NULL, memory_order_release);
    os_unfair_lock_unlock(&display_lock);
    stop_pointer();
    hv_net_detach();
    net_on = 0;
    hv_audio_detach();
    console_reset();
    memset(&devs, 0, sizeof devs);
    pthread_mutex_lock(&pause_mu); /* a pause in flight finishes first */
    gpu_gone = 1, gpu_held = 0;
    pthread_mutex_unlock(&pause_mu);
#ifdef HV_GFX
    if (virgl) hv_vgpu_metal_set_3d(vgpu.presenter, NULL, NULL);
#endif
    hv_vgpu_metal_destroy(vgpu.presenter); /* before the board frees the GPU */
    vgpu = (VgpuDisplay){0};
#ifdef HV_GFX
    if (virgl) { /* the device drops its renderer objects first; the renderer goes before guest RAM */
        int freed = hv_virtio_gpu_destroy(virt.gpu);
        virt.gpu = NULL;
        if (freed) hv_vgpu_virgl_destroy(virgl);
        else { /* stuck: stop it, and keep the device and guest RAM mapped for its job */
            hv_vgpu_virgl_abandon(virgl);
            hv_guest_ram_leak(&virt.mem);
        }
        virgl = NULL;
    }
#endif
    hv_virt_destroy(&virt);
    hv_disk_close(&disk);
    hv_disk_close(&swap_disk);
    swap_mb = 0;
    hv_machine_free(&m);
    memset(cpus, 0, sizeof cpus);
    ncpus = 0;
    machine_created = 0;
}

#define GPU_DRAIN_MS 1500

#ifdef HV_GFX
static uint64_t mono_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000 + (uint64_t)ts.tv_nsec / 1000000;
}
#endif

/* Under pause_mu, after the CPUs stop: no guest work can start now. iOS fails Metal work committed in the
   background (and the context can be lost), so the renderer finishes what it holds, then the presenter stops.
   Resume starts the presenter again. */
static void gpu_hold_locked(int on) {
    if (gpu_gone || on == gpu_held) return;
    gpu_held = on;
    if (!on) {
        hv_vgpu_metal_resume(vgpu.presenter);
        return;
    }
#ifdef HV_GFX
    if (virgl) {
        uint64_t end = mono_ms() + GPU_DRAIN_MS;
        int slow = hv_virtio_gpu_wait_idle(virt.gpu, GPU_DRAIN_MS) != 0;
        uint64_t now = mono_ms();
        if (hv_vgpu_virgl_quiesce(virgl, now < end ? (unsigned)(end - now) : 0) != 0) slow = 1;
        if (slow) fprintf(stderr, "tuxvm: the renderer was still busy after %d ms in the pause\n", GPU_DRAIN_MS);
    }
#endif
    hv_vgpu_metal_pause(vgpu.presenter);
}

static void *kicker_thread(void *unused) {
    (void)unused;
    pthread_setname_np("tux-kicker");
    uint32_t quiet = 0;
    while (!atomic_load(&kicker_stopped)) {
        usleep(1000);
        if (atomic_load(&vm_paused)) {
            pthread_mutex_lock(&pause_mu);
            struct timespec ts = {0, 100 * 1000000}; /* sees a stop without a signal */
            if (atomic_load(&vm_paused)) pthread_cond_timedwait_relative_np(&pause_cv, &pause_mu, &ts);
            pthread_mutex_unlock(&pause_mu);
            continue;
        }
        hv_kicker_step(&m, &quiet);
    }
    return NULL;
}

int hv_vm_pause(void) {
    pthread_mutex_lock(&pause_mu);
    int r = 0;
    if (!atomic_load(&vm_paused)) {
        r = !machine_created || !kicker_started || atomic_load(&kicker_stopped) ? -1 : hv_machine_pause(&m, 2000);
        if (r == 0) {
            hv_audio_hold(1);
            atomic_store(&vm_paused, 1);
        }
    }
    if (r == 0) gpu_hold_locked(1);
    pthread_mutex_unlock(&pause_mu);
    return r;
}

double hv_vm_resume(void) {
    pthread_mutex_lock(&pause_mu);
    uint64_t gap = 0;
    gpu_hold_locked(0); /* before the CPUs: the guest wakes to a drawing presenter */
    if (atomic_load(&vm_paused)) {
        hv_audio_hold(0);
        gap = hv_machine_resume(&m); /* 0 if a stop released it already */
        atomic_store(&vm_paused, 0);
        pthread_cond_broadcast(&pause_cv);
        hv_status_touch(); /* the guest's wall clock is behind by the pause */
    }
    pthread_mutex_unlock(&pause_mu);
    return gap / 24e6;
}

int hv_vm_paused(void) { return atomic_load(&vm_paused); }

int hv_vm_gpu_counts(uint64_t *frames, uint64_t *requests) {
    pthread_mutex_lock(&pause_mu); /* the machine's teardown waits for it */
    int have = !gpu_gone;
    *frames = *requests = 0;
    if (have) *frames = hv_vgpu_metal_frames(vgpu.presenter);
#ifdef HV_GFX
    if (have && virgl) {
        HvVgpuVirglStats st;
        hv_vgpu_virgl_stats(virgl, &st);
        *requests = st.requests;
    }
#endif
    pthread_mutex_unlock(&pause_mu);
    return have ? gpu_held : -1;
}

int hv_vm_background_pauses(int accelerated, int sound_playing) { return accelerated || !sound_playing; }

static dispatch_queue_t background_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("tux.background", DISPATCH_QUEUE_SERIAL); });
    return q;
}

/* A CPU's thread: the pause waits for it, so it goes on the queue. */
static void sound_stopped(void) {
    if (!atomic_load(&in_background)) return;
    dispatch_async(background_queue(), ^{
        if (atomic_load(&in_background)) hv_vm_pause();
    });
}

/* Pauses if the app is in the background and policy says so; a machine not ready yet is tried again. */
static void background_pause(int tries) {
    if (!atomic_load(&in_background)) return;
    int accel = 0;
#ifdef HV_GFX
    pthread_mutex_lock(&pause_mu);
    accel = !gpu_gone && virgl;
    pthread_mutex_unlock(&pause_mu);
#endif
    if (!hv_vm_background_pauses(accel, hv_audio_playing()) || atomic_load(&vm_paused)) return;
    if (hv_vm_pause() == 0 || tries <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), background_queue(), ^{
        background_pause(tries - 1);
    });
}

void hv_vm_set_background(int on) {
    atomic_store(&in_background, on); /* before the check: a stream that stops meanwhile still pauses */
    dispatch_sync(background_queue(), ^{
        if (!on) {
            hv_vm_resume();
            return;
        }
        background_pause(25);
    });
}

/* A thread that runs guest code. While a block runs its SP register holds the
   guest's SP, a guest address, so the kernel must never push a signal frame
   there: other threads take the asynchronous signals, and a handler that does
   run here (a fault) gets a stack of its own. */
static pthread_key_t stack_key;
static pthread_once_t stack_key_once = PTHREAD_ONCE_INIT;
static void free_cpu_stack(void *memory) {
    stack_t disabled = {.ss_flags = SS_DISABLE};
    sigaltstack(&disabled, NULL);
    free(memory);
}
static void make_stack_key(void) { pthread_key_create(&stack_key, free_cpu_stack); }

void hv_vm_prepare_cpu_thread(void) {
    static __thread int done;
    if (done) return;
    done = 1;
    if (hv_prof_register) hv_prof_register();
    stack_t ss = {.ss_sp = malloc(1u << 16), .ss_size = 1u << 16, .ss_flags = 0};
    if (ss.ss_sp) {
        sigaltstack(&ss, NULL);
        pthread_once(&stack_key_once, make_stack_key);
        pthread_setspecific(stack_key, ss.ss_sp);
    }
    sigset_t set;
    sigfillset(&set);
    sigdelset(&set, SIGSEGV), sigdelset(&set, SIGBUS), sigdelset(&set, SIGILL), sigdelset(&set, SIGTRAP), sigdelset(&set, SIGFPE);
    pthread_sigmask(SIG_BLOCK, &set, NULL);
}

static int qos_named(const char *q, qos_class_t *c) {
    if (!q) return 0;
    if (!strcmp(q, "ui")) *c = QOS_CLASS_USER_INTERACTIVE;
    else if (!strcmp(q, "init")) *c = QOS_CLASS_USER_INITIATED;
    else if (!strcmp(q, "default")) *c = QOS_CLASS_DEFAULT;
    else if (!strcmp(q, "utility")) *c = QOS_CLASS_UTILITY;
    else return 0;
    return 1;
}

/* iOS has no call that puts a thread on a core type; the class is the one hint. A big guest CPU takes the top class,
   and a small one a low class, so the system has a reason to keep the performance cores for the big ones. */
void hv_vm_cpu_qos(unsigned index) {
    hv_vm_prepare_cpu_thread();
#if TARGET_OS_IPHONE
    qos_class_t c = hv_virt_cpu_is_big(index) ? QOS_CLASS_USER_INTERACTIVE : QOS_CLASS_UTILITY;
#else
    qos_class_t c = QOS_CLASS_DEFAULT;
#endif
    /* HV_QOS (big) and HV_QOS_SMALL: ui|init|default|utility, for tests */
    qos_named(getenv(hv_virt_cpu_is_big(index) ? "HV_QOS" : "HV_QOS_SMALL"), &c);
    if (c != QOS_CLASS_DEFAULT) pthread_set_qos_class_self_np(c, 0);
}

static int host_page(char *buf, size_t size) { return hv_hoststat_text(buf, size, hv_vm_machine()->stats.flush_full); }

/* The share thread builds the Insights page while machines come and go: it reads only a live machine. */
static pthread_rwlock_t insights_lock = PTHREAD_RWLOCK_INITIALIZER;
static int insights_live;

static void insights_set_live(int on) {
    pthread_rwlock_wrlock(&insights_lock);
    insights_live = on;
    pthread_rwlock_unlock(&insights_lock);
}

static char *insights_page(int detail) {
    pthread_rwlock_rdlock(&insights_lock);
    char *page = insights_live ? hv_insights_json(detail) : NULL;
    pthread_rwlock_unlock(&insights_lock);
    return page;
}

static void insights_second(void) {
    pthread_rwlock_rdlock(&insights_lock);
    if (insights_live) hv_insights_second();
    pthread_rwlock_unlock(&insights_lock);
}

void hv_vm_insights_devs(HvInsightsDevs *d) {
    *d = (HvInsightsDevs){0};
    d->gpu_frames = hv_vm_gpu_frames();
    d->disk = disk.fd >= 0 ? &disk : NULL;
#ifdef HV_GFX
    HvVgpuVirgl *r = virgl;
    if (r) {
        HvVgpuVirglStats s;
        hv_vgpu_virgl_stats(r, &s);
        d->gpu_accel = 1;
        snprintf(d->renderer, sizeof d->renderer, "%s", s.gl_renderer);
        d->gpu_requests = s.requests, d->gpu_errors = s.errors, d->gpu_fences = s.fences, d->gpu_busy_ms = s.busy_ms;
        d->gpu_longest_ms = s.longest_ms, d->shader_hits = s.cache_hits, d->shader_misses = s.cache_misses;
    }
#endif
}

void hv_vm_cpu_started(unsigned index) {
    hv_status_host_page = host_page;
    hv_status_insights_page = insights_page;
    hv_hoststat_each_second = insights_second;
    if (!insights_live) insights_set_live(1);
    hv_hoststat_cpu(index);
}

/* CPUs 1 and up: run whenever PSCI CPU_ON starts them; the machine stops with CPU 0. */
static void *secondary_thread(void *arg) {
    HvCpu *c = arg;
    pthread_setname_np("tux-cpu");
    hv_vm_cpu_qos(c->index);
    hv_vm_cpu_started(c->index);
    int r = hv_run(c);
    if (!c->halted)
        fprintf(stderr, "tuxvm: cpu %u stopped (%s) at pc %llx el%u\n", c->index, hv_vm_reason_name(r),
                (unsigned long long)c->pc, c->el);
    return NULL;
}

void hv_vm_flush_disks(void) {
    hv_disk_flush(&disk);
}

int hv_vm_run_cpu0(void) {
    return hv_run(&cpus[0]);
}

static void *cpu0_thread(void *unused) {
    (void)unused;
    pthread_setname_np("tux-cpu0");
    hv_vm_cpu_qos(0);
    hv_vm_cpu_started(0);
    int r = hv_vm_run_cpu0();
    /* Finish CPU activity before flushing or telling the UI the Mac stopped.
       CPU 0 can also leave for a fatal execution error. */
    hv_machine_halt(&m, HV_HALT_HOST);
    atomic_store(&kicker_stopped, 1);
    hv_kicker_wake(&m);
    for (int i = 1; i < ncpus; i++)
        if (secondary_started[i]) pthread_join(secondary_threads[i], NULL);
    if (kicker_started) pthread_join(kicker, NULL);
    kicker_started = 0;
    memset(secondary_started, 0, sizeof secondary_started);
    pthread_mutex_lock(&pause_mu);
    atomic_store(&vm_paused, 0); /* the halt ended the pause */
    pthread_mutex_unlock(&pause_mu);
    /* A DMA worker can still be writing after the guest CPUs have exited. */
    hv_virtio_blk_stop(devs.blk);
    hv_virtio_blk_stop(virt.swap);
    hv_virtio_fs_stop(virt.fs);
    hv_audio_detach();
    hv_vm_flush_disks();
    if (exit_cb) exit_cb(r);
    return NULL;
}

int hv_vm_start(int cpu0, void (*on_exit)(int reason)) {
    exit_cb = on_exit;
    pthread_attr_t attr;
    pthread_attr_init(&attr);
    pthread_attr_setstacksize(&attr, 8u << 20);
    atomic_store(&kicker_stopped, 0);
    /* Publish all join handles before CPU 0 can reach its exit callback. */
    for (int i = 1; i < ncpus; i++) {
        secondary_started[i] = pthread_create(&secondary_threads[i], &attr, secondary_thread, &cpus[i]) == 0;
        if (!secondary_started[i]) goto failed;
    }
    kicker_started = pthread_create(&kicker, NULL, kicker_thread, NULL) == 0;
    if (!kicker_started) goto failed;
    if (cpu0) {
        primary_started = pthread_create(&primary_thread, &attr, cpu0_thread, NULL) == 0;
        if (!primary_started) goto failed;
    }
    pthread_attr_destroy(&attr);
    if (atomic_load(&in_background)) dispatch_async(background_queue(), ^{ background_pause(25); }); /* started while in the background */
    return 0;
failed:
    pthread_attr_destroy(&attr);
    hv_machine_halt(&m, HV_HALT_HOST);
    atomic_store(&kicker_stopped, 1);
    hv_kicker_wake(&m);
    for (int i = 1; i < ncpus; i++)
        if (secondary_started[i]) pthread_join(secondary_threads[i], NULL);
    memset(secondary_started, 0, sizeof secondary_started);
    if (kicker_started) pthread_join(kicker, NULL);
    kicker_started = 0;
    return -1;
}

void hv_vm_stop(void) {
    hv_machine_halt(&m, HV_HALT_HOST); /* ends a pause too */
}

static dispatch_queue_t pointer_queue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("tux.pointer", DISPATCH_QUEUE_SERIAL); });
    return q;
}

/* On the pointer queue: the device that moved the guest's pointer last, and the device each held button went to.
   A button goes to the device that moved, so the guest reads the place and the button in order. */
static int pointer_has_place;
static HvVirtioInput *button_dev[5];

static void stop_pointer(void) {
    atomic_store(&input_stopping, 1);
    /* The bridge excludes new input. Finish a click already in progress and
       discard queued input before releasing the keyboard and mouse. */
    dispatch_sync(pointer_queue(), ^{
        pointer_has_place = 0;
        memset(button_dev, 0, sizeof button_dev); /* the devices go with the machine */
    });
}

void hv_vm_key(uint16_t code, int down) { hv_xhci_key_linux(devs.usb, code, down); }

void hv_vm_key_hid(uint8_t usage, int down) { hv_xhci_key(devs.usb, usage, down); }

static void move_now(void *ctx) {
    if (atomic_load(&input_stopping)) return;
    pointer_has_place = 0;
    int64_t packed = (int64_t)(intptr_t)ctx;
    int32_t dx = (int32_t)(packed >> 32), dy = (int32_t)packed;
    if (dx) hv_virtio_input_send(devs.mouse, HV_EV_REL, HV_REL_X, dx);
    if (dy) hv_virtio_input_send(devs.mouse, HV_EV_REL, HV_REL_Y, dy);
    hv_virtio_input_send(devs.mouse, HV_EV_SYN, 0, 0);
}

static void pointer_image(int hidden) {
    if (atomic_load(&pointer_hidden) == hidden) return;
    os_unfair_lock_lock(&display_lock);
    atomic_store(&pointer_hidden, hidden);
    const HvBoardDevs *shown = shown_display();
    if (shown && shown->display) shown->display->hide_cursor(shown->display_opaque, hidden);
    os_unfair_lock_unlock(&display_lock);
}

void hv_vm_mouse_move(int dx, int dy) {
    pointer_image(0);
    int64_t packed = (int64_t)((uint64_t)(uint32_t)dx << 32 | (uint32_t)dy);
    dispatch_async_f(pointer_queue(), (void *)(intptr_t)packed, move_now);
}

static void pointer_to_now(void *ctx) {
    if (atomic_load(&input_stopping)) return;
    intptr_t v = (intptr_t)ctx;
    pointer_has_place = devs.pointer != NULL;
    hv_virtio_input_pointer(devs.pointer, (int)(v >> 16), (int)(v & 0xffff));
}

void hv_vm_pointer_to(int x, int y, int shown) {
    pointer_image(!shown);
    x = x < 0 ? 0 : x > HV_TOUCH_MAX ? HV_TOUCH_MAX : x;
    y = y < 0 ? 0 : y > HV_TOUCH_MAX ? HV_TOUCH_MAX : y;
    dispatch_async_f(pointer_queue(), (void *)((intptr_t)x << 16 | y), pointer_to_now);
}

static void button_now(void *ctx) {
    if (atomic_load(&input_stopping)) return;
    intptr_t v = (intptr_t)ctx;
    int button = (int)(v >> 1), down = (int)(v & 1);
    static const uint16_t codes[] = {HV_BTN_LEFT, HV_BTN_RIGHT, HV_BTN_MIDDLE, HV_BTN_SIDE, HV_BTN_EXTRA};
    HvVirtioInput *d = devs.mouse;
    if (down) {
        if (pointer_has_place && button < 3) d = devs.pointer; /* the pointer device has no back and forward */
        button_dev[button] = d;
    } else if (button_dev[button]) { /* the release goes where the press went, or libinput keeps the button down */
        d = button_dev[button];
        button_dev[button] = NULL;
    }
    hv_virtio_input_send(d, HV_EV_KEY, codes[button], down);
    hv_virtio_input_send(d, HV_EV_SYN, 0, 0);
}

void hv_vm_mouse_button(int button, int down) {
    if (button < 0 || button > 4) return;
    dispatch_async_f(pointer_queue(), (void *)(intptr_t)(button << 1 | !!down), button_now);
}

static _Atomic uintptr_t power_gen; /* a tick left from an older machine ends */

static void power_now(void *ctx) {
    (void)ctx;
    if (atomic_load(&input_stopping) || !devs.gpio) return;
    hv_dev_lock(&m);
    hv_pl061_set_input(devs.gpio, VIRT_GPIO_POWER, 1);
    hv_dev_unlock(&m);
    usleep(100000);
    hv_dev_lock(&m);
    hv_pl061_set_input(devs.gpio, VIRT_GPIO_POWER, 0);
    hv_dev_unlock(&m);
}

/* On the pointer queue so hv_vm_destroy waits for the release (stop_pointer). */
int hv_vm_power_button(void) {
    if (!machine_created || atomic_load(&input_stopping)) return 0;
    dispatch_async_f(pointer_queue(), NULL, power_now);
    return 1;
}

static void hid_key(uint8_t usage, int down) {
    hv_vm_key_hid(usage, down);
    usleep(30000);
}

/* The kernel's own keys (Debian's kernel.sysrq permits these): they work whatever a desktop does with the keyboard. */
enum { SYSRQ_B = 0x05, SYSRQ_R = 0x15, SYSRQ_S = 0x16, SYSRQ_U = 0x18 };
static void sysrq(uint8_t letter) {
    enum { ALT = 0xe2, PRINT = 0x46 };
    hid_key(ALT, 1), hid_key(PRINT, 1), hid_key(letter, 1);
    hid_key(letter, 0), hid_key(PRINT, 0), hid_key(ALT, 0);
}

/* R takes the keyboard back from a desktop. S comes first because the kernel restarts at once on this key when
   systemd has handed over to systemd-shutdown. */
static void press_ctrl_alt_del(int times) {
    enum { DEL = 0x4c, CTRL = 0xe0, ALT = 0xe2 };
    sysrq(SYSRQ_R), sysrq(SYSRQ_S);
    usleep(500000);
    hid_key(CTRL, 1), hid_key(ALT, 1);
    while (times--) hid_key(DEL, 1), hid_key(DEL, 0);
    hid_key(ALT, 0), hid_key(CTRL, 0);
}

static void press_last(void) {
    sysrq(SYSRQ_S), usleep(1000000);
    sysrq(SYSRQ_U), usleep(3000000); /* read only from here: the restart cannot cut a write */
    if (!atomic_load(&input_stopping)) sysrq(SYSRQ_B);
}

#define POWER_TICK_MS 500
static void power_tick(void *gen) {
    if (atomic_load(&input_stopping) || (uintptr_t)gen != atomic_load(&power_gen)) return;
    HvPowerAct act = hv_vm_paused() ? HV_POWER_NONE : hv_power_tick(POWER_TICK_MS);
    static const char *const names[] = {NULL, "power key", "Ctrl-Alt-Del", "Ctrl-Alt-Del, forced", "sync, read only, restart"};
    if (act != HV_POWER_NONE) fprintf(stderr, "tuxvm: power: %s\n", names[act]);
    if (act == HV_POWER_KEY) power_now(NULL);
    if (act == HV_POWER_CHORD) press_ctrl_alt_del(1);
    if (act == HV_POWER_BURST) press_ctrl_alt_del(8); /* the eighth in 2 s is systemd's forced restart; a ninth would reach the kernel */
    if (act == HV_POWER_LAST) press_last();
    dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, POWER_TICK_MS * (int64_t)NSEC_PER_MSEC), pointer_queue(), gen, power_tick);
}

int hv_vm_shutdown(void) {
    if (!machine_created || atomic_load(&input_stopping)) return 0;
    if (hv_power_request())
        dispatch_async_f(pointer_queue(), (void *)(uintptr_t)(atomic_fetch_add(&power_gen, 1) + 1), power_tick);
    return 1;
}

static void wheel_now(void *ctx) {
    if (atomic_load(&input_stopping)) return;
    intptr_t v = (intptr_t)ctx;
    int horizontal = (int)(v & 1);
    /* As a button: the device that moved the pointer turns the wheel, so the guest has the place first. */
    hv_virtio_input_wheel(pointer_has_place ? devs.pointer : devs.mouse, horizontal, (int32_t)((v - horizontal) / 2));
}

void hv_vm_mouse_wheel_hires(int dy) {
    if (dy) dispatch_async_f(pointer_queue(), (void *)((intptr_t)dy * 2), wheel_now);
}
void hv_vm_mouse_hwheel_hires(int dx) {
    if (dx) dispatch_async_f(pointer_queue(), (void *)((intptr_t)dx * 2 + 1), wheel_now);
}
void hv_vm_mouse_wheel(int dy) { hv_vm_mouse_wheel_hires(dy * 120); }
void hv_vm_mouse_hwheel(int dx) { hv_vm_mouse_hwheel_hires(dx * 120); }

void hv_vm_touch(int id, int phase, int x, int y, uint32_t ts_ms) {
    if (x < 0) x = 0;
    if (x > HV_TP_SENSOR_X) x = HV_TP_SENSOR_X;
    if (y < 0) y = 0;
    if (y > HV_TP_SENSOR_Y) y = HV_TP_SENSOR_Y;
    if (phase != 2) pointer_image(0);
    hv_xhci_touch(devs.usb, id, phase, x, y, ts_ms);
}

void hv_vm_touch_frame(uint32_t ts_ms) { hv_xhci_touch_frame(devs.usb, ts_ms); }

void hv_vm_touch_button(int down) { hv_xhci_touch_button(devs.usb, down); }

void hv_vm_screen_touch(int slot, int phase, int x, int y) {
    if (phase == 0 && atomic_load(&touch_mode)) pointer_image(1);
    hv_virtio_input_touch(devs.touch, slot, phase, x, y);
}

void hv_vm_screen_touch_frame(void) { hv_virtio_input_touch_frame(devs.touch); }
void hv_vm_screen_touch_cancel(void) { hv_virtio_input_touch_cancel(devs.touch); }

/* Calls that reached the engine, for the stats line. The first REMOTE_LOG_FIRST touch and mouse calls are also logged. */
#define REMOTE_LOG_FIRST 12
static _Atomic uint64_t remote_plug_calls, remote_touch_calls, remote_touch_frame_calls, remote_touch_cancel_calls, remote_mouse_calls;

void hv_vm_remote_counts(HvVmRemoteCounts *out) {
    out->plug = atomic_load(&remote_plug_calls);
    out->touch = atomic_load(&remote_touch_calls);
    out->touch_frame = atomic_load(&remote_touch_frame_calls);
    out->touch_cancel = atomic_load(&remote_touch_cancel_calls);
    out->mouse = atomic_load(&remote_mouse_calls);
}

void hv_vm_remote_plug(int on) {
    uint64_t n = atomic_fetch_add(&remote_plug_calls, 1) + 1;
    fprintf(stderr, "tuxvm: remote plug %d (call %llu, ports 3 and 4)\n", on, (unsigned long long)n);
    hv_xhci_plug(devs.usb, 3, on);
    hv_xhci_plug(devs.usb, 4, on);
}
void hv_vm_remote_touch(int slot, int phase, int x, int y) {
    uint64_t n = atomic_fetch_add(&remote_touch_calls, 1) + 1;
    if (n <= REMOTE_LOG_FIRST) fprintf(stderr, "tuxvm: remote touch #%llu slot %d phase %d x %d y %d\n", (unsigned long long)n, slot, phase, x, y);
    hv_xhci_remote_touch(devs.usb, slot, phase, x, y);
}
void hv_vm_remote_touch_frame(void) {
    atomic_fetch_add(&remote_touch_frame_calls, 1);
    hv_xhci_remote_touch_frame(devs.usb);
}
void hv_vm_remote_touch_cancel(void) {
    atomic_fetch_add(&remote_touch_cancel_calls, 1);
    hv_xhci_remote_touch_cancel(devs.usb);
}
void hv_vm_remote_mouse(int dx, int dy, unsigned buttons, int wheel120, int pan120) {
    uint64_t n = atomic_fetch_add(&remote_mouse_calls, 1) + 1;
    if (n <= REMOTE_LOG_FIRST) fprintf(stderr, "tuxvm: remote mouse #%llu dx %d dy %d buttons %u wheel %d pan %d\n", (unsigned long long)n, dx, dy, buttons, wheel120, pan120);
    hv_xhci_remote_mouse(devs.usb, dx, dy, buttons, wheel120, pan120);
}

void hv_vm_set_touch_mode(int on) {
    atomic_store(&touch_mode, !!on);
    pointer_image(!!on);
}

int hv_vm_pointer_hidden(void) { return atomic_load(&pointer_hidden); }

int hv_vm_pointer(int *x, int *y) {
    const HvBoardDevs *shown = shown_display();
    return shown && shown->display ? shown->display->pointer(shown->display_opaque, x, y) : -1;
}

int hv_vm_snapshot(uint8_t *bgra, int width, int height) {
    const HvBoardDevs *shown = shown_display();
    if (!shown || !shown->display || width <= 0 || height <= 0) return -1;
    return shown->display->snapshot(shown->display_opaque, bgra, (uint32_t)width, (uint32_t)height);
}

/* CPU 0's next tick takes the battery and volume (board_poll). */
static void status_wake(void) {
    if (!atomic_load(&input_stopping)) hv_machine_wake(&m);
}

void hv_vm_set_battery(int level, int state) {
    hv_status_set_battery(level, state);
    status_wake();
}

void hv_vm_set_brightness(double level) { hv_status_set_brightness(level); }

void hv_vm_set_temperature(int which, int cdeg) {
    hv_status_set_temperature(which, cdeg);
    status_wake();
}

void hv_vm_set_volume(double level) {
    hv_status_set_volume(level);
    status_wake();
}

int hv_vm_set_timezone(const char *name) { return hv_status_set_timezone(name); }
void hv_vm_status_touch(void) { hv_status_touch(); }

void hv_vm_sound_set_present(int dev, int on) {
    hv_sound_set_present(dev, on); /* what the guest's helper is told, with or without a machine */
    if (machine_created && dev > 0 && dev < HV_SND_DEVICES) hv_virtio_snd_set_present(virt.sound[dev], on); /* the CPU thread plugs it */
}
int hv_vm_take_brightness_request(double *level) { return hv_status_take_brightness(level); }
int hv_vm_take_volume_request(double *level, int *muted) { return hv_status_take_volume(level, muted); }
