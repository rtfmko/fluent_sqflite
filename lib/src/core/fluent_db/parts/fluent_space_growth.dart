// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.
// ignore_for_file: avoid_redundant_argument_values

part of '../fluent_db.dart';

// Owns what changes a running space: a second `init`, `addGroups`, `addProviders`, and stopping the engine for one space
// while others go on.

extension _FluentSpaceGrowth on FluentSpace {
  /// An `init` while the databases are open. With the same databases it does nothing. Other databases: the app's plain
  /// `init` opens them too, with a loud `secondInit` warning (usually a package that has no space of its own); a named
  /// space belongs to one package, whose second `init` with other databases is a mistake: refused, reported as an error.
  /// A database that is open under the same name with other providers cannot be opened: reported as an error, and calls
  /// of its models fail with that explanation ([_refused]). Never throws for these: the first caller's databases work.
  Future<void> _initAgain(Iterable<FluentGroup> groups, FluentAccountsConfig accounts) async {
    if (!_isInitialized || FluentLifecycleHooks.workerMode) return;
    final List<FluentGroup> added = [];
    for (final FluentGroup given in groups) {
      final FluentGroup g = given.outOfSpace();
      if (g.providerList.isEmpty || g is FluentAccountDatabase) continue;
      final Iterable<FluentProvider>? open = g is FluentAccountGroup ? _accountGroups[g.name]?.providerList : _groupedRegistry[_nameOf(g.dbKey.dbName)]?.all;
      if (open == null) {
        added.add(g);
        continue;
      }
      final List<FluentProvider> others = [
        for (final FluentProvider p in g.providerList)
          if (!open.any((o) => o.tableName == p.tableName && o.runtimeType == p.runtimeType)) p,
      ];
      if (others.isEmpty) continue;
      final String target = g.dbKey.dbName;
      for (final FluentProvider p in others) {
        final Type? type = _modelTypeOrNull(p);
        if (type != null) _refused[type] = target;
      }
      FluentLog.issue(
        FluentIssueKind.secondInitRefused,
        'init was called again for "$target", which is open with other providers; ${others.map((p) => p.runtimeType).join(', ')} ${others.length == 1 ? 'was' : 'were'} not added.',
        database: target,
        tag: 'FluentDb:init',
        hint: name.isEmpty
            ? "A package next to the app keeps its databases in a space of its own: final db = FluentSpace('package_name'); await db.init([...]). "
                  'To give an open database more tables, call FluentDb.addProviders([...], dbKey: ...).'
            : 'Give all providers to the first init, or add them with addProviders([...], dbKey: ...).',
      );
    }
    if (added.isEmpty) return;
    final String names = added.map((g) => '"${g.dbKey.dbName}"').join(', ');
    if (name.isNotEmpty) {
      for (final FluentGroup g in added) {
        for (final FluentProvider p in g.providerList) {
          final Type? type = _modelTypeOrNull(p);
          if (type != null) _refused[type] = g.dbKey.dbName;
        }
      }
      FluentLog.issue(
        FluentIssueKind.secondInitRefused,
        'The space "$name" was initialized before with other databases; $names ${added.length == 1 ? 'was' : 'were'} not opened.',
        tag: 'FluentDb:init',
        hint: 'Call init once with every database, or open more while the app runs with addGroups([...]).',
      );
      return;
    }
    FluentLog.issue(
      FluentIssueKind.secondInit,
      'FluentDb.init was called again with other databases: $names. They are opened next to the ones already open.',
      tag: 'FluentDb:init',
      hint: "When a package made this call, it shares names, accounts and settings with the app: give it FluentSpace('package_name'). "
          'In the app itself call init once, and open databases later with FluentDb.addGroups([...]).',
    );
    await _addGroups(added, accounts, fromInit: true);
  }

