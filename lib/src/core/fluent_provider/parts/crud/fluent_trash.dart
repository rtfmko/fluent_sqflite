// Copyright 2026 RTFM. All rights reserved.
// Use of this source code is governed by an Apache-2.0 license that can be
// found in the LICENSE file.

part of '../../fluent_provider.dart';

/// Which rows reads see: the live ones (default), the live and the trashed ones ([FluentWithTrash]), or only the
/// trashed ones ([FluentTrash]). Carried by the zone of the call, so every read method follows it without a parameter.
enum _TrashScope {
  live,
  all,
  only;

  static final Object _key = Object();

  /// The scope of the current call.
  static _TrashScope get current => Zone.current[_key] as _TrashScope? ?? live;

  /// Runs [body] with this scope.
  R run<R>(R Function() body) => runZoned(body, zoneValues: {_key: this});
}

/// The provider a trash call runs on: of [account] when given (its closed database is opened first).
typedef _TrashFind<T extends FluentStorable> = FutureOr<FluentProvider<T>> Function(String? account);

/// Makes a trash stream on the provider of its call ([empty]: what it emits when nobody is signed in any more).
typedef _TrashFollow<T extends FluentStorable> = Stream<R> Function<R>(Stream<R> Function(FluentProvider<T> p) open, R Function()? empty);

/// Runs [op] on what [find] gives: at once when nothing has to open, so the call order is kept.
Future<R> _onTrashProvider<T extends FluentStorable, R>(_TrashFind<T> find, String? account, Future<R> Function(FluentProvider<T> p) op) => Future.sync(() {
  final FutureOr<FluentProvider<T>> found = find(account);
  return found is FluentProvider<T> ? op(found) : found.then(op);
});

extension _FluentTrashTarget<T extends FluentStorable> on FluentProvider<T> {
  FutureOr<FluentProvider<T>> _inAccount(String? account) => account == null ? this : FluentDbInternals.providerInAccount(this, account).then((other) => other ?? this);
}

/// The trash and the trash-inclusive reads of models with [FluentSoftDeletable] — they exist only for such models.
extension FluentTrashAccess<T extends FluentSoftDeletable> on FluentProvider<T> {
  /// The trash: the soft-deleted rows — list, count, watch, restore, delete for good, empty.
  ///
  /// ```dart
  /// final List<Note> trashed = await notes.trash.find(orderBy: 'deleted_at DESC');
  /// await notes.trash.restore(note);
  /// await notes.trash.empty(olderThan: const Duration(days: 30));
  /// ```
  FluentTrash<T> get trash => FluentTrash<T>._(_inAccount, <R>(Stream<R> Function(FluentProvider<T> p) open, R Function()? empty) => open(this));

  /// Reads that see the live and the trashed rows: every read method of the provider (`find`, `findById`, `count`,
  /// `watch`, aggregates, ...).
  ///
  /// ```dart
  /// final Note? any = await notes.withTrash.findById(id); // also when it is in the trash
  /// ```
  FluentWithTrash<T> get withTrash => FluentWithTrash<T>._(_inAccount, <R>(Stream<R> Function(FluentProvider<T> p) open, R Function()? empty) => open(this));
}

/// The trash of a soft-delete table (see [FluentTrashAccess.trash]).
class FluentTrash<T extends FluentSoftDeletable> {
  FluentTrash._(this._find, this._follow);

  /// The provider, looked up per call: a lookup error (`FluentDb.trash<T>()` of an unregistered model) arrives
  /// through the Future / Stream of the call, never at `trash` itself.
  final _TrashFind<T> _find;
  final _TrashFollow<T> _follow;

  Future<R> _call<R>(Future<R> Function(FluentProvider<T> p) op, [String? account]) => _onTrashProvider<T, R>(_find, account, op);

