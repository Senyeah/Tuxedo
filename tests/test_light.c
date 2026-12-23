/* SPDX-License-Identifier: GPL-2.0-or-later */
/* System calls, exception returns and process switches with the MMU on and the kernel in the high half, as in Linux: the
   light path (core/light.c) and the full helper must leave the same state, for any registers, SPSR and target. */
#include <mach/mach_time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "dispatch.h"
#include "exception.h"
#include "machine.h"
#include "mmu.h"

#define PA 0x40000000ull
#define K 0xfffffff000000000ull /* all of RAM, for the kernel */
#define U 0x8000ull             /* the user page */
#define W 0xfffffff010000000ull /* a kernel page that TTBR1 moves */
#define MMIO 0x20000000ull
#define KMMIO 0xfffffff020000000ull
#define SIZE (32u << 20)
#define P_CODE 0x10000u
#define P_USER 0x14000u  /* four of them, one page apart */
#define P_WIN 0x30000u   /* two of them */
#define P_TAB 0x100000u
#define P_IN 0x200000u
#define P_OUT 0x1000000u
#define REC 1024u
#define N 4000

/* One record in: x0-x30, SP_EL0, ELR, SPSR, line, SCTLR, CPACR, then q0-q31 at 512. Out: x0-x30, SP, SP_EL0, ESR, ELR, SPSR,
   DAIF, vector, TPIDR_EL0, PAN, NZCV, SSBS, DIT, then q0-q31. */
