/* SPDX-License-Identifier: GPL-2.0-or-later */
/* A TLBI of a page has finished only when no other CPU can still write there through the old entry. One CPU stores to a
   page on its stack without end; its thread is stopped at a random place, as a busy host may do, another CPU takes the page
   away, and the thread goes on 50 us later. Nothing may land in the page after the TLBI came back. TLBILATE=rounds. */
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "dispatch.h"
#include "machine.h"
#include "mmu.h"
#include "sysreg.h"

#define PG 16384u
#define RAM_PA 0x40000000ull
#define PT_PA 0x80000000ull
#define CODE_VA 0x10000000ull
#define DATA_VA 0x10010000ull
#define TLBI_VAE1IS 0xd5088321u  /* x1 */
#define TLBI_RVAE1IS 0xd5088221u /* x1 */

static HvMachine m;
static HvCpu cpu[2]; /* 0 sends the TLBIs, from this thread; 1 stores */
static mach_port_t victim_port;
static int stopped, quit; /* atomic */

static void *victim(void *arg) {
    (void)arg;
    hv_run(&cpu[1]);
    return NULL;
}

static void *resumer(void *arg) {
    (void)arg;
    while (!__atomic_load_n(&quit, __ATOMIC_ACQUIRE)) {
        if (!__atomic_load_n(&stopped, __ATOMIC_ACQUIRE)) continue;
        for (uint64_t end = mach_absolute_time() + 1200; mach_absolute_time() < end;) {}
        thread_resume(victim_port);
        __atomic_store_n(&stopped, 0, __ATOMIC_RELEASE);
    }
    return NULL;
}

int main(void) {
    int rounds = getenv("TLBILATE") ? atoi(getenv("TLBILATE")) : 6000, late = 0;
    if (hv_machine_init(&m, 4 << 20)) return 1;
    uint8_t *ram = aligned_alloc(PG, PG * 16), *pt = aligned_alloc(PG, PG * 2);
    memset(ram, 0, PG * 16), memset(pt, 0, PG * 2);
    hv_machine_add_ram(&m, RAM_PA, PG * 16, ram, 0);
    hv_machine_add_ram(&m, PT_PA, PG * 2, pt, 0);
    const uint64_t page = 3 | 3u << 8 | 1u << 10 | 1u << 6;
    uint64_t *l2 = (uint64_t *)pt, *l3 = (uint64_t *)(pt + PG), *pte = &l3[(DATA_VA >> 14) & 0x7ff];
    l2[CODE_VA >> 25] = (PT_PA + PG) | 3;
    l3[(CODE_VA >> 14) & 0x7ff] = RAM_PA | page | 1u << 7;
    *pte = (RAM_PA + PG * 8) | page;
    static const uint32_t loop[] = {0x91000400u, 0xf90003e0u, 0x91000400u, 0xf90003e0u, 0x17fffffcu}; /* add x0, x0, #1; str x0, [sp]; twice; b */
    memcpy(ram, loop, sizeof loop);
    *(uint32_t *)(ram + 0x400) = 0xd69f03e0u; /* the abort's vector: eret, to store again */
    for (int i = 0; i < 2; i++) {
        hv_cpu_reset_index(&cpu[i], &m, (uint32_t)i);
        cpu[i].mair_el1 = 0xff, cpu[i].tcr_el1 = 28 | 2u << 14 | 1u << 23 | 5ull << 32;
        cpu[i].ttbr0_el1 = PT_PA, cpu[i].sctlr_el1 |= 1, cpu[i].vbar_el1 = CODE_VA;
        hv_tlb_flush(&cpu[i]);
    }
    cpu[1].el = 0, cpu[1].spsel = 0, cpu[1].pc = CODE_VA, cpu[1].sp = DATA_VA;
    m.stop_pc = 0x20000000ull;
    pthread_t v, r;
    pthread_create(&v, NULL, victim, NULL);
    victim_port = pthread_mach_thread_np(v);
    pthread_create(&r, NULL, resumer, NULL);
    for (int i = 0; i < rounds; i++) {
        volatile uint64_t *old = (volatile uint64_t *)(ram + PG * (8 + (uint64_t)(i & 1)));
        for (uint64_t end = mach_absolute_time() + 120 + arc4random_uniform(240); mach_absolute_time() < end;) {}
        thread_suspend(victim_port);
        arm_thread_state64_t st;
        mach_msg_type_number_t n = ARM_THREAD_STATE64_COUNT;
        thread_get_state(victim_port, ARM_THREAD_STATE64, (thread_state_t)&st, &n); /* returns once it has stopped */
        __atomic_store_n(&stopped, 1, __ATOMIC_RELEASE);
        *pte = 0;
        __asm__ volatile("dsb ish");
        int range = i >> 1 & 1;
        cpu[0].x[1] = range ? 2ull << 46 | DATA_VA >> 14 : DATA_VA >> 12;
        hv_sysreg_sys(&cpu[0], range ? TLBI_RVAE1IS : TLBI_VAE1IS, 0);
        __asm__ volatile("dsb ish");
        *old = 0; /* its next owner's */
        while (__atomic_load_n(&stopped, __ATOMIC_ACQUIRE)) {}
        for (uint64_t end = mach_absolute_time() + 120; mach_absolute_time() < end;) {}
        late += *old != 0;
        *pte = (RAM_PA + PG * (8 + (uint64_t)(~i & 1))) | page;
        __asm__ volatile("dsb ish");
    }
    uint64_t stores = cpu[1].icount; /* it ran: blocks were entered */
    __atomic_store_n(&quit, 1, __ATOMIC_RELEASE);
    pthread_join(r, NULL);
    hv_machine_halt(&m, HV_HALT_HOST);
    pthread_join(v, NULL);
    printf("TLBI against a stopped CPU: %d rounds, %d stores landed after it (%s)\n", rounds, late, stores ? "ran" : "DID NOT RUN");
    return late != 0 || !stores;
}
