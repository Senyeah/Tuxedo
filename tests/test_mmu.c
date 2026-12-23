/* SPDX-License-Identifier: GPL-2.0-or-later */
// Stage 1 walker: granules, block sizes, TTBR0/TTBR1, TBI, permissions and
// fault codes, checked directly against hv_mmu_walk.
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "machine.h"
#include "mmu.h"
#include "sysreg.h"

#define PT_PA 0x80000000ull
#define PT_SIZE (1u << 20)

static uint8_t *pt;
static uint64_t pt_next;
static int failures, checks;
static int held; /* hv_tlbi_drop_remote_*: the CPU may have an access through the entry under way */

static uint64_t *host(uint64_t pa) {
    return (uint64_t *)(pt + (pa - PT_PA));
}

static uint64_t alloc_table(void) {
    uint64_t pa = PT_PA + pt_next;
    pt_next += 65536; /* big enough and aligned for any granule */
    memset(host(pa), 0, 65536);
    return pa;
}

/* Install a leaf for va at `leaf_level`, creating tables from the start level. */
static uint64_t *map(uint64_t root, int g, int inputsize, uint64_t va, int leaf_level, uint64_t desc,
                     uint64_t table_bits) {
    int stride = g - 3;
    int levels = (inputsize - g + stride - 1) / stride;
    uint64_t table = root;
    for (int level = 4 - levels;; level++) {
        int shift = g + stride * (3 - level);
        int idx_bits = level == 4 - levels ? inputsize - shift : stride;
        uint64_t *e = &host(table)[(va >> shift) & ((1ull << idx_bits) - 1)];
        if (level == leaf_level) {
            *e = desc;
            return e;
        }
        if (!(*e & 1)) *e = alloc_table() | 3 | table_bits;
        table = *e & 0x0000fffffffff000ull & ~((1ull << g) - 1);
    }
}

#define AF (1ull << 10)
#define PAGE 3ull
#define BLOCK 1ull
#define AP(x) ((uint64_t)(x) << 6)
#define PXN (1ull << 53)
#define UXN (1ull << 54)

static void expect(const char *what, HvCpu *cpu, uint64_t va, HvAccess acc, int el, uint64_t want_pa, uint32_t want_fsc) {
    HvWalk w;
    hv_mmu_walk(cpu, va, acc, el, &w);
    checks++;
    if (w.fsc != want_fsc || (!want_fsc && w.pa != want_pa)) {
        printf("  FAIL %s: va %llx -> pa %llx fsc %02x, expected pa %llx fsc %02x\n", what, (unsigned long long)va,
               (unsigned long long)w.pa, w.fsc, (unsigned long long)want_pa, want_fsc);
        failures++;
    }
}

#define MSR_TTBR0 0xd5182001u   /* msr ttbr0_el1, x1 */
#define MSR_TTBR1 0xd5182021u   /* msr ttbr1_el1, x1 */
#define TLBI_VAE1 0xd5088721u   /* tlbi vae1, x1 */
#define TLBI_ASIDE1 0xd5088741u /* tlbi aside1, x1 */

static void msr(HvCpu *cpu, uint32_t insn, uint64_t v) {
    cpu->x[1] = v;
    if (((insn >> 12) & 0xf) == 8) hv_sysreg_sys(cpu, insn, 0);
    else hv_sysreg_msr(cpu, insn, 0);
}

/* Linux's cpu_do_switch_mm with TCR.A1: TTBR0 to an empty table, the new ASID into TTBR1, then the new TTBR0. */
static void linux_switch(HvCpu *cpu, uint64_t empty, uint64_t ttbr1, uint64_t root, uint16_t asid) {
    msr(cpu, MSR_TTBR0, empty);
    msr(cpu, MSR_TTBR1, ttbr1 | (uint64_t)asid << 48);
    msr(cpu, MSR_TTBR0, root);
}

/* Whether cpu's TLB maps va (table 0: EL0, 1: EL1) to the RAM at pa now, without a walk. */
static int tlb_has(HvCpu *cpu, uint64_t va, int table, uint64_t pa) {
    const HvTlbEntry *e = hv_tlb_ent(cpu, (uint32_t)(va >> 14) & (HV_TLB_SIZE - 1), table);
    return e->read_tag == va - HV_TLB_ADJ && (uint8_t *)(uintptr_t)(va + (uint64_t)e->addend) == pt + (pa - PT_PA);
}

static void check_that(int ok, const char *what) {
    checks++;
    if (!ok) printf("  FAIL %s\n", what), failures++;
}

/* P1: Linux sets TCR.A1, so the ASID is in TTBR1. Two processes with their own ASIDs and page tables, switched
   the way Linux does it: TTBR1's ASID change must not flush, and each process gets its entries back. */
