/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Random loads and stores around page ends, on SP and on other registers, each program run through the C slow path and
   then through each kind of fast path: registers and memory must come out the same. Every page has its own host addend,
   so an access that uses another page's shows. In every other pair of programs some pages are read-only or not there: the
   abort, and what the instruction left, must be the same too. MEMFUZZ=programs[:seed] runs more.
   Then every kind of access and branch at addresses that no page can have: near the values that mark an empty TLB entry, not
   canonical, with a tag in the top byte. The guest gets the abort that the page walk gives, and the host never faults. */
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "dispatch.h"
#include "machine.h"
#include "mmu.h"

#define PAGE_SZ 16384u
#define PAGES 8
#define RAM_PA 0x40000000ull
#define CODE_VA 0x10000000ull
#define STOP_VA 0x10004000ull
#define DATA_VA 0x20000000ull
#define PT_PA 0x80000000ull
#define NINSN 100

static HvMachine m;
static HvCpu cpu;
static uint8_t *ram, *pt;
static uint64_t rng;
static const int order[PAGES] = {3, 6, 0, 5, 1, 7, 2, 4};

static uint64_t rnd(void) {
    rng ^= rng << 13, rng ^= rng >> 7, rng ^= rng << 17;
    return rng;
}
static uint32_t upto(uint32_t n) { return (uint32_t)(rnd() >> 20) % n; }

static uint8_t *page(int i) { return ram + (size_t)(i + 1) * 3 * PAGE_SZ; } /* data page i of guest RAM; page 0 is code */

static void map_as(uint64_t va, uint64_t pa, uint64_t bits) { /* 36-bit VA, 16 KB pages: two levels */
    uint64_t *l2 = (uint64_t *)pt;
    uint64_t *e = &l2[va >> 25 & 0x7ff];
    static int used;
    if (!(*e & 1)) *e = (PT_PA + (uint64_t)++used * PAGE_SZ) | 3;
    uint64_t *l3 = (uint64_t *)(pt + ((*e & 0xffffffffc000ull) - PT_PA));
    l3[va >> 14 & 0x7ff] = bits ? pa | 3u << 8 | 1u << 10 | bits : 0;
}
#define RW (3u | 1u << 6)
#define RO (3u | 3u << 6)
static void map(uint64_t va, uint64_t pa) { map_as(va, pa, RW); }

/* Data registers: x3 to x17, x19 to x29 and x30; bases: SP, x0 to x2. */
static uint32_t data_reg(void) {
    uint32_t r = 3 + upto(28);
    return r == 18 && upto(2) ? 6 : r;
}

static uint32_t one_insn(void) {
    static const uint32_t base_of[8] = {31, 31, 31, 31, 31, 0, 1, 2};
    uint32_t rn = base_of[upto(8)] << 5, rt = data_reg(), rt2 = data_reg(), load = upto(2);
    while (rt2 == rt) rt2 = data_reg();
    int32_t off = (int32_t)upto(160) - 80; /* the bases are near page ends */
    switch (upto(9)) {
    case 0: case 1: { /* LDR/STR (unsigned offset) */
        uint32_t size = upto(4);
        return size << 30 | 0x39000000u | load << 22 | upto(200 >> size) << 10 | rn | rt;
    }
    case 2: { /* LDUR/STUR */
        uint32_t size = upto(4);
        return size << 30 | 0x38000000u | load << 22 | ((uint32_t)off & 0x1ff) << 12 | rn | rt;
    }
    case 3: case 4: { /* LDP/STP of X or W */
        uint32_t x = upto(2);
        return x << 31 | 0x29000000u | load << 22 | ((uint32_t)(upto(24)) - 8u & 0x7f) << 15 | rt2 << 10 | rn | rt;
    }
    case 5: { /* pre- or post-index by 16 and back, so SP stays aligned */
        uint32_t pre = upto(2), up = upto(2);
        return 0xa8800000u | pre << 24 | load << 22 | (up ? 2u : 0x7eu) << 15 | rt2 << 10 | rn | rt;
    }
    case 6: { /* STR/LDR Q, D or S */
        static const uint32_t op[3] = {0x3d800000u, 0xfd000000u, 0xbd000000u};
        uint32_t k = upto(3);
        return op[k] | load << 22 | upto(12) << 10 | rn | upto(32);
    }
    case 7: { /* LDP/STP Q */
        uint32_t a = upto(32);
        return 0xad000000u | load << 22 | (upto(10) - 4u & 0x7f) << 15 | ((a + 1) & 31) << 10 | rn | a;
    }
    default: /* move SP by up to 128 bytes, to where it began or away */
        return (upto(2) ? 0x910003ffu : 0xd10003ffu) | (upto(9) * 16) << 10;
    }
}

