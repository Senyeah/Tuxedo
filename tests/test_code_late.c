/* SPDX-License-Identifier: GPL-2.0-or-later */
/* A store that was under way when its page became code. One CPU writes an instruction into each of many pages in turn; its
   thread is stopped at a random place, another CPU runs the page it is about to write, for the first time, and the writer
   goes on. Its store was checked before the page was watched, so nothing drops the translation after it: a CPU that then
   runs the page must still get the instruction that is in memory. CODELATE=rounds. */
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#include "dispatch.h"
#include "machine.h"
#include "mmu.h"

#define PG 16384ull
#define PAGES 16000ull
#define RAM_PA 0x40000000ull
#define PT_PA 0x80000000ull
#define PROG 0x10000000ull
#define PAGE_VA 0x20000000ull
#define VEC 0x10004000ull

static HvMachine m;
static HvCpu cpu[2]; /* 0 runs the pages, from this thread; 1 writes them */
static uint8_t *ram;

static void *writer(void *arg) {
    (void)arg;
    hv_run(&cpu[1]);
    return NULL;
}

static mach_port_t port;
static int stopped, quit; /* atomic */

static void *resumer(void *arg) { /* the CPU that runs the page may rightly wait for the writer */
    while (!__atomic_load_n(&quit, __ATOMIC_ACQUIRE)) {
        if (!__atomic_load_n(&stopped, __ATOMIC_ACQUIRE)) continue;
        for (uint64_t end = mach_absolute_time() + 1200; mach_absolute_time() < end;) {}
        thread_resume(port);
        __atomic_store_n(&stopped, 0, __ATOMIC_RELEASE);
    }
    return arg;
}

static uint32_t imm(uint64_t k) { return __atomic_load_n((uint32_t *)(ram + (k + 2) * PG), __ATOMIC_SEQ_CST) >> 5 & 0xffff; }

static uint32_t run_page(uint64_t k) {
    cpu[0].el = 0, cpu[0].spsel = 0, cpu[0].pc = PAGE_VA + k * PG, cpu[0].x[5] = 0xdead;
    hv_run(&cpu[0]);
    return (uint32_t)cpu[0].x[5];
}

static uint64_t stop(mach_port_t t, uint64_t *count, int *in_code) { /* the page it writes next, and how many it has written */
    arm_thread_state64_t st;
    mach_msg_type_number_t n = ARM_THREAD_STATE64_COUNT;
    thread_suspend(t);
    thread_get_state(t, ARM_THREAD_STATE64, (thread_state_t)&st, &n);
    uint64_t pc = arm_thread_state64_get_pc(st), base = (uint64_t)(uintptr_t)m.jit.base;
    *in_code = pc - base < m.jit.capacity * 4;
    *count = st.__x[3];
    return (st.__x[1] - PAGE_VA) / PG;
}

int main(void) {
    int rounds = getenv("CODELATE") ? atoi(getenv("CODELATE")) : 4000, tried = 0, under_way = 0, stale = 0;
    if (hv_machine_init(&m, 64 << 20)) return 1;
    size_t bytes = (PAGES + 2) * PG;
    ram = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    uint8_t *pt = aligned_alloc(PG, PG * 12);
    memset(pt, 0, PG * 12);
    hv_machine_add_ram(&m, RAM_PA, bytes, ram, 0);
    hv_machine_add_ram(&m, PT_PA, PG * 12, pt, 0);
    const uint64_t rw = 3 | 3u << 8 | 1u << 10 | 1u << 6;
    uint64_t *l2 = (uint64_t *)pt;
    l2[PROG >> 25] = (PT_PA + PG) | 3;
    ((uint64_t *)(pt + PG))[0] = RAM_PA | rw | 1u << 7;
    ((uint64_t *)(pt + PG))[1] = (RAM_PA + PG) | rw | 1u << 7;
    for (uint64_t k = 0; k < PAGES; k++) {
        uint64_t va = PAGE_VA + k * PG, t = 2 + (va >> 25) - (PAGE_VA >> 25);
        l2[va >> 25] = (PT_PA + t * PG) | 3;
        ((uint64_t *)(pt + t * PG))[va >> 14 & 0x7ff] = (RAM_PA + (k + 2) * PG) | rw;
        uint32_t *w = (uint32_t *)(ram + (k + 2) * PG);
        w[0] = 0xd2800025u, w[1] = 0xd4000001u; /* movz x5, #1; svc */
    }
    /* outer: x1 = the first page, x2 = how many, w0 = the other instruction; inner: str w0, [x1]; x1 += 16 KB; x3++; x2-- */
    static const uint32_t prog[] = {0xaa0403e1u, 0xaa0503e2u, 0x52000400u ^ 0x00000000u, 0xb9000020u, 0x91401021u, 0x91000463u, 0xd1000442u, 0xb5ffff82u, 0x17fffff8u};
    memcpy(ram, prog, sizeof prog);
    ((uint32_t *)ram)[2] = 0x4a060000u; /* eor w0, w0, w6 */
    for (int i = 0; i < 2; i++) {
        hv_cpu_reset_index(&cpu[i], &m, (uint32_t)i);
        cpu[i].mair_el1 = 0xff, cpu[i].tcr_el1 = 28 | 2u << 14 | 1u << 23 | 5ull << 32;
        cpu[i].ttbr0_el1 = PT_PA, cpu[i].sctlr_el1 |= 1, cpu[i].vbar_el1 = VEC;
        hv_tlb_flush(&cpu[i]);
    }
    m.stop_pc = VEC + 0x400;
    cpu[1].el = 0, cpu[1].spsel = 0, cpu[1].pc = PROG;
    cpu[1].x[4] = PAGE_VA, cpu[1].x[5] = PAGES, cpu[1].x[0] = 0xd2800025u, cpu[1].x[6] = (1u ^ 2u) << 5;
    pthread_t t, r;
    pthread_create(&t, NULL, writer, NULL);
    port = pthread_mach_thread_np(t);
    pthread_create(&r, NULL, resumer, NULL);
    for (int i = 0; i < rounds; i++) {
        for (uint64_t end = mach_absolute_time() + 240 + arc4random_uniform(2400); mach_absolute_time() < end;) {}
        uint64_t n0, n1;
        int in_code;
        uint64_t k = stop(port, &n0, &in_code);
        if (!in_code || k >= PAGES) { thread_resume(port); continue; }
        uint32_t before = imm(k);
        __atomic_store_n(&stopped, 1, __ATOMIC_RELEASE);
        run_page(k); /* translated from what is there now */
        while (__atomic_load_n(&stopped, __ATOMIC_ACQUIRE)) {}
        for (uint64_t end = mach_absolute_time() + 200; mach_absolute_time() < end;) {}
        stop(port, &n1, &in_code);
        if (in_code && n1 > n0 + 1 && n1 < n0 + PAGES - 8) { /* past the page, and not round to it again */
            tried++;
            uint32_t now = imm(k), ran = run_page(k);
            under_way += now != before;
            if (ran != now && stale++ < 3) printf("  FAIL page %llu: memory has #%u, the CPU ran #%u\n", (unsigned long long)k, now, ran);
        }
        thread_resume(port);
    }
    __atomic_store_n(&quit, 1, __ATOMIC_RELEASE);
    pthread_join(r, NULL);
    hv_machine_halt(&m, HV_HALT_HOST);
    pthread_join(t, NULL);
    printf("Code written late: %d stores caught, %d of them after the page was first run, %d left old code in use\n", tried, under_way, stale);
    return stale != 0 || !under_way;
}
