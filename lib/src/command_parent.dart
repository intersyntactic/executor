/// The command parent: the small native program every command starts under,
/// as its parent. It holds the command unreaped after it exits, so the
/// command's pid and process group cannot be given to another process, and it
/// is the only process that signals them. This library never signals a
/// command; it asks the command parent, over a unix socket
/// (native/command_parent.c has the protocol).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:io';

import 'command_parent_bytes.g.dart';
import 'outcome.dart';

/// What this host can promise about the commands an [Executor] starts.
sealed class ProcessContainment {
  const ProcessContainment();
}

/// Each command starts under the command parent at [path]: in a process group
/// of its own that a kill reaches whole, held so its ids stay its own, and
/// killed with what it started if this process dies. When [adoptsOrphans]
/// (Linux, where nothing denies it), that last reaches even a process that
/// left the group (a daemon); otherwise (macOS, or a sandbox that refuses
/// it) the group only.
final class CommandParent extends ProcessContainment {
  const CommandParent._(this.path, {required this.adoptsOrphans});

  final String path;

  /// Whether the command parent can be the parent of orphans the command
  /// leaves, as the command parent found when it was installed.
  final bool adoptsOrphans;
}

/// No command can be run under the command parent here, for [reason], so
/// nothing would make a timeout, a kill or this process dying end what it
/// starts.
final class NoCommandParent extends ProcessContainment {
  const NoCommandParent(this.reason);

  final String reason;
}

CommandParent? _installed;

/// Puts this platform's command parent where it can be run, once per process
/// (and again if it has gone: an OS cleaner can remove a temp file under a
/// long-lived process). A refusal is not kept, so one that a moment fixes is
/// asked again.
Future<ProcessContainment> installCommandParent() async {
  final done = _installed;
  if (done != null && await File(done.path).exists()) return done;
  final c = await installCommandParentIn(Directory.systemTemp, Abi.current());
  if (c case final CommandParent d) _installed = d;
  return c;
}

/// Writes the command parent built for [abi] into a new folder of this
/// process's own inside [root], and runs it once to see it can be run there
/// (a folder mounted noexec cannot) and what it can do.
///
/// A folder of its own, made by mkdtemp: 0700, never one that was there
/// before, so nobody else can have made it or can write in it. In the system
/// temp folder, whose parent is sticky (`/tmp`) or the user's own (macOS),
/// nobody else can rename it either. That is why there is no shared cache: a
/// file kept at a known path is one someone else may be able to replace
/// between its check and its run, and a check of who owns a path cannot be
/// made from Dart.
///
/// [builds] is the command parent built for each platform; a test passes a
/// stand-in.
Future<ProcessContainment> installCommandParentIn(
  Directory root,
  Abi abi, {
  Map<Abi, ({String sha256, String base64})> builds = commandParentBuilds,
}) async {
  if (Platform.isWindows) {
    return const NoCommandParent('Windows has no process groups to run in');
  }
  final build = builds[abi];
  if (build == null) {
    return NoCommandParent('no command parent is built for $abi');
  }
  final Directory folder;
  try {
    folder = await root.createTemp('is_executor_');
  } on FileSystemException catch (e) {
    return NoCommandParent(
      'could not install the command parent: ${e.message}',
    );
  }
  ProcessContainment? installed;
  try {
    return installed = await _installInto(
      folder,
      build.base64,
      linux: abi == Abi.linuxX64 || abi == Abi.linuxArm64,
    );
  } finally {
    // Kept only for a command parent: a refusal is not kept, so each one, or a
    // throw, would otherwise leave a folder.
    if (installed is! CommandParent) {
      try {
        await folder.delete(recursive: true);
      } on FileSystemException {
        // Left for the OS's temp cleaner: the refusal is the answer.
      }
    }
  }
}

/// [linux]: the build is for Linux, whose probe also answers whether the
/// death signal is refused.
Future<ProcessContainment> _installInto(
  Directory folder,
  String bytes, {
  required bool linux,
}) async {
  try {
    final file = File('${folder.path}/command_parent');
    await file.writeAsBytes(base64.decode(bytes), flush: true);
    // By its full path: an app opened from Finder can have no /bin on PATH.
    final chmod = await Process.run('/bin/chmod', ['755', file.path]);
    if (chmod.exitCode != 0) {
      return NoCommandParent('could not make ${file.path} runnable');
    }
    // Malformed bytes are replaced, not thrown on: a build that cannot run
    // here is handed to /bin/sh, whose complaint quotes the binary, and the
    // install must be refused, not fail with a FormatException.
    final probe = await Process.run(
      file.path,
      ['--probe'],
      stdoutEncoding: const Utf8Codec(allowMalformed: true),
      stderrEncoding: const Utf8Codec(allowMalformed: true),
    );
    if (probe.exitCode != 0) {
      return NoCommandParent(
        'the command parent at ${file.path} would not run '
        '(exit ${probe.exitCode})',
      );
    }
    // cast-ok: Process.run decodes stdout to a String
    final said = (probe.stdout as String).trim();
    // wire-ok: the probe's one line, read once here. A Linux build must
    // answer the death signal; any other build has none to answer.
    return switch ((linux, said.split(' '))) {
      (true, ['subreaper', '0' || '1', 'deathsignal', '0']) =>
        const NoCommandParent(
          'this system refused to set a command to die with its parent '
          '(PR_SET_PDEATHSIG), so a killed command parent would leave it '
          'running',
        ),
      (true, ['subreaper', '1', 'deathsignal', '1']) ||
      (
        false,
        ['subreaper', '1'],
      ) => CommandParent._(file.path, adoptsOrphans: true),
      (true, ['subreaper', '0', 'deathsignal', '1']) ||
      (
        false,
        ['subreaper', '0'],
      ) => CommandParent._(file.path, adoptsOrphans: false),
      _ => NoCommandParent(
        'the command parent at ${file.path} answered its probe with "$said", '
        'which this library does not read',
      ),
    };
  } on FileSystemException catch (e) {
    return NoCommandParent(
      'could not install the command parent: ${e.message}',
    );
  } on ProcessException catch (e) {
    return NoCommandParent('the command parent would not run: ${e.message}');
  }
}

