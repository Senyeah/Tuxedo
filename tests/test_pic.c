/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Address-free user blocks (HV_BLOCK_PIC): one translation runs at every address its page is mapped, gives what code made
   for the address gives, and hot pages get that. */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "dispatch.h"
#include "machine.h"
#include "mmu.h"

extern const char pic_begin[], pic_loop[], pic_self[], pic_end[];

#define P 16384u
#define CODE_PA 0x40000000ull
#define STACK_PA 0x40010000ull
#define VEC_PA 0x40014000ull
#define STOP_PA 0x40018000ull
#define PT_PA 0x80000000ull
#define STACK_VA 0x30000000ull
#define STOP_VA 0x31000000ull
#define VEC_VA 0xfffffff000000000ull

static HvMachine m;
static HvCpu cpu;
static uint8_t *ram, *pt;
static uint32_t used;
static int failures, checks;

static void check(int ok, const char *what) {
    checks++;
    if (!ok) printf("  FAIL %s\n", what), failures++;
}

static uint64_t table(void) {
    uint64_t pa = PT_PA + (uint64_t)used++ * P;
    memset(pt + (pa - PT_PA), 0, P);
    return pa;
}
static void map(uint64_t root, uint64_t va, uint64_t pa, uint64_t bits) { /* 36-bit VAs, 16 KB pages: two levels */
    uint64_t *e = &((uint64_t *)(pt + (root - PT_PA)))[va >> 25 & 0x7ff];
    if (!(*e & 1)) *e = table() | 3;
    ((uint64_t *)(pt + ((*e & 0xffffffffc000ull) - PT_PA)))[va >> 14 & 0x7ff] = pa | 3 | 3u << 8 | 1u << 10 | bits;
}

static void reset(uint64_t root, uint64_t kroot, int asid, uint64_t va) {
    cpu.mair_el1 = 0xff;
    cpu.tcr_el1 = 28 | 2u << 14 | 28u << 16 | 1u << 30 | 5ull << 32 | 1ull << 36;
    cpu.cpacr_el1 = 3u << 20;
    cpu.ttbr1_el1 = kroot;
    uint64_t old = cpu.ttbr0_el1;
    cpu.ttbr0_el1 = root | (uint64_t)asid << 48;
    if (!(cpu.sctlr_el1 & 1)) cpu.sctlr_el1 |= 1, hv_tlb_flush(&cpu);
    hv_tlb_switch_user(&cpu, old, cpu.ttbr0_el1);
    hv_ijc_switch(&cpu);
    cpu.vbar_el1 = VEC_VA;
    cpu.el = 0, cpu.spsel = 0, cpu.daif = 0;
    for (int r = 0; r < 31; r++) cpu.x[r] = 0x1111111111111111ull * (uint64_t)(r & 7);
    memset(cpu.v, 0, sizeof cpu.v);
    cpu.sp = STACK_VA + P;
    cpu.x[30] = STOP_VA;
    cpu.pc = va;
    m.stop_pc = STOP_VA;
}

/* The program at va, against what it must leave there. */
static void run_at(uint64_t va, const char *what) {
    int r = hv_run(&cpu);
    checks++;
    uint64_t bad = 0;
    const uint32_t *code = (const uint32_t *)(const void *)pic_begin;
    /* ADR results follow from the instructions themselves. */
    int64_t adr2 = (int64_t)(int32_t)(code[1] << 8) >> 13 << 2 | (code[1] >> 29 & 3);
    if (r != HV_EXIT_HALT || cpu.pc != STOP_VA) bad |= 1;
    if (cpu.x[2] != va + 4 + (uint64_t)adr2) bad |= 2;
    if (cpu.x[3] != va) bad |= 4;
    if (cpu.x[4] != 0x8899aabbccddeeffull || cpu.x[5] != 0xffffffffccddeeffull || (uint64_t)cpu.v[0] != cpu.x[4]) bad |= 8;
    if (cpu.x[8] != va + 40 || cpu.x[9] != va + 48 || cpu.x[11] != va + 60) bad |= 16;
    if (cpu.x[6] != 1 + 2 + 2 + 1275 + 40) bad |= 32;
    if (cpu.x[16] != (va & ~0xfffull) || cpu.x[17] != 77) bad |= 64;
    if (cpu.x[13] - va >= P || (cpu.elr_el1 != cpu.x[13]) || cpu.esr_el1 != (0x15u << 26 | 1u << 25 | 0x42)) bad |= 128;
    if (cpu.x[18] - va >= P || cpu.x[7] - va >= P || cpu.x[15] != cpu.x[7] + 8) bad |= 256;
    if (bad) {
        printf("  FAIL %s at %llx: checks %llx, stopped at %llx (esr %llx far %llx elr %llx)\n", what, (unsigned long long)va, (unsigned long long)bad,
               (unsigned long long)cpu.pc, (unsigned long long)cpu.esr_el1, (unsigned long long)cpu.far_el1, (unsigned long long)cpu.elr_el1);
        failures++;
    }
}

static int count(uint32_t pic) {
    int n = 0;
    for (int i = 0; i < m.nblocks; i++) n += !(m.blocks[i].flags & HV_BLOCK_EL1) && (m.blocks[i].flags & HV_BLOCK_PIC) == pic;
    return n;
}

