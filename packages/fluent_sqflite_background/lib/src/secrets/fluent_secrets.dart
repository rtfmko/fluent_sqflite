// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

// The public secrets API: FluentSecrets (the store of the isolate, opened once, lazily), FluentSecretStore (one
// account) and FluentSecretSession (the values of one run). Everything goes through one SecretStoreCore per isolate.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ignore: implementation_imports
import 'package:fluent_sqflite/src/internal.dart' show FluentArgumentException, FluentClock, FluentDbInternals, FluentClockTimer, FluentErrorCode, FluentException, FluentIssueKind, FluentLifecycleHooks, FluentLog, FluentQueryException, FluentSpace;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:sqflite/sqflite.dart';

import 'fluent_key_provider.dart';
import 'fluent_platform_keys.dart';
import 'fluent_secret_crypto.dart';
import 'fluent_secret_store_core.dart';
import 'fluent_secrets_state.dart';

part 'fluent_secret_store.dart';

/// Settings of the secrets store.
@immutable
final class FluentSecretsConfig {
  /// Settings; the defaults fit most apps.
  const FluentSecretsConfig({this.keepLostFor = const Duration(days: 30), this.maxValueBytes = 64 * 1024, this.watchInterval = defaultWatchInterval});

  /// How often [FluentSecretStore.watch] looks for changes of other isolates by default.
  static const Duration defaultWatchInterval = Duration(seconds: 1);

  /// How long the rows of a lost key stay in the file before the app deletes them (null: until `reset` /
  /// `deleteStore`). They cannot be read, but come back if the old key does.
  final Duration? keepLostFor;

  /// The largest value in bytes (UTF-8 for text and JSON); a larger one is refused (`secretsTooLarge`).
  final int maxValueBytes;

  /// How often a [FluentSecretStore.watch] with listeners checks for writes of other isolates (one `PRAGMA`);
  /// writes of this isolate are seen at once. Never in a background task.
  final Duration watchInterval;

  @override
  bool operator ==(Object other) =>
      other is FluentSecretsConfig && other.keepLostFor == keepLostFor && other.maxValueBytes == maxValueBytes && other.watchInterval == watchInterval;

  @override
  int get hashCode => Object.hash(keepLostFor, maxValueBytes, watchInterval);
}

/// A value as stored, with its times ([FluentSecretStore.readEntry]).
@immutable
final class FluentSecretEntry {
  /// An entry.
  const FluentSecretEntry(this.value, {required this.updatedAt, this.expiresAt});

  /// The value: a `String`, a JSON value (`Map`, `List`, `num`, `bool`) or `Uint8List`, as written.
  final Object? value;

  /// When it was written.
  final DateTime updatedAt;

  /// When it stops being read (null: never).
  final DateTime? expiresAt;
}

/// The secrets of the app (tokens, keys, server addresses), encrypted in `fluent_secrets.db` and shared with its
/// background tasks.
///
/// Open it in `main` ([open]: the app makes the key on the first start); a background task opens it itself through
/// `FluentBackgroundSync.handleTasks` and never makes a key. Every value belongs to an account ([account]; the static
/// calls use [main]). The store lives apart from the app's databases: `FluentDb.close` / `restart` never touch it;
/// deleting a FluentDb account removes its values (never [main]); [reset] and [deleteStore] clear the secrets of the app, or
/// those of one space.
///
/// ```dart
/// await FluentSecrets.open();
/// final FluentSecretStore me = FluentSecrets.account(user.id);
/// await me.writeAll({'token': access, 'refresh': refresh});
/// final FluentSecretSession s = await me.session();   // a sync run: read once
/// await me.signOut();                                  // values gone, a running refresh is dropped
/// ```
// ignore: avoid_classes_with_only_static_members (a namespace, like FluentDb)
abstract final class FluentSecrets {
  /// The name of the store file.
  static const String fileName = 'fluent_secrets.db';

  static FluentKeyProvider? _provider;
  static FluentSecretsConfig _config = const FluentSecretsConfig();
  static String? _directory;
  static bool _background = false;

  /// Whether [open] was called in this isolate: only then the app makes a key (a call before `open` must not make one
  /// with the default provider when `open` passes another).
  static bool _opened = false;
  static Future<SecretStoreCore>? _opening;
  static final StreamController<FluentSecretsState> _states = StreamController.broadcast();

  /// Writes of this isolate (account ids; `*`: all accounts), for [FluentSecretStore.watch].
  static final StreamController<String> _changes = StreamController.broadcast();

