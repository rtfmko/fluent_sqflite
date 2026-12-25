// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

import 'package:meta/meta.dart' show internal;

import '../internal.dart';

/// Makes a new provider for one account's database: a provider constructor such as `OrderProvider.new`.
typedef FluentProviderFactory = FluentProvider Function();

/// Tables that every signed-in account has on its own: one database file per account, made the first time the account
/// uses it. Declared once with [FluentGroup.account] and passed to `FluentDb.init` next to the shared groups.
///
/// A provider instance belongs to one database, so the group lists provider constructors: each account's database gets
/// its own instances. The group itself opens no file at `init`; an account's file is opened (created, migrated) when
/// that account is first used. Its file name is `<name>_<short hash of the account id>.db`, so the id (often personal
/// data) is never part of a file name.
///
/// [providerList] holds one instance of each provider (made once, never opened): the library reads table names and
/// model types from them. A model type belongs either to the shared groups or to one account group, never both.
///
/// ```dart
/// FluentGroup.account(name: 'user', providers: [OrderProvider.new, CartItemProvider.new])
/// ```
final class FluentAccountGroup extends FluentGroup {
  /// Declares the per-account tables [providers] (provider constructors) under [name]. The other settings are those of
  /// [FluentGroup] and apply to the database of every account; [inMemory] keeps each account's database in memory
  /// (tests). [FluentGroup.account] builds the same.
  FluentAccountGroup({
    required String name,
    required Iterable<FluentProviderFactory> providers,
    FluentDbConfig config = const FluentDbConfig(),
    String? directory,
    FluentColumnRemoval removedColumns = FluentColumnRemoval.archive,
    Duration? archiveRetention = const Duration(days: 30),
    int historyLimit = 100,
    bool resetOnSchemaError = false,
    FluentRelationType autoRelationFallback = FluentRelationType.manyToMany,
    bool inMemory = false,
    FluentMigrationPlanCallback? onMigrationPlan,
  }) : this._(
         name,
         List<FluentProviderFactory>.unmodifiable(providers),
         config: config,
         directory: directory,
         removedColumns: removedColumns,
         archiveRetention: archiveRetention,
         historyLimit: historyLimit,
         resetOnSchemaError: resetOnSchemaError,
         autoRelationFallback: autoRelationFallback,
         inMemory: inMemory,
         onMigrationPlan: onMigrationPlan,
       );

  FluentAccountGroup._(
    this.name,
    this.providers, {
    required super.config,
    required super.directory,
    required super.removedColumns,
    required super.archiveRetention,
    required super.historyLimit,
    required super.resetOnSchemaError,
    required super.autoRelationFallback,
    required super.inMemory,
    required super.onMigrationPlan,
    this.space = '',
  }) : super(dbKey: FluentDbKey(name), providerList: [for (final FluentProviderFactory make in providers) make()]);

  /// The space the databases of the accounts belong to (`''`: the app).
  @internal
  final String space;

  /// This group in [space].
  @internal
  FluentAccountGroup withSpace(String space) => _copy(space: space);

  /// The name of the group: the first part of each account's file name (`<name>_<short hash>.db`). Letters, digits
  /// and `_` only.
  final String name;

  /// The provider constructors: each account's database calls every one once.
  final List<FluentProviderFactory> providers;

  /// The database name (file name without `.db`) of [accountId]'s database of this group: `<name>_<short hash>`.
  /// Fails with [FluentErrorCode.invalidArgument] for an empty id.
  String dbNameOf(String accountId) {
    FluentAccountIds.check(accountId, tag: 'FluentAccounts:open');
    return '${space.isEmpty ? '' : '$space/'}${name}_${FluentAccountIds.short(accountId)}';
  }

  /// Whether [dbName] has the shape of a database name of this group (`<name>_` and a short hash): a shared group with
  /// such a name could take an account's file.
  @internal
  bool ownsDbName(String dbName) => RegExp('^${RegExp.escape(name)}_[0-9a-f]{${FluentAccountIds.shortLength}}\$').hasMatch(dbName);

  /// The group of [accountId]'s database: new provider instances from [providers], this group's settings, the file
  /// name of [dbNameOf]. Fails with [FluentErrorCode.invalidConfiguration] when a constructor returns an instance that
  /// is used already (each database needs its own) or a provider of another class or table than the first time.
  @internal
  FluentAccountDatabase forAccount(String accountId) {
    final String dbName = dbNameOf(accountId);
    final List<FluentProvider> made = [];
    final List<FluentProvider> templates = providerList.toList(growable: false);
    for (int i = 0; i < providers.length; i++) {
      final FluentProvider p = providers[i]();
      final FluentProvider template = templates[i];
      final String? problem = identical(p, template) || made.any((m) => identical(m, p))
          ? 'returns the same instance every time'
          : p.runtimeType != template.runtimeType || p.tableName != template.tableName
          ? 'returned ${p.runtimeType} (table "${p.tableName}") after ${template.runtimeType} (table "${template.tableName}")'
          : null;
      if (problem != null) {
        throw FluentLog.raise(
          FluentConfigException(
            'Provider ${i + 1} of account group "$name" $problem; each account database needs new instances of the same providers.',
            hint: 'List provider constructors: FluentGroup.account(name: \'$name\', providers: [${template.runtimeType}.new, ...]).',
          ),
          tag: 'FluentAccounts:open',
        );
      }
      made.add(p);
    }
    return FluentAccountDatabase._(
      this,
      accountId,
      dbKey: FluentDbKey(dbName),
      providerList: made,
      config: config,
      directory: directory,
      removedColumns: removedColumns,
      archiveRetention: archiveRetention,
      historyLimit: historyLimit,
      resetOnSchemaError: resetOnSchemaError,
      autoRelationFallback: autoRelationFallback,
      inMemory: inMemory,
      onMigrationPlan: onMigrationPlan,
    );
  }

