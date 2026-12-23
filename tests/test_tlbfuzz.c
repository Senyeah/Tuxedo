/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Random page-table changes, each followed by the least TLBI that Linux may send for it (by VA, by range, by ASID, all;
   from this CPU or another), process switches and accesses on SP and on other registers, on two CPUs. Every load, store,
   fault and instruction fetch is compared with a plain model that keeps no TLB. TLBFUZZ=steps[:seed] runs more. */
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#include "dispatch.h"
#include "machine.h"
#include "mmu.h"
#include "sysreg.h"

#define PG 16384u
#define RAM_PA 0x40000000ull
#define RAM_SZ (96ull << 20)
#define BLK_SZ (32ull << 20)
#define PT_PA 0x80000000ull
#define PT_PAGES 64
#define NPHYS 48          /* data pages, from RAM page 8 on */
#define NVA 40            /* pages of one run: 24 before a 32 MB boundary, 16 after */
#define RUNS 2            /* 256 MB apart, so they share TLB slots */
#define NASID 5
#define BLOCK_VA 0x40000000ull
#define KHALF 0xfffffff000000000ull
#define UCODE 0x30000000ull
#define KCODE (KHALF | 0x30000000ull)
#define VEC (KCODE + PG)

static HvMachine m;
static HvCpu cpu[2];
static uint8_t *ram, *pt, *shadow;
static uint64_t rng;
static int npt, failures;

static uint64_t rnd(void) {
    rng ^= rng << 13, rng ^= rng >> 7, rng ^= rng << 17;
    return rng;
}
static uint32_t upto(uint32_t n) { return (uint32_t)(rnd() >> 20) % n; }

typedef struct { uint8_t perm; uint8_t phys; } Map; /* perm 0: none, 1: read, 2: write */
static Map umap[NASID][RUNS][NVA], kmap[RUNS][NVA], ublk[NASID]; /* a block's phys: 0 or 1 */
static uint64_t uroot[NASID], kroot, empty;
static int asid_now[2];

static const uint32_t blk_pages[5] = {0, 1, 700, 1900, 2047};

static uint64_t run_va(int r) { return (r ? 0x20000000ull : 0x10000000ull) + BLK_SZ - 24 * PG; }
static uint64_t phys_off(int p) { return (uint64_t)(8 + p) * PG; }
static uint64_t blk_off(int b) { return BLK_SZ * (uint64_t)(1 + b); }

static uint64_t *leaf(uint64_t root, uint64_t va) {
    uint64_t *l2 = (uint64_t *)(pt + (root - PT_PA)) + (va >> 25 & 0x7ff);
    if (!(*l2 & 1)) *l2 = (PT_PA + (uint64_t)npt++ * PG) | 3;
    return (uint64_t *)(pt + ((*l2 & 0xffffffffc000ull) - PT_PA)) + (va >> 14 & 0x7ff);
}
#define AP(x) ((uint64_t)(x) << 6)
static uint64_t desc(uint64_t pa, int perm, int user) {
    return !perm ? 0 : pa | 1u << 10 | 3u << 8 | AP((user ? 1 : 0) | (perm == 1 ? 2 : 0)) | (user ? 1ull << 11 | 1ull << 53 : 1ull << 54);
}

static void *asleep(void *arg) { /* a CPU with something queued goes to sleep */
    for (;;)
        for (int i = 0; i < 2; i++)
            if (__atomic_load_n(&m.percpu[i].req_seq, __ATOMIC_SEQ_CST) != __atomic_load_n(&m.percpu[i].ack_seq, __ATOMIC_SEQ_CST))
                __atomic_store_n(&m.percpu[i].tlb_live, 0, __ATOMIC_SEQ_CST);
    return arg;
}

