/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Code that changes under a CPU that runs it: another process's mapping, another CPU's patch, each kind of store. */
#include <mach/mach_time.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "dispatch.h"
#include "machine.h"
#include "mmu.h"

#define P 16384u
#define RAM_PA 0x40000000ull
#define PT_PA 0x80000000ull
#define NPAGES 16
#define PAGE(n) (RAM_PA + (uint64_t)(n) * P)
#define STOP_VA 0x31000000ull
#define RO (3u << 6)
#define RW (1u << 6)

static HvMachine m;
static HvCpu cpus[2];
#define cpu cpus[0]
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
    uint64_t *e = &((uint64_t *)(void *)(pt + (root - PT_PA)))[va >> 25 & 0x7ff];
    if (!(*e & 1)) *e = table() | 3;
    ((uint64_t *)(void *)(pt + ((*e & 0xffffffffc000ull) - PT_PA)))[va >> 14 & 0x7ff] = pa | 3 | 3u << 8 | 1u << 10 | bits;
}
static uint32_t *words(int page) { return (uint32_t *)(void *)(ram + (size_t)page * P); }

static void begin(void) {
    if (hv_machine_init(&m, 8 << 20)) exit(1);
    memset(ram, 0, NPAGES * P);
    used = 0;
    hv_machine_add_ram(&m, RAM_PA, NPAGES * P, ram, 0);
    hv_machine_add_ram(&m, PT_PA, P * 64, pt, 0);
    hv_cpu_reset(&cpu, &m);
}

static void enter(uint64_t root, int asid, uint64_t va) {
    cpu.mair_el1 = 0xff;
    cpu.tcr_el1 = 28 | 2u << 14 | 28u << 16 | 1u << 30 | 5ull << 32 | 1ull << 36;
    cpu.cpacr_el1 = 3u << 20;
    uint64_t old = cpu.ttbr0_el1;
    cpu.ttbr0_el1 = root | (uint64_t)asid << 48;
    if (!(cpu.sctlr_el1 & 1)) cpu.sctlr_el1 |= 1 | 1u << 14, hv_tlb_flush(&cpu);
    hv_tlb_switch_user(&cpu, old, cpu.ttbr0_el1);
    hv_ijc_switch(&cpu);
    cpu.el = 0, cpu.spsel = 0, cpu.daif = 0;
    cpu.x[30] = STOP_VA;
    cpu.pc = va;
    m.stop_pc = STOP_VA;
}

/* ---- a page that moves between a block's end and the next block ---- */

static uint64_t move_root, move_va, move_pa;
static int moved;
static uint64_t move_tick(HvMachine *mm, HvCpu *c) {
    (void)mm;
    if (c->pc == move_va + 64 * 4 && !moved) { /* as another CPU's thread does it: the entry, then TLBI VAE1IS */
        map(move_root, move_va, move_pa, RO);
        int held = 0;
        hv_tlbi_drop_remote_va(c, move_va, 1, &held); /* the CPU is between blocks: nothing to wait for */
        moved = 1;
    }
    return mach_absolute_time();
}

/* The two processes map page 0. The first one's copy moves to page 1 (a write by another thread after a fork) just as it
   goes from one block to the next. The second one must go on in page 0. */
static void moved_page(int pic, uint64_t va2, const char *what) {
    begin();
    hv_knob[HV_K_PIC] = pic;
    for (int pg = 0; pg < 2; pg++) {
        uint32_t *w = words(pg);
        for (int i = 0; i < 64; i++) w[i] = 0x14000001; /* b .+4: 64 blocks, so the dispatcher's 64th round ticks */
        w[64] = 0xd2800000u | (uint32_t)(pg + 1) << 5 | 1; /* movz x1, #page + 1 */
        w[65] = 0xd65f03c0;
    }
    uint64_t va1 = 0x10000000ull, r1 = table(), r2 = table();
    map(r1, va1, PAGE(0), RO), map(r1, STOP_VA, PAGE(8), RO);
    map(r2, va2, PAGE(0), RO), map(r2, STOP_VA, PAGE(8), RO);
    move_root = r1, move_va = va1, move_pa = PAGE(1), moved = 0;
    m.tick = move_tick;
    enter(r1, 1, va1);
    cpu.exit_req = 1;
    hv_run(&cpu);
    check(moved, "the page did not move in time");
    check(cpu.x[1] == 2, "the process whose page moved ran the old page");
    m.tick = NULL;
    enter(r2, 2, va2);
    hv_run(&cpu);
    check(cpu.x[1] == 1, what);
    hv_machine_free(&m);
}

