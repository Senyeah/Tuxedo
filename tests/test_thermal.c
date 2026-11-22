/* SPDX-License-Identifier: GPL-2.0-or-later */
/* The temperature probe's choices (ios/Tuxedo/Native/tux-thermal.c) on made-up reports, and one live run that must not crash. */
#include "tux-thermal.h"

#include <stdio.h>
#include <string.h>

static int checks, failures;
static void check(const char *what, long long got, long long want) {
    checks++;
    if (got != want) {
        failures++;
        printf("FAIL: %s: got %lld, want %lld\n", what, got, want);
    }
}

static void sensor(TuxThermalReport *r, const char *name, double c) {
    snprintf(r->hid[r->hid_count].name, sizeof r->hid[0].name, "%s", name);
    r->hid[r->hid_count++].celsius = c;
    r->hid_ok = 1;
}

static void test_pick(void) {
    TuxThermalReport r;
    int c[3];
    memset(&r, 0, sizeof r);
    tux_thermal_pick(&r, c);
    check("nothing: no battery", c[0], INT_MIN);
    check("nothing: no soc", c[1], INT_MIN);
    check("nothing: no skin", c[2], INT_MIN);

    r.notify_ok = 1, r.notify_level = 1; /* a level alone gives no degrees */
    r.oslevel_ok = 1, r.oslevel = 10;
    tux_thermal_pick(&r, c);
    check("levels only: no battery", c[0], INT_MIN);
    check("levels only: no soc", c[1], INT_MIN);

    r.battery_ok = 1, r.battery_c = 31.25;
    tux_thermal_pick(&r, c);
    check("IOKit battery 31.25 C", c[0], 3125);
    r.iops_ok = 1, r.iops_c = 29;
    tux_thermal_pick(&r, c);
    check("IOKit wins over IOPS", c[0], 3125);
    r.battery_ok = 0;
    tux_thermal_pick(&r, c);
    check("IOPS when IOKit fails", c[0], 2900);
    r.iops_ok = 0;

    sensor(&r, "gas gauge battery", 30.4);
    sensor(&r, "PMU tdie1", 41.0);
    sensor(&r, "PMU tdie2", 44.5);
    sensor(&r, "PMU tdev1", 36.0);
    sensor(&r, "NAND CH0 temp", 33.0);
    tux_thermal_pick(&r, c);
    check("HID battery sensor when nothing else", c[0], 3040);
    check("hottest die", c[1], 4450);
    check("no skin sensor, no skin value", c[2], INT_MIN);
    sensor(&r, "Skin Temp", 34.2);
    tux_thermal_pick(&r, c);
    check("skin by name", c[2], 3420);

    memset(&r, 0, sizeof r);
    sensor(&r, "PMU tdie1", -1000);
    sensor(&r, "PMU tdie2", 300);
    sensor(&r, "gas gauge battery", -274);
    tux_thermal_pick(&r, c);
    check("absurd values are not readings: soc", c[1], INT_MIN);
    check("absurd values are not readings: battery", c[0], INT_MIN);
    memset(&r, 0, sizeof r);
    r.battery_ok = 1, r.battery_c = -4.5;
    tux_thermal_pick(&r, c);
    check("cold battery -4.5 C", c[0], -450);
}

static void test_hold(void) {
    TuxThermalHold h;
    int none[3] = {INT_MIN, INT_MIN, INT_MIN}, a[3] = {3000, INT_MIN, 4000}, out[3];
    tux_thermal_hold_init(&h);
    tux_thermal_hold(&h, none, out);
    check("hold: nothing yet", out[0], INT_MIN);
    tux_thermal_hold(&h, a, out);
    check("hold: a value", out[0], 3000);
    for (int i = 0; i < TUX_THERMAL_HOLD_MISSES; i++) tux_thermal_hold(&h, none, out);
    check("hold: kept through a few misses", out[0], 3000);
    tux_thermal_hold(&h, none, out);
    check("hold: gone after too many", out[0], INT_MIN);
    tux_thermal_hold(&h, a, out);
    check("hold: back with a new value", out[0], 3000);
    check("hold: a sensor never seen stays none", out[1], INT_MIN);
}

static void test_format(void) {
    TuxThermalReport r;
    char line[2048];
    memset(&r, 0, sizeof r);
    snprintf(r.notify_err, sizeof r.notify_err, "symbol missing (notify_get_state)");
    snprintf(r.battery_err, sizeof r.battery_err, "AppleSmartBattery service not found");
    snprintf(r.hid_err, sizeof r.hid_err, "no services");
    tux_thermal_format(&r, line, sizeof line);
    check("format: names the failing symbol", strstr(line, "FAIL symbol missing (notify_get_state)") != NULL, 1);
    check("format: names the missing service", strstr(line, "AppleSmartBattery service not found") != NULL, 1);
    check("format: HID failure", strstr(line, "HID FAIL no services") != NULL, 1);
    r.hid_ok = 0;
    sensor(&r, "PMU tdie1", 41.04);
    r.battery_ok = 1, r.battery_c = 31.25, snprintf(r.battery_class, sizeof r.battery_class, "AppleSmartBattery");
    tux_thermal_format(&r, line, sizeof line);
    check("format: battery value", strstr(line, "IOKit AppleSmartBattery Temperature=31.25C") != NULL, 1);
    check("format: HID value", strstr(line, "PMU tdie1=41.0") != NULL, 1);
    char tiny[16];
    tux_thermal_format(&r, tiny, sizeof tiny);
    check("format: a small buffer stays terminated", strlen(tiny) < sizeof tiny, 1);
}

static void test_live(void) {
    static TuxThermalReport r;
    tux_thermal_probe(&r);
    char line[4096];
    tux_thermal_format(&r, line, sizeof line);
    check("live: a line", strlen(line) > 40, 1);
    check("live: a failed source says why", (r.notify_ok || r.notify_err[0]) && (r.battery_ok || r.battery_err[0]) && (r.hid_ok || r.hid_err[0]) &&
                                                (r.iops_ok || r.iops_err[0]) && (r.oslevel_ok || r.oslevel_err[0]),
          1);
    int c[3];
    tux_thermal_pick(&r, c);
    printf("live probe: %s\n", line);
}

int main(void) {
    test_pick();
    test_hold();
    test_format();
    test_live();
    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}
