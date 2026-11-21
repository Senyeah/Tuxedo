/* SPDX-License-Identifier: GPL-2.0-or-later */
#include <math.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "audio_mac.h"
#include "virtio_snd.h"

/* The sound tap: a known PCM stream in the guest's ring comes out of the sink as the same s16 samples, at the real-time
   rate, also across a change of sink while the stream plays and for the other two guest formats. */
static int checks, failures;
static void check(const char *what, uint64_t got, uint64_t want) {
    checks++;
    if (got != want) {
        printf("  FAIL %s: %llu, expected %llu\n", what, (unsigned long long)got, (unsigned long long)want);
        failures++;
    }
}
static void check_near(const char *what, double got, double want, double tol) {
    checks++;
    if (fabs(got - want) > tol) {
        printf("  FAIL %s: %.1f, expected %.1f +- %.1f\n", what, got, want, tol);
        failures++;
    }
}

static HvMachine machine;
static HvVirtioSnd snd;
static unsigned fmt, chans, bps; /* the stream: format, channels, bytes per sample */

static double now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

/* Sample i of the stream: a quiet saw, so the speaker phase is not loud. */
static int level(uint64_t i) { return (int)(i % 200) - 100; }
static int16_t expect16(uint64_t i) {
    int v = level(i);
    if (fmt == HV_VSND_FMT_FLOAT) {
        float x = (v / 1000.0f) * 32768.0f;
        return x >= 32767.0f ? 32767 : x <= -32768.0f ? -32768 : (int16_t)x;
    }
    return (int16_t)v;
}
static void put_sample(uint8_t *to, uint64_t i) {
    int v = level(i);
    if (fmt == HV_VSND_FMT_S16) {
        int16_t s = (int16_t)v;
        memcpy(to, &s, 2);
    } else if (fmt == HV_VSND_FMT_S32) {
        int32_t s = (int32_t)((uint32_t)v << 16 | 0x1234);
        memcpy(to, &s, 4);
    } else {
        float f = v / 1000.0f;
        memcpy(to, &f, 4);
    }
}

static _Atomic int producing;
static void *producer(void *arg) {
    (void)arg;
    while (atomic_load(&producing)) {
        uint64_t w = atomic_load(&snd.written), c = atomic_load(&snd.consumed);
        if (w - c < HV_VSND_RING / 2) {
            uint64_t end = w + HV_VSND_RING / 4;
            for (uint64_t at = w; at < end; at += bps) {
                uint8_t tmp[4];
                put_sample(tmp, at / bps);
                for (unsigned k = 0; k < bps; k++) snd.ring[(at + k) % HV_VSND_RING] = tmp[k];
            }
            atomic_store_explicit(&snd.written, end, memory_order_release);
        }
        usleep(2000);
    }
    return NULL;
}

typedef struct {
    pthread_mutex_t mu;
    uint64_t frames, calls, mismatched, bad_args, after_clear;
    unsigned want_ch, want_rate;
    int cleared;
    double first_t, last_t;
} Rec;
static Rec rec = {.mu = PTHREAD_MUTEX_INITIALIZER};
static void on_pcm(void *o, const int16_t *frames, unsigned n, unsigned ch, unsigned rate) {
    (void)o;
    pthread_mutex_lock(&rec.mu);
    if (rec.cleared) rec.after_clear++;
    if (ch != rec.want_ch || rate != rec.want_rate) rec.bad_args++;
    /* the pull has just moved `consumed` past this chunk, so its first sample is that many back */
    uint64_t end = atomic_load(&snd.consumed) / bps, start = end - (uint64_t)n * ch;
    for (unsigned i = 0; i < n * ch; i++)
        if (frames[i] != expect16(start + i)) rec.mismatched++;
    if (!rec.calls) rec.first_t = now();
    rec.last_t = now();
    rec.frames += n, rec.calls++;
    pthread_mutex_unlock(&rec.mu);
}
static void rec_reset(unsigned ch, unsigned rate) {
    pthread_mutex_lock(&rec.mu);
    rec.frames = rec.calls = rec.mismatched = rec.bad_args = rec.after_clear = 0;
    rec.cleared = 0, rec.want_ch = ch, rec.want_rate = rate;
    pthread_mutex_unlock(&rec.mu);
}
static uint64_t rec_frames(void) {
    pthread_mutex_lock(&rec.mu);
    uint64_t n = rec.frames;
    pthread_mutex_unlock(&rec.mu);
    return n;
}

