#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# The phone probe: tools/gfx/venus/probe as a Mac program, or as three frameworks for the app (VkProbe, MoltenVK, KosmicKrisp).
# The app loads them only when TUX_VKPROBE is in its environment, so nothing of theirs is linked into it. Needs build-venus.sh's output.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
VENUS_ROOT=${VENUS_ROOT:-$REPO/build/gfx-vk}
# KosmicKrisp is built by hand (README.md). The simulator has no Metal 4, so it gets no KosmicKrisp.
KK_IOS=${KK_IOS:-$VENUS_ROOT/work/kk-ios/src/kosmickrisp/vulkan/libvulkan_kosmickrisp.dylib}
P=$HERE/probe
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

T=${1:-}
case $T in
macos) SDK=macosx CC_ARGS=(-arch arm64 -mmacosx-version-min=15.2) ;;
ios) SDK=iphoneos PLATFORM=iPhoneOS CC_ARGS=(-arch arm64 -miphoneos-version-min=17.0) ;;
sim) SDK=iphonesimulator PLATFORM=iPhoneSimulator CC_ARGS=(-target arm64-apple-ios17.0-simulator) ;;
*) die "usage: build-vkprobe.sh macos|ios|sim" ;;
esac
O=$VENUS_ROOT/$T
[ -f "$O/lib/libvirglrenderer.a" ] || die "no Venus libraries in $O: run tools/gfx/build-venus.sh $T"
# Mesa's encoders of the Venus protocol, so that the probe sends what a guest sends.
# shellcheck source=../versions.env
. "$HERE/../versions.env"
VNP=$VENUS_ROOT/src/venus-protocol VNP_OUT=$VENUS_ROOT/work/venus-protocol
[ -d "$VNP/.git" ] || git clone -q --depth 1 --revision "$VENUS_PROTOCOL_COMMIT" "$VENUS_PROTOCOL_REPO" "$VNP"
[ "$(git -C "$VNP" rev-parse HEAD)" = "$VENUS_PROTOCOL_COMMIT" ] || die "$VNP is not at $VENUS_PROTOCOL_COMMIT: remove it and run again"
if [ ! -f "$VNP_OUT/vn_protocol_driver.h" ]; then
	mkdir -p "$VNP_OUT"
	"$VENUS_ROOT/work/venv/bin/python" "$VNP/vn_protocol.py" --outdir "$VNP_OUT"
fi
# The engine's device and renderer, for the part that drives them.
DEVICE=()
if [ "$T" = macos ]; then
	ENGINE=$VENUS_ROOT/work/libtuxvm-macos.a
	make -C "$REPO" -j4 GFX=1 VENUS=1 VENUS_ROOT="$VENUS_ROOT" B=build/venus build/venus/tuxvm >"$VENUS_ROOT/work/engine-macos.log" 2>&1 || die "the engine: see $VENUS_ROOT/work/engine-macos.log"
	rm -f "$ENGINE"
	find "$REPO/build/venus" -maxdepth 1 -name '*.o' ! -name main.o -exec xcrun ar -q "$ENGINE" {} + 2>/dev/null
	read -ra NET <<<"$(pkg-config --libs slirp) -framework IOKit -framework AppKit"
elif [ "$T" = ios ]; then # the simulator has no Vulkan that draws, so it goes without
	ENGINE=$REPO/build/ios-venus/libtuxvm.a
	make -C "$REPO" -j4 ios-lib GFX=1 VENUS=1 VENUS_ROOT="$VENUS_ROOT" IB=build/ios-venus >"$VENUS_ROOT/work/engine-$T.log" 2>&1 || die "the engine: see $VENUS_ROOT/work/engine-$T.log"
	NET=("-L$REPO/ios/deps/lib" -lslirp -lglib-2.0 -lintl -lpcre2-8 -liconv -lresolv)
fi
[ "$T" = sim ] || DEVICE=(-DVKPROBE_DEVICE -DVGPU_VENUS_EMBED -DHV_GFX=1 -DHV_VENUS=1 "-I$REPO/core" "-I$REPO/host" "-I$REPO/devices"
	"$REPO/tests/test_vgpu_venus.c" "$ENGINE" "${NET[@]}" -framework AudioToolbox -framework ImageIO -framework UniformTypeIdentifiers)
