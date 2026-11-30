/// The connection machinery shared by every client in this library.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'auth.dart';
import 'cancellation.dart';
import 'connection.dart';
import 'constants.dart';
import 'errors.dart';
import 'logger.dart';
import 'notification.dart';
import 'pool.dart';

/// TLS client credentials for certificate-based authentication: a PEM
/// certificate chain and private key.
///
/// To convert a PKCS#12 bundle from Apple:
/// `openssl pkcs12 -in push-cert.p12 -clcerts -nokeys -out cert.pem` and
/// `openssl pkcs12 -in push-cert.p12 -nocerts -nodes -out key.pem`.
class ApnsClientCredentials {
  /// The PEM-encoded certificate chain.
  final String certificatePem;

  /// The PEM-encoded private key.
  final String privateKeyPem;

  /// The passphrase protecting the private key, if any.
  final String? passphrase;

  ApnsClientCredentials({
    required this.certificatePem,
    required this.privateKeyPem,
    this.passphrase,
  });
}

/// Connection and authentication options shared by every client in this
/// library.
class ApnsHttp2ClientOptions {
  /// The server to connect to, e.g. [productionApnsHost] or
  /// [developmentApnsHost].
  final String host;

  /// The server port. Each client documents its default.
  final int? port;

  /// Signing key for token-based authentication. Provide either this or
  /// [clientCredentials], never both.
  final ApnsSigningKey? signingKey;

  /// Lifetime of authentication tokens. Defaults to 50 minutes; change it only
  /// if Apple does.
  final Duration tokenExpiration;

  /// Client certificate and key for TLS-based authentication. Provide either
  /// this or [signingKey], never both.
  final ApnsClientCredentials? clientCredentials;

  /// PEM CA roots used to verify the server, ADDED to the system trust roots
  /// (additive, unlike the Go/Rust ports which replace defaults). This is
  /// trust-store configuration, not certificate/public-key pinning: adding a CA
  /// trusts any certificate it signs. For true pinning, use [onBadCertificate]
  /// or a custom [securityContextProvider].
  final List<String>? trustedServerCertificates;

  /// Builds the [SecurityContext] for each new connection, e.g. to pick up
  /// rotated certificates. Takes precedence over [clientCredentials] and
  /// [trustedServerCertificates].
  final SecurityContext Function()? securityContextProvider;

  /// The maximum number of connections the client keeps to the server.
  /// Defaults to 1.
  final int concurrentConnections;

  /// How long to wait for a connection to be established before giving up. No
  /// limit by default.
  final Duration? connectionTimeout;

  /// Close connections that have been idle this long (they reopen on demand).
  /// [Duration.zero] disables.
  final Duration closeAfterIdle;

  /// How long [ApnsHttp2Client.close] waits for in-flight requests before
  /// forcibly closing connections.
  final Duration? gracefulShutdownTimeout;

  /// Opens the raw socket to the server (e.g. through a SOCKS or HTTP CONNECT
  /// proxy). The connection wraps it in TLS itself.
  final ApnsSocketFactory? socketFactory;

  /// An optional custom certificate-verification hook for certificate pinning
  /// or trusting a private CA. See [ApnsConnectionOptions.onBadCertificate].
  /// Returning `true` accepts a certificate the default verification rejected.
  final bool Function(X509Certificate)? onBadCertificate;

  /// Accept a missing (`null`) ALPN result as HTTP/2. Defaults to `true` because
  /// some Dart runtimes do not report the negotiated protocol (D3). Set to
  /// `false` to require an explicit `h2`. An explicit non-`h2` protocol is always
  /// rejected.
  final bool allowMissingAlpn;

  /// Bounds how many acquisitions may wait for a connection at once (X1).
  /// 0 means unbounded. When the queue is full, acquisition throws
  /// [OverloadError] instead of growing an unbounded hidden queue.
  final int maxQueuedRequests;

  /// Bounds how long an acquisition waits for a connection (X1). Zero means no
  /// deadline; on expiry it throws [AcquireTimeoutError].
  final Duration acquireTimeout;

  /// Caps the reply body read into memory (X1). Defaults to 1 MiB.
  final int maxResponseBodySize;

  /// Client-side cap on concurrent in-flight streams per connection (X1).
  /// 0 relies on the peer's stream limit only.
  final int maxConcurrentStreams;

  /// Receives metrics about the client's behavior and performance.
  final ApnsClientMetricsListener? metricsListener;

  /// Receives log messages. Silent by default.
  final ApnsLogger logger;

  ApnsHttp2ClientOptions({
    required this.host,
    this.port,
    this.signingKey,
    this.tokenExpiration = defaultTokenExpiration,
    this.clientCredentials,
    this.trustedServerCertificates,
    this.securityContextProvider,
    this.concurrentConnections = 1,
    this.connectionTimeout,
    this.closeAfterIdle = defaultCloseAfterIdle,
    this.gracefulShutdownTimeout,
    this.socketFactory,
    this.onBadCertificate,
    this.allowMissingAlpn = true,
    this.maxQueuedRequests = 0,
    this.acquireTimeout = Duration.zero,
    this.maxResponseBodySize = 1 << 20,
    this.maxConcurrentStreams = 0,
    this.metricsListener,
    this.logger = const NoopLogger(),
  });
}

/// How often to retry a request the server refused before processing
/// (RST_STREAM with REFUSED_STREAM).
const _maxRetriesForUnprocessedRequests = 3;

/// The connection machinery behind `ApnsClient` and
/// `ApnsChannelManagementClient`: option validation, authentication, the
/// connection pool, retries for unprocessed requests, and graceful shutdown.
abstract class ApnsHttp2Client {
  final ApnsClientMetricsListener metricsListener;
  final ApnsLogger logger;
  final ApnsConnectionPool _pool;
  bool _closed = false;
  Future<void>? _closeFuture;

