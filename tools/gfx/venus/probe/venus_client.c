/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "venus_client.h"

#include <errno.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

#include "vn_ring.h"
#include "vn_protocol_driver.h"

#define VIRGL_RENDERER_UNSTABLE_APIS 1
#include <virgl/virglrenderer.h>

#define RING_RES 0x7001
#define REPLY_RES 0x7002
#define FIRST_MEM_RES 0x7100
#define RING_ID 0x7a
#define BUF_SIZE (128u << 10)
#define REPLY_SIZE (256u << 10)
#define HEAD_OFF 0
#define TAIL_OFF 64
#define STATUS_OFF 128
#define BUF_OFF 4096
unsigned vnc_answer_s = 20;

struct vn_ring {
    uint32_t ctx;
    uint8_t *mem, *reply;
    uint32_t cur;
    int broken;
};
static struct vn_ring ring;
uint32_t vnc_ext_mask[32];
void (*vnc_tap)(void *cmd, size_t len);
static uint64_t next_id, ncmds;
static uint32_t next_res;

typedef struct { uint64_t mem; uint32_t res; void *map; uint64_t size; } Mem;
static Mem mems[64];

static _Atomic uint32_t *word(size_t off) { return (_Atomic uint32_t *)(void *)(ring.mem + off); }
static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static void *direct_blob(uint32_t ctx, uint32_t res, uint64_t id, uint64_t size) {
    struct virgl_renderer_resource_create_blob_args a = {.res_handle = res, .ctx_id = ctx, .blob_mem = VIRGL_RENDERER_BLOB_MEM_HOST3D,
        .blob_flags = VIRGL_RENDERER_BLOB_FLAG_USE_MAPPABLE, .blob_id = id, .size = size};
    void *map = NULL;
    uint64_t len;
    if (virgl_renderer_resource_create_blob(&a)) return NULL;
    if (virgl_renderer_resource_map(res, &map, &len) || !map || len < size) {
        virgl_renderer_resource_unref(res);
        return NULL;
    }
    return map;
}
static void direct_unblob(uint32_t ctx, uint32_t res) {
    virgl_renderer_resource_unmap(res);
    virgl_renderer_ctx_detach_resource((int)ctx, (int)res);
    virgl_renderer_resource_unref(res);
}
static int direct_submit(uint32_t ctx, const void *cmd, size_t len) { return virgl_renderer_submit_cmd((void *)(uintptr_t)cmd, (int)ctx, (int)(len / 4)); }
static const VncTransport direct = {direct_blob, direct_unblob, direct_submit};
static VncTransport way;

static void *blob(uint32_t res, uint64_t id, uint64_t size) { return way.blob(ring.ctx, res, id, size); }
static void unblob(uint32_t res) { way.unblob(ring.ctx, res); }
int vnc_submit_raw(const void *cmd, size_t len) { return way.submit(ring.ctx, cmd, len); }

static void notify(void) {
    uint8_t b[64];
    struct vn_cs_encoder e = {b, b, b + sizeof b};
    vn_encode_vkNotifyRingMESA(&e, 0, RING_ID, ring.cur, 0);
    vnc_submit_raw(b, vn_cs_encoder_get_len(&e));
}
static int wait_head(uint32_t want) {
    uint64_t end = now() + vnc_answer_s * 1000000000ull;
    for (unsigned n = 0; (int32_t)(atomic_load_explicit(word(HEAD_OFF), memory_order_acquire) - want) < 0; n++) {
        if (n > 2000) usleep(20);
        if ((n & 1023) == 1023 && (now() > end || (atomic_load(word(STATUS_OFF)) & VK_RING_STATUS_FATAL_BIT_MESA))) {
            ring.broken = 1;
            return -1;
        }
    }
    return 0;
}
static void put(const void *data, uint32_t n) {
    uint8_t *buf = ring.mem + BUF_OFF;
    uint32_t off = ring.cur & (BUF_SIZE - 1), first = n < BUF_SIZE - off ? n : BUF_SIZE - off;
    memcpy(buf + off, data, first);
    memcpy(buf, (const uint8_t *)data + first, n - first);
    ring.cur += n;
}
static void push(const void *a, uint32_t na, const void *b, uint32_t nb) {
    if (ring.broken || na + nb > BUF_SIZE || wait_head(ring.cur + na + nb - BUF_SIZE)) return;
    if (na) put(a, na);
    put(b, nb);
    atomic_store(word(TAIL_OFF), ring.cur);
    ncmds++;
    if (atomic_load(word(STATUS_OFF)) & VK_RING_STATUS_IDLE_BIT_MESA) notify();
}
void vnc_ring_raw(const void *cmd, size_t len) { push(NULL, 0, cmd, (uint32_t)len); }

