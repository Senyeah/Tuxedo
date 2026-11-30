/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_DISK_H
#define TUXVM_DISK_H

#include <stdint.h>

/* A raw disk image file, optionally starting `offset` bytes in (a header the guest never sees). */
typedef struct HvDisk {
    int fd;
    int wfd;         /* writes, past the host's cache (F_NOCACHE); -1: through fd */
    uint64_t offset;
    uint64_t size;   /* bytes visible to the guest */
    int readonly;
    uint32_t hole;   /* host filesystem block: the unit F_PUNCHHOLE works in; 0: no discard */
    uint8_t *map;    /* a mapped disk (hv_disk_open_swap): reads and writes are copies, and fd is not used */
    const char *serial; /* virtio-blk GET_ID; NULL: the default */
    /* Insights: counted with atomics, as several virtio-blk workers call in */
    uint64_t reads, writes, read_bytes, write_bytes, read_ns, write_ns, flushes;
} HvDisk;

int hv_disk_open(HvDisk *d, const char *path, uint64_t offset, int readonly);
/* A swap disk: a new file at path, unlinked at once, given its storage in full (so a write through the map can never
   meet a full disk) and mapped. The size is the largest from max_bytes down that the address space and the storage
   allow, in 64 MB steps; -1 below min_bytes. Its content is lost when it closes, which suits swap. */
int hv_disk_open_swap(HvDisk *d, const char *path, uint64_t max_bytes, uint64_t min_bytes);
void hv_disk_close(HvDisk *d);
/* Return 0, or -1 on an I/O error or an access past the end. */
int hv_disk_read(HvDisk *d, uint64_t off, void *buf, uint64_t len);
int hv_disk_write(HvDisk *d, uint64_t off, const void *buf, uint64_t len);
int hv_disk_flush(HvDisk *d);
/* Give the host blocks inside [off, off + len) back (a hole). Only whole host blocks go: the edges stay. 0, or -1 on error. */
int hv_disk_discard(HvDisk *d, uint64_t off, uint64_t len);

#endif