/* ---- every kind of store, to code that has run ---- */

/* x1 = where, x2/x3 = the new code, q0 = the same, x4 = the old; x9 = the code to run after. */
static const struct { const char *name; uint32_t insn[4]; int bytes; } stores[] = {
    {"str x", {0xf9000022}, 8}, {"str w", {0xb9000022}, 4}, {"strh", {0x79000022}, 2}, {"strb", {0x39000022}, 1}, {"stp", {0xa9000c22}, 16},
    {"stur", {0xf8000022}, 8}, {"stp q", {0xad000c20}, 32}, {"str q", {0x3d800020}, 16}, {"st1", {0x4c007020}, 16}, {"stlr", {0xc89ffc22}, 8},
    {"ldxr, stxr", {0xc85f7c25, 0xc8067c22}, 8}, {"swpal", {0xf8e28025}, 8}, {"casal", {0xaa0403e5, 0xc8e5fc22}, 8},
    {"casp", {0xaa0403e6, 0xaa0403e7, 0x48267c22}, 16}, {"stp on sp", {0xa9000fe2}, 16}, {"str on sp", {0xf90003e2}, 8},
    {"str post", {0xf8008422}, 8}, {"dc zva", {0xd50b7421}, 0}, {"stxp", {0xc87f1c25, 0xc8260c22}, 16},
};

static void each_store(size_t k, int h, int hot, int pic) {
    static const char *const how[3] = {"through the same mapping", "through a second mapping", "over the end of the page before"};
    if (h == 2 && strcmp(stores[k].name, "str x") && strcmp(stores[k].name, "stp") && strcmp(stores[k].name, "str q") && strcmp(stores[k].name, "stp q")) return;
    begin();
    hv_knob[HV_K_PIC] = pic;
    uint64_t root = table(), tva = 0x10004000ull, wva = 0x20000000ull;
    map(root, tva - P, PAGE(1), RW), map(root, tva, PAGE(2), RW); /* writable and executable */
    map(root, 0x28008000ull, PAGE(2), RW | 1ull << 54);           /* the same page, never executable */
    map(root, wva, PAGE(3), RO), map(root, STOP_VA, PAGE(8), RO);
    uint32_t *t = words(2), *w = words(3), *before = words(1);
    for (int i = 0; i < 16; i++) t[i] = 0xd503201f; /* the target: 16 NOPs, movz x0, ret */
    uint32_t old = 0xd2800020, now = 0xd2800040; /* movz x0, #1 and #2 */
    int zva = !stores[k].bytes;
    int at = h == 2 ? 0 : 4;
    t[at] = old, t[8] = 0xd65f03c0;
    uint32_t nw = 0;
    w[nw++] = 0xaa1e03f4;               /* mov x20, x30 */
    w[nw++] = 0xd63f0120;               /* blr x9: the code runs as it was, and is cached */
    if (hot) w[nw++] = 0xf9400025, w[nw++] = 0xf9400025; /* ldr x5, [x1]: the page is in the TLB */
    for (int i = 0; i < 4 && stores[k].insn[i]; i++) w[nw++] = stores[k].insn[i];
    w[nw++] = 0xd5033b9f, w[nw++] = 0xd5033fdf; /* dsb ish; isb (CTR_EL0.DIC: no more is needed) */
    w[nw++] = 0xd2800000, w[nw++] = 0xd63f0120; /* mov x0, #0; blr x9 */
    w[nw++] = 0xd65f0280;               /* ret x20 */
    uint64_t to = h == 0 ? tva + 16 : h == 1 ? 0x28008010ull : tva - 4;
    uint32_t code[8] = {now, 0xd503201f, 0xd503201f, 0xd503201f, 0xd65f03c0, 0xd503201f, 0xd503201f, 0xd503201f};
    if (h == 2) {
        memmove(code + 1, code, 28), code[0] = before[P / 4 - 1] = 0xd503201f;
        if (stores[k].bytes == 8) t[1] = 0xd503201f;
    }
    enter(root, 1, wva);
    cpu.x[1] = zva ? to & ~63ull : to, cpu.x[9] = tva;
    cpu.x[2] = (uint64_t)code[1] << 32 | code[0], cpu.x[3] = (uint64_t)code[3] << 32 | code[2];
    memcpy(&cpu.v[0], code, 16), memcpy(&cpu.v[3], code + 4, 16);
    memcpy(&cpu.x[4], &t[at], 8);
    if (stores[k].insn[0] == 0xaa0403e6) memcpy(&cpu.x[4], &t[at], 8), t[at + 2] = t[at], t[at + 3] = t[at + 1];
    cpu.sp = to;
    /* a byte or two of the immediate is enough for the small ones: 0x20 to 0x40 in byte 0 */
    if (h != 2 && !strcmp(stores[k].name, "stp q")) memcpy(&cpu.v[0], code, 16), t[8] = 0xd65f03c0;
    int r = hv_run(&cpu);
    char what[120];
    snprintf(what, sizeof what, "%s %s%s, HV_PIC=%d", stores[k].name, how[h], hot ? ", page in the TLB" : "", pic);
    if (zva) check(r != HV_EXIT_HALT || cpu.x[0] == 0 || cpu.pc != STOP_VA, what); /* zeros: undefined instructions */
    else check(r == HV_EXIT_HALT && cpu.pc == STOP_VA && cpu.x[0] == 2, what);
    if (!zva && cpu.x[0] != 2) printf("       x0 %llu, pc %llx, exit %d, word %08x\n", cpu.x[0], cpu.pc, r, t[at]);
    hv_machine_free(&m);
}

