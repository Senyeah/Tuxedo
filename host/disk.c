/* SPDX-License-Identifier: GPL-2.0-or-later */
#include <fcntl.h>
#include <errno.h>
#include "../core/machine.h"
#include "disk.h"

#include <fcntl.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#define DISK_IO_CHUNK (128u << 20)

int hv_disk_open(HvDisk *d, const char *path, uint64_t offset, int readonly) {
    d->wfd = -1;
    d->map = NULL;
    d->fd = open(path, readonly ? O_RDONLY : O_RDWR);
    if (d->fd < 0) return -1;
    struct stat st;
    if (fstat(d->fd, &st) != 0 || (uint64_t)st.st_size < offset) {
        close(d->fd);
        d->fd = -1;
        return -1;
    }
    d->offset = offset;
    d->size = (uint64_t)st.st_size - offset;
    d->readonly = readonly;
    struct statfs fs;
    d->hole = !readonly && fstatfs(d->fd, &fs) == 0 && fs.f_bsize ? fs.f_bsize : 0;
    /* HV_WRITE_CACHE=0: writes skip the host's cache (F_NOCACHE), so a long run of them cannot pile up
       gigabytes of dirty pages; reads stay cached, and the kernel keeps the two coherent. Off by default:
       on the Mac bench big writes took 2-3x as long that way (2 GB + sync 4-6 s -> 9-17 s) and everyday
       work was no faster. */
    const char *wc = getenv("HV_WRITE_CACHE");
    if (!readonly && wc && !atoi(wc)) {
        d->wfd = open(path, O_RDWR);
        if (d->wfd >= 0 && fcntl(d->wfd, F_NOCACHE, 1) == -1) {
            close(d->wfd);
            d->wfd = -1;
        }
    }
    return 0;
}

#define SWAP_STEP (64ull << 20)

/* An eighth less, in whole steps, and at least one step. */
static uint64_t step_down(uint64_t size) {
    uint64_t less = size / 8 / SWAP_STEP * SWAP_STEP;
    return size - (less ? less : SWAP_STEP);
}

int hv_disk_open_swap(HvDisk *d, const char *path, uint64_t max_bytes, uint64_t min_bytes) {
    *d = (HvDisk){.fd = -1, .wfd = -1};
    uint64_t size = max_bytes / SWAP_STEP * SWAP_STEP;
    min_bytes = min_bytes < SWAP_STEP ? SWAP_STEP : min_bytes;
    /* the address space first: a PROT_NONE reservation costs nothing, and the map goes into it */
    void *va = MAP_FAILED;
    for (; size >= min_bytes; size = step_down(size))
        if ((va = mmap(NULL, size, PROT_NONE, MAP_PRIVATE | MAP_ANON, -1, 0)) != MAP_FAILED) break;
    if (va == MAP_FAILED) return -1;
    int fd = open(path, O_RDWR | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) goto fail;
    unlink(path);
    for (;;) { /* then the storage, all of it now */
        fstore_t fs = {.fst_flags = F_ALLOCATEALL, .fst_posmode = F_PEOFPOSMODE, .fst_offset = 0, .fst_length = (off_t)size};
        if (ftruncate(fd, 0) == 0 && fcntl(fd, F_PREALLOCATE, &fs) == 0 && ftruncate(fd, (off_t)size) == 0) break;
        uint64_t smaller = step_down(size);
        if (smaller < min_bytes) goto fail;
        munmap((uint8_t *)va + smaller, size - smaller); /* the reservation shrinks with it */
        size = smaller;
    }
    uint8_t *map = mmap(va, size, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, fd, 0);
    if (map == MAP_FAILED) goto fail;
    d->fd = fd;
    d->map = map;
    d->size = size;
    d->serial = "tux-swap";
    return 0;
fail:
    if (fd >= 0) close(fd);
    munmap(va, size);
    return -1;
}

void hv_disk_close(HvDisk *d) {
    if (d->map) munmap(d->map, d->size);
    d->map = NULL;
    if (d->fd >= 0) close(d->fd);
    if (d->wfd >= 0) close(d->wfd);
    d->fd = d->wfd = -1;
}