static void sysreg(HvCpu *c, uint32_t insn, uint64_t v) {
    hv_cpu_process_requests(c); /* it would have, before its next block */
    uint64_t keep = c->x[1];
    uint32_t el = c->el;
    c->x[1] = v, c->el = 1;
    /* Neither runs. As if asleep, or as if running: then what is queued for it is not waited for only because of asleep(). */
    for (int i = 0; i < 2; i++) __atomic_store_n(&m.percpu[i].tlb_live, upto(2), __ATOMIC_SEQ_CST);
    if (((insn >> 12) & 0xf) == 8) hv_sysreg_sys(c, insn, 0);
    else hv_sysreg_msr(c, insn, 0);
    c->x[1] = keep, c->el = el;
}
#define TLBI(crm, op2) (0xd5080000u | 8u << 12 | (uint32_t)(crm) << 8 | (uint32_t)(op2) << 5 | 1u)

static void switch_to(int i, int a) { /* Linux's cpu_do_switch_mm with TCR.A1 */
    sysreg(&cpu[i], 0xd5182001u, empty);
    sysreg(&cpu[i], 0xd5182021u, kroot | (uint64_t)(a + 1) << 48);
    sysreg(&cpu[i], 0xd5182001u, uroot[a]);
    asid_now[i] = a;
}

/* One TLBI to every CPU: from one with the shareable form, or each its own. */
static void everywhere(int op2, uint64_t xt, int range) {
    if (upto(4)) {
        static const int crm[2][2] = {{3, 1}, {2, 5}};
        sysreg(&cpu[upto(2)], TLBI(crm[range][upto(3) == 0], op2), xt);
    } else {
        for (int i = 0; i < 2; i++) sysreg(&cpu[i], TLBI(range ? 6 : 7, op2), xt);
    }
}

/* Invalidate n pages from va in address space a (-1: the kernel's), one way of many. */
static void tlbi(uint64_t va, uint32_t n, int a) {
    uint64_t asid = a < 0 ? rnd() << 48 : (uint64_t)(a + 1) << 48;
    int last = upto(2) ? 4 : 0, any = upto(4) == 0 ? 2 : 0;
    uint32_t how = upto(16);
    if (how == 0) everywhere(0, 0, 0); /* VMALLE1 */
    else if (how == 1 && a >= 0) everywhere(2, asid, 0); /* ASIDE1 */
    else if (n <= 4 && how < 8) {
        for (uint32_t i = 0; i < n; i++) everywhere(1 | last | any, asid | ((va + i * PG) >> 12 & 0xfffffffffffull), 0);
    } else { /* ranges, as Linux's __flush_tlb_range_op splits them, or one that is wider */
        uint64_t v = va, left = (n + 1) & ~1ull;
        if (upto(4) == 0) v -= (uint64_t)upto(8) * PG, left += 8, left &= ~1ull;
        for (int scale = 3; left; ) {
            uint64_t unit = 1ull << (5 * scale + 1);
            if (left < unit) { scale--; continue; }
            uint64_t num = left / unit > 32 ? 32 : left / unit;
            if (upto(6) == 0 && scale < 3 && num * unit <= 32) { scale++, unit <<= 5, num = 1; } /* wider than asked */
            everywhere(1 | last | any, asid | 2ull << 46 | (uint64_t)scale << 44 | (num - 1) << 39 | (uint64_t)upto(4) << 37 | (v >> 14 & 0x1fffffffffull), 1);
            v += num * unit * PG;
            left = num * unit >= left ? 0 : left - num * unit;
        }
    }
}

typedef struct { uint8_t x3, store; int16_t off; } Acc; /* 8-byte accesses, off SP or x3 */
typedef struct { Acc a[4]; int n, loop; uint32_t at; } Prog;
static Prog prog[40];
static int nprog;