typedef struct { uint64_t x[31], sp, esr, far, elr; __uint128_t v[32]; uint8_t mem[PAGES][PAGE_SZ]; } Result;

static int run(const uint32_t *code, int n, uint64_t seed, int el, Result *out) {
    memcpy(ram, code, (size_t)n * 4);
    hv_flush_blocks(&m);
    rng = seed;
    for (int i = 0; i < PAGES; i++)
        for (uint32_t k = 0; k < PAGE_SZ; k += 8) {
            uint64_t v = rnd();
            memcpy(page(order[i]) + k, &v, 8);
        }
    hv_cpu_reset(&cpu, &m);
    cpu.cpacr_el1 = 3u << 20;
    cpu.mair_el1 = 0xff;
    cpu.tcr_el1 = 28 | 2u << 14 | 1u << 23 | 5ull << 32;
    cpu.ttbr0_el1 = PT_PA;
    cpu.sctlr_el1 |= 1;
    cpu.el = (uint32_t)el, cpu.spsel = el ? 1 : 0;
    hv_tlb_flush(&cpu);
    for (int r = 0; r < 31; r++) cpu.x[r] = rnd();
    for (int r = 0; r < 32; r++) cpu.v[r] = (__uint128_t)rnd() << 64 | rnd();
    for (int r = 0; r < 3; r++) cpu.x[r] = DATA_VA + PAGE_SZ * (1 + (uint64_t)upto(PAGES - 2)) - 200 + upto(260);
    cpu.sp = DATA_VA + PAGE_SZ * (1 + (uint64_t)upto(PAGES - 2)) - 256 + 16 * (uint64_t)upto(20);
    cpu.pc = CODE_VA;
    cpu.vbar_el1 = STOP_VA;
    m.stop_pc = STOP_VA + (el ? 0x200 : 0x400); /* where an abort goes too; in another page, so that EL0's blocks are address-free (HV_BLOCK_PIC) */
    if (hv_run(&cpu) != HV_EXIT_HALT || cpu.pc != m.stop_pc) return -1;
    memcpy(out->x, cpu.x, sizeof out->x);
    out->sp = !el && cpu.el ? cpu.sp_el0 : cpu.sp; /* an abort switched to SP_EL1 */
    out->esr = cpu.esr_el1, out->far = cpu.far_el1, out->elr = cpu.elr_el1;
    memcpy(out->v, cpu.v, sizeof out->v);
    for (int i = 0; i < PAGES; i++) memcpy(out->mem[i], page(order[i]), PAGE_SZ);
    return 0;
}

/* ---- addresses that no page has ---- */

