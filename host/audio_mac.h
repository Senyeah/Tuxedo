/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_AUDIO_MAC_H
#define TUXVM_AUDIO_MAC_H

#include "audio_sink.h"
#include "virtio_snd.h"

/* Play the guest's virtio-snd output on the Mac's default output device. */
void hv_audio_attach(HvVirtioSnd *d);
/* Stops and disposes the output unit, waiting for its last render callback. */
void hv_audio_detach(void);
/* The guest's stream is playing (an iOS app with the audio mode keeps running in the background). */
int hv_audio_playing(void);
/* Host thread, with the CPUs paused: stop the output unit (1), and start it again if it played (0). */
void hv_audio_hold(int on);
/* Any thread, also while a stream plays, and the sink may change or clear at any time. With a sink the speaker is silent and
   the sink gets the guest's PCM as s16, 10 ms at a time, on its own thread, paced by the clock at the stream's rate (as the
   speaker would pull it). NULL: back to the speaker. After the call returns the old sink is not called again; the sink must
   not call this. */
void hv_audio_set_sink(HvAudioSink sink, void *opaque);
/* Called on a CPU's thread after the guest stops its stream, or NULL. */
extern void (*hv_audio_stopped)(void);

#endif
