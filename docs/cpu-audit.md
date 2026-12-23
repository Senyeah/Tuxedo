# CPU engine audit

An audit of the translator, the MMU, the CPU threads and what the guest sees of the CPU, made on 24/12/2026. Each finding
has its place in the code, the evidence for its cost, the fix, the risk and its status.

Every number is marked with where it comes from: **measured** on a Mac with an M4 Pro, **documented** by a named source, or
**assumed**. No number here comes from an iPhone.

## How it was measured

- `tools/linux/engine-bench.py` boots Debian's kernel with one static program as PID 1. Each test isolates one cost, and the
  host reads the instruction and cycle counters of `tuxvm` at its start and end. `--ref` runs the same guest on
  Hypervisor.framework, which is the native speed.
- `tools/linux/cpu-bench.py` boots Debian and times shell work. `--image` adds a parallel compile, Python and gzip.
- `build/test_bench` compares translated blocks with the same code run natively.

Other work ran on the Mac at the same time, so each comparison alternates the builds and takes the least or the median of
several runs. Host instructions vary by less than 1% between runs, and times by 2 to 5%, but
`wake` by 20%, because it waits for the Mac to start a sleeping thread.

## The target: A20 Pro

| Fact | Value | Source |
| --- | --- | --- |
| Cores | 2 performance, 4 efficiency | Documented by Apple |
| L2 | 16 MB for the performance cores, 8 MB for the efficiency cores | Reported by the press, not by Apple |
| Peak clock | about 4.9 GHz and 2.6 GHz | Reported from benchmark listings |
| Instruction set | LLVM gives `apple-a20` the features of `apple-m6`: Armv8.7 with SME2, WFxT, CSSC, HBC and MTE | Documented in LLVM's `AArch64Processors.td` |
| Page size | 16 KB | Documented by Apple for its arm64 phones |
| Efficiency core speed | a fixed guest task runs about 2.7 times slower | Measured in a guest on the phone, 28/11/2026 |

The M4 Pro has 192 KB and 128 KB of L1 on a performance core (measured with `sysctl`). The A17 Pro has the same sizes
(documented), so the A20 Pro's are assumed to be no smaller.

What this means for the findings:

- Two fast cores must run two busy guest CPUs, the display and the app. Work that the engine repeats, and wake-ups with
  nothing to do, cost more there than on a Mac with ten.
- An efficiency core has a smaller instruction cache and a slower clock, so fewer host instructions for each guest
  instruction matter more there (assumed).
- The code cache is 1 to 1.5 GB on the phone. A full one means that every block is translated again, which the user sees as
  a stall.
- The M4 predicts the value of a load that keeps giving the same value (measured: a chain of dependent loads from one
  address runs at 0.36 cycles a load, against 3 for changing addresses). It hides part of the cost of a TLB lookup, and the
  A20 Pro is assumed to do so too.

## Findings that were fixed

Ranked by value against risk. "Off" names the setting that brings the old way back.

### 1. Every program start translated its libraries again

- **Where:** `lookup` in `core/dispatch.c`, `put_lit` and `put_branch_exit` in `core/translate.c`.
- **Evidence:** a loop over `/bin/true` translated 740,000 blocks a second and spent about 70% of the CPU's time on it. The
  code cache of 768 MB filled twice in 3000 programs. A boot to the login prompt left 480 MB of code. With address
  randomization off in the guest, the same loop took 1.0 s in place of 7.4 s, which shows the cause: blocks were kept by
  virtual address, and Linux gives each process its own random addresses. Upstream runs macOS, whose shared libraries are
  at one address in every process, so it never met this.
- **Fix:** a user block is address-free (`HV_BLOCK_PIC` in `core/machine.h`). It adds what it needs of its address to
  `cpu->pic_page`, and every jump to a block but a chained one gives it its address. A process that has run for 16 kicks on
  a CPU, about 16 ms, gets blocks for its own addresses, which can call and chain across pages directly.
- **Result (measured):** 1000 program starts 2.04 to 0.33 s, boot to login 3.84 to 3.47 s, a parallel compile 7.16 to
  6.02 s, and 137 MB of code after a boot and 3000 programs with no full flush.
- **Risk:** medium. It touches each way into a block. `tests/test_pic.c` runs one translation at three addresses, and
  `tests/test_memfuzz.c` runs random programs this way.
