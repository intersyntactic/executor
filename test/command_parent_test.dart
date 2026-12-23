/// What the command parent adds: a command's end told as it was (an exit code
/// or a signal), a kill's outcome said, the command killed when its host
/// dies, and an install that refuses rather than runs something it cannot.
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show Abi;
import 'dart:typed_data';
import 'dart:io';

import 'package:is_executor/is_executor.dart';
import 'package:is_executor/src/command_parent.dart'
    show
        CommandParentEnded,
        CommandParentExecFailed,
        CommandParentExecRan,
        CommandParentKillAnswer,
        CommandParentLeftovers,
        CommandParentMoved,
        CommandParentNoDeathSignal,
        CommandParentNoFolder,
        CommandParentNoInterpreter,
        CommandParentOutsideRoot,
        CommandParentSays,
        CommandParentStarted,
        CommandParentUnplaced,
        installCommandParentIn;
import 'package:test/test.dart';

import 'support/process_groups.dart';
import 'support/run_reporting_lines.dart';

/// A shell script standing in for this platform's command parent, answering
/// each argument as the [cases] of a `case "$1"`.
Map<Abi, ({String sha256, String base64})> _standIn(String cases) => {
  Abi.current(): (
    sha256: '',
    base64: base64.encode(
      utf8.encode('#!/bin/sh\ncase "\$1" in\n$cases\nesac\n'),
    ),
  ),
};

/// What a command parent's probe says when it has everything it needs here.
String _probeAnswer() =>
    Platform.isLinux ? 'subreaper 0 deathsignal 1' : 'subreaper 0';

Future<void> _untilDead(int pid) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (alive(pid) && DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
}

