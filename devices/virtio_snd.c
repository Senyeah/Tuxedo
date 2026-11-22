/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "virtio_snd.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define CTLQ 0
#define EVENTQ 1
#define TXQ 2
#define RXQ 3

/* request codes */
#define R_JACK_INFO 1
#define R_JACK_REMAP 2
#define R_PCM_INFO 0x0100
#define R_PCM_SET_PARAMS 0x0101
#define R_PCM_PREPARE 0x0102
#define R_PCM_RELEASE 0x0103
#define R_PCM_START 0x0104
#define R_PCM_STOP 0x0105
#define R_CHMAP_INFO 0x0200
/* status codes */
#define S_OK 0x8000
#define S_BAD_MSG 0x8001
#define S_NOT_SUPP 0x8002

#define CHMAP_FL 3
#define CHMAP_FR 4

static const struct { const char *id, *title; } DEVS[HV_SND_DEVICES] = {
    {"iphone", "iPhone"}, {"ipad", "iPad"}, {"iphone-display", "iPhone display"}, {"ipad-display", "iPad display"}};
const char *hv_snd_dev_id(int dev) { return dev >= 0 && dev < HV_SND_DEVICES ? DEVS[dev].id : NULL; }
const char *hv_snd_dev_title(int dev) { return dev >= 0 && dev < HV_SND_DEVICES ? DEVS[dev].title : NULL; }
int hv_snd_dev_by_id(const char *id) {
    for (int i = 0; id && i < HV_SND_DEVICES; i++)
        if (!strcmp(id, DEVS[i].id)) return i;
    return -1;
}

static int logging(void) {
    static int on = -1;
    if (on < 0) on = getenv("HV_SND_LOG") != NULL;
    return on;
}

static uint64_t now_ns(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000ull + (uint64_t)ts.tv_nsec;
}

static unsigned format_bytes(unsigned f) {
    return f == HV_VSND_FMT_S16 ? 2 : 4;
}

static uint32_t readable(const HvVirtqElem *e) {
    uint32_t n = 0;
    for (int i = 0; i < e->nseg; i++)
        if (!e->seg[i].write) n += e->seg[i].len;
    return n;
}

static void put32(uint8_t *p, uint32_t v) {
    memcpy(p, &v, 4);
}

/* ---- control elements (VIRTIO_SND_F_CTLS) ---- */

#define R_CTL_INFO 0x0300
#define R_CTL_READ 0x0302
#define R_CTL_WRITE 0x0303
#define EVT_CTL_NOTIFY 0x1200
#define CTL_VOLUME 0 /* control ids */
#define CTL_SWITCH 1
#define CTL_VALUE_BYTES 512 /* struct virtio_snd_ctl_value */

/* struct virtio_snd_ctl_info; the union is 8-byte aligned, as in Linux's header */
typedef struct {
    uint32_t hda_fn_nid, role, type, access, count, index;
    char name[44];
    union {
        struct { uint32_t min, max, step; } integer;
        struct { uint64_t min, max, step; } integer64;
    } value;
} CtlInfo;
_Static_assert(sizeof(CtlInfo) == 96, "virtio_snd_ctl_info is 96 bytes");

static void ctl_info(int cid, CtlInfo *c) {
    memset(c, 0, sizeof *c);
    c->access = 1 << 0 | 1 << 1; /* read, write; no dB scale, so the guest's percent is the device's */
    c->count = 2;
    if (cid == CTL_VOLUME) {
        c->role = 1, c->type = 1; /* volume, integer */
        snprintf(c->name, sizeof c->name, "Master Playback Volume");
        c->value.integer.max = 100, c->value.integer.step = 1;
    } else {
        c->role = 2, c->type = 0; /* mute, boolean */
        snprintf(c->name, sizeof c->name, "Master Playback Switch");
    }
}

/* CTL_NOTIFY for one control, or later when the guest has given no event buffer yet. */
static void send_notify(HvVirtioSnd *d, int cid) {
    HvVirtio *v = &d->vio;
    static HvVirtqElem ev;
    if (!(v->status & 4) || !v->q[EVENTQ].enabled || hv_virtq_pop(v, EVENTQ, &ev) <= 0) {
        d->notify_pending[cid] = 1;
        return;
    }
    uint8_t buf[8] = {0};
    put32(buf, EVT_CTL_NOTIFY);
    buf[4] = (uint8_t)cid; /* le16 control_id, then le16 mask: the value changed */
    buf[6] = 1;
    hv_virtq_write(v, &ev, 0, buf, sizeof buf);
    hv_virtq_push(v, EVENTQ, &ev, sizeof buf);
    hv_virtio_interrupt(v);
    d->notify_pending[cid] = 0;
}

