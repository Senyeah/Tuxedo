# OpenGL 4 and Vulkan for the Linux guest

Research and prototype results, 24/12/2026, on commit `4764b46`. Web pages and repositories were read on that date. The prototype is in [tools/gfx/venus](../tools/gfx/venus/README.md) behind `make VENUS=1`, and a normal build of the app contains none of it. Stage 2 of the [plan](#plan) followed on the same day: its results are in [Stage 2](#stage-2), and the sections below are corrected where it changed them.

## Answer

Use Venus for Vulkan and Zink in the guest for desktop OpenGL. On the host, aim for KosmicKrisp, Mesa's Vulkan driver on Metal, with UTM's fork of MoltenVK as the fallback until KosmicKrisp has transform feedback. Keep virgl on ANGLE as the default desktop path.

The prototype ran this on an M4 Pro (macOS 27.3) with Tuxedo's own engine and a stock Debian 13 guest:

| | Today (virgl on ANGLE) | Venus on MoltenVK | Venus on KosmicKrisp |
|---|---|---|---|
| Vulkan in the guest | none | 1.3 (Mesa 25.0.7), 1.4 (Mesa 26.1.6) | 1.3, 1.4 |
| Desktop OpenGL | 2.1 | 3.2 core and compatibility | 3.3 core and compatibility |
| OpenGL ES | 3.0 | 3.1 | 3.1 |
| Missing for OpenGL 4.5 | most of it | two extensions | one extension |
| Desktop on it | yes, shipping | labwc and KWin drew and showed a Vulkan window | not tried |

OpenGL 4 was not reached honestly on this Mac. With `MESA_GL_VERSION_OVERRIDE=4.6` a program gets a 4.6 context on KosmicKrisp, and the geometry, tessellation and compute drawings of the test were correct in it. The one missing extension, `GL_ARB_texture_buffer_object_rgb32`, needs three-component texel buffers. KosmicKrisp has them on Apple GPU family 11 only, and an M4 Pro is family 9. The A20 Pro is family 11, and there KosmicKrisp offers every feature that OpenGL 4.6 needs, also through Venus (measured, see [Phone probe](#phone-probe)). No guest has run on the phone, so OpenGL 4.6 in a guest is still an expectation (see [Not verified](#not-verified)).

## How the pieces fit

1. A program in the guest calls OpenGL. Mesa's Zink turns it into Vulkan. A Vulkan program skips this step.
2. Mesa's Venus driver writes the Vulkan calls into a ring in memory that guest and host share.
3. virglrenderer on the host reads the ring and calls the host's Vulkan driver.
4. MoltenVK or KosmicKrisp turns Vulkan into Metal.

## What the prototype ran

The guest was a clone of `debian-desktop.img` (kernel 6.12.107, 16 KB pages, 4 CPUs, 3 GB). Logs and screenshots are in `build/evidence/experimental/gfx` on the build Mac.

| Check | Driver | Guest Mesa | Result |
|---|---|---|---|
| `vulkaninfo --summary` | MoltenVK | 25.0.7 | `Virtio-GPU Venus (Apple M4 Pro)`, Vulkan 1.3.269 |
| Triangle off screen, every pixel checked (`vktri`) | MoltenVK, KosmicKrisp | 25.0.7, 26.1.6 | pass in all four, 0 wrong of 62,260 pixels |
| OpenGL off screen: triangle, geometry, tessellation, compute (`gltest`) | MoltenVK | 25.0.7 | pass, OpenGL 3.2 |
| The same | MoltenVK | 26.1.6 | fails: SPIRV-Cross cannot convert the geometry shader |
| The same | KosmicKrisp | 25.0.7 | pass, OpenGL 3.3 |
| The same | KosmicKrisp | 26.1.6 | fails: Metal ends the process (see [Isolation](#isolation)) |
| labwc on Zink, with `vkcube` in a window | MoltenVK | 25.0.7 | correct on the screenshot |
| `glxinfo -B` through Xwayland | MoltenVK | 25.0.7 | direct rendering, 3.2 core |
| KWin 6.3.6 on Zink | MoltenVK | 25.0.7 | no picture: Zink refuses a buffer with no modifier |
| KWin 6.3.6 on Zink, `vkcube` in a window | MoltenVK | 26.1.6 | correct on the screenshot |
| glmark2, all scenes, on labwc | MoltenVK | 25.0.7 | 20 scenes ran, then a shader of the 21st did not compile in Metal and the program ended |
| Four boots in one process, desktop on Zink | MoltenVK | 25.0.7 | pass |

KWin was installed alone. A complete Plasma session was not tried.

### Speed

One run each, back to back, 1280x720, on a Mac with other builds running (load average 24 to 46 on 14 cores). The compositor used the same renderer as the client.

| | virgl | Zink on Venus and MoltenVK |
|---|---|---|
| glmark2, eight scenes | 1070 | 1364 |
| `shading=phong` | 873 fps | 1762 fps |
| `effect2d`, 5x5 kernel | 733 fps | 1363 fps |
| `buffer`, `update-method=map` | 284 fps | 731 fps |
| `buffer`, `update-method=subdata` | 1896 fps | 576 fps |
| Frame time of a full-window shared memory client, median | 0.76 ms | 1.79 ms |
| The same, 99th percentile | 1.96 ms | 3.84 ms |
| Memory of an idle desktop (`footprint`) | 1857 MB | 1846 MB |

Zink was faster in seven of the eight scenes and slower in one kind of upload (`subdata`). A client that draws in shared memory, such as a terminal, costs the Zink compositor more than twice as much. That is a reason to keep virgl for the desktop.

Others measured related setups. A UTM fork reports 113 fps for a glmark2 scene through virgl at 1280x800 with a hypervisor, and about 95 fps for Zink on Venus at 3840x2160 ([tracker, 11/2026](https://github.com/joshan-kana/UTM/issues/2)). Virglrenderer merge request 1737 reports that Venus scores fall 7 to 12 times when every core of the Mac is busy, because its threads run at the default priority ([open, 08/12/2026](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1737)). A phone with an emulated guest is always in that situation, so the thread priorities matter.

## Candidate designs

| Design | Gives | Verdict |
|---|---|---|
| Venus, and Zink in the guest | Vulkan, OpenGL 3.2 to 4.6 depending on the host driver | recommended |
| Zink on the host, under virglrenderer | OpenGL only | no |
| gfxstream | the same as Venus | no |
| virtio-gpu native context | Metal cannot carry it | not possible |
| ANGLE with a newer OpenGL ES | at most what ANGLE's Metal back end has | no |
| Software (llvmpipe, lavapipe) | OpenGL 4.5, Vulkan | already there as the fallback |

**Venus** needs no guest driver that Debian does not ship. Mesa lists the kernel parameters that it needs and asks for Linux 5.16 or later ([Venus](https://docs.mesa3d.org/drivers/venus.html)). UTM has shipped it on macOS and iOS since version 5.0 in 01/2026 and says that its Vulkan path cannot draw a Linux desktop ([5.0.8 release notes](https://github.com/utmapp/UTM/releases/tag/v5.0.8)). The prototype needed one more change for that: a guest that imports a shared buffer as device memory (`virglrenderer-venus.patch`).

**Zink on the host** would replace ANGLE below virglrenderer with Mesa's OpenGL on the same Vulkan drivers. The guest would keep the virgl driver. It gives no Vulkan. Every draw would go through virgl's encoder, virglrenderer's shader translator, Zink and the Metal driver. Mesa's EGL and gallium would have to run on iOS, and no project was found that does this. It was not built.

**gfxstream** is Google's equivalent of Venus, with a C++ host library. A pull request runs it end to end on macOS with ANGLE and MoltenVK ([168](https://github.com/google/gfxstream/pull/168)). UTM's author tried it, got as far as `kmscube`, and moved to Venus ([blog, 05/2026](https://blog.getutm.app/2026/introducing-neptune-direct3d-virtualization-for-qemu/)). It has the same requirements as Venus and uses another host library than the one that Tuxedo already ships.

**A native context** forwards the commands of a Linux kernel GPU driver. virglrenderer has back ends for amdgpu, msm, asahi, panfrost and i915 (`meson_options.txt` at the pinned commit). iOS has no such kernel driver to forward to.

**ANGLE** has no OpenGL ES 3.1 on Metal. Its own table leaves that cell empty ([README on main](https://github.com/google/angle/blob/main/README.md)), and `DisplayMtl::getMaxSupportedESVersion` on main still returns the ES 3.0 constant.

## MoltenVK and KosmicKrisp

| | MoltenVK (UTM's fork) | KosmicKrisp (Mesa main) |
|---|---|---|
| Vulkan version | 1.4, not conformant | 1.4, conformant on macOS |
| Status | Khronos deprecated MoltenVK on 13/10/2026. The community maintains it. Khronos still recommends it for iOS | Active, sponsored by Google, made by LunarG |
| Needs | iOS 15 | Metal 4, so iOS 26 and an A14 or later |
| iOS | supported | builds with a small patch; upstream does not support it |
| Licence | Apache-2.0 | MIT |
| Geometry shaders | yes in the fork, no upstream | yes on main since 29/10/2026, not in 26.3.3 |
| Transform feedback | yes in the fork, no upstream | open merge request 44928 |
| Tessellation | yes | yes |
| Logic operations, provoking vertex | with Metal's private API | yes |
| Custom border colours | no | experimental switch |
| `drawIndirectCount` | no | yes |
| Static iOS library | 7.0 MB | 9.0 MB as a dynamic library |

Sources: [MoltenVK README](https://github.com/KhronosGroup/MoltenVK) for the deprecation, [LunarG, 10/2026](https://www.lunarg.com/the-state-of-vulkan-on-apple-oct-2026/) for conformance and the iOS status, [Mesa's KosmicKrisp page](https://docs.mesa3d.org/drivers/kosmickrisp.html), and `kk_physical_device.c` in Mesa 26.3.3 and on main at `9677ca31`. LunarG writes that the driver passes most of the Vulkan 1.4 tests on iOS and that nobody there has the staff to support that build.

LunarG's Vulkan SDK also has both drivers as binaries. No other maintained Vulkan driver for Metal was found.

### What each OpenGL level needs

Mesa works out the version from its extension list (`compute_version` in `src/mesa/main/version.c`), and Zink fills that list from the Vulkan features. Zink's own page lists the features ([Zink](https://docs.mesa3d.org/drivers/zink.html)). This table has only the features where the two drivers differ or fail. The last two columns come from the guest.

| Level | Needs | MoltenVK, patched | KosmicKrisp, patched |
|---|---|---|---|
| 3.0 | transform feedback, conditional rendering | yes | yes (merge request 44928) |
| 3.2 | geometry shaders, `VK_EXT_depth_clip_enable` | yes, the second by our patch | yes |
| 3.3 | 10-bit packed vertex formats, signed and scaled | no: Metal has no such formats | yes: it fetches vertices in the shader |
| 4.0 | tessellation; `R32G32B32` texel buffers | tessellation yes, texel buffers no | tessellation yes, texel buffers on GPU family 11 |
| 4.1 to 4.5 | viewports, images, compute, buffer storage, clip control | yes | yes |
| 4.6 | `drawIndirectCount` | no | yes |

Upstream MoltenVK 1.4.2 has neither geometry shaders nor transform feedback, so by Mesa's rules Zink stops at OpenGL 2.1 on it. `VK_EXT_depth_clip_enable` is on upstream's main branch for 1.4.3.

Zink also prints warnings on both drivers: no custom border colours on MoltenVK, and no `fillModeNonSolid` on KosmicKrisp. A program that draws in wireframe or samples outside a texture with an unusual border colour can look wrong.

Venus needs more from a driver than Zink does. It must import memory that the renderer made, for every allocation that the guest can map. KosmicKrisp has one memory type and cannot put an image in imported memory, so images fail without merge request 44221, whose author found this with Zink in UTM ([44221](https://gitlab.freedesktop.org/mesa/mesa/-/merge_requests/44221)). A compositor also needs linear images as render targets ([44990](https://gitlab.freedesktop.org/mesa/mesa/-/merge_requests/44990)). That one conflicts with the transform feedback request ([44928](https://gitlab.freedesktop.org/mesa/mesa/-/merge_requests/44928)), so the prototype left it out and has no KosmicKrisp desktop.

## What it needs from the engine

All of this exists in the prototype, in `devices/virtio_gpu.c`, `devices/vgpu_virgl.m`, `devices/virtio.c` and `devices/vgpu_3d.h`. Nothing in `core/` changed.

**Memory that guest and host share.** Venus maps host memory into the guest. The device has a second BAR of 256 MB, named by a virtio shared memory capability. Behind it is one anonymous mapping, registered as a RAM region with `hv_machine_add_ram`. RAM lookups run before MMIO lookups, so the engine's TLB treats it as RAM. When the guest maps a blob, the renderer thread puts the blob's shared memory over that part of the mapping with `mmap` and `MAP_FIXED`. The host address does not change, so no TLB entry needs a flush. An unmap puts zero pages back. `PROT_NONE` there would let a late guest access end the process.

The region's guest address follows the BAR. The engine has no way to move a region, so the device sets the address at the first map, before the guest can have touched it.

256 MB is the largest BAR that fits, because it must be aligned to its size and the board's PCI window is 752 MB below 4 GB. The guest kernel gives out this space per mapped allocation. A large game would fill it. A bigger window needs a 64-bit range in the device tree.

**Blob resources and context types.** Four new commands create a blob, map it, unmap it and show it as the scanout. The device offers a third capability set (Venus), and a context names the set it uses.

**Fences.** The virgl device answers all fences in one order. Venus has one timeline for each queue of each context, and the guest waits on them separately. The device now orders answers by context and ring, and the global order holds only for fences with no ring.

**Scanout.** The compositor's image is in shared memory, so the CPU copies it into the presenter's `IOSurface`. The cost of this copy was not measured on its own. A mode of 2392x1200 needs about 11 MB for each frame. A texture over the same pages would remove the copy.

**Sharing between contexts.** Venus contexts share buffers, because a buffer is shared memory. A Venus buffer cannot go into the virgl context, so a Vulkan window hangs when the compositor uses virgl. `MESA_VK_WSI_DEBUG=sw` works there: the client then copies its frames through `wl_shm`.

**Threads.** An idle desktop had 32 lines in `ps -M` with virgl and 25 with Zink. Venus adds a server thread, a thread for each context, one for each ring and one for each queue.

**Pause.** The app stops all GPU work before it goes to the background. `hv_vgpu_virgl_quiesce` now waits for Vulkan too: first until each context has read its commands, then until each ring is empty, then until each queue has left the GPU. It gives up after the time that the caller sets (1.5 s in the app).

### Isolation

Upstream runs each Venus context in its own process. iOS cannot start one. virglrenderer has a mode with threads (`-Drender-server-mode=thread`), and UTM uses it on iOS. The prototype uses it on both systems.

The cost is that a fault in the driver ends the virtual machine. This happened in the prototype: with Mesa 26.1.6 and KosmicKrisp, Metal's own compiler code called `abort` inside `renderCommandEncoderWithDescriptor`, and `tuxvm` died with signal 6. A guest program with no privileges can cause this. The guest also controls the arguments of every Vulkan call that virglrenderer passes on, in the process that holds the app's data. Merge request 1706 lists cases where a failed pipeline crashes the server and "the whole VMM in thread mode" ([open](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1706)).

Damaged Venus commands show how often this happens. The test sends the triangle's own command stream with up to four changed bytes or words, 20 times in one process. On the Mac, 67 such processes ran on KosmicKrisp: 43 ended normally, 23 ended in a crash and one never returned, because a damaged copy command made Metal allocate without end. 51 ran on MoltenVK, and 14 crashed. Every crash whose stack was read was in the driver, in its shader compiler or in Metal, and none was in virglrenderer. A build with AddressSanitizer found no memory error in virglrenderer.

This cannot be fixed at the border between guest and host. Vulkan leaves invalid use undefined, and a renderer that passes calls on cannot check them all. The commands of the virtio GPU itself (blobs, mappings, contexts, fences, scanout) are a different matter: after the corrections in [Stage 2](#stage-2), 60,000 random requests on the Mac caused no crash and no lost answer.

For this reason Vulkan is a separate setting, off by default.

## What it needs from the guest

- Debian 13 has Mesa 25.0.7, with `virtio_icd.json` and Zink in its packages. It is enough for Vulkan 1.3, OpenGL programs, Xwayland and labwc. `trixie-backports` has 26.1.6.
- KWin needs the newer Mesa. The kernel's virtio GPU has no buffer modifiers, and only newer versions of Zink accept that on Venus (`can_do_invalid_linear_modifier`).
- The image needs `mesa-vulkan-drivers`, which it does not install today. That package also brings lavapipe and drivers for hardware that the guest never has.
- `config-debian-16k` has what is needed: `CONFIG_DRM_VIRTIO_GPU=m`, `CONFIG_DRM_VIRTIO_GPU_KMS=y`, `CONFIG_VIRTIO_PCI=y`. The kernel reported `+resource_blob +host_visible +context_init`. The 16 KB pages match the host's, so a blob maps page for page.
- Video decode uses virgl's VA-API driver. It keeps working, because the virgl capability sets stay. Its frames are ANGLE textures, though, and a Zink compositor or player cannot import them. A desktop on Zink would copy decoded frames through guest memory or lose acceleration. This was read in the code and not run. The separate hvcodec device writes to guest memory and does not depend on the renderer.

## iOS

**Linking.** The app loads KosmicKrisp as a framework of its own with `dlopen` (9.0 MB, minimum iOS 26), so nothing of Mesa is linked into the app. The first experiment linked everything into one binary instead. `libtuxvm.a`, virglrenderer with Venus and its server, ANGLE and MoltenVK link statically into one arm64 iOS binary (16.2 MB, minimum iOS 17). The same with KosmicKrisp works too (19.7 MB, minimum iOS 26). Mesa's symbols collide with virglrenderer's copy of the same code, so KosmicKrisp must first become one object that exports only `vk_icdGetInstanceProcAddr`. Neither of those two binaries ran on a device.

**Executable memory.** No part of this makes code in the app's process. Both drivers give Metal shader source at run time, as ANGLE does.

**Shared memory.** virglrenderer allocated every mappable buffer with `shm_open`, which the signed app may not call (`EPERM`). The server runs in the same process, so Mach memory entries now replace the files (`virgl_shm.c` in the patch). A number stands where the file descriptor was, and no buffer takes a descriptor.

**Shader stalls.** Venus runs each context on its own threads, so a compile stops one program and not the whole desktop as with virgl. Metal's compile still takes the same time. The app keeps ANGLE's results on disk. MoltenVK and KosmicKrisp hand their pipeline caches to the guest through Vulkan, and Mesa stores them in the guest's home folder.

**Memory.** Buffers that the guest maps count as the app's memory, with the guest's RAM. Each has two mappings, one for the driver and one in the guest's window, and without `MAP_MEM_LEDGER_TAGGED` its pages count twice in the footprint. All shared memory and all device memory of the drivers together have a cap: 1 GB on iOS, 4 GB on the Mac, or `HV_VENUS_MEM_MB`. The guest sees the cap as the size of the memory heap. On iOS an allocation also fails when it would leave the app less than 384 MB below its limit.

**Heat.** Not measured. Zink moves driver work into emulated CPU code, so an OpenGL program costs more CPU time in the guest than a Vulkan one.

**GPU family.** Apple's tables of 23/10/2026 list the A19 as family 10 and the M6 as family 11, and do not list the A20 ([PDF](https://developer.apple.com/metal/Metal-Feature-Set-Tables.pdf)). Measured on 24/12/2026: an iPhone 18 Pro reports `Apple A20 Pro GPU: Apple GPU family 11; Metal 3, 4; working set 8192 MB; largest buffer 6144 MB` (the `gpu` line that the app writes to `Documents/tux.log` at each start, `GPUFamily.swift`).

| Feature | First family | Used for |
|---|---|---|
| Mesh shaders, Metal 4 | 7 (A14) | MoltenVK's geometry shaders; all of KosmicKrisp |
| Depth bounds test, sampler minimum and maximum | 10 (A19) | optional Vulkan features |
| RGB pixel formats, with RGB32 texel buffers | 11 | OpenGL 4.0 and later on KosmicKrisp |

## Licences

KosmicKrisp is MIT, as virglrenderer is, and adds only a notice. MoltenVK and SPIRV-Cross are Apache-2.0. [docs/licensing.md](licensing.md) says that a build with ANGLE already contains Apache-2.0 code, so it can be handed out only under GPL-3.0-or-later. MoltenVK leads to the same result, so neither driver changes the terms of a graphics build. This is a technical reading and not legal advice.

The source offer grows by the pinned commits and the patches in `tools/gfx/venus`. MoltenVK's use of Metal's private API would matter for the App Store, where Tuxedo cannot go in any case.

## Risk to the present desktop

With `VENUS=1` absent, the new code is not compiled. Three details of `devices/virtio_gpu.c` changed in all builds and give the same result there: the answer order has a 64-bit key, its hash includes the ring (always 0), and the check of a capability set's version names the two virgl sets. After the change `test-vgpu-virgl` (197, 217 and 9 checks), `test-virgl-host`, `test_virt` (1473 checks), `test-linux-accel` and both iOS libraries passed.

If the app offers Venus next to virgl, the desktop still uses virgl, but the guest kernel then has blob resources and context types for virgl too. The desktop ran that way in the prototype. It has not had the soak that the current path has had.

## Decision table

| | Venus, MoltenVK fork | Venus, KosmicKrisp | Stay with virgl |
|---|---|---|---|
| Vulkan | yes | yes | no |
| OpenGL without an override | 3.2 | 3.3; 4.6 expected on GPU family 11 | 2.1 |
| Desktop proven | labwc, KWin | no | yes |
| Upstream | deprecated, a fork of a fork | active, but three open merge requests | stable |
| iOS | shipped by UTM | in UTM as experimental | shipping |
| Isolation | none | none | none |
| Work left | medium | medium, plus following Mesa | none |

## Phone probe

Run on 24/12/2026 on an iPhone 18 Pro (A20 Pro, iOS 27), in the signed app with no guest (`TUX_VKPROBE=1`, [tools/gfx/venus](../tools/gfx/venus/README.md)). The logs are in `build/evidence/experimental/gfx/vkprobe` on the build Mac.

| | MoltenVK 1.4.2 | KosmicKrisp (Mesa 27.0.0-devel) |
|---|---|---|
| Vulkan | 1.3.334, 137 device extensions | 1.4.370, 148 device extensions |
| RGB32 texel buffers | no | yes, all three formats |
| OpenGL level that the features allow | 3.2 | 4.6, nothing missing |
| Triangle, every pixel checked | pass | pass |
| First pipeline | 1593 ms | 34 ms |
| One frame (draw, copy, wait) | 0.24 ms | 0.19 ms |
| Library load | 5 ms | 1339 ms |
| Device creation | 1045 ms | 2556 ms |

The library load and the device creation were measured while the app touched 1.5 GB of memory at its start. [Stage 2](#stage-2) has the times without that.

- `shm_open` is refused in the signed app (`Operation not permitted`). A Mach memory entry, a 256 MB reservation and 16 threads work.
- virglrenderer's Venus server starts on threads, but a context failed with error 12 with both drivers. A build with log lines at each step showed the cause: `alloc_memfd(proxy-ctx, 256): shm_open: Operation not permitted (errno 1)`, the first allocation of a context.
- The OpenGL level is what the driver's features allow by Mesa's rules. No OpenGL program has run on the phone, because that needs a guest.

## Stage 2

Run on 24/12/2026. The logs are in `build/evidence/exp2/gfx` on the build Mac.

On the same iPhone, in the signed app and with no guest, the probe now has three parts for each driver. The second part sends the triangle as Venus commands through a ring in shared memory, encoded with Mesa's own protocol headers. The third part runs `tests/test_vgpu_venus.c`: the virtio GPU of the engine with OpenGL on ANGLE and Vulkan together, driven through its control queue, with the buffers at the guest's address.

| | MoltenVK | KosmicKrisp |
|---|---|---|
| Library load, device creation | 17 ms, 4 ms | 303 ms, 11 ms |
| Footprint of the driver after the triangle | +32 MB | +34 MB |
| Triangle, one frame, driver called directly | 0.39 ms | 0.25 ms |
| Venus context | 0.07 ms | 0.04 ms |
| The same triangle as Venus commands, every pixel checked | pass, 0.44 ms | pass, 0.30 ms |
| First frame through Venus | 1.5 ms | 1.0 ms |
| OpenGL level that Venus passes on | 3.2 | 4.6, nothing missing |
| The device test, 70 checks | pass | pass |
| 64 MB of shared pages, first and second mapping | +64.0 MB, +0.0 MB | +63.9 MB, -0.1 MB |

A real guest on the Mac (Debian 13, Mesa 25.0.7, stock `virtio_icd.json`) with the new memory:

| | MoltenVK | KosmicKrisp |
|---|---|---|
| `vulkaninfo` | 1.3.269, `Virtio-GPU Venus (Apple M4 Pro)` | the same |
| Triangle, every pixel checked (`vktri`) | pass | pass |
| OpenGL through Zink (`gltest`) | pass, 3.2 core | pass, 3.3 core |
| `HV_JIT_SPLIT=1`, and four pauses of 1.5 s during 40 runs of `vktri` | not run | pass, 40 of 40 correct |

The work on it found these faults in virglrenderer's thread mode, and the patch corrects them:

- The table of fences was shared with the server and was destroyed when the last context ended. A fence that retired after that crashed the process.
- Darwin's `poll` reports a hangup only when it is asked for, so the fences of a broken context never retired.
- A fence on a queue that does not exist never retired.
- `VkRingPriorityInfoMESA` reached `setpriority(PRIO_PROCESS, ...)`, so a guest could lower the priority of the whole app.

The threads of the server ran at the default priority. They now have the class `USER_INITIATED`. The effect was not measured.

A broken driver call can also block. A context that never returns from Metal blocks the server, then the next context that opens, and with it the renderer thread that also draws the virgl desktop. The guest keeps running, and a stop of the machine abandons the renderer.

## Plan

The sizes are for one developer who knows the code, and they are guesses.

1. **Phone probe, done.** See [Phone probe](#phone-probe): both drivers start and draw, KosmicKrisp has RGB32 texel buffers, and `shm_open` does not work in the signed app.
2. **Vulkan for programs, built, not yet run in a guest on a phone.** Shared memory from Mach, a cap on memory, a pause that waits for the Venus queues, thread priorities, tests with random input, and a setting that is off by default. See [Stage 2](#stage-2). The desktop stays on virgl, and Vulkan windows use `wl_shm`. A package with it needs `TUX_VULKAN=1` ([tools/gfx/venus](../tools/gfx/venus/README.md#app)).
3. **OpenGL 4 for programs, 1 to 2 weeks.** `mesa-vulkan-drivers` in the image, and a command that starts one program on Zink. Choose KosmicKrisp if its merge requests are in a Mesa release by then.
4. **Sharing with the virgl desktop, 2 to 3 weeks.** Give virglrenderer's OpenGL side an import of shared memory, so a Vulkan or Zink window needs no copy.
5. **Desktop on Zink, open.** Only if stage 4 fails or virgl becomes a dead end. It needs the scanout without a copy, a faster path for shared memory clients, and an answer for video decode.

## Not verified

- On an iPhone, a guest on Venus, its speed under load, and heat. The probe has no guest and no emulated CPU beside it.
- A pause on the phone when the app really goes to the background with Vulkan work in the GPU. The probe pauses the renderer with the app in front.
- OpenGL 4.6 without an override. The phone's driver has every feature that Mesa's rules ask for, but no OpenGL program has run on it.
- What the priority of the server's threads changes.
- Whether 1 GB is the right cap for a phone.
- Correct rendering beyond the listed drawings. No conformance suite ran in the guest.
- A desktop on KosmicKrisp, a complete Plasma session on Zink, and real applications such as games, Blender or a browser.
- Why glmark2's 21st scene (`ideas` in its default order) and the geometry shader with Mesa 26.1.6 fail in MoltenVK, and why Metal ends the process with KosmicKrisp and Mesa 26.1.6.

## Open questions

1. What is OpenGL 4 for? A named program would decide between stage 3 and a wait for KosmicKrisp.
2. Is it acceptable that a program in the guest can end the virtual machine through a driver fault, if the setting is off by default? On the phone it ends the app. A signal handler that stops only the faulting thread is possible, but the process would go on with a heap that may be damaged, beside the guest's disk.
3. May the image take Mesa from `trixie-backports`? KWin on Zink needs it, and it changes the graphics driver of every desktop.
