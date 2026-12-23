/* SPDX-License-Identifier: GPL-2.0-or-later */
/* A guest instruction that the host's CPU refuses must be an exception in the guest, at the right address and with every
   register as it was, and must not end the host's process. Random words, each between instructions that count: an
   unallocated one gives EC 0, an allocated one goes on. HOSTFAULT=words. */
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ucontext.h>
#include <sys/wait.h>
#include <unistd.h>

#include "classify.h"
#include "dispatch.h"
#include "exception.h"
#include "jit_region.h"
#include "machine.h"
#include "memop.h"
#include "probe.h"
#include "sysreg.h"

#define PG 16384u
#define CODE 0x40000000ull
#define VEC (CODE + PG)
#define DATA (CODE + 2 * PG)
#define END (CODE + 3 * PG)

static HvMachine m;
static HvCpu cpu;
static uint8_t *ram;
static int failures, checks;

static void check(int ok, const char *what, uint32_t insn) {
    checks++;
    if (!ok && failures++ < 20) printf("  FAIL %s: %08x\n", what, insn);
}

static void reset(void) {
    for (int r = 0; r < 31; r++) cpu.x[r] = DATA + 0x2000 + 64u * (uint64_t)r;
    for (int r = 0; r < 32; r++) cpu.v[r] = (__uint128_t)0x3ff8000000000000ull << 64 | (0x4000000000000000ull + (uint64_t)r);
    cpu.sp = DATA + 0x3000, cpu.nzcv = 0x60000000;
    cpu.el = 0, cpu.spsel = 0, cpu.daif = 0;
    cpu.vbar_el1 = VEC, cpu.esr_el1 = 0xdead, cpu.elr_el1 = 0xdead, cpu.far_el1 = 0xdead, cpu.spsr_el1 = 0;
    cpu.cpacr_el1 = 3u << 20;
    cpu.pc = CODE;
}

/* Runs before + insn + after at CODE. The vector and the end stop the run. */
static int run(const uint32_t *w, int n) {
    hv_phys_write(&m, CODE, w, (unsigned)n * 4);
    m.stop_pc = END;
    return hv_run(&cpu);
}

static void word(uint32_t insn, int refused) {
    static HvCpu was;
    const uint32_t code[] = {0x91000400 /* add x0, x0, #1 */, 0xf100003f /* cmp x1, #0 */, 0x910004e7 /* add x7, x7, #1: x6, x7, x15, x18 live in the HvCpu */,
                             insn, 0x91000842 /* add x2, x2, #2 */, 0x58000050, 0xd61f0200 /* ldr x16, =END; br x16 */, (uint32_t)END, 0};
    reset();
    memcpy(was.x, cpu.x, sizeof was.x), memcpy(was.v, cpu.v, sizeof was.v);
    run(code, 9);
    int undef = cpu.esr_el1 == 1u << 25 && cpu.elr_el1 == CODE + 12 && cpu.pc == END; /* EC 0, IL */
    check(undef == refused, refused ? "a word the host refuses gave no undefined-instruction exception" : "a word the host runs is undefined for the guest", insn);
    if (!refused || !undef) return;
    was.x[0]++, was.x[7]++;
    was.x[17] = END, cpu.x[17] = cpu.x[17] == END ? END : 0; /* the vector's own */
    check(!memcmp(was.x, cpu.x, sizeof was.x) && !memcmp(was.v, cpu.v, sizeof was.v), "registers at the exception", insn);
    check(cpu.far_el1 == 0xdead && (cpu.spsr_el1 & 0xf00003cfu) == 0x20000000u && cpu.sp_el0 == DATA + 0x3000, "FAR, SPSR or SP at the exception", insn);
}

/* ---- the reference: each word as a plain program runs it, and the signal it gets ---- */
uint64_t scan_save[24], scan_base;
void scan_run(const void *code);
void scan_back(void);
__asm__(".text\n.p2align 2\n.globl _scan_run, _scan_back\n_scan_run:\n adrp x9, _scan_save@PAGE\n add x9, x9, _scan_save@PAGEOFF\n"
        "stp x19, x20, [x9]\n stp x21, x22, [x9, #16]\n stp x23, x24, [x9, #32]\n stp x25, x26, [x9, #48]\n stp x27, x28, [x9, #64]\n stp x29, x30, [x9, #80]\n mov x10, sp\n str x10, [x9, #96]\n"
        "stp d8, d9, [x9, #112]\n stp d10, d11, [x9, #128]\n stp d12, d13, [x9, #144]\n stp d14, d15, [x9, #160]\n mov x16, x0\n adrp x0, _scan_base@PAGE\n ldr x0, [x0, _scan_base@PAGEOFF]\n mov sp, x0\n"
        ".irp r, 1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,17,19,20,21,22,23,24,25,26,27,28,29,30\n mov x\\r, x0\n .endr\n br x16\n"
        "_scan_back:\n adrp x9, _scan_save@PAGE\n add x9, x9, _scan_save@PAGEOFF\n ldp x19, x20, [x9]\n ldp x21, x22, [x9, #16]\n ldp x23, x24, [x9, #32]\n ldp x25, x26, [x9, #48]\n ldp x27, x28, [x9, #64]\n"
        "ldp x29, x30, [x9, #80]\n ldr x10, [x9, #96]\n mov sp, x10\n ldp d8, d9, [x9, #112]\n ldp d10, d11, [x9, #128]\n ldp d12, d13, [x9, #144]\n ldp d14, d15, [x9, #160]\n ret\n");
