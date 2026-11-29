/// The APNs client: send notifications and broadcast Live Activity updates.
library;

import 'dart:convert';

import 'auth.dart';
import 'base_client.dart';
import 'cancellation.dart';
import 'connection.dart';
import 'constants.dart';
import 'errors.dart';
import 'live_activity.dart';
import 'logger.dart';
import 'notification.dart';

/// An HTTP/2 client for the Apple Push Notification service. Clients are
/// long-lived and safe to share: create one per credential set at startup and
/// reuse it for every notification.
///
/// ```dart
/// final client = ApnsClient(ApnsHttp2ClientOptions(
///   host: developmentApnsHost,
///   signingKey: await ApnsSigningKey.loadFromPkcs8File(
///       'AuthKey_ABC123DEFG.p8', 'TEAMID1234', 'ABC123DEFG'),
/// ));
///
/// final response = await client.sendNotification(SimpleApnsPushNotification(
///   token: deviceToken,
///   topic: 'com.example.app',
///   payload: ApnsPayloadBuilder().setAlertBody('Hello!').build(),
/// ));
/// ```
class ApnsClient extends ApnsHttp2Client {
  /// The port defaults to [defaultApnsPort] (443); APNs also listens on 2197.
  ApnsClient(ApnsHttp2ClientOptions options) : super(options, defaultApnsPort);

  /// Sends a push notification to a device (or to a Live Activity push token;
  /// see [LiveActivityPushNotification]).
  ///
  /// The returned future completes once the gateway has accepted or rejected
  /// the notification. Acceptance means the notification may be delivered at
  /// some point; delivery is not guaranteed. Rejection handling depends on the
  /// status: 400/404/405/410/413 rejections are permanent — don't send the same
  /// notification again unchanged; 403 calls for fixing authentication (an
  /// expired provider token is refreshed automatically); 429 means throttling
  /// (back off, then retry); 500 and 503 are transient service failures (retry
  /// later).
  ///
  /// The future completes with an error if the request did not complete (e.g.
  /// the connection failed). Failures before submission are retried
  /// automatically; a [StreamClosedBeforeReplyError] means the request was
  /// submitted but no reply arrived — APNs may have processed it, so resending
  /// may duplicate delivery.
  Future<PushNotificationResponse> sendNotification(
      ApnsPushNotification notification,
      {ApnsCancellation? cancellation}) async {
    if (isClosed) {
      throw ClientClosedError();
    }

    final stopwatch = Stopwatch()..start();
    try {
      final response = parseNotificationResponse(
        notification,
        await request(
          buildNotificationHeaders(notification),
          utf8.encode(notification.payload),
          onWritten: () => metricsListener.handleNotificationSent(notification.topic),
          cancellation: cancellation,
        ),
        logger,
      );
      metricsListener.handleNotificationAcknowledged(response, stopwatch.elapsed);
      if (!response.accepted) {
        metricsListener.handleNotificationRejected(
            response.statusCode, response.rejectionReason);
      }
      return response;
    } catch (_) {
      metricsListener.handleWriteFailure(notification.topic);
      rethrow;
    }
  }

  /// Broadcasts a Live Activity update to every device subscribed to a channel
  /// (iOS 18+). Create channels with `ApnsChannelManagementClient`. Completes
  /// and fails like [sendNotification].
  ///
  /// See https://developer.apple.com/documentation/usernotifications/sending-broadcast-push-notification-requests-to-apns
  Future<BroadcastNotificationResponse> sendBroadcastNotification(
      ApnsBroadcastNotification notification,
      {ApnsCancellation? cancellation}) async {
    if (isClosed) {
      throw ClientClosedError();
    }

    final stopwatch = Stopwatch()..start();
    try {
      final response = parseBroadcastResponse(
        notification,
        await request(
          buildBroadcastHeaders(notification),
          utf8.encode(notification.payload),
          onWritten: () =>
              metricsListener.handleNotificationSent(notification.bundleId),
          cancellation: cancellation,
        ),
      );
      metricsListener.handleBroadcastNotificationAcknowledged(
          response, stopwatch.elapsed);
      return response;
    } catch (_) {
      metricsListener.handleWriteFailure(notification.bundleId);
      rethrow;
    }
  }
}

/// Builds an [ApnsClient] with Pushy's method names, for callers porting from
/// the Java library.
class ApnsClientBuilder {
  String? _host;
  int? _port;
  ApnsSigningKey? _signingKey;
  ApnsClientCredentials? _clientCredentials;
  List<String>? _trustedServerCertificates;
  int _concurrentConnections = 1;
  Duration? _connectionTimeout;
  Duration _closeAfterIdle = defaultCloseAfterIdle;
  Duration? _gracefulShutdownTimeout;
  Duration _tokenExpiration = defaultTokenExpiration;
  ApnsSocketFactory? _socketFactory;
  ApnsClientMetricsListener? _metricsListener;
  ApnsLogger _logger = const NoopLogger();

  ApnsClientBuilder setApnsServer(String host, [int? port]) {
    _host = host;
    _port = port;
    return this;
  }

  ApnsClientBuilder setSigningKey(ApnsSigningKey signingKey) {
    _signingKey = signingKey;
    return this;
  }

  ApnsClientBuilder setClientCredentials(ApnsClientCredentials credentials) {
    _clientCredentials = credentials;
    return this;
  }

  ApnsClientBuilder setTrustedServerCertificates(List<String> certificates) {
    _trustedServerCertificates = certificates;
    return this;
  }

  ApnsClientBuilder setConcurrentConnections(int concurrentConnections) {
    _concurrentConnections = concurrentConnections;
    return this;
  }

  ApnsClientBuilder setConnectionTimeout(Duration timeout) {
    _connectionTimeout = timeout;
    return this;
  }

  ApnsClientBuilder setCloseAfterIdle(Duration duration) {
    _closeAfterIdle = duration;
    return this;
  }

  ApnsClientBuilder setGracefulShutdownTimeout(Duration timeout) {
    _gracefulShutdownTimeout = timeout;
    return this;
  }

  ApnsClientBuilder setTokenExpiration(Duration duration) {
    _tokenExpiration = duration;
    return this;
  }

  ApnsClientBuilder setSocketFactory(ApnsSocketFactory factory) {
    _socketFactory = factory;
    return this;
  }

  ApnsClientBuilder setMetricsListener(ApnsClientMetricsListener listener) {
    _metricsListener = listener;
    return this;
  }

  ApnsClientBuilder setLogger(ApnsLogger logger) {
    _logger = logger;
    return this;
  }

  ApnsClient build() {
    final host = _host;
    if (host == null) {
      throw StateError('No APNs server address specified.');
    }
    return ApnsClient(ApnsHttp2ClientOptions(
      host: host,
      port: _port,
      signingKey: _signingKey,
      clientCredentials: _clientCredentials,
      trustedServerCertificates: _trustedServerCertificates,
      concurrentConnections: _concurrentConnections,
      connectionTimeout: _connectionTimeout,
      closeAfterIdle: _closeAfterIdle,
      gracefulShutdownTimeout: _gracefulShutdownTimeout,
      tokenExpiration: _tokenExpiration,
      socketFactory: _socketFactory,
      metricsListener: _metricsListener,
      logger: _logger,
    ));
  }
}
