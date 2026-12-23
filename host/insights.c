/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "insights.h"
#include "hoststat.h"
#include "vm.h"
#include "vcodec.h"
#include "../core/machine.h"
#include "../devices/virt.h"
#include <TargetConditionals.h>
#include <mach/mach.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>
#if TARGET_OS_IPHONE
#include <os/proc.h>
#endif

#include "dns_proxy.h"
#include "net_slirp.h"

void (*hv_insights_video)(HvVcodecWork *w, HvVcodecStats *s);

typedef struct { char *p; size_t n, cap; int bad; } Buf;

static void put(Buf *b, const char *fmt, ...) __attribute__((format(printf, 2, 3)));
static void put(Buf *b, const char *fmt, ...) {
    if (b->bad) return;
    for (;;) {
        va_list ap;
        va_start(ap, fmt);
        int k = vsnprintf(b->p + b->n, b->cap - b->n, fmt, ap);
        va_end(ap);
        if (k < 0) { b->bad = 1; return; }
        if ((size_t)k < b->cap - b->n) { b->n += (size_t)k; return; }
        size_t cap = (b->cap + (size_t)k + 1) * 2;
        char *q = realloc(b->p, cap);
        if (!q) { b->bad = 1; return; }
        b->p = q, b->cap = cap;
    }
}

static void put_str(Buf *b, const char *s) {
    put(b, "\"");
    for (const unsigned char *c = (const unsigned char *)s; *c; c++) {
        if (*c == '"' || *c == '\\') put(b, "\\%c", *c);
        else if (*c < 0x20) put(b, "\\u%04x", *c);
        else put(b, "%c", *c);
    }
    put(b, "\"");
}

static uint64_t u(uint64_t v) { return v; }
#define TICKS_MS(t) (u(t) / 24000) /* the host counter runs at 24 MHz */

static const char *qos_name(qos_class_t q) {
    switch (q) {
    case QOS_CLASS_USER_INTERACTIVE: return "ui";
    case QOS_CLASS_USER_INITIATED: return "init";
    case QOS_CLASS_DEFAULT: return "default";
    case QOS_CLASS_UTILITY: return "utility";
    case QOS_CLASS_BACKGROUND: return "background";
    default: return "unspecified";
    }
}

/* The base priority each class gives a thread. A thread's pthread_t can be freed while it is read, its priority cannot. */
static qos_class_t qos_of_priority(int pri) {
    if (pri >= 47) return QOS_CLASS_USER_INTERACTIVE;
    if (pri >= 37) return QOS_CLASS_USER_INITIATED;
    if (pri >= 31) return QOS_CLASS_DEFAULT;
    if (pri >= 20) return QOS_CLASS_UTILITY;
    if (pri > 0) return QOS_CLASS_BACKGROUND;
    return QOS_CLASS_UNSPECIFIED;
}

static const char *run_state(int s) {
    switch (s) {
    case TH_STATE_RUNNING: return "running";
    case TH_STATE_STOPPED: return "stopped";
    case TH_STATE_WAITING: return "waiting";
    case TH_STATE_UNINTERRUPTIBLE: return "uninterruptible";
    case TH_STATE_HALTED: return "halted";
    default: return "unknown";
    }
}

static int sysctl_int(const char *name) {
    int v = 0;
    size_t n = sizeof v;
    return sysctlbyname(name, &v, &n, NULL, 0) == 0 ? v : -1;
}

static void sysctl_str(const char *name, char *out, size_t size) {
    size_t n = size;
    if (sysctlbyname(name, out, &n, NULL, 0) != 0) out[0] = 0;
    out[size - 1] = 0;
}

/* ---- detailed counters: a lease the guest renews ---- */

static pthread_mutex_t detail_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t detail_until;  /* CLOCK_UPTIME_RAW ns; 0: off */
static int detail_saved = -1;  /* stats_interval before the lease */

static uint64_t now_ns(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }

