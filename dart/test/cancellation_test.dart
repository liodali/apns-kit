import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:apns_kit/apns_kit.dart';
import 'package:apns_kit/src/connection.dart';
import 'package:apns_kit/src/pool.dart';
import 'package:http2/transport.dart';
import 'package:test/test.dart';
import 'cert_guard.dart';

class _Metrics extends ApnsClientMetricsListener {
  int added = 0, removed = 0, sent = 0;
  @override
  void handleConnectionAdded() => added++;
  @override
  void handleConnectionRemoved() => removed++;
  @override
  void handleNotificationSent(String topic) => sent++;
}

void main() {
  if (!certsAvailable()) {
    test('fixture-dependent tests', () {},
        skip: 'test/certs/ fixtures are not shipped in the published package');
    return;
  }
  final caPem = File('test/certs/ca.pem').readAsStringSync();
  final serverCert = File('test/certs/server.pem').readAsStringSync();
  final serverKey = File('test/certs/server.key').readAsStringSync();
  final signingKey = ApnsSigningKey.loadFromPkcs8FileSync(
      'test/certs/AuthKey_TESTKEY123.p8', 'TEAMID1234', 'TESTKEY123');

  const topic = 'com.example.app';
  final deviceToken = 'a' * 64;

  final serverCertDer = base64Decode(serverCert
      .split('\n')
      .where((l) => !l.startsWith('-----') && l.isNotEmpty)
      .join());
  bool pinServerCert(X509Certificate certificate) {
    final der = certificate.der;
    if (der.length != serverCertDer.length) return false;
    for (var i = 0; i < der.length; i++) {
      if (der[i] != serverCertDer[i]) return false;
    }
    return true;
  }

  late MockApnsServer server;
  late int port;
  var _serverStarted = false;

  Future<void> startServer(
      {Duration responseDelay = Duration.zero,
      void Function(ServerTransportStream stream,
              Map<String, String> requestHeaders, Uint8List payload)?
          rawResponder}) async {
    server = MockApnsServer(
      serverCertificatePem: serverCert,
      serverPrivateKeyPem: serverKey,
      responseDelay: responseDelay,
      rawResponder: rawResponder,
      handlerFactory: ValidatingPushNotificationHandlerFactory(
        deviceTokensByTopic: {
          topic: [deviceToken],
        },
        verificationKeys: [
          MockVerificationKey(
              ApnsVerificationKey.fromSigningKey(signingKey), [topic]),
        ],
      ),
    );
    port = await server.start();
    _serverStarted = true;
  }

  ApnsClient buildClient(
          {_Metrics? metrics,
          int concurrentConnections = 1,
          int? portOverride}) =>
      ApnsClient(ApnsHttp2ClientOptions(
        host: 'localhost',
        port: portOverride ?? port,
        signingKey: signingKey,
        trustedServerCertificates: [caPem],
        onBadCertificate: pinServerCert,
        closeAfterIdle: Duration.zero,
        concurrentConnections: concurrentConnections,
        metricsListener: metrics,
      ));

  SimpleApnsPushNotification notification() => SimpleApnsPushNotification(
        token: deviceToken,
        topic: topic,
        payload: ApnsPayloadBuilder().setAlertBody('hi').build(),
      );

  tearDown(() async {
    if (_serverStarted) await server.stop();
  });

  test('an already-cancelled signal fails before submission', () async {
    await startServer();
    final client = buildClient();
    final cancel = ApnsCancellation()..cancel();
    await expectLater(
      client.sendNotification(notification(), cancellation: cancel),
      throwsA(isA<RequestCancelledError>()
          .having((e) => e.deliveryUnknown, 'deliveryUnknown', isFalse)),
    );
    await client.close();
  });

  test('cancelling an active request resets the stream, keeps the connection, '
      'and never replays', () async {
    // Deterministic submission sync: the server signals when it receives each
    // request, then holds the reply (no fixed sleeps).
    final received = StreamController<Map<String, String>>.broadcast();
    await startServer(rawResponder: (stream, headers, payload) {
      received.add(headers);
    });
    final metrics = _Metrics();
    final client = buildClient(metrics: metrics);

    final cancel = ApnsCancellation();
    final recv1 = received.stream.first;
    final future = client.sendNotification(notification(), cancellation: cancel);
    await recv1; // request reached the server (post-submission)
    cancel.cancel();
    await expectLater(
      future,
      throwsA(isA<RequestCancelledError>()
          .having((e) => e.deliveryUnknown, 'deliveryUnknown', isTrue)),
    );

    // A second request is still submitted on the SAME connection (it survives a
    // single-stream reset), and the cancelled request was not replayed.
    final cancel2 = ApnsCancellation();
    final recv2 = received.stream.first;
    final future2 =
        client.sendNotification(notification(), cancellation: cancel2);
    await recv2;
    cancel2.cancel();
    await expectLater(future2, throwsA(isA<RequestCancelledError>()));

    expect(metrics.added, 1, reason: 'connection survived the stream reset');
    expect(metrics.removed, 0);
    expect(metrics.sent, 2, reason: 'each request written once; no replay');
    await client.close();
    await received.close();
  });

  test('a deadline signal cancels an active request after submission', () async {
    final received = StreamController<Map<String, String>>.broadcast();
    var count = 0;
    await startServer(rawResponder: (stream, headers, payload) {
      count++;
      if (count == 1) {
        // Warm-up reply establishes the connection so the deadline request below
        // has no cold TLS setup in its critical path (removes slow-CI sensitivity).
        stream.sendHeaders([
          Header.ascii(':status', '200'),
          Header.ascii('apns-id', headers['apns-id'] ?? 'id'),
        ], endStream: true);
        return;
      }
      received.add(headers); // stall the deadline request
    });
    final client = buildClient();
    await client.sendNotification(notification()); // warm the connection
    final cancel = ApnsCancellation.after(const Duration(seconds: 2));
    final recv = received.stream.first;
    final future = client.sendNotification(notification(), cancellation: cancel);
    await recv; // submitted on the warm connection (no cold setup)
    // Verify the ordering explicitly: the deadline is still pending after
    // submission, so the cancellation is post-submission.
    expect(cancel.isCancelled, isFalse);
    await expectLater(
      future,
      throwsA(isA<RequestCancelledError>()
          .having((e) => e.deliveryUnknown, 'deliveryUnknown', isTrue)),
    );
    await client.close();
    await received.close();
  });

  test('cancelling a queued acquisition removes the waiter', () async {
    // A factory that never completes holds the only slot; the second acquisition
    // queues. Cancelling it must release the waiter without a connection.
    final pool = ApnsConnectionPool(
      (abort) => Completer<ApnsConnection>().future,
      1,
      const NoopMetricsListener(),
      const NoopLogger(),
      shutdownDeadline: const Duration(milliseconds: 100),
    );
    final first = pool.acquire(); // occupies the slot (pending creation)
    unawaited(first);
    final cancel = ApnsCancellation();
    final second = pool.acquire(cancellation: cancel); // queued
    await Future<void>.delayed(const Duration(milliseconds: 50));
    cancel.cancel();
    await expectLater(second, throwsA(isA<RequestCancelledError>()));
    expect(cancel.isCancelled, isTrue);
    await pool.close();
  });

  // F6: a setup/acquisition failure releases the request-owned deadline timer at
  // the outer request layer, so it cannot fire after the request has finished.
  test('setup failure releases the request deadline', () async {
    await startServer(); // initialize the shared server for tearDown
    final client = ApnsClient(ApnsHttp2ClientOptions(
      host: '127.0.0.1',
      port: 1, // nothing listening -> setup fails
      signingKey: signingKey,
      connectionTimeout: const Duration(milliseconds: 100),
    ));
    final cancel = ApnsCancellation.after(const Duration(milliseconds: 150));
    await expectLater(
      client.sendNotification(notification(), cancellation: cancel),
      throwsA(isA<Exception>()),
    );
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(cancel.isCancelled, isFalse,
        reason: 'the deadline timer must be released on setup failure (F6)');
    await client.close();
  });

  // B7: a refused first attempt (known-unprocessed) is retried; the retry stalls,
  // and the ORIGINAL request-owned deadline must still cancel it. Uses raw HTTP/2
  // frames because the public Dart http2 server API cannot emit REFUSED_STREAM
  // (terminate() hardcodes CANCEL). If the deadline were released after the first
  // attempt (F6 regression), the stalled retry would hang instead of cancelling.
  test('refused first attempt then stalled retry uses the original deadline (B7)',
      () async {
    // A controlled first-attempt delay creates a known gap between request start
    // and retry submission. The original deadline (2 s from start) must expire
    // ~2 s - delay after the retry submits; a deadline RESTARTED on retry would
    // give the retry a full fresh 2 s. Measuring the remaining deadline after
    // retry submission distinguishes the two robustly (the difference is
    // load-invariant, unlike an absolute elapsed-time guess).
    const delay = Duration(milliseconds: 600);
    const deadline = Duration(seconds: 2);
    final raw = _RawH2Server(serverCert, serverKey, firstAttemptDelay: delay);
    final rawPort = await raw.start();
    final client = buildClient(portOverride: rawPort);
    final cancel = ApnsCancellation.after(deadline);
    final future = client.sendNotification(notification(), cancellation: cancel);
    // Deterministic submission sync: the retry reached the server.
    await raw.receivedRetry.future.timeout(const Duration(seconds: 5));
    // Monotonic elapsed measurement (Stopwatch), not wall-clock DateTime.now().
    final remainingClock = Stopwatch()..start();
    // The original deadline survived the refused attempt and is still pending.
    expect(cancel.isCancelled, isFalse);
    await expectLater(
      future,
      throwsA(isA<RequestCancelledError>()
          .having((e) => e.deliveryUnknown, 'deliveryUnknown', isTrue)),
    );
    remainingClock.stop();
    final remaining = remainingClock.elapsed;
    // Original expiry leaves deadline - delay (~1.4 s) after retry; a restarted
    // deadline would leave the full deadline (~2 s). Threshold sits between them.
    expect(remaining < deadline - delay ~/ 2, isTrue,
        reason: 'expiry must follow the ORIGINAL deadline, not a restarted one '
            '(remaining=${remaining.inMilliseconds}ms)');
    expect(raw.attempts, 2,
        reason: 'one refused attempt + one retry; no extra replay');
    await client.close();
    await raw.stop();
  });
}

