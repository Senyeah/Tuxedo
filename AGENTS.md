# AGENTS.md

A guide for coding agents working in this repository. It covers the whole project: the engine, the iOS app, the Linux guest and the build system, feature by feature. Read the section for the area you are changing, then the conventions and invariants near the end before you commit.

Tuxedo boots a whole arm64 machine inside an iOS app. U-Boot starts Debian's own kernel, systemd comes up, and from there it is ordinary Debian with `apt`, `sudo` and a desktop. iOS gives apps no hypervisor, so Tuxedo translates the guest's code with its own arm64-to-arm64 JIT and emulates the MMU, the interrupt controller and every device itself. There is no QEMU underneath. The same engine builds and runs on a Mac as a command-line tool (`build/tuxvm`) and links into the iPhone app. Tuxedo is a GPL-2.0-or-later fork of Henge, which does the same trick for macOS guests on an iPad.

## Contents

- Branches and repository hygiene
- Repository layout
- Build, run and test
- The engine: CPU and JIT (`core/`)
- The engine: the virt board and devices (`devices/`)
- The engine: host integration and the Mac CLI (`host/`)
- Graphics, video and guest Vulkan
- The iOS app: machines, install and the session
- The iOS app: input, pointer and displays
- The iOS app: the iPad screen, the vault, folders, forwards and the wizard
- The Linux guest: images, packages, desktops and the catalogue
- Feature to code map
- Conventions
- Invariants that break the guest or the host if ignored
- Known limits
- Documentation index

## Branches and repository hygiene

`main` is the stable base. `experimental` is the active development line and is well ahead of `main`; `main` is an ancestor of it. The iPhone runs builds of `experimental`, so a phone build from a `main`-based branch would drop features the phone has. Cut new work from `main`.

Features that live only on `experimental` at the time of writing: the UI redesign (the Machines home card, the single machine page, the one-page New Machine, capsule indicators and the control drawer), guest Vulkan behind a build flag, Tuxedo Insights 1.1.0, the iPhone Mirroring pointer path, the CPU and TLB engine review (`core/light.c`, `core/probe.c`, `docs/cpu-audit.md` and many engine tests), and `tux-power` orderly shutdown. These are marked "experimental only" in the sections below. A feature with no such mark is present on both branches.

This is a public fork. Do not add any maintainer's personal name to files, commits, or test data. Do not add AI or co-author attribution to commit messages or merge requests. Plan files (`docs/*-plan.md`, `LINUX-PLAN*.md`, `docs/iphone-checklist.md`) are kept out of the public tree through `.git/info/exclude`; do not add them to git. New source files carry `SPDX-License-Identifier: GPL-2.0-or-later`.

## Repository layout

| Path | What is in it |
| --- | --- |
| `core/` | The guest CPU, the block JIT, the software MMU, exceptions and system registers. |
| `devices/` | The virt board and every guest-visible device (GICv3, timers, PL011/PL031/PL061, PCIe, virtio, xHCI, the device tree, guest RAM, the virtio GPU model). |
| `host/` | What runs around the engine: VM lifecycle, the JIT region, the kernel loader, disk files, user-mode networking, the virtio-fs server, the WebDAV share and wallet, sound, power and the Mac CLI. |
| `ios/` | The iPhone and iPad apps. `Tuxedo/` is the main app, `TuxJITHelper/` the JIT helper, `TuxScreen/` the iPad screen app, `Link/`, `Pad/` and `Shared/` are shared code, `TuxSim/` the simulator target. `scripts/` has the build scripts, `deps/` the prebuilt libraries, `project.yml` the XcodeGen source. |
| `tools/linux/` | The Debian guest: image and firmware builders, the five guest `.deb` packages, the Additions media and about 40 guest checks. |
| `tools/gfx/` | The static graphics libraries (ANGLE, libepoxy, virglrenderer) and their patches, plus the experimental Vulkan build. |
| `tests/` | Instruction-level and block-level C tests of the engine, and pure-logic Swift tests of the app. |
| `docs/` | Architecture and design notes. See the index at the end. |
| `ci/`, `.github/`, `bitrise.yml` | Continuous integration (build checks only). |

## Build, run and test

The engine is C11 built with one `clang` call per file. The app is built with Xcode 27 and XcodeGen. The Linux parts build inside arm64 Docker containers on an Apple Silicon Mac.

### The Mac engine and tests

```bash
brew install pkgconf libslirp
make
```

`make` builds `build/tuxvm` (the CLI), `build/tuxvm-ref` (a Hypervisor.framework reference used only for comparison), `build/hvsparse` and the test binaries. Boot a guest on the Mac from the built images:

```bash
build/tuxvm --firmware build/linux/u-boot.bin --disk build/linux/debian-console.img --ram 2048 --cpus 2
```

`tuxvm` writes to the disk, so boot tests and manual runs should use a clone (`cp -c source.img run.img`). `Ctrl-A x` quits, `Ctrl-A p` presses the power key, `Ctrl-A s` pauses.

Run the tests:

```bash
make test
```

`make test` builds everything and runs the C engine tests and the Swift tests for `ios/Pad` and `ios/Link`, with `ulimit -s 65520` set in the recipe. That stack size is required: a test keeps a whole `HvCpu` (its TLB is over 2 MB) on the stack. To run one C test by hand, set the limit yourself:

```bash
make build/test_jit && (ulimit -s 65520 && ./build/test_jit)
```

