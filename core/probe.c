/* SPDX-License-Identifier: GPL-2.0-or-later */
#include "probe.h"

#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/sysctl.h>
#include <sys/ucontext.h>
#include <unistd.h>

#include "classify.h"
#include "machine.h"
#include "memop.h"

extern void hv_probe_run(const void *slot, uint64_t *save); /* enter.S */
extern void hv_probe_back(void);

static __thread struct {
    const uint32_t *slot; /* the word running now, or NULL */
    uint64_t *save;
    int sig;
} running;

static void (*ours)(int, siginfo_t *, void *);
static struct sigaction prior[3];
static const int sigs[3] = {SIGILL, SIGSEGV, SIGBUS};

int hv_probe_signal(int sig, void *ucontext) {
    ucontext_t *uc = ucontext;
    if (!running.slot || uc->uc_mcontext->__ss.__pc != (uint64_t)(uintptr_t)running.slot) return 0;
    running.sig = sig;
    running.slot = NULL;
    uc->uc_mcontext->__ss.__x[17] = (uint64_t)(uintptr_t)running.save;
    uc->uc_mcontext->__ss.__pc = (uint64_t)(uintptr_t)hv_probe_back;
    return 1;
}

void hv_probe_enable(void (*handler)(int, siginfo_t *, void *)) { __atomic_store_n(&ours, handler, __ATOMIC_RELEASE); }

static void test_handler(int sig, siginfo_t *info, void *uc) {
    (void)info;
    if (hv_probe_signal(sig, uc)) return;
    for (int i = 0; i < 3; i++)
        if (sigs[i] == sig) sigaction(sig, &prior[i], NULL);
}

void hv_probe_install(void) {
    struct sigaction sa = {.sa_flags = SA_SIGINFO | SA_ONSTACK};
    sa.sa_sigaction = test_handler;
    for (int i = 0; i < 3; i++) sigaction(sigs[i], &sa, &prior[i]);
    hv_probe_enable(test_handler);
}

/* Our handler is still the one, on this thread's own signal stack (the word runs with a guest-like SP), and no debugger
   takes the signal first. */
static int ready(void) {
    void (*h)(int, siginfo_t *, void *) = __atomic_load_n(&ours, __ATOMIC_ACQUIRE);
    if (!h) return 0;
    for (int i = 0; i < 3; i++) {
        struct sigaction now;
        if (sigaction(sigs[i], NULL, &now) || !(now.sa_flags & SA_SIGINFO) || now.sa_sigaction != h) return 0;
    }
    struct kinfo_proc info = {0};
    size_t n = sizeof info;
    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()};
    if (sysctl(mib, 4, &info, &n, NULL, 0) || info.kp_proc.p_flag & P_TRACED) return 0;
    stack_t st;
    if (sigaltstack(NULL, &st)) return 0;
    if (st.ss_flags & SS_DISABLE) {
        st = (stack_t){.ss_sp = malloc(1u << 16), .ss_size = 1u << 16}; /* a test's thread: it has none, and keeps this */
        if (!st.ss_sp || sigaltstack(&st, NULL)) return 0;
    }
    return 1;
}

/* Runs it. 1: the host's CPU ran it, or stopped at its memory access. */
static int ask(HvMachine *m, uint32_t insn) {
    static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER; /* one slot, and hardly ever used */
    uint64_t save[24];
    uint32_t w[HV_JIT_RESERVED] = {insn, 0x58000071 /* ldr x17, 1f */, 0x58000090 /* ldr x16, 2f */, 0xd61f0200 /* br x16 */};
    uint64_t back = (uint64_t)(uintptr_t)hv_probe_back, at = (uint64_t)(uintptr_t)save;
    w[4] = (uint32_t)at, w[5] = (uint32_t)(at >> 32), w[6] = (uint32_t)back, w[7] = (uint32_t)(back >> 32);
    uint32_t *slot = m->jit.base + m->jit.capacity - HV_JIT_RESERVED;
    pthread_mutex_lock(&mu);
    hv_jit_write(&m->jit, slot, w, sizeof w);
    hv_jit_finish(&m->jit, slot, HV_JIT_RESERVED);
    running.save = save, running.sig = 0;
    __atomic_signal_fence(__ATOMIC_SEQ_CST);
    running.slot = slot;
    __atomic_signal_fence(__ATOMIC_SEQ_CST);
    hv_probe_run(slot, save);
    __atomic_signal_fence(__ATOMIC_SEQ_CST);
    running.slot = NULL;
    pthread_mutex_unlock(&mu);
    return running.sig != SIGILL;
}

