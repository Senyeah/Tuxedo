/* SPDX-License-Identifier: GPL-2.0-or-later */
// The phone probe of docs/gl4-vulkan-research.md. Each line that names a step comes before the step, so a crash shows where it stopped.
#include "vkprobe.h"

#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <mach/mach.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#include <virgl/virglrenderer.h>
#include <vulkan/vulkan.h>

#include "tri_spv.h"
#include "venus_client.h"

#define W 256
#define H 256
#define FRAMES 100
#define CAPSET_VENUS 4

static void (*sink)(const char *);
static char tag[32];
static _Atomic uint64_t last_ns; // the last line; 0 once the run is over
#ifndef STALL_S
#define STALL_S 45
#endif

__attribute__((format(printf, 1, 2))) static void say(const char *fmt, ...) {
    char msg[900], line[1000];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(msg, sizeof msg, fmt, ap);
    va_end(ap);
    snprintf(line, sizeof line, "vkprobe: %s%s%s", tag, *tag ? ": " : "", msg);
    atomic_store(&last_ns, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
    if (sink) sink(line);
}
// A call into a driver can hang for good: say so once, because no other line will.
static void *watch(void *a) {
    char line[160];
    for (uint64_t t; (t = atomic_load(&last_ns)); sleep(1))
        if (clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - t > STALL_S * 1000000000ull) {
            snprintf(line, sizeof line, "vkprobe: RESULT %s: HUNG, nothing for %d s after the line above; start the app again for the next run", *tag ? tag : "probe", STALL_S);
            sink(line);
            break;
        }
    return a;
}
static double now_ms(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e6; }
static double footprint_mb(void) {
    task_vm_info_data_t i;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&i, &n) ? -1 : i.phys_footprint / 1048576.0;
}

/* ---- what Venus's server asks of the system ---- */

// Pages that the renderer shares with a guest (virgl_shm.h, inside virglrenderer).
extern int virgl_shm_create(uint64_t size);
extern void *virgl_shm_ptr(int h);
extern bool virgl_shm_map_fixed(int h, void *addr, uint64_t size);
extern void virgl_shm_unref(int h);

static void *ret_arg(void *a) { return a; }

static void host_calls(void) {
    char name[32];
    snprintf(name, sizeof name, "/tux-%d-%x", getpid(), arc4random() & 0xffff);
    int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600), e = errno;
    say("shm_open, which nothing here needs: %s", fd < 0 ? strerror(e) : "works");
    if (fd >= 0) shm_unlink(name), close(fd);

    // What one buffer costs the app: its pages, then the same pages again at the guest's address.
    const size_t len = 64u << 20;
    say("next, 64 MB of shared pages, mapped a second time over a 256 MB reservation");
    uint8_t *win = mmap(NULL, 256u << 20, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_NORESERVE, -1, 0);
    double f0 = footprint_mb();
    int h = virgl_shm_create(len);
    uint8_t *one = virgl_shm_ptr(h), *two = win == MAP_FAILED ? NULL : win + (32u << 20);
    if (!one || !two || !virgl_shm_map_fixed(h, two, len)) say("shared pages: FAIL");
    else {
        memset(one, 0x5a, len);
        double f1 = footprint_mb();
        int same = 1;
        for (size_t i = 0; i < len; i += (size_t)getpagesize()) same &= two[i] == 0x5a, two[i] = 0xa5;
        for (size_t i = 0; i < len; i += (size_t)getpagesize()) same &= one[i] == 0xa5;
        double f2 = footprint_mb();
        mmap(two, len, PROT_READ | PROT_WRITE, MAP_FIXED | MAP_ANON | MAP_PRIVATE, -1, 0);
        virgl_shm_unref(h), h = -1;
        say("shared pages: %s; footprint +%.1f MB for the pages, +%.1f MB for the second mapping, %+.1f MB after both are gone", same ? "PASS" : "FAIL, the two mappings differ", f1 - f0, f2 - f1, footprint_mb() - f0);
    }
    if (h > 0) virgl_shm_unref(h);
    if (win != MAP_FAILED) munmap(win, 256u << 20);

    pthread_t t[16];
    int n = 0;
    while (n < 16 && !pthread_create(&t[n], NULL, ret_arg, NULL)) n++;
    for (int i = 0; i < n; i++) pthread_join(t[i], NULL);
    say("16 threads: %s", n == 16 ? "PASS" : "FAIL");
}

/* ---- one driver ---- */

typedef struct Drv {
    PFN_vkGetInstanceProcAddr gipa;
    VkInstance inst;
    VkPhysicalDevice pd;
    VkDevice dev;
    VkQueue q;
    uint32_t api;
    VkExtensionProperties *ext;
    uint32_t next;
    char fail[500], level[320]; // for the result line
    int triangle, imported; // 1 pass, -1 fail, 0 not run
    double compile_ms, frame_ms;
} Drv;

#define I(n) ((PFN_##n)d->gipa(d->inst, #n))
#define D(n) ((PFN_##n)I(vkGetDeviceProcAddr)(d->dev, #n))
#define TRY(what, call) do { VkResult r_ = (call); if (r_) { snprintf(d->fail, sizeof d->fail, "%s gave VkResult %d", what, r_); say("FAIL: %s", d->fail); return -1; } } while (0)

static int has(const Drv *d, const char *n) {
    for (uint32_t i = 0; i < d->next; i++)
        if (!strcmp(d->ext[i].extensionName, n)) return 1;
    return 0;
}