`make test` does not run most of the app's Swift logic tests. Run the specific target for the file you change (for example `make test-machines-model`, `make test-display-routing`, `make test-vault`, `make test-install-queue`). `make gate-engine` is the wide engine gate: the tests, the bridge lifecycle, the display check, both iOS libraries, the device-tree comparison and the guest smoke boots. It does not run `sim_build.sh`.

Around 45 `test-linux-*` targets each boot a real guest on an APFS clone and check one thing (`test-linux-accel` the GPU path, `test-linux-video` decode, `test-linux-forward` SSH through a port forward, and so on). They need the images in `build/linux`.

### The iOS app

You need Xcode 27 or later, `xcodegen`, and a built Husk checkout at `~/Documents/Coding/Husk` (or point `HUSK` at yours), from which `fetch_deps.sh` copies StikJIT, the pairing library, libslirp and glib.

```bash
ios/scripts/fetch_deps.sh
make ios-lib
make linux-additions
ios/scripts/package_ipa.sh
```

`package_ipa.sh` runs `xcodegen`, builds an unsigned Release `Tuxedo.app`, signs it ad hoc inside out, verifies every entitlement embedded, stamps `TuxBuildCommit` and `TuxBuildDate`, and writes `~/Desktop/Tuxedo.ipa` for SideStore or AltStore to re-sign. `--trollstore` writes a `.tipa` with the keys TrollStore bans removed.

- Signing: `TUX_ENTITLEMENTS` picks the entitlements file. Default `Tuxedo/Tuxedo.entitlements`; `Tuxedo/Tuxedo.personal.entitlements` for a free personal team; `Tuxedo/Tuxedo.developer.entitlements` for a paid team (extended virtual addressing, a one-year development profile). For `xcodebuild` pass it as a build setting, because `project.yml` sets it and an environment variable does not override that; for `package_ipa.sh` pass it as an environment variable. `dynamic-codesigning` is never granted, so JIT needs an attached debugger.
- `make linux-additions` builds the wizard's media and needs Docker. Without it the app still builds and the wizard has nothing to install from; the build only warns unless `TUX_REQUIRE_ADDITIONS=1`.
- Graphics acceleration is linked in only when `tools/gfx/build-deps.sh` has run first (8 to 9 GB of sources, 30 to 60 minutes). Without the libraries the app builds silently with no acceleration. Check `build/gfx/ios/lib/libvirglrenderer.a` and `build/gfx/sim/lib/libvirglrenderer.a` before a device build.

### The iOS Simulator

```bash
ios/scripts/sim_build.sh [device name or UDID]
```

This builds the `TuxSim` target, boots a simulator if none is booted (default iPhone 18 Pro), installs and launches, and prints the path of `tux.log` in the app container. The simulator needs no phone, signing or Husk checkout. It differs from the device app: networking is a stub (no guest network unless `tools/build_sim_net.sh` built simulator libslirp from a Husk checkout), pairing is a stub, and there is no JIT helper (a simulator process is a macOS process, so the JIT region is made in place with no debugger).

### Graphics libraries

```bash
tools/gfx/build-deps.sh            # ANGLE, libepoxy, virglrenderer for macos, ios and sim
tools/gfx/build-deps.sh --only virgl   # rebuild one after a patch change
tools/gfx/build-deps.sh --check    # verify the library platforms
make GFX=1                         # tuxvm and tests with the virgl renderer
```

`build/gfx` lives in the main checkout and is shared by every worktree. `make clean` keeps `build/linux` but removes everything else under `build/`, including `build/gfx`; rebuilding it takes 30 to 60 minutes.

## The engine: CPU and JIT (`core/`)

`core/` classifies and translates A64 guest code, runs it natively, and emulates the stage-1 MMU, exceptions, system registers, PSCI, and multi-CPU TLB and code coherence. The guest has only EL0 and EL1, AArch64 only, with no SVE, SME, stage 2, PMU or hardware single-step.

Key files: `core/translate.c` (the block translator), `core/dispatch.c` (the run loop, block lookup and publish, chaining, `WFI`/`WFE`, the stop-the-world flush), `core/mmu.c` (the page walker, the TLB, the per-address-space stash), `core/sysreg.c`, `core/exception.c`, `core/classify.c`, `core/operands.c`, `core/memop.c`, `core/machine.c` (init, cross-CPU requests, the kicker, code invalidation). The entry and exit assembly is `host/enter.S`, and the executable memory is `host/jit_region.c`. Experimental only: `core/light.c` (the light SVC and ERET path) and `core/probe.c` (asks the host CPU whether an uncommon instruction word is legal, so it cannot fault the host process).

How the translator works. Guest and host are both arm64, so most instructions are copied into the translated block unchanged. Only these are rewritten: loads and stores (through an inline TLB with a slow path); PC-relative instructions and branches (the guest PC is filled in, and same-page branches chain directly); system-register access, exceptions and barriers that touch guest state (they call helpers); pointer-authentication instructions (a strip or a no-op, since the host's keys are not the guest's); and any instruction that uses a register the translator reserves. Guest x6, x7, x15, x18 and x28 live in the `HvCpu` context, so the host's x6, x7 and x15 are free scratch, and the host SP holds the guest SP while a block runs. Each block has a hot part (straight-line code) and a cold part (unchained stubs, memory slow paths and the literal pool), so rarely-taken paths do not sit between the common ones.

Chaining and dispatch. A block is at most 128 guest instructions and never crosses a 16 KB page. Same-page branches chain directly; cross-page branches check that the target page still maps the same code (an `exec_tag` compare). Indirect branches go through a per-CPU two-way cache keyed on the virtual address and a per-address-space salt, and returns go through a per-CPU return table so the host's return predictor works. Blocks are translated into a thread-local buffer with no lock and published under a mutex; they are never freed one at a time. When the region or the block table fills, one CPU stops all the others and drops everything (`stop_the_world`, `hv_flush_blocks`).

