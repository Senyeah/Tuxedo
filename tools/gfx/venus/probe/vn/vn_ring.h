/* SPDX-License-Identifier: GPL-2.0-or-later */
// The ring that the generated vn_call_* and vn_async_* functions submit to. venus_client.c has it.
#ifndef TUX_VN_RING_H
#define TUX_VN_RING_H

#include "vn_cs.h"

struct vn_ring;
struct vn_ring_submit_command {
    struct vn_cs_encoder command;
    size_t reply_size; // nonzero: wait for the answer
    struct vn_cs_decoder reply;
    int answered;
};
static inline struct vn_cs_encoder *vn_ring_submit_command_init(struct vn_ring *r, struct vn_ring_submit_command *s, void *cmd, size_t size, size_t reply) {
    (void)r;
    *s = (struct vn_ring_submit_command){.command = {cmd, cmd, (uint8_t *)cmd + size}, .reply_size = reply};
    return &s->command;
}
static inline struct vn_cs_decoder *vn_ring_get_command_reply(struct vn_ring *r, struct vn_ring_submit_command *s) { return (void)r, s->answered ? &s->reply : NULL; }
static inline void vn_ring_free_command_reply(struct vn_ring *r, struct vn_ring_submit_command *s) { (void)r, (void)s; }
void vn_ring_submit_command(struct vn_ring *r, struct vn_ring_submit_command *s);

#endif