static void linux_asids(HvMachine *m, HvCpu *cpu) {
    hv_cpu_reset(cpu, m);
    pt_next = 0;
    const uint64_t U = 0x4000, V = 0x8000, K = 0xfffffff000010000ull, D = PT_PA + 0xc0000;
    const uint16_t A = 0x21, B = 0x142;
    uint64_t rA = alloc_table(), rB = alloc_table(), empty = alloc_table(), rK = alloc_table();
    map(rA, 14, 36, U, 3, D | PAGE | AF | AP(1), 0);
    map(rA, 14, 36, V, 3, (D + 0x4000) | PAGE | AF | AP(1), 0);
    map(rB, 14, 36, U, 3, (D + 0x8000) | PAGE | AF | AP(1), 0);
    map(rB, 14, 36, V, 3, (D + 0xc000) | PAGE | AF | AP(1), 0);
    map(rK, 14, 36, K, 3, (D + 0x10000) | PAGE | AF, 0);
    cpu->mair_el1 = 0xff;
    cpu->tcr_el1 = 28 | 2u << 14 | 28u << 16 | 1u << 22 | 1u << 30 | 5ull << 32 | 1ull << 36; /* 36-bit, 16K, A1, AS */
    cpu->sctlr_el1 |= 1;
    cpu->el = 1;
    uint64_t pa;
    msr(cpu, MSR_TTBR1, rK | (uint64_t)A << 48);
    msr(cpu, MSR_TTBR0, rA);
    hv_mmu_access(cpu, U, HV_ACC_READ, 0, &pa);
    hv_mmu_access(cpu, V, HV_ACC_READ, 0, &pa);
    hv_mmu_access(cpu, K, HV_ACC_READ, 1, &pa);
    static HvBlock fb;
    fb = (HvBlock){.va = U + 0x10, .flags = 0, .code = (uint32_t *)(uintptr_t)0x1234};
    hv_ijc_fill(cpu, &fb, fb.va);
    uint64_t salt_a = cpu->ijc_salt[0];
    uint16_t cid_a = cpu->asid_cid[A];
    uint64_t *ent = m->percpu[0].ijc + (size_t)hv_ijc_index(fb.va ^ salt_a) * 2;
    check_that(cid_a && salt_a == (uint64_t)cid_a << 48, "A1: the user branch cache is keyed by TTBR1's ASID");

    uint64_t ttbr1_flushes = m->stats.flush_why[3], saves = m->stats.stash_saves;
    m->stats_interval = 1; /* count the stash saves */
    linux_switch(cpu, empty, rK, rB, B);
    check_that(m->stats.flush_why[3] == ttbr1_flushes, "A1: an ASID change in TTBR1 flushed the TLB");
    check_that(m->stats.stash_saves == saves + 1, "A1: a switch saved other than one stash (the empty TTBR0 took a slot?)");
    check_that(tlb_has(cpu, K, 1, D + 0x10000), "A1: a process switch dropped a kernel entry");
    check_that(!tlb_has(cpu, U, 0, D) && !tlb_has(cpu, V, 0, D + 0x4000), "A1: the old process's entries are still live");
    check_that(cpu->ijc_salt[0] != salt_a, "A1: the new process uses the old one's branch targets");
    check_that(cpu->asid_cid[A] == cid_a, "A1: the empty TTBR0 gave the old ASID a new id");
    check_that(hv_mmu_access(cpu, U, HV_ACC_READ, 0, &pa) == 0 && pa == D + 0x8000, "A1: B's page after the switch");
    hv_mmu_access(cpu, V, HV_ACC_READ, 0, &pa);

    linux_switch(cpu, empty, rK, rA, A);
    check_that(tlb_has(cpu, U, 0, D) && tlb_has(cpu, V, 0, D + 0x4000), "A1: A's entries did not come back");
    check_that(cpu->ijc_salt[0] == salt_a && ent[0] == (fb.va ^ salt_a), "A1: A's branch targets did not come back");

    /* A TLBI of B's page U while A runs: B's stashed entry for it goes, its other one stays. */
    msr(cpu, TLBI_VAE1, (uint64_t)B << 48 | U >> 12);
    linux_switch(cpu, empty, rK, rB, B);
    check_that(!tlb_has(cpu, U, 0, D + 0x8000), "A1: a TLBI by VA for B while A ran left B's stashed entry");
    check_that(tlb_has(cpu, V, 0, D + 0xc000), "A1: a TLBI of one page of B dropped B's other stashed entry");

    /* A TLBI of all of A while B runs: A comes back with nothing kept and new branch-cache ids. */
    msr(cpu, TLBI_ASIDE1, (uint64_t)A << 48);
    linux_switch(cpu, empty, rK, rA, A);
    check_that(!tlb_has(cpu, U, 0, D) && !tlb_has(cpu, V, 0, D + 0x4000), "A1: a TLBI by ASID for A left A's stashed entries");
    check_that(cpu->ijc_salt[0] != salt_a, "A1: a TLBI by ASID for A kept A's branch targets");

    /* TTBR1's table still flushes everything; without A1 (xnu) its ASID field means nothing. */
    hv_mmu_access(cpu, U, HV_ACC_READ, 0, &pa);
    msr(cpu, MSR_TTBR1, (rK + 0x4000) | (uint64_t)A << 48);
    check_that(m->stats.flush_why[3] == ttbr1_flushes + 1 && !tlb_has(cpu, U, 0, D), "A1: a new TTBR1 table did not flush");
    msr(cpu, MSR_TTBR1, rK | (uint64_t)A << 48);
    cpu->tcr_el1 &= ~(1ull << 22);
    msr(cpu, MSR_TTBR0, rA | (uint64_t)A << 48);
    hv_mmu_access(cpu, U, HV_ACC_READ, 0, &pa);
    hv_mmu_access(cpu, K, HV_ACC_READ, 1, &pa);
    uint64_t salt = cpu->ijc_salt[0], f = m->stats.flush_why[3];
    msr(cpu, MSR_TTBR1, rK | (uint64_t)B << 48);
    check_that(m->stats.flush_why[3] == f && tlb_has(cpu, U, 0, D) && tlb_has(cpu, K, 1, D + 0x10000) && cpu->ijc_salt[0] == salt,
         "no A1: TTBR1's ASID field changed something");
    m->stats_interval = 0;
}

/* Another CPU's TLBIs against an A1 stash (its ASID taken from TTBR1): by VA and by range for a switched-out
   process, and by VA for the running one; each process gets the rest back when it runs again. */
static void linux_remote(HvMachine *m) {
    static HvCpu c;
    hv_cpu_reset_index(&c, m, 1);
    pt_next = 0;
    const uint64_t U = 0x4000, V = 0x8000, W = 0xc000, K = 0xfffffff000010000ull, D = PT_PA + 0xc0000;
    const uint16_t A = 0x33, B = 0x77;
    uint64_t rA = alloc_table(), rB = alloc_table(), empty = alloc_table(), rK = alloc_table();
    map(rA, 14, 36, U, 3, D | PAGE | AF | AP(1), 0);
    map(rA, 14, 36, V, 3, (D + 0x4000) | PAGE | AF | AP(1), 0);
    map(rA, 14, 36, W, 3, (D + 0x8000) | PAGE | AF | AP(1), 0);
    map(rB, 14, 36, U, 3, (D + 0xc000) | PAGE | AF | AP(1), 0);
    map(rK, 14, 36, K, 3, (D + 0x10000) | PAGE | AF, 0);
    c.mair_el1 = 0xff;
    c.tcr_el1 = 28 | 2u << 14 | 28u << 16 | 1u << 22 | 1u << 30 | 5ull << 32 | 1ull << 36;
    c.sctlr_el1 |= 1;
    c.el = 1;
    uint64_t pa;
    msr(&c, MSR_TTBR1, rK | (uint64_t)A << 48);
    msr(&c, MSR_TTBR0, rA);
    hv_mmu_access(&c, U, HV_ACC_READ, 0, &pa);
    hv_mmu_access(&c, V, HV_ACC_READ, 0, &pa);
    hv_mmu_access(&c, W, HV_ACC_READ, 0, &pa);
    linux_switch(&c, empty, rK, rB, B);
    hv_mmu_access(&c, U, HV_ACC_READ, 0, &pa);

    check_that(hv_tlbi_drop_remote_va(&c, U, A, &held) == 1, "A1 remote: a TLBI by VA for a switched-out ASID was not done");
    check_that(hv_tlbi_drop_remote_range(&c, W, 1, A, &held) == 1, "A1 remote: a range TLBI for a switched-out ASID was not done");
    hv_mmu_access(&c, U, HV_ACC_READ, 0, &pa); /* the live slot went too, whatever its ASID */
    linux_switch(&c, empty, rK, rA, A);
    check_that(!tlb_has(&c, U, 0, D), "A1 remote: a TLBI by VA left the switched-out process's entry");
    check_that(!tlb_has(&c, W, 0, D + 0x8000), "A1 remote: a range TLBI left the switched-out process's entry");
    check_that(tlb_has(&c, V, 0, D + 0x4000), "A1 remote: a TLBI of other pages dropped this one");

    /* The running process's page goes from the live TLB; B's stashed entry for the same VA stays. */
    check_that(hv_tlbi_drop_remote_va(&c, U, A, &held) == 1 && hv_tlbi_drop_remote_va(&c, V, A, &held) == 1 && !tlb_has(&c, V, 0, D + 0x4000),
               "A1 remote: a TLBI by VA for the running ASID left its entry");
    linux_switch(&c, empty, rK, rB, B);
    check_that(tlb_has(&c, U, 0, D + 0xc000), "A1 remote: a TLBI for A dropped B's stashed entry");
}

/* Move the window of table t to va's page, as translated code's slow path does. */
static int spwin_move(HvCpu *c, uint64_t va, int t, int write) {
    return hv_tlb_refill(c, va, HV_REFILL_SP | 1u << 9 | (uint32_t)write | (uint32_t)t << 1 | 7u << 3) == 0;
}
static int spwin_on(const HvCpu *c, uint64_t va, int t) { return c->spwin[t].read_tag == va && c->spwin[t].read_addend != HV_SPWIN_NONE; }