static pthread_t producer_thread;
static void begin_stream(unsigned format, unsigned channels, unsigned rate_hz, int rate_code) {
    (void)rate_code;
    fmt = format, chans = channels, bps = format == HV_VSND_FMT_S16 ? 2 : 4;
    atomic_store(&snd.written, 0), atomic_store(&snd.consumed, 0);
    snd.running = 1;
    atomic_store(&producing, 1);
    pthread_t t;
    pthread_create(&t, NULL, producer, NULL);
    check("stream starts", (uint64_t)snd.backend.start(snd.backend.opaque, channels, format, rate_hz), 0);
    snd.rate_hz = rate_hz;
    snd.running = 1;
    producer_thread = t;
}
static void end_stream(void) {
    snd.backend.stop(snd.backend.opaque);
    atomic_store(&producing, 0);
    pthread_join(producer_thread, NULL);
    snd.running = 0;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    alarm(60);
    snd.vio.m = &machine;
    snd.ring = calloc(1, HV_VSND_RING);
    hv_audio_attach(&snd);

    /* s16 stereo 48 kHz, 2 s: the same samples, the real-time count, the arguments */
    rec_reset(2, 48000);
    hv_audio_set_sink(on_pcm, NULL);
    begin_stream(HV_VSND_FMT_S16, 2, 48000, 0);
    double t0 = now();
    usleep(2000000);
    double t1 = now();
    uint64_t n = rec_frames();
    printf("  s16 stereo 48 kHz: %llu frames in %.3f s, %.0f frames/s\n", (unsigned long long)n, t1 - t0, n / (t1 - t0));
    check("no sample differs from the stream", rec.mismatched, 0);
    check("channels and rate passed on", rec.bad_args, 0);
    check_near("frames delivered in 2 s (real-time rate, within 2%)", (double)n, 2.0 * 48000, 2.0 * 48000 * 0.02);
    check("frames delivered match the ring bytes taken", n, atomic_load(&snd.consumed) / bps / 2);
    check("the speaker was not the consumer: the guest's stream did not run fast", atomic_load(&snd.consumed) / bps / 2 <= (uint64_t)(2.05 * 48000), 1);
    check("a chunk is 10 ms", rec.frames / rec.calls, 480);

    /* sink to speaker while it plays: the sink stops for good; the stream keeps going at the same pace */
    hv_audio_set_sink(NULL, NULL);
    pthread_mutex_lock(&rec.mu);
    rec.cleared = 1;
    uint64_t at_clear = rec.frames;
    pthread_mutex_unlock(&rec.mu);
    usleep(300000); /* the output unit starts */
    uint64_t c0 = atomic_load(&snd.consumed);
    double t2 = now();
    usleep(1000000);
    uint64_t c1 = atomic_load(&snd.consumed);
    double t3 = now();
    check("sink not called after it was cleared", rec.after_clear, 0);
    check("no frames after clearing", rec_frames(), at_clear);
    if (c1 > c0 + 1000) {
        check_near("the speaker takes the ring at the real-time rate", (c1 - c0) / bps / 2.0 / (t3 - t2), 48000, 48000 * 0.05);
    } else {
        printf("  note: no audio output device started here; the speaker half is not checked\n");
    }
    /* and back to a sink while playing */
    rec_reset(2, 48000);
    hv_audio_set_sink(on_pcm, NULL);
    usleep(600000);
    check("sink gets the stream again, same samples", rec.mismatched, 0);
    check_near("frames after the second switch (0.6 s)", (double)rec_frames(), 0.6 * 48000, 0.6 * 48000 * 0.08);
    usleep(100000);
    end_stream();
    uint64_t after_stop = rec_frames();
    usleep(100000);
    check("no frames after the guest stops its stream", rec_frames(), after_stop);

    /* the other guest formats, as s16: float mono 44.1 kHz and s32 stereo 48 kHz */
    static const struct { unsigned f, ch, rate; const char *name; } more[] = {
        {HV_VSND_FMT_FLOAT, 1, 44100, "float mono 44.1 kHz"},
        {HV_VSND_FMT_S32, 2, 48000, "s32 stereo 48 kHz"},
    };
    for (int k = 0; k < 2; k++) {
        rec_reset(more[k].ch, more[k].rate);
        begin_stream(more[k].f, more[k].ch, more[k].rate, 0);
        usleep(1000000);
        end_stream();
        printf("  %s: %llu frames in 1 s\n", more[k].name, (unsigned long long)rec.frames);
        check(more[k].name, rec.mismatched, 0);
        check_near("frames in 1 s", (double)rec.frames, more[k].rate, more[k].rate * 0.03);
        check("args", rec.bad_args, 0);
    }

    /* a hold (the app was suspended) pauses the delivery and does not make a burst after it */
    rec_reset(2, 48000);
    begin_stream(HV_VSND_FMT_S16, 2, 48000, 0);
    usleep(300000);
    hv_audio_hold(1);
    usleep(50000);
    uint64_t held_at = rec_frames();
    usleep(400000);
    check("no frames while held", rec_frames(), held_at);
    hv_audio_hold(0);
    usleep(300000);
    check_near("0.3 s after the hold: about 0.3 s of frames, no burst", (double)(rec_frames() - held_at), 0.3 * 48000, 0.3 * 48000 * 0.12);
    end_stream();
    hv_audio_set_sink(NULL, NULL);
    hv_audio_detach();
    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}
