/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef TUXVM_SYSREG_H
#define TUXVM_SYSREG_H

#include <stdint.h>

#include "cpu.h"

/* MRS, MSR (register and immediate), and SYS (DC, IC, TLBI, AT).
   Each returns 1 if the block must leave. */
int hv_sysreg_mrs(HvCpu *cpu, uint32_t insn, uint64_t pc);
int hv_sysreg_msr(HvCpu *cpu, uint32_t insn, uint64_t pc);
int hv_sysreg_sys(HvCpu *cpu, uint32_t insn, uint64_t pc);

/* Constant registers: the translator reads them inline. */
#define HV_CTR_EL0   0xb444c004ull /* 64-byte lines, PIPT I-cache, IDC and DIC: a write to code drops its translations by itself (hv_ic_ivau_drops) */
#define HV_DCZID_EL0 4ull          /* 64-byte DC ZVA */
#define HV_CNTFRQ    24000000ull
#define HV_FPCR_TRAPS 0x9f00u     /* FPCR's trap enables: they read as 0, as on a CPU that cannot trap */

/* The guest's counter (CNTPCT): host mach_absolute_time, which runs at 24 MHz. */
uint64_t hv_counter(void);

/* One TLBI on one CPU's own TLB and branch cache. */
void hv_tlbi_apply(HvCpu *cpu, uint32_t op1, uint32_t crn, uint32_t crm, uint32_t op2, uint64_t xt);

#endif
