import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:apns_kit/apns_kit.dart';

const _language = 'dart';
const _version = '0.1.0';

/// Server configuration (see ../contract/README.md).
class DemoConfig {
  DemoConfig({
    this.host = '127.0.0.1',
    this.port = 8080,
    this.demoSecret = '',
    this.mock = false,
    this.mockFixtures = '../../../dart/test/certs',
    this.keyPath = '',
    this.keyId = '',
    this.teamId = '',
    this.topic = '',
    this.production = false,
    this.maxBodyBytes = 65536,
    this.registrationTtl = const Duration(seconds: 3600),
    this.maxRegistrations = 1000,
  });

  final String host;
  final int port;
  final String demoSecret;
  final bool mock;
  final String mockFixtures;
  final String keyPath, keyId, teamId, topic;
  final bool production;
  final int maxBodyBytes;
  final Duration registrationTtl;
  final int maxRegistrations;

  static int _int(String? v, int def) {
    final n = int.tryParse(v ?? '');
    return (n != null && n >= 0) ? n : def;
  }

  factory DemoConfig.fromEnv([Map<String, String>? env]) {
    final e = env ?? Platform.environment;
    return DemoConfig(
      host: e['HOST'] ?? '127.0.0.1',
      port: _int(e['PORT'], 8080),
      demoSecret: e['DEMO_SECRET'] ?? '',
      mock: e['APNS_MOCK'] == '1',
      mockFixtures: e['APNS_MOCK_FIXTURES'] ?? '../../../dart/test/certs',
      keyPath: e['APNS_KEY_PATH'] ?? '',
      keyId: e['APNS_KEY_ID'] ?? '',
      teamId: e['APNS_TEAM_ID'] ?? '',
      topic: e['APNS_TOPIC'] ?? '',
      production: e['APNS_PRODUCTION'] == '1',
      maxBodyBytes: _int(e['MAX_BODY_BYTES'], 65536),
      registrationTtl: Duration(seconds: _int(e['REGISTRATION_TTL_SECONDS'], 3600)),
      maxRegistrations: _int(e['MAX_REGISTRATIONS'], 1000),
    );
  }
}

class _Registration {
  _Registration(this.kind, this.token, this.expiresAt);
  final String kind;
  final String token;
  final DateTime expiresAt;
}

final _hexToken = RegExp(r'^[0-9a-fA-F]{64,}$');

/// The demo notification server. [start] binds the HTTP listener (and, in mock
/// mode, an in-process MockApnsServer); [stop] shuts everything down cleanly.
class DemoServer {
  DemoServer(this.config);
  final DemoConfig config;

  final Map<String, _Registration> _registrations = {};
  ApnsClient? _client;
  MockApnsServer? _mock;
  HttpServer? _http;

  void _prune() {
    final now = DateTime.now();
    _registrations.removeWhere((_, r) => !r.expiresAt.isAfter(now));
  }

  _Registration? _get(String id) {
    _prune();
    return _registrations[id];
  }

  Future<void> _setupApns() async {
    if (config.mock) {
      String fx(String name) => '${config.mockFixtures}/$name';
      final signingKey = ApnsSigningKey.loadFromPkcs8FileSync(
          fx('AuthKey_TESTKEY123.p8'), 'TEAMID1234', 'TESTKEY123');
      _mock = MockApnsServer(
        serverCertificatePem: File(fx('server.pem')).readAsStringSync(),
        serverPrivateKeyPem: File(fx('server.key')).readAsStringSync(),
        handlerFactory: AcceptAllPushNotificationHandlerFactory(),
      );
      final port = await _mock!.start(address: '127.0.0.1');
      // Pin the local mock server certificate (the Dart runtime reports the
      // self-signed fixture cert as untrusted; this is a local mock only).
      final serverCertPem = File(fx('server.pem')).readAsStringSync();
      final serverCertDer = base64Decode(serverCertPem
          .split('\n')
          .where((l) => !l.startsWith('-----') && l.isNotEmpty)
          .join());
      bool pin(X509Certificate c) {
        final der = c.der;
        if (der.length != serverCertDer.length) return false;
        for (var i = 0; i < der.length; i++) {
          if (der[i] != serverCertDer[i]) return false;
        }
        return true;
      }
      _client = ApnsClient(ApnsHttp2ClientOptions(
        host: 'localhost',
        port: port,
        signingKey: signingKey,
        trustedServerCertificates: [File(fx('ca.pem')).readAsStringSync()],
        onBadCertificate: pin,
      ));
    } else {
      if (config.keyPath.isEmpty || config.teamId.isEmpty || config.keyId.isEmpty || config.topic.isEmpty) {
        throw StateError('real mode requires APNS_KEY_PATH/KEY_ID/TEAM_ID/TOPIC');
      }
      final signingKey = ApnsSigningKey.loadFromPkcs8FileSync(config.keyPath, config.teamId, config.keyId);
      _client = ApnsClient(ApnsHttp2ClientOptions(
        host: config.production ? productionApnsHost : developmentApnsHost,
        signingKey: signingKey,
      ));
    }
  }