/// A minimal raw HTTP/2 server that refuses the first complete request with
/// REFUSED_STREAM (error code 7) and stalls the retry. Built on raw frames so a
/// test can exercise a known-unprocessed refusal the public Dart http2 server
/// API cannot produce.
class _RawH2Server {
  final String certPem;
  final String keyPem;
  SecureServerSocket? _socket;
  final _conns = <SecureSocket>[];
  int attempts = 0;
  final receivedRetry = Completer<void>();

  /// Controlled delay before refusing the first attempt. Creates a known gap
  /// between request start and retry submission so a test can distinguish the
  /// original deadline expiry from a deadline restarted on retry.
  final Duration firstAttemptDelay;

  _RawH2Server(this.certPem, this.keyPem,
      {this.firstAttemptDelay = Duration.zero});

  Future<int> start() async {
    final ctx = SecurityContext()
      ..useCertificateChainBytes(utf8.encode(certPem))
      ..usePrivateKeyBytes(utf8.encode(keyPem));
    _socket = await SecureServerSocket.bind('localhost', 0, ctx,
        supportedProtocols: ['h2']);
    _socket!.listen(_handle, onError: (Object _) {});
    return _socket!.port;
  }

  Future<void> stop() async {
    for (final c in _conns) {
      c.destroy();
    }
    await _socket?.close();
  }

