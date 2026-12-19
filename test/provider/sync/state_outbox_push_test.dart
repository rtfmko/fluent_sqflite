// The outbox bookkeeping of a state-route push is set-based: the records of a batch are inserted with one multi-row
// INSERT per chunk and marked sent / failed with one UPDATE per chunk (it was one statement per record each).
// Only the attempt update (it carries each record's version) and the row's `synced_version` stay per row.
@Timeout(Duration(seconds: 30))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class Obj extends FluentStorable {
  Obj({this.id, this.title = ''});
  final int? id;
  final String title;
  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title};
}

class Objs extends FluentProvider<Obj> with FluentSyncable<Obj> {
  @override
  String get tableName => 'objs';
  @override
  Obj get modelSample => Obj();
  @override
  Obj fromJson(Map<String, dynamic> json) => Obj(id: json['id'] as int?, title: json['title'] as String);
}

void main() {
  setUpFluentTests();
  late FluentStatementCounter sql;
  late FluentTestDb db;
  late Objs objs;

  setUp(() async {
    sql = FluentStatementCounter.install();
    db = FluentTestDb(name: 'state_outbox_push', persistent: true);
    objs = Objs();
    await db.open([objs]);
  });
  tearDown(() async {
    sql.uninstall();
    await db.close();
  });

  Future<List<Map<String, Object?>>> outbox() => objs.db.rawQuery("SELECT row_key, status, attempts, last_error FROM __fluent_outbox WHERE kind = 'row' ORDER BY CAST(row_key AS INTEGER)");

  Future<void> push(int n, {List<Object> rejected = const []}) async {
    await objs.saveAll([for (int i = 1; i <= n; i++) Obj(id: i, title: 't$i')]);
    await db.settle();
    sql.reset();
    await objs.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => FluentPushResult.accepted(rejected: rejected));
    await db.settle();
  }

  int count(String prefix) => sql.statements.where((s) => s.contains(prefix)).length;

  test('a push of 1 000 rows sends 2 outbox statements per row at most, not 4', () async {
    await push(1000);
    expect(count('INSERT OR IGNORE INTO __fluent_outbox'), lessThanOrEqualTo(6), reason: 'one multi-row INSERT per chunk of 225 keys, two batches of 500');
    expect(count("SET status = 'sent'"), lessThanOrEqualTo(2), reason: 'one UPDATE per chunk of keys');
    expect(sql.count, lessThan(2100), reason: '${sql.count} statements for 1 000 rows');
    final List<Map<String, Object?>> rows = await outbox();
    expect(rows, hasLength(1000));
    expect(rows.every((r) => r['status'] == 'sent' && r['attempts'] == 1), isTrue);
  });

  test('rejected keys are failed, the others sent; one row, the first and the last of a chunk', () async {
    await push(1000, rejected: [1, 500, 1000]);
    final List<Map<String, Object?>> rows = await outbox();
    expect(rows.where((r) => r['status'] == 'failed').map((r) => r['row_key']).toList(), ['1', '500', '1000']);
    expect(rows.where((r) => r['status'] == 'failed').every((r) => r['last_error'] == 'rejected by the server'), isTrue);
    expect(rows.where((r) => r['status'] == 'sent'), hasLength(997));
    expect(count("SET status = 'failed'"), 2, reason: 'one per batch of 500 that has a rejected key');
  });

  test('a record that was sent before and changed again starts a new attempt count (1), a waiting one counts up', () async {
    await push(40);
    await objs.saveAll([for (int i = 1; i <= 40; i++) Obj(id: i, title: 'again$i')]);
    await db.settle();
    await objs.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => const FluentPushResult.accepted(rejected: [5]));
    final List<Map<String, Object?>> rows = await outbox();
    expect(rows, hasLength(40));
    expect(rows.firstWhere((r) => r['row_key'] == '5')['status'], 'failed');
    expect(rows.firstWhere((r) => r['row_key'] == '6')['status'], 'sent');
    expect(rows.every((r) => r['attempts'] == 1), isTrue);
  });

  test('a deletion is recorded as sent too, in its own kind', () async {
    await push(5);
    await objs.deleteById(2);
    await db.settle();
    await objs.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => const FluentPushResult.accepted());
    final List<Map<String, Object?>> del = await objs.db.rawQuery("SELECT status FROM __fluent_outbox WHERE kind = 'delete'");
    expect(del.map((r) => r['status']), ['sent']);
  });

  test('an empty push sends no outbox statement', () async {
    await db.settle();
    sql.reset();
    await objs.syncWithServer(strategy: FluentSyncStrategy.push, onPush: (_) async => const FluentPushResult.accepted());
    expect(count('__fluent_outbox'), 0);
  });
}