/* ---- one CPU patches an instruction that another one runs all the time ---- */

#define PATCH_PAGE 4
#define DATA_PAGE 5
#define ROUNDS 20000
static const uint32_t runner[] = {
    /* x10 = f, x11 = data {seq, ack, result} */
    0xd63f0140, /* 0: blr x10 */
    0x88dffd61, /* ldar w1, [x11] */
    0x6b02003f, /* cmp w1, w2 */
    0x54ffffa0, /* b.eq 0 */
    0xd5033fdf, /* isb */
    0xd63f0140, /* blr x10 */
    0xb9000960, /* str w0, [x11, #8] */
    0x2a0103e2, /* mov w2, w1 */
    0x91001163, /* add x3, x11, #4 */
    0x889ffc61, /* stlr w1, [x3] */
    0x17fffff6, /* b 0 */
};
static const uint32_t patcher[] = {
    /* x10 = f, x11 = data, w4 = b, w5 = nop, w8 = result wanted, x9 = rounds, x12 = wrong */
    0xb9000144, /* 0: str w4, [x10] */
    0xd5033b9f, /* dsb ish */
    0xd5033fdf, /* isb */
    0x11000442, /* add w2, w2, #1 */
    0x889ffd62, /* stlr w2, [x11] */
    0x91001163, /* add x3, x11, #4 */
    0x88dffc61, /* 1: ldar w1, [x3] */
    0x6b02003f, /* cmp w1, w2 */
    0x54ffffc1, /* b.ne 1b */
    0xb9400960, /* ldr w0, [x11, #8] */
    0x6b08001f, /* cmp w0, w8 */
    0x9a8c058c, /* cinc x12, x12, ne */
    0xaa0403e6, /* mov x6, x4 */
    0xaa0503e4, /* mov x4, x5 */
    0xaa0603e5, /* mov x5, x6 */
    0x52000508, /* eor w8, w8, #3 */
    0xf1000529, /* subs x9, x9, #1 */
    0x54fffde1, /* b.ne 0 */
    0xd65f03c0, /* ret */
};
static _Atomic int stop_kicks;
static void *kicks(void *unused) {
    (void)unused;
    while (!atomic_load(&stop_kicks)) usleep(1000), hv_machine_kick_all(&m);
    return NULL;
}
static void *run_cpu(void *arg) { return (void *)(intptr_t)hv_run(arg); }