  /// Sign-outs of this isolate per account, and resets: a session started before one is no longer current.
  static final Map<String, int> _signOuts = {};
  static int _generation = 0;

  /// The refreshes running in this isolate (lease name → their end).
  static final Map<String, Future<void>> _refreshing = {};

  static int _watchers = 0;
  static FluentClockTimer? _watchTimer;

  /// Opens the store (in the app, in `main`: the first start makes the key). [keyProvider] defaults to
  /// [FluentKeyProvider.platform]; [directory] to the platform's place outside backups (needed on desktop). Calls made
  /// before [open] open the store with the defaults but never make a key. Opening again with other settings (compared
  /// by value) closes the store and opens it with them. Returns the state: anything but `ready` is also reported as an
  /// issue.
  static Future<FluentSecretsState> open({FluentKeyProvider? keyProvider, FluentSecretsConfig config = const FluentSecretsConfig(), String? directory}) async {
    // The app opens the store while a task runs in its isolate: the store is the app's from now on.
    final bool takenBack = _background && _tasks > 0 && !_insideTask;
    if (takenBack) {
      _background = false;
      _restoreApp = null; // the end of the task puts nothing back over the settings below
    }
    final bool reopen = _opening != null && (!_sameProvider(keyProvider, _provider) || directory != _directory || config.keepLostFor != _config.keepLostFor);
    final bool timer = config.watchInterval != _config.watchInterval;
    // The settings first: a call made while the old store closes opens the new one.
    _provider = keyProvider;
    _config = config;
    _directory = directory;
    _opened = true;
    if (!_background) _linkAccounts();
    if (reopen) {
      await close();
    } else if (timer) {
      _stopWatchTimer();
      _startWatchTimer();
    }
    final FluentSecretsState state = await _use((SecretStoreCore c) async {
      if (!c.app && !_background) {
        c.app = true; // opened before by a call: now it may make the key
        await c.check();
      }
      return c.state;
    });
    // Accounts FluentDb deleted before the store was open (e.g. a drain that ran out at start) lose their secrets now.
    if (!_background) {
      for (final FluentSpace space in FluentDbInternals.spaces) {
        await FluentDbInternals.runPendingAccountRemovals(space: space);
      }
    }
    return state;
  }

  /// Whether [_accountDeleted] is hooked into `FluentDb`'s account deletions.
  static bool _linked = false;

  /// From [open] in the app: when `FluentDb` deletes an account (signed out with its data, removed, drained, moved
  /// into another), the secrets of the same id ([account]) are removed too ([FluentSecretStore.remove]).
  static void _linkAccounts() {
    if (_linked) return;
    _linked = true;
    FluentLifecycleHooks.accountDeleted.add(_accountDeleted);
    FluentLifecycleHooks.spaceAccountDeleted.add(_spaceAccountDeleted);
  }

  /// The stored id of the account [id] of the space named [space]: the app's ids stay as they are, a space's carry its
  /// name, so equal ids of an app and of its packages never meet.
  static String _storedId(String space, String id) => space.isEmpty ? id : '\u0001$space\u0001$id';

  static Future<void> _spaceAccountDeleted(String space, String id) async {
    if (id == 'main') return; // the space's own store, like the app's below
    final FluentSpace? own = FluentDbInternals.spaces.where((s) => s.name == space).firstOrNull;
    if (own != null) await account(id, space: own).remove();
  }

  /// Spaces whose secrets left their previous name in this isolate, and the moves that run.
  static final Set<String> _renamed = {};
  static Future<void>? _renaming;

  /// Brings the secrets a space kept under its `previousName` to its name, before any other call of this isolate reads
  /// them. Each account moves in one transaction ([SecretStoreCore.moveAccount]).
  /// The app only, like the move of the files.
  static Future<void> _takeRenamed(SecretStoreCore core) async {
    if (_background || _insideTask) return;
    while (_renaming != null) {
      await _renaming;
    }
    final List<FluentSpace> todo = [
      for (final FluentSpace s in FluentDbInternals.spaces)
        // A space that is there under its own name keeps what is its own.
        if ((s.previousName ?? '').isNotEmpty && !_renamed.contains(s.name) && !FluentDbInternals.spaces.any((o) => o.name == s.previousName)) s,
    ];
    if (todo.isEmpty) return;
    final Completer<void> done = Completer<void>();
    _renaming = done.future;
    try {
      final List<String> all = await core.accounts();
      for (final FluentSpace s in todo) {
        final String old = _storedId(s.previousName!, '');
        bool ready = true;
        for (final String id in all) {
          if (!id.startsWith(old)) continue;
          if (!await core.moveAccount(id, _storedId(s.name, id.substring(old.length)))) {
            ready = false; // the key is not there now: tried again by a later call
            break;
          }
        }
        if (ready && core.state == FluentSecretsState.ready) _renamed.add(s.name);
      }
    } finally {
      _renaming = null;
      done.complete();
    }
  }

