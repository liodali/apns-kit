/// A mock APNs server for tests: speaks the APNs HTTP/2 protocol over TLS.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http2/transport.dart';

import '../logger.dart';
import '../util.dart';
import 'handlers.dart';

export 'handlers.dart';

/// An HTTP/2 server that speaks the APNs protocol. Pair it with a
/// [ValidatingPushNotificationHandlerFactory] to get Apple-like validation, or
/// an [AcceptAllPushNotificationHandlerFactory] for benchmarks.
///
/// ```dart
/// final server = MockApnsServer(
///   serverCertificatePem: serverCert,
///   serverPrivateKeyPem: serverKey,
///   handlerFactory: ValidatingPushNotificationHandlerFactory(
///     deviceTokensByTopic: {'com.example.app': [deviceToken]},
///     verificationKeys: [
///       MockVerificationKey(
///           ApnsVerificationKey.fromSigningKey(signingKey), ['com.example.app']),
///     ],
///   ),
/// );
/// final port = await server.start();
/// ```
class MockApnsServer {
  final String serverCertificatePem;
  final String serverPrivateKeyPem;
  final String? privateKeyPassword;
  final PushNotificationHandlerFactory handlerFactory;

  /// Whether to request a client certificate (for TLS-based authentication).
  final bool requestClientCertificate;

  /// CA certificates (PEM) used to verify client certificates when
  /// [requestClientCertificate] is true.
  ///
  /// Dart verifies a presented client certificate against the context's
  /// trusted certificates (not the client-authorities list), so the issuing
  /// CA must be trusted here or the handshake fails with
  /// `CERTIFICATE_VERIFY_FAILED`. Required when [requestClientCertificate] is
  /// true.
  final List<String> clientCaPem;

  final ApnsLogger logger;

  /// Artificial delay before the server replies to each request. Useful for
  /// exercising cancellation and stalled-response behavior in tests.
  final Duration responseDelay;

  /// Test hook: when set, takes full control of each request's response stream
  /// instead of the normal handler path. Used to exercise raw transport behavior
  /// such as oversized replies that keep streaming without END_STREAM (B3).
  final void Function(ServerTransportStream stream,
      Map<String, String> requestHeaders, Uint8List payload)? rawResponder;

  SecureServerSocket? _serverSocket;
  final List<SecureSocket> _sockets = [];
  final List<ServerTransportConnection> _connections = [];

  MockApnsServer({
    required this.serverCertificatePem,
    required this.serverPrivateKeyPem,
    this.privateKeyPassword,
    required this.handlerFactory,
    this.requestClientCertificate = false,
    this.clientCaPem = const [],
    this.logger = const NoopLogger(),
    this.responseDelay = Duration.zero,
    this.rawResponder,
  });

  /// The port the server is listening on, or `null` before [start].
  int? get port => _serverSocket?.port;

  /// Starts the server; returns the port it listens on. Pass `port: 0` to pick
  /// a free port.
  Future<int> start({Object address = 'localhost', int port = 0}) async {
    // When client certificates are requested, Dart verifies the presented
    // certificate against the context's trusted certificates. Trust the
    // issuing CA(s) so the handshake succeeds; without them it fails with
    // CERTIFICATE_VERIFY_FAILED and the connection stalls.
    final verifyingClientCerts =
        requestClientCertificate && clientCaPem.isNotEmpty;
    final context = SecurityContext(withTrustedRoots: verifyingClientCerts)
      ..useCertificateChainBytes(utf8.encode(serverCertificatePem))
      ..usePrivateKeyBytes(utf8.encode(serverPrivateKeyPem),
          password: privateKeyPassword);
    if (verifyingClientCerts) {
      for (final ca in clientCaPem) {
        context.setTrustedCertificatesBytes(utf8.encode(ca));
      }
      context.setClientAuthoritiesBytes(utf8.encode(clientCaPem.join('\n')));
    }

    final serverSocket = await SecureServerSocket.bind(
      address,
      port,
      context,
      supportedProtocols: ['h2'],
      requestClientCertificate: requestClientCertificate,
    );
    _serverSocket = serverSocket;

    serverSocket.listen(
      _handleSocket,
      onError: (Object error) => logger.warn('Mock APNs server socket error.', error),
    );

    return serverSocket.port;
  }

  void _handleSocket(SecureSocket socket) {
    final alpn = socket.selectedProtocol;
    if (alpn != null && alpn != 'h2') {
      logger.warn('Client did not negotiate HTTP/2; closing connection.');
      socket.destroy();
      return;
    }

    _sockets.add(socket);
    final connection = ServerTransportConnection.viaSocket(socket);
    _connections.add(connection);
    socket.done.then((_) => _sockets.remove(socket)).catchError((Object _) {
      _sockets.remove(socket);
      return false;
    });

    final PushNotificationHandler handler;
    try {
      handler = handlerFactory.buildHandler(MockApnsSession(socket.peerCertificate));
    } catch (error) {
      logger.warn('Could not build handler for connection.', error);
      socket.destroy();
      return;
    }

    connection.incomingStreams.listen(
      (stream) => _handleStream(stream, socket, handler),
      onError: (Object error) =>
          logger.debug('Mock APNs server connection error.', error),
    );
  }