static void flush_notify(HvVirtioSnd *d) {
    for (int cid = 0; cid < 2; cid++)
        if (d->notify_pending[cid]) send_notify(d, cid);
}

/* The louder channel: PipeWire writes one channel at a time, and the mean would be a level nobody chose. */
static int ctl_percent(const HvVirtioSnd *d) { return d->volume[0] > d->volume[1] ? d->volume[0] : d->volume[1]; }

void hv_virtio_snd_set_volume(HvVirtioSnd *d, int percent) {
    if (!d || !d->controls) return;
    percent = percent < 0 ? 0 : percent > 100 ? 100 : percent;
    if (d->volume[0] == percent && d->volume[1] == percent) return;
    d->volume[0] = d->volume[1] = percent;
    send_notify(d, CTL_VOLUME);
}

static uint32_t ctl_write(HvVirtioSnd *d, uint32_t cid, const uint8_t *value) {
    int32_t in[2];
    memcpy(in, value, sizeof in);
    int *to = cid == CTL_VOLUME ? d->volume : d->on, max = cid == CTL_VOLUME ? 100 : 1, changed = 0;
    for (int i = 0; i < 2; i++) {
        int x = in[i] < 0 ? 0 : in[i] > max ? max : in[i];
        changed |= to[i] != x;
        to[i] = x;
    }
    if (!changed) return S_OK;
    atomic_store(&d->muted, !d->on[0] && !d->on[1]);
    send_notify(d, (int)cid); /* the guest's other mixer clients */
    if (d->on_control) d->on_control(d->cb_opaque, ctl_percent(d), atomic_load(&d->muted));
    return S_OK;
}

/* ---- control queue ---- */

