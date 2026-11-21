/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "screen_encoder.h"

#import <Foundation/Foundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreVideo/CoreVideo.h>
#include <VideoToolbox/VideoToolbox.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define MAX_INFLIGHT 3 /* frames the encoder may hold before new ones are dropped: the link wants the newest */

struct HvScreenEncoder {
    HvScreenEncoderOutput out;
    void *opaque;
    dispatch_queue_t q; /* serial: the session is only touched here */
    uint32_t max_fps;
    _Atomic uint32_t bitrate;
    _Atomic int key_next, gone, refs; /* refs: the caller's, and one for each block still queued */
    pthread_mutex_t mu;               /* the pending frame */
    IOSurfaceRef pending;
    uint64_t pending_ns;
    int queued;
    pthread_mutex_t cb_mu; /* held across each output call; destroy takes it to wait for one */
    int cb_dead;
    /* q only */
    VTCompressionSessionRef sess;
    uint32_t w, h;
    uint64_t last_submit_ns;
    int64_t last_pts;
    int ll, hw;
    int want_ll, want_hw; /* each goes to 0 after the encoder refuses it */
    _Atomic int inflight, format_sent;
    _Atomic uint64_t encoded, dropped;
};

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void unref(HvScreenEncoder *e) {
    if (atomic_fetch_sub(&e->refs, 1) != 1) return;
    pthread_mutex_destroy(&e->mu);
    pthread_mutex_destroy(&e->cb_mu);
    free(e);
}

static void output(void *ref, void *frame_ref, OSStatus st, VTEncodeInfoFlags flags, CMSampleBufferRef sb) {
    HvScreenEncoder *e = ref;
    (void)frame_ref, (void)flags;
    atomic_fetch_sub(&e->inflight, 1);
    if (st != noErr || !sb || !CMSampleBufferDataIsReady(sb)) return;
    pthread_mutex_lock(&e->cb_mu);
    if (e->cb_dead) {
        pthread_mutex_unlock(&e->cb_mu);
        return;
    }
    CFArrayRef at = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    CFDictionaryRef a = at && CFArrayGetCount(at) ? CFArrayGetValueAtIndex(at, 0) : NULL;
    int key = !a || !CFDictionaryContainsKey(a, kCMSampleAttachmentKey_NotSync);
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    if (key && fd && !atomic_exchange(&e->format_sent, 1)) {
        const uint8_t *sets[4];
        size_t lens[4], n = 0;
        int nal = 0;
        OSStatus ps = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, 0, &sets[0], &lens[0], &n, &nal);
        if (ps == noErr && n >= 1 && n <= 4) {
            for (size_t i = 1; i < n; i++) CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(fd, i, &sets[i], &lens[i], NULL, NULL);
            CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(fd);
            e->out.format(e->opaque, (uint32_t)d.width, (uint32_t)d.height, sets, lens, (int)n);
        }
    }
    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    size_t total = bb ? CMBlockBufferGetDataLength(bb) : 0, avail = 0;
    char *ptr = NULL;
    if (total && CMBlockBufferGetDataPointer(bb, 0, &avail, NULL, &ptr) == noErr) {
        uint8_t *copy = NULL;
        if (avail < total) { /* not one piece */
            copy = malloc(total);
            ptr = copy && CMBlockBufferCopyDataBytes(bb, 0, total, copy) == noErr ? (char *)copy : NULL;
        }
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
        if (ptr) e->out.frame(e->opaque, (const uint8_t *)ptr, total, key, (uint64_t)CMTimeConvertScale(pts, 1000000000, kCMTimeRoundingMethod_Default).value);
        free(copy);
    }
    pthread_mutex_unlock(&e->cb_mu);
}

/* q only. */
static void end_session(HvScreenEncoder *e) {
    if (!e->sess) return;
    VTCompressionSessionCompleteFrames(e->sess, kCMTimeInvalid); /* every callback of the old session, before the new one's */
    VTCompressionSessionInvalidate(e->sess);
    CFRelease(e->sess);
    e->sess = NULL;
}

static void set_num(VTCompressionSessionRef s, CFStringRef k, int64_t v) {
    CFNumberRef n = CFNumberCreate(NULL, kCFNumberSInt64Type, &v);
    VTSessionSetProperty(s, k, n);
    CFRelease(n);
}

static void apply_bitrate(HvScreenEncoder *e) {
    if (!e->sess) return;
    int64_t bps = atomic_load(&e->bitrate);
    set_num(e->sess, kVTCompressionPropertyKey_AverageBitRate, bps);
    if (!e->ll) { /* low-latency mode takes no rate window */
        int64_t bytes = bps / 8 * 3 / 2, secs = 1;
        CFNumberRef nb = CFNumberCreate(NULL, kCFNumberSInt64Type, &bytes), ns = CFNumberCreate(NULL, kCFNumberSInt64Type, &secs);
        CFTypeRef vals[2] = {nb, ns};
        CFArrayRef arr = CFArrayCreate(NULL, vals, 2, &kCFTypeArrayCallBacks);
        VTSessionSetProperty(e->sess, kVTCompressionPropertyKey_DataRateLimits, arr);
        CFRelease(arr), CFRelease(nb), CFRelease(ns);
    }
}