static void *kick(void *unused) {
    (void)unused;
    for (int i = 0; i < 40; i++) usleep(1000), hv_machine_kick_all(&m);
    cpu.halted = HV_HALT_HOST;
    hv_machine_kick_all(&m);
    return NULL;
}

int main(void) {
    alarm(20);
    if (hv_machine_init(&m, 8 << 20)) return 1;
    ram = aligned_alloc(P, P * 8), pt = aligned_alloc(P, P * 32);
    memset(ram, 0, P * 8);
    hv_machine_add_ram(&m, CODE_PA, P * 8, ram, 0);
    hv_machine_add_ram(&m, PT_PA, P * 32, pt, 0);
    hv_cpu_reset(&cpu, &m);
    memcpy(ram, pic_begin, (size_t)(pic_end - pic_begin));
    uint32_t *vec = (uint32_t *)(void *)(ram + (VEC_PA - CODE_PA) + 0x400);
    vec[0] = 0xd69f03e0; /* a synchronous exception from EL0: ERET */
    static const uint64_t vas[4] = {0x10000000ull, 0x7ff8c000ull, 0x204a4000ull, 0x10000000ull};
    uint64_t roots[4], kroot = table();
    map(kroot, VEC_VA & 0xfffffffffull, VEC_PA, 0);
    for (int i = 0; i < 4; i++) {
        roots[i] = table();
        map(roots[i], vas[i], CODE_PA, 3u << 6);
        map(roots[i], vas[i] + P, CODE_PA + P, 3u << 6);
        map(roots[i], STACK_VA, STACK_PA, 1u << 6);
        map(roots[i], STOP_VA, STOP_PA, 3u << 6);
    }

    hv_knob[HV_K_PIC] = 0;
    reset(roots[0], kroot, 1, vas[0]);
    run_at(vas[0], "own address");
    check(count(HV_BLOCK_PIC) == 0 && count(0) > 10, "HV_PIC=0 made address-free blocks");
    hv_flush_blocks(&m);

    hv_knob[HV_K_PIC] = 3;
    reset(roots[0], kroot, 1, vas[0]);
    run_at(vas[0], "address-free, first");
    int n = count(HV_BLOCK_PIC);
    check(n > 10 && count(0) == 0, "the first run did not make address-free blocks only");
    for (int i = 1; i < 4; i++) {
        reset(roots[i], kroot, i + 1, vas[i]);
        run_at(vas[i], "address-free, again");
    }
    for (int i = 0; i < 4; i++) { /* back to each: branch caches and saved TLB entries */
        reset(roots[i], kroot, i + 1, vas[i]);
        run_at(vas[i], "address-free, back");
    }
    check(count(HV_BLOCK_PIC) == n && count(0) == 0, "a second address translated the code again");

    /* A process that has run for long: blocks for its own addresses, and only it. */
    reset(roots[1], kroot, 2, vas[1]);
    for (int i = 0; i < 2; i++) hv_pic_sample(&cpu);
    run_at(vas[1], "not old yet");
    check(count(0) == 0, "a young process got blocks for its address");
    reset(roots[1], kroot, 2, vas[1]);
    hv_pic_sample(&cpu);
    run_at(vas[1], "old process");
    int own = count(0);
    check(own > 10, "an old process got no blocks for its address");
    reset(roots[2], kroot, 3, vas[2]);
    run_at(vas[2], "address-free beside an old process");
    check(count(0) == own && count(HV_BLOCK_PIC) == n, "an old process changed what another one runs");
    reset(roots[1], kroot, 2, vas[1]);
    run_at(vas[1], "old process, back");
    check(count(0) == own, "an old process's code was translated again");
    hv_tlb_flush(&cpu); /* ASIDs may be given out again */
    check(hv_pic_flag(&cpu, vas[1], 0) == HV_BLOCK_PIC, "a whole flush kept a process old");
    run_at(vas[1], "stopped"); /* already at the stop: must stay there */

    /* Changed code: at every address, at once. */
    uint64_t self = (uint64_t)(pic_self - pic_begin);
    for (int round = 0; round < 3; round++) {
        uint32_t insn = 0xd2800000u | (uint32_t)(100 + round) << 5 | 14;
        hv_phys_write(&m, CODE_PA + self, &insn, 4);
        for (int i = 0; i < 4; i++) {
            reset(roots[i], kroot, i + 1, vas[i] + self);
            hv_run(&cpu);
            check(cpu.x[14] == (uint64_t)(100 + round), "changed code ran as it was");
        }
    }

    /* A loop over two pages, never in one: a kick must end it, and the kicks make its process old. */
    pthread_t t;
    reset(roots[2], kroot, 3, vas[2] + (uint64_t)(pic_loop - pic_begin));
    pthread_create(&t, NULL, kick, NULL);
    check(hv_run(&cpu) == HV_EXIT_HALT && cpu.pc - vas[2] < 2 * P, "a kick did not end a loop over two pages");
    pthread_join(t, NULL);
    check(!hv_pic_flag(&cpu, vas[2], 0), "a process that ran for 40 ms is not old");
    hv_machine_free(&m);
    printf("Address-free blocks: %d checks, %d failures\n", checks, failures);
    return failures != 0;
}
