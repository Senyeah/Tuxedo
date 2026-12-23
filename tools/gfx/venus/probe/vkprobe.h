/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUX_VKPROBE_H
#define TUX_VKPROBE_H

/* Starts host Vulkan drivers with no guest and says what they can do, one line for each call of log. Blocks.
   which: "moltenvk", "kosmickrisp" or "both". The paths are the drivers' libraries. Returns the number of failures. */
__attribute__((visibility("default"))) int tux_vkprobe_run(const char *which, const char *moltenvk, const char *kosmickrisp, void (*log)(const char *line));

#endif
