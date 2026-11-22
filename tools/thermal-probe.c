/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Runs the app's temperature probe (ios/Tuxedo/Native/tux-thermal.c) on this Mac and prints what it finds. */
#include "tux-thermal.h"

#include <stdio.h>

int main(void) {
    static TuxThermalReport r;
    tux_thermal_probe(&r);
    char line[4096];
    tux_thermal_format(&r, line, sizeof line);
    printf("thermal: %s\n\n", line);
    printf("HID sensors (%d services, %d with events):\n", r.hid_services, r.hid_count);
    for (int i = 0; i < r.hid_count; i++) printf("  %-28s %7.2f C\n", r.hid[i].name, r.hid[i].celsius);
    int c[3];
    tux_thermal_pick(&r, c);
    const char *names[3] = {"battery", "soc", "skin"};
    printf("\nWhat the guest would get:\n");
    for (int i = 0; i < 3; i++) {
        if (c[i] == INT_MIN) printf("  %-8s none\n", names[i]);
        else printf("  %-8s %.2f C\n", names[i], c[i] / 100.0);
    }
    return 0;
}