static void build(uint32_t *code) {
    static const int16_t offs[] = {0, 8, 16, 0x100, 0x3f00, 0x4000, -16, -256};
    uint32_t k = 0;
    for (nprog = 0; nprog < 40; nprog++) {
        Prog *p = &prog[nprog];
        p->n = nprog ? 1 + (int)upto(4) : 1, p->loop = nprog && upto(3) ? 1 + (int)upto(40) : 1, p->at = k * 4;
        code[k++] = 0xd2800004u | (uint32_t)p->loop << 5; /* movz x4, #loop */
        uint32_t top = k;
        for (int i = 0; i < p->n; i++) {
            Acc *a = &p->a[i];
            a->x3 = upto(4) == 0, a->store = (uint8_t)upto(2), a->off = offs[upto(8)];
            if (!nprog) *a = (Acc){0, 1, 0}; /* write_code's: str x1, [sp] */
            uint32_t rn = a->x3 ? 3 : 31, rt = a->store ? 1 : 8 + (uint32_t)i;
            if (a->off >= 0) code[k++] = 0xf9000000u | (uint32_t)(!a->store) << 22 | (uint32_t)(a->off / 8) << 10 | rn << 5 | rt;
            else code[k++] = 0xf8000000u | (uint32_t)(!a->store) << 22 | ((uint32_t)a->off & 0x1ff) << 12 | rn << 5 | rt;
        }
        code[k++] = 0xd1000484u; /* sub x4, x4, #1 */
        code[k] = 0xb5000004u | ((top - k) & 0x7ffff) << 5, k++; /* cbnz x4, top */
        code[k++] = 0xd4000001u;
    }
}

/* What the model says va is: 0 and *off, or the FSC. */
static uint32_t model(int a, int el, int pan, uint64_t va, int write, uint64_t *off) {
    uint64_t v = va & 0xffffffffc000ull & 0xfffffffffull, in = va & (PG - 1);
    Map e = {0, 0};
    int kernel = (va >> 55) & 1, block = !kernel && v - (BLOCK_VA - BLK_SZ) < 3 * BLK_SZ; /* no table on either side of it */
    uint64_t base = 0;
    for (int r = 0; r < RUNS; r++)
        if (v - run_va(r) < (uint64_t)NVA * PG) e = kernel ? kmap[r][(v - run_va(r)) / PG] : umap[a][r][(v - run_va(r)) / PG], base = phys_off(e.phys);
    if (!kernel && v - BLOCK_VA < BLK_SZ) e = ublk[a], base = blk_off(e.phys) + (v - BLOCK_VA);
    if (!e.perm) return block ? 6 : 7;
    int ok = (el || !kernel) && !(el && pan && !kernel) && (!write || e.perm == 2);
    *off = base + in;
    return ok ? 0 : block ? 0xe : 0xf;
}

static const char *doing = "";
static int step;
static void fail(const char *what, int i, uint64_t want, uint64_t got) {
    if (failures++ < 6)
        printf("  FAIL step %d, cpu %d, %s: %s: %llx, expected %llx (el%u pc %llx sp %llx x3 %llx esr %llx far %llx)\n", step, i, doing, what,
               (unsigned long long)got, (unsigned long long)want, cpu[i].el, (unsigned long long)cpu[i].elr_el1, (unsigned long long)cpu[i].sp,
               (unsigned long long)cpu[i].x[3], (unsigned long long)cpu[i].esr_el1, (unsigned long long)cpu[i].far_el1);
}

static uint64_t some_va(int user_only) {
    if (upto(8) == 0) return BLOCK_VA + (uint64_t)blk_pages[upto(5)] * PG;
    return (user_only || upto(3) ? 0 : KHALF) | (run_va((int)upto(RUNS)) + (uint64_t)upto(NVA) * PG);
}

static int go(HvCpu *c, int el, int pan, uint64_t pc, uint64_t sp) {
    c->el = (uint32_t)el, c->spsel = (uint32_t)el, c->pc = pc, c->sp = sp;
    if (!el) c->sp_el1 = 0;
    c->pstate_extra = el && pan ? HV_PSTATE_PAN : 0;
    c->esr_el1 = c->far_el1 = 0;
    m.stop_pc = VEC + (el ? 0x200 : 0x400);
    return hv_run(c) == HV_EXIT_HALT && c->pc == m.stop_pc;
}