/// What the command parent says, one line each.
sealed class CommandParentSays {
  const CommandParentSays();

  /// [line] as the command parent wrote it, or null for one it does not write.
  static CommandParentSays? parse(String line) => switch (line.split(' ')) {
    // wire-ok: the command parent's protocol words, read once here
    ['started', final pid, 'subreaper', final s] => switch ((
      int.tryParse(pid),
      s,
    )) {
      (final p?, '0') => CommandParentStarted(p, subreaper: false),
      (final p?, '1') => CommandParentStarted(p, subreaper: true),
      _ => null,
    },
    ['running'] => const CommandParentExecRan(),
    ['execfailed', ...final rest] => switch (SystemError.parse(rest)) {
      final e? => CommandParentExecFailed(e),
      null => null,
    },
    ['outside'] => const CommandParentOutsideRoot(),
    ['moved'] => const CommandParentMoved(),
    ['no-folder'] => const CommandParentNoFolder(),
    ['unplaced'] => const CommandParentUnplaced(),
    ['no-interpreter'] => const CommandParentNoInterpreter(),
    ['no-death-signal'] => const CommandParentNoDeathSignal(),
    ['exited', final c] => _withInt(c, (c) => CommandParentEnded(Exited(c))),
    ['signalled', final s] => _withInt(
      s,
      (s) => CommandParentEnded(Signalled(s)),
    ),
    ['none-seen'] => const CommandParentKillAnswer(NoneSeen()),
    ['incomplete', final n] => _withInt(
      n,
      (n) => CommandParentKillAnswer(Incomplete(n)),
    ),
    ['unknown'] => const CommandParentKillAnswer(CleanupUnknown()),
    ['leftovers', 'unknown'] => const CommandParentLeftovers(null),
    ['leftovers', 'group', final g, 'adopted', final a] => switch ((
      int.tryParse(g),
      int.tryParse(a),
    )) {
      // A negative count is not one: an answer still, that it was not seen.
      (final g?, _?) when g < 0 => const CommandParentLeftovers(null),
      (final g?, final a?) => CommandParentLeftovers(
        Leftovers(inGroup: g, adopted: a < 0 ? null : a),
      ),
      _ => null,
    },
    _ => null,
  };

  static CommandParentSays? _withInt(
    String s,
    CommandParentSays Function(int) f,
  ) {
    final n = int.tryParse(s);
    return n == null ? null : f(n);
  }
}

/// The command was forked as [pid], and orphans will come to the command parent
/// ([subreaper], Linux only).
final class CommandParentStarted extends CommandParentSays {
  const CommandParentStarted(this.pid, {required this.subreaper});

  final int pid;
  final bool subreaper;
}

/// How the exec went: [CommandParentExecRan], [CommandParentExecFailed],
/// [CommandParentOutsideRoot], [CommandParentMoved], [CommandParentNoFolder],
/// [CommandParentUnplaced], [CommandParentNoInterpreter] or
/// [CommandParentNoDeathSignal].
sealed class CommandParentExec extends CommandParentSays {
  const CommandParentExec();
}

/// The exec succeeded: the command is running.
final class CommandParentExecRan extends CommandParentExec {
  const CommandParentExecRan();
}

/// The exec failed with [error].
final class CommandParentExecFailed extends CommandParentExec {
  const CommandParentExecFailed(this.error);

  final SystemError error;
}

/// An errno and the text the command parent's C library gives it: errno
/// numbers above 34 differ between Linux and macOS, so only the side that
/// made the number can say what it means.
final class SystemError {
  const SystemError._(this.number, this.text);

  final int number;
  final String text;

  /// The words after a tag (`<errno> <text>`), or null for anything else.
  static SystemError? parse(List<String> words) => switch (words) {
    [final n, ...final rest] => switch ((int.tryParse(n), rest.join(' '))) {
      (final e?, final text) when e > 0 && text.isNotEmpty => SystemError._(
        e,
        text,
      ),
      _ => null,
    },
    _ => null,
  };
}