void vn_ring_submit_command(struct vn_ring *r, struct vn_ring_submit_command *s) {
    uint8_t pre[64];
    struct vn_cs_encoder e = {pre, pre, pre + sizeof pre};
    size_t len = vn_cs_encoder_get_len(&s->command);
    if (vnc_tap) vnc_tap(s->command.base, len);
    if (s->reply_size > REPLY_SIZE) return;
    if (s->reply_size) {
        VkCommandStreamDescriptionMESA d = {.resourceId = REPLY_RES, .offset = 0, .size = REPLY_SIZE};
        vn_encode_vkSetReplyCommandStreamMESA(&e, 0, &d);
    }
    push(pre, (uint32_t)vn_cs_encoder_get_len(&e), s->command.base, (uint32_t)len);
    if (!s->reply_size || r->broken || wait_head(ring.cur)) return;
    s->reply = (struct vn_cs_decoder){r->reply, r->reply + s->reply_size, 0};
    s->answered = 1;
}

int vnc_open(uint32_t ctx, const void *caps, size_t caps_len, const VncTransport *t) {
    way = t ? *t : direct;
    const struct { uint32_t wire, xml, ser, proto, blob0, mask[32]; } *c = caps;
    if (caps_len < sizeof *c || c->wire != vn_info_wire_format_version()) return EPROTO;
    memcpy(vnc_ext_mask, c->mask, sizeof vnc_ext_mask);
    ring = (struct vn_ring){.ctx = ctx};
    next_id = 0x1000, next_res = FIRST_MEM_RES, ncmds = 0;
    memset(mems, 0, sizeof mems);
    if (!(ring.mem = blob(RING_RES, 0, BUF_OFF + BUF_SIZE))) return ENOMEM;
    if (!(ring.reply = blob(REPLY_RES, 0, REPLY_SIZE))) {
        unblob(RING_RES);
        return ENOMEM;
    }
    VkRingCreateInfoMESA info = {.sType = VK_STRUCTURE_TYPE_RING_CREATE_INFO_MESA, .resourceId = RING_RES, .size = BUF_OFF + BUF_SIZE, .idleTimeout = 50000000,
                                 .headOffset = HEAD_OFF, .tailOffset = TAIL_OFF, .statusOffset = STATUS_OFF, .bufferOffset = BUF_OFF, .bufferSize = BUF_SIZE};
    uint8_t b[256];
    struct vn_cs_encoder e = {b, b, b + sizeof b};
    vn_encode_vkCreateRingMESA(&e, 0, RING_ID, &info);
    return vnc_submit_raw(b, vn_cs_encoder_get_len(&e)) ? EIO : 0;
}
int vnc_broken(void) { return ring.broken; }
uint64_t vnc_commands(void) { return ncmds; }
void vnc_close(void) {
    uint8_t b[64];
    struct vn_cs_encoder e = {b, b, b + sizeof b};
    vn_encode_vkDestroyRingMESA(&e, 0, RING_ID);
    vnc_submit_raw(b, vn_cs_encoder_get_len(&e));
    for (size_t i = 0; i < sizeof mems / sizeof *mems; i++)
        if (mems[i].map) unblob(mems[i].res);
    unblob(REPLY_RES);
    unblob(RING_RES);
}

