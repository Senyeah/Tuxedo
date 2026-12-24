# Vulkan prototype

A Linux guest gets Vulkan through Venus, and desktop OpenGL through Zink on top of it. The results, the design and the plan are in [docs/gl4-vulkan-research.md](../../../docs/gl4-vulkan-research.md). A normal build of the app contains none of this. An engine built without `VENUS=1` does not contain it, and the app gets it only with [`TUX_VULKAN=1`](#app) or as the [phone probe](#phone-probe).

## Run it on the Mac

It needs the libraries of `tools/gfx/build-deps.sh` (read only) and Xcode.

```sh
tools/gfx/build-venus.sh macos                                  # MoltenVK and virglrenderer into build/gfx-vk, about 3 minutes
make GFX=1 VENUS=1 B=build/venus build/venus/tuxvm
/bin/cp -c "$MAIN/build/linux/debian-desktop.img" my.img        # a clone: the guest installs packages
tools/gfx/venus/run-guest.py my.img                             # vulkaninfo, a checked Vulkan triangle, checked OpenGL drawings
```

`MAIN` is the main checkout. `run-guest.py` needs a network for its first run, because the image has no `mesa-vulkan-drivers`.

Three environment variables control the `VENUS=1` tool when it runs with `--gpu-accel`:

| Variable | Effect |
|---|---|
| `HV_GPU_VENUS=1` | Offers Venus to the guest next to virgl. Without it the tool behaves as a `GFX=1` build |
| `VKR_VULKAN_LIBRARY=PATH` | The host's Vulkan driver, a `.dylib`. Without it the renderer looks for `libvulkan.dylib`, then `libMoltenVK.dylib` |
| `HV_VENUS_MEM_MB=N` | The most that all Vulkan memory of the guest may take together. Default 4096, on iOS 1024 |

`HV_VIRGL_VERBOSE=1` also prints the messages of the Venus server.

In the guest, one program uses Zink with `MESA_LOADER_DRIVER_OVERRIDE=zink GALLIUM_DRIVER=zink`. For a whole desktop, export both from a file in `/etc/profile.d` and write `gles2` to `/etc/tux/renderer`. KWin also needs Mesa 26.1.6 from `trixie-backports`.

## Test

```sh
tools/gfx/venus/build-vkprobe.sh macos                          # once: also makes Mesa's encoders of the Venus protocol
make GFX=1 VENUS=1 B=build/venus test-vgpu-venus                # MoltenVK, or the driver in VKR_VULKAN_LIBRARY
build/venus/test_vgpu_venus commands 10000 SEED                 # random requests in the GPU's control queue
build/venus/test_vgpu_venus stream 20 SEED                      # damaged Venus commands
```

`tests/test_vgpu_venus.c` drives the virtio GPU with no guest: blobs, the window, a triangle sent as Venus commands, the memory cap, a blob as the scanout, a pause, a broken context and a reset. `stream` is not a pass or fail test: a driver can crash on a damaged command and end the process. The research document says how often.

## App

```sh
tools/gfx/build-venus.sh ios
tools/gfx/venus/build-vkprobe.sh ios          # for the KosmicKrisp framework
TUX_VULKAN=1 ios/scripts/package_ipa.sh       # ~/Desktop/Tuxedo-vulkan.ipa
```

The package has the engine with `VENUS=1`, the virglrenderer of `build-venus.sh` and the KosmicKrisp framework. Settings > Engine then shows the switch Vulkan, off by default. A machine needs graphics acceleration for it, and its guest needs `mesa-vulkan-drivers`. While the switch is off, the engine offers no Vulkan and the driver is not loaded.

## Phone probe

The probe answers what only a device can: whether each driver starts, which OpenGL level its GPU allows, and whether the calls that Venus's server makes pass the sandbox. It needs no guest. It loads a driver, prints the facts, draws the triangle of `guest/vktri.c` and checks every pixel, then draws it again into imported shared memory. After each driver it starts virglrenderer with Venus on threads and sends the same triangle as Venus commands (`venus_client.c`). Last, it runs `tests/test_vgpu_venus.c` with the engine's own GPU device.

```sh
tools/gfx/venus/build-vkprobe.sh ios          # after build-venus.sh ios; VkProbe, MoltenVK and KosmicKrisp frameworks in build/gfx-vk/ios
TUX_VKPROBE=1 ios/scripts/package_ipa.sh      # ~/Desktop/Tuxedo-vkprobe.ipa
```

Start the app with `TUX_VKPROBE` set to `moltenvk`, `kosmickrisp` or `both` in its environment, and read the `vkprobe` lines in `Documents/tux.log`. Without the variable the app loads none of the three frameworks. Without `TUX_VKPROBE=1` at build time the app has neither the code nor the frameworks. Unlock the phone first, because iOS stops GPU work of an app that is not in front.

The app touches 1.5 GB at its start, so the probe waits until its footprint is steady. Each driver is a framework of its own, opened with `dlopen`. Mesa and virglrenderer hold copies of the same functions, and the app already links another virglrenderer, so one static binary would clash.

| Line | Meaning |
|---|---|
| `RESULT <driver>: PASS; ...` | The triangle is correct. The line ends with the OpenGL level and what a higher one lacks |
| `RESULT <driver>: FAIL; ... stopped by: ...` | It started, then a call failed or pixels were wrong |
| `RESULT <driver>: FAIL, it did not start: ...` | The library, the instance or the device failed |
| `RESULT venus over <driver>: ...` | The triangle as Venus commands, with the render server inside the app |
| `RESULT device over <driver>: ...` | The device test |
| `RESULT <driver>: HUNG, ...` | No line for 45 s. The line above it names the step |
| no `RESULT`, then `*** FATAL SIGNAL` | The driver crashed the app in the step that the last `vkprobe` line names |

`build-vkprobe.sh macos` makes the same probe as a Mac program, `build/gfx-vk/macos/vkprobe-mac DRIVER MOLTENVK.dylib KOSMICKRISP.dylib`. `build-venus.sh sim` and `build-vkprobe.sh sim` make it for the simulator with MoltenVK only. There Metal ends the first frame with an internal error, so the simulator tests the app's part and not the drawing. The time of the first pipeline is right only on the first run, because Metal keeps compiled shaders for the app.

## Files

| File | Content |
|---|---|
| `../build-venus.sh` | Builds both libraries at the commits in `../versions.env` |
| `moltenvk-zink.patch` | `VK_EXT_depth_clip_enable`, the geometry shader limits, and logic operations on mesh pipelines |
| `spirv-cross-robust-array.patch` | Buffer bounds checks for an array of storage buffers, which Zink uses for every one |
| `virglrenderer-venus.patch` | Shared memory from Mach memory entries (`virgl_shm.c`), a memory cap, a wait for idle queues, thread priorities, corrections for a server on threads, import of a shared resource as device memory, which every compositor needs, and a driver chosen by path or used without the Vulkan loader |
| `run-guest.py`, `guest/` | The check and its programs |
| `build-vkprobe.sh`, `probe/` | The phone probe, and the Venus client that the test uses too (`venus_client.c`, `vn/`) |

## KosmicKrisp

Nothing here builds it. This is what was done by hand on 24/12/2026:

1. Clone Mesa at `MESA_KK_COMMIT` and apply the diffs of merge requests 44221 and 44928.
2. Give Meson an LLVM 22 with libclc and the SPIR-V translator (conda-forge has all of them). They build Mesa's shader tools only, and the driver does not link LLVM.
3. Configure with `-Dplatforms=macos -Dvulkan-drivers=kosmickrisp -Dgallium-drivers= -Dopengl=false -Dglx=disabled -Degl=disabled -Dgbm=disabled -Dllvm=enabled -Dmesa-clc=enabled -Dinstall-mesa-clc=true -Dprecomp-compiler=enabled -Dinstall-precomp-compiler=true` and a minimum system of macOS 26.
4. Run `ninja src/compiler/spirv/vtn_asm.y.c` before the full build. Without it a parallel build stops, because a dependency on that file is missing.
5. For iOS, apply UTM's patch and configure a second build with `-Dllvm=disabled -Dmesa-clc=system -Dprecomp-compiler=system`, with the tools of the first build on the path.

Point `VKR_VULKAN_LIBRARY` at `libvulkan_kosmickrisp.dylib`. `MESA_KK_EXPERIMENTAL=custom_border` turns on border colours.