// dlerror's text without the bundle's long path, so that the reason fits in the line.
static void load_error(Drv *d, const char *path) {
    const char *e = dlerror(), *dir = strstr(path, "/Frameworks/");
    size_t cut = dir ? (size_t)(dir - path) + 12 : 0, n = 0;
    n = (size_t)snprintf(d->fail, sizeof d->fail, "the library did not load: ");
    while (e && *e && n < sizeof d->fail - 1)
        if (cut && !strncmp(e, path, cut)) e += cut;
        else d->fail[n++] = *e++;
    d->fail[n] = 0;
}

static int load(Drv *d, const char *path) {
    double t = now_ms();
    const char *base = strrchr(path, '/');
    say("step 1: load %s", base ? base + 1 : path);
    void *h = dlopen(path, RTLD_NOW | RTLD_LOCAL);
    if (!h) {
        load_error(d, path);
        say("FAIL: %s", d->fail);
        return -1;
    }
    d->gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, "vkGetInstanceProcAddr");
    if (!d->gipa) d->gipa = (PFN_vkGetInstanceProcAddr)dlsym(h, "vk_icdGetInstanceProcAddr"); // a driver without the loader
    if (!d->gipa) {
        snprintf(d->fail, sizeof d->fail, "the library has no vkGetInstanceProcAddr");
        say("FAIL: %s", d->fail);
        return -1;
    }
    say("loaded in %.1f ms; next, the instance", now_ms() - t);
    return 0;
}

static int start(Drv *d) {
    double t = now_ms();
    uint32_t n = 0;
    PFN_vkEnumerateInstanceExtensionProperties ie = (PFN_vkEnumerateInstanceExtensionProperties)d->gipa(NULL, "vkEnumerateInstanceExtensionProperties");
    ie(NULL, &n, NULL);
    VkExtensionProperties *x = calloc(n + 1, sizeof *x);
    ie(NULL, &n, x);
    int port = 0;
    for (uint32_t i = 0; i < n; i++) port |= !strcmp(x[i].extensionName, "VK_KHR_portability_enumeration");
    free(x);
    const char *port_ext = "VK_KHR_portability_enumeration";
    VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_3};
    VkInstanceCreateInfo ici = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .flags = port ? VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR : 0,
                                .pApplicationInfo = &app, .enabledExtensionCount = (uint32_t)port, .ppEnabledExtensionNames = &port_ext};
    TRY("vkCreateInstance", ((PFN_vkCreateInstance)d->gipa(NULL, "vkCreateInstance"))(&ici, NULL, &d->inst));
    n = 1;
    VkResult r = I(vkEnumeratePhysicalDevices)(d->inst, &n, &d->pd);
    if (r < 0 || !n) {
        snprintf(d->fail, sizeof d->fail, "the driver found no GPU (VkResult %d)", r);
        say("FAIL: %s", d->fail);
        return -1;
    }
    VkPhysicalDeviceDriverProperties dp = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES};
    VkPhysicalDeviceProperties2 p2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &dp};
    I(vkGetPhysicalDeviceProperties2)(d->pd, &p2);
    d->api = p2.properties.apiVersion;
    say("instance in %.1f ms: %s, Vulkan %u.%u.%u, %s %s (driver version 0x%x)", now_ms() - t, p2.properties.deviceName, VK_VERSION_MAJOR(d->api),
        VK_VERSION_MINOR(d->api), VK_VERSION_PATCH(d->api), dp.driverName, dp.driverInfo, p2.properties.driverVersion);
    I(vkEnumerateDeviceExtensionProperties)(d->pd, NULL, &d->next, NULL);
    d->ext = calloc(d->next + 1, sizeof *d->ext);
    I(vkEnumerateDeviceExtensionProperties)(d->pd, NULL, &d->next, d->ext);
    say("next, the device");
    t = now_ms();
    float prio = 1;
    VkDeviceQueueCreateInfo qi = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &prio};
    VkPhysicalDeviceVulkan13Features f13 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES, .dynamicRendering = VK_TRUE};
    const char *on[2];
    uint32_t non = 0;
    if (has(d, "VK_KHR_portability_subset")) on[non++] = "VK_KHR_portability_subset";
    if (has(d, "VK_EXT_external_memory_host")) on[non++] = "VK_EXT_external_memory_host";
    VkDeviceCreateInfo di = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &f13, .queueCreateInfoCount = 1, .pQueueCreateInfos = &qi,
                             .enabledExtensionCount = non, .ppEnabledExtensionNames = on};
    TRY("vkCreateDevice", I(vkCreateDevice)(d->pd, &di, NULL, &d->dev));
    D(vkGetDeviceQueue)(d->dev, 0, 0, &d->q);
    say("device in %.1f ms, %u device extensions", now_ms() - t, d->next);
    return 0;
}

static VkFormatFeatureFlags buf_feats(Drv *d, VkFormat f) {
    VkFormatProperties p;
    I(vkGetPhysicalDeviceFormatProperties)(d->pd, f, &p);
    return p.bufferFeatures;
}

typedef struct { int level; const char *name; int ok; } Need;

