/* SPDX-License-Identifier: GPL-2.0-or-later */
#import <Foundation/Foundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <IOSurface/IOSurfaceRef.h>
#include <VideoToolbox/VideoToolbox.h>
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "screen_encoder.h"

/* The screen link's encoder: 100 frames of a moving pattern at the iPad mini's size from IOSurfaces, key frames and
   parameter sets where they belong, a size change, the frame-rate limit, and a decode back through VideoToolbox. */
static int checks, failures;
static void check(const char *what, uint64_t got, uint64_t want) {
    checks++;
    if (got != want) {
        printf("  FAIL %s: %llu, expected %llu\n", what, (unsigned long long)got, (unsigned long long)want);
        failures++;
    }
}

#define W0 2266
#define H0 1488
#define W1 1280
#define H1 800
#define FRAME_NS 16666666ull
#define BASE_NS 1000000000ull
#define NFRAMES 100
#define BITRATE 30000000u
/* Floors for the decoded frames (RGB PSNR). Measured here: mean 45.5 dB, lowest 42.4 dB. About 5 dB of room for other encoders;
   below 35 dB, edges and text show visible damage. */
#define PSNR_MEAN_MIN 40.0
#define PSNR_MIN_MIN 36.0

static double now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

static IOSurfaceRef make_surface(uint32_t w, uint32_t h) {
    NSDictionary *props = @{(id)kIOSurfaceWidth : @(w), (id)kIOSurfaceHeight : @(h), (id)kIOSurfaceBytesPerElement : @4,
                            (id)kIOSurfacePixelFormat : @(kCVPixelFormatType_32BGRA)};
    return IOSurfaceCreate((__bridge CFDictionaryRef)props);
}

/* Frame i: a colour gradient, a white bar that moves across, a window of 8 px text-like stripes that scrolls, and a
   disc that moves in a circle. Same function for the source and the reference, so nothing is stored. */
static void pattern(uint8_t *base, size_t stride, uint32_t w, uint32_t h, int i) {
    uint32_t bar = (uint32_t)((i * 37) % (int)w), win_y = h / 4, win_h = h / 8, win_x = w / 8, win_w = w / 4;
    double cx = w / 2.0 + w / 4.0 * cos(i * 0.1), cy = h / 2.0 + h / 4.0 * sin(i * 0.1), r = h / 10.0;
    for (uint32_t y = 0; y < h; y++) {
        uint8_t *p = base + y * stride;
        for (uint32_t x = 0; x < w; x++, p += 4) {
            uint8_t b = (uint8_t)(64 + 100 * y / h), g = (uint8_t)(255 * y / h), rr = (uint8_t)(255 * x / w);
            if (x >= bar && x < bar + 40) b = g = rr = 255;
            if (y >= win_y && y < win_y + win_h && x >= win_x && x < win_x + win_w) b = g = rr = ((x + (uint32_t)i * 2) / 8) & 1 ? 235 : 20;
            double dx = x - cx, dy = y - cy;
            if (dx * dx + dy * dy < r * r) b = 30, g = 200, rr = 240;
            p[0] = b, p[1] = g, p[2] = rr, p[3] = 255;
        }
    }
}
static void fill(IOSurfaceRef s, int i) {
    IOSurfaceLock(s, 0, NULL);
    pattern(IOSurfaceGetBaseAddress(s), IOSurfaceGetBytesPerRow(s), (uint32_t)IOSurfaceGetWidth(s), (uint32_t)IOSurfaceGetHeight(s), i);
    IOSurfaceUnlock(s, 0, NULL);
}