static uint32_t control(HvVirtioSnd *d, const HvVirtqElem *e) {
    HvVirtio *v = &d->vio;
    uint8_t req[8 + CTL_VALUE_BYTES] = {0}, resp[4 + CTL_VALUE_BYTES];
    uint32_t got = hv_virtq_read(v, e, 0, req, sizeof req);
    uint32_t code, status = S_OK, rlen = 4;
    memcpy(&code, req, 4);
    memset(resp, 0, sizeof resp);
    uint32_t start, count, size, stream;
    memcpy(&start, req + 4, 4);
    memcpy(&count, req + 8, 4);
    memcpy(&size, req + 12, 4);
    stream = start; /* virtio_snd_pcm_hdr: stream_id at the same place */
    if (got < 4) code = 0;
    switch (code) {
    case R_PCM_INFO:
    case R_CHMAP_INFO:
        if (start != 0 || count != 1 || size == 0 || size > 32) {
            status = S_BAD_MSG;
            break;
        }
        if (code == R_PCM_INFO) {
            uint64_t formats = 1ull << HV_VSND_FMT_S16 | 1ull << HV_VSND_FMT_S32 | 1ull << HV_VSND_FMT_FLOAT;
            uint64_t rates = 1ull << HV_VSND_RATE_44100 | 1ull << HV_VSND_RATE_48000;
            memcpy(resp + 4 + 8, &formats, 8);
            memcpy(resp + 4 + 16, &rates, 8);
            resp[4 + 24] = 0; /* output */
            resp[4 + 25] = 1; /* channels min */
            resp[4 + 26] = 2; /* channels max */
        } else {
            resp[4 + 4] = 0; /* output */
            resp[4 + 5] = 2;
            resp[4 + 6] = CHMAP_FL;
            resp[4 + 7] = CHMAP_FR;
        }
        rlen = 4 + size;
        break;
    case R_JACK_INFO: /* one line-out jack, always connected */
        if (start != 0 || count != 1 || size == 0 || size > 32) {
            status = S_BAD_MSG;
            break;
        }
        put32(resp + 4 + 8, 0x01014010); /* HDA pin default config: line out, rear, green jack */
        put32(resp + 4 + 12, 0x10);      /* pin capabilities: output */
        resp[4 + 16] = 1;                /* connected */
        rlen = 4 + size;
        break;
    case R_JACK_REMAP:
        break;
    case R_CTL_INFO:
        /* Each bound comes before a sum or product: the guest's numbers can wrap 32 bits. */
        if (!d->controls || start > 2 || count == 0 || count > 2 - start || size < sizeof(CtlInfo) ||
            size > CTL_VALUE_BYTES / count) {
            status = S_BAD_MSG;
            break;
        }
        for (uint32_t i = 0; i < count; i++) {
            CtlInfo c;
            ctl_info((int)(start + i), &c);
            memcpy(resp + 4 + i * size, &c, sizeof c);
        }
        rlen = 4 + count * size;
        break;
    case R_CTL_READ:
    case R_CTL_WRITE: /* virtio_snd_ctl_hdr: control_id where start_id is */
        if (!d->controls || start > 1 || (code == R_CTL_WRITE && got < 8 + 8)) {
            status = S_BAD_MSG;
            break;
        }
        if (code == R_CTL_WRITE) {
            status = ctl_write(d, start, req + 8);
            break;
        }
        put32(resp + 4, (uint32_t)(start == CTL_VOLUME ? d->volume[0] : d->on[0]));
        put32(resp + 8, (uint32_t)(start == CTL_VOLUME ? d->volume[1] : d->on[1]));
        rlen = 4 + CTL_VALUE_BYTES;
        break;
    case R_PCM_SET_PARAMS: {
        uint32_t buffer_bytes, period_bytes;
        memcpy(&buffer_bytes, req + 8, 4);
        memcpy(&period_bytes, req + 12, 4);
        unsigned ch = req[20], fmt = req[21], rate = req[22];
        if (stream != 0 || ch < 1 || ch > 2 || (fmt != HV_VSND_FMT_S16 && fmt != HV_VSND_FMT_S32 && fmt != HV_VSND_FMT_FLOAT) ||
            (rate != HV_VSND_RATE_44100 && rate != HV_VSND_RATE_48000) || d->running) {
            status = S_NOT_SUPP;
            break;
        }
        d->channels = ch;
        d->format = fmt;
        d->rate = rate;
        d->rate_hz = rate == HV_VSND_RATE_44100 ? 44100 : 48000;
        d->frame_bytes = ch * format_bytes(fmt);
        d->buffer_bytes = buffer_bytes;
        d->period_bytes = period_bytes;
        break;
    }
    case R_PCM_PREPARE:
        if (stream != 0 || !d->frame_bytes) status = S_BAD_MSG;
        else d->prepared = 1;
        break;
    case R_PCM_START:
        if (stream != 0 || !d->prepared) {
            status = S_BAD_MSG;
            break;
        }
        if (!d->running) {
            d->running = 1;
            d->clock_start_ns = now_ns();
            d->clock_start_consumed = atomic_load(&d->consumed);
            if (d->backend.start && d->backend.start(d->backend.opaque, d->channels, d->format, d->rate_hz) != 0)
                d->backend.start = NULL; /* the host cannot play it: drain by the clock instead */
        }
        break;
    case R_PCM_STOP:
        if (stream != 0) {
            status = S_BAD_MSG;
            break;
        }
        if (d->running && d->backend.stop) d->backend.stop(d->backend.opaque);
        d->running = 0;
        break;
    case R_PCM_RELEASE:
        if (stream != 0) {
            status = S_BAD_MSG;
            break;
        }
        if (d->running && d->backend.stop) d->backend.stop(d->backend.opaque);
        d->running = 0;
        d->prepared = 0;
        /* Every buffer still held goes back now (the spec requires it). */
        for (; d->pcopy != d->ptail; d->pcopy++) d->pending_end[d->pcopy % HV_VSND_PENDING] = atomic_load(&d->written);
        atomic_store(&d->consumed, atomic_load(&d->written));
        break;
    default:
        status = S_NOT_SUPP;
        break;
    }
    if (logging())
        fprintf(stderr, "virtio-snd: request %#x [%u %u %u] -> %#x (ch %u fmt %u rate %u buffer %u period %u)\n", code, start, count, size, status,
                d->channels, d->format, d->rate_hz, d->buffer_bytes, d->period_bytes);
    put32(resp, status);
    return hv_virtq_write(v, e, 0, resp, rlen);
}

/* ---- transmit ---- */

/* Copy waiting buffers' audio into the ring while there is room. Their data is
   still in guest memory, so copying can wait. */

