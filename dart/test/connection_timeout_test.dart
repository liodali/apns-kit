import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:apns_kit/apns_kit.dart';
import 'package:apns_kit/src/connection.dart';
import 'package:apns_kit/src/pool.dart';
import 'package:test/test.dart';
import 'cert_guard.dart';

void main() {
  if (!certsAvailable()) {
    test('fixture-dependent tests', () {},
        skip: 'test/certs/ fixtures are not shipped in the published package');
    return;
  }
  // D1: a setup that times out after TLS but before the peer's first SETTINGS
  // must destroy the late socket promptly, not retain it waiting for SETTINGS
  // that never arrive.
  test('timed-out setup destroys a socket stalled before SETTINGS', () async {
    final serverCert = File('test/certs/server.pem').readAsStringSync();
    final serverKey = File('test/certs/server.key').readAsStringSync();
    final context = SecurityContext()
      ..useCertificateChainBytes(utf8.encode(serverCert))
      ..usePrivateKeyBytes(utf8.encode(serverKey));
    // A TLS peer that completes the handshake (negotiating h2) but never sends
    // an HTTP/2 SETTINGS frame.
    final server = await SecureServerSocket.bind('127.0.0.1', 0, context,
        supportedProtocols: ['h2']);
    final accepted = <SecureSocket>[];
    final closed = Completer<void>();
    server.listen((socket) {
      accepted.add(socket);
      socket.listen((_) {}, onError: (Object _) {}, onDone: () {
        if (!closed.isCompleted) closed.complete();
      });
    });
    addTearDown(() async {
      for (final s in accepted) {
        s.destroy();
      }
      await server.close();
    });

    final options = ApnsConnectionOptions(
      host: '127.0.0.1',
      port: server.port,
      securityContext: () => SecurityContext(),
      connectionTimeout: const Duration(milliseconds: 500),
      onBadCertificate: (_) => true,
    );

    final sw = Stopwatch()..start();
    await expectLater(
      ApnsConnection.connect(options),
      throwsA(isA<ConnectionTimeoutError>()),
    );
    sw.stop();
    expect(sw.elapsedMilliseconds, lessThan(3000),
        reason: 'setup must time out promptly, not hang waiting for SETTINGS');

    // The late socket must be destroyed (the peer observes the close) rather
    // than left open waiting for SETTINGS.
    await closed.future.timeout(const Duration(seconds: 2));
  });

  // F7: closing the pool aborts a setup stalled before SETTINGS (no connection
  // timeout), destroys the socket, and settles the acquisition with a closed
  // error within the shutdown budget.
  test('close aborts a setup stalled before SETTINGS', () async {
    final serverCert = File('test/certs/server.pem').readAsStringSync();
    final serverKey = File('test/certs/server.key').readAsStringSync();
    final context = SecurityContext()
      ..useCertificateChainBytes(utf8.encode(serverCert))
      ..usePrivateKeyBytes(utf8.encode(serverKey));
    final server = await SecureServerSocket.bind('127.0.0.1', 0, context,
        supportedProtocols: ['h2']);
    final accepted = <SecureSocket>[];
    final closed = Completer<void>();
    server.listen((socket) {
      accepted.add(socket);
      socket.listen((_) {}, onError: (Object _) {}, onDone: () {
        if (!closed.isCompleted) closed.complete();
      });
    });
    addTearDown(() async {
      for (final s in accepted) {
        s.destroy();
      }
      await server.close();
    });

    final options = ApnsConnectionOptions(
      host: '127.0.0.1',
      port: server.port,
      securityContext: () => SecurityContext(),
      onBadCertificate: (_) => true,
      // No connectionTimeout: only the pool shutdown can abort this setup.
    );
    final pool = ApnsConnectionPool(
      (abort) => ApnsConnection.connect(options, abort: abort),
      1,
      const NoopMetricsListener(),
      const NoopLogger(),
      shutdownDeadline: const Duration(milliseconds: 500),
    );
    final acquisition = pool.acquire();
    // Observe immediately so the abort during close is not an unhandled error.
    final settled = acquisition.then<void>((_) {}, onError: (Object _) {});
    await Future<void>.delayed(const Duration(milliseconds: 200));

    final sw = Stopwatch()..start();
    await pool.close();
    sw.stop();
    expect(sw.elapsedMilliseconds, lessThan(2000),
        reason: 'close must complete within budget');
    await settled;
    await expectLater(acquisition, throwsA(isA<PoolClosedError>()));
    await closed.future.timeout(const Duration(seconds: 2));
  });
}