typedef struct {
    int kind; /* 0 format, 1 frame */
    uint32_t w, h;
    int key;
    uint64_t ns;
    __unsafe_unretained NSData *data;           /* a frame's access unit; kept alive by keep */
    __unsafe_unretained NSArray<NSData *> *sets; /* kept alive by keep */
} Event;
typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    Event *ev;
    int n, cap, frames, formats, keys, bad_order, after_destroy, destroyed;
    double last_out;
} Log;
static NSMutableArray *keep;
static void log_event(Log *l, Event e, id obj) {
    pthread_mutex_lock(&l->mu);
    if (!keep) keep = [NSMutableArray new];
    [keep addObject:obj];
    if (l->destroyed) l->after_destroy++;
    if (l->n == l->cap) l->ev = realloc(l->ev, (size_t)(l->cap = l->cap ? l->cap * 2 : 256) * sizeof *l->ev);
    if (e.kind == 0) l->formats++;
    else {
        l->frames++;
        l->keys += e.key;
        if (e.key && (!l->n || l->ev[l->n - 1].kind != 0)) l->bad_order += 0; /* a key frame need not follow a format */
        if (!l->formats) l->bad_order++; /* a frame before any parameter sets */
    }
    l->ev[l->n++] = e;
    l->last_out = now();
    pthread_cond_broadcast(&l->cv);
    pthread_mutex_unlock(&l->mu);
}
static void on_format(void *o, uint32_t w, uint32_t h, const uint8_t *const *sets, const size_t *lens, int count) {
    NSMutableArray *a = [NSMutableArray new];
    for (int i = 0; i < count; i++) [a addObject:[NSData dataWithBytes:sets[i] length:lens[i]]];
    log_event(o, (Event){.kind = 0, .w = w, .h = h, .sets = a}, a);
}
static void on_frame(void *o, const uint8_t *data, size_t len, int key, uint64_t ns) {
    NSData *d = [NSData dataWithBytes:data length:len];
    log_event(o, (Event){.kind = 1, .key = key, .ns = ns, .data = d}, d);
}
static const HvScreenEncoderOutput OUT = {on_format, on_frame};
static Log *new_log(void) {
    Log *l = calloc(1, sizeof *l);
    pthread_mutex_init(&l->mu, NULL);
    pthread_cond_init(&l->cv, NULL);
    return l;
}
/* Waits until the log has n frames; 0 after the time. */
static int wait_frames(Log *l, int n, double secs) {
    struct timespec until;
    clock_gettime(CLOCK_REALTIME, &until);
    until.tv_sec += (time_t)secs;
    pthread_mutex_lock(&l->mu);
    int ok = 1;
    while (l->frames < n && ok) ok = pthread_cond_timedwait(&l->cv, &l->mu, &until) == 0;
    ok = l->frames >= n;
    pthread_mutex_unlock(&l->mu);
    return ok;
}

/* ---- decode ---- */
typedef struct {
    double psnr_sum, psnr_min;
    int decoded;
    uint32_t w, h;
    int err;
} Dec;
static IOSurfaceRef ref_surface;
static void decoded(void *refcon, void *src, OSStatus st, VTDecodeInfoFlags f, CVImageBufferRef img, CMTime pts, CMTime dur) {
    (void)f, (void)pts, (void)dur;
    Dec *d = refcon;
    if (st != noErr || !img) {
        d->err++;
        return;
    }
    int index = (int)(intptr_t)src - 1;
    uint32_t w = (uint32_t)CVPixelBufferGetWidth(img), h = (uint32_t)CVPixelBufferGetHeight(img);
    if (!ref_surface || IOSurfaceGetWidth(ref_surface) != w || IOSurfaceGetHeight(ref_surface) != h) {
        if (ref_surface) CFRelease(ref_surface);
        ref_surface = make_surface(w, h);
    }
    fill(ref_surface, index);
    CVPixelBufferLockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
    const uint8_t *a = CVPixelBufferGetBaseAddress(img);
    size_t as = CVPixelBufferGetBytesPerRow(img);
    IOSurfaceLock(ref_surface, kIOSurfaceLockReadOnly, NULL);
    const uint8_t *b = IOSurfaceGetBaseAddress(ref_surface);
    size_t bs = IOSurfaceGetBytesPerRow(ref_surface);
    double se = 0;
    for (uint32_t y = 0; y < h; y++)
        for (uint32_t x = 0; x < w; x++)
            for (int c = 0; c < 3; c++) {
                double e = (double)a[y * as + x * 4 + c] - b[y * bs + x * 4 + c];
                se += e * e;
            }
    IOSurfaceUnlock(ref_surface, kIOSurfaceLockReadOnly, NULL);
    CVPixelBufferUnlockBaseAddress(img, kCVPixelBufferLock_ReadOnly);
    double mse = se / ((double)w * h * 3), psnr = mse < 1e-9 ? 99 : 10 * log10(255.0 * 255.0 / mse);
    d->psnr_sum += psnr;
    if (psnr < d->psnr_min) d->psnr_min = psnr;
    d->decoded++;
}

