#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-or-later
# Copies /proc and /sys of this machine, once a second, while some load runs. Run inside an arm64 container:
#   capture.sh OUT [COUNT]
# tests/augment.py then makes the result a 6 CPU Tuxedo machine.
OUT=${1:?output directory}
N=${2:-6}
rm -rf "${OUT:?}"/*

sh -c 'i=0; while :; do i=$((i+1)); done' &
L1=$!
sh -c 'i=0; while :; do i=$((i+1)); done' &
L2=$!
dd if=/dev/zero of=/tmp/ins-load bs=1M count=400 oflag=dsync 2>/dev/null &
L3=$!
trap 'kill $L1 $L2 $L3 2>/dev/null; rm -f /tmp/ins-load' EXIT

n=0
while [ "$n" -lt "$N" ]; do
    d=$OUT/$n
    mkdir -p "$d/proc/net" "$d/proc/pressure" "$d/proc/sys/fs" "$d/proc/sys/kernel" "$d/sys/devices/system/cpu"
    for f in stat meminfo diskstats loadavg uptime interrupts softirqs schedstat version; do
        cat /proc/$f > "$d/proc/$f" 2>/dev/null
    done
    cat /proc/net/dev > "$d/proc/net/dev"
    for f in cpu io memory; do cat /proc/pressure/$f > "$d/proc/pressure/$f" 2>/dev/null; done
    cat /proc/sys/fs/file-nr > "$d/proc/sys/fs/file-nr"
    cat /proc/sys/kernel/osrelease > "$d/proc/sys/kernel/osrelease"
    for f in online possible present; do cat /sys/devices/system/cpu/$f > "$d/sys/devices/system/cpu/$f"; done
    for c in /sys/devices/system/cpu/cpu[0-9]*; do
        cn=${c##*/}
        mkdir -p "$d/sys/devices/system/cpu/$cn/topology"
        for f in online cpu_capacity; do
            [ -r "$c/$f" ] && cat "$c/$f" > "$d/sys/devices/system/cpu/$cn/$f"
        done
        for f in core_id cluster_id physical_package_id cluster_cpus_list; do
            [ -r "$c/topology/$f" ] && cat "$c/topology/$f" > "$d/sys/devices/system/cpu/$cn/topology/$f"
        done
    done
    for p in /proc/[0-9]*; do
        pid=${p#/proc/}
        for t in "$p"/task/*; do
            tid=${t##*/}
            td=$d/proc/$pid/task/$tid
            mkdir -p "$td"
            cat "$t/stat" > "$td/stat" 2>/dev/null || { rm -rf "$td"; continue; }
            grep -E '^(Name|Tgid|Uid|voluntary_ctxt_switches|nonvoluntary_ctxt_switches|Cpus_allowed_list|VmRSS):' "$t/status" > "$td/status" 2>/dev/null
            cat "$t/wchan" > "$td/wchan" 2>/dev/null
        done
    done
    n=$((n + 1))
    sleep 1
done