  bool _authorized(HttpRequest req) =>
      config.demoSecret.isNotEmpty && req.headers.value('authorization') == 'Bearer ${config.demoSecret}';

  void _json(HttpRequest req, int status, Object? obj) {
    final body = jsonEncode(obj);
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(body);
  }

  void _error(HttpRequest req, int status, String code, String message) =>
      _json(req, status, {'error': {'code': code, 'message': message}});

  Future<String?> _readBody(HttpRequest req) async {
    final builder = BytesBuilder();
    await for (final chunk in req) {
      builder.add(chunk);
      if (builder.length > config.maxBodyBytes) return null;
    }
    return utf8.decode(builder.toBytes());
  }

  Map<String, Object?> _deliveryResult(PushNotificationResponse resp) => {
        'accepted': resp.accepted,
        'apnsId': resp.apnsId,
        if (!resp.accepted) ...{
          'rejectionReason': resp.rejectionReason,
          'tokenInvalidationTimestamp': resp.tokenInvalidationTimestamp?.toIso8601String(),
        },
      };

  void _deliveryError(HttpRequest req, Object err) {
    if (err is ApnsCancellation || err is AcquireTimeoutError) {
      _error(req, 504, 'deadline_exceeded', 'request deadline exceeded or cancelled');
    } else {
      _error(req, 502, 'apns_unavailable', 'APNs transport error');
    }
  }

  Future<void> _register(HttpRequest req) async {
    final raw = await _readBody(req);
    if (raw == null) return _error(req, 413, 'payload_too_large', 'request body too large');
    final body = jsonDecode(raw.isEmpty ? '{}' : raw) as Map<String, Object?>;
    final kind = body['kind'];
    final token = body['token'];
    if ((kind != 'device' && kind != 'activity') || token is! String || !_hexToken.hasMatch(token)) {
      return _error(req, 400, 'invalid_registration', 'kind must be device|activity and token a hex string');
    }
    _prune();
    if (_registrations.length >= config.maxRegistrations) {
      return _error(req, 429, 'registration_limit', 'registration limit reached');
    }
    final id = _newId();
    final expires = DateTime.now().add(config.registrationTtl);
    _registrations[id] = _Registration(kind as String, token.toLowerCase(), expires);
    _json(req, 201, {'id': id, 'kind': kind, 'expiresAt': expires.toIso8601String()});
  }

  Future<void> _alert(HttpRequest req) async {
    final raw = await _readBody(req);
    if (raw == null) return _error(req, 413, 'payload_too_large', 'request body too large');
    final body = jsonDecode(raw.isEmpty ? '{}' : raw) as Map<String, Object?>;
    final reg = _get(body['registrationId'] as String? ?? '');
    if (reg == null) return _error(req, 404, 'unknown_registration', 'unknown or expired registration');
    if (reg.kind != 'device') return _error(req, 400, 'wrong_token_kind', 'registration is not a device token');
    final title = body['title'];
    final alertBody = body['body'];
    if (title is! String || alertBody is! String) {
      return _error(req, 400, 'invalid_body', 'title and body are required strings');
    }
    final builder = ApnsPayloadBuilder().setAlertTitle(title).setAlertBody(alertBody);
    if (body['sound'] is String) builder.setSound(body['sound'] as String);
    try {
      final resp = await _client!.sendNotification(SimpleApnsPushNotification(
        token: reg.token, topic: config.topic, payload: builder.build(), pushType: PushType.alert));
      _json(req, 200, _deliveryResult(resp));
    } catch (err) {
      _deliveryError(req, err);
    }
  }