__asm__(
    ".arch armv8.5-a\n.text\n.p2align 14\n"
    ".globl _light_code, _light_enter, _light_done, _light_user, _light_kernel, _light_switch, _light_end\n"
    "_light_code:\n"
    ".macro VEC n\n .p2align 7\n msr tpidrro_el0, x29\n mov x29, #\\n\n b 1f\n.endm\n"
    "VEC 0\n VEC 1\n VEC 2\n VEC 3\n VEC 4\n VEC 5\n VEC 6\n VEC 7\n VEC 8\n VEC 9\n VEC 10\n VEC 11\n VEC 12\n VEC 13\n VEC 14\n VEC 15\n"
    ".p2align 7\n"
    "1:  msr contextidr_el1, x29\n"
    "    mrs x29, mdscr_el1\n" /* the record out: a register the engine only stores */
    "    stp x0, x1, [x29]\n stp x2, x3, [x29, #16]\n stp x4, x5, [x29, #32]\n stp x6, x7, [x29, #48]\n"
    "    stp x8, x9, [x29, #64]\n stp x10, x11, [x29, #80]\n stp x12, x13, [x29, #96]\n stp x14, x15, [x29, #112]\n"
    "    stp x16, x17, [x29, #128]\n stp x18, x19, [x29, #144]\n stp x20, x21, [x29, #160]\n stp x22, x23, [x29, #176]\n"
    "    stp x24, x25, [x29, #192]\n stp x26, x27, [x29, #208]\n str x28, [x29, #224]\n str x30, [x29, #240]\n"
    "    mrs x0, tpidrro_el0\n str x0, [x29, #232]\n"
    "    mrs x0, nzcv\n str x0, [x29, #320]\n"
    "    mov x0, sp\n mrs x1, sp_el0\n stp x0, x1, [x29, #248]\n"
    "    mrs x0, esr_el1\n mrs x1, elr_el1\n stp x0, x1, [x29, #264]\n"
    "    mrs x0, spsr_el1\n mrs x1, daif\n stp x0, x1, [x29, #280]\n"
    "    mrs x0, contextidr_el1\n mrs x1, tpidr_el0\n stp x0, x1, [x29, #296]\n"
    "    mrs x0, pan\n str x0, [x29, #312]\n"
    "    mrs x0, ssbs\n mrs x1, dit\n stp x0, x1, [x29, #328]\n"
    "    mrs x0, cpacr_el1\n str x0, [x29, #344]\n mov x0, #0x300000\n msr cpacr_el1, x0\n isb\n"
    "    add x0, x29, #512\n"
    "    stp q0, q1, [x0]\n stp q2, q3, [x0, #32]\n stp q4, q5, [x0, #64]\n stp q6, q7, [x0, #96]\n"
    "    stp q8, q9, [x0, #128]\n stp q10, q11, [x0, #160]\n stp q12, q13, [x0, #192]\n stp q14, q15, [x0, #224]\n"
    "    stp q16, q17, [x0, #256]\n stp q18, q19, [x0, #288]\n stp q20, q21, [x0, #320]\n stp q22, q23, [x0, #352]\n"
    "    stp q24, q25, [x0, #384]\n stp q26, q27, [x0, #416]\n stp q28, q29, [x0, #448]\n stp q30, q31, [x0, #480]\n"
    "    ldr x1, =0xfffffff020000000\n str wzr, [x1]\n" /* the line drops */
    "    add x29, x29, #1024\n msr mdscr_el1, x29\n"
    "_light_enter:\n"
    "    msr spsel, #1\n"
    "    mrs x29, tpidr_el1\n"
    "    ldr x0, [x29, #1016]\n cbz x0, Ldone\n" /* the record's mark */
    "    add x1, x29, #1024\n msr tpidr_el1, x1\n"
    "    ldp x0, x1, [x29, #248]\n msr sp_el0, x0\n msr elr_el1, x1\n"
    "    ldp x0, x1, [x29, #264]\n msr spsr_el1, x0\n ldr x2, =0xfffffff020000000\n str w1, [x2]\n" /* raise the line, or not */
    "    ldp x0, x1, [x29, #280]\n msr sctlr_el1, x0\n msr cpacr_el1, x1\n isb\n"
    "    add x0, x29, #512\n"
    "    ldp q0, q1, [x0, #0]\n ldp q2, q3, [x0, #32]\n ldp q4, q5, [x0, #64]\n ldp q6, q7, [x0, #96]\n"
    "    ldp q8, q9, [x0, #128]\n ldp q10, q11, [x0, #160]\n ldp q12, q13, [x0, #192]\n ldp q14, q15, [x0, #224]\n"
    "    ldp q16, q17, [x0, #256]\n ldp q18, q19, [x0, #288]\n ldp q20, q21, [x0, #320]\n ldp q22, q23, [x0, #352]\n"
    "    ldp q24, q25, [x0, #384]\n ldp q26, q27, [x0, #416]\n ldp q28, q29, [x0, #448]\n ldp q30, q31, [x0, #480]\n"
    "    ldr x0, [x29, #296]\n mov sp, x0\n"
    "    ldp x0, x1, [x29]\n ldp x2, x3, [x29, #16]\n ldp x4, x5, [x29, #32]\n ldp x6, x7, [x29, #48]\n"
    "    ldp x8, x9, [x29, #64]\n ldp x10, x11, [x29, #80]\n ldp x12, x13, [x29, #96]\n ldp x14, x15, [x29, #112]\n"
    "    ldp x16, x17, [x29, #128]\n ldp x18, x19, [x29, #144]\n ldp x20, x21, [x29, #160]\n ldp x22, x23, [x29, #176]\n"
    "    ldp x24, x25, [x29, #192]\n ldp x26, x27, [x29, #208]\n ldr x28, [x29, #224]\n ldr x30, [x29, #240]\n"
    "    ldr x29, [x29, #232]\n"
    "    eret\n"
    "_light_done:\nLdone: b .\n"
    ".p2align 4\n"
    "_light_kernel:\n svc #0x77\n nop\n mrs x3, nzcv\n svc #0x1234\n nop\n adc x5, x6, x7\n svc #0xffff\n nop\n"
    /* Linux's switch (TCR.A1), then a call into the page TTBR1 moves. x0: TTBR0, x1: TTBR1 with the ASID, x2: the empty table,
       x3: the kernel page to call or 0. Then to EL0. */
    ".p2align 4\n"
    "_light_switch:\n"
    "    mrs x29, tpidr_el1\n ldr x0, [x29], #32\n cbz x0, Ldone\n ldp x1, x2, [x29, #-24]\n ldr x3, [x29, #-8]\n msr tpidr_el1, x29\n"
    "    msr ttbr0_el1, x2\n isb\n msr ttbr1_el1, x1\n isb\n msr ttbr0_el1, x0\n isb\n"
    "    mrs x4, ttbr0_el1\n mrs x5, ttbr1_el1\n mov x7, #0\n mov x9, #0\n cbz x3, 2f\n blr x3\n"
    "    eor x8, x5, x27\n add x3, x3, #16\n blr x3\n msr ttbr1_el1, x5\n isb\n"
    "2:  mrs x29, mdscr_el1\n stp x4, x5, [x29], #16\n add x7, x7, x9, lsl #8\n str x7, [x29], #16\n msr mdscr_el1, x29\n"
    "    ldr x6, =0x8000\n msr elr_el1, x6\n msr spsr_el1, xzr\n eret\n"
    ".ltorg\n"
    ".p2align 14\n"
    "_light_user:\n svc #0x10\n nop\n mrs x1, nzcv\n add x2, x2, x3\n svc #0x11\n fadd d0, d1, d2\n svc #0x12\n nop\n"
    ".p2align 14\n"
    "_light_end:\n");
