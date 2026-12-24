#!/bin/zsh
# SPDX-License-Identifier: GPL-2.0-or-later
# Builds Tuxedo for iOS and writes ~/Desktop/Tuxedo.ipa (or ~/Desktop/Tuxedo.tipa with --trollstore).
# Unsigned build, then signed ad hoc inside out with the entitlements file named by the
# TUX_ENTITLEMENTS environment variable (default Tuxedo/Tuxedo.entitlements), as Husk's
# package_ipa.sh does: the sideloader (SideStore, AltStore, Impactor) re-signs it
# with the user's own certificate and keeps the entitlements it can.
# TUX_VKPROBE=1 makes ~/Desktop/Tuxedo-vkprobe.ipa instead: the same app with the Vulkan probe inside (tools/gfx/venus/README.md),
# from the frameworks in TUX_VKPROBE_DIR (default: this checkout's build/gfx-vk).
# TUX_VULKAN=1 makes ~/Desktop/Tuxedo-vulkan.ipa: the app with Vulkan for the guest, off until its switch in Settings > Engine is on.
# It needs build-venus.sh ios and build-vkprobe.sh ios (tools/gfx/venus/README.md).
# --trollstore strips the entitlements TrollStore bans under PPL/TXM.
set -e
IOS="$(cd "$(dirname "$0")/.." && pwd)"
TROLLSTORE=false
[ "$1" = "--trollstore" ] && TROLLSTORE=true
OUT="$HOME/Desktop/Tuxedo.ipa"
[ "$TROLLSTORE" = true ] && OUT="$HOME/Desktop/Tuxedo.tipa"
[ -d "$IOS/deps/StikJIT.xcframework" ] || "$IOS/scripts/fetch_deps.sh"
cd "$IOS"
xcodegen generate >/dev/null
. "$IOS/scripts/gfx_env.sh" # graphics acceleration when the libraries are built, else none
DD="$IOS/build/DerivedData"
PROBE=()
PROBE_FILES=()
if [ -n "$TUX_VKPROBE" ]; then
    DD="$IOS/build/DerivedData-vkprobe" # apart: a normal package must not find the probe's frameworks
    OUT="${OUT:r}-vkprobe.${OUT:e}"
    PROBE=(TUX_VKPROBE=1 TUX_VKPROBE_DIR="${${TUX_VKPROBE_DIR:-$IOS/../build/gfx-vk}:A}")
    PROBE_FILES=(Frameworks/{VkProbe.framework/VkProbe,MoltenVK.framework/MoltenVK,KosmicKrisp.framework/KosmicKrisp})
fi
if [ -n "$TUX_VULKAN" ]; then
    DD="$DD-vulkan"
    OUT="${OUT:r}-vulkan.${OUT:e}"
    GFX_ROOT="${${TUX_VKPROBE_DIR:-$IOS/../build/gfx-vk}:A}" TUX_GFX=1
    PROBE+=(TUX_VULKAN=1 TUX_VKPROBE_DIR="$GFX_ROOT")
    PROBE_FILES+=(Frameworks/KosmicKrisp.framework/KosmicKrisp)
fi
mkdir -p "$IOS/build"
xcodebuild -project Tuxedo.xcodeproj -scheme Tuxedo -configuration Release -skipPackagePluginValidation -destination 'generic/platform=iOS' \
    -derivedDataPath "$DD" CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY="" TUX_GFX_DIR="$GFX_ROOT" TUX_GFX="$TUX_GFX" "${PROBE[@]}" build > "$DD.buildlog" 2>&1 || {
    # Never package what an older build left behind.
    grep -E "error:|BUILD" "$DD.buildlog" | sort -u
    echo "==> the build failed; nothing packaged" >&2
    exit 1
}
grep -E "BUILD" "$DD.buildlog" || true
APP="$DD/Build/Products/Release-iphoneos/Tuxedo.app"
rc=0
for f in "$APP/Tuxedo" "$APP/tux-jit.js" "$APP/PlugIns/TuxJITHelper.appex/TuxJITHelper" \
         "$APP/Frameworks/StikJIT.framework/StikJIT" "$APP/Frameworks/StikJIT.framework/Info.plist" "$APP/"${^PROBE_FILES}; do
    if [ -f "$f" ]; then printf "  ok       %s\n" "${f#$APP/}"; else echo "  MISSING  ${f#$APP/}" >&2; rc=1; fi
done
[ $rc -eq 0 ] || { echo "==> bundle is not installable; refusing to package" >&2; exit 1; }

STAGE="$(mktemp -d "$DD/stage.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/Payload"
cp -R "$APP" "$STAGE/Payload/"
ENT="$STAGE/entitlements.plist"
# TUX_ENTITLEMENTS picks another file, as for xcodebuild (Tuxedo/Tuxedo.personal.entitlements for a free team, Tuxedo/Tuxedo.developer.entitlements for a paid one).
cp "$IOS/${TUX_ENTITLEMENTS:-Tuxedo/Tuxedo.entitlements}" "$ENT"
BANNED_KEYS=("com.apple.private.cs.debugger" "dynamic-codesigning" "com.apple.private.skip-library-validation")
if [ "$TROLLSTORE" = true ]; then for k in "${BANNED_KEYS[@]}"; do plutil -remove "$k" "$ENT" 2>/dev/null || true; done; fi
SAPP="$STAGE/Payload/Tuxedo.app"
plutil -insert TuxBuildCommit -string "$(git -C "$IOS/.." rev-parse --short=12 HEAD 2>/dev/null || echo unknown)" "$SAPP/Info.plist"
plutil -insert TuxBuildDate -string "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$SAPP/Info.plist"
sign() { codesign --force --sign - --timestamp=none "$@"; }
for fw in "$SAPP"/Frameworks/*.framework; do [ -d "$fw" ] && sign "$fw"; done
for ex in "$SAPP"/PlugIns/*.appex; do [ -d "$ex" ] && sign "$ex"; done
sign --entitlements "$ENT" "$SAPP"
EMBEDDED=$(codesign -d --entitlements - "$SAPP" 2>&1 || true)
# Every key the entitlements file asks for must be in the signature.
for k in $(plutil -convert json -o - "$ENT" | python3 -I -c 'import json, sys; print(" ".join(json.load(sys.stdin)))'); do
    grep -q "$k" <<< "$EMBEDDED" || { echo "==> $k did not embed; refusing to package" >&2; exit 1; }
done
( cd "$STAGE" && zip -qry "$STAGE/package.tmp" Payload )
mv -f "$STAGE/package.tmp" "$OUT" # atomic: a half-written IPA never sits where the good one was
echo "==> $OUT ($(du -h "$OUT" | cut -f1))"
