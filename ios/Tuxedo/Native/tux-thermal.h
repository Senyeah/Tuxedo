/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUX_THERMAL_H
#define TUX_THERMAL_H

#include <limits.h>
#include <stddef.h>

/* Every temperature source the phone might give an app, tried at run time. No private framework is linked: IOKit, the
   HID event system and libSystem's thermal calls come from dlopen and dlsym, and every pointer is checked. A source
   that fails says why in its *_err text; it never stops the others. The same code runs on a Mac. */

#define TUX_THERMAL_HID_MAX 64
#define TUX_THERMAL_ERR 96

typedef struct {
    char name[48];
    double celsius;
} TuxThermalSensor;

typedef struct {
    /* com.apple.system.thermalpressurelevel through notify_get_state */
    int notify_ok;
    unsigned long long notify_level;
    char notify_err[TUX_THERMAL_ERR];
    /* OSThermalNotificationCurrentLevel() in libSystem */
    int oslevel_ok;
    int oslevel;
    char oslevel_err[TUX_THERMAL_ERR];
    /* the registry's battery (AppleSmartBattery or IOPMPowerSource), property Temperature in 0.01 C */
    int battery_ok;
    double battery_c;
    char battery_class[24];
    char battery_err[TUX_THERMAL_ERR];
    /* IOPSCopyPowerSourcesInfo */
    int iops_ok;
    double iops_c;
    char iops_err[TUX_THERMAL_ERR];
    /* IOHIDEventSystemClient: usage page 0xff00, usage 5, temperature events */
    int hid_ok;
    int hid_services;
    int hid_count;
    TuxThermalSensor hid[TUX_THERMAL_HID_MAX];
    char hid_err[TUX_THERMAL_ERR];
    /* sysctls that might carry a thermal level: "name=value" or "name=errno text", space separated */
    char sysctl_note[256];
} TuxThermalReport;

/* Tries everything. Takes well under a second. Any thread. */
void tux_thermal_probe(TuxThermalReport *r);

/* One line for the log: each source with its value or its exact failure. */
void tux_thermal_format(const TuxThermalReport *r, char *buf, size_t cap);

/* The best real values in 0.01 C for the guest: [0] battery, [1] SoC, [2] skin; INT_MIN where no source gave degrees.
   Nothing is guessed from a level. */
void tux_thermal_pick(const TuxThermalReport *r, int centi_degrees[3]);

/* A sensor that fails to read now and then keeps its last value for this many calls to tux_thermal_hold, then goes. */
#define TUX_THERMAL_HOLD_MISSES 6
typedef struct {
    int last[3];
    int misses[3];
} TuxThermalHold;
void tux_thermal_hold_init(TuxThermalHold *h);
void tux_thermal_hold(TuxThermalHold *h, const int fresh[3], int out[3]);

#endif
