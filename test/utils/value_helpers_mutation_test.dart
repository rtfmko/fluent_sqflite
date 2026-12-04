// Mutation-driven tests of the value helpers: sanitizer errors, locale codec, value keys, filter arguments, long lists.
@Timeout(Duration(seconds: 20))
library;

import 'dart:ui';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:flutter_test/flutter_test.dart';

class _Plain {
  _Plain(this.n);
  final int n;
  @override
  String toString() => 'plain';
}

void main() {
  const FluentTableConfig config = FluentTableConfig();

  Matcher unsupported([String? text]) => throwsA(isA<FluentArgumentException>().having((e) => e.code, 'code', FluentErrorCode.unsupportedValue).having((e) => e.message, 'message', text == null ? anything : contains(text)));

  group('FluentSqlSanitizer names what it refuses', () {
    test('NaN names the column, else the table, else "unknown"', () {
      expect(() => FluentSqlSanitizer.sanitize(value: double.nan, config: config, tableName: 'items', key: 'price'), unsupported('"price"'));
      expect(() => FluentSqlSanitizer.sanitize(value: double.nan, config: config, tableName: 'items'), unsupported('"items"'));
      expect(() => FluentSqlSanitizer.sanitize(value: double.nan, config: config), unsupported('"unknown"'));
      expect(() => FluentSqlSanitizer.sanitize(value: Object(), config: config, tableName: 'items'), unsupported('"items"'));
      expect(() => FluentSqlSanitizer.sanitize(value: Object(), config: config), unsupported('"unknown"'));
      expect(() => FluentSqlSanitizer.sanitize(value: Object(), config: config, tableName: 'items', key: 'price'), unsupported('"price"'));
    });

    test('a refused text value names the table only when there is one', () {
      expect(() => FluentSqlSanitizer.checkStored('x\uD800', null, tableName: 'items', key: 'name'), unsupported('table "items"'));
      expect(() => FluentSqlSanitizer.checkStored('x\uD800', null, key: 'name'), throwsA(isA<FluentArgumentException>().having((e) => e.message, 'message', isNot(contains('table')))));
      expect(() => FluentSqlSanitizer.checkStored('abc', FluentDbDataType.integer, tableName: 'items', key: 'qty'), unsupported('table "items"'));
      expect(() => FluentSqlSanitizer.checkStored('abc', FluentDbDataType.real, key: 'qty'), throwsA(isA<FluentArgumentException>().having((e) => e.message, 'message', allOf(contains('REAL'), isNot(contains('table "'))))));
    });

    test('a lone surrogate is found, a valid pair is not', () {
      FluentSqlSanitizer.checkStored('😀 ok', null, key: 'k'); // a valid pair
      expect(() => FluentSqlSanitizer.checkStored('\uDC00\uDC00', null, key: 'k'), unsupported('surrogate'), reason: 'two low surrogates are no pair');
      expect(() => FluentSqlSanitizer.checkStored('\uD800a', null, key: 'k'), unsupported('surrogate'));
      expect(() => FluentSqlSanitizer.checkStored('\uD800', null, key: 'k'), unsupported('surrogate'));
    });
  });

  group('locale codec', () {
    Locale decode(String s) => FluentTypeCodecs.decode('locale', s)! as Locale;

    test('language, script and region are read in that order; later duplicates and odd parts are ignored', () {
      expect(decode('zh-Hant-TW').toLanguageTag(), 'zh-Hant-TW');
      expect(decode('en-US').toLanguageTag(), 'en-US');
      expect(decode('sr_Latn').scriptCode, 'Latn');
      expect(decode('zh-Hant-Hans').scriptCode, 'Hant', reason: 'the first script wins');
      expect(decode('en-US-GB').countryCode, 'US', reason: 'the first region wins');
      expect(decode('en-US-Latn').scriptCode, isNull, reason: 'a script after the region is not one');
      expect(decode('en-abcde').countryCode, isNull, reason: 'a part of 5 letters is no region');
      expect(decode('en-419').countryCode, '419');
    });
  });

  group('fluentValueKey', () {
    test('equal values share a key and plain types add no identity; other objects do', () {
      for (final Object v in [1, 1.5, 'a', true, DateTime.utc(2020), const Duration(seconds: 1), Brightness.dark, BigInt.from(5)]) {
        expect(fluentValueKey(v), isNot(contains('#')), reason: '${v.runtimeType}');
      }
      expect(fluentValueKey(null), isNot(contains('#')));
      expect(fluentValueKey(_Plain(1)), contains('#'));
      expect(fluentValueKey(_Plain(1)), isNot(fluentValueKey(_Plain(1))), reason: 'two objects that print the same are not equal');
      expect(fluentValueKey(['a', 1]), fluentValueKey(['a', 1]), reason: 'equal lists share a key');
      expect(fluentValueKey(['a,b']), isNot(fluentValueKey(['a', 'b'])));
      expect(fluentValueKey(1), isNot(fluentValueKey('1')));
    });
  });

  group('FluentFilterArgs.concat', () {
    test('values without known columns stay without columns, columns of either side are kept', () {
      final List<Object?> plain = FluentFilterArgs.concat([1], FluentFilterArgs([2]));
      expect((plain as FluentFilterArgs).columns, isEmpty);
      expect(plain.raw, [1, 2]);
      final List<Object?> mixed = FluentFilterArgs.concat([1], FluentFilterArgs([2], ['b']));
      expect((mixed as FluentFilterArgs).columns, [null, 'b']);
      expect(FluentFilterArgs.concat(FluentFilterArgs([1], ['a']), [2]), isA<FluentFilterArgs>().having((a) => a.columns, 'columns', ['a', null]));
    });
  });

  group('long lists', () {
    test('a list of exactly the limit stays a plain condition, one more is deferred', () {
      final List<Object> max = List<Object>.generate(FluentFilterInternals.maxListArguments, (i) => i);
      final List<Object> over = [...max, -1];
      expect(FluentFilter.notInList('id', max).deferred, isEmpty);
      expect(FluentFilter.inList('id', max).deferred, isEmpty);
      expect(FluentFilter.notInList('id', over).deferred, isNotEmpty);
      expect(FluentFilter.inList('id', over).deferred, isNotEmpty);
    });
  });
}