  static Future<void> _accountDeleted(String id) async {
    // `main` is the app-wide store ([FluentSecrets.main]); an account of that id must not take it along.
    if (id == 'main') {
      FluentLog.issue(
        FluentIssueKind.ignoredCall,
        'The FluentDb account "main" was deleted; its secrets were kept, since "main" is the app-wide store (FluentSecrets.main).',
        tag: 'FluentSecrets',
        hint: 'Use another account id for a user. To remove the app-wide secrets yourself: FluentSecrets.main.remove().',
      );
      return;
    }
    await account(id).remove();
  }

  static bool _sameProvider(FluentKeyProvider? a, FluentKeyProvider? b) =>
      identical(a, b) || ((a == null || a is PlatformKeyProvider) && (b == null || b is PlatformKeyProvider));

  /// Closes the store of this isolate once the calls running on it ended; the next call opens it again with the same
  /// settings.
  static Future<void> close() async {
    final Future<SecretStoreCore>? opening = _opening;
    _opening = null;
    _stopWatchTimer();
    if (opening == null) return;
    final SecretStoreCore core;
    try {
      core = await opening;
    } catch (_) {
      return; // it never opened: nothing to close
    }
    // Called from a callback of a running call (a fetch): it closes when that call ends (waiting would never end).
    if (_insideCall) return unawaited(core.close());
    await core.close();
  }

  /// The store of the account [id] (any string: a user id, an email hash, ...). Made on its first write.
  ///
  /// Use the `FluentDb` account id for a signed-in user's tokens: once [open] ran in the app, deleting that account
  /// (`FluentDb.signOut()` with its data, `removeAccount`, the end of a drain, `moveAccount` from it) removes its
  /// secrets too. A signed-out account that still sends its changes keeps them until its drain ends, so its routes (and
  /// a background task) can still read its token.
  ///
  /// A package with a [FluentSpace] passes it as [space]: its ids are its own, also when the app or another package uses
  /// the same ones, and `account('main', space: db)` is its store for values of no account.
  ///
  /// The secrets of a space are reached only with its object: an [id] that spells the stored form of one is refused.
  static FluentSecretStore account(String id, {FluentSpace? space}) {
    if (space == null || space.name.isEmpty) {
      if (id.startsWith('\u0001')) {
        throw FluentLog.raise(
          FluentArgumentException('account id', 'it starts with a SOH (\\u0001) character, which marks the secrets of a space.', hint: "Pass the app's user id. Secrets of a FluentSpace are reached with its object: FluentSecrets.account(id, space: db)."),
          tag: 'FluentSecrets',
        );
      }
    }
    return FluentSecretStore._(id, space);
  }

  /// The account the static calls use: `account('main')`.
  static FluentSecretStore get main => const FluentSecretStore._('main');

  /// The ids of the accounts that have a store: the app's, or those of [space].
  static Future<List<String>> accounts({FluentSpace? space}) => _use((SecretStoreCore c) async {
    final String own = _storedId(space?.name ?? '', '');
    return [
      for (final String id in await c.accounts())
        if (own.isEmpty ? !id.startsWith('\u0001') : id.startsWith(own)) id.substring(own.length),
    ];
  });

  /// The state now (a call out of a state that is not `ready` tries again).
  static Future<FluentSecretsState> state() => _use((SecretStoreCore c) async {
    await c.check();
    return c.state;
  });

  /// Every change of the state (e.g. `keyLost` → show the sign-in screen).
  static Stream<FluentSecretsState> get states => _states.stream;

  /// Wraps the store key under a new key of the provider; with [to], under another provider (the next `open`
  /// calls, also in `handleTasks`, pass [to]). The store key, accounts and values stay. Without [to] the provider's
  /// old key is forgotten first. The app only: in a background task it does nothing (a warning).
  static Future<void> rotateKey({FluentKeyProvider? to}) async {
    if (_ignoredInBackground('rotateKey')) return;
    await _use((SecretStoreCore c) => c.rewrap(to ?? c.provider, forgetOld: to == null));
    if (to != null) _provider = to;
  }

