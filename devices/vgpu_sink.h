/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_VGPU_SINK_H
#define TUXVM_VGPU_SINK_H

#include <IOSurface/IOSurfaceRef.h>
#include <stdint.h>

/* Called on the presenter's work queue for each presented frame. The surface is BGRA, valid only during the call
   unless the callee retains it (and then counts a use with IOSurfaceIncrementUseCount until done: the pool does not
   reuse a surface that is in use). The callee must not call set_sink. */
typedef void (*HvVgpuFrameSink)(void *opaque, IOSurfaceRef surface, uint32_t width, uint32_t height, uint64_t time_ns);

#endif