  /// [FluentSpace.addGroups]. [accounts] counts when the first account group comes with [groups]. [fromInit]: a second
  /// `init`, which does nothing when a `close` called after it ran already.
  Future<void> _addGroups(Iterable<FluentGroup> groups, FluentAccountsConfig? accounts, {bool fromInit = false}) {
    final List<FluentGroup> list = [for (final FluentGroup g in groups) g.outOfSpace()];
    _refuseInsideTask('addGroups');
    bool accountsAdded = false;
    final bool hadAccounts = _accountGroups.isNotEmpty;
    return _serialized(() async {
      if (fromInit && !_isInitialized) return;
      // Files of these groups may still lie where a package without a space kept them (`previousName: ''`).
      if (_isInitialized) await _takePreviousFiles(list.where((g) => g is! FluentAccountGroup), list.whereType<FluentAccountGroup>());
      for (final FluentGroup g in list) {
        if (g is FluentAccountGroup) {
          accountsAdded = _addAccountGroup(g) || accountsAdded;
        } else {
          await _openDatabase(g);
        }
      }
    }).then((_) async {
      if (!accountsAdded) return;
      if (!hadAccounts) return _startAccounts(accounts ?? _accountsConfig);
      await _accountOp(_reopenAccounts); // the active account gets its database of the new group
    });
  }

  /// Declares the account group [group] while the space runs; `false` when one of its name is declared already.
  bool _addAccountGroup(FluentAccountGroup group) {
    if (!_isInitialized) throw _notInitializedYet('Account group "${group.name}"');
    _refuseUnsafeName(group.dbKey, tag: 'FluentDb:open');
    if (_accountGroups.containsKey(group.name)) {
      FluentLog.debug('Account group "${group.name}" is declared already; nothing changes.', tag: 'FluentDb:open');
      return false;
    }
    final List<FluentGroup> shared = [for (final FluentGroup g in _lastConfig ?? const <FluentGroup>[]) if (g is! FluentAccountGroup && g is! FluentAccountDatabase) g.outOfSpace()];
    for (final FluentGroup g in shared) {
      _refuseReservedName(g, [group], tag: 'FluentDb:open');
    }
    _refuseMixedZones(shared, [..._accountGroups.values, group], tag: 'FluentDb:open');
    final FluentAccountGroup own = group.inSpace(name) as FluentAccountGroup;
    _setAccountGroups([..._accountGroups.values, own]);
    (_lastConfig ??= []).add(own);
    return true;
  }

  FluentException _notInitializedYet(String what) => FluentLog.raise(
    FluentConfigException(
      '$what cannot be added: init has not completed.',
      code: FluentErrorCode.notInitialized,
      hint: name.isEmpty ? 'Call FluentDb.init([...]) first.' : 'Call init([...]) of the space first.',
    ),
    tag: 'FluentDb:open',
  );

  /// Opening and changing databases waits for the lifecycle calls before it, and a close among them for the running task.
  void _refuseInsideTask(String call) {
    if (!FluentEngine().isInsideTask) return;
    throw FluentLog.raise(
      FluentConfigException(
        '$call was called from inside a running task or transaction; it would wait for that task.',
        code: FluentErrorCode.deadlock,
        hint: 'Call $call before the transaction or callback, or after it completed.',
      ),
      tag: 'FluentDb:open',
    );
  }