static void facts(Drv *d) {
    say("step 2: what decides the OpenGL level");
    VkPhysicalDeviceTransformFeedbackFeaturesEXT xfb = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TRANSFORM_FEEDBACK_FEATURES_EXT};
    VkPhysicalDeviceRobustness2FeaturesEXT rb2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_ROBUSTNESS_2_FEATURES_EXT, .pNext = &xfb};
    VkPhysicalDeviceVulkan12Features f12 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, .pNext = &rb2};
    VkPhysicalDeviceVulkan11Features f11 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_FEATURES, .pNext = &f12};
    VkPhysicalDeviceFeatures2 f2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2, .pNext = &f11};
    I(vkGetPhysicalDeviceFeatures2)(d->pd, &f2);
    const VkPhysicalDeviceFeatures *f = &f2.features;
    VkPhysicalDeviceVulkan11Properties p11 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_1_PROPERTIES};
    VkPhysicalDeviceProperties2 p2 = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &p11};
    I(vkGetPhysicalDeviceProperties2)(d->pd, &p2);
    const VkPhysicalDeviceLimits *l = &p2.properties.limits;

    const VkFormat rgb[3] = {VK_FORMAT_R32G32B32_SFLOAT, VK_FORMAT_R32G32B32_SINT, VK_FORMAT_R32G32B32_UINT};
    int t[3];
    for (int i = 0; i < 3; i++) t[i] = (buf_feats(d, rgb[i]) & VK_FORMAT_FEATURE_UNIFORM_TEXEL_BUFFER_BIT) != 0;
    say("RGB32 texel buffers: SFLOAT %s, SINT %s, UINT %s", t[0] ? "yes" : "no", t[1] ? "yes" : "no", t[2] ? "yes" : "no");
    static const VkFormat pack[] = {VK_FORMAT_A2B10G10R10_UNORM_PACK32, VK_FORMAT_A2R10G10B10_UNORM_PACK32, VK_FORMAT_A2B10G10R10_SNORM_PACK32, VK_FORMAT_A2R10G10B10_SNORM_PACK32,
                                    VK_FORMAT_A2B10G10R10_USCALED_PACK32, VK_FORMAT_A2R10G10B10_USCALED_PACK32, VK_FORMAT_A2B10G10R10_SSCALED_PACK32, VK_FORMAT_A2R10G10B10_SSCALED_PACK32};
    int packed = 0;
    for (size_t i = 0; i < sizeof pack / sizeof *pack; i++) packed += (buf_feats(d, pack[i]) & VK_FORMAT_FEATURE_VERTEX_BUFFER_BIT) != 0;
    say("geometry shaders %u (%u vertices), tessellation %u, transform feedback %u (%s), 10-bit packed vertex formats %d of 8", f->geometryShader, l->maxGeometryOutputVertices,
        f->tessellationShader, xfb.transformFeedback, has(d, "VK_EXT_transform_feedback") ? "extension listed" : "no extension", packed);

    int div = has(d, "VK_EXT_vertex_attribute_divisor") || has(d, "VK_KHR_vertex_attribute_divisor");
    int vote = has(d, "VK_EXT_shader_subgroup_vote") || ((p11.subgroupSupportedOperations & VK_SUBGROUP_FEATURE_VOTE_BIT) && (p11.subgroupSupportedStages & VK_SHADER_STAGE_COMPUTE_BIT));
    // Mesa's version checks (compute_version) as Zink fills them. KHR_draw_indirect_count: Zink looks at the extension, not at the 1.2 feature.
    const Need need[] = {
        {30, "VK_EXT_transform_feedback", has(d, "VK_EXT_transform_feedback") && xfb.transformFeedback},
        {30, "independentBlend", (int)f->independentBlend},
        {32, "geometryShader", (int)f->geometryShader && l->maxGeometryOutputVertices > 0},
        {32, "depthClamp", (int)f->depthClamp},
        {32, "VK_EXT_depth_clip_enable", has(d, "VK_EXT_depth_clip_enable")},
        {32, "VK_EXT_provoking_vertex", has(d, "VK_EXT_provoking_vertex")},
        {33, "dualSrcBlend", (int)f->dualSrcBlend},
        {33, "vertex attribute divisor", div},
        {33, "10-bit packed vertex formats", packed == 8},
        {40, "tessellationShader", (int)f->tessellationShader},
        {40, "sampleRateShading", (int)f->sampleRateShading},
        {40, "imageCubeArray", (int)f->imageCubeArray},
        {40, "RGB32 texel buffers", t[0] && t[1] && t[2]},
        {41, "multiViewport", (int)f->multiViewport && l->maxViewports >= 16},
        {41, "image sizes", l->maxImageDimension2D >= 16384 && l->maxImageDimensionCube >= 16384 && l->maxImageDimension3D >= 2048 && l->maxImageArrayLayers >= 2048},
        {42, "VK_EXT_image_2d_view_of_3d", has(d, "VK_EXT_image_2d_view_of_3d")},
        {42, "storage image formats", f->shaderStorageImageExtendedFormats && f->shaderStorageImageWriteWithoutFormat},
        {42, "stores and atomics in all stages", f->vertexPipelineStoresAndAtomics && f->fragmentStoresAndAtomics},
        {42, "shaderDrawParameters", (int)f11.shaderDrawParameters},
        {43, "robustBufferAccess", (int)f->robustBufferAccess},
        {43, "robustImageAccess2", (int)rb2.robustImageAccess2},
        {43, "15 uniform buffers a stage", l->maxPerStageDescriptorUniformBuffers >= 15},
        {43, "1024 compute invocations", l->maxComputeWorkGroupInvocations >= 1024},
        {44, "samplerMirrorClampToEdge", (int)f12.samplerMirrorClampToEdge},
        {44, "B10G11R11 vertex format", (buf_feats(d, VK_FORMAT_B10G11R11_UFLOAT_PACK32) & VK_FORMAT_FEATURE_VERTEX_BUFFER_BIT) != 0},
        {45, "shaderCullDistance", (int)f->shaderCullDistance},
        {46, "samplerAnisotropy", (int)f->samplerAnisotropy},
        {46, "depthBiasClamp", (int)f->depthBiasClamp},
        {46, "VK_KHR_draw_indirect_count", has(d, "VK_KHR_draw_indirect_count")},
        {46, "subgroup vote", vote},
    };
    static const int levels[] = {21, 30, 31, 32, 33, 40, 41, 42, 43, 44, 45, 46};
    char missing[260] = "";
    int first = 99;
    for (size_t i = 0; i < sizeof need / sizeof *need; i++) {
        if (need[i].ok) continue;
        if (need[i].level < first) first = need[i].level;
        size_t n = strlen(missing);
        snprintf(missing + n, sizeof missing - n, "%s%s (%d.%d)", n ? ", " : "", need[i].name, need[i].level / 10, need[i].level % 10);
    }
    int level = 21;
    for (size_t i = 0; i < sizeof levels / sizeof *levels; i++)
        if (levels[i] < first) level = levels[i];
    char soft[200] = "";
    const Need warn[] = {{0, "VK_EXT_custom_border_color", has(d, "VK_EXT_custom_border_color")}, {0, "logicOp", (int)f->logicOp}, {0, "fillModeNonSolid", (int)f->fillModeNonSolid},
                         {0, "VK_EXT_conditional_rendering", has(d, "VK_EXT_conditional_rendering")}, {0, "VK_EXT_line_rasterization", has(d, "VK_EXT_line_rasterization") || has(d, "VK_KHR_line_rasterization")}};
    for (size_t i = 0; i < sizeof warn / sizeof *warn; i++) {
        size_t n = strlen(soft);
        if (!warn[i].ok) snprintf(soft + n, sizeof soft - n, "%s%s", n ? ", " : "", warn[i].name);
    }
    say("wanted by Zink but not deciding, absent: %s", *soft ? soft : "none");
    snprintf(d->level, sizeof d->level, "OpenGL %d.%d%s%s", level / 10, level % 10, *missing ? ", missing for more: " : ", nothing missing", missing);
    say("these facts allow %s", d->level);
}

