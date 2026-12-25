// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

/// Registration of providers in the registry.
extension _FluentDbLocator on FluentSpace {
  /// Forgets the registered providers and the groups of the last init, without closing anything (test resets and the
  /// `resetOnSchemaError` retry of init).
  void _reset() {
    FluentLog.debug('Resetting registry state: clearing providers and flags.', tag: 'FluentDb:reset');

    _groupedRegistry.clear();
    _setAccountGroups(const []);
    _forgetAccountDbs();
    _lastConfig?.clear();
    _refused.clear();
    _isInitialized = false;
    // The maintenance timers belong to the forgotten databases.
    _trashPurgeTimer?.cancel();
    _optimizeTimer?.cancel();
    _trashPurgeTimer = _optimizeTimer = null;

    FluentLog.debug('Registry state has been fully reset.', tag: 'FluentDb:reset');
  }

  /// Makes [groups] the account groups (by name) and indexes their template providers by model type, provider class
  /// and table name, each mapped to its group.
  void _setAccountGroups(Iterable<FluentAccountGroup> groups) {
    _accountGroups.clear();
    _templateGroup.clear();
    _accountTemplates = _FluentProviderIndex();
    for (final FluentAccountGroup g in groups) {
      _accountGroups[g.name] = g;
      for (final FluentProvider p in g.providerList) {
        _accountTemplates._add(p);
        _templateGroup[p] = g;
      }
    }
  }

  /// Takes the account of the account databases this registry opened (all, or only [only]) off the outbox
  /// (`FluentOutboxCore.accountsByDb`); entries the app or a test set itself stay.
  void _forgetAccountDbs({String? only}) {
    for (final String name in only != null ? [only] : List.of(_accountDbs)) {
      if (_accountDbs.remove(name)) {
        FluentOutboxCore.accountsByDb.remove(name);
        FluentOutboxCore.routedDbs.remove(name);
      }
    }
  }

  /// The account group [name] (the only one when `null`). Fails with `notInitialized` before `init`, and with
  /// `invalidConfiguration` when no account group is declared, [name] is unknown, or several are declared and [name]
  /// is missing.
  FluentAccountGroup _accountGroup(String? name) {
    if (!_isInitialized) {
      throw FluentLog.raise(
        FluentConfigException(
          'No account database can be opened: FluentDb.init has not completed.',
          code: FluentErrorCode.notInitialized,
          hint: "Call FluentDb.init([FluentGroup.account(name: 'user', providers: [...]), ...]) first.",
        ),
        tag: 'FluentAccounts:open',
      );
    }
    final FluentAccountGroup? found = name != null ? _accountGroups[name] : (_accountGroups.length == 1 ? _accountGroups.values.single : null);
    if (found != null) return found;
    final String names = _accountGroups.keys.map((n) => '"$n"').join(', ');
    throw FluentLog.raise(
      FluentConfigException(
        _accountGroups.isEmpty
            ? 'No account group is declared, so no account database can be opened.'
            : name == null
            ? 'Several account groups are declared ($names); the call does not say which one.'
            : 'No account group is named "$name" (declared: $names).',
        hint: _accountGroups.isEmpty ? "Declare one in FluentDb.init: FluentGroup.account(name: 'user', providers: [OrderProvider.new])." : 'Pass group: one of $names.',
      ),
      tag: 'FluentAccounts:open',
    );
  }

  /// Registers [provider] in database [dbName], indexed by model type, provider class and table name.
  ///
  /// Registering the same provider instance again does nothing.
  void _register<T extends FluentStorable>(FluentProvider<T> provider, String dbName) {
    final Type modelType = T;
    final Type providerType = provider.runtimeType;

    if (!_groupedRegistry.putIfAbsent(dbName, _FluentProviderIndex.new)._add(provider)) return;

    FluentLog.debug(
      'Provider registered successfully',
      tag: 'FluentDb:register',
      context: {'provider': providerType.toString(), 'table': provider.tableName, 'model': modelType.toString(), 'dbName': dbName},
    );
  }
}
