/* SPDX-License-Identifier: GPL-2.0-or-later */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "sound.h"

/* The sound state the host and the guest's helper agree on: the cards the host plugs, what the helper reports, and the
   wished default sink. */
static int checks, failures;
static void check(const char *what, long got, long want) {
    checks++;
    if (got != want) {
        printf("  FAIL %s: %ld, expected %ld\n", what, got, want);
        failures++;
    }
}

static int hooks;
static void on_hook(void *user) { (*(int *)user)++; }

static char *text(unsigned long *seq) {
    char *t = hv_sound_guest_text(seq);
    if (!t) exit(1);
    return t;
}

static void *plug_later(void *arg) {
    (void)arg;
    usleep(80000);
    hv_sound_set_present(HV_SND_IPAD, 1);
    return NULL;
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    alarm(30);
    hv_sound_test_reset();
    hv_sound_set_hook(on_hook, &hooks);
    HvSoundView v;
    hv_sound_get(&v);
    check("only the iPhone card is plugged at first", v.present[0] == 1 && !v.present[1] && !v.present[2] && !v.present[3], 1);
    check("no helper, no guest sinks, no default", v.helper == 0 && v.guest_default == -1 && v.want_default == -1, 1);

    hv_sound_set_slot(0, 8);
    hv_sound_set_slot(1, 24);
    char *t = text(NULL);
    check("the guest text lists every card with its slot", strstr(t, "dev iphone slot=8 present=1 title=iPhone\n") != NULL &&
          strstr(t, "dev ipad slot=24 present=0 title=iPad\n") != NULL && strstr(t, "dev iphone-display slot=0 present=0 title=iPhone display\n") != NULL &&
          strstr(t, "dev ipad-display slot=0 present=0 title=iPad display\n") != NULL, 1);
    check("no default line without a wish", strstr(t, "default ") == NULL, 1);
    free(t);

    /* plugging: news for the guest and the hook */
    unsigned long seq0;
    free(text(&seq0));
    hv_sound_set_present(HV_SND_IPAD, 1);
    unsigned long seq1;
    t = text(&seq1);
    check("a plug is news for the guest", seq1 > seq0, 1);
    check("and shown as present", strstr(t, "dev ipad slot=24 present=1") != NULL, 1);
    check("and fires the hook once", hooks, 1);
    free(t);
    hv_sound_set_present(HV_SND_IPAD, 1);
    check("a plug that changes nothing is no news", hooks == 1, 1);
    hv_sound_set_present(HV_SND_IPHONE, 0);
    hv_sound_get(&v);
    check("the iPhone card cannot be unplugged", v.present[0], 1);
    hv_sound_set_present(9, 1);
    hv_sound_set_present(-1, 1);

    /* a wait returns at once for an old count and after a change for the current one */
    check("wait with an old since returns at once", hv_sound_wait(seq0, 5000) == seq1, 1);
    pthread_t th;
    hv_sound_set_present(HV_SND_IPAD, 0);
    unsigned long cur;
    free(text(&cur));
    pthread_create(&th, NULL, plug_later, NULL);
    struct timespec a, b;
    clock_gettime(CLOCK_MONOTONIC, &a);
    unsigned long got = hv_sound_wait(cur, 5000);
    clock_gettime(CLOCK_MONOTONIC, &b);
    pthread_join(th, NULL);
    double ms = (double)(b.tv_sec - a.tv_sec) * 1000 + (double)(b.tv_nsec - a.tv_nsec) / 1e6;
    check("wait wakes on a plug", got > cur, 1);
    check("and soon, not at the timeout", ms < 2000, 1);
    clock_gettime(CLOCK_MONOTONIC, &a);
    hv_sound_wait(got, 150);
    clock_gettime(CLOCK_MONOTONIC, &b);
    ms = (double)(b.tv_sec - a.tv_sec) * 1000 + (double)(b.tv_nsec - a.tv_nsec) / 1e6;
    check("wait with the current count times out", ms >= 120 && ms < 1500, 1);
    check("a since above the count returns at once", hv_sound_wait(got + 1000, 5000) == got, 1);

    /* the helper's reports */
    int h0 = hooks;
    check("a report with no known line is refused", hv_sound_guest_post("hello\n", 6), -1);
    check("an empty report is refused", hv_sound_guest_post("", 0), -1);
    check("no body is refused", hv_sound_guest_post(NULL, 0), -1);
    char big[3000];
    memset(big, 'x', sizeof big);
    check("a report over 2 KB is refused", hv_sound_guest_post(big, sizeof big), -1);
    check("refused reports change nothing", hooks, h0);
    const char *r1 = "sink iphone\nsink ipad\nsink bogus\ndefault ipad\n";
    check("a report is accepted", hv_sound_guest_post(r1, strlen(r1)), 0);
    hv_sound_get(&v);
    check("the guest has the iPhone and iPad sinks, not a bogus one", v.guest_has[0] && v.guest_has[1] && !v.guest_has[2] && !v.guest_has[3], 1);
    check("the guest's default is the iPad", v.guest_default, HV_SND_IPAD);
    check("a helper has reported", v.helper, 1);
    check("the report fires the hook", hooks, h0 + 1);
    check("the same report again is no news", (hv_sound_guest_post(r1, strlen(r1)), hooks), h0 + 1);
    const char *r2 = "sink iphone\r\nsink ipad\r\ndefault none\r\n";
    hv_sound_guest_post(r2, strlen(r2));
    hv_sound_get(&v);
    check("default none is no card of ours, and CRLF is fine", v.guest_default, -1);
    check("and it is news", hooks, h0 + 2);

    /* the wished default */
    hv_sound_want_default(HV_SND_IPAD);
    hv_sound_get(&v);
    check("a wish is kept", v.want_default, HV_SND_IPAD);
    t = text(NULL);
    check("and told to the guest", strstr(t, "default ipad\n") != NULL, 1);
    free(t);
    hv_sound_guest_post("sink iphone\nsink ipad\ndefault iphone\n", 37);
    hv_sound_get(&v);
    check("a report of another default leaves the wish", v.want_default, HV_SND_IPAD);
    hv_sound_guest_post("sink iphone\nsink ipad\ndefault ipad\n", 36);
    hv_sound_get(&v);
    check("a report that matches the wish ends it", v.want_default, -1);
    t = text(NULL);
    check("and the guest is told no more", strstr(t, "default ") == NULL, 1);
    free(t);
    hv_sound_want_default(HV_SND_IPAD);
    hv_sound_get(&v);
    check("a wish for what is the default already is dropped", v.want_default, -1);
    hv_sound_want_default(HV_SND_IPHONE_DISPLAY);
    hv_sound_get(&v);
    check("a wish for a card that is not plugged is dropped", v.want_default, -1);
    hv_sound_set_present(HV_SND_IPHONE_DISPLAY, 1);
    hv_sound_want_default(HV_SND_IPHONE_DISPLAY);
    hv_sound_get(&v);
    check("a wish for a plugged card is kept", v.want_default, HV_SND_IPHONE_DISPLAY);
    hv_sound_set_present(HV_SND_IPHONE_DISPLAY, 0);
    hv_sound_get(&v);
    check("unplugging the card drops the wish", v.want_default, -1);
    hv_sound_want_default(-1);
    hv_sound_want_default(77);

    /* a new machine forgets the guest, keeps the plugs */
    hv_sound_reset();
    hv_sound_get(&v);
    check("a new machine: no helper, no sinks, no default", v.helper == 0 && !v.guest_has[0] && !v.guest_has[1] && v.guest_default == -1, 1);
    check("a new machine keeps the plugged card", v.present[1], 1);
    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}
