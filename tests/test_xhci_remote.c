/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "vm.h"

#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <mach/mach_time.h>

#include "virt.h"

/* The xHCI's hot-plug devices (port 3 touchscreen, port 4 mouse) as Linux's xhci_hcd drives them:
   empty at boot, plug and unplug events, enumeration, reports, and re-plug. */
static int checks, failures;
static void check(const char *what, uint64_t got, uint64_t want) {
    checks++;
    if (got != want) {
        printf("  FAIL %s: %llx, expected %llx\n", what, (unsigned long long)got, (unsigned long long)want);
        failures++;
    }
}

static HvMachine m;
static HvCpu cpus[4];
static HvVirt b;
static char dir[] = "/tmp/tux-xhci-remote-XXXXXX";

enum { OP = 0x40, PORTS = 0x440, RT = 0x1000, DB = 0x2000, XECP = 0x800 };
enum { CCS = 1u << 0, PED = 1u << 1, PR = 1u << 4, PP = 1u << 9, CSC = 1u << 17, PRC = 1u << 21 };
static uint64_t bar, mem_next;

static uint32_t rd32(uint64_t pa) {
    uint32_t v = 0;
    hv_phys_read(&m, pa, &v, 4);
    return v;
}
static void wr32(uint64_t pa, uint32_t v) { hv_phys_write(&m, pa, &v, 4); }
static void wr64(uint64_t pa, uint64_t v) { hv_phys_write(&m, pa, &v, 8); }
static uint64_t rd64(uint64_t pa) {
    uint64_t v = 0;
    hv_phys_read(&m, pa, &v, 8);
    return v;
}
static void put_trb(uint64_t pa, uint64_t param, uint32_t status, uint32_t control) {
    wr64(pa, param);
    wr32(pa + 8, status);
    wr32(pa + 12, control | 1);
}

/* Guest memory from a bump allocator, zeroed, 4 KB aligned. */
static uint64_t alloc(uint64_t size) {
    uint64_t pa = mem_next;
    mem_next += (size + 0xfff) & ~0xfffull;
    memset(hv_phys_ptr(&m, pa, size), 0, size);
    return pa;
}

static uint32_t portsc(int port) { return rd32(bar + PORTS + 0x10 * (uint32_t)(port - 1)); }
static void port_ack(int port, uint32_t bits) { wr32(bar + PORTS + 0x10 * (uint32_t)(port - 1), bits); }

/* ---- events ---- */

typedef struct {
    uint64_t param;
    uint32_t status, control;
} Ev;
enum { MAX_EV = 1024 };
static Ev evs[MAX_EV];
static int nev;
static uint64_t evring;

static void sync_events(void) {
    while (nev < MAX_EV && (rd32(evring + 16u * (uint32_t)nev + 12) & 1)) {
        uint64_t at = evring + 16u * (uint32_t)nev;
        evs[nev].param = rd64(at);
        evs[nev].status = rd32(at + 8);
        evs[nev].control = rd32(at + 12);
        nev++;
    }
}
static int now_events(void) {
    sync_events();
    return nev;
}
static int ev_type(const Ev *e) { return (e->control >> 10) & 0x3f; }

/* Events from index since on of the type (and, for port status, the port ID, else 0 for any). */
static int count_events(int since, int type, int port) {
    int n = 0;
    for (int i = since; i < nev; i++)
        if (ev_type(&evs[i]) == type && (!port || (int)(evs[i].param >> 24) == port)) n++;
    return n;
}
/* Transfer events on a slot and DCI, with the completion code. */
static int xfer_events(int since, int slot, int dci, int cc) {
    int n = 0;
    for (int i = since; i < nev; i++)
        if (ev_type(&evs[i]) == 32 && (int)(evs[i].control >> 24) == slot && (int)((evs[i].control >> 16) & 0x1f) == dci &&
            (int)(evs[i].status >> 24) == cc)
            n++;
    return n;
}

/* ---- commands ---- */

static uint64_t cmd_ring;
static int cmd_idx;

static int command(uint32_t control, uint64_t param, int *slot_out) {
    uint64_t at = cmd_ring + 16u * (uint32_t)cmd_idx++;
    int from = nev;
    put_trb(at, param, 0, control);
    wr32(bar + DB, 0);
    sync_events();
    for (int i = from; i < nev; i++)
        if (ev_type(&evs[i]) == 33 && evs[i].param == at) {
            if (slot_out) *slot_out = (int)(evs[i].control >> 24);
            return (int)(evs[i].status >> 24);
        }
    return -1;
}

static uint64_t dcbaa;

typedef struct {
    int slot, port;
    uint64_t out, in, ep0, intr;
    int ep0_idx, intr_idx;
    uint64_t buf; /* 4 KB of data space */
} Dev;

static int address(Dev *d, int port) {
    memset(d, 0, sizeof *d);
    d->port = port;
    int cc = command(9u << 10, 0, &d->slot);
    if (cc != 1) return cc;
    d->out = alloc(0x1000), d->in = alloc(0x1000), d->ep0 = alloc(0x1000), d->intr = alloc(0x1000), d->buf = alloc(0x1000);
    wr64(dcbaa + 8ull * (uint32_t)d->slot, d->out);
    wr32(d->in + 4, 3);
    wr32(d->in + 32 + 4, (uint32_t)port << 16);
    wr32(d->in + 64 + 4, 64u << 16 | 4u << 3);
    wr64(d->in + 64 + 8, d->ep0 | 1);
    return command(11u << 10 | (uint32_t)d->slot << 24, d->in, NULL);
}

static int use_idt = 1;

