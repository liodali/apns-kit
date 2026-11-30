/// A single HTTP/2 connection to the APNs gateway.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http2/transport.dart';

import 'auth.dart';
import 'cancellation.dart';
import 'errors.dart';
import 'logger.dart';
import 'notification.dart';

/// Opens the raw (pre-TLS) socket to the APNs server, e.g. through a proxy. The
/// connection wraps the returned socket in TLS itself.
typedef ApnsSocketFactory = Future<Socket> Function(String host, int port);

/// Options for an [ApnsConnection].
class ApnsConnectionOptions {
  final String host;
  final int port;

  /// Builds the TLS context for each new connection. A function (rather than a
  /// fixed context) lets credentials or trusted certificates rotate without
  /// recreating the client.
  final SecurityContext Function() securityContext;

  final Duration? connectionTimeout;
  final Duration closeAfterIdle;
  final Duration? gracefulShutdownTimeout;
  final AuthenticationTokenProvider? tokenProvider;
  final ApnsSocketFactory? socketFactory;
  final ApnsLogger logger;

  /// An optional custom certificate-verification hook, passed to
  /// [SecureSocket.connect]/[SecureSocket.secure]. Use it for certificate
  /// pinning or to trust a private CA. Returning `true` accepts a certificate
  /// the default verification rejected; returning `false` rejects it.
  final bool Function(X509Certificate)? onBadCertificate;

  /// Accept a missing (`null`) ALPN result as HTTP/2. Some Dart runtimes do not
  /// report the negotiated protocol (verified: `selectedProtocol` is `null` even
  /// when `h2` is negotiated), so this defaults to `true` for compatibility (D3).
  /// Set to `false` to require an explicit `h2` on runtimes that report ALPN. An
  /// explicit non-`h2` protocol (for example `http/1.1`) is always rejected.
  final bool allowMissingAlpn;

  /// Caps the reply body read into memory (X1). Defaults to 1 MiB.
  final int maxResponseBodyBytes;

  /// Client-side cap on concurrent in-flight streams per connection (X1).
  /// 0 relies on the peer's stream limit only.
  final int maxConcurrentStreams;

  ApnsConnectionOptions({
    required this.host,
    required this.port,
    required this.securityContext,
    this.connectionTimeout,
    this.closeAfterIdle = const Duration(seconds: 60),
    this.gracefulShutdownTimeout,
    this.tokenProvider,
    this.socketFactory,
    this.logger = const NoopLogger(),
    this.onBadCertificate,
    this.allowMissingAlpn = true,
    this.maxResponseBodyBytes = 1 << 20,
    this.maxConcurrentStreams = 0,
  });
}

/// Whether an ALPN result is acceptable for HTTP/2. By default the negotiated
/// protocol must be exactly `h2`; an explicit non-`h2` protocol such as
/// `http/1.1` is rejected. A missing (`null`) result is accepted only when
/// [allowMissing] is set (D3 compatibility escape hatch).
bool isHttp2Alpn(String? protocol, {bool allowMissing = false}) =>
    protocol == 'h2' || (allowMissing && protocol == null);

/// RST_STREAM error code REFUSED_STREAM: the server never processed the stream.
const _refusedStream = 7;

const _expiredProviderTokenReason = 'ExpiredProviderToken';

/// A single HTTP/2 connection to the APNs gateway. Notifications are
/// multiplexed over the connection as concurrent streams; the server's
/// `SETTINGS_MAX_CONCURRENT_STREAMS` limit is enforced by the HTTP/2
/// implementation, which queues streams beyond the limit.
class ApnsConnection {
  final SecureSocket _socket;
  final ClientTransportConnection _transport;
  final ApnsConnectionOptions _options;

  bool _closing = false;
  bool _closed = false;
  int _inFlightCount = 0;
  Timer? _idleTimer;
  Future<void>? _closeFuture;
  final Completer<void> _closedCompleter = Completer<void>();
  final List<void Function()> _closeListeners = [];

  /// Set by the pool to wake capacity waiters whenever a stream reservation is
  /// released (B2).
  void Function()? onCapacityReleased;

  ApnsConnection._(this._socket, this._transport, this._options) {
    _socket.done.then((_) => _handleClosed()).catchError((Object _) => _handleClosed());
    _armIdleTimer();
  }

  void _handleClosed() {
    if (_closed) return;
    _closed = true;
    _clearIdleTimer();
    _options.logger.debug('APNs connection closed.');
    final listeners = List.of(_closeListeners);
    _closeListeners.clear();
    for (final listener in listeners) {
      listener();
    }
    if (!_closedCompleter.isCompleted) _closedCompleter.complete();
  }

