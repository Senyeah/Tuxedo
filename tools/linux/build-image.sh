#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Build the Debian disk image: the console image, or with --desktop the desktop image.
# Runs on the Mac, builds inside the container.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)

INNER=0
DESKTOP=0
for arg in "$@"; do
    case $arg in
        --inner) INNER=1 ;;
        --desktop) DESKTOP=1 ;;
        *) echo "usage: build-image.sh [--desktop]" >&2; exit 2 ;;
    esac
done

if [ "$INNER" = 0 ]; then
    if [ "$DESKTOP" = 1 ]; then
        exec "$HERE/run.sh" sh /tools/build-image.sh --inner --desktop
    fi
    exec "$HERE/run.sh" sh /tools/build-image.sh --inner
fi

. /tools/versions.env

MIRROR=${DEBIAN_MIRROR:-https://snapshot.debian.org/archive/debian/$DEBIAN_SNAPSHOT/}
SIZE_MB=3072
PKGS="gpgv,linux-image-arm64-16k,systemd-sysv,udev,dbus,kmod,initramfs-tools,u-boot-menu,zstd,iproute2,iputils-ping,systemd-resolved,systemd-timesyncd,ca-certificates,sudo,less,nano,procps,cloud-guest-utils,e2fsprogs,gdisk,davfs2,alsa-utils,python3,tzdata,python3-jeepney,nftables"

# Fixed IDs keep the image and extlinux.conf the same between builds
if [ "$DESKTOP" = 1 ]; then
    NAME=debian-desktop
    WORK=/work/G6
    # Variant A: labwc on Wayland. The GL libraries let tux-session pick gles2 when virgl is present (A7)
    PKGS="$PKGS,labwc,foot,fonts-dejavu-core,libpam-systemd,xkb-data,mesa-utils,mesa-utils-bin,glmark2-es2-wayland,libgl1-mesa-dri,libgles2,libegl1,wlr-randr,wl-clipboard,xclip,python3,pipewire,pipewire-bin,pipewire-alsa,wireplumber,python3-cryptography,libsecret-tools"
    PARTUUID=${TUX_PARTUUID:-9c4e7a21-3d58-4b0f-a6c2-1f8d5e90b3a7}
    FSUUID=${TUX_FSUUID:-6d0b8e35-c1a2-47f9-9e64-b7a13c52d80f}
else
    NAME=debian-console
    WORK=/work
    PARTUUID=${TUX_PARTUUID:-5e1d9a4c-0c1e-4c7b-9f1a-6a3c0d2b7e11}
    FSUUID=${TUX_FSUUID:-a3f1c2d4-7b6e-4d58-8c91-2e0b5f4a9d33}
fi
export PARTUUID

ROOT=$WORK/rootfs
FSIMG=$WORK/root.ext4
IMG=$WORK/$NAME.img

mkdir -p "$WORK"
rm -rf "$ROOT" "$FSIMG" "$IMG"
mkdir -p "$ROOT"

# Installed by a hook after the other packages: apt cannot see a local file in the chroot
rm -f "$WORK"/tux-guest_*.deb
sh /tools/build-guest-pkg.sh --inner "$WORK" >/dev/null
GUEST_DEB=$(ls "$WORK"/tux-guest_*.deb)

# From build-ffmpeg-pkg.sh, which refuses a build that is not from the current sources
FFMPEG_DEB=/out/ffmpeg/tux-ffmpeg_${FFMPEG_VERSION}-tux${FFMPEG_TUX_REV}_arm64.deb
if [ ! -f "$FFMPEG_DEB" ]; then
    echo "build-image.sh: no $FFMPEG_DEB; run make linux-ffmpeg linux-ffmpeg-pkg first" >&2
    exit 1
fi

# From build-va-pkg.sh: Firefox needs it for VA-API decode once mesa-va-drivers is there
VA_DEB=/out/va/tux-va_$(sed -n 's/^Version: //p' /tools/tux-va/DEBIAN/control)_arm64.deb
if [ ! -f "$VA_DEB" ]; then
    echo "build-image.sh: no $VA_DEB; run make linux-va-pkg first" >&2
    exit 1
fi

# The desktop files are copied after the packages, so they replace the packages' own defaults.
# apt brings tux-ffmpeg's Debian libraries; man-db (its Recommends) lets man ffmpeg-tux open.
set -- --customize-hook='cp "'"$GUEST_DEB"'" "$1/tmp/tux-guest.deb" && chroot "$1" dpkg -i /tmp/tux-guest.deb && rm -f "$1/tmp/tux-guest.deb"' \
    --customize-hook='cp "'"$FFMPEG_DEB"'" "$1/tmp/tux-ffmpeg.deb" && chroot "$1" env DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends /tmp/tux-ffmpeg.deb man-db && rm -f "$1/tmp/tux-ffmpeg.deb"' \
    --customize-hook='cp "'"$VA_DEB"'" "$1/tmp/tux-va.deb" && chroot "$1" dpkg -i /tmp/tux-va.deb && rm -f "$1/tmp/tux-va.deb"' \
    --customize-hook='cp /tools/customize.sh "$1/tmp/customize.sh" && chroot "$1" sh -e /tmp/customize.sh && rm -f "$1/tmp/customize.sh"'
if [ "$DESKTOP" = 1 ]; then
    set -- "$@" \
        --customize-hook='cp -a /tools/rootfs-desktop/. "$1"/' \
        --customize-hook='cp /tools/customize-desktop.sh "$1/tmp/customize-desktop.sh" && chroot "$1" sh -e /tmp/customize-desktop.sh && rm -f "$1/tmp/customize-desktop.sh"'
fi

# The build uses the snapshot, but the machine gets the live Debian servers: fast, and with security updates
cat > /tmp/debian.sources <<EOF
Types: deb
URIs: https://deb.debian.org/debian
Suites: $DEBIAN_SUITE $DEBIAN_SUITE-updates
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: https://security.debian.org/debian-security
Suites: $DEBIAN_SUITE-security
Components: main
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF
set -- "$@" --customize-hook='rm -f "$1/etc/apt/sources.list" "$1/etc/apt/apt.conf.d/99mmdebstrap" && cp /tmp/debian.sources "$1/etc/apt/sources.list.d/debian.sources"'

# Snapshot Release files carry an old Valid-Until date
mmdebstrap --mode=root --variant=minbase --arch=arm64 \
    --aptopt='Acquire::Check-Valid-Until "false"' \
    --include="$PKGS" \
    --setup-hook='cp -a /tools/rootfs/. "$1"/' \
    "$@" \
    "$DEBIAN_SUITE" "$ROOT" "deb $MIRROR $DEBIAN_SUITE main"

# The vmlinuz format decides what G4 must do
VMLINUZ=$(ls "$ROOT"/boot/vmlinuz-* | sort -V | tail -n 1)
KVER=${VMLINUZ##*/vmlinuz-}
VMLINUZ_FILE=$(file -b "$VMLINUZ")
echo "vmlinuz: $VMLINUZ_FILE"

# GPT with one partition at 1 MB and the legacy-boot attribute
truncate -s ${SIZE_MB}M "$IMG"
sgdisk -o -n 1:2048:0 -t 1:8300 -c 1:tux-root -A 1:set:2 -u 1:"$PARTUUID" "$IMG" >/dev/null
SECTORS=$(sgdisk -i 1 "$IMG" | sed -n 's/^Partition size: \([0-9]*\) sectors.*/\1/p')
[ -n "$SECTORS" ]

# No loop devices: build the filesystem as a file, then copy it in.
# A whole number of 16 KB pages: on a 16 KB kernel resize2fs rounds its target down to one, and would see a shrink.
FSBYTES=$((SECTORS * 512 / 16384 * 16384))
truncate -s "$FSBYTES" "$FSIMG"
mke2fs -q -t ext4 -L tux-root -U "$FSUUID" -E root_owner=0:0,hash_seed="$FSUUID" -d "$ROOT" "$FSIMG"
[ $(( $(dumpe2fs -h "$FSIMG" 2>/dev/null | sed -n 's/^Block count: *//p') * 4096 % 16384 )) -eq 0 ]
dd if="$FSIMG" of="$IMG" bs=1M seek=1 conv=notrunc,sparse status=none
rm -f "$FSIMG"

# Direct-boot kernel and initrd for the tests. The desktop image has the same kernel, so it keeps the console image's files.
if [ "$DESKTOP" = 0 ]; then
    cp -L "$ROOT/boot/initrd.img-$KVER" /out/initrd.img
    cp "$ROOT/boot/config-$KVER" /out/config-debian-16k
    case "$VMLINUZ_FILE" in
        *"gzip compressed"*) zcat "$VMLINUZ" > /out/Image ;;
        *) cp "$VMLINUZ" /out/Image ;;
    esac
    IMAGE_FILE=$(file -b /out/Image)