/* One control transfer on ep0. Returns the length read, 0 for an OUT, -1 if it stalled. */
static int control(Dev *d, uint8_t type, uint8_t req, uint16_t value, uint16_t index, uint16_t len, const uint8_t *out, uint8_t *in) {
    int from = nev, in_dir = type & 0x80;
    uint64_t setup = (uint64_t)type | (uint64_t)req << 8 | (uint64_t)value << 16 | (uint64_t)index << 32 | (uint64_t)len << 48;
    uint64_t at = d->ep0 + 16u * (uint32_t)d->ep0_idx;
    put_trb(at, setup, 8, 2u << 10 | 1u << 6 | (len ? (in_dir ? 3u : 2u) : 0u) << 16);
    int n = 1;
    if (len) {
        if (out) hv_phys_write(&m, d->buf, out, len);
        else memset(hv_phys_ptr(&m, d->buf, len), 0xa5, len);
        if (out && len <= 8 && use_idt) { /* as Linux does for a small OUT payload: the data is in the TRB */
            uint64_t imm = 0;
            memcpy(&imm, out, len);
            put_trb(at + 16, imm, len, 3u << 10 | 1u << 6);
        } else
            put_trb(at + 16, d->buf, len, 3u << 10 | (in_dir ? 1u << 16 | 1u << 2 | 1u << 5 : 0)); /* ISP and IOC: the event says how much came */
        n++;
    }
    put_trb(at + 16u * (uint32_t)n, 0, 0, 4u << 10 | 1u << 5 | (len && in_dir ? 0 : 1u << 16));
    d->ep0_idx += n + 1;
    wr32(bar + DB + 4u * (uint32_t)d->slot, 1);
    sync_events();
    if (xfer_events(from, d->slot, 1, 6)) return -1;
    if (!xfer_events(from, d->slot, 1, 1)) return -2; /* the status stage's event */
    if (!in_dir || !len) return 0;
    int got = len;
    for (int i = from; i < nev; i++)
        if (ev_type(&evs[i]) == 32 && evs[i].param == at + 16) got = len - (int)(evs[i].status & 0xffffff);
    hv_phys_read(&m, d->buf, in, (size_t)got);
    return got;
}

static int configure_intr(Dev *d, int maxpkt) {
    wr32(d->in, 0);
    wr32(d->in + 4, 1u << 3 | 1);
    wr32(d->in + 128 + 4, (uint32_t)maxpkt << 16 | 7u << 3);
    wr64(d->in + 128 + 8, d->intr | 1);
    return command(12u << 10 | (uint32_t)d->slot << 24, d->in, NULL);
}

/* Post a transfer for the next report, with its own buffer; returns the buffer. */
static uint64_t post_in(Dev *d, int len) {
    uint64_t buf = d->buf + 0x400 + 0x40ull * (uint32_t)d->intr_idx;
    memset(hv_phys_ptr(&m, buf, 0x40), 0xee, 0x40);
    put_trb(d->intr + 16u * (uint32_t)d->intr_idx++, buf, (uint32_t)len, 1u << 10 | 1u << 5);
    return buf;
}
static void ring_intr(Dev *d) {
    wr32(bar + DB + 4u * (uint32_t)d->slot, 3);
    hv_xhci_poll(b.usb);
    sync_events();
}

/* ---- a HID report descriptor, walked ---- */

typedef struct {
    int ok, inputs_bits_id1, feature_bits[8], tip_usages, depth_end;
    int top_page, top_usage;
} HidInfo;

static HidInfo hid_walk(const uint8_t *p, int n) {
    HidInfo h = {.ok = 1};
    int page = 0, size = 0, count = 0, id = 0, depth = 0, first = 1;
    for (int i = 0; i < n;) {
        uint8_t pre = p[i];
        int sz = pre & 3 ? (pre & 3) == 3 ? 4 : pre & 3 : 0, type = (pre >> 2) & 3, tag = pre >> 4;
        if (pre == 0xfe || i + 1 + sz > n) { h.ok = 0; break; }
        uint32_t v = 0;
        for (int k = 0; k < sz; k++) v |= (uint32_t)p[i + 1 + k] << (8 * k);
        if (type == 1) {
            if (tag == 0) page = (int)v;
            else if (tag == 7) size = (int)v;
            else if (tag == 8) id = (int)v;
            else if (tag == 9) count = (int)v;
        } else if (type == 2) {
            if (tag == 0) {
                if (first) h.top_page = page, h.top_usage = (int)v, first = 0;
                if (page == 0x0d && v == 0x42) h.tip_usages++;
            }
        } else if (type == 0) {
            if (tag == 0xa) depth++;
            else if (tag == 0xc && --depth < 0) h.ok = 0;
            else if (tag == 8 && id == 1) h.inputs_bits_id1 += size * count;
            else if (tag == 0xb && id < 8) h.feature_bits[id] += size * count;
        }
        i += 1 + sz;
    }
    h.depth_end = depth;
    return h;
}

/* A full enumeration as xhci_hcd and usbhid do it. Fills what the caller needs to check. */
typedef struct {
    uint8_t dev_desc[18], cfg[34], report[2048];
    int report_len, cfg_report_len;
    char product[64];
    HidInfo hid;
} Enum;

static int enumerate(Dev *d, int port, Enum *e, int maxpkt) {
    uint32_t sc = portsc(port);
    if (!(sc & CCS)) return -10;
    port_ack(port, CSC | PR); /* hub driver: ack the change, reset the port */
    port_ack(port, PRC);
    if (!(portsc(port) & PED)) return -11;
    int cc = address(d, port);
    if (cc != 1) return -cc;
    uint8_t tmp[300];
    if (control(d, 0x80, 6, 1 << 8, 0, 18, NULL, e->dev_desc) != 18) return -12;
    if (control(d, 0x80, 6, 2 << 8, 0, 9, NULL, tmp) != 9) return -13;
    int total = tmp[2] | tmp[3] << 8;
    if (total != 34 || control(d, 0x80, 6, 2 << 8, 0, (uint16_t)total, NULL, e->cfg) != total) return -14;
    int idx = e->dev_desc[15];
    if (control(d, 0x80, 6, (uint16_t)(3 << 8 | idx), 0x0409, 255, NULL, tmp) < 2) return -15;
    int sl = tmp[0], k = 0;
    for (int i = 2; i + 1 < sl && k < 63; i += 2) e->product[k++] = (char)tmp[i];
    e->product[k] = 0;
    e->cfg_report_len = e->cfg[25] | e->cfg[26] << 8;
    if (control(d, 0x81, 6, 0x22 << 8, 0, (uint16_t)e->cfg_report_len, NULL, e->report) != e->cfg_report_len) return -16;
    e->report_len = e->cfg_report_len;
    e->hid = hid_walk(e->report, e->report_len);
    if (configure_intr(d, maxpkt) != 1) return -17;
    if (control(d, 0x00, 9, 1, 0, 0, NULL, NULL) != 0) return -18; /* SET_CONFIGURATION */
    return 0;
}

