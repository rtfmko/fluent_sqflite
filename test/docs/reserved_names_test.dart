// doc/models.md "Reserved member names" lists exactly the member names a model shares with the library (read from the
// checked-in API snapshot), and a model may keep such a name for its column.
@Timeout(Duration(seconds: 20))
library;

import 'dart:io';

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter_test/flutter_test.dart';

const Set<String> _types = {'FluentStorable', 'FluentTimestamps', 'FluentSoftDeletable', 'FluentRelations', 'FluentActiveRecords', 'FluentTrashRecords', 'FluentRelationRecords'};

/// The instance member names of [_types] in test/docs/api_snapshot.txt.
Set<String> _members() {
  final Set<String> names = {};
  bool wanted = false;
  for (final String line in File('test/docs/api_snapshot.txt').readAsLinesSync()) {
    if (!line.startsWith('  ')) {
      final String? type = RegExp(r'(?:class|mixin|extension) (\w+)').firstMatch(line)?.group(1);
      wanted = _types.contains(type);
      continue;
    }
    final String member = line.trim();
    if (!wanted || member.startsWith('@') || member.startsWith('static ') || _types.any((t) => member.startsWith('$t(') || member.startsWith('$t.'))) continue;
    // A getter / setter names itself; a method is the last word before its parameters (type parameters cut off).
    String head = member.split('(').first;
    if (head.endsWith('>')) {
      int depth = 0;
      for (int i = head.length - 1; i >= 0; i--) {
        if (head[i] == '>') depth++;
        if (head[i] == '<' && --depth == 0) {
          head = head.substring(0, i);
          break;
        }
      }
    }
    final String? name = RegExp(r'\b(?:get|set) (\w+)').firstMatch(member)?.group(1) ?? RegExp(r'(\w+)$').firstMatch(head)?.group(1);
    if (name != null) names.add(name);
  }
  return names;
}

class Setting extends FluentStorable {
  Setting({this.id, required this.settingKey});

  final int? id;
  final String settingKey; // stored as "key", a reserved member name

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'key': settingKey};
}

void main() {
  setUpFluentTests();

  test('the documented names are the members of the model types', () {
    final String doc = File('doc/models.md').readAsStringSync().replaceAll('\r\n', '\n');
    final String section = doc.substring(doc.indexOf('## Reserved member names'), doc.indexOf('## Calls on the model'));
    final Set<String> documented = {
      for (final String row in section.split('\n').where((l) => l.startsWith('|')))
        for (final RegExpMatch m in RegExp(r'`(\w+)`').allMatches(row.split('|')[2])) m[1]!,
    };
    expect(documented, _members());
  });

  test('a column may have a reserved name when the Dart member has another', () async {
    final FluentProvider<Setting> settings = FluentProvider<Setting>.table('settings',
        sample: Setting(settingKey: ''), fromJson: (json) => Setting(id: json['id'] as int?, settingKey: json['key'] as String));
    final FluentTestDb db = FluentTestDb();
    await db.open([settings]);
    addTearDown(db.close);
    await settings.save(Setting(settingKey: 'theme'));
    expect((await settings.find(where: FluentFilter.eq('key', 'theme'))).single.settingKey, 'theme');
  });
}
