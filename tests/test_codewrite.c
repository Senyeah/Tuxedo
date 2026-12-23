/* SPDX-License-Identifier: GPL-2.0-or-later */
/* One CPU rewrites an instruction that others run (a guest JIT patches a call; Linux patches a static key). A CPU that saw the
   count which was stored after it, and did an ISB, must run the new one: a translation of the old bytes must not stay. */
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "dispatch.h"
#include "exception.h"
#include "machine.h"

#define CODE 0x100000ull  /* the loops */
#define JIT 0x200000ull   /* movz w0, #n; ret */
#define DATA 0x300000ull  /* 0: the count */
#define CPUS 4

__asm__(".text\n.p2align 4\n.globl _cw_writer, _cw_reader, _cw_plain, _cw_end\n"
        "_cw_writer:\n" /* x20: the function, x21: data, x22: its words, w23: n, x24: failures */
        "1:  add w23, w23, #1\n ubfx w1, w23, #0, #15\n mov w0, #0x52800000\n orr w0, w0, w1, lsl #5\n str w0, [x20]\n"
        "    dsb ish\n ic ivau, x20\n dsb ish\n isb\n stlr w1, [x21]\n blr x20\n ubfx w1, w23, #0, #15\n cmp w0, w1\n cinc x24, x24, ne\n"
        "    and w2, w23, #0xff\n2: subs w2, w2, #1\n b.gt 2b\n b 1b\n"
        "_cw_reader:\n" /* the function's n may be ahead of the count, never behind (15 bits) */
        "1:  ldar w19, [x21]\n dsb ish\n isb\n blr x20\n sub w0, w0, w19\n add x25, x25, #1\n tbz w0, #14, 1b\n add x24, x24, #1\n b 1b\n"
        "_cw_plain:\n" /* the same with a plain load and a branch: the ISB alone orders the call after it */
        "1:  ldr w19, [x21]\n cbz w19, 2f\n2: isb\n blr x20\n sub w0, w0, w19\n add x25, x25, #1\n tbz w0, #14, 1b\n add x24, x24, #1\n b 1b\n"
        "_cw_end:\n");
extern const char cw_writer[], cw_reader[], cw_plain[], cw_end[];

static HvMachine m;
static HvCpu cpus[CPUS];
static _Atomic int stop;

static void *run_cpu(void *arg) { return (void *)(intptr_t)hv_run(arg); }

static void *kicker(void *unused) {
    (void)unused;
    while (!atomic_load(&stop)) usleep(1000), hv_machine_kick_all(&m);
    return NULL;
}

/* write: the instruction that stores w0 to [x20]. */
static uint64_t race(const char *how, uint32_t write, const char *reader) {
    uint8_t *ram[3];
    for (int i = 0; i < 3; i++) ram[i] = aligned_alloc(16384, 16384), memset(ram[i], 0, 16384);
    if (hv_machine_init(&m, 64 << 20)) return 1;
    memcpy(ram[0], cw_writer, (size_t)(cw_end - cw_writer));
    ((uint32_t *)ram[0])[4] = write;
    ((uint32_t *)ram[1])[0] = 0x52800000, ((uint32_t *)ram[1])[1] = 0xd65f03c0;
    for (int i = 0; i < 3; i++) hv_machine_add_ram(&m, CODE + (uint64_t)i * (JIT - CODE), 16384, ram[i], 0);
    pthread_t t[CPUS], k;
    for (int i = 0; i < CPUS; i++) {
        hv_cpu_reset_index(&cpus[i], &m, (uint32_t)i);
        hv_sp_switch(&cpus[i], 0, 0);
        cpus[i].pc = CODE + (uint64_t)(i ? reader - cw_writer : 0);
        cpus[i].x[20] = JIT, cpus[i].x[21] = DATA;
    }
    atomic_store(&stop, 0);
    for (int i = 0; i < CPUS; i++) pthread_create(&t[i], NULL, run_cpu, &cpus[i]);
    pthread_create(&k, NULL, kicker, NULL);
    sleep(3);
    hv_machine_halt(&m, HV_HALT_HOST);
    for (int i = 0; i < CPUS; i++) pthread_join(t[i], NULL);
    atomic_store(&stop, 1);
    pthread_join(k, NULL);
    uint64_t bad = 0, calls = 0;
    for (int i = 0; i < CPUS; i++) bad += cpus[i].x[24], calls += cpus[i].x[25];
    printf("Code written by %s while it runs: %llu writes, %llu calls, %llu ran old code\n", how, (unsigned long long)cpus[0].x[23],
           (unsigned long long)calls, (unsigned long long)bad);
    hv_machine_free(&m);
    for (int i = 0; i < 3; i++) free(ram[i]);
    return bad;
}

int main(void) {
    alarm(60);
    uint64_t bad = race("STR", 0xb9000280, cw_reader);
    bad += race("SWP", 0xb820829f, cw_reader);
    bad += race("STR, and read by LDR and ISB,", 0xb9000280, cw_plain);
    return bad != 0;
}
