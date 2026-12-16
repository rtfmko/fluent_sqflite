// fluent_sqflite_background (mutation audit): the iOS refresh task runs the sync, like the scheduled task.
@Timeout(Duration(seconds: 60))
library;

import 'package:fluent_sqflite/fluent_sqflite.dart';
import 'package:fluent_sqflite/sync.dart';
import 'package:fluent_sqflite_background/fluent_sqflite_background.dart';
import 'package:fluent_sqflite_test/fluent_sqflite_test.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:workmanager/workmanager.dart' show Workmanager;

class Order extends FluentStorable {
  Order({this.id, required this.status});

  final int? id;
  final String status;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'status': status};
}

class OrderProvider extends FluentProvider<Order> {
  @override
  String get tableName => 'orders';

  @override
  Order get modelSample => Order(status: '');

  @override
  Order fromJson(Map<String, dynamic> json) => Order(id: json['id'] as int?, status: json['status'] as String);
}

final List<String> sent = [];
Object? failWith;
String dbName = 'background_sync_ios';

FluentSyncSetup syncSetup() => FluentSyncSetup(
  groups: [FluentGroup(dbKey: FluentDbKey(dbName), providerList: [OrderProvider()])],
  routes: [
    FluentRoute.event<Order>('status', when: (old, now) => now != null && old?.status != now.status, send: FluentSend.one((e) async {
      if (failWith != null) throw failWith!;
      sent.add('${e.model!.id}:${e.model!.status}');
      return const FluentSendResult.sent();
    }), window: const FluentWindow(quiet: Duration(hours: 1), maxWait: Duration(hours: 1), maxItems: 1000)),
  ],
);

void main() {
  setUpFluentTests();

  setUp(() {
    sent.clear();
    failWith = null;
    dbName = 'background_sync_ios_${DateTime.now().microsecondsSinceEpoch}';
  });

  tearDown(FluentDb.close);

  test('the iOS app refresh task syncs what the app left, and nothing is sent twice', () async {
    final FluentAutoSync app = await FluentDb.autoSync(syncSetup);
    await FluentDb.providerOf<Order>().saveAll([Order(id: 1, status: 'new')]);
    await app.stop();
    await FluentDb.close();
    expect(await FluentBackgroundSync.runTask(Workmanager.iOSBackgroundTask, null, syncSetup, platform: TargetPlatform.iOS), isTrue);
    expect(sent, ['1:new']);
    expect(await FluentBackgroundSync.runTask(Workmanager.iOSBackgroundTask, null, syncSetup, platform: TargetPlatform.iOS), isTrue);
    expect(sent, ['1:new']);
  });
}
