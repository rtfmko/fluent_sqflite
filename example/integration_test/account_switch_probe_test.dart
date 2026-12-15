// Account switch probe for dev.6 A6 (targets E5): how long switchTo takes to an open account and to a closed one
// (reopen + fast start), how fast reads run right after a switch (readers warm up in the background), and that
// connections and file descriptors do not grow with switches, idle closes and pause / resume.
// Not part of the device suite; run it alone, in profile mode:
//   fvm flutter drive --profile -d <device> --driver=test_driver/integration_test.dart \
//     --target=integration_test/account_switch_probe_test.dart
// The numbers go to build/integration_response_data.json and to the log (`fluent_switch:`).
import 'dart:io';

import 'package:fluent_sqflite/src/internal.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

class Note extends FluentStorable {
  Note({this.id, required this.text});

  final int? id;
  final String text;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'text': text};
}

class NoteProvider extends FluentProvider<Note> {
  @override
  String get tableName => 'notes';

  @override
  Note get modelSample => Note(text: '');

  @override
  Note fromCacheJson(Map<String, dynamic> json) => Note(id: json['id'] as int?, text: json['text'] as String);
}

void main() {
  final IntegrationTestWidgetsFlutterBinding binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final Map<String, Object?> data = {};

  int fds() {
    for (final String d in ['/proc/self/fd', '/dev/fd']) {
      try {
        return Directory(d).listSync(followLinks: false).length;
      } on Object {
        // Try the next location.
      }
    }
    return -1;
  }

  void log(String key, Object? value) {
    data[key] = value;
    debugPrint('fluent_switch: $key = $value');
  }

  double median(List<int> us) {
    final List<int> s = [...us]..sort();
    return s[s.length ~/ 2] / 1000;
  }

  double p90(List<int> us) {
    final List<int> s = [...us]..sort();
    return s[(s.length * 9) ~/ 10] / 1000;
  }

  tearDownAll(() => binding.reportData = data);

  testWidgets('switch times and connection counts', (tester) async {
    await FluentAccountRegistry.instance.reset();
    await FluentDb.init(
      [FluentGroup.account(name: 'probe', providers: [NoteProvider.new])],
      accounts: const FluentAccountsConfig(startAccount: FluentStartAccount.none, maxOpen: 4, closeIdleAfter: Duration(minutes: 10)),
    );
    // Five accounts with ~400 KB of rows each.
    for (int a = 0; a < 5; a++) {
      await FluentDb.signIn('probe-$a');
      await FluentDb.saveAll([for (int i = 0; i < 2000; i++) Note(text: 'x' * 200)]);
    }
    await FluentDbInternals.readersSettled();
    log('open accounts after 5 sign-ins (maxOpen 4)', FluentDbInternals.openAccounts.length);
    log('connections', FluentDbInternals.connectionCount);
    final int fdStart = fds();
    log('fds at start', fdStart);

    // Switch to an open account: both stay open.
    final List<int> toOpen = [];
    for (int i = 0; i < 40; i++) {
      final Stopwatch sw = Stopwatch()..start();
      await FluentDb.switchTo(i.isEven ? 'probe-3' : 'probe-4');
      toOpen.add(sw.elapsedMicroseconds);
    }
    log('switch to an open account, median ms (target < 5)', median(toOpen));
    log('switch to an open account, p90 ms', p90(toOpen));

    // Switch to a closed account: reopen + fast start (schema unchanged).
    final List<int> toClosed = [];
    final List<int> firstRead = [];
    for (int i = 0; i < 20; i++) {
      final String target = i.isEven ? 'probe-1' : 'probe-2';
      await FluentDbInternals.closeAccount(target);
      final Stopwatch sw = Stopwatch()..start();
      await FluentDb.switchTo(target);
      toClosed.add(sw.elapsedMicroseconds);
      final Stopwatch read = Stopwatch()..start();
      await FluentDb.find<Note>(limit: 50);
      firstRead.add(read.elapsedMicroseconds);
    }
    log('switch to a closed account, median ms (target < 30)', median(toClosed));
    log('switch to a closed account, p90 ms', p90(toClosed));
    log('first read after a switch to a closed account, median ms', median(firstRead));

    // Readers: warm-up after a resume.
    FluentDbInternals.appLifecycle(AppLifecycleState.paused);
    await FluentDbInternals.readersSettled();
    log('connections in the background', FluentDbInternals.connectionCount);
    final Stopwatch warm = Stopwatch()..start();
    FluentDbInternals.appLifecycle(AppLifecycleState.resumed);
    await FluentDbInternals.readersSettled();
    log('reader warm-up after resume ms', warm.elapsedMicroseconds / 1000);

    // Churn: switches, idle closes, pause / resume; fds must not grow with the cycles.
    for (int i = 0; i < 50; i++) {
      await FluentDb.switchTo('probe-${i % 5}');
      if (i % 7 == 0) await FluentDbInternals.memoryPressure();
      if (i % 5 == 0) {
        FluentDbInternals.appLifecycle(AppLifecycleState.paused);
        FluentDbInternals.appLifecycle(AppLifecycleState.resumed);
      }
    }
    await FluentDbInternals.readersSettled();
    await FluentDbInternals.memoryPressure();
    await FluentDbInternals.readersSettled();
    log('open accounts after churn + memory warning', FluentDbInternals.openAccounts.length);
    log('connections after churn', FluentDbInternals.connectionCount);
    log('fds after churn', fds());
    log('fds growth', fds() - fdStart);

    for (int a = 0; a < 5; a++) {
      await FluentDb.removeAccount('probe-$a');
    }
    await FluentDb.close();
    log('fds after close', fds());
  });
}
