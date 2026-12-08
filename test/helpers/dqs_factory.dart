// ignore_for_file: implementation_imports, depend_on_referenced_packages
import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
import 'package:sqflite_common/src/mixin/import_mixin.dart' show SqfliteInvokeHandler, buildDatabaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Acts like the SQLite of iOS / Android (built with `DQS=3`) for the [names] given: a double-quoted name that is no
/// column becomes a string literal. The desktop SQLite fails on such a name, so code that must catch the silent
/// variant is tested by turning `"name"` into a string expression in every statement before it reaches SQLite.
///
/// ```dart
/// final dqs = await DqsDatabaseFactory.install({'nope'}); // before db.open
/// ...
/// dqs.uninstall();
/// ```
class DqsDatabaseFactory {
  DqsDatabaseFactory._(this._previous, this.names);

  final DatabaseFactory _previous;

  /// The names read as strings.
  final Set<String> names;

  /// The statements that had a name turned into a string.
  final List<String> rewritten = [];

  /// Routes the global [databaseFactory] through the rewriting (call before opening the databases).
  static Future<DqsDatabaseFactory> install(Set<String> names) async {
    final DatabaseFactory inner = databaseFactory;
    final DqsDatabaseFactory dqs = DqsDatabaseFactory._(inner, names);
    String rewrite(String sql) {
      String out = sql;
      for (final String n in names) {
        // `('n' || '')`, not `'n'`: SQLite reads a bare string in an index's column list back as a column name.
        out = out.replaceAll(RegExp('(?<![.\\w])"${RegExp.escape(n)}"(?!\\s*\\.)'), "('$n' || '')");
      }
      if (out != sql) dqs.rewritten.add(out);
      return out;
    }

    Object? rewriteArgs(Object? arguments) {
      if (arguments is! Map) return arguments;
      final Map<Object?, Object?> copy = Map.of(arguments);
      final Object? sql = copy['sql'];
      if (sql is String) copy['sql'] = rewrite(sql);
      final Object? operations = copy['operations'];
      if (operations is List) {
        copy['operations'] = [
          for (final Object? op in operations)
            if (op is Map && op['sql'] is String) {...op, 'sql': rewrite(op['sql']! as String)} else op,
        ];
      }
      return copy;
    }

    final DatabaseFactory rewriting = buildDatabaseFactory(
      tag: 'dqs',
      invokeMethod: (String method, [Object? arguments]) {
        Future<Object?> call0() => (inner as SqfliteInvokeHandler).invokeMethod<Object?>(method, rewriteArgs(arguments));
        return inner is SqfliteDatabaseFactory ? inner.wrapDatabaseException<Object?>(call0) : call0();
      },
    );
    await rewriting.setDatabasesPath(await inner.getDatabasesPath());
    databaseFactoryOrNull = rewriting;
    return dqs;
  }

  /// Restores the previous factory.
  void uninstall() => databaseFactoryOrNull = _previous;
}