static uint32_t memtype(Drv *d, uint32_t bits, VkMemoryPropertyFlags want) {
    VkPhysicalDeviceMemoryProperties mp;
    I(vkGetPhysicalDeviceMemoryProperties)(d->pd, &mp);
    for (uint32_t i = 0; i < mp.memoryTypeCount; i++)
        if ((bits >> i & 1) && (mp.memoryTypes[i].propertyFlags & want) == want) return i;
    return UINT32_MAX;
}

// The same rule as ../guest/vktri.c.
static int wrong_pixels(const uint8_t *px) {
    int bad = 0;
    for (int y = 0; y < H; y++)
        for (int x = 0; x < W; x++) {
            const uint8_t *p = px + (y * W + x) * 4;
            int sum = p[0] + p[1] + p[2], clear = p[0] == 0 && p[1] == 0 && p[2] == 255;
            double fx = (x + .5) / W * 2 - 1, fy = (y + .5) / H * 2 - 1, half = (fy + .8) / 2;
            double ax = fx < 0 ? -fx : fx;
            int inside = fy > -.78 && fy < .78 && ax < half - .02, outside = fy < -.82 || fy > .82 || ax > half + .02;
            if (p[3] != 255 || (inside && (sum < 252 || sum > 258)) || (outside && !clear)) bad++;
        }
    return bad;
}

typedef struct { VkImage img; VkImageView view; VkPipeline pipe; VkCommandBuffer c; VkFence fence; } Scene;

static int frame(Drv *d, Scene *s, VkBuffer buf) {
    VkImageSubresourceRange range = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1};
    VkCommandBufferBeginInfo b = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO};
    TRY("vkBeginCommandBuffer", D(vkBeginCommandBuffer)(s->c, &b));
    VkImageMemoryBarrier im = {.sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER, .dstAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT,
        .newLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, .image = s->img, .subresourceRange = range};
    D(vkCmdPipelineBarrier)(s->c, VK_PIPELINE_STAGE_TOP_OF_PIPE_BIT, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, 0, 0, NULL, 0, NULL, 1, &im);
    VkRenderingAttachmentInfo at = {.sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO, .imageView = s->view, .imageLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL,
        .loadOp = VK_ATTACHMENT_LOAD_OP_CLEAR, .storeOp = VK_ATTACHMENT_STORE_OP_STORE, .clearValue.color.float32 = {0, 0, 1, 1}};
    VkRenderingInfo rn = {.sType = VK_STRUCTURE_TYPE_RENDERING_INFO, .renderArea = {{0, 0}, {W, H}}, .layerCount = 1, .colorAttachmentCount = 1, .pColorAttachments = &at};
    D(vkCmdBeginRendering)(s->c, &rn);
    D(vkCmdBindPipeline)(s->c, VK_PIPELINE_BIND_POINT_GRAPHICS, s->pipe);
    D(vkCmdDraw)(s->c, 3, 1, 0, 0);
    D(vkCmdEndRendering)(s->c);
    im.srcAccessMask = VK_ACCESS_COLOR_ATTACHMENT_WRITE_BIT, im.dstAccessMask = VK_ACCESS_TRANSFER_READ_BIT;
    im.oldLayout = VK_IMAGE_LAYOUT_COLOR_ATTACHMENT_OPTIMAL, im.newLayout = VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL;
    D(vkCmdPipelineBarrier)(s->c, VK_PIPELINE_STAGE_COLOR_ATTACHMENT_OUTPUT_BIT, VK_PIPELINE_STAGE_TRANSFER_BIT, 0, 0, NULL, 0, NULL, 1, &im);
    VkBufferImageCopy cp = {.imageSubresource = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1}, .imageExtent = {W, H, 1}};
    D(vkCmdCopyImageToBuffer)(s->c, s->img, VK_IMAGE_LAYOUT_TRANSFER_SRC_OPTIMAL, buf, 1, &cp);
    TRY("vkEndCommandBuffer", D(vkEndCommandBuffer)(s->c));
    VkSubmitInfo si = {.sType = VK_STRUCTURE_TYPE_SUBMIT_INFO, .commandBufferCount = 1, .pCommandBuffers = &s->c};
    TRY("vkQueueSubmit", D(vkQueueSubmit)(d->q, 1, &si, s->fence));
    TRY("vkWaitForFences (10 s)", D(vkWaitForFences)(d->dev, 1, &s->fence, VK_TRUE, 10000000000ull));
    TRY("vkResetFences", D(vkResetFences)(d->dev, 1, &s->fence));
    return 0;
}

