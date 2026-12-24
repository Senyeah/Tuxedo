# Light build: one clang call per file, no parallel jobs needed.
CC = clang
CFLAGS = -std=c11 -Wall -Wextra -O2 -g -Icore -Ihost -Idevices $(if $(GFX),-DHV_GFX=1)
B = build

# GFX=1 adds the virtio GPU's virgl renderer (devices/vgpu_virgl.m, A5): ANGLE, libepoxy and virglrenderer from
# tools/gfx/build-deps.sh. Without it nothing here needs them. A worktree shares the main checkout's build/gfx.
GFX ?=
ifndef GFX_ROOT
GFX_ROOT := $(or $(patsubst %/.git,%,$(shell git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)),$(CURDIR))/build/gfx
endif
# VENUS=1 (with GFX=1): the Vulkan prototype, off by default. Its virglrenderer comes from tools/gfx/build-venus.sh; see tools/gfx/venus.
VENUS ?=
ifneq ($(VENUS),)
VENUS_ROOT ?= $(CURDIR)/build/gfx-vk
GFX_DIR ?= $(VENUS_ROOT)/macos
CFLAGS += -DHV_VENUS=1
endif
GFX_DIR ?= $(GFX_ROOT)/macos
ANGLE_COMMIT := $(shell sed -n 's/^ANGLE_COMMIT=//p' tools/gfx/versions.env)
GFX_LIBS = $(addprefix $(GFX_DIR)/lib/,libvirglrenderer.a libepoxy.a libEGL.a libGLESv2.a)
# VideoToolbox, CoreMedia and CoreVideo: guest video decode in virglrenderer (tools/gfx/virglrenderer-videotoolbox.patch).
GFX_FRAMEWORKS = -framework Foundation -framework QuartzCore -framework Metal -framework IOSurface -framework CoreGraphics -framework CoreFoundation -framework IOKit -framework AppKit -framework VideoToolbox -framework CoreMedia -framework CoreVideo -lc++
GFX_OBJ = $(if $(GFX),$(B)/vgpu_virgl.o)
GFX_LDLIBS = $(if $(GFX),$(GFX_LIBS) $(GFX_FRAMEWORKS))
# $(call GFX_CHECK,dir): stop with a plain message when the libraries are missing or libepoxy lacks the static-GL patch.
define GFX_CHECK
@test -f $(1)/lib/libvirglrenderer.a || { echo "graphics libraries missing in $(1): run tools/gfx/build-deps.sh" >&2; exit 1; }
@nm $(1)/lib/libepoxy.a 2>/dev/null | grep -q _epoxy_tux_static_gl || { echo "$(1)/lib/libepoxy.a lacks the static-GL patch: run tools/gfx/build-deps.sh --only epoxy" >&2; exit 1; }
endef

CORE = $(B)/classify.o $(B)/operands.o $(B)/translate.o $(B)/dispatch.o $(B)/mmu.o $(B)/memop.o \
       $(B)/exception.o $(B)/light.o $(B)/sysreg.o $(B)/machine.o $(B)/probe.o
HOST = $(B)/jit_region.o $(B)/enter.o $(B)/disk.o
DEV = $(B)/vgpu_metal.o $(B)/gicv3.o $(B)/timer.o $(B)/pl011.o $(B)/pl031.o $(B)/pcie.o \
      $(B)/virtio.o $(B)/virtio_blk.o $(B)/virtio_net.o $(B)/virtio_rng.o $(B)/virtio_input.o $(B)/virtio_gpu.o $(B)/virtio_snd.o $(B)/virtio_balloon.o $(B)/virtio_hvcodec.o $(B)/xhci.o $(B)/pl061.o $(B)/fdt.o $(B)/guest_ram.o $(B)/virt.o $(B)/virt_fdt.o $(B)/ocores_i2c.o $(B)/devstatus.o \
      $(B)/virtio_fs.o $(B)/fs_server.o $(B)/safe_path.o $(GFX_OBJ)
ENGINE = $(CORE) $(HOST)
VM = $(B)/vm.o $(B)/linux_boot.o $(B)/status.o $(B)/sound.o $(B)/power.o $(B)/additions.o $(B)/hoststat.o $(B)/insights.o
# hvcodec, the guest's video codecs (host/vcodec.m, tuxvm --vcodec), on VideoToolbox.
VT_FRAMEWORKS = -framework Foundation -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework CoreFoundation -framework IOSurface
VT_OBJ = $(B)/vt_decode.o $(B)/vt_caps.o
VCODEC_OBJ = $(B)/vcodec.o $(VT_OBJ)
METAL_LIBS = -framework Foundation -framework QuartzCore -framework Metal -framework IOSurface -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers $(GFX_LDLIBS)

TESTS = $(B)/test_classify $(B)/test_jit_region $(B)/test_operands $(B)/test_jit $(B)/test_mem $(B)/test_memfuzz $(B)/test_tlbfuzz $(B)/test_tlbi_late $(B)/test_code_late $(B)/test_pic $(B)/test_smc $(B)/test_picfuzz $(B)/test_share_keyboard \
        $(B)/test_mmu $(B)/test_exc $(B)/test_light $(B)/test_devices $(B)/test_virtio_hvcodec $(B)/test_shutdown $(B)/test_pause $(B)/test_idle $(B)/test_wake $(B)/test_codewrite $(B)/test_hostfault $(B)/test_big_lock $(B)/test_machine_rebuild $(B)/test_fdt $(B)/test_console $(B)/test_virt $(B)/test_xhci_remote $(B)/test_cli \
        $(B)/test_status $(B)/test_thermal $(B)/test_secrets $(B)/test_share_paths $(B)/test_fs_server $(B)/test_additions $(B)/test_additions_share $(B)/test_additions_vm $(B)/test_virtio_fs $(B)/test_vgpu_metal $(B)/test_vcodec $(B)/test_screen_encoder $(B)/test_audio_sink $(B)/test_audio_route $(B)/test_sound $(B)/test_power $(B)/test_net_forward $(if $(GFX),$(B)/test_vgpu_virgl)

all: $(TESTS) $(B)/tuxvm $(B)/tuxvm-ref $(B)/hvsparse

# Mac-only test tool: the same machine with the CPU on Hypervisor.framework, for comparing runs.
$(B)/tuxvm-ref: host/hvf_ref.c host/hvf_ref.entitlements $(ENGINE) $(DEV) $(B)/linux_boot.o
	$(CC) $(CFLAGS) host/hvf_ref.c $(ENGINE) $(DEV) $(B)/linux_boot.o -framework Hypervisor $(METAL_LIBS) -o $@
	codesign -s - -f --entitlements host/hvf_ref.entitlements $@

