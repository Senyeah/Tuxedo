/* SPDX-License-Identifier: GPL-2.0-or-later */
/* What the host does to the machine's speed: CPU time by core type, the time of each guest CPU thread, and stalls.
   The app logs it each second, and the guest reads it at GET /.tux/host. All counters only rise. */
#ifndef HV_HOSTSTAT_H
#define HV_HOSTSTAT_H
#include <stddef.h>
#include <stdint.h>

#define HV_HOSTSTAT_CPUS 16
#define HV_HOSTSTAT_STALL_MS 50 /* a 20 ms sleep that ends this late is a stall */

typedef struct {
    uint64_t uptime_ms;   /* since the first guest CPU thread */
    uint64_t cpu_ms;      /* the process, all threads */
    uint64_t pcore_ms;    /* of cpu_ms, the part on performance cores; 0 where the system does not say */
    uint64_t vcpu_ms[HV_HOSTSTAT_CPUS];
    int ncpu;
    uint64_t stalls, stall_ms, stall_max_ms;
    /* from the app (hv_hoststat_set_env); -1 is unknown */
    int thermal, low_power;
    uint64_t mem_warnings;
} HvHostStat;

/* The calling thread runs guest CPU `index`. The first call starts the stall watch. */
void hv_hoststat_cpu(unsigned index);
void hv_hoststat_set_env(int thermal, int low_power, uint64_t mem_warnings);
/* The class (qos_class_t) the thread of guest CPU `index` runs at. */
unsigned hv_hoststat_cpu_qos(unsigned index);
/* Called about once a second from the stall watch. */
extern void (*hv_hoststat_each_second)(void);
void hv_hoststat_read(HvHostStat *out);
/* "key value" lines for the guest. Returns the length. */
int hv_hoststat_text(char *buf, size_t size, uint64_t jit_flushes);
#endif
