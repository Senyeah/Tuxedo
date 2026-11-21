/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_VGPU_SINK_H
#define TUXVM_VGPU_SINK_H

#include <IOSurface/IOSurfaceRef.h>
#include <stdint.h>

/* Called on the presenter's work queue for each presented frame. The surface is BGRA, valid only during the call
   unless the callee retains it (and then counts a use with IOSurfaceIncrementUseCount until done: the pool does not
   reuse a surface that is in use). The callee must not call set_sink. */
typedef void (*HvVgpuFrameSink)(void *opaque, IOSurfaceRef surface, uint32_t width, uint32_t height, uint64_t time_ns);

/* The guest's cursor, when it changes. x, y: the image's top left in guest scanout pixels, as the guest sets it (it may be
   negative); the pointer itself is at (x + hot_x, y + hot_y). The scanout is the picture the frame sink shows, so a frame
   has the same size, except for a scanout over 3840 x 2160, whose frames are scaled down (the cursor is not scaled then).
   image: BGRA premultiplied, width * height * 4 bytes (width and height are at most 64), valid only during the call;
   NULL when only the position or visibility changed. width and height are 0 and visible is 0 when the guest has no cursor.
   serial bumps with each new image. visible is 0 when the guest hides it or the host hides it (hv_vgpu_metal_hide_cursor). */
typedef struct {
    int32_t x, y;
    uint32_t hot_x, hot_y;
    uint32_t width, height;
    int visible;
    uint64_t serial;
} HvVgpuCursor;
/* Called at once on the thread that delivers the update: the guest's CPU thread for a cursor command, or the caller of
   set_cursor_sink / hide_cursor. Never on the presenter's queue, and never waits for the GPU. Calls never overlap. The
   callee must be quick and must not call set_cursor_sink or hide_cursor. */
typedef void (*HvVgpuCursorSink)(void *opaque, const HvVgpuCursor *cursor, const uint8_t *image);

#endif
