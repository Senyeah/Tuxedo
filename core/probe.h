/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_PROBE_H
#define TUXVM_PROBE_H

#include <signal.h>
#include <stdint.h>

struct HvMachine;

/* Does the host's CPU run this word? One it refuses is undefined for the guest; copied, it would end the host's process.
   Common encodings are known to run. Any other is run once, alone, with every register at an address nothing is mapped at,
   so that it can reach no memory, and the answer is kept. 1 (as if it runs) while no handler of ours is in place, or with
   a debugger attached, which would get the signal. HV_UNDEF=0: always 1. */
int hv_insn_runs(struct HvMachine *m, uint32_t insn);

/* The host's signal handler for SIGILL, SIGSEGV and SIGBUS calls this first: 1 if the signal was a probe's, and the thread
   can go on (return from the handler). hv_probe_enable names that handler. */
int hv_probe_signal(int sig, void *ucontext);
void hv_probe_enable(void (*handler)(int, siginfo_t *, void *));
/* For tests, which have no handler: one that takes the probes' signals and leaves the rest as they were. */
void hv_probe_install(void);

/* Surely runs on every host (Armv8.4 and later): no need to ask. */
int hv_insn_known(uint32_t insn);

#endif