  Future<void> _activity(HttpRequest req, String id, bool ending) async {
    final raw = await _readBody(req);
    if (raw == null) return _error(req, 413, 'payload_too_large', 'request body too large');
    final body = jsonDecode(raw.isEmpty ? '{}' : raw) as Map<String, Object?>;
    final reg = _get(id);
    if (reg == null) return _error(req, 404, 'unknown_registration', 'unknown or expired registration');
    if (reg.kind != 'activity') return _error(req, 400, 'wrong_token_kind', 'registration is not an activity token');
    final contentState = body['contentState'];
    if (contentState is! Map<String, Object?>) {
      return _error(req, 400, 'invalid_body', 'contentState object is required');
    }
    final builder = LiveActivityPayloadBuilder()
        .setEvent(ending ? LiveActivityEvent.end : LiveActivityEvent.update)
        .setContentState(contentState);
    final alert = body['alert'];
    if (alert is Map<String, Object?> && (alert['title'] is String || alert['body'] is String)) {
      builder.setAlertTitle(LiveActivityAlertText.literal(alert['title'] as String? ?? ''));
      builder.setAlertBody(LiveActivityAlertText.literal(alert['body'] as String? ?? ''));
    }
    if (!ending && body['staleDate'] is String) {
      final t = DateTime.tryParse(body['staleDate'] as String);
      if (t != null) builder.setStaleDate(t);
    }
    if (ending) {
      final t = body['dismissalDate'] is String ? DateTime.tryParse(body['dismissalDate'] as String) : null;
      builder.setDismissalDate(t ?? DateTime.now().add(const Duration(hours: 1)));
    }
    try {
      final resp = await _client!.sendNotification(LiveActivityPushNotification(
        token: reg.token, bundleId: config.topic, payload: builder.build()));
      _json(req, 200, _deliveryResult(resp));
    } catch (err) {
      _deliveryError(req, err);
    }
  }

  Future<void> _route(HttpRequest req) async {
    final path = req.uri.path;
    final method = req.method;
    try {
      if (method == 'GET' && path == '/health') {
        _prune();
        return _json(req, 200, {
          'status': 'ok', 'language': _language, 'version': _version,
          'mock': config.mock, 'registrations': _registrations.length,
        });
      }
      if (!_authorized(req)) {
        return _error(req, config.demoSecret.isEmpty ? 503 : 401,
            config.demoSecret.isEmpty ? 'not_configured' : 'unauthorized',
            config.demoSecret.isEmpty ? 'DEMO_SECRET is not configured' : 'missing or invalid demo access secret');
      }
      if (method == 'GET' && path == '/v1/registrations') {
        _prune();
        final list = _registrations.entries
            .map((e) => {
                  'id': e.key,
                  'kind': e.value.kind,
                  'tokenPrefix': e.value.token.substring(0, 10),
                  'expiresAt': e.value.expiresAt.toIso8601String(),
                })
            .toList();
        return _json(req, 200, {'registrations': list});
      }
      if (method == 'POST' && path == '/v1/registrations') return await _register(req);
      final regMatch = RegExp(r'^/v1/registrations/([^/]+)$').firstMatch(path);
      if (method == 'DELETE' && regMatch != null) {
        _registrations.remove(regMatch.group(1));
        req.response.statusCode = 204;
        return;
      }
      if (method == 'POST' && path == '/v1/notifications') return await _alert(req);
      final actMatch = RegExp(r'^/v1/live-activities/([^/]+)/(updates|end)$').firstMatch(path);
      if (method == 'POST' && actMatch != null) {
        return await _activity(req, actMatch.group(1)!, actMatch.group(2) == 'end');
      }
      _error(req, 404, 'not_found', 'no such route');
    } on FormatException {
      _error(req, 400, 'invalid_body', 'malformed JSON body');
    } catch (_) {
      _error(req, 500, 'internal', 'internal server error');
    }
  }

  /// Binds and returns the bound port.
  Future<int> start() async {
    await _setupApns();
    _http = await HttpServer.bind(config.host, config.port);
    _http!.listen((req) async {
      await _route(req);
      await req.response.close();
    });
    return _http!.port;
  }

  Future<void> stop() async {
    await _http?.close(force: true);
    await _client?.close();
    await _mock?.stop();
  }

  int get registrationCount {
    _prune();
    return _registrations.length;
  }
}

String _newId() {
  final rnd = Random.secure();
  return List.generate(16, (_) => rnd.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
}
