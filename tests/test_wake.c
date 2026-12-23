/* SPDX-License-Identifier: GPL-2.0-or-later */
/* No wake-up is lost with long WFI sleeps: SGIs between two sleeping CPUs, SPIs from a host thread, and a CPU's own timer,
   while the machine is paused and resumed at random. A lost one shows as a wait near the longest sleep (1 s). */
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

#include "dispatch.h"
#include "gicv3.h"
#include "machine.h"
#include "timer.h"

#define CODE 0x10000ull
#define DEV 0x20000ull
#define SPI 40
#define SECONDS 8

static HvMachine m;
static HvCpu cpus[4];
static HvGic *gic;
static _Atomic int stop, spi_up;
static _Atomic uint64_t beats[2], fired; /* SGIs taken by CPUs 0 and 1; the timer's interrupts */
static _Atomic uint64_t late_max, spi_max, resumed_at;
static int failures;

static void check(const char *what, int ok) {
    if (!ok) { fprintf(stderr, "FAIL: %s\n", what); failures++; }
}

static void raise_max(_Atomic uint64_t *a, uint64_t v) {
    uint64_t old = atomic_load(a);
    while (v > old && !atomic_compare_exchange_weak(a, &old, v)) ;
}

/* The guest's stores: 0x00, 0x08: an SGI taken; 0x10: the SPI taken; 0x18: the timer taken, its compare value is the data. */
static void dev_write(void *o, uint64_t off, uint64_t v, unsigned size) {
    (void)o, (void)size;
    if (off < 0x10) {
        if (atomic_fetch_add(&beats[off >> 3], 1) % 64 == 0) usleep(arc4random_uniform(4000)); /* the partner is asleep by then */
    }
    else if (off == 0x10) hv_gicv3_set_irq(gic, SPI, 0), atomic_store(&spi_up, 0);
    else {
        uint64_t now = mach_absolute_time(), due = v + cpus[3].cntvoff;
        if (now - atomic_load(&resumed_at) > 24000 * 40) raise_max(&late_max, now - due); /* else the pause made it late */
        atomic_fetch_add(&fired, 1);
    }
}

/* A cheap "random" from the counter, up to about 22 ms. */
static uint64_t dev_read(void *o, uint64_t off, unsigned size) {
    (void)o, (void)off, (void)size;
    static uint32_t s = 1;
    s = s * 1664525u + 1013904223u;
    return s >> 28 ? s >> 21 : s >> 9;
}

static uint64_t tick(HvMachine *mm, HvCpu *cpu) { (void)mm; return hv_timer_update(gic, cpu); }

static const uint32_t prog[] = {
    0xd503207f,             /* 0: wfi */
    0xd538cc00,             /* 1: mrs x0, icc_iar1_el1 */
    0xf110001f | 0,         /* 2: cmp x0, #0x400 (patched below) */
    0x54ffffa2,             /* 3: b.hs 0 */
    0xf100401f,             /* 4: cmp x0, #16 */
    0x540000c2,             /* 5: b.hs 11 */
    0xf9000154,             /* 6: str x20, [x10] */
    0xd518cc20,             /* 7: msr icc_eoir1_el1, x0 */
    0xd518cbac,             /* 8: msr icc_sgi1r_el1, x12 */
    0x17fffff8,             /* 9: b 1 */
    0xd503201f,             /* 10 */
    0xf100801f,             /* 11: cmp x0, #32 */
    0x54000083,             /* 12: b.lo 16 */
    0xf900015f,             /* 13: str xzr, [x10] */
    0xd518cc20,             /* 14: msr icc_eoir1_el1, x0 */
    0x17fffff2,             /* 15: b 1 */
    0xd53be342,             /* 16: mrs x2, cntv_cval_el0 */
    0xf9000142,             /* 17: str x2, [x10] */
    0xf9400143,             /* 18: ldr x3, [x10] */
    0xd53be044,             /* 19: mrs x4, cntvct_el0 */
    0x8b030084,             /* 20: add x4, x4, x3 */
    0xd51be344,             /* 21: msr cntv_cval_el0, x4 */
    0xd518cc20,             /* 22: msr icc_eoir1_el1, x0 */
    0x17ffffea,             /* 23: b 1 */
};

static void *run_cpu(void *arg) { return (void *)(intptr_t)hv_run(arg); }

static void *kicker(void *unused) {
    (void)unused;
    uint32_t quiet = 0;
    while (!atomic_load(&stop)) {
        usleep(1000);
        hv_kicker_step(&m, &quiet);
    }
    return NULL;
}

static void *spis(void *unused) {
    (void)unused;
    while (!atomic_load(&stop)) {
        uint64_t t0 = mach_absolute_time();
        atomic_store(&spi_up, 1);
        hv_gicv3_set_irq(gic, SPI, 1);
        while (atomic_load(&spi_up) && !atomic_load(&stop)) usleep(50);
        if (!atomic_load(&stop) && t0 > atomic_load(&resumed_at)) raise_max(&spi_max, mach_absolute_time() - t0);
        usleep(arc4random_uniform(4) ? arc4random_uniform(300) : arc4random_uniform(12000));
    }
    return NULL;
}

/* A request for a running CPU (a TLBI, changed code) is taken at its next exit, however it falls between the CPU's look at
   its requests and its look at exit_req. No kicker here, so a missed one waits for the next request. */