static uint64_t erst_pa;

/* HCRST, then the rings again from the start. The controller is left halted. */
static void restart(void) {
    memset(hv_phys_ptr(&m, cmd_ring, 0x1000), 0, 0x1000);
    memset(hv_phys_ptr(&m, evring, MAX_EV * 16), 0, MAX_EV * 16);
    nev = cmd_idx = 0;
    wr32(bar + OP, 2); /* HCRST */
    wr64(bar + OP + 0x30, dcbaa);
    wr64(bar + OP + 0x18, cmd_ring | 1);
    wr32(bar + RT + 0x28, 1);
    wr32(bar + RT + 0x30, (uint32_t)erst_pa);
    wr32(bar + RT + 0x34, 0);
}

static void bring_up(void) {
    uint64_t cfg = VIRT_PCIE_ECAM + (4ull << 15);
    bar = VIRT_PCIE_MMIO + 0x100000;
    wr32(cfg + 0x10, (uint32_t)bar);
    wr32(cfg + 0x14, 0);
    wr32(cfg + 0x04, 0x6);
    mem_next = VIRT_MEM + 0x200000;
    dcbaa = alloc(0x1000);
    cmd_ring = alloc(0x1000);
    uint64_t erst = alloc(0x1000);
    evring = alloc(MAX_EV * 16);
    wr64(erst, evring);
    wr32(erst + 8, MAX_EV);
    erst_pa = erst;
    restart();
}

static uint32_t le16(const uint8_t *p) { return p[0] | p[1] << 8; }

/* A touch report: ID 1, ten (tip, ID, X, Y) entries, scan time, count. */
static void check_entry(const uint8_t *r, int k, int tip, int id, int x, int y, const char *what) {
    const uint8_t *e = r + 1 + 6 * k;
    char w[96];
    snprintf(w, sizeof w, "%s: entry %d tip", what, k);
    check(w, e[0], (uint64_t)tip);
    snprintf(w, sizeof w, "%s: entry %d contact ID", what, k);
    check(w, e[1], (uint64_t)id);
    snprintf(w, sizeof w, "%s: entry %d X", what, k);
    check(w, le16(e + 2), (uint64_t)x);
    snprintf(w, sizeof w, "%s: entry %d Y", what, k);
    check(w, le16(e + 4), (uint64_t)y);
}

static void check_zero_tail(const uint8_t *r, int from_entry, const char *what) {
    int z = 1;
    for (int i = 1 + 6 * from_entry; i < 61; i++) z &= r[i] == 0;
    check(what, z, 1);
}