typedef struct { uint32_t pre, insn; int branch, sp; } Odd; /* the address is in x1, x30 or SP */
static const Odd odd[] = {
    {0, 0x39400020u, 0, 0}, {0, 0x39000020u, 0, 0}, {0, 0x79400020u, 0, 0}, {0, 0xb9000020u, 0, 0}, {0, 0xf9400020u, 0, 0}, {0, 0xf9000020u, 0, 0}, /* ldr, str */
    {0, 0x3dc00020u, 0, 0}, {0, 0x3d800020u, 0, 0}, {0, 0xf9400420u, 0, 0}, {0, 0xf85f8020u, 0, 0}, {0, 0xf8408c20u, 0, 0}, {0, 0xf8627820u, 0, 0}, /* q, offsets, pre-index, register */
    {0, 0xa9400c20u, 0, 0}, {0, 0xa9000c20u, 0, 0}, {0, 0xad400420u, 0, 0}, {0, 0xad000420u, 0, 0}, {0, 0xf8400820u, 0, 0}, {0, 0xf8000820u, 0, 0}, /* ldp, stp, ldtr, sttr */
    {0, 0x394003e0u, 0, 1}, {0, 0x390003e0u, 0, 1}, {0, 0x790003e0u, 0, 1}, {0, 0xb94003e0u, 0, 1}, {0, 0xf94003e0u, 0, 1}, {0, 0xf90003e0u, 0, 1}, /* on SP */
    {0, 0xf90007e0u, 0, 1}, {0, 0x3dc003e0u, 0, 1}, {0, 0xa94003e2u | 3 << 10, 0, 1}, {0, 0xa90003e2u | 3 << 10, 0, 1}, {0, 0xa9bf0fe2u, 0, 1}, {0, 0xad0007e0u, 0, 1},
    {0, 0xc8dffc20u, 0, 0}, {0, 0xc89ffc20u, 0, 0}, {0, 0x08dffc20u, 0, 0}, {0, 0xc85f7c20u, 0, 0}, {0xc85f7c20u, 0xc8027c20u, 0, 0}, {0, 0x085f7c20u, 0, 0}, /* ldar, stlr, ldxr, stxr */
    {0, 0xc87f0c20u, 0, 0}, {0, 0xc8e0fc23u, 0, 0}, {0, 0x08a07c23u, 0, 0}, {0, 0x48227c24u, 0, 0}, {0, 0xf8200023u, 0, 0}, {0, 0xb8208023u, 0, 0}, {0, 0x38bfc020u, 0, 0}, /* ldxp, cas, casp, ldadd, swp, ldapr */
    {0, 0x4c407c20u, 0, 0}, {0, 0x4c002020u, 0, 0}, {0, 0x4d408420u, 0, 0}, {0, 0xd50b7421u, 0, 0}, {0, 0xd50b7a21u, 0, 0}, {0, 0xd50b7521u, 0, 0}, {0, 0xf9800020u, 0, 0}, /* ld1, st1, dc zva, dc cvac, ic ivau, prfm */
    {0, 0x99400020u, 0, 0}, {0, 0xd9000020u, 0, 0}, {0, 0x19401020u, 0, 0}, {0, 0xc8e0a823u, 0, 0}, {0, 0x48220424u, 0, 0}, /* ldapur, stlur; cas and casp with a field that must be all ones */
    {0, 0xd61f0020u, 1, 0}, {0, 0xd63f0020u, 1, 0}, {0, 0xd65f03c0u, 1, 0}, {0, 0xd65f0020u, 1, 0}, /* br, blr, ret, ret x1 */
};
#define NODD (int)(sizeof odd / sizeof odd[0])
#define NADDR 160
typedef struct { uint64_t esr, far, elr, sp, x[31]; int end; } OddResult;
static volatile int at_way, at_odd;
static volatile uint64_t at_addr;

static void host_fault(int sig) {
    char b[160];
    int n = snprintf(b, sizeof b, sig == SIGALRM ? "  FAIL the CPU is stuck (signal %d): way %d, instruction %08x at %llx\n"
                                              : "  FAIL the host's CPU faulted (signal %d): way %d, instruction %08x at %llx\n", sig, at_way, at_odd < 0 ? 0 : odd[at_odd].insn,
                     (unsigned long long)at_addr);
    write(1, b, (size_t)n);
    _exit(1);
}

/* Addresses, some made from the CPU's own salts: those are where a lookup's tag would be an empty entry's, or another process's. */
static uint64_t odd_address(int i, int el) {
    static const uint64_t base[] = {0x8080808080808080ull, 0x8080808000000000ull | 0x1000ull << 26, 0x8080808000000000ull | 0x3000ull << 14, 0x8080808000000000ull | 0x1000ull << 14,
                                    0x0001000000000000ull, 0x0000800000000000ull, 0xffff000000000000ull - 0x4000, 0x007f000000000000ull, 0xff7f800000000000ull, 0ull - 0x4000, 0};
    static const int32_t step[] = {0, 8, -8, -16, 0x3ff0, 0x3fff, 0x4000, 1};
    uint64_t code = CODE_VA + 4 * PAGE_SZ, k = (uint64_t)i % 16;
    if (i == 87) return DATA_VA + PAGE_SZ + 13; /* a page there is: not aligned, and over a 16-byte line */
    if (i < 88) return base[i / 8] + (uint64_t)(int64_t)step[i % 8];
    if (i < 104) return (DATA_VA + PAGE_SZ + 16 * k) | (k + 1) << (k & 1 ? 56 : 48); /* a page there is, with bits set above it */
    if (i < 120) return code | (k + 1) << (k & 1 ? 56 : 48);
    if (i < 136) return (cpu.ijc_salt[k & 1] + ((k >> 1) << 48)) ^ (k & 8 ? code : 0);
    if (i < 152) return (cpu.ret_salt[k & 1] - ((k >> 1) << 48)) ^ (k & 8 ? code : 0);
    return el ? 0xffff800000000000ull + 0x4000 * k : rnd() | 1ull << 60;
}

