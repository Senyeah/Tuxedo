/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_AUDIO_MAC_H
#define TUXVM_AUDIO_MAC_H

#include "audio_sink.h"
#include "virtio_snd.h"

/* Play the guest's virtio-snd output devices on the host. Each device (HV_SND_*) has a route:
   LOCAL: the host's one output (the Mac's default device, or the iPhone's audio route). The host has only one, so of
          the LOCAL devices that play, the one that started last sounds and the others run silent, paced by the clock.
   SILENT: nothing sounds; the stream runs at its rate.
   A device with a sink sounds only there, whatever its route. Routes and sinks stay over a new machine. */
typedef enum { HV_AUDIO_LOCAL = 0, HV_AUDIO_SILENT = 1 } HvAudioRoute;

/* Connect device d (its HV_SND_* is d->dev) to the host. Device 0 is LOCAL and the others SILENT until set_route. */
void hv_audio_attach(HvVirtioSnd *d);
/* Stops and disposes the output unit, waiting for its last render callback. */
void hv_audio_detach(void);
/* A guest stream is playing (an iOS app with the audio mode keeps running in the background). */
int hv_audio_playing(void);
/* Host thread, with the CPUs paused: stop the output unit (1), and start it again if it played (0). */
void hv_audio_hold(int on);
/* Any thread, also while a stream plays. */
void hv_audio_set_route(int dev, HvAudioRoute route);
/* Any thread, also while a stream plays, and the sink may change or clear at any time. With a sink the device's speaker
   is silent and the sink gets its PCM as s16, 10 ms at a time, on its own thread, paced by the clock at the stream's
   rate (as the speaker would pull it). NULL: back to the route. After the call returns the old sink is not called
   again; the sink must not call this. */
void hv_audio_set_dev_sink(int dev, HvAudioSink sink, void *opaque);
/* Sinks of devices in one non-zero group share a destination (the link to the iPad has one audio stream): only the
   sink of the device that started last gets PCM, the others run silent. Group 0 (the default) is alone. */
void hv_audio_set_group(int dev, int group);
/* Device 0 only (the iPhone card): the sink of a guest that has one card. */
void hv_audio_set_sink(HvAudioSink sink, void *opaque);
/* What the device sounds on now: 0 nothing (no stream, or silent), 1 the local output, 2 a sink. */
int hv_audio_dev_mode(int dev);
/* Frames the host has taken from the device's stream since attach, for checks and logs. */
uint64_t hv_audio_dev_frames(int dev);
/* A line about a routing decision. Default: stderr. Any thread; the hook must not call back in here. */
extern void (*hv_audio_log)(const char *line);
/* Called when the device that sounds on the local output changes (-1: none), with an engine lock held: the hook must
   only note it (the app moves to its own thread) and must not call back in here. */
extern void (*hv_audio_local_changed)(int dev);
/* Called on a CPU's thread after the guest stops a stream, or NULL. */
extern void (*hv_audio_stopped)(void);

#endif