else
    IMAGE_FILE=$VMLINUZ_FILE
fi

# Copy then rename, so an image that is in use is never changed half way
cp "$IMG" "/out/$NAME.img.tmp"
mv "/out/$NAME.img.tmp" "/out/$NAME.img"
echo "$PARTUUID" > "/out/$NAME.partuuid"

{
    echo "built=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "mirror=$MIRROR"
    echo "suite=$DEBIAN_SUITE"
    [ "$DESKTOP" = 1 ] && echo "variant=A (labwc, foot, renderer chosen at session start: gles2 with virgl, else pixman)"
    echo "kernel_version=$KVER"
    echo "vmlinuz_file=$VMLINUZ_FILE"
    echo "image_file=$IMAGE_FILE"
    echo "rootfs_used_mb=$(du -sxm "$ROOT" | cut -f1)"
    echo "partuuid=$PARTUUID"
    # Read back from the rootfs: tools/linux/guest_user.py and package-image.sh take the user from here
    echo "guest_user=$(chroot "$ROOT" id -nu 1000)"
    echo "guest_host=$(cat "$ROOT/etc/hostname")"
    echo "image_sha256=$(sha256sum /out/$NAME.img | cut -d' ' -f1)"
    echo "[extlinux.conf]"
    cat "$ROOT/boot/extlinux/extlinux.conf"
    echo "[kernel config]"
    grep -E 'CONFIG_ARM64_(4K|16K|64K)_PAGES|CONFIG_ARM64_VA_BITS|CONFIG_ARM64_PA_BITS' "$ROOT/boot/config-$KVER"
    echo "[packages]"
    chroot "$ROOT" dpkg-query -W
} > "/out/$NAME.manifest"
head -14 "/out/$NAME.manifest"