static int detail_update(int ask) {
    HvMachine *m = hv_vm_machine();
    pthread_mutex_lock(&detail_mu);
    uint64_t now = now_ns();
    if (ask) {
        if (!detail_until) detail_saved = m->stats_interval;
        else if (!m->stats_interval) detail_saved = 0; /* a new machine since the lease began */
        if (!m->stats_interval) m->stats_interval = 1 << 28; /* counts, and never prints */
        detail_until = now + (uint64_t)HV_INSIGHTS_DETAIL_SECS * 1000000000ull;
    } else if (detail_until && now >= detail_until) {
        m->stats_interval = detail_saved;
        detail_until = 0;
    }
    int on = m->stats_interval != 0;
    pthread_mutex_unlock(&detail_mu);
    return on;
}

void hv_insights_second(void) { detail_update(0); }

/* ---- parts of the page ---- */

static void host_threads(Buf *b) {
    thread_act_array_t list;
    mach_msg_type_number_t n = 0;
    put(b, "\"threads\":[");
    if (task_threads(mach_task_self(), &list, &n) != KERN_SUCCESS) {
        put(b, "]");
        return;
    }
    int first = 1;
    for (mach_msg_type_number_t i = 0; i < n; i++) {
        thread_basic_info_data_t bi;
        mach_msg_type_number_t bn = THREAD_BASIC_INFO_COUNT;
        thread_identifier_info_data_t ii;
        mach_msg_type_number_t in = THREAD_IDENTIFIER_INFO_COUNT;
        thread_extended_info_data_t ei;
        mach_msg_type_number_t en = THREAD_EXTENDED_INFO_COUNT;
        if (thread_info(list[i], THREAD_BASIC_INFO, (thread_info_t)&bi, &bn) == KERN_SUCCESS &&
            thread_info(list[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&ii, &in) == KERN_SUCCESS) {
            int ext = thread_info(list[i], THREAD_EXTENDED_INFO, (thread_info_t)&ei, &en) == KERN_SUCCESS;
            qos_class_t q = ext ? qos_of_priority(ei.pth_priority) : QOS_CLASS_UNSPECIFIED;
            uint64_t ms = (uint64_t)(bi.user_time.seconds + bi.system_time.seconds) * 1000 +
                          (uint64_t)(bi.user_time.microseconds + bi.system_time.microseconds) / 1000;
            put(b, "%s{\"tid\":%llu,\"name\":", first ? "" : ",", (unsigned long long)ii.thread_id);
            put_str(b, ext && ei.pth_name[0] ? ei.pth_name : "");
            put(b, ",\"cpu_ms\":%llu,\"state\":\"%s\",\"qos\":\"%s\",\"pri\":%d}", (unsigned long long)ms, run_state(bi.run_state),
                qos_name(q), ext ? ei.pth_curpri : bi.cpu_usage);
            first = 0;
        }
        mach_port_deallocate(mach_task_self(), list[i]);
    }
    vm_deallocate(mach_task_self(), (vm_address_t)list, n * sizeof list[0]);
    put(b, "]");
}

static void host_part(Buf *b, const HvHostStat *s) {
    char model[64], os[32];
#if TARGET_OS_IPHONE
    sysctl_str("hw.machine", model, sizeof model);
#else
    sysctl_str("hw.model", model, sizeof model);
#endif
    sysctl_str("kern.osproductversion", os, sizeof os);
    put(b, "\"host\":{\"model\":");
    put_str(b, model);
    put(b, ",\"os\":");
    put_str(b, os);
    int p = sysctl_int("hw.perflevel0.logicalcpu"), e = sysctl_int("hw.perflevel1.logicalcpu");
    if (p > 0) put(b, ",\"pcores\":%d,\"ecores\":%d", p, e > 0 ? e : 0);
    put(b, ",\"thermal\":%d,\"low_power\":%d,\"mem_warnings\":%llu,\"cpu_ms\":%llu,\"pcore_ms\":%llu,"
           "\"stalls\":%llu,\"stall_ms\":%llu,\"stall_max_ms\":%llu",
        s->thermal, s->low_power, u(s->mem_warnings), u(s->cpu_ms), u(s->pcore_ms), u(s->stalls), u(s->stall_ms), u(s->stall_max_ms));
    task_vm_info_data_t vi;
    mach_msg_type_number_t vn = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vn) == KERN_SUCCESS)
        put(b, ",\"footprint_mb\":%llu", u(vi.phys_footprint) >> 20);