static void test_touch_and_mouse(void) {
    /* Before the controller runs: four ports, ports 3 and 4 powered and empty. */
    uint32_t hcs1 = rd32(bar + 4);
    check("MaxPorts is 4", hcs1 >> 24, 4);
    uint32_t proto = rd32(bar + XECP + 8);
    check("USB 2 protocol starts at port 1", proto & 0xff, 1);
    check("USB 2 protocol covers 4 ports", (proto >> 8) & 0xff, 4);
    check("port 1 connected", portsc(1) & CCS, CCS);
    check("port 2 connected", portsc(2) & CCS, CCS);
    check("port 3 powered", portsc(3) & PP, PP);
    check("port 3 empty", portsc(3) & (CCS | CSC), 0);
    check("port 4 powered", portsc(4) & PP, PP);
    check("port 4 empty", portsc(4) & (CCS | CSC), 0);

    wr32(bar + OP, 1); /* run */
    sync_events();
    check("run: port events for ports 1 and 2 only", count_events(0, 34, 1) + count_events(0, 34, 2), 2);
    check("run: none for port 3 or 4", count_events(0, 34, 3) + count_events(0, 34, 4), 0);
    port_ack(1, CSC | PR), port_ack(1, PRC);
    port_ack(2, CSC | PR), port_ack(2, PRC);

    /* Input before a plug is dropped. */
    hv_xhci_remote_touch(b.usb, 0, 0, 10, 10);
    hv_xhci_remote_touch_frame(b.usb);
    hv_xhci_remote_mouse(b.usb, 5, 5, 1, 120, 0);

    /* Plug the touchscreen: nothing until the CPU thread polls. */
    int mark = now_events();
    hv_xhci_plug(b.usb, 3, 1);
    sync_events();
    check("plug alone posts nothing", nev - mark, 0);
    hv_xhci_poll(b.usb);
    sync_events();
    check("plug: one port status event for port 3", count_events(mark, 34, 3), 1);
    check("plug: none for port 4", count_events(mark, 34, 4), 0);
    check("port 3 connected, changed, powered", portsc(3) & (CCS | CSC | PP), CCS | CSC | PP);
    check("port 3 is full speed", (portsc(3) >> 10) & 0xf, 1);
    check("port 4 still empty", portsc(4) & CCS, 0);

    Dev ts;
    Enum te;
    check("touchscreen enumerates", (uint64_t)(int64_t)enumerate(&ts, 3, &te, 64), 0);
    check("device: vendor 0x1209", le16(te.dev_desc + 8), 0x1209);
    check("device: product 0x0001", le16(te.dev_desc + 10), 0x0001);
    check("device: class per interface", te.dev_desc[4], 0);
    check("device: no manufacturer string", te.dev_desc[14], 0);
    check("product string", strcmp(te.product, "Tuxedo Remote Touchscreen") == 0, 1);
    check("config: one HID interface", te.cfg[9 + 5], 3);
    check("config: endpoint 1 IN", te.cfg[29], 0x81);
    check("config: interrupt, 64 bytes", te.cfg[30] | le16(te.cfg + 31) << 8, 3 | 64 << 8);
    check("HID descriptor length matches the report descriptor", te.cfg_report_len, te.report_len);
    check("report descriptor is balanced", te.hid.ok && te.hid.depth_end == 0, 1);
    check("report descriptor: digitizer", te.hid.top_page, 0x0d);
    check("report descriptor: touch screen", te.hid.top_usage, 0x04);
    check("report descriptor: 10 contacts", te.hid.tip_usages, 10);
    check("input report 1 is 63 bytes after its ID", te.hid.inputs_bits_id1, 63 * 8);
    check("feature 2 is a byte", te.hid.feature_bits[2], 8);
    check("feature 3 is the 256 byte blob", te.hid.feature_bits[3], 256 * 8);
    uint8_t rep[300];
    check("GET_REPORT feature 2: contact maximum 10", (uint64_t)(int64_t)control(&ts, 0xa1, 1, 3 << 8 | 2, 0, 2, NULL, rep), 2);
    check("  value", rep[0] << 8 | rep[1], 0x020a);
    check("GET_REPORT feature 3: the blob", (uint64_t)(int64_t)control(&ts, 0xa1, 1, 3 << 8 | 3, 0, 257, NULL, rep), 257);
    check("GET_REPORT of an unknown feature stalls", (uint64_t)(int64_t)control(&ts, 0xa1, 1, 3 << 8 | 9, 0, 2, NULL, rep) != 2, 1);

    /* Touch reports. */
    hv_xhci_remote_touch(b.usb, 0, 0, 100, 200);
    hv_xhci_remote_touch(b.usb, 3, 0, 32767, 5);
    sync_events();
    uint64_t b0 = post_in(&ts, 64), b1 = post_in(&ts, 64), b2 = post_in(&ts, 64), b3 = post_in(&ts, 64);
    mark = now_events();
    ring_intr(&ts);
    check("a contact alone sends nothing until the frame", xfer_events(mark, ts.slot, 3, 1), 0);
    hv_xhci_remote_touch_frame(b.usb);
    hv_xhci_poll(b.usb);
    sync_events();
    check("frame: one transfer completes", xfer_events(mark, ts.slot, 3, 1), 1);
    uint8_t r[64];
    hv_phys_read(&m, b0, r, 64);
    check("report ID 1", r[0], 1);
    check_entry(r, 0, 1, 1, 100, 200, "down");
    check_entry(r, 1, 1, 4, 32767, 5, "down");
    check_zero_tail(r, 2, "down: unused entries are zero");
    check("down: contact count 2", r[63], 2);

    hv_xhci_remote_touch(b.usb, 0, 1, 300, 400);
    hv_xhci_remote_touch_frame(b.usb);
    hv_xhci_poll(b.usb);
    hv_phys_read(&m, b1, r, 64);
    check_entry(r, 0, 1, 1, 300, 400, "move");
    check_entry(r, 1, 1, 4, 32767, 5, "move");
    check("move: contact count 2", r[63], 2);

    hv_xhci_remote_touch(b.usb, 0, 2, 0, 0);
    hv_xhci_remote_touch_frame(b.usb);
    hv_xhci_poll(b.usb);
    hv_phys_read(&m, b2, r, 64);
    check_entry(r, 0, 0, 1, 300, 400, "up of contact 0 (last position)");
    check_entry(r, 1, 1, 4, 32767, 5, "up of contact 0: contact 3 stays");
    hv_xhci_remote_touch_frame(b.usb);
    hv_xhci_poll(b.usb);
    hv_phys_read(&m, b3, r, 64);
    check_entry(r, 0, 1, 4, 32767, 5, "after the lift: only contact 3");
    check("after the lift: count 1", r[63], 1);
    sync_events();
    check("4 transfers done", xfer_events(mark, ts.slot, 3, 1), 4);

    /* Cancel lifts what is down; a contact lifted before the guest saw it is not reported. */
    hv_xhci_remote_touch(b.usb, 5, 0, 1, 2);
    hv_xhci_remote_touch(b.usb, 5, 2, 1, 2);
    hv_xhci_remote_touch_cancel(b.usb);
    uint64_t b4 = post_in(&ts, 64), b5 = post_in(&ts, 64);
    mark = now_events();
    ring_intr(&ts);
    check("cancel: one report, for contact 3's lift", xfer_events(mark, ts.slot, 3, 1), 1);
    hv_phys_read(&m, b4, r, 64);
    check_entry(r, 0, 0, 4, 32767, 5, "cancel");
    check("cancel: count 1", r[63], 1);
    hv_xhci_remote_touch_frame(b.usb);
    hv_xhci_poll(b.usb);
    sync_events();
    check("an empty frame sends nothing", xfer_events(mark, ts.slot, 3, 1), 1);
    (void)b5;

    /* Port 4: the mouse, enumerated while the touchscreen stays. */
    mark = now_events();
    hv_xhci_plug(b.usb, 4, 1);
    hv_xhci_poll(b.usb);
    sync_events();
    check("plug mouse: event for port 4", count_events(mark, 34, 4), 1);
    Dev ms;
    Enum me;
    check("mouse enumerates", (uint64_t)(int64_t)enumerate(&ms, 4, &me, 8), 0);
    check("the mouse has its own slot", ms.slot != ts.slot, 1);
    check("mouse product string", strcmp(me.product, "Tuxedo Remote Mouse") == 0, 1);
    check("mouse report descriptor balanced", me.hid.ok && me.hid.depth_end == 0, 1);
    check("mouse input report 1 is 7 bytes after its ID", me.hid.inputs_bits_id1, 7 * 8);
    check("mouse feature 2 is a byte", me.hid.feature_bits[2], 8);
    check("mouse top usage is generic desktop mouse", me.hid.top_page << 8 | me.hid.top_usage, 0x0102);
    check("mouse endpoint is interrupt IN, 8 bytes", me.cfg[29] | me.cfg[30] << 8 | le16(me.cfg + 31) << 16, 0x81 | 3 << 8 | 8 << 16);
    check("GET_REPORT feature 2: multipliers off", (uint64_t)(int64_t)control(&ms, 0xa1, 1, 3 << 8 | 2, 0, 2, NULL, rep), 2);
    check("  value", rep[0] << 8 | rep[1], 0x0200);

    /* Without the multiplier, a wheel report is a whole notch and remainders carry over. */
    uint64_t m0 = post_in(&ms, 8), m1 = post_in(&ms, 8);
    mark = now_events();
    hv_xhci_remote_mouse(b.usb, 0, 0, 0, 60, 0);
    ring_intr(&ms);
    check("half a notch sends nothing", xfer_events(mark, ms.slot, 3, 1), 0);
    hv_xhci_remote_mouse(b.usb, 0, 0, 0, 60, -150);
    ring_intr(&ms);
    check("two halves make one notch", xfer_events(mark, ms.slot, 3, 1), 1);
    uint8_t mr[8];
    hv_phys_read(&m, m0, mr, 8);
    check("notch: ID, buttons, X, Y", le16(mr + 0) | (uint64_t)le16(mr + 2) << 16 | (uint64_t)le16(mr + 4) << 32, 0x0000000000000001ull);
    check("notch: wheel 1", mr[6], 1);
    check("pan -150: one notch left, -30 kept", mr[7], 0xff);
    hv_xhci_remote_mouse(b.usb, 0, 0, 0, 0, -90);
    ring_intr(&ms);
    hv_phys_read(&m, m1, mr, 8);
    check("-30 and -90 make another pan notch", mr[7], 0xff);
    check("  and no wheel", mr[6], 0);

    /* The guest sets the multipliers (SET_REPORT feature 2: wheel and pan on): units are 1/120. */
    uint8_t on[2] = {2, 0x05}, off[2] = {2, 0x00};
    use_idt = 0;
    check("SET_REPORT feature 2 (data by pointer): all off", (uint64_t)(int64_t)control(&ms, 0x21, 9, 3 << 8 | 2, 0, 2, off, NULL), 0);
    check("  GET_REPORT reads 0", (uint64_t)(int64_t)control(&ms, 0xa1, 1, 3 << 8 | 2, 0, 2, NULL, rep), 2);
    check("  value", rep[0] << 8 | rep[1], 0x0200);
    use_idt = 1;
    check("SET_REPORT feature 2 (immediate data, as Linux sends it)", (uint64_t)(int64_t)control(&ms, 0x21, 9, 3 << 8 | 2, 0, 2, on, NULL), 0);
    check("GET_REPORT feature 2: multipliers on", (uint64_t)(int64_t)control(&ms, 0xa1, 1, 3 << 8 | 2, 0, 2, NULL, rep), 2);
    check("  value", rep[0] << 8 | rep[1], 0x0205);
    uint64_t h0 = post_in(&ms, 8), h1 = post_in(&ms, 8), h2 = post_in(&ms, 8), h3 = post_in(&ms, 8);
    mark = now_events();
    hv_xhci_remote_mouse(b.usb, 5, -3, 0x01, 120, -60);
    ring_intr(&ms);
    check("hi-res move: one transfer", xfer_events(mark, ms.slot, 3, 1), 1);
    hv_phys_read(&m, h0, mr, 8);
    check("move: report ID 1", mr[0], 1);
    check("move: left button", mr[1], 1);
    check("move: dx 5", le16(mr + 2), 5);
    check("move: dy -3", le16(mr + 4), 0xfffd);
    check("move: wheel 120", mr[6], 120);
    check("move: pan -60", mr[7], 0xc4);
    hv_xhci_remote_mouse(b.usb, 40000, -40000, 0x1f, 200, 0);
    ring_intr(&ms);
    hv_phys_read(&m, h1, mr, 8);
    check("big move: buttons 0x1f", mr[1], 0x1f);
    check("big move: dx clamped to 32767", le16(mr + 2), 32767);
    check("big move: dy clamped to -32767", le16(mr + 4), 0x8001);
    check("big move: wheel clamped to 127", mr[6], 127);
    hv_phys_read(&m, h2, mr, 8);
    check("the rest: dx 7233", le16(mr + 2), 7233);
    check("the rest: dy -7233", le16(mr + 4), (uint32_t)(-7233) & 0xffff);
    check("the rest: wheel 73", mr[6], 73);
    check("the rest: buttons held", mr[1], 0x1f);
    hv_xhci_remote_mouse(b.usb, 0, 0, 0, 0, 0);
    ring_intr(&ms);
    hv_phys_read(&m, h3, mr, 8);
    check("release: buttons 0", mr[1], 0);
    check("release: no motion", le16(mr + 2) | le16(mr + 4) | mr[6] | mr[7], 0);

    /* Unplug the touchscreen with a report queued: the event, the state, and no late completion. */
    uint64_t late = post_in(&ts, 64);
    hv_xhci_remote_touch(b.usb, 1, 0, 7, 7);
    hv_xhci_remote_touch_frame(b.usb); /* queued, not yet taken */
    mark = now_events();
    hv_xhci_plug(b.usb, 3, 0);
    hv_xhci_poll(b.usb);
    sync_events();
    check("unplug: event for port 3", count_events(mark, 34, 3), 1);
    check("unplug: CCS and PED clear", portsc(3) & (CCS | PED), 0);
    check("unplug: CSC set", portsc(3) & CSC, CSC);
    check("unplug: port 4 untouched", portsc(4) & CCS, CCS);
    check("the queued report was not delivered", xfer_events(mark, ts.slot, 3, 1), 0);
    check("no late data in the guest buffer", rd32(late), 0xeeeeeeee);
    port_ack(3, CSC);
    wr32(bar + DB + 4u * (uint32_t)ts.slot, 3); /* the guest rings the old endpoint */
    hv_xhci_poll(b.usb);
    sync_events();
    check("a doorbell for the old endpoint completes nothing", xfer_events(mark, ts.slot, 3, 1), 0);
    hv_xhci_remote_touch(b.usb, 2, 0, 9, 9);
    hv_xhci_remote_touch_frame(b.usb); /* dropped: no device */
    hv_xhci_poll(b.usb);
    check("input while unplugged is dropped", rd32(late), 0xeeeeeeee);

    /* Address Device on a port that has lost its device fails. */
    Dev ghost;
    check("Address Device for an unplugged port fails (transaction error)", (uint64_t)address(&ghost, 3), 4);
    check("Disable Slot (ghost)", (uint64_t)command(10u << 10 | (uint32_t)ghost.slot << 24, 0, NULL), 1);

    /* Plug again without the guest freeing the old slot: a new slot, and the old one stays dead. */
    mark = now_events();
    hv_xhci_plug(b.usb, 3, 1);
    hv_xhci_poll(b.usb);
    sync_events();
    check("re-plug: event for port 3", count_events(mark, 34, 3), 1);
    check("re-plug: CCS and CSC", portsc(3) & (CCS | CSC), CCS | CSC);
    Dev ts2;
    Enum te2;
    check("touchscreen enumerates again", (uint64_t)(int64_t)enumerate(&ts2, 3, &te2, 64), 0);
    check("on a new slot", ts2.slot != ts.slot, 1);
    check("the same descriptors", memcmp(te.report, te2.report, (size_t)te.report_len) == 0 && te.report_len == te2.report_len, 1);
    uint64_t n0 = post_in(&ts2, 64);
    hv_xhci_remote_touch(b.usb, 0, 0, 11, 22);
    hv_xhci_remote_touch_frame(b.usb);
    mark = now_events();
    ring_intr(&ts2);
    check("re-plug: the report arrives on the new slot", xfer_events(mark, ts2.slot, 3, 1), 1);
    hv_phys_read(&m, n0, r, 64);
    check_entry(r, 0, 1, 1, 11, 22, "re-plug");
    check("re-plug: nothing of the earlier contacts", r[63], 1);
    check("old slot's transfer never completes", xfer_events(mark, ts.slot, 3, 1), 0);
    check("Disable Slot (old touchscreen slot)", (uint64_t)command(10u << 10 | (uint32_t)ts.slot << 24, 0, NULL), 1);

    /* Off and on again before the CPU thread looks: the guest still sees a new device. */
    mark = now_events();
    hv_xhci_plug(b.usb, 3, 0);
    hv_xhci_plug(b.usb, 3, 1);
    hv_xhci_poll(b.usb);
    sync_events();
    check("off and on: one event for port 3", count_events(mark, 34, 3), 1);
    check("off and on: connected with a change", portsc(3) & (CCS | CSC), CCS | CSC);
    uint64_t stale = post_in(&ts2, 64);
    wr32(bar + DB + 4u * (uint32_t)ts2.slot, 3);
    hv_xhci_poll(b.usb);
    sync_events();
    check("off and on: the old device is gone", rd32(stale), 0xeeeeeeee);
    port_ack(3, CSC);
    check("Disable Slot (second touchscreen slot)", (uint64_t)command(10u << 10 | (uint32_t)ts2.slot << 24, 0, NULL), 1);
    Dev ts3;
    Enum te3;
    check("touchscreen enumerates a third time", (uint64_t)(int64_t)enumerate(&ts3, 3, &te3, 64), 0);

    /* The mouse: unplug, free the slot, plug, and find the multipliers back at their defaults. */
    hv_xhci_plug(b.usb, 4, 0);
    hv_xhci_poll(b.usb);
    sync_events();
    check("mouse unplugged", portsc(4) & CCS, 0);
    check("Disable Slot (mouse)", (uint64_t)command(10u << 10 | (uint32_t)ms.slot << 24, 0, NULL), 1);
    port_ack(4, CSC);
    hv_xhci_plug(b.usb, 4, 1);
    hv_xhci_poll(b.usb);
    sync_events();
    Dev ms2;
    Enum me2;
    check("mouse enumerates again", (uint64_t)(int64_t)enumerate(&ms2, 4, &me2, 8), 0);
    check("GET_REPORT feature 2: multipliers off again", (uint64_t)(int64_t)control(&ms2, 0xa1, 1, 3 << 8 | 2, 0, 2, NULL, rep), 2);
    check("  value", rep[0] << 8 | rep[1], 0x0200);
    uint64_t q0 = post_in(&ms2, 8);
    mark = now_events();
    hv_xhci_remote_mouse(b.usb, -2, 4, 0x02, 0, 0);
    ring_intr(&ms2);
    check("the new mouse works", xfer_events(mark, ms2.slot, 3, 1), 1);
    hv_phys_read(&m, q0, mr, 8);
    check("  right button, dx -2, dy 4", mr[1] | le16(mr + 2) << 8 | (uint64_t)le16(mr + 4) << 24, 0x02ull | 0xfffeull << 8 | 4ull << 24);

    /* Both away. */
    mark = now_events();
    hv_xhci_plug(b.usb, 3, 0);
    hv_xhci_plug(b.usb, 4, 0);
    hv_xhci_poll(b.usb);
    sync_events();
    check("both away: one event each", count_events(mark, 34, 3) + count_events(mark, 34, 4), 2);
}