  Future<void> _handleStream(ServerTransportStream stream, SecureSocket socket,
      PushNotificationHandler handler) async {
    Map<String, String>? headers;
    final chunks = BytesBuilder(copy: false);
    final requestComplete = Completer<void>();

    stream.incomingMessages.listen(
      (message) {
        if (message is HeadersStreamMessage) {
          headers ??= {
            for (final header in message.headers)
              utf8.decode(header.name): utf8.decode(header.value),
          };
        } else if (message is DataStreamMessage) {
          chunks.add(message.bytes);
        }
        if (message.endStream && !requestComplete.isCompleted) {
          requestComplete.complete();
        }
      },
      onError: (Object error) {
        if (!requestComplete.isCompleted) {
          requestComplete.completeError(error);
        }
      },
      onDone: () {
        if (!requestComplete.isCompleted) requestComplete.complete();
      },
    );

    try {
      await requestComplete.future;
    } catch (_) {
      return;
    }
    if (headers == null) return;

    if (responseDelay > Duration.zero) {
      await Future<void>.delayed(responseDelay);
    }

    final requestHeaders = headers!;
    final payload = chunks.takeBytes();
    final path = requestHeaders[':path'] ?? '';

    if (rawResponder != null) {
      rawResponder!(stream, requestHeaders, payload);
      return;
    }

    try {
      if (path.startsWith('/1/apps/') &&
          handlerFactory is ChannelManagementHandler) {
        final response = await (handlerFactory as ChannelManagementHandler)
            .handleChannelManagement(
                MockApnsSession(socket.peerCertificate), requestHeaders, payload);
        _sendResponse(stream, response.statusCode, response.headers, response.body);
        return;
      }

      await handler.handlePushNotification(requestHeaders, payload);
      _sendAccepted(stream, requestHeaders, path);
    } on RejectedNotificationError catch (error) {
      _sendRejected(stream, requestHeaders, path, error);
    } catch (error, stackTrace) {
      logger.error('Mock APNs server handler failed.', '$error\n$stackTrace');
      _sendResponse(
          stream,
          500,
          const {},
          Uint8List.fromList(
              utf8.encode(jsonEncode({'reason': 'InternalServerError'}))));
    }
  }

  void _sendAccepted(ServerTransportStream stream,
      Map<String, String> requestHeaders, String path) {
    final isBroadcast = path.startsWith('/4/broadcasts/apps/');
    final headers = <String, String>{':status': '200'};
    if (isBroadcast) {
      headers['apns-request-id'] =
          requestHeaders['apns-request-id'] ?? randomUuid();
      headers['apns-unique-id'] = randomUuid();
    } else {
      headers['apns-id'] = requestHeaders['apns-id'] ?? randomUuid();
      headers['apns-unique-id'] = randomUuid();
    }
    _sendResponse(stream, 200, headers, null);
  }

  void _sendRejected(ServerTransportStream stream,
      Map<String, String> requestHeaders, String path,
      RejectedNotificationError error) {
    final isBroadcast = path.startsWith('/4/broadcasts/apps/');
    final headers = <String, String>{
      ':status': '${error.rejectionReason.status}',
    };
    if (isBroadcast) {
      headers['apns-request-id'] =
          requestHeaders['apns-request-id'] ?? randomUuid();
    } else {
      headers['apns-id'] = requestHeaders['apns-id'] ?? randomUuid();
    }

    final body = <String, Object?>{'reason': error.rejectionReason.reason};
    final timestamp = error.deviceTokenExpirationTimestamp;
    if (timestamp != null) {
      body['timestamp'] = timestamp.millisecondsSinceEpoch;
    }
    _sendResponse(stream, error.rejectionReason.status, headers,
        Uint8List.fromList(utf8.encode(jsonEncode(body))));
  }

  void _sendResponse(ServerTransportStream stream, int status,
      Map<String, String> headers, Uint8List? body) {
    try {
      final allHeaders = <String, String>{':status': '$status', ...headers};
      stream.sendHeaders(
        allHeaders.entries
            .map((entry) => Header.ascii(entry.key, entry.value))
            .toList(),
        endStream: body == null || body.isEmpty,
      );
      if (body != null && body.isNotEmpty) {
        stream.sendData(body, endStream: true);
      }
    } catch (error) {
      logger.debug('Could not send mock server response.', error);
    }
  }

  /// Stops the server and closes every connection.
  Future<void> stop() async {
    await _serverSocket?.close();
    _serverSocket = null;
    for (final connection in _connections) {
      try {
        await connection.terminate();
      } catch (_) {}
    }
    _connections.clear();
    for (final socket in _sockets) {
      socket.destroy();
    }
    _sockets.clear();
  }
}
