/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUX_VENUS_CLIENT_H
#define TUX_VENUS_CLIENT_H

#include <stddef.h>
#include <stdint.h>

/* A small Venus driver in the renderer's own process: Vulkan calls become Venus commands in a ring of shared memory, as a guest's
   Mesa makes them, and virglrenderer's server runs them. One at a time, one thread. caps: the Venus capability set. */
typedef struct VncTransport { // how the client reaches the server; NULL: virglrenderer's API, on the thread that started it
    void *(*blob)(uint32_t ctx, uint32_t res, uint64_t blob_id, uint64_t size); // a mapped buffer, or NULL
    void (*unblob)(uint32_t ctx, uint32_t res);
    int (*submit)(uint32_t ctx, const void *cmd, size_t len); // 0, or an errno
} VncTransport;
int vnc_open(uint32_t ctx_id, const void *caps, size_t caps_len, const VncTransport *t); // 0, or an errno; the context exists already
void *vnc_get_proc_addr(void *instance, const char *name);        // a PFN_vkGetInstanceProcAddr, with only the calls that the probe makes
int vnc_broken(void);                                             // the server refused a command or stopped to answer
void vnc_close(void);
uint64_t vnc_commands(void);
/* Tests: sees each command before the server does, and may change it (same length). */
extern void (*vnc_tap)(void *cmd, size_t len);
extern unsigned vnc_answer_s; // how long it waits for an answer
/* The raw ways in, for tests. */
int vnc_submit_raw(const void *cmd, size_t len); // through the context's queue
void vnc_ring_raw(const void *cmd, size_t len);  // through the ring, with no answer

#endif