  /// Forgets every account, value and import of the app, or of [space] when it is passed; the store goes on working and
  /// sessions of them end. Other spaces keep theirs. While no space has secrets in the store, the app's reset also
  /// makes a new key. In a background task it does nothing (a warning).
  static Future<void> reset({FluentSpace? space}) async {
    if (_ignoredInBackground('reset') || _ignoredInCall('reset')) return;
    await _clear(
      space,
      () => _use((SecretStoreCore c) async {
        // The calls running end first (a reset under them would drop the key they use).
        await c.idle(own: 1);
        await c.resetAll();
      }),
    );
  }

  /// [reset] / [deleteStore] of [space]: its accounts when others have secrets in the store, else the whole store ([whole]).
  /// Alone from the first step on ([_exclusive]): a call made after it waits, so what that call writes is never cleared with
  /// the old secrets, and nobody becomes a user of the store between the question who uses it and the answer to it.
  static Future<void> _clear(FluentSpace? space, Future<void> Function() whole) async {
    bool all = false;
    try {
      await _exclusive(() async {
        bool shared = await _sharedWithSpaces(space);
        if (!shared && _opening != null) {
          // A call that runs already may be writing the first secret of a space: ask again when it ended.
          try {
            await _use((SecretStoreCore c) => c.idle(own: 1));
          } on FluentException {
            // The store does not open: no call runs on it.
          }
          shared = await _sharedWithSpaces(space);
        }
        if (shared) return _resetSpace(space);
        all = true;
        await whole();
      });
    } finally {
      if (all) _allChanged();
    }
  }

  /// Every value may be another one now: sessions end, watches read again.
  static void _allChanged() {
    _generation++;
    _changes.add('*');
  }

  /// Whether a reset of [space] (`null`: the app) must leave secrets of others in the store: always for a space, for
  /// the app when a space has secrets there.
  static Future<bool> _sharedWithSpaces(FluentSpace? space) async {
    if (space != null && space.name.isNotEmpty) return true;
    final bool? holds = await SecretStoreCore.holdsSpaces(await _path());
    if (holds != null) return holds;
    if (FluentDbInternals.spaces.every((s) => s.name.isEmpty)) return false;
    throw FluentLog.raise(
      FluentQueryException(
        'The secrets store cannot be read now, and it may hold secrets of a package (FluentSpace); nothing was deleted.',
        hint: 'Try again. When it never opens, FluentSecrets.deleteWholeStore() starts over for the app and every space.',
      ),
      tag: 'FluentSecrets',
    );
  }

  /// Ends every account of [space] (`null`: the app). The calls running go on (those of others too): it does not wait for them.
  static Future<void> _resetSpace(FluentSpace? space) async {
    for (final String id in await _use((SecretStoreCore c) => c.resetSpace(_storedId(space?.name ?? '', '')))) {
      _signOuts[id] = (_signOuts[id] ?? 0) + 1;
      _changed(id);
    }
  }

  /// Deletes the secrets of the app for "delete my data" flows, or those of [space] when it is passed. Other spaces keep
  /// theirs. While no space has secrets in the store, the app's call deletes it like [deleteWholeStore]; else the same as
  /// [reset]. In a background task it does nothing (a warning).
  static Future<void> deleteStore({FluentSpace? space}) async {
    if (_ignoredInBackground('deleteStore') || _ignoredInCall('deleteStore')) return;
    await _clear(space, _deleteWhole);
  }

  /// Deletes the whole store, for the app and every space: every account, the file (with its WAL and journal, and
  /// damaged ones moved aside) and the provider's key. The next call opens a new store (the app makes a new key). For the app only, never for a package:
  /// the way out of a store that stays broken, or of an app that must leave nothing. `FluentDb.deleteDatabases()` never
  /// deletes the store (only the values of the accounts it deletes). In a background task it does nothing (a warning).
  static Future<void> deleteWholeStore() async {
    if (_ignoredInBackground('deleteWholeStore') || _ignoredInCall('deleteWholeStore')) return;
    try {
      // Alone: a call made meanwhile waits and opens the new store after the key was forgotten (else the forget
      // would drop the key that call made).
      await _exclusive(_deleteWhole);
    } finally {
      _allChanged();
    }
  }