  /// A copy with the given settings replaced (same [name] and [providers]); `readOnly` is ignored: an account's
  /// database is always written.
  @override
  FluentAccountGroup copyWith({
    FluentDbConfig? config,
    Object? directory = _keep,
    bool? readOnly,
    FluentColumnRemoval? removedColumns,
    Object? archiveRetention = _keep,
    int? historyLimit,
    bool? resetOnSchemaError,
    FluentRelationType? autoRelationFallback,
    bool? inMemory,
    Object? onMigrationPlan = _keep,
  }) => _copy(
    config: config,
    directory: directory,
    removedColumns: removedColumns,
    archiveRetention: archiveRetention,
    historyLimit: historyLimit,
    resetOnSchemaError: resetOnSchemaError,
    autoRelationFallback: autoRelationFallback,
    inMemory: inMemory,
    onMigrationPlan: onMigrationPlan,
  );

  FluentAccountGroup _copy({
    FluentDbConfig? config,
    Object? directory = _keep,
    FluentColumnRemoval? removedColumns,
    Object? archiveRetention = _keep,
    int? historyLimit,
    bool? resetOnSchemaError,
    FluentRelationType? autoRelationFallback,
    bool? inMemory,
    Object? onMigrationPlan = _keep,
    String? space,
  }) => FluentAccountGroup._(
    name,
    providers,
    config: config ?? this.config,
    directory: identical(directory, _keep) ? this.directory : directory as String?,
    removedColumns: removedColumns ?? this.removedColumns,
    archiveRetention: identical(archiveRetention, _keep) ? this.archiveRetention : archiveRetention as Duration?,
    historyLimit: historyLimit ?? this.historyLimit,
    resetOnSchemaError: resetOnSchemaError ?? this.resetOnSchemaError,
    autoRelationFallback: autoRelationFallback ?? this.autoRelationFallback,
    inMemory: inMemory ?? this.inMemory,
    onMigrationPlan: identical(onMigrationPlan, _keep) ? this.onMigrationPlan : onMigrationPlan as FluentMigrationPlanCallback?,
    space: space ?? this.space,
  );

  /// "Keep the current value" in [copyWith].
  static const Object _keep = Object();

  @override
  String toString() => 'FluentAccountGroup{name: $name, providerCount: ${providers.length}, config: $config}';
}

/// The database of one account in one [FluentAccountGroup] (internal): built by [FluentAccountGroup.forAccount] and
/// opened like any group; it remembers its group and account, so `restart` opens it as an account database again.
final class FluentAccountDatabase extends FluentGroup {
  FluentAccountDatabase._(
    this.group,
    this.accountId, {
    required super.dbKey,
    required super.providerList,
    required super.config,
    required super.directory,
    required super.removedColumns,
    required super.archiveRetention,
    required super.historyLimit,
    required super.resetOnSchemaError,
    required super.autoRelationFallback,
    required super.inMemory,
    required super.onMigrationPlan,
  });

  /// The account group this database belongs to.
  final FluentAccountGroup group;

  /// The account this database belongs to (never logged: see `FluentAccountIds.label`).
  final String accountId;

  /// A copy with the given settings replaced (same providers, group and account); `readOnly` is ignored.
  @override
  FluentAccountDatabase copyWith({
    FluentDbConfig? config,
    Object? directory = _keep,
    bool? readOnly,
    FluentColumnRemoval? removedColumns,
    Object? archiveRetention = _keep,
    int? historyLimit,
    bool? resetOnSchemaError,
    FluentRelationType? autoRelationFallback,
    bool? inMemory,
    Object? onMigrationPlan = _keep,
  }) => FluentAccountDatabase._(
    group,
    accountId,
    dbKey: dbKey,
    providerList: providerList,
    config: config ?? this.config,
    directory: identical(directory, _keep) ? this.directory : directory as String?,
    removedColumns: removedColumns ?? this.removedColumns,
    archiveRetention: identical(archiveRetention, _keep) ? this.archiveRetention : archiveRetention as Duration?,
    historyLimit: historyLimit ?? this.historyLimit,
    resetOnSchemaError: resetOnSchemaError ?? this.resetOnSchemaError,
    autoRelationFallback: autoRelationFallback ?? this.autoRelationFallback,
    inMemory: inMemory ?? this.inMemory,
    onMigrationPlan: identical(onMigrationPlan, _keep) ? this.onMigrationPlan : onMigrationPlan as FluentMigrationPlanCallback?,
  );

  /// "Keep the current value" in [copyWith].
  static const Object _keep = Object();

  /// Shows the account's short hash, never its id.
  @override
  String toString() => 'FluentAccountDatabase{${dbKey.dbName}, ${FluentAccountIds.label(accountId)}, group: ${group.name}}';
}
