/* SPDX-License-Identifier: GPL-2.0-or-later */
/* The guest's sound on the host (Mac or iOS): the default output device through an AudioUnit
   whose render callback pulls PCM straight from the virtio-snd ring. The unit
   is set to the stream's own format, and CoreAudio converts to the device.
   There is one unit, for the device that sounds locally. Every other running stream is pulled by its own
   pacing thread, which hands the PCM to a sink or drops it. */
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
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

/* One per guest device. mode_mu orders start, stop, hold, detach, set_route and set_sink; cb_mu is held across each
   sink call. */
typedef struct Out {
    HvVirtioSnd *d;
    HvAudioRoute route;
    HvAudioSink sink;
    void *sink_op;
    int group;              /* sinks in one group share a destination: only the latest start gets its PCM */
    _Atomic int gated;      /* its sink waits: another device of the group started later */
    pthread_mutex_t cb_mu;
    unsigned ch, fmt, rate; /* the stream, if stream_on */
    int stream_on;
    uint64_t started;       /* order of the stream starts: the latest local one sounds */
    pthread_t pace;
    int pace_on;
    _Atomic int pace_stop;
    int capture_fd;         /* HV_SND_CAPTURE=path: what the host takes, silence included, for tests; path.N for device N */
    _Atomic uint64_t frames;
} Out;

#define OUT_INIT(r) {.route = (r), .cb_mu = PTHREAD_MUTEX_INITIALIZER, .capture_fd = -1}
static Out outs[HV_SND_DEVICES] = {OUT_INIT(HV_AUDIO_LOCAL), OUT_INIT(HV_AUDIO_SILENT), OUT_INIT(HV_AUDIO_SILENT),
                                   OUT_INIT(HV_AUDIO_SILENT)};
static AudioComponentInstance unit;
static Out *unit_out; /* the device the unit plays */
static _Atomic int unit_running;
static int held; /* hv_audio_hold stopped a running unit */
static int hold_on;
static _Atomic int pace_hold;
static uint64_t start_seq;
static unsigned cur_channels, cur_format, cur_rate;
static pthread_mutex_t mode_mu = PTHREAD_MUTEX_INITIALIZER;
static int last_local = -1;
void (*hv_audio_stopped)(void);
void (*hv_audio_local_changed)(int dev);

static void default_log(const char *line) { fprintf(stderr, "tuxvm: sound: %s\n", line); }
void (*hv_audio_log)(const char *line) = default_log;