static OSStatus make_session(HvScreenEncoder *e, uint32_t w, uint32_t h) {
    for (;;) {
        CFMutableDictionaryRef spec = CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        if (e->want_hw) { /* before iOS 17.4 the encoder is hardware anyway */
            if (@available(macOS 10.9, iOS 17.4, *)) CFDictionarySetValue(spec, kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder, kCFBooleanTrue);
        }
        if (e->want_ll) CFDictionarySetValue(spec, kVTVideoEncoderSpecification_EnableLowLatencyRateControl, kCFBooleanTrue);
        VTCompressionSessionRef s = NULL;
        OSStatus st = VTCompressionSessionCreate(NULL, (int32_t)w, (int32_t)h, kCMVideoCodecType_HEVC, spec, NULL, NULL, output, e, &s);
        CFRelease(spec);
        if (st == noErr && s) {
            e->sess = s, e->w = w, e->h = h, e->ll = e->want_ll;
            CFBooleanRef using = NULL;
            OSStatus hs = -1;
            if (@available(macOS 10.9, iOS 17.4, *)) hs = VTSessionCopyProperty(s, kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, NULL, &using);
            e->hw = hs == noErr && using ? CFBooleanGetValue(using) : e->want_hw; /* no answer: asked for hardware, so taken as hardware */
            if (using) CFRelease(using);
            VTSessionSetProperty(s, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
            VTSessionSetProperty(s, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
            VTSessionSetProperty(s, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_HEVC_Main_AutoLevel);
            set_num(s, kVTCompressionPropertyKey_MaxKeyFrameInterval, 1000000000);
            set_num(s, kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 1000000000);
            if (e->max_fps) set_num(s, kVTCompressionPropertyKey_ExpectedFrameRate, e->max_fps);
            VTSessionSetProperty(s, kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2);
            VTSessionSetProperty(s, kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_sRGB); /* the guest draws sRGB: a 709 tag shows it washed out */
            VTSessionSetProperty(s, kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2);
            apply_bitrate(e);
            VTCompressionSessionPrepareToEncodeFrames(s);
            return noErr;
        }
        if (e->want_ll) { /* the encoder refuses low-latency rate control for HEVC: plain real time */
            fprintf(stderr, "tuxvm: screen encoder: low-latency rate control refused (%d), using plain real time\n", (int)st);
            e->want_ll = 0;
        } else if (e->want_hw) { /* no hardware encoder here (a Mac in a VM): software, said once */
            fprintf(stderr, "tuxvm: screen encoder: no hardware HEVC encoder (%d), using software\n", (int)st);
            e->want_hw = 0;
        } else {
            return st;
        }
    }
}

static void drop(HvScreenEncoder *e, IOSurfaceRef surf) {
    atomic_fetch_add(&e->dropped, 1);
    IOSurfaceDecrementUseCount(surf);
    CFRelease(surf);
}

/* q only: submits the newest pending frame, or waits out the frame interval first. */
static void run(HvScreenEncoder *e) {
    if (atomic_load(&e->gone)) return;
    uint64_t now = now_ns(), gap = e->max_fps ? 1000000000ull / e->max_fps : 0;
    if (gap && e->last_submit_ns && now < e->last_submit_ns + gap) {
        atomic_fetch_add(&e->refs, 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(e->last_submit_ns + gap - now)), e->q, ^{
            run(e);
            unref(e);
        });
        return;
    }
    pthread_mutex_lock(&e->mu);
    IOSurfaceRef surf = e->pending;
    uint64_t t = e->pending_ns;
    e->pending = NULL;
    e->queued = 0;
    pthread_mutex_unlock(&e->mu);
    if (!surf) return;
    if (atomic_load(&e->inflight) >= MAX_INFLIGHT) { /* behind: this one goes, the next is newer */
        drop(e, surf);
        return;
    }
    uint32_t w = (uint32_t)IOSurfaceGetWidth(surf), h = (uint32_t)IOSurfaceGetHeight(surf);
    if (e->sess && (w != e->w || h != e->h)) end_session(e);
    if (!e->sess) {
        atomic_store(&e->format_sent, 0);
        if (make_session(e, w, h) != noErr) {
            drop(e, surf);
            return;
        }
        atomic_store(&e->key_next, 1);
    }
    CVPixelBufferRef pb = NULL;
    if (CVPixelBufferCreateWithIOSurface(NULL, surf, NULL, &pb) != kCVReturnSuccess || !pb) {
        drop(e, surf);
        return;
    }
    /* Say what the surface holds, so the encoder does not convert the tones. */
    CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_sRGB, kCVAttachmentMode_ShouldPropagate);
    int64_t pts = (int64_t)t;
    if (pts <= e->last_pts) pts = e->last_pts + 1;
    e->last_pts = pts;
    CFDictionaryRef props = NULL;
    if (atomic_exchange(&e->key_next, 0)) {
        const void *k = kVTEncodeFrameOptionKey_ForceKeyFrame, *v = kCFBooleanTrue;
        props = CFDictionaryCreate(NULL, &k, &v, 1, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    }
    atomic_fetch_add(&e->inflight, 1);
    OSStatus st = VTCompressionSessionEncodeFrame(e->sess, pb, CMTimeMake(pts, 1000000000), kCMTimeInvalid, props, NULL, NULL);
    if (props) CFRelease(props);
    CFRelease(pb);
    e->last_submit_ns = now;
    if (st != noErr) { /* a dead session (iOS may end one in the background): a fresh one, with a key frame */
        atomic_fetch_sub(&e->inflight, 1);
        end_session(e);
        atomic_store(&e->key_next, 1);
        drop(e, surf);
        return;
    }
    atomic_fetch_add(&e->encoded, 1);
    IOSurfaceDecrementUseCount(surf);
    CFRelease(surf);
}

HvScreenEncoder *hv_screen_encoder_create(const HvScreenEncoderOutput *out, void *opaque, uint32_t bitrate_bps, uint32_t max_fps) {
    if (!out || !out->format || !out->frame) return NULL;
    HvScreenEncoder *e = calloc(1, sizeof *e);
    if (!e) return NULL;
    e->out = *out, e->opaque = opaque, e->max_fps = max_fps;
    atomic_store(&e->bitrate, bitrate_bps);
    atomic_store(&e->refs, 1);
    e->want_ll = e->want_hw = 1;
    e->ll = e->hw = -1;
    pthread_mutex_init(&e->mu, NULL);
    pthread_mutex_init(&e->cb_mu, NULL);
    e->q = dispatch_queue_create("tuxvm.screen-encoder", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    return e;
}

void hv_screen_encoder_encode(HvScreenEncoder *e, IOSurfaceRef surface, uint64_t time_ns) {
    if (!e || !surface || atomic_load(&e->gone)) return;
    CFRetain(surface);
    IOSurfaceIncrementUseCount(surface); /* the presenter's pool keeps off a surface in use */
    pthread_mutex_lock(&e->mu);
    IOSurfaceRef old = e->pending;
    e->pending = surface, e->pending_ns = time_ns;
    int start = !e->queued;
    e->queued = 1;
    pthread_mutex_unlock(&e->mu);
    if (old) drop(e, old);
    if (start) {
        atomic_fetch_add(&e->refs, 1);
        dispatch_async(e->q, ^{
            run(e);
            unref(e);
        });
    }
}

void hv_screen_encoder_keyframe(HvScreenEncoder *e) {
    if (e) atomic_store(&e->key_next, 1);
}

void hv_screen_encoder_set_bitrate(HvScreenEncoder *e, uint32_t bitrate_bps) {
    if (!e) return;
    atomic_store(&e->bitrate, bitrate_bps);
    atomic_fetch_add(&e->refs, 1);
    dispatch_async(e->q, ^{
        if (!atomic_load(&e->gone)) apply_bitrate(e);
        unref(e);
    });
}

void hv_screen_encoder_destroy(HvScreenEncoder *e) {
    if (!e) return;
    atomic_store(&e->gone, 1);
    dispatch_sync(e->q, ^{
        end_session(e);
        pthread_mutex_lock(&e->mu);
        IOSurfaceRef p = e->pending;
        e->pending = NULL;
        pthread_mutex_unlock(&e->mu);
        if (p) IOSurfaceDecrementUseCount(p), CFRelease(p);
    });
    pthread_mutex_lock(&e->cb_mu); /* a callback in flight finishes; later ones see cb_dead */
    e->cb_dead = 1;
    pthread_mutex_unlock(&e->cb_mu);
    unref(e); /* freed when the last queued block is done */
}

int hv_screen_encoder_low_latency(HvScreenEncoder *e) {
    __block int v = -1;
    if (e) dispatch_sync(e->q, ^{ v = e->sess ? e->ll : -1; });
    return v;
}

int hv_screen_encoder_hardware(HvScreenEncoder *e) {
    __block int v = -1;
    if (e) dispatch_sync(e->q, ^{ v = e->sess ? e->hw : -1; });
    return v;
}

void hv_screen_encoder_stats(HvScreenEncoder *e, uint64_t *encoded, uint64_t *dropped) {
    if (!e) return;
    if (encoded) *encoded = atomic_load(&e->encoded);
    if (dropped) *dropped = atomic_load(&e->dropped);
}
