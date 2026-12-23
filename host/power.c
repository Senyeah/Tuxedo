/* SPDX-License-Identifier: GPL-2.0-or-later */
/* The policy behind the app's Shut Down (power.h). A guest with tux-power is asked over the share server. Any other
   guest gets the power key, twice: a desktop takes the first for a prompt, and the second reaches logind when the desktop
   has ended. Then comes Ctrl-Alt-Del, which systemd obeys whatever a desktop or an inhibitor says, then once its
   forced form, and last the kernel's own restart after a remount read only. A helper that failed goes to that last step. */
#include "power.h"

#include <pthread.h>
#include <string.h>
#include <time.h>

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cond = PTHREAD_COND_INITIALIZER;
static unsigned long seq = 1; /* since=0 answers at once */
static int requested, waiters, step;
static HvPowerStage stage;
static long left; /* running time until the next press */

void hv_power_reset(void) {
    pthread_mutex_lock(&mu);
    requested = step = 0;
    stage = HV_POWER_IDLE;
    left = 0;
    seq++;
    pthread_cond_broadcast(&cond);
    pthread_mutex_unlock(&mu);
}

int hv_power_request(void) {
    pthread_mutex_lock(&mu);
    int first = !requested;
    if (first) {
        requested = 1;
        left = waiters > 0 ? HV_POWER_ANSWER_MS : 0; /* no key for a guest that listens: Plasma would open its prompt */
        seq++;
        pthread_cond_broadcast(&cond);
    }
    pthread_mutex_unlock(&mu);
    return first;
}

int hv_power_requested(void) {
    pthread_mutex_lock(&mu);
    int on = requested;
    pthread_mutex_unlock(&mu);
    return on;
}

HvPowerStage hv_power_stage(void) {
    pthread_mutex_lock(&mu);
    HvPowerStage s = stage;
    pthread_mutex_unlock(&mu);
    return s;
}

HvPowerAct hv_power_tick(int ms) {
    HvPowerAct act = HV_POWER_NONE;
    pthread_mutex_lock(&mu);
    if (requested && (left -= ms) <= 0) {
        static const HvPowerAct plan[] = {HV_POWER_KEY, HV_POWER_KEY, HV_POWER_CHORD, HV_POWER_BURST, HV_POWER_LAST};
        act = plan[step];
        left = act == HV_POWER_KEY ? HV_POWER_STEP_MS : HV_POWER_STOP_MS;
        if (step < 4) step++;
    }
    pthread_mutex_unlock(&mu);
    return act;
}

int hv_power_wait(unsigned long since, int timeout_ms, unsigned long *now) {
    struct timespec end;
    clock_gettime(CLOCK_REALTIME, &end);
    end.tv_sec += timeout_ms / 1000;
    pthread_mutex_lock(&mu);
    waiters++;
    while (seq == since && pthread_cond_timedwait(&cond, &mu, &end) == 0) {}
    waiters--;
    *now = seq;
    int on = requested;
    pthread_mutex_unlock(&mu);
    return on;
}

int hv_power_guest_post(const char *text, size_t len) {
    static const char *const names[] = {NULL, "asked", "logout", "stopping", "forced"};
    while (len && (text[len - 1] == '\n' || text[len - 1] == ' ')) len--;
    for (int i = HV_POWER_ASKED; i <= HV_POWER_FORCED; i++) {
        if (strlen(names[i]) != len || memcmp(names[i], text, len) != 0) continue;
        pthread_mutex_lock(&mu);
        if (requested && (int)stage < i) {
            if (stage == HV_POWER_IDLE) left = HV_POWER_HELPER_MS, step = 4;
            stage = (HvPowerStage)i;
        }
        pthread_mutex_unlock(&mu);
        return 0;
    }
    return -1;
}