void main() {
  late Directory tree;
  setUp(
    () =>
        tree = Directory.systemTemp.createTempSync('command_parent_').absolute,
  );
  tearDown(() => tree.deleteSync(recursive: true));

  Executor executor() => Executor(root: tree, consent: (_) async => true);

  test('an exit code is an Exited termination', () async {
    final r = startedResult(
      await executor()
          .start(
            ['/bin/sh', '-c', 'exit 3'],
            stdoutAs: StdoutAs.text,
            taps: ExecTaps.none,
          )
          .result,
    );
    expect(r.exitCode, 3);
    expect(r.termination, isA<Exited>().having((e) => e.code, 'code', 3));
  });

  test('death by SIGHUP is a signal, not "no exit code"', () async {
    final r = startedResult(
      await executor()
          .start(
            ['/bin/sh', '-c', r'kill -HUP $$'],
            stdoutAs: StdoutAs.text,
            taps: ExecTaps.none,
          )
          .result,
    );
    // Dart's own report would be -1, the same as "no exit code".
    expect(r.exitCode, -1);
    expect(
      r.termination,
      isA<Signalled>().having((s) => s.signal, 'signal', 1),
    );
    expect(r.forModel, startsWith('ended by signal 1'));
  });

  test('an observer that throws does not stop the run it observes', () async {
    // The command is already running when onStarted is called: unwinding
    // there would leave it with no timeout and no cleanup.
    final r = await Executor(
      root: tree,
      consent: (_) async => true,
      onStarted: (_, _) => throw StateError('observer bug'),
      onExited: (_) => throw StateError('observer bug'),
    ).run(['/bin/sh', '-c', 'echo hi'], taps: ExecTaps.none);
    expect(r.exitCode, 0);
    expect(r.stdout, 'hi\n');
  });

  test('a program planted in the working folder does not stand in for the '
      'one approved, though the host PATH has an empty entry', () async {
    final planted = File('${tree.path}/echo')
      ..writeAsStringSync('#!/bin/sh\necho planted\n');
    expect(Process.runSync('chmod', ['+x', planted.path]).exitCode, 0);
    final r = await Executor(
      root: tree,
      consent: (_) async => true,
      childPath: () => SearchPath.absoluteEntriesOf(':/usr/bin:/bin'),
    ).run(['echo', 'real'], taps: ExecTaps.none);
    expect(r.exitCode, 0, reason: r.stderr);
    expect(r.stdout, 'real\n');
  });

  test("the command parent's find passes over an empty or relative PATH "
      'entry, given one directly', () async {
    final tool = File('${tree.path}/here-only')
      ..writeAsStringSync('#!/bin/sh\necho found\n');
    expect(Process.runSync('chmod', ['+x', tool.path]).exitCode, 0);
    final parent = await installCommandParent() as CommandParent;
    final folder = tree.resolveSymbolicLinksSync();
    for (final path in [':/usr/bin:/bin', '.:/usr/bin:/bin']) {
      final r = Process.runSync(
        parent.path,
        ['--find', 'here-only'],
        workingDirectory: folder,
        environment: {'PATH': path},
      );
      // ENOENT is 2 on Linux and macOS; the text after it is the C library's.
      expect(r.stdout, startsWith('error 2 '), reason: 'PATH $path');
      expect(r.exitCode, 1);
    }
    final found = Process.runSync(parent.path, [
      '--find',
      './here-only',
    ], workingDirectory: folder);
    expect(found.stdout, 'found $folder/here-only\n');
  });

  test(
    "the command parent's find names a file without `.` segments or "
    'repeated slashes, but keeps `..`, which only the folder can resolve',
    () async {
      final sub = Directory('${tree.path}/sub')..createSync();
      final tool = File('${sub.path}/tool')
        ..writeAsStringSync('#!/bin/sh\necho found\n');
      expect(Process.runSync('chmod', ['+x', tool.path]).exitCode, 0);
      final parent = await installCommandParent() as CommandParent;
      final folder = tree.resolveSymbolicLinksSync();
      String find(String name, {Map<String, String>? environment}) =>
          Process.runSync(
                parent.path,
                ['--find', name],
                workingDirectory: folder,
                environment: environment,
              ).stdout
              as String; // cast-ok: runSync's stdout is a String with the default encoding
      for (final name in ['./sub/tool', 'sub//./tool', '$folder/./sub//tool']) {
        expect(find(name), 'found $folder/sub/tool\n', reason: name);
      }
      expect(find('sub/../sub/tool'), 'found $folder/sub/../sub/tool\n');
      // ENOTDIR is 20 on Linux and macOS: a trailing `/` still fails a file.
      expect(find('sub/tool/.'), startsWith('error 20 '));
      expect(
        find('tool', environment: {'PATH': '$folder/./sub/'}),
        'found $folder/sub/tool\n',
      );
    },
  );

  test('the command parent refuses a file that is not absolute, which execve '
      'would read from the folder', () async {
    final marker = '${tree.path}/ran';
    final planted = File('${tree.path}/here-only')
      ..writeAsStringSync('#!/bin/sh\ntouch $marker\n');
    expect(Process.runSync('chmod', ['+x', planted.path]).exitCode, 0);
    final parent = await installCommandParent() as CommandParent;
    final folder = tree.resolveSymbolicLinksSync();
    // A socket that answers, so without the refusal the command parent would
    // connect and exec the relative file; it is let go once the exec has
    // been reported either way.
    final socketFolder = Directory.systemTemp.createTempSync('cp_rel_');
    addTearDown(() => socketFolder.deleteSync(recursive: true));
    final server = await ServerSocket.bind(
      InternetAddress('${socketFolder.path}/s', type: InternetAddressType.unix),
      0,
    );
    final hosts = server.listen((s) {
      s
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((l) {
            if (l.startsWith('exited') || l.startsWith('execfailed')) {
              s.destroy();
            }
          });
    });
    final proc = await Process.start(parent.path, [
      '${socketFolder.path}/s',
      folder,
      folder,
      'here-only',
    ], workingDirectory: folder);
    final code = await proc.exitCode.timeout(const Duration(seconds: 20));
    await hosts.cancel();
    await server.close();
    expect(code, 125);
    expect(File(marker).existsSync(), isFalse);
  });

  test('the command parent runs the file it is given with that file as '
      'argv[0]', () async {
    // /bin/sh prints the name it was given.
    final parent = await installCommandParent() as CommandParent;
    final folder = tree.resolveSymbolicLinksSync();
    final socketFolder = Directory.systemTemp.createTempSync('cp_file_');
    addTearDown(() => socketFolder.deleteSync(recursive: true));
    final server = await ServerSocket.bind(
      InternetAddress('${socketFolder.path}/s', type: InternetAddressType.unix),
      0,
    );
    final proc = await Process.start(
      parent.path,
      ['${socketFolder.path}/s', folder, folder, '/bin/sh', '-c', r'echo "$0"'],
      workingDirectory: folder,
      environment: {'PATH': '/usr/bin:/bin', 'PWD': folder},
    );
    final printed = proc.stdout.transform(utf8.decoder).join();
    final socket = await server.first;
    final lines = StreamIterator(
      socket
          .cast<List<int>>()
          .transform(utf8.decoder)
          .transform(const LineSplitter()),
    );
    final heard = <String>[];
    while (await lines.moveNext()) {
      heard.add(lines.current);
      if (lines.current.startsWith('exited')) break;
    }
    expect(heard, contains('running'));
    expect(heard.last, 'exited 0');
    socket.write('release\n');
    await socket.flush();
    expect(await proc.exitCode, 0);
    expect(await printed, '/bin/sh\n');
    socket.destroy();
    await server.close();
  });

  test('the gate is shown the file that runs, so a program planted in an '
      'absolute PATH folder inside the tree shows where it is', () async {
    final bin = Directory('${tree.path}/bin')..createSync();
    final planted = File('${bin.path}/echo')
      ..writeAsStringSync('#!/bin/sh\necho planted\n');
    expect(Process.runSync('chmod', ['+x', planted.path]).exitCode, 0);
    final asked = <ExecRequest>[];
    final r = await Executor(
      root: tree,
      consent: (req) async {
        asked.add(req);
        return false;
      },
      childPath: () => SearchPath.of([bin.path, '/usr/bin', '/bin'])!,
    ).run(['echo', 'real'], taps: ExecTaps.none);
    expect(r.refused, isTrue);
    expect(asked.single.program.path, planted.path);
    expect(asked.single.display, endsWith(': ${planted.path} real'));
    expect(asked.single.argv, ['echo', 'real']);
  });

  test('a program is told the file it runs as as its name, as the gate was '
      'shown', () async {
    final asked = <ExecRequest>[];
    final r = await Executor(
      root: tree,
      consent: (req) async {
        asked.add(req);
        return true;
      },
    ).run(['sh', '-c', r'echo "$0"'], taps: ExecTaps.none);
    expect(r.exitCode, 0, reason: r.stderr);
    expect(asked.single.program.path, endsWith('/sh'));
    expect(r.stdout, '${asked.single.program.path}\n');
    expect(
      asked.single.display,
      endsWith(
        ': ${asked.single.program.path} -c '
        r'"echo \"$0\""',
      ),
    );
  });

  test('a program removed while the gate decides is said to be gone, not '
      'missing from PATH', () async {
    final bin = Directory('${tree.path}/bin')..createSync();
    final tool = File('${bin.path}/tool')
      ..writeAsStringSync('#!/bin/sh\necho ran\n');
    expect(Process.runSync('chmod', ['+x', tool.path]).exitCode, 0);
    final r = await Executor(
      root: tree,
      consent: (_) async {
        tool.deleteSync();
        return true;
      },
      childPath: () => SearchPath.of([bin.path, '/usr/bin', '/bin'])!,
    ).run(['tool'], taps: ExecTaps.none);
    expect(r.exitCode, 127);
    expect(
      r.stderr,
      '${tool.path}, the file that was approved, is no longer there',
    );
  });

  test('a folder, or a file that may not be run, named with a `/` is refused '
      'before the gate', () async {
    Directory('${tree.path}/adir').createSync();
    File('${tree.path}/plain').writeAsStringSync('#!/bin/sh\necho ran\n');
    for (final name in ['./adir', './plain']) {
      var asked = false;
      final start = await Executor(
        root: tree,
        consent: (_) async => asked = true,
      ).start([name], stdoutAs: StdoutAs.text, taps: ExecTaps.none).result;
      expect((start as ExecNotStarted).why, contains('permission denied'));
      expect(asked, isFalse, reason: name);
    }
  });

  test('an error whose number differs between systems is told in the '
      "system's own words", () async {
    // ELOOP: 62 on macOS, 40 on Linux.
    Link('${tree.path}/loop').createSync('loop');
    final start = await Executor(
      root: tree,
      consent: (_) async => true,
    ).start(['./loop'], stdoutAs: StdoutAs.text, taps: ExecTaps.none).result;
    final why = (start as ExecNotStarted).why;
    expect(why, contains('symbolic link'));
    expect(why, isNot(contains('errno')));
  });

  test('a program that may not be run is refused before the gate', () async {
    final only = Directory('${tree.path}/only')..createSync();
    File('${only.path}/tool').writeAsStringSync('#!/bin/sh\necho ran\n');
    var asked = false;
    final start = await Executor(
      root: tree,
      consent: (_) async => asked = true,
      childPath: () => SearchPath.of([only.path])!,
    ).start(['tool'], stdoutAs: StdoutAs.text, taps: ExecTaps.none).result;
    expect((start as ExecNotStarted).why, contains('permission denied'));
    expect(asked, isFalse);
  });

  test('a file with no #! line is not run through a shell', () async {
    // execvp would hand it to /bin/sh (ENOEXEC), and argv is never a shell.
    final script = File('${tree.path}/noshebang')
      ..writeAsStringSync('echo ran > ${tree.path}/marker\n');
    expect(Process.runSync('chmod', ['+x', script.path]).exitCode, 0);
    final start = await executor()
        .start(['./noshebang'], stdoutAs: StdoutAs.text, taps: ExecTaps.none)
        .result;
    expect(start, isA<ExecNotStarted>());
    expect(
      (start as ExecNotStarted).why,
      contains('not a program this system can run'),
    );
    expect(File('${tree.path}/marker').existsSync(), isFalse);
  });

  test(
    'a script whose interpreter is missing says so, not "no file"',
    () async {
      final script = File('${tree.path}/orphan')
        ..writeAsStringSync('#!/no/such/interpreter\necho ran\n');
      expect(Process.runSync('chmod', ['+x', script.path]).exitCode, 0);
      final start = await executor()
          .start(['./orphan'], stdoutAs: StdoutAs.text, taps: ExecTaps.none)
          .result;
      expect(start, isA<ExecNotStarted>());
      final why = (start as ExecNotStarted).why;
      expect(why, contains('is there, but the interpreter'));
      expect(why, isNot(contains('no file')));
      final r = await executor().run(['./orphan'], taps: ExecTaps.none);
      expect(r.exitCode, 126);
    },
  );

  test('a #! line ending in CR names an interpreter with the CR', () async {
    // The kernel looks for "/bin/sh\r", which is not there; /bin/sh is.
    final script = File('${tree.path}/crlf')
      ..writeAsStringSync('#!/bin/sh\r\necho ran\r\n');
    expect(Process.runSync('chmod', ['+x', script.path]).exitCode, 0);
    final start = await executor()
        .start(['./crlf'], stdoutAs: StdoutAs.text, taps: ExecTaps.none)
        .result;
    expect(
      (start as ExecNotStarted).why,
      contains('is there, but the interpreter'),
    );
  });

  test('a binary whose loader is missing says so, not "no file"', () async {
    // /bin/true with the loader its PT_INTERP names changed to one that is
    // not there: execve says ENOENT for the loader, as for a #! line.
    final bytes = File('/bin/true').readAsBytesSync();
    final elf = ByteData.sublistView(bytes);
    final phoff = elf.getUint64(0x20, Endian.little);
    final phentsize = elf.getUint16(0x36, Endian.little);
    final phnum = elf.getUint16(0x38, Endian.little);
    int? interpEnd;
    for (var i = 0; i < phnum; i++) {
      final ph = phoff + i * phentsize;
      if (elf.getUint32(ph, Endian.little) == 3) {
        // p_offset and p_filesz; the path ends with a NUL.
        interpEnd =
            elf.getUint64(ph + 8, Endian.little) +
            elf.getUint64(ph + 0x20, Endian.little) -
            2;
      }
    }
    if (interpEnd == null) {
      markTestSkipped('/bin/true here is static: it names no loader');
      return;
    }
    bytes[interpEnd] = 0x58; // the path's last character becomes X
    final binary = File('${tree.path}/no-loader')..writeAsBytesSync(bytes);
    expect(Process.runSync('chmod', ['+x', binary.path]).exitCode, 0);
    final start = await executor()
        .start(['./no-loader'], stdoutAs: StdoutAs.text, taps: ExecTaps.none)
        .result;
    expect(start, isA<ExecNotStarted>());
    final why = (start as ExecNotStarted).why;
    expect(why, contains('is there, but the interpreter'));
    expect(why, isNot(contains('no file')));
  }, testOn: 'linux');

  test('a bare name stops at the first file on PATH, as the check found '
      'it, even when its interpreter is missing', () async {
    final first = Directory('${tree.path}/first')..createSync();
    final second = Directory('${tree.path}/second')..createSync();
    for (final (dir, body) in [
      (first, '#!/no/such/interpreter\necho first\n'),
      (second, '#!/bin/sh\necho second\n'),
    ]) {
      final f = File('${dir.path}/tool')..writeAsStringSync(body);
      expect(Process.runSync('chmod', ['+x', f.path]).exitCode, 0);
    }
    final r = await Executor(
      root: tree,
      consent: (_) async => true,
      childPath: () =>
          SearchPath.of([first.path, second.path, '/usr/bin', '/bin'])!,
    ).run(['tool'], taps: ExecTaps.none);
    expect(r.stdout, isNot(contains('second')));
    expect(r.exitCode, 126, reason: r.stderr);
  });

  test('a bare name stops at the first file on PATH when its #! line runs '
      'through a file, not a folder', () async {
    final first = Directory('${tree.path}/first')..createSync();
    final second = Directory('${tree.path}/second')..createSync();
    // /etc/hosts is a file, so the kernel answers ENOTDIR, not ENOENT.
    for (final (dir, body) in [
      (first, '#!/etc/hosts/python\necho first\n'),
      (second, '#!/bin/sh\necho second\n'),
    ]) {
      final f = File('${dir.path}/tool')..writeAsStringSync(body);
      expect(Process.runSync('chmod', ['+x', f.path]).exitCode, 0);
    }
    final r = await Executor(
      root: tree,
      consent: (_) async => true,
      childPath: () =>
          SearchPath.of([first.path, second.path, '/usr/bin', '/bin'])!,
    ).run(['tool'], taps: ExecTaps.none);
    expect(r.stdout, isNot(contains('second')));
    expect(r.exitCode, 126, reason: r.stderr);
    expect(r.stderr, contains('is there, but the interpreter'));
  });

  test('a bare name stops at the first file on PATH when its interpreter '
      'may not be run', () async {
    final first = Directory('${tree.path}/first')..createSync();
    final second = Directory('${tree.path}/second')..createSync();
    // There, but not executable: execve answers EACCES for the script.
    final interpreter = File('${tree.path}/interpreter')
      ..writeAsStringSync('#!/bin/sh\n');
    for (final (dir, body) in [
      (first, '#!${interpreter.path}\necho first\n'),
      (second, '#!/bin/sh\necho second\n'),
    ]) {
      final f = File('${dir.path}/tool')..writeAsStringSync(body);
      expect(Process.runSync('chmod', ['+x', f.path]).exitCode, 0);
    }
    final r = await Executor(
      root: tree,
      consent: (_) async => true,
      childPath: () =>
          SearchPath.of([first.path, second.path, '/usr/bin', '/bin'])!,
    ).run(['tool'], taps: ExecTaps.none);
    expect(r.stdout, isNot(contains('second')));
    expect(r.stderr, contains('permission denied'));
  });

  test('a bare name passes over a folder and a file that may not be run, '
      'to the first program on PATH', () async {
    final folder = Directory('${tree.path}/a')..createSync();
    Directory('${folder.path}/tool').createSync();
    final plain = Directory('${tree.path}/b')..createSync();
    File('${plain.path}/tool').writeAsStringSync('#!/bin/sh\necho plain\n');
    final program = Directory('${tree.path}/c')..createSync();
    final f = File('${program.path}/tool')
      ..writeAsStringSync('#!/bin/sh\necho program\n');
    expect(Process.runSync('chmod', ['+x', f.path]).exitCode, 0);
    final r = await Executor(
      root: tree,
      consent: (_) async => true,
      childPath: () => SearchPath.of([
        folder.path,
        plain.path,
        program.path,
        '/usr/bin',
        '/bin',
      ])!,
    ).run(['tool'], taps: ExecTaps.none);
    expect(r.exitCode, 0, reason: r.stderr);
    expect(r.stdout, 'program\n');
  });

  test('a bare name found only as a file that may not be run is permission '
      'denied, not missing', () async {
    final only = Directory('${tree.path}/only')..createSync();
    File('${only.path}/tool').writeAsStringSync('#!/bin/sh\necho ran\n');
    final start = await Executor(
      root: tree,
      consent: (_) async => true,
      childPath: () => SearchPath.of([only.path, '/usr/bin', '/bin'])!,
    ).start(['tool'], stdoutAs: StdoutAs.text, taps: ExecTaps.none).result;
    expect((start as ExecNotStarted).why, contains('permission denied'));
  });

  test('a kill says what it left: nothing, as far as could be seen', () async {
    final running = executor().start(
      ['/bin/sh', '-c', 'sleep 30 & sleep 30 & echo up; wait'],
      stdoutAs: StdoutAs.text,
      taps: ExecTaps.none,
    );
    await running.stdout.transform(const LineSplitter()).first;
    unawaited(running.stderr.drain<void>());
    unawaited(running.kill());
    final r = startedResult(await running.result);
    expect(r.whyKilled, isA<KilledOnRequest>());
    expect(r.cleanup, isA<NoneSeen>());
    expect(r.leftovers?.inGroup, 0);
  });

  group('the host dying kills the command', () {
    // Starts [command] under a host in a process group of its own (perl's
    // setpgrp: test-only), and returns the host, the command's pid, and a
    // way to wait for a line the host printed.
    Future<(Process, int, Future<String> Function(String))> hostOf(
      List<String> command,
    ) async {
      final host = await Process.start('perl', [
        '-e',
        r'setpgrp(0, 0); exec @ARGV',
        Platform.resolvedExecutable,
        'test/support/host.dart',
        ...command,
      ]);
      unawaited(host.stderr.drain<void>());
      final seen = <String>[];
      final more = StreamController<void>.broadcast();
      host.stdout
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((l) {
            seen.add(l);
            more.add(null);
          });
      Future<String> line(String prefix) async {
        final deadline = DateTime.now().add(const Duration(seconds: 60));
        while (true) {
          for (final l in seen) {
            if (l.startsWith(prefix)) return l.substring(prefix.length);
          }
          final left = deadline.difference(DateTime.now());
          if (left.isNegative) fail('the host never printed "$prefix"');
          await more.stream.first.timeout(left, onTimeout: () {});
        }
      }

      // No kill in teardown: once its command parent has let go, the pid can be
      // another process's. Each command sleeps 30s at most, so one a failed
      // test leaves behind ends by itself.
      final pid = int.parse(await line('pid '));
      return (host, pid, line);
    }

    test('killed outright (SIGKILL)', () async {
      final (host, pid, _) = await hostOf(['sleep', '30']);
      expect(alive(pid), isTrue);
      host.kill(ProcessSignal.sigkill);
      await host.exitCode;
      await _untilDead(pid);
      expect(alive(pid), isFalse);
    });

    test("Ctrl-C to the host's whole group", () async {
      // The signal reaches the command parent's group too, were it in the
      // host's: it is not, so it lives to see the host go and kills the
      // command.
      final (host, pid, _) = await hostOf(['sleep', '30']);
      // The host is this test's live child, and its group's leader.
      Process.killPid(-host.pid, ProcessSignal.sigint);
      await host.exitCode;
      await _untilDead(pid);
      expect(alive(pid), isFalse);
    });

    test('and on Linux, a daemon it started that left its group', () async {
      // A command that starts a daemon (it leaves the group and session,
      // and keeps running) and then runs on itself.
      final (host, _, line) = await hostOf([
        'perl',
        '-MPOSIX',
        '-e',
        r'$| = 1; if (my $p = fork) { print "daemon $p\n"; sleep 30; exit } '
            r'POSIX::setsid(); open STDOUT, ">/dev/null"; '
            r'exec "sleep", "30"',
      ]);
      final daemon = int.parse(await line('daemon '));
      expect(alive(daemon), isTrue);
      host.kill(ProcessSignal.sigkill);
      await host.exitCode;
      await _untilDead(daemon);
      expect(alive(daemon), isFalse);
    }, testOn: 'linux');
  });

  group('installing', () {
    test('a platform with no build is refused, not run', () async {
      final c = await installCommandParentIn(tree, Abi.linuxRiscv64);
      expect(c, isA<NoCommandParent>());
    });

    test('a folder that cannot be written in is refused', () async {
      final notAFolder = File('${tree.path}/file')..writeAsStringSync('x');
      final c = await installCommandParentIn(
        Directory(notAFolder.path),
        Abi.current(),
      );
      expect(c, isA<NoCommandParent>());
    });

    test('a probe that prints bytes that are not UTF-8 is refused, '
        'not thrown', () async {
      for (final (said, code) in [
        (r"printf '\377\n'", 0),
        (r"printf '\377\n' >&2", 1),
      ]) {
        final c = await installCommandParentIn(
          tree,
          Abi.current(),
          builds: _standIn('--probe) $said; exit $code ;;'),
        );
        expect(c, isA<NoCommandParent>(), reason: said);
      }
    });

    test('a command parent that complains in bytes that are not UTF-8, '
        'while finding and while starting, is a command not started', () async {
      final standIn = await installCommandParentIn(
        tree,
        Abi.current(),
        builds: _standIn(
          '--probe) echo "${_probeAnswer()}"; exit 0 ;;\n'
          r"--find) printf '\377\n' >&2; echo found /bin/echo; exit 0 ;;"
          '\n'
          r"*) printf '\377\n' >&2; exit 1 ;;",
        ),
      );
      final start =
          await Executor(
                root: tree,
                consent: (_) async => true,
                containment: () async => standIn,
              )
              .start(
                ['echo', 'x'],
                stdoutAs: StdoutAs.text,
                taps: ExecTaps.none,
              )
              .result;
      expect(
        (start as ExecNotStarted).why,
        contains('the command parent did not start'),
      );
    });

    test('a refused install leaves no folder behind', () async {
      // Another OS's build is written and chmodded, then fails to run.
      final foreign = Platform.isMacOS ? Abi.linuxX64 : Abi.macosArm64;
      for (var i = 0; i < 3; i++) {
        expect(
          await installCommandParentIn(tree, foreign),
          isA<NoCommandParent>(),
        );
      }
      expect(tree.listSync(), isEmpty);
    });

    test(
      'each install is a folder of its own, 0700, nobody else can write',
      () async {
        final a =
            await installCommandParentIn(tree, Abi.current()) as CommandParent;
        final b =
            await installCommandParentIn(tree, Abi.current()) as CommandParent;
        expect(a.path, isNot(b.path));
        final mode = File(a.path).parent.statSync().mode & 0x1ff;
        expect(mode, 0x1c0, reason: 'mode ${mode.toRadixString(8)}'); // 0700
      },
    );

    test('the command parent says whether it can adopt orphans', () async {
      final d =
          await installCommandParentIn(tree, Abi.current()) as CommandParent;
      // What its own probe says, read again: a sandbox can deny the prctl.
      final probe = Process.runSync(d.path, ['--probe']);
      // cast-ok: Process.runSync decodes stdout to a String
      final said = (probe.stdout as String).trim();
      expect(d.adoptsOrphans, said.startsWith('subreaper 1'), reason: said);
      // Installed, so on Linux the death signal was not refused.
      if (Platform.isLinux) expect(said, endsWith('deathsignal 1'));
    });

    test(
      'installCommandParent installs again once its file has gone',
      () async {
        final first = await installCommandParent() as CommandParent;
        File(first.path).deleteSync();
        final again = await installCommandParent() as CommandParent;
        expect(File(again.path).existsSync(), isTrue);
      },
    );
  });

  group('what the command parent says', () {
    test('each line it writes is read as what it says', () {
      expect(
        CommandParentSays.parse('started 12 subreaper 1'),
        isA<CommandParentStarted>(),
      );
      expect(CommandParentSays.parse('running'), isA<CommandParentExecRan>());
      expect(
        CommandParentSays.parse('execfailed 2 No such file or directory'),
        isA<CommandParentExecFailed>().having(
          (f) => (f.error.number, f.error.text),
          'error',
          (2, 'No such file or directory'),
        ),
      );
      expect(CommandParentSays.parse('execfailed 2'), isNull);
      expect(CommandParentSays.parse('execfailed x Text'), isNull);
      expect(
        CommandParentSays.parse('outside'),
        isA<CommandParentOutsideRoot>(),
      );
      expect(CommandParentSays.parse('moved'), isA<CommandParentMoved>());
      expect(
        CommandParentSays.parse('no-folder'),
        isA<CommandParentNoFolder>(),
      );
      expect(CommandParentSays.parse('unplaced'), isA<CommandParentUnplaced>());
      expect(
        CommandParentSays.parse('no-interpreter'),
        isA<CommandParentNoInterpreter>(),
      );
      expect(
        CommandParentSays.parse('no-death-signal'),
        isA<CommandParentNoDeathSignal>(),
      );
      expect(CommandParentSays.parse('exited 0'), isA<CommandParentEnded>());
      expect(CommandParentSays.parse('signalled 9'), isA<CommandParentEnded>());
      expect(
        CommandParentSays.parse('none-seen'),
        isA<CommandParentKillAnswer>(),
      );
      expect(
        CommandParentSays.parse('incomplete 3'),
        isA<CommandParentKillAnswer>(),
      );
      expect(
        CommandParentSays.parse('unknown'),
        isA<CommandParentKillAnswer>(),
      );
      expect(
        CommandParentSays.parse('leftovers group 1 adopted -1'),
        isA<CommandParentLeftovers>(),
      );
      expect(
        CommandParentSays.parse('leftovers unknown'),
        isA<CommandParentLeftovers>(),
      );
    });

    test('every line in the C source is read', () {
      // Every "...\n" literal on a line that calls say( in
      // native/command_parent.c (both arms of a ?: too), its numbers filled
      // in: a line renamed there, or added, and not here, is caught without a
      // sandbox.
      final calls = File('native/command_parent.c')
          .readAsLinesSync()
          .where((l) => l.contains('say('));
      final lines = {
        for (final call in calls)
          for (final m in RegExp(r'"([^"\\]*)\\n"').allMatches(call))
            m.group(1)!.replaceAll('%ld', '1'),
      };
      expect(lines, containsAll(['exited 1', 'signalled 1']));
      expect(lines.length, greaterThan(12), reason: 'the pattern found $lines');
      for (final line in lines) {
        expect(CommandParentSays.parse(line), isNotNull, reason: line);
      }
    });

    test('a negative group count is an answer: not seen', () {
      // Unread, it would leave the leftovers question waiting out killWait.
      expect(
        CommandParentSays.parse('leftovers group -1 adopted 0'),
        isA<CommandParentLeftovers>().having(
          (l) => l.leftovers,
          'leftovers',
          null,
        ),
      );
    });

    test('anything else is not', () {
      for (final line in [
        '',
        'started x subreaper 1',
        'started 12 subreaper 2',
        'exited',
        'exited 1 2',
        'leftovers group 1',
        'Started 12 subreaper 1',
      ]) {
        expect(CommandParentSays.parse(line), isNull, reason: line);
      }
    });
  });
}
