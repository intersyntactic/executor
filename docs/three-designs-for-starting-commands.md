# Three designs for starting and killing a command, side by side

Between October and December 2026 the question "how does a Dart program start a command
so it can later kill everything that command started?" was answered three times, by
three groups of sessions that didn't cite each other. This record puts the answers side by
side so a fourth doesn't start from scratch.

1. **The runner** (designed 10 October, shelved the same day):
   [docs/design/runner.md](https://github.com/enspyrco/intersyntactic/blob/main/docs/design/runner.md)
   in enspyrco/intersyntactic, tracked in
   [issue 464](https://github.com/enspyrco/intersyntactic/issues/464).
2. **The shim ruling** (27 October): "perl shim is fine… no separate runner process", in
   [RULINGS.md](https://github.com/enspyrco/intersyntactic/blob/main/RULINGS.md) (the
   summary line in the list of rulings, and the entry "A command's whole tree is killed as
   a process group"). That is how is_executor 0.1.0 to 0.3.0 works.
3. **The command parent**: is_executor 0.4.0, `native/command_parent.c`.

## The fact underneath all three

When a process dies, its pid stays taken until its **parent** collects its exit status
("reaps" it). Until then the dead process is a zombie: it can't run, but its pid, and
its process-group id if it led a group, can't be given to anyone else. Whoever reaps
decides when those ids go back into circulation.

In a Dart program, the Dart VM reaps. As soon as any `dart:io` `Process` exists, a VM
thread collects children's exit statuses, including children it didn't start, and throws
away the ones it doesn't know. The three designs are three responses to that one fact:

- The runner hit it as **lost exit codes**: a command started by hand (`posix_spawn`
  through FFI) inside a Dart process had its exit status taken by the VM, so `waitpid`
  failed with `ECHILD`. Its fix: start commands from a separate process that never
  uses `dart:io` `Process`.
- The shim ruling **lives with it**: let `dart:io` start and reap the command, and make
  the command lead its own group with `setsid` (or a perl one-liner on macOS). Exit codes
  come back through `dart:io`, and a timeout kills the group.
- The command parent hit it as **ids freed too early**: the VM reaps on a native thread
  and tells Dart about it afterwards, so for a short while the pid is free while Dart
  still thinks it owns it, and a kill can land on someone else's process. Its fix: a
  separate parent (in C, one per command) that reads the status **without reaping**
  (`waitid` with `WNOWAIT`), so the ids stay pinned until the last signal has gone out.

The runner and the command parent reached the same shape (a parent process outside the
Dart VM) by different routes. The command parent's reason is the stronger one:
only the process that hasn't yet reaped a child can safely signal that child's ids.
The runner would have owned its children too, but its design never used that.

## Side by side

| | Runner (shelved) | Shim (0.1–0.3) | Command parent (0.4) |
|---|---|---|---|
| Parent of the command | one runner per agent service, Dart via FFI | the Dart VM | one C process per command |
| Talks to host over | JSON lines on stdin/stdout | nothing | a Unix socket per run |
| Host dies → commands die | yes: end-of-file on stdin, measured 8 ms | **no**: they lead their own session and keep running | yes: end-of-file on the socket |
| Daemon that left the group | "only a container stops that" | not reached | Linux: reached (the parent adopts orphans, `PR_SET_CHILD_SUBREAPER`). macOS: not reached |
| Parent killed from outside | Windows: the job ends its commands. POSIX: an heir kills recorded groups | n/a | Linux: the command dies (`PR_SET_PDEATHSIG`). macOS: nothing |
| Signals sent by | the runner | the host, by pid | the command parent only; the host asks |
| Pid reuse after reap | not addressed | possible, short window | can't happen: ids pinned until released |
| Death by signal | as `dart:io` (minus the signal) | SIGHUP read as -1, like "no code" | typed `Signalled(n)` |
| Commands that outlive the host | `outlives: true`, adopted by the next owner | n/a | not supported. A run's daemon is named in `leftovers`, then released |
| Windows | designed (Job Objects, kill-on-close), unmeasured | runs commands, **no group** | **refuses every command** |
| Ships | Dart code only, but needs a `dart` to run it | nothing (macOS's own perl) | four native binaries as base64 in a `.g.dart` file |

## What the command parent added

- **Pinned ids.** No other design closed pid reuse, and only a parent that hasn't reaped
  can close it.
- **Orphan adoption on Linux.** The runner wrote that only a container reaches a daemon
  that calls `setsid` to leave its group. The subreaper flag reaches it without one.
- **Typed endings** (`Termination`, `Cleanup`, `leftovers`) that never claim more than
  was looked at.
- **A probe at install** that refuses commands before the consent gate when a promise
  can't be kept (no binary for the platform, a `noexec` temp folder, a refused death
  signal).

## What it measured again

End-of-file as the host's death notice (the runner's R4, 8 ms) and a group kill that
reaches an orphaned grandchild (the runner's §1) were both already measured in October.
The command parent's prototypes measured them again, and its design cites neither
runner.md nor the shim ruling.

## What it dropped

- **Windows.** The runner designed for it. The 29 October ruling ("everything runs on
  Windows, in time") makes a macOS/Linux-only piece a gap to close, not a design. 0.3.0
  ran commands on Windows without a group. 0.4.0 refuses them, and the CHANGELOG's "as on
  Windows" reads as if that was already so.
- **Residents.** The runner let a command outlive its owner and be adopted by the next.
  The command parent's nearest equivalent is releasing a run's daemon with its pid named.
  Nothing adopts it afterwards.

## Where the records now disagree

- **RULINGS.md** still says "setsid, else a perl shim… no separate runner". is_executor
  0.4.0 has a separate process and no shim. The monorepo is on `is_executor: ^0.1.0` in
  four packages, so this is true of what it runs today and false of 0.4.0. It needs a
  re-ruling before the monorepo moves.
- **Issue 464** was shelved on a premise that
  [issue 804](https://github.com/enspyrco/intersyntactic/issues/804) later showed false:
  `detachedWithStdio` forks twice, so the pid it returns doesn't lead the group, and
  timed-out trees survived 27 hours. That led back to the shim. The runner's own
  reason for existing (exit codes) was never disproved. It was routed around.

## The open question this record exists for: shipping a program

The command parent has to exist as an executable file on the user's machine. Dart's
build hooks ship libraries but not programs (asked upstream in
[dart-lang/native issue 3854](https://github.com/dart-lang/native/issues/3854)), so 0.4.0
embeds the binaries as base64 and writes one to a fresh temp folder per process. The
options:

1. **The host app supplies the program's path.** Flutter and native apps already ship
   native files. The package keeps the C source and a build tool. Costs every consumer
   a build step.
2. **A Dart parent, as in runner.md.** No C. But an AOT-compiled or Flutter host has no
   `dart` to run it with, so it would have to be compiled to a program and shipped,
   which brings back the same question.
3. **The host starts itself again as the parent** (`Platform.resolvedExecutable` with a
   flag that makes it act as the command parent). The app's own binary is already
   shipped, signed and allowed to run. The C stays, shipped as a shared library, which
   build hooks do support.

   *Measured 3 December:* the command parent's C, built as a shared library, called
   through FFI from the `main` of a Dart AOT executable, passed every test in this
   package's suite three times on macOS (118) and on Linux (117 and 2 skipped, the same
   as the C program), death signal and orphan adoption included. One change was needed:
   the C closes every file descriptor from 3 up at start, and inside a Dart process that
   closes the VM's own (it aborted: `kevent failed Bad file descriptor`). Without that
   step the command still inherits only stdin, stdout and stderr on both systems, but the
   parent may hold a descriptor the host leaked to it. Costs per command: about 4 ms more
   to start on Linux and 23 ms more on macOS, and 14 MB of memory for the parent
   against 1.7 MB.

   *Not measured:* a library can't put a line in its host's `main`, so every host has to
   route the flag itself. A Flutter app would have to do it in its native `main`, before
   the engine starts (otherwise a window appears). There the C runs with no Dart VM at
   all, so it can close descriptors and costs what the C program costs. A host run with
   `dart run` has no executable of its own to start again.
4. **Back to the shim.** No shipping problem; gives up dying with the host, pinned ids and
   orphan adoption.

If dart-lang/native adds executable assets, (1) becomes automatic and the base64 goes.