/* The stack windows (HvSpWin): each goes with the TLB entry it copies, whatever drops that, and keeps its permissions. */
static void stack_windows(HvMachine *m) {
    static HvCpu c;
    hv_cpu_reset_index(&c, m, 1);
    pt_next = 0;
    const uint64_t U = 0x4000, V = 0x8000, K = 0xfffffff000010000ull, L = 0xfffffff000014000ull, D = PT_PA + 0xc0000;
    const uint16_t A = 0x51, B = 0x52;
    uint64_t rA = alloc_table(), rB = alloc_table(), empty = alloc_table(), rK = alloc_table();
    map(rA, 14, 36, U, 3, D | PAGE | AF | AP(1), 0);
    uint64_t *v_desc = map(rA, 14, 36, V, 3, (D + 0x4000) | PAGE | AF | AP(3), 0); /* read-only */
    map(rB, 14, 36, U, 3, (D + 0x8000) | PAGE | AF | AP(1), 0);
    map(rK, 14, 36, K, 3, (D + 0x10000) | PAGE | AF, 0);
    map(rK, 14, 36, L, 3, (D + 0x14000) | PAGE | AF, 0);
    c.mair_el1 = 0xff;
    c.tcr_el1 = 28 | 2u << 14 | 28u << 16 | 1u << 22 | 1u << 30 | 5ull << 32 | 1ull << 36;
    c.sctlr_el1 |= 1;
    c.el = 1;
    msr(&c, MSR_TTBR1, rK | (uint64_t)A << 48);
    msr(&c, MSR_TTBR0, rA);
    check_that(c.spwin[0].read_addend == HV_SPWIN_NONE && c.spwin[1].write_addend == HV_SPWIN_NONE, "window: a reset leaves one valid");

#define BOTH() (spwin_move(&c, U, 0, 1) && spwin_move(&c, K, 1, 1))
    check_that(BOTH() && spwin_on(&c, U, 0) && spwin_on(&c, K, 1) && !spwin_on(&c, U, 1), "window: not where the access was");
    check_that((uint8_t *)(uintptr_t)(U + (uint64_t)c.spwin[0].read_addend) == pt + (D - PT_PA), "window: the wrong page");
    check_that(c.spwin_credit == HV_SPWIN_CREDIT, "window: no credit after a move");
    check_that(spwin_move(&c, U, 0, 0) && spwin_on(&c, U, 0), "window: a copy of a live entry failed");

    msr(&c, TLBI_VAE1, (uint64_t)A << 48 | V >> 12);
    check_that(spwin_on(&c, U, 0) && spwin_on(&c, K, 1), "window: a TLBI of another page took it");
    msr(&c, TLBI_VAE1, (uint64_t)A << 48 | U >> 12);
    check_that(!spwin_on(&c, U, 0) && spwin_on(&c, K, 1), "window: a TLBI by VA");
    check_that(BOTH(), "window: refill");
    msr(&c, TLBI_VAE1, (K >> 12) & 0xfffffffffffull);
    check_that(spwin_on(&c, U, 0) && !spwin_on(&c, K, 1), "window: a TLBI by VA of the kernel page");
    check_that(BOTH(), "window: refill");
    msr(&c, TLBI_ASIDE1, (uint64_t)A << 48);
    check_that(!spwin_on(&c, U, 0) && spwin_on(&c, K, 1), "window: a TLBI by ASID");
    check_that(BOTH(), "window: refill");
    hv_tlb_flush_user_range(&c, 0, 600ull << 14);
    check_that(!spwin_on(&c, U, 0) && spwin_on(&c, K, 1), "window: a big user range");
    check_that(BOTH(), "window: refill");
    hv_tlb_flush_kernel_range(&c, K & ~0xffffffull, 5000ull << 14);
    check_that(spwin_on(&c, U, 0) && !spwin_on(&c, K, 1), "window: a big kernel range");
    check_that(BOTH(), "window: refill");
    hv_tlb_flush(&c);
    check_that(!spwin_on(&c, U, 0) && !spwin_on(&c, K, 1), "window: a whole flush");

    check_that(BOTH(), "window: refill");
    held = 0;
    check_that(hv_tlbi_drop_remote_va(&c, 0xc000, A, &held) == 1 && !held, "remote: a CPU without the page is waited for");
    HvTlbEntry *slot = hv_tlb_ent(&c, 1, 0), was = *slot;
    slot->read_tag = slot->write_tag = hv_tlb_none(1); /* another page took the slot: only the window has it */
    check_that(hv_tlbi_drop_remote_va(&c, U, A, &held) == 1 && held, "remote: a CPU with the page in its window is not waited for");
    held = 0, *slot = was;
    check_that(hv_tlbi_drop_remote_range(&c, 0, 8, A, &held) == 1 && held, "remote: a CPU with a page of the range is not waited for");
    check_that(BOTH(), "window: refill");
    check_that(hv_tlbi_drop_remote_va(&c, V, A, &held) == 1 && spwin_on(&c, U, 0), "window: another CPU's TLBI of another page took it");
    check_that(hv_tlbi_drop_remote_va(&c, U, A, &held) == 1 && !spwin_on(&c, U, 0) && spwin_on(&c, K, 1), "window: another CPU's TLBI by VA");
    check_that(BOTH() && hv_tlbi_drop_remote_range(&c, 0, 8, A, &held) == 1 && !spwin_on(&c, U, 0), "window: another CPU's range TLBI");
    check_that(BOTH() && hv_tlbi_drop_remote_va(&c, 0x5a00000000000000ull | U, A, &held) == 1 && !spwin_on(&c, U, 0), "window: a tagged address");

    check_that(BOTH(), "window: refill");
    linux_switch(&c, empty, rK, rB, B);
    check_that(!spwin_on(&c, U, 0) && spwin_on(&c, K, 1), "window: a process switch keeps the old process's stack");
    linux_switch(&c, empty, rK, rA, A);

    /* Permissions: a read-only page has no write tag, and a write to it is not let through. */
    check_that(spwin_move(&c, V, 0, 0) && spwin_on(&c, V, 0) && c.spwin[0].write_addend == HV_SPWIN_NONE, "window: a read-only page is writable");
    check_that(!spwin_move(&c, V, 0, 1), "window: a write to a read-only page was let through");
    *v_desc = (D + 0x4000) | PAGE | AF | AP(1); /* made writable: no TLBI is needed for that */
    check_that(spwin_move(&c, V, 0, 1) && c.spwin[0].write_tag == V && c.spwin[0].write_addend != HV_SPWIN_NONE, "window: a page made writable stays read-only");

    /* The stack's page becomes code: writes must take the slow path, before and after. */
    HvRam *r = hv_ram_lookup(m, D);
    uint64_t pg = (D - r->pa) >> 14;
    check_that(BOTH(), "window: refill");
    r->code_pages[pg] = 1;
    hv_tlb_protect_code_page(&c, r, pg);
    check_that(c.spwin[0].write_addend == HV_SPWIN_NONE && spwin_on(&c, U, 0) && c.spwin[1].write_addend != HV_SPWIN_NONE, "window: a page that became code");
    check_that(!spwin_move(&c, U, 0, 1) && c.spwin[0].write_addend == HV_SPWIN_NONE, "window: writes to a code page let through");
    HvTlbEntry *e = hv_tlb_ent(&c, 1, 0); /* a write tag that the protector has not got to yet */
    e->write_tag = U - HV_TLB_ADJ;
    check_that(spwin_move(&c, U, 0, 0) && c.spwin[0].write_addend == HV_SPWIN_NONE, "window: copied a write tag of a code page");
    e->write_tag = hv_tlb_none(1);
    r->code_pages[pg] = 0;
#undef BOTH
}