/* ---- the touchscreen repeats its report while a contact is down ---- */

/* hid-multitouch lets go of every contact 100 ms after a report if no other comes (MT_QUIRK_STICKY_FINGERS),
   so the device reports a held contact on its own. The clock is the test's: it moves only when told. */
static uint64_t fake_ticks = 24000000;
static uint64_t fake_clock(void) { return fake_ticks; }
static uint64_t ms_ticks(unsigned ms) {
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    return (uint64_t)ms * 1000000 * tb.denom / tb.numer;
}
static void advance_ms(unsigned ms) { fake_ticks += ms_ticks(ms); }
static unsigned queued(void) { return b.usb->rq[0].tail - b.usb->rq[0].head; }

static uint64_t rbuf;
static int rbuf_n;
/* One transfer for the next report, its buffer taken in order from rbuf. */
static uint64_t post_rep(Dev *d) {
    uint64_t buf = rbuf + 64ull * (uint32_t)rbuf_n++;
    memset(hv_phys_ptr(&m, buf, 64), 0xee, 64);
    put_trb(d->intr + 16u * (uint32_t)d->intr_idx++, buf, 64, 1u << 10 | 1u << 5);
    return buf;
}
static void rep_at(uint64_t buf, uint8_t *r) { hv_phys_read(&m, buf, r, 64); }
static int done_events(int since, const Dev *d) { return xfer_events(since, d->slot, 3, 1); }

