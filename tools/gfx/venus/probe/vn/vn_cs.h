/* SPDX-License-Identifier: GPL-2.0-or-later */
// What venus-protocol's generated encoders ask of their user (vn_protocol_driver_cs.h). An object's handle is its id.
#ifndef TUX_VN_CS_H
#define TUX_VN_CS_H

#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <vulkan/vulkan.h>

#define VN_TRACE_FUNC()

struct vn_cs_encoder { uint8_t *base, *cur, *end; };
struct vn_cs_decoder { const uint8_t *cur, *end; int bad; };

extern uint32_t vnc_ext_mask[32]; // of the capability set
static inline bool vn_cs_renderer_protocol_has_api_version(uint32_t v) { return v <= VK_API_VERSION_1_4; }
static inline bool vn_cs_renderer_protocol_has_extension(uint32_t n) { return n < 32 * 32 && (vnc_ext_mask[n / 32] >> n % 32 & 1); }

static inline size_t vn_cs_encoder_get_len(const struct vn_cs_encoder *e) { return (size_t)(e->cur - e->base); }
static inline bool vn_cs_encoder_reserve(struct vn_cs_encoder *e, size_t n) { return n <= (size_t)(e->end - e->cur); }
static inline void vn_cs_encoder_write(struct vn_cs_encoder *e, size_t size, const void *val, size_t n) {
    if (size > (size_t)(e->end - e->cur)) return; // the caller sized the buffer with vn_sizeof_*
    memcpy(e->cur, val, n);
    e->cur += size;
}
static inline void vn_cs_decoder_set_fatal(const struct vn_cs_decoder *d) { ((struct vn_cs_decoder *)d)->bad = 1; }
static inline void vn_cs_decoder_peek(const struct vn_cs_decoder *d, size_t size, void *val, size_t n) {
    if (size > (size_t)(d->end - d->cur)) {
        vn_cs_decoder_set_fatal(d);
        memset(val, 0, n);
    } else memcpy(val, d->cur, n);
}
static inline void vn_cs_decoder_read(struct vn_cs_decoder *d, size_t size, void *val, size_t n) {
    vn_cs_decoder_peek(d, size, val, n);
    if (!d->bad) d->cur += size;
}
static inline uint64_t vn_cs_handle_load_id(const void **h, VkObjectType t) { return (void)t, (uint64_t)(uintptr_t)*h; }
static inline void vn_cs_handle_store_id(void **h, uint64_t id, VkObjectType t) { (void)t, *h = (void *)(uintptr_t)id; }

#endif
