// SPDX-License-Identifier: GPL-2.0-or-later
// Entering and leaving translated code.
//
// hv_enter(HvCpu *cpu, void *block) saves the host's callee-saved registers,
// loads the guest registers, and jumps to the block. Blocks have no prologue:
// x0 and x1 are already guest values, so a chained block can jump straight in.
// The block leaves through cpu->exit_routine, which is hv_exit below: by then
// the block has stored guest x0, x1 and pc into the HvCpu.
//
// Host x6, x7 and x15 are free scratch: guest x6, x7 and x15 live in the HvCpu
// (they are the least used guest registers), so the translator never spills
// them and hv_exit does not save them.
//
// hv_helper_entry is how a block calls C without leaving: the block stores
// guest x0, x1 and x30, puts a HvHelperInfo pointer in x0 and does `blr` to it.
// Everything else is saved here, hv_helper(cpu, info) runs on the host stack,
// and either every guest register is reloaded and the block resumes (it then
// reloads x0 itself), or the helper asked to leave and we go out through hv_exit.

#define CPU_NZCV 0x108
#define CPU_FPCR 0x518
#define CPU_FPSR 0x520
#define CPU_HELPER_RET 0x530
#define CPU_HELPER_FROM 0x510
#define CPU_SP 0xf8
#define CPU_HOST_SP 0x410
#define CPU_PC 0x100
#define CPU_EXIT 0x110
#define CPU_EXIT_REQ 0x3c0
#define CPU_LAST_STUB 0x3c8
#define CPU_REFILL_RET 0x438
#define CPU_IJC_SALT 0x3d8
#define CPU_PIC_PAGE 0x5a0
#define CPU_IJC_TAB 0x440
#define CPU_MISS_SITE 0x3e8
#define IJC_BITS 18

    .text
    .p2align 2

