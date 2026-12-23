/* SPDX-License-Identifier: GPL-2.0-or-later */
/* Random user programs made of what depends on its own address: each runs address-free (HV_PIC) in four address spaces,
   while kicks make its process old, and must leave what the same program leaves with HV_PIC=0.
   test_picfuzz [programs [seed]] */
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
#define PAGE(n) (RAM_PA + (uint64_t)(n) * P)
#define STACK_VA 0x30000000ull
#define STOP_VA 0x31000000ull
#define KSTACK_VA 0xfffffff000008000ull
#define VEC_VA 0xfffffff000000000ull
#define WORDS (2 * P / 4)

/* EL1's handler: hashes ELR, ESR and FAR into TPIDR_EL1 and goes on after the instruction; one that left the code ends the program (STOP_VA). */
__asm__(".text\n.p2align 2\n.globl _fz_vec\n_fz_vec:\n"
        "stp x0, x1, [sp, #-16]!\nmrs x0, elr_el1\nmrs x1, tpidr_el1\neor x1, x0, x1, ror #7\nmrs x0, esr_el1\nror x1, x1, #9\nadd x1, x0, x1\n"
        "lsr x0, x0, #26\ncmp x0, #0x24\nb.ne 1f\nmrs x0, far_el1\nror x1, x1, #11\nadd x1, x0, x1\n1: msr tpidr_el1, x1\nmrs x0, esr_el1\nlsr x0, x0, #26\n"
        "cmp x0, #0x20\nb.eq 3f\ncmp x0, #0x22\nb.eq 3f\ncmp x0, #0x15\nb.eq 2f\nmrs x0, elr_el1\nadd x0, x0, #4\nmsr elr_el1, x0\n2: ldp x0, x1, [sp], #16\neret\n3: mov x0, #0x31000000\nmsr elr_el1, x0\nb 2b\n.globl _fz_end\n_fz_end:\n");
extern const char fz_vec[], fz_end[];

static HvMachine m;
static HvCpu cpu;
static uint8_t *ram, *pt;
static uint32_t used;
static _Atomic int stop_kicks;
static uint64_t seed;

static uint32_t rnd(uint32_t n) {
    seed ^= seed << 13, seed ^= seed >> 7, seed ^= seed << 17;
    return (uint32_t)((seed * 0x2545f4914f6cdd1dull) >> 32) % n;
}
static uint64_t table(void) {
    uint64_t pa = PT_PA + (uint64_t)used++ * P;
    memset(pt + (pa - PT_PA), 0, P);
    return pa;
}
static void map(uint64_t root, uint64_t va, uint64_t pa, uint64_t bits) {
    uint64_t *e = &((uint64_t *)(void *)(pt + (root - PT_PA)))[va >> 25 & 0x7ff];
    if (!(*e & 1)) *e = table() | 3;
    ((uint64_t *)(void *)(pt + ((*e & 0xffffffffc000ull) - PT_PA)))[va >> 14 & 0x7ff] = pa | 3 | 3u << 8 | 1u << 10 | bits;
}

static uint32_t code[WORDS];
/* Registers a program may change: not x29 (the budget), x30 only by calls and what restores it. */
static uint32_t reg(void) { return rnd(29); }