extern const char light_code[], light_enter[], light_done[], light_user[], light_kernel[], light_switch[], light_end[];

static HvMachine m;
static HvCpu cpu;
static uint8_t *ram;
static uint32_t tab_next;
static int failures, checks;

static void check(const char *what, uint64_t got, uint64_t want) {
    checks++;
    if (got != want && failures++ < 20) printf("  FAIL %s: %llx, expected %llx\n", what, (unsigned long long)got, (unsigned long long)want);
}

static uint64_t rnd(void) {
    static uint64_t s = 88172645463325252ull;
    s ^= s << 13, s ^= s >> 7, s ^= s << 17;
    return s;
}

static uint64_t table(void) {
    uint64_t t = PA + P_TAB + tab_next;
    tab_next += 0x4000;
    return t;
}

/* 36-bit, 16 KB: level 2 has 2048 entries of 32 MB. */
static void map(uint64_t root, uint64_t va, uint64_t pa, uint64_t attr) {
    uint64_t *l2 = (uint64_t *)(ram + (root - PA)) + ((va >> 25) & 2047);
    if (!*l2) *l2 = table() | 3;
    uint64_t *l3 = (uint64_t *)(ram + ((*l2 & 0xffffffffc000ull) - PA));
    l3[(va >> 14) & 2047] = pa | attr | 1 << 10 | 3;
}

static void mmio_write(void *o, uint64_t off, uint64_t v, unsigned size) { /* the interrupt line, as the GIC sets it */
    (void)o, (void)off, (void)size;
    m.percpu[0].irq_line = v & 1;
    if (v & 1) cpu.exit_req = 1;
}

static uint64_t kva(const char *sym) { return K + P_CODE + (uint64_t)(sym - light_code); }

static uint64_t root0, root1, empty, spaces[4], windows[2];

static void setup(void) {
    hv_cpu_reset(&cpu, &m);
    cpu.mair_el1 = 0xff;
    cpu.tcr_el1 = 28 | 2u << 14 | 28u << 16 | 1u << 22 | 1u << 30 | 5ull << 32 | 1ull << 36;
    cpu.sctlr_el1 |= 1;
    cpu.cpacr_el1 = 3 << 20;
    cpu.ttbr0_el1 = root0;
    cpu.ttbr1_el1 = root1 | 5ull << 48;
    hv_ijc_switch(&cpu);
    cpu.vbar_el1 = K + P_CODE;
    cpu.tpidr_el1 = K + P_IN;
    cpu.mdscr_el1 = K + P_OUT;
    m.percpu[0].irq_line = 0;
}