- **Off:** `HV_PIC=0`.

### 2. System calls and exception returns saved all SIMD registers and always mispredicted

- **Where:** `hv_helper_entry` in `host/enter.S`.
- **Evidence:** 540 cycles for the shortest system call. Each SVC and each ERET stored and loaded 512 bytes of SIMD
  registers, ran an ISB, and went on with a RET to an address that the return predictor could not know.
- **Fix:** `hv_svc_thunk` and `hv_eret_thunk` call C that is built without SIMD, and go on with a BR.
- **Result (measured):** system call 136 to 89 ns, which is less than under Hypervisor.framework (95 ns). A context switch
  is 14% faster and a signal 12%.
- **Risk:** low. **Off:** `HV_NO_FAST_RESUME=1`.

### 3. Accesses on the stack paid for a full TLB lookup

- **Where:** `translate_mem` in `core/translate.c`.
- **Evidence:** 38 to 59% of guest loads and stores use SP with a constant offset, and more than 99.9% of them are in the
  page that SP was in before (measured with `HV_PREDSTAT`).
- **Fix:** they check a copy of that page's TLB entry at a fixed place in the CPU state (`HvSpWin`), in 6 instructions in
  place of 9 or 10. The copy goes with the entry, for each way an entry goes.
- **Result (measured):** 10 to 12% fewer host instructions in kernel work and 22% in call-heavy code; 5 to 10% less time.
- **Risk:** medium. A first version accepted a page's last 15 bytes as part of the next page, and a guest crashed.
  `test_memfuzz` was written for this and finds it at once; more than 100,000 random programs agree now.
- **Off:** `HV_SPWIN=0`.

### 4. One TLB invalidation for each page of an unmap

- **Where:** the ID registers in `devices/virt.c`.
- **Evidence:** a protection change of 256 pages took 9 times as long as native, and each page's TLBI walked every other CPU.
- **Fix:** the guest is offered TLBI by range. The engine handled the range forms already, but it queued a range of more than
  32 pages for each other CPU and waited for all of them. With 6 guest CPUs on 4 slow cores, each such range waited for a
  CPU's thread to get a core, and `smp_shoot` took 95 s against 2.8 s before. `HV_RANGE_DROP` is now 2048: the sender drops
  a range of up to 2048 pages itself, and queues it only for a CPU that sleeps, which it does not wait for.
- **Result (measured):** protection changes 939 to 281 ms, and 238 to 68 ms with three other CPUs of the process running.
  `smp_shoot` with 6 CPUs on 4 slow cores: 2.4 s before all the changes, 0.9 s after.
- **Risk:** low.
- **Off:** `HV_NO_TLBI_RANGE=1`, for a diagnosis only. It is not a safe way back for an engine without finding 11: there,
  freed huge pages stayed readable and writable.

### 5. An idle guest kept the host awake

- **Where:** `wait_for_interrupt` in `core/dispatch.c`, `kicker_thread` in `host/vm.c`.
- **Evidence:** 1190 wake-ups a second with an idle guest: 1000 from the kicker and up to 100 from each idle CPU.
- **Fix:** the kicker sleeps when no CPU has run for 3 ms. CPU 0, which polls the devices, sleeps up to 100 ms, and the
  others up to 1 s. What relied on the 10 ms poll now wakes CPU 0.
- **Result (measured):** 120 wake-ups a second, a third of the cycles, and 0.6 to 2.5 mW in place of 3.4 to 12.2 mW.
- **Risk:** low to medium: a device that forgets to wake CPU 0 now waits up to 100 ms. The display mode, a sound card that
  appears and the balloon target still depend on that poll.
- **Off:** `HV_IDLE_CAP=-1`.

### 6. CPUs shared cache lines that each of them wrote at every exception

- **Where:** `HvStats` in `core/machine.h`.
- **Evidence:** four CPUs making system calls each took 1.4 times as long as one alone.
- **Fix:** each CPU keeps its own counters, and the shared ones have their own cache lines.
- **Result (measured):** 410 to 300 ms, the time that one CPU takes alone.
- **Risk:** low.

### 7. A loop took two branches for each iteration

- **Where:** `put_branch_exit` in `core/translate.c`.
- **Fix:** upstream's `aabd75f`: the exit request is tested before the guest's branch.
- **Result (measured):** the shortest loop 306 to 147 ms, the native speed.
- **Risk:** low. **Off:** `HV_HOIST_CHECK=0`.

