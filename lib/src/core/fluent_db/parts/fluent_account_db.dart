// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

/// The calls of [FluentDb] bound to one account ([FluentDb.of]): each runs in [accountId]'s database without
/// switching the active account, like the same `FluentDb` call with `account: accountId`. Tables of the shared zone
/// are not affected by the account.
///
/// ```dart
/// final FluentAccountDb u7 = FluentDb.of('u7');
/// await u7.save(Order(total: 5));
/// final List<Order> orders = await u7.find<Order>();
/// ```
final class FluentAccountDb {
  FluentAccountDb._(this.accountId);

  /// The account every call of this handle runs in.
  final String accountId;

  /// [FluentDb.findById] in [accountId].
  Future<T?> findById<T extends FluentStorable>(Object? id, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.findById<T>(id, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.findByIds] in [accountId].
  Future<List<T>> findByIds<T extends FluentStorable>(Iterable<Object?> ids, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.findByIds<T>(ids, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.find] in [accountId].
  Future<List<T>> find<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.find<T>(where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.findPage] in [accountId].
  Future<FluentPage<T>> findPage<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    bool descending = false,
    int limit = 50,
    FluentCursor? after,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findPage<T>(where: where, orderBy: orderBy, descending: descending, limit: limit, after: after, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.watch] in [accountId].
  Stream<List<T>> watch<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.watch<T>(where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.watchById] in [accountId].
  Stream<T?> watchById<T extends FluentStorable>(Object? id, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.watchById<T>(id, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.findFirst] in [accountId].
  Future<T?> findFirst<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findFirst<T>(where: where, orderBy: orderBy, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.findLast] in [accountId].
  Future<T?> findLast<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findLast<T>(where: where, orderBy: orderBy, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.findAll] in [accountId].
  Future<List<T>> findAll<T extends FluentStorable>({
    String? orderBy,
    int? limit,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findAll<T>(orderBy: orderBy, limit: limit, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.count] in [accountId].
  Future<int> count<T extends FluentStorable>({FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.count<T>(where: where, includeExpired: includeExpired, policy: policy, account: accountId);

  /// [FluentDb.exists] in [accountId].
  Future<bool> exists<T extends FluentStorable>(Object? id, {bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.exists<T>(id, includeExpired: includeExpired, policy: policy, account: accountId);

  /// [FluentDb.existsWhere] in [accountId].
  Future<bool> existsWhere<T extends FluentStorable>(FluentFilter where, {bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.existsWhere<T>(where, includeExpired: includeExpired, policy: policy, account: accountId);

  /// [FluentDb.findMaps] in [accountId].
  Future<List<Map<String, dynamic>>> findMaps<T extends FluentStorable>({
    FluentFilter? where,
    List<String>? columns,
    bool distinct = false,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findMaps<T>(where: where, columns: columns, distinct: distinct, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, policy: policy, account: accountId);

  /// [FluentDb.pluck] in [accountId].
  Future<List<V>> pluck<T extends FluentStorable, V>(String column, {
    FluentFilter? where,
    bool distinct = false,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.pluck<T, V>(column, where: where, distinct: distinct, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, policy: policy, account: accountId);

  /// [FluentDb.search] in [accountId].
  Future<List<T>> search<T extends FluentStorable>(String text, {
    FluentFilter? where,
    bool prefix = true,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.search<T>(text, where: where, prefix: prefix, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.sum] in [accountId].
  Future<num> sum<T extends FluentStorable>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.sum<T>(column, where: where, includeExpired: includeExpired, policy: policy, account: accountId);

  /// [FluentDb.avg] in [accountId].
  Future<double?> avg<T extends FluentStorable>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.avg<T>(column, where: where, includeExpired: includeExpired, policy: policy, account: accountId);

  /// [FluentDb.min] in [accountId].
  Future<V?> min<T extends FluentStorable, V>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.min<T, V>(column, where: where, includeExpired: includeExpired, policy: policy, account: accountId);

  /// [FluentDb.max] in [accountId].
  Future<V?> max<T extends FluentStorable, V>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.max<T, V>(column, where: where, includeExpired: includeExpired, policy: policy, account: accountId);

  /// [FluentDb.countDistinct] in [accountId].
  Future<int> countDistinct<T extends FluentStorable>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.countDistinct<T>(column, where: where, includeExpired: includeExpired, policy: policy, account: accountId);

  /// [FluentDb.aggregate] in [accountId].
  Future<List<Map<String, dynamic>>> aggregate<T extends FluentStorable>({
    required Map<String, FluentAggregate> values,
    List<String> groupBy = const [],
    FluentFilter? where,
    FluentFilter? having,
    String? orderBy,
    int? limit,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.aggregate<T>(values: values, groupBy: groupBy, where: where, having: having, orderBy: orderBy, limit: limit, includeExpired: includeExpired, policy: policy, account: accountId);

  /// [FluentDb.watchValue] in [accountId].
  Stream<R> watchValue<T extends FluentStorable, R>(Future<R> Function() query, {List<Type> alsoOn = const []}) => FluentDb.watchValue<T, R>(query, alsoOn: alsoOn, account: accountId);

  /// [FluentDb.rawQuery] in [accountId].
  Future<List<Map<String, dynamic>>> rawQuery<T extends FluentStorable>(String sql, {List<Object?>? arguments, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.rawQuery<T>(sql, arguments: arguments, policy: policy, account: accountId);

  /// [FluentDb.execute] in [accountId].
  Future<int> execute<T extends FluentStorable>(String sql, {List<Object?>? arguments, Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.execute<T>(sql, arguments: arguments, tag: tag, policy: policy, account: accountId);

  /// [FluentDb.save] in [accountId].
  Future<FluentSaveResult> save<T extends FluentStorable>(T item, {
    FluentSaveStrategy strategy = FluentSaveStrategy.upsert,
    List<String>? conflictOn,
    FluentRelationSyncMode? relationSync,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.save<T>(item, strategy: strategy, conflictOn: conflictOn, relationSync: relationSync, tag: tag, policy: policy, account: accountId);

  /// [FluentDb.saveAll] in [accountId].
  Future<FluentSaveResult> saveAll<T extends FluentStorable>(Iterable<T> items, {
    FluentSaveStrategy strategy = FluentSaveStrategy.upsert,
    List<String>? conflictOn,
    FluentRelationSyncMode? relationSync,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.saveAll<T>(items, strategy: strategy, conflictOn: conflictOn, relationSync: relationSync, tag: tag, policy: policy, account: accountId);

  /// [FluentDb.update] in [accountId].
  Future<int> update<T extends FluentStorable>(T item, {
    bool withRelations = false,
    FluentRelationSyncMode syncMode = FluentRelationSyncMode.preserveLocal,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.update<T>(item, withRelations: withRelations, syncMode: syncMode, tag: tag, policy: policy, account: accountId);

  /// [FluentDb.updateAll] in [accountId].
  Future<int> updateAll<T extends FluentStorable>(Iterable<T> items, {
    bool withRelations = false,
    FluentRelationSyncMode syncMode = FluentRelationSyncMode.preserveLocal,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.updateAll<T>(items, withRelations: withRelations, syncMode: syncMode, tag: tag, policy: policy, account: accountId);

  /// [FluentDb.updateById] in [accountId].
  Future<int> updateById<T extends FluentStorable>(Object? id, Map<String, Object?> fields, {bool includeExpired = false, Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.updateById<T>(id, fields, includeExpired: includeExpired, tag: tag, policy: policy, account: accountId);

  /// [FluentDb.updateWhere] in [accountId].
  Future<int> updateWhere<T extends FluentStorable>(FluentFilter where, Map<String, Object?> fields, {bool includeExpired = false, Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.updateWhere<T>(where, fields, includeExpired: includeExpired, tag: tag, policy: policy, account: accountId);

  /// [FluentDb.delete] in [accountId].
  Future<int> delete<T extends FluentStorable>(T item, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.delete<T>(item, tag: tag, policy: policy, account: accountId);

  /// [FluentDb.deleteAll] in [accountId].
  Future<int> deleteAll<T extends FluentStorable>(Iterable<T> items, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.deleteAll<T>(items, tag: tag, policy: policy, account: accountId);

  /// [FluentDb.deleteById] in [accountId].
  Future<int> deleteById<T extends FluentStorable>(Object? id, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.deleteById<T>(id, tag: tag, policy: policy, account: accountId);

  /// [FluentDb.deleteWhere] in [accountId].
  Future<int> deleteWhere<T extends FluentStorable>(FluentFilter where, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.deleteWhere<T>(where, tag: tag, policy: policy, account: accountId);

  /// [FluentDb.trash] in [accountId].
  FluentTrash<T> trash<T extends FluentSoftDeletable>() => FluentDb.trash<T>(account: accountId);

  /// [FluentDb.withTrash] in [accountId].
  FluentWithTrash<T> withTrash<T extends FluentSoftDeletable>() => FluentDb.withTrash<T>(account: accountId);

  /// [FluentDb.clearExpired] in [accountId].
  Future<int> clearExpired<T extends FluentStorable>({Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.clearExpired<T>(tag: tag, policy: policy, account: accountId);

  /// [FluentDb.clearTable] in [accountId].
  Future<int> clearTable<T extends FluentStorable>({Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.clearTable<T>(tag: tag, policy: policy, account: accountId);

  /// [FluentDb.loadRelations] in [accountId].
  Future<T> loadRelations<T extends FluentRelations>(T item, {List<String> names = const [], int maxDepth = 1}) => FluentDb.loadRelations<T>(item, names: names, maxDepth: maxDepth, account: accountId);

  /// [FluentDb.countRelated] in [accountId].
  Future<int> countRelated<T extends FluentRelations>(T item, String name) => FluentDb.countRelated<T>(item, name, account: accountId);

  /// [FluentDb.findRelated] in [accountId].
  Future<List<R>> findRelated<T extends FluentRelations, R extends FluentStorable>(T item, String name, {
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findRelated<T, R>(item, name, where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.findParents] in [accountId].
  Future<List<P>> findParents<P extends FluentRelations>(FluentStorable item, {
    String? via,
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findParents<P>(item, via: via, where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: accountId);

  /// [FluentDb.attach] in [accountId].
  Future<void> attach<T extends FluentRelations>(T item, String name, List<FluentStorable> related, {FluentStorable Function(FluentStorable related)? link}) => FluentDb.attach<T>(item, name, related, link: link, account: accountId);

  /// [FluentDb.detach] in [accountId].
  Future<void> detach<T extends FluentRelations>(T item, String name, List<FluentStorable> related) => FluentDb.detach<T>(item, name, related, account: accountId);

  /// [FluentDb.syncWithServer] in [accountId].
  Future<FluentSyncResult<T>> syncWithServer<T extends FluentStorable>({
    FluentSyncStrategy strategy = FluentSyncStrategy.full,
    Future<FluentPushResult<T>> Function(FluentSyncBatch<T> batch)? onPush,
    Future<FluentPullResult<T>> Function(FluentPullRequest request)? onPull,
    FluentFilter? where,
    int? batchSize = 500,
    FluentConflictPolicy<T> conflicts = const FluentConflictPolicy.keepLocal(),
    FluentRemoteDeleteBehavior remoteDeletes = FluentRemoteDeleteBehavior.auto,
    FluentRelationSyncMode? relationSync,
    int retries = 0,
    Duration retryDelay = const Duration(seconds: 1),
  }) => FluentDb.syncWithServer<T>(strategy: strategy, onPush: onPush, onPull: onPull, where: where, batchSize: batchSize, conflicts: conflicts, remoteDeletes: remoteDeletes, relationSync: relationSync, retries: retries, retryDelay: retryDelay, account: accountId);

  /// [FluentDb.watchSyncStatus] in [accountId].
  Stream<FluentSyncStatus> watchSyncStatus<T extends FluentStorable>() => FluentDb.watchSyncStatus<T>(account: accountId);

  /// [FluentDb.pendingChanges] in [accountId].
  Future<int> pendingChanges<T extends FluentStorable>({FluentFilter? where}) => FluentDb.pendingChanges<T>(where: where, account: accountId);

  /// [FluentDb.watchRemote] in [accountId].
  Stream<FluentRemoteEvent<T>> watchRemote<T extends FluentStorable>({
    required Future<FluentRemoteResponse<T>> Function() fetch,
    FluentFilter? where,
    String? orderBy,
    int? limit,
    FluentRemoteStore store = FluentRemoteStore.merge,
    FluentRemoteSource source = FluentRemoteSource.cacheThenRemote,
    Duration? maxAge,
    int retries = 0,
    Duration retryDelay = const Duration(milliseconds: 500),
    Set<int> clearCacheOn = const {},
    bool keepWatching = true,
    bool includeExpired = true,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    FluentRelationSyncMode? relationSync,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.watchRemote<T>(fetch: fetch, where: where, orderBy: orderBy, limit: limit, store: store, source: source, maxAge: maxAge, retries: retries, retryDelay: retryDelay, clearCacheOn: clearCacheOn, keepWatching: keepWatching, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, relationSync: relationSync, policy: policy, account: accountId);

  /// [FluentDb.transaction] in [accountId].
  Future<R> transaction<R>(Future<R> Function() action) => FluentDb.transaction<R>(action, account: accountId);

  /// Never shows the id (it may be personal data).
  @override
  String toString() => 'FluentAccountDb(${FluentAccountIds.label(accountId)})';
}
