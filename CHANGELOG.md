## 0.7.0

Breaking: `start` carries bytes in and out, for a program that reads or
writes a file that isn't text (a .docx is a zip).

- `start`'s `String? input` is a `CommandInput`: `NoInput()` (the default),
  `TextInput(text)`, sent as UTF-8 as before, or `ByteInput(bytes)`, sent
  as they are. The bytes are copied when the run is asked for, so what is
  sent is what was given then.
- `start` takes a required `stdoutAs`: `StdoutAs.text`, decoded as before,
  or `StdoutAs.bytes`, not decoded at all. Its type runs through:
  `Running<O>.stdout` is a `Stream<O>`, `result` an `ExecStart<O>`, and
  `ExecResult<O>.stdout` an `O`, a `String` or a `Uint8List`. stderr is
  always text.
- `maxOutputBytes` cuts stdout read as bytes at exactly the limit; text is
  still cut back to where a character ends. Both are killed for output, and
  byte output counts as printing for `quiet`, as text does.
- `forModel` is an extension on `ExecResult<String>`: a result read as
  bytes has no rendering for the model.
- `run` and `runWithInput` are unchanged, and return `ExecResult<String>`.

## 0.6.4

- Finding a program has its own wait, `Executor.findWait` (30 seconds), in
  place of the 5-second kill wait: the first look into an automounted or
  network folder on PATH can take longer.
- An error the system reports when a program is found or started is told in
  the system's own words when it has no plain one here: a symlink loop reads
  "too many levels of symbolic links", not "could not be run (errno 62)".

## 0.6.3

- A program named with `.` segments or repeated slashes (`./x`, `a//x`, or
  a PATH entry ending in `/`) is shown at the gate and run as the plain
  path (`/folder/x`), not `/folder/./x`. `..` is kept as written, since
  only the folder it passes through can say where it leads.
- An error reading the finder's output on a path that no longer waits for
  it (after the 5-second bound, or once an answer is in) is dropped, not
  reported as an unhandled error.

## 0.6.2

- On a volume that folds case (Linux ext4 or f2fs with casefold), a folder
  is no longer refused as "no longer at …, where it was approved" for being
  spelled the way it is on disk. The command parent compared the folder's
  name as `getcwd` gave it with the approved path, and `getcwd` answers
  with whichever spelling was looked up first, by any program. It now
  walks the approved path from `/` one name at a time, refusing any
  symlink, and checks that the folder at the end, with the root passed on
  the way, is the same folder (device and inode) as the one it holds. A
  root spelled differently from that first lookup had the same problem and
  is fixed by the same walk. A folder moved, or swapped for a link, since
  the gate is still refused.
- A folder that may be entered but not listed still runs: the walk opens
  each folder only to pass through it.
- Installing a command parent build that cannot run on this system is
  refused, not thrown as a `FormatException`. The shell's complaint about
  the file quotes its bytes, and the probe's output was read as strict
  UTF-8. A command parent that fails to start, or a `--find` that explains
  itself, in bytes that are not UTF-8 no longer throws out of `run` either:
  text that is only shown replaces malformed bytes. A found path is still
  read strictly.

## 0.6.1

- A program using `Executor` compiles with `dart compile exe` on Dart 3.14.0
  for arm64. The compiler crashed in its register allocator
  (`linearscan.cc: 3013: unreachable code`) while compiling the run's start;
  the code is reshaped so it no longer triggers that. No change in behaviour.

## 0.6.0

Breaking.

- The gate is shown the file that runs, not the name typed:
  `in "/repo": /usr/bin/git status`. Before, it was shown `git status`, and
  which file of that name ran depended on a PATH the person never saw: a
  folder inside the tree first on PATH (`/repo/bin`) let a planted `git` run
  in place of the system one, unseen.
- The program is found before the gate by the command parent
  (`command_parent --find`), as the user it runs as, so a file it may not
  execute is passed over as before. A program that may not be run, and one
  that is not there, are now refused before the gate is asked.
- The command parent runs exactly the file the gate was shown, and no
  longer searches PATH when it execs.
- A program is told the file as its name (`argv[0]`), not the name typed:
  `git` runs as `/usr/bin/git`. A program that changes what it does by its
  name (a shell called `-bash` runs as a login shell; busybox picks a tool)
  could otherwise behave differently from two commands the gate showed the
  same way. Run under the executor, such a name no longer does that.
