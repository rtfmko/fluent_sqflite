// A small sync server for the device check of the whole chain (integration_test/sync_chain_test.dart): run it on the
// computer and forward the port to the phone, so the app and its WorkManager worker reach it at 127.0.0.1.
//
//   fvm dart run tool/sync_server.dart            # listens on 127.0.0.1:8787, logs every call
//   adb reverse tcp:8787 tcp:8787
//
// Notes (a mirrored table): POST /notes/push, GET /notes/pull?since=<ms>. Order status events: POST /orders/status
// (Idempotency-Key: repeats are answered 200 and not applied again). Every call needs `Authorization: Bearer <token>`
// (401 otherwise). /admin/* sets the server up and reads its state (no token).
import 'dart:convert';
import 'dart:io';

class Note {
  Note(this.title, this.version, {this.deleted = false});
  String title;
  int version;
  bool deleted;
}

final Map<String, Note> notes = {};
final Map<String, Map<String, Object?>> orders = {};
final Set<String> seenKeys = {};
final List<String> log = [];
int clock = 0;
int failNext = 0; // the next calls answer 503
String token = 'chain-token-1';
int repeats = 0;
final Map<String, int> calls = {};

int tick() {
  final int now = DateTime.now().millisecondsSinceEpoch;
  clock = now > clock ? now : clock + 1;
  return clock;
}

Future<void> main(List<String> args) async {
  // `sync_server.dart [port] [any]`: `any` listens on every interface (a real phone reaches the Mac by its address, not by 127.0.0.1).
  final int port = args.isEmpty ? 8787 : int.parse(args.first);
  final bool any = args.length > 1 && args[1] == 'any';
  final HttpServer server = await HttpServer.bind(any ? InternetAddress.anyIPv4 : InternetAddress.loopbackIPv4, port);
  stdout.writeln('sync server on ${any ? '0.0.0.0' : '127.0.0.1'}:$port');
  await for (final HttpRequest req in server) {
    try {
      await handle(req);
    } catch (e, s) {
      stdout.writeln('ERROR $e\n$s');
      req.response.statusCode = 500;
      await req.response.close();
    }
  }
}

Future<void> handle(HttpRequest req) async {
  final String path = req.uri.path;
  final String body = await utf8.decodeStream(req);
  final Object? json = body.isEmpty ? null : jsonDecode(body);
  void answer(int status, [Object? out]) {
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(out ?? {}));
    log.add('${DateTime.now().toIso8601String()} ${req.method} $path -> $status');
    stdout.writeln(log.last + (body.isEmpty ? '' : ' $body'));
  }

  if (path.startsWith('/admin/')) {
    final Map<String, Object?> m = (json as Map<String, Object?>?) ?? {};
    switch (path) {
      case '/admin/reset':
        notes.clear();
        orders.clear();
        seenKeys.clear();
        calls.clear();
        failNext = 0;
        repeats = 0;
        token = 'chain-token-1';
      case '/admin/edit': // a change made on the server (another device)
        notes[m['id']! as String] = Note(m['title']! as String, tick());
      case '/admin/delete':
        notes[m['id']! as String]?..deleted = true
          ..version = tick();
      case '/admin/fail':
        failNext = m['n']! as int;
      case '/admin/token':
        token = m['token']! as String;
      case '/admin/state':
        break;
      default:
        answer(404);
        return req.response.close();
    }
    answer(200, {
      'notes': {for (final MapEntry<String, Note> e in notes.entries) e.key: {'title': e.value.title, 'deleted': e.value.deleted}},
      'orders': orders,
      'calls': calls,
      'repeats': repeats,
    });
    return req.response.close();
  }

  calls[path] = (calls[path] ?? 0) + 1;
  if (path == '/ping') {
    answer(200);
    return req.response.close();
  }
  if (req.headers.value('authorization') != 'Bearer $token') {
    answer(401, {'error': 'token'});
    return req.response.close();
  }
  if (failNext > 0) {
    failNext--;
    answer(503, {'error': 'busy'});
    return req.response.close();
  }
  switch (path) {
    case '/notes/push':
      final Map<String, Object?> b = json! as Map<String, Object?>;
      for (final Object? n in b['changed']! as List<Object?>) {
        final Map<String, Object?> row = n! as Map<String, Object?>;
        notes[row['id']! as String] = Note(row['title']! as String, tick());
      }
      for (final Object? n in [...b['deleted']! as List<Object?>]) {
        final Map<String, Object?> row = n! as Map<String, Object?>;
        notes[row['id']! as String] = Note(row['title']! as String, tick(), deleted: true);
      }
      for (final Object? k in b['deletedKeys']! as List<Object?>) {
        notes[k! as String]?..deleted = true
          ..version = tick();
      }
      answer(200);
    case '/notes/pull':
      final int since = int.tryParse(req.uri.queryParameters['since'] ?? '') ?? 0;
      final int now = tick();
      answer(200, {
        'items': [for (final MapEntry<String, Note> e in notes.entries) if (!e.value.deleted && e.value.version > since) {'id': e.key, 'title': e.value.title}],
        'deletedKeys': [for (final MapEntry<String, Note> e in notes.entries) if (e.value.deleted && e.value.version > since) e.key],
        'serverTime': now,
      });
    case '/orders/status':
      final String? key = req.headers.value('idempotency-key');
      if (key == null) {
        answer(400, {'error': 'no Idempotency-Key'});
      } else if (!seenKeys.add(key)) {
        repeats++;
        answer(200); // a repeat: already applied
      } else {
        final Map<String, Object?> b = json! as Map<String, Object?>;
        final String id = '${b['id']}';
        final List<Object?> history = (orders[id]?['history'] as List<Object?>?) ?? [];
        orders[id] = {'status': b['status'], 'history': [...history, b['status']]};
        answer(200);
      }
    default:
      answer(404);
  }
  return req.response.close();
}
