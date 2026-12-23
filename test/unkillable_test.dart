/// A kill that cannot finish says so. These need a process in the command's
/// group that this user may not signal: test/support/unkillable.c, installed
/// setuid root, at the path in IS_EXECUTOR_UNKILLABLE. The CI job
/// `unkillable` builds it and runs this file; elsewhere it is skipped.
@TestOn('linux')
library;

import 'dart:convert';
import 'dart:io';

import 'package:is_executor/is_executor.dart';
import 'package:test/test.dart';

import 'support/run_reporting_lines.dart';

void main() {
  final helper = Platform.environment['IS_EXECUTOR_UNKILLABLE'];
  // /proc mounted so another user's process can be listed but not read: the
  // command parent sees one is there and cannot count it.
  final procHidesOthers = File('/proc/mounts').readAsLinesSync().any((l) {
    final f = l.split(' ');
    return f.length > 3 &&
        f[1] == '/proc' &&
        f[3].split(',').any((o) => o == 'hidepid=1' || o == 'hidepid=noaccess');
  });

  late Directory tree;
  setUp(() => tree = Directory.systemTemp.createTempSync('exec_unkill_'));
  tearDown(() => tree.deleteSync(recursive: true));

  /// Runs the helper under a shell, so the group holds one process the kill
  /// ends (the shell) and one it cannot (the helper); kills it once the
  /// helper has become root.
  Future<ExecResult<String>> killWithUnkillableInGroup() async {
    final running = Executor(root: tree, consent: (_) async => true).start(
      ['/bin/sh', '-c', '"\$0" 3; :', helper!],
      stdoutAs: StdoutAs.text,
      taps: ExecTaps.none,
    );
    final said = await running.stdout
        .transform(const LineSplitter())
        .first
        .timeout(const Duration(seconds: 10));
    expect(said, 'unkillable');
    await running.kill();
    return startedResult(await running.result);
  }

  test(
    'a kill that leaves a process it may not signal answers incomplete, '
    'and the leftovers count it',
    () async {
      final r = await killWithUnkillableInGroup();
      expect(r.whyKilled, isA<KilledOnRequest>());
      expect(
        r.cleanup,
        isA<Incomplete>().having((c) => c.stillRunning, 'stillRunning', 1),
      );
      expect(r.leftovers?.inGroup, 1);
    },
    skip: helper == null
        ? 'IS_EXECUTOR_UNKILLABLE is not set'
        : procHidesOthers
        ? "/proc hides other users' processes here"
        : false,
  );

  test(
    "a kill whose census cannot read another user's process answers unknown",
    () async {
      final r = await killWithUnkillableInGroup();
      expect(r.whyKilled, isA<KilledOnRequest>());
      expect(r.cleanup, isA<CleanupUnknown>());
      expect(r.leftovers, isNull);
    },
    skip: helper == null
        ? 'IS_EXECUTOR_UNKILLABLE is not set'
        : !procHidesOthers
        ? "/proc is not mounted hidepid=1 here"
        : false,
  );
}
