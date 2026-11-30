/* SPDX-License-Identifier: GPL-2.0-or-later */
/* GET /.tux/insights: the JSON page Tuxedo Insights reads in the guest (docs/insights.md). */
#ifndef HV_INSIGHTS_H
#define HV_INSIGHTS_H
#include <stdint.h>
#include "disk.h"
#include "vcodec.h"

/* What the engine (vm.c) gives the page. Any part may be absent. */
typedef struct {
    int gpu_accel;
    char renderer[96];
    uint64_t gpu_frames, gpu_requests, gpu_errors, gpu_fences, gpu_busy_ms, gpu_longest_ms, shader_hits, shader_misses;
    const HvDisk *disk;
} HvInsightsDevs;

void hv_vm_insights_devs(HvInsightsDevs *d);
/* Set by the host that links the codecs (vcodec.m); NULL: no video part. */
extern void (*hv_insights_video)(HvVcodecWork *w, HvVcodecStats *s);

/* A malloc'd JSON object; detail asks for the detailed engine counters for HV_INSIGHTS_DETAIL_SECS. */
char *hv_insights_json(int detail);
#define HV_INSIGHTS_DETAIL_SECS 120
/* Ends a detail lease that ran out. The stall watch calls it each second. */
void hv_insights_second(void);
#endif
