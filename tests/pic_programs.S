// SPDX-License-Identifier: GPL-2.0-or-later
// Guest code for test_pic.c: two pages, run at EL0 at more than one address. x0 and x1 are the only inputs.
    .text
    .p2align 14
    .globl _pic_begin
    .globl _pic_loop
    .globl _pic_self
    .globl _pic_end
_pic_begin:                     // everything that takes its own address, or goes to one
    mov x20, x30                // where the caller wants it back
    adr x2, 1f
    adr x3, _pic_begin
    ldr x4, 2f
    ldrsw x5, 2f
    ldr q0, 2f
    mov x6, #0
    adr x7, 3f                  // x6, x7 and x15 live in the HvCpu
    adr x15, 4f
    bl 3f                       // a call in the page
    mov x8, x30
    bl far_leaf                 // and out of it
    mov x9, x30
    adr x10, far_leaf2
    blr x10
    mov x11, x30
    adr x18, 5f
    br x18
    .p2align 4
2:  .quad 0x8899aabbccddeeff, 0x0123456789abcdef
1:  .quad 0
3:  add x6, x6, #1
    ret
4:  brk #1
5:  mov x12, #50
6:  add x6, x6, x12             // a loop in the page
    subs x12, x12, #1
    b.ne 6b
    mov x12, #20
7:  bl far_leaf                 // and one over its end
    subs x12, x12, #1
    cbnz x12, 7b
    cmp x6, #0
    b.ne far_taken              // conditional, to the other page
    brk #2
back:
    svc #0x42                   // ELR must be this mapping's
    adr x13, .
    tbz x6, #63, 8f
    brk #3
8:  mov x30, x20
    b far_out
_pic_loop:                      // forever, over the page's end and back: only a kick ends it
    b far_loop
near_loop:
    add x6, x6, #1
    b far_loop
_pic_self:                      // the caller rewrites this
    movz x14, #1
    ret

    .p2align 14
far_leaf:
    add x6, x6, #2
    ret
far_leaf2:
    stp x29, x30, [sp, #-16]!
    bl far_leaf
    ldp x29, x30, [sp], #16
    ret
far_taken:
    adrp x16, _pic_begin@PAGE
    ldr x17, far_lit
    b back
far_lit: .quad 77
far_loop:
    add x6, x6, #3
    b near_loop
far_out:
    ret
    .p2align 14
_pic_end:
