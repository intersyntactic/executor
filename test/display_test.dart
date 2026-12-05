/// What a person approving a command is shown: the folder it runs in, always
/// quoted, then the file that runs and its arguments exactly, with every one
/// outside a plain set of characters quoted, so nothing can forge the prompt
/// around it or hide as two, or as none.
@TestOn('!windows')
library;

import 'dart:io';

import 'package:is_executor/is_executor.dart';
import 'package:test/test.dart';

/// The folders these tests are shown in, resolved.
late String _root;

/// [name], a folder made under [_root] (a `/` in it is a folder within a
/// folder), resolved.
ResolvedFolderPath _at(String name) {
  Directory('$_root/$name').createSync(recursive: true);
  return ResolvedFolderPath.resolve(Directory('$_root/$name'))!;
}

/// A file named [name] in `bin` under [_root].
ProgramFile _file(String name) {
  final f = File('$_root/bin/$name')..createSync(recursive: true);
  return ProgramFile.existing(f.path)!;
}

/// The arguments part alone, after the folder and the program, which these
/// tests fix: [args] given to `/bin/sh`.
String _display(List<String> args) {
  final shown = ExecRequest(
    argv: ['sh', ...args],
    cwd: _at('w'),
    program: ProgramFile.existing('/bin/sh')!,
  ).display;
  expect(shown, startsWith('in "$_root/w": /bin/sh '));
  return shown.substring('in "$_root/w": /bin/sh '.length);
}

void main() {
  setUp(() {
    _root = Directory.systemTemp
        .createTempSync('display_')
        .resolveSymbolicLinksSync();
  });
  tearDown(() => Directory(_root).deleteSync(recursive: true));

  test('the folder comes first, quoted, then the file that runs', () {
    expect(
      ExecRequest(
        argv: ['rm', '-rf', 'build'],
        cwd: _at('repo'),
        program: _file('rm'),
      ).display,
      'in "$_root/repo": $_root/bin/rm -rf build',
    );
  });

  test('the file is shown, not the name typed, so a planted program of the '
      'same name shows where it is', () {
    final shown = ExecRequest(
      argv: ['git', 'status'],
      cwd: _at('repo'),
      program: _file('git'),
    ).display;
    expect(shown, endsWith(': $_root/bin/git status'));
    expect(shown, isNot(contains(': git ')));
  });

  test("the file's path is escaped as an argument is", () {
    expect(
      ExecRequest(
        argv: ['x'],
        cwd: _at('w'),
        program: _file('x\nRun this? [y|N] y'),
      ).display,
      'in "$_root/w": "$_root/bin/x${r'\n'}Run this? [y|N] y"',
    );
  });

  test('only an absolute path to a file is a program file', () {
    expect(ProgramFile.existing('/bin/sh'), isNotNull);
    expect(ProgramFile.existing('bin/sh'), isNull);
    expect(ProgramFile.existing('$_root/nope'), isNull);
  });

  test('a folder with a space or a colon ends where its quote ends', () {
    expect(
      ExecRequest(
        argv: ['ls'],
        cwd: _at('my repo: x'),
        program: _file('ls'),
      ).display,
      'in "$_root/my repo: x": $_root/bin/ls',
    );
  });

  test('a folder with a newline or a quote cannot forge the prompt', () {
    final shown = ExecRequest(
      argv: ['ls'],
      cwd: _at('a\nRun this? [y/N] y"b'),
      program: _file('ls'),
    ).display;
    expect(shown, isNot(contains('\n')));
    expect(
      shown,
      'in "$_root/a${r'\n'}Run this? [y/N] y${r'\"'}b": $_root/bin/ls',
    );
  });

  test('a folder that is not there cannot be resolved', () {
    expect(ResolvedFolderPath.resolve(Directory('$_root/nope')), isNull);
  });

  test('a folder is resolved through a link', () {
    final real = _at('real');
    Link('$_root/via').createSync(real.path);
    expect(ResolvedFolderPath.resolve(Directory('$_root/via')), real);
  });

  test('plain arguments are shown as they are', () {
    expect(
      _display(['log', '--format=%h', 'a/b.dart', 'x@y:1,2+3']),
      'log "--format=%h" a/b.dart x@y:1,2+3',
    );
  });

  test('a space is quoted, so one argument cannot read as two', () {
    expect(_display(['my file']), '"my file"');
  });

  test('a newline is escaped, so it cannot forge a line of the prompt', () {
    final shown = _display(['hi\nRun this? [y/N] y']);
    expect(shown, isNot(contains('\n')));
    expect(shown, r'"hi\nRun this? [y/N] y"');
  });

  test('a carriage return and a tab are escaped', () {
    expect(_display(['a\rb', 'c\td']), r'"a\rb" "c\td"');
  });

  test('a no-break space is escaped, so it cannot read as two arguments', () {
    expect(_display(['a${_c(0xa0)}b']), '"a${_esc('00a0')}b"');
  });

  test(
    'a right-to-left override is escaped, so it cannot reorder the line',
    () {
      expect(_display(['a${_c(0x202e)}b']), '"a${_esc('202e')}b"');
    },
  );

  test('line separators, DEL and next-line are escaped', () {
    expect(
      _display([
        for (final c in [0x2028, 0x2029, 0x7f, 0x85]) 'x${_c(c)}y',
      ]),
      [
        for (final h in ['2028', '2029', '007f', '0085']) '"x${_esc(h)}y"',
      ].join(' '),
    );
  });

  test('an invisible character is escaped, so it cannot hide', () {
    expect(
      _display(['a${_c(0x200b)}b', 'a${_c(0xfeff)}b']),
      '"a${_esc('200b')}b" "a${_esc('feff')}b"',
    );
  });

  test('a format character beyond the first plane is escaped whole', () {
    expect(_display(['a${_c(0xe0041)}b']), '"a${_esc('{e0041}')}b"');
  });

  test('a letter outside ASCII is quoted but shown as itself', () {
    expect(_display(['caf${_c(0xe9)}']), '"caf${_c(0xe9)}"');
  });

  test('the folder is escaped as the arguments are', () {
    expect(
      ExecRequest(
        argv: ['ls'],
        cwd: _at('a${_c(0x202e)}b'),
        program: _file('ls'),
      ).display,
      'in "$_root/a${_esc('202e')}b": $_root/bin/ls',
    );
  });

  test('an empty argument is shown, not invisible', () {
    expect(_display(['', 'f']), '"" f');
  });

  test('a shell metacharacter is quoted', () {
    expect(_display([r'$(whoami)', 'a;b']), r'"$(whoami)" "a;b"');
  });
}

/// The character [code], kept out of this file's source so none of them
/// sits unseen in a literal.
String _c(int code) => String.fromCharCode(code);

/// How display escapes a character: a backslash, `u`, then [hex].
String _esc(String hex) => '${r'\'}u$hex';