static void patched_by_another(void) {
    begin();
    hv_cpu_reset_index(&cpus[1], &m, 1);
    memcpy(words(6), patcher, sizeof patcher);
    memcpy(words(PATCH_PAGE), runner, sizeof runner);
    uint32_t *f = words(PATCH_PAGE) + 256;
    f[0] = 0xd503201f, f[1] = 0x52800020, f[2] = 0xd65f03c0, f[3] = 0x52800040, f[4] = 0xd65f03c0;
    for (int i = 0; i < 2; i++) { /* EL1, no MMU: as a kernel that patches itself */
        cpus[i].x[10] = PAGE(PATCH_PAGE) + 1024, cpus[i].x[11] = PAGE(DATA_PAGE), cpus[i].x[2] = 0;
        cpus[i].pc = i ? PAGE(PATCH_PAGE) : PAGE(6);
    }
    cpu.x[4] = 0x14000003 /* b .+12 */, cpu.x[5] = 0xd503201f, cpu.x[8] = 2, cpu.x[9] = ROUNDS, cpu.x[12] = 0;
    cpu.x[30] = PAGE(7), m.stop_pc = PAGE(7);
    pthread_t t, k;
    atomic_store(&stop_kicks, 0);
    pthread_create(&k, NULL, kicks, NULL);
    pthread_create(&t, NULL, run_cpu, &cpus[1]);
    hv_run(&cpu);
    hv_machine_halt(&m, HV_HALT_HOST);
    pthread_join(t, NULL);
    atomic_store(&stop_kicks, 1);
    pthread_join(k, NULL);
    printf("  %llu of %d patches ran as the old code on the other CPU\n", (unsigned long long)cpu.x[12], ROUNDS);
    check(cpu.x[12] == 0 && cpu.x[9] == 0, "a CPU ran old code after another CPU's patch was done");
    hv_machine_free(&m);
}

/* ---- a page that another CPU moves while this one loops in it ---- */

static uint32_t loop_flag_at;
static void *mover(void *root) {
    uint32_t *flag = words(5) + loop_flag_at;
    usleep(2000);
    map((uint64_t)(uintptr_t)root, 0x10000000ull, PAGE(1), RO);
    int r = 0, held = 0; /* as hv_sysreg_sys does it for TLBI VAE1IS */
    while ((r = hv_tlbi_drop_remote_va(&cpu, 0x10000000ull, 1, &held)) == 0) {}
    hv_cpu_sync(NULL, &cpu, r < 0 ? hv_cpu_post_tlbi(&cpu, 0, 8, 3, 1, 1ull << 48 | 0x10000000ull >> 12) : held ? hv_cpu_post(&cpu, 0) : 0);
    __atomic_store_n(flag, 1, __ATOMIC_SEQ_CST);
    return NULL;
}
/* far: the loop also reads a page whose TLB slot is the code's (256 MB on), so the code's own entry is gone. */
static void moved_in_loop(int pic, int far) {
    int bad = 0;
    static const uint32_t loop[] = {
        0xb9400141, /* 0: ldr w1, [x10] */
        0xf9400165, /* ldr x5, [x11] */
        0x34ffffc1, /* cbz w1, 0 */
        0xd5033fdf, /* isb */
        0xd2800020, /* movz x0, #page + 1 */
        0xd65f03c0,
    };
    begin();
    hv_knob[HV_K_PIC] = pic;
    for (int pg = 0; pg < 2; pg++) memcpy(words(pg), loop, sizeof loop), words(pg)[4] = 0xd2800000u | (uint32_t)(pg + 1) << 5;
    uint64_t root = table();
    map(root, STOP_VA, PAGE(8), RO), map(root, 0x20000000ull, PAGE(6), RW), map(root, 0x28008000ull, PAGE(5), RW);
    for (int i = 0; i < 20; i++) {
        map(root, 0x10000000ull, PAGE(0), RO);
        if (cpu.sctlr_el1 & 1) hv_tlb_flush(&cpu);
        enter(root, 1, 0x10000000ull);
        loop_flag_at = (uint32_t)i;
        if (!far) map(root, 0x20000000ull + P, PAGE(6), RW);
        words(5)[100] = 1;
        for (int k = 0; k < 2; k++) { /* so that every exit in the page is chained */
            cpu.x[10] = 0x28008000ull + 400, cpu.x[11] = 0x20000000ull + (far ? 0 : P);
            hv_run(&cpu);
            enter(root, 1, 0x10000000ull);
        }
        cpu.x[10] = 0x28008000ull + 4u * (uint32_t)i;
        pthread_t t;
        pthread_create(&t, NULL, mover, (void *)(uintptr_t)root);
        hv_run(&cpu);
        pthread_join(t, NULL);
        bad += cpu.x[0] != 2;
    }
    char what[120];
    snprintf(what, sizeof what, "a CPU stayed in a page after another CPU's TLBI of it: %d of 20%s, HV_PIC=%d", bad, far ? ", its fetch entry evicted" : "", pic);
    check(!bad, what);
    hv_machine_free(&m);
}