// host: shared pages to import as the buffer's memory; NULL: the driver's own memory.
static int buffer(Drv *d, void *host, size_t host_len, VkBuffer *buf, VkDeviceMemory *mem) {
    VkExternalMemoryBufferCreateInfo ex = {.sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_BUFFER_CREATE_INFO, .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT};
    VkBufferCreateInfo bi = {.sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO, .pNext = host ? &ex : NULL, .size = W * H * 4, .usage = VK_BUFFER_USAGE_TRANSFER_DST_BIT};
    TRY("vkCreateBuffer", D(vkCreateBuffer)(d->dev, &bi, NULL, buf));
    VkMemoryRequirements rq;
    D(vkGetBufferMemoryRequirements)(d->dev, *buf, &rq);
    VkImportMemoryHostPointerInfoEXT im = {.sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_HOST_POINTER_INFO_EXT, .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_HOST_ALLOCATION_BIT_EXT, .pHostPointer = host};
    uint32_t bits = rq.memoryTypeBits;
    if (host) {
        VkMemoryHostPointerPropertiesEXT hp = {.sType = VK_STRUCTURE_TYPE_MEMORY_HOST_POINTER_PROPERTIES_EXT};
        TRY("vkGetMemoryHostPointerPropertiesEXT", D(vkGetMemoryHostPointerPropertiesEXT)(d->dev, im.handleType, host, &hp));
        bits &= hp.memoryTypeBits;
    }
    VkMemoryAllocateInfo ai = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .pNext = host ? &im : NULL, .allocationSize = host ? host_len : rq.size,
                               .memoryTypeIndex = memtype(d, bits, VK_MEMORY_PROPERTY_HOST_VISIBLE_BIT | VK_MEMORY_PROPERTY_HOST_COHERENT_BIT)};
    if (ai.memoryTypeIndex == UINT32_MAX) {
        snprintf(d->fail, sizeof d->fail, "no memory type for %s buffer", host ? "an imported" : "a mapped");
        say("FAIL: %s", d->fail);
        return -1;
    }
    TRY("vkAllocateMemory", D(vkAllocateMemory)(d->dev, &ai, NULL, mem));
    TRY("vkBindBufferMemory", D(vkBindBufferMemory)(d->dev, *buf, *mem, 0));
    return 0;
}

