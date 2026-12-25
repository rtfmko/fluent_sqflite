// ignore_for_file: implementation_imports, depend_on_referenced_packages
import 'package:fluent_sqflite/src/internal.dart' show FluentSqlSanitizer;
import 'package:sqflite_common/src/factory.dart' show SqfliteDatabaseFactory;
import 'package:sqflite_common/src/mixin/import_mixin.dart' show SqfliteInvokeHandler, buildDatabaseFactory;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

/// Counts the SQL statements that reach SQLite (reads and writes), for tests that guard against N+1 patterns.
///
/// ```dart
/// final counter = await QueryCounter.install();
/// ...
/// counter.reset(); await provider.findAll(); expect(counter.reads, 4);
/// await counter.uninstall();
/// ```
class QueryCounter {
  QueryCounter._(this._previous);

  final DatabaseFactory _previous;
  final bool? _nulCuts = FluentSqlSanitizer.nulCuts;
  int reads = 0;
  int writes = 0;

  /// The most arguments one statement bound (SQLite before 3.32, e.g. Android 11 and older, refuses more than 999).
  int maxArguments = 0;

  /// The statement that bound [maxArguments].
  String? widest;
  final List<String> statements = [];

  /// The statements inside batches (not in [statements]), and the databases opened (paths).
  final List<String> batchStatements = [];
  final List<String> opened = [];

  /// The statements sqflite sends as ending the transaction (`inTransaction: false`: its first word is COMMIT or
  /// ROLLBACK). The iOS plugin forgets the transaction after such a statement, and rolls it all back when it fails.
  final List<String> leavingTransaction = [];

  /// Answers a call in place of SQLite when it returns non-null (e.g. an empty `query` result, as the iOS plugin gives
  /// for some statements the desktop SQLite refuses); the call is still counted.
  Object? Function(String method, Object? arguments)? answer;

  /// Routes the global [databaseFactory] through a counter (call before opening the databases).
  static Future<QueryCounter> install() async {
    final DatabaseFactory inner = databaseFactory;
    final QueryCounter counter = QueryCounter._(inner);
    final DatabaseFactory counting = buildDatabaseFactory(
      tag: 'counting',
      invokeMethod: (String method, [Object? arguments]) {
        final Object? sql = arguments is Map ? arguments['sql'] : null;
        if (method == 'query') counter.reads++;
        if (method == 'execute' || method == 'insert' || method == 'update' || method == 'batch') counter.writes++;
        if (sql != null) counter.statements.add('$method: $sql');
        if (method == 'openDatabase' && arguments is Map) counter.opened.add('${arguments['path']}');
        void bound(Object? sql, Object? args) {
          if (args is List && args.length > counter.maxArguments) {
            counter.maxArguments = args.length;
            counter.widest = '$sql'.length > 300 ? '${'$sql'.substring(0, 300)}...' : '$sql';
          }
        }
        if (arguments is Map) {
          if (arguments['inTransaction'] == false) counter.leavingTransaction.add('$sql');
          bound(sql, arguments['arguments']);
          final Object? operations = arguments['operations'];
          if (operations is List) {
            for (final Object? op in operations) {
              if (op is Map) {
                bound(op['sql'], op['arguments']);
                if (op['inTransaction'] == false) counter.leavingTransaction.add('${op['sql']}');
                counter.batchStatements.add('${op['sql']}');
              }
            }
          }
        }
        // Through the inner factory's error wrapping: on a plugin factory (iOS / Android) errors arrive as
        // PlatformException and become DatabaseException only there (buildDatabaseFactory's own wrapping does nothing).
        final Object? answered = counter.answer?.call(method, arguments);
        if (answered != null) return Future<Object?>.value(answered);
        Future<Object?> call0() => (inner as SqfliteInvokeHandler).invokeMethod<Object?>(method, arguments);
        return inner is SqfliteDatabaseFactory ? inner.wrapDatabaseException<Object?>(call0) : call0();
      },
    );
    // The library knows a platform that cuts texts at a NUL (iOS) by sqflite's own factory: tell it for the wrapper.
    if (FluentSqlSanitizer.nulCutsText) FluentSqlSanitizer.nulCuts = true;
    await counting.setDatabasesPath(await inner.getDatabasesPath());
    databaseFactoryOrNull = counting; // the setter without the "changing default factory" console warning
    return counter;
  }

  /// Starts counting from zero.
  void reset() {
    reads = 0;
    writes = 0;
    maxArguments = 0;
    widest = null;
    statements.clear();
    batchStatements.clear();
    opened.clear();
    leavingTransaction.clear();
  }

  /// Restores the previous factory.
  void uninstall() {
    databaseFactoryOrNull = _previous;
    FluentSqlSanitizer.nulCuts = _nulCuts;
  }
}