  /// [FluentSpace.addProviders]: one step of the database's queue (a barrier, like a write), so every call made before
  /// ends with the old set of providers and every later one starts with the new one. All or nothing: the schema runs in
  /// one transaction, and a failure puts the registry, the relation graph and the settings back.
  Future<void> _addProviders(Iterable<FluentProvider> providers, FluentDbKey? dbKey) => Future.sync(() {
    _refuseInsideTask('addProviders');
    final List<FluentProvider> given = providers.toList(growable: false);
    return _serialized(() async {
      if (!_isInitialized) throw _notInitializedYet('Providers');
      final FluentGroup group = _groupToExtend(dbKey);
      final String dbName = group.dbKey.dbName;
      final _FluentProviderIndex before = _groupedRegistry[dbName]!;
      final List<FluentProvider> added = [
        for (final FluentProvider p in given)
          if (before.byTable(p.tableName)?.runtimeType != p.runtimeType) p,
      ];
      if (added.isEmpty) return;
      final FluentGroup next = group.withProviders([...group.providerList, ...added]); // refuses a table name used twice
      _refuseSharedProviders([next], tag: 'FluentDb:addProviders');
      _refuseMixedZones([next], _accountGroups.values, tag: 'FluentDb:addProviders');
      await FluentEngine().dispatch(
        FluentTask(action: FluentDbAction.transaction, dbName: dbName, data: () => _extendDatabase(dbName, before, group, next, added)),
      );
      final List<FluentGroup> config = _lastConfig!;
      config[config.indexWhere((g) => g.dbKey.dbName == dbName)] = next;
      for (final FluentProvider p in added) {
        _refused.remove(p.modelType);
      }
      FluentLog.info('Database "$dbName" got ${added.length} more table(s): ${added.map((p) => p.tableName).join(', ')}.', tag: 'FluentDb:addProviders');
    });
  });

  /// The open group [dbKey] names (the only shared one without it), when it takes more providers.
  FluentGroup _groupToExtend(FluentDbKey? dbKey) {
    final List<FluentGroup> open = [
      for (final FluentGroup g in _lastConfig ?? const <FluentGroup>[])
        if (g is! FluentAccountGroup && _groupedRegistry.containsKey(g.dbKey.dbName) && (dbKey != null ? g.dbKey.dbName == _nameOf(dbKey.dbName) : g is! FluentAccountDatabase)) g,
    ];
    if (open.length != 1) {
      throw FluentLog.raise(
        FluentConfigException(
          dbKey != null ? 'Database "${dbKey.dbName}" is not open, so no provider can be added to it.' : 'addProviders does not know which database is meant: ${open.length} are open.',
          code: dbKey != null || open.isEmpty ? FluentErrorCode.databaseNotOpen : FluentErrorCode.ambiguousProvider,
          hint: open.isEmpty ? 'Open a new database with addGroups([FluentGroup(...)]).' : 'Pass dbKey: one of ${open.map((g) => '"${g.outOfSpace().dbKey.dbName}"').join(', ')}.',
        ),
        tag: 'FluentDb:addProviders',
      );
    }
    final FluentGroup group = open.single;
    if (group is FluentAccountDatabase || (group.readOnly && !group.inMemory)) {
      throw FluentLog.raise(
        FluentConfigException(
          group is FluentAccountDatabase
              ? 'The databases of the account group "${group.group.name}" take their providers from the group; none can be added to one account.'
              : 'Database "${dbKey?.dbName ?? group.outOfSpace().dbKey.dbName}" is read-only, so no table can be added.',
          hint: group is FluentAccountDatabase ? 'Add another account group with addGroups([FluentGroup.account(...)]), or list the provider in the group at init.' : 'Open a writable database for it with addGroups([FluentGroup(...)]).',
        ),
        tag: 'FluentDb:addProviders',
      );
    }
    return group;
  }