CC=(xcrun --sdk "$SDK" clang "${CC_ARGS[@]}" -std=gnu11 -Wall -Wextra -Wno-missing-field-initializers -O2 -fvisibility=hidden "-I$P"
	"-I$P/vn" -isystem "$VNP_OUT" -isystem "$VNP/include" -isystem "$O/include" "$P/vkprobe.c" "$P/venus_client.c" ${DEVICE[@]+"${DEVICE[@]}"}
	"$O/lib/libvirglrenderer.a" "$O/lib/libepoxy.a" "$O/lib/libEGL.a" "$O/lib/libGLESv2.a" -lc++ -dead_strip -Wno-deprecated-declarations
	-framework Foundation -framework Metal -framework QuartzCore -framework IOSurface -framework CoreGraphics -framework CoreFoundation
	-framework VideoToolbox -framework CoreMedia -framework CoreVideo -lobjc)
[ "$T" != macos ] || CC+=(-Wl,-w) # Homebrew's libraries are for this macOS, not for 15.2

if [ "$T" = macos ]; then
	"${CC[@]}" "$P/main.c" -o "$O/vkprobe-mac"
	echo "==> $O/vkprobe-mac"
	exit 0
fi

framework() { # name minimum-os
	local d=$O/Frameworks/$1.framework
	plutil -create xml1 "$d/Info.plist"
	plutil -insert CFBundleIdentifier -string "nz.jackgreenhill.tuxedo.probe.$1" "$d/Info.plist"
	local k
	for k in CFBundleExecutable CFBundleName; do plutil -insert $k -string "$1" "$d/Info.plist"; done
	plutil -insert CFBundlePackageType -string FMWK "$d/Info.plist"
	plutil -insert CFBundleInfoDictionaryVersion -string 6.0 "$d/Info.plist"
	for k in CFBundleShortVersionString CFBundleVersion; do plutil -insert $k -string 1.0 "$d/Info.plist"; done
	plutil -insert MinimumOSVersion -string "$2" "$d/Info.plist"
	plutil -insert CFBundleSupportedPlatforms -json "[\"$PLATFORM\"]" "$d/Info.plist"
	xcrun install_name_tool -id "@rpath/$1.framework/$1" "$d/$1" 2>/dev/null
	codesign --force --sign - --timestamp=none "$d"
}
rm -rf "$O/Frameworks"
mkdir -p "$O/Frameworks/VkProbe.framework"
"${CC[@]}" -dynamiclib -Wl,-exported_symbol,_tux_vkprobe_run -o "$O/Frameworks/VkProbe.framework/VkProbe"
framework VkProbe 17.0
MVK=$(find "$VENUS_ROOT/src/MoltenVK/Package/Release/MoltenVK/dynamic/MoltenVK.xcframework" -path "*/$([ "$T" = sim ] && echo ios-arm64_x86_64-simulator || echo ios-arm64)/*" -name MoltenVK.framework | head -1)
[ -d "$MVK" ] || die "no dynamic MoltenVK for $T: the last build-venus.sh was for another target, run it again for $T"
mkdir -p "$O/Frameworks/MoltenVK.framework"
cp "$MVK/MoltenVK" "$O/Frameworks/MoltenVK.framework/"
framework MoltenVK 17.0
if [ "$T" = ios ]; then
	[ -f "$KK_IOS" ] || die "no KosmicKrisp in $KK_IOS (KK_IOS names another; the steps are in README.md)"
	mkdir -p "$O/Frameworks/KosmicKrisp.framework"
	cp "$KK_IOS" "$O/Frameworks/KosmicKrisp.framework/KosmicKrisp"
	framework KosmicKrisp 26.0
fi
for d in "$O"/Frameworks/*.framework; do
	printf '==> %s: %s\n' "$(basename "$d")" "$(xcrun vtool -show-build "$d/$(basename "$d" .framework)" | awk '$1 == "platform" || $1 == "minos" { printf "%s ", $2 }')"
done
