// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_sync_engine.dart';

// Owns the answer to one question: is the process that wrote a claim (or leased an entry) surely gone?

/// What the platform tells about processes. Replaced in tests ([FluentSyncProcess.testPlatform]).
@internal
abstract interface class FluentProcessPlatform {
  /// The mark of this process, the same in all its isolates; `null` where the platform does not tell enough.
  String? get own;

  /// Whether the process of [mark] (not [own]) is surely gone, for a claim in the database file [path].
  bool isGone(String mark, String path);
}

/// The process part of a claim's owner. A claim and the leases of entries name the process that took them
/// (`<owner>@<mark>`), so the next executor need not wait for the claim of a killed app or worker to run out.
///
/// The answer is "gone" only when that is certain; an unknown mark, another platform, an error or another isolate of the
/// same process (it may still send) mean "wait until the claim runs out": two syncs at a time are worse than a minute.
@internal
// ignore: avoid_classes_with_only_static_members
abstract final class FluentSyncProcess {
  /// The platform's answers; tests put their own here.
  @visibleForTesting
  static FluentProcessPlatform? testPlatform;

  static final FluentProcessPlatform? _real = Platform.isAndroid ? FluentAndroidProcesses() : (Platform.isIOS ? FluentIosProcesses() : null);

  static FluentProcessPlatform? get _platform => testPlatform ?? _real;

  /// [owner] with the mark of this process, or as it is where the platform gives none.
  static String sign(String owner) {
    final String? mark = _platform?.own;
    return mark == null ? owner : '$owner@$mark';
  }

  /// Whether the process that wrote [owner] into the database file [path] is surely gone.
  static bool isGone(String? owner, String path) {
    final int at = owner?.lastIndexOf('@') ?? -1;
    final FluentProcessPlatform? platform = _platform;
    if (at < 0 || platform == null) return false;
    final String mark = owner!.substring(at + 1);
    final String? own = platform.own;
    return own != null && mark != own && platform.isGone(mark, path);
  }
}

/// Android: `/proc/<pid>/stat` of a process of the same user. Mark: `a<uid>.<pid>.<start>`, the start in clock ticks since
/// the boot, so a number used again (also after a reboot) is another mark.
///
/// Measured on Android 8.0 and 16: a process of the app is readable, one of another user looks like none (`hidepid`), so
/// "no such file" means that no process of this user has the number. A process that is ending (state `Z`) still counts.
@internal
final class FluentAndroidProcesses implements FluentProcessPlatform {
  /// Reads files with [read] (tests replace it).
  FluentAndroidProcesses({String Function(String path)? read}) : _read = read ?? ((String path) => File(path).readAsStringSync());

  final String Function(String path) _read;

  static final RegExp _uid = RegExp(r'^Uid:\s+(\d+)', multiLine: true);
  static final RegExp _mark = RegExp(r'^a(\d+)\.(\d+)\.(\d+)$');

  @override
  late final String? own = _ownMark();

  String? _ownMark() {
    try {
      final String stat = _read('/proc/self/stat');
      final String? uid = _uid.firstMatch(_read('/proc/self/status'))?.group(1);
      final int? number = int.tryParse(stat.split(' ').first);
      final String? start = _startOf(stat);
      return uid == null || number == null || start == null ? null : 'a$uid.$number.$start';
    } catch (_) {
      return null; // claims run out by time, as without a mark
    }
  }

  /// The start time in the text of a `stat` file: field 22, counted behind the name (which may hold spaces and brackets).
  static String? _startOf(String stat) {
    final List<String> fields = stat.substring(stat.lastIndexOf(')') + 1).trim().split(' ');
    final String? start = stat.contains(')') && fields.length > 19 ? fields[19] : null;
    return start != null && int.tryParse(start) != null ? start : null;
  }

  @override
  bool isGone(String mark, String path) {
    final RegExpMatch? m = _mark.firstMatch(mark);
    final RegExpMatch? me = _mark.firstMatch(own ?? '');
    // Another user's process cannot be seen (a file two apps share): unknown.
    if (m == null || me == null || m[1] != me[1]) return false;
    try {
      final String? start = _startOf(_read('/proc/${m[2]}/stat'));
      return start != null && start != m[3];
    } on FileSystemException catch (e) {
      final int? code = e.osError?.errorCode;
      return code == 2 || code == 3; // ENOENT, ESRCH (it ended while the file was read)
    } catch (_) {
      return false;
    }
  }
}

/// iOS: an app has one process, and only that process opens the files of the app's own container, so a claim there with
/// another mark is of a process that ended. Elsewhere (an app group shared with an extension) it is unknown: the system
/// does not tell an app about other processes. Mark: `i<pid>.<start>`, the start in microseconds.
@internal
final class FluentIosProcesses implements FluentProcessPlatform {
  /// Asks [startOf] for the start of this process (tests replace it).
  FluentIosProcesses({String? Function()? startOf}) : _startOf = startOf ?? _ownStart;

  final String? Function() _startOf;

  static final RegExp _mark = RegExp(r'^i\d+\.\d+$');

  @override
  late final String? own = switch (_startOf()) {
    final String start => 'i$pid.$start',
    null => null,
  };

  @override
  bool isGone(String mark, String path) => own != null && _mark.hasMatch(mark) && path.contains('/Containers/Data/Application/');

  /// `sysctl(KERN_PROC_PID)` of this process: `kinfo_proc` begins with the start time (seconds, microseconds).
  static String? _ownStart() {
    try {
      final DynamicLibrary lib = DynamicLibrary.process();
      final Pointer<Void> Function(int, int) calloc = lib.lookupFunction<Pointer<Void> Function(Size, Size), Pointer<Void> Function(int, int)>('calloc');
      final void Function(Pointer<Void>) free = lib.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('free');
      final int Function(Pointer<Int32>, int, Pointer<Void>, Pointer<Uint64>, Pointer<Void>, int) sysctl = lib
          .lookupFunction<Int32 Function(Pointer<Int32>, Uint32, Pointer<Void>, Pointer<Uint64>, Pointer<Void>, Size), int Function(Pointer<Int32>, int, Pointer<Void>, Pointer<Uint64>, Pointer<Void>, int)>('sysctl');
      const int room = 1024; // kinfo_proc has 648 bytes
      final Pointer<Void> memory = calloc(1, room + 32);
      if (memory == nullptr) return null;
      try {
        final Pointer<Int32> name = Pointer<Int32>.fromAddress(memory.address + room);
        final Pointer<Uint64> length = Pointer<Uint64>.fromAddress(memory.address + room + 16);
        name[0] = 1; // CTL_KERN
        name[1] = 14; // KERN_PROC
        name[2] = 1; // KERN_PROC_PID
        name[3] = pid;
        length.value = room;
        if (sysctl(name, 4, memory, length, nullptr, 0) != 0 || length.value < 16) return null;
        final int seconds = memory.cast<Int64>().value;
        return seconds <= 0 ? null : '${seconds * 1000000 + Pointer<Int32>.fromAddress(memory.address + 8).value}';
      } finally {
        free(memory);
      }
    } catch (_) {
      return null; // claims run out by time, as without a mark
    }
  }
}