static void run_prog(int i) {
    HvCpu *c = &cpu[i];
    const Prog *p = &prog[upto((uint32_t)nprog)];
    int el = (int)upto(2), pan = (int)upto(2);
    static uint64_t last_sp[2]; /* often the page SP was in: the window holds it */
    uint64_t sp = upto(3) ? last_sp[i] : some_va(!el) + 256 + 16 * upto(16), x3 = some_va(!el) + 256 + 16 * upto(16);
    if (!sp) sp = some_va(1) + 256;
    last_sp[i] = sp;
    if (!((sp >> 55) & 1) && upto(6) == 0) sp |= (uint64_t)upto(127) << 56;
    uint64_t val = rnd(), want[4] = {0}, got_sp;
    c->x[1] = val, c->x[3] = x3;
    for (int k = 0; k < 4; k++) c->x[8 + k] = 0;
    uint32_t fsc = 0;
    int at = 0;
    uint64_t far = 0;
    for (int l = 0; l < p->loop && !fsc; l++)
        for (at = 0; at < p->n; at++) {
            const Acc *a = &p->a[at];
            uint64_t va = (a->x3 ? x3 : sp) + (uint64_t)(int64_t)a->off, off;
            if ((fsc = model(asid_now[i], el, pan, va, a->store, &off))) { far = va; break; }
            if (a->store) memcpy(shadow + off, &val, 8);
            else memcpy(&want[at], shadow + off, 8);
        }
    doing = "program";
    if (!go(c, el, pan, (el ? KCODE : UCODE) + p->at, sp)) { fail("did not end", i, m.stop_pc, c->pc); return; }
    got_sp = el ? c->sp : c->sp_el0;
    if (got_sp != sp) fail("sp", i, sp, got_sp);
    uint32_t ec = (uint32_t)(c->esr_el1 >> 26);
    if (!fsc) {
        if (ec != 0x15) fail("a fault that should not be", i, 0x15, ec);
    } else {
        if (ec != (el ? 0x25u : 0x24u)) fail("no fault", i, fsc, c->esr_el1);
        else {
            if ((c->esr_el1 & 0x3f) != fsc) fail("fault status", i, fsc, c->esr_el1 & 0x3f);
            if (c->far_el1 != far) fail("far", i, far, c->far_el1);
            if (((c->esr_el1 >> 6) & 1) != p->a[at].store) fail("write flag", i, p->a[at].store, (c->esr_el1 >> 6) & 1);
            if (c->elr_el1 != (el ? KCODE : UCODE) + p->at + 4 + 4 * (uint64_t)at) fail("elr", i, p->at + 4 + 4 * (uint64_t)at, c->elr_el1);
        }
    }
    for (int k = 0; k < 4; k++)
        if (c->x[8 + k] != want[k]) fail("loaded", i, want[k], c->x[8 + k]);
}

/* Code in a data page, written through the stack window and run on either CPU. */
#define CODE_AT 0x2000
static void write_code(int i, uint64_t va) {
    uint64_t off = 0, insns = 0xd400000100000000ull | (0xd2800005u | upto(65536) << 5);
    uint32_t fsc = model(asid_now[i], 0, 0, va, 1, &off);
    if (!fsc) memcpy(shadow + off, &insns, 8);
    cpu[i].x[1] = insns;
    doing = "write of code";
    if (!go(&cpu[i], 0, 0, UCODE + prog[0].at, va)) { fail("did not end", i, m.stop_pc, cpu[i].pc); return; }
    if ((cpu[i].esr_el1 >> 26 == 0x15) != !fsc) fail("esr", i, fsc, cpu[i].esr_el1);
}
static void run_code(int i, uint64_t va) {
    uint64_t off = 0;
    uint32_t fsc = model(asid_now[i], 0, 0, va, 0, &off), w[2] = {0, 0};
    if (!fsc) memcpy(w, shadow + off, 8);
    if (!fsc && w[1] != 0xd4000001u) return;
    doing = "run of code";
    if (!go(&cpu[i], 0, 0, va, some_va(1))) { fail("did not end", i, m.stop_pc, cpu[i].pc); return; }
    if (fsc ? cpu[i].esr_el1 >> 26 != 0x20 : cpu[i].esr_el1 >> 26 != 0x15) fail("esr", i, fsc, cpu[i].esr_el1);
    else if (!fsc && cpu[i].x[5] != (w[0] >> 5 & 0xffff)) fail("old code", i, w[0] >> 5 & 0xffff, cpu[i].x[5]);
}

