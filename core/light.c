/* SPDX-License-Identifier: GPL-2.0-or-later */
/* System calls and exception returns without the full helper. This file and exception.c are built without SIMD, and what
   they call here uses none, so the guest's SIMD registers stay where they are: saving and loading all 32 twice a system
   call was a tenth of its time. */
#include "dispatch.h"

#include <mach/mach_time.h>

#include "exception.h"
#include "mmu.h"
#include "translate.h"

uint32_t hv_block_flags(HvCpu *cpu) {
    uint32_t flags = cpu->el ? HV_BLOCK_EL1 : 0;
    if (cpu->el && cpu->spsel) flags |= HV_BLOCK_SPX;
    if (cpu->el && (cpu->pstate_extra & HV_PSTATE_PAN)) flags |= HV_BLOCK_PAN;
    uint32_t fpen = (cpu->cpacr_el1 >> 20) & 3;
    if (fpen == 0 || fpen == 2 || (fpen == 1 && cpu->el == 0)) flags |= HV_BLOCK_FPOFF;
    return flags;
}

/* After an SVC or ERET, the block the CPU goes to next, if the dispatcher has
   nothing to do first: no request, interrupt or timer due, no flush, and the
   block in this CPU's indirect-branch cache for the new state. hv_helper then
   resumes there instead of leaving (a hundred thousand round trips a second). */
void *hv_fast_resume(HvCpu *cpu, int *looked_up) {
    HvMachine *m = cpu->m;
    HvPerCpu *p = cpu->pc_state;
    if (m->no_fast_resume || !m->chain || m->trace || m->log >= 2 || !p || cpu->pc == m->stop_pc || cpu->halted || cpu->off) { if (m->stats_interval) m->stats.fr_fail[0]++; return NULL; }
    if (__atomic_load_n(&cpu->exit_req, __ATOMIC_RELAXED) || __atomic_load_n(&m->flush_pending, __ATOMIC_RELAXED) ||
        __atomic_load_n(&m->stw_active, __ATOMIC_RELAXED)) {
        if (m->stats_interval) m->stats.fr_fail[1]++;
        return NULL;
    }
    if ((p->irq_line && !(cpu->daif & HV_PSTATE_I)) || (p->fiq_line && !(cpu->daif & HV_PSTATE_F))) { if (m->stats_interval) m->stats.fr_fail[2]++; return NULL; }
    if (cpu->timer_due && mach_absolute_time() >= cpu->timer_due) {
        __atomic_store_n(&cpu->exit_req, 1, __ATOMIC_RELAXED); /* the dispatcher ticks for a kick, else only every 64 blocks */
        if (m->stats_interval) m->stats.fr_fail[3]++;
        return NULL;
    }
    uint32_t flags = hv_block_flags(cpu);
    int kernel = flags & HV_BLOCK_EL1;
    uint64_t va = cpu->pc;
    if ((int)((va >> 55) & 1) != kernel || (va & 3)) return NULL;
    uint64_t tag = va ^ cpu->ijc_salt[kernel];
    uint64_t *ent = p->ijc + (size_t)(flags & (HV_IJC_TABLES - 1)) * (HV_IJC_TABLE_BYTES / 8) + (size_t)hv_ijc_index(tag) * 2;
    void *code = ent[0] == tag ? (void *)(uintptr_t)ent[1] : ent[2] == tag ? (void *)(uintptr_t)ent[3] : NULL;
    if (!code) { /* made already but not cached: cache it */
        code = hv_ijc_resolve(cpu, va, flags);
        if (looked_up) *looked_up = 1;
    }
    if (code) {
        cpu->exit_reason = HV_EXIT_BRANCH;
        if (m->stats_interval) m->stats.fast_resumes++;
    } else if (m->stats_interval) m->stats.fr_fail[4]++;
    return code;
}

/* An SVC or ERET, from hv_svc_thunk or hv_eret_thunk (enter.S). Returns 0: not here, nothing has changed, the full helper
   does it; 1: done, leave the block for the dispatcher; else the next block's code, | 1 if this CPU must synchronize its
   instruction stream first (the block came from the shared table, and another CPU may have just written it). */
uint64_t hv_light_exception(HvCpu *cpu, const HvHelperInfo *info) {
    HvMachine *m = cpu->m;
    if (m->no_fast_resume || m->trace || m->log >= 2) return 0;
    uint32_t op = info->op & HV_OP_MASK;
    if (m->stats_interval) m->stats.helper[op]++;
    if (op == HV_OP_ERET) hv_eret(cpu);
    else hv_take_exception(cpu, HV_EXC_SYNC, HV_EC_SVC64 << 26 | 1u << 25 | ((info->insn >> 5) & 0xffff), 0, 0, info->pc + (info->op & HV_OP_PIC ? cpu->pic_page : 0) + 4);
    int looked_up = 0;
    uint64_t code = (uint64_t)(uintptr_t)hv_fast_resume(cpu, &looked_up);
    return code ? code | (uint64_t)looked_up : 1;
}