static void requests(void) {
    static HvMachine mm;
    static HvCpu c;
    static const uint32_t loop[] = {0x91000421, 0x17ffffff}; /* add x1, x1, #1; b . - 4 */
    uint32_t *code = aligned_alloc(16384, 16384);
    if (!code || hv_machine_init(&mm, 4 << 20)) exit(1);
    code[0] = loop[0], code[1] = loop[1];
    hv_machine_add_ram(&mm, CODE, 16384, code, 1);
    hv_cpu_reset_index(&c, &mm, 0);
    c.pc = CODE;
    pthread_t t;
    pthread_create(&t, NULL, run_cpu, &c);
    int missed = 0;
    for (int i = 0; i < 300000 && missed < 20; i++) {
        hv_cpu_kick(&c); /* it is on its way round the dispatcher as the request comes */
        for (volatile int k = 0; k < i % 200; k++) ;
        uint64_t seq = hv_cpu_post(&c, 0), t0 = mach_absolute_time();
        while (__atomic_load_n(&mm.percpu[0].ack_seq, __ATOMIC_ACQUIRE) < seq)
            if (mach_absolute_time() - t0 > 24000 * 30) { /* 30 ms */
                missed++;
                hv_cpu_kick(&c);
                while (__atomic_load_n(&mm.percpu[0].ack_seq, __ATOMIC_ACQUIRE) < seq) ;
            }
    }
    printf("requests: %d missed\n", missed);
    check("a request to a running CPU was missed", missed == 0);
    hv_machine_halt(&mm, HV_HALT_HOST);
    pthread_join(t, NULL);
    hv_machine_free(&mm);
    free(code);
}

int main(void) {
    alarm(90);
    requests();
    uint32_t *code = aligned_alloc(16384, 16384);
    if (!code || hv_machine_init(&m, 4 << 20)) return 1;
    for (size_t i = 0; i < sizeof prog / 4; i++) code[i] = prog[i];
    code[2] = 0xf10ff01f; /* cmp x0, #1020 */
    hv_machine_add_ram(&m, CODE, 16384, code, 1);
    hv_machine_add_mmio(&m, DEV, 0x4000, NULL, dev_read, dev_write, "dev");
    gic = hv_gicv3_create(&m, 0x8000000, 0x80a0000);
    m.tick = tick;
    m.cntvoff = mach_absolute_time();
    gic->ctlr = 0x12; /* ARE, group 1 */
    gic->enabled[SPI] = gic->group[SPI] = 1, gic->route[SPI] = 2, gic->spi_on[0] |= 1ull << SPI;
    for (int c = 0; c < 4; c++) {
        gic->cpu[c].igrpen1 = 1, gic->cpu[c].pmr = 0xf0;
        for (int i = 0; i < 32; i++) gic->cpu[c].group[i] = 1, gic->cpu[c].priority[i] = 0xa0;
        gic->cpu[c].enabled[0] = gic->cpu[c].enabled[HV_PPI_VTIMER] = 1;
        hv_cpu_reset_index(&cpus[c], &m, (uint32_t)c);
        cpus[c].mpidr = 0x80000000u | (uint32_t)c;
        cpus[c].pc = CODE;
        cpus[c].x[10] = DEV + 8u * (unsigned)c;
        cpus[c].x[12] = 1ull << (c ^ 1); /* SGI 0 to the partner */
    }
    gic->priority[SPI] = 0xa0;
    cpus[3].cntv_ctl = 1, cpus[3].cntv_cval = 24000;
    gic->cpu[0].latch[0] = 1; /* the first beat */
    pthread_t t[4], k, s;
    for (int c = 0; c < 4; c++) pthread_create(&t[c], NULL, run_cpu, &cpus[c]);
    pthread_create(&k, NULL, kicker, NULL);
    pthread_create(&s, NULL, spis, NULL);
    uint64_t beat_max = 0, end = mach_absolute_time() + SECONDS * 24000000ull, last = 0, since = mach_absolute_time(), next = since + 24000 * 200;
    int pauses = 0;
    while (mach_absolute_time() < end) {
        uint64_t b = atomic_load(&beats[0]), now = mach_absolute_time();
        if (b != last) last = b, since = now;
        else if (now - since > beat_max) beat_max = now - since;
        if (now > next) {
            if (hv_machine_pause(&m, 2000) == 0) {
                usleep(arc4random_uniform(3000));
                atomic_store(&resumed_at, mach_absolute_time());
                hv_machine_resume(&m);
                atomic_store(&resumed_at, mach_absolute_time());
                pauses++;
            } else check("a pause", 0);
            since = mach_absolute_time(), next = since + 24000 * (100 + arc4random_uniform(300));
        }
        usleep(100);
    }
    printf("%llu + %llu SGIs, longest gap %.1f ms; SPIs up to %.1f ms; %llu timers, up to %.1f ms late; %d pauses\n", (unsigned long long)beats[0],
           (unsigned long long)beats[1], (double)beat_max / 24000, (double)spi_max / 24000, (unsigned long long)fired, (double)late_max / 24000, pauses);
    check("an SGI was lost", beats[0] > 1000 && beat_max < 24000 * 80);
    check("an SPI was lost", spi_max && spi_max < 24000 * 80);
    check("a timer was lost", fired > 100 && late_max < 24000 * 80);
    atomic_store(&stop, 1);
    hv_machine_halt(&m, HV_HALT_HOST);
    hv_kicker_wake(&m);
    for (int c = 0; c < 4; c++) pthread_join(t[c], NULL);
    pthread_join(k, NULL);
    pthread_join(s, NULL);
    printf("Wake-ups: %d failures\n", failures);
    return failures != 0;
}
