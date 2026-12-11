import 'dart:convert';
import 'dart:io';

import 'package:apns_kit_demo_server_dart/demo_server.dart';
import 'package:test/test.dart';

const _secret = 'test-secret';
final _token = 'a' * 64;

String _fixtures() =>
    Directory.current.uri.resolve('../../../dart/test/certs').toFilePath();

void _ensureFixtures() {
  final dir = _fixtures();
  if (!File('$dir/server.pem').existsSync()) {
    final script = Directory.current.uri.resolve('../../../scripts/generate-test-fixtures.sh').toFilePath();
    final result = Process.runSync(script, []);
    if (result.exitCode != 0) {
      throw StateError('generate fixtures failed: ${result.stderr}');
    }
  }
}

Future<(DemoServer, int)> _start() async {
  _ensureFixtures();
  final server = DemoServer(DemoConfig(
    host: '127.0.0.1',
    port: 0,
    demoSecret: _secret,
    mock: true,
    mockFixtures: _fixtures(),
    topic: 'com.example.app',
  ));
  final port = await server.start();
  return (server, port);
}

Future<(int, Map<String, Object?>?)> _call(
  int port,
  String method,
  String path, {
  Object? body,
  bool auth = true,
}) async {
  final client = HttpClient();
  try {
    final req = await client.openUrl(method, Uri.parse('http://127.0.0.1:$port$path'));
    req.headers.contentType = ContentType.json;
    if (auth) req.headers.set('authorization', 'Bearer $_secret');
    if (body != null) req.write(jsonEncode(body));
    final resp = await req.close();
    final text = await resp.transform(utf8.decoder).join();
    final json = text.isEmpty ? null : jsonDecode(text) as Map<String, Object?>;
    return (resp.statusCode, json);
  } finally {
    client.close(force: true);
  }
}

void main() {
  late DemoServer server;
  late int port;

  setUp(() async {
    (server, port) = await _start();
  });
  tearDown(() async => server.stop());

  test('health is open and reports readiness', () async {
    final (status, json) = await _call(port, 'GET', '/health', auth: false);
    expect(status, 200);
    expect(json!['language'], 'dart');
    expect(json['mock'], true);
  });

  test('protected routes require the demo secret', () async {
    final (status, json) = await _call(port, 'POST', '/v1/registrations',
        body: {'kind': 'device', 'token': _token}, auth: false);
    expect(status, 401);
    expect((json!['error'] as Map)['code'], 'unauthorized');
  });

  test('register -> alert -> activity update/end -> delete', () async {
    final (regStatus, dev) = await _call(port, 'POST', '/v1/registrations', body: {'kind': 'device', 'token': _token});
    expect(regStatus, 201);
    final deviceId = dev!['id'] as String;

    final (alertStatus, alert) = await _call(port, 'POST', '/v1/notifications',
        body: {'registrationId': deviceId, 'title': 't', 'body': 'b'});
    expect(alertStatus, 200);
    expect(alert!['accepted'], true);
    expect(alert['apnsId'], isNotNull);

    final (_, act) = await _call(port, 'POST', '/v1/registrations', body: {'kind': 'activity', 'token': _token});
    final activityId = act!['id'] as String;
    final (updStatus, upd) = await _call(port, 'POST', '/v1/live-activities/$activityId/updates',
        body: {'contentState': {'progress': 0.5}});
    expect(updStatus, 200);
    expect(upd!['accepted'], true);
    final (endStatus, end) = await _call(port, 'POST', '/v1/live-activities/$activityId/end',
        body: {'contentState': {'progress': 1}});
    expect(endStatus, 200);
    expect(end!['accepted'], true);

    final (delStatus, _) = await _call(port, 'DELETE', '/v1/registrations/$deviceId');
    expect(delStatus, 204);
    final (goneStatus, _) = await _call(port, 'POST', '/v1/notifications',
        body: {'registrationId': deviceId, 'title': 't', 'body': 'b'});
    expect(goneStatus, 404);
  });

  test('rejects wrong token kind', () async {
    final (_, dev) = await _call(port, 'POST', '/v1/registrations', body: {'kind': 'device', 'token': _token});
    final (status, json) = await _call(port, 'POST', '/v1/live-activities/${dev!['id']}/updates',
        body: {'contentState': <String, Object?>{}});
    expect(status, 400);
    expect((json!['error'] as Map)['code'], 'wrong_token_kind');
  });

  test('enforces the request body limit', () async {
    final (status, _) = await _call(port, 'POST', '/v1/registrations',
        body: {'kind': 'device', 'token': _token, 'padding': 'x' * 70000});
    expect(status, 413);
  });
}
