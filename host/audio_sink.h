/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_AUDIO_SINK_H
#define TUXVM_AUDIO_SINK_H

#include <stdint.h>

/* PCM the guest plays, signed 16-bit interleaved. With a sink set the local speaker is silent. */
typedef void (*HvAudioSink)(void *opaque, const int16_t *frames, unsigned frame_count, unsigned channels, unsigned rate_hz);

#endif