#if TARGET_OS_IPHONE
    put(b, ",\"avail_mb\":%llu", u(os_proc_available_memory()) >> 20);
#else
    put(b, ",\"avail_mb\":-1");
#endif
    put(b, ",");
    host_threads(b);
    put(b, "}");
}

static const char *cpu_state(HvMachine *m, int i) {
    HvCpu *c = __atomic_load_n(&m->cpus[i], __ATOMIC_RELAXED);
    HvPerCpu *p = &m->percpu[i];
    if (!c) return "off";
    if (atomic_load(&c->halted)) return "halted";
    if (c->off) return "off";
    if (__atomic_load_n(&p->in_wfi, __ATOMIC_RELAXED)) return "idle";
    if (!__atomic_load_n(&p->active, __ATOMIC_RELAXED)) return "parked";
    switch (__atomic_load_n(&p->phase, __ATOMIC_RELAXED)) {
    case HV_PHASE_TRANSLATE: return "translate";
    case HV_PHASE_HELPER: return "helper";
    case HV_PHASE_SYNC: return "sync";
    case HV_PHASE_FLUSH: return "flush";
    default: return "guest";
    }
}

static void vcpu_part(Buf *b, HvMachine *m, const HvHostStat *s) {
    put(b, "\"vcpus\":[");
    for (int i = 0; i < m->ncpus; i++) {
        HvPerCpu *p = &m->percpu[i];
        HvCpu *c = __atomic_load_n(&m->cpus[i], __ATOMIC_RELAXED);
        int big = m->ncpus <= HV_VIRT_BIG_CPUS || hv_virt_cpu_is_big((unsigned)i);
        put(b, "%s{\"i\":%d,\"kind\":\"%s\",\"capacity\":%d,\"qos\":\"%s\",\"state\":\"%s\",\"el\":%u,\"host_ms\":%llu,\"wfi\":%llu,\"wfi_ms\":%llu}",
            i ? "," : "", i, big ? "big" : "small", big ? 1024 : HV_VIRT_SMALL_CAPACITY,
            qos_name((qos_class_t)hv_hoststat_cpu_qos((unsigned)i)), cpu_state(m, i), c ? c->el : 0,
            u(i < s->ncpu ? s->vcpu_ms[i] : 0), u(p->wfi), TICKS_MS(p->wfi_ticks));
    }
    put(b, "]");
}

static void engine_part(Buf *b, HvMachine *m, int detail) {
    hv_stats_fold(m);
    const HvStats *t = &m->stats;
    put(b, "\"engine\":{\"jit_used_kb\":%llu,\"jit_cap_kb\":%llu,\"blocks_live\":%d,\"blocks_max\":%u,\"blocks_run\":%llu,"
           "\"translations\":%llu,\"flush_smc\":%llu,\"flush_ic\":%llu,\"flush_full\":%llu,\"ijc_resets\":%llu,\"chained\":%llu,"
           "\"exceptions\":%llu,\"interrupts\":%llu,\"tlb_flushes\":%llu,\"wfi\":%llu",
        u(m->jit.used) * 4 / 1024, u(m->jit.capacity) * 4 / 1024, m->nblocks, m->max_blocks, u(t->blocks), u(t->translations),
        u(t->flush_smc), u(t->flush_ic), u(t->flush_full), u(t->ijc_resets), u(t->chained), u(t->exceptions), u(t->interrupts),
        u(t->tlb_flushes), u(t->wfi));
    if (detail)
        put(b, ",\"translate_ms\":%llu,\"translated_insns\":%llu,\"host_words\":%llu,\"tr_waits\":%llu,\"tr_wait_ms\":%llu,"
               "\"dev_waits\":%llu,\"dev_wait_ms\":%llu,\"syncs\":%llu,\"sync_ms\":%llu,"
               "\"dispatch\":{\"chain\":%llu,\"kick\":%llu,\"exception\":%llu,\"irq\":%llu,\"cached\":%llu,\"miss\":%llu}",
            TICKS_MS(t->translate_ticks), u(t->translated_insns), u(t->translated_words), u(t->tr_waits), TICKS_MS(t->tr_wait_ticks),
            u(t->dev_waits), TICKS_MS(t->dev_wait_ticks), u(t->syncs), TICKS_MS(t->sync_ticks), u(t->why[0]), u(t->why[1]),
            u(t->why[2]), u(t->why[3]), u(t->why[4]), u(t->why[5]));
    put(b, "}");
}