### 8. A process switch left translated code, and late timers

- **Where:** the MSR cases in `core/translate.c`, `write_reg` in `core/sysreg.c`, `wait_for_interrupt`.
- **Evidence:** each write of TTBR1, where Linux keeps its ASID, went through the dispatcher. A system call that met a due
  timer went to the dispatcher too, and the timer was looked at only every 64 blocks. A timer that came due between the tick
  and the sleep was taken at the end of the longest sleep.
- **Fix:** TTBR1 writes chain on, CONTEXTIDR and the TTBR reads are inline, and a due timer is taken at once.
- **Result (measured):** 5% for a context switch, and no more 10 ms delays from the engine in the sleep test.
- **Risk:** low.

### 9. CFINV was advertised and undefined

- **Where:** `core/classify.c`.
- **Evidence:** the guest saw FlagM, and `CFINV` raised an undefined instruction, which kills a program that uses it.
- **Fix:** CFINV, AXFLAG and XAFLAG run as they are. The guest also sees FlagM2, I8MM and BF16 when the host has them, ECV,
  and DIC in `CTR_EL0`.
- **Result:** a correctness fix; no measured gain. Programs that look for I8MM can use it.
- **Risk:** low. **Off:** `HV_NO_NEW_ID=1` for all but DIC.

### 10. The Mac tool ignored most engine switches

`knobs_init` ran only on the phone's path, so `HV_GROUPS`, `HV_NO_RAS`, `HV_SYNC_WAIT` and `HV_RANGE_DROP` did nothing on the
Mac. Every switch is now read there too.

### 11. A freed huge page stayed readable and writable

- **Where:** `hv_tlbi_apply` in `core/sysreg.c`, `hv_tlbi_drop_remote_va` in `core/mmu.c`.
- **Evidence:** a TLBI by address of a 32 MB block dropped one 16 KB page of it. Debian gives a program huge pages without
  being asked, and without ranges it sends one TLBI for each. In a guest, about 24,000 of 24,576 pages still showed the old
  memory after `MADV_DONTNEED`, and as many after `munmap`. A write there lands in memory that belongs to something else.
- **Fix:** each CPU notes the blocks its TLB was filled from. A TLBI of an address or a range that touches one takes all of it,
  unless the level hint says that it is a page.
- **Result (measured):** 0 stale pages, with ranges and without. No cost with ranges, and up to 7% of `mprotect` without.
- **Risk:** low. `tests/test_tlbfuzz.c` compares random page-table changes and every form of TLBI with a model without a TLB.

### 12. An access could use a page just after another CPU's TLBI of it

- **Where:** `hv_sysreg_sys` in `core/sysreg.c`.
- **Evidence:** the sender dropped another CPU's entries and did not wait. If the host stopped that CPU's thread between its
  check and its access, the access came later. With 6 CPUs on 4 slow cores, 1178 of 857,441 page protections were followed by
  a write that should not have been possible. Upstream has the same design.
- **Fix:** the sender waits for a CPU that had an entry for data in the page.
- **Result (measured):** 0 late writes. No cost above the noise on fast cores. On slow cores `mprotect` took 1571 ms and not
  1240, in a noisy run.
- **Risk:** low. `tests/test_tlbi_late.c` stops a CPU's thread at random places. **Off:** `HV_TLBI_NOWAIT=1`.

### 13. A guest program could end or stop the machine

- **Where:** the TLB's check, the stack window, the branch cache and the return tables in `core/translate.c`, and
  `hv_tlb_refill` in `core/mmu.c`.
- **Evidence:** three kinds, each seen in a guest or a test. A load from `0x8080808080808080`, the mark of an empty entry,
  passed the check, and the host faulted. So did a branch to an address with a process id in bits 63 to 48. An unaligned `LDAR`
  was tried again for ever, and no interrupt could stop it.
- **Fix:** an empty entry's mark is half the TLB away from its slot, so no address that is looked up there is near it. An empty
  stack window has a bit in its addend that the check looks at. A branch target outside its half is not looked up. An access
  that must be aligned is not refilled when it is not. `LDAPUR` and `STLUR` must be aligned, and `CAS` and `CASP` with reserved
  bits are undefined.
