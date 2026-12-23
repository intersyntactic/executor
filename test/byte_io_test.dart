/// [Executor.start] with bytes on stdin ([ByteInput]) and stdout read as
/// bytes ([StdoutAs.bytes]): a .docx in and a .docx out, through the same
/// cap, silence and kill rules as text.
@TestOn('!windows')
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:is_executor/is_executor.dart';
import 'package:test/test.dart';

import 'support/fake_timers.dart';
import 'support/run_reporting_lines.dart';

void main() {
  late Directory tree;
  late FakeTimers timers;
  setUp(() {
    tree = Directory.systemTemp.createTempSync('exec_bytes_').absolute;
    timers = FakeTimers();
  });
  tearDown(() => tree.deleteSync(recursive: true));

  // The timeout and drain timers are fake and never fired.
  Executor exec({ConsentGate? consent}) => Executor(
    root: tree,
    consent: consent ?? (_) async => true,
    timeout: const Duration(minutes: 1),
    startTimer: timers.call,
  );

  Future<T> soon<T>(Future<T> f, String reason) =>
      f.timeout(const Duration(seconds: 10), onTimeout: () => fail(reason));

  // Every byte value, which no UTF-8 decoding carries through unchanged.
  final everyByte = Uint8List.fromList(List.generate(256, (i) => i));

  test('bytes on stdin come back on stdout exactly, every value', () async {
    final running = exec().start(
      ['cat'],
      input: ByteInput(everyByte),
      stdoutAs: StdoutAs.bytes,
      taps: ExecTaps.none,
    );
    final streamed = running.stdout.fold<List<int>>(
      [],
      (all, chunk) => all..addAll(chunk),
    );
    final r = startedResult(await soon(running.result, 'cat did not end'));
    expect(r.exitCode, 0);
    expect(r.stdout, everyByte);
    expect(await streamed, everyByte, reason: 'the stream is the result');
  });

  test('read as text, the same bytes are decoded, which loses them', () async {
    final r = startedResult(
      await soon(
        exec()
            .start(
              ['cat'],
              input: ByteInput(everyByte),
              stdoutAs: StdoutAs.text,
              taps: ExecTaps.none,
            )
            .result,
        'cat did not end',
      ),
    );
    expect(r.stdout, contains('�'));
  });

  test('megabytes in and out, written while they are read', () async {
    // More than any pipe holds: feeding stdin before reading stdout would
    // wait on cat, and cat on us.
    final big = Uint8List.fromList(
      List.generate(3 << 20, (i) => (i * 7919 + (i >> 11)) & 0xFF),
    );
    final r = startedResult(
      await soon(
        exec()
            .start(
              ['cat'],
              input: ByteInput(big),
              stdoutAs: StdoutAs.bytes,
              taps: ExecTaps.none,
            )
            .result,
        'cat did not end',
      ),
    );
    expect(r.stdout.length, big.length);
    expect(sha256.convert(r.stdout), sha256.convert(big));
  });

  test('the bytes sent are the ones given when the run was asked for, though '
      'the caller changes them while the gate decides', () async {
    final given = Uint8List.fromList([1, 2, 3]);
    final running = exec(
      consent: (_) async {
        given[0] = 9;
        return true;
      },
    ).start(
      ['cat'],
      input: ByteInput(given),
      stdoutAs: StdoutAs.bytes,
      taps: ExecTaps.none,
    );
    final r = startedResult(await soon(running.result, 'cat did not end'));
    expect(r.stdout, [1, 2, 3]);
  });

  test('stderr is text in a run whose stdout is bytes', () async {
    final r = startedResult(
      await soon(
        exec()
            .start(
              ['/bin/sh', '-c', r"printf '\377'; printf 'warn\n' >&2"],
              stdoutAs: StdoutAs.bytes,
              taps: ExecTaps.none,
            )
            .result,
        'sh did not end',
      ),
    );
    expect(r.stdout, [0xFF]);
    expect(r.stderr, 'warn\n');
  });

  group('past maxOutputBytes', () {
    // "é" is two bytes, C3 A9: a limit of 3 falls inside the second one.
    const twoEs = r"printf '\303\251\303\251'; sleep 30";

    Future<ExecResult<O>> limited<O extends Object>(StdoutAs<O> as) async {
      final running = exec().start(
        ['/bin/sh', '-c', twoEs],
        stdoutAs: as,
        maxOutputBytes: 3,
        taps: ExecTaps.none,
      );
      return startedResult(await soon(running.result, 'it was not killed'));
    }

    test('bytes are cut at exactly the limit, and the run is killed', () async {
      final r = await limited(StdoutAs.bytes);
      expect(r.stdout, [0xC3, 0xA9, 0xC3]);
      expect(
        r.whyKilled,
        isA<KilledForOutput>()
            .having((k) => k.channel, 'channel', OutputChannel.stdout)
            .having((k) => k.limit, 'limit', 3),
      );
    });

    test('text is cut back to where a character ends', () async {
      final r = await limited(StdoutAs.text);
      expect(r.stdout, 'é');
      expect(r.whyKilled, isA<KilledForOutput>());
    });
  });

  group('quiet', () {
    const quiet = Duration(milliseconds: 600);

    test('a byte run that prints, then goes silent, is killed', () async {
      final running = exec().start(
        ['/bin/sh', '-c', r"printf '\377'; sleep 30"],
        quiet: quiet,
        stdoutAs: StdoutAs.bytes,
        taps: ExecTaps.none,
      );
      // A quiet timer starts only once something is printed: a byte chunk
      // is output as text is.
      (await soon(
        timers.next(ExecTimer.quiet),
        'the bytes were not heard as output',
      )).fire();
      final r = startedResult(await soon(running.result, 'not killed'));
      expect(r.silentFor, quiet);
      expect(r.stdout, [0xFF]);
    });

    test('each byte chunk restarts the silence', () async {
      final fifo = '${tree.path}/gate';
      Process.runSync('mkfifo', [fifo]);
      final running = exec().start(
        [
          '/bin/sh',
          '-c',
          r"""printf '\377'; read x < "$1"; printf '\376'""",
          'sh',
          fifo,
        ],
        quiet: quiet,
        stdoutAs: StdoutAs.bytes,
        taps: ExecTaps.none,
      );
      final afterFirst = await soon(
        timers.next(ExecTimer.quiet),
        'the first chunk was not heard',
      );
      final writer = await Process.start('/bin/sh', [
        '-c',
        r'echo go > "$1"',
        'sh',
        fifo,
      ]);
      addTearDown(writer.kill);
      await soon(
        timers.next(ExecTimer.quiet),
        'the second chunk was not heard',
      );
      // The wait the first chunk started is over, and the command was not
      // silent.
      afterFirst.fire();
      final r = startedResult(await soon(running.result, 'did not end'));
      expect(r.silentFor, isNull);
      expect(r.exitCode, 0);
      expect(r.stdout, [0xFF, 0xFE]);
    });
  });
}
