// `settle` returns only after the streams showed what they had to: 40 rounds, since the race it guards against
// (the refresh timer of a watch and settle's own timer in one tick of the Windows clock) hit about one round in ten.
import 'dart:async';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

class _Note extends FluentStorable {
  _Note({this.id});

  final int? id;

  @override
  Map<String, dynamic> buildJson() => {'id': id};
}

class _Notes extends FluentProvider<_Note> {
  @override
  String get tableName => 'notes';

  @override
  _Note get modelSample => _Note();

  @override
  _Note fromCacheJson(Map<String, dynamic> json) => _Note(id: json['id'] as int?);
}

void main() {
  setUpFluentTests();

  test('settle waits for the values and the errors of watch streams', () async {
    for (int i = 1; i <= 40; i++) {
      final FluentTestDb db = FluentTestDb();
      final _Notes notes = _Notes();
      await db.open([notes]);
      bool fail = false;
      int values = 0, errors = 0;
      final StreamSubscription<int> sub = notes
          .watchValue<int>(() async {
            if (fail) throw StateError('boom');
            return notes.count();
          })
          .listen((_) => values++, onError: (Object _) => errors++);
      await db.settle();
      expect((values, errors), (1, 0), reason: 'round $i');
      await notes.save(_Note(id: 1));
      await db.settle();
      expect((values, errors), (2, 0), reason: 'round $i');
      fail = true;
      await notes.save(_Note(id: 2));
      await db.settle();
      expect((values, errors), (2, 1), reason: 'round $i');
      await sub.cancel();
      await db.close();
    }
  }, timeout: const Timeout(Duration(seconds: 60)));
}