The software MMU. Guest and host both use 16 KB pages, so guest RAM maps onto host pages directly, and a guest mapping smaller than 16 KB never enters the TLB. The TLB is 16384 slots across four tables (EL0, EL1, EL1+PAN, unused). An entry is `{read_tag, write_tag, exec_tag, addend}`; the host address is the guest VA plus the addend. A miss goes to the cold path, then to a C refill, then reruns the access; a complex access (vector structures, atomics, device or code-page writes) is emulated whole in C. Experimental only: an inline stack-pointer window that checks a copy of the stack page's entry at a fixed offset, address-free translation for young processes (Linux randomises addresses, so a process gets address-specific blocks only after it has run for about 16 ms), and a per-process TLB stash that survives a context switch.

Multiple CPUs. `HV_MAX_CPUS` is 8, each with its own thread, TLB and caches, running in parallel. Only the owner changes its own TLB; other CPUs post requests and wait. A shareable TLBI of a page or a small range is applied to other CPUs by the sender. A page becomes code only after every CPU has lost write permission; a write (from the CPU slow path or device DMA through `hv_dma_written`) clears the mark, bumps the page generation, and unchains stale blocks.

Three files run with the guest's SIMD registers live and are therefore built with `-mgeneral-regs-only`: `core/mmu.c`, `core/exception.c` and (experimental) `core/light.c`. Code on those paths must not use SIMD or call libc memory routines. `docs/cpu-audit.md` (experimental) records the review of 24/12/2026, the safe comparison switches (`HV_PIC=0`, `HV_SPWIN=0`, and others) and the unsafe ones; its numbers are from a Mac, not a phone.

Tests: `test_jit`, `test_mmu`, `test_mem`, `test_classify`, `test_operands`, `test_exc`, and (experimental) `test_light`, `test_memfuzz`, `test_tlbfuzz`, `test_picfuzz`. The `.S` and `.s` files in `tests/` are the guest programs the harness runs natively and under the JIT to compare.

## The engine: the virt board and devices (`devices/`)

The board follows QEMU's `virt` machine (`gic-version=3,highmem=off`) and adds an I2C bus with battery, backlight and temperature chips. `devices/virt.c` builds it, `devices/virt_fdt.c` writes the device tree with the writer in `devices/fdt.c`, and CPU 0's tick polls the devices.

Memory map (`devices/virt.h`):

| Region | Address |
| --- | --- |
| Flash 0 (U-Boot) | `0x00000000`, 64 MB, read-only RAM |
| Flash 1 (env) | `0x04000000`, 64 MB, all `0xff` |
| GICv3 dist / redist | `0x08000000` / `0x080a0000` |
| PL011 / PL031 / PL061 | `0x09000000` / `0x09010000` / `0x09030000` |
| OpenCores I2C (Tuxedo only) | `0x090c0000` |
| PCIe MMIO / ECAM | `0x10000000` / `0x3f000000` |
| RAM | `0x40000000` |

PCI slots are a fixed order and are an ABI that guest scripts rely on: 0 bridge, 1 virtio-blk (root disk), 2 virtio-net, 3 virtio-rng, 4 xHCI, 5 virtio keyboard, 6 virtio mouse, 7 virtio-gpu, 8 virtio-snd, 9 virtio touchscreen, 10 virtio pointer (absolute, experimental only). Optional devices follow in a set order (balloon, virtio-fs, hvcodec, swap disk, and the memory-report balloon), and the guest finds those by tag, serial or type. There is no MSI or MSI-X: every device uses INTx, with the line chosen as slot modulo 4. Add new devices after the existing ones, never reorder `hv_virt_create`, and update the slot assertions in `tests/test_virt.c`.

The virtio transport is modern only, one 16 KB BAR 4. Each device: blk runs on four worker threads with discard and a flush fence; net is user-mode NAT; rng is `arc4random`; input is the keyboard, a relative mouse, a protocol-B touchscreen and (experimental) an absolute pointer; snd is one output stream per card, with the guest clock paced by the host pulling audio; fs carries the Files-app folders (FUSE logic is in `host/fs_server.c`); hvcodec is a DMA device for guest video codecs; balloon can return memory and, in the memory-report instance, tells the guest how much RAM is free. The xHCI controller presents a boot keyboard on port 1 and a Magic Trackpad 2 on port 2 (Apple's multitouch format, which Linux's `hid-magicmouse` drives), plus hot-plug ports 3 and 4 for the linked remote screen's touchscreen and mouse.

Every device DMA write into guest RAM must call `hv_dma_written`, or the JIT can run stale translations; `hv_virtq_write` does it, but direct `hv_phys_ptr` writes (block reads, fs replies, hvcodec and GPU transfers) must call it. Anything that queues work for the guest must call `hv_machine_wake`, or the work waits up to 100 ms for the CPU 0 poll. A new polled device must be added to `tick_locked` in `virt.c` and to `hv_virt_destroy`.

