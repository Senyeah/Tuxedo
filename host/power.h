/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_POWER_H
#define TUXVM_POWER_H

#include <stddef.h>

/* The host's request to turn Linux off (docs/guest-shutdown.md). Any thread may call these.
   GET /.tux/power?since=N (long poll, 120 s): "off 0" or "off 1", for tux-power in the guest.
   POST /.tux/power: the helper's stage, one word of hv_power_stage_name. */

typedef enum { HV_POWER_NONE, HV_POWER_KEY, HV_POWER_CHORD, HV_POWER_BURST, HV_POWER_LAST } HvPowerAct;
typedef enum { HV_POWER_IDLE, HV_POWER_ASKED, HV_POWER_LOGOUT, HV_POWER_STOPPING, HV_POWER_FORCED } HvPowerStage;

/* Milliseconds of running time (a paused machine does not count). */
#define HV_POWER_ANSWER_MS 5000 /* a helper that waits for news answers by then */
#define HV_POWER_HELPER_MS 45000 /* and a helper that answered has the machine off by then */
#define HV_POWER_STEP_MS 5000   /* after a key, for a guest with no helper */
#define HV_POWER_STOP_MS 16000  /* after Ctrl-Alt-Del: systemd stops its units */

void hv_power_reset(void);   /* a new machine */
int hv_power_request(void);  /* 1 for the first request of this machine */
int hv_power_requested(void);
/* ms of running time passed: what to press now. */
HvPowerAct hv_power_tick(int ms);
HvPowerStage hv_power_stage(void);

/* The helper's side. Returns whether the request stands. */
int hv_power_wait(unsigned long since, int timeout_ms, unsigned long *seq);
int hv_power_guest_post(const char *text, size_t len); /* 0, or -1 for an unknown word */
#endif
