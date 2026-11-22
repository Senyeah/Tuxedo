/* SPDX-License-Identifier: GPL-2.0-or-later */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "audio_mac.h"
#include "virtio_snd.h"

/* The host side of the guest's several sound devices: each plays at the real-time rate, only one local device sounds
   (the one that started last), the others run silent and keep their pace, a sink takes one device and leaves the rest,
   and every decision is logged. */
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
    if (got < want - tol || got > want + tol) {
        printf("  FAIL %s: %.1f, expected %.1f +- %.1f\n", what, got, want, tol);
        failures++;
    }
}

static HvMachine machine;
static HvVirtioSnd snd[HV_SND_DEVICES];
static _Atomic int producing[HV_SND_DEVICES];
static pthread_t producer_thread[HV_SND_DEVICES];

/* Device d's stream is a constant (d + 1) * 100, so a sample says which device it came from. */
static int16_t value_of(int d) { return (int16_t)((d + 1) * 100); }

static void *producer(void *arg) {
    int d = (int)(intptr_t)arg;
    HvVirtioSnd *s = &snd[d];
    while (atomic_load(&producing[d])) {
        uint64_t w = atomic_load(&s->written), c = atomic_load(&s->consumed);
        if (w - c < HV_VSND_RING / 2) {
            uint64_t end = w + HV_VSND_RING / 4;
            int16_t v = value_of(d);
            for (uint64_t at = w; at < end; at += 2) memcpy(&s->ring[at % HV_VSND_RING], &v, 2);
            atomic_store_explicit(&s->written, end, memory_order_release);
        }
        usleep(2000);
    }
    return NULL;
}

static void begin(int d) {
    snd[d].running = 1;
    atomic_store(&producing[d], 1);
    pthread_create(&producer_thread[d], NULL, producer, (void *)(intptr_t)d);
    check("stream starts", (uint64_t)snd[d].backend.start(snd[d].backend.opaque, 2, HV_VSND_FMT_S16, 48000), 0);
}
static void end(int d) {
    snd[d].backend.stop(snd[d].backend.opaque);
    atomic_store(&producing[d], 0);
    pthread_join(producer_thread[d], NULL);
    snd[d].running = 0;
}

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static char lines[64][240];
static int nlines;
static void on_log(const char *line) {
    pthread_mutex_lock(&mu);
    if (nlines < 64) snprintf(lines[nlines++], sizeof lines[0], "%s", line);
    pthread_mutex_unlock(&mu);
}
static int log_has(const char *what) {
    pthread_mutex_lock(&mu);
    int found = 0;
    for (int i = 0; i < nlines; i++) found |= strstr(lines[i], what) != NULL;
    pthread_mutex_unlock(&mu);
    return found;
}
static void log_clear(void) {
    pthread_mutex_lock(&mu);
    nlines = 0;
    pthread_mutex_unlock(&mu);
}

static _Atomic uint64_t sink_frames, sink_wrong;
static _Atomic unsigned sink_expect;
static void on_pcm(void *o, const int16_t *frames, unsigned n, unsigned ch, unsigned rate) {
    (void)o, (void)rate;
    atomic_fetch_add(&sink_frames, n);
    for (unsigned i = 0; i < n * ch; i++)
        if (frames[i] != (int16_t)atomic_load(&sink_expect)) atomic_fetch_add(&sink_wrong, 1);
}

static _Atomic uint64_t sink3_frames, sink3_wrong;
static void on_pcm3(void *o, const int16_t *frames, unsigned n, unsigned ch, unsigned rate) {
    (void)o, (void)rate;
    atomic_fetch_add(&sink3_frames, n);
    for (unsigned i = 0; i < n * ch; i++)
        if (frames[i] != value_of(HV_SND_IPAD_DISPLAY)) atomic_fetch_add(&sink3_wrong, 1);
}

static _Atomic int local_dev = -2;
static _Atomic int local_changes;
static void on_local(int dev) {
    atomic_store(&local_dev, dev);
    atomic_fetch_add(&local_changes, 1);
}

static double now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