Tests: `test_virt`, `test_devices`, `test_fdt`, `test_virtio_fs`, `test_virtio_hvcodec`, `test_xhci_remote`, and `make test-linux-dtb` (compares the device tree with QEMU's, node by node).

## The engine: host integration and the Mac CLI (`host/`)

`host/` is the glue around the engine and builds into both `build/tuxvm` (via `main.c`) and the static library `build/ios/libtuxvm.a` (via `make ios-lib`). The app drives it through the C bridge `ios/Tuxedo/Native/tux-vm.c`.

- `host/vm.c` and `vm.h`: machine create, start, stop and destroy; the CPU, kicker and CPU 0 threads; pause and background; the 256 KB console ring; the pointer queue; shutdown. Only one machine runs per process. `HvDisplayOps` is the only route to the display.
- `host/jit_region.c`: one append-only JIT region, reset whole when full. On macOS it is `MAP_JIT` RWX toggled per thread; on iOS (and with `tuxvm --phone`) it is a read-execute mapping with a separate read-write alias, code written through the alias and run at the base. On iOS the RX memory is granted by a debugger and passed in, and the app keeps the mapping across boots so a reboot does not repeat the handoff.
- Networking: `host/net_slirp.c` runs libslirp on one thread (`tux-net`). The guest sits at `10.0.2.15` and reaches `10.0.2.2` (host), `10.0.2.3` (the DNS proxy in `dns_proxy.c`), and `10.0.2.4` (a Unix socket in the app's storage; no TCP port is opened). `host/net_forward.c` keeps the port-forward table: IPv4 only, phone ports 1024 and up, bound on Wi-Fi, Ethernet, hotspot and VPN interfaces, never on cellular.
- `host/fs_server.c`: a transport-independent FUSE server for the Files-app folders, with read-write, read-only and copy-on-write modes enforced on the host. All path access goes through `host/safe_path.c`, which follows no symlink and refuses `.` and `..`.
- `host/share.c`: a small WebDAV server on the `10.0.2.4` Unix socket that serves the shared folder (the guest mounts it at `~/Tux`), plus `/.tux/` control endpoints for the clipboard, the display size, the keyboard show and hide, status, power, folders, the Additions media and the insights page. The wallet (`/.tux/secrets...`) is served only on a second socket.
- `host/disk.c` and `host/hvsparse.c`: raw disk I/O with hole punching, and the HVSPARSE pack and unpack used to move a machine to a phone.
- `host/power.c` (experimental): the Shut Down escalation, which asks `tux-power` first and falls back to key presses. `host/secrets.c`: the guest wallet behind `/.tux/secrets`. `host/status.c` and `host/hoststat.c`: battery, brightness, volume, temperature and host CPU state.

The Mac CLI (`host/main.c`) takes `--firmware` or `--kernel`, `--disk`, `--ram`, `--cpus`, `--gpu-accel`, `--gpu-video`, `--vcodec`, `--share`, `--folder`, `--forward` and many diagnostics (`--log`, `--trace`, `--stats`, `--profile`, `--dump-dtb`). `HV_INPUT_FILE` is a followed command file that drives a live guest; the Linux check scripts use it. The app always boots through U-Boot; `--kernel` direct boot (`host/linux_boot.c`) is for tests and bring-up.

Every thread that runs guest code must call `hv_vm_prepare_cpu_thread` (it sets a sigaltstack and blocks signals), because the host SP holds the guest SP while a block runs. Teardown order matters: unpublish the display, drain the pointer queue, detach the network, destroy the presenter before the board and the renderer before guest RAM, and stop the blk and fs workers before flushing disks.

Tests: `test_cli`, `test_vm_lifecycle`, `test_shutdown`, `test_pause`, `test_net_forward`, `test_dns_lifecycle`, `test_fs_server`, `test_share_paths`, `test_share_keyboard`.

## Graphics, video and guest Vulkan

Every acceleration feature is opt-in twice: the graphics libraries at build time (`GFX=1`, or `TUX_GFX=1` for the app), then a per-machine switch (off by default) or a `tuxvm` flag.

- 2D. The guest draws in its RAM; `TRANSFER_TO_HOST_2D` copies a rectangle to a host buffer and `RESOURCE_FLUSH` wakes the presenter. `devices/vgpu_metal.m` draws the dirty rectangle on a `CAMetalLayer` or into an IOSurface sink (the screen link and external displays use the sink), at most 60 times a second.
- OpenGL ES 3.0. With acceleration on, guest Mesa's virgl driver sends 3D commands over virtio-gpu, and `devices/vgpu_virgl.m` replays them with virglrenderer on ANGLE's Metal backend, on one thread (`tux-virgl`) that owns every GL call. The guest gets OpenGL ES 3.0 and compatibility GL 2.1. ANGLE's Metal backend refuses ES 3.1, so that is the ceiling, and there is no core profile and no Vulkan on this path. Compiled shaders are cached in `Library/Caches/Tux`.
- Video decode. A second switch sends the guest's VA-API frames as virgl video commands to a VideoToolbox back end inside virglrenderer. The phone decodes H.264, VP9 profiles 0 and 2, and AV1 profile 0, each only where it has a hardware decoder; not HEVC. The guest `tux-va` package offers NV12 as the only 8-bit format, so Firefox keeps hardware decode.
- Video encode and convert. A third switch (which needs no graphics acceleration) runs the separate "hvcodec" service: the guest's patched FFmpeg (`tux-ffmpeg`, with `-hwaccel tux` and the `h264_tux`, `hevc_tux`, `av1_tux` and `mjpeg_tux` encoders where the hardware supports them) reaches the host over `10.0.2.4:8470` or the `/dev/hvcodec` DMA device, and the host encodes and decodes through VideoToolbox (`host/vcodec.m`, `host/vt_decode.m`). The screen link's HEVC encoder (`host/screen_encoder.m`) uses the same VideoToolbox layer.

iOS forbids Metal work in the background, so an accelerated machine pauses whole when the app leaves the foreground; the pause waits for the renderer's queue to empty first. virglrenderer is single-threaded with global state: never call virgl or GL off the `tux-virgl` thread, and never run a renderer request on a CPU thread. A renderer or hvcodec write to guest RAM must be followed by `hv_dma_written`. Video decode, video encode and graphics each let VideoToolbox or the GPU parse guest-controlled data; keep the bounds checks in the patches and in `vcodec.m`.

`ios/scripts/gfx_env.sh` resolves `TUX_GFX` and `TUX_GFX_DIR` from the main checkout's `build/gfx` and sets them only when both the `ios` and `sim` libraries exist. `build/gfx` is shared by all worktrees; the experimental Vulkan `build/gfx-vk` is per worktree.

Tests: `make test-vgpu-virgl`, `make test-virgl-host`, `make test-vcodec`, `make test-vt-crafted`, `make test-linux-accel` (virgl against the software renderer, a frame-time and glmark2 gate), `make test-linux-video` (per-codec output equality). Real-renderer and VideoToolbox tests skip silently when the libraries or a media engine are missing, so a passing run can mean skipped.

Guest Vulkan (experimental only). Behind `VENUS=1` with `GFX=1`, and `TUX_VULKAN=1` for the app, the guest's Mesa Venus driver writes a command ring that virglrenderer's Venus server replays through KosmicKrisp (the app, Metal 4, iOS 26 and up) or MoltenVK (the Mac default). It needs a 256 MiB shared-memory BAR, a hand-built KosmicKrisp (steps in `tools/gfx/venus/README.md`), and a switch in Settings that is off by default. `TUX_VULKAN=1 ios/scripts/package_ipa.sh` writes a separate `Tuxedo-vulkan.ipa`. There is no guest isolation: a guest can crash the whole app through a driver fault.

## The iOS app: machines, install and the session

`ios/Tuxedo/` is a SwiftUI app. Much of its logic is in small pure Swift types with macOS unit tests, and a UIKit or engine adapter carries out their decisions. `TuxApp.init` starts logging first (it takes over stderr), then applies engine tuning, starts JIT readiness, collects imports and reads the last launch.

A machine is a `VirtualMachine` record (`MachineModel.swift`): id, name, RAM, disk bytes, and many optional settings (CPUs, screen, the accel, video and encode switches, folders, forwards, first-start plan, swap, Face ID). A missing optional means the default, so old records still decode; add every new field as an optional. Files live in `Application Support/Machines/<UUID>/` (`disk.img`, `u-boot.bin`, `machine.json`, `preview.jpg`, an `installed` marker). `MachineListStore` refuses to save a list it did not read this launch, and refuses to drop ids without an explicit removal, so a machine leaves `machines.json` only through `store.willRemove`. Every file delete goes through `PathGuard`.

Install (`InstallQueue.swift` is pure; `LinuxInstaller.swift` runs it). The catalogue (`LinuxCatalogue.swift`) reads `linux-images.json`; the built-in address is in `CatalogueSource.builtIn`, and `tux.linux.catalogueURL` overrides it. The transfer (`LinuxTransfer.swift`) fetches the firmware and disk in 32 MiB range parts on a background session and resumes from the part files, naming a file only after its SHA-256 matches. The unpack (`LinuxUnpack.swift`) decodes the LZFSE package, runs `hv_sparse_unpack`, grows the disk to the chosen size, and writes the `installed` marker last. Entries with no `guestUser` are not offered (they are the upstream project's images).

The session. There is one running machine, owned by `SessionOwner.swift` outside the view tree, so `SessionView` can come and go while the machine runs; do not tie machine state to a view. `SessionOwner.run` waits for the engine to be free, passes the Face ID gate, prepares RAM and swap, starts the shared folder, the Files folders, the forwards and the wallet, applies engine tuning, chooses the boot mode, and calls `tux_vm_boot_linux`. The run loop ticks each second. Engine state is 0 not started, 1 running, 2 stopped, 3 starting or stopping; async answers must check `core.isCurrent(generation)`. Shut Down calls `tux_vm_shutdown` (an orderly shutdown, not just a power-key press); Force Stop is offered after 30 seconds. A session can show the guest screen (a `CAMetalLayer` through `DisplayRouter`) or the SwiftTerm serial console (the engine's 256 KB console ring).

JIT readiness (`ReadinessMachine.swift` is pure; `Readiness.swift` runs it): a local developer VPN, on-device pairing, the built-in StikJIT helper, then external StikDebug or TrollStore, then the one JIT region claimed per launch. Views read `Readiness.isLive`.

`EngineTuning.swift` sets the `HV_*` environment defaults and the Performance settings; `Documents/tux-env.txt` overrides every value. The experimental UI redesign is here (`MachinesScreen`, the single `MachinePage` with six rows, the one-page New Machine, the camera-side capsule indicators, the control drawer).

## The iOS app: input, pointer and displays

The input layer turns touches, hardware keyboards, mice and trackpads, the volume buttons and the on-screen keyboard into guest input devices. Policy is in pure files with tests; the UIKit and engine glue is in `SessionView.swift`, `SessionOwner.swift` and `Hardware.swift`.

| Source | Guest device |
| --- | --- |
| On-screen or hardware keys | xHCI USB keyboard |
| Pad fingers | xHCI Magic Trackpad 2 (Linux does the scrolling and gestures) |
| Mouse deltas, all buttons, wheel | virtio relative mouse |
| UIKit pointer with a place | virtio absolute pointer (experimental only) |
| Direct touch (the hand button) | virtio touchscreen, 10 slots |

The emulated trackpad maps the view to the Magic Trackpad 2's sensor; a down or lift queues a report, moves are committed in one frame with the touch sample's own timestamp (pass that timestamp, not the processing time, or scroll inertia runs away). Clicks never use the trackpad's own button; they go through `PointerButtons.guest` with an owner, so a tap cannot drop another source's drag. Each surface change (console, full screen, external screen, a sheet, the background) must lift fingers, buttons and keys.

Volume buttons click (`VolumeClicks.swift`): the default mode pins system volume and reads each change, another mode uses the camera capture-event API for real press and release. Hardware keys go as HID usages, modifiers first. Sticky modifiers stay down until the next key or click.

Pointer lock. iPadOS lets a full-screen app lock the pointer; `PointerLock` replaces `prefersPointerLocked` on the root view controller's class. On an iPhone UIKit never asks for the lock, so (experimental) `PhonePointerLock` replaces the private `UIScene.pointerLockState` getter and writes the preference itself; the switch is Settings, Input, "Capture the Mouse", and it applies at the next launch. This is private API and can break with any iOS update. A device owns the pointer only after a non-zero motion (`PointerOwner`); do not lock while UIKit alone has the pointer. See `docs/mouse-capture-ios.md`.

iPhone Mirroring (experimental only, `MirroredPointer.swift`): the Mac's mouse sends buttons and no motion, so no lock is asked for. UIKit indirect-pointer touches become an absolute `pointer_to` plus a button. Mirroring sends no hover, so the guest pointer image is hidden between clicks and shown during a drag, and only the Mac's pointer is visible; a scroll moves the guest pointer to the scroll location first, then turns the wheel.

Displays (`DisplayRouter.swift`, `DisplayModePolicy.swift`). The router sends the engine's frames to exactly one surface: the last wired external screen, else the last remote (iPad) screen, else the device. Never set a layer and a remote sink at once. The guest size follows the phone safe area at scale 2 and the rotation, a connected monitor (capped at 3840x2160, following the monitor's mode), or a fixed size. On iOS 27 an external display uses a SwiftUI scene accessory; on iOS 17 to 26 it uses a scene delegate named in the Info.plist scene manifest, and without that manifest entry the display only mirrors. The scale is set before the mode.

Tests: `test_touch_mapping`, `test_mouse_scroll`, `test_pointer_buttons`, `test_physical_mouse_buttons`, `test_edge_push`, `test_keyboard_follow`, `test_display_mode_policy`, `test_display_routing`, `make test-linux-input`, `make test-linux-touch`.

## The iOS app: the iPad screen, the vault, folders, forwards and the wizard

The iPad as a screen (Tuxedo Screen). `ios/TuxScreen` is a separate iPad-only app (no engine, no JIT) that shows a running machine's screen over the network; `package_ipa.sh` builds only the phone app, so build `TuxScreen` through its own scheme. `ios/Link` (compiled by both apps and the tests) has the wire format and transports, `ios/Shared` the finger-to-guest mapping, `ios/Pad` the phone's own on-screen trackpad. The link finds a peer over Wi-Fi Aware first (iOS 26 and up, which needs the `com.apple.developer.wifi-aware` entitlement that a free-team build does not sign), and falls back to Bonjour with TLS-PSK whose key is exchanged only over an Aware link. The video is HEVC only (`host/screen_encoder.m`), Main 4:2:0 by default or Main 4:2:2 10-bit on request, at a chosen bit rate, with flow control between the encoder and the iPad; the cursor and the per-device audio are separate streams. One iPad at a time. An iPad with its own external display moves the picture there and becomes a trackpad.

The vault and the wallet (`docs/vault.md`). The app's vault is one Keychain item per entry (service `*.tuxedo.vault.v1`). Each machine also has a wallet (service `*.tuxedo.linux-wallet.v2.<uuid>`): the guest's `tux-secrets` answers `org.kde.kwalletd6` and `org.freedesktop.secrets`, talks to the host on `10.0.2.4:81`, and the host stores the items in the iOS Keychain. The vault's entries appear in each machine's KDE wallet, read-only to Linux, when the "Share the Vault" switch is on and a real Face ID check has passed. Never add a Face ID or `.userPresence` ACL to a wallet or vault Keychain item: iOS then refuses even the metadata listing. Secrets must not print: the secret types override their descriptions. Face ID is one approval shared by all sessions and the vault (`AppApproval.swift`), held in the foreground and timed out after the app leaves; `SessionGate` pauses and hides the guest until it passes.

Folders from Files. A `SharedFolder` carries a security-scoped bookmark and a mode; `FolderSession.start` runs before boot and calls `tux_vm_folder_set`. The host serves FUSE over virtio-fs (tag `tux-files`), and the guest mounts each folder at `/media/tux/<name>`. Modes are read-write, read-only (both bind mounts) and copy-on-write (a guest overlay); the host enforces them. At most 8 user folders, with slot 8 reserved for the Additions media. Provider folders (iCloud) get a read-before-open and a write-after-close hook.

Port forwards. A `PortForward` is a phone port (1024 and up), a guest port and an enabled flag; at most 16, no duplicate phone port. `ForwardSession` applies them before boot and refreshes on network changes. There is no access control beyond the guest service.

Tuxedo Additions and first start. The media is built by `make linux-additions` and copied into the app. "Insert Tuxedo Additions CD" gives the guest a read-only folder; the guest verifies the media's signature against a key it holds, then runs an agent as root. The agent takes a job of action names from the media's `actions.json` (account setup, hostname, a desktop, applications, SSH, system update, swap), never a shell command, and checks each parameter; the password goes to `chpasswd` on stdin and is not stored. The wizard (`AdditionsWizardModel` is a value type; `AdditionsWizardView` draws it) is a full-screen cover on iPhone and a sheet on iPad. `FirstStartRunner` is the pure first-start state machine and never sees the password.

Tests: `make test-link`, `make test-screen-link-policy`, `make test-vault`, `make test-session-gate`, `make test-folder-policy`, `make test-additions-policy`, `make test-first-start`, and the real-guest `make test-linux-secrets`, `test-linux-vault`, `test-linux-files` and `test-linux-forward`.

## The Linux guest: images, packages, desktops and the catalogue

Linux artefacts go to `build/linux` of the main checkout (shared by all worktrees). The guest builds inside arm64 Docker containers (`tools/linux/run.sh` makes the builder image). Pins are in `tools/linux/versions.env`: U-Boot v2026.10, Debian trixie at a snapshot, FFmpeg 9.0.2.

Images. `tools/linux/build-uboot.sh` makes `u-boot.bin` (no countdown, no EFI boot manager). `tools/linux/build-image.sh` makes `debian-console.img`, and `--desktop` makes `debian-desktop.img`. A clean build needs the `tux-ffmpeg` and `tux-va` debs first. Images are a sparse GPT disk with one ext4 root, the `linux-image-arm64-16k` kernel (6.12), booted by U-Boot and `extlinux.conf`, with a `tux` user (uid 1000, empty password, NOPASSWD sudo). The guest kernel must use 16 KB or 64 KB pages; a 4 KB-page kernel will not boot. The desktop image ships labwc and foot only; KDE Plasma and Xfce are installed later by the wizard or apt.

The five guest packages (built by the `build-*-pkg.sh` scripts):

| Package | Content |
| --- | --- |
| `tux-guest` | All guest helpers and systemd units (below), the apt source and the archive key. |
| `tux-va` | A VA-API shim in front of Mesa's virgl driver that offers NV12 only, so Firefox keeps hardware decode. |
| `tux-ffmpeg` | Patched FFmpeg, `libhvcodec`, the `ffmpeg-tux(7)` man page. |
| `tux-codec-dkms` | A DKMS module giving `/dev/hvcodec`, only for `tuxvm --vcodec-dma`; not in the images. |
| `tux-insights` | A Qt 6 / Kirigami app showing the guest kernel, the JIT engine and the host (experimental only, 1.1.0). |

`tux-guest` helpers (in `/usr/lib/tux/`): `tux-grow` grows the partition when the disk file grows; the davfs2 automount of `http://10.0.2.4/` at `~/Tux`; `tux-files` mounts the virtio-fs folders and starts the Additions agent; `tux-status` follows the clock, time zone and backlight; `tux-power` does the orderly shutdown (experimental); `tux-secrets` is the wallet; `tux-clipboard`, `tux-keyboard` (KWin's input method keeps windows above the on-screen keyboard), and `tux-sound`. `tux-display` is not in `tux-guest`; it ships in the desktop root and follows `GET /.tux/display`.

Three desktops, no display manager. `tux-session` reads the first line of `/etc/tux/session`: `xfce` runs Xorg with Xfce, `plasma` runs `startplasma-wayland`, anything else runs labwc (its renderer is `gles2` on virgl, else pixman). The tty1 login starts it. Changing to an installed desktop costs one reboot and no download.

The Additions media is a signed apt repository with the five Tuxedo debs and the Debian packages a minimal image lacks, about 40 MB, so the account, Additions and SSH steps work with no network. `make linux-additions` needs Docker, the private signing key in `~/.tux-apt-key`, and all five debs already built. The full sequence from nothing: `make linux-ffmpeg linux-ffmpeg-pkg linux-va-pkg linux-codec-dkms linux-insights linux-additions`.

The catalogue and server. `tools/linux/package-image.sh` packs a disk (HVSPARSE then LZFSE) and writes `linux-images.json`. An entry's `minBuild` is compared with the app's `CFBundleVersion`. `tools/linux/publish-apt.sh --rsync` uploads the apt repository and is an owner-only step; without `--rsync` or `--check-remote` nothing leaves the Mac. The project's catalogue is served by an nginx container behind the front nginx (`docs/server-nginx-tux-catalogue.md`).

## Feature to code map

| Feature | Where it lives |
| --- | --- |
| The arm64 JIT and the machine | `core/`, `host/vm.c`, `host/enter.S`, `host/jit_region.c` |
| The virt board and devices | `devices/` |
| OpenGL ES 3.0 | `devices/virtio_gpu.c`, `devices/vgpu_virgl.m`, `tools/gfx/` |
| Hardware video decode and encode | `host/vcodec.m`, `host/vt_decode.m`, `devices/virtio_hvcodec.c`, `tools/linux/tux-va`, `tools/linux/` FFmpeg build |
| Guest Vulkan (experimental) | `devices/vgpu_virgl.m` under `HV_VENUS`, `tools/gfx/build-venus.sh`, `tools/gfx/venus/` |
| The setup wizard and Additions | `ios/Tuxedo/Additions*.swift`, `host/additions.c`, `tools/linux/additions/` |
| Passwords in the Keychain | `ios/Tuxedo/Vault*.swift`, `KeychainStore.swift`, `host/secrets.c`, guest `tux-secrets` |
| SSH and port forwards | `ios/Tuxedo/PortForwards.swift`, `host/net_forward.c`, `host/net_slirp.c` |
| The trackpad, touch and the keyboard | `ios/Tuxedo/Trackpad.swift`, `TouchScreen.swift`, `Input.swift`, `devices/xhci.c`, `devices/virtio_input.c` |
| Pointer lock and iPhone Mirroring | `ios/Tuxedo/Hardware.swift`, `MirroredPointer.swift`, `docs/mouse-capture-ios.md` |
| External monitors and the iPad screen | `ios/Tuxedo/DisplayRouter.swift`, `ExternalDisplay*.swift`, `ios/TuxScreen/`, `ios/Link/`, `host/screen_encoder.m` |
| Files, battery, brightness and the clock | `host/fs_server.c`, `host/status.c`, `devices/devstatus.c` |
| Install from a catalogue | `ios/Tuxedo/Linux*.swift`, `InstallQueue.swift` |

## Conventions

- Comments are terse and say why, not what. Match the surrounding file; do not be the one commented file in uncommented code.
- Commit subjects are plain descriptive sentences, often `area: what changed`, with a short body that gives the cause. No AI or co-author attribution.
- Python uses `uv` (`#!/usr/bin/env -S uv run` with inline metadata). The interactive shell is zsh (quote globs). Build scripts are a mix of zsh, bash and POSIX sh; match the file.
- Run C test binaries with `ulimit -s 65520`.
- Dates are dd/mm/yyyy in GMT+12.
- Do not edit `ios/Tuxedo.xcodeproj`; it is generated from `ios/project.yml` and gitignored. The `Tuxedo` and `TuxSim` targets duplicate their source lists and build phases, so change both.
- Pure-logic Swift files are compiled into Mac tests from hand-listed source sets in the Makefile; a new dependency of a tested file must be added to each test rule, and UIKit must stay out of those files.
- Every `UserDefaults` key in `ios/` must be listed in `ios/Tuxedo/SettingsReset.swift`; a test scans for them.
- When a packaged guest file changes, raise the package's `Version` in `DEBIAN/control` (and `FFMPEG_TUX_REV` for FFmpeg). Published apt pool files never change.

## Invariants that break the guest or the host if ignored

- `core/mmu.c`, `core/exception.c` and (experimental) `core/light.c` are built `-mgeneral-regs-only` because the guest's SIMD registers are live when they run. Code on those paths must use no SIMD and no libc memory routines.
- `HvCpu` offsets are hard-coded in `core/translate.c` and `host/enter.S`. The static asserts in `core/cpu.h` check the C side only; change `enter.S` by hand when the layout changes.
- A new copied-instruction form with a general-register field that `core/operands.c` does not report leaves a reserved register (x6, x7, x15, x18, x28) un-renamed and corrupts state. Update `classify.c`, `operands.c` and (experimental) `probe.c` together.
- Every device or renderer write into guest RAM must call `hv_dma_written`, or the JIT can run stale translations.
- Anything that queues work for the guest must call `hv_machine_wake`, or an idle CPU does not tick for up to 100 ms.
- The PCI slot order is an ABI. Add devices at the end, never reorder them, and update the `tests/test_virt.c` assertions.
- One machine runs per process, and one JIT region is claimed per app launch.
- All shared-folder path access goes through `host/safe_path.c`; never open a guest-supplied path directly.
- Guest and host both use 16 KB pages, and mappings smaller than 16 KB never enter the TLB.
- Never give a wallet or vault Keychain item a Face ID or `.userPresence` ACL; the session gate is the lock.

## Known limits

- Developed and used on one iPhone 18 Pro with iOS 27.3. It has never run on an iPad, and the iPad screen app and the pre-iOS 27 external-display path are not verified on hardware.
- The guest has no KVM and no performance counters, and a debugger inside it cannot single-step.
- VA-API cannot decode HEVC, and AV1 film grain fails in hardware.
- If iOS suspends the app while a machine runs, Linux can log an RCU stall when it resumes.
- Several comments and docs are stale; the sections above give the current behaviour where they differ. Trust the code over a doc when they disagree.

## Documentation index

| Doc | Topic |
| --- | --- |
| `docs/architecture.md` | How the engine and the virt board work. |
| `docs/cpu-audit.md` | The CPU engine review: findings, costs, fixes, safe switches (experimental). |
| `docs/gl4-vulkan-research.md` | OpenGL 4 and Vulkan through Venus and Zink (experimental). |
| `docs/guest-additions-design.md` | The Additions media, protocol, job model and security. |
| `docs/guest-shutdown.md` | The Shut Down steps, `tux-power` and the engine halt. |
| `docs/guest-video-decode-research.md` | Hardware decode through VA-API and VideoToolbox. |
| `docs/insights.md` | Tuxedo Insights and the `/.tux/insights` format. |
| `docs/licensing.md` | Licences of the app and image parts, and the source offers. |
| `docs/mouse-capture-ios.md` | The iPhone pointer-lock investigation and the private-API workaround. |
| `docs/vault.md` | The credential vault and how Linux wallets see it. |
| `docs/server-nginx-tux-catalogue.md` | The catalogue and apt server. |
| `tools/linux/README.md` | The authoritative guide to the guest artefacts, packages and checks. |
| `tools/gfx/README.md` | The graphics libraries and their patches. |
| `ios/README.md` | The iOS signing, JIT, display and machine-folder details. |
| `README.md`, `CHANGELOG.md` | The project overview and history. |