static void say(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void say(const char *fmt, ...) {
    char line[240];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(line, sizeof line, fmt, ap);
    va_end(ap);
    if (hv_audio_log) hv_audio_log(line);
}

static void capture(Out *o, const void *p, size_t n) {
    if (o->capture_fd >= 0) (void)!write(o->capture_fd, p, n);
}

static OSStatus render(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts, UInt32 bus,
                       UInt32 frames, AudioBufferList *io) {
    (void)flags, (void)ts, (void)bus, (void)frames;
    Out *o = ref;
    for (UInt32 i = 0; i < io->mNumberBuffers; i++) {
        hv_virtio_snd_pull(o->d, io->mBuffers[i].mData, io->mBuffers[i].mDataByteSize);
        capture(o, io->mBuffers[i].mData, io->mBuffers[i].mDataByteSize);
        unsigned fb = o->ch * (o->fmt == HV_VSND_FMT_S16 ? 2 : 4);
        if (fb) atomic_fetch_add(&o->frames, io->mBuffers[i].mDataByteSize / fb);
    }
    return noErr;
}

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void pace_sleep_until(uint64_t at) {
    uint64_t now = now_ns();
    if (at > now) nanosleep(&(struct timespec){(time_t)((at - now) / 1000000000ull), (long)((at - now) % 1000000000ull)}, NULL);
}

/* 10 ms of the guest's stream a time, on the clock: the ring drains at the real-time rate, as the unit's callback would.
   The PCM goes to the sink if the device has one, else nowhere. */
static void *pace_main(void *arg) {
    Out *o = arg;
    HvVirtioSnd *d = o->d;
    unsigned ch = o->ch, fmt = o->fmt, rate = o->rate, bytes = fmt == HV_VSND_FMT_S16 ? 2 : 4;
    unsigned chunk = rate / 100 ? rate / 100 : 1;
    uint8_t *raw = malloc((size_t)chunk * ch * bytes);
    int16_t *out = malloc((size_t)chunk * ch * sizeof *out);
    uint64_t t0 = 0, delivered = 0;
    while (raw && out && !atomic_load(&o->pace_stop)) {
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
        capture(o, raw, (size_t)chunk * ch * bytes);
        atomic_fetch_add(&o->frames, chunk);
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
        pthread_mutex_lock(&o->cb_mu);
        if (o->sink && !atomic_load(&o->gated)) o->sink(o->sink_op, out, chunk, ch, rate);
        pthread_mutex_unlock(&o->cb_mu);
    }
    free(raw);
    free(out);
    return NULL;
}

/* Under mode_mu. */
static int start_pace(Out *o) {
    if (o->pace_on) return 0;
    atomic_store(&o->pace_stop, 0);
    if (pthread_create(&o->pace, NULL, pace_main, o)) return -1;
    o->pace_on = 1;
    return 0;
}
static void stop_pace(Out *o) {
    if (!o->pace_on) return;
    atomic_store(&o->pace_stop, 1);
    pthread_join(o->pace, NULL);
    o->pace_on = 0;
}

static void dispose_unit(void) {
    if (!unit) return;
    AudioOutputUnitStop(unit);
    AudioUnitUninitialize(unit);
    AudioComponentInstanceDispose(unit);
    unit = NULL;
    unit_out = NULL;
    unit_running = 0;
    held = 0;
    cur_channels = cur_format = cur_rate = 0;
}

static int start_unit(Out *o) {
    if (unit && (unit_out != o || o->ch != cur_channels || o->fmt != cur_format || o->rate != cur_rate)) dispose_unit();
    if (!unit) {
        AudioComponentDescription desc = {kAudioUnitType_Output, HV_OUTPUT_UNIT,
                                          kAudioUnitManufacturer_Apple, 0, 0};
        AudioComponent comp = AudioComponentFindNext(NULL, &desc);
        if (!comp || AudioComponentInstanceNew(comp, &unit) != noErr) return -1;
        unsigned bytes = o->fmt == HV_VSND_FMT_S16 ? 2 : 4;
        AudioStreamBasicDescription f = {0};
        f.mSampleRate = o->rate;
        f.mFormatID = kAudioFormatLinearPCM;
        f.mFormatFlags = (o->fmt == HV_VSND_FMT_FLOAT ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger) |
                         kAudioFormatFlagIsPacked;
        f.mBytesPerPacket = f.mBytesPerFrame = bytes * o->ch;
        f.mFramesPerPacket = 1;
        f.mChannelsPerFrame = o->ch;
        f.mBitsPerChannel = bytes * 8;
        AURenderCallbackStruct cb = {render, o};
        if (AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f) != noErr ||
            AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, sizeof cb) != noErr ||
            AudioUnitInitialize(unit) != noErr) {
            say("the output device refused %u ch, format %u, %u Hz", o->ch, o->fmt, o->rate);
            AudioComponentInstanceDispose(unit);
            unit = NULL;
            return -1;
        }
        unit_out = o, cur_channels = o->ch, cur_format = o->fmt, cur_rate = o->rate;
    }
    if (!unit_running && AudioOutputUnitStart(unit) == noErr) unit_running = 1;
    return unit_running ? 0 : -1;
}

static int dev_of(const Out *o) { return (int)(o - outs); }