static int draw(Drv *d) {
    say("step 3: the triangle, %dx%d; next, the image and its memory", W, H);
    d->triangle = -1;
    Scene s = {0};
    VkImageCreateInfo ii = {.sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO, .imageType = VK_IMAGE_TYPE_2D, .format = VK_FORMAT_R8G8B8A8_UNORM, .extent = {W, H, 1},
        .mipLevels = 1, .arrayLayers = 1, .samples = VK_SAMPLE_COUNT_1_BIT, .usage = VK_IMAGE_USAGE_COLOR_ATTACHMENT_BIT | VK_IMAGE_USAGE_TRANSFER_SRC_BIT};
    TRY("vkCreateImage", D(vkCreateImage)(d->dev, &ii, NULL, &s.img));
    VkMemoryRequirements rq;
    D(vkGetImageMemoryRequirements)(d->dev, s.img, &rq);
    VkMemoryAllocateInfo ai = {.sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO, .allocationSize = rq.size, .memoryTypeIndex = memtype(d, rq.memoryTypeBits, VK_MEMORY_PROPERTY_DEVICE_LOCAL_BIT)};
    VkDeviceMemory imem, bmem;
    TRY("vkAllocateMemory for the image", D(vkAllocateMemory)(d->dev, &ai, NULL, &imem));
    TRY("vkBindImageMemory", D(vkBindImageMemory)(d->dev, s.img, imem, 0));
    VkImageViewCreateInfo vi = {.sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO, .image = s.img, .viewType = VK_IMAGE_VIEW_TYPE_2D, .format = ii.format, .subresourceRange = {VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1}};
    TRY("vkCreateImageView", D(vkCreateImageView)(d->dev, &vi, NULL, &s.view));
    VkBuffer buf;
    if (buffer(d, NULL, 0, &buf, &bmem)) return -1;
    uint8_t *px;
    TRY("vkMapMemory", D(vkMapMemory)(d->dev, bmem, 0, VK_WHOLE_SIZE, 0, (void **)&px));
    memset(px, 0x5a, W * H * 4);

    say("next, the first pipeline (Metal compiles two shaders)");
    double t = now_ms();
    VkShaderModuleCreateInfo vm = {.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = sizeof tri_vert, .pCode = tri_vert};
    VkShaderModuleCreateInfo fm = {.sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO, .codeSize = sizeof tri_frag, .pCode = tri_frag};
    VkPipelineShaderStageCreateInfo st[2] = {
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_VERTEX_BIT, .pName = "main"},
        {.sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO, .stage = VK_SHADER_STAGE_FRAGMENT_BIT, .pName = "main"}};
    TRY("vkCreateShaderModule", D(vkCreateShaderModule)(d->dev, &vm, NULL, &st[0].module));
    TRY("vkCreateShaderModule", D(vkCreateShaderModule)(d->dev, &fm, NULL, &st[1].module));
    VkPipelineVertexInputStateCreateInfo vin = {.sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO};
    VkPipelineInputAssemblyStateCreateInfo ia = {.sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, .topology = VK_PRIMITIVE_TOPOLOGY_TRIANGLE_LIST};
    VkViewport vp = {0, 0, W, H, 0, 1};
    VkRect2D sc = {{0, 0}, {W, H}};
    VkPipelineViewportStateCreateInfo vs = {.sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO, .viewportCount = 1, .pViewports = &vp, .scissorCount = 1, .pScissors = &sc};
    VkPipelineRasterizationStateCreateInfo rs = {.sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO, .lineWidth = 1};
    VkPipelineMultisampleStateCreateInfo ms = {.sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT};
    VkPipelineColorBlendAttachmentState ba = {.colorWriteMask = 0xf};
    VkPipelineColorBlendStateCreateInfo cb = {.sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, .attachmentCount = 1, .pAttachments = &ba};
    VkPipelineLayoutCreateInfo pl = {.sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO};
    VkPipelineLayout layout;
    TRY("vkCreatePipelineLayout", D(vkCreatePipelineLayout)(d->dev, &pl, NULL, &layout));
    VkPipelineRenderingCreateInfo ri = {.sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO, .colorAttachmentCount = 1, .pColorAttachmentFormats = &ii.format};
    VkGraphicsPipelineCreateInfo gp = {.sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO, .pNext = &ri, .stageCount = 2, .pStages = st, .pVertexInputState = &vin,
        .pInputAssemblyState = &ia, .pViewportState = &vs, .pRasterizationState = &rs, .pMultisampleState = &ms, .pColorBlendState = &cb, .layout = layout};
    TRY("vkCreateGraphicsPipelines", D(vkCreateGraphicsPipelines)(d->dev, VK_NULL_HANDLE, 1, &gp, NULL, &s.pipe));
    d->compile_ms = now_ms() - t;
    say("first pipeline in %.1f ms; next, the first frame", d->compile_ms);

    VkCommandPoolCreateInfo cpi = {.sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO, .flags = VK_COMMAND_POOL_CREATE_RESET_COMMAND_BUFFER_BIT};
    VkCommandPool pool;
    TRY("vkCreateCommandPool", D(vkCreateCommandPool)(d->dev, &cpi, NULL, &pool));
    VkCommandBufferAllocateInfo cai = {.sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO, .commandPool = pool, .commandBufferCount = 1};
    TRY("vkAllocateCommandBuffers", D(vkAllocateCommandBuffers)(d->dev, &cai, &s.c));
    VkFenceCreateInfo fi = {.sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO};
    TRY("vkCreateFence", D(vkCreateFence)(d->dev, &fi, NULL, &s.fence));
    t = now_ms();
    if (frame(d, &s, buf)) return -1;
    double first = now_ms() - t;
    t = now_ms();
    for (int i = 0; i < FRAMES; i++)
        if (frame(d, &s, buf)) return -1;
    d->frame_ms = (now_ms() - t) / FRAMES;
    int bad = wrong_pixels(px);
    d->triangle = bad ? -1 : 1;
    if (bad) snprintf(d->fail, sizeof d->fail, "%d wrong pixels of %d", bad, W * H);
    say("triangle: %s, %d wrong pixels of %d; first frame %.2f ms, then %.3f ms each (draw, copy, wait) over %d", bad ? "FAIL" : "PASS", bad, W * H, first, d->frame_ms, FRAMES);

    // Venus gives the driver shared memory for every buffer that the guest maps.
    size_t len = W * H * 4;
    int h = has(d, "VK_EXT_external_memory_host") ? virgl_shm_create(len) : -1;
    void *shared = virgl_shm_ptr(h);
    VkBuffer ibuf = VK_NULL_HANDLE;
    VkDeviceMemory imported = VK_NULL_HANDLE;
    if (!shared) say("imported shared memory: not run (%s)", h < 0 ? "no VK_EXT_external_memory_host" : "no pages");
    else {
        say("next, the same frame into imported shared memory");
        d->imported = -1;
        if (buffer(d, shared, len, &ibuf, &imported) || frame(d, &s, ibuf)) return -1;
        bad = wrong_pixels(shared);
        d->imported = bad ? -1 : 1;
        say("imported shared memory: %s, %d wrong pixels", bad ? "FAIL" : "PASS", bad);
    }

    say("next, the objects are destroyed");
    D(vkDestroyFence)(d->dev, s.fence, NULL);
    D(vkDestroyCommandPool)(d->dev, pool, NULL);
    D(vkDestroyPipeline)(d->dev, s.pipe, NULL);
    D(vkDestroyPipelineLayout)(d->dev, layout, NULL);
    D(vkDestroyShaderModule)(d->dev, st[0].module, NULL);
    D(vkDestroyShaderModule)(d->dev, st[1].module, NULL);
    D(vkDestroyImageView)(d->dev, s.view, NULL);
    D(vkDestroyImage)(d->dev, s.img, NULL);
    D(vkDestroyBuffer)(d->dev, buf, NULL);
    if (ibuf) D(vkDestroyBuffer)(d->dev, ibuf, NULL);
    D(vkFreeMemory)(d->dev, imem, NULL);
    D(vkFreeMemory)(d->dev, bmem, NULL);
    if (imported) D(vkFreeMemory)(d->dev, imported, NULL);
    if (h > 0) virgl_shm_unref(h);
    return 0;
}