  /// Runs while nothing else runs on [dbName]: registers [added], builds the relations of all providers again, syncs the
  /// schema and tells the engine.
  Future<void> _extendDatabase(String dbName, _FluentProviderIndex before, FluentGroup group, FluentGroup next, List<FluentProvider> added) async {
    final FluentConfig config = _lastFluentConfig;
    final Database db = before.all.first.db;
    void buildRelations(FluentGroup g) {
      buildFluentRelationGraph(
        g.providerList,
        foreignKeysEnabled: g.config.enableForeignKeys,
        autoFallback: g.autoRelationFallback,
        indexReferences: g.config.indexReferences ?? config.indexReferences,
        autoRelations: g.config.autoRelations ?? config.autoRelations,
      );
      for (final FluentProvider p in g.providerList) {
        p.refreshSchema();
      }
    }

    _groupedRegistry[dbName] = before._copy();
    try {
      for (final FluentProvider p in added) {
        p
          ..setDbName(dbName)
          ..setDb(db)
          ..registerSelf(_register);
      }
      _warnSharedModelTypes(next);
      buildRelations(next);
      await _syncSchema(db, next, sortedProviders: _getSortedProviders(next.providerList));
    } catch (e, st) {
      _groupedRegistry[dbName] = before;
      buildRelations(group);
      await FluentRelationSchema.keepOneToOneSides(db, group.providerList);
      throw e is FluentException
          ? e
          : FluentSchemaException(
              'The providers could not be added to "$dbName": ${FluentLog.redact('$e')}',
              hint: 'Nothing was changed. Usually a constraint the existing rows violate, or a full disk.',
              cause: e,
              stackTrace: st,
            );
    } finally {
      await FluentEngine().forgetStatements(dbName, db);
    }
    await FluentProviderInternals.detectRowFlagsOf(db, next.providerList);
    added.forEach(FluentAnalyzer().onSchema);
    FluentEngine().setRelationCounts(dbName, {for (final FluentProvider p in next.providerList) p.tableName: p.relationLinks.length});
  }

  /// Stops the engine for the databases of this space: calls already made finish, later ones fail. Without other spaces
  /// the whole engine stops ([FluentEngine.shutdown]); with them only these databases leave it, next to each other.
  Future<void> _stopEngine() async {
    if (FluentSpace._named.isEmpty) {
      final Future<void> stop = FluentEngine().shutdown();
      final Future<void> settled = stop.then<void>((_) {}, onError: (Object _) {});
      FluentSpace._engineStop = settled;
      try {
        await stop;
      } finally {
        if (identical(FluentSpace._engineStop, settled)) FluentSpace._engineStop = null;
      }
      return;
    }
    await Future.wait([for (final String db in List.of(_groupedRegistry.keys)) FluentEngine().detachDatabase(db)]);
    FluentEngine().resumeQueue(space: name); // a pause of the whole space ends with its databases
    if (!FluentSpace._all.any((s) => !identical(s, this) && (s._isInitialized || s._lifecycleRunning > 0))) FluentTuner().stop();
  }

  /// A space made while the engine stops for the app's close waits for the end of it: the stop clears what an open
  /// registers.
  Future<void> _awaitEngineStop() async {
    final Future<void>? stop = FluentSpace._engineStop;
    if (stop == null) return;
    _refuseInsideTask('init'); // the stop waits for that task
    await stop;
  }
}

/// Reads the calling package from [stack] and warns when it is not [name] (debug builds; `spaceName`). A release build
/// has no readable stack, and a wrong name is a risk of clashes, no error.
void _warnOtherPackage(String name, StackTrace stack) {
  final String? caller = fluentCallingPackage('$stack');
  if (caller == null || caller == name) return;
  FluentLog.issue(
    FluentIssueKind.spaceName,
    'FluentSpace("$name") was made by the package "$caller".',
    subject: name,
    tag: 'FluentSpace',
    hint: "Name the space after the package: FluentSpace('$caller'). Two packages with the same space name cannot run in one app. "
        "After a rename keep the data with previousName: '$name'.",
  );
}

/// The package of the frame that called into this library: the first one in [stack] outside it and its companions.
/// `null` when that frame is no package code (a test file, a stack without names).
String? fluentCallingPackage(String stack) {
  for (final String line in stack.split('\n')) {
    if (line.trim().isEmpty || line.startsWith('<') || line.contains('(dart:')) continue;
    final String? package = RegExp(r'\(package:([a-zA-Z0-9_]+)/').firstMatch(line)?.group(1);
    if (const {'fluent_sqflite', 'fluent_sqflite_test', 'fluent_sqflite_background'}.contains(package)) continue;
    return package;
  }
  return null;
}
