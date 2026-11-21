/* SPDX-License-Identifier: GPL-2.0-or-later */
/* The guest's sound on the host (Mac or iOS): the default output device through an AudioUnit
   whose render callback pulls PCM straight from the virtio-snd ring. The unit
   is set to the stream's own format, and CoreAudio converts to the device. */
#include "audio_mac.h"

#include <AudioToolbox/AudioToolbox.h>
#include <TargetConditionals.h>

/* The Mac's default output device, or the iOS app's own output (the app sets its audio session to playback). */
#if TARGET_OS_IPHONE
#define HV_OUTPUT_UNIT kAudioUnitSubType_RemoteIO
#else
#define HV_OUTPUT_UNIT kAudioUnitSubType_DefaultOutput
#endif
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static AudioComponentInstance unit;
static int capture_fd = -1; /* HV_SND_CAPTURE=path: what the host plays, silence included, for tests */
static _Atomic int unit_running;
static int held; /* hv_audio_hold stopped a running unit */
void (*hv_audio_stopped)(void);
static unsigned cur_channels, cur_format, cur_rate;

/* The sound tap. With a sink the AudioUnit is off and a pacing thread pulls the ring at the unit's rate instead.
   mode_mu orders start, stop, hold, detach and set_sink; cb_mu is held across each sink call. */
static pthread_mutex_t mode_mu = PTHREAD_MUTEX_INITIALIZER, cb_mu = PTHREAD_MUTEX_INITIALIZER;
static HvAudioSink sink_fn;
static void *sink_op;
static HvVirtioSnd *cur_d;
static unsigned s_channels, s_format, s_rate; /* the stream that plays, if stream_on */
static int stream_on, hold_on;
static pthread_t pace;
static int pace_on;
static _Atomic int pace_stop, pace_hold;

static OSStatus render(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus,
                       UInt32 frames, AudioBufferList *io) {
    (void)flags, (void)ts, (void)bus, (void)frames;
    HvVirtioSnd *d = ref;
    for (UInt32 i = 0; i < io->mNumberBuffers; i++) {
        hv_virtio_snd_pull(d, io->mBuffers[i].mData, io->mBuffers[i].mDataByteSize);
        if (capture_fd >= 0) (void)!write(capture_fd, io->mBuffers[i].mData, io->mBuffers[i].mDataByteSize);
    }
    return noErr;
}

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void pace_sleep_until(uint64_t at) {
    uint64_t now = now_ns();
    if (at > now) nanosleep(&(struct timespec){(time_t)((at - now) / 1000000000ull), (long)((at - now) % 1000000000ull)}, NULL);
}

/* 10 ms of the guest's stream a time, on the clock: the ring drains at the real-time rate, as the unit's callback would. */
static void *pace_main(void *arg) {
    HvVirtioSnd *d = arg;
    unsigned ch = s_channels, fmt = s_format, rate = s_rate, bytes = fmt == HV_VSND_FMT_S16 ? 2 : 4;
    unsigned chunk = rate / 100 ? rate / 100 : 1;
    uint8_t *raw = malloc((size_t)chunk * ch * bytes);
    int16_t *out = malloc((size_t)chunk * ch * sizeof *out);
    uint64_t t0 = 0, delivered = 0;
    while (raw && out && !atomic_load(&pace_stop)) {
        if (atomic_load(&pace_hold)) { /* the CPUs are paused and the guest's clock skips this time */
            t0 = 0;
            nanosleep(&(struct timespec){0, 5000000}, NULL);
            continue;
        }
        uint64_t now = now_ns();
        if (!t0 || now > t0 + (delivered + 20ull * chunk) * 1000000000ull / rate) t0 = now, delivered = 0; /* 200 ms late: start over, no burst */
        uint64_t next = t0 + (delivered + chunk) * 1000000000ull / rate;
        if (now < next) {
            pace_sleep_until(next < now + 5000000ull ? next : now + 5000000ull); /* short naps: stop and hold stay quick */
            continue;
        }
        hv_virtio_snd_pull(d, raw, chunk * ch * bytes);
        size_t n = (size_t)chunk * ch;
        if (fmt == HV_VSND_FMT_S16) {
            memcpy(out, raw, n * 2);
        } else if (fmt == HV_VSND_FMT_S32) {
            const int32_t *in = (const int32_t *)raw;
            for (size_t i = 0; i < n; i++) out[i] = (int16_t)(in[i] >> 16);
        } else {
            const float *in = (const float *)raw;
            for (size_t i = 0; i < n; i++) {
                float v = in[i] * 32768.0f;
                out[i] = v >= 32767.0f ? 32767 : v <= -32768.0f ? -32768 : (int16_t)v;
            }
        }
        delivered += chunk;
        pthread_mutex_lock(&cb_mu);
        if (sink_fn) sink_fn(sink_op, out, chunk, ch, rate);
        pthread_mutex_unlock(&cb_mu);
    }
    free(raw);
    free(out);
    return NULL;
}

/* Under mode_mu. */
static int start_pace(HvVirtioSnd *d) {
    atomic_store(&pace_stop, 0);
    atomic_store(&pace_hold, hold_on);
    if (pthread_create(&pace, NULL, pace_main, d)) return -1;
    pace_on = 1;
    return 0;
}
static void stop_pace(void) {
    if (!pace_on) return;
    atomic_store(&pace_stop, 1);
    pthread_join(pace, NULL);
    pace_on = 0;
}