- **Result (measured):** the guest program gets SIGSEGV or SIGBUS. 1 to 2% more host instructions, no change in time.
- **Risk:** low to medium: it touches each fast path. `tests/test_memfuzz.c` runs each kind of access and branch at 160 such
  addresses.

### 14. A range that ends at the top of memory was ignored

- **Where:** `hv_tlbi_apply` in `core/sysreg.c`.
- **Fix:** the loop counts from the start of the range, because its end is 0. No Linux mapping there is known.
- **Risk:** low.

### 15. Code of one process led into another process's page

- **Where:** `chain` in `core/dispatch.c`.
- **Evidence:** a block left through an exit that was not linked yet, and another CPU moved the page (a copy on write) before
  the next block was found. The exit was then linked into the new page, and each process with the old page followed it.
  Address-free blocks (finding 1) made it possible between processes that map the page at different addresses.
- **Fix:** an exit is linked only to a block in its own physical page.
- **Risk:** low. `tests/test_smc.c` moves the page at exactly that moment.

### 16. A CPU kept old code after another CPU changed it

- **Where:** `hv_phys_write` in `core/machine.c`, `lookup` in `core/dispatch.c`, `hv_tlb_protect_code_page` in `core/mmu.c`.
- **Evidence:** the translations went before the bytes were written, so another CPU could translate the old bytes in between
  and keep them: 8 of 38,014 patches in a guest. Two CPUs could also make a page code at once, and one of them translated
  before the writers had lost the page. And a store that had passed its check when the page became code landed unseen: a CPU's
  thread stopped at that point left the old code in use 300 times of 300. Linux and guest JITs leave out `IC IVAU` (DIC), so
  nothing came later to put it right.
- **Fix:** the translations go once, after each write. A page is code only when every TLB has lost its write permission, and
  when each CPU that had it has left its block.
- **Result (measured):** 0 old calls in 1.8 billion, with 1.2 million writes. Node.js, a JVM and LuaJIT take the same time.
  The other way, to hide DIC and drop translations at each `IC IVAU`, made `exec` 7% slower and was not needed.
- **What a guest can still see:** a CPU that does not synchronize (ISB or an exception) may run the old instruction until its
  next checked branch, as the architecture allows.
- **Risk:** low. `tests/test_codewrite.c`, `tests/test_code_late.c`. **Off:** `HV_CODE_NOWAIT=1` (unsafe).

### 17. A CPU stayed in a page after another CPU's TLBI of it

- **Where:** `hv_tlbi_drop_remote_va` in `core/mmu.c`.
- **Evidence:** a CPU was asked to leave only if its fetch entry was still in the TLB, and a data page 256 MB away takes that
  entry's slot. A loop then ran the old page until the next kick.
- **Fix:** the filter of cached branch targets says whether the CPU ran code there. The sender waits for it, as in finding 12.
- **Risk:** low.

### 18. An instruction that the host refuses ended the machine

- **Where:** `translate_one` in `core/translate.c`, `core/probe.c`.
- **Evidence:** the translator copies data processing, SIMD and floating point as they are. One unallocated word in an
  unprivileged program raised SIGILL in the host's process. So did `LDP` of one register twice, and an exception that the
  guest had enabled in FPCR.
- **Fix:** a word that is not on a short list of common encodings runs once, alone, with every register at an address where
  nothing is mapped. If the host's CPU refuses it, it is undefined for the guest, and it never gets into a block. So the
  address and the registers of the guest's exception are exact. FPCR's trap enables read as 0, as on a CPU without them.
- **Result (measured):** 200,000 random words in a guest gave the same answers as on the Mac. A boot asks fewer than 2000
  times.
- **Not covered:** while a debugger is attached to the app, the word is copied as before, because the debugger would get the
  signal.
- **Risk:** low. `tests/test_hostfault.c`. **Off:** `HV_UNDEF=0` (unsafe).

### 19. ERET worked in user programs

- **Where:** `translate_one` in `core/translate.c`.
- **Evidence:** `ERET` at EL0 went to `ELR_EL1` with the rights in `SPSR_EL1`, which can be the kernel's.
- **Fix:** it is undefined.
- **Risk:** low.

### 20. Code rewritten at one address got slower each time

- **Where:** `lookup` in `core/dispatch.c`.
- **Evidence:** each dead translation stayed in the bucket of its address, and each lookup walked them all. 20,000 rewrites
  took 8 s.