  void _handle(SecureSocket socket) {
    _conns.add(socket);
    final pending = <int>[];
    var prefaceRead = false;
    socket.listen((data) {
      pending.addAll(data);
      while (true) {
        if (!prefaceRead) {
          if (pending.length < 24) break;
          pending.removeRange(0, 24);
          prefaceRead = true;
          _writeFrame(socket, 4, 0, 0, const []); // server SETTINGS
          continue;
        }
        if (pending.length < 9) break;
        final length = (pending[0] << 16) | (pending[1] << 8) | pending[2];
        final type = pending[3];
        final flags = pending[4];
        final streamID = ((pending[5] & 0x7f) << 24) |
            (pending[6] << 16) | (pending[7] << 8) | pending[8];
        if (pending.length < 9 + length) break;
        final payload = pending.sublist(9, 9 + length);
        pending.removeRange(0, 9 + length);
        _onFrame(socket, type, flags, streamID, payload);
      }
    }, onError: (Object _) {}, onDone: () {});
  }

  void _onFrame(SecureSocket socket, int type, int flags, int streamID,
      List<int> payload) {
    switch (type) {
      case 4: // SETTINGS
        if ((flags & 1) == 0) _writeFrame(socket, 4, 1, 0, const []);
        break;
      case 6: // PING
        if ((flags & 1) == 0) _writeFrame(socket, 6, 1, 0, payload);
        break;
      case 1: // HEADERS
        if ((flags & 1) != 0) _complete(socket, streamID);
        break;
      case 0: // DATA
        if ((flags & 1) != 0) _complete(socket, streamID);
        break;
    }
  }

  void _complete(SecureSocket socket, int streamID) {
    attempts++;
    if (attempts == 1) {
      void refuse() {
        try {
          _writeFrame(socket, 3, 0, streamID, [0, 0, 0, 7]); // RST_STREAM REFUSED
        } catch (_) {}
      }
      if (firstAttemptDelay > Duration.zero) {
        Timer(firstAttemptDelay, refuse);
      } else {
        refuse();
      }
    } else if (!receivedRetry.isCompleted) {
      receivedRetry.complete(); // retry received; stall (no response)
    }
  }

  void _writeFrame(SecureSocket socket, int type, int flags, int streamID,
      List<int> payload) {
    final len = payload.length;
    socket.add([
      (len >> 16) & 0xff, (len >> 8) & 0xff, len & 0xff,
      type, flags,
      (streamID >> 24) & 0x7f, (streamID >> 16) & 0xff,
      (streamID >> 8) & 0xff, streamID & 0xff,
      ...payload,
    ]);
  }
}