/* Under mode_mu. The device whose stream sounds locally: the latest start among the playing LOCAL devices without a sink. */
static Out *local_winner(void) {
    Out *w = NULL;
    for (int i = 0; i < HV_SND_DEVICES; i++) {
        Out *o = &outs[i];
        if (o->d && o->stream_on && !o->sink && o->route == HV_AUDIO_LOCAL && (!w || o->started > w->started)) w = o;
    }
    return w;
}

/* Under mode_mu: make the threads and the unit match the streams, sinks and routes. Returns -1 if the unit refused the
   stream of `who`, the device that changed. */
static int reconcile(Out *who) {
    Out *w = local_winner();
    int rc = 0;
    for (int i = 0; i < HV_SND_DEVICES; i++) { /* the latest sink start in a group gets the PCM */
        Out *o = &outs[i];
        int gated = 0;
        for (int j = 0; j < HV_SND_DEVICES && o->sink && o->group; j++) {
            Out *p = &outs[j];
            if (p != o && p->d && p->stream_on && p->sink && p->group == o->group && p->started > o->started) gated = 1;
        }
        atomic_store(&o->gated, o->d && o->stream_on && gated);
    }
    if ((w ? dev_of(w) : -1) != last_local) {
        last_local = w ? dev_of(w) : -1;
        if (hv_audio_local_changed) hv_audio_local_changed(last_local);
    }
    if (unit && unit_out != w) dispose_unit(); /* its device lost the output, or stopped */
    for (int i = 0; i < HV_SND_DEVICES; i++) {
        Out *o = &outs[i];
        if (!o->d) continue;
        if (o->stream_on && o != w) {
            if (start_pace(o) != 0) rc = -1; /* a sink, a silent route or a local loser: the clock pulls it */
        } else {
            stop_pace(o);
        }
    }
    if (w) {
        int same = unit && unit_out == w && w->ch == cur_channels && w->fmt == cur_format && w->rate == cur_rate;
        if (!same || !unit_running) {
            if (start_unit(w) != 0) {
                if (w == who) rc = -1;
            } else if (hold_on) {
                held = AudioOutputUnitStop(unit) == noErr;
            }
        }
    }
    return rc;
}

static void log_state(const Out *who, const char *why) {
    const Out *w = local_winner();
    char list[160] = "";
    for (int i = 0; i < HV_SND_DEVICES; i++) {
        const Out *o = &outs[i];
        if (!o->d || !o->stream_on) continue;
        size_t n = strlen(list);
        snprintf(list + n, sizeof list - n, "%s%s %s", n ? ", " : "", hv_snd_dev_id(i),
                 o->sink ? (atomic_load(&o->gated) ? "silent, the sink is taken" : "to its sink") : o == w ? "on the phone" : o->route == HV_AUDIO_SILENT ? "silent" : "silent, the phone output is taken");
    }
    say("%s %s: %s", hv_snd_dev_id(dev_of(who)), why, list[0] ? list : "nothing plays");
}

static void open_capture(Out *o) {
    const char *cap = getenv("HV_SND_CAPTURE");
    if (!cap) return;
    int dev = dev_of(o);
    char path[1100], fmt[1110];
    if (dev == 0) snprintf(path, sizeof path, "%s", cap);
    else snprintf(path, sizeof path, "%s.%d", cap, dev);
    snprintf(fmt, sizeof fmt, "%s.fmt", path);
    FILE *f = fopen(fmt, "w");
    if (f) fprintf(f, "%u %u %u\n", o->ch, o->fmt, o->rate), fclose(f);
    if (o->capture_fd < 0) o->capture_fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0644);
}

static int start(void *opaque, unsigned channels, unsigned format, unsigned rate_hz) {
    Out *o = opaque;
    pthread_mutex_lock(&mode_mu);
    if (o->stream_on) stop_pace(o); /* a restart with new parameters */
    o->ch = channels, o->fmt = format, o->rate = rate_hz;
    open_capture(o);
    o->stream_on = 1, o->started = ++start_seq;
    int r = reconcile(o);
    log_state(o, "starts");
    pthread_mutex_unlock(&mode_mu);
    return r;
}

