/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_SOUND_H
#define TUXVM_SOUND_H

#include <stddef.h>

#include "virtio_snd.h"

/* The guest's sound devices as the host and the guest's helper (tux-sound) agree on them: which cards are plugged,
   the guest's default sink, and the host's wish for it. Any thread may call these. The wire format is in sound.c.
   GET /.tux/sound?since=N (long poll, 120 s): the cards and the wished default.
   POST /.tux/sound: what the helper sees (its sinks and its default). */

typedef struct HvSoundView {
    int present[HV_SND_DEVICES];   /* the host plugged the card */
    int slot[HV_SND_DEVICES];      /* its PCI slot, 0 while unknown */
    int guest_has[HV_SND_DEVICES]; /* the helper's last report lists a sink for it */
    int guest_default;             /* HV_SND_*, or -1: the guest's default sink is none of ours, or not known */
    int want_default;              /* the host asks for this one as default (HV_SND_*), or -1 */
    int helper;                    /* a helper has reported since the machine started */
    unsigned long seq, report_seq; /* news for the guest; reports from it */
} HvSoundView;

/* Plug or unplug a card in the state the guest is told. The iPhone card cannot be unplugged. */
void hv_sound_set_present(int dev, int on);
void hv_sound_set_slot(int dev, int slot);
/* Ask the guest to make dev its default sink. -1 withdraws the wish. Kept until the guest reports it, or the card goes. */
void hv_sound_want_default(int dev);
void hv_sound_get(HvSoundView *v);
/* Waits up to ms for the guest-facing count to pass since (at once for a since above it: a server that started again). */
unsigned long hv_sound_wait(unsigned long since, int ms);
/* GET body, malloc'd: "dev ID slot=S present=P" per card, then "default ID" when the host wishes one. *seq: the count. */
char *hv_sound_guest_text(unsigned long *seq);
/* POST body: "sink ID" for each card the guest has, "default ID" or "default none". 0, or -1 (EINVAL) for a body
   that has none of these lines or is too long. A report that changes nothing is not news for the hook. */
int hv_sound_guest_post(const char *body, size_t len);
/* Called with no lock held after a report changed what the host knows, or the host changed the cards. */
void hv_sound_set_hook(void (*hook)(void *user), void *user);
/* A new machine: no helper has reported, the guest has no sinks. The plugged cards and the wish stay. */
void hv_sound_reset(void);
/* Tests: forget everything, plugged cards too. */
void hv_sound_test_reset(void);

#endif