/* Programs live in a few small islands, some over the end of the first page; the rest is a way out. */
static void make(void) {
    for (uint32_t i = 0; i < WORDS; i++) code[i] = 0; /* UDF */
    uint32_t n = 60 + rnd(300), base = rnd(3) ? P / 4 - rnd(n) : rnd(P / 4);
    uint32_t end = base + n;
    uint32_t subs = end + 4; /* four leaves of 8 words after it */
    for (uint32_t k = 0; k < 4; k++) {
        uint32_t *w = &code[subs + k * 8];
        w[0] = 0x91000400 | (k + 1) << 10 | (20 + k) << 5 | (20 + k); /* add x20+k, x20+k, #k+1 */
        w[1] = rnd(2) ? 0x10000000 | (rnd(1u << 12) << 5) | reg() : 0xd503201f; /* adr */
        w[2] = rnd(3) ? 0xd503201f : 0xd4000001 | rnd(65536) << 5; /* svc */
        w[3] = 0xd65f03c0;
        w[4] = 0xa9bf7bfd, w[5] = 0x94000000 | ((uint32_t)-5 & 0x3ffffff), w[6] = 0xa8c17bfd, w[7] = 0xd65f03c0; /* calls w[0] and returns */
    }
    static uint8_t kind[WORDS + 1]; /* 255: the second half of a pair, where no branch may go (a jump to a BR alone could loop for ever) */
    for (uint32_t i = base; i < end; i++) {
        kind[i] = (uint8_t)rnd(24);
        if (kind[i] == 15 || kind[i] == 16 || kind[i] == 17 || kind[i] == 21) {
            if (i + 1 < end) kind[++i] = 255;
            else kind[i] = 0;
        }
    }
    kind[end] = 0;
    for (uint32_t i = base; i < end; i++) {
        uint32_t left = end - i, r = reg(), to, back, w;
        do to = i + 1 + rnd(left < 40 ? left : 40); while (kind[to] == 255);
        do back = i - rnd(i - base + 1); while (kind[back] == 255);
        uint32_t sub = subs + rnd(4) * 8 + rnd(2) * 4;
        switch (kind[i]) {
        case 0: case 1: w = 0x10000000 | rnd(4) << 29 | rnd(1u << 19) << 5 | r; break;                             /* adr */
        case 2: case 3: w = 0x90000000 | rnd(4) << 29 | rnd(1u << 19) << 5 | r; break;                             /* adrp */
        case 4: w = 0x18000000 | ((base + rnd(n) - i) & 0x7ffff) << 5 | r; break;                                 /* ldr w, literal */
        case 5: w = 0x58000000 | (((base + rnd(n)) - i) & 0x7ffff) << 5 | r; break;                               /* x (any alignment) */
        case 6: w = 0x98000000 | ((base + rnd(n) - i) & 0x7ffff) << 5 | r; break;                                 /* sw */
        case 7: w = (rnd(2) ? 0x9c000000 : 0x5c000000) | ((base + rnd(n) - i) & 0x7ffff) << 5 | rnd(32); break;     /* q, d */
        case 8: w = 0x14000000 | (to - i); break;
        case 9: w = 0x54000000 | (to - i) << 5 | rnd(16); break;
        case 10: w = 0x34000000 | rnd(2) << 24 | rnd(2) << 31 | (to - i) << 5 | r; break;                         /* cbz */
        case 11: w = 0x36000000 | rnd(2) << 24 | rnd(32) << 19 | (to - i) << 5 | r; break;                        /* tbz */
        case 12: case 13: case 14: w = 0x94000000 | ((sub - i) & 0x3ffffff); break;                               /* bl */
        case 15: case 16: /* blr or br through adr */
            r = 8 + rnd(11);
            do to = i + 2 + rnd(left - 1 < 20 ? left - 1 : 20); while (kind[to] == 255);
            if (rnd(2)) code[i] = 0x10000000 | ((sub - i) & 0x7ffff) << 5 | r, w = 0xd63f0000 | r << 5;
            else code[i] = 0x10000000 | ((to - i) & 0x7ffff) << 5 | r, w = 0xd61f0000 | r << 5;
            i++;
            break;
        case 17: /* back, while the budget lasts */
            code[i] = 0xd10007bd; /* sub x29, x29, #1 */
            i++;
            w = 0x36000000 | 1u << 31 | 31u << 19 | ((back - i) & 0x3fff) << 5 | 29; /* tbz x29, #63, back */
            break;
        case 18: w = 0xd4000001 | rnd(65536) << 5; break;                                                          /* svc */
        case 19: w = rnd(2) ? 0xd4200000 | rnd(65536) << 5 : 0x00000000 | rnd(65536); break;                       /* brk, udf */
        case 20: w = 0xf9400000 | rnd(4096) << 10 | reg() << 5 | r; break;                                         /* ldr x, [any]: most fault */
        case 21: w = 0xa9bf0000 | reg() << 10 | 31 << 5 | r, code[i] = w, i++, w = 0xa8c10000 | reg() << 10 | 31 << 5 | reg(); break; /* push, pop */
        case 22: w = 0xb1000000 | rnd(4096) << 10 | reg() << 5 | r; break;                                         /* adds */
        default: w = rnd(2) ? 0xca000000 | reg() << 16 | reg() << 5 | r : 0xaa1e03e0 | r; break;                   /* eor; mov r, x30 */
        }
        code[i] = w;
    }
    code[end] = 0x58000000 | 2 << 5 | 30, code[end + 1] = 0xd65f03c0; /* ldr x30, STOP_VA; ret: a return, as a program ends */
    code[end + 2] = (uint32_t)STOP_VA, code[end + 3] = 0;
    code[WORDS - 1] = base; /* where it starts */
}

typedef struct { uint64_t x[31], sp, nzcv, hash; __uint128_t v[32]; int r; uint64_t pc; } State;

static int run(uint64_t root, int asid, uint64_t va, State *s) {
    cpu.mair_el1 = 0xff;
    cpu.tcr_el1 = 28 | 2u << 14 | 28u << 16 | 1u << 30 | 5ull << 32 | 1ull << 36;
    cpu.cpacr_el1 = 3u << 20;
    uint64_t old = cpu.ttbr0_el1;
    cpu.ttbr0_el1 = root | (uint64_t)asid << 48;
    if (!(cpu.sctlr_el1 & 1)) cpu.sctlr_el1 |= 1, hv_tlb_flush(&cpu);
    hv_tlb_switch_user(&cpu, old, cpu.ttbr0_el1);
    hv_ijc_switch(&cpu);
    cpu.vbar_el1 = VEC_VA;
    cpu.el = 0, cpu.spsel = 0, cpu.daif = 0, cpu.nzcv = 0;
    cpu.sp_el1 = KSTACK_VA + P;
    for (int r = 0; r < 31; r++) cpu.x[r] = 0x0101010101010101ull * (uint64_t)r;
    memset(cpu.v, 0, sizeof cpu.v);
    memset(ram + 4 * P, 0, P);
    cpu.sp = STACK_VA + P / 2, cpu.x[29] = 300, cpu.x[30] = STOP_VA, cpu.tpidr_el1 = 0;
    cpu.pc = va + code[WORDS - 1] * 4ull;
    m.stop_pc = STOP_VA;
    memset(s, 0, sizeof *s);
    s->r = hv_run(&cpu);
    memcpy(s->x, cpu.x, sizeof s->x), memcpy(s->v, cpu.v, sizeof s->v);
    s->sp = cpu.sp, s->nzcv = cpu.nzcv & 0xf0000000, s->hash = cpu.tpidr_el1, s->pc = cpu.pc;
    return s->r != HV_EXIT_HALT || s->pc != STOP_VA;
}