  ApnsHttp2Client(ApnsHttp2ClientOptions options, int defaultPort)
      : metricsListener = options.metricsListener ?? const NoopMetricsListener(),
        logger = options.logger,
        _pool = _buildPool(options, defaultPort) {
    if (options.host.isEmpty) {
      throw ArgumentError('No APNs server address specified.');
    }
    if (options.signingKey == null && options.clientCredentials == null) {
      throw ArgumentError(
          'No client credentials specified; either TLS credentials (a certificate/private key) '
          'or an APNs signing key must be provided before building a client.');
    }
    if (options.signingKey != null && options.clientCredentials != null) {
      throw ArgumentError('Clients may not have both a signing key and TLS credentials.');
    }
    if (options.concurrentConnections < 1) {
      throw ArgumentError.value(options.concurrentConnections,
          'concurrentConnections', 'Must be a positive integer');
    }
    final port = options.port;
    if (port != null && (port < 1 || port > 65535)) {
      throw ArgumentError.value(port, 'port', 'Must be between 1 and 65535');
    }
  }

  static ApnsConnectionPool _buildPool(ApnsHttp2ClientOptions options, int defaultPort) {
    final tokenProvider = options.signingKey != null
        ? AuthenticationTokenProvider(options.signingKey!, options.tokenExpiration)
        : null;

    SecurityContext defaultSecurityContext() {
      final context = SecurityContext(withTrustedRoots: true);
      final trusted = options.trustedServerCertificates;
      if (trusted != null) {
        for (final pem in trusted) {
          context.setTrustedCertificatesBytes(utf8.encode(pem));
        }
      }
      final credentials = options.clientCredentials;
      if (credentials != null) {
        context.useCertificateChainBytes(utf8.encode(credentials.certificatePem));
        context.usePrivateKeyBytes(utf8.encode(credentials.privateKeyPem),
            password: credentials.passphrase);
      }
      return context;
    }

    final connectionOptions = ApnsConnectionOptions(
      host: options.host,
      port: options.port ?? defaultPort,
      securityContext: options.securityContextProvider ?? defaultSecurityContext,
      connectionTimeout: options.connectionTimeout,
      closeAfterIdle: options.closeAfterIdle,
      gracefulShutdownTimeout: options.gracefulShutdownTimeout,
      tokenProvider: tokenProvider,
      socketFactory: options.socketFactory,
      logger: options.logger,
      onBadCertificate: options.onBadCertificate,
      allowMissingAlpn: options.allowMissingAlpn,
      maxResponseBodyBytes: options.maxResponseBodySize,
      maxConcurrentStreams: options.maxConcurrentStreams,
    );

    return ApnsConnectionPool(
      (abort) => ApnsConnection.connect(connectionOptions, abort: abort),
      options.concurrentConnections,
      options.metricsListener ?? const NoopMetricsListener(),
      options.logger,
      shutdownDeadline: options.gracefulShutdownTimeout ?? const Duration(seconds: 30),
      maxQueued: options.maxQueuedRequests,
      acquireTimeout: options.acquireTimeout,
    );
  }

  /// Gracefully shuts down the client, closing all connections. Requests
  /// already sent to the server are allowed to finish; requests still waiting
  /// for a connection fail. Clients cannot be reused once closed.
  Future<void> close() {
    if (_closeFuture == null) {
      logger.info('Shutting down APNs client.');
      _closed = true;
      _closeFuture = _pool.close();
    }
    return _closeFuture!;
  }

  /// `true` once [close] has been called.
  bool get isClosed => _closed;

  /// Sends a request on a pooled connection, retrying (on another connection if
  /// need be) when the server did not process it. Throws [ClientClosedError]
  /// once the client is closed.
  Future<ApnsRawResponse> request(Map<String, String> headers, List<int>? body,
      {void Function()? onWritten, ApnsCancellation? cancellation}) async {
    try {
      if (_closed) {
        throw ClientClosedError();
      }
      if (cancellation != null && cancellation.isCancelled) {
        throw RequestCancelledError();
      }
      for (var attempt = 0;; attempt++) {
        final connection = await _pool.acquire(cancellation: cancellation);

        try {
          return await connection.request(headers, body,
              onWritten: onWritten, cancellation: cancellation);
        } catch (error) {
          // A cancelled request may have been submitted; never replay it (D2).
          if (error is RequestCancelledError) {
            metricsListener.handleRequestCancelled(error.deliveryUnknown);
            rethrow;
          }
          if (error is ConnectionSaturatedError) {
            // Healthy connection at its stream cap (B2): re-acquire so the pool
            // can wait for capacity or use another connection. Does not consume
            // the unprocessed-retry budget, mark the connection dead, or replay
            // the request; bounded by cancellation and the acquisition deadline.
            if (cancellation?.isCancelled ?? false) rethrow;
            attempt--;
            continue;
          }
          final unprocessed =
              error is RefusedStreamError || error is ConnectionNotUsableError;
          if (unprocessed &&
              !_closed &&
              !(cancellation?.isCancelled ?? false) &&
              attempt < _maxRetriesForUnprocessedRequests) {
            logger.debug('Request was not processed by the server; retrying.', error);
            continue;
          }
          rethrow;
        }
      }
    } catch (error) {
      final closedUnderneath =
          error is ConnectionNotUsableError || error is PoolClosedError;
      throw _closed && closedUnderneath ? ClientClosedError() : error;
    } finally {
      // Own the request deadline at the outer layer: release it once after
      // acquisition and all attempts, never between retries (F6).
      cancellation?.releaseTimer();
    }
  }
}