/* ---- the calls ---- */

#define R (&ring)
#define F VKAPI_ATTR static
#define NEW(p) (*(p) = (__typeof__(*(p)))(uintptr_t)++next_id) // the driver names the object, the server learns the name

F VkResult VKAPI_CALL c_EnumerateInstanceExtensionProperties(const char *l, uint32_t *n, VkExtensionProperties *p) { return (void)l, (void)p, *n = 0, VK_SUCCESS; }
F VkResult VKAPI_CALL c_CreateInstance(const VkInstanceCreateInfo *i, const VkAllocationCallbacks *a, VkInstance *o) { return NEW(o), vn_call_vkCreateInstance(R, i, a, o); }
F void VKAPI_CALL c_DestroyInstance(VkInstance i, const VkAllocationCallbacks *a) { vn_async_vkDestroyInstance(R, i, a); }
F VkResult VKAPI_CALL c_EnumeratePhysicalDevices(VkInstance i, uint32_t *n, VkPhysicalDevice *o) {
    for (uint32_t k = 0; o && k < *n; k++) NEW(&o[k]);
    if (o) { // the server wants the count first
        uint32_t all = 0;
        VkResult r = vn_call_vkEnumeratePhysicalDevices(R, i, &all, NULL);
        if (r) return r;
        if (*n > all) *n = all;
    }
    return vn_call_vkEnumeratePhysicalDevices(R, i, n, o);
}
F void VKAPI_CALL c_GetPhysicalDeviceProperties2(VkPhysicalDevice d, VkPhysicalDeviceProperties2 *p) { vn_call_vkGetPhysicalDeviceProperties2(R, d, p); }
F void VKAPI_CALL c_GetPhysicalDeviceFeatures2(VkPhysicalDevice d, VkPhysicalDeviceFeatures2 *p) { vn_call_vkGetPhysicalDeviceFeatures2(R, d, p); }
F void VKAPI_CALL c_GetPhysicalDeviceFormatProperties(VkPhysicalDevice d, VkFormat f, VkFormatProperties *p) { vn_call_vkGetPhysicalDeviceFormatProperties(R, d, f, p); }
F void VKAPI_CALL c_GetPhysicalDeviceMemoryProperties(VkPhysicalDevice d, VkPhysicalDeviceMemoryProperties *p) {
    VkPhysicalDeviceMemoryProperties2 p2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_MEMORY_PROPERTIES_2};
    vn_call_vkGetPhysicalDeviceMemoryProperties2(R, d, &p2);
    *p = p2.memoryProperties;
}
F VkResult VKAPI_CALL c_EnumerateDeviceExtensionProperties(VkPhysicalDevice d, const char *l, uint32_t *n, VkExtensionProperties *p) { return vn_call_vkEnumerateDeviceExtensionProperties(R, d, l, n, p); }
F VkResult VKAPI_CALL c_CreateDevice(VkPhysicalDevice d, const VkDeviceCreateInfo *i, const VkAllocationCallbacks *a, VkDevice *o) { return NEW(o), vn_call_vkCreateDevice(R, d, i, a, o); }
F void VKAPI_CALL c_DestroyDevice(VkDevice d, const VkAllocationCallbacks *a) { vn_async_vkDestroyDevice(R, d, a); }
F VkResult VKAPI_CALL c_DeviceWaitIdle(VkDevice d) { return (void)d, VK_SUCCESS; } // the probe waited for its fences
F void VKAPI_CALL c_GetDeviceQueue(VkDevice d, uint32_t fam, uint32_t idx, VkQueue *o) {
    VkDeviceQueueTimelineInfoMESA t = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_TIMELINE_INFO_MESA, .ringIdx = 1};
    VkDeviceQueueInfo2 i = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_INFO_2, .pNext = &t, .queueFamilyIndex = fam, .queueIndex = idx};
    NEW(o);
    vn_call_vkGetDeviceQueue2(R, d, &i, o);
}
F VkResult VKAPI_CALL c_CreateImage(VkDevice d, const VkImageCreateInfo *i, const VkAllocationCallbacks *a, VkImage *o) { return NEW(o), vn_call_vkCreateImage(R, d, i, a, o); }
F void VKAPI_CALL c_DestroyImage(VkDevice d, VkImage o, const VkAllocationCallbacks *a) { vn_async_vkDestroyImage(R, d, o, a); }
F void VKAPI_CALL c_GetImageMemoryRequirements(VkDevice d, VkImage i, VkMemoryRequirements *r) { vn_call_vkGetImageMemoryRequirements(R, d, i, r); }
F VkResult VKAPI_CALL c_BindImageMemory(VkDevice d, VkImage i, VkDeviceMemory m, VkDeviceSize o) { return vn_call_vkBindImageMemory(R, d, i, m, o); }
F VkResult VKAPI_CALL c_CreateImageView(VkDevice d, const VkImageViewCreateInfo *i, const VkAllocationCallbacks *a, VkImageView *o) { return NEW(o), vn_call_vkCreateImageView(R, d, i, a, o); }
F void VKAPI_CALL c_DestroyImageView(VkDevice d, VkImageView o, const VkAllocationCallbacks *a) { vn_async_vkDestroyImageView(R, d, o, a); }
F VkResult VKAPI_CALL c_CreateBuffer(VkDevice d, const VkBufferCreateInfo *i, const VkAllocationCallbacks *a, VkBuffer *o) { return NEW(o), vn_call_vkCreateBuffer(R, d, i, a, o); }
F void VKAPI_CALL c_DestroyBuffer(VkDevice d, VkBuffer o, const VkAllocationCallbacks *a) { vn_async_vkDestroyBuffer(R, d, o, a); }
F void VKAPI_CALL c_GetBufferMemoryRequirements(VkDevice d, VkBuffer b, VkMemoryRequirements *r) { vn_call_vkGetBufferMemoryRequirements(R, d, b, r); }
F VkResult VKAPI_CALL c_BindBufferMemory(VkDevice d, VkBuffer b, VkDeviceMemory m, VkDeviceSize o) { return vn_call_vkBindBufferMemory(R, d, b, m, o); }
F VkResult VKAPI_CALL c_AllocateMemory(VkDevice d, const VkMemoryAllocateInfo *i, const VkAllocationCallbacks *a, VkDeviceMemory *o) {
    NEW(o);
    VkResult r = vn_call_vkAllocateMemory(R, d, i, a, o);
    for (size_t k = 0; !r && k < sizeof mems / sizeof *mems; k++)
        if (!mems[k].mem) {
            mems[k] = (Mem){.mem = (uint64_t)(uintptr_t)*o, .size = i->allocationSize};
            break;
        }
    return r;
}
// As the guest does: the memory becomes a resource that both sides map.
F VkResult VKAPI_CALL c_MapMemory(VkDevice d, VkDeviceMemory m, VkDeviceSize off, VkDeviceSize n, VkMemoryMapFlags f, void **p) {
    (void)d, (void)n, (void)f;
    for (size_t k = 0; k < sizeof mems / sizeof *mems; k++) {
        if (mems[k].mem != (uint64_t)(uintptr_t)m) continue;
        if (!mems[k].map) mems[k].map = blob(mems[k].res = next_res++, mems[k].mem, mems[k].size);
        if (!mems[k].map) break;
        *p = (uint8_t *)mems[k].map + off;
        return VK_SUCCESS;
    }
    return VK_ERROR_MEMORY_MAP_FAILED;
}
F void VKAPI_CALL c_FreeMemory(VkDevice d, VkDeviceMemory m, const VkAllocationCallbacks *a) {
    vn_async_vkFreeMemory(R, d, m, a);
    for (size_t k = 0; m && k < sizeof mems / sizeof *mems; k++)
        if (mems[k].mem == (uint64_t)(uintptr_t)m) {
            if (mems[k].map) unblob(mems[k].res);
            mems[k] = (Mem){0};
        }
}
F VkResult VKAPI_CALL c_CreateShaderModule(VkDevice d, const VkShaderModuleCreateInfo *i, const VkAllocationCallbacks *a, VkShaderModule *o) { return NEW(o), vn_call_vkCreateShaderModule(R, d, i, a, o); }
F void VKAPI_CALL c_DestroyShaderModule(VkDevice d, VkShaderModule o, const VkAllocationCallbacks *a) { vn_async_vkDestroyShaderModule(R, d, o, a); }
F VkResult VKAPI_CALL c_CreatePipelineLayout(VkDevice d, const VkPipelineLayoutCreateInfo *i, const VkAllocationCallbacks *a, VkPipelineLayout *o) { return NEW(o), vn_call_vkCreatePipelineLayout(R, d, i, a, o); }
F void VKAPI_CALL c_DestroyPipelineLayout(VkDevice d, VkPipelineLayout o, const VkAllocationCallbacks *a) { vn_async_vkDestroyPipelineLayout(R, d, o, a); }
F VkResult VKAPI_CALL c_CreateGraphicsPipelines(VkDevice d, VkPipelineCache c, uint32_t n, const VkGraphicsPipelineCreateInfo *i, const VkAllocationCallbacks *a, VkPipeline *o) {
    for (uint32_t k = 0; k < n; k++) NEW(&o[k]);
    return vn_call_vkCreateGraphicsPipelines(R, d, c, n, i, a, o);
}
F void VKAPI_CALL c_DestroyPipeline(VkDevice d, VkPipeline o, const VkAllocationCallbacks *a) { vn_async_vkDestroyPipeline(R, d, o, a); }
F VkResult VKAPI_CALL c_CreateCommandPool(VkDevice d, const VkCommandPoolCreateInfo *i, const VkAllocationCallbacks *a, VkCommandPool *o) { return NEW(o), vn_call_vkCreateCommandPool(R, d, i, a, o); }
F void VKAPI_CALL c_DestroyCommandPool(VkDevice d, VkCommandPool o, const VkAllocationCallbacks *a) { vn_async_vkDestroyCommandPool(R, d, o, a); }
F VkResult VKAPI_CALL c_AllocateCommandBuffers(VkDevice d, const VkCommandBufferAllocateInfo *i, VkCommandBuffer *o) {
    for (uint32_t k = 0; k < i->commandBufferCount; k++) NEW(&o[k]);
    return vn_call_vkAllocateCommandBuffers(R, d, i, o);
}
F VkResult VKAPI_CALL c_CreateFence(VkDevice d, const VkFenceCreateInfo *i, const VkAllocationCallbacks *a, VkFence *o) { return NEW(o), vn_call_vkCreateFence(R, d, i, a, o); }
F void VKAPI_CALL c_DestroyFence(VkDevice d, VkFence o, const VkAllocationCallbacks *a) { vn_async_vkDestroyFence(R, d, o, a); }
F VkResult VKAPI_CALL c_ResetFences(VkDevice d, uint32_t n, const VkFence *f) { return vn_call_vkResetFences(R, d, n, f); }
// The server never blocks for a guest, so a driver asks again and again.
F VkResult VKAPI_CALL c_WaitForFences(VkDevice d, uint32_t n, const VkFence *f, VkBool32 all, uint64_t timeout) {
    (void)all;
    uint64_t t0 = now();
    for (uint32_t i = 0; i < n; i++)
        for (VkResult r; (r = vn_call_vkGetFenceStatus(R, d, f[i]));) {
            if (r != VK_NOT_READY) return r;
            if (now() - t0 > timeout) return VK_TIMEOUT;
        }
    return VK_SUCCESS;
}
F VkResult VKAPI_CALL c_BeginCommandBuffer(VkCommandBuffer c, const VkCommandBufferBeginInfo *i) { return vn_call_vkBeginCommandBuffer(R, c, i); }
F VkResult VKAPI_CALL c_EndCommandBuffer(VkCommandBuffer c) { return vn_call_vkEndCommandBuffer(R, c); }
F void VKAPI_CALL c_CmdPipelineBarrier(VkCommandBuffer c, VkPipelineStageFlags s, VkPipelineStageFlags t, VkDependencyFlags f, uint32_t nm, const VkMemoryBarrier *m,
                                       uint32_t nb, const VkBufferMemoryBarrier *b, uint32_t ni, const VkImageMemoryBarrier *i) { vn_async_vkCmdPipelineBarrier(R, c, s, t, f, nm, m, nb, b, ni, i); }
