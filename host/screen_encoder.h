/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Real-time HEVC for the screen link: IOSurface frames in, parameter sets and access units out (VideoToolbox).
   HEVC Main, real time, no reordering, no periodic key frames: the first frame, a size change and a request make one. */
#ifndef TUXVM_SCREEN_ENCODER_H
#define TUXVM_SCREEN_ENCODER_H

#include <IOSurface/IOSurfaceRef.h>
#include <stddef.h>
#include <stdint.h>

typedef struct HvScreenEncoder HvScreenEncoder;
/* Called on VideoToolbox's thread, in order. Not from inside them: hv_screen_encoder_destroy waits for a call in flight. */
typedef struct {
    /* New parameter sets (first frame and every size change): HEVC VPS, SPS, PPS. */
    void (*format)(void *opaque, uint32_t width, uint32_t height, const uint8_t *const *sets, const size_t *lens, int count);
    /* One access unit: 4-byte big-endian length-prefixed NAL units. */
    void (*frame)(void *opaque, const uint8_t *data, size_t len, int keyframe, uint64_t time_ns);
} HvScreenEncoderOutput;

/* NULL if the output is incomplete. The session is made on the first frame. max_fps 0: no limit. */
HvScreenEncoder *hv_screen_encoder_create(const HvScreenEncoderOutput *out, void *opaque, uint32_t bitrate_bps, uint32_t max_fps);
/* Any thread, never waits for the encoder. The surface is held until it is encoded or dropped. Frames that come faster than
   max_fps, or while the encoder is behind, are dropped; the newest waits. A size change remakes the session. */
void hv_screen_encoder_encode(HvScreenEncoder *e, IOSurfaceRef surface, uint64_t time_ns);
/* The next frame is a key frame. */
void hv_screen_encoder_keyframe(HvScreenEncoder *e);
void hv_screen_encoder_set_bitrate(HvScreenEncoder *e, uint32_t bitrate_bps);
/* No callback after this returns. Not from a callback. */
void hv_screen_encoder_destroy(HvScreenEncoder *e);

/* For tests and logs: 1 if the session uses low-latency rate control, 0 if not, -1 before the first session. */
int hv_screen_encoder_low_latency(HvScreenEncoder *e);
/* 1 if the session runs on the hardware encoder, 0 if not, -1 before the first session. */
int hv_screen_encoder_hardware(HvScreenEncoder *e);
/* Frames given to the encoder and frames dropped (rate limit or encoder behind). */
void hv_screen_encoder_stats(HvScreenEncoder *e, uint64_t *encoded, uint64_t *dropped);

#endif