static void devices_part(Buf *b) {
    if (hv_insights_video) {
        HvVcodecWork w;
        HvVcodecStats s;
        hv_insights_video(&w, &s);
        put(b, ",\"video\":{\"contexts\":%d,\"dec_sessions\":%lld,\"enc_sessions\":%lld,\"dec_frames\":%llu,\"enc_frames\":%llu,"
               "\"dec_ms\":%llu,\"enc_ms\":%llu,\"dec_bytes\":%llu,\"enc_bytes\":%llu,\"messages\":%llu,\"errors\":%llu}",
            s.open, (long long)w.dec_sessions, (long long)w.enc_sessions, u(w.dec_frames), u(w.enc_frames), u(w.dec_ns) / 1000000,
            u(w.enc_ns) / 1000000, u(w.dec_bytes), u(w.enc_bytes), u(s.messages), u(s.protocol_errors));
    }
    HvInsightsDevs d = {0};
    hv_vm_insights_devs(&d);
    put(b, ",\"gpu\":{\"accel\":%s,\"frames\":%llu", d.gpu_accel ? "true" : "false", u(d.gpu_frames));
    if (d.gpu_accel) {
        put(b, ",\"renderer\":");
        put_str(b, d.renderer);
        put(b, ",\"requests\":%llu,\"busy_ms\":%llu,\"longest_ms\":%llu,\"errors\":%llu,\"fences\":%llu,\"shader_hits\":%llu,\"shader_misses\":%llu",
            u(d.gpu_requests), u(d.gpu_busy_ms), u(d.gpu_longest_ms), u(d.gpu_errors), u(d.gpu_fences), u(d.shader_hits), u(d.shader_misses));
    }
    put(b, "}");
    if (d.disk) {
        const HvDisk *k = d.disk;
        put(b, ",\"disk\":{\"reads\":%llu,\"writes\":%llu,\"read_bytes\":%llu,\"write_bytes\":%llu,\"read_ms\":%llu,\"write_ms\":%llu,\"flushes\":%llu}",
            u(__atomic_load_n(&k->reads, __ATOMIC_RELAXED)), u(__atomic_load_n(&k->writes, __ATOMIC_RELAXED)),
            u(__atomic_load_n(&k->read_bytes, __ATOMIC_RELAXED)), u(__atomic_load_n(&k->write_bytes, __ATOMIC_RELAXED)),
            u(__atomic_load_n(&k->read_ns, __ATOMIC_RELAXED)) / 1000000, u(__atomic_load_n(&k->write_ns, __ATOMIC_RELAXED)) / 1000000,
            u(__atomic_load_n(&k->flushes, __ATOMIC_RELAXED)));
    }
    uint64_t ans = 0, back = 0, lost = 0;
    hv_dns_proxy_stats(&ans, &back, &lost);
    put(b, ",\"net\":{\"tx_frames\":%llu,\"rx_frames\":%llu,\"dns_answered\":%llu,\"dns_unanswered\":%llu}",
        u(hv_net_tx_frames), u(hv_net_rx_frames), u(ans), u(lost));
}

char *hv_insights_json(int detail) {
    HvMachine *m = hv_vm_machine();
    int on = detail_update(detail);
    HvHostStat s;
    hv_hoststat_read(&s);
    Buf b = {0};
    put(&b, "{\"v\":1,\"uptime_ms\":%llu,\"detail\":%s,", u(s.uptime_ms), on ? "true" : "false");
    host_part(&b, &s);
    put(&b, ",");
    vcpu_part(&b, m, &s);
    put(&b, ",");
    engine_part(&b, m, on);
    devices_part(&b);
    put(&b, "}\n");
    if (b.bad) {
        free(b.p);
        return NULL;
    }
    return b.p;
}