  /// [deleteWholeStore], inside [_exclusive].
  static Future<void> _deleteWhole() async {
    // The open store's provider and path (a rotation may have moved it); else where it would open: never opened
    // just to be deleted, also when it cannot open.
    ({FluentKeyProvider provider, String path})? store;
    if (_opening != null) {
      try {
        store = await _use((SecretStoreCore c) async => (provider: c.provider, path: c.db.path));
      } on FluentException {
        store = null;
      }
    }
    store ??= (provider: _provider ?? FluentKeyProvider.platform(), path: await _path());
    await close();
    try {
      for (final String suffix in ['', '-wal', '-shm', '-journal']) {
        final File f = File('${store.path}$suffix');
        if (f.existsSync()) await f.delete();
      }
      // Damaged stores moved aside earlier ([_moveAside]), with their WAL and journal.
      final File file = File(store.path);
      final String aside = '${file.uri.pathSegments.last}.corrupt-';
      if (file.parent.existsSync()) {
        for (final FileSystemEntity f in file.parent.listSync()) {
          if (f is File && f.uri.pathSegments.last.startsWith(aside)) await f.delete();
        }
      }
    } on FileSystemException catch (e, st) {
      throw FluentLog.raise(
        FluentQueryException('The secrets store file could not be deleted.', cause: e, stackTrace: st, hint: 'Another process may hold it open; try again. Nothing else was changed.'),
        tag: 'FluentSecrets',
      );
    }
    try {
      await store.provider.forget();
    } catch (e, st) {
      throw FluentLog.raise(
        FluentKeyException('The secrets store was deleted, but its key provider failed to forget its key.', cause: e, stackTrace: st, hint: 'The file is gone; the key it leaves cannot open anything. The next open makes a new key.'),
        tag: 'FluentSecrets',
      );
    }
  }

  // ---------------------------------------------------------------------------------------- calls on main --

  /// [FluentSecretStore.read] of [main].
  static Future<String?> read(String name) => main.read(name);

  /// [FluentSecretStore.readJson] of [main].
  static Future<T?> readJson<T>(String name) => main.readJson<T>(name);

  /// [FluentSecretStore.readBytes] of [main].
  static Future<Uint8List?> readBytes(String name) => main.readBytes(name);

  /// [FluentSecretStore.write] of [main].
  static Future<void> write(String name, Object value, {DateTime? expiresAt}) => main.write(name, value, expiresAt: expiresAt);

  /// [FluentSecretStore.writeBytes] of [main].
  static Future<void> writeBytes(String name, Uint8List value, {DateTime? expiresAt}) => main.writeBytes(name, value, expiresAt: expiresAt);

  /// [FluentSecretStore.writeAll] of [main].
  static Future<void> writeAll(Map<String, Object?> values, {DateTime? expiresAt}) => main.writeAll(values, expiresAt: expiresAt);

  /// [FluentSecretStore.delete] of [main].
  static Future<void> delete(String name) => main.delete(name);

  /// [FluentSecretStore.watch] of [main].
  static Stream<String?> watch(String name) => main.watch(name);

  /// [FluentSecretStore.refresh] of [main].
  static Future<String?> refresh(String name, {required String? stale, required Future<String> Function(String? old) fetch}) =>
      main.refresh(name, stale: stale, fetch: fetch);

  /// [FluentSecretStore.session] of [main].
  static Future<FluentSecretSession> session() => main.session();

  /// [FluentSecretStore.signOut] of [main].
  static Future<void> signOut() => main.signOut();

  // ------------------------------------------------------------------------------------------------ inside --

  static bool _ignoredInBackground(String call) {
    if (!_background && !_insideTask) return false;
    FluentLog.issue(
      FluentIssueKind.ignoredCall,
      'FluentSecrets.$call() was called in a background task and did nothing.',
      hint: 'Call it from the app: a background task never makes, replaces or deletes keys.',
      database: SecretStoreCore.storeName,
      subject: call,
    );
    return true;
  }

  /// Called from a callback of a running call (a fetch, an import's read): a call that waits for the running calls
  /// would wait for itself. Does nothing; reported.
  static bool _ignoredInCall(String call) {
    if (!_insideCall) return false;
    FluentLog.issue(
      FluentIssueKind.ignoredCall,
      'FluentSecrets.$call() was called inside a callback of another secrets call (a fetch of refresh, a read of importOnce) and did nothing.',
      hint: 'Call it after that call returned: it waits for the running calls, which would wait for it.',
      database: SecretStoreCore.storeName,
      subject: call,
    );
    return true;
  }

