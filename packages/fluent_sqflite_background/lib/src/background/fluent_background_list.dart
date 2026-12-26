// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// ignore_for_file: public_member_api_docs (internal: not exported)

import 'dart:convert';
import 'dart:math' as math;

// ignore: implementation_imports (one library in two packages)
import 'package:fluent_sqflite/src/internal.dart' show FluentClock, FluentLifecycleHooks, FluentLog, FluentSyncSkip, TableHelper;
import 'package:path/path.dart' show join;
import 'package:sqflite/sqflite.dart';

import 'fluent_background_reports.dart';
import 'fluent_background_waker.dart';

/// One sync ([function] empty) or function in the list, as stored.
class BackgroundEntry {
  BackgroundEntry(this._row);

  final Map<String, Object?> _row;

  int? _int(String c) => _row[c] as int?;
  static DateTime? _time(int? ms) => ms == null ? null : DateTime.fromMillisecondsSinceEpoch(ms);

  String get space => _row['space']! as String;
  String get function => _row['name']! as String;
  bool get isSync => function.isEmpty;

  /// The raw callback handle; `null` for the app's sync scheduled without one (its setup is given to `handleTasks`).
  int? get handle => _int('handle');

  /// Its function was found before: it is annotated, so looking it up is safe.
  bool get found => _int('checked')! < 0;

  /// How often in a row the isolate ended while its function was looked up. Looking up one that is not annotated ends the
  /// isolate with an error nobody can catch, so each first look is written down before it is made. The system may end the
  /// process at that moment too, so one time proves nothing.
  int get lostLookUps => math.max(0, _int('checked')!);

  static const int maxLostLookUps = 3;
  bool get broken => lostLookUps >= maxLostLookUps;
  Duration get every => Duration(milliseconds: _int('every')!);
  FluentWake get wake => FluentWake.values.byName(_row['wake']! as String);
  bool get untilDone => _int('until_done') == 1;
  int get unfinished => _int('unfinished')!;
  int? get lastStart => _int('last_start');
  int? get lastEnd => _int('last_end');
  int? get lastSuccess => _int('last_success');
  FluentBackgroundOutcome? get outcome => switch (_row['outcome']) {
    final String s => FluentBackgroundOutcome.values.byName(s),
    _ => null,
  };

  /// It ended badly the last time: it gets a short try first.
  bool get failedLast => unfinished > 0 || outcome == FluentBackgroundOutcome.failed || outcome == FluentBackgroundOutcome.stopped;

  /// Its last start has no end: it took the process down (or the system ended the process under it).
  bool get died => unfinished > 0 && (lastEnd == null || lastEnd! < (lastStart ?? 0));

  /// An entry that did not end twice in a row or more (it kills the process, or a function was stopped each time) rests:
  /// 30 min, doubling, at most a day.
  int? get pausedUntil {
    if (unfinished < 2) return null;
    return (lastStart ?? 0) + math.min(const Duration(minutes: 30).inMilliseconds * (1 << math.min(unfinished - 2, 10)), const Duration(days: 1).inMilliseconds);
  }

  /// Whether [every] has passed since the last success. The system starts tasks a little early or late: a tenth of the
  /// period (at most 5 min) early counts as passed.
  bool isDue(int now) {
    final int? last = lastSuccess;
    if (last == null || last > now || outcome == FluentBackgroundOutcome.failed || outcome == FluentBackgroundOutcome.stopped) return true;
    return now - last >= every.inMilliseconds - math.min(every.inMilliseconds ~/ 10, const Duration(minutes: 5).inMilliseconds);
  }

  FluentBackgroundStatus get status => FluentBackgroundStatus(
    function: isSync ? null : function,
    every: every,
    wake: wake,
    lastStartedAt: _time(lastStart),
    lastEndedAt: _time(lastEnd),
    lastSuccessAt: _time(lastSuccess),
    lastOutcome: outcome,
    sent: _int('sent')!,
    received: _int('received')!,
    skipped: switch (_row['skipped']) {
      final String s => FluentSyncSkip.values.byName(s),
      _ => null,
    },
    unfinished: unfinished,
    pausedUntil: _time(pausedUntil),
    broken: broken,
  );
}

