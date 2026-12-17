/// What is left of a command's processes once a run is over, for tests that
/// check a kill reached everything the command started.
///
/// On Linux both read `/proc`, so the suite needs no `ps` or `kill`, which
/// slim container images leave out. On macOS, which has no `/proc`, they ask
/// `ps` and `kill`.
library;

import 'dart:convert';
import 'dart:io';

/// The live members of the process [groups]: a zombie is dead, only not yet
/// reaped. Each as its group, state and name; never its arguments, which can
/// carry secrets.
List<String> liveIn(Set<int> groups) => [
  for (final (:group, :state, :name) in _everyProcess())
    if (groups.contains(group) && state != 'Z') '$group $state $name',
];

/// Whether [pid] is still a process, a zombie included, as `kill -0` says.
bool alive(int pid) => Platform.isLinux
    ? File('/proc/$pid/stat').existsSync()
    : Process.runSync('kill', ['-0', '$pid']).exitCode == 0;

Iterable<({int group, String state, String name})> _everyProcess() =>
    Platform.isLinux ? _fromProc() : _fromPs();

Iterable<({int group, String state, String name})> _fromProc() sync* {
  for (final entry in Directory('/proc').listSync()) {
    final name = entry.path.substring(entry.path.lastIndexOf('/') + 1);
    if (int.tryParse(name) == null) continue;
    final String stat;
    try {
      stat = File('${entry.path}/stat').readAsStringSync();
    } on FileSystemException {
      continue; // it exited after the listing
    }
    // "pid (name) state ppid pgrp ...": the name may hold spaces and
    // parentheses, so the fields are counted from its last ')'.
    final close = stat.lastIndexOf(')');
    final open = stat.indexOf('(');
    final fields = stat.substring(close + 2).split(' ');
    yield (
      group: int.parse(fields[2]),
      state: fields[0],
      name: stat.substring(open + 1, close),
    );
  }
}

Iterable<({int group, String state, String name})> _fromPs() sync* {
  for (final line in const LineSplitter().convert(
    Process.runSync('ps', ['-A', '-o', 'pgid=,stat=,comm=']).stdout
        as String, // cast-ok: runSync decodes stdout to a String
  )) {
    if (line.trim().split(RegExp(r'\s+')) case [
      final g,
      final stat,
      ...final name,
    ]) {
      if (int.tryParse(g) case final group?) {
        yield (group: group, state: stat[0], name: name.join(' '));
      }
    }
  }
}
