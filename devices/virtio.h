/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_VIRTIO_H
#define TUXVM_VIRTIO_H

#include <stdint.h>

#include "pcie.h"

/* virtio 1.x over PCI (modern only, as QEMU sets disable-legacy), split
   virtqueues, INTx interrupts. Requests are handled synchronously when the
   driver notifies. */
#define HV_VIRTQ_MAX 4
#define HV_VIRTQ_MAX_SIZE 1024
#define HV_VIRTQ_MAX_SEGS 128 /* a 1 MB virtio-gpu SUBMIT_3D from a 16 KB kernel is 66 (a 4 KB one would need 258) */

#define HV_VIRTIO_F_VERSION_1 (1ull << 32)
#define HV_VIRTIO_F_INDIRECT_DESC (1ull << 28)

typedef struct HvVirtq {
    uint16_t size, enabled, last_avail;
    uint64_t desc, avail, used;
    uint8_t out[HV_VIRTQ_MAX_SIZE]; /* heads taken and not yet completed (a completion twice corrupts the driver) */
} HvVirtq;

typedef struct HvVirtqSeg {
    uint64_t addr;
    uint32_t len;
    int write;     /* device writes (driver reads) */
} HvVirtqSeg;

typedef struct HvVirtqElem {
    uint16_t head;
    int nseg;
    HvVirtqSeg seg[HV_VIRTQ_MAX_SEGS];
} HvVirtqElem;

typedef struct HvVirtio {
    HvPciDev pci;
    HvMachine *m;
    uint64_t features, driver_features;
    uint32_t dfsel, gfsel;
    uint8_t status, isr, config_gen;
    uint16_t qsel, nq;
    HvVirtq q[HV_VIRTQ_MAX];
    uint8_t config[256];
    uint32_t config_len;
    void (*notify)(struct HvVirtio *v, int q);
    void (*config_write)(struct HvVirtio *v, uint32_t off, uint64_t val, unsigned size);
    void (*reset)(struct HvVirtio *v); /* the driver wrote status 0; may be NULL */
    void *dev;
} HvVirtio;

/* device_id is the virtio device type (1 net, 2 block); PCI IDs default to the
   modern 0x1af4:0x1040+id and may be changed afterwards. */
void hv_virtio_init(HvVirtio *v, HvMachine *m, int device_id, uint32_t class_code, int nq, uint64_t features);

/* 1 and an element if the driver made one available, 0 if not, -1 if the ring is broken. */
int hv_virtq_pop(HvVirtio *v, int q, HvVirtqElem *e);
void hv_virtq_push(HvVirtio *v, int q, const HvVirtqElem *e, uint32_t written);
void hv_virtq_push_head(HvVirtio *v, int q, uint16_t head, uint32_t written);
/* As hv_virtq_pop, for a device with chains longer than HV_VIRTQ_MAX_SEGS: *seg grows (realloc, *cap entries) up to
   max segments. One indirect table, from the ring only, of at most max entries. */
int hv_virtq_pop_long(HvVirtio *v, int q, uint16_t *head, HvVirtqSeg **seg, int *cap, int max, int *nseg);
void hv_virtio_interrupt(HvVirtio *v);
/* The device's config changed (a new value the driver should read): ISR bit 1 and a new generation. */
void hv_virtio_config_changed(HvVirtio *v);

/* Copy between an element's buffers and host memory, skipping `off` bytes of
   the readable (to) or writable (from) segments. Return bytes copied. */
uint32_t hv_virtq_read(HvVirtio *v, const HvVirtqElem *e, uint32_t off, void *buf, uint32_t len);
uint32_t hv_virtq_write(HvVirtio *v, const HvVirtqElem *e, uint32_t off, const void *buf, uint32_t len);
uint32_t hv_virtq_writable(const HvVirtqElem *e);
#ifdef HV_VENUS
/* A shared memory region (virtio 1.2, 4.1.4.7) that fills BAR `bar`, a 64-bit one. One per device. */
void hv_virtio_add_shm(HvVirtio *v, uint8_t id, int bar, uint64_t size);
#endif

#endif