static int odd_addresses(int quick) {
    /* 0: the reference: the C path, no branch cache. */
    static const struct { int slow, chain, window, groups, pic; } way[] = {{1, 0, 0, 0, 0}, {0, 1, 1, 0, 0}, {0, 1, 0, 0, 0}, {0, 1, 1, 0, 1}, {0, 1, 1, 1, 0}, {1, 1, 0, 0, 1}};
    static OddResult want[NODD][NADDR];
    static uint64_t addr[NODD][NADDR];
    int failures = 0, cases = 0;
    static char stack[65536]; /* SP is the guest's while a block runs */
    sigaltstack(&(stack_t){.ss_sp = stack, .ss_size = sizeof stack}, NULL);
    struct sigaction sa = {.sa_handler = host_fault, .sa_flags = SA_ONSTACK};
    sigaction(SIGSEGV, &sa, NULL), sigaction(SIGBUS, &sa, NULL), sigaction(SIGILL, &sa, NULL), sigaction(SIGALRM, &sa, NULL);
    fflush(stdout);
    uint32_t *code = (uint32_t *)ram;
    for (int el = 0; el < 2; el++)
        for (int tbi = 0; tbi < 2; tbi++)
            for (int w = 0; w < (int)(sizeof way / sizeof way[0]) && failures < 8; w++) {
                /* Two instructions at each quarter of 256 bytes, then SVC; more code in another page, to be a branch's target. */
                alarm(60);
                memset(ram, 0, PAGE_SZ * 2);
                for (int k = 0; k < NODD; k++) {
                    code[k * 4] = odd[k].pre ? odd[k].pre : 0xd503201fu;
                    code[k * 4 + 1] = odd[k].insn, code[k * 4 + 2] = 0xd4000001u;
                }
                code[1024] = 0x94000002u, code[1025] = 0xd4000001u, code[1026] = 0xd65f03c0u; /* bl +8; svc; ret */
                *(uint64_t *)pt = 0;
                for (int i = 0; i < PAGES; i++) map_as(DATA_VA + (uint64_t)i * PAGE_SZ, RAM_PA + (uint64_t)(page(order[i]) - ram), RW | 3ull << 53); /* no code there */
                map_as(CODE_VA, RAM_PA, el ? 3 : RO), map_as(CODE_VA + 4 * PAGE_SZ, RAM_PA, el ? 3 : RO);
                hv_flush_blocks(&m);
                m.slow_mem = way[w].slow, m.chain = way[w].chain;
                hv_knob[HV_K_SPWIN] = way[w].window, hv_knob[HV_K_GROUPS] = way[w].groups, hv_knob[HV_K_PIC] = way[w].pic ? 16 : 0;
                hv_knob[HV_K_SUPERBLOCKS] = hv_knob[HV_K_MOVIMM] = 0;
                hv_cpu_reset(&cpu, &m);
                cpu.cpacr_el1 = 3u << 20, cpu.mair_el1 = 0xff, cpu.tcr_el1 = 28 | 2u << 14 | 1u << 23 | 5ull << 32 | (uint64_t)tbi << 37 | (uint64_t)tbi << 38;
                cpu.ttbr0_el1 = PT_PA, cpu.sctlr_el1 |= 1 | 1u << 14 | 1u << 15 | 1u << 26, cpu.vbar_el1 = STOP_VA;
                hv_tlb_flush(&cpu);
                m.stop_pc = STOP_VA + (el ? 0x200 : 0x400);
                for (int k = 0; k < NODD; k++)
                    for (int i = 0; i < NADDR; i += quick && !odd[k].branch && i > 87 ? 5 : 1) {
                        if (!w) rng = (uint64_t)(k * 1000 + i) * 0x9e3779b97f4a7c15ull | 1;
                        if (i % 40 == 0) { /* a good call and accesses first, so the caches hold something; then often nothing */
                            cpu.el = (uint32_t)el, cpu.spsel = (uint32_t)el, cpu.pc = CODE_VA + 4096, cpu.sp = DATA_VA + 256;
                            at_odd = -1, at_way = w, hv_run(&cpu);
                            if (i % 80 == 0) hv_tlb_flush_va(&cpu, DATA_VA);
                        }
                        if (!w || (i >= 120 && i < 152)) addr[k][i] = odd_address(i, el); /* the salts are each way's own */
                        uint64_t a = addr[k][i];
                        OddResult r = {0};
                        cpu.el = (uint32_t)el, cpu.spsel = (uint32_t)el, cpu.pc = CODE_VA + (uint64_t)k * 16;
                        cpu.pstate_extra = 0, cpu.esr_el1 = cpu.far_el1 = cpu.elr_el1 = 0;
                        for (int x = 0; x < 31; x++) cpu.x[x] = x == 2 ? 0 : 0x1111111111111111ull * (uint64_t)(x & 15);
                        cpu.x[1] = cpu.x[30] = a, cpu.sp = odd[k].sp ? a : DATA_VA + 512;
                        memset(page(order[0]), 0x5a, 2048), memset(page(order[1]), 0xa5, 2048); /* what earlier stores left */
                        at_way = w, at_odd = k, at_addr = a;
                        r.end = hv_run(&cpu);
                        r.esr = cpu.esr_el1, r.far = cpu.far_el1, r.elr = cpu.elr_el1, r.sp = el ? cpu.sp : cpu.sp_el0;
                        memcpy(r.x, cpu.x, sizeof r.x);
                        if (odd[k].pre && r.esr >> 26 != 0x15) r.x[2] = 0; /* a STXR that aborts: its status register holds the LDXR's value (translate_excl) */
                        cases++;
                        if (!w) { want[k][i] = r; continue; }
                        if (i >= 120 && i < 152) { /* the reference had other addresses here: this is an abort, or a page there is */
                            HvWalk wk;
                            hv_mmu_walk(&cpu, a, odd[k].branch ? HV_ACC_EXEC : HV_ACC_READ, el, &wk);
                            int aligned = !(a & 3), no_access = (odd[k].insn >> 24) == 0xd5 || odd[k].insn == 0xf9800020u;
                            if (wk.fsc && r.end == HV_EXIT_HALT && r.esr >> 26 && !no_access && (odd[k].branch && !aligned ? r.esr >> 26 != 0x22 : r.far - a + 64 > 128 || (r.esr >> 26 | 5) != 0x25)) {
                                if ((r.esr & 0x3f) != 0x21) printf("  FAIL el%d tbi%d way %d, %08x at %llx: esr %llx far %llx\n", el, tbi, w, odd[k].insn, (unsigned long long)a, (unsigned long long)r.esr, (unsigned long long)r.far), failures++;
                            }
                            continue;
                        }
                        if (memcmp(&want[k][i], &r, sizeof r) && failures++ < 8)
                            printf("  FAIL el%d tbi%d way %d, %08x at %llx: esr %llx far %llx elr %llx sp %llx, not %llx %llx %llx %llx\n", el, tbi, w, odd[k].insn, (unsigned long long)a,
                                   (unsigned long long)r.esr, (unsigned long long)r.far, (unsigned long long)r.elr, (unsigned long long)r.sp, (unsigned long long)want[k][i].esr,
                                   (unsigned long long)want[k][i].far, (unsigned long long)want[k][i].elr, (unsigned long long)want[k][i].sp);
                    }
            }
    alarm(0);
    m.slow_mem = 0, m.chain = 1;
    printf("Odd addresses: %d cases, %d failures\n", cases, failures);
    return failures;
}