- **Fix:** they leave the bucket when a new one enters it.
- **Result (measured):** the `jit` test takes 35% less time.
- **Risk:** low.

### 21. A loop made of returns could not be stopped

- **Where:** `hv_machine_kick_all` in `core/machine.c`.
- **Evidence:** `bl .+4; ret` in a program held its CPU for ever, because a predicted return does not look for requests.
- **Fix:** a kick that finds the last one unseen empties the CPU's return tables, and a return that misses them looks.
- **Risk:** low.

### 22. Late timers and requests

- **Where:** `wait_for_interrupt` and `run_loop` in `core/dispatch.c`.
- **Evidence:** the host ends a long sleep late, by up to 5 ms, or 75 ms on an efficiency core. A request to a CPU whose thread
  lost its core between two reads waited up to 1 ms.
- **Fix:** a sleep towards a timer ends early and then sleeps the rest. The requests are read again after a kick is taken.
- **Risk:** low. `tests/test_idle.c`, `tests/test_wake.c`.

## Before and after

All the changes together, measured with `engine-bench.py --ref`: 4 CPUs, the least of 6 rounds in 2 boots, in ms. The tests
that are not here changed by less than 5%, except `wake`, which was 5% faster in 18 rounds and noise in 6.

| Test | Before | After | Change | Native |
| --- | --- | --- | --- | --- |
| `calls` | 109.6 | 96.4 | -12% | 20.5 |
| `loop` | 268.8 | 133.8 | -50% | 133.9 |
| `strings` | 57.6 | 52.0 | -10% | 20.6 |
| `smallcpy` | 109.2 | 97.0 | -11% | 38.1 |
| `qsort` | 380.3 | 377.2 | -1% | 186.6 |
| `memcpy` | 405.1 | 407.9 | +1% | 191.0 |
| `stream` | 252.3 | 257.0 | +2% | 153.8 |
| `chase_big` | 1013.5 | 1015.7 | 0% | 816.5 |
| `syscall` | 557.7 | 347.6 | -38% | 334.7 |
| `fault` | 358.7 | 306.2 | -15% | 155.8 |
| `mprotect` | 730.7 | 242.5 | -67% | 70.7 |
| `file` | 343.2 | 280.4 | -18% | 109.6 |
| `switch` | 897.1 | 719.3 | -20% | 319.2 |
| `fork` | 393.2 | 365.8 | -7% | 147.6 |
| `exec` | 211.6 | 205.2 | -3% | 70.7 |
| `signal` | 598.3 | 479.5 | -20% | 191.5 |
| `jit` | 49.6 | 50.3 | +1% | 7.0 |
| `smp_syscall` | 394.5 | 182.3 | -54% | 189.6 |
| `smp_calls` | 70.5 | 64.9 | -8% | 13.6 |
| `smp_mutex` | 129.4 | 121.5 | -6% | 92.3 |
| `smp_shoot` | 146.2 | 50.7 | -65% | 11.1 |
| `smp_fork` | 157.0 | 145.5 | -7% | 76.7 |

Computation in registers and in memory copies runs as before. The gains are in the kernel's work and in short programs.

The table is from before the review (findings 11 to 22). With the review's corrections, the least of 6 rounds in 2 boots is
33% less for `jit`, 14% less for `smp_shoot` and 4% less for `smp_fault`. The other tests take up to 6% longer, most of them 1
to 2%: `memcpy` 6%, `smp_calls` 5%, `interp` and `mprotect` 4%, `syscall` 3%.

## Measured and left alone

| Setting or idea | Result | Decision |
| --- | --- | --- |
| Long blocks (`HV_SUPERBLOCKS=1`) | 0 to 2% faster, 23% more code | Stays off |
| Grouped accesses (`HV_GROUPS=1`) | 5 to 24% faster in some tests, `memcpy` 49% slower, 15% more code | Stays off; it also holds a checked address for longer |
| Constants in registers (`HV_MOVIMM=1`) | no change | Stays off |
| No return table (`HV_NO_RAS=1`) | program starts 8 to 11% slower | The table stays |
| A copy of the TLB entry for each instruction | tight loops 21 to 37% faster, `qsort` 3%, string work 0%, and every invalidation much dearer | Not kept |
| Two separate loads in the return path | no change | Not kept |