/* ---- a word of data in a page with code: an aligned store is seen whole ---- */

static const uint32_t word_writer[] = {
    0xd63f0140, /* 0: blr x10: the page holds code again, so the next store takes the slow path */
    0xb9000164, /* str w4, [x11] */
    0x2a2403e4, /* mvn w4, w4 */
    0xf1000529, /* subs x9, x9, #1 */
    0x54ffff81, /* b.ne 0 */
    0xd65f0280, /* ret x20 */
};
static const uint32_t word_reader[] = {
    0xb9400161, /* 0: ldr w1, [x11] */
    0x34ffffe1, /* cbz w1, 0 */
    0x2a2103e1, /* mvn w1, w1 */
    0x34ffffa1, /* cbz w1, 0 */
    0x9100058c, /* add x12, x12, #1: neither all zeros nor all ones */
    0x17fffffb, /* b 0 */
};
static void whole_words(void) {
    begin();
    hv_cpu_reset_index(&cpus[1], &m, 1);
    memcpy(words(6), word_writer, sizeof word_writer);
    memcpy(words(7), word_reader, sizeof word_reader);
    words(4)[0] = 0xd65f03c0;
    for (int i = 0; i < 2; i++) cpus[i].x[10] = PAGE(4), cpus[i].x[11] = PAGE(4) + 256, cpus[i].x[12] = 0;
    cpu.x[4] = ~0u, cpu.x[9] = 3000, cpu.x[20] = PAGE(8);
    cpu.pc = PAGE(6), cpus[1].pc = PAGE(7), m.stop_pc = PAGE(8);
    pthread_t t;
    pthread_create(&t, NULL, run_cpu, &cpus[1]);
    hv_run(&cpu);
    hv_machine_halt(&m, HV_HALT_HOST);
    pthread_join(t, NULL);
    printf("  %llu torn words seen in %d stores\n", (unsigned long long)cpus[1].x[12], 3000);
    check(cpus[1].x[12] == 0 && cpu.x[9] == 0, "a store to a page with code was seen in pieces");
    hv_machine_free(&m);
}

/* ---- one address rewritten again and again: its dead translations must not be walked ---- */

static void rewritten(void) {
    begin();
    m.stop_pc = PAGE(8);
    uint32_t wrong = 0, longest = 0;
    for (uint32_t i = 0; i < 3000; i++) {
        uint32_t code[2] = {0xd2800000u | (i & 0xffff) << 5, 0xd65f03c0};
        hv_phys_write(&m, PAGE(0), code, 8);
        cpu.pc = PAGE(0), cpu.x[30] = PAGE(8);
        hv_run(&cpu);
        wrong += cpu.x[0] != (i & 0xffff);
    }
    for (int h = 0; h < HV_BLOCK_HASH; h++) {
        uint32_t n = 0;
        for (HvBlock *b = m.hash[h]; b; b = b->next) n++;
        if (n > longest) longest = n;
    }
    check(!wrong, "rewritten code ran as it was");
    check(longest < 16, "dead translations stay in the block hash");
    hv_machine_free(&m);
}