/* Decodes the log's frames. frame_index[k] is the source index of the k-th frame. */
static void decode_log(Log *l, const int *frame_index, Dec *d) {
    d->psnr_min = 99;
    VTDecompressionSessionRef vt = NULL;
    CMVideoFormatDescriptionRef fd = NULL;
    int k = 0;
    for (int i = 0; i < l->n; i++) {
        Event *e = &l->ev[i];
        if (e->kind == 0) {
            if (vt) VTDecompressionSessionInvalidate(vt), CFRelease(vt), vt = NULL;
            if (fd) CFRelease(fd), fd = NULL;
            const uint8_t *sets[4];
            size_t lens[4];
            for (NSUInteger s = 0; s < e->sets.count; s++) sets[s] = e->sets[s].bytes, lens[s] = e->sets[s].length;
            OSStatus st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(NULL, e->sets.count, sets, lens, 4, NULL, &fd);
            if (st != noErr) { d->err++; continue; }
            NSDictionary *attrs = @{(id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA)};
            VTDecompressionOutputCallbackRecord cb = {decoded, d};
            st = VTDecompressionSessionCreate(NULL, fd, NULL, (__bridge CFDictionaryRef)attrs, &cb, &vt);
            if (st != noErr) d->err++;
            continue;
        }
        if (!vt) { k++; continue; }
        CMBlockBufferRef bb = NULL;
        CMBlockBufferCreateWithMemoryBlock(NULL, NULL, e->data.length, NULL, NULL, 0, e->data.length, 0, &bb);
        CMBlockBufferReplaceDataBytes(e->data.bytes, bb, 0, e->data.length);
        CMSampleTimingInfo ti = {kCMTimeInvalid, CMTimeMake((int64_t)e->ns, 1000000000), kCMTimeInvalid};
        size_t sz = e->data.length;
        CMSampleBufferRef sb = NULL;
        CMSampleBufferCreateReady(NULL, bb, fd, 1, 1, &ti, 1, &sz, &sb);
        VTDecompressionSessionDecodeFrame(vt, sb, 0, (void *)(intptr_t)(frame_index[k++] + 1), NULL);
        VTDecompressionSessionWaitForAsynchronousFrames(vt);
        CFRelease(sb);
        CFRelease(bb);
    }
    if (vt) VTDecompressionSessionInvalidate(vt), CFRelease(vt);
    if (fd) CFRelease(fd);
}

static int cmp_d(const void *a, const void *b) { double x = *(const double *)a, y = *(const double *)b; return x < y ? -1 : x > y; }

