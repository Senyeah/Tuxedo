/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "hoststat.h"
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdio.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

/* libproc.h is not in the iOS SDK; the call is in libSystem on both systems */
extern int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);

static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static thread_act_t threads[HV_HOSTSTAT_CPUS];
static uint64_t gone_ms[HV_HOSTSTAT_CPUS]; /* the time of earlier threads of the slot: a restart makes new ones */
static int ncpu;
static unsigned cpu_qos[HV_HOSTSTAT_CPUS];
void (*hv_hoststat_each_second)(void);
static uint64_t start_ns;
static _Atomic uint64_t stalls, stall_ms, stall_max_ms, mem_warnings;
static _Atomic int thermal = -1, low_power = -1;
static pthread_once_t watch_once = PTHREAD_ONCE_INIT;

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }

static uint64_t thread_ms(thread_act_t t) {
    thread_basic_info_data_t ti;
    mach_msg_type_number_t n = THREAD_BASIC_INFO_COUNT;
    if (!t || thread_info(t, THREAD_BASIC_INFO, (thread_info_t)&ti, &n) != KERN_SUCCESS) return 0;
    return (uint64_t)(ti.user_time.seconds + ti.system_time.seconds) * 1000 +
           (uint64_t)(ti.user_time.microseconds + ti.system_time.microseconds) / 1000;
}

/* Sleeps 20 ms at the class of the guest CPUs. A late end means the system did not run the app. */
static void *watch(void *unused) {
    (void)unused;
    pthread_setname_np("tux-hoststat");
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    for (unsigned tick = 1;; tick++) {
        if (tick % 50 == 0 && hv_hoststat_each_second) hv_hoststat_each_second();
        uint64_t t0 = now_ns();
        usleep(20000);
        uint64_t late = (now_ns() - t0) / 1000000;
        late = late > 20 ? late - 20 : 0;
        if (late < HV_HOSTSTAT_STALL_MS) continue;
        atomic_fetch_add(&stalls, 1);
        atomic_fetch_add(&stall_ms, late);
        if (late > atomic_load(&stall_max_ms)) atomic_store(&stall_max_ms, late);
    }
    return NULL;
}

static void start_watch(void) {
    start_ns = now_ns();
    pthread_t t;
    if (pthread_create(&t, NULL, watch, NULL) == 0) pthread_detach(t);
}

void hv_hoststat_cpu(unsigned index) {
    pthread_once(&watch_once, start_watch);
    if (index >= HV_HOSTSTAT_CPUS) return;
    pthread_mutex_lock(&mu);
    gone_ms[index] += thread_ms(threads[index]);
    threads[index] = pthread_mach_thread_np(pthread_self());
    qos_class_t q = QOS_CLASS_UNSPECIFIED;
    pthread_get_qos_class_np(pthread_self(), &q, NULL);
    cpu_qos[index] = (unsigned)q;
    if ((int)index >= ncpu) ncpu = (int)index + 1;
    pthread_mutex_unlock(&mu);
}

void hv_hoststat_set_env(int t, int lp, uint64_t warnings) {
    atomic_store(&thermal, t);
    atomic_store(&low_power, lp);
    atomic_store(&mem_warnings, warnings);
}

void hv_hoststat_read(HvHostStat *out) {
    *out = (HvHostStat){0};
    out->uptime_ms = start_ns ? (now_ns() - start_ns) / 1000000 : 0;
    struct rusage_info_v6 ri;
    if (proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&ri) == 0) {
        mach_timebase_info_data_t tb;
        mach_timebase_info(&tb); /* the times are in mach units */
        out->cpu_ms = (ri.ri_user_time + ri.ri_system_time) * tb.numer / tb.denom / 1000000;
        out->pcore_ms = (ri.ri_user_ptime + ri.ri_system_ptime) * tb.numer / tb.denom / 1000000;
    }
    pthread_mutex_lock(&mu);
    out->ncpu = ncpu;
    for (int i = 0; i < ncpu; i++) out->vcpu_ms[i] = gone_ms[i] + thread_ms(threads[i]);
    pthread_mutex_unlock(&mu);
    out->stalls = atomic_load(&stalls), out->stall_ms = atomic_load(&stall_ms), out->stall_max_ms = atomic_load(&stall_max_ms);
    out->thermal = atomic_load(&thermal), out->low_power = atomic_load(&low_power);
    out->mem_warnings = atomic_load(&mem_warnings);
}

int hv_hoststat_text(char *buf, size_t size, uint64_t jit_flushes) {
    HvHostStat s;
    hv_hoststat_read(&s);
    int n = snprintf(buf, size, "uptime_ms %llu\ncpu_ms %llu\npcore_ms %llu\nvcpu_ms", (unsigned long long)s.uptime_ms,
                     (unsigned long long)s.cpu_ms, (unsigned long long)s.pcore_ms);
    for (int i = 0; i < s.ncpu && n < (int)size; i++) n += snprintf(buf + n, size - (size_t)n, " %llu", (unsigned long long)s.vcpu_ms[i]);
    if (n < (int)size)
        n += snprintf(buf + n, size - (size_t)n, "\nstalls %llu\nstall_ms %llu\nstall_max_ms %llu\nthermal %d\nlow_power %d\nmem_warnings %llu\njit_flushes %llu\n",
                      (unsigned long long)s.stalls, (unsigned long long)s.stall_ms, (unsigned long long)s.stall_max_ms, s.thermal,
                      s.low_power, (unsigned long long)s.mem_warnings, (unsigned long long)jit_flushes);
    return n < (int)size ? n : (int)size - 1;
}

unsigned hv_hoststat_cpu_qos(unsigned index) {
    pthread_mutex_lock(&mu);
    unsigned q = index < HV_HOSTSTAT_CPUS ? cpu_qos[index] : 0;
    pthread_mutex_unlock(&mu);
    return q;
}
