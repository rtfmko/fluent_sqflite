// The table and the server of the row version tests: a document with the server's revision, and a server that works as
// `doc/server_contract.md` asks for (or as an old one that knows nothing about versions).
import 'package:fluent_sqflite/src/internal.dart';

class Doc extends FluentStorable with FluentSoftDeletable {
  Doc({this.id, required this.title, this.note, this.rev});

  final int? id;
  final String title;
  final String? note;
  final int? rev;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'note': note, 'rev': rev};

  @override
  List<FluentDbColumn> get tableSchema => [FluentDbColumn.text('title'), FluentDbColumn.text('note'), FluentDbColumn.integer('rev')];

  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(serverVersion: 'rev');

  @override
  String toString() => '$id:$title/$note@$rev';
}

class Docs extends FluentProvider<Doc> with FluentSyncable<Doc> {
  @override
  String get tableName => 'docs';
  @override
  Doc get modelSample => Doc(title: '');
  @override
  Doc fromJson(Map<String, dynamic> j) => Doc(id: j['id'] as int?, title: j['title'] as String, note: j['note'] as String?, rev: j['rev'] as int?);
}

typedef DocRow = ({String title, String? note, int rev});

/// A server that compares versions. [knows] `false`: a server from before, which stores whatever comes last.
class DocServer {
  DocServer({this.knows = true, this.returnsUpdated = true});

  bool knows;

  /// Whether the answer to a push has the stored rows with their new version.
  bool returnsUpdated;

  final Map<int, DocRow> rows = {};
  final Set<int> deleted = {};

  /// The keys of applied changes.
  final Set<String> applied = {};

  /// What arrived, one text per call: `id:title@rev`, `~id@rev` for a trashed row, `-id@rev` for a deletion.
  final List<String> calls = [];

  /// Runs when a push arrived, before it is applied; and after it was applied (a throw: the answer is lost).
  Future<void> Function(int call)? before, after;
  int _call = 0;
  int conflictsAnswered = 0;

  /// The clock of the server, when each row changed or was deleted, and since when it knows its deletions.
  int tick = 1;
  final Map<int, int> changedAt = {};
  int knowsSince = 0;

  /// Conflicts answered though the last change of the row came from this device.
  final List<String> spurious = [];
  final Set<int> byDevice = {};

  /// The idempotency key of the last change of each row, deletions too; none when another device made it.
  final Map<int, String> lastKey = {};

  void _touched(int id, {required bool device, String? key}) {
    changedAt[id] = ++tick;
    key == null ? lastKey.remove(id) : lastKey[id] = key;
    device ? byDevice.add(id) : byDevice.remove(id);
  }

  /// Another device writes a row.
  void write(int id, String title, {String? note}) {
    rows[id] = (title: title, note: note, rev: _next(id));
    deleted.remove(id);
    _touched(id, device: false);
  }

  /// Versions never repeat, also when a row is deleted and created again.
  final Map<int, int> _revs = {};
  int _next(int id) => _revs[id] = (rows[id]?.rev ?? _revs[id] ?? 0) + 1;

  void remove(int id, {bool device = false, String? key}) {
    rows.remove(id);
    deleted.add(id);
    _touched(id, device: device, key: key);
  }

  /// The server forgets its deletions: a device that asks for changes since before now has to start over.
  void forget() {
    knowsSince = ++tick;
    deleted.clear();
  }

  /// The state of the server now; [restore] puts it back.
  void Function() snapshot() {
    final Map<int, DocRow> r = {...rows};
    final Map<int, int> c = {...changedAt}, v = {..._revs};
    final Set<int> d = {...deleted}, b = {...byDevice};
    final Set<String> a = {...applied};
    final Map<int, String> l = {...lastKey};
    final int t = tick, k = knowsSince;
    return () {
      rows..clear()..addAll(r);
      changedAt..clear()..addAll(c);
      _revs..clear()..addAll(v);
      deleted..clear()..addAll(d);
      byDevice..clear()..addAll(b);
      applied..clear()..addAll(a);
      lastKey..clear()..addAll(l);
      tick = t;
      knowsSince = k;
      spurious.clear();
    };
  }