/* Frames taken from device d in the next `secs` seconds, per second. */
static double rate_of(int d, double secs) {
    uint64_t f0 = hv_audio_dev_frames(d);
    double t0 = now();
    usleep((useconds_t)(secs * 1e6));
    return (double)(hv_audio_dev_frames(d) - f0) / (now() - t0);
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    alarm(90);
    char dir[] = "/tmp/hv-audio-route-XXXXXX";
    if (!mkdtemp(dir)) return 1;
    char cap[300];
    snprintf(cap, sizeof cap, "%s/cap", dir);
    setenv("HV_SND_CAPTURE", cap, 1);
    hv_audio_log = on_log;
    hv_audio_local_changed = on_local;
    for (int d = 0; d < HV_SND_DEVICES; d++) {
        snd[d].vio.m = &machine;
        snd[d].dev = d;
        snd[d].ring = calloc(1, HV_VSND_RING);
        hv_audio_attach(&snd[d]);
    }

    check("the iPhone device is local at first", hv_audio_dev_mode(HV_SND_IPHONE), 0); /* no stream yet */
    begin(HV_SND_IPHONE);
    usleep(300000);
    check("the local hook names the iPhone device", (uint64_t)atomic_load(&local_dev), HV_SND_IPHONE);
    check("one local stream sounds on the phone", hv_audio_dev_mode(HV_SND_IPHONE), 1);
    check_near("and plays at the real-time rate", rate_of(HV_SND_IPHONE, 1.0), 48000, 48000 * 0.06);
    check("the log says it starts on the phone", log_has("iphone starts: iphone on the phone"), 1);

    /* the iPad device is silent until routed: it plays at its rate and does not touch the speaker */
    begin(HV_SND_IPAD);
    usleep(300000);
    check("a silent device does not take the phone", hv_audio_dev_mode(HV_SND_IPAD), 0);
    check("the iPhone device keeps the phone", hv_audio_dev_mode(HV_SND_IPHONE), 1);
    check_near("the silent device keeps the real-time rate", rate_of(HV_SND_IPAD, 1.0), 48000, 48000 * 0.06);
    check("the log says it runs silent", log_has("ipad silent"), 1);

    /* a second local device: the latest start sounds, the other runs silent and keeps its pace */
    hv_audio_set_route(HV_SND_IPHONE_DISPLAY, HV_AUDIO_LOCAL);
    log_clear();
    begin(HV_SND_IPHONE_DISPLAY);
    usleep(400000);
    check("the latest local start sounds", hv_audio_dev_mode(HV_SND_IPHONE_DISPLAY), 1);
    check("the local hook names the new device", (uint64_t)atomic_load(&local_dev), HV_SND_IPHONE_DISPLAY);
    check("the earlier local device goes silent", hv_audio_dev_mode(HV_SND_IPHONE), 0);
    check("the log says the phone output is taken", log_has("iphone silent, the phone output is taken"), 1);
    check("and who sounds", log_has("iphone-display on the phone"), 1);
    check_near("the silenced device still runs at the real-time rate", rate_of(HV_SND_IPHONE, 1.0), 48000, 48000 * 0.06);
    check_near("the sounding one too", rate_of(HV_SND_IPHONE_DISPLAY, 1.0), 48000, 48000 * 0.06);
    check_near("and the silent one", rate_of(HV_SND_IPAD, 1.0), 48000, 48000 * 0.06);

    /* it stops: the other local device sounds again */
    log_clear();
    end(HV_SND_IPHONE_DISPLAY);
    usleep(300000);
    check("the iPhone device sounds again", hv_audio_dev_mode(HV_SND_IPHONE), 1);
    check("the stopped device is silent", hv_audio_dev_mode(HV_SND_IPHONE_DISPLAY), 0);
    check("the log has the stop", log_has("iphone-display stops: iphone on the phone"), 1);
    uint64_t stopped_at = hv_audio_dev_frames(HV_SND_IPHONE_DISPLAY);
    usleep(200000);
    check("a stopped device is not pulled", hv_audio_dev_frames(HV_SND_IPHONE_DISPLAY), stopped_at);

    /* a route change while it plays */
    log_clear();
    hv_audio_set_route(HV_SND_IPHONE, HV_AUDIO_SILENT);
    usleep(200000);
    check("a silent route takes the phone away", hv_audio_dev_mode(HV_SND_IPHONE), 0);
    check("the log says so", log_has("iphone routed to silence"), 1);
    check_near("and the stream keeps its pace", rate_of(HV_SND_IPHONE, 1.0), 48000, 48000 * 0.06);
    hv_audio_set_route(HV_SND_IPHONE, HV_AUDIO_LOCAL);
    usleep(200000);
    check("a local route gets it back", hv_audio_dev_mode(HV_SND_IPHONE), 1);

    /* a sink takes one device only, and has that device's samples */
    sink_frames = sink_wrong = 0;
    atomic_store(&sink_expect, (unsigned)(uint16_t)value_of(HV_SND_IPAD));
    hv_audio_set_dev_sink(HV_SND_IPAD, on_pcm, NULL);
    usleep(1000000);
    check("the sink device is in sink mode", hv_audio_dev_mode(HV_SND_IPAD), 2);
    check("the iPhone device keeps the phone", hv_audio_dev_mode(HV_SND_IPHONE), 1);
    check_near("the sink gets the real-time rate", (double)atomic_load(&sink_frames), 48000, 48000 * 0.08);
    check("the sink gets only its own device's samples", atomic_load(&sink_wrong), 0);
    check("the log says to its sink", log_has("ipad to its sink"), 1);

    /* a sink on a device that wants the phone: the sink wins, the phone goes to the other */
    hv_audio_set_dev_sink(HV_SND_IPAD, NULL, NULL);
    sink_frames = sink_wrong = 0;
    atomic_store(&sink_expect, (unsigned)(uint16_t)value_of(HV_SND_IPHONE));
    hv_audio_set_dev_sink(HV_SND_IPHONE, on_pcm, NULL);
    usleep(500000);
    check("a local device with a sink does not use the phone", hv_audio_dev_mode(HV_SND_IPHONE), 2);
    check("the cleared sink device is silent", hv_audio_dev_mode(HV_SND_IPAD), 0);
    check("the sink has the iPhone device's samples", atomic_load(&sink_frames) > 15000 && atomic_load(&sink_wrong) == 0, 1);
    hv_audio_set_dev_sink(HV_SND_IPHONE, NULL, NULL);
    usleep(300000);
    check("a cleared sink gives the phone back", hv_audio_dev_mode(HV_SND_IPHONE), 1);

    /* two sinks that share a destination (the iPad and the iPad display on one link): the later start gets the PCM */
    atomic_store(&sink_expect, (unsigned)(uint16_t)value_of(HV_SND_IPAD));
    hv_audio_set_group(HV_SND_IPAD, 1);
    hv_audio_set_group(HV_SND_IPAD_DISPLAY, 1);
    sink_frames = sink_wrong = sink3_frames = sink3_wrong = 0;
    hv_audio_set_dev_sink(HV_SND_IPAD, on_pcm, NULL);
    hv_audio_set_dev_sink(HV_SND_IPAD_DISPLAY, on_pcm3, NULL);
    usleep(500000);
    check("the iPad sink gets the PCM while it is alone", hv_audio_dev_mode(HV_SND_IPAD), 2);
    check("and has its own samples", atomic_load(&sink_frames) > 15000 && atomic_load(&sink_wrong) == 0, 1);
    log_clear();
    begin(HV_SND_IPAD_DISPLAY);
    usleep(500000);
    check("the later start gets the sink", hv_audio_dev_mode(HV_SND_IPAD_DISPLAY), 2);
    check("the earlier sink is gated", hv_audio_dev_mode(HV_SND_IPAD), 0);
    check("the log says the sink is taken", log_has("ipad silent, the sink is taken"), 1);
    uint64_t seen = atomic_load(&sink_frames);
    usleep(300000);
    check("the gated sink gets no PCM", atomic_load(&sink_frames), seen);
    check_near("the winner's sink gets the real-time rate", (double)atomic_load(&sink3_frames), 0.8 * 48000, 0.8 * 48000 * 0.1);
    check("and has its own samples", atomic_load(&sink3_wrong), 0);
    check_near("the gated device still runs at its pace", rate_of(HV_SND_IPAD, 1.0), 48000, 48000 * 0.06);
    end(HV_SND_IPAD_DISPLAY);
    usleep(300000);
    check("when the later one stops the earlier sink gets the PCM again", hv_audio_dev_mode(HV_SND_IPAD), 2);
    hv_audio_set_dev_sink(HV_SND_IPAD, NULL, NULL);
    hv_audio_set_dev_sink(HV_SND_IPAD_DISPLAY, NULL, NULL);
    hv_audio_set_group(HV_SND_IPAD, 0);
    hv_audio_set_group(HV_SND_IPAD_DISPLAY, 0);

    /* the capture files hold what each device had taken */
    struct stat st;
    char path[320];
    snprintf(path, sizeof path, "%s/cap", dir);
    check("the capture of device 0 has the played bytes", stat(path, &st) == 0 && st.st_size > 48000 * 4, 1);
    snprintf(path, sizeof path, "%s/cap.1", dir);
    check("the capture of device 1 has the played bytes", stat(path, &st) == 0 && st.st_size > 48000 * 4, 1);
    snprintf(path, sizeof path, "%s/cap.2", dir);
    check("the capture of device 2 has the played bytes", stat(path, &st) == 0 && st.st_size > 48000 * 2, 1);
    snprintf(path, sizeof path, "%s/cap.3", dir);
    check("device 3 played too, so it has a capture", stat(path, &st) == 0 && st.st_size > 48000 * 2, 1);

    check("playing is reported while any stream runs", (uint64_t)hv_audio_playing(), 1);
    end(HV_SND_IPAD);
    end(HV_SND_IPHONE);
    usleep(200000);
    check("and not when all have stopped", (uint64_t)hv_audio_playing(), 0);
    hv_audio_detach();
    for (int d = 0; d < HV_SND_DEVICES; d++) free(snd[d].ring);
    char cmd[400];
    snprintf(cmd, sizeof cmd, "rm -rf %s", dir);
    (void)!system(cmd);
    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}
