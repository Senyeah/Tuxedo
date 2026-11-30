#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Build tux-insights_<version>_arm64.deb into $TUX_LINUX_OUT/insights, in an arm64 debian:trixie container with the
# pinned snapshot. tux-insights is the Plasma app (Qt 6, Kirigami) that shows the guest kernel, the engine and the host.
#   build-insights-pkg.sh          the tests, the package, then the package in a fresh container
#   build-insights-pkg.sh --test   the tests only
# The proof step installs the package in a plain trixie container (apt gets every dependency from the package) and
# takes a screenshot of the window there. TUX_INSIGHTS_NO_PROVE=1 leaves it out.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)

if [ "${1:-}" != "--inner" ] && [ "${1:-}" != "--prove" ]; then
    OUT=${TUX_LINUX_OUT:-$(cd "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)/.." && pwd)/build/linux}
    mkdir -p "$OUT/insights"
    TTY=
    [ -t 0 ] && TTY=-t
    # shellcheck disable=SC2086
    docker run --rm -i $TTY --platform linux/arm64 -v "$OUT/insights":/out -v "$ROOT":/src:ro \
        debian:trixie sh /src/tools/linux/build-insights-pkg.sh --inner "${1:-}"
    [ "${1:-}" = "--test" ] && exit 0
    [ -n "${TUX_INSIGHTS_NO_PROVE:-}" ] && exit 0
    # shellcheck disable=SC2086
    exec docker run --rm -i $TTY --platform linux/arm64 -v "$OUT/insights":/out -v "$ROOT":/src:ro \
        debian:trixie sh /src/tools/linux/build-insights-pkg.sh --prove
fi

. /src/tools/linux/versions.env
PKG=/src/tools/linux/tux-insights
VER=$(sed -n 's/^Version: //p' "$PKG/DEBIAN/control")
die() { echo "build-insights-pkg.sh: $*" >&2; exit 1; }

if [ "$1" = "--prove" ]; then
    DEB=/out/tux-insights_${VER}_arm64.deb
    [ -f "$DEB" ] || die "no $DEB"
    APT_PKGS=$DEB
    . /src/tools/linux/snapshot-apt.sh
    # No Qt development files are in this container: the package must bring all it needs
    [ ! -e /usr/include/aarch64-linux-gnu/qt6 ] || die "the proof container has Qt headers"
    export QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software
    tux-insights --version >/dev/null
    PNG=/out/proof-screenshot.png
    rm -f "$PNG"
    tux-insights --screenshot "$PNG" --after 3 --size 1280x800 2>&1 | grep -v -i 'locale\|more information\|TabButton' || true
    [ -s "$PNG" ] || die "the installed app made no screenshot"
    # The install must not leave a link to a library that is not there
    ! ldd /usr/bin/tux-insights | grep -q 'not found' || die "a library is missing"
    echo "installed in a fresh container, screenshot: $(du -k "$PNG" | cut -f1) KB"
    exit 0
fi

APT_PKGS="build-essential cmake ninja-build pkg-config dpkg-dev file qt6-base-dev qt6-declarative-dev qt6-svg-dev libqt6svg6 \
qml6-module-org-kde-kirigami qml6-module-org-kde-desktop qml6-module-qtquick qml6-module-qtquick-controls \
qml6-module-qtquick-layouts qml6-module-qtquick-templates qml6-module-qtquick-window qml6-module-qtqml \
qml6-module-qtqml-workerscript qml6-module-qtqml-models qml6-module-qtquick-shapes breeze-icon-theme fonts-noto-core"
. /src/tools/linux/snapshot-apt.sh

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
export QT_QPA_PLATFORM=offscreen
# Quiet unless it fails: CMake warns about QML plugins that a shared Qt does not link
quiet() { "$@" > "$T/log" 2>&1 || { cat "$T/log" >&2; die "failed: $*"; }; }

# Tests: every parser on fixtures, the models, the controller on the replay data
quiet cmake -S "$PKG" -B "$T/test" -G Ninja -DBUILD_TESTING=ON -Wno-dev
quiet cmake --build "$T/test"
(cd "$T/test" && ctest --output-on-failure) || die "the tests failed"
[ "${2:-}" = "--test" ] && exit 0

# No build ID and no paths in the files: two builds give the same package
export SOURCE_DATE_EPOCH=1762905600
quiet cmake -S "$PKG" -B "$T/build" -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX=/usr -DBUILD_TESTING=OFF \
    -DCMAKE_CXX_FLAGS="-ffile-prefix-map=$PKG=. -ffile-prefix-map=$T/build=. -g0" -Wno-dev
quiet cmake --build "$T/build"
quiet env DESTDIR="$T/pkg" cmake --install "$T/build" --strip

mkdir -p "$T/pkg/usr/share/applications" "$T/pkg/usr/share/icons/hicolor/scalable/apps" "$T/pkg/usr/share/doc/tux-insights"
cp "$PKG/tux-insights.desktop" "$T/pkg/usr/share/applications/tux-insights.desktop"
cp "$PKG/tux-insights.svg" "$T/pkg/usr/share/icons/hicolor/scalable/apps/tux-insights.svg"
cp /src/LICENSE "$T/pkg/usr/share/doc/tux-insights/copyright"

# The library dependencies come from the binary; the QML module packages are in the control file
mkdir -p "$T/shl/debian"
printf 'Source: tux-insights\n\nPackage: tux-insights\nArchitecture: any\n' > "$T/shl/debian/control"
SHLIBS=$(cd "$T/shl" && dpkg-shlibdeps -O -e"$T/pkg/usr/bin/tux-insights" 2>/dev/null | sed -n 's/^shlibs:Depends=//p')
[ -n "$SHLIBS" ] || die "dpkg-shlibdeps gave nothing"
mkdir -p "$T/pkg/DEBIAN"
SIZE=$(du -sk "$T/pkg" | cut -f1)
sed "s|\${shlibs:Depends}|$SHLIBS|" "$PKG/DEBIAN/control" > "$T/pkg/DEBIAN/control"
echo "Installed-Size: $SIZE" >> "$T/pkg/DEBIAN/control"

find "$T/pkg" -type d -exec chmod 0755 {} +
find "$T/pkg" -type f -exec chmod 0644 {} +
chmod 0755 "$T/pkg/usr/bin/tux-insights"
find "$T/pkg" -exec touch -h -d @$SOURCE_DATE_EPOCH {} +
DEB=/out/tux-insights_${VER}_arm64.deb
dpkg-deb --root-owner-group -Zxz --build "$T/pkg" "$DEB" >/dev/null
echo "$DEB ($(du -k "$DEB" | cut -f1) KB, sha256 $(sha256sum "$DEB" | cut -c1-16))"
dpkg-deb -f "$DEB" Depends
