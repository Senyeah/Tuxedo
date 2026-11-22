/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "sound.h"

#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define POST_MAX 2048

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cond = PTHREAD_COND_INITIALIZER;
static unsigned long seq = 1, report_seq; /* seq: since=0 answers at once */
static int present[HV_SND_DEVICES] = {1};
static int slot[HV_SND_DEVICES];
static int guest_has[HV_SND_DEVICES];
static int guest_default = -1, want_default = -1, helper;
static void (*hook)(void *);
static void *hook_user;

static void fire(void) {
    pthread_mutex_lock(&mu);
    void (*h)(void *) = hook;
    void *u = hook_user;
    pthread_mutex_unlock(&mu);
    if (h) h(u);
}

static void bump_locked(void) {
    seq++;
    pthread_cond_broadcast(&cond);
}

void hv_sound_set_present(int dev, int on) {
    if (dev <= 0 || dev >= HV_SND_DEVICES) return;
    on = on != 0;
    pthread_mutex_lock(&mu);
    int changed = present[dev] != on;
    if (changed) {
        present[dev] = on;
        if (!on && want_default == dev) want_default = -1;
        bump_locked();
        report_seq++;
    }
    pthread_mutex_unlock(&mu);
    if (changed) fire();
}

void hv_sound_set_slot(int dev, int s) {
    if (dev < 0 || dev >= HV_SND_DEVICES) return;
    pthread_mutex_lock(&mu);
    if (slot[dev] != s) slot[dev] = s, bump_locked();
    pthread_mutex_unlock(&mu);
}

void hv_sound_want_default(int dev) {
    if (dev < -1 || dev >= HV_SND_DEVICES) return;
    pthread_mutex_lock(&mu);
    if (dev >= 0 && (!present[dev] || guest_default == dev)) dev = -1; /* no card, or already the default */
    int changed = want_default != dev;
    want_default = dev;
    if (changed) bump_locked();
    pthread_mutex_unlock(&mu);
}

void hv_sound_get(HvSoundView *v) {
    pthread_mutex_lock(&mu);
    memcpy(v->present, present, sizeof present);
    memcpy(v->slot, slot, sizeof slot);
    memcpy(v->guest_has, guest_has, sizeof guest_has);
    v->guest_default = guest_default, v->want_default = want_default, v->helper = helper;
    v->seq = seq, v->report_seq = report_seq;
    pthread_mutex_unlock(&mu);
}

unsigned long hv_sound_wait(unsigned long since, int ms) {
    struct timespec end;
    clock_gettime(CLOCK_REALTIME, &end);
    end.tv_sec += ms / 1000, end.tv_nsec += (long)(ms % 1000) * 1000000;
    if (end.tv_nsec >= 1000000000) end.tv_sec++, end.tv_nsec -= 1000000000;
    pthread_mutex_lock(&mu);
    while (seq == since && pthread_cond_timedwait(&cond, &mu, &end) != ETIMEDOUT) {}
    unsigned long s = seq;
    pthread_mutex_unlock(&mu);
    return s;
}

char *hv_sound_guest_text(unsigned long *out_seq) {
    char *t = malloc(160 * HV_SND_DEVICES + 64);
    if (!t) return NULL;
    pthread_mutex_lock(&mu);
    size_t n = 0;
    t[0] = 0;
    for (int i = 0; i < HV_SND_DEVICES; i++)
        n += (size_t)sprintf(t + n, "dev %s slot=%d present=%d title=%s\n", hv_snd_dev_id(i), slot[i], present[i], hv_snd_dev_title(i));
    if (want_default >= 0) n += (size_t)sprintf(t + n, "default %s\n", hv_snd_dev_id(want_default));
    if (out_seq) *out_seq = seq;
    pthread_mutex_unlock(&mu);
    return t;
}

int hv_sound_guest_post(const char *body, size_t len) {
    if (!body || len > POST_MAX) return errno = EINVAL, -1;
    int has[HV_SND_DEVICES] = {0}, def = -1, lines = 0;
    char buf[POST_MAX + 1];
    memcpy(buf, body, len);
    buf[len] = 0;
    for (char *save, *line = strtok_r(buf, "\n", &save); line; line = strtok_r(NULL, "\n", &save)) {
        char *sp = strchr(line, ' ');
        if (!sp) continue;
        *sp++ = 0;
        while (*sp == ' ') sp++;
        size_t n = strlen(sp);
        while (n && (sp[n - 1] == '\r' || sp[n - 1] == ' ')) sp[--n] = 0;
        if (!strcmp(line, "sink")) {
            int d = hv_snd_dev_by_id(sp);
            if (d >= 0) has[d] = 1;
            lines++;
        } else if (!strcmp(line, "default")) {
            def = hv_snd_dev_by_id(sp); /* "none" and anything unknown: not one of ours */
            lines++;
        }
    }
    if (!lines) return errno = EINVAL, -1;
    pthread_mutex_lock(&mu);
    int changed = !helper || def != guest_default || memcmp(has, guest_has, sizeof has);
    helper = 1;
    memcpy(guest_has, has, sizeof has);
    guest_default = def;
    if (want_default >= 0 && (want_default == def || !present[want_default])) want_default = -1, bump_locked();
    if (changed) report_seq++;
    pthread_mutex_unlock(&mu);
    if (changed) fire();
    return 0;
}

void hv_sound_set_hook(void (*h)(void *user), void *user) {
    pthread_mutex_lock(&mu);
    hook = h, hook_user = user;
    pthread_mutex_unlock(&mu);
}

void hv_sound_reset(void) {
    pthread_mutex_lock(&mu);
    memset(guest_has, 0, sizeof guest_has);
    guest_default = -1, helper = 0;
    bump_locked();
    report_seq++;
    pthread_mutex_unlock(&mu);
    fire(); /* the app forgets what the last machine's helper said */
}

void hv_sound_test_reset(void) {
    pthread_mutex_lock(&mu);
    memset(present, 0, sizeof present);
    present[0] = 1;
    memset(slot, 0, sizeof slot);
    memset(guest_has, 0, sizeof guest_has);
    guest_default = want_default = -1, helper = 0;
    seq = 1, report_seq = 0;
    hook = NULL, hook_user = NULL;
    pthread_cond_broadcast(&cond);
    pthread_mutex_unlock(&mu);
}