  static final Object _callZone = Object(), _exclusiveZone = Object(), _taskZone = Object();
  static Future<void>? _busy;

  static bool get _insideCall => Zone.current[_callZone] == true;

  /// Called by the code of a background task ([secretsForTask]), also of one in the app's isolate.
  static bool get _insideTask => Zone.current[_taskZone] == true;

  /// Runs [f] alone ([reset], [deleteStore]): new calls wait until it ends (calls made by [f] itself and by calls
  /// already running do not).
  static Future<R> _exclusive<R>(Future<R> Function() f) async {
    while (_busy != null) {
      await _busy;
    }
    final Completer<void> gate = Completer<void>();
    _busy = gate.future;
    try {
      return await runZoned(f, zoneValues: {_exclusiveZone: true});
    } finally {
      _busy = null;
      gate.complete();
    }
  }

  /// The store a call runs on, counted ([SecretStoreCore.enter]); waits while [_exclusive] runs.
  static Future<SecretStoreCore> _enter() async {
    final bool joins = _insideCall || Zone.current[_exclusiveZone] == true;
    for (;;) {
      final Future<void>? busy = _busy;
      if (busy != null && !joins) {
        await busy;
        continue;
      }
      final SecretStoreCore core = await _core();
      if (core.closing || (_busy != null && !joins)) continue; // closed or locked meanwhile
      core.enter();
      return core;
    }
  }

  static Future<SecretStoreCore> _core() {
    Future<SecretStoreCore>? opening = _opening;
    if (opening == null) {
      opening = _opening = _open();
      // A watch started before a close sees other connections again once the store is open.
      unawaited(opening.then((_) => _startWatchTimer(), onError: (Object _) {}));
    }
    final Future<SecretStoreCore> current = opening;
    // A failed open is tried again by the next call.
    return current.catchError((Object e, StackTrace st) {
      if (identical(_opening, current)) _opening = null;
      return Future<SecretStoreCore>.error(e, st);
    });
  }

  /// Runs [f] on the store of this isolate: [close] waits for it; errors reach the caller typed and logged once.
  static Future<R> _use<R>(Future<R> Function(SecretStoreCore c) f) async {
    final SecretStoreCore core;
    try {
      core = await _enter();
    } on FluentException catch (e, st) {
      Error.throwWithStackTrace(FluentLog.raise(e, tag: 'FluentSecrets'), st);
    } catch (e, st) {
      // The file, its directory or the platform failed: typed, logged once.
      throw FluentLog.raise(
        FluentQueryException('The secrets store could not be opened: ${FluentLog.redact('$e')}', cause: e, stackTrace: st, hint: 'Nothing was changed; the next call tries again. Check the directory of the store and the storage of the device.'),
        tag: 'FluentSecrets',
      );
    }
    try {
      return await runZoned(
        () => core.inCall(() async {
          await _takeRenamed(core);
          return f(core);
        }),
        zoneValues: {_callZone: true},
      );
    } on FluentException catch (e, st) {
      Error.throwWithStackTrace(FluentLog.raise(e, tag: 'FluentSecrets'), st);
    } on DatabaseException catch (e, st) {
      throw FluentLog.raise(
        FluentQueryException('The secrets store failed: ${FluentLog.redact('$e')}', cause: e, stackTrace: st, hint: 'Nothing was changed by this call; try again. If it keeps failing, check the storage of the device.'),
        tag: 'FluentSecrets',
      );
    } finally {
      core.leave();
    }
  }

  /// Where the store file of this isolate lives (the directory is made when missing).
  static Future<String> _path() async {
    final String dir = _directory ?? await platformSecretsDirectory() ?? await databaseFactory.getDatabasesPath();
    await Directory(dir).create(recursive: true);
    return '$dir${Platform.pathSeparator}$fileName';
  }

