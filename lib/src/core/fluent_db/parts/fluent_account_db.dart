// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../fluent_db.dart';

/// The calls of [FluentDb] by model class, bound to one place: a space ([FluentSpace]) or one account of it
/// ([FluentAccountDb]). Each is the same `FluentDb` call with that `space:` and `account:`.
abstract base class _FluentCalls {
  /// The space of every call.
  FluentSpace get _space;

  /// The account of every call; `null`: the active one.
  String? get _account;

  /// [FluentDb.findById] in this place.
  Future<T?> findById<T extends FluentStorable>(Object? id, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.findById<T>(id, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: _account, space: _space);

  /// [FluentDb.findByIds] in this place.
  Future<List<T>> findByIds<T extends FluentStorable>(Iterable<Object?> ids, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.findByIds<T>(ids, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: _account, space: _space);

  /// [FluentDb.find] in this place.
  Future<List<T>> find<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.find<T>(where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: _account, space: _space);

  /// [FluentDb.findPage] in this place.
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
  }) => FluentDb.findPage<T>(where: where, orderBy: orderBy, descending: descending, limit: limit, after: after, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: _account, space: _space);

  /// [FluentDb.watch] in this place.
  Stream<List<T>> watch<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
    Duration? refreshAfter,
  }) => FluentDb.watch<T>(where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, refreshAfter: refreshAfter, account: _account, space: _space);

  /// [FluentDb.watchById] in this place.
  Stream<T?> watchById<T extends FluentStorable>(Object? id, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy(), Duration? refreshAfter}) => FluentDb.watchById<T>(id, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, refreshAfter: refreshAfter, account: _account, space: _space);

  /// [FluentDb.findFirst] in this place.
  Future<T?> findFirst<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findFirst<T>(where: where, orderBy: orderBy, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: _account, space: _space);

  /// [FluentDb.findLast] in this place.
  Future<T?> findLast<T extends FluentStorable>({
    FluentFilter? where,
    String? orderBy,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findLast<T>(where: where, orderBy: orderBy, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: _account, space: _space);

  /// [FluentDb.findAll] in this place.
  Future<List<T>> findAll<T extends FluentStorable>({
    String? orderBy,
    int? limit,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findAll<T>(orderBy: orderBy, limit: limit, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: _account, space: _space);

  /// [FluentDb.count] in this place.
  Future<int> count<T extends FluentStorable>({FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.count<T>(where: where, includeExpired: includeExpired, policy: policy, account: _account, space: _space);

  /// [FluentDb.exists] in this place.
  Future<bool> exists<T extends FluentStorable>(Object? id, {bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.exists<T>(id, includeExpired: includeExpired, policy: policy, account: _account, space: _space);

  /// [FluentDb.existsWhere] in this place.
  Future<bool> existsWhere<T extends FluentStorable>(FluentFilter where, {bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.existsWhere<T>(where, includeExpired: includeExpired, policy: policy, account: _account, space: _space);

  /// [FluentDb.findMaps] in this place.
  Future<List<Map<String, dynamic>>> findMaps<T extends FluentStorable>({
    FluentFilter? where,
    List<String>? columns,
    bool distinct = false,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findMaps<T>(where: where, columns: columns, distinct: distinct, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, policy: policy, account: _account, space: _space);

  /// [FluentDb.pluck] in this place.
  Future<List<V>> pluck<T extends FluentStorable, V>(String column, {
    FluentFilter? where,
    bool distinct = false,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.pluck<T, V>(column, where: where, distinct: distinct, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, policy: policy, account: _account, space: _space);

  /// [FluentDb.search] in this place.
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
  }) => FluentDb.search<T>(text, where: where, prefix: prefix, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: _account, space: _space);

  /// [FluentDb.sum] in this place.
  Future<num> sum<T extends FluentStorable>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.sum<T>(column, where: where, includeExpired: includeExpired, policy: policy, account: _account, space: _space);

  /// [FluentDb.avg] in this place.
  Future<double?> avg<T extends FluentStorable>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.avg<T>(column, where: where, includeExpired: includeExpired, policy: policy, account: _account, space: _space);

  /// [FluentDb.min] in this place.
  Future<V?> min<T extends FluentStorable, V>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.min<T, V>(column, where: where, includeExpired: includeExpired, policy: policy, account: _account, space: _space);

  /// [FluentDb.max] in this place.
  Future<V?> max<T extends FluentStorable, V>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.max<T, V>(column, where: where, includeExpired: includeExpired, policy: policy, account: _account, space: _space);

  /// [FluentDb.countDistinct] in this place.
  Future<int> countDistinct<T extends FluentStorable>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.countDistinct<T>(column, where: where, includeExpired: includeExpired, policy: policy, account: _account, space: _space);

  /// [FluentDb.aggregate] in this place.
  Future<List<Map<String, dynamic>>> aggregate<T extends FluentStorable>({
    required Map<String, FluentAggregate> values,
    List<String> groupBy = const [],
    FluentFilter? where,
    FluentFilter? having,
    String? orderBy,
    int? limit,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.aggregate<T>(values: values, groupBy: groupBy, where: where, having: having, orderBy: orderBy, limit: limit, includeExpired: includeExpired, policy: policy, account: _account, space: _space);

  /// [FluentDb.watchValue] in this place.
  Stream<R> watchValue<T extends FluentStorable, R>(Future<R> Function() query, {List<Type> alsoOn = const [], Duration? refreshAfter}) => FluentDb.watchValue<T, R>(query, alsoOn: alsoOn, refreshAfter: refreshAfter, account: _account, space: _space);

  /// [FluentDb.rawQuery] in this place.
  Future<List<Map<String, dynamic>>> rawQuery<T extends FluentStorable>(String sql, {List<Object?>? arguments, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.rawQuery<T>(sql, arguments: arguments, policy: policy, account: _account, space: _space);

  /// [FluentDb.execute] in this place.
  Future<int> execute<T extends FluentStorable>(String sql, {List<Object?>? arguments, Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.execute<T>(sql, arguments: arguments, tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.save] in this place.
  Future<FluentSaveResult> save<T extends FluentStorable>(T item, {
    FluentSaveStrategy strategy = FluentSaveStrategy.upsert,
    List<String>? conflictOn,
    FluentRelationSyncMode? relationSync,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.save<T>(item, strategy: strategy, conflictOn: conflictOn, relationSync: relationSync, tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.saveAll] in this place.
  Future<FluentSaveResult> saveAll<T extends FluentStorable>(Iterable<T> items, {
    FluentSaveStrategy strategy = FluentSaveStrategy.upsert,
    List<String>? conflictOn,
    FluentRelationSyncMode? relationSync,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.saveAll<T>(items, strategy: strategy, conflictOn: conflictOn, relationSync: relationSync, tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.update] in this place.
  Future<int> update<T extends FluentStorable>(T item, {
    bool withRelations = false,
    FluentRelationSyncMode syncMode = FluentRelationSyncMode.preserveLocal,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.update<T>(item, withRelations: withRelations, syncMode: syncMode, tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.updateAll] in this place.
  Future<int> updateAll<T extends FluentStorable>(Iterable<T> items, {
    bool withRelations = false,
    FluentRelationSyncMode syncMode = FluentRelationSyncMode.preserveLocal,
    Object? tag,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.updateAll<T>(items, withRelations: withRelations, syncMode: syncMode, tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.updateById] in this place.
  Future<int> updateById<T extends FluentStorable>(Object? id, Map<String, Object?> fields, {bool includeExpired = false, Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.updateById<T>(id, fields, includeExpired: includeExpired, tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.updateWhere] in this place.
  Future<int> updateWhere<T extends FluentStorable>(FluentFilter where, Map<String, Object?> fields, {bool includeExpired = false, Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.updateWhere<T>(where, fields, includeExpired: includeExpired, tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.delete] in this place.
  Future<int> delete<T extends FluentStorable>(T item, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.delete<T>(item, tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.deleteAll] in this place.
  Future<int> deleteAll<T extends FluentStorable>(Iterable<T> items, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.deleteAll<T>(items, tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.deleteById] in this place.
  Future<int> deleteById<T extends FluentStorable>(Object? id, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.deleteById<T>(id, tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.deleteWhere] in this place.
  Future<int> deleteWhere<T extends FluentStorable>(FluentFilter where, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.deleteWhere<T>(where, tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.trash] in this place.
  FluentTrash<T> trash<T extends FluentSoftDeletable>() => FluentDb.trash<T>(account: _account, space: _space);

  /// [FluentDb.withTrash] in this place.
  FluentWithTrash<T> withTrash<T extends FluentSoftDeletable>() => FluentDb.withTrash<T>(account: _account, space: _space);

  /// [FluentDb.clearExpired] in this place.
  Future<int> clearExpired<T extends FluentStorable>({Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.clearExpired<T>(tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.clearTable] in this place.
  Future<int> clearTable<T extends FluentStorable>({Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) => FluentDb.clearTable<T>(tag: tag, policy: policy, account: _account, space: _space);

  /// [FluentDb.loadRelations] in this place.
  Future<T> loadRelations<T extends FluentRelations>(T item, {List<String> names = const [], int maxDepth = 1}) => FluentDb.loadRelations<T>(item, names: names, maxDepth: maxDepth, account: _account, space: _space);

  /// [FluentDb.countRelated] in this place.
  Future<int> countRelated<T extends FluentRelations>(T item, String name) => FluentDb.countRelated<T>(item, name, account: _account, space: _space);

  /// [FluentDb.findRelated] in this place.
  Future<List<R>> findRelated<T extends FluentRelations, R extends FluentStorable>(T item, String name, {
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => FluentDb.findRelated<T, R>(item, name, where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: _account, space: _space);

  /// [FluentDb.findParents] in this place.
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
  }) => FluentDb.findParents<P>(item, via: via, where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy, account: _account, space: _space);

  /// [FluentDb.attach] in this place.
  Future<void> attach<T extends FluentRelations>(T item, String name, List<FluentStorable> related, {FluentStorable Function(FluentStorable related)? link}) => FluentDb.attach<T>(item, name, related, link: link, account: _account, space: _space);

  /// [FluentDb.detach] in this place.
  Future<void> detach<T extends FluentRelations>(T item, String name, List<FluentStorable> related) => FluentDb.detach<T>(item, name, related, account: _account, space: _space);

  /// [FluentDb.keepFile] in this place.
  Future<String> keepFile<T extends FluentStorable>(String path) => FluentDb.keepFile<T>(path, account: _account, space: _space);

  /// [FluentDb.fileOf] in this place.
  Future<File?> fileOf<T extends FluentStorable>(String? value) => FluentDb.fileOf<T>(value, account: _account, space: _space);

  /// [FluentDb.syncWithServer] in this place.
  Future<FluentSyncResult<T>> syncWithServer<T extends FluentStorable>({
    FluentSyncStrategy strategy = FluentSyncStrategy.full,
    Future<FluentPushResult<T>> Function(FluentSyncBatch<T> batch)? onPush,
    Future<FluentPullResult<T>> Function(FluentPullRequest request)? onPull,
    Future<String> Function(FluentUpload upload)? onUpload,
    FluentFilter? where,
    int? batchSize = 500,
    FluentConflictPolicy<T> conflicts = const FluentConflictPolicy.keepLocal(),
    FluentRemoteDeleteBehavior remoteDeletes = FluentRemoteDeleteBehavior.auto,
    FluentRelationSyncMode? relationSync,
    int retries = 0,
    Duration retryDelay = const Duration(seconds: 1),
  }) => FluentDb.syncWithServer<T>(strategy: strategy, onPush: onPush, onPull: onPull, onUpload: onUpload, where: where, batchSize: batchSize, conflicts: conflicts, remoteDeletes: remoteDeletes, relationSync: relationSync, retries: retries, retryDelay: retryDelay, account: _account, space: _space);

  /// [FluentDb.refresh] in this place.
  Future<FluentSyncResult<T>> refresh<T extends FluentStorable>() => FluentDb.refresh<T>(account: _account, space: _space);

  /// [FluentDb.applyLive] in this place.
  Future<FluentSyncResult<T>> applyLive<T extends FluentStorable>({
    List<T> items = const [],
    List<Object> deletedKeys = const [],
    DateTime? serverTime,
    FluentConflictPolicy<T>? conflicts,
    FluentRemoteDeleteBehavior? remoteDeletes,
  }) => FluentDb.applyLive<T>(items: items, deletedKeys: deletedKeys, serverTime: serverTime, conflicts: conflicts, remoteDeletes: remoteDeletes, account: _account, space: _space);

  /// [FluentDb.watchSyncStatus] in this place.
  Stream<FluentSyncStatus> watchSyncStatus<T extends FluentStorable>() => FluentDb.watchSyncStatus<T>(account: _account, space: _space);

  /// [FluentDb.pendingChanges] in this place.
  Future<int> pendingChanges<T extends FluentStorable>({FluentFilter? where}) => FluentDb.pendingChanges<T>(where: where, account: _account, space: _space);

  /// [FluentDb.rejectedChanges] in this place.
  Future<List<FluentRejectedChange<T>>> rejectedChanges<T extends FluentStorable>() => FluentDb.rejectedChanges<T>(account: _account, space: _space);

  /// [FluentDb.retryRejected] in this place.
  Future<int> retryRejected<T extends FluentStorable>({List<Object>? keys}) => FluentDb.retryRejected<T>(keys: keys, account: _account, space: _space);

  /// [FluentDb.dropRejected] in this place.
  Future<bool> dropRejected<T extends FluentStorable>(Object key, {T? server}) => FluentDb.dropRejected<T>(key, server: server, account: _account, space: _space);

  /// [FluentDb.watchRemote] in this place.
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
  }) => FluentDb.watchRemote<T>(fetch: fetch, where: where, orderBy: orderBy, limit: limit, store: store, source: source, maxAge: maxAge, retries: retries, retryDelay: retryDelay, clearCacheOn: clearCacheOn, keepWatching: keepWatching, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, relationSync: relationSync, policy: policy, account: _account, space: _space);
}

/// The calls of [FluentDb] bound to one account ([FluentDb.of]): each runs in [accountId]'s database without
/// switching the active account, like the same `FluentDb` call with `account: accountId`. Tables of the shared zone
/// are not affected by the account.
///
/// ```dart
/// final FluentAccountDb u7 = FluentDb.of('u7');
/// await u7.save(Order(total: 5));
/// final List<Order> orders = await u7.find<Order>();
/// ```
final class FluentAccountDb extends _FluentCalls {
  FluentAccountDb._(this._space, this.accountId);

  @override
  final FluentSpace _space;

  @override
  String get _account => accountId;

  /// The account every call of this handle runs in.
  final String accountId;

  /// [FluentDb.transaction] in [accountId].
  Future<R> transaction<R>(Future<R> Function() action) => _space.transaction<R>(action, account: accountId);

  /// Never shows the id (it may be personal data).
  @override
  String toString() => 'FluentAccountDb(${FluentAccountIds.label(accountId)})';
}