- `ExecRequest` has a `program` (a `ProgramFile`, required), and its
  `display` starts with that file. `ProgramFile.existing` makes one from an
  absolute path to a file, for a gate's own tests.

## 0.5.0

Breaking.

- A program named without a `/` is no longer looked for in the folder the
  command runs in. Before, an empty or relative PATH entry (`:/usr/bin`,
  `.:/usr/bin`) searched that folder, so a file planted there under an
  approved name, such as `git`, ran in place of the program a person
  approved. The command parent now passes over such entries itself, and the
  library cannot hand it one.
- `Executor.childPath` returns a `SearchPath`, which holds absolute folders
  only: `SearchPath.of` refuses an empty or relative folder, and
  `SearchPath.absoluteEntriesOf` reads PATH's text (a login shell's, say)
  and drops them. `Executor.ownChildPath` is now `SearchPath.ofThisProcess`.
- `workingSubdir` is a `RelativePath` (from `is_relative_path_vocabulary`),
  defaulting to `RelativePath.root`. An absolute folder can no longer be
  given: name it relative to the root. A `..` is folded by the text before
  the folder is resolved, so `link/..` is the root, not the folder above the
  link's target. Build a `RelativePath` from outside text with
  `RelativePath.parse`, which refuses `/a`; the plain constructor quietly
  makes it `a`.
- `ExecRequest.cwd` is a `ResolvedFolderPath`, which only
  `ResolvedFolderPath.resolve` makes, from a folder that exists: a gate can
  rely on the path it is shown having been resolved.

## 0.4.1

- `ExecRequest.display` (and `toString`) shows the folder the command runs
  in, always quoted, before its argv: `in "/path/to/folder": git status`.
  The gate approves a command at that exact folder, so a person asked to
  approve it is shown where it runs.
- `display` escapes, inside quotes, every character a terminal may act on
  or not draw: controls such as DEL and next-line, format characters such as
  a right-to-left override (which could reorder the rest of the line) or a
  zero-width space, line and paragraph separators, and every space but the
  plain one. Before, these were shown raw. Letters outside ASCII are still
  shown as themselves.

## 0.4.0

- Every command starts under the command parent (`native/command_parent.c`), its
  parent, in place of the `setsid`/perl shim. The command parent keeps the command
  unreaped after it exits, so its pid and process group cannot be given to
  another process while the run needs them, and it alone signals them: this
  library no longer signals anything. A kill, a timeout, silence or output
  past the limit asks it to kill the group; it signals again until two looks
  in a row see nothing, so a member forking as the signal goes out is caught.
- The host dying (a crash, `kill -9`, Ctrl-C to its group) now kills the
  command's group, where before it left the command running in a session of
  its own. On Linux it also kills a daemon the command started that left the
  group (the command parent is its subreaper). On Linux, the command parent
  killed from outside takes the command with it. Where the system refuses
  that (`PR_SET_PDEATHSIG`), the command parent's probe says so when it is
  installed, and commands are refused with that reason before any consent
  gate is asked. A refusal that only shows at the exec (restrictions
  tightened after the install) is reported as that refusal, not as the
  program failing.
- `ExecResult.termination`, a sealed `Termination` (`Exited`, `Signalled`,
  `TerminationUnknown`): how the command ended. A death by SIGHUP was -1,
  the same as "no exit code"; it is now `Signalled(1)`, and `forModel` says
  so. `exitCode` is unchanged.
- `ExecResult.cleanup`, a sealed `Cleanup` (`NotKilled`, `NoneSeen`,
  `Incomplete`, `CleanupUnknown`): what a kill left, as far as could be
  seen. After `Incomplete`, the command parent goes on killing by itself once the
  run has returned.
- `ExecResult.leftovers`: what the command left running when its run was
  over, seen while its ids were still held.
- `Executor.containment` (default `installCommandParent`) and the sealed
  `ProcessContainment` (`CommandParent`, `NoCommandParent`). The command parent ships in
  the package as bytes for linux-x64, linux-arm64, macos-x64 and
  macos-arm64; once per process it is written into a new folder of that
  process's own in the system temp folder and run once with `--probe`, which
  also says whether it can adopt orphans (`CommandParent.adoptsOrphans`).
