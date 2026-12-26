// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of 'fluent_sync_engine.dart';

// Owns the engine's databases: joining and leaving of accounts at run time, the order of routes and their tables.

extension _FluentSyncEngineAccounts on FluentSyncEngine {
  // ---------------------------------------------------------------------------------------------------------------
  // Accounts: databases join and leave at run time
  // ---------------------------------------------------------------------------------------------------------------

  /// Joins every account database open now (at start).
  Future<void> _joinOpenAccounts() async {
    for (final String db in List.of(FluentOutboxCore.accountsByDb.keys)) {
      await _joinDb(db);
    }
  }

  /// Runs [body] after every join / leave asked for before it.
  Future<void> _member(Future<void> Function() body) {
    final Future<void> next = _membership.then((_) => body());
    _membership = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  /// Adds the routes of the account database [dbName] ([FluentSyncSetup.accountRoutes] of its account, bound to its
  /// database). Nothing for a database of no account, without `accountRoutes`, when the app's function returns no route
  /// for it, or when it already syncs. A route of a model that is not in this database's account group is left out
  /// (another account group's database joins on its own). A failing setup is reported; the account then does not sync.
  Future<void> _joinDb(String dbName) => _member(() async {
    final String? accountId = FluentOutboxCore.accountsByDb[dbName];
    final List<FluentRoute>? Function(FluentAccount account)? build = setup.accountRoutes;
    if (_stopped || accountId == null || build == null || _books.containsKey(dbName)) return;
    try {
      final FluentAccount account = _publicAccount(
        await FluentDbInternals.registryOf(space).get(accountId) ?? FluentAccount(id: accountId, state: FluentAccountState.open, createdAt: FluentClock.now(), lastUsed: FluentClock.now()),
      );
      final List<FluentRoute> all = build(account) ?? const [];
      final Set<String> names = {};
      final List<_Route> routes = [];
      for (final FluentRoute r in all) {
        if (!names.add(r.name)) {
          throw FluentConfigException('Two routes of FluentSyncSetup.accountRoutes are called "${r.name}".', hint: 'Give every route of one account its own name.');
        }
        final FluentAccountGroup? group = FluentDbInternals.accountGroupOf(modelType: r.modelType, space: space);
        if (group == null) {
          throw FluentConfigException(
            'The route "${r.name}" of FluentSyncSetup.accountRoutes sends ${r.modelType}, which is not a model of an account group.',
            hint: 'List routes of shared models in FluentSyncSetup.routes, and routes of FluentGroup.account models in accountRoutes.',
          );
        }
        if (group.dbNameOf(accountId) != dbName) continue;
        final FluentRoute bound = r.bindTo(FluentDbKey(dbName))..space = space;
        routes.add(_Route(bound, bound.resolveProvider(), account: accountId));
      }
      if (_stopped) return;
      if (routes.isEmpty) {
        await _dropEarly(dbName);
        _markRouted(dbName); // known now: the app gave this account no route, so a move drops its entries
        return;
      }
      _checkAfter(routes);
      FluentSyncEngine._checkSyncable(routes);
      _checkUnmetered(routes);
      await _prepareDb(routes.first.provider, routes);
      if (_stopped) {
        FluentSyncEngine._forgetRoutes(dbName);
        return;
      }
      // Only now, with its captures set: a database marked routed without captures would make a move (moveAccount)
      // drop every unsent entry of it, also when its routes failed to join (a wrong setup, a failing preparation).
      _markRouted(dbName);
      _setGates(routes);
      _routes = [..._routes, ...routes];
      _books = {..._books, dbName: routes.first.provider};
      _tables = {..._tables, for (final _Route r in routes) '${r.db}/${r.provider.tableName}'};
      if (runner == FluentSyncRunner.app) _unseen = [..._unseen, ...await _takeUnseenRunsOf(routes.first.provider)];
      FluentLog.debug('Account database joined sync', tag: 'sync:accounts', context: {'db': dbName, 'routes': routes.length});
    } on FluentConfigException catch (e) {
      // The app's setup is wrong: a warning with the fix, the account stays without sync, nothing else stops.
      FluentLog.issue(
        FluentIssueKind.configFallback,
        'An account does not sync: ${e.message}',
        database: dbName,
        subject: 'accountRoutes',
        tag: 'sync:accounts',
        hint: e.hint ?? 'Fix FluentSyncSetup.accountRoutes.',
      );
      return;
    } catch (e, st) {
      if (e is FluentSchemaException && e.code == FluentErrorCode.migrationRefused) {
        // A worker found no sync tables in this account's file (the app never synced it): the app makes them.
        FluentLog.debug('Account database not synced in the background: ${e.message}', tag: 'sync:accounts', context: {'db': dbName});
        return;
      }
      FluentLog.report(e, stackTrace: st, tag: 'sync:accounts');
      return;
    }
    if (runner == FluentSyncRunner.app) {
      await _publish();
      unawaited(run(pull: true));
    }
  });

  /// Removes the routes of [dbName] before it closes: no run takes them any more; a running run ends first (unless the
  /// close comes from inside the run, e.g. a sign-out in a route callback, which would wait for itself); their captures
  /// end and the claim on the file is given back.
  Future<void> _leaveDb(String dbName) => _member(() async {
    final List<_Route> leaving = [for (final _Route r in _routes) if (r.db == dbName) r];
    _routedDbs.remove(dbName);
    FluentOutboxCore.routedDbs.remove(dbName);
    final FluentProvider<FluentStorable>? book = _books[dbName];
    if (leaving.isEmpty && book == null) return;
    for (final _Route r in leaving) {
      r.gone = true;
    }
    _routes = [for (final _Route r in _routes) if (r.db != dbName) r];
    _tables = {for (final _Route r in _routes) '${r.db}/${r.provider.tableName}'};
    _books = {for (final MapEntry<String, FluentProvider<FluentStorable>> e in _books.entries) if (e.key != dbName) e.key: e.value};
    _dataVersions.remove(dbName);
    if (!identical(Zone.current[FluentSyncEngine._runZoneKey], this)) {
      try {
        await _running;
      } catch (_) {
        // reported by the run
      }
    }
    await _FluentSyncEngineLoads._endLoads(leaving);
    FluentSyncEngine._forgetRoutes(dbName);
    if (book != null) {
      try {
        await book.bookkeeping((ex) => ex.rawUpdate('UPDATE $_ownerTable SET alive_until = 0, wanted = 0 WHERE id = 1 AND owner = ?', [owner]), write: true);
      } catch (e, st) {
        FluentLog.report(e, stackTrace: st, tag: 'sync:claim');
      }
    }
    FluentLog.debug('Database left sync', tag: 'sync:accounts', context: {'db': dbName});
    if (!_stopped) await _publish();
  });

  /// The app gives the account of [dbName] no route: what its tables recorded has no receiver, and they stop recording.
  Future<void> _dropEarly(String dbName) async {
    final List<FluentProvider<FluentStorable>> tables = FluentDbInternals.providersOf(dbName);
    if (runner != FluentSyncRunner.app || !tables.any((p) => p.recordsEarly)) return;
    await tables.first.bookkeeping((ex) => FluentEarlyChanges.adopt(ex, const {}, tables, remember: true), write: true);
  }

  /// Marks [dbName] as one whose routes this engine has read ([FluentOutboxCore.routedDbs]); [stop] takes back every
  /// mark of this engine.
  void _markRouted(String dbName) {
    _routedDbs.add(dbName);
    FluentOutboxCore.routedDbs.add(dbName);
  }

  /// [record] as the app sees it: the database of an earlier sign-in that still drains ([FluentAccountIds.drainKey])
  /// is shown with its user's id, retired (the app picks credentials by the id).
  static FluentAccount _publicAccount(FluentAccount record) => !FluentAccountIds.isDrainKey(record.id)
      ? record
      : FluentAccount(
          id: FluentAccountIds.publicId(record.id),
          state: FluentAccountState.retired,
          createdAt: record.createdAt,
          lastUsed: record.lastUsed,
          meta: record.meta,
          retiredAt: record.retiredAt,
        );

  /// Whether [FluentSyncSetup.accountRoutes] returns no route for [accountId]. `false` without `accountRoutes` (the
  /// app may send such accounts itself) and when it throws.
  Future<bool> _hasNoRoutes(String accountId) async {
    final List<FluentRoute>? Function(FluentAccount account)? build = setup.accountRoutes;
    final FluentAccount? record = build == null ? null : await FluentDbInternals.registryOf(space).get(accountId);
    if (record == null) return false;
    try {
      return build!(_publicAccount(record))?.isEmpty ?? true;
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:accounts');
      return false;
    }
  }

  /// After a run (the app): every retired account whose routes have nothing left to send (refused entries do not
  /// count), or whose drain ran out, gets [FluentSyncSetup.onDrained] and is then deleted or closed
  /// ([FluentDbInternals.drainCheck]). One check at a time; errors are reported.
  Future<void> _checkDrains() async {
    if (_stopped || _checkingDrains || runner != FluentSyncRunner.app) return;
    final Set<String> retired = {for (final _Route r in _routes) if (!r.gone && FluentSyncEngine._retired(r)) r.account!};
    _checkingDrains = true;
    try {
      // A retired account the app gives no route has nothing that could send it: it does not wait for drainFor.
      // Without accountRoutes the app may send it itself, so it waits only while something is still unsent.
      final Set<String> unroutable = {};
      for (final String id in FluentDbInternals.retiredAccountIdsOf(space)) {
        if (retired.contains(id)) continue;
        if (setup.accountRoutes == null ? await FluentDbInternals.hasNothingUnsent(id, space: space) : await _hasNoRoutes(id)) unroutable.add(id);
      }
      retired.addAll(unroutable);
      for (final String id in retired) {
        final int retirement = FluentDbInternals.retirementOf(id, space: space);
        // Changes behind a refused parent go nowhere any more: nobody corrects the parent of a user who left. They count
        // as refused once nothing else is on its way (a parent still being sent frees them).
        int waiting = 0, dead = 0, blocked = 0;
        for (final _Route r in _routes) {
          if (r.account != id || r.gone) continue;
          if (r.route is FluentStateRoute) {
            if (r.route.afterSignOut == FluentAfterSignOut.send) {
              final FluentPendingWindow w = await r.provider.pendingWindow();
              waiting += w.count;
              dead += w.rejected;
              blocked += w.blocked;
            }
            continue;
          }
          if (r.route.afterSignOut == FluentAfterSignOut.drop) continue;
          final List<int> n = await r.provider.bookkeeping((ex) async => [
            Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status IN ('pending', 'failed', 'sending')", [r.provider.tableName, r.route.name])) ?? 0,
            Sqflite.firstIntValue(await ex.rawQuery("SELECT COUNT(*) FROM $_outbox WHERE tbl = ? AND route = ? AND kind = 'event' AND status = 'dead'", [r.provider.tableName, r.route.name])) ?? 0,
            await _FluentSyncEngineEvents._waitingForParent(ex, r.provider.tableName, r.route.name),
          ], write: false);
          waiting += n[0] - n[2];
          dead += n[1];
          blocked += n[2];
        }
        dead += blocked;
        final bool expired = waiting > 0 && FluentDbInternals.drainExpired(id, space: space);
        if (waiting > 0 && !expired) continue;
        final int left = unroutable.contains(id) ? await FluentDbInternals.unsentOf(id, space: space) : waiting;
        final FutureOr<void> Function(FluentAccount account, FluentDrainReport report)? done = setup.onDrained;
        if (done != null) {
          final FluentAccount account = _publicAccount(
            await FluentDbInternals.registryOf(space).get(id) ?? FluentAccount(id: id, state: FluentAccountState.retired, createdAt: FluentClock.now(), lastUsed: FluentClock.now()),
          );
          try {
            await done(account, FluentDrainReport(sent: await FluentDbInternals.registryOf(space).drainSent(id), dead: dead, left: left, expired: expired, kept: FluentDbInternals.drainKeeps(id, space: space)));
          } catch (e, st) {
            FluentLog.report(e, stackTrace: st, tag: 'sync:accounts');
          }
        }
        await FluentDbInternals.drainCheck(id, drained: waiting == 0, retirement: retirement, space: space);
      }
    } catch (e, st) {
      FluentLog.report(e, stackTrace: st, tag: 'sync:accounts');
    } finally {
      _checkingDrains = false;
    }
  }

  /// The routes of a run: the active account's first, then the shared ones, then other accounts' (each in setup
  /// order), so a budget or a stop cuts the others.
  /// Among equal [FluentRoute.priority] that is the order; a higher priority goes first, whoever's it is.
  List<_Route> _ordered() {
    final String? active = space.account;
    final List<_Route> tiers = [
      for (final _Route r in _routes) if (r.account != null && r.account == active) r,
      for (final _Route r in _routes) if (r.account == null) r,
      for (final _Route r in _routes) if (r.account != null && r.account != active) r,
    ];
    // By priority, keeping the order among equals (List.sort does not).
    final List<int> levels = {for (final _Route r in tiers) r.route.priority}.toList()..sort((a, b) => b.compareTo(a));
    return _neededFirst([for (final int level in levels) for (final _Route r in tiers) if (r.route.priority == level) r]);
  }

  /// [routes] with the routes of a parent table before the ones of its children (their rows wait for the parents: they
  /// then go in the same run), and a route named in `after` before the one that waits for it; otherwise in the given
  /// order.
  static List<_Route> _neededFirst(List<_Route> routes) {
    final List<_Route> out = [];
    final Set<_Route> seen = {};
    void add(_Route r) {
      if (!seen.add(r)) return;
      final FluentRoute route = r.route;
      for (final _Route o in routes) {
        if (o.db != r.db) continue;
        if ((!identical(o.provider, r.provider) && r.provider.hasParentIn(o.provider)) || (route is FluentEventRoute && route.after.contains(o.route.name))) add(o);
      }
      out.add(r);
    }

    routes.forEach(add);
    return out;
  }

  /// `after` names an event route of the same table declared earlier: the entries of one write are numbered in the
  /// order of the routes, so a route declared later (or of another table) could never be waited for.
  static void _checkAfter(List<_Route> routes) {
    for (int i = 0; i < routes.length; i++) {
      final FluentRoute route = routes[i].route;
      if (route is! FluentEventRoute) continue;
      for (final String name in route.after) {
        final int j = routes.indexWhere((o) => o.route.name == name);
        final String? why = j < 0
            ? 'no route is called "$name"'
            : j == i
            ? 'a route cannot wait for itself'
            : routes[j].route is! FluentEventRoute
            ? '"$name" is a state route'
            : routes[j].db != routes[i].db || routes[j].provider.tableName != routes[i].provider.tableName
            ? '"$name" sends another table (${routes[j].provider.tableName})'
            : j > i
            ? '"$name" is declared after it'
            : null;
        if (why != null) {
          throw FluentConfigException(
            'The route "${route.name}" waits for "$name" (after), but $why.',
            hint: 'Name in `after` only event routes of the same table that come earlier in FluentSyncSetup.routes.',
          );
        }
      }
    }
  }

  /// A route with `sendUnmeteredOnly` needs a way to tell what the network costs.
  void _checkUnmetered(List<_Route> routes) {
    if (setup.unmetered != null) return;
    for (final _Route r in routes) {
      if (r.route.sendUnmeteredOnly) {
        throw FluentConfigException(
          'The route "${r.route.name}" sends on an unmetered network only, but FluentSyncSetup.unmetered is not set.',
          hint: 'Pass unmetered: FluentBackgroundSync.isUnmetered (fluent_sqflite_background), or a function that asks your connectivity plugin.',
        );
      }
    }
  }

  /// Whether [r] sends on an unmetered network only now: a retired account sends on any, its data goes afterwards.
  static bool _ruled(_Route r) => r.route.sendUnmeteredOnly && !FluentSyncEngine._retired(r);

  /// Asks what the network costs now.
  Future<bool> _askUnmetered() async {
    final FutureOr<bool> Function()? check = setup.unmetered;
    return _unmetered = check != null && await _orAbandoned(_FluentSyncEngineTriggers._safe(() => FluentNetworkGate.unmetered(check), false));
  }

  static Future<void> _ensureTables(DatabaseExecutor ex) async {
    await ex.execute('CREATE TABLE IF NOT EXISTS $_ownerTable (id INTEGER PRIMARY KEY CHECK (id = 1), owner TEXT NOT NULL, kind TEXT NOT NULL, alive_until INTEGER NOT NULL, wanted INTEGER NOT NULL DEFAULT 0)');
    await ex.execute(
      'CREATE TABLE IF NOT EXISTS $_runsTable (id INTEGER PRIMARY KEY AUTOINCREMENT, kind TEXT NOT NULL, started_at INTEGER NOT NULL, ended_at INTEGER NOT NULL, '
      'sent INTEGER NOT NULL, failed INTEGER NOT NULL, dead INTEGER NOT NULL, pulled INTEGER NOT NULL, skipped TEXT, errors TEXT, routes TEXT, seen INTEGER NOT NULL DEFAULT 0)',
    );
    await ex.execute('CREATE TABLE IF NOT EXISTS $_deferredTable (tbl TEXT NOT NULL, key TEXT NOT NULL, PRIMARY KEY (tbl, key))');
    await ex.execute('CREATE TABLE IF NOT EXISTS $_liveTable (tbl TEXT NOT NULL, key TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (tbl, key))');
    await ex.execute('CREATE TABLE IF NOT EXISTS $_attemptsTable (entry_id INTEGER NOT NULL, at INTEGER NOT NULL, outcome TEXT NOT NULL, error TEXT, runner TEXT NOT NULL)');
    await ex.execute('CREATE INDEX IF NOT EXISTS __fluent_outbox_attempts_entry ON $_attemptsTable (entry_id, at)');
  }
}
