/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_DEVSTATUS_H
#define TUXVM_DEVSTATUS_H

#include <limits.h>
#include <stdint.h>

#include "ocores_i2c.h"

/* The device's battery and screen as I2C chips that Linux has drivers for: a Smart Battery
   System battery (sbs-battery) and a TI LP8556 backlight in register mode (lp855x_bl). */

enum { HV_BATTERY_UNKNOWN = 0, HV_BATTERY_UNPLUGGED, HV_BATTERY_CHARGING, HV_BATTERY_FULL };

/* Nominal values: iOS gives no capacity or voltage. The temperature is the phone's, when it has one (see HvTmp423). */
#define HV_SBS_FULL_MAH 4000
#define HV_SBS_FULL_10MWH 1540 /* 4000 mAh at 3.85 V */
#define HV_SBS_MV 3850
#define HV_SBS_NO_TIME 65535

#define HV_TEMP_UNKNOWN INT_MIN
/* The phone's sensors, in the order of the HvTmp423 channels. */
enum { HV_TEMP_BATTERY, HV_TEMP_SOC, HV_TEMP_SKIN, HV_TEMPS };

typedef struct HvSbsBattery {
    HvI2cTarget t;
    int level, state;              /* 0-100 and HV_BATTERY_*; unknown NACKs the address */
    int current_ma;                /* positive while charging */
    int to_empty_min, to_full_min; /* HV_SBS_NO_TIME: unknown */
    int temp_cdeg;                 /* 0.01 C, or HV_TEMP_UNKNOWN */
    uint16_t mode;                 /* BatteryMode as the driver wrote it */
    uint8_t cmd;
    int got_cmd, ndata;
    uint8_t data[2];
    uint8_t out[34];
    int out_len, out_pos;
} HvSbsBattery;

void hv_sbs_battery_init(HvSbsBattery *b, uint8_t addr);
/* current_ma 0 while charging or unplugged becomes +1 or -1: the driver reads 0 as not charging. */
void hv_sbs_battery_set(HvSbsBattery *b, int level, int state, int current_ma, int to_empty_min, int to_full_min);
/* 0.01 C, or HV_TEMP_UNKNOWN: then the temperature register NACKs, so the guest has no number. */
void hv_sbs_battery_set_temp(HvSbsBattery *b, int cdeg);
/* The word the battery answers for an SBS command, as the guest would read it now. */
uint16_t hv_sbs_battery_word(const HvSbsBattery *b, uint8_t cmd);

/* The phone's temperatures as a TI TMP42x (hwmon "tmp421" or "tmp422"; the register map is the same, so one model
   serves TMP421 to TMP423): channel 0 is the local sensor, the rest remote. A reading is the 8.8 value in registers n and
   0x10 + n. With no reading a channel says OPEN (the driver's temp_fault), never a number. */
#define HV_TMP423_CHANNELS 4
typedef struct HvTmp423 {
    HvI2cTarget t;
    int cdeg[HV_TMP423_CHANNELS]; /* 0.01 C, or HV_TEMP_UNKNOWN */
    uint8_t reg[256];             /* what the driver writes */
    uint8_t ptr;
    int got_ptr;
} HvTmp423;

void hv_tmp423_init(HvTmp423 *c, uint8_t addr);
void hv_tmp423_set(HvTmp423 *c, int channel, int cdeg);
/* The 16-bit value the driver reads for a channel: 0x8001 (OPEN) when unknown. */
uint16_t hv_tmp423_raw(const HvTmp423 *c, int channel);

typedef struct HvLp8556 {
    HvI2cTarget t;
    uint8_t reg[256];
    uint8_t ptr;
    int got_ptr;
    void (*on_brightness)(void *opaque, uint8_t value); /* a guest write to register 0 */
    void *cb_opaque;
} HvLp8556;

void hv_lp8556_init(HvLp8556 *l, uint8_t addr);

#endif