static int driver(const char *name, const char *path) {
    snprintf(tag, sizeof tag, "%s", name);
    Drv dd = {0}, *d = &dd;
    double before = footprint_mb();
    say("---- start, footprint %.1f MB", before);
    int bad = load(d, path) || start(d);
    if (!bad) facts(d), bad = draw(d);
    double peak = footprint_mb();
    if (bad && d->dev) say("the device stays: MoltenVK never returns from vkDeviceWaitIdle on a lost one");
    else {
        if (d->dev) D(vkDeviceWaitIdle)(d->dev), D(vkDestroyDevice)(d->dev, NULL);
        if (d->inst) I(vkDestroyInstance)(d->inst, NULL);
    }
    free(d->ext);
    say("step 4: footprint %.1f MB before, %.1f MB with the driver running, %.1f MB at the end", before, peak, footprint_mb());
    bad |= d->triangle != 1 || d->imported < 0;
    *tag = 0;
    if (!d->dev) say("RESULT %s: FAIL, it did not start: %s", name, d->fail);
    else
        say("RESULT %s: %s; triangle %s; first pipeline %.0f ms, frame %.2f ms; imported shared memory %s; +%.0f MB; %s%s%s", name, bad ? "FAIL" : "PASS",
            d->triangle > 0 ? "correct" : "FAILS", d->compile_ms, d->frame_ms, d->imported > 0 ? "works" : d->imported < 0 ? "FAILS" : "not run",
            peak - before, d->level, *d->fail ? "; stopped by: " : "", d->fail);
    return bad != 0;
}

int tux_vkprobe_draw(void *(*gipa)(void *, const char *), int destroy, char *why, size_t n) {
    Drv dd = {.gipa = (PFN_vkGetInstanceProcAddr)gipa}, *d = &dd;
    int bad = start(d) || draw(d) || d->triangle != 1;
    if (destroy && d->dev) D(vkDestroyDevice)(d->dev, NULL);
    if (destroy && d->inst) I(vkDestroyInstance)(d->inst, NULL);
    free(d->ext);
    snprintf(why, n, "%s", bad ? *d->fail ? d->fail : "wrong pixels" : "");
    return bad;
}
void tux_vkprobe_sink(void (*log)(const char *)) { sink = log; }

/* ---- virglrenderer with Venus, its server on threads ---- */

#define GPU_FENCE 0x5454ull
static _Atomic int fence_seen;
static void no_fence(void *c, uint32_t f) { (void)c, (void)f; }
static void ctx_fence(void *c, uint32_t x, uint32_t r, uint64_t f) {
    (void)c, (void)x, (void)r;
    if (f == GPU_FENCE) atomic_store(&fence_seen, 1);
}
static void virgl_log(enum virgl_log_level_flags l, const char *m, void *u) {
    (void)u;
    if (l < VIRGL_LOG_LEVEL_INFO) return;
    char b[300];
    snprintf(b, sizeof b, "%s", m);
    b[strcspn(b, "\n")] = 0;
    say("%s", b);
}

// The same triangle once more, with each Vulkan call sent as a guest sends it: Venus commands in a ring of shared memory.
static int venus_draw(const void *caps, uint32_t size, char *why, size_t n) {
    double t = now_ms(), f0 = footprint_mb();
    int r = virgl_renderer_context_create_with_flags(1, CAPSET_VENUS, 7, "vkprobe");
    if (r) return snprintf(why, n, "the context gave %d", r), -1;
    double made = now_ms() - t;
    say("context in %.2f ms; next, the ring", made);
    if ((r = vnc_open(1, caps, size, NULL))) return snprintf(why, n, "the ring gave %d (%s)", r, strerror(r)), -1;
    say("ring in %.2f ms; next, the instance", now_ms() - t - made);
    Drv dd = {.gipa = (PFN_vkGetInstanceProcAddr)vnc_get_proc_addr}, *d = &dd;
    int bad = start(d);
    if (!bad) facts(d), bad = draw(d);
    if (!bad) { // a fence on the queue's own timeline, and what a pause waits for
        double w = now_ms();
        if ((r = virgl_renderer_context_create_fence(1, 0, 1, GPU_FENCE))) say("queue fence: FAIL, %d", r);
        while (!r && !atomic_load(&fence_seen) && now_ms() - w < 2000) usleep(50);
        int got = atomic_load(&fence_seen);
        say("queue fence: %s, %.2f ms", got ? "PASS" : "FAIL", now_ms() - w);
        w = now_ms();
        r = virgl_renderer_wait_vulkan_idle(2000);
        say("wait for an idle GPU: %s, %.2f ms", r ? "FAIL" : "PASS", now_ms() - w);
        if (!got || r) snprintf(d->fail, sizeof d->fail, "%s", got ? "the wait for an idle GPU" : "the queue's fence"), bad = 1;
    }
    double peak = footprint_mb();
    if (vnc_broken()) snprintf(d->fail, sizeof d->fail, "the server refused a command or stopped to answer"), bad = 1;
    if (!bad) D(vkDestroyDevice)(d->dev, NULL), I(vkDestroyInstance)(d->inst, NULL);
    say("%llu Venus commands; footprint +%.1f MB with the context running, %.1f MB of blobs in use", (unsigned long long)vnc_commands(), peak - f0, virgl_renderer_get_memory_used() / 1048576.0);
    vnc_close();
    free(d->ext);
    if (bad || d->triangle != 1) return snprintf(why, n, "%s", *d->fail ? d->fail : "wrong pixels"), -1;
    snprintf(why, n, "context %.2f ms, first pipeline %.0f ms, frame %.2f ms, triangle correct, %s", made, d->compile_ms, d->frame_ms, d->level);
    return 0;
}

