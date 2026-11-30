#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Screenshots of every tab and Task Manager page in light and dark colours, from the replay data.
#   screenshots.sh BINARY OUTDIR [SECONDS] [SCHEMES] [ONLY]
set -u
BIN=${1:?binary}
OUT=${2:?output directory}
AFTER=${3:-8}
SCHEMES=${4:-"light dark"}
ONLY=${5:-}
HERE=$(cd "$(dirname "$0")" && pwd)
export QT_QPA_PLATFORM=offscreen QT_QUICK_BACKEND=software
export TUX_INSIGHTS_ROOT=$HERE/replay TUX_INSIGHTS_HOST=$HERE/replay-host TUX_INSIGHTS_INTERVAL_MS=${TUX_INSIGHTS_INTERVAL_MS:-100}
mkdir -p "$OUT"
CFG=$(mktemp -d)
trap 'rm -rf "$CFG"' EXIT

shot() { # name args...
    name=$1
    shift
    [ -n "$ONLY" ] && [ "$ONLY" != "$name" ] && return
    "$BIN" --screenshot "$OUT/$scheme-$name.png" --scheme "$scheme" --after "$AFTER" "$@" 2>&1 |
        grep -v -i 'locale\|more information\|TabButton.qml' || true
}

for scheme in $SCHEMES; do
    # The Plasma style reads its colours from kdeglobals, so the Breeze scheme goes there
    case $scheme in dark) file=BreezeDark ;; *) file=BreezeLight ;; esac
    cp "/usr/share/color-schemes/$file.colors" "$CFG/kdeglobals"
    export XDG_CONFIG_HOME=$CFG
    shot task-manager-cpu --tab 0 --resource cpu
    shot task-manager-cpu-logical --tab 0 --resource cpu --logical
    (export TUX_INSIGHTS_HOST=/nonexistent; shot task-manager-cpu-no-host --tab 0 --resource cpu)
    shot task-manager-memory --tab 0 --resource memory
    shot task-manager-disk --tab 0 --resource disk
    shot task-manager-network --tab 0 --resource network
    shot task-manager-gpu --tab 0 --resource gpu
    shot task-manager-video-decode --tab 0 --resource vdec
    shot task-manager-video-encode --tab 0 --resource venc
    shot task-manager-processes --tab 0 --page processes
    shot task-manager-details --tab 0 --page details
    shot engine --tab 1
    shot engine-detailed --tab 1 --detail
    shot host --tab 2
    shot kernel --tab 3
    shot raw --tab 4
done