  /// Opens a connection and resolves once the server's first SETTINGS frame
  /// has arrived.
  static Future<ApnsConnection> connect(ApnsConnectionOptions options,
      {ApnsCancellation? abort}) {
    Socket? rawSocket;
    SecureSocket? tlsSocket;
    var abandoned = false;

    void abandon() {
      abandoned = true;
      rawSocket?.destroy();
      tlsSocket?.destroy();
    }

    // An abort (pool shutdown) is a closed-pool outcome; a timeout is its own
    // error class (F7).
    Object abandonmentError() => (abort != null && abort.isCancelled)
        ? PoolClosedError()
        : ConnectionTimeoutError(options.connectionTimeout ?? Duration.zero);

    final unregisterAbort = abort?.onCancel(abandon);

    Future<ApnsConnection> attempt() async {
      final context = options.securityContext();
      try {
        final SecureSocket socket;
        if (options.socketFactory != null) {
          final raw = await options.socketFactory!(options.host, options.port);
          rawSocket = raw;
          if (abandoned) {
            raw.destroy();
            throw abandonmentError();
          }
          socket = await SecureSocket.secure(raw,
              context: context,
              host: options.host,
              supportedProtocols: ['h2'],
              onBadCertificate: options.onBadCertificate);
        } else {
          socket = await SecureSocket.connect(options.host, options.port,
              context: context,
              supportedProtocols: ['h2'],
              onBadCertificate: options.onBadCertificate);
        }
        tlsSocket = socket;

        // D1: a timeout may have fired during TLS setup. Check immediately so a
        // late socket is destroyed now rather than waiting for peer SETTINGS.
        if (abandoned) {
          socket.destroy();
          throw abandonmentError();
        }

        final protocol = socket.selectedProtocol;
        if (!isHttp2Alpn(protocol, allowMissing: options.allowMissingAlpn)) {
          socket.destroy();
          throw ApnsError('The server did not negotiate HTTP/2 via ALPN '
              '(got $protocol).');
        }

        final transport = ClientTransportConnection.viaSocket(socket);
        await transport.onInitialPeerSettingsReceived;

        if (abandoned) {
          socket.destroy();
          throw abandonmentError();
        }

        return ApnsConnection._(socket, transport, options);
      } catch (_) {
        // Exception-safe cleanup: never leak a raw or TLS socket on failed setup.
        rawSocket?.destroy();
        tlsSocket?.destroy();
        rethrow;
      }
    }

    final timeout = options.connectionTimeout;
    Future<ApnsConnection> result = attempt();
    if (timeout != null && timeout > Duration.zero) {
      result = result.timeout(timeout, onTimeout: () {
        abandon();
        throw ConnectionTimeoutError(timeout);
      });
    }
    if (abort != null) {
      // Complete promptly on abort even if a setup stage is stalled (e.g. waiting
      // for peer SETTINGS); abandon() destroys the sockets (F7).
      result = Future.any([
        result,
        abort.whenCancelled.then((_) {
          abandon();
          throw abandonmentError();
        }),
      ]);
    }
    return result.whenComplete(() => unregisterAbort?.call());
  }

  /// `true` while the connection can accept new notifications.
  bool get isUsable => !_closing && !_closed && _transport.isOpen;

  /// The number of notifications sent on this connection that are still
  /// waiting for a reply.
  int get inFlight => _inFlightCount;

  /// Whether the connection can admit another stream under the client-side cap
  /// (B2). A zero cap defers to the peer's stream limit.
  bool get hasStreamCapacity =>
      _options.maxConcurrentStreams <= 0 ||
      _inFlightCount < _options.maxConcurrentStreams;

  /// Registers a listener that is called once when the connection has closed.
  void onClose(void Function() listener) {
    if (_closed) {
      listener();
    } else {
      _closeListeners.add(listener);
    }
  }