// x15 = cpu->pc ^ the user salt: what every jump to a block but a chained one gives it (HV_BLOCK_PIC in machine.h).
// Uses x7.
.macro ENTRY_TAG
    ldr x15, [x28, #CPU_PC]
    ldr x7, [x28, #CPU_IJC_SALT]
    eor x15, x15, x7
.endm

    .globl _hv_enter
    .globl _hv_exit
    .globl _hv_helper_entry
    .globl _hv_helper_thunk
    .globl _hv_chain_thunk
    .globl _hv_ijc_thunk
    .globl _hv_xjump_thunk
    .globl _hv_svc_thunk
    .globl _hv_eret_thunk
    .globl _hv_fp_enter
    .globl _hv_fp_leave
    .globl _hv_probe_run
    .globl _hv_probe_back

// Not x6, x7, x15: guest x6, x7 and x15 live in the HvCpu, the host registers are scratch.
.macro SAVE_X2_X29
    stp x2, x3, [x28, #16]
    stp x4, x5, [x28, #32]
    stp x8, x9, [x28, #64]
    stp x10, x11, [x28, #80]
    stp x12, x13, [x28, #96]
    str x14, [x28, #112]
    stp x16, x17, [x28, #128]
    stp x19, x20, [x28, #152]
    stp x21, x22, [x28, #168]
    stp x23, x24, [x28, #184]
    stp x25, x26, [x28, #200]
    str x27, [x28, #216]
    str x29, [x28, #232]
.endm

// Uses x0 as a temporary, so x0 must already be saved.
.macro SAVE_FLAGS_FP
    mrs x0, nzcv
    str x0, [x28, #CPU_NZCV]
    stp q0, q1, [x28, #416]
    stp q2, q3, [x28, #448]
    stp q4, q5, [x28, #480]
    stp q6, q7, [x28, #512]
    stp q8, q9, [x28, #544]
    stp q10, q11, [x28, #576]
    stp q12, q13, [x28, #608]
    stp q14, q15, [x28, #640]
    stp q16, q17, [x28, #672]
    stp q18, q19, [x28, #704]
    stp q20, q21, [x28, #736]
    stp q22, q23, [x28, #768]
    stp q24, q25, [x28, #800]
    stp q26, q27, [x28, #832]
    stp q28, q29, [x28, #864]
    stp q30, q31, [x28, #896]
.endm

// Uses x0 and x1 as temporaries. FPCR and FPSR are not here: reading or writing
// them stalls the pipeline, so the guest's values simply stay in the host
// registers for as long as hv_run runs (see hv_fp_enter/hv_fp_leave).
.macro LOAD_FLAGS_FP
    ldp q0, q1, [x28, #416]
    ldp q2, q3, [x28, #448]
    ldp q4, q5, [x28, #480]
    ldp q6, q7, [x28, #512]
    ldp q8, q9, [x28, #544]
    ldp q10, q11, [x28, #576]
    ldp q12, q13, [x28, #608]
    ldp q14, q15, [x28, #640]
    ldp q16, q17, [x28, #672]
    ldp q18, q19, [x28, #704]
    ldp q20, q21, [x28, #736]
    ldp q22, q23, [x28, #768]
    ldp q24, q25, [x28, #800]
    ldp q26, q27, [x28, #832]
    ldp q28, q29, [x28, #864]
    ldp q30, q31, [x28, #896]
    ldr x0, [x28, #CPU_NZCV]
    msr nzcv, x0
.endm

.macro LOAD_X1_X30
    ldr x1, [x28, #8]
    ldp x2, x3, [x28, #16]
    ldp x4, x5, [x28, #32]
    ldp x8, x9, [x28, #64]
    ldp x10, x11, [x28, #80]
    ldp x12, x13, [x28, #96]
    ldr x14, [x28, #112]
    ldp x16, x17, [x28, #128]
    ldp x19, x20, [x28, #152]
    ldp x21, x22, [x28, #168]
    ldp x23, x24, [x28, #184]
    ldp x25, x26, [x28, #200]
    ldr x27, [x28, #216]
    ldp x29, x30, [x28, #232]
.endm

_hv_enter:
    stp x29, x30, [sp, #-176]!
    stp x19, x20, [sp, #16]
    stp x21, x22, [sp, #32]
    stp x23, x24, [sp, #48]
    stp x25, x26, [sp, #64]
    stp x27, x28, [sp, #80]
    stp d8, d9, [sp, #96]
    stp d10, d11, [sp, #112]
    stp d12, d13, [sp, #128]
    stp d14, d15, [sp, #144]
    str x1, [sp, #160]

    mov x28, x0
    LOAD_FLAGS_FP
    LOAD_X1_X30
    ldr x6, [sp, #160]
    // From here the SP register holds the guest's SP (a guest address: nothing
    // may push onto it). The host's is kept in the HvCpu until the block leaves.
    mov x0, sp
    str x0, [x28, #CPU_HOST_SP]
    ldr x0, [x28, #CPU_SP]
    mov sp, x0
    ldr x0, [x28, #0]
    // Another CPU may have just written the block: its writes and cache
    // invalidation are done, but this core must not run what it fetched before.
    ENTRY_TAG
    isb
    br x6

_hv_exit:
    // x0, x1 and pc are already in the HvCpu. Back to the host's stack first.
    mov x0, sp
    str x0, [x28, #CPU_SP]
    ldr x0, [x28, #CPU_HOST_SP]
    mov sp, x0
    SAVE_X2_X29
    str x30, [x28, #240]
    SAVE_FLAGS_FP
Lrestore_host:
    ldp d14, d15, [sp, #144]
    ldp d12, d13, [sp, #128]
    ldp d10, d11, [sp, #112]
    ldp d8, d9, [sp, #96]
    ldp x27, x28, [sp, #80]
    ldp x25, x26, [sp, #64]
    ldp x23, x24, [sp, #48]
    ldp x21, x22, [sp, #32]
    ldp x19, x20, [sp, #16]
    ldp x29, x30, [sp], #176
    ret

_hv_helper_entry:
    // Guest x0, x1 and x30 are saved; x0 = HvHelperInfo *, x30 = resume address.
    str x30, [x28, #CPU_HELPER_RET]
    str x30, [x28, #CPU_HELPER_FROM]
    mov x1, x0
    SAVE_X2_X29
    // The guest's SP into the HvCpu (C reads and changes it: exceptions, SPSel), the host's stack back.
    mov x2, sp
    str x2, [x28, #CPU_SP]
    ldr x2, [x28, #CPU_HOST_SP]
    mov sp, x2
    SAVE_FLAGS_FP
    mov x0, x28
    bl _hv_helper
    cbnz w0, Lrestore_host
    ldr x15, [x28, #CPU_HELPER_RET]
    ldr x0, [x28, #CPU_HELPER_FROM]
    eor x15, x15, x0
    LOAD_FLAGS_FP
    LOAD_X1_X30
    ldr x0, [x28, #CPU_SP]
    mov sp, x0
    // Back into the block, or (after an SVC or ERET) to the start of the next
    // one, which wants guest x0 live as well; host x15 is scratch.
    cbnz x15, 1f
    ldr x15, [x28, #CPU_HELPER_RET]
    ldr x0, [x28]
    ret x15
1:  ldr x6, [x28, #CPU_HELPER_RET]
    ldr x0, [x28]
    ENTRY_TAG
    isb                           // the next block may be one another CPU just wrote (see hv_enter)
    ret x6

// Shared tails of translated code, so each call site is a few words (the
// stub's data follows its blr; blocks reach these through HvCpu, not BL, since
// the JIT region may be further away than a BL goes).
//
// hv_helper_thunk: a helper call. The site did `str x30, [x28, #x30]`, `adr x6, info`
// and `blr`; x6 is its HvHelperInfo, x30 where the block resumes (`ldr x0, [x28]` there
// reloads guest x0). Everything that goes back to the block goes by RET, popping what
// the BLR pushed on the CPU's own stack of return addresses.
_hv_helper_thunk:
    // A memory access whose op word names refill flags (bits 18..8): try the
    // light TLB refill (hv_tlb_refill) with x7 = the address before the helper.
    ldr w15, [x6, #12]
    ubfx w15, w15, #8, #11
    cbz w15, 3f
    str x30, [x28, #CPU_REFILL_RET]
    str x6, [x28, #0x130]         // spill[3]: free in a slow path, its registers are back
    stp x0, x1, [x28, #0]
    stp x2, x3, [x28, #16]
    stp x4, x5, [x28, #32]
    stp x8, x9, [x28, #64]
    stp x10, x11, [x28, #80]
    stp x12, x13, [x28, #96]
    str x14, [x28, #112]
    stp x16, x17, [x28, #128]
    mov w2, w15
    mrs x15, nzcv
    str x15, [x28, #CPU_NZCV]
    mov x15, sp
    str x15, [x28, #CPU_SP]
    ldr x15, [x28, #CPU_HOST_SP]
    mov sp, x15
    mov x0, x28
    mov x1, x7
    bl _hv_tlb_refill
    mov x7, x0
    ldr x0, [x28, #CPU_SP]
    mov sp, x0
    ldr x0, [x28, #CPU_NZCV]
    msr nzcv, x0
    ldp x0, x1, [x28, #0]
    ldp x2, x3, [x28, #16]
    ldp x4, x5, [x28, #32]
    ldp x8, x9, [x28, #64]
    ldp x10, x11, [x28, #80]
    ldp x12, x13, [x28, #96]
    ldr x14, [x28, #112]
    ldp x16, x17, [x28, #128]
    ldr x30, [x28, #CPU_REFILL_RET]
    ldr x6, [x28, #0x130]
    cbnz x7, 3f
    // Filled: back to the start of the access, (op >> 19) words before where the helper would resume.
    ldr w15, [x6, #12]
    lsr w15, w15, #19
    sub x6, x30, x15, lsl #2
    ldr x30, [x28, #240]
    ret x6
3:  stp x0, x1, [x28]
    mov x0, x6
    b _hv_helper_entry

// hv_chain_thunk: a chainable exit's slow side. The site did `str x30, [x28, #x30]`
// and `blr`; x30 points at {slot address, target VA}. Follows the slot when
// chained beyond the stub's B (out of range), else leaves for the dispatcher,
// naming the slot (last_stub) unless an exit was asked for.
_hv_chain_thunk:
    mov x7, x30
    ldr x30, [x28, #240]
    ldr w15, [x28, #CPU_EXIT_REQ]
    cbnz w15, 1f
    ldr x6, [x7]
    ldr x15, [x6]
    cbz x15, 2f
    ret x15
2:  ldr w15, [x7, #8]             // bit 0: an address-free block's exit
    and x15, x15, #1
    orr x6, x6, x15
    str x6, [x28, #CPU_LAST_STUB]
1:  stp x0, x1, [x28]
    ldr x0, [x7, #8]
    tbz x0, #0, 4f
    ldr x1, [x28, #CPU_PIC_PAGE]  // its target is an offset
    add x0, x0, x1
    sub x0, x0, #1
4:  str x0, [x28, #CPU_PC]
    ldr x1, [x28, #CPU_EXIT]
    br x1

// hv_ijc_thunk: an indirect-branch cache miss, before the dispatcher. x7 = the
// target VA, x30 = the site's flags word (guest x30 already saved). Jumps to
// the target block if hv_ijc_resolve found it; else returns after the word,
// with x7 still the VA. Saves only what C may clobber, as the refill does.
_hv_ijc_thunk:
    str x30, [x28, #CPU_REFILL_RET]
    stp x0, x1, [x28, #0]
    stp x2, x3, [x28, #16]
    stp x4, x5, [x28, #32]
    stp x8, x9, [x28, #64]
    stp x10, x11, [x28, #80]
    stp x12, x13, [x28, #96]
    str x14, [x28, #112]
    stp x16, x17, [x28, #128]
    str x7, [x28, #0x130]   // spill[3]: free at a block's end, where these lookups are
    mrs x15, nzcv
    str x15, [x28, #CPU_NZCV]
    mov x15, sp
    str x15, [x28, #CPU_SP]
    ldr x15, [x28, #CPU_HOST_SP]
    mov sp, x15
    mov x0, x28
    mov x1, x7
    ldr w2, [x30]
    bl _hv_ijc_resolve
    mov x6, x0
    ldr x0, [x28, #CPU_SP]
    mov sp, x0
    ldr x0, [x28, #CPU_NZCV]
    msr nzcv, x0
    ldp x0, x1, [x28, #0]
    ldp x2, x3, [x28, #16]
    ldp x4, x5, [x28, #32]
    ldp x8, x9, [x28, #64]
    ldp x10, x11, [x28, #80]
    ldp x12, x13, [x28, #96]
    ldr x14, [x28, #112]
    ldp x16, x17, [x28, #128]
    ldr x7, [x28, #0x130]
    ldr x30, [x28, #240]
    cbz x6, 1f
    ldr x15, [x28, #CPU_IJC_SALT] // x15 as a hit in the branch cache leaves it (ENTRY_TAG)
    eor x15, x15, x7
    isb                           // a block found in the hash may be one another CPU just wrote
    ret x6
1:  ldr x15, [x28, #CPU_REFILL_RET]
    add x15, x15, #4
    ret x15

// hv_xjump_thunk: a direct branch to another page that is not chained, looked
// up in the indirect-branch cache here instead of in the block (one copy of the
// lookup for all of them). x7 = the site's data: .word flags (bit 31: check
// exit_req first), .word 0, .quad the target VA. x30 is still the guest's. A
// cache miss tries hv_ijc_resolve, then leaves for the dispatcher.
_hv_xjump_thunk:
    ldr w15, [x7]
    tbz w15, #31, 2f
    ldr w6, [x28, #CPU_EXIT_REQ]
    cbnz w6, 3f
2:  str x7, [x28, #CPU_REFILL_RET]
    and x6, x15, #1
    add x6, x28, x6, lsl #3
    ldr x6, [x6, #CPU_IJC_SALT]
    and x15, x15, #15
    add x15, x28, x15, lsl #3
    ldr x15, [x15, #CPU_IJC_TAB]  // this flags value's table
    ldr x7, [x7, #8]
    eor x7, x7, x6                // the tag
    eor x6, x7, x7, lsr #16
    eor x6, x6, x7, lsr #46
    ubfx x6, x6, #2, #(IJC_BITS - 1)
    add x6, x15, x6, lsl #5       // the set: two entries
    ldr x15, [x6]
    eor x15, x15, x7
    cbnz x15, 6f
    ldr x6, [x6, #8]
    mov x15, x7                   // the tag, where every block may look for it
    br x6
6:  ldr x15, [x6, #16]
    eor x15, x15, x7
    cbnz x15, 1f
    ldr x6, [x6, #24]
    mov x15, x7
    br x6
1:  // a miss: as hv_ijc_thunk, then leave if the block is not made yet
    ldr x7, [x28, #CPU_REFILL_RET]
    str x30, [x28, #240]
    stp x0, x1, [x28, #0]
    stp x2, x3, [x28, #16]
    stp x4, x5, [x28, #32]
    stp x8, x9, [x28, #64]
    stp x10, x11, [x28, #80]
    stp x12, x13, [x28, #96]
    str x14, [x28, #112]
    stp x16, x17, [x28, #128]
    mrs x15, nzcv
    str x15, [x28, #CPU_NZCV]
    mov x15, sp
    str x15, [x28, #CPU_SP]
    ldr x15, [x28, #CPU_HOST_SP]
    mov sp, x15
    mov x0, x28
    ldr x1, [x7, #8]
    ldr w2, [x7]
    and w2, w2, #0x7fffffff
    bl _hv_ijc_resolve
    mov x6, x0
    ldr x0, [x28, #CPU_SP]
    mov sp, x0
    ldr x0, [x28, #CPU_NZCV]
    msr nzcv, x0
    ldp x0, x1, [x28, #0]
    ldp x2, x3, [x28, #16]
    ldp x4, x5, [x28, #32]
    ldp x8, x9, [x28, #64]
    ldp x10, x11, [x28, #80]
    ldp x12, x13, [x28, #96]
    ldr x14, [x28, #112]
    ldp x16, x17, [x28, #128]
    ldr x30, [x28, #240]
    ldr x7, [x28, #CPU_REFILL_RET]
    cbz x6, 3f
    ldr x15, [x7, #8]
    ldr x7, [x28, #CPU_IJC_SALT]
    eor x15, x15, x7
    isb                           // as in hv_ijc_thunk
    br x6
3:  stp x0, x1, [x28]             // leave with pc = the target (and the guest's x30: hv_exit saves it)
    ldr x0, [x7, #8]
    str x0, [x28, #CPU_PC]
    str xzr, [x28, #CPU_MISS_SITE]
    ldr x1, [x28, #CPU_EXIT]
    br x1

// hv_svc_thunk, hv_eret_thunk: an SVC or ERET at a block's end. The site did `str x30, [x28, #x30]`, `adr x6, info` and
// `br`. hv_light_exception does it with the guest's SIMD and callee-saved registers left in place, and names the next
// block; one copy each, so the CPU predicts where system calls and returns go apart.
.macro LIGHT_EXCEPTION
    str x6, [x28, #0x130]         // spill[3]: free at a block's end
    stp x0, x1, [x28, #0]
    stp x2, x3, [x28, #16]
    stp x4, x5, [x28, #32]
    stp x8, x9, [x28, #64]
    stp x10, x11, [x28, #80]
    stp x12, x13, [x28, #96]
    str x14, [x28, #112]
    stp x16, x17, [x28, #128]
    mrs x15, nzcv
    str x15, [x28, #CPU_NZCV]
    mov x15, sp
    str x15, [x28, #CPU_SP]
    ldr x15, [x28, #CPU_HOST_SP]
    mov sp, x15
    mov x0, x28
    mov x1, x6
    bl _hv_light_exception
    mov x6, x0
    ENTRY_TAG
    ldr x0, [x28, #CPU_SP]        // the new EL's stack and flags
    mov sp, x0
    ldr x0, [x28, #CPU_NZCV]
    msr nzcv, x0
    ldp x0, x1, [x28, #0]
    ldp x2, x3, [x28, #16]
    ldp x4, x5, [x28, #32]
    ldp x8, x9, [x28, #64]
    ldp x10, x11, [x28, #80]
    ldp x12, x13, [x28, #96]
    ldr x14, [x28, #112]
    ldp x16, x17, [x28, #128]
    ldr x30, [x28, #240]
    cbz x6, 3f
    tbnz x6, #0, 2f
    br x6
2:  sub x6, x6, #1
    cbz x6, 4f
    isb                           // as in hv_ijc_thunk
    br x6
4:  ldr x1, [x28, #CPU_EXIT]      // x0, x1 and pc are in the HvCpu
    br x1
3:  ldr x0, [x28, #0x130]         // the full helper: it never comes back here, so x30 is only not the next block's address
    mov x30, x0
    b _hv_helper_entry
.endm

_hv_svc_thunk:
    LIGHT_EXCEPTION
_hv_eret_thunk:
    LIGHT_EXCEPTION

// hv_fp_enter(cpu): the guest's FPCR and FPSR into the host registers.
_hv_fp_enter:
    ldr x1, [x0, #CPU_FPCR]
    msr fpcr, x1
    ldr x1, [x0, #CPU_FPSR]
    msr fpsr, x1
    ret

// hv_fp_leave(cpu): and back into the HvCpu.
_hv_fp_leave:
    mrs x1, fpcr
    str x1, [x0, #CPU_FPCR]
    mrs x1, fpsr
    str x1, [x0, #CPU_FPSR]
    ret

// hv_probe_run(slot, save): runs the word at slot (core/probe.c), which goes on to hv_probe_back, as a refused word's signal
// handler does, with x17 = save. The word may change any register. Each holds 64, where nothing is mapped.
_hv_probe_run:
    stp x19, x20, [x1]
    stp x21, x22, [x1, #16]
    stp x23, x24, [x1, #32]
    stp x25, x26, [x1, #48]
    stp x27, x28, [x1, #64]
    stp x29, x30, [x1, #80]
    mov x9, sp
    mrs x10, fpcr
    stp x9, x10, [x1, #96]
    mrs x9, fpsr
    str x9, [x1, #112]
    stp d8, d9, [x1, #120]
    stp d10, d11, [x1, #136]
    stp d12, d13, [x1, #152]
    stp d14, d15, [x1, #168]
    mov x17, x0
    msr fpcr, xzr
    .irp r, 0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,19,20,21,22,23,24,25,26,27,28,29,30
    mov x\r, #64
    .endr
    mov sp, x0
    br x17
_hv_probe_back:
    ldp x19, x20, [x17]
    ldp x21, x22, [x17, #16]
    ldp x23, x24, [x17, #32]
    ldp x25, x26, [x17, #48]
    ldp x27, x28, [x17, #64]
    ldp x29, x30, [x17, #80]
    ldp x9, x10, [x17, #96]
    mov sp, x9
    msr fpcr, x10
    ldr x9, [x17, #112]
    msr fpsr, x9
    ldp d8, d9, [x17, #120]
    ldp d10, d11, [x17, #136]
    ldp d12, d13, [x17, #152]
    ldp d14, d15, [x17, #168]
    ret