/* A CPU that never runs here, but counts as running until something is asked of it: then it goes to sleep. */
static void *asleep(void *arg) {
    HvPerCpu *p = arg;
    while (__atomic_load_n(&p->req_seq, __ATOMIC_SEQ_CST) == __atomic_load_n(&p->ack_seq, __ATOMIC_SEQ_CST)) sched_yield();
    __atomic_store_n(&p->tlb_live, 0, __ATOMIC_SEQ_CST);
    return NULL;
}

/* The defaults, with no HV_ variable set, in each way a machine starts: the phone's app gives its own code memory. */
static void range_default(void) {
    static HvMachine a, b;
    static uint8_t rx[1 << 16], rw[1 << 16];
    const char *was = getenv("HV_RANGE_DROP");
    if (was) return; /* asked for something else */
    check_that(hv_machine_init(&a, 1 << 20) == 0 && hv_knob[HV_K_RANGEDROP] == 2048, "the Mac's start: ranges of up to 2048 pages are not dropped from the sender");
    hv_machine_free(&a);
    hv_knob[HV_K_RANGEDROP] = -1;
    check_that(hv_machine_init_jit(&b, rx, rw, sizeof rx) == 0 && hv_knob[HV_K_RANGEDROP] == 2048, "the phone's start: ranges of up to 2048 pages are not dropped from the sender");
}

/* TLBIs by range that end where the address space does: va + len is 0. */
static void top_of_memory(HvMachine *m, HvCpu *cpu) {
    hv_cpu_reset(cpu, m);
    pt_next = 0;
    const uint64_t TOP = 0ull - 0x4000, D = PT_PA + 0xc0000;
    uint64_t rK = alloc_table(), pa;
    map(rK, 14, 36, TOP, 3, D | PAGE | AF, 0);
    cpu->mair_el1 = 0xff;
    cpu->tcr_el1 = 28 | 2u << 14 | 28u << 16 | 1u << 30 | 5ull << 32;
    cpu->ttbr1_el1 = rK;
    cpu->sctlr_el1 |= 1;
    static const struct { uint32_t scale, num; } len[] = {{0, 0}, {1, 3}, {1, 7}, {2, 3}}; /* 2, 256, 512 and 8192 pages */
    for (int i = 0; i < 4; i++) {
        uint64_t pages = (uint64_t)(len[i].num + 1) << (5 * len[i].scale + 1);
        hv_mmu_access(cpu, TOP, HV_ACC_READ, 1, &pa);
        check_that(tlb_has(cpu, TOP, 1, D), "top of memory: no entry");
        msr(cpu, 0xd5088621u, 2ull << 46 | (uint64_t)len[i].scale << 44 | (uint64_t)len[i].num << 39 | ((0 - pages) & 0x1fffffffffull)); /* tlbi rvae1, x1 */
        check_that(!tlb_has(cpu, TOP, 1, D), "top of memory: a TLBI by range left the last page");
    }
    /* A range in 4 KB units that starts inside a 16 KB page and ends inside the next one. */
    const uint64_t P = 0ull - 0x20000;
    for (uint64_t i = 0; i < 4; i++) map(rK, 14, 36, P + i * 0x4000, 3, (D + i * 0x4000) | PAGE | AF, 0), hv_mmu_access(cpu, P + i * 0x4000, HV_ACC_READ, 1, &pa);
    msr(cpu, 0xd5088621u, 1ull << 46 | ((P + 0x7000) >> 12 & 0x1fffffffffull)); /* 2 units: the last of page 1, the first of page 2 */
    check_that(tlb_has(cpu, P, 1, D) && !tlb_has(cpu, P + 0x4000, 1, D + 0x4000) && !tlb_has(cpu, P + 0x8000, 1, D + 0x8000) && tlb_has(cpu, P + 0xc000, 1, D + 0xc000),
               "a TLBI by range in 4 KB units");
}

/* E0PD (the virt board advertises it): EL0 and unprivileged accesses to a half with TCR.E0PDx set fault at level 0. */
static void e0pd(HvMachine *m, HvCpu *cpu) {
    hv_cpu_reset(cpu, m);
    pt_next = 0;
    const uint64_t U = 0x4000, K = 0xfffffff000010000ull, D = PT_PA + 0xc0000;
    uint64_t r0 = alloc_table(), r1 = alloc_table();
    map(r0, 14, 36, U, 3, D | PAGE | AF | AP(1), 0);
    map(r1, 14, 36, K, 3, (D + 0x4000) | PAGE | AF | AP(1), 0); /* EL0 may read it: only E0PD stops it */
    cpu->mair_el1 = 0xff;
    cpu->tcr_el1 = 28 | 2u << 14 | 28u << 16 | 1u << 22 | 1u << 30 | 5ull << 32 | 1ull << 36;
    cpu->sctlr_el1 |= 1;
    cpu->ttbr0_el1 = r0, cpu->ttbr1_el1 = r1;
    expect("no E0PD: EL0 reads the upper half", cpu, K, HV_ACC_READ, 0, D + 0x4000, 0);
    cpu->tcr_el1 |= 1ull << 56;
    expect("E0PD1: EL0 faults at level 0", cpu, K, HV_ACC_READ, 0, 0, HV_FSC_TRANSLATION(0));
    expect("E0PD1: EL1 still reads it", cpu, K, HV_ACC_READ, 1, D + 0x4000, 0);
    expect("E0PD1: the lower half is not affected", cpu, U, HV_ACC_READ, 0, D, 0);
    cpu->tcr_el1 ^= 3ull << 55;
    expect("E0PD0: EL0 faults in the lower half", cpu, U, HV_ACC_READ, 0, 0, HV_FSC_TRANSLATION(0));
    expect("E0PD0: EL0 reads the upper half", cpu, K, HV_ACC_READ, 0, D + 0x4000, 0);
    cpu->tcr_el1 &= ~(3ull << 55);

    /* The default values, bit for bit (a guest reads these). */
    static const struct { uint32_t mrs; uint64_t v; const char *n; } vm[] = {
        {0xd5380001u, 0x611f0220ull, "MIDR_EL1"},
        {0xd5380401u, 0x1100000001110011ull, "ID_AA64PFR0_EL1"},
        {0xd5380501u, 0x0000000000000006ull, "ID_AA64DFR0_EL1"},
        {0xd5380601u, 0x0011100110212120ull, "ID_AA64ISAR0_EL1"},
        {0xd5380621u, 0x0000001110211011ull, "ID_AA64ISAR1_EL1"},
        {0xd5380701u, 0x0000000000100025ull, "ID_AA64MMFR0_EL1"},
        {0xd5380721u, 0x0000000000111000ull, "ID_AA64MMFR1_EL1"},
        {0xd5380741u, 0, "ID_AA64MMFR2_EL1"},
    };
    HvIdRegs keep = m->id;
    cpu->el = 1;
    for (unsigned i = 0; i < sizeof vm / sizeof *vm; i++) {
        cpu->x[1] = 1;
        hv_sysreg_mrs(cpu, vm[i].mrs, 0);
        char what[64];
        snprintf(what, sizeof what, "%s is not the default value", vm[i].n);
        check_that(cpu->x[1] == vm[i].v, what);
    }
    m->id = (HvIdRegs){.midr = 1, .pfr0 = 2, .dfr0 = 3, .isar0 = 4, .isar1 = 5, .mmfr0 = 6, .mmfr1 = 7, .mmfr2 = 1ull << 60};
    for (unsigned i = 0; i < sizeof vm / sizeof *vm; i++) {
        cpu->x[1] = 99;
        hv_sysreg_mrs(cpu, vm[i].mrs, 0);
        uint64_t want = i == 7 ? 1ull << 60 : i + 1;
        char what[64];
        snprintf(what, sizeof what, "%s does not read as the board's value", vm[i].n);
        check_that(cpu->x[1] == want, what);
    }
    m->id = keep;
}