  /// Sends a request and resolves with the server's reply. Adds the provider
  /// token for token-based authentication. Throws if the stream closed before
  /// a reply arrived.
  ///
  /// [body] is the request body, or `null` for requests without one.
  /// [onWritten] is called once the request has been fully written to the
  /// connection.
  Future<ApnsRawResponse> request(Map<String, String> headers, List<int>? body,
      {void Function()? onWritten, ApnsCancellation? cancellation}) {
    if (!isUsable) {
      return Future.error(ConnectionNotUsableError());
    }
    if (cancellation != null && cancellation.isCancelled) {
      return Future.error(RequestCancelledError());
    }
    // Client-side stream cap (X1): at capacity, let the pool use another
    // connection rather than queueing hidden work.
    if (_options.maxConcurrentStreams > 0 &&
        _inFlightCount >= _options.maxConcurrentStreams) {
      // Healthy but full (B2): distinct from a dead connection.
      return Future.error(ConnectionSaturatedError());
    }

    final tokenProvider = _options.tokenProvider;
    final authenticationToken = tokenProvider?.getToken();
    final requestHeaders = {
      ...headers,
      if (authenticationToken != null)
        'authorization': authenticationToken.authorizationHeader,
    };

    _clearIdleTimer();
    _inFlightCount++;

    final completer = Completer<ApnsRawResponse>();
    // Once the request stream exists, the request may reach APNs; a later
    // cancellation must report delivery as unknown (D2).
    var submitted = false;
    void Function()? unregisterCancel;
    void settle(void Function() complete) {
      if (completer.isCompleted) return;
      // Unregister this attempt's cancellation callback. The request-owned
      // deadline timer is released by the outer request layer, not here, so it
      // survives acquisition failure and retries (F6).
      unregisterCancel?.call();
      _inFlightCount--;
      _armIdleTimer();
      onCapacityReleased?.call();
      complete();
    }

    final ClientTransportStream stream;
    try {
      stream = _transport.makeRequest(
        requestHeaders.entries
            .map((entry) => Header.ascii(entry.key, entry.value))
            .toList(),
        endStream: body == null,
      );
    } catch (error) {
      settle(() => completer.completeError(
          isUsable ? error : ConnectionNotUsableError()));
      return completer.future;
    }

    submitted = true;
    if (cancellation != null) {
      unregisterCancel = cancellation.onCancel(() {
        if (completer.isCompleted) return;
        // Reset only this stream (RST_STREAM CANCEL), never the connection.
        stream.terminate();
        settle(() => completer
            .completeError(RequestCancelledError(deliveryUnknown: submitted)));
      });
    }

    Map<String, String>? responseHeaders;
    final chunks = BytesBuilder(copy: false);
    var responseBytes = 0;

    void finish() {
      if (responseHeaders == null || completer.isCompleted) return;
      final response = ApnsRawResponse(
        int.parse(responseHeaders![':status']!),
        responseHeaders!,
        chunks.takeBytes(),
      );
      settle(() => completer.complete(response));

      if (authenticationToken != null &&
          response.statusCode == 403 &&
          parseErrorBody(response.body).reason == _expiredProviderTokenReason) {
        // Once APNs considers a connection's token expired, it "wedges" the
        // connection; the only way forward is a new token on a new connection.
        _options.logger.warn(
            'APNs server reports the authentication token has expired; closing connection.');
        tokenProvider?.invalidate(authenticationToken);
        unawaited(close());
      }
    }

    stream.onTerminated = (int? errorCode) {
      if (completer.isCompleted) return;
      if (errorCode == _refusedStream && responseHeaders == null) {
        // The server reduced MAX_CONCURRENT_STREAMS while this stream was in
        // flight; it was never processed.
        settle(() => completer.completeError(RefusedStreamError()));
      } else {
        settle(() => completer.completeError(StreamClosedBeforeReplyError()));
      }
    };

    StreamSubscription? sub;
    sub = stream.incomingMessages.listen(
      (message) {
        if (message is HeadersStreamMessage) {
          if (responseHeaders == null) {
            responseHeaders = {
              for (final header in message.headers)
                utf8.decode(header.name): utf8.decode(header.value),
            };
          }
          if (message.endStream) finish();
        } else if (message is DataStreamMessage) {
          responseBytes += message.bytes.length;
          if (responseBytes > _options.maxResponseBodyBytes) {
            // B3: stop consuming and reset only this stream; keep the shared
            // connection usable. settle() runs exactly once.
            sub?.cancel();
            stream.terminate();
            settle(() => completer.completeError(ResponseTooLargeError()));
            return;
          }
          chunks.add(message.bytes);
          if (message.endStream) finish();
        }
      },
      onError: (Object error) {
        settle(() =>
            completer.completeError(StreamClosedBeforeReplyError(cause: error)));
      },
      onDone: () {
        if (!completer.isCompleted) {
          settle(() => completer.completeError(StreamClosedBeforeReplyError()));
        }
      },
    );

    if (body != null) {
      stream.sendData(body, endStream: true);
    }
    onWritten?.call();

    return completer.future;
  }

  /// Closes the connection gracefully: no new notifications are accepted, and
  /// notifications already in flight are allowed to finish (up to the graceful
  /// shutdown timeout, if one was configured).
  Future<void> close() {
    if (_closeFuture == null) {
      _closing = true;
      _clearIdleTimer();

      if (!_closed) {
        final timeout = _options.gracefulShutdownTimeout;
        if (timeout != null && timeout >= Duration.zero) {
          final timer = Timer(timeout, () {
            _transport.terminate().catchError((Object _) {});
            _socket.destroy();
          });
          unawaited(_closedCompleter.future.then((_) => timer.cancel()));
        }
        _transport.finish().then((_) {
          _socket.destroy();
        }).catchError((Object _) {
          _socket.destroy();
        });
      }

      _closeFuture = _closedCompleter.future;
    }
    return _closeFuture!;
  }

  void _armIdleTimer() {
    final closeAfterIdle = _options.closeAfterIdle;
    if (closeAfterIdle <= Duration.zero ||
        _inFlightCount > 0 ||
        _closing ||
        _closed) {
      return;
    }
    _clearIdleTimer();
    _idleTimer = Timer(closeAfterIdle, () {
      _options.logger.debug('Closing idle APNs connection.');
      unawaited(close());
    });
  }

  void _clearIdleTimer() {
    _idleTimer?.cancel();
    _idleTimer = null;
  }
}