static void test_repeat(void) {
    wr32(bar + OP, 0);
    restart();
    wr32(bar + OP, 1);
    sync_events();
    rbuf = alloc(0x3000);
    hv_xhci_plug(b.usb, 3, 1);
    hv_xhci_poll(b.usb);
    sync_events();
    Dev t;
    Enum te;
    check("repeat: the touchscreen enumerates", (uint64_t)(int64_t)enumerate(&t, 3, &te, 64), 0);
    check("repeat: nothing is due while no contact is down", hv_xhci_next_due(b.usb), 0);
    const uint64_t P = ms_ticks(16);
    uint8_t r[64];

    /* One contact down: the report goes out at the frame, then every 16 ms with a newer scan time. */
    uint64_t r0 = post_rep(&t);
    for (int i = 0; i < 12; i++) post_rep(&t);
    hv_xhci_remote_touch(b.usb, 2, 0, 100, 200);
    hv_xhci_remote_touch_frame(b.usb);
    int mark = now_events();
    ring_intr(&t);
    check("frame: one report", done_events(mark, &t), 1);
    uint64_t t0 = fake_ticks;
    check("frame: the repeat is due one scan later", hv_xhci_next_due(b.usb), t0 + P);
    check("the board's tick returns the repeat's time as its deadline", m.tick(&m, &cpus[0]), t0 + P);
    rep_at(r0, r);
    check_entry(r, 0, 1, 3, 100, 200, "frame");
    uint32_t scan0 = le16(r + 61);
    advance_ms(15);
    ring_intr(&t);
    check("15 ms: no repeat yet", done_events(mark, &t), 1);
    advance_ms(1);
    ring_intr(&t);
    check("16 ms: one repeat", done_events(mark, &t), 2);
    rep_at(r0 + 64, r);
    check_entry(r, 0, 1, 3, 100, 200, "repeat");
    check("repeat: contact count 1", r[63], 1);
    uint32_t d = (le16(r + 61) - scan0) & 0xffff;
    check("repeat: the scan time is 16 ms later (100 us units)", d >= 159 && d <= 161, 1);
    check("repeat: the next one is due one scan after the beat", hv_xhci_next_due(b.usb), t0 + 2 * P);
    for (int i = 2; i < 11; i++) { /* the beat holds: 9 more, each on time */
        advance_ms(16);
        ring_intr(&t);
        check("beat: one report a scan", done_events(mark, &t), i + 1);
        check("beat: next due on the beat", hv_xhci_next_due(b.usb), t0 + (uint64_t)(i + 1) * P);
    }
    for (int i = 0; i < 5; i++) ring_intr(&t);
    check("polling again at the same time sends nothing more", done_events(mark, &t), 11);
    advance_ms(20); /* a late poll: one report, and the beat stays */
    ring_intr(&t);
    check("late poll: one report", done_events(mark, &t), 12);
    check("late poll: next due on the old beat", hv_xhci_next_due(b.usb), t0 + 12 * P);
    advance_ms(100); /* a long stall: one report, not six; the beat starts again */
    ring_intr(&t);
    check("stall: one report, not one for each scan missed", done_events(mark, &t), 13);
    check("stall: the beat starts again from now", hv_xhci_next_due(b.usb), fake_ticks + P);

    /* The guest has not taken the last report: no repeat on top, and the deadline moves on. */
    advance_ms(16);
    uint64_t dl = m.tick(&m, &cpus[0]); /* the board's tick polls the device, then asks when it is next wanted */
    check("no transfer posted: the repeat waits in the queue", queued(), 1);
    check("the tick's deadline is ahead of now", dl > fake_ticks, 1);
    for (int i = 0; i < 6; i++) {
        advance_ms(16);
        hv_xhci_poll(b.usb);
    }
    check("six scans later: still one report waiting", queued(), 1);
    check("the deadline is ahead, not stuck in the past", hv_xhci_next_due(b.usb) > fake_ticks, 1);
    uint64_t w0 = post_rep(&t);
    ring_intr(&t);
    check("a transfer takes it", done_events(mark, &t), 14);
    check("and the queue is empty", queued(), 0);
    rep_at(w0, r);
    check_entry(r, 0, 1, 3, 100, 200, "the waiting repeat");

    /* A frame still being made does not split: the repeat says what the last report said. */
    hv_xhci_remote_touch(b.usb, 2, 1, 500, 600);
    advance_ms(16);
    uint64_t h0 = post_rep(&t), h1 = post_rep(&t), h2 = post_rep(&t);
    ring_intr(&t);
    rep_at(h0, r);
    check_entry(r, 0, 1, 3, 100, 200, "repeat before the frame: the old position");
    hv_xhci_remote_touch_frame(b.usb);
    ring_intr(&t);
    rep_at(h1, r);
    check_entry(r, 0, 1, 3, 500, 600, "the frame");
    check("a frame moves the beat", hv_xhci_next_due(b.usb), fake_ticks + P);

    /* Two contacts repeat together; a lift goes out once and is not repeated. */
    hv_xhci_remote_touch(b.usb, 4, 0, 7, 8);
    hv_xhci_remote_touch_frame(b.usb);
    hv_xhci_remote_touch(b.usb, 2, 2, 0, 0);
    hv_xhci_remote_touch_frame(b.usb);
    advance_ms(16);
    uint64_t l0 = post_rep(&t), l1 = post_rep(&t);
    ring_intr(&t);
    rep_at(h2, r);
    check_entry(r, 0, 1, 3, 500, 600, "two down: contact 3");
    check_entry(r, 1, 1, 5, 7, 8, "two down: contact 5");
    check("two down: count 2", r[63], 2);
    rep_at(l0, r);
    check_entry(r, 0, 0, 3, 500, 600, "lift of contact 3");
    check_entry(r, 1, 1, 5, 7, 8, "lift of contact 3: contact 5 stays");
    check("lift: count 2", r[63], 2);
    rep_at(l1, r);
    check_entry(r, 0, 1, 5, 7, 8, "repeat after the lift: only contact 5");
    check("repeat after the lift: count 1", r[63], 1);

    /* The last lift ends it: one report, then nothing. */
    hv_xhci_remote_touch(b.usb, 4, 2, 0, 0);
    hv_xhci_remote_touch_frame(b.usb);
    uint64_t e0 = post_rep(&t);
    ring_intr(&t);
    int before = done_events(mark, &t);
    rep_at(e0, r);
    check_entry(r, 0, 0, 5, 7, 8, "the last lift");
    check("after the last lift: nothing is due", hv_xhci_next_due(b.usb), 0);
    for (int i = 0; i < 10; i++) {
        advance_ms(16);
        ring_intr(&t);
    }
    check("no report after the lift, in ten scans", done_events(mark, &t), before);
    check("and the queue is empty", queued(), 0);

    /* A contact down and up before any frame needs no report, and nothing repeats for it. */
    hv_xhci_remote_touch(b.usb, 6, 0, 1, 1);
    hv_xhci_remote_touch(b.usb, 6, 2, 1, 1);
    hv_xhci_remote_touch_frame(b.usb);
    advance_ms(48);
    ring_intr(&t);
    check("down and up before a frame: no report, nothing due", queued() == 0 && hv_xhci_next_due(b.usb) == 0, 1);

    /* A full queue: the lift is kept and goes out as soon as there is room. */
    rbuf_n = 0;
    mark = now_events();
    hv_xhci_remote_touch(b.usb, 1, 0, 1, 1);
    hv_xhci_remote_touch_frame(b.usb);
    for (int i = 2; i <= HV_REMOTE_REPORTS; i++) {
        hv_xhci_remote_touch(b.usb, 1, 1, i, i);
        hv_xhci_remote_touch_frame(b.usb);
    }
    check("the queue is full", queued(), HV_REMOTE_REPORTS);
    hv_xhci_remote_touch(b.usb, 1, 2, 0, 0);
    hv_xhci_remote_touch_frame(b.usb);
    check("the lift found no room: the queue is as it was", queued(), HV_REMOTE_REPORTS);
    check("the lift is owed: the poll has work", hv_xhci_next_due(b.usb) != 0, 1);
    for (int i = 0; i < 4; i++) {
        advance_ms(16);
        hv_xhci_poll(b.usb);
    }
    check("still full: nothing queued past the end", queued(), HV_REMOTE_REPORTS);
    uint64_t f0 = post_rep(&t);
    ring_intr(&t);
    check("one transfer: one report out", done_events(mark, &t), 1);
    check("and the lift took the place it left", queued(), HV_REMOTE_REPORTS);
    uint64_t last = f0;
    for (int i = 0; i < HV_REMOTE_REPORTS; i++) last = post_rep(&t); /* 127 and the lift */
    ring_intr(&t);
    check("every report reached the guest, the lift last", done_events(mark, &t), HV_REMOTE_REPORTS + 1);
    check("the queue is empty", queued(), 0);
    rep_at(f0, r);
    check_entry(r, 0, 1, 2, 1, 1, "the first of them: the down");
    rep_at(last, r);
    check_entry(r, 0, 0, 2, HV_REMOTE_REPORTS, HV_REMOTE_REPORTS, "the last of them: the lift");
    check("the lift: count 1", r[63], 1);
    check("after the lift: nothing is due", hv_xhci_next_due(b.usb), 0);

    /* An unplug takes the held contact and the repeat with it. */
    hv_xhci_remote_touch(b.usb, 0, 0, 5, 5);
    hv_xhci_remote_touch_frame(b.usb);
    check("a held contact: a repeat is due", hv_xhci_next_due(b.usb) != 0, 1);
    hv_xhci_plug(b.usb, 3, 0);
    hv_xhci_poll(b.usb);
    check("unplug: nothing is due", hv_xhci_next_due(b.usb), 0);
    advance_ms(100);
    hv_xhci_poll(b.usb);
    check("unplug: no report queued later", queued(), 0);
}

