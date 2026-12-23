# Guest shutdown and restart

## How the app turns Linux off

The app's Shut Down calls `hv_vm_shutdown` (`tux_vm_shutdown` in the app, a `shutdown` line in `HV_INPUT_FILE` for `tuxvm`).
The request stands until the machine is off. `host/power.c` decides what happens next. It counts running time only, so a
machine that is paused in the background loses none of its time.

**With `tux-guest` 1.14.0 or later**, `tux-power` (a root service) waits on `GET /.tux/power?since=N`. It hears the request
at once and does these steps, each with a time limit:

| Step | What it does | Limit |
| --- | --- | --- |
| `logout` | Plasma saves its session and closes its windows (`org.kde.Shutdown.logout`) | 6 s |
| `stopping` | `systemctl --ignore-inhibitors poweroff`. If logind refuses, systemd itself starts `poweroff.target` | 15 s |
| `forced` | sync, SIGKILL to what is left, `systemctl --force poweroff`: no unit is waited for, file systems are unmounted | 10 s |
| | the kernel's SysRq: sync, remount read only, power off | |

It reports each step with `POST /.tux/power`. It has no `Conflicts=shutdown.target`, so it lives through the shutdown that it
watches. No step cuts the power while a file system is mounted for writing.

**With older Additions, or when the helper does not answer in 5 s**, the host uses what every Debian guest understands:

| Time | What the host presses | Why |
| --- | --- | --- |
| 0 s and 5 s | the power key | logind turns off a guest with no desktop. The second press reaches logind when the desktop took the first and then ended. |
| 10 s | SysRq-R, then Ctrl-Alt-Del | SysRq-R gives the keyboard back to the kernel, also when the desktop hangs. systemd starts a clean restart. It does not ask logind, so an inhibitor cannot refuse it. |
| 26 s | the same with eight presses | More than seven in 2 s is systemd's forced restart (`CtrlAltDelBurstAction`). It still unmounts the file systems. |
| 42 s, then each 16 s | SysRq-S, SysRq-U, SysRq-B | The kernel writes everything, makes the file systems read only, and restarts. |

The forced form is sent once, with no press too many. After systemd has handed over to `systemd-shutdown`, the kernel restarts
at once on Ctrl-Alt-Del, with the file systems still mounted. For the same reason each Ctrl-Alt-Del comes after a SysRq-S.

If the helper answered and the machine is still on 45 s later, the host goes straight to the last row.

The host does not start a guest that restarts after Shut Down: `hv_power_requested` makes the restart count as off.

The session screen shows a cover while Linux shuts down, because the desktop goes first and leaves a dead text console. After
30 s the cover and the machine list offer **Force Stop** and **Keep Waiting**. Only Force Stop cuts the power.

## Why Shut Down did not always work

Until this change the app pressed the power key once. Three separate faults followed from that. All were seen in a Debian 13
guest with Plasma 6.3.6 and systemd 257 on a Mac.

1. **The key only opens a prompt.** PowerDevil holds a `block` inhibitor on `handle-power-key`. logind logs "Power key pressed
   short." and does nothing. PowerDevil starts `ksmserver-logout-greeter`, and Linux stays on until a person answers it. Two of
   two runs were still on after 60 s and 150 s.
2. **A refused power-off leaves a dead console.** After the prompt, `plasma-shutdown` ends the desktop first and calls logind's
   `PowerOff` last. It does not read the answer. If a program holds a `shutdown` inhibitor, logind refuses, and the desktop has
   already gone. `systemctl list-jobs` says "No jobs running", and a second key does nothing. The last lines on tty1 are the ones
   in the report: "The Wayland connection broke", "Attempting wayland reconnect", "Failed to write to the pipe: Bad file
   descriptor." Two of two runs with an inhibitor (one from root, one from the user) stayed on.
3. **The desktop's session sometimes hangs for 90 s.** `kded6` can deadlock at its exit: it waits in a futex and ignores SIGTERM.
   systemd then waits for `session-1.scope` until the default limit: "Stopping timed out. Killing. Killing process 672 (kded6)
   with signal SIGKILL." The guest shows a dead console for those 90 s. It comes by chance: 4 of 57 shutdowns were this slow (three took
   about 90 s and one took 50 s), also with a plain `systemctl poweroff`. The process was sampled in one of the four.

Faults 2 and 3 look the same on the screen, so a picture alone does not say which one it was.

`tux-guest` 1.14.0 also sets `TimeoutStopSec=10` for login sessions (`session-.scope.d/tux.conf`). A shutdown from Plasma's own
menu or a terminal does not use `tux-power`, and this limit bounds fault 3 there too.