static void fill_ring(HvVirtioSnd *d) {
    HvVirtio *v = &d->vio;
    while (d->pcopy != d->ptail) {
        HvVirtqElem *e = &d->pending[d->pcopy % HV_VSND_PENDING];
        uint32_t len = readable(e);
        len = len > 4 ? len - 4 : 0;
        uint64_t w = atomic_load(&d->written);
        if (len > HV_VSND_RING) len = HV_VSND_RING;
        if (w + len - atomic_load(&d->consumed) > HV_VSND_RING) return; /* full: later */
        uint32_t off = 0;
        while (off < len) {
            uint32_t at = (uint32_t)((w + off) % HV_VSND_RING), n = len - off;
            if (n > HV_VSND_RING - at) n = HV_VSND_RING - at;
            hv_virtq_read(v, e, 4 + off, d->ring + at, n);
            off += n;
        }
        atomic_store_explicit(&d->written, w + len, memory_order_release);
        d->pending_end[d->pcopy % HV_VSND_PENDING] = w + len;
        d->pcopy++;
        d->xfers++;
    }
}

static void take_tx(HvVirtioSnd *d) {
    HvVirtio *v = &d->vio;
    if (!(v->status & 4) || !v->q[TXQ].enabled) return;
    while (d->ptail - d->phead < HV_VSND_PENDING) {
        if (hv_virtq_pop(v, TXQ, &d->pending[d->ptail % HV_VSND_PENDING]) <= 0) break;
        d->ptail++;
    }
    fill_ring(d);
}

static void device_reset(HvVirtio *v);

void hv_virtio_snd_apply_present(HvVirtioSnd *d) {
    int want = atomic_load(&d->present_want);
    if (want == d->present && atomic_load(&d->vio.pci.hidden) == !want) return;
    d->present = want;
    if (!want && d->running) device_reset(&d->vio); /* the card goes: its stream ends like a driver reset */
    hv_pcie_set_hidden(&d->vio.pci, !want);
    if (logging()) fprintf(stderr, "virtio-snd: %s %s\n", hv_snd_dev_id(d->dev), want ? "plugged" : "unplugged");
}

void hv_virtio_snd_poll(HvVirtioSnd *d) {
    if (!d) return;
    HvVirtio *v = &d->vio;
    if (atomic_load(&d->present_want) != d->present) hv_virtio_snd_apply_present(d);
    /* No backend: the stream plays at its rate by the wall clock. */
    if (d->running && !d->backend.start && d->frame_bytes) {
        uint64_t now = now_ns();
        uint64_t target = d->clock_start_consumed +
                          (now - d->clock_start_ns) * d->rate_hz / 1000000000ull * d->frame_bytes;
        uint64_t w = atomic_load(&d->written);
        if (target > w) { /* ran dry: restart the clock from here */
            target = w;
            d->clock_start_ns = now;
            d->clock_start_consumed = w;
        }
        if (target > atomic_load(&d->consumed)) atomic_store(&d->consumed, target);
    }
    take_tx(d);
    uint64_t c = atomic_load_explicit(&d->consumed, memory_order_acquire);
    int any = 0;
    while (d->phead != d->pcopy && d->pending_end[d->phead % HV_VSND_PENDING] <= c) {
        HvVirtqElem *e = &d->pending[d->phead % HV_VSND_PENDING];
        uint8_t st[8] = {0};
        put32(st, S_OK);
        uint64_t queued = atomic_load(&d->written) - c;
        put32(st + 4, (uint32_t)queued); /* latency_bytes */
        hv_virtq_write(v, e, 0, st, 8);
        hv_virtq_push(v, TXQ, e, 8);
        d->phead++;
        any = 1;
    }
    if (any) {
        hv_virtio_interrupt(v);
        take_tx(d); /* room for more */
    }
}

uint32_t hv_virtio_snd_pull(HvVirtioSnd *d, void *buf, uint32_t len) {
    uint64_t c = atomic_load_explicit(&d->consumed, memory_order_relaxed);
    uint64_t w = atomic_load_explicit(&d->written, memory_order_acquire);
    uint32_t n = w - c < len ? (uint32_t)(w - c) : len;
    uint32_t off = 0;
    while (off < n) {
        uint32_t at = (uint32_t)((c + off) % HV_VSND_RING), k = n - off;
        if (k > HV_VSND_RING - at) k = HV_VSND_RING - at;
        memcpy((uint8_t *)buf + off, d->ring + at, k);
        off += k;
    }
    if (n && atomic_load_explicit(&d->muted, memory_order_relaxed)) memset(buf, 0, n); /* the same pace, no sound */
    if (n < len) {
        memset((uint8_t *)buf + n, 0, len - n);
        if (d->running) d->underruns++;
    }
    /* compare-exchange: a release on the CPU thread may have moved it on */
    atomic_compare_exchange_strong(&d->consumed, &c, c + n);
    if (n) hv_machine_wake(d->vio.m);
    return n;
}