int main(void) {
    static HvMachine m;
    static HvCpu cpu;
    hv_machine_init(&m, 1 << 20);
    pt = aligned_alloc(65536, PT_SIZE);
    hv_machine_add_ram(&m, PT_PA, PT_SIZE, pt, 0);
    hv_cpu_reset(&cpu, &m);

    expect("mmu off", &cpu, 0x12345678, HV_ACC_WRITE, 1, 0x12345678, 0);

    /* 16 KB granule, 48-bit TTBR0 (four levels), 39-bit TTBR1 (three levels). */
    uint64_t r0 = alloc_table(), r1 = alloc_table();
    cpu.ttbr0_el1 = r0 | 0x1234ull << 48; /* an ASID must not leak into the table address */
    cpu.ttbr1_el1 = r1;
    cpu.mair_el1 = 0x00ff;
    cpu.tcr_el1 = 16 | 2u << 14 | 25u << 16 | 1u << 30 | 5ull << 32 | 1ull << 37; /* T0SZ 16, TG0 16K, T1SZ 25, TG1 16K, TBI0 */
    cpu.sctlr_el1 |= 1;

    map(r0, 14, 48, 0x100004000, 3, 0x40008000 | PAGE | AF | AP(0), 0);
    expect("16K page", &cpu, 0x100004abc, HV_ACC_READ, 1, 0x40008abc, 0);
    expect("16K page, next page unmapped", &cpu, 0x100008000, HV_ACC_READ, 1, 0, HV_FSC_TRANSLATION(3));
    expect("16K, no level 1 table", &cpu, 0x7f0000000000, HV_ACC_READ, 1, 0, HV_FSC_TRANSLATION(1));
    expect("16K, VA above T0SZ", &cpu, 0x0001000000000000, HV_ACC_READ, 1, 0, HV_FSC_TRANSLATION(0));
    expect("TBI0 ignores the top byte", &cpu, 0x5a00000100004010, HV_ACC_READ, 1, 0x40008010, 0);
    cpu.tcr_el1 &= ~(1ull << 37);
    expect("without TBI0 a tag faults", &cpu, 0x5a00000100004010, HV_ACC_READ, 1, 0, HV_FSC_TRANSLATION(0));
    cpu.tcr_el1 |= 1ull << 37;

    map(r0, 14, 48, 0x200000000, 2, 0x82000000 | BLOCK | AF, 0);
    expect("16K: 32 MB block", &cpu, 0x201234560, HV_ACC_WRITE, 1, 0x83234560, 0);
    map(r0, 14, 48, 0x300000000, 3, 0x40010000 | PAGE, 0);
    expect("access flag clear", &cpu, 0x300000000, HV_ACC_READ, 1, 0, HV_FSC_ACCESS(3));

    /* Permissions. */
    map(r0, 14, 48, 0x100010000, 3, 0x40010000 | PAGE | AF | AP(2), 0); /* EL1 RO */
    expect("EL1 RO: read", &cpu, 0x100010000, HV_ACC_READ, 1, 0x40010000, 0);
    expect("EL1 RO: write", &cpu, 0x100010000, HV_ACC_WRITE, 1, 0, HV_FSC_PERMISSION(3));
    expect("EL1 only: EL0 read", &cpu, 0x100004000, HV_ACC_READ, 0, 0, HV_FSC_PERMISSION(3));
    map(r0, 14, 48, 0x100014000, 3, 0x40014000 | PAGE | AF | AP(1), 0); /* EL0 and EL1 RW */
    expect("EL0 RW: EL0 write", &cpu, 0x100014000, HV_ACC_WRITE, 0, 0x40014000, 0);
    expect("EL0 RW: EL1 cannot execute", &cpu, 0x100014000, HV_ACC_EXEC, 1, 0, HV_FSC_PERMISSION(3));
    expect("EL0 RW: EL0 executes", &cpu, 0x100014000, HV_ACC_EXEC, 0, 0x40014000, 0);
    cpu.pstate_extra |= HV_PSTATE_PAN;
    expect("PAN: EL1 read of an EL0 page", &cpu, 0x100014000, HV_ACC_READ, 1, 0, HV_FSC_PERMISSION(3));
    expect("PAN: EL1 page unaffected", &cpu, 0x100004000, HV_ACC_READ, 1, 0x40008000, 0);
    expect("PAN: LDTR uses EL0 rights", &cpu, 0x100014000, HV_ACC_READ, 0, 0x40014000, 0);
    cpu.pstate_extra &= ~(uint64_t)HV_PSTATE_PAN;
    map(r0, 14, 48, 0x100018000, 3, 0x40018000 | PAGE | AF | AP(3) | UXN, 0); /* RO both, EL0 XN */
    expect("UXN: EL0 exec", &cpu, 0x100018000, HV_ACC_EXEC, 0, 0, HV_FSC_PERMISSION(3));
    expect("UXN: EL1 exec", &cpu, 0x100018000, HV_ACC_EXEC, 1, 0x40018000, 0);
    map(r0, 14, 48, 0x10001c000, 3, 0x4001c000 | PAGE | AF | PXN, 0);
    expect("PXN: EL1 exec", &cpu, 0x10001c000, HV_ACC_EXEC, 1, 0, HV_FSC_PERMISSION(3));
    cpu.sctlr_el1 |= 1u << 19;
    expect("WXN: writable is not executable", &cpu, 0x100004000, HV_ACC_EXEC, 1, 0, HV_FSC_PERMISSION(3));
    cpu.sctlr_el1 &= ~(1ull << 19);
    expect("no WXN: executable", &cpu, 0x100004000, HV_ACC_EXEC, 1, 0x40008000, 0);

    /* APTable on a new level 1 table: bit 61 = no EL0, bit 62 = no writes. */
    map(r0, 14, 48, 0x500000000000, 3, 0x40020000 | PAGE | AF | AP(1), 1ull << 61);
    expect("APTable no-EL0", &cpu, 0x500000000000, HV_ACC_READ, 0, 0, HV_FSC_PERMISSION(3));
    map(r0, 14, 48, 0x600000000000, 3, 0x40024000 | PAGE | AF | AP(0), 1ull << 62);
    expect("APTable read-only", &cpu, 0x600000000000, HV_ACC_WRITE, 1, 0, HV_FSC_PERMISSION(3));
    expect("APTable read-only: read", &cpu, 0x600000000000, HV_ACC_READ, 1, 0x40024000, 0);

    /* TTBR1, 39-bit: starts at level 1. */
    map(r1, 14, 39, 0xffffffc012340000, 3, 0x40028000 | PAGE | AF, 0);
    expect("TTBR1 page", &cpu, 0xffffffc012343210, HV_ACC_READ, 1, 0x4002b210, 0);
    expect("TTBR1: hole between ranges", &cpu, 0xffff000012340000, HV_ACC_READ, 1, 0, HV_FSC_TRANSLATION(0));
    cpu.tcr_el1 |= 1u << 23;
    expect("EPD1 disables TTBR1 walks", &cpu, 0xffffffc012343210, HV_ACC_READ, 1, 0, HV_FSC_TRANSLATION(0));
    cpu.tcr_el1 &= ~(1ull << 23);

    /* The TLB only takes 16 KB or larger mappings. */
    uint64_t pa;
    hv_tlb_flush(&cpu);
    hv_mmu_access(&cpu, 0x100004000, HV_ACC_READ, 1, &pa);
    checks++;
    /* 0x40008000 is not RAM here, so nothing may be filled */
    if (hv_tag_ok(hv_tlb_ent(&cpu, (0x100004000 >> 14) & (HV_TLB_SIZE - 1), 1)->read_tag)) {
        printf("  FAIL TLB filled for non-RAM\n");
        failures++;
    }

    /* 4 KB granule, 39-bit TTBR0 (levels 1-3): pages, 2 MB and 1 GB blocks. */
    pt_next = 2 * 65536;
    uint64_t r4 = alloc_table();
    cpu.ttbr0_el1 = r4;
    cpu.tcr_el1 = 25 | 0u << 14 | 1u << 23 | 5ull << 32;
    map(r4, 12, 39, 0x12345000, 3, 0x40001000 | PAGE | AF, 0);
    expect("4K page", &cpu, 0x12345678, HV_ACC_READ, 1, 0x40001678, 0);
    map(r4, 12, 39, 0x40200000, 2, 0x80400000 | BLOCK | AF, 0);
    expect("4K: 2 MB block", &cpu, 0x40212345, HV_ACC_READ, 1, 0x80412345, 0);
    map(r4, 12, 39, 0x4000000000 - 0x40000000, 1, 0xc0000000 | BLOCK | AF, 0);
    expect("4K: 1 GB block", &cpu, 0x3fc0123456, HV_ACC_READ, 1, 0xc0123456, 0);
    hv_tlb_flush(&cpu);
    hv_mmu_access(&cpu, 0x12345678, HV_ACC_READ, 1, &pa);
    checks++;
    if (hv_tag_ok(hv_tlb_ent(&cpu, (0x12345678 >> 14) & (HV_TLB_SIZE - 1), 1)->read_tag)) {
        printf("  FAIL a 4K mapping went into the 16K TLB\n");
        failures++;
    }

    /* 64 KB granule, 42-bit TTBR0 (levels 2-3): pages and 512 MB blocks. */
    uint64_t r6 = alloc_table();
    cpu.ttbr0_el1 = r6;
    cpu.tcr_el1 = 22 | 1u << 14 | 1u << 23 | 5ull << 32;
    map(r6, 16, 42, 0x123450000, 3, 0x40050000 | PAGE | AF, 0);
    expect("64K page", &cpu, 0x12345abcd, HV_ACC_READ, 1, 0x4005abcd, 0);
    map(r6, 16, 42, 0x200000000, 2, 0x60000000 | BLOCK | AF, 0);
    expect("64K: 512 MB block", &cpu, 0x21234abcd, HV_ACC_READ, 1, 0x7234abcd, 0);
    map(r6, 16, 42, 0x300000000, 3, 0x40060000 | BLOCK | AF, 0);
    expect("block descriptor at level 3 is invalid", &cpu, 0x300000000, HV_ACC_READ, 1, 0, HV_FSC_TRANSLATION(3));

    /* TLBI RVAE1IS: 6 pages of 16 KB from the base drop, the ones after stay; also for a kernel range. */
    {
        static const uint64_t bases[2] = {0x100000000ull, 0xfffffe0012340000ull};
        for (int b = 0; b < 2; b++) {
            hv_tlb_flush(&cpu);
            int table = (bases[b] >> 55) & 1 ? 1 : 0;
            for (int k = 0; k < 8; k++) {
                uint64_t va = bases[b] + ((uint64_t)k << 14);
                HvTlbEntry *t = &(*hv_tlb_ent(&cpu, (va >> 14) & (HV_TLB_SIZE - 1), table));
                t->read_tag = va - HV_TLB_ADJ;
                t->addend = 0;
            }
            cpu.el = 1;
            cpu.x[1] = 5ull << 48 | 2ull << 46 | 0ull << 44 | 2ull << 39 | ((bases[b] >> 14) & 0x1fffffffffull);
            hv_sysreg_sys(&cpu, 0xd5088221u, 0); /* tlbi rvae1is, x1 */
            for (int k = 0; k < 8; k++) {
                uint64_t va = bases[b] + ((uint64_t)k << 14);
                int dropped = !hv_tag_ok(hv_tlb_ent(&cpu, (va >> 14) & (HV_TLB_SIZE - 1), table)->read_tag);
                checks++;
                if (dropped != (k < 6)) {
                    printf("  FAIL range TLBI, base %llx page %d: %s\n", (unsigned long long)bases[b], k,
                           dropped ? "dropped" : "kept");
                    failures++;
                }
            }
        }
    }

    /* A big kernel-range TLBI drops the kernel pages in the range and keeps the rest, the processes' entries included
       (it used to flush everything). 512 pages goes page by page, 6144 pages by a scan. */
    {
        static const struct { uint32_t scale, num, pages; } ranges[2] = {{1, 7, 512}, {2, 2, 6144}};
        const uint64_t base = 0xfffffe0040000000ull;
        for (int r = 0; r < 2; r++) {
            hv_tlb_flush(&cpu);
            const int32_t ks[6] = {0, 1, (int32_t)ranges[r].pages / 2, (int32_t)ranges[r].pages - 1, (int32_t)ranges[r].pages, (int32_t)ranges[r].pages + 300};
            for (int k = 0; k < 6; k++) {
                uint64_t va = base + ((uint64_t)ks[k] << 14);
                HvTlbEntry *t = hv_tlb_ent(&cpu, (va >> 14) & (HV_TLB_SIZE - 1), 1);
                t->read_tag = va - HV_TLB_ADJ;
                t->addend = 0;
            }
            uint64_t uva = 0x100000000ull + ((uint64_t)7000 << 14); /* a process's page, in a slot outside the range's */
            HvTlbEntry *u = hv_tlb_ent(&cpu, (uva >> 14) & (HV_TLB_SIZE - 1), 0);
            u->read_tag = uva - HV_TLB_ADJ;
            u->addend = 0;
            cpu.el = 1;
            cpu.x[1] = 0ull << 48 | 2ull << 46 | (uint64_t)ranges[r].scale << 44 | (uint64_t)ranges[r].num << 39 | ((base >> 14) & 0x1fffffffffull);
            hv_sysreg_sys(&cpu, 0xd5088221u, 0); /* tlbi rvae1is, x1 */
            for (int k = 0; k < 6; k++) {
                uint64_t va = base + ((uint64_t)ks[k] << 14);
                int dropped = !hv_tag_ok(hv_tlb_ent(&cpu, (va >> 14) & (HV_TLB_SIZE - 1), 1)->read_tag);
                checks++;
                if (dropped != (ks[k] < (int32_t)ranges[r].pages)) {
                    printf("  FAIL big kernel range %u pages, page %d: %s\n", ranges[r].pages, ks[k], dropped ? "dropped" : "kept");
                    failures++;
                }
            }
            checks++;
            if (!hv_tag_ok(hv_tlb_ent(&cpu, (uva >> 14) & (HV_TLB_SIZE - 1), 0)->read_tag)) {
                printf("  FAIL big kernel range %u pages dropped a process's entry\n", ranges[r].pages);
                failures++;
            }
        }
    }

    /* A TLBI by VA and ASID forgets the indirect-branch cache entries of that page
       for that address space, and nothing else. Entries are filled the way the dispatcher does it. */
    {
        hv_cpu_reset(&cpu, &m);
        cpu.tcr_el1 = 0;
        cpu.ttbr0_el1 = 7ull << 48;
        hv_ijc_switch(&cpu);
        uint64_t salt = cpu.ijc_salt[0];
        static const uint64_t vas[3] = {0x100004010ull, 0x100007ffcull, 0x100008010ull}; /* page P twice, then page Q */
        uint64_t *ents[3];
        static HvBlock fake[3];
        for (int i = 0; i < 3; i++) {
            fake[i] = (HvBlock){.va = vas[i], .flags = 0, .code = (uint32_t *)(uintptr_t)0x1234};
            hv_ijc_fill(&cpu, &fake[i], fake[i].va);
            ents[i] = m.percpu[0].ijc + (size_t)hv_ijc_index(vas[i] ^ salt) * 2;
        }
        hv_tlb_flush_va_asid(&cpu, 0x100004000ull, 7);
        int want[3] = {0, 0, 1};
        for (int i = 0; i < 3; i++) {
            checks++;
            if ((ents[i][0] != 0) != want[i]) {
                printf("  FAIL branch cache after TLBI of page P: entry %d %s\n", i, ents[i][0] ? "kept" : "dropped");
                failures++;
            }
        }
        /* Another address space's TLBI of page Q leaves this one's entry alone. */
        hv_tlb_flush_va_asid(&cpu, 0x100008000ull, 9);
        checks++;
        if (!ents[2][0]) {
            printf("  FAIL another ASID's TLBI dropped our entry\n");
            failures++;
        }
        hv_tlb_flush_va_asid(&cpu, 0x100008000ull, -1); /* all address spaces */
        checks++;
        uint64_t now = vas[2] ^ cpu.ijc_salt[0]; /* what a lookup would compare against now */
        if (m.percpu[0].ijc[(size_t)hv_ijc_index(now) * 2] == now) {
            printf("  FAIL an all-ASID TLBI kept the entry\n");
            failures++;
        }
    }

    /* A big range TLBI (128 MB) of one address space: only the cached targets in it go, found through the 32 MB chunks
       that hold any; the address space keeps its id (and so its other targets). */
    {
        hv_cpu_reset(&cpu, &m);
        cpu.tcr_el1 = 0;
        cpu.ttbr0_el1 = 7ull << 48;
        hv_ijc_switch(&cpu);
        uint64_t salt = cpu.ijc_salt[0];
        uint16_t cid = cpu.asid_cid[7];
        static const uint64_t vas[2] = {0x203004010ull, 0x210000020ull}; /* in the range (its 3rd chunk), past it */
        uint64_t *ents[2];
        static HvBlock fake[2];
        for (int i = 0; i < 2; i++) {
            fake[i] = (HvBlock){.va = vas[i], .flags = 0, .code = (uint32_t *)(uintptr_t)0x1234};
            hv_ijc_fill(&cpu, &fake[i], fake[i].va);
            ents[i] = m.percpu[0].ijc + (size_t)hv_ijc_index(vas[i] ^ salt) * 2;
        }
        hv_ijc_drop_range(&cpu, 0x200000000ull, 128ull << 20, 7);
        checks += 3;
        if (ents[0][0] == (vas[0] ^ salt)) printf("  FAIL big range kept a target in it\n"), failures++;
        if (ents[1][0] != (vas[1] ^ salt)) printf("  FAIL big range dropped a target past it\n"), failures++;
        if (cpu.asid_cid[7] != cid) printf("  FAIL big range dropped the whole address space\n"), failures++;
    }

    /* A code change drops the cached branch targets into its page (HV_IJC_PAGES): noted under one VA page when they
       were cached, just that page's; noted under none, none (only the return predictions); under several, all. */
    {
        hv_cpu_reset(&cpu, &m);
        cpu.tcr_el1 = 0;
        cpu.ttbr0_el1 = 7ull << 48;
        hv_ijc_switch(&cpu);
        HvCpu *self = hv_self;
        hv_self = &cpu;
        int knob = hv_knob[HV_K_IJCPAGES];
        hv_knob[HV_K_IJCPAGES] = 1;
        HvRam *r = &m.ram[0];
        const uint64_t P = 0x100004000ull, Q = 0x100008000ull;
        static HvBlock fb[2];
        struct { uint64_t note; int p_kept, q_kept; const char *what; } cases[] = {
            {P | 2, 0, 1, "noted at P"}, {0, 1, 1, "noted nowhere"}, {~0ull, 0, 0, "noted at several"}};
        for (int c = 0; c < 3; c++) {
            uint64_t salt = cpu.ijc_salt[0];
            uint64_t *ents[2];
            for (int i = 0; i < 2; i++) {
                fb[i] = (HvBlock){.va = (i ? Q + 0x20 : P + 0x10), .flags = 0, .code = (uint32_t *)(uintptr_t)0x1234};
                hv_ijc_fill(&cpu, &fb[i], fb[i].va);
                ents[i] = m.percpu[0].ijc + (size_t)hv_ijc_index(fb[i].va ^ salt) * 2;
            }
            r->code_pages[10] = 1;
            r->ijc_va[10] = cases[c].note;
            hv_invalidate_code(&m, r->pa + (10ull << 14));
            for (int i = 0; i < 2; i++) {
                int kept = ents[i][0] == (fb[i].va ^ salt) && cpu.ijc_salt[0] == salt;
                checks++;
                if (kept != (i ? cases[c].q_kept : cases[c].p_kept)) {
                    printf("  FAIL code change %s: the target in %s %s\n", cases[c].what, i ? "Q" : "P", kept ? "kept" : "dropped");
                    failures++;
                }
            }
            checks++;
            if (r->ijc_va[10] != 0) printf("  FAIL code change left the page's note\n"), failures++;
        }
        hv_knob[HV_K_IJCPAGES] = knob;
        hv_self = self;
    }

    /* A code change unchains the exits from other pages chained into its page, and only those: each page's are a list
       (HvRam.xhead through slot_xnext), as chain() in dispatch.c makes it. */
    {
        HvRam *r = &m.ram[0];
        uint32_t base = m.nslots + 16, pages[4] = {10, 11, 10, 10}, n0 = m.nxchained;
        for (uint32_t i = 0; i < 4; i++) {
            uint32_t idx = base + i, pg = pages[i];
            m.slots[idx] = 0x1000 + i;
            m.slot_site[idx] = NULL;
            m.slot_xpa[idx] = (r->pa + ((uint64_t)pg << 14)) | 1;
            m.slot_xnext[idx] = r->xhead[pg];
            r->xhead[pg] = idx + 1;
            m.nxchained++;
        }
        r->code_pages[10] = 1;
        hv_invalidate_code(&m, r->pa + (10ull << 14) + 0x40);
        for (uint32_t i = 0; i < 4; i++) {
            int gone = m.slots[base + i] == 0 && m.slot_xpa[base + i] == 0;
            checks++;
            if (gone != (pages[i] == 10)) printf("  FAIL code change %s an exit chained into page %u\n", gone ? "unchained" : "kept", pages[i]), failures++;
        }
        checks += 3;
        if (r->xhead[10]) printf("  FAIL the changed page's list is not empty\n"), failures++;
        if (r->xhead[11] != base + 2) printf("  FAIL the other page's list changed\n"), failures++;
        if (m.nxchained != n0 + 1) printf("  FAIL chained count %u, want %u\n", m.nxchained, n0 + 1), failures++;
        r->code_pages[11] = 1;
        hv_invalidate_code(&m, r->pa + (11ull << 14));
        checks++;
        if (m.slots[base + 1] || r->xhead[11] || m.nxchained != n0) printf("  FAIL the second page's exit stayed chained\n"), failures++;
    }

    /* Another CPU's big range TLBI (64 user pages of ASID 5: over the 32 done from here with HV_RANGE_DROP=0). With it, it is done from here in one pass:
       the second CPU's TLB slots and stashed entries in the range go, the rest stay, nothing is queued for it.
       Without, it is queued for that CPU to do (as before) and only happens when it does. */
    {
        static HvCpu cpu2;
        hv_cpu_reset_index(&cpu2, &m, 1);
        cpu2.sctlr_el1 = cpu.sctlr_el1, cpu2.tcr_el1 = cpu.tcr_el1, cpu2.mair_el1 = cpu.mair_el1;
        cpu2.ttbr0_el1 = 5ull << 48 | (cpu.ttbr0_el1 & 0x0000fffffffffffeull); /* running ASID 5: its live entries are that one's */
        HvPerCpu *p2 = cpu2.pc_state;
        const uint64_t base = 0x100000000ull;
        const int32_t ks[6] = {0, 1, 32, 63, 64, 100};
        for (int knob = 1; knob >= 0; knob--) {
            hv_knob[HV_K_RANGEDROP] = knob ? 1024 : 0;
            hv_tlb_flush(&cpu2);
            for (int k = 0; k < 6; k++) {
                uint64_t va = base + ((uint64_t)ks[k] << 14);
                HvTlbEntry *t = hv_tlb_ent(&cpu2, (va >> 14) & (HV_TLB_SIZE - 1), 0);
                t->read_tag = va - HV_TLB_ADJ;
                t->addend = 0;
            }
            /* a stashed (switched-out) address space of ASID 5: one page inside the range, one past it */
            HvTlbStash *st = &p2->stash[0];
            st->ttbr0 = 5ull << 48 | 0x4000;
            st->n = 2;
            st->ent[0] = (HvTlbEntry){.read_tag = base + (40ull << 14) - HV_TLB_ADJ, .write_tag = hv_tlb_none(0), .exec_tag = HV_EXEC_NONE};
            st->ent[1] = (HvTlbEntry){.read_tag = base + (200ull << 14) - HV_TLB_ADJ, .write_tag = hv_tlb_none(0), .exec_tag = HV_EXEC_NONE};
            p2->nreq = 0, p2->req_flags = 0;
            p2->tlb_live = knob; /* one that is asleep gets a big range queued whatever the setting */
            cpu.el = 1;
            cpu.x[1] = 5ull << 48 | 2ull << 46 | 0ull << 44 | 31ull << 39 | ((base >> 14) & 0x1fffffffffull); /* (31+1) << 1 = 64 pages */
            pthread_t sleeper;
            hv_cpu_process_requests(&cpu2);
            if (knob) pthread_create(&sleeper, NULL, asleep, p2);
            hv_sysreg_sys(&cpu, 0xd5088221u, 0); /* tlbi rvae1is, x1 */
            if (knob) pthread_join(sleeper, NULL); /* the CPU held a page, so it was waited for */
            int queued = p2->nreq != 0 || p2->req_flags != 0;
            checks++;
            if (queued == knob) {
                printf("  FAIL remote range, HV_RANGE_DROP %d: %s\n", knob ? 1024 : 0, queued ? "queued for the other CPU" : "not queued");
                failures++;
            }
            if (!knob) hv_cpu_process_requests(&cpu2); /* what it does when it next runs */
            for (int k = 0; k < 6; k++) {
                uint64_t va = base + ((uint64_t)ks[k] << 14);
                int dropped = !hv_tag_ok(hv_tlb_ent(&cpu2, (va >> 14) & (HV_TLB_SIZE - 1), 0)->read_tag);
                checks++;
                if (dropped != (ks[k] < 64)) {
                    printf("  FAIL remote range (knob %d), page %d: %s\n", knob, ks[k], dropped ? "dropped" : "kept");
                    failures++;
                }
            }
            if (knob) { /* the stash is the dropping CPU's job only on this path; the target's own TLBI handles it otherwise */
                checks += 2;
                if (hv_tag_ok(st->ent[0].read_tag)) printf("  FAIL remote range kept a stashed page in the range\n"), failures++;
                if (!hv_tag_ok(st->ent[1].read_tag)) printf("  FAIL remote range dropped a stashed page past the range\n"), failures++;
            }
            st->ttbr0 = 0, st->n = 0;
        }
        p2->tlb_live = 0;
        hv_knob[HV_K_RANGEDROP] = 0;
        /* A target in the middle of a page walk (of a page in the range): raced, so it is queued instead. */
        hv_tlb_flush(&cpu2);
        p2->walk_page[(p2->walk_seq >> 1) & 7] = base + (3ull << 14);
        __atomic_store_n(&p2->walk_seq, p2->walk_seq | 1, __ATOMIC_SEQ_CST);
        checks++;
        if (hv_tlbi_drop_remote_range(&cpu2, base, 64, 5, &held) != 0) printf("  FAIL remote range ignored a page walk in progress\n"), failures++;
        __atomic_store_n(&p2->walk_seq, p2->walk_seq + 1, __ATOMIC_SEQ_CST);
    }

    /* HV_WALK_LOG: a drop races only a walk of one of its pages, or a process switch's (any page); a walk of another
       page is let through. Walks under way, set up as walk_begin does (the page logged, then walk_seq odd). */
    {
        static HvCpu cpu3;
        hv_cpu_reset_index(&cpu3, &m, 1);
        HvPerCpu *p3 = cpu3.pc_state;
        const uint64_t P = 0x100004000ull, Q = 0x100008000ull;
        struct { const char *what; uint64_t walked; int knob, range, want; } cases[] = {
            {"a walk of another page", Q, 1, 0, 1},       {"a walk of the page", P + 0x10, 1, 0, 0},
            {"a process switch", ~0ull, 1, 0, 0},         {"a walk of another page, knob off", Q, 0, 0, 0},
            {"a range with the walked page in it", Q, 1, 1, 0}, {"a range without it", Q + (8ull << 14), 1, 1, 1},
            {"a tagged walk of another page", 0x5a00000000000000ull | Q, 1, 0, 1},
            {"a tagged walk of the page", 0x5a00000000000000ull | P, 1, 0, 0},
        };
        for (size_t c = 0; c < sizeof cases / sizeof cases[0]; c++) {
            hv_knob[HV_K_WALKLOG] = cases[c].knob;
            uint32_t seq = __atomic_load_n(&p3->walk_seq, __ATOMIC_SEQ_CST) & ~1u;
            uint64_t pg = cases[c].walked == ~0ull ? ~0ull : cases[c].walked & 0x00ffffffffffc000ull;
            p3->walk_page[(seq >> 1) & 7] = pg;
            __atomic_store_n(&p3->walk_seq, seq + 1, __ATOMIC_SEQ_CST);
            int r = cases[c].range ? hv_tlbi_drop_remote_range(&cpu3, P, 2, 5, &held) : hv_tlbi_drop_remote_va(&cpu3, P, 5, &held);
            __atomic_store_n(&p3->walk_seq, seq + 2, __ATOMIC_SEQ_CST);
            checks++;
            if ((r == 1) != cases[c].want) {
                printf("  FAIL remote drop during %s: %s\n", cases[c].what, r == 1 ? "done" : "raced");
                failures++;
            }
        }
        hv_knob[HV_K_WALKLOG] = 1;
    }

    linux_asids(&m, &cpu);
    linux_remote(&m);
    stack_windows(&m);
    top_of_memory(&m, &cpu);
    range_default();
    e0pd(&m, &cpu);

    printf("%d checks, %d failures\n", checks, failures);
    return failures != 0;
}