/* ---- a loop made of returns only: a kick must end it ---- */

static _Atomic int left;
static void *loop_guard(void *unused) {
    (void)unused;
    for (int i = 0; i < 50; i++) usleep(1000), hv_machine_kick_all(&m);
    hv_machine_halt(&m, HV_HALT_HOST);
    for (int i = 0; i < 1000 && !atomic_load(&left); i++) usleep(1000), hv_machine_kick_all(&m);
    if (!atomic_load(&left)) {
        printf("  FAIL a loop of returns cannot be stopped\nCode that changes: stopped\n");
        fflush(stdout);
        _exit(1);
    }
    return NULL;
}
static void return_loop(int pic) {
    begin();
    hv_knob[HV_K_PIC] = pic;
    uint64_t root = table();
    map(root, 0x10000000ull, PAGE(0), RO), map(root, STOP_VA, PAGE(8), RO);
    words(0)[0] = 0x94000001, words(0)[1] = 0xd65f03c0; /* bl .+4; ret */
    pthread_t t;
    enter(root, 1, 0x10000000ull);
    atomic_store(&left, 0);
    pthread_create(&t, NULL, loop_guard, NULL);
    check(hv_run(&cpu) == HV_EXIT_HALT, "a loop of returns");
    atomic_store(&left, 1);
    pthread_join(t, NULL);
    hv_machine_free(&m);
}

/* A thread each: translate.c's place in the code region is per thread, and outlives a machine. */
static void *moves(void *k) {
    int i = (int)(intptr_t)k;
    static const struct { int pic; uint64_t va; const char *what; } t[] = {
        {16, 0x20000000ull, "a process ran another one's page (another address)"}, {16, 0x10000000ull, "a process ran another one's page (the same address)"},
        {0, 0x20000000ull, "HV_PIC=0: a process ran another one's page (another address)"}, {0, 0x10000000ull, "HV_PIC=0: a process ran another one's page (the same address)"}};
    moved_page(t[i].pic, t[i].va, t[i].what);
    return NULL;
}
static void *store_case(void *k) {
    int i = (int)(intptr_t)k;
    each_store((size_t)(i >> 4), i >> 1 & 3, i & 1, i & 8 ? 16 : 0);
    return NULL;
}
static void *patched(void *k) {
    (void)k;
    patched_by_another();
    return NULL;
}
static void *words_apart(void *k) {
    (void)k;
    whole_words();
    return NULL;
}
static void *moves_in_loop(void *k) {
    moved_in_loop((intptr_t)k & 2 ? 16 : 0, (intptr_t)k & 1);
    return NULL;
}
static void *rewrites(void *k) {
    (void)k;
    rewritten();
    return NULL;
}
static void *returns(void *k) {
    return_loop((int)(intptr_t)k);
    return NULL;
}
static void apart(void *(*f)(void *), int k) {
    pthread_t t;
    pthread_attr_t a;
    pthread_attr_init(&a);
    pthread_attr_setstacksize(&a, 8u << 20);
    if (pthread_create(&t, &a, f, (void *)(intptr_t)k)) exit(1);
    pthread_join(t, NULL);
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);
    alarm(120);
    ram = aligned_alloc(P, P * NPAGES), pt = aligned_alloc(P, P * 64);
    for (int i = 0; i < 4; i++) apart(moves, i);
    for (int i = 0; i < (int)(sizeof stores / sizeof stores[0]) << 4; i++)
        if ((i >> 1 & 3) != 3) apart(store_case, i);
    for (int i = 0; i < 4; i++) apart(moves_in_loop, i);
    apart(patched, 0);
    apart(words_apart, 0);
    apart(rewrites, 0);
    apart(returns, 0);
    apart(returns, 16);
    printf("Code that changes: %d checks, %d failures\n", checks, failures);
    return failures != 0;
}
