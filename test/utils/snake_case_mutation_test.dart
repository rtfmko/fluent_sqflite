// The word rule of table and column names, found missing by mutation testing.
@Timeout(Duration(seconds: 20))
library;

import 'package:fluent_sqflite/src/internal.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('FluentUtils.toSnakeCase', () {
    const Map<String, String> cases = {
      ' Name': 'name',
      '<Note>': 'note',
      '  user name ': 'user_name',
    };
    cases.forEach((String input, String expected) {
      test('"$input" becomes "$expected"', () => expect(FluentUtils.toSnakeCase(input), expected));
    });
  });

  group('FluentUtils.legacySnakeCase (the 1.x rule, only used to adopt old names)', () {
    const Map<String, String> cases = {
      'Item_Name': 'item_name',
    };
    cases.forEach((String input, String expected) {
      test('"$input" becomes "$expected"', () => expect(FluentUtils.legacySnakeCase(input), expected));
    });
  });
}