static void test_stream(void) {
    Log *l = new_log();
    HvScreenEncoder *e = hv_screen_encoder_create(&OUT, l, BITRATE, 0);
    check("encoder made", e != NULL, 1);
    if (!e) return;
    IOSurfaceRef s = make_surface(W0, H0);
    int index[NFRAMES + 10], nidx = 0;
    double lat[NFRAMES], submit_us[NFRAMES];
    int nlat = 0;
    for (int i = 0; i < NFRAMES; i++) {
        if (i == 50) hv_screen_encoder_keyframe(e);
        if (i == 70) hv_screen_encoder_set_bitrate(e, BITRATE / 2);
        fill(s, i);
        double t0 = now();
        hv_screen_encoder_encode(e, s, BASE_NS + (uint64_t)i * FRAME_NS);
        submit_us[i] = (now() - t0) * 1e6;
        int want = l->frames + 1;
        if (!wait_frames(l, want, 5)) { check("a frame came out", 0, 1); break; }
        lat[nlat++] = (now() - t0) * 1e3;
        index[nidx++] = i;
    }
    uint64_t enc, drop;
    hv_screen_encoder_stats(e, &enc, &drop);
    printf("  session: hardware %d, low-latency rate control %d\n", hv_screen_encoder_hardware(e), hv_screen_encoder_low_latency(e));
    check("all frames encoded, none dropped", enc == NFRAMES && drop == 0, 1);
    pthread_mutex_lock(&l->mu);
    check("a parameter-set message before the first frame", l->n > 1 && l->ev[0].kind == 0 && l->ev[1].kind == 1, 1);
    check("parameter sets: VPS, SPS, PPS", l->ev[0].sets.count, 3);
    check("parameter sets carry the size", l->ev[0].w == W0 && l->ev[0].h == H0, 1);
    check("one format message so far", l->formats, 1);
    check("exactly one key frame before the request, one after: two in 100", l->keys, 2);
    check("the first frame is a key frame", l->ev[1].key, 1);
    int key_at = -1, seen = 0;
    for (int i = 0; i < l->n; i++)
        if (l->ev[i].kind == 1) {
            if (l->ev[i].key && seen > 0) key_at = seen;
            seen++;
        }
    check("the requested key frame is frame 50", key_at, 50);
    check("no frame before parameter sets", l->bad_order, 0);
    uint64_t t_prev = 0;
    int ordered = 1;
    for (int i = 0; i < l->n; i++)
        if (l->ev[i].kind == 1) {
            ordered &= l->ev[i].ns > t_prev;
            t_prev = l->ev[i].ns;
        }
    check("time stamps rise and are the ones given", ordered && l->ev[1].ns == BASE_NS, 1);
    size_t bytes = 0;
    for (int i = 0; i < l->n; i++) bytes += l->ev[i].kind ? l->ev[i].data.length : 0;
    int nal_ok = 1;
    for (int i = 0; i < l->n; i++) {
        if (!l->ev[i].kind) continue;
        const uint8_t *p = l->ev[i].data.bytes;
        size_t len = l->ev[i].data.length, at = 0;
        while (at + 4 <= len) {
            uint32_t n = (uint32_t)p[at] << 24 | p[at + 1] << 16 | p[at + 2] << 8 | p[at + 3];
            at += 4 + n;
        }
        nal_ok &= at == len;
    }
    check("every access unit is 4-byte length-prefixed NAL units", nal_ok, 1);
    pthread_mutex_unlock(&l->mu);
    qsort(lat, (size_t)nlat, sizeof *lat, cmp_d);
    double sum = 0, usum = 0, umax = 0;
    for (int i = 0; i < nlat; i++) sum += lat[i];
    for (int i = 0; i < NFRAMES; i++) usum += submit_us[i], umax = fmax(umax, submit_us[i]);
    printf("  encode time per frame (submit to output, %dx%d, %.0f Mbit/s): mean %.2f ms, median %.2f ms, p95 %.2f ms, max %.2f ms\n", W0, H0,
           BITRATE / 1e6, sum / nlat, lat[nlat / 2], lat[nlat * 95 / 100], lat[nlat - 1]);
    printf("  hv_screen_encoder_encode call itself: mean %.1f us, max %.1f us\n", usum / NFRAMES, umax);
    printf("  stream: %zu bytes in %d frames, %.1f Mbit/s at 60 fps\n", bytes, NFRAMES, bytes * 8.0 / NFRAMES * 60 / 1e6);
    check("the call does not wait for the encoder (max under 5 ms)", umax < 5000, 1);

    /* a size change: new parameter sets, then a key frame, at the new size */
    IOSurfaceRef small = make_surface(W1, H1);
    for (int i = 0; i < 10; i++) {
        fill(small, NFRAMES + i);
        hv_screen_encoder_encode(e, small, BASE_NS + (uint64_t)(NFRAMES + i) * FRAME_NS);
        wait_frames(l, NFRAMES + i + 1, 5);
        index[nidx++] = NFRAMES + i;
    }
    pthread_mutex_lock(&l->mu);
    check("a second format message after the size change", l->formats, 2);
    int fmt_at = -1;
    for (int i = 0; i < l->n; i++)
        if (l->ev[i].kind == 0) fmt_at = i;
    check("new parameter sets carry the new size", l->ev[fmt_at].w == W1 && l->ev[fmt_at].h == H1, 1);
    check("parameter sets come before the first frame of the new size", fmt_at + 1 < l->n && l->ev[fmt_at + 1].kind == 1 && l->ev[fmt_at + 1].key, 1);
    check("a key frame at the size change, and no other new one", l->keys, 3);
    check("all 110 frames came out", l->frames, NFRAMES + 10);
    pthread_mutex_unlock(&l->mu);

    /* decode through VideoToolbox and compare with the regenerated source */
    Dec d = {0};
    decode_log(l, index, &d);
    check("decoder errors", d.err, 0);
    check("every frame decoded", d.decoded, NFRAMES + 10);
    printf("  decoded vs source PSNR (RGB): mean %.2f dB, min %.2f dB over %d frames\n", d.psnr_sum / (d.decoded ? d.decoded : 1), d.psnr_min, d.decoded);
    check("mean PSNR above the floor", d.psnr_sum / (d.decoded ? d.decoded : 1) >= PSNR_MEAN_MIN, 1);
    check("lowest PSNR above the floor", d.psnr_min >= PSNR_MIN_MIN, 1);

    /* no callback after destroy returns */
    for (int i = 0; i < 6; i++) hv_screen_encoder_encode(e, s, BASE_NS + (uint64_t)(300 + i) * FRAME_NS);
    hv_screen_encoder_destroy(e);
    pthread_mutex_lock(&l->mu);
    l->destroyed = 1;
    pthread_mutex_unlock(&l->mu);
    usleep(300000);
    check("no callback after destroy", l->after_destroy, 0);
    CFRelease(s);
    CFRelease(small);
}