F void VKAPI_CALL c_CmdBeginRendering(VkCommandBuffer c, const VkRenderingInfo *i) { vn_async_vkCmdBeginRendering(R, c, i); }
F void VKAPI_CALL c_CmdEndRendering(VkCommandBuffer c) { vn_async_vkCmdEndRendering(R, c); }
F void VKAPI_CALL c_CmdBindPipeline(VkCommandBuffer c, VkPipelineBindPoint b, VkPipeline p) { vn_async_vkCmdBindPipeline(R, c, b, p); }
F void VKAPI_CALL c_CmdDraw(VkCommandBuffer c, uint32_t v, uint32_t i, uint32_t fv, uint32_t fi) { vn_async_vkCmdDraw(R, c, v, i, fv, fi); }
F void VKAPI_CALL c_CmdCopyImageToBuffer(VkCommandBuffer c, VkImage i, VkImageLayout l, VkBuffer b, uint32_t n, const VkBufferImageCopy *p) { vn_async_vkCmdCopyImageToBuffer(R, c, i, l, b, n, p); }
F VkResult VKAPI_CALL c_QueueSubmit(VkQueue q, uint32_t n, const VkSubmitInfo *s, VkFence f) { return vn_call_vkQueueSubmit(R, q, n, s, f); }

void *vnc_get_proc_addr(void *instance, const char *name) {
    (void)instance;
#define E(n) {"vk" #n, (void *)c_##n}
    static const struct { const char *name; void *f; } t[] = {
        {"vkGetInstanceProcAddr", (void *)vnc_get_proc_addr}, {"vkGetDeviceProcAddr", (void *)vnc_get_proc_addr},
        E(EnumerateInstanceExtensionProperties), E(CreateInstance), E(DestroyInstance), E(EnumeratePhysicalDevices), E(GetPhysicalDeviceProperties2), E(GetPhysicalDeviceFeatures2),
        E(GetPhysicalDeviceFormatProperties), E(GetPhysicalDeviceMemoryProperties), E(EnumerateDeviceExtensionProperties), E(CreateDevice), E(DestroyDevice), E(DeviceWaitIdle),
        E(GetDeviceQueue), E(CreateImage), E(DestroyImage), E(GetImageMemoryRequirements), E(BindImageMemory), E(CreateImageView), E(DestroyImageView), E(CreateBuffer), E(DestroyBuffer),
        E(GetBufferMemoryRequirements), E(BindBufferMemory), E(AllocateMemory), E(MapMemory), E(FreeMemory), E(CreateShaderModule), E(DestroyShaderModule), E(CreatePipelineLayout),
        E(DestroyPipelineLayout), E(CreateGraphicsPipelines), E(DestroyPipeline), E(CreateCommandPool), E(DestroyCommandPool), E(AllocateCommandBuffers), E(CreateFence), E(DestroyFence),
        E(ResetFences), E(WaitForFences), E(BeginCommandBuffer), E(EndCommandBuffer), E(CmdPipelineBarrier), E(CmdBeginRendering), E(CmdEndRendering), E(CmdBindPipeline), E(CmdDraw),
        E(CmdCopyImageToBuffer), E(QueueSubmit)};
    for (size_t i = 0; i < sizeof t / sizeof *t; i++)
        if (!strcmp(t[i].name, name)) return t[i].f;
    return NULL;
}