int main(void) {
    const char *env = getenv("MEMFUZZ");
    int programs = env ? atoi(env) : 400;
    uint64_t seed = env && strchr(env, ':') ? strtoull(strchr(env, ':') + 1, NULL, 0) : 1;
    if (hv_machine_init(&m, 4 << 20)) return 1;
    ram = aligned_alloc(PAGE_SZ, PAGE_SZ * 32);
    pt = aligned_alloc(PAGE_SZ, PAGE_SZ * 8);
    memset(ram, 0, PAGE_SZ * 32), memset(pt, 0, PAGE_SZ * 8);
    hv_machine_add_ram(&m, RAM_PA, PAGE_SZ * 32, ram, 0);
    hv_machine_add_ram(&m, PT_PA, PAGE_SZ * 8, pt, 0);
    static const struct { const char *name; int slow, window, groups, super, movimm, pic; } way[] = {
        {"C slow path", 1, 0, 0, 0, 0, 0}, {"window", 0, 1, 0, 0, 0, 0},           {"no window", 0, 0, 0, 0, 0, 0},
        {"groups", 0, 0, 1, 0, 0, 0},      {"window and groups", 0, 1, 1, 0, 0, 0}, {"window, long blocks", 0, 1, 0, 1, 1, 0},
        {"C slow path, address-free", 1, 0, 0, 0, 0, 1}, {"window, address-free", 0, 1, 0, 0, 0, 1}, {"groups, address-free", 0, 1, 1, 1, 0, 1},
    };
    int failures = 0, aborts = 0;
    static Result want, got;
    for (int p = 0; p < programs && failures < 5; p++) {
        uint64_t s = (seed + (uint64_t)p) * 0x9e3779b97f4a7c15ull | 1;
        int el = p & 1;
        *(uint64_t *)pt = 0;
        for (int i = 0; i < PAGES; i++) map(DATA_VA + (uint64_t)i * PAGE_SZ, RAM_PA + (uint64_t)(page(order[i]) - ram));
        uint32_t code[NINSN + 4];
        int n = 0;
        rng = s;
        for (int i = 0; p & 2 && i < PAGES; i++) {
            uint32_t what = upto(12);
            if (what < 3) map_as(DATA_VA + (uint64_t)i * PAGE_SZ, RAM_PA + (uint64_t)(page(order[i]) - ram), what ? RO : 0);
        }
        for (; n < NINSN; n++) code[n] = one_insn();
        code[n] = 0x14000000u | (uint32_t)((STOP_VA + (el ? 0x200 : 0x400) - (CODE_VA + (uint64_t)n * 4)) / 4), n++;
        map(CODE_VA, RAM_PA | (el ? 0 : 1ull << 7)); /* read-only for EL0, or EL1 may not run it */
        ((uint64_t *)(pt + ((((uint64_t *)pt)[CODE_VA >> 25] & 0xffffffffc000ull) - PT_PA)))[CODE_VA >> 14 & 0x7ff] = RAM_PA | 3 | 3u << 8 | 1u << 10 | (el ? 0 : 3u << 6);
        ((uint64_t *)(pt + ((((uint64_t *)pt)[CODE_VA >> 25] & 0xffffffffc000ull) - PT_PA)))[STOP_VA >> 14 & 0x7ff] = (RAM_PA + PAGE_SZ) | 3 | 3u << 8 | 1u << 10 | (el ? 0 : 3u << 6);
        for (size_t w = 0; w < sizeof way / sizeof way[0]; w++) {
            m.slow_mem = way[w].slow;
            hv_knob[HV_K_SPWIN] = way[w].window, hv_knob[HV_K_GROUPS] = way[w].groups;
            hv_knob[HV_K_SUPERBLOCKS] = way[w].super, hv_knob[HV_K_MOVIMM] = way[w].movimm;
            hv_knob[HV_K_PIC] = way[w].pic;
            if (run(code, n, s ^ 0x5555, el, w ? &got : &want)) {
                printf("  FAIL program %d (%s): stopped at pc %llx, esr %llx far %llx\n", p, way[w].name, (unsigned long long)cpu.pc,
                       (unsigned long long)cpu.esr_el1, (unsigned long long)cpu.far_el1);
                failures++;
                break;
            }
            if (w && memcmp(&want, &got, sizeof want)) {
                printf("  FAIL program %d, el%d, %s:", p, el, way[w].name);
                for (int r = 0; r < 31; r++) if (want.x[r] != got.x[r]) printf(" x%d", r);
                for (int r = 0; r < 32; r++) if (want.v[r] != got.v[r]) printf(" v%d", r);
                for (int i = 0; i < PAGES; i++) if (memcmp(want.mem[i], got.mem[i], PAGE_SZ)) printf(" page %d", i);
                if (want.esr != got.esr || want.far != got.far || want.elr != got.elr)
                    printf(" abort %llx %llx %llx, not %llx %llx %llx", (unsigned long long)got.esr, (unsigned long long)got.far, (unsigned long long)got.elr,
                           (unsigned long long)want.esr, (unsigned long long)want.far, (unsigned long long)want.elr);
                printf("%s\n", want.sp != got.sp ? " sp" : "");
                failures++;
                break;
            }
        }
        aborts += want.esr != 0;
    }
    printf("Memory fuzz: %d programs, %d ended by an abort, %d failures\n", programs, aborts, failures);
    return failures != 0 || odd_addresses(!env) != 0;
}