/* Enough writes to have the window on the page, and only then does it become code, for the other CPU perhaps. */
static void code_cycle(void) {
    uint64_t va = some_va(1) + CODE_AT;
    int i = (int)upto(2);
    for (int k = 0; k < 20; k++) write_code(i, va);
    for (int k = 0; k < 3; k++) run_code((int)upto(2), va), write_code(i, va);
    run_code((int)upto(2), va);
}

static void change(void) {
    if (upto(6) == 0) { /* a 32 MB block */
        int a = (int)upto(NASID);
        Map old = ublk[a];
        ublk[a] = (Map){(uint8_t)upto(3), (uint8_t)upto(2)};
        uint64_t *l2 = (uint64_t *)(pt + (uroot[a] - PT_PA)) + (BLOCK_VA >> 25 & 0x7ff);
        *l2 = desc(RAM_PA + blk_off(ublk[a].phys), ublk[a].perm, 1) | (ublk[a].perm ? 1 : 0);
        /* One TLBI by VA of any address in it, with the level hint or without, takes all of a block, and so does a range that
           touches it. Linux sends the first, or a range over all of it if it has those. */
        uint64_t asid = (uint64_t)(a + 1) << 48;
        if (!old.perm) return;
        uint32_t how = upto(8);
        static int by_va = -1; /* TLBFUZZ_BLOCK_VA: only by VA */
        if (by_va < 0) by_va = getenv("TLBFUZZ_BLOCK_VA") != NULL;
        uint64_t in = BLOCK_VA + (upto(2) ? 0 : (uint64_t)upto(2048) * PG);
        if (by_va || how < 3) everywhere(upto(2) ? 5 : 1, asid | (upto(2) ? 0 : 0xaull << 44) | (in >> 12), 0);
        else if (how == 3) everywhere(2, asid, 0);
        else if (how == 4) everywhere(1, asid | 2ull << 46 | (in - (in == BLOCK_VA ? 0 : PG)) >> 14, 1); /* two pages of it */
        else everywhere(upto(2) ? 5 : 1, asid | 2ull << 46 | 2ull << 44 | BLOCK_VA >> 14, 1);
        return;
    }
    int a = upto(4) ? (upto(2) ? asid_now[upto(2)] : (int)upto(NASID)) : -1, r = (int)upto(RUNS);
    uint32_t n = upto(3) ? 1 : 1 + upto(NVA), at = upto(NVA - n + 1);
    int stale = 0;
    for (uint32_t i = at; i < at + n; i++) {
        Map *e = a < 0 ? &kmap[r][i] : &umap[a][r][i];
        if (e->perm) stale = 1;
        uint32_t what = upto(6);
        if (what == 0) e->perm = 0;
        else if (what == 1 && e->perm) e->perm = 1;
        else if (what == 2 && e->perm) e->perm = 2;
        else *e = (Map){(uint8_t)(1 + (upto(3) != 0)), (uint8_t)upto(NPHYS)};
        *leaf(a < 0 ? kroot : uroot[a], run_va(r) + (uint64_t)i * PG) = desc(RAM_PA + phys_off(e->phys), e->perm, a >= 0) | (e->perm ? 3 : 0);
    }
    if (stale) tlbi((a < 0 ? KHALF : 0) | (run_va(r) + (uint64_t)at * PG), n, a);
}