static volatile int scan_sig;
static void scan_handler(int sig, siginfo_t *info, void *uc) {
    (void)info;
    scan_sig = sig;
    ((ucontext_t *)uc)->uc_mcontext->__ss.__pc = (uint64_t)(uintptr_t)scan_back;
}
static void hv_native_scan(const uint32_t *w, uint8_t *refused, int n) {
    stack_t st = {.ss_sp = malloc(1 << 16), .ss_size = 1 << 16};
    sigaltstack(&st, NULL);
    struct sigaction sa = {.sa_flags = SA_SIGINFO | SA_ONSTACK};
    sa.sa_sigaction = scan_handler;
    sigaction(SIGILL, &sa, NULL), sigaction(SIGSEGV, &sa, NULL), sigaction(SIGBUS, &sa, NULL);
    scan_base = (uint64_t)(uintptr_t)calloc(1, 1 << 20) + (1 << 19);
    HvJitRegion r;
    if (hv_jit_region_open(&r, 1 << 16)) _exit(1);
    for (int i = 0; i < n; i++) {
        uint32_t c[] = {w[i], 0x58000051, 0xd61f0220, (uint32_t)(uintptr_t)scan_back, (uint32_t)((uint64_t)(uintptr_t)scan_back >> 32)};
        hv_jit_write(&r, r.base, c, sizeof c);
        hv_jit_finish(&r, r.base, 5);
        scan_sig = 0;
        scan_run(r.base);
        refused[i] = scan_sig == SIGILL;
    }
}

/* What the host's CPU says of a word, asked apart from the engine: in a child, as a plain program. */
static void ask(const uint32_t *w, uint8_t *refused, int n) {
    int fd[2];
    if (pipe(fd)) exit(1);
    pid_t c = fork();
    if (!c) {
        hv_native_scan(w, refused, n);
        for (int at = 0; at < n;) {
            ssize_t k = write(fd[1], refused + at, (size_t)(n - at));
            if (k <= 0) _exit(1);
            at += (int)k;
        }
        _exit(0);
    }
    close(fd[1]);
    for (int at = 0; at < n;) {
        ssize_t k = read(fd[0], refused + at, (size_t)(n - at));
        if (k <= 0) printf("  the native scan stopped\n"), exit(1);
        at += (int)k;
    }
    int st;
    waitpid(c, &st, 0);
    close(fd[0]);
}