static void *kicks(void *unused) {
    (void)unused;
    while (!atomic_load(&stop_kicks)) usleep(20), hv_machine_kick_all(&m);
    return NULL;
}

int main(int argc, char **argv) {
    int programs = argc > 1 ? atoi(argv[1]) : 1500, failures = 0;
    uint64_t s0 = argc > 2 ? strtoull(argv[2], NULL, 0) : 1;
    setvbuf(stdout, NULL, _IONBF, 0);
    if (hv_machine_init(&m, 16 << 20)) return 1;
    ram = aligned_alloc(P, P * 16), pt = aligned_alloc(P, P * 64);
    memset(ram, 0, P * 16);
    hv_machine_add_ram(&m, RAM_PA, P * 16, ram, 0);
    hv_machine_add_ram(&m, PT_PA, P * 64, pt, 0);
    hv_cpu_reset(&cpu, &m);
    for (int o = 0; o < 0x800; o += 0x80) memcpy(ram + 5 * P + o, fz_vec, (size_t)(fz_end - fz_vec));
    uint64_t kroot = table(), roots[4], vas[4];
    map(kroot, VEC_VA & 0xfffffffffull, PAGE(5), 0), map(kroot, KSTACK_VA & 0xfffffffffull, PAGE(6), 1ull << 53);
    cpu.ttbr1_el1 = kroot;
    seed = s0 * 0x9e3779b97f4a7c15ull + 1;
    for (int i = 0; i < 4; i++) {
        static const uint64_t at[4] = {0x10000000ull, 0x7ff8c000ull, 0x204a4000ull, 0x10000000ull};
        roots[i] = table(), vas[i] = at[i];
        map(roots[i], vas[i], PAGE(0), 3u << 6), map(roots[i], vas[i] + P, PAGE(2), 3u << 6); /* two pages that are not neighbours in memory */
        map(roots[i], STACK_VA, PAGE(4), 1u << 6), map(roots[i], STOP_VA, PAGE(8), 3u << 6);
    }
    pthread_t t;
    pthread_create(&t, NULL, kicks, NULL);
    uint64_t halted = 0;
    for (int n = 0; n < programs && failures < 10; n++) {
        static State want[4], got;
        make();
        hv_phys_write(&m, PAGE(0), code, P), hv_phys_write(&m, PAGE(2), code + P / 4, P);
        hv_knob[HV_K_PIC] = 0;
        int bad[4];
        for (int i = 0; i < 4; i++) bad[i] = run(roots[i], i + 1, vas[i], &want[i]), halted += !bad[i];
        for (int round = 0; round < 3; round++) {
            hv_knob[HV_K_PIC] = round == 0 ? 200 : 2 + (int)rnd(4);
            memset(cpu.pc_state->pic_age, 0, sizeof cpu.pc_state->pic_age);
            for (int i = 0; i < 4; i++) {
                run(roots[i], i + 1, vas[i], &got);
                if (!memcmp(&got, &want[i], sizeof got)) continue;
                printf("  FAIL program %d (seed %llu) space %d round %d: exit %d/%d pc %llx/%llx hash %llx/%llx\n", n, (unsigned long long)s0, i, round, got.r, want[i].r,
                       (unsigned long long)got.pc, (unsigned long long)want[i].pc, (unsigned long long)got.hash, (unsigned long long)want[i].hash);
                for (int r = 0; r < 31; r++)
                    if (got.x[r] != want[i].x[r]) printf("    x%d %llx, wanted %llx\n", r, (unsigned long long)got.x[r], (unsigned long long)want[i].x[r]);
                failures++;
                break;
            }
        }
    }
    atomic_store(&stop_kicks, 1);
    pthread_join(t, NULL);
    int pic = 0;
    for (int i = 0; i < m.nblocks; i++) pic += !!(m.blocks[i].flags & HV_BLOCK_PIC);
    printf("Address-free fuzz: %d programs, %llu of %d ran to their end, %d of the last %d blocks address-free, %llu exceptions, %d failures\n", programs, (unsigned long long)halted, programs * 4,
           pic, m.nblocks, (unsigned long long)cpu.pc_state->st.exceptions, failures);
    return failures != 0;
}