int main(void) {
    const char *env = getenv("TLBFUZZ");
    int steps = env ? atoi(env) : 60000;
    uint64_t seed = env && strchr(env, ':') ? strtoull(strchr(env, ':') + 1, NULL, 0) : 1;
    rng = seed * 0x9e3779b97f4a7c15ull | 1;
    if (hv_machine_init(&m, 16 << 20)) return 1;
    ram = mmap(NULL, RAM_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    shadow = mmap(NULL, RAM_SZ, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    pt = aligned_alloc(PG, PT_PAGES * PG);
    memset(pt, 0, PT_PAGES * PG);
    hv_machine_add_ram(&m, RAM_PA, RAM_SZ, ram, 0);
    hv_machine_add_ram(&m, PT_PA, PT_PAGES * PG, pt, 0);
    build((uint32_t *)ram);
    for (uint32_t k = 0; k < NPHYS * PG; k += 8) { uint64_t v = rnd(); memcpy(ram + phys_off(0) + k, &v, 8); }
    for (int b = 0; b < 2; b++)
        for (int k = 0; k < 5; k++)
            for (uint32_t o = 0; o < PG; o += 8) { uint64_t v = rnd(); memcpy(ram + blk_off(b) + (uint64_t)blk_pages[k] * PG + o, &v, 8); }
    memcpy(shadow, ram, 2 * BLK_SZ + BLK_SZ);

    empty = PT_PA + (uint64_t)npt++ * PG, kroot = PT_PA + (uint64_t)npt++ * PG;
    *leaf(kroot, KCODE) = RAM_PA | 3 | 3u << 8 | 1u << 10 | AP(2);
    for (int a = 0; a < NASID; a++) {
        uroot[a] = PT_PA + (uint64_t)npt++ * PG;
        *leaf(uroot[a], UCODE) = RAM_PA | 3 | 3u << 8 | 1u << 10 | AP(3) | 1u << 11;
        for (int r = 0; r < RUNS; r++) leaf(uroot[a], run_va(r)), leaf(uroot[a], run_va(r) + (NVA - 1) * PG);
    }
    for (int r = 0; r < RUNS; r++) leaf(kroot, run_va(r)), leaf(kroot, run_va(r) + (NVA - 1) * PG);
    for (int i = 0; i < 2; i++) {
        HvCpu *c = &cpu[i];
        hv_cpu_reset_index(c, &m, (uint32_t)i);
        c->cpacr_el1 = 3u << 20, c->mair_el1 = 0xff, c->vbar_el1 = VEC;
        c->tcr_el1 = 28 | 2u << 14 | 28u << 16 | 1u << 22 | 1u << 30 | 5ull << 32 | 1ull << 36 | 1ull << 37;
        c->sctlr_el1 |= 1 | 1u << 23; /* SPAN: an exception leaves PAN alone */
        switch_to(i, i);
    }

    pthread_t helper;
    pthread_create(&helper, NULL, asleep, NULL);
    for (step = 0; step < steps && failures < 6; step++) {
        int i = (int)upto(2);
        switch (upto(16)) {
        case 0: case 1: case 2: case 3: change(); break;
        case 4: case 5: doing = "switch"; switch_to(i, (int)upto(NASID)); break;
        case 6: upto(4) ? write_code(i, some_va(1) + CODE_AT) : code_cycle(); break;
        case 7: run_code(i, some_va(1) + CODE_AT); break;
        default: run_prog(i); break;
        }
        if (memcmp(ram + PG * 8, shadow + PG * 8, NPHYS * PG)) fail("a data page is wrong", i, 0, 1);
        for (int b = 0; b < 2; b++)
            for (int k = 0; k < 5; k++)
                if (memcmp(ram + blk_off(b) + (uint64_t)blk_pages[k] * PG, shadow + blk_off(b) + (uint64_t)blk_pages[k] * PG, PG)) fail("a block page is wrong", i, 0, 1);
    }
    printf("TLB fuzz: %d steps, %d failures\n", step, failures);
    return failures != 0;
}