static int disk_read(HvDisk *d, uint64_t off, void *buf, uint64_t len) {
    if (off > d->size || len > d->size - off) return -1;
    if (d->map) {
        memcpy(buf, d->map + off, len);
        return 0;
    }
    uint8_t *p = buf;
    while (len) {
        size_t count = len > DISK_IO_CHUNK ? DISK_IO_CHUNK : (size_t)len;
        ssize_t n = pread(d->fd, p, count, (off_t)(d->offset + off));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n;
        off += (uint64_t)n;
        len -= (uint64_t)n;
    }
    return 0;
}

static int disk_write(HvDisk *d, uint64_t off, const void *buf, uint64_t len) {
    if (d->readonly || off > d->size || len > d->size - off) return -1;
    if (d->map) {
        memcpy(d->map + off, buf, len);
        /* start the write-out now: the pages turn clean, and the system can drop them under pressure */
        uintptr_t page = (uintptr_t)getpagesize(), lo = ((uintptr_t)(d->map + off)) & ~(page - 1);
        msync((void *)lo, (size_t)((uintptr_t)(d->map + off + len) - lo), MS_ASYNC);
        return 0;
    }
    const uint8_t *p = buf;
    while (len) {
        size_t count = len > DISK_IO_CHUNK ? DISK_IO_CHUNK : (size_t)len;
        ssize_t n = pwrite(d->wfd >= 0 ? d->wfd : d->fd, p, count, (off_t)(d->offset + off));
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return -1;
        p += n;
        off += (uint64_t)n;
        len -= (uint64_t)n;
    }
    return 0;
}

/* HV_FLUSH: 0 fsync; 1 nothing here, what was written is safe in the host's cache as long as the
   host runs; 2 fcntl(F_BARRIERFSYNC). */
static int disk_flush(HvDisk *d) {
    if (d->readonly || d->map) return 0; /* a swap disk's content does not outlive the machine */
    switch (hv_knob[HV_K_FLUSH]) {
    case 1: return 0;
    case 2: return fcntl(d->fd, F_BARRIERFSYNC) == -1 ? -1 : 0;
    default: return fsync(d->fd);
    }
}

int hv_disk_discard(HvDisk *d, uint64_t off, uint64_t len) {
    if (d->readonly || off > d->size || len > d->size - off) return -1;
    if (!d->hole) return 0; /* a discard is only a hint */
    uint64_t lo = (d->offset + off + d->hole - 1) / d->hole * d->hole, hi = (d->offset + off + len) / d->hole * d->hole;
    if (hi <= lo) return 0;
    struct fpunchhole ph = {.fp_flags = 0, .reserved = 0, .fp_offset = (off_t)lo, .fp_length = (off_t)(hi - lo)};
    if (fcntl(d->fd, F_PUNCHHOLE, &ph) == 0) return 0;
    return errno == ENOTSUP ? 0 : -1;
}

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

int hv_disk_read(HvDisk *d, uint64_t off, void *buf, uint64_t len) {
    uint64_t t0 = now_ns();
    int r = disk_read(d, off, buf, len);
    __atomic_fetch_add(&d->reads, 1, __ATOMIC_RELAXED);
    __atomic_fetch_add(&d->read_bytes, len, __ATOMIC_RELAXED);
    __atomic_fetch_add(&d->read_ns, now_ns() - t0, __ATOMIC_RELAXED);
    return r;
}

int hv_disk_write(HvDisk *d, uint64_t off, const void *buf, uint64_t len) {
    uint64_t t0 = now_ns();
    int r = disk_write(d, off, buf, len);
    __atomic_fetch_add(&d->writes, 1, __ATOMIC_RELAXED);
    __atomic_fetch_add(&d->write_bytes, len, __ATOMIC_RELAXED);
    __atomic_fetch_add(&d->write_ns, now_ns() - t0, __ATOMIC_RELAXED);
    return r;
}

int hv_disk_flush(HvDisk *d) {
    __atomic_fetch_add(&d->flushes, 1, __ATOMIC_RELAXED);
    return disk_flush(d);
}