static int run(const char *entry, int full, uint8_t *out, size_t n) {
    setup();
    memset(ram + P_OUT, 0, n);
    m.no_fast_resume = full;
    cpu.pc = kva(entry);
    cpu.x[27] = windows[0] ^ windows[1];
    m.stop_pc = kva(light_done);
    m.stats.fast_resumes = 0;
    int r = hv_run(&cpu);
    if (r != HV_EXIT_HALT) printf("  FAIL run: %d at %llx esr %llx far %llx elr %llx\n", r, (unsigned long long)cpu.pc, (unsigned long long)cpu.esr_el1,
                                  (unsigned long long)cpu.far_el1, (unsigned long long)cpu.elr_el1), failures++;
    memcpy(out, ram + P_OUT, n);
    return r == HV_EXIT_HALT;
}

/* Random states through ERET, a few instructions, and an SVC, FP trap or interrupt. */
static void states(void) {
    static const int user[] = {0, 4, 8, 16, 20, 24}, kern[] = {0, 4, 8, 12, 20, 24};
    static uint8_t a[N * REC], b[N * REC];
    for (int i = 0; i < N; i++) {
        uint64_t *r = (uint64_t *)(ram + P_IN + (size_t)i * REC);
        for (unsigned k = 0; k < REC / 8; k++) r[k] = rnd();
        int el0 = rnd() % 4 != 0;
        r[32] = el0 ? U + (uint64_t)user[rnd() % 6] : kva(light_kernel) + (uint64_t)kern[rnd() % 6];
        r[31] = rnd() & ~15ull;
        r[37] = rnd() & ~15ull;
        uint64_t flags = rnd() & (0xf0000000ull | 0xfull << 6 | 1ull << 22 | 1ull << 23 | 1ull << 24 | 1ull << 12 | 1ull << 25);
        r[33] = flags | (el0 ? 0 : rnd() % 8 == 0 ? 9 : rnd() % 2 ? 5 : 4); /* at times an illegal return, to EL2 */
        r[34] = rnd() % 4 == 0;
        r[35] = (0x30d00801ull & ~(1ull << 23)) | (rnd() & 1ull << 23) | (rnd() & 1ull << 44);
        r[36] = (rnd() % 4 ? 3ull : 1ull) << 20;
        r[127] = 1;
    }
    ((uint64_t *)(ram + P_IN + (size_t)N * REC))[127] = 0;
    m.stats_interval = 1 << 20;
    if (!run(light_enter, 1, b, sizeof b)) return;
    static HvCpu full;
    memcpy(&full, &cpu, offsetof(HvCpu, tlb));
    check("the full helper ran", m.stats.fast_resumes, 0);
    if (!run(light_enter, 0, a, sizeof a)) return;
    check("the light path ran", m.stats.fast_resumes > N, 1);
    printf("states: %llu resumed in place of %d\n", (unsigned long long)m.stats.fast_resumes, 2 * N);
    int kinds[4] = {0};
    for (int i = 0; i < N; i++) {
        const uint64_t *in = (uint64_t *)(ram + P_IN + (size_t)i * REC), *x = (uint64_t *)(a + (size_t)i * REC), *y = (uint64_t *)(b + (size_t)i * REC);
        for (unsigned k = 0; k < REC / 8; k++) {
            checks++;
            if (x[k] != y[k] && failures++ < 20)
                printf("  FAIL record %d word %u: light %llx full %llx (spsr %llx elr %llx line %llx)\n", i, k, (unsigned long long)x[k],
                       (unsigned long long)y[k], (unsigned long long)in[33], (unsigned long long)in[32], (unsigned long long)in[34]);
        }
        /* And against the architecture. */
        int el0 = !(in[33] & 15), irq = in[34] && !(in[33] & 1 << 7), h = (in[33] & 1) != 0;
        uint64_t at = in[32], spsr = x[35];
        if (irq) check("interrupt before the first instruction", x[34], at), kinds[0]++;
        else if (x[33] >> 26 == 0x15) kinds[1]++;
        else check("FP trap", el0 && x[33] >> 26 == 7 && in[36] == 1 << 20, 1), kinds[2]++;
        check("vector", x[37], (uint64_t)(el0 ? 8 : h ? 4 : 0) + (irq ? 1 : 0));
        if (at == U || irq) check("NZCV", spsr >> 28, in[33] >> 28 & 15);
        check("SPSR", spsr & 0x3c003cfull, (in[33] & 0x3c003c0ull) | (el0 ? 0 : 4 | h));
        check("DAIF on entry", x[36], 0x3c0);
        check("PAN on entry", x[39] >> 22 & 1, !(in[35] >> 23 & 1) || (in[33] >> 22 & 1));
        check("SSBS on entry", x[41] >> 12 & 1, in[35] >> 44 & 1);
        check("DIT kept", x[42] >> 24 & 1, in[33] >> 24 & 1);
        check("SP_EL1", x[31], in[37]);
        check("SP_EL0", x[32], in[31]);
        check("x15", x[15], in[15]);
        check("x7", x[7], in[7]);
        for (int q = 2; q < 64; q++) check("SIMD", x[64 + q], in[64 + q]);
    }
    printf("states: %d interrupts, %d system calls, %d FP traps\n", kinds[0], kinds[1], kinds[2]);
    if (memcmp(&full.sctlr_el1, &cpu.sctlr_el1, 24) || full.sp != cpu.sp || full.sp_el0 != cpu.sp_el0 || full.sp_el1 != cpu.sp_el1 || full.daif != cpu.daif ||
        full.elr_el1 != cpu.elr_el1 || full.spsr_el1 != cpu.spsr_el1 || full.pstate_extra != cpu.pstate_extra || full.excl_addr != cpu.excl_addr)
        printf("  FAIL the CPUs end differently\n"), failures++;
}