## The engine

PSCI `SYSTEM_OFF` and `SYSTEM_RESET` stop the whole machine. `CPU_OFF` only
parks one CPU until a later `CPU_ON`. A parked CPU waits on `wake_cv`, so setting
`halted`, an exit request, and an ARM event alone cannot release it. In
particular, CPU 0 may be parked when a secondary requests shutdown.

`hv_machine_halt` publishes a terminal reason and wakes every CPU, including
those parked in `CPU_OFF`. The halt reason is atomic. The per-CPU wake lock
serializes it with `CPU_ON` so a concurrent reset cannot clear shutdown.
`CPU_ON` also abandons its wait when the machine stops. A later host cleanup
request preserves the guest's original terminal reason.

For the asynchronous app runner, CPU 0 joins the secondary CPU threads and
stops the periodic kicker, finishes submitted block requests and stops audio
before flushing disks and calling the exit callback. Guest shutdown, restart,
host stop, panic and execution failures remain distinguishable; a generic
dispatcher `HALT` is not sufficient to identify a normal shutdown.

The native bridge stays in a transitional state until network workers, GPU
work and device callbacks have drained, the disks have closed, and the old
board, guest RAM and translation metadata have been released. UI readers are
excluded during teardown, and boot display snapshots own their pixel copies.
The bridge then publishes the stopped state and permits another boot. The
app's borrowed JIT mapping survives teardown, so the next boot reuses it
without repeating the debugger handoff. Failed normal boots also release
their partial machine and allow retry.

The session view removes guest input controls, releases captured input, restores
normal device sleep and shows a terminal message. `BootDisplay` keeps watching
the VM state after GPU rendering begins, then removes the last rendered frame
on both the device and an external display. The stopped card offers a start
button and **Close**. A guest restart request automatically starts the next boot;
closing the session and opening the machine again also works in the same app process.
Each successful boot increments a generation counter so the display discards
the previous boot's frame and watches for the new GPU output.

## Regression checks

On an Apple Silicon Mac:

```sh
make build/test_shutdown build/test_exc build/test_devices
ulimit -s 65520
build/test_shutdown
build/test_exc
build/test_devices
```

`test_shutdown` executes guest HVC instructions with other CPUs already parked,
including CPU 0. It covers shutdown and reset from CPU 0 and a secondary, no
further guest instructions after a power request, preservation of the terminal
reason during host cleanup, and cancellation of pending CPU_ON calls. Waits
are bounded, with cleanup to release threads even when the regression fails.

`make test-vm-lifecycle` additionally needs the app's libslirp development
dependencies. It links the production native bridge and engine, supplies a
test JIT mapping, and uses a tiny synthetic firmware for the `virt` board. It covers
guest shutdown, restart, host stop, failed-boot recovery and concurrent UI reads. It
needs no U-Boot binary or guest disk image.

`test_devices` runs on the `virt` board.

The request to Linux has its own checks:

```sh
make build/test_power build/test_share_keyboard && build/test_power && build/test_share_keyboard
make test-linux-power-helper                                    # tux-power with a device in memory
make test-linux-shutdown SHUTDOWN_ARGS="--image FILE --recovery"  # a real guest; FILE has Plasma
```

`tools/linux/shutdown-check.py` triggers each shutdown the way the app does, in these states: Plasma, locked, inhibited, a
desktop that hangs, a service that never stops, the console only, and three points of the boot. With `--recovery` it boots the
disk again and fails if `fsck` in the initrd had to replay the journal.

## Validation

`shutdown-check.py` on a Mac, 4 CPUs, graphics acceleration, Debian 13 with Plasma 6.3.6. Every machine went off by itself. In
every run that booted the disk again (all but the 27), `fsck` found it clean.

| Guest | State | Runs | Slowest |
| --- | --- | --- | --- |
| `tux-guest` 1.14.0 | Plasma | 27 | 2.3 s |
| | locked, inhibited, console | 6 | 2.2 s |
| | desktop that hangs | 2 | 7.6 s |
| | asked 0, 3 or 6 s after the start | 9 | 7.2 s |
| | a service that never stops, a process that ignores SIGTERM | 3 | 16.4 s |
| `tux-guest` 1.12.1 | console, and asked during the boot | 9 | 7.5 s |
| | Plasma, desktop that hangs | 4 | 13.3 s |
| | locked, inhibited | 4 | 52.4 s |
| | a service that never stops, a process that ignores SIGTERM | 4 | 52.3 s |

The new path has not run on an iPhone.

Tested: On iPhone Duo running with iOS 27.3 Beta 1, the guest now shuts down and
restarts normally.
