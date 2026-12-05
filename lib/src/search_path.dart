import 'dart:io';

/// The folders a program named without a `/` is looked for in, in order:
/// the PATH a command gets. Every folder is absolute, so a search never
/// reads the folder the command runs in, where a file planted under the
/// name a person approved would run in place of the program they meant.
final class SearchPath {
  const SearchPath._(this.folders);

  /// Each absolute, with no `:` (which PATH cannot carry inside an entry)
  /// and no NUL.
  final List<String> folders;

  /// [folders] in order, or null when one is empty, relative, or holds a
  /// `:` or a NUL.
  static SearchPath? of(List<String> folders) => folders.every(_absoluteEntry)
      ? SearchPath._(List.unmodifiable(folders))
      : null;

  /// The absolute entries of [path], PATH's own text, in order. An empty
  /// entry, which POSIX reads as the current folder, and a relative one are
  /// dropped.
  static SearchPath absoluteEntriesOf(String path) =>
      SearchPath._(List.unmodifiable(path.split(':').where(_absoluteEntry)));

  /// This process's PATH (`/usr/bin:/bin` when it has none), led by the
  /// folder of the Dart binary running it when it is one, so a command runs
  /// the same SDK as this process rather than Flutter's `dart` wrapper
  /// script, which writes into Flutter's cache on every call.
  static SearchPath ofThisProcess() {
    final exe = File(Platform.resolvedExecutable);
    // wire-ok: the executable's file name as the OS reports it
    final viaDart = exe.uri.pathSegments.last == 'dart';
    final own = absoluteEntriesOf(
      Platform.environment['PATH'] ?? '/usr/bin:/bin',
    );
    return SearchPath._(
      List.unmodifiable([
        if (viaDart && _absoluteEntry(exe.parent.path)) exe.parent.path,
        ...own.folders,
      ]),
    );
  }

  static bool _absoluteEntry(String folder) =>
      folder.startsWith('/') &&
      !folder.contains(':') &&
      !folder.contains('\x00');

  /// As PATH's text, for the command's environment.
  String get asVariable => folders.join(':');

  @override
  String toString() => asVariable;
}