static int logical_imm_ok(uint32_t insn) {
    uint32_t n = (insn >> 22) & 1, immr = (insn >> 16) & 63, imms = (insn >> 10) & 63, sf = insn >> 31;
    if (!sf && n) return 0;
    uint32_t v = n << 6 | (~imms & 63);
    if (v < 2) return 0;
    uint32_t levels = (1u << (31 - __builtin_clz(v))) - 1;
    (void)immr;
    return (imms & levels) != levels;
}

int hv_insn_known(uint32_t i) {
    uint32_t sf = i >> 31, op = (i >> 29) & 3, imm6 = (i >> 10) & 63;
    if ((i & 0xfffff01fu) == 0xd503201fu) return 1;                                     /* hints */
    if ((i & 0x1f800000u) == 0x11000000u) return 1;                                     /* ADD, SUB (immediate) */
    if ((i & 0x1f800000u) == 0x12000000u) return logical_imm_ok(i);
    if ((i & 0x1f800000u) == 0x12800000u) return op != 1 && (sf || !(i >> 22 & 1));     /* MOVN, MOVZ, MOVK */
    if ((i & 0x1f800000u) == 0x13000000u) return op != 3 && (i >> 22 & 1) == sf && (sf || !((i >> 15 | i >> 21) & 1)); /* SBFM, BFM, UBFM */
    if ((i & 0x1f000000u) == 0x0a000000u) return sf || imm6 < 32;                       /* AND ... (shifted register) */
    if ((i & 0x1f200000u) == 0x0b000000u) return (i >> 22 & 3) != 3 && (sf || imm6 < 32); /* ADD, SUB (shifted) */
    if ((i & 0x1fe00000u) == 0x0b200000u) return (i >> 10 & 7) <= 4;                    /* ADD, SUB (extended) */
    if ((i & 0x3fe00800u) == 0x1a800000u) return 1;                                     /* CSEL and family */
    if ((i & 0x3fe00410u) == 0x3a400000u) return 1;                                     /* CCMN, CCMP */
    if ((i & 0x7fe0f000u) == 0x1ac02000u) return 1;                                     /* LSLV, LSRV, ASRV, RORV */
    if ((i & 0x7fe0f800u) == 0x1ac00800u) return 1;                                     /* UDIV, SDIV */
    if ((i & 0x7fe00000u) == 0x1b000000u) return 1;                                     /* MADD, MSUB */
    if (hv_classify(i) == HV_INSN_MEMORY) { /* the plain ones; what is copied is made anew by the translator */
        HvMemOp o;
        if (hv_mem_decode(i, &o)) return 1; /* undefined already */
        return o.kind == HV_MEM_SINGLE || o.kind == HV_MEM_PAIR || o.kind == HV_MEM_LITERAL || o.kind == HV_MEM_LDRA || o.kind == HV_MEM_EXCL;
    }
    return 0;
}

int hv_insn_runs(HvMachine *m, uint32_t insn) {
    if (hv_insn_known(insn) || !hv_knob[HV_K_UNDEF]) return 1;
    /* The answer beside the word it is for: the word << 2 | 2 | runs. */
    static uint64_t kept[1u << 16];
    uint64_t *k = &kept[insn * 2654435761u >> 16], v = __atomic_load_n(k, __ATOMIC_RELAXED);
    if (v >> 2 == insn && v & 2) return (int)(v & 1);
    int can = HV_JIT_HAS_RESERVED(&m->jit) && ready();
    static int said; /* once: the log must show if a traced process runs without the probe */
    if (!__atomic_exchange_n(&said, 1, __ATOMIC_RELAXED))
        fprintf(stderr, "tuxvm: undefined-instruction probe: %s\n", can ? "on" : "off (no reserved slot, a foreign signal handler or a debugger)");
    if (!can) return 1;
    int runs = ask(m, insn);
    __atomic_store_n(k, (uint64_t)insn << 2 | 2 | (uint64_t)runs, __ATOMIC_RELAXED);
    return runs;
}
