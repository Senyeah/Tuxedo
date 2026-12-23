/* SPDX-License-Identifier: GPL-2.0-or-later */
/* The app's Shut Down (host/power.c): a guest whose helper waits gets no key; any other guest gets the key twice, then
   Ctrl-Alt-Del, then its forced form once, then the kernel's restart; a helper that goes quiet loses its turn. */
#include "power.h"

#include <pthread.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static int failed;
static void check(const char *what, long got, long want) {
    if (got == want) return;
    fprintf(stderr, "FAIL %s: got %ld, want %ld\n", what, got, want);
    failed = 1;
}

/* Runs ms in steps of 500; the presses as letters, and the time of the last one. */
static char pressed[32];
static int last_at;
static void run(int ms) {
    size_t n = 0;
    last_at = -1;
    for (int t = 0; t < ms; t += 500) {
        HvPowerAct a = hv_power_tick(500);
        if (a != HV_POWER_NONE) pressed[n++] = a == HV_POWER_KEY ? 'k' : a == HV_POWER_CHORD ? 'c' : a == HV_POWER_BURST ? 'f' : 'l', last_at = t + 500;
    }
    pressed[n] = 0;
}

static int post(const char *s) { return hv_power_guest_post(s, strlen(s)); }

static _Atomic int answered;
static void *helper(void *arg) {
    unsigned long seq = *(unsigned long *)arg, now;
    answered = hv_power_wait(seq, 5000, &now) ? 1 : -1;
    return NULL;
}

int main(void) {
    unsigned long seq;
    hv_power_reset();
    run(60000);
    check("nothing without a request", (long)strlen(pressed), 0);
    check("the first read answers at once", hv_power_wait(0, 5000, &seq), 0);
    check("a word before the request does not count", post("asked"), 0);
    check("no stage before the request", hv_power_stage(), HV_POWER_IDLE);

    check("first request", hv_power_request(), 1);
    check("second request", hv_power_request(), 0);
    run(500);
    check("no helper: the key at once", strcmp(pressed, "k"), 0);
    run(10000);
    check("then the key again and Ctrl-Alt-Del", strcmp(pressed, "kc"), 0);
    check("Ctrl-Alt-Del at 10 s", last_at, 10000);
    run(48000);
    check("then the forced form once and the last step", strcmp(pressed, "fll"), 0);

    hv_power_reset();
    check("a new machine has no request", hv_power_requested(), 0);
    hv_power_wait(0, 0, &seq);
    pthread_t t;
    pthread_create(&t, NULL, helper, &seq);
    usleep(200000);
    hv_power_request();
    pthread_join(t, NULL);
    check("the helper hears the request", answered, 1);
    run(4500);
    check("no key while the helper has its time", (long)strlen(pressed), 0);
    check("asked", post("asked\n"), 0);
    run(44500);
    check("no key while the helper works", (long)strlen(pressed), 0);
    check("stopping", post("stopping"), 0);
    check("the stage", hv_power_stage(), HV_POWER_STOPPING);
    post("asked");
    check("the stage does not go back", hv_power_stage(), HV_POWER_STOPPING);
    run(1000);
    check("a helper that did not finish: the last step", strcmp(pressed, "l"), 0);

    hv_power_reset();
    hv_power_wait(0, 0, &seq);
    pthread_create(&t, NULL, helper, &seq);
    usleep(200000);
    hv_power_request();
    pthread_join(t, NULL);
    run(5000);
    check("a helper with no answer: the key after 5 s", last_at, HV_POWER_ANSWER_MS);

    hv_power_reset();
    hv_power_request();
    run(500);
    post("asked"); /* a helper that came up during the boot */
    run(44000);
    check("a late helper stops the keys", (long)strlen(pressed), 0);

    check("an unknown word is refused", post("reboot"), -1);
    check("an empty body is refused", post(""), -1);
    printf("%s\n", failed ? "test_power: FAILED" : "test_power: ok");
    return failed;
}
