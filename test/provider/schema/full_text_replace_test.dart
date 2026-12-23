// dev.8.2 audit L3: a raw `INSERT OR REPLACE` deletes the old row without firing the delete trigger of the full-text
// index (`recursive_triggers` is off), so the index keeps the old words.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

import 'full_text_test.dart' show Doc, DocProvider;

void main() {
  setUpFluentTests();

  test('after a raw INSERT OR REPLACE the old words are not found', () async {
    final FluentTestDb db = FluentTestDb(name: 'fts_replace_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    final DocProvider docs = DocProvider();
    await db.open([docs]);
    addTearDown(db.close);
    await docs.save(Doc(id: 1, title: 'zebra'));
    await docs.execute("INSERT OR REPLACE INTO docs (id, title, body, views) VALUES (1, 'giraffe', '', 0)");

    final List<Doc> old = await docs.find(where: FluentFilter.search('zebra'));
    final List<Doc> fresh = await docs.find(where: FluentFilter.search('giraffe'));
    // ignore: avoid_print
    print('[dev82] search zebra -> ${[for (final Doc d in old) d.title]}, giraffe -> ${[for (final Doc d in fresh) d.title]}');
    expect(old, isEmpty, reason: 'the row with "zebra" is gone');
    expect(fresh, hasLength(1));
  });

  test('every statement that replaces rows rebuilds the index, also inside a transaction; replace() does not count', () async {
    final FluentTestDb db = FluentTestDb(name: 'fts_replace2_${DateTime.now().microsecondsSinceEpoch}', persistent: true);
    final DocProvider docs = DocProvider();
    await db.open([docs]);
    addTearDown(db.close);
    await docs.save(Doc(id: 1, title: 'zebra'));
    Future<int> found(String word) async => (await docs.find(where: FluentFilter.search(word))).length;

    await docs.execute("REPLACE INTO docs (id, title, body, views) VALUES (1, 'otter', '', 0)");
    expect([await found('zebra'), await found('otter')], [0, 1]);
    await docs.save(Doc(id: 2, title: 'heron'));
    await FluentDb.transaction(() => docs.execute('UPDATE OR REPLACE docs SET id = 1 WHERE id = 2'));
    expect([await found('otter'), await found('heron')], [0, 1]);
    await docs.execute("UPDATE docs SET title = replace(title, 'heron', 'crane')");
    expect([await found('heron'), await found('crane')], [0, 1]);
  });
}