  /// The trashed models matching [where].
  Future<List<T>> find({
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => _call((p) => _TrashScope.only.run(() => p.find(where: where, orderBy: orderBy, limit: limit, offset: offset, relations: relations, maxDepth: maxDepth, policy: policy)));

  /// The number of trashed rows matching [where].
  Future<int> count({FluentFilter? where, ExecutionPolicy policy = const ExecutionPolicy()}) => _call((p) => _TrashScope.only.run(() => p.count(where: where, policy: policy)));

  /// The trashed models now and after every change (a trash screen).
  Stream<List<T>> watch({FluentFilter? where, String? orderBy, int? limit, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _guardedStream(() => _follow<List<T>>((p) => _TrashScope.only.run(() => p.watch(where: where, orderBy: orderBy, limit: limit, relations: relations, maxDepth: maxDepth, policy: policy)), () => <T>[]));

  /// Brings [item] back from the trash (with the owned rows deleted together with it) and clears `item.deletedAt`;
  /// returns 1 or 0. A row whose owner is still in the trash stays there (0, reported as a `trashStays` issue).
  ///
  /// `item.deletedAt` follows the stored row once the write is committed: inside a `FluentDb.transaction` that rolls
  /// back, the model keeps its stamp.
  ///
  /// ```dart
  /// if (await notes.trash.restore(note) == 1) print('back: ${note.isDeleted}'); // false
  /// ```
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<int> restore(T item, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) => _call((p) {
    final Object? id = item.primaryKeyValue;
    if (id == null) return Future<int>.value(0);
    return p._run<int>(FluentDbAction.restore, data: [item], helper: TableHelper(arguments: [id]), policy: policy, tag: tag);
  }, account);

  /// Brings the row with key [id] back from the trash (see [restore]); returns 1 or 0.
  Future<int> restoreById(Object? id, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) async =>
      id == null ? 0 : await _call((p) => p._run<int>(FluentDbAction.restore, helper: TableHelper(arguments: [id]), policy: policy, tag: tag));

  /// Brings the trashed rows matching [where] back (see [restore]); returns their number.
  Future<int> restoreWhere(FluentFilter where, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) async =>
      _call((p) => p._run<int>(FluentDbAction.restore, helper: p._helperFor(where), policy: policy, tag: tag));

  /// Removes [item] permanently — live or trashed; returns 1 or 0. Follows the relation rules and leaves sync
  /// tombstones like every permanent delete (see [FluentRemove]).
  /// [account] runs the call in that account's database (see [FluentDb.signIn]); ignored for shared tables.
  Future<int> deleteForever(T item, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy(), String? account}) =>
      _call((p) => p._removeItems([item], hard: true, tag: tag, policy: policy), account);

  /// Removes the row with key [id] permanently; returns 1 or 0.
  Future<int> deleteForeverById(Object? id, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) async =>
      id == null ? 0 : await _call((p) => p._remove(TableHelper(arguments: [id]), hard: true, tag: tag, policy: policy));

  /// Removes every row matching [where] permanently (live or trashed); returns their number.
  Future<int> deleteForeverWhere(FluentFilter where, {Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) async =>
      _call((p) => p._remove(p._helperFor(where), hard: true, tag: tag, policy: policy));

  /// Empties the trash: removes rows trashed more than [olderThan] ago for good (default: `trashRetention` of the
  /// table, else of the database, else `FluentConfig.trashRetention`; [Duration.zero] removes all of them). Returns
  /// their number. Also runs by itself (`FluentConfig.trashPurgeInterval`).
  ///
  /// Syncable tables: a row whose deletion was not pushed yet stays until `syncWithServer` pushed it; the owned
  /// syncable children removed with the purged rows leave tombstones.
  Future<int> empty({Duration? olderThan, Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) async =>
      _call((p) => p._purgeTrash(olderThan: olderThan, tag: tag, policy: policy));
}

/// Reads of a soft-delete table that see the live and the trashed rows (see [FluentTrashAccess.withTrash]).
class FluentWithTrash<T extends FluentSoftDeletable> {
  FluentWithTrash._(this._find, this._follow);

  /// The provider, looked up per call (see [FluentTrash]).
  final _TrashFind<T> _find;
  final _TrashFollow<T> _follow;

  Future<R> _all<R>(Future<R> Function(FluentProvider<T> p) read) => _onTrashProvider<T, R>(_find, null, (p) => _TrashScope.all.run(() => read(p)));

  Stream<R> _allStream<R>(Stream<R> Function(FluentProvider<T> p) read, R Function()? empty) => _guardedStream(() => _follow<R>((p) => _TrashScope.all.run(() => read(p)), empty));

  /// See [FluentRead.findById].
  Future<T?> findById(Object? id, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.findById(id, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.findByIds].
  Future<List<T>> findByIds(Iterable<Object?> ids, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.findByIds(ids, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.find].
  Future<List<T>> find({
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => _all((p) => p.find(where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.findFirst].
  Future<T?> findFirst({FluentFilter? where, String? orderBy, bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.findFirst(where: where, orderBy: orderBy, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.findLast].
  Future<T?> findLast({FluentFilter? where, String? orderBy, bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.findLast(where: where, orderBy: orderBy, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.findPage].
  Future<FluentPage<T>> findPage({
    FluentFilter? where,
    String? orderBy,
    bool descending = false,
    int limit = 50,
    FluentCursor? after,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => _all(
    (p) => p.findPage(where: where, orderBy: orderBy, descending: descending, limit: limit, after: after, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy),
  );

  /// See [FluentRead.count].
  Future<int> count({FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.count(where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentRead.exists].
  Future<bool> exists(Object? id, {bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) => _all((p) => p.exists(id, includeExpired: includeExpired, policy: policy));

  /// See [FluentRead.existsWhere].
  Future<bool> existsWhere(FluentFilter where, {bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.existsWhere(where, includeExpired: includeExpired, policy: policy));

  /// See [FluentRead.findMaps].
  Future<List<Map<String, dynamic>>> findMaps({
    FluentFilter? where,
    List<String>? columns,
    bool distinct = false,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => _all((p) => p.findMaps(where: where, columns: columns, distinct: distinct, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, policy: policy));

  /// See [FluentRead.pluck].
  Future<List<V>> pluck<V>(
    String column, {
    FluentFilter? where,
    bool distinct = false,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => _all((p) => p.pluck<V>(column, where: where, distinct: distinct, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, policy: policy));

  /// See [FluentAggregates.countDistinct].
  Future<int> countDistinct(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.countDistinct(column, where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentAggregates.aggregate].
  Future<List<Map<String, dynamic>>> aggregate({
    required Map<String, FluentAggregate> values,
    List<String> groupBy = const [],
    FluentFilter? where,
    FluentFilter? having,
    String? orderBy,
    int? limit,
    bool includeExpired = false,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => _all((p) => p.aggregate(values: values, groupBy: groupBy, where: where, having: having, orderBy: orderBy, limit: limit, includeExpired: includeExpired, policy: policy));

  /// See [FluentRead.findAll].
  Future<List<T>> findAll({String? orderBy, int? limit, bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.findAll(orderBy: orderBy, limit: limit, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy));

  /// See [FluentRead.search].
  Future<List<T>> search(
    String text, {
    FluentFilter? where,
    bool prefix = true,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => _all(
    (p) => p.search(text, where: where, prefix: prefix, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy),
  );

  /// See [FluentAggregates.sum].
  Future<num> sum(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.sum(column, where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentAggregates.avg].
  Future<double?> avg(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.avg(column, where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentAggregates.min].
  Future<V?> min<V>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.min<V>(column, where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentAggregates.max].
  Future<V?> max<V>(String column, {FluentFilter? where, bool includeExpired = false, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _all((p) => p.max<V>(column, where: where, includeExpired: includeExpired, policy: policy));

  /// See [FluentWatch.watch].
  Stream<List<T>> watch({
    FluentFilter? where,
    String? orderBy,
    int? limit,
    int? offset,
    bool includeExpired = false,
    FluentLoad relations = FluentLoad.eager,
    int maxDepth = 1,
    ExecutionPolicy policy = const ExecutionPolicy(),
  }) => _allStream<List<T>>((p) => p.watch(where: where, orderBy: orderBy, limit: limit, offset: offset, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy), () => <T>[]);

  /// See [FluentWatch.watchById].
  Stream<T?> watchById(Object? id, {bool includeExpired = false, FluentLoad relations = FluentLoad.eager, int maxDepth = 1, ExecutionPolicy policy = const ExecutionPolicy()}) =>
      _allStream<T?>((p) => p.watchById(id, includeExpired: includeExpired, relations: relations, maxDepth: maxDepth, policy: policy), () => null);
}

/// The trash purge for any provider (the library runs it for every soft-delete table).
extension _FluentTrashPurge<T extends FluentStorable> on FluentProvider<T> {
  /// Permanently removes rows soft-deleted more than [olderThan] ago (default: the resolved `trashRetention`).
  Future<int> _purgeTrash({Duration? olderThan, Object? tag, ExecutionPolicy policy = const ExecutionPolicy()}) async {
    if (_softDeleteColumn == null) return 0;
    final Duration period = olderThan ?? _trashRetention;
    return _run<int>(FluentDbAction.purgeDeleted, helper: TableHelper(value: period), policy: policy, tag: tag);
  }
}

/// [open] as a stream whose synchronous errors (a provider lookup) arrive as stream errors.
Stream<R> _guardedStream<R>(Stream<R> Function() open) {
  try {
    return open();
  } catch (e, s) {
    return Stream<R>.error(e, s);
  }
}

/// `FluentDb.trash<T>()`: the trash of the provider [resolve] finds when a call runs.
// ignore: library_private_types_in_public_api
FluentTrash<T> fluentLazyTrash<T extends FluentSoftDeletable>(_TrashFind<T> find, _TrashFollow<T> follow) => FluentTrash<T>._(find, follow);

/// `FluentDb.withTrash<T>()`: reads with trash of the provider [resolve] finds when a call runs.
// ignore: library_private_types_in_public_api
FluentWithTrash<T> fluentLazyWithTrash<T extends FluentSoftDeletable>(_TrashFind<T> find, _TrashFollow<T> follow) => FluentWithTrash<T>._(find, follow);