/// Not run: the folder the command was in, as the folder itself and not
/// the path to it, was not inside the root.
final class CommandParentOutsideRoot extends CommandParentExec {
  const CommandParentOutsideRoot();
}

/// Not run: the folder the command was in is inside the root, but not at the
/// path the consent gate was shown.
final class CommandParentMoved extends CommandParentExec {
  const CommandParentMoved();
}

/// Not run: the folder the command was to run in is gone.
final class CommandParentNoFolder extends CommandParentExec {
  const CommandParentNoFolder();
}

/// Not run: it could not be checked where the folder the command was to run
/// in is (a folder on its path or above it could not be passed), so it could
/// not be judged inside the root or not.
final class CommandParentUnplaced extends CommandParentExec {
  const CommandParentUnplaced();
}

/// Not run: the program's file is there, but the interpreter it names (its
/// `#!` line, or a binary's loader) is not.
final class CommandParentNoInterpreter extends CommandParentExec {
  const CommandParentNoInterpreter();
}

/// Not run (Linux): the system refused to set the command to die with the
/// command parent, so a killed command parent would have left it running.
final class CommandParentNoDeathSignal extends CommandParentExec {
  const CommandParentNoDeathSignal();
}

/// The command ended, [how]. Read without reaping it.
final class CommandParentEnded extends CommandParentSays {
  const CommandParentEnded(this.how);

  final Termination how;
}

/// What a kill left.
final class CommandParentKillAnswer extends CommandParentSays {
  const CommandParentKillAnswer(this.cleanup);

  final Cleanup cleanup;
}

/// What is still running; null when it could not be seen.
final class CommandParentLeftovers extends CommandParentSays {
  const CommandParentLeftovers(this.leftovers);

  final Leftovers? leftovers;
}

/// What this library says to the command parent.
enum _ToCommandParent { kill, leftovers, release, abandon }

/// One run's connection to its command parent.
class CommandParentLink {
  CommandParentLink(this._socket) {
    _socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          _heard,
          onDone: _closed,
          onError: (Object _) => _closed(),
          cancelOnError: true,
        );
    // A write to a command parent that has just died fails here, not where it
    // was written: heard, so it is a lost command parent and not an uncaught
    // error.
    unawaited(
      _socket.done.then<void>((_) {}, onError: (Object _) => _closed()),
    );
  }

  final Socket _socket;

  /// The command's pid, and whether orphans will be adopted.
  final started = Completer<CommandParentStarted>();

  /// The exec, either way.
  final exec = Completer<CommandParentExec>();

  /// How the command ended.
  final ended = Completer<Termination>();

  /// The command parent went away while this run still needed it.
  final lost = Completer<void>();

  Completer<Cleanup>? _killAnswer;
  Completer<Leftovers?>? _leftoversAnswer;
  var _letGo = false;

  void _heard(String line) {
    switch (CommandParentSays.parse(line)) {
      case final CommandParentStarted s:
        if (!started.isCompleted) started.complete(s);
      case final CommandParentExec e:
        if (!exec.isCompleted) exec.complete(e);
      case CommandParentEnded(:final how):
        if (!ended.isCompleted) ended.complete(how);
      case CommandParentKillAnswer(:final cleanup):
        _killAnswer?.complete(cleanup);
        _killAnswer = null;
      case CommandParentLeftovers(:final leftovers):
        _leftoversAnswer?.complete(leftovers);
        _leftoversAnswer = null;
      case null:
      // A line it does not write: nothing to act on.
    }
  }

  void _closed() {
    if (!_letGo && !lost.isCompleted) lost.complete();
    _killAnswer?.complete(const CleanupUnknown());
    _killAnswer = null;
    _leftoversAnswer?.complete(null);
    _leftoversAnswer = null;
  }

  void _say(_ToCommandParent what) {
    if (lost.isCompleted || _letGo) return;
    try {
      _socket.write('${what.name}\n');
    } on SocketException {
      _closed();
    }
  }

  /// Kills the command's process group; a kill already asked for is joined.
  Future<Cleanup> kill() {
    if (lost.isCompleted || _letGo) return Future.value(const CleanupUnknown());
    final asked = _killAnswer;
    if (asked != null) return asked.future;
    final answer = _killAnswer = Completer<Cleanup>();
    _say(_ToCommandParent.kill);
    return answer.future;
  }

  /// What is still running.
  Future<Leftovers?> leftovers() {
    if (lost.isCompleted || _letGo) return Future.value(null);
    final asked = _leftoversAnswer;
    if (asked != null) return asked.future;
    final answer = _leftoversAnswer = Completer<Leftovers?>();
    _say(_ToCommandParent.leftovers);
    return answer.future;
  }

  /// Lets the command parent reap the command and exit.
  void release() => _letGoWith(_ToCommandParent.release);

  /// Stops waiting: the command parent goes on killing the group until none is
  /// seen, then exits.
  void abandon() => _letGoWith(_ToCommandParent.abandon);

  void _letGoWith(_ToCommandParent what) {
    _say(what);
    _letGo = true;
    unawaited(_socket.close().catchError((Object _) {}));
  }
}
