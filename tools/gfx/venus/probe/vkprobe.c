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
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include <virgl/virglrenderer.h>
#include <vulkan/vulkan.h>

#include "tri_spv.h"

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
    sink(line);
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

static int shm_ok; // later parts use it
static int shm_new(size_t len) {
    char name[32];
    snprintf(name, sizeof name, "/tux-%d-%x", getpid(), arc4random() & 0xffff);
    int fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
    if (fd < 0) return -1;
    shm_unlink(name);
    if (ftruncate(fd, (off_t)len)) {
        int e = errno;
        close(fd);
        errno = e;
        return -1;
    }
    return fd;
}

// The same pages at two addresses, as virglrenderer (one) and the guest's window (two, over a reservation) map them.
static int two_views(int fd, size_t len) {
    uint32_t *a = mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    void *win = mmap(NULL, 4 * len, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    int ok = a != MAP_FAILED && win != MAP_FAILED;
    if (ok) {
        uint32_t *b = mmap((char *)win + len, len, PROT_READ | PROT_WRITE, MAP_SHARED | MAP_FIXED, fd, 0);
        ok = b != MAP_FAILED;
        if (ok) a[5] = 0x1234abcd, ok = b[5] == 0x1234abcd;
        if (ok) b[len / 4 - 1] = 77, ok = a[len / 4 - 1] == 77;
    }
    int e = errno;
    if (a != MAP_FAILED) munmap(a, len);
    if (win != MAP_FAILED) munmap(win, 4 * len);
    errno = e;
    return ok;
}

static void *ret_arg(void *a) { return a; }

static void host_calls(void) {
    const size_t len = 4u * (size_t)getpagesize();
    say("shared memory: shm_open");
    int fd = shm_new(len);
    if (fd < 0) say("shm_open: FAIL, %s (errno %d): Venus cannot make a mappable buffer this way", strerror(errno), errno);
    else {
        say("shm_open: works; next, two mappings, one at a fixed address");
        shm_ok = two_views(fd, len);
        if (shm_ok) say("shm_open: PASS, both mappings show the same bytes");
        else say("shm_open: FAIL in mmap, %s (errno %d)", strerror(errno), errno);
    }

    say("descriptor over a socket pair (the server gets its buffers so)");
    int sv[2], ok = 0;
    if (fd >= 0 && socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0) {
        char byte = 1, ctl[CMSG_SPACE(sizeof(int))] = {0};
        struct iovec iov = {&byte, 1};
        struct msghdr m = {.msg_iov = &iov, .msg_iovlen = 1, .msg_control = ctl, .msg_controllen = sizeof ctl};
        struct cmsghdr *c = CMSG_FIRSTHDR(&m);
        c->cmsg_level = SOL_SOCKET, c->cmsg_type = SCM_RIGHTS, c->cmsg_len = CMSG_LEN(sizeof(int));
        memcpy(CMSG_DATA(c), &fd, sizeof fd);
        if (sendmsg(sv[0], &m, 0) == 1 && recvmsg(sv[1], &m, 0) == 1 && (c = CMSG_FIRSTHDR(&m)) && c->cmsg_type == SCM_RIGHTS) {
            int got;
            memcpy(&got, CMSG_DATA(c), sizeof got);
            ok = two_views(got, len);
            close(got);
        }
        close(sv[0]), close(sv[1]);
    }
    say("descriptor over a socket pair: %s", ok ? "PASS" : fd < 0 ? "not run, no shared memory" : strerror(errno));
    if (fd >= 0) close(fd);

    say("Mach memory entry (the replacement if shm_open fails)");
    memory_object_size_t sz = len;
    mach_port_t entry = MACH_PORT_NULL;
    vm_address_t a = 0, b = 0;
    kern_return_t kr = mach_make_memory_entry_64(mach_task_self(), &sz, 0, MAP_MEM_NAMED_CREATE | VM_PROT_READ | VM_PROT_WRITE, &entry, MACH_PORT_NULL);
    if (!kr) kr = vm_map(mach_task_self(), &a, len, 0, VM_FLAGS_ANYWHERE, entry, 0, FALSE, VM_PROT_READ | VM_PROT_WRITE, VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE);
    if (!kr) kr = vm_map(mach_task_self(), &b, len, 0, VM_FLAGS_ANYWHERE, entry, 0, FALSE, VM_PROT_READ | VM_PROT_WRITE, VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE);
    if (!kr) {
        *(volatile uint32_t *)a = 0x55aa;
        say("Mach memory entry: %s", *(volatile uint32_t *)b == 0x55aa ? "PASS" : "FAIL, the two mappings differ");
    } else say("Mach memory entry: FAIL, %s (%d)", mach_error_string(kr), kr);
    if (a) vm_deallocate(mach_task_self(), a, len);
    if (b) vm_deallocate(mach_task_self(), b, len);
    if (entry) mach_port_deallocate(mach_task_self(), entry);

    say("256 MB reservation (the guest's window)");
    void *win = mmap(NULL, 256u << 20, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE | MAP_NORESERVE, -1, 0);
    say("256 MB reservation: %s", win == MAP_FAILED ? strerror(errno) : "PASS");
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

static PFN_vkGetInstanceProcAddr current; // for a virglrenderer built to call the driver by name (iOS)
__attribute__((visibility("hidden"))) VKAPI_ATTR PFN_vkVoidFunction VKAPI_CALL vkGetInstanceProcAddr(VkInstance i, const char *n) { return current ? current(i, n) : NULL; }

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

static int start(Drv *d, const char *path) {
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
    current = d->gipa;
    setenv("VKR_VULKAN_LIBRARY", path, 1); // the same for one that loads it (the Mac)
    say("loaded in %.1f ms; next, the instance", now_ms() - t);
    t = now_ms();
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
    int fd = shm_ok && has(d, "VK_EXT_external_memory_host") ? shm_new(len) : -1;
    void *shared = fd < 0 ? MAP_FAILED : mmap(NULL, len, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    VkBuffer ibuf = VK_NULL_HANDLE;
    VkDeviceMemory imported = VK_NULL_HANDLE;
    if (shared == MAP_FAILED) say("imported shared memory: not run (%s)", shm_ok ? "no VK_EXT_external_memory_host" : "shm_open does not work");
    else {
        say("next, the same frame into imported shared memory");
        d->imported = -1;
        if (buffer(d, shared, len, &ibuf, &imported) || frame(d, &s, ibuf)) return -1;
        bad = wrong_pixels(shared);
        d->imported = bad ? -1 : 1;
        say("imported shared memory: %s, %d wrong pixels", bad ? "FAIL" : "PASS", bad);
    }
    if (fd >= 0) close(fd);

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
    if (shared != MAP_FAILED) munmap(shared, len);
    return 0;
}

static int driver(const char *name, const char *path) {
    snprintf(tag, sizeof tag, "%s", name);
    Drv dd = {0}, *d = &dd;
    double before = footprint_mb();
    current = NULL;
    say("---- start, footprint %.1f MB", before);
    int bad = start(d, path);
    if (!bad) facts(d), bad = draw(d);
    double peak = footprint_mb();
    if (!d->dev) current = NULL;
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

/* ---- virglrenderer with Venus, its server on threads ---- */

static void no_fence(void *c, uint32_t f) { (void)c, (void)f; }
static void no_ctx_fence(void *c, uint32_t x, uint32_t r, uint64_t f) { (void)c, (void)x, (void)r, (void)f; }
static void virgl_log(enum virgl_log_level_flags l, const char *m, void *u) {
    (void)u;
    if (l < VIRGL_LOG_LEVEL_INFO) return;
    char b[300];
    snprintf(b, sizeof b, "%s", m);
    b[strcspn(b, "\n")] = 0;
    say("%s", b);
}

static int venus(const char *driver_name) {
    snprintf(tag, sizeof tag, "venus");
    static struct virgl_renderer_callbacks cbs = {.version = 3, .write_fence = no_fence, .write_context_fence = no_ctx_fence};
    static int cookie;
    int flags = VIRGL_RENDERER_VENUS | VIRGL_RENDERER_NO_VIRGL | VIRGL_RENDERER_RENDER_SERVER | VIRGL_RENDERER_THREAD_SYNC | VIRGL_RENDERER_ASYNC_FENCE_CB;
    char why[120] = "";
    if (!current) {
        *tag = 0;
        say("RESULT venus over %s: not run, the driver did not start", driver_name);
        return 1;
    }
    uint32_t ver = 0, size = 0;
    say("---- start, over %s; next, the render server as a thread of this process", driver_name);
    virgl_set_log_callback(virgl_log, NULL, NULL);
    double t = now_ms();
    int r = virgl_renderer_init(&cookie, flags, &cbs), ctx = 0, blob = 0;
    if (r) snprintf(why, sizeof why, "virgl_renderer_init gave %d", r);
    else {
        virgl_renderer_get_cap_set(CAPSET_VENUS, &ver, &size);
        uint32_t *caps = calloc(1, size + 16);
        if (size) virgl_renderer_fill_caps(CAPSET_VENUS, 0, caps);
        say("server in %.1f ms; capability set %d: version %u, %u bytes, wire format %u, Vulkan XML %u.%u.%u; next, a context", now_ms() - t, CAPSET_VENUS, ver, size, caps[0],
            VK_VERSION_MAJOR(caps[1]), VK_VERSION_MINOR(caps[1]), VK_VERSION_PATCH(caps[1]));
        free(caps);
        if (!size) snprintf(why, sizeof why, "no Venus capability set");
        else if ((r = virgl_renderer_context_create_with_flags(1, CAPSET_VENUS, 7, "vkprobe"))) snprintf(why, sizeof why, "the context gave %d", r);
        else {
            ctx = 1;
            say("context made; next, a mappable buffer, as the guest's command ring");
            struct virgl_renderer_resource_create_blob_args a = {.res_handle = 1, .ctx_id = 1, .blob_mem = VIRGL_RENDERER_BLOB_MEM_HOST3D,
                .blob_flags = VIRGL_RENDERER_BLOB_FLAG_USE_MAPPABLE, .size = 4u * (uint64_t)getpagesize()};
            void *map = NULL;
            uint64_t len = 0;
            if ((r = virgl_renderer_resource_create_blob(&a))) snprintf(why, sizeof why, "the buffer gave %d", r);
            else if ((r = virgl_renderer_resource_map(1, &map, &len)) || !map) snprintf(why, sizeof why, "the buffer's mapping gave %d", r), blob = 1;
            else memset(map, 0, len), blob = 2;
        }
        say("next, the server stops");
        if (blob == 2) virgl_renderer_resource_unmap(1);
        if (blob) virgl_renderer_resource_unref(1);
        if (ctx) virgl_renderer_context_destroy(1);
        virgl_renderer_cleanup(&cookie);
    }
    *tag = 0;
    say("RESULT venus over %s: %s%s%s", driver_name, *why ? "FAIL, " : "PASS; server, context and mappable buffer in this process, and a clean stop", why, *why ? "" : " (no Vulkan call goes through it: that needs a guest)");
    return *why != 0;
}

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
    // Venus after its driver: a context loads the driver's functions.
    if (m) bad += driver("moltenvk", moltenvk), bad += venus("moltenvk");
    if (k) bad += driver("kosmickrisp", kosmickrisp), bad += venus("kosmickrisp");
    say("end: %d of %d parts failed", bad, 2 * (m + k));
    atomic_store(&last_ns, 0);
    return bad;
}
