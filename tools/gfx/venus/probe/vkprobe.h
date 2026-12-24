/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUX_VKPROBE_H
#define TUX_VKPROBE_H

#include <stddef.h>

/* Starts host Vulkan drivers with no guest and says what they can do, one line for each call of log. Blocks.
   which: "moltenvk", "kosmickrisp" or "both". The paths are the drivers' libraries. Returns the number of failures. */
__attribute__((visibility("default"))) int tux_vkprobe_run(const char *which, const char *moltenvk, const char *kosmickrisp, void (*log)(const char *line));

/* tests/test_vgpu_venus.c inside the probe: the virtio GPU, the renderer with OpenGL and Vulkan, and driver, with no guest. */
int tux_vkprobe_device(const char *driver, void (*log)(const char *line));

/* For tests: the triangle alone, through any vkGetInstanceProcAddr. 0 when every pixel is right, else why says what is wrong.
   destroy 0 leaves the device and the instance to the caller's teardown. */
int tux_vkprobe_draw(void *(*gipa)(void *instance, const char *name), int destroy, char *why, size_t n);
void tux_vkprobe_sink(void (*log)(const char *line)); /* NULL: silent */

#endif
