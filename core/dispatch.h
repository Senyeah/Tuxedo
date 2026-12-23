/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_DISPATCH_H
#define TUXVM_DISPATCH_H

#include "cpu.h"
#include "machine.h"

/* Runs translated code until the CPU halts, the test stop PC is reached, or
   something the dispatcher cannot handle happens. Returns the HV_EXIT_* reason. */
int hv_run(HvCpu *cpu);
/* Runs a single block (after interrupt checks). */
int hv_run_one(HvCpu *cpu);

/* Drops every translated block (the JIT region is reused from the start). */
void hv_flush_blocks(HvMachine *m);

void hv_enter(HvCpu *cpu, void *block);
/* While hv_run runs, the host FPCR/FPSR hold the guest's; these move them in and out. */
void hv_fp_enter(HvCpu *cpu);
void hv_fp_leave(HvCpu *cpu);

/* The HV_BLOCK_* state blocks for this CPU are translated under now. */
uint32_t hv_block_flags(HvCpu *cpu);
/* After an exception or return: the next block's code, or NULL if the dispatcher has something to do first.
   *looked_up: it was not in this CPU's own branch cache. */
void *hv_fast_resume(HvCpu *cpu, int *looked_up);
void hv_debug_el0_in_kernel(HvCpu *cpu, const char *what);

#endif