  Doc docOf(int id) => Doc(id: id, title: rows[id]!.title, note: rows[id]!.note, rev: rows[id]!.rev);

  Future<FluentPushResult<Doc>> push(FluentSyncBatch<Doc> b) async {
    final int n = _call++;
    calls.add([
      for (final Doc d in b.changed) '${d.id}:${d.title}@${d.rev}',
      for (final Doc d in b.deleted) '~${d.id}@${d.rev}',
      for (int i = 0; i < b.deletedKeys.length; i++) '-${b.deletedKeys[i]}@${b.deletedVersions[i]}',
    ].join(' '));
    await before?.call(n);
    final List<Doc> updated = [], conflicts = [];
    final List<Object> gone = [];
    // 1. a repeat; 2. the last change of the row is an earlier one of this device; 3. the version.
    bool conflict(int id, Object? version, List<String> earlier) {
      final DocRow? row = rows[id];
      if (!knows || earlier.contains(lastKey[id])) return false;
      if (row == null ? version == null : row.rev == version) return false;
      conflictsAnswered++;
      if (byDevice.contains(id)) spurious.add('$id: $row, sent $version $earlier');
      row == null ? gone.add(id) : conflicts.add(docOf(id));
      return true;
    }

    for (final Doc d in b.changed) {
      final String key = b.idempotencyKey(d)!;
      if (!applied.contains(key)) {
        if (conflict(d.id!, d.rev, b.earlierKeys(d))) continue;
        applied.add(key);
        rows[d.id!] = (title: d.title, note: d.note, rev: _next(d.id!));
        deleted.remove(d.id);
        _touched(d.id!, device: true, key: key);
      }
      if (rows.containsKey(d.id)) updated.add(docOf(d.id!));
    }
    void drop(int id, String key, Object? version, List<String> earlier) {
      if (applied.contains(key) || !rows.containsKey(id) || conflict(id, version, earlier)) return;
      applied.add(key);
      remove(id, device: true, key: key);
    }

    for (final Doc d in b.deleted) {
      drop(d.id!, b.idempotencyKey(d)!, d.rev, b.earlierKeys(d));
    }
    for (int i = 0; i < b.deletedKeys.length; i++) {
      drop(b.deletedKeys[i] as int, b.deletedIdempotencyKeys[i], b.deletedVersions[i], b.deletedEarlierKeys[i]);
    }
    await after?.call(n);
    return knows
        ? FluentPushResult.accepted(updated: returnsUpdated ? updated : const [], conflicts: conflicts, deletedConflicts: gone)
        : FluentPushResult.accepted(updated: returnsUpdated ? updated : const []);
  }

  Future<FluentPullResult<Doc>> pull(FluentPullRequest q) async => FluentPullResult(items: [for (final int id in rows.keys) docOf(id)], deletedKeys: [...deleted], serverTime: FluentClock.now());

  /// The changes since the last pull, [size] rows a page, the deletions with the last one; "start over" when it forgot them.
  Future<FluentPullResult<Doc>> Function(FluentPullRequest) changes({int size = 3}) => (q) async {
    final int since = q.since?.millisecondsSinceEpoch ?? 0;
    if (q.since != null && since < knowsSince) return const FluentPullResult.startOver();
    final int after = q.cursor as int? ?? -1;
    final int now = tick;
    final List<int> ids = [for (final int id in rows.keys.toList()..sort()) if (id > after && changedAt[id]! > since) id];
    final bool more = ids.length > size;
    return FluentPullResult(
      items: [for (final int id in ids.take(size)) docOf(id)],
      deletedKeys: more ? const [] : [for (final int id in deleted) if (changedAt[id]! > since) id],
      hasMore: more,
      cursor: more ? ids[size - 1] : null,
      serverTime: DateTime.fromMillisecondsSinceEpoch(now),
    );
  };
}