int main(void) {
    enum { N = 60000 };
    int want = getenv("HOSTFAULT") ? atoi(getenv("HOSTFAULT")) : N;
    setvbuf(stdout, NULL, _IONBF, 0);
    if (hv_machine_init(&m, 32 << 20)) return 1;
    hv_probe_install();
    ram = aligned_alloc(PG, PG * 4);
    memset(ram, 0, PG * 4);
    hv_machine_add_ram(&m, CODE, PG * 4, ram, 0);
    hv_cpu_reset(&cpu, &m);
    for (int o = 0; o < 0x800; o += 0x80) { /* ldr x17, =END; br x17: any exception ends the run */
        uint32_t v[] = {0x58000051, 0xd61f0220, (uint32_t)END, 0};
        memcpy(ram + PG + o, v, sizeof v);
    }

    word(0x7357ae2c, 1), word(0x7357ae2c, 1);
    word(0xd503201f, 0), word(0x4e20d400 /* fadd v0.4s */, 0);

    /* ERET at EL0 is undefined: it must not return to where the kernel's last exception came from, with its rights. */
    {
        static const uint32_t erets[] = {0xd69f03e0 /* eret */, 0xd69f0bff /* eretaa */, 0xd69f0fff /* eretab */};
        for (int i = 0; i < 3; i++) {
            const uint32_t code[] = {0xd503201f, erets[i], 0x58000050, 0xd61f0200, (uint32_t)END, 0};
            reset();
            cpu.elr_el1 = END, cpu.spsr_el1 = 0x3c5; /* EL1h */
            run(code, 6);
            check(cpu.esr_el1 == 1u << 25 && cpu.elr_el1 == CODE + 4 && (cpu.spsr_el1 & 0xf) == 0, "ERET at EL0", erets[i]);
        }
    }

    /* Trapped floating point: the guest reads the enables back as 0, as on a CPU without them, and a division goes on. */
    reset();
    const uint32_t fp[] = {0xd2800000 | 0x9f00 << 5 | 1, 0xd51b4401 /* msr fpcr, x1 */, 0xd53b4402 /* mrs x2, fpcr */, 0x9e6703e0 /* fmov d0, xzr */, 0x1e6e1001 /* fmov d1, #1 */,
                           0x1e601822 /* fdiv d2, d1, d0 */, 0xd51b441f /* msr fpcr, xzr */, 0x58000050, 0xd61f0200, (uint32_t)END, 0};
    run(fp, 11);
    check(cpu.x[2] == 0 && cpu.pc == END && cpu.esr_el1 == 0xdead, "trapped floating-point exceptions", 0);

    /* LDAPUR and STLUR: aligned, or the alignment fault (the guest is not offered LSE2). */
    for (int off = 0; off < 16; off++)
        for (int store = 0; store < 2; store++) {
            uint32_t insn = (store ? 0xd9000022u : 0xd9400022u) | (uint32_t)off << 12; /* x2, [x1, #off] */
            const uint32_t code[] = {insn, 0x58000050, 0xd61f0200, (uint32_t)END, 0};
            reset();
            uint8_t *at = ram + 2 * PG + 0x1000;
            for (int i = 0; i < 32; i++) at[i] = (uint8_t)(i * 7 + 1);
            uint64_t want_x;
            memcpy(&want_x, at + off, 8);
            cpu.x[1] = DATA + 0x1000, cpu.x[2] = store ? 0x1122334455667788ull : 0;
            run(code, 5);
            int crosses = off & 7;
            uint64_t mem;
            memcpy(&mem, at + off, 8);
            if (crosses) check(cpu.esr_el1 == (0x24u << 26 | 1u << 25 | (uint32_t)store << 6 | 0x21) && cpu.far_el1 == cpu.x[1] + (uint64_t)off && cpu.elr_el1 == CODE && mem == want_x, "misaligned LDAPUR or STLUR", insn);
            else check(cpu.esr_el1 == 0xdead && (store ? mem == 0x1122334455667788ull : cpu.x[2] == want_x), "aligned LDAPUR or STLUR", insn);
        }

    /* LDAR and STLR of a misaligned address: the alignment fault. */
    for (int store = 0; store < 2; store++) {
        const uint32_t code[] = {store ? 0xc89ffc22u : 0xc8dffc22u, 0x58000050, 0xd61f0200, (uint32_t)END, 0}; /* x2, [x1] */
        reset();
        cpu.x[1] = DATA + 0x1004;
        run(code, 5);
        check(cpu.esr_el1 == (0x24u << 26 | 1u << 25 | (uint32_t)store << 6 | 0x21) && cpu.far_el1 == DATA + 0x1004 && cpu.elr_el1 == CODE, "misaligned LDAR or STLR", code[0]);
    }

    /* Random words of the kinds that are copied, or run on the host's copy of memory. */
    static uint32_t w[N];
    static uint8_t refused[N];
    uint64_t s = 88172645463325252ull;
    int n = 0;
    if (want > N) want = N;
    while (n < want) {
        s ^= s << 13, s ^= s >> 7, s ^= s << 17;
        uint32_t i = (uint32_t)(s >> 16);
        HvInsnKind k = hv_classify(i);
        HvMemOp op;
        if (k == HV_INSN_MEMORY ? hv_mem_decode(i, &op) != 0 || !(op.kind == HV_MEM_ORDERED || op.kind == HV_MEM_CAS || op.kind == HV_MEM_ATOMIC || op.kind == HV_MEM_CASP || op.kind == HV_MEM_VEC_MULTI || op.kind == HV_MEM_VEC_SINGLE) : k != HV_INSN_COPY) continue;
        w[n++] = i;
    }
    ask(w, refused, n);
    int bad = 0;
    for (int i = 0; i < n; i++) word(w[i], refused[i]), bad += refused[i];
    printf("Host faults: %d random words, %d refused by the host; %d checks, %d failures\n", n, bad, checks, failures);
    return failures != 0;
}