- Breaking: on Windows, on any other platform without a build, and where the
  command parent cannot run (a `noexec` temp folder), every command is now
  refused with the reason. 0.3.0 ran them there, on Windows with no process
  group, so a kill or timeout reached only the command and not what it
  started.
- Breaking: `startInOwnGroup`, `GroupProcess`, `ProcessLedger` and
  `groupAlive` are removed (`groupAlive` asked `pgrep` about a group id after
  its leader had been reaped, when the id could be another's;
  `ExecResult.leftovers` replaces both it and the ledger).
  `Executor.resignalPause`, `Executor.resignalTries` and `ExecTimer.resignal`
  are removed; `ExecTimer.answer` is new. A missing program is still refused
  before the consent gate is asked; one removed after that check is reported
  as missing too, from the failed exec.
- The working directory is resolved once, before the consent gate, and
  `ExecRequest.cwd` is that path: absolute, with no `.`, `..` or symbolic
  link in it. The command runs in the folder at exactly that path or not at
  all: the command parent, from inside the folder, just before the exec, requires
  the folder to be there. A working folder, or the root itself, swapped for
  a link out of the tree while a person decides is refused as outside the
  tree; one moved elsewhere in the tree, as no longer where it was approved.
  Nothing runs in either case. A different folder put at exactly the
  approved path is run: a path is what the gate approves, and the folder's
  contents could change just as well. `PWD` is that resolved path. A folder
  moved while the command runs is beyond any check made at its start.
- What runs is the argv that was approved: it is copied before the consent
  gate, so a caller changing its list while a person decides changes
  nothing.
- A program whose file is there but whose interpreter is not (its `#!`
  line, a `#!` line ending in CR, or a binary's loader) says so, as the
  command parent's own exec found it (exit 126 from `run`, as `/bin/sh` has it),
  not that there is no such file. A bare name is looked for on PATH as bash
  does: the first regular file that may be executed, passing over folders
  and files that may not be, then one exec. So it stops at that file, rather
  than running a later program of the same name, whether its interpreter is
  missing ("bad interpreter") or may not be run (permission denied). Found
  only as files that may not be run, it is permission denied, not missing.
- The folder removed between the start and the exec is reported as a
  missing working directory, not a missing program; one whose place could
  not be read (a path too deep, an ancestor not searchable), or a root that
  cannot be resolved, as a command that could not start, not as one outside
  the tree.

## 0.3.0

- `start` takes `maxOutputBytes`: how much a command may print on stdout,
  and as much again on stderr. The first time it prints past that on
  either, it is killed with its group by the same sequence as `kill()`,
  and the result's `whyKilled` is a `KilledForOutput` naming the channel
  and the limit. What it printed is kept, and streamed, up to the limit on
  each channel, cut where a UTF-8 character ends, even when the character
  arrived split across two writes. Past the limit after the command had
  exited, what it left running is killed and its exit code stands.
- Breaking: `WhyKilled` has a new case, `KilledForOutput`, so an
  exhaustive switch on it needs an arm for it. `OutputChannel` is new.

## 0.2.0

- `Running.kill()` kills a started command and everything in its process
  group, by the same sequence a timeout uses: the group, the process itself
  (the shim may not have made its group yet), then the group again until it
  is empty (a member forking as the signal went out). Before the command is
  started it is not started, and `result` is an `ExecNotStarted`; once it
  has ended, what it left holding its pipes is killed and its exit code is
  kept; a second call does no more. It completes once `result` has.
- `ExecResult.whyKilled`, a sealed `WhyKilled` (`KilledForTimeout`,
  `KilledForSilence`, `KilledOnRequest`), says why the executor killed a
  command, or is null when it ended by itself. `timedOut` and `silentFor` are
  now getters on it, and `killedOnRequest` is new. Breaking: `ExecResult`'s
  constructor takes `whyKilled` in place of `timedOut` and `silentFor`.

## 0.1.0

- First release, moved out of intersyntactic's monorepo. `start` runs a
  program in a folder under the executor's root, as the leader of its own
  process group, and returns a `Running`: its `stdout` and `stderr` as
  `Stream<String>`, and `result`, which completes when the run ends. A timeout
  kills the whole group.
