/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_XHCI_H
#define TUXVM_XHCI_H

#include <pthread.h>

#include "pcie.h"

/* An xHCI USB host controller (xHCI 1.0, one interrupter, 32-byte contexts,
   INTx) with four USB HID devices: a boot keyboard on port 1 and a Magic
   Trackpad 2 on port 2: Apple's multitouch pad (hid-magicmouse), so the guest's
   own gesture engine sees a real trackpad. Ports 3 and 4 start empty. A remote
   touchscreen (port 3) and a remote mouse (port 4) plug in with hv_xhci_plug.
   Changes come from the host UI on any thread (hv_xhci_key, hv_xhci_touch);
   the CPU thread delivers them (hv_xhci_poll). */
#define HV_XHCI_SLOTS 8
#define HV_XHCI_PORTS 4
#define HV_XHCI_DEVICES 4
#define HV_XHCI_FIRST_REMOTE 2 /* devices 2 and 3 are hot-plug */
#define HV_XHCI_INTRS 4
#define HV_XHCI_EPS 32 /* device context index 1..31 */
#define HV_XHCI_REPORTS 256

/* The Magic Trackpad 2's sensor, in its own units (a ~160 x 115 mm pad).
   hv_xhci_touch takes coordinates in these ranges. */
#define HV_TP_SENSOR_X 8134
#define HV_TP_SENSOR_Y 5206
#define HV_TP_FINGERS 10
#define HV_TP_REPORTS 64
#define HV_TP_REPORT_LEN (12 + 9 * HV_TP_FINGERS) /* report ID 2: 12-byte prefix, N x 9-byte fingers */

/* The remote touchscreen: 10 contacts, X and Y 0..32767. Report ID 1 is 64 bytes:
   10 x (tip, contact ID, X, Y) = 60, scan time (2), contact count (1). */
#define HV_RT_CONTACTS 10
#define HV_RT_MAX 32767
#define HV_RT_REPORT_LEN 64
#define HV_RM_REPORT_LEN 8 /* the remote mouse: ID 1, buttons, X, Y (16 bit), wheel, pan */
#define HV_REMOTE_REPORTS 128
#define HV_RT_SCAN_US 16000 /* a contact down is reported at least this often: hid-multitouch lets go of it after 100 ms of silence */

struct HvRemoteQ {
    uint8_t rep[HV_REMOTE_REPORTS][HV_RT_REPORT_LEN];
    uint8_t len[HV_REMOTE_REPORTS];
    uint32_t head, tail;
};

typedef struct HvXhciRing {
    uint64_t dequeue; /* guest PA of the next TRB */
    int ccs;          /* consumer cycle state */
} HvXhciRing;

typedef struct HvXhci {
    HvPciDev pci;
    HvMachine *m;
    /* operational */
    uint32_t usbcmd, usbsts, dnctrl, config;
    uint64_t dcbaap;
    HvXhciRing cmd;
    int cmd_running;
    uint32_t portsc[HV_XHCI_PORTS];
    uint8_t plug_have[HV_XHCI_PORTS]; /* CPU thread: what the port shows */
    uint32_t plug_seen[HV_XHCI_PORTS]; /* CPU thread: the last plug_gen applied */
    /* interrupters and their event rings (the guest wants at least three) */
    struct HvXhciIntr {
        uint32_t iman, imod, erstsz;
        uint64_t erstba, erdp;
        uint64_t seg_base;  /* current event ring segment */
        uint32_t seg_size, seg_index, index;
        int pcs;
    } intr[HV_XHCI_INTRS];
    /* device slots: -1 until the device on the slot's port is addressed */
    int slot_used[HV_XHCI_SLOTS + 1];
    struct HvXhciSlot {
        int dev;         /* 0 keyboard, 1 trackpad, -1 none */
        int configured;
        HvXhciRing ep[HV_XHCI_EPS];
        int ep_running[HV_XHCI_EPS];
    } slots[HV_XHCI_SLOTS + 1];
    /* keyboard reports waiting for an IN transfer (8 bytes each) */
    pthread_mutex_t mu;
    uint8_t reports[HV_XHCI_REPORTS][8];
    uint32_t rhead, rtail;
    uint8_t state[8];      /* modifiers, reserved, six keys: the current report */
    uint64_t delivered;
    uint32_t kbd_idle_ms;  /* SET_IDLE: send the current report this often; 0 only on change */
    uint32_t kbd_sent_ms;  /* when the keyboard last sent a report */
    /* Magic Trackpad 2: the fingers on the pad and their reports (Apple
       multitouch format, report ID 2: 12-byte prefix plus 9 bytes a finger). */
    struct HvTpFinger {
        int in;
        int id;        /* the report's 4-bit touch ID, 1..15 */
        int x, y;      /* sensor coordinates, 0..HV_TP_SENSOR_X/Y */
        uint8_t state; /* the report's 3-bit state: 0 none, 3 near, 4 contact, 7 stop */
    } tp_fingers[HV_TP_FINGERS];
    int tp_button;     /* the pad's full press (report byte 1, bit 0) */
    uint32_t tp_ts;    /* the report timestamp, one per report */
    uint8_t tp_reports[HV_TP_REPORTS][HV_TP_REPORT_LEN];
    uint8_t tp_rlen[HV_TP_REPORTS];
    uint32_t tp_rhead, tp_rtail;
    int tp_mt;         /* the guest switched us to multitouch mode (feature report 2) */
    uint64_t tp_delivered;
    uint32_t tp_reqs;   /* control requests logged, capped */
    uint32_t tp_db;     /* doorbells logged, capped */
    uint32_t tp_multi_logs; /* multi-finger deliveries logged, capped */
    uint8_t tp_f1[8];   /* feature report 1: the header for the selected sensor register */
    int tp_f1_len;
    int tp_speed;       /* PORTSC speed ID of the trackpad port */
    /* Hot-plug devices (under mu, except plug_have above). */
    uint8_t plug_want[HV_XHCI_PORTS];     /* what hv_xhci_plug asked for */
    uint32_t plug_gen[HV_XHCI_PORTS];     /* counts the requests, so off then on is not lost */
    int dev_ready[HV_XHCI_DEVICES];       /* plugged and configured: input is taken */
    struct HvRemoteQ rq[HV_XHCI_DEVICES - HV_XHCI_FIRST_REMOTE];
    struct HvRtContact {
        int active, lift;  /* down now; a lift is owed */
        int x, y;
        int sent, sx, sy;  /* the last report: down, X, Y (a repeat sends these, not a half-made frame) */
    } rt_c[HV_RT_CONTACTS];
    uint32_t rt_scan;     /* scan time, 100 us units */
    uint64_t rt_next;     /* host ticks: when the report repeats (a contact is down or a frame did not fit), 0: not */
    int rt_owed;          /* a frame the host asked for did not fit in the queue */
    uint64_t (*clock)(void); /* host ticks (mach_absolute_time units); NULL: that clock; tests set it */
    unsigned rm_btn, rm_btn_sent;
    int rm_mult[2];       /* guest-set resolution multipliers: wheel, pan (0: whole notches) */
    int rm_acc[2];        /* wheel and pan not yet sent, in 1/120 notch */
    int rm_dx, rm_dy;     /* motion not yet sent */
} HvXhci;

