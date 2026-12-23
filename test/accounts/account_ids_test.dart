// The internal key of a copy set aside by `signIn(fresh: true)` (drain key): it must survive sqflite on iOS, which cuts
// a text at the first NUL (FMDB binds a C string), and keys written by dev.7 / dev.8 (with a NUL) must still be read.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:flutter_test/flutter_test.dart';

/// What sqflite on iOS stores of [text]: everything before the first NUL.
String cutAtNul(String text) {
  final int at = text.indexOf('\u0000');
  return at < 0 ? text : text.substring(0, at);
}

void main() {
  group('drain keys', () {
    test('a new key holds no NUL, so a C-string cut keeps it whole', () {
      for (final String id in ['a', 'user@example.com', 'ü', 'x y']) {
        final String key = FluentAccountIds.drainKey(id, 1);
        expect(key.contains('\u0000'), isFalse, reason: 'key of "$id"');
        expect(cutAtNul(key), key);
        expect(cutAtNul(key), isNot(id), reason: 'the cut key must not read as the plain id');
      }
    });

    test('two splits of one id give distinct keys, also after the cut', () {
      final Set<String> cut = {for (int g = 1; g <= 5; g++) cutAtNul(FluentAccountIds.drainKey('a', g))};
      expect(cut, hasLength(5));
      expect(cut, isNot(contains('a')));
    });

    test('parsing: public id, generation, label, recognition', () {
      final String key = FluentAccountIds.drainKey('a', 12);
      expect(FluentAccountIds.isDrainKey(key), isTrue);
      expect(FluentAccountIds.publicId(key), 'a');
      expect(FluentAccountIds.generationOf(key), 12);
      expect(FluentAccountIds.label(key), contains('earlier sign-in 12'));
      expect(FluentAccountIds.isDrainKey('a'), isFalse);
      expect(FluentAccountIds.publicId('a'), 'a');
      expect(FluentAccountIds.generationOf('a'), 0);
      expect(() => FluentAccountIds.check(key), returnsNormally);
    });

    test('keys written by dev.7 / dev.8 (separator NUL) are still recognised', () {
      const String legacy = 'a\u0000drain3';
      expect(FluentAccountIds.isDrainKey(legacy), isTrue);
      expect(FluentAccountIds.publicId(legacy), 'a');
      expect(FluentAccountIds.generationOf(legacy), 3);
      expect(FluentAccountIds.label(legacy), contains('earlier sign-in 3'));
      expect(() => FluentAccountIds.check(legacy), returnsNormally);
      expect(FluentAccountIds.drainKey('a', 3), isNot(legacy), reason: 'new keys never use the NUL');
    });

    test('a new user id cannot hold NUL or SOH (not even a drain-key shape), so it never clashes', () {
      for (final String id in ['x\u0000y', 'x\u0001y', 'a\u0001drain1x', 'a\u0000drain1x', '\u0001', 'a\u0001drain1', 'a\u0000drain1', '']) {
        expect(() => FluentAccountIds.checkNew(id), throwsA(isA<FluentArgumentException>()), reason: 'id ${id.codeUnits}');
      }
      expect(FluentAccountIds.isDrainKey('adrain1'), isFalse);
    });

    test('a stored id may hold SOH (accounts made before SOH was the separator); NUL only in a drain key', () {
      for (final String id in ['x\u0001y', '\u0001', 'a\u0001drain1x']) {
        expect(() => FluentAccountIds.check(id), returnsNormally, reason: 'id ${id.codeUnits}');
        expect(FluentAccountIds.isDrainKey(id), isFalse);
        expect(FluentAccountIds.publicId(id), id);
      }
      for (final String id in ['x\u0000y', 'a\u0000drain1x', '', ' ']) {
        expect(() => FluentAccountIds.check(id), throwsA(isA<FluentArgumentException>()), reason: 'id ${id.codeUnits}');
      }
    });
  });
}
