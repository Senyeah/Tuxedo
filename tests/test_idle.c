/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "dispatch.h"
#include "machine.h"

#include <mach/mach_time.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

/* An idle machine leaves the host idle: long WFI sleeps, and a kicker that sleeps too. Neither may miss a wake-up. */
static HvMachine machine;
static HvCpu cpus[3];
static _Atomic int stop, rounds;
static int failures;

static void check(const char *what, int ok) {
    if (!ok) { fprintf(stderr, "FAIL: %s\n", what); failures++; }
}

static _Atomic int late; /* CPU 1's timer is due as the tick returns: a few counts later it is in the past */

static _Atomic uint64_t due, fired; /* CPU 1's timer (0: not armed), and when a tick found it due */

static _Atomic int low; /* CPU 1's thread takes the class of the phone's small CPUs, whose sleeps end much later */

static uint64_t tick(HvMachine *m, HvCpu *cpu) {
    (void)m;
    if (cpu->index == 1 && atomic_load(&low) && qos_class_self() != QOS_CLASS_UTILITY) pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    uint64_t d = cpu->index == 1 ? atomic_load(&due) : 0, now = mach_absolute_time();
    if (d && now < d) return d;
    if (d) atomic_store(&due, 0), atomic_store(&fired, now);
    return cpu->index == 1 && atomic_load(&late) ? mach_absolute_time() : 0; /* 0: no timer is armed */
}

static int by_value(const void *a, const void *b) { return *(const int *)a - *(const int *)b; }

/* How late CPU 1's timer is after a sleep of ms, in microseconds: three in 21 are later than this. */
static int timer_late(int ms) {
    int us[21];
    for (int i = 0; i < 21; i++) {
        atomic_store(&fired, 0);
        uint64_t at = mach_absolute_time() + (uint64_t)ms * 24000 + (uint64_t)i * 7919;
        atomic_store(&due, at);
        hv_cpu_wake(&cpus[1]);
        while (!atomic_load(&fired)) usleep(500);
        us[i] = (int)((atomic_load(&fired) - at) / 24);
    }
    qsort(us, 21, sizeof *us, by_value);
    printf("a timer %d ms away: median %d us late, 3 in 21 over %d us\n", ms, us[10], us[17]);
    return us[17];
}

static void *run_cpu(void *arg) { return (void *)(intptr_t)hv_run(arg); }

static void *kicker(void *unused) {
    (void)unused;
    uint32_t quiet = 0;
    while (!atomic_load(&stop)) {
        usleep(1000);
        hv_kicker_step(&machine, &quiet);
        atomic_fetch_add(&rounds, 1);
    }
    return NULL;
}

static const uint32_t prog[] = {
    0xd503207f, /* 0x10000: wfi */
    0x91000421, /* add x1, x1, #1 */
    0x17fffffe, /* b 0x10000 */
    0x91000421, /* 0x1000c: add x1, x1, #1 */
    0x17ffffff, /* b 0x1000c */
};

static uint64_t naps(int i) { return machine.percpu[i].wfi; }

int main(void) {
    alarm(60);
    uint32_t *code = aligned_alloc(16384, 16384);
    if (!code || hv_machine_init(&machine, 4 << 20)) return 1;
    for (size_t i = 0; i < sizeof prog / 4; i++) code[i] = prog[i];
    hv_machine_add_ram(&machine, 0x10000, 16384, code, 1);
    machine.tick = tick;
    pthread_t threads[3], k;
    for (int i = 0; i < 3; i++) {
        hv_cpu_reset_index(&cpus[i], &machine, (uint32_t)i);
        cpus[i].pc = i == 2 ? 0x1000c : 0x10000;
        cpus[i].off = i == 2;
        pthread_create(&threads[i], NULL, run_cpu, &cpus[i]);
    }
    pthread_create(&k, NULL, kicker, NULL);

    usleep(700000); /* CPU 0's short sleeps are over */
    uint64_t n0 = naps(0), n1 = naps(1);
    int r = atomic_load(&rounds);
    usleep(500000);
    check("CPU 0 sleeps about 100 ms at a time", naps(0) - n0 >= 2 && naps(0) - n0 <= 8);
    check("CPU 1 sleeps about a second at a time", naps(1) - n1 <= 1);
    check("the kicker sleeps with them", atomic_load(&rounds) - r <= 60);

    for (int i = 0; i < 20; i++) { /* a wake-up at any moment of the kicker's and the CPU's way to sleep */
        n1 = naps(1);
        hv_cpu_wake(&cpus[1]);
        int n = 0;
        while (naps(1) == n1 && ++n < 200) usleep(500);
        check("a wake-up ends a long sleep", n < 200);
        usleep((useconds_t)(i * 370));
    }

    atomic_store(&late, 1);
    hv_cpu_wake(&cpus[1]);
    usleep(20000);
    uint64_t c1 = __atomic_load_n(&cpus[1].icount, __ATOMIC_RELAXED);
    usleep(50000);
    check("a timer that comes due on the way to sleep is not slept through", __atomic_load_n(&cpus[1].icount, __ATOMIC_RELAXED) - c1 > 100);
    atomic_store(&late, 0);

    timer_late(8);
    check("a timer after a long sleep is not later than after 10 ms sleeps (the host ends a long one up to 5 ms late)", timer_late(60) < 3500);
    atomic_store(&low, 1);
    check("nor on a small CPU, where a 10 ms sleep can end 36 ms late", timer_late(60) < 42000);

    n0 = naps(0);
    hv_machine_wake(&machine);
    usleep(150000);
    check("a device's wake-up brings CPU 0's 10 ms sleeps back", naps(0) - n0 >= 5);

    usleep(300000);
    cpus[2].excl_addr = ~0ull;
    __atomic_store_n(&cpus[2].off, 0, __ATOMIC_RELEASE); /* as CPU_ON: a loop that only a kick gets out of */
    hv_cpu_wake(&cpus[2]);
    usleep(50000);
    uint64_t c = __atomic_load_n(&cpus[2].icount, __ATOMIC_RELAXED);
    usleep(100000);
    check("the kicker is back when a CPU runs", __atomic_load_n(&cpus[2].icount, __ATOMIC_RELAXED) - c >= 10);

    hv_machine_halt(&machine, HV_HALT_HOST);
    for (int i = 0; i < 3; i++) pthread_join(threads[i], NULL);
    usleep(20000); /* every CPU is parked: the kicker must not go to sleep now */
    r = atomic_load(&rounds);
    usleep(50000);
    check("the kicker stays awake once the machine halts", atomic_load(&rounds) - r >= 5);
    atomic_store(&stop, 1);
    hv_kicker_wake(&machine);
    pthread_join(k, NULL);
    hv_machine_free(&machine);
    free(code);
    printf("Idle: %d failures\n", failures);
    return failures != 0;
}
