/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_VIRTIO_BALLOON_H
#define TUXVM_VIRTIO_BALLOON_H

#include <stdint.h>

#include "virtio.h"

/* virtio memory balloon (device type 5), which Linux drives with virtio_balloon. The host asks for a
   number of pages; the guest's kernel takes that many from its own free memory (dropping caches if it must)
   and says which; their host pages go back to the OS. Guest RAM is real memory on the phone, outside Tuxedo's
   footprint, so this is the one way to get it back from a running guest when iOS runs short.
   Pages are 4 KB in the protocol (num_pages, actual and the page numbers), 16 KB on the host: a host page is
   given back once all four of its quarters are in the balloon. */
#define HV_VIRTIO_BALLOON_F_STATS_VQ (1ull << 1)       /* the guest's kernel says how much memory it has free */
#define HV_VIRTIO_BALLOON_F_DEFLATE_ON_OOM (1ull << 2) /* the guest deflates before its kernel kills a process */

typedef struct HvVirtioBalloon {
    HvVirtio vio;
    uint8_t *ram;
    uint64_t ram_pa, ram_size;
    int ram_fd;                  /* the file under guest RAM (holes are punched in it), or -1: madvise */
    uint32_t target;             /* 4 KB pages wanted, set from any thread; applied under the device lock */
    uint32_t applied;            /* the target the guest was last told */
    /* Counters (16 KB host pages unless said otherwise) */
    uint64_t inflated_pfns, deflated_pfns, given_back, taken_back, partial, out_of_ram, failed;
    int told_pattern;
    /* The guest's memory report. The driver leaves one buffer with the device; giving it back asks for a new report. */
    int stats_held;
    uint16_t stats_head;
    int stats_wanted;                /* set from any thread */
    uint64_t mem_total, mem_available; /* bytes; 0: not said yet */
} HvVirtioBalloon;

/* ram_fd: the guest RAM's file, or -1 for anonymous memory. */
HvVirtioBalloon *hv_virtio_balloon_create(HvMachine *m, HvPcie *bus, uint8_t *ram, uint64_t ram_pa, uint64_t ram_size, int ram_fd);
/* Any thread: how many bytes the guest should hand over (0 = all back). */
void hv_virtio_balloon_set_target(HvVirtioBalloon *b, uint64_t bytes);
/* Bytes the guest says it has handed over (its "actual"). */
uint64_t hv_virtio_balloon_actual(const HvVirtioBalloon *b);
/* Any thread: the guest's last report in bytes, and asks for a new one (it comes with the machine's next ticks, and
   wakes no idle CPU). Returns 0 when the guest has not said yet. */
int hv_virtio_balloon_memory(HvVirtioBalloon *b, uint64_t *total, uint64_t *available);
/* Device lock held (the machine tick): tells the guest about a new target, and passes on the wish for a report. */
void hv_virtio_balloon_poll(HvVirtioBalloon *b);

#endif