/// The list of background syncs and functions of the app and its packages, in a small file of its own next to the
/// databases (`fluent_background.db`): written by the app at its start, read by the background isolate. Every call opens
/// and closes the file: the calls are few, and no connection is left when the system kills the process.
class BackgroundList {
  const BackgroundList();

  static const String fileName = 'fluent_background.db';

  /// The setting `'1'` while the last run left only changes for an unmetered network.
  static const String heldKey = 'held';
  static const int _keptWakeUps = 20;

  static Future<String> path() async => join(await getDatabasesPath(), fileName);

  /// One call after another in this isolate.
  static Future<void> _tail = Future<void>.value();

  Future<R> _run<R>(Future<R> Function(Database db) f) {
    final Future<R> next = _tail.then((_) async {
      try {
        return await _open(f);
      } catch (e) {
        if (!TableHelper.isCorrupt(e)) rethrow;
        // Only times and names: a new one is filled as the app starts.
        await databaseFactory.deleteDatabase(await path());
        return await _open(f);
      }
    });
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  Future<R> _open<R>(Future<R> Function(Database db) f) async {
    final Database db = await FluentLifecycleHooks.openConnection(await path(), busyKey: 'fluent_background', busyTimeout: const Duration(seconds: 5), apart: true);
    try {
      // The app reads the list while the background isolate writes it. With a rollback journal that read waits inside
      // SQLite, on Android on the one thread the writer needs for its commit: both stand still until the read fails.
      await db.rawQuery('PRAGMA journal_mode = WAL');
      if (Sqflite.firstIntValue(await db.rawQuery('PRAGMA user_version')) != 1) {
        await db.transaction((txn) async {
          await txn.execute(
            'CREATE TABLE IF NOT EXISTS entries (space TEXT NOT NULL, name TEXT NOT NULL, handle INTEGER, checked INTEGER NOT NULL DEFAULT 0, '
            'every INTEGER NOT NULL, wake TEXT NOT NULL, until_done INTEGER NOT NULL DEFAULT 0, last_start INTEGER, last_end INTEGER, last_success INTEGER, '
            'outcome TEXT, sent INTEGER NOT NULL DEFAULT 0, received INTEGER NOT NULL DEFAULT 0, skipped TEXT, unfinished INTEGER NOT NULL DEFAULT 0, '
            'PRIMARY KEY (space, name))',
          );
          await txn.execute('CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)');
          await txn.execute('CREATE TABLE IF NOT EXISTS wake_ups (id INTEGER PRIMARY KEY AUTOINCREMENT, started_at INTEGER NOT NULL, ended_at INTEGER NOT NULL, items TEXT NOT NULL)');
          await txn.execute('PRAGMA user_version = 1');
        });
      }
      return await f(db);
    } finally {
      await db.close();
    }
  }

  Future<List<BackgroundEntry>> entries() => _run((db) async => [for (final Map<String, Object?> r in await db.query('entries', orderBy: 'space, name')) BackgroundEntry(r)]);

  /// Adds or changes an entry; what it did so far stays. A `null` [handle] keeps the stored one.
  Future<void> put({required String space, String function = '', int? handle, required Duration every, FluentWake wake = FluentWake.always, bool untilDone = false}) => _run((db) => db.transaction((txn) async {
    final Map<String, Object?>? old = (await txn.query('entries', where: 'space = ? AND name = ?', whereArgs: [space, function])).firstOrNull;
    final Map<String, Object?> now = {'handle': handle ?? old?['handle'], 'every': every.inMilliseconds, 'wake': wake.name, 'until_done': untilDone ? 1 : 0};
    if (old == null) {
      await txn.insert('entries', {'space': space, 'name': function, ...now});
    } else if (now.entries.any((e) => old[e.key] != e.value)) {
      await txn.update('entries', {...now, if (now['handle'] != old['handle']) 'checked': 0}, where: 'space = ? AND name = ?', whereArgs: [space, function]);
    }
  }));

  /// Removes one entry of [space] ([function]), all of them (`null`), or with a `null` [space] every entry.
  Future<void> remove(String? space, {String? function}) => _run((db) => db.delete(
    'entries',
    where: space == null ? null : (function == null ? 'space = ?' : 'space = ? AND name = ?'),
    whereArgs: space == null ? null : [space, ?function],
  ));

  /// Written before the function of [e] is looked up the first time ([BackgroundEntry.lostLookUps]).
  Future<void> lookingUp(BackgroundEntry e) => _set(e, {'checked': e.lostLookUps + 1});

  /// The look-up came back: [found] or not (the app was updated and has not started since).
  Future<void> lookedUp(BackgroundEntry e, {required bool found}) => _set(e, {'checked': found ? -1 : 0});

  Future<void> _set(BackgroundEntry e, Map<String, Object?> values) => _run((db) => db.update('entries', values, where: 'space = ? AND name = ?', whereArgs: [e.space, e.function]));

  /// Written before the work starts: an entry that takes the process down is known afterwards.
  Future<void> started(BackgroundEntry e) =>
      _run((db) => db.rawUpdate('UPDATE entries SET last_start = ?, unfinished = unfinished + 1 WHERE space = ? AND name = ?', [FluentClock.millis, e.space, e.function]));

  Future<void> ended(BackgroundEntry e, FluentBackgroundOutcome outcome, {int sent = 0, int received = 0, FluentSyncSkip? skipped}) => _set(e, {
    'last_end': FluentClock.millis,
    if (outcome == FluentBackgroundOutcome.done) 'last_success': FluentClock.millis,
    'outcome': outcome.name,
    'sent': sent,
    'received': received,
    'skipped': skipped?.name,
    // A function that has to be stopped each time takes the whole run from the others: it rests too.
    if (e.isSync || outcome != FluentBackgroundOutcome.stopped) 'unfinished': 0,
  });

  Future<String?> setting(String key) => _run((db) async => (await db.query('settings', where: 'key = ?', whereArgs: [key])).firstOrNull?['value'] as String?);

  Future<void> set(String key, String value) => _run((db) => db.insert('settings', {'key': key, 'value': value}, conflictAlgorithm: ConflictAlgorithm.replace));

  Future<FluentWakeRules> rules() async {
    final String? text = await setting('rules');
    if (text == null) return const FluentWakeRules();
    final Map<String, Object?> m = jsonDecode(text) as Map<String, Object?>;
    return FluentWakeRules(requiresNetwork: m['network']! as bool, unmeteredOnly: m['unmetered']! as bool, requiresBatteryNotLow: m['battery']! as bool);
  }

  Future<void> setRules(FluentWakeRules r) => set('rules', jsonEncode({'network': r.requiresNetwork, 'unmetered': r.unmeteredOnly, 'battery': r.requiresBatteryNotLow}));

  Future<void> addWakeUp(FluentWakeUp w) => _run((db) => db.transaction((txn) async {
    await txn.insert('wake_ups', {
      'started_at': w.startedAt.millisecondsSinceEpoch,
      'ended_at': w.endedAt.millisecondsSinceEpoch,
      'items': jsonEncode([for (final FluentWakeUpItem i in w.items) [i.space, i.function, i.took.inMilliseconds, i.outcome.name]]),
    });
    await txn.rawDelete('DELETE FROM wake_ups WHERE id NOT IN (SELECT id FROM wake_ups ORDER BY id DESC LIMIT $_keptWakeUps)');
  }));

  /// The last wake-ups, newest first.
  Future<List<FluentWakeUp>> wakeUps() => _run((db) async => [
    for (final Map<String, Object?> r in await db.query('wake_ups', orderBy: 'id DESC'))
      FluentWakeUp(
        startedAt: DateTime.fromMillisecondsSinceEpoch(r['started_at']! as int),
        endedAt: DateTime.fromMillisecondsSinceEpoch(r['ended_at']! as int),
        items: [
          for (final Object? i in jsonDecode(r['items']! as String) as List<Object?>)
            if (i case [final String space, final String? function, final int ms, final String outcome])
              FluentWakeUpItem(space: space, function: function, took: Duration(milliseconds: ms), outcome: FluentBackgroundOutcome.values.byName(outcome)),
        ],
      ),
  ]);

  /// [f], or [fallback] when the list cannot be read or written now (a full disk; iOS before the first unlock): the list
  /// only holds times and names, so work never fails because of it.
  static Future<R> or<R>(R fallback, Future<R> Function() f) async {
    try {
      return await f();
    } catch (e) {
      FluentLog.info('The list of background syncs could not be used: ${FluentLog.redactError(e)}', tag: 'background:list');
      return fallback;
    }
  }
}