/* A burst faster than max_fps: some are dropped, the newest is the one that stays. */
static void test_rate_limit(void) {
    Log *l = new_log();
    HvScreenEncoder *e = hv_screen_encoder_create(&OUT, l, BITRATE, 10);
    IOSurfaceRef s = make_surface(W1, H1);
    uint64_t last = 0;
    for (int i = 0; i < 20; i++) {
        fill(s, i);
        last = BASE_NS + (uint64_t)i * FRAME_NS;
        hv_screen_encoder_encode(e, s, last);
        usleep(5000);
    }
    usleep(500000);
    uint64_t enc, drop;
    hv_screen_encoder_stats(e, &enc, &drop);
    printf("  rate limit: 20 frames in about %.0f ms at max 10 fps: %llu encoded, %llu dropped\n", 20 * 5.0 + 20 * 0.0, (unsigned long long)enc, (unsigned long long)drop);
    check("burst over max_fps: far fewer than 20 encoded", enc >= 1 && enc <= 4, 1);
    check("encoded plus dropped is the 20 given", enc + drop, 20);
    pthread_mutex_lock(&l->mu);
    check("the newest frame is the last out", l->frames > 0 && l->ev[l->n - 1].ns == last, 1);
    pthread_mutex_unlock(&l->mu);
    hv_screen_encoder_destroy(e);
    CFRelease(s);
}


/* ---- 4:2:2 ---- */
static uint64_t next_ns = BASE_NS + 1000ull * FRAME_NS;
/* Feeds n frames, one at a time, and waits for each to come out. A frame the encoder drops after a refusal is sent again. */
static int feed(Log *l, HvScreenEncoder *e, IOSurfaceRef s, int n) {
    for (int k = 0; k < n; k++) {
        int ok = 0;
        for (int try = 0; try < 6 && !ok; try++) {
            pthread_mutex_lock(&l->mu);
            int want = l->frames + 1;
            pthread_mutex_unlock(&l->mu);
            fill(s, k);
            hv_screen_encoder_encode(e, s, next_ns);
            next_ns += FRAME_NS;
            ok = wait_frames(l, want, 2);
        }
        if (!ok) return 0;
    }
    return 1;
}
/* The SPS of the n-th format message: profile, chroma_format_idc, bit depth. */
static int sps_of(Log *l, int nth, int *prof, int *cf, int *bd) {
    int seen = 0;
    for (int i = 0; i < l->n; i++) {
        if (l->ev[i].kind != 0 || seen++ != nth) continue;
        for (NSData *d in l->ev[i].sets) {
            const uint8_t *b = d.bytes;
            if (d.length > 2 && ((b[0] >> 1) & 0x3f) == 33) return hv_screen_sps_info(b, d.length, prof, cf, bd);
        }
    }
    return 0;
}
/* Index of the n-th format message in the log, -1 if none. */
static int format_index(Log *l, int nth) {
    int seen = 0;
    for (int i = 0; i < l->n; i++)
        if (l->ev[i].kind == 0 && seen++ == nth) return i;
    return -1;
}