static int venus(const char *driver_name, const char *path) {
    snprintf(tag, sizeof tag, "venus");
    static struct virgl_renderer_callbacks cbs = {.version = 3, .write_fence = no_fence, .write_context_fence = ctx_fence};
    static int cookie;
    int flags = VIRGL_RENDERER_VENUS | VIRGL_RENDERER_NO_VIRGL | VIRGL_RENDERER_RENDER_SERVER | VIRGL_RENDERER_THREAD_SYNC | VIRGL_RENDERER_ASYNC_FENCE_CB;
    char why[600] = "";
    setenv("VKR_VULKAN_LIBRARY", path, 1);
    atomic_store(&fence_seen, 0);
    say("---- start, over %s; next, the render server as a thread of this process", driver_name);
    virgl_set_log_callback(virgl_log, NULL, NULL);
    virgl_renderer_set_memory_limit(1024ull << 20);
    double t = now_ms();
    int r = virgl_renderer_init(&cookie, flags, &cbs), bad = 1;
    if (r) snprintf(why, sizeof why, "virgl_renderer_init gave %d", r);
    else {
        uint32_t ver = 0, size = 0;
        virgl_renderer_get_cap_set(CAPSET_VENUS, &ver, &size);
        uint32_t *caps = calloc(1, size + 16);
        if (size) virgl_renderer_fill_caps(CAPSET_VENUS, 0, caps);
        say("server in %.1f ms; capability set %d: version %u, %u bytes, wire format %u, Vulkan XML %u.%u.%u; next, a context", now_ms() - t, CAPSET_VENUS, ver, size, caps[0],
            VK_VERSION_MAJOR(caps[1]), VK_VERSION_MINOR(caps[1]), VK_VERSION_PATCH(caps[1]));
        if (!size) snprintf(why, sizeof why, "no Venus capability set");
        else bad = venus_draw(caps, size, why, sizeof why) != 0;
        free(caps);
        say("next, the server stops");
        virgl_renderer_context_destroy(1);
        virgl_renderer_cleanup(&cookie);
        double left = virgl_renderer_get_memory_used() / 1048576.0;
        if (left > 0 && !bad) snprintf(why, sizeof why, "%.1f MB of blobs stay after the stop", left), bad = 1;
    }
    *tag = 0;
    say("RESULT venus over %s: %s%s", driver_name, bad ? "FAIL, " : "PASS; ", why);
    return bad;
}

#ifdef VKPROBE_DEVICE
static void device_line(const char *l) { say("%s", l); }
static int device(const char *driver_name, const char *path) {
    snprintf(tag, sizeof tag, "device");
    say("---- start, over %s; next, a virtio GPU with OpenGL and Vulkan, driven through its queue", driver_name);
    void (*to)(const char *) = sink;
    double t = now_ms(), f0 = footprint_mb();
    int bad = tux_vkprobe_device(path, device_line);
    sink = to;
    double left = footprint_mb();
    *tag = 0;
    say("RESULT device over %s: %s; %.1f s, footprint %+.1f MB at the end", driver_name, bad ? "FAIL" : "PASS", (now_ms() - t) / 1000, left - f0);
    return bad;
}
#else
static int device(const char *driver_name, const char *path) { return (void)driver_name, (void)path, 0; }
#endif

int tux_vkprobe_run(const char *which, const char *moltenvk, const char *kosmickrisp, void (*log)(const char *)) {
    sink = log;
    *tag = 0;
    int m = !strcmp(which, "moltenvk") || !strcmp(which, "both"), k = !strcmp(which, "kosmickrisp") || !strcmp(which, "both"), bad = 0;
    if (!m && !k) {
        say("RESULT: nothing ran: TUX_VKPROBE is \"%s\", not moltenvk, kosmickrisp or both", which);
        return 1;
    }
    setenv("MESA_SHADER_CACHE_DISABLE", "true", 1); // else a second run times the cache and not the compiler
    setenv("MVK_CONFIG_LOG_LEVEL", "1", 0);        // errors only: its list of extensions is 160 lines
    pthread_t w;
    atomic_store(&last_ns, clock_gettime_nsec_np(CLOCK_UPTIME_RAW));
    if (!pthread_create(&w, NULL, watch, NULL)) pthread_detach(w);
    say("begin: %s, pid %d, page size %d", which, getpid(), getpagesize());
    host_calls();
    if (m) bad += driver("moltenvk", moltenvk), bad += venus("moltenvk", moltenvk), bad += device("moltenvk", moltenvk);
    if (k) bad += driver("kosmickrisp", kosmickrisp), bad += venus("kosmickrisp", kosmickrisp), bad += device("kosmickrisp", kosmickrisp);
    say("end: %d of %d parts failed", bad, 3 * (m + k));
    atomic_store(&last_ns, 0);
    return bad;
}
