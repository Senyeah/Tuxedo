/* SPDX-License-Identifier: GPL-2.0-or-later */
/* A CPU passes the check of a store, and its host thread loses its core before the store. Meanwhile another CPU runs the
   function that the store changes. Once the store is done, the function must run as stored. CODELATE=rounds. */
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "dispatch.h"
#include "machine.h"

#define PG 16384u
#define PA(n) (0x40000000ull + (uint64_t)(n) * PG)

static HvMachine m;
static HvCpu cpus[2]; /* 0 runs the function, 1 stores to it */
static uint8_t *ram;
static _Atomic int go, came_back;

static const uint32_t writer[] = {
    /* x20 = the function, x21 = data {stop, stopped} */
    0x11008084, /* 0: add w4, w4, #32: the next number in its MOVZ */
    0, /* and w4, w4, #0xffdfffff (below) */
    0xb9000284, /* str w4, [x20] */
    0x88dffea1, /* ldar w1, [x21] */
    0x34ffff81, /* cbz w1, 0 */
    0x910012a2, /* add x2, x21, #4 */
    0x889ffc41, /* stlr w1, [x2] */
    0x88dffea1, /* 1: ldar w1, [x21] */
    0x35ffffe1, /* cbnz w1, 1b */
    0x889ffc5f, /* stlr wzr, [x2] */
    0x17fffff6, /* b 0 */
};

static void *store_loop(void *unused) {
    (void)unused;
    hv_run(&cpus[1]);
    return NULL;
}

static uint32_t call(void) {
    cpus[0].pc = PA(1), cpus[0].x[30] = PA(3);
    hv_run(&cpus[0]);
    return (uint32_t)cpus[0].x[0];
}

static void *caller(void *unused) {
    (void)unused;
    for (int n = 1;; n++) {
        while (atomic_load(&go) < n) {}
        if (go == 1 << 30) return NULL;
        call();
        atomic_store(&came_back, n);
    }
}

/* Is the thread past its check, with the store still to do? */
static int in_window(mach_port_t t) {
    arm_thread_state64_t st;
    mach_msg_type_number_t n = ARM_THREAD_STATE64_COUNT;
    if (thread_get_state(t, ARM_THREAD_STATE64, (thread_state_t)&st, &n)) return 0; /* returns once it has stopped */
    const uint32_t *pc = (const uint32_t *)(uintptr_t)arm_thread_state64_get_pc(st);
    if (pc < m.jit.base || pc + 2 >= m.jit.base + m.jit.used) return 0;
    /* str w, [addr, addend]; before it the addend's load; before that the check, a CBNZ */
    if ((pc[0] & 0xff000000u) == 0xb5000000u && (pc[2] & 0xffe0fc00u) == 0xb8206800u && !st.__x[pc[0] & 31]) { /* it passes: go past it, as the CPU will */
        arm_thread_state64_set_pc_fptr(st, (void *)(uintptr_t)(pc + 1));
        return !thread_set_state(t, ARM_THREAD_STATE64, (thread_state_t)&st, n);
    }
    return (pc[0] & 0xffe0fc00u) == 0xb8206800u || ((pc[0] & 0xffc00000u) == 0xf9400000u && (pc[1] & 0xffe0fc00u) == 0xb8206800u);
}

int main(void) {
    int rounds = getenv("CODELATE") ? atoi(getenv("CODELATE")) : 300, old = 0, early = 0;
    alarm(100);
    ram = aligned_alloc(PG, PG * 4);
    memset(ram, 0, PG * 4);
    if (hv_machine_init(&m, 16 << 20)) return 1;
    hv_machine_add_ram(&m, PA(0), PG * 4, ram, 0);
    for (uint32_t i = 0; i < 2; i++) hv_cpu_reset_index(&cpus[i], &m, i);
    memcpy(ram, writer, sizeof writer);
    ((uint32_t *)(void *)ram)[1] = 0x120a7884; /* and w4, w4, #0xffdfffff: 16 bits, then round again */
    uint32_t *f = (uint32_t *)(void *)(ram + PG);
    _Atomic uint32_t *flag = (_Atomic uint32_t *)(void *)(ram + 2 * PG);
    f[0] = 0x52800000, f[1] = 0xd65f03c0;
    cpus[1].pc = PA(0), cpus[1].x[4] = 0x52800000, cpus[1].x[20] = PA(1), cpus[1].x[21] = PA(2);
    m.stop_pc = PA(3);
    pthread_t w, c;
    pthread_create(&w, NULL, store_loop, NULL);
    pthread_create(&c, NULL, caller, NULL);
    mach_port_t port = pthread_mach_thread_np(w);
    for (int i = 1; i <= rounds; i++) {
        for (;;) {
            usleep(20 + arc4random_uniform(30));
            thread_suspend(port);
            if (in_window(port)) break;
            thread_resume(port);
        }
        atomic_store(&flag[0], 1);
        atomic_store(&go, i);
        for (int k = 0; k < 40 && atomic_load(&came_back) < i; k++) usleep(50);
        early += atomic_load(&came_back) == i;
        thread_resume(port);
        while (!atomic_load(&flag[1]) || atomic_load(&came_back) < i) {}
        old += call() != (f[0] >> 5 & 0xffff);
        atomic_store(&flag[0], 0);
        while (atomic_load(&flag[1])) {}
    }
    atomic_store(&go, 1 << 30);
    hv_machine_halt(&m, HV_HALT_HOST);
    pthread_join(w, NULL);
    pthread_join(c, NULL);
    printf("A store that lost its core after its check: %d rounds, %d ran the old code after it (%d times the other CPU did not wait)\n", rounds, old, early);
    return old != 0;
}