HvXhci *hv_xhci_create(HvMachine *m, HvPcie *bus);
/* Any thread: a key went down or up (HID usage page 7 usage, e.g. 4 = A; 0xe0-0xe7 are modifiers). */
void hv_xhci_key(HvXhci *x, uint8_t usage, int down);
/* The same, by Linux input key code (what the host UI produces). */
void hv_xhci_key_linux(HvXhci *x, uint16_t code, int down);
/* Any thread: a Magic Trackpad 2 touch. phase: 0 down, 1 move, 2 up. id: a
   stable 1..15 for this touch; x, y in sensor units (HV_TP_SENSOR_*). Down and up
   report at once; a move only updates the finger, and hv_xhci_touch_frame commits
   one report for all the fingers that moved together. ts_ms is the touch sample's
   own clock (ms); the guest divides position deltas by timestamp deltas to get
   speed, so it must be the sample time, not the moment we happen to process it. */
void hv_xhci_touch(HvXhci *x, int id, int phase, int px, int py, uint32_t ts_ms);
/* Any thread: send one frame with every finger's current state (ends a move batch),
   stamped with the touch sample's own clock (ms). */
void hv_xhci_touch_frame(HvXhci *x, uint32_t ts_ms);
/* Any thread: the pad's full press (a click), down or up. */
void hv_xhci_touch_button(HvXhci *x, int down);
/* Any thread: plug (on) or unplug port 3 (touchscreen) or 4 (mouse). Only records the
   request; hv_xhci_poll applies it. A request made before the controller starts shows
   at once when it does. */
void hv_xhci_plug(HvXhci *x, int port, int on);
/* Any thread: a contact on the remote touchscreen. slot 0..9; phase 0 down, 1 move, 2 up;
   px, py 0..HV_RT_MAX. Nothing goes out until _frame. Dropped when it is not plugged and configured. */
void hv_xhci_remote_touch(HvXhci *x, int slot, int phase, int px, int py);
/* Any thread: one report with every contact now down (and each lift not yet reported). While a
   contact is down the report repeats every HV_RT_SCAN_US (see hv_xhci_poll); a frame that finds the
   queue full is sent by the next poll that has room. */
void hv_xhci_remote_touch_frame(HvXhci *x);
/* Any thread: lift every contact and report. */
void hv_xhci_remote_touch_cancel(HvXhci *x);
/* Any thread: the remote mouse. buttons is the full mask (bit 0 left, 1 right, 2 middle,
   3 back, 4 forward); wheel120 and pan120 in 1/120 notch, positive up and right. */
void hv_xhci_remote_mouse(HvXhci *x, int dx, int dy, unsigned buttons, int wheel120, int pan120);
/* CPU thread: apply plug requests, queue the touchscreen's repeat when due, hand waiting reports to the guest. */
void hv_xhci_poll(HvXhci *x);
/* The host time (mach_absolute_time units) hv_xhci_poll next has work for, 0: none. The board's tick returns it. */
uint64_t hv_xhci_next_due(HvXhci *x);

#endif