  static Future<SecretStoreCore> _open() async {
    final FluentKeyProvider provider = _provider ?? FluentKeyProvider.platform();
    final String path = await _path();
    final bool existed = File(path).existsSync() && File(path).lengthSync() > 0;
    if (existed && !_looksLikeSqlite(path)) await _moveAside(path, 'its first bytes are not an SQLite file');
    // Asked before the store opens: on a new store the app makes a key at once, and that one must not count.
    final bool lostFile = !existed && !_background && provider is PlatformKeyProvider && await provider.hadKeys();
    SecretStoreCore core;
    try {
      core = await _openCore(path, provider);
    } catch (e) {
      if (!_isCorrupt(e)) rethrow;
      await _moveAside(path, 'SQLite reports it as damaged', error: e);
      core = await _openCore(path, provider);
    }
    if (lostFile) {
      FluentLog.issue(
        FluentIssueKind.secretsKeyLost,
        'The secrets store file was lost: the platform has a key of it, but the file is new.',
        details: 'Android deletes a database file it finds damaged; a cleanup of the app folder does the same.',
        hint: 'A new store was made; sign the user in again.',
        database: SecretStoreCore.storeName,
      );
    }
    return core;
  }

  static Future<SecretStoreCore> _openCore(String path, FluentKeyProvider provider) async {
    final Database db = await SecretStoreCore.openFile(path);
    try {
      return await SecretStoreCore.open(db, provider, app: !_background && _opened, keepLostFor: _config.keepLostFor, onState: _states.add);
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  static bool _looksLikeSqlite(String path) {
    final RandomAccessFile f = File(path).openSync();
    try {
      final List<int> head = f.readSync(16);
      return head.length == 16 && const AsciiCodec().decode(head.sublist(0, 15), allowInvalid: true) == 'SQLite format 3' && head[15] == 0;
    } finally {
      f.closeSync();
    }
  }

  /// Whether [e] says that the file is damaged: SQLite's own error, or the library's (its check before an Android open).
  static bool _isCorrupt(Object e) {
    if (e is FluentException) return e.code == FluentErrorCode.databaseCorrupt;
    if (e is! DatabaseException) return false;
    final int code = (e.getResultCode() ?? 0) & 0xff;
    return code == 11 || code == 26 || '$e'.contains('malformed') || '$e'.contains('not a database');
  }

  static Future<void> _moveAside(String path, String why, {Object? error}) async {
    final String aside = '$path.corrupt-${FluentClock.millis}';
    await File(path).rename(aside);
    for (final String suffix in ['-wal', '-shm', '-journal']) {
      final File f = File('$path$suffix');
      if (f.existsSync()) await f.rename('$aside$suffix');
    }
    FluentLog.issue(
      FluentIssueKind.secretsRepaired,
      'The secrets store file was damaged ($why); it was moved aside and a new store was made.',
      details: 'The damaged file is kept next to the store as ${FluentSecrets.fileName}.corrupt-<time>; its secrets cannot be read.',
      hint: 'Sign the user in again. Delete the kept file when it is not needed for a bug report.',
      database: SecretStoreCore.storeName,
      error: error,
    );
  }

  static void _changed(String account) => _changes.add(account);

  static void _watchStarted() {
    _watchers++;
    _startWatchTimer();
  }

  /// Starts the timer of the watches when there are some and it does not run (also after a close and reopen); not
  /// while the app is in the background (it starts again, with a check at once, when the app comes back).
  static void _startWatchTimer() {
    if (_watchers <= 0 || _watchTimer != null || _background || _appPaused) return;
    _observeLifecycle();
    _watchTimer = FluentClockTimer(_config.watchInterval, () async {
      final Future<SecretStoreCore>? opening = _opening;
      if (opening == null) return;
      final SecretStoreCore core = await opening;
      if (core.closing) return;
      core.enter();
      try {
        if (await core.changedElsewhere()) _changes.add('*');
      } finally {
        core.leave();
      }
    }, tag: 'FluentSecrets.watch');
  }

  static void _watchStopped() {
    _watchers--;
    if (_watchers == 0) _stopWatchTimer();
  }

  static void _stopWatchTimer() {
    _watchTimer?.cancel();
    _watchTimer = null;
  }

  /// Whether the app is in the background now (the watch timer does not poll then).
  static bool _appPaused = false;
  static _SecretsLifecycle? _lifecycle;

  static void _observeLifecycle() {
    if (_lifecycle != null) return;
    try {
      WidgetsBinding.instance.addObserver(_lifecycle = _SecretsLifecycle());
    } catch (_) {
      // No binding (a plain Dart isolate, a test without widgets): the timer simply runs.
    }
  }

  /// The app moved to [state]: the watch timer stops in the background and starts again (checking at once) when the
  /// app is back. Called by the binding ([secretsLifecycleChanged] in tests).
  static void _lifecycleChanged(AppLifecycleState state) {
    final bool paused = state == AppLifecycleState.paused || state == AppLifecycleState.hidden || state == AppLifecycleState.detached;
    if (paused == _appPaused) return;
    _appPaused = paused;
    if (paused) {
      _stopWatchTimer();
    } else if (_watchers > 0 && _opening != null) {
      _startWatchTimer();
      _changes.add('*'); // writes of other isolates while in the background
    }
  }

  /// Starts the watch timer again after a background run in the app isolate closed the store ([secretsInBackground]).
  static void _resumeWatch() {
    if (_watchers <= 0 || _background) return;
    unawaited(_core().then((_) {}, onError: (Object _) {})); // opens the store: the timer starts with it
  }
}

final class _SecretsLifecycle with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) => FluentSecrets._lifecycleChanged(state);
}