static void stop(void *opaque) {
    Out *o = opaque;
    pthread_mutex_lock(&mode_mu);
    int was_on = o->stream_on;
    o->stream_on = 0;
    stop_pace(o);
    reconcile(o);
    if (was_on) log_state(o, "stops");
    pthread_mutex_unlock(&mode_mu);
    if (hv_audio_stopped) hv_audio_stopped();
}

int hv_audio_playing(void) {
    if (unit_running) return 1;
    for (int i = 0; i < HV_SND_DEVICES; i++)
        if (outs[i].pace_on) return 1;
    return 0;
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

void hv_audio_set_route(int dev, HvAudioRoute route) {
    if (dev < 0 || dev >= HV_SND_DEVICES) return;
    pthread_mutex_lock(&mode_mu);
    Out *o = &outs[dev];
    if (o->route != route) {
        o->route = route;
        if (o->d && o->stream_on) {
            reconcile(o);
            log_state(o, route == HV_AUDIO_LOCAL ? "routed to the phone" : "routed to silence");
        }
    }
    pthread_mutex_unlock(&mode_mu);
}

void hv_audio_set_dev_sink(int dev, HvAudioSink sink, void *opaque) {
    if (dev < 0 || dev >= HV_SND_DEVICES) return;
    pthread_mutex_lock(&mode_mu);
    Out *o = &outs[dev];
    pthread_mutex_lock(&o->cb_mu); /* waits for a call in flight */
    o->sink = sink, o->sink_op = opaque;
    pthread_mutex_unlock(&o->cb_mu);
    if (o->d) reconcile(o);
    if (o->d && o->stream_on) log_state(o, sink ? "sink set" : "sink cleared");
    pthread_mutex_unlock(&mode_mu);
}

void hv_audio_set_group(int dev, int group) {
    if (dev < 0 || dev >= HV_SND_DEVICES) return;
    pthread_mutex_lock(&mode_mu);
    outs[dev].group = group;
    reconcile(&outs[dev]);
    pthread_mutex_unlock(&mode_mu);
}

void hv_audio_set_sink(HvAudioSink sink, void *opaque) { hv_audio_set_dev_sink(HV_SND_IPHONE, sink, opaque); }

int hv_audio_dev_mode(int dev) {
    if (dev < 0 || dev >= HV_SND_DEVICES) return 0;
    pthread_mutex_lock(&mode_mu);
    const Out *o = &outs[dev];
    int r = !o->stream_on ? 0 : o->sink ? (atomic_load(&o->gated) ? 0 : 2) : local_winner() == o ? 1 : 0;
    pthread_mutex_unlock(&mode_mu);
    return r;
}

uint64_t hv_audio_dev_frames(int dev) {
    return dev >= 0 && dev < HV_SND_DEVICES ? atomic_load(&outs[dev].frames) : 0;
}

void hv_audio_attach(HvVirtioSnd *d) {
    Out *o = &outs[d->dev];
    pthread_mutex_lock(&mode_mu);
    o->d = d, o->stream_on = 0;
    atomic_store(&o->frames, 0);
    pthread_mutex_unlock(&mode_mu);
    d->backend = (HvVirtioSndBackend){start, stop, o};
}

void hv_audio_detach(void) {
    pthread_mutex_lock(&mode_mu);
    for (int i = 0; i < HV_SND_DEVICES; i++) {
        outs[i].stream_on = 0;
        stop_pace(&outs[i]);
    }
    dispose_unit();
    for (int i = 0; i < HV_SND_DEVICES; i++) {
        if (outs[i].capture_fd >= 0) close(outs[i].capture_fd);
        outs[i].capture_fd = -1;
        outs[i].d = NULL;
    }
    start_seq = 0;
    last_local = -1;
    pthread_mutex_unlock(&mode_mu);
}