/* A plug before the controller starts shows when it does, and a reset keeps what was asked for. */
static void test_plug_before_run(void) {
    wr32(bar + OP, 0);
    hv_xhci_plug(b.usb, 4, 1);
    hv_xhci_poll(b.usb);
    check("a plug applies while halted", portsc(4) & (CCS | CSC), CCS | CSC);
    restart();
    check("HCRST keeps the requested plug", portsc(4) & CCS, CCS);
    check("HCRST leaves port 3 empty", portsc(3) & CCS, 0);
    wr32(bar + OP, 1);
    sync_events();
    check("run: an event for port 4", count_events(0, 34, 4), 1);
    check("run: none for port 3", count_events(0, 34, 3), 0);
    hv_xhci_plug(b.usb, 4, 0);
    hv_xhci_plug(b.usb, 9, 1); /* out of range: ignored */
    hv_xhci_plug(b.usb, 1, 0); /* a fixed device: ignored */
    hv_xhci_poll(b.usb);
    check("ports 1 and 2 cannot be unplugged", portsc(1) & portsc(2) & CCS, CCS);
    check("port 4 was unplugged", portsc(4) & CCS, 0);
    wr32(bar + OP, 0);
}

/* Shut Down's last resort on an old guest is Ctrl-Alt-Del (host/vm.c). */
static void test_ctrl_alt_del(void) {
    static const uint16_t codes[] = {29, 56, 111};
    for (int i = 0; i < 3; i++) hv_xhci_key_linux(b.usb, codes[i], 1);
    check("Ctrl and Alt in the report", b.usb->state[0], 0x05);
    check("Delete in the report", b.usb->state[2], 0x4c);
    for (int i = 0; i < 3; i++) hv_xhci_key_linux(b.usb, codes[i], 0);
    check("all let go", b.usb->state[0] | b.usb->state[2], 0);
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    alarm(60);
    if (!mkdtemp(dir)) return 1;
    setenv("HV_RAM_NO_LEDGER", "1", 1);
    setenv("HV_NO_SOUND", "1", 1);
    char disk_path[256];
    snprintf(disk_path, sizeof disk_path, "%s/root", dir);
    int fd = open(disk_path, O_CREAT | O_TRUNC | O_RDWR, 0600);
    if (fd < 0 || ftruncate(fd, 1 << 20)) return 1;
    close(fd);
    static HvDisk root = {.fd = -1, .wfd = -1};
    static const uint8_t mac[6] = {0x52, 0x54, 0x00, 0x12, 0x34, 0x56};
    if (hv_disk_open(&root, disk_path, 0, 0) != 0 || hv_machine_init(&m, 4 << 20) != 0 ||
        hv_virt_create(&b, &m, cpus, 4, 64ull << 20, &root, mac, 0) != 0) {
        printf("cannot build the board\n");
        return 1;
    }
    hv_virt_reset(&b);
    bring_up();
    b.usb->clock = fake_clock; /* the repeat is timed by the test, never by the host clock */
    test_touch_and_mouse();
    test_plug_before_run();
    test_repeat();
    test_ctrl_alt_del();
    hv_virt_destroy(&b);
    hv_machine_free(&m);
    hv_disk_close(&root);
    char cmd[300];
    snprintf(cmd, sizeof cmd, "rm -rf %s", dir);
    if (system(cmd)) {}
    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}
