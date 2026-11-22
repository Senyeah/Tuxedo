/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "devstatus.h"

#include <math.h>
#include <string.h>

/* SBS commands and bits from the Smart Battery Data Specification 1.1, as drivers/power/supply/sbs-battery.c reads them. */
#define MODE_CAPACITY_10MWH 0x8000
#define STATUS_INITIALIZED 0x0080
#define STATUS_DISCHARGING 0x0040
#define STATUS_FULLY_CHARGED 0x0020
#define SPEC_V11_NO_PEC 0x0021
#define MADE_2026_01_01 ((2026 - 1980) << 9 | 1 << 5 | 1)

static int capacity(const HvSbsBattery *b) {
    return b->mode & MODE_CAPACITY_10MWH ? HV_SBS_FULL_10MWH : HV_SBS_FULL_MAH;
}

uint16_t hv_sbs_battery_word(const HvSbsBattery *b, uint8_t cmd) {
    switch (cmd) {
    case 0x03: return b->mode;
    case 0x08: /* 0.1 K. Nominal while unknown: a NACK fails the whole power-supply uevent, and the guest loses the battery */
        return b->temp_cdeg == HV_TEMP_UNKNOWN ? 2982 : (uint16_t)((b->temp_cdeg + 27315 + 5) / 10);
    case 0x09: return HV_SBS_MV;
    case 0x0a: case 0x0b: return (uint16_t)(int16_t)b->current_ma;
    case 0x0d: case 0x0e: return (uint16_t)b->level;
    case 0x0f: return (uint16_t)((capacity(b) * b->level + 50) / 100);
    case 0x10: case 0x18: return (uint16_t)capacity(b);
    case 0x11: case 0x12: return (uint16_t)b->to_empty_min;
    case 0x13: return (uint16_t)b->to_full_min;
    case 0x16:
        return STATUS_INITIALIZED | (b->state == HV_BATTERY_UNPLUGGED ? STATUS_DISCHARGING : 0) |
               (b->state == HV_BATTERY_FULL ? STATUS_FULLY_CHARGED : 0);
    case 0x19: return HV_SBS_MV;
    case 0x1a: return SPEC_V11_NO_PEC;
    case 0x1b: return MADE_2026_01_01;
    case 0x1c: return 1;
    default: return 0;
    }
}

static int sbs_start(void *opaque, int read) {
    HvSbsBattery *b = opaque;
    if (b->state == HV_BATTERY_UNKNOWN || b->level < 0) return -1;
    if (!read) {
        b->got_cmd = b->ndata = 0;
        return 0;
    }
    static const char *const block[3] = {"Tux", "Device battery", "LION"}; /* 0x20 maker, 0x21 model, 0x22 chemistry */
    if (b->cmd >= 0x20 && b->cmd <= 0x22) {
        const char *s = block[b->cmd - 0x20];
        b->out_len = 1 + (int)strlen(s);
        b->out[0] = (uint8_t)(b->out_len - 1);
        memcpy(b->out + 1, s, (size_t)b->out_len - 1);
    } else {
        uint16_t w = hv_sbs_battery_word(b, b->cmd);
        b->out[0] = (uint8_t)w, b->out[1] = (uint8_t)(w >> 8);
        b->out_len = 2;
    }
    b->out_pos = 0;
    return 0;
}

static int sbs_write(void *opaque, uint8_t byte) {
    HvSbsBattery *b = opaque;
    if (!b->got_cmd) b->cmd = byte, b->got_cmd = 1;
    else if (b->ndata < 2) b->data[b->ndata++] = byte;
    else return -1;
    return 0;
}

static uint8_t sbs_read(void *opaque) {
    HvSbsBattery *b = opaque;
    return b->out_pos < b->out_len ? b->out[b->out_pos++] : 0;
}

static void sbs_stop(void *opaque) {
    HvSbsBattery *b = opaque;
    if (b->got_cmd && b->ndata == 2 && b->cmd == 0x03) b->mode = (uint16_t)(b->data[0] | b->data[1] << 8);
    b->ndata = 0;
}

void hv_sbs_battery_init(HvSbsBattery *b, uint8_t addr) {
    memset(b, 0, sizeof *b);
    b->t = (HvI2cTarget){.addr = addr, .opaque = b, .start = sbs_start, .write = sbs_write, .read = sbs_read, .stop = sbs_stop};
    b->level = -1;
    b->temp_cdeg = HV_TEMP_UNKNOWN;
    b->to_empty_min = b->to_full_min = HV_SBS_NO_TIME;
}