## Proposals

1. **Waiting CPUs that sleep (`HV_SYNC_WAIT=1`).** It makes no difference on ten fast cores. With six guest CPUs on two it
   may. It needs a comparison on the phone.
2. **Guest memory through the host's page tables.** The guest and the host both use 16 KB pages, so user memory could be
   mapped at a fixed distance and need no check at all. It is the only way to reach native memory speed (`memcpy` takes 2.1
   times as long as native). It needs a fault handler, thousands of mappings and more address space than iOS may give, and
   only a phone can test it.
3. **Hardware access and dirty flags.** Without them Linux takes a fault to mark a page used or written after it cleared the
   flag. The page walker could set them. The gain is small unless the guest swaps, and an error loses data.
4. **CSSC, HBC and WFxT for the guest.** The A20 Pro has them and an M4 Pro lacks the first two, so a Mac here cannot test
   them. Debian does not build for them.
5. **Recursion through a loop.** If two overlapping blocks contain the same call, the return table holds only the later
   one's return point, and an outer return mispredicts. A recursive test takes twice as long as it should. Real programs did
   not show it.
6. **Fewer locks in the interrupt controller.** Each interrupt takes the GIC's lock four or five times and looks at every
   CPU each time. At 250 interrupts a second that is under 0.5% of the CPU's time (measured).
7. **Single step in the guest.** `MDSCR_EL1.SS` is stored and does nothing, so `gdb` in the guest cannot step or go on from a
   breakpoint. Upstream has the same gap.
8. **Guests with 4 KB pages.** Links between blocks take 16 KB at an address as one piece of memory. A 4 KB kernel does not
   start (see the README). If one ever does, its user code needs `HV_PIC=0` and links within 4 KB.

## Switches

Each is an environment variable that is read when the machine starts. The first group is on unless it is set, and may be
turned off to compare.

| Switch | Effect | Safe |
| --- | --- | --- |
| `HV_PIC=0` | Finding 1 off | Yes |
| `HV_NO_FAST_RESUME=1` | Finding 2 off | Yes |
| `HV_SPWIN=0` | Finding 3 off | Yes |
| `HV_NO_TLBI_RANGE=1` | Finding 4 off | Yes |
| `HV_RANGE_DROP=0` | Ranges over 32 pages are queued for the other CPUs | Yes, slow when CPUs outnumber cores |
| `HV_IDLE_CAP=-1` | Finding 5 off | Yes |
| `HV_HOIST_CHECK=0` | Finding 7 off | Yes |
| `HV_NO_NEW_ID=1` | Finding 9's new features hidden | Yes |
| `HV_NO_RAS=1`, `HV_SUPERBLOCKS=1`, `HV_MOVIMM=1`, `HV_TLBT=0`, `HV_JIT_CAP=N` | Other ways to translate, to compare | Yes |
| `HV_GROUPS=1`, `HV_SYNC_WAIT=1` | Measured and left off | Not tested enough to ship |
| `HV_TLBI_NOWAIT=1` | Finding 12 off | **No: a write can land in another process's memory** |
| `HV_CODE_NOWAIT=1` | Finding 16's wait off | **No: old code can stay in use** |
| `HV_UNDEF=0` | Finding 18 off | **No: a guest program can end the machine** |
| `HV_K2=1` | One part for each block | **No: wrong code in long blocks** |

## Upstream

Upstream's engine was compared file by file with this fork's, after the renames.

| Commit | Subject | Decision |
| --- | --- | --- |
| `aabd75f` | A loop's exit request check in the hot part | Taken, with its author |
| `262e5ba`, `7b55730` | Mac identity and account compatibility | Left: macOS guests only |
| `3985012` | Device-tree fix-up | Left: this fork has no such code |
| `d3e3659`, `67a0eb8` | macOS display device | Left: this fork has no such device |
| `c6ec7a2` | Mouse reports state both axes | Left: Linux takes a missing axis as no motion, so its pointer does not drift |
| `f512e8d` | `SCTLR_EL1` bits for macOS 12 | Left: macOS guests only |
| `89aec21` and later | A machine saved to a file | Left: a feature, not an engine change |

Everything older in upstream's `core/`, `devices/gicv3.c`, `devices/timer.c`, `host/enter.S` and `host/jit_region.c` is in
this fork already.
