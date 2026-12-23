/* SPDX-License-Identifier: GPL-2.0-or-later */
// The probe as a Mac program: vkprobe-mac moltenvk|kosmickrisp|both MOLTENVK.dylib KOSMICKRISP.dylib
#include <stdio.h>

#include "vkprobe.h"

static void line(const char *s) {
    puts(s);
    fflush(stdout);
}
int main(int argc, char **argv) { return argc < 4 ? 2 : tux_vkprobe_run(argv[1], argv[2], argv[3], line); }