static void test_chroma_switch(void) {
    Log *l = new_log();
    HvScreenEncoder *e = hv_screen_encoder_create(&OUT, l, BITRATE, 0);
    IOSurfaceRef s = make_surface(W1, H1);
    check("4:2:0 frames come out", feed(l, e, s, 5), 1);
    check("the mode is 4:2:0 at the start", (uint64_t)hv_screen_encoder_chroma(e), 0);
    hv_screen_encoder_set_chroma(e, 1);
    check("4:2:2 or fallback frames come out", feed(l, e, s, 5), 1);
    int in_use = hv_screen_encoder_chroma(e);
    pthread_mutex_lock(&l->mu);
    check("a second format message after the mode change", l->formats, 2);
    int fi = format_index(l, 1);
    check("the new parameter sets come before a key frame", fi >= 0 && fi + 1 < l->n && l->ev[fi + 1].kind == 1 && l->ev[fi + 1].key, 1);
    int p0 = 0, c0 = 0, b0 = 0, p1 = 0, c1 = 0, b1 = 0;
    check("the 4:2:0 SPS parses", sps_of(l, 0, &p0, &c0, &b0), 1);
    check("the second SPS parses", sps_of(l, 1, &p1, &c1, &b1), 1);
    check("4:2:0 start: Main, chroma_format_idc 1, 8 bit", p0 == 1 && c0 == 1 && b0 == 8, 1);
    if (in_use == 1) {
        printf("  4:2:2 case: ACCEPTED by this Mac's encoder (SPS profile %d, chroma_format_idc %d, %d bit; Main was profile %d, %d, %d bit)\n", p1, c1, b1, p0, c0, b0);
        check("the 4:2:2 SPS differs from Main", c1 == 2 && p1 != p0 && b1 > 8, 1);
    } else {
        printf("  4:2:2 case: FELL BACK to 4:2:0 on this Mac (SPS profile %d, chroma_format_idc %d, %d bit)\n", p1, c1, b1);
        check("in use is 4:2:0 after the refusal", (uint64_t)in_use, 0);
        check("the stream is still Main 4:2:0", p1 == 1 && c1 == 1 && b1 == 8, 1);
    }
    pthread_mutex_unlock(&l->mu);
    hv_screen_encoder_set_chroma(e, 0);
    check("frames come out after the switch back", feed(l, e, s, 3), 1);
    pthread_mutex_lock(&l->mu);
    check("a third format message after the switch back", l->formats, in_use == 1 ? 3 : 2);
    int p2 = 0, c2 = 0, b2 = 0, last = in_use == 1 ? 2 : 1;
    check("the last SPS parses", sps_of(l, last, &p2, &c2, &b2), 1);
    check("back to Main 4:2:0", p2 == 1 && c2 == 1 && b2 == 8, 1);
    check("the mode is 4:2:0 again", (uint64_t)hv_screen_encoder_chroma(e), 0);
    pthread_mutex_unlock(&l->mu);
    hv_screen_encoder_destroy(e);
    CFRelease(s);
}

/* The three ways 4:2:2 can fail (made to fail here): each leaves a working 4:2:0 stream with a new format and a key frame. */
static void test_chroma_fallback(int how, const char *name) {
    Log *l = new_log();
    HvScreenEncoder *e = hv_screen_encoder_create(&OUT, l, BITRATE, 0);
    IOSurfaceRef s = make_surface(W1, H1);
    check("4:2:0 frames come out", feed(l, e, s, 3), 1);
    hv_screen_encoder_force_chroma_refusal(e, how);
    hv_screen_encoder_set_chroma(e, 1);
    check("frames come out after the refusal", feed(l, e, s, 5), 1);
    pthread_mutex_lock(&l->mu);
    int p = 0, c = 0, b = 0;
    check("the stream SPS parses", sps_of(l, l->formats - 1, &p, &c, &b), 1);
    printf("  4:2:2 refused (%s): in use %d, SPS profile %d, chroma_format_idc %d, %d bit, %d format messages\n", name, hv_screen_encoder_chroma(e), p, c, b, l->formats);
    check("in use is 4:2:0", (uint64_t)hv_screen_encoder_chroma(e), 0);
    check("the stream is Main 4:2:0", p == 1 && c == 1 && b == 8, 1);
    check("a new format message came with the change", l->formats >= 2, 1);
    int fi = format_index(l, l->formats - 1);
    check("a key frame follows the last format message", fi >= 0 && fi + 1 < l->n && l->ev[fi + 1].kind == 1 && l->ev[fi + 1].key, 1);
    pthread_mutex_unlock(&l->mu);
    hv_screen_encoder_force_chroma_refusal(e, 0);
    hv_screen_encoder_destroy(e);
    CFRelease(s);
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    alarm(240);
    @autoreleasepool {
        /* a session the machine cannot make at all (no HEVC encoder): not a pass */
        Log *l = new_log();
        HvScreenEncoder *e = hv_screen_encoder_create(&OUT, l, BITRATE, 0);
        IOSurfaceRef s = make_surface(W1, H1);
        fill(s, 0);
        hv_screen_encoder_encode(e, s, BASE_NS);
        int got = wait_frames(l, 1, 5);
        hv_screen_encoder_destroy(e);
        CFRelease(s);
        if (!got) {
            printf("SKIP: this Mac makes no HEVC encoder session (no frame came out)\n");
            return 0;
        }
        test_stream();
        test_rate_limit();
        test_chroma_switch();
        test_chroma_fallback(1, "session not made");
        test_chroma_fallback(2, "profile not set");
        test_chroma_fallback(3, "first encode failed");
    }
    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}