static void notify(HvVirtio *v, int q) {
    HvVirtioSnd *d = v->dev;
    static HvVirtqElem e;
    if (q == CTLQ) {
        int any = 0;
        while (hv_virtq_pop(v, q, &e) > 0) {
            hv_virtq_push(v, q, &e, control(d, &e));
            any = 1;
        }
        if (any) hv_virtio_interrupt(v);
        hv_virtio_snd_poll(d); /* a release may have freed buffers */
    } else if (q == TXQ) {
        take_tx(d);
    } else if (q == RXQ) { /* no input stream: hand capture buffers straight back */
        int any = 0;
        while (hv_virtq_pop(v, q, &e) > 0) {
            uint8_t st[8] = {0};
            put32(st, S_BAD_MSG);
            hv_virtq_write(v, &e, 0, st, 8);
            hv_virtq_push(v, q, &e, 8);
            any = 1;
        }
        if (any) hv_virtio_interrupt(v);
    } else if (q == EVENTQ) { /* buffers stay in the ring until an event needs one */
        flush_notify(d);
    }
}

/* The driver reset the device: the stream goes back to unconfigured and held buffers are dropped. */
static void device_reset(HvVirtio *v) {
    HvVirtioSnd *d = v->dev;
    if (!d) return;
    if (d->running && d->backend.stop) d->backend.stop(d->backend.opaque);
    d->running = d->prepared = 0;
    d->channels = d->format = d->rate = d->frame_bytes = d->rate_hz = 0;
    d->buffer_bytes = d->period_bytes = 0;
    d->phead = d->pcopy = d->ptail = 0; /* their elements belong to queues that are gone */
    atomic_store(&d->consumed, atomic_load(&d->written));
    d->notify_pending[0] = d->notify_pending[1] = 0;
    if (atomic_load(&d->muted)) { /* a new driver starts unmuted */
        d->on[0] = d->on[1] = 1;
        atomic_store(&d->muted, 0);
        if (d->on_control) d->on_control(d->cb_opaque, ctl_percent(d), 0);
    }
}

HvVirtioSnd *hv_virtio_snd_create(HvMachine *m, HvPcie *bus, int flags) {
    return hv_virtio_snd_create_dev(m, bus, flags, HV_SND_IPHONE, 1);
}

void hv_virtio_snd_set_present(HvVirtioSnd *d, int on) {
    if (d && d->dev != HV_SND_IPHONE) atomic_store(&d->present_want, on != 0);
}

int hv_virtio_snd_present(const HvVirtioSnd *d) { return d && d->present; }

HvVirtioSnd *hv_virtio_snd_create_dev(HvMachine *m, HvPcie *bus, int flags, int dev, int present) {
    if (dev < 0 || dev >= HV_SND_DEVICES) return NULL;
    HvVirtioSnd *d = calloc(1, sizeof *d);
    d->dev = dev;
    d->present = d->present_want = dev == HV_SND_IPHONE || present;
    HvVirtio *v = &d->vio;
    d->controls = (flags & HV_VSND_CONTROLS) != 0;
    hv_virtio_init(v, m, 25, 0x040100, 4, d->controls ? 1 : 0); /* sound device, multimedia audio; feature 0: controls */
    v->dev = d;
    v->notify = notify;
    v->reset = device_reset;
    uint32_t jacks = 1, streams = 1, chmaps = 1;
    memcpy(v->config, &jacks, 4);
    memcpy(v->config + 4, &streams, 4);
    memcpy(v->config + 8, &chmaps, 4);
    v->config_len = 12;
    if (d->controls) {
        uint32_t controls = 2;
        memcpy(v->config + 12, &controls, 4);
        v->config_len = 16;
        d->volume[0] = d->volume[1] = 100;
        d->on[0] = d->on[1] = 1;
    }
    d->ring = calloc(1, HV_VSND_RING);
    if (dev == HV_SND_IPHONE) hv_pcie_attach(bus, &v->pci);
    else if (hv_pcie_attach_at(bus, &v->pci, HV_SND_SLOT_FIRST + dev - 1) < 0) {
        free(d->ring);
        free(d);
        return NULL;
    }
    if (!d->present) hv_pcie_set_hidden(&v->pci, 1);
    return d;
}