/* Four processes with other code at the same address, and two kernel tables with other code at one kernel address. */
static void switches(int full) {
    static uint8_t a[N * REC];
    uint64_t *in = (uint64_t *)(ram + P_IN);
    static int as[N], ws[N];
    for (int i = 0; i < N; i++) {
        as[i] = (int)(rnd() % 4), ws[i] = (int)(rnd() % 3) - 1;
        in[i * 4] = spaces[as[i]];
        in[i * 4 + 1] = windows[ws[i] > 0] | (uint64_t)(0x20 + as[i]) << 48 | (rnd() & 1 && i > N / 2);
        in[i * 4 + 2] = empty;
        in[i * 4 + 3] = ws[i] < 0 ? 0 : W;
    }
    in[N * 4] = 0;
    /* The vector: note ESR and go for the next. */
    uint32_t *vec = (uint32_t *)(ram + P_CODE + 0x400), old[8];
    memcpy(old, vec, sizeof old);
    vec[0] = 0xd530025d; /* mrs x29, mdscr_el1 */
    vec[1] = 0xd538521e; /* mrs x30, esr_el1 */
    vec[2] = 0xf81f83be; /* str x30, [x29, #-8] */
    vec[3] = 0x14000000u | ((uint32_t)((light_switch - (light_code + 0x40c)) / 4) & 0x3ffffff);
    hv_dma_written(&m, PA + P_CODE, 0x4000);
    int ok = run(light_switch, full, a, N * 32);
    if (ok)
        for (int i = 0; i < N; i++) {
            const uint64_t *o = (uint64_t *)(a + i * 32);
            check("TTBR0 read back", o[0], in[i * 4]);
            check("TTBR1 read back", o[1], in[i * 4 + 1]);
            check("the kernel page of this TTBR1", o[2], ws[i] < 0 ? 0 : (uint64_t)(ws[i] + 1) | (uint64_t)(2 - ws[i]) << 8);
            check("the process of this ASID", o[3] & 0xffff, (uint64_t)(0x10 + 0x100 * as[i]));
        }
    memcpy(vec, old, sizeof old);
    hv_dma_written(&m, PA + P_CODE, 0x4000);
}