static int start_unit(HvVirtioSnd *d, unsigned channels, unsigned format, unsigned rate_hz) {
    if (unit && (channels != cur_channels || format != cur_format || rate_hz != cur_rate)) {
        AudioOutputUnitStop(unit);
        AudioUnitUninitialize(unit);
        AudioComponentInstanceDispose(unit);
        unit = NULL;
        unit_running = 0;
    }
    if (!unit) {
        AudioComponentDescription desc = {kAudioUnitType_Output, HV_OUTPUT_UNIT,
                                          kAudioUnitManufacturer_Apple, 0, 0};
        AudioComponent comp = AudioComponentFindNext(NULL, &desc);
        if (!comp || AudioComponentInstanceNew(comp, &unit) != noErr) return -1;
        unsigned bytes = format == HV_VSND_FMT_S16 ? 2 : 4;
        AudioStreamBasicDescription f = {0};
        f.mSampleRate = rate_hz;
        f.mFormatID = kAudioFormatLinearPCM;
        f.mFormatFlags = (format == HV_VSND_FMT_FLOAT ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger) |
                         kAudioFormatFlagIsPacked;
        f.mBytesPerPacket = f.mBytesPerFrame = bytes * channels;
        f.mFramesPerPacket = 1;
        f.mChannelsPerFrame = channels;
        f.mBitsPerChannel = bytes * 8;
        AURenderCallbackStruct cb = {render, d};
        if (AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f) != noErr ||
            AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb) != noErr ||
            AudioUnitInitialize(unit) != noErr) {
            fprintf(stderr, "tuxvm: sound: the output device refused %u ch, format %u, %u Hz\n", channels, format, rate_hz);
            AudioComponentInstanceDispose(unit);
            unit = NULL;
            return -1;
        }
        cur_channels = channels, cur_format = format, cur_rate = rate_hz;
    }
    if (!unit_running && AudioOutputUnitStart(unit) == noErr) unit_running = 1;
    return unit_running ? 0 : -1;
}

static int start(void *opaque, unsigned channels, unsigned format, unsigned rate_hz) {
    HvVirtioSnd *d = opaque;
    const char *cap = getenv("HV_SND_CAPTURE");
    if (cap) {
        char fmt[1100];
        snprintf(fmt, sizeof fmt, "%s.fmt", cap);
        FILE *f = fopen(fmt, "w");
        if (f) fprintf(f, "%u %u %u\n", channels, format, rate_hz), fclose(f);
        if (capture_fd < 0) capture_fd = open(cap, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    }
    pthread_mutex_lock(&mode_mu);
    cur_d = d, s_channels = channels, s_format = format, s_rate = rate_hz, stream_on = 1;
    int r;
    if (sink_fn) {
        stop_pace(); /* a restart with new parameters */
        r = start_pace(d);
    } else {
        r = start_unit(d, channels, format, rate_hz);
    }
    pthread_mutex_unlock(&mode_mu);
    return r;
}

static void stop(void *opaque) {
    (void)opaque;
    pthread_mutex_lock(&mode_mu);
    stream_on = 0;
    stop_pace();
    if (unit && unit_running) AudioOutputUnitStop(unit); /* waits for the render callback to finish */
    unit_running = 0;
    held = 0;
    pthread_mutex_unlock(&mode_mu);
    if (hv_audio_stopped) hv_audio_stopped();
}

int hv_audio_playing(void) {
    return unit_running || pace_on;
}

void hv_audio_hold(int on) {
    pthread_mutex_lock(&mode_mu);
    hold_on = on;
    atomic_store(&pace_hold, on);
    if (on && unit && unit_running && !held) held = AudioOutputUnitStop(unit) == noErr;
    else if (!on && held) {
        held = 0;
        if (unit && AudioOutputUnitStart(unit) != noErr) unit_running = 0;
    }
    pthread_mutex_unlock(&mode_mu);
}

void hv_audio_set_sink(HvAudioSink sink, void *opaque) {
    pthread_mutex_lock(&mode_mu);
    int was = sink_fn != NULL;
    pthread_mutex_lock(&cb_mu); /* waits for a call in flight */
    sink_fn = sink, sink_op = opaque;
    pthread_mutex_unlock(&cb_mu);
    if (!was && sink && stream_on) { /* speaker to tap: the unit stops, the thread takes over */
        if (unit && unit_running && !held) AudioOutputUnitStop(unit);
        unit_running = 0, held = 0;
        start_pace(cur_d);
    } else if (was && !sink && stream_on) { /* tap to speaker */
        stop_pace();
        if (start_unit(cur_d, s_channels, s_format, s_rate) == 0 && hold_on) held = AudioOutputUnitStop(unit) == noErr;
    } else if (was && !sink) {
        stop_pace();
    }
    pthread_mutex_unlock(&mode_mu);
}

void hv_audio_attach(HvVirtioSnd *d) {
    d->backend = (HvVirtioSndBackend){start, stop, d};
}

void hv_audio_detach(void) {
    pthread_mutex_lock(&mode_mu);
    stream_on = 0;
    stop_pace();
    pthread_mutex_unlock(&mode_mu);
    if (unit) {
        AudioOutputUnitStop(unit);
        AudioUnitUninitialize(unit);
        AudioComponentInstanceDispose(unit);
        unit = NULL;
    }
    unit_running = 0;
    held = 0;
    cur_channels = cur_format = cur_rate = 0;
    if (capture_fd >= 0) close(capture_fd), capture_fd = -1;
}