/// Runs the store of this isolate as a background task's (`FluentBackgroundSync.handleTasks`): opened lazily with
/// [keyProvider] and [directory], never makes or replaces a key, ignores the app-only calls. Close the store first
/// (a store open as the app's stays the app's). Returns what puts the settings back (a run in the app isolate).
/// Runs that overlap in one isolate share the first one's settings; the last one to end puts the app's back.
void Function() secretsInBackground({FluentKeyProvider? keyProvider, String? directory}) {
  if (_backgroundRuns++ == 0) {
    final bool background = FluentSecrets._background, opened = FluentSecrets._opened;
    final FluentKeyProvider? provider = FluentSecrets._provider;
    final String? dir = FluentSecrets._directory;
    _restoreApp = () {
      FluentSecrets._background = background;
      FluentSecrets._opened = opened;
      FluentSecrets._provider = provider;
      FluentSecrets._directory = dir;
    };
    FluentSecrets._background = true;
    FluentSecrets._provider = keyProvider;
    FluentSecrets._directory = directory;
  }
  bool ended = false;
  return () {
    if (ended) return;
    ended = true;
    if (--_backgroundRuns > 0) return;
    _restoreApp?.call();
    _restoreApp = null;
    FluentSecrets._resumeWatch();
  };
}

/// Runs [task], a background task of this isolate, with its secrets: a store the app has opened here (iOS runs one-off
/// tasks in the app's isolate) is used as it is and left open; else the store is the task's own ([secretsInBackground]
/// with [keyProvider] and [directory]) and is closed when the task ends.
Future<R> secretsForTask<R>(Future<R> Function() task, {FluentKeyProvider? keyProvider, String? directory}) async {
  _tasks++;
  try {
    Future<R> run() => runZoned(task, zoneValues: {FluentSecrets._taskZone: true});
    if (FluentSecrets._opened && !FluentSecrets._background) return await run();
    await FluentSecrets.close(); // opened by a call before `open`: with other settings than the task's
    final void Function() restore = secretsInBackground(keyProvider: keyProvider, directory: directory);
    try {
      return await run();
    } finally {
      if (FluentSecrets._background) await FluentSecrets.close(); // else the app opened it meanwhile
      restore();
    }
  } finally {
    _tasks--;
  }
}

/// The tasks running now ([secretsForTask]).
int _tasks = 0;
int _backgroundRuns = 0;
void Function()? _restoreApp;

/// The app moved to [state] (tests; the binding reports it in an app).
void secretsLifecycleChanged(AppLifecycleState state) => FluentSecrets._lifecycleChanged(state);

/// Whether the watch timer runs now (tests).
bool get secretsWatchTimerRuns => FluentSecrets._watchTimer != null;

/// Closes the store and forgets every setting of this isolate (tests).
Future<void> secretsResetForTests() async {
  await FluentSecrets.close();
  FluentSecrets._background = false;
  FluentSecrets._opened = false;
  FluentSecrets._provider = null;
  FluentSecrets._config = const FluentSecretsConfig();
  FluentSecrets._directory = null;
  FluentSecrets._signOuts.clear();
  FluentSecrets._refreshing.clear();
  FluentSecrets._watchers = 0;
  FluentSecrets._appPaused = false;
  FluentSecrets._busy = null;
  FluentLifecycleHooks.accountDeleted.remove(FluentSecrets._accountDeleted);
  FluentLifecycleHooks.spaceAccountDeleted.remove(FluentSecrets._spaceAccountDeleted);
  FluentSecrets._renamed.clear();
  FluentSecrets._linked = false;
  _tasks = _backgroundRuns = 0;
  _restoreApp = null;
}
