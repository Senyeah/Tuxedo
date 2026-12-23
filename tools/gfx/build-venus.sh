#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
# Vulkan prototype: MoltenVK, and virglrenderer with Venus and its render server on threads of this process.
# Reads ANGLE and libepoxy from build-deps.sh's output and never writes there. See venus/README.md.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=versions.env
. "$HERE/versions.env"
REPO=$(cd "$HERE/../.." && pwd)
MAIN_ROOT=$(dirname "$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir)")
GFX_ROOT=${GFX_ROOT:-$MAIN_ROOT/build/gfx}
VENUS_ROOT=${VENUS_ROOT:-$REPO/build/gfx-vk}
SRC=$VENUS_ROOT/src WORK=$VENUS_ROOT/work VENV=$VENUS_ROOT/work/venv
JOBS=${JOBS:-4}

say() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

T=${1:-} ONLY=${2:-all}
case $T in macos | ios) MVK=$T ;; sim) MVK=iossim ;; *) die "usage: build-venus.sh macos|ios|sim [all|moltenvk|virgl]" ;; esac
case $ONLY in all | moltenvk | virgl) ;; *) die "usage: build-venus.sh macos|ios|sim [all|moltenvk|virgl]" ;; esac
[ -f "$GFX_ROOT/$T/lib/libepoxy.a" ] || die "no libepoxy in $GFX_ROOT/$T: run build-deps.sh"
O=$VENUS_ROOT/$T
mkdir -p "$SRC" "$WORK" "$O/lib/pkgconfig" "$O/include" "$O/share/licenses"

clone_pin() { # dir url commit: a shallow clone of one commit, then a clean tree for the patches
	[ -d "$1/.git" ] || git clone -q --depth 1 --revision "$3" "$2" "$1"
	[ "$(git -C "$1" rev-parse HEAD)" = "$3" ] || die "$1 is not at $3: remove it and run again"
	git -C "$1" checkout -q -f "$3"
	git -C "$1" clean -qfd # files that a patch added; ignored ones, such as MoltenVK's External, stay
}

build_moltenvk() {
	local s=$SRC/MoltenVK
	clone_pin "$s" "$MOLTENVK_REPO" "$MOLTENVK_COMMIT"
	git -C "$s" apply "$HERE/venus/moltenvk-zink.patch"
	say "MoltenVK $T"
	clone_pin "$SRC/SPIRV-Cross" "$SPIRV_CROSS_REPO" "$SPIRV_CROSS_COMMIT"
	git -C "$SRC/SPIRV-Cross" apply "$HERE/venus/spirv-cross-robust-array.patch"
	(cd "$s" && ./fetchDependencies "--$MVK" --spirv-cross-root "$SRC/SPIRV-Cross" >"$WORK/mvk-deps-$T.log" 2>&1) || die "MoltenVK: see $WORK/mvk-deps-$T.log"
	# The private API gives logicOp, the provoking vertex and border swizzles, which Zink needs.
	(cd "$s" && make "$MVK" MVK_USE_METAL_PRIVATE_API=1 >"$WORK/mvk-$T.log" 2>&1) || die "MoltenVK: see $WORK/mvk-$T.log"
	rm -rf "$O/include/vulkan" "$O/include/vk_video" "$O/include/MoltenVK"
	cp -R "$s/Package/Release/MoltenVK/include/." "$O/include/"
	if [ "$T" = macos ]; then cp "$s/Package/Release/MoltenVK/dylib/macOS/libMoltenVK.dylib" "$O/lib/"; fi
	# The package holds only the target that was built last.
	find "$s/Package/Release/MoltenVK/static/MoltenVK.xcframework" -name libMoltenVK.a -exec cp {} "$O/lib/libMoltenVK.a" \;
	cp "$s/LICENSE" "$O/share/licenses/LICENSE-MoltenVK"
}

build_virgl() {
	local s=$SRC/virglrenderer p dload=true
	clone_pin "$s" "$VIRGLRENDERER_REPO" "$VIRGLRENDERER_COMMIT"
	for p in "$HERE"/virglrenderer-angle-timestamp.patch "$HERE"/virglrenderer-videotoolbox.patch "$HERE"/venus/virglrenderer-venus.patch; do
		git -C "$s" apply "$p"
	done
	if [ ! -x "$VENV/bin/meson" ]; then
		uv venv -q "$VENV"
		# shellcheck disable=SC2086
		uv pip install -q --python "$VENV/bin/python" $PY_TOOLS
	fi
	# iOS has no dlopen of a loose library: the server calls the static driver.
	[ "$T" = macos ] || dload=false
	cat >"$O/lib/pkgconfig/vulkan.pc" <<EOF
Name: vulkan
Description: MoltenVK, static
Version: 1.4
Libs: -L$O/lib -lMoltenVK
Cflags: -I$O/include
EOF
	sed -E "/^(c|objc)_args = /s#\]\$#, '-I$GFX_ROOT/$T/include', '-I$O/include']#" "$HERE/cross-$T.ini" >"$WORK/cross-$T.ini"
	rm -rf "$WORK/virgl-$T"
	say "virglrenderer with Venus, $T"
	PATH=$VENV/bin:$PATH PKG_CONFIG_LIBDIR=$GFX_ROOT/$T/lib/pkgconfig:$O/lib/pkgconfig \
		meson setup "$WORK/virgl-$T" "$s" --cross-file "$WORK/cross-$T.ini" --prefix "$O" --libdir lib --default-library static \
		--buildtype release --wrap-mode nodownload -Dtests=false -Dvtest=false -Dcheck-gl-errors=false -Dplatforms=egl \
		-Dvideo=true -Dvenus=true -Dvulkan-dload=$dload -Drender-server-mode=thread -Drender-server-worker=thread \
		>"$WORK/virgl-$T.setup.log"
	PATH=$VENV/bin:$PATH ninja -j "$JOBS" -C "$WORK/virgl-$T" >"$WORK/virgl-$T.build.log" 2>&1 || die "virglrenderer: see $WORK/virgl-$T.build.log"
	PATH=$VENV/bin:$PATH meson install -C "$WORK/virgl-$T" --no-rebuild >>"$WORK/virgl-$T.build.log"
	local l
	for l in libepoxy.a libEGL.a libGLESv2.a; do ln -sf "$GFX_ROOT/$T/lib/$l" "$O/lib/$l"; done
	for l in EGL GLES GLES2 GLES3 KHR epoxy; do ln -sfn "$GFX_ROOT/$T/include/$l" "$O/include/$l"; done
}

case $ONLY in all | moltenvk) build_moltenvk ;; esac
case $ONLY in all | virgl) build_virgl ;; esac
{
	echo "target $T, Vulkan prototype"
	echo "virglrenderer $VIRGLRENDERER_COMMIT + venus/virglrenderer-venus.patch"
	echo "moltenvk $MOLTENVK_COMMIT + venus/moltenvk-zink.patch"
	(cd "$O/lib" && shasum -a 256 libMoltenVK.* libvirglrenderer.a)
} >"$O/MANIFEST.txt"
say "done: $O"