# The virtio GPU's presenter (Metal, both platforms).
$(B)/vgpu_metal.o: devices/vgpu_metal.m devices/*.h core/*.h host/*.h $(B)/.gfx-stamp | $(B)
	$(CC) $(CFLAGS) -fobjc-arc -c $< -o $@
# The virgl renderer (GFX=1, or the test below).
$(B)/vgpu_virgl.o: devices/vgpu_virgl.m devices/*.h core/*.h host/*.h $(B)/.gfx-stamp | $(B)
	$(call GFX_CHECK,$(GFX_DIR))
	$(CC) $(CFLAGS) -fobjc-arc -Wno-unused-parameter -I$(GFX_DIR)/include -DHV_ANGLE_COMMIT='"$(ANGLE_COMMIT)"' -c $< -o $@
$(B)/virt_window.o: host/virt_window.m host/*.h $(B)/.gfx-stamp | $(B)
	$(CC) -fobjc-arc -O2 -g -Wall -Wextra -Icore -Ihost -Idevices -c $< -o $@

# User-mode NAT for the NIC: Homebrew's libslirp (brew install libslirp).
SLIRP_CFLAGS = $(shell pkg-config --cflags slirp)
SLIRP_LIBS = $(shell pkg-config --libs slirp)
$(B)/net_slirp.o: host/net_slirp.c host/*.h devices/*.h core/*.h | $(B)
	$(CC) $(CFLAGS) $(SLIRP_CFLAGS) -c $< -o $@
NET_OBJ = $(B)/net_slirp.o $(B)/net_forward.o
$(B)/dns_proxy.o: host/dns_proxy.c host/dns_proxy.h core/machine.h | $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/share.o: host/share.c host/*.h devices/*.h core/*.h
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/tuxvm: host/main.c $(ENGINE) $(DEV) $(NET_OBJ) $(B)/dns_proxy.o $(B)/share.o $(B)/secrets.o $(B)/audio_mac.o $(VM) $(B)/virt_window.o $(VCODEC_OBJ) $(if $(GFX),$(wildcard $(GFX_LIBS)))
	$(CC) $(CFLAGS) host/main.c $(ENGINE) $(DEV) $(NET_OBJ) $(B)/dns_proxy.o $(B)/share.o $(B)/secrets.o $(B)/audio_mac.o $(VM) $(B)/virt_window.o $(VCODEC_OBJ) $(VT_FRAMEWORKS) -framework Foundation $(SLIRP_LIBS) -framework AudioToolbox -framework Metal -framework IOSurface \
	    -framework Foundation -framework CoreGraphics -framework ImageIO -framework UniformTypeIdentifiers -framework CoreFoundation \
	    -framework AppKit -framework QuartzCore $(GFX_LDLIBS) -o $@

# mmu.c, exception.c, light.c: no SIMD (hv_tlb_refill and hv_light_exception run with the guest's SIMD registers live).
$(B)/mmu.o $(B)/exception.o $(B)/light.o: $(B)/%.o: core/%.c core/*.h host/*.h $(B)/.gfx-stamp | $(B)
	$(CC) $(CFLAGS) -mgeneral-regs-only -c $< -o $@
# -DHV_GFX changes host/vm.o: every object follows GFX through a stamp, so a GFX and a plain build never mix in one B or IB.
$(B)/.gfx-stamp: FORCE | $(B)
	@echo 'GFX=$(GFX)$(if $(VENUS), VENUS=$(VENUS))' | cmp -s - $@ || echo 'GFX=$(GFX)$(if $(VENUS), VENUS=$(VENUS))' > $@
.PHONY: FORCE
FORCE:
$(B)/%.o: core/%.c core/*.h host/*.h $(B)/.gfx-stamp | $(B)
	$(CC) $(CFLAGS) -c $< -o $@
$(B)/%.o: host/%.c host/*.h core/*.h devices/*.h $(B)/.gfx-stamp | $(B)
	$(CC) $(CFLAGS) -c $< -o $@
$(B)/%.o: host/%.S | $(B)
	$(CC) -c $< -o $@
$(B)/%.o: devices/%.c devices/*.h core/*.h host/*.h $(B)/.gfx-stamp | $(B)
	$(CC) $(CFLAGS) -c $< -o $@

$(B)/test_classify: tests/test_classify.c tests/classify_cases.s $(B)/classify.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_jit_region: tests/test_jit_region.c $(B)/jit_region.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_operands: tests/test_operands.c tests/operand_cases.s $(B)/operands.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_mmu: tests/test_mmu.c $(ENGINE)
	$(CC) $(CFLAGS) tests/test_mmu.c $(ENGINE) -o $@

$(B)/test_shutdown: tests/test_shutdown.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_pause: tests/test_pause.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_memfuzz: tests/test_memfuzz.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_tlbfuzz $(B)/test_tlbi_late $(B)/test_code_late: $(B)/%: tests/%.c $(ENGINE)
	$(CC) $(CFLAGS) $< $(ENGINE) -o $@

$(B)/test_pic: tests/test_pic.c tests/pic_programs.S $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_smc: tests/test_smc.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_picfuzz: tests/test_picfuzz.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_idle: tests/test_idle.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_wake: tests/test_wake.c $(ENGINE) $(B)/gicv3.o $(B)/timer.o
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_hostfault: tests/test_hostfault.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_codewrite: tests/test_codewrite.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_light: tests/test_light.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_big_lock: tests/test_big_lock.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_machine_rebuild: tests/test_machine_rebuild.c $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_fdt: tests/test_fdt.c $(B)/fdt.o
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_status: tests/test_status.c $(B)/status.o $(B)/sound.o $(B)/share.o $(B)/power.o $(B)/additions.o $(B)/safe_path.o $(B)/fs_server.o $(B)/secrets.o
	$(CC) $(CFLAGS) $^ -o $@

# The app's temperature probe: its choices on made-up reports, and one live run on this Mac.
THERMAL_SRC = ios/Tuxedo/Native/tux-thermal.c
$(B)/test_thermal: tests/test_thermal.c $(THERMAL_SRC) ios/Tuxedo/Native/tux-thermal.h
	$(CC) $(CFLAGS) -Iios/Tuxedo/Native tests/test_thermal.c $(THERMAL_SRC) -framework CoreFoundation -o $@

# Runs the same probe as the app on this Mac and prints what every source gives (make thermal-probe).
$(B)/thermal-probe: tools/thermal-probe.c $(THERMAL_SRC) ios/Tuxedo/Native/tux-thermal.h
	$(CC) $(CFLAGS) -Iios/Tuxedo/Native tools/thermal-probe.c $(THERMAL_SRC) -framework CoreFoundation -o $@
thermal-probe: $(B)/thermal-probe
	$(B)/thermal-probe
.PHONY: thermal-probe

# The app's Shut Down: who is asked, what is pressed and when.
$(B)/test_power: tests/test_power.c $(B)/power.o
	$(CC) $(CFLAGS) $^ -o $@

# The forward table against fake interface lists and a fake libslirp.
$(B)/test_net_forward: tests/test_net_forward.c $(B)/net_forward.o
	$(CC) $(CFLAGS) $^ -o $@

# Native app lifecycle with real devices and networking.
$(B)/test_dns_lifecycle: tests/test_dns_lifecycle.c $(B)/dns_proxy.o
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_vm_lifecycle: tests/test_vm_lifecycle.c ios/Tuxedo/Native/tux-vm.c $(ENGINE) $(DEV) $(VM) $(B)/audio_mac.o $(NET_OBJ) $(B)/dns_proxy.o $(B)/share.o $(B)/secrets.o $(VCODEC_OBJ)
	$(CC) $(CFLAGS) -Iios/Tuxedo/Native $^ $(SLIRP_LIBS) $(METAL_LIBS) $(VT_FRAMEWORKS) -framework AudioToolbox -o $@

$(B)/test_console: tests/test_console.c $(ENGINE) $(DEV) $(VM) $(B)/audio_mac.o $(NET_OBJ) $(B)/dns_proxy.o
	$(CC) $(CFLAGS) $^ $(SLIRP_LIBS) $(METAL_LIBS) -framework AudioToolbox -o $@

# Runs build/tuxvm, so it is built first.
$(B)/test_cli: tests/test_cli.c $(B)/tuxvm | $(B)
	$(CC) $(CFLAGS) tests/test_cli.c -o $@
$(B)/test_xhci_remote: tests/test_xhci_remote.c $(ENGINE) $(DEV) $(VM) $(B)/audio_mac.o $(NET_OBJ) $(B)/dns_proxy.o
	$(CC) $(CFLAGS) $^ $(SLIRP_LIBS) $(METAL_LIBS) -framework AudioToolbox -o $@
$(B)/test_virt: tests/test_virt.c $(ENGINE) $(DEV) $(VM) $(B)/audio_mac.o $(NET_OBJ) $(B)/dns_proxy.o
	$(CC) $(CFLAGS) $^ $(SLIRP_LIBS) $(METAL_LIBS) -framework AudioToolbox -o $@

# PUT /.tux/keyboard: what tux-keyboard in a Linux desktop asks of the device.
$(B)/test_share_keyboard: tests/test_share_keyboard.c $(B)/share.o $(B)/power.o $(B)/additions.o $(B)/safe_path.o $(B)/fs_server.o $(B)/secrets.o $(B)/status.o $(B)/sound.o
	$(CC) $(CFLAGS) $^ -o $@

# The folder's paths: no link or ".." leaves it (host/safe_path.c), through the server and directly.
$(B)/test_share_paths: tests/test_share_paths.c $(B)/share.o $(B)/power.o $(B)/additions.o $(B)/safe_path.o $(B)/fs_server.o $(B)/secrets.o $(B)/status.o $(B)/sound.o
	$(CC) $(CFLAGS) $^ -o $@

# The Files folder server through FUSE requests: confinement, modes, case and Unicode, folders that move or go.
$(B)/test_fs_server: tests/test_fs_server.c $(B)/fs_server.o $(B)/safe_path.o
	$(CC) $(CFLAGS) $^ -o $@

# The virtio-fs device on a fake ring: a 1 MB READ in 64 segments, 129 segments refused, FORGET, the workers, FIFOs, stuck requests.
$(B)/test_virtio_fs: tests/test_virtio_fs.c $(B)/virtio_fs.o $(B)/virtio.o $(B)/pcie.o $(B)/gicv3.o $(B)/timer.o $(B)/fs_server.o $(B)/safe_path.o $(ENGINE)
	$(CC) $(CFLAGS) $^ -o $@

$(B)/test_secrets: tests/test_secrets.c $(B)/share.o $(B)/power.o $(B)/additions.o $(B)/safe_path.o $(B)/fs_server.o $(B)/secrets.o $(B)/status.o $(B)/sound.o
	$(CC) $(CFLAGS) $^ -o $@

# Tuxedo Additions, engine side: the JSON check, the event ring, the job wipe, the reserved folder entry and its Read-only
# media through FUSE; the agent's link (GET and POST /.tux/additions); the virtio-fs device with no folders (fs_always).
$(B)/test_additions: tests/test_additions.c $(B)/additions.o $(B)/fs_server.o $(B)/safe_path.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_additions_share: tests/test_additions_share.c $(B)/share.o $(B)/power.o $(B)/additions.o $(B)/safe_path.o $(B)/fs_server.o $(B)/secrets.o $(B)/status.o $(B)/sound.o
	$(CC) $(CFLAGS) $^ -o $@
$(B)/test_additions_vm: tests/test_additions_vm.c $(ENGINE) $(DEV) $(VM) $(B)/audio_mac.o $(NET_OBJ) $(B)/dns_proxy.o
	$(CC) $(CFLAGS) $^ $(SLIRP_LIBS) $(METAL_LIBS) -framework AudioToolbox -o $@
test-additions-engine: $(B)/test_additions $(B)/test_additions_share $(B)/test_additions_vm
	@ulimit -s 65520; for t in $^; do echo "== $$t"; $$t || exit 1; done
.PHONY: test-additions-engine

# Tuxedo's virt device tree against QEMU's (needs qemu-system-aarch64, dtc and uv).
test-linux-dtb: $(B)/tuxvm
	uv run tools/linux/dtb-compare.py
.PHONY: test-linux-dtb

# Direct kernel boot to the initramfs prompt (needs build/linux/Image and initrd.img, or TUX_LINUX_OUT, and uv).
test-linux-direct: $(B)/tuxvm
	uv run tools/linux/smoke.py --direct $(SMOKE_ARGS)
	uv run tools/linux/smoke.py --direct --no-reboot $(SMOKE_ARGS)
	uv run tools/linux/smoke.py --direct --fatal $(SMOKE_ARGS)
.PHONY: test-linux-direct

# The same kernel on a clone of debian-console.img: disk, network, entropy, and a write kept over a power off.
test-linux-disk: $(B)/tuxvm
	uv run tools/linux/smoke.py --direct --disk $(SMOKE_ARGS)
.PHONY: test-linux-disk

# The same checks with U-Boot (build/linux/u-boot.bin) in flash, booting the disk through extlinux.conf.
test-linux-uboot: $(B)/tuxvm
	uv run tools/linux/smoke.py --uboot $(SMOKE_ARGS)
.PHONY: test-linux-uboot

# Four CPUs under stress-ng and make -j4 (E11). Installs stress-ng and gcc in the clone with apt unless
# SMOKE_ARGS has --image with them already.
test-linux-smp: $(B)/tuxvm
	uv run tools/linux/smoke.py --uboot --stress --cpus 4 $(SMOKE_ARGS)
.PHONY: test-linux-smp

# T3: the U-Boot boot, every check after login, then restart and the power key (E12). SMOKE_ARGS="--runs 5 --cpus 4" etc.
test-linux-smoke: $(B)/tuxvm
	uv run tools/linux/smoke.py --uboot --power $(SMOKE_ARGS)
.PHONY: test-linux-smoke

# D5: keys, pointer, buttons, wheel and trackpad reach the desktop image (libinput debug-events in the guest). INPUT_ARGS="--image FILE" skips the apt install.
test-linux-input: $(B)/tuxvm
	uv run tools/linux/input-check.py $(INPUT_ARGS)
.PHONY: test-linux-input

# TS3: the virtio touchscreen reaches labwc: udev, libinput, evtest order, and wl_touch positions before and after a mode change.
# TOUCH_ARGS="--image FILE" skips the apt install; "--no-qemu" skips the comparison with QEMU's virtio-multitouch-pci.
test-linux-touch: $(B)/tuxvm
	uv run tools/linux/touch-check.py $(TOUCH_ARGS)
.PHONY: test-linux-touch

# S2: the remote screen's USB touchscreen (port 3) and mouse (port 4) plug in, work, and survive 20 unplug and plug cycles.
# REMOTE_INPUT_ARGS="--image FILE --linux-dir DIR --save LOG --cycles N".
test-linux-remote-input: $(B)/tuxvm
	uv run tools/linux/remote-input-check.py $(REMOTE_INPUT_ARGS)
.PHONY: test-linux-remote-input

# S3: the remote screen's USB touchscreen and mouse work in the labwc desktop: taps and clicks land at the right pixels, plugged after or before the desktop starts, across mode changes.
# REMOTE_DESKTOP_ARGS="--image FILE --only A|B --save LOG".
test-linux-remote-desktop: $(B)/tuxvm
	uv run tools/linux/remote-desktop-check.py $(REMOTE_DESKTOP_ARGS)
.PHONY: test-linux-remote-desktop

# S4: a long remote touch stream (3000 frames: drags with host gaps, holds, taps, four-finger cancels, a second finger), then 25 s of host silence: no event, the guest idle, tuxvm idle, no xhci fault.
# REMOTE_SOAK_ARGS="--desktop --no-reader --churn --cpus N --frames N --seed N --quiet SEC --save LOG".
test-linux-remote-soak: $(B)/tuxvm
	uv run tools/linux/remote-touch-soak.py $(REMOTE_SOAK_ARGS)
.PHONY: test-linux-remote-soak

# A8: the desktop image booted twice, with and without --gpu-accel: renderer string, virgl frame time (median <= 4 ms, p99 <= 16.7 ms), glmark2 against the same run software score, no virtio_gpu error.
# Builds tuxvm with GFX=1 in its own directory so the objects of a plain build are not mixed in. Skipped when GFX_DIR is missing.
# ACCEL_ARGS="--full" runs the whole default glmark2 benchmark instead of the short scene set.
ACCEL_B ?= build/accel
test-linux-accel:
	@if [ ! -d "$(GFX_DIR)" ]; then echo "test-linux-accel: skipped: no graphics libraries in $(GFX_DIR)"; exit 0; fi; \
	mkdir -p $(ACCEL_B) && \
	$(MAKE) GFX=1 B=$(ACCEL_B) $(ACCEL_B)/tuxvm && \
	uv run tools/linux/accel-check.py --tuxvm $(ACCEL_B)/tuxvm $(ACCEL_ARGS)
.PHONY: test-linux-accel

# Guest video decode (docs/guest-video-decode-research.md, first spike): vainfo lists H.264, ffmpeg -hwaccel vaapi gives the same
# framemd5 as software decode for 1080p High clips with B-frames, and decodes faster than real time. Builds tuxvm as test-linux-accel
# does; the libraries need tools/gfx/virglrenderer-videotoolbox.patch. VIDEO_ARGS="--image FILE" names a desktop image with the packages.
test-linux-video:
	@if [ ! -d "$(GFX_DIR)" ]; then echo "test-linux-video: skipped: no graphics libraries in $(GFX_DIR)"; exit 0; fi; \
	mkdir -p $(ACCEL_B) && \
	$(MAKE) GFX=1 B=$(ACCEL_B) $(ACCEL_B)/tuxvm && \
	uv run tools/linux/video-decode-check.py --tuxvm $(ACCEL_B)/tuxvm $(VIDEO_ARGS)
.PHONY: test-linux-video

# A9c: a paused accelerated machine sends no work to the renderer: the desktop runs glmark2 on virgl and tuxvm pauses (Ctrl-A s,
# SIGTSTP, Ctrl-A b with guest sound), restarts, and powers off while paused. Builds tuxvm with GFX=1 as test-linux-accel does.
# GPU_PAUSE_ARGS="--seconds 60" holds each pause for a minute.
test-linux-gpu-pause:
	@if [ ! -d "$(GFX_DIR)" ]; then echo "test-linux-gpu-pause: skipped: no graphics libraries in $(GFX_DIR)"; exit 0; fi; \
	mkdir -p $(ACCEL_B) && \
	$(MAKE) GFX=1 B=$(ACCEL_B) $(ACCEL_B)/tuxvm && \
	uv run tools/linux/gpu-pause-check.py --tuxvm $(ACCEL_B)/tuxvm $(GPU_PAUSE_ARGS)
.PHONY: test-linux-gpu-pause

# A10: the shader cache. Two tuxvm processes share one cache directory: the first writes it, the second reads it and starts the terrain scene at least 2 times faster.
# STALL_ARGS="--cache off --processes 1" measures without the cache (no check).
test-linux-shader-cache:
	@if [ ! -d "$(GFX_DIR)" ]; then echo "test-linux-shader-cache: skipped: no graphics libraries in $(GFX_DIR)"; exit 0; fi; \
	mkdir -p $(ACCEL_B) && \
	$(MAKE) GFX=1 B=$(ACCEL_B) $(ACCEL_B)/tuxvm && \
	uv run tools/linux/shader-stall.py --tuxvm $(ACCEL_B)/tuxvm $(if $(STALL_ARGS),$(STALL_ARGS),--check)
.PHONY: test-linux-shader-cache

# R3: a mode line in HV_INPUT_FILE changes the guest's display mode (fbcon on the console image).
test-linux-mode: $(B)/tuxvm
	uv run tools/linux/mode-check.py $(MODE_ARGS)
.PHONY: test-linux-mode

# R5: the desktop follows a mode line (labwc framebuffer size, wlr-randr scale). DISPLAY_ARGS="--image FILE" for a rebuilt desktop image.
test-linux-display: $(B)/tuxvm
	uv run tools/linux/display-check.py $(DISPLAY_ARGS)
.PHONY: test-linux-display

# VE0.4, VE0.5: hvcodec from a clone of the desktop image: tux-xcode built against Debian's libavformat transcodes
# 4K60 and 1080p60 clips with the frames on the host, and the speeds are measured. VCODEC_ARGS="--image FILE --clips DIR".
test-linux-vcodec: $(B)/tuxvm
	uv run tools/linux/vcodec-check.py --tuxvm $(B)/tuxvm $(VCODEC_ARGS)
.PHONY: test-linux-vcodec

# VE2: the patched ffmpeg (tools/linux/build-ffmpeg.sh, in the arm64 container) and the plan's main command in the
# guest, checked on the Mac against tux-xcode on the same clips.
LINUX_OUT ?= $(dir $(shell git rev-parse --path-format=absolute --git-common-dir))build/linux
linux-ffmpeg:
	TUX_LINUX_OUT=$(LINUX_OUT) tools/linux/build-ffmpeg.sh
test-linux-ffmpeg: $(B)/tuxvm
	uv run tools/linux/vcodec-check.py --tuxvm $(B)/tuxvm --ffmpeg $(LINUX_OUT)/ffmpeg/bin --no-software $(VCODEC_ARGS)
.PHONY: linux-ffmpeg test-linux-ffmpeg

# VE3: the tux-ffmpeg package, then the signed apt repository and the source offer in $(LINUX_OUT)/apt and /source
# (publish-apt.sh; nothing leaves the Mac without its --rsync), then both packages from it in a clone of the desktop image.
linux-ffmpeg-pkg:
	TUX_LINUX_OUT=$(LINUX_OUT) tools/linux/build-ffmpeg-pkg.sh
linux-apt:
	TUX_LINUX_OUT=$(LINUX_OUT) tools/linux/publish-apt.sh
# The U-Boot and Debian image source offers in $(LINUX_OUT)/source (package-source.sh; local only)
linux-source:
	TUX_LINUX_OUT=$(LINUX_OUT) tools/linux/package-source.sh
test-linux-ffmpeg-pkg: $(B)/tuxvm
	uv run tools/linux/vcodec-check.py --tuxvm $(B)/tuxvm --apt $(LINUX_OUT)/apt --sizes 4k,1080p --codecs hevc8,h264 --no-software $(VCODEC_ARGS)
.PHONY: linux-ffmpeg-pkg linux-apt linux-source test-linux-ffmpeg-pkg

# VE4: the tux-codec-dkms package (the module is built against the pinned 16 KB kernel's headers with -Werror, and
# installed by DKMS in the container), then the DMA channel in a clone of the desktop image booted through U-Boot with
# --vcodec-dma: DKMS, /dev/hvcodec, 4K NV12 and P010 transfers in fps on it and on TCP, the ffmpeg chain, the fallback
# and a kernel update. It takes the ffmpeg build from $(LINUX_OUT). CODEC_ARGS="--clips DIR --results FILE".
linux-codec-dkms:
	TUX_LINUX_OUT=$(LINUX_OUT) tools/linux/build-codec-dkms-pkg.sh
test-linux-codec-dma: $(B)/tuxvm
	uv run tools/linux/codec-dma-check.py --tuxvm $(B)/tuxvm --out $(LINUX_OUT) --kernel-update $(CODEC_ARGS)
.PHONY: linux-codec-dkms test-linux-codec-dma

# The tux-va package: the VA-API driver in front of Mesa's virgl driver that offers NV12 decode surfaces only, so
# Firefox keeps VA-API decode. The build tests it against a stand-in for Mesa's driver, then installs and removes it.
linux-va-pkg:
	TUX_LINUX_OUT=$(LINUX_OUT) tools/linux/build-va-pkg.sh
.PHONY: linux-va-pkg

# Tuxedo Insights: the Plasma app that shows the guest kernel, the engine and the host (docs/insights.md). The build runs
# the tests, makes the package and installs it in a fresh container to prove its dependencies.
linux-insights:
	TUX_LINUX_OUT=$(LINUX_OUT) tools/linux/build-insights-pkg.sh
test-insights:
	TUX_LINUX_OUT=$(LINUX_OUT) tools/linux/build-insights-pkg.sh --test
.PHONY: linux-insights test-insights

# Tuxedo Additions: the media the app inserts (docs/guest-additions-design.md). It needs the three debs above and the
# signing key in ~/.tux-apt-key. ADDITIONS_ARGS="--tree DIR --offline --rebuild" for the builder test.
linux-additions:
	TUX_LINUX_OUT=$(LINUX_OUT) tools/linux/package-additions.sh
test-additions-builder:
	TUX_LINUX_OUT=$(LINUX_OUT) uv run tools/linux/test_package_additions.py $(ADDITIONS_ARGS)
test-additions-agent:
	uv run tools/linux/test_additions_agent.py
# Agent first-start steps, the old agent tests, and the guest copy of the report script. No guest, no network.
test-guest-agent:
	uv run tools/linux/test_additions_agent.py
	uv run tools/linux/test_guest_agent.py
	uv run tools/linux/test_tux_guest_scripts.py
	uv run tools/linux/test_package_additions.py
.PHONY: linux-additions test-additions-builder test-additions-agent test-guest-agent

# P6: the shared folder (~/Tux, davfs2) against --share. SHARE_ARGS="--image FILE" for an image that has davfs2.
test-linux-share: $(B)/tuxvm
	uv run tools/linux/share-check.py $(SHARE_ARGS)
.PHONY: test-linux-share

# Port forwards: ssh and an http.server in a console clone through --forward, a port in use, --forward-addr local and
# HV_NET_FWD. Installs openssh-server in the clone. FORWARD_ARGS="--keep-logs DIR" keeps tuxvm's logs.
test-linux-forward: $(B)/tuxvm
	uv run tools/linux/forward-check.py $(FORWARD_ARGS)
.PHONY: test-linux-forward

# FM6: the folders from the Files app (virtio-fs, tux-files) at /media/tux against --folder. Installs tux-guest from
# tools/linux/tux-guest in the clone (needs Docker); FILES_ARGS="--image FILE --no-install" for a disk saved with --save-image.
test-linux-files: $(B)/tuxvm
	uv run tools/linux/files-check.py $(FILES_ARGS)
.PHONY: test-linux-files

# FM7: pjdfstest's rename, unlink, link, symlink, chmod, open and mkdir groups on the Read-write folder, failures by cause.
test-linux-files-posix: $(B)/tuxvm
	uv run tools/linux/files-check.py --pjdfstest $(FILES_ARGS)
.PHONY: test-linux-files-posix

# tux-guest 1.11.0, Tuxedo Additions, no guest: tux-files starts the agent by media n; the launcher, the console login and
# the report scripts. The launcher tests need gpg and gpgv (they skip with a message without).
test-tux-files-additions:
	uv run tools/linux/test_tux_files_additions.py
test-tux-guest-scripts:
	uv run tools/linux/test_tux_guest_scripts.py
.PHONY: test-tux-files-additions test-tux-guest-scripts

# Tuxedo Additions end to end in a guest (clones of the tux-guest 1.10.x console image): the bootstrap, autorun, the agent's jobs,
# bad media, Read-only, eject and cancel. Needs `make linux-additions` first. ADDITIONS_CHECK_ARGS="--only cd --boot1-disk FILE".
test-linux-additions: $(B)/tuxvm
	uv run tools/linux/additions-check.py $(ADDITIONS_CHECK_ARGS)
.PHONY: test-linux-additions

# P7: the clipboard helper in the desktop image against the host's clipboard. CLIP_ARGS="--image FILE" for an image that has tux-guest 1.2.
test-linux-clipboard: $(B)/tuxvm
	uv run tools/linux/clipboard-check.py $(CLIP_ARGS)
.PHONY: test-linux-clipboard

# The keyboard helper in the desktop image: the host hears "show" when the focused program wants text, then "hide".
# KBD_ARGS="--image FILE" for an image that has tux-guest 1.2.2; "--gtk" adds a GTK entry (installs zenity in the clone).
test-linux-keyboard: $(B)/tuxvm
	uv run tools/linux/keyboard-check.py $(KBD_ARGS)
.PHONY: test-linux-keyboard

# tux-keyboard as KWin's input method: its panel keeps a window above the device keyboard. KWin runs in a container (needs Docker).
test-linux-keyboard-panel:
	sh tools/linux/keyboard-panel-check.sh
.PHONY: test-linux-keyboard-panel

# P10: the guest's virtio_balloon binds, inflate returns host memory, deflate restores it. BALLOON_ARGS="--load --overshoot --cpus 4" adds the package build and OOM runs.
test-linux-balloon: $(B)/tuxvm
	uv run tools/linux/balloon-check.py $(BALLOON_ARGS)
.PHONY: test-linux-balloon

# The guest's own memory figures reach the host (HV_MEM_REPORT), and the device that carries them moves no other.
test-linux-memory: $(B)/tuxvm
	uv run tools/linux/memory-check.py
.PHONY: test-linux-memory

# P8: snd_virtio binds, speaker-test and a 60 s file reach the host's audio backend whole and in time. SOUND_ARGS=--pipewire adds pw-play.
test-linux-sound: $(B)/tuxvm
	uv run tools/linux/sound-check.py $(SOUND_ARGS)
.PHONY: test-linux-sound

# The guest's separate sound outputs: names, plug and unplug, a tone to each reaches its own device, the default sink both ways. Needs the desktop image (PipeWire).
test-linux-sound-devices: $(B)/tuxvm
	uv run tools/linux/sound-devices-check.py $(SOUND_DEVICES_ARGS)
.PHONY: test-linux-sound-devices

# The app's Shut Down on a real guest: SHUTDOWN_ARGS="--image FILE" names a disk with Plasma. The second target needs no guest.
test-linux-shutdown: $(B)/tuxvm
	uv run tools/linux/shutdown-check.py $(SHUTDOWN_ARGS)
test-linux-power-helper:
	uv run tools/linux/test_tux_power.py
.PHONY: test-linux-shutdown test-linux-power-helper

# The pure parts of tux-sound (the device's list, the bus actions, sink-to-card mapping, the PipeWire graph); no guest.
test-linux-sound-helper:
	uv run tools/linux/test_tux_sound.py
.PHONY: test-linux-sound-helper

# E15: hv_vm_pause hides a frozen tuxvm from the guest (30 s and 120 s at 4 CPUs): no RCU stall, no clock jump, near zero host CPU while paused.
test-linux-suspend: $(B)/tuxvm
	uv run tools/linux/suspend-check.py $(SUSPEND_ARGS)
.PHONY: test-linux-suspend

# DS6: the device's battery, brightness, volume, clock and time zone in a desktop guest (upower and brightnessctl are installed in the clone).
# STATUS_ARGS="--image FILE" for an image with tux-guest 1.3.1.
test-linux-status: $(B)/tuxvm
	uv run tools/linux/status-check.py $(STATUS_ARGS)
.PHONY: test-linux-status

# The guest's wallet (tux-secrets) in tuxvm's folder store, scoped to the machine; and with kwallet6 in a container.
test-linux-secrets: $(B)/tuxvm
	uv run tools/linux/secrets-check.py $(SECRETS_ARGS)
test-linux-secrets-container:
	uv run tools/linux/secrets-check.py --container
.PHONY: test-linux-secrets test-linux-secrets-container
# tux-secrets with a host in memory: the vault's entries, copies, refused deletes, live changes. No guest.
test-tux-secrets:
	uv run tools/linux/test_tux_secrets.py
	uv run tools/linux/test_tux_vault_ask.py
.PHONY: test-tux-secrets
# The app's vault in a real guest: older additions, then tux-guest from the tree with kwallet6 (needs a network). VAULT_ARGS=--clients: git too.
test-linux-vault: $(B)/tuxvm $(B)/vault_files
	uv run tools/linux/vault-check.py $(VAULT_ARGS)
.PHONY: test-linux-vault
# 1Password's system unlock in a real guest with polkitd (needs a network). ONEPASSWORD_ARGS="--policy FILE" for 1Password's own policy.
test-linux-onepassword: $(B)/tuxvm
	uv run tools/linux/onepassword-check.py $(ONEPASSWORD_ARGS)
.PHONY: test-linux-onepassword

test-vm-lifecycle: $(B)/test_vm_lifecycle
	$(B)/test_vm_lifecycle
.PHONY: test-vm-lifecycle

$(B)/test_vgpu_metal: tests/test_vgpu_metal.m $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) -fobjc-arc $^ $(METAL_LIBS) -o $@

$(B)/bench_vgpu_2d: tests/bench_vgpu_2d.m $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) -fobjc-arc $^ $(METAL_LIBS) -o $@

# R11: the 2D presenter's times at 1080p and 4K. Not part of make test.
bench-vgpu-2d: $(B)/bench_vgpu_2d
	$(B)/bench_vgpu_2d $(BENCH_FRAMES)
.PHONY: bench-vgpu-2d

$(B)/hvsparse: tools/hvsparse_main.c host/hvsparse.c host/hvsparse.h | $(B)
	$(CC) $(CFLAGS) tools/hvsparse_main.c host/hvsparse.c -o $@

# Block-level tests: test_X.c plus X_programs.S, run natively and through the JIT.
# The hvcodec DMA device with a test backend: chains past HV_VIRTQ_MAX_SEGS, indirect tables, REST, contexts, refusals.
$(B)/test_virtio_hvcodec: tests/test_virtio_hvcodec.c $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) $^ $(METAL_LIBS) -o $@

$(B)/test_devices: tests/test_devices.c tests/devices_programs.S tests/harness.S tests/harness.h $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) -Itests tests/test_devices.c tests/devices_programs.S tests/harness.S $(ENGINE) $(DEV) $(METAL_LIBS) -o $@
$(B)/test_%: tests/test_%.c tests/%_programs.S tests/harness.S tests/harness.h $(ENGINE)
	$(CC) $(CFLAGS) -Itests tests/test_$*.c tests/$*_programs.S tests/harness.S $(ENGINE) -o $@

PAD_TESTS = $(B)/test_pad_field $(B)/test_pad_layout $(B)/test_pointer_buttons $(B)/test_pad_motion $(B)/test_link_codec $(B)/test_link_transport $(B)/test_link_policy

test: all $(PAD_TESTS)
	@ulimit -s 65520; for t in $(TESTS) $(PAD_TESTS); do echo "== $$t"; $$t || exit 1; done # a test keeps a whole HvCpu (2 MB of TLB and more) on its stack

$(B):
	mkdir -p $(B)

clean: # keeps build/linux: guest artefacts take minutes to rebuild
	find $(B) -mindepth 1 -maxdepth 1 ! -name linux -exec rm -rf {} + 2>/dev/null || true

.PHONY: all test clean

# ---- iOS: the engine as a static library for the Tuxedo app (ios/) ----
# make ios-lib -> build/ios/libtuxvm.a. Networking links the arm64 iOS builds
# of libslirp and glib from Husk's sysroot (scripts there make them); see ios/README.md.
IOS_SDKNAME = iphoneos
IOS_NET ?= host/net_slirp.c
IOS_SDK = $(shell xcrun --sdk iphoneos --show-sdk-path)
IOS_CC = xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -isysroot $(IOS_SDK)
# ios/deps/include/slirp first when it holds libslirp's headers (they are all the engine takes from there).
IOS_DEPS ?= $(if $(wildcard ios/deps/include/slirp/libslirp.h),$(CURDIR)/ios/deps,$(HOME)/Documents/Coding/Husk/build/ios-arm64/sysroot)
IOS_CFLAGS = -std=c11 -Wall -Wextra -O2 -g -Icore -Ihost -Idevices -I$(IOS_DEPS)/include/slirp $(if $(GFX),-DHV_GFX=1) $(if $(VENUS),-DHV_VENUS=1)
IB = build/ios
IOS_GFX_DIR ?= $(if $(VENUS),$(VENUS_ROOT),$(GFX_ROOT))/ios
IOS_SRC = $(wildcard core/*.c) host/prof_ios.c host/hoststat.c host/insights.c host/jit_region.c host/disk.c host/vm.c host/linux_boot.c host/status.c host/sound.c host/power.c $(IOS_NET) host/net_forward.c host/dns_proxy.c host/share.c host/additions.c host/safe_path.c host/fs_server.c host/secrets.c host/audio_mac.c host/hvsparse.c \
          $(wildcard devices/*.c)
# hvcodec, for a machine's Video encode setting. The app links VideoToolbox for it (ios/project.yml).
IOS_VCODEC_OBJ = $(IB)/host/vcodec.o $(IB)/host/vt_decode.o $(IB)/host/vt_caps.o $(IB)/host/screen_encoder.o # the last: the screen link's HEVC encoder
IOS_OBJ = $(patsubst %.c,$(IB)/%.o,$(IOS_SRC)) $(IB)/host/enter.o $(IB)/devices/vgpu_metal.o $(if $(GFX),$(IB)/devices/vgpu_virgl.o) $(IOS_VCODEC_OBJ)

$(IB)/.gfx-stamp: FORCE
	@mkdir -p $(IB)
	@echo 'GFX=$(GFX)$(if $(VENUS), VENUS=$(VENUS))' | cmp -s - $@ || echo 'GFX=$(GFX)$(if $(VENUS), VENUS=$(VENUS))' > $@
$(IB)/core/mmu.o $(IB)/core/exception.o $(IB)/core/light.o: $(IB)/%.o: %.c core/*.h host/*.h devices/*.h $(IB)/.gfx-stamp
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -mgeneral-regs-only -c $< -o $@
$(IB)/%.o: %.c core/*.h host/*.h devices/*.h $(IB)/.gfx-stamp
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -c $< -o $@
$(IB)/devices/vgpu_metal.o: devices/vgpu_metal.m devices/*.h core/*.h host/*.h $(IB)/.gfx-stamp
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -fobjc-arc -c $< -o $@
$(IB)/devices/vgpu_virgl.o: devices/vgpu_virgl.m devices/*.h core/*.h host/*.h $(IB)/.gfx-stamp
	$(call GFX_CHECK,$(IOS_GFX_DIR))
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -fobjc-arc -Wno-unused-parameter -I$(IOS_GFX_DIR)/include -DHV_ANGLE_COMMIT='"$(ANGLE_COMMIT)"' -c $< -o $@
$(IOS_VCODEC_OBJ): $(IB)/host/%.o: host/%.m host/*.h devices/virtio_hvcodec.h $(IB)/.gfx-stamp
	@mkdir -p $(dir $@)
	$(IOS_CC) $(IOS_CFLAGS) -fobjc-arc -c $< -o $@
$(IB)/host/enter.o: host/enter.S
	@mkdir -p $(dir $@)
	$(IOS_CC) -c $< -o $@
$(IB)/libtuxvm.a: $(IOS_OBJ) $(IB)/.gfx-stamp
	rm -f $@
	xcrun --sdk $(IOS_SDKNAME) libtool -static -o $@ $(IOS_OBJ)
ios-lib: $(IB)/libtuxvm.a
.PHONY: ios-lib

# The same engine for the iOS Simulator: build/ios-sim/libtuxvm.a.
# SIM_NET_ROOT: the simulator builds of libslirp and glib (tools/build_sim_net.sh); without it host/net_stub.c, and no guest network.
ios-sim-lib:
	$(MAKE) ios-lib IB=build/ios-sim IOS_SDKNAME=iphonesimulator IOS_GFX_DIR=$(GFX_ROOT)/sim \
	  $(if $(SIM_NET_ROOT),IOS_NET=host/net_slirp.c IOS_DEPS=$(SIM_NET_ROOT),IOS_NET=host/net_stub.c) \
	  IOS_SDK='$$(shell xcrun --sdk iphonesimulator --show-sdk-path)' \
	  IOS_CC='xcrun --sdk iphonesimulator clang -arch arm64 -target arm64-apple-ios17.0-simulator -isysroot $$(IOS_SDK)'
.PHONY: ios-sim-lib

# Session-owned display routing, independent of JIT, Metal and a connected monitor.
$(B)/test_display_targets: ios/Tuxedo/DisplayTargetSelection.swift tests/test_display_targets.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

# The router's hand-off to the engine, with the engine call recorded instead of made.
$(B)/test_display_router: ios/Tuxedo/DisplayRouter.swift ios/Tuxedo/DisplayTargetSelection.swift tests/test_display_router.swift tests/display_engine_stub.h | $(B)
	xcrun --sdk macosx swiftc -import-objc-header tests/display_engine_stub.h $(filter %.swift,$^) -o $@

# Which external screen shows the Mac before iOS 27, for any order of session and plug events.
$(B)/test_external_screen_plan: ios/Tuxedo/ExternalScreenPlan.swift tests/test_external_screen_plan.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

# The glue: fake screens and a real router, to check what each screen is told and what the engine draws.
$(B)/test_legacy_external_display: ios/Tuxedo/LegacyExternalDisplay.swift ios/Tuxedo/ExternalScreenPlan.swift ios/Tuxedo/MachinePresentation.swift ios/Tuxedo/DisplayRouter.swift ios/Tuxedo/DisplayTargetSelection.swift tests/test_legacy_external_display.swift tests/display_engine_stub.h | $(B)
	xcrun --sdk macosx swiftc -import-objc-header tests/display_engine_stub.h $(filter %.swift,$^) -o $@

# Info.plist must declare the external display scene role with ExternalDisplaySceneDelegate, or iOS 17-26 never offer the display.
$(B)/test_scene_manifest: tests/test_scene_manifest.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

# Guest mode sizes and when to send them: pure policy, no UIKit.
$(B)/test_edge_push: ios/Tuxedo/EdgePush.swift tests/test_edge_push.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-edge-push: $(B)/test_edge_push
	$<
.PHONY: test-edge-push

# The trackpad's surface (ios/Pad): pure Swift, no UIKit.
# -O: it times a frame of the field.
$(B)/test_pad_field: ios/Pad/PadTuning.swift ios/Pad/PadField.swift tests/test_pad_field.swift | $(B)
	xcrun --sdk macosx swiftc -O -parse-as-library $^ -o $@

test-pad-field: $(B)/test_pad_field
	$<

$(B)/test_pad_layout: ios/Pad/PadTuning.swift ios/Pad/PadLayout.swift tests/test_pad_layout.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-pad-layout: $(B)/test_pad_layout
	$<

$(B)/test_pointer_buttons: ios/Pad/PointerButtons.swift tests/test_pointer_buttons.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-pointer-buttons: $(B)/test_pointer_buttons
	$<

$(B)/test_pad_motion: ios/Pad/PadTuning.swift ios/Pad/PadMotionFeel.swift tests/test_pad_motion.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-pad-motion: $(B)/test_pad_motion
	$<
.PHONY: test-pad-field test-pad-layout test-pointer-buttons test-pad-motion

$(B)/test_physical_mouse_buttons: ios/Tuxedo/PhysicalMouseButtons.swift tests/test_physical_mouse_buttons.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-physical-mouse-buttons: $(B)/test_physical_mouse_buttons
	$<
.PHONY: test-physical-mouse-buttons

$(B)/test_mouse_scroll: ios/Tuxedo/MouseScroll.swift tests/test_mouse_scroll.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-mouse-scroll: $(B)/test_mouse_scroll
	$<
.PHONY: test-mouse-scroll

$(B)/test_memory_amount: ios/Tuxedo/MemoryAmount.swift tests/test_memory_amount.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-memory-amount: $(B)/test_memory_amount
	$<
.PHONY: test-memory-amount

# The session's phase machine: legal transitions, leave and return, shutdown wait, one machine at a time.
$(B)/test_session_owner: ios/Tuxedo/SessionPhase.swift tests/test_session_owner.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-session-owner: $(B)/test_session_owner
	$<
.PHONY: test-session-owner

LINK_SRC = ios/Link/LinkMessage.swift ios/Link/LinkCodec.swift ios/Link/FrameQueue.swift ios/Link/LinkKeyStore.swift ios/Link/LinkByteStream.swift ios/Link/LinkTransport.swift \
  ios/Link/LinkBonjour.swift ios/Link/LinkNetRegistry.swift ios/Link/LinkAware.swift ios/Link/LinkKeyExchange.swift ios/Link/LinkTransportPolicy.swift ios/Link/SoundDevices.swift

$(B)/test_link_codec: ios/Link/LinkMessage.swift ios/Link/LinkCodec.swift ios/Link/FrameQueue.swift ios/Link/SoundDevices.swift tests/test_link_codec.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

$(B)/test_link_transport: $(LINK_SRC) tests/test_link_transport.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-link-codec: $(B)/test_link_codec
	$<
test-link-transport: $(B)/test_link_transport
	$<
# Tuxedo Screen (iPad app): picture and touch mapping, mouse coalescing, key state, scroll, sound queue.
SCREEN_SRC = ios/TuxScreen/ScreenLogic.swift ios/TuxScreen/MouseLogic.swift ios/TuxScreen/SettingsLogic.swift ios/Shared/TouchMapping.swift ios/Link/LinkMessage.swift ios/Link/KeyboardPlacement.swift ios/Link/SoundDevices.swift \
  ios/TuxScreen/RelayLogic.swift

$(B)/test_screen_logic: $(SCREEN_SRC) tests/test_screen_logic.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

# The relay to a display: the target, sizes, each target's settings, the displays, the dimming and the trackpad's gestures. Pure.
$(B)/test_screen_relay: $(SCREEN_SRC) ios/TuxScreen/TrackpadGesture.swift ios/Shared/PadGestureTiming.swift ios/Tuxedo/DisplayModePolicy.swift tests/test_screen_relay.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-screen-logic: $(B)/test_screen_logic $(B)/test_screen_relay
	$(B)/test_screen_logic
	$(B)/test_screen_relay
.PHONY: test-screen-logic

# The iPad's jitter buffer for the sound: target delay, fades, overrun, drift. Pure, no AVFoundation.
$(B)/test_audio_jitter: ios/TuxScreen/AudioJitter.swift tests/test_audio_jitter.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-audio-jitter: $(B)/test_audio_jitter
	$<
.PHONY: test-audio-jitter

# Which guest sound outputs exist and where each plays (phone, iPad link, silent), the phone's route, the iPad's "Play sound on" list. Pure.
$(B)/test_sound_route_policy: ios/Link/SoundDevices.swift ios/Link/LinkMessage.swift tests/test_sound_route_policy.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-sound-route-policy: $(B)/test_sound_route_policy
	$<
.PHONY: test-sound-route-policy

# The phone's side of the screen link: what to do on each event. Pure, no network and no engine.
$(B)/test_screen_link_policy: ios/Link/LinkMessage.swift ios/Link/SoundDevices.swift ios/Tuxedo/ScreenLinkPolicy.swift tests/test_screen_link_policy.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-screen-link-policy: $(B)/test_screen_link_policy
	$<
.PHONY: test-screen-link-policy

# Which presented frames go to the encoder: the link, the encoder and the iPad's acks decide. Pure.
$(B)/test_screen_link_flow: $(LINK_SRC) ios/Tuxedo/ScreenLinkFlow.swift tests/test_screen_link_flow.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-screen-link-flow: $(B)/test_screen_link_flow
	$<
.PHONY: test-screen-link-flow

# The phone's link against a fake iPad over loopback TCP, with a fake engine: no Bonjour, no encoder, no guest.
LOOPBACK_SRC = $(wildcard ios/Link/*.swift) ios/Tuxedo/ScreenLink.swift ios/Tuxedo/ScreenLinkPolicy.swift ios/Tuxedo/ScreenLinkFlow.swift ios/Tuxedo/ScreenLinkLog.swift \
  ios/Tuxedo/ScreenPeers.swift ios/Tuxedo/DisplayRouter.swift ios/Tuxedo/DisplayTargetSelection.swift tests/test_screen_link_loopback.swift

$(B)/test_screen_link_loopback: $(LOOPBACK_SRC) tests/display_engine_stub.h | $(B)
	xcrun --sdk macosx swiftc -parse-as-library -import-objc-header tests/display_engine_stub.h $(LOOPBACK_SRC) -o $@

test-screen-link-loopback: $(B)/test_screen_link_loopback
	$<
.PHONY: test-screen-link-loopback

$(B)/test_link_policy: $(LINK_SRC) tests/test_link_policy.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-link-policy: $(B)/test_link_policy
	$<

test-link: test-link-codec test-link-transport test-link-policy
.PHONY: test-link test-link-codec test-link-transport test-link-policy

$(B)/test_display_mode_policy: ios/Tuxedo/DisplayModePolicy.swift tests/test_display_mode_policy.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

test-display-mode-policy: $(B)/test_display_mode_policy
	$(B)/test_display_mode_policy
.PHONY: test-display-mode-policy

# The session's places: picture, pad, bar, rail, zoom and the tab of full screen.
$(B)/test_session_layout: ios/Tuxedo/DisplayModePolicy.swift ios/Tuxedo/Session/SessionGeometry.swift ios/Tuxedo/Session/DrawerMotion.swift tests/test_session_layout.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-session-layout: $(B)/test_session_layout
	$<
.PHONY: test-session-layout

# The indicators beside the camera (history, steps, places) and the control row's drawer.
$(B)/test_session_indicators: ios/Tuxedo/DisplayModePolicy.swift ios/Tuxedo/Session/SessionGeometry.swift ios/Tuxedo/Session/LoadHistory.swift ios/Tuxedo/Session/IndicatorLayout.swift ios/Tuxedo/Session/DrawerMotion.swift tests/test_session_indicators.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-session-indicators: $(B)/test_session_indicators
	$<
.PHONY: test-session-indicators

$(B)/test_key_model: ios/Tuxedo/Session/KeyModel.swift tests/test_key_model.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-key-model: $(B)/test_key_model
	$<
.PHONY: test-key-model

# TS5: a touch on the Linux picture as guest units, and the slot table. Pure, no UIKit.
$(B)/test_touch_mapping: ios/Shared/TouchMapping.swift tests/test_touch_mapping.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-touch-mapping: $(B)/test_touch_mapping
	$(B)/test_touch_mapping
.PHONY: test-touch-mapping

test-display-routing: $(B)/test_display_targets $(B)/test_display_router $(B)/test_external_screen_plan $(B)/test_legacy_external_display $(B)/test_scene_manifest
	$(B)/test_display_targets
	$(B)/test_display_router
	$(B)/test_external_screen_plan
	$(B)/test_legacy_external_display
	$(B)/test_scene_manifest ios/Tuxedo/Info.plist ios/Tuxedo/ExternalDisplaySceneDelegate.swift
	$(B)/test_scene_manifest ios/TuxScreen/Info.plist ios/TuxScreen/ExternalDisplaySceneDelegate.swift
.PHONY: test-display-routing

# Host renderer smoke test: virglrenderer on ANGLE (Metal) with an IOSurface. Not part of make test.
# Libraries come from tools/gfx/build-deps.sh; skipped (exit 0) when GFX_DIR is missing.
$(B)/test_virgl_host: tests/test_virgl_host.m $(GFX_LIBS) | $(B)
	$(call GFX_CHECK,$(GFX_DIR))
	$(CC) $(CFLAGS) -fobjc-arc -Wno-unused-parameter -I$(GFX_DIR)/include tests/test_virgl_host.m $(GFX_LIBS) $(GFX_FRAMEWORKS) -o $@

test-virgl-host:
	@if [ -d "$(GFX_DIR)" ]; then $(MAKE) --no-print-directory $(B)/test_virgl_host GFX_DIR="$(GFX_DIR)" && $(B)/test_virgl_host; \
	else echo "test-virgl-host: skipped: no graphics libraries in $(GFX_DIR)"; fi
.PHONY: test-virgl-host

# A5: the real virgl renderer behind the virtio GPU, driven through its control queue. Same libraries; with GFX=1 it
# is also part of make test. Skipped (exit 0) when GFX_DIR is missing.
$(B)/test_vgpu_virgl: tests/test_vgpu_virgl.c $(ENGINE) $(filter-out $(B)/vgpu_virgl.o,$(DEV)) $(B)/vgpu_virgl.o $(VM) $(B)/audio_mac.o $(NET_OBJ) $(B)/dns_proxy.o $(GFX_LIBS)
	$(CC) $(CFLAGS) $^ $(SLIRP_LIBS) $(METAL_LIBS) $(GFX_FRAMEWORKS) -framework AudioToolbox -o $@

test-vgpu-virgl:
	@if [ -d "$(GFX_DIR)" ]; then $(MAKE) --no-print-directory $(B)/test_vgpu_virgl GFX_DIR="$(GFX_DIR)" && ulimit -s 65520 && $(B)/test_vgpu_virgl && \
	  if grep -q virglrenderer-video-patch "$(GFX_DIR)/MANIFEST.txt"; then echo "test-vgpu-virgl: again with guest video on, under libgmalloc" && \
	  VGPU_VIRGL_VIDEO=1 DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib $(B)/test_vgpu_virgl && \
	  $(MAKE) --no-print-directory test-vt-crafted GFX_DIR="$(GFX_DIR)"; fi; \
	else echo "test-vgpu-virgl: skipped: no graphics libraries in $(GFX_DIR)"; fi
.PHONY: test-vgpu-virgl

# The Vulkan commands behind the same device (VENUS=1), with the driver in VKR_VULKAN_LIBRARY (default: MoltenVK of build-venus.sh).
# Needs tools/gfx/build-venus.sh macos, and build-vkprobe.sh macos for Mesa's encoders of the Venus protocol.
VK_PROBE = tools/gfx/venus/probe
VK_PROTO = $(VENUS_ROOT)/work/venus-protocol
$(B)/test_vgpu_venus: tests/test_vgpu_venus.c $(VK_PROBE)/venus_client.c $(VK_PROBE)/vkprobe.c $(ENGINE) $(filter-out $(B)/vgpu_virgl.o,$(DEV)) $(B)/vgpu_virgl.o $(VM) $(B)/audio_mac.o $(NET_OBJ) $(B)/dns_proxy.o $(GFX_LIBS)
	$(CC) $(CFLAGS) -std=gnu11 -Wno-missing-field-initializers -I$(VK_PROBE) -I$(VK_PROBE)/vn -isystem $(VK_PROTO) -isystem $(VENUS_ROOT)/src/venus-protocol/include -isystem $(GFX_DIR)/include $^ $(SLIRP_LIBS) $(METAL_LIBS) $(GFX_FRAMEWORKS) -framework AudioToolbox -o $@

test-vgpu-venus:
	@if [ -n "$(VENUS)" ] && [ -d "$(GFX_DIR)" ] && [ -f "$(VK_PROTO)/vn_protocol_driver.h" ]; then $(MAKE) --no-print-directory $(B)/test_vgpu_venus && ulimit -s 65520 && \
	  VKR_VULKAN_LIBRARY="$${VKR_VULKAN_LIBRARY:-$(GFX_DIR)/lib/libMoltenVK.dylib}" $(B)/test_vgpu_venus; \
	else echo "test-vgpu-venus: skipped: needs VENUS=1, build-venus.sh macos and build-vkprobe.sh macos"; fi
.PHONY: test-vgpu-venus

# Crafted guest input to the VideoToolbox back end, called directly: overlapping AV1 tiles, and VP9 key frames that code
# another size than their descriptor. The private headers come from GFX_ROOT's virglrenderer source and macOS build tree.
# Linked without VideoToolbox, CoreMedia and CoreVideo: the library names them itself, so an app's link line need not.
VT_SRC = $(GFX_ROOT)/src/virglrenderer/src
VT_BUILD = $(GFX_ROOT)/work/virgl-macos
$(B)/test_vt_crafted: tests/test_vt_crafted.c $(GFX_LIBS)
	$(CC) $(CFLAGS) -Wno-unused-parameter -include $(VT_BUILD)/config.h -I$(VT_SRC) -I$(VT_SRC)/gallium/include -I$(VT_SRC)/mesa \
	  -I$(VT_SRC)/mesa/compat -I$(VT_SRC)/mesa/util -I$(VT_BUILD)/src/gallium $^ \
	  $(subst -framework VideoToolbox -framework CoreMedia -framework CoreVideo,,$(GFX_FRAMEWORKS)) -o $@

test-vt-crafted:
	@if grep -qs virglrenderer-video-patch "$(GFX_DIR)/MANIFEST.txt" && [ -f "$(VT_BUILD)/config.h" ]; then \
	  $(MAKE) --no-print-directory $(B)/test_vt_crafted GFX_DIR="$(GFX_DIR)" && $(B)/test_vt_crafted; \
	else echo "test-vt-crafted: skipped: no video libraries or virglrenderer build tree in $(GFX_ROOT)"; fi
.PHONY: test-vt-crafted

# Guest video codecs (hvcodec, docs/guest-video-encode-plan.md): VideoToolbox on the host. vt_decode.m is the
# decode code that the virgl video back end can share; vt_caps.m is the run-time codec table.
$(VCODEC_OBJ): $(B)/%.o: host/%.m host/*.h devices/virtio_hvcodec.h | $(B)
	$(CC) $(CFLAGS) -fobjc-arc -c $< -o $@

# VE0.1 and VE0.2: the transcode limit with no guest, and the codec table. VT_BENCH_ARGS: clips, --probe-only, --write DIR.
$(B)/vt_transcode_bench: tests/vt_transcode_bench.m $(VT_OBJ)
	$(CC) $(CFLAGS) -fobjc-arc $^ -framework AVFoundation $(VT_FRAMEWORKS) -o $@
vt-transcode-bench: $(B)/vt_transcode_bench
	$(B)/vt_transcode_bench $(VT_BENCH_ARGS)
# The same program for the phone, as gfx_ios_probe: linked, not installed.
ios-vt-bench: | $(B)
	xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -fobjc-arc -Wall -Wextra -O2 -Ihost tests/vt_transcode_bench.m host/vt_decode.m host/vt_caps.m \
	  -framework AVFoundation $(VT_FRAMEWORKS) -o $(B)/vt_transcode_bench_ios
.PHONY: vt-transcode-bench ios-vt-bench

# hvcodec's core through a socket pair: decode, encode, transfers, limits and the parser fuzz. No guest; part of make test
# (about 5 s). test-vcodec runs it again with a longer fuzz under libgmalloc. Skipped where there is no media engine.
# The screen link's HEVC encoder (host/screen_encoder.m): encode, decode, compare; the sound tap.
$(B)/screen_encoder.o: host/screen_encoder.m host/screen_encoder.h | $(B)
	$(CC) $(CFLAGS) -fobjc-arc -c $< -o $@
$(B)/test_screen_encoder: tests/test_screen_encoder.m $(B)/screen_encoder.o
	$(CC) $(CFLAGS) -fobjc-arc $^ $(VT_FRAMEWORKS) -o $@
$(B)/test_audio_sink: tests/test_audio_sink.c $(B)/audio_mac.o $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) $^ $(METAL_LIBS) -framework AudioToolbox -o $@

$(B)/test_audio_route: tests/test_audio_route.c $(B)/audio_mac.o $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) $^ $(METAL_LIBS) -framework AudioToolbox -o $@

$(B)/test_sound: tests/test_sound.c $(B)/sound.o $(ENGINE) $(DEV)
	$(CC) $(CFLAGS) $^ $(METAL_LIBS) -o $@

$(B)/test_vcodec: tests/test_vcodec.m $(VCODEC_OBJ)
	$(CC) $(CFLAGS) -fobjc-arc $^ $(VT_FRAMEWORKS) -o $@
# And under ThreadSanitizer, for hv_vcodec_lose_sessions against the connection threads.
$(B)/test_vcodec_tsan: tests/test_vcodec.m host/vcodec.m host/vt_decode.m host/vt_caps.m host/*.h devices/virtio_hvcodec.h | $(B)
	$(CC) $(CFLAGS) -O1 -fsanitize=thread -fobjc-arc tests/test_vcodec.m host/vcodec.m host/vt_decode.m host/vt_caps.m $(VT_FRAMEWORKS) -o $@
test-vcodec: $(B)/test_vcodec $(B)/test_vcodec_tsan
	$(B)/test_vcodec
	DYLD_INSERT_LIBRARIES=/usr/lib/libgmalloc.dylib VCODEC_FUZZ=10000 $(B)/test_vcodec
	TSAN_OPTIONS=halt_on_error=1 $(B)/test_vcodec_tsan
.PHONY: test-vcodec

# A5: both iOS libraries with the renderer, linked with the static graphics libraries. The device binary is only linked.
# The simulator binary runs when a simulator is booted (xcrun simctl spawn).
IOS_GFX_FW = -framework Foundation -framework QuartzCore -framework Metal -framework IOSurface -framework CoreGraphics -framework CoreFoundation -framework UIKit -framework VideoToolbox -framework CoreMedia -framework CoreVideo -lc++
IOS_GFX_LIBS = $(addprefix $(GFX_ROOT)/$(1)/lib/,libvirglrenderer.a libepoxy.a libEGL.a libGLESv2.a)
ios-gfx-probe:
	$(MAKE) ios-lib GFX=1
	$(MAKE) ios-sim-lib GFX=1
	xcrun --sdk iphoneos clang -arch arm64 -miphoneos-version-min=17.0 -fobjc-arc -Icore -Ihost -Idevices tests/gfx_ios_probe.m \
	  build/ios/libtuxvm.a $(call IOS_GFX_LIBS,ios) $(IOS_GFX_FW) -o $(B)/gfx_probe_ios
	xcrun --sdk iphonesimulator clang -arch arm64 -target arm64-apple-ios17.0-simulator -fobjc-arc -Icore -Ihost -Idevices tests/gfx_ios_probe.m \
	  build/ios-sim/libtuxvm.a $(call IOS_GFX_LIBS,sim) $(IOS_GFX_FW) -o $(B)/gfx_probe_sim
	@if xcrun simctl list devices booted | grep -q Booted; then xcrun simctl spawn booted $(CURDIR)/$(B)/gfx_probe_sim; \
	else echo "ios-gfx-probe: no booted simulator: the simulator binary is linked, not run"; fi
.PHONY: ios-gfx-probe

# Link flags for an app that links libtuxvm.a built with GFX=1 (IOS_GFX_TARGET=sim for the simulator).
IOS_GFX_TARGET ?= ios
ios-gfx-ldflags:
	@echo "$(call IOS_GFX_LIBS,$(IOS_GFX_TARGET)) $(IOS_GFX_FW)"
.PHONY: ios-gfx-ldflags

# The machine list: lists from before Linux guests still decode, and a Linux folder is recovered like a Mac's.
$(B)/test_machine_model: ios/Tuxedo/MachineModel.swift ios/Tuxedo/LaunchCleanup.swift ios/Tuxedo/ForwardPolicy.swift tests/test_machine_model.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-machine-model: $(B)/test_machine_model
	$(B)/test_machine_model
.PHONY: test-machine-model

# StorageLayout (the folder names) and what it needs to compile
STORAGE_LAYOUT = ios/Tuxedo/StorageReport.swift ios/Tuxedo/FreeUpPlan.swift ios/Tuxedo/InstallQueue.swift ios/Tuxedo/LinuxCatalogue.swift ios/Tuxedo/LinuxDownload.swift ios/Tuxedo/RangedDownload.swift

# Machines model (UX stage B): machine.json format 2, the list store, row states, guard and config policy,
# memory rule, Keep Files and Delete Files, Duplicate. Pure Swift, no UIKit.
$(B)/test_machine_file: ios/Tuxedo/MachineModel.swift ios/Tuxedo/LaunchCleanup.swift tests/test_machine_file.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-machine-file: $(B)/test_machine_file
	$<
.PHONY: test-machine-file

# The machine page: what each state shows, the SSH switch, the ports and the words.
MACHINE_PAGE = ios/Tuxedo/Screens/Machine/MachinePageRules.swift ios/Tuxedo/Screens/MachineText.swift ios/Tuxedo/MachineNotice.swift ios/Tuxedo/Screens/MachineRoutes.swift ios/Tuxedo/Screens/RowDisplay.swift ios/Tuxedo/ListRow.swift ios/Tuxedo/SessionPhase.swift ios/Tuxedo/InstallQueue.swift ios/Tuxedo/MachineGuard.swift ios/Tuxedo/MachineModel.swift ios/Tuxedo/MachineLive.swift ios/Tuxedo/ForwardPolicy.swift ios/Tuxedo/FolderPolicy.swift ios/Tuxedo/MemoryAmount.swift ios/Tuxedo/AdditionsPolicy.swift ios/Tuxedo/AdditionsEvents.swift ios/Tuxedo/AdditionsJob.swift ios/Tuxedo/AdditionsCatalogue.swift
$(B)/test_machine_page: $(MACHINE_PAGE) tests/test_machine_page.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-machine-page: $(B)/test_machine_page
	$<
.PHONY: test-machine-page

# A running machine's figures, the changes that wait for a restart, and how a session ended.
$(B)/test_machine_live: ios/Tuxedo/MachineModel.swift ios/Tuxedo/MachineLive.swift tests/test_machine_live.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-machine-live: $(B)/test_machine_live
	$<
.PHONY: test-machine-live

$(B)/test_machine_store: ios/Tuxedo/MachineModel.swift ios/Tuxedo/MachineListStore.swift ios/Tuxedo/LaunchCleanup.swift ios/Tuxedo/MachineNotice.swift tests/test_machine_store.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-machine-store: $(B)/test_machine_store
	$<
.PHONY: test-machine-store

$(B)/test_list_row: ios/Tuxedo/MachineModel.swift ios/Tuxedo/SessionPhase.swift ios/Tuxedo/InstallQueue.swift ios/Tuxedo/MachineGuard.swift ios/Tuxedo/ListRow.swift tests/test_list_row.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-list-row: $(B)/test_list_row
	$<
.PHONY: test-list-row

# The home screen and the start screen.
$(B)/test_home: ios/Tuxedo/MachineModel.swift ios/Tuxedo/SessionPhase.swift ios/Tuxedo/InstallQueue.swift ios/Tuxedo/MachineGuard.swift ios/Tuxedo/ListRow.swift ios/Tuxedo/Screens/Home/HomeLogic.swift tests/test_home.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-home: $(B)/test_home
	$<
.PHONY: test-home

$(B)/test_start_progress: ios/Tuxedo/SessionPhase.swift ios/Tuxedo/ReadinessMachine.swift ios/Tuxedo/JIT/JITNetworkAdvice.swift ios/Tuxedo/Screens/Home/StartProgress.swift tests/test_start_progress.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-start-progress: $(B)/test_start_progress
	$<
.PHONY: test-start-progress

$(B)/test_machine_guard: ios/Tuxedo/MachineModel.swift ios/Tuxedo/SessionPhase.swift ios/Tuxedo/MachineGuard.swift tests/test_machine_guard.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-machine-guard: $(B)/test_machine_guard
	$<
.PHONY: test-machine-guard

$(B)/test_guest_memory_rule: ios/Tuxedo/GuestMemoryRule.swift tests/test_guest_memory_rule.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-guest-memory-rule: $(B)/test_guest_memory_rule
	$<
.PHONY: test-guest-memory-rule

$(B)/test_machine_removal: ios/Tuxedo/MachineModel.swift ios/Tuxedo/PathSafety.swift ios/Tuxedo/MachineRemoval.swift $(STORAGE_LAYOUT) tests/test_machine_removal.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-machine-removal: $(B)/test_machine_removal
	$<
.PHONY: test-machine-removal

$(B)/test_machine_duplicate: ios/Tuxedo/MachineModel.swift ios/Tuxedo/PathSafety.swift ios/Tuxedo/LaunchCleanup.swift ios/Tuxedo/MachineDuplicate.swift ios/Tuxedo/MachineListStore.swift ios/Tuxedo/MachineNotice.swift $(STORAGE_LAYOUT) tests/test_machine_duplicate.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-machine-duplicate: $(B)/test_machine_duplicate
	$<
.PHONY: test-machine-duplicate

$(B)/test_path_safety: ios/Tuxedo/MachineModel.swift ios/Tuxedo/PathSafety.swift $(STORAGE_LAYOUT) tests/test_path_safety.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-path-safety: $(B)/test_path_safety
	$<
.PHONY: test-path-safety

$(B)/test_launch_cleanup: ios/Tuxedo/MachineModel.swift ios/Tuxedo/LaunchCleanup.swift tests/test_launch_cleanup.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-launch-cleanup: $(B)/test_launch_cleanup
	$<
.PHONY: test-launch-cleanup

$(B)/test_list_access: ios/Tuxedo/MachineModel.swift ios/Tuxedo/Screens/ListAccess.swift tests/test_list_access.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-list-access: $(B)/test_list_access
	$<
.PHONY: test-list-access

test-machines-model: test-home test-start-progress test-list-access test-launch-cleanup test-path-safety test-machine-model test-machine-file test-machine-live test-machine-store test-list-row test-machine-guard test-machine-page test-guest-memory-rule test-machine-removal test-machine-duplicate test-session-gate test-app-approval test-folder-policy
.PHONY: test-machines-model

# I7: the Linux catalogue, hashes, space and build checks, and the download bookkeeping.
$(B)/test_linux_catalogue: ios/Tuxedo/LinuxCatalogue.swift ios/Tuxedo/LinuxDownload.swift ios/Tuxedo/RangedDownload.swift ios/Tuxedo/MachineModel.swift tests/test_linux_catalogue.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

# When the on-screen keyboard follows a Linux desktop (tux-keyboard): pure policy, no UIKit.
$(B)/test_keyboard_follow: ios/Tuxedo/KeyboardFollow.swift tests/test_keyboard_follow.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

test-keyboard-follow: $(B)/test_keyboard_follow
	$(B)/test_keyboard_follow
.PHONY: test-keyboard-follow

# When a session asks for Face ID and when a Linux wallet is open, and the wallet's Keychain names: pure policy.
$(B)/test_session_gate: ios/Tuxedo/SessionGate.swift ios/Tuxedo/WalletScope.swift ios/Tuxedo/MachineModel.swift tests/test_session_gate.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

test-session-gate: $(B)/test_session_gate
	$(B)/test_session_gate
.PHONY: test-session-gate

# The app's one Face ID approval: the time after the app leaves the screen, and what ends it.
$(B)/test_app_approval: ios/Tuxedo/AppApproval.swift tests/test_app_approval.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-app-approval: $(B)/test_app_approval
	$<
.PHONY: test-app-approval

# The app's vault: its entries, the wallet items Linux gets from them, its lock, when a machine may have them, the generator.
VAULT_SRC = ios/Tuxedo/Vault.swift ios/Tuxedo/VaultItems.swift
$(B)/test_vault: $(VAULT_SRC) ios/Tuxedo/VaultLock.swift ios/Tuxedo/WalletItem.swift ios/Tuxedo/PasswordRecipe.swift ios/Tuxedo/SessionGate.swift ios/Tuxedo/MachineModel.swift tests/test_vault.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@
# Entries to the files of `tuxvm --vault`, for vault-check.py.
$(B)/vault_files: $(VAULT_SRC) tests/vault_files.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-vault: $(B)/test_vault
	$(B)/test_vault
.PHONY: test-vault

# FM8: a Linux machine's folders from Files: names, slots, bookmarks, states, modes, exports. Pure policy.
$(B)/test_folder_policy: ios/Tuxedo/MachineModel.swift ios/Tuxedo/FolderPolicy.swift tests/test_folder_policy.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-folder-policy: $(B)/test_folder_policy
	$(B)/test_folder_policy
.PHONY: test-folder-policy

# Tuxedo Additions in the app: version order, checks on input, events, job JSON, the wizard's rules, the reserved folder name.
$(B)/test_additions_policy: ios/Tuxedo/MachineModel.swift ios/Tuxedo/FolderPolicy.swift ios/Tuxedo/AdditionsPolicy.swift ios/Tuxedo/AdditionsEvents.swift ios/Tuxedo/AdditionsJob.swift ios/Tuxedo/AdditionsCatalogue.swift ios/Tuxedo/AdditionsWizardModel.swift ios/Tuxedo/AdditionsUpdate.swift tests/test_additions_policy.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-additions-policy: $(B)/test_additions_policy
	$(B)/test_additions_policy
.PHONY: test-additions-policy

# New Machine assistant: the two pages' rules, the first-start plan on the machine record, the saved-password sweep rule.
$(B)/test_new_machine: ios/Tuxedo/NewMachineModel.swift ios/Tuxedo/FirstBootRules.swift ios/Tuxedo/MachineModel.swift ios/Tuxedo/LinuxCatalogue.swift ios/Tuxedo/InstallQueue.swift ios/Tuxedo/MemoryAmount.swift ios/Tuxedo/GuestMemoryRule.swift ios/Tuxedo/AdditionsPolicy.swift ios/Tuxedo/AdditionsEvents.swift ios/Tuxedo/AdditionsJob.swift ios/Tuxedo/AdditionsCatalogue.swift ios/Tuxedo/AdditionsWizardModel.swift ios/Tuxedo/AdditionsUpdate.swift ios/Tuxedo/FolderPolicy.swift ios/Tuxedo/InstallingModel.swift ios/Tuxedo/RangedDownload.swift ios/Tuxedo/LinuxDownload.swift tests/test_new_machine.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-new-machine: $(B)/test_new_machine
	$(B)/test_new_machine
.PHONY: test-new-machine

# First-start setup: the ledger, phases and limits, job spec, texts, finish cases (pure), and the session adapter against a made-up guest.
FIRST_START_SRC = ios/Tuxedo/FirstStartRunner.swift ios/Tuxedo/FirstStartText.swift ios/Tuxedo/MachineModel.swift ios/Tuxedo/MachineListStore.swift ios/Tuxedo/LaunchCleanup.swift ios/Tuxedo/MachineNotice.swift ios/Tuxedo/AdditionsPolicy.swift ios/Tuxedo/AdditionsEvents.swift ios/Tuxedo/AdditionsJob.swift ios/Tuxedo/AdditionsCatalogue.swift

$(B)/test_first_start: $(FIRST_START_SRC) tests/test_first_start.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

$(B)/test_first_start_session: $(FIRST_START_SRC) ios/Tuxedo/FirstStartSession.swift tests/test_first_start_session.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-first-start: $(B)/test_first_start $(B)/test_first_start_session
	$(B)/test_first_start
	$(B)/test_first_start_session
.PHONY: test-first-start

test-linux-catalogue: $(B)/test_linux_catalogue
	$(B)/test_linux_catalogue
.PHONY: test-linux-catalogue

# Every UserDefaults key in the code is in SettingsReset (the test scans ios/); the two resets clear only what they should.
$(B)/test_settings_reset: ios/Tuxedo/SettingsReset.swift tests/test_settings_reset.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-settings-reset: $(B)/test_settings_reset
	$<
.PHONY: test-settings-reset

# The storage report and the free-up plan over a fake file tree; the disk walk over a temporary folder with a sparse file.
$(B)/test_storage_report: ios/Tuxedo/StorageReport.swift ios/Tuxedo/FreeUpPlan.swift ios/Tuxedo/InstallQueue.swift ios/Tuxedo/LinuxCatalogue.swift ios/Tuxedo/LinuxDownload.swift ios/Tuxedo/RangedDownload.swift ios/Tuxedo/MachineModel.swift ios/Tuxedo/Screens/StorageLogic.swift tests/test_storage_report.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-storage-report: $(B)/test_storage_report
	$<
.PHONY: test-storage-report

# The built-in catalogue address, the override rule, the saved list and the failure kinds (the live file is a fixture).
$(B)/test_catalogue_source: ios/Tuxedo/LinuxCatalogue.swift ios/Tuxedo/MachineModel.swift tests/test_catalogue_source.swift tests/fixtures/linux-images.live-23112026.json | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $(filter %.swift,$^) -o $@

test-catalogue-source: $(B)/test_catalogue_source
	$<
.PHONY: test-catalogue-source

# I8: LZFSE decode, sparse unpack, the machine folder, disk growth and the unpack space check.
$(B)/hvsparse_swift.o: host/hvsparse.c host/hvsparse.h | $(B)
	$(CC) -std=c11 -O1 -c host/hvsparse.c -o $@

$(B)/test_linux_unpack: ios/Tuxedo/LinuxUnpack.swift ios/Tuxedo/LinuxCatalogue.swift ios/Tuxedo/LinuxDownload.swift ios/Tuxedo/RangedDownload.swift ios/Tuxedo/MachineModel.swift tests/test_linux_unpack.swift $(B)/hvsparse_swift.o | $(B)
	xcrun --sdk macosx swiftc -parse-as-library -import-objc-header host/hvsparse.h $^ -o $@

test-linux-unpack: $(B)/test_linux_unpack
	$(B)/test_linux_unpack
.PHONY: test-linux-unpack

# The install queue and each machine's install state: pure, no UIKit and no network.
$(B)/test_install_queue: ios/Tuxedo/InstallQueue.swift ios/Tuxedo/MachineModel.swift tests/test_install_queue.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-install-queue: $(B)/test_install_queue
	$<
.PHONY: test-install-queue

# The download rules and LinuxTransfer against a local server that answers Range (python3, no network).
$(B)/test_linux_transfer: ios/Tuxedo/LinuxTransfer.swift ios/Tuxedo/LinuxCatalogue.swift ios/Tuxedo/LinuxDownload.swift ios/Tuxedo/RangedDownload.swift ios/Tuxedo/MachineModel.swift tests/test_linux_transfer.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-linux-transfer: $(B)/test_linux_transfer
	$<
.PHONY: test-linux-transfer

# E13/T4: the engine gate.
# Does not run ios/scripts/sim_build.sh (TuxSim): run it when ios/ changes.
# Needs no Husk checkout: IOS_DEPS falls back to Homebrew's libslirp when the default sysroot is missing.
GATE_IOS_DEPS ?= $(if $(wildcard $(IOS_DEPS)/include/slirp/libslirp.h),$(IOS_DEPS),/opt/homebrew)
gate-engine:
	@echo "gate-engine: iOS deps from $(GATE_IOS_DEPS)"
	$(MAKE) test
	$(MAKE) test-vm-lifecycle
	$(MAKE) test-display-routing
	ios/scripts/check_display.sh
	$(MAKE) ios-lib IOS_DEPS=$(GATE_IOS_DEPS)
	$(MAKE) ios-sim-lib IOS_DEPS=$(GATE_IOS_DEPS)
	$(MAKE) test-linux-dtb
	$(MAKE) test-linux-direct
	$(MAKE) test-linux-smoke
	$(MAKE) test-virgl-host
	$(MAKE) test-machine-model
.PHONY: gate-engine

# What the JIT setup tells the user and when it retries by itself, for each kind of network path and helper error.
$(B)/test_device_status_policy: ios/Tuxedo/DeviceStatusPolicy.swift tests/test_device_status_policy.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-device-status-policy: $(B)/test_device_status_policy
	$(B)/test_device_status_policy
.PHONY: test-device-status-policy

$(B)/test_jit_advice: ios/Tuxedo/JIT/JITNetworkAdvice.swift tests/test_jit_advice.swift | $(B)
	xcrun --sdk macosx swiftc $^ -o $@

test-jit-advice: $(B)/test_jit_advice
	$(B)/test_jit_advice
.PHONY: test-jit-advice

# Readiness model: setup steps, kill and return, retries, cancel, late attach, silent check.
$(B)/test_readiness: ios/Tuxedo/JIT/JITNetworkAdvice.swift ios/Tuxedo/ReadinessMachine.swift tests/test_readiness.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-readiness: $(B)/test_readiness
	$<
.PHONY: test-readiness

# Set Up Linux page model: modes, steps, failure texts, kill and return, other ways.
$(B)/test_set_up_linux: ios/Tuxedo/JIT/JITNetworkAdvice.swift ios/Tuxedo/ReadinessMachine.swift ios/Tuxedo/Screens/SetUpLinuxModel.swift ios/Tuxedo/Screens/Flows/FirstRunModel.swift tests/test_set_up_linux.swift | $(B)
	xcrun --sdk macosx swiftc -parse-as-library $^ -o $@

test-set-up-linux: $(B)/test_set_up_linux
	$<
.PHONY: test-set-up-linux