void hv_sbs_battery_set(HvSbsBattery *b, int level, int state, int current_ma, int to_empty_min, int to_full_min) {
    b->level = level < 0 ? -1 : level > 100 ? 100 : level;
    b->state = state;
    if (state == HV_BATTERY_FULL) current_ma = 0; /* any current makes the driver say charging or discharging */
    else if (state == HV_BATTERY_CHARGING && current_ma <= 0) current_ma = 1;
    else if (state == HV_BATTERY_UNPLUGGED && current_ma >= 0) current_ma = -1;
    b->current_ma = current_ma < -32768 ? -32768 : current_ma > 32767 ? 32767 : current_ma;
    b->to_empty_min = to_empty_min < 0 || to_empty_min > HV_SBS_NO_TIME ? HV_SBS_NO_TIME : to_empty_min;
    b->to_full_min = to_full_min < 0 || to_full_min > HV_SBS_NO_TIME ? HV_SBS_NO_TIME : to_full_min;
}

void hv_sbs_battery_set_temp(HvSbsBattery *b, int cdeg) {
    /* the SBS word is unsigned 0.1 K */
    b->temp_cdeg = cdeg < -27315 || cdeg > 38000 ? HV_TEMP_UNKNOWN : cdeg;
}

static int tmp_start(void *opaque, int read) {
    HvTmp423 *c = opaque;
    if (!read) c->got_ptr = 0;
    return 0;
}

static int tmp_write(void *opaque, uint8_t byte) {
    HvTmp423 *c = opaque;
    if (!c->got_ptr) {
        c->ptr = byte, c->got_ptr = 1;
        return 0;
    }
    uint8_t at = c->ptr++;
    if ((at >= 0x09 && at <= 0x0b) || (at >= 0x21 && at <= 0x23)) c->reg[at] = byte; /* config, rate, n-factor */
    return 0;
}

uint16_t hv_tmp423_raw(const HvTmp423 *c, int ch) {
    if (ch < 0 || ch >= HV_TMP423_CHANNELS || c->cdeg[ch] == HV_TEMP_UNKNOWN) return 0x8001;
    long v = lround(c->cdeg[ch] * 256.0 / 100.0);
    v = v < -128 * 256 ? -128 * 256 : v > 127 * 256 ? 127 * 256 : v;
    return (uint16_t)((uint16_t)(int16_t)v & 0xfff0); /* the low 4 bits are status */
}

static uint8_t tmp_read(void *opaque) {
    HvTmp423 *c = opaque;
    uint8_t at = c->ptr++;
    if (at <= 0x03) return (uint8_t)(hv_tmp423_raw(c, at) >> 8);
    if (at >= 0x10 && at <= 0x13) return (uint8_t)hv_tmp423_raw(c, at - 0x10);
    if (at == 0xfe) return 0x55; /* TI */
    if (at == 0xff) return 0x23; /* TMP423 */
    return c->reg[at];
}

void hv_tmp423_init(HvTmp423 *c, uint8_t addr) {
    memset(c, 0, sizeof *c);
    c->t = (HvI2cTarget){.addr = addr, .opaque = c, .start = tmp_start, .write = tmp_write, .read = tmp_read};
    for (int i = 0; i < HV_TMP423_CHANNELS; i++) c->cdeg[i] = HV_TEMP_UNKNOWN;
}

void hv_tmp423_set(HvTmp423 *c, int ch, int cdeg) {
    if (ch >= 0 && ch < HV_TMP423_CHANNELS) c->cdeg[ch] = cdeg;
}

static int lp_start(void *opaque, int read) {
    HvLp8556 *l = opaque;
    if (!read) l->got_ptr = 0;
    return 0;
}

static int lp_write(void *opaque, uint8_t byte) {
    HvLp8556 *l = opaque;
    if (!l->got_ptr) {
        l->ptr = byte, l->got_ptr = 1;
        return 0;
    }
    uint8_t at = l->ptr++;
    l->reg[at] = byte;
    if (at == 0 && l->on_brightness) l->on_brightness(l->cb_opaque, byte);
    return 0;
}

static uint8_t lp_read(void *opaque) {
    HvLp8556 *l = opaque;
    return l->reg[l->ptr++];
}

void hv_lp8556_init(HvLp8556 *l, uint8_t addr) {
    memset(l, 0, sizeof *l);
    l->t = (HvI2cTarget){.addr = addr, .opaque = l, .start = lp_start, .write = lp_write, .read = lp_read};
}
