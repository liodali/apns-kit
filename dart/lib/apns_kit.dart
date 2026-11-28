/// An HTTP/2 client for the Apple Push Notification service (APNs), with
/// first-class Live Activities support, broadcast push and channel management.
///
/// An independent Dart implementation inspired by the design of
/// [Pushy](https://github.com/jchambers/pushy) (Java): long-lived multiplexed
/// HTTP/2 connections, a bounded connection pool with backoff, token- and
/// certificate-based authentication, payload builders, and a mock APNs server
/// for tests.
library apns_kit;

export 'src/auth.dart';
export 'src/base_client.dart';
export 'src/cancellation.dart';
export 'src/channel_management.dart';
export 'src/client.dart';
export 'src/connection.dart' show ApnsSocketFactory;
export 'src/constants.dart';
export 'src/errors.dart';
export 'src/live_activity.dart';
export 'src/logger.dart';
export 'src/notification.dart';
export 'src/payload_builder.dart';
export 'src/rejection_reason.dart';
export 'src/server/mock_apns_server.dart';