/* Each counter form against the others, with an offset. */
static void counters(void) {
    static const uint32_t prog[] = {
        0xd53be041, 0xd53be0c2, 0xd53be043, /* mrs x1, cntvct_el0; x2, cntvctss_el0; x3, cntvct_el0 */
        0xd53be024, 0xd53be0a5, 0xd53be026, /* mrs x4, cntpct_el0; x5, cntpctss_el0; x6, cntpct_el0 */
        0x14000000};
    memcpy(ram + P_USER + 0x100, prog, sizeof prog);
    hv_dma_written(&m, PA + P_USER, 0x4000);
    for (int el = 0; el < 2; el++) {
        for (int i = 0; i < 300; i++) {
            setup();
            if (el) cpu.pc = K + P_USER + 0x100;
            else cpu.pc = U + 0x100, hv_sp_switch(&cpu, 0, 0);
            cpu.cntkctl_el1 = 3, cpu.el0_cnt = 3;
            cpu.cntvoff = mach_absolute_time() - 5000000;
            m.stop_pc = cpu.pc + 24;
            uint64_t p0 = mach_absolute_time();
            hv_run(&cpu);
            uint64_t p1 = mach_absolute_time();
            check("CNTVCTSS between two CNTVCT", cpu.x[1] <= cpu.x[2] && cpu.x[2] <= cpu.x[3], 1);
            check("CNTVCT has the offset", cpu.x[1] >= p0 - cpu.cntvoff && cpu.x[3] <= p1 - cpu.cntvoff, 1);
            check("CNTPCTSS between two CNTPCT", cpu.x[4] <= cpu.x[5] && cpu.x[5] <= cpu.x[6] && cpu.x[4] >= p0 && cpu.x[6] <= p1, 1);
        }
    }
}

int main(void) {
    alarm(120);
    setvbuf(stdout, NULL, _IONBF, 0);
    ram = aligned_alloc(16384, SIZE);
    memset(ram, 0, SIZE);
    if (hv_machine_init(&m, 16 << 20)) return 1;
    hv_machine_add_ram(&m, PA, SIZE, ram, 0);
    hv_machine_add_mmio(&m, MMIO, 0x4000, NULL, NULL, mmio_write, "line");
    memcpy(ram + P_CODE, light_code, 0x4000);
    for (int i = 0; i < 4; i++) {
        uint32_t *w = (uint32_t *)(ram + P_USER + i * 0x4000);
        memcpy(w, light_user, 0x4000);
        for (int k = 0; k < 8; k++)
            if ((w[k] & 0xffe0001f) == 0xd4000001) w[k] += (uint32_t)(0x100 * i) << 5;
    }
    for (int i = 0; i < 2; i++) {
        uint32_t *w = (uint32_t *)(ram + P_WIN + i * 0x4000);
        w[0] = 0xd2800007u | (uint32_t)(i + 1) << 5; /* mov x7, #(i + 1); ret */
        w[1] = 0xd65f03c0;
        w[4] = 0xd5182028; /* msr ttbr1_el1, x8: this page is the other one from here on */
        w[5] = 0xd5033fdf; /* isb */
        w[6] = 0xd2800009u | (uint32_t)(i + 1) << 5; /* mov x9, #(i + 1); ret */
        w[7] = 0xd65f03c0;
    }
    root0 = table(), root1 = table(), empty = table(), windows[1] = table();
    windows[0] = root1;
    for (uint64_t o = 0; o < SIZE; o += 0x4000) map(root1, K + o, PA + o, 1ull << 54);
    map(root1, KMMIO, MMIO, 1ull << 54 | 1ull << 53);
    memcpy(ram + (windows[1] - PA), ram + (root1 - PA), 0x4000);
    for (int i = 0; i < 2; i++) {
        uint64_t *l2 = (uint64_t *)(ram + (windows[i] - PA)) + ((W >> 25) & 2047);
        *l2 = 0; /* not the shared one */
        map(windows[i], W, PA + P_WIN + (uint64_t)i * 0x4000, 1ull << 54);
    }
    map(root0, U, PA + P_USER, 3 << 6 | 1ull << 53 | 1 << 11);
    for (int i = 0; i < 4; i++) spaces[i] = table(), map(spaces[i], U, PA + P_USER + (uint64_t)i * 0x4000, 3 << 6 | 1ull << 53 | 1 << 11);

    for (int k = 0; k < 3; k++) states();
    for (int k = 0; k < 4; k++) switches(k & 1);
    counters();
    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}
