/// Push notifications and the APNs gateway's responses.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'constants.dart';
import 'logger.dart';

/// The type of a push notification, sent as the `apns-push-type` header. Apple
/// requires this header for watchOS 6+ and recommends it for all platforms.
/// Several types require a suffix on the `apns-topic` (noted below).
///
/// See https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns
enum PushType {
  /// Paired accessory responses; topic `<bundle ID>.push-type.accessory`.
  accessory('accessory'),
  alert('alert'),
  background('background'),

  /// Topic `<bundle ID>.complication`.
  complication('complication'),

  /// Reloads controls; topic `<bundle ID>.push-type.controls`.
  controls('controls'),

  /// Topic `<bundle ID>.pushkit.fileprovider`.
  fileprovider('fileprovider'),

  /// Live Activity updates; topic `<bundle ID>.push-type.liveactivity`.
  liveActivity('liveactivity'),

  /// Topic `<bundle ID>.location-query`; token-based authentication only.
  location('location'),
  mdm('mdm'),

  /// Topic `<bundle ID>.voip-ptt`.
  pushToTalk('pushtotalk'),

  /// Topic `<bundle ID>.voip`.
  voip('voip'),

  /// WidgetKit widget updates; topic `<bundle ID>.push-type.widgets`.
  widgets('widgets');

  /// The value sent in the `apns-push-type` header.
  final String headerValue;

  const PushType(this.headerValue);

  /// Parses a header value, or returns `null` if it is not a known push type.
  static PushType? fromHeaderValue(String value) {
    for (final type in values) {
      if (type.headerValue == value) return type;
    }
    return null;
  }
}

/// The priority with which APNs should deliver a notification, sent as the
/// `apns-priority` header.
enum DeliveryPriority {
  /// Deliver immediately.
  immediate(10),

  /// Deliver at a time that takes the device's power considerations into account.
  conservePower(5),

  /// Prioritize the device's power considerations over all other factors; never
  /// wake the device.
  doNotAwaken(1);

  /// The value sent in the `apns-priority` header.
  final int headerValue;

  const DeliveryPriority(this.headerValue);

  /// Parses a header value, or returns `null` if it is not a known priority.
  static DeliveryPriority? fromHeaderValue(int value) {
    for (final priority in values) {
      if (priority.headerValue == value) return priority;
    }
    return null;
  }
}

/// A push notification to be sent to the APNs gateway.
///
/// [expiration] is either a [DateTime] (APNs stores the notification until
/// then), the integer `0` (deliver once, never store), or `null` (no
/// `apns-expiration` header is sent and APNs applies its own storage policy).
abstract interface class ApnsPushNotification {
  /// The hex-encoded token of the destination device.
  String get token;

  /// The JSON payload of the notification, e.g. built with `ApnsPayloadBuilder`.
  String get payload;

  /// The topic; usually the app's bundle ID (plus `.voip` etc. for some types).
  String get topic;

  /// A [DateTime], the integer `0`, or `null`. See the class docs.
  Object? get expiration;

  /// The delivery priority; APNs defaults to immediate when omitted.
  DeliveryPriority? get priority;

  /// The push type, sent as the `apns-push-type` header.
  PushType? get pushType;

  /// An identifier APNs uses to coalesce several notifications into one; at
  /// most 64 bytes.
  String? get collapseId;

  /// A canonical UUID identifying the notification; APNs generates one when
  /// omitted.
  String? get apnsId;
}

/// A typed APNs expiration (M3): the three wire meanings are explicit, so invalid
/// values cannot compile. Pass one to a notification's `expiration`, or keep using
/// the legacy [DateTime] / `0` / `null` forms.
sealed class ApnsExpiration {
  const ApnsExpiration();

  /// Omit the `apns-expiration` header; APNs applies its own storage policy.
  const factory ApnsExpiration.omit() = _OmitExpiration;

  /// Deliver once and do not store (`apns-expiration: 0`).
  const factory ApnsExpiration.deliverOnce() = _DeliverOnceExpiration;

  /// Store until [timestamp] (`apns-expiration`: epoch seconds).
  const factory ApnsExpiration.at(DateTime timestamp) = _AtExpiration;

  /// The `apns-expiration` header value, or `null` to omit the header.
  String? get headerValue;

  /// Converts a legacy expiration ([DateTime], the integer `0`, `null`, or an
  /// [ApnsExpiration]) to a typed value. Throws [ArgumentError] for anything else.
  static ApnsExpiration fromLegacy(Object? value) {
    if (value == null) return const ApnsExpiration.omit();
    if (value == 0) return const ApnsExpiration.deliverOnce();
    if (value is DateTime) return ApnsExpiration.at(value);
    if (value is ApnsExpiration) return value;
    throw ArgumentError.value(value, 'expiration',
        'Must be a DateTime, the integer 0, null, or an ApnsExpiration');
  }
}

class _OmitExpiration extends ApnsExpiration {
  const _OmitExpiration();
  @override
  String? get headerValue => null;
}

class _DeliverOnceExpiration extends ApnsExpiration {
  const _DeliverOnceExpiration();
  @override
  String? get headerValue => '0';
}

class _AtExpiration extends ApnsExpiration {
  const _AtExpiration(this.timestamp);
  final DateTime timestamp;
  @override
  String? get headerValue {
    final seconds = timestamp.millisecondsSinceEpoch ~/ 1000;
    return '${seconds < 0 ? 0 : seconds}';
  }
}

/// Shared optional request options composed into concrete notifications (M1).
/// Required routing fields (token/topic/payload) stay in the notification
/// constructors; this carries the reusable optional settings so they are not
/// redeclared per request type.
///
/// [expiration] uses the same forms as the notification constructors
/// ([ApnsExpiration], [DateTime], `0`, or `null` to omit the header).
class NotificationOptions {
  final Object? expiration;
  final DeliveryPriority? priority;
  final String? collapseId;
  final String? apnsId;

  const NotificationOptions({
    this.expiration,
    this.priority,
    this.collapseId,
    this.apnsId,
  });
}

/// Validates an expiration value: an [ApnsExpiration], a [DateTime], the integer
/// `0`, or `null`.
void checkExpiration(Object? expiration) {
  if (expiration is ApnsExpiration) return;
  if (expiration != null && expiration is! DateTime && expiration != 0) {
    throw ArgumentError.value(
        expiration, 'expiration', 'Must be a DateTime, the integer 0, or null');
  }
}

/// A simple, immutable push notification with the same defaults as Pushy's
/// `SimpleApnsPushNotification`: it expires one day after creation and is
/// delivered with [DeliveryPriority.immediate] priority.
class SimpleApnsPushNotification implements ApnsPushNotification {
  @override
  final String token;
  @override
  final String topic;
  @override
  final String payload;
  @override
  final Object? expiration;
  @override
  final DeliveryPriority? priority;
  @override
  final PushType? pushType;
  @override
  final String? collapseId;
  @override
  final String? apnsId;

  /// Creates a notification. When [expiration] is omitted entirely it defaults
  /// to one day from now; pass `null` explicitly to send no expiration header,
  /// or `0` for deliver-once semantics.
  SimpleApnsPushNotification({
    required this.token,
    required this.topic,
    required this.payload,
    Object? expiration = _defaultExpirationSentinel,
    this.priority = DeliveryPriority.immediate,
    this.pushType,
    this.collapseId,
    this.apnsId,
  }) : expiration = identical(expiration, _defaultExpirationSentinel)
            ? DateTime.now().add(defaultExpirationPeriod)
            : expiration {
    checkExpiration(this.expiration);
  }

  /// Creates a notification composing shared [NotificationOptions] (M1). Routing
  /// fields stay explicit; [options] supplies expiration/priority/collapseId/
  /// apnsId. A null [NotificationOptions.expiration] omits the header — use the
  /// main constructor for the one-day default.
  SimpleApnsPushNotification.withOptions({
    required String token,
    required String topic,
    required String payload,
    NotificationOptions options = const NotificationOptions(),
    PushType? pushType,
  }) : this(
          token: token,
          topic: topic,
          payload: payload,
          expiration: options.expiration,
          priority: options.priority ?? DeliveryPriority.immediate,
          pushType: pushType,
          collapseId: options.collapseId,
          apnsId: options.apnsId,
        );

  static const _defaultExpirationSentinel = Object();

  static const _copyUnset = Object();

  /// Returns a copy with the given fields replaced (M8). Nullable fields
  /// ([expiration], [pushType], [collapseId], [apnsId]) use a sentinel so passing
  /// `null` explicitly clears them, while omitting them keeps the current value.
  SimpleApnsPushNotification copyWith({
    String? token,
    String? topic,
    String? payload,
    Object? expiration = _copyUnset,
    Object? priority = _copyUnset,
    Object? pushType = _copyUnset,
    Object? collapseId = _copyUnset,
    Object? apnsId = _copyUnset,
  }) =>
      SimpleApnsPushNotification(
        token: token ?? this.token,
        topic: topic ?? this.topic,
        payload: payload ?? this.payload,
        expiration: identical(expiration, _copyUnset) ? this.expiration : expiration,
        priority: identical(priority, _copyUnset) ? this.priority : priority as DeliveryPriority?,
        pushType: identical(pushType, _copyUnset) ? this.pushType : pushType as PushType?,
        collapseId: identical(collapseId, _copyUnset) ? this.collapseId : collapseId as String?,
        apnsId: identical(apnsId, _copyUnset) ? this.apnsId : apnsId as String?,
      );

  @override
  String toString() => 'SimpleApnsPushNotification{token: $token, '
      'topic: $topic, payload: $payload, expiration: $expiration, '
      'priority: $priority, pushType: $pushType, collapseId: $collapseId, '
      'apnsId: $apnsId}';
}

/// The APNs gateway's answer to a notification. Rejection handling depends on
/// [statusCode]: 400/404/405/410/413 are permanent (don't send the same
/// notification again unchanged); 403 calls for fixing authentication; 429
/// means throttling (back off, then retry); 500 and 503 are transient (retry
/// later).
class PushNotificationResponse {
  /// The notification that was sent.
  final ApnsPushNotification pushNotification;

  /// `true` if the gateway accepted the notification, `false` if it rejected it.
  final bool accepted;

  /// The HTTP status code of the gateway's response.
  final int statusCode;

  /// The `apns-id` the gateway assigned to (or echoed for) the notification.
  final String? apnsId;

  /// The `apns-unique-id` the development gateway assigns so notifications can
  /// be looked up in Apple's console.
  final String? apnsUniqueId;

  /// Why the gateway rejected the notification, or `null` if it was accepted.
  final String? rejectionReason;

  /// For notifications rejected because the device token is no longer valid,
  /// the time at which APNs confirmed the token stopped being valid for the
  /// topic. Stop sending to the token if it has not been re-registered since.
  final DateTime? tokenInvalidationTimestamp;

  PushNotificationResponse({
    required this.pushNotification,
    required this.accepted,
    required this.statusCode,
    this.apnsId,
    this.apnsUniqueId,
    this.rejectionReason,
    this.tokenInvalidationTimestamp,
  });
}

/// A raw HTTP/2 response from an APNs server.
class ApnsRawResponse {
  final int statusCode;
  final Map<String, String> headers;
  final Uint8List body;

  ApnsRawResponse(this.statusCode, this.headers, this.body);

  String? header(String name) => headers[name];
}

/// Extracts `reason` and `timestamp` from an APNs error body.
({String? reason, DateTime? timestamp, bool parsed}) parseErrorBody(
    Uint8List body) {
  if (body.isEmpty) return (reason: null, timestamp: null, parsed: false);
  try {
    final decoded = jsonDecode(utf8.decode(body));
    if (decoded is! Map<String, dynamic>) {
      return (reason: null, timestamp: null, parsed: false);
    }
    final reason = decoded['reason'];
    final timestamp = decoded['timestamp'];
    return (
      reason: reason is String ? reason : null,
      timestamp: timestamp is num
          ? DateTime.fromMillisecondsSinceEpoch(timestamp.toInt())
          : null,
      parsed: true,
    );
  } catch (_) {
    return (reason: null, timestamp: null, parsed: false);
  }
}

const _apnsPathPrefix = '/3/device/';

/// Formats an expiration as the `apns-expiration` header value, or `null` to
/// omit the header.
String? formatExpiration(Object? expiration) {
  if (expiration is ApnsExpiration) return expiration.headerValue;
  if (expiration == 0) return '0';
  if (expiration is DateTime) {
    final seconds = expiration.millisecondsSinceEpoch ~/ 1000;
    return '${seconds < 0 ? 0 : seconds}';
  }
  return null;
}

/// Builds the HTTP/2 request headers for a device notification.
Map<String, String> buildNotificationHeaders(ApnsPushNotification notification) {
  final headers = <String, String>{
    ':method': 'POST',
    ':path': '$_apnsPathPrefix${notification.token}',
  };

  final expiration = formatExpiration(notification.expiration);
  if (expiration != null) headers['apns-expiration'] = expiration;
  if (notification.collapseId != null) {
    headers['apns-collapse-id'] = notification.collapseId!;
  }
  if (notification.priority != null) {
    headers['apns-priority'] = '${notification.priority!.headerValue}';
  }
  if (notification.pushType != null) {
    headers['apns-push-type'] = notification.pushType!.headerValue;
  }
  headers['apns-topic'] = notification.topic;
  if (notification.apnsId != null) headers['apns-id'] = notification.apnsId!;

  return headers;
}

/// Interprets the gateway's reply to a device notification.
PushNotificationResponse parseNotificationResponse(
    ApnsPushNotification notification, ApnsRawResponse response,
    [ApnsLogger logger = const NoopLogger()]) {
  final apnsId = response.header('apns-id');
  final apnsUniqueId = response.header('apns-unique-id');

  if (response.statusCode == 200) {
    return PushNotificationResponse(
      pushNotification: notification,
      accepted: true,
      statusCode: response.statusCode,
      apnsId: apnsId,
      apnsUniqueId: apnsUniqueId,
    );
  }

  final error = parseErrorBody(response.body);
  if (response.body.isEmpty) {
    logger.warn(
        'Gateway sent an end-of-stream HEADERS frame for an unsuccessful notification.');
  } else if (!error.parsed) {
    logger.error('Failed to parse error response: ${utf8.decode(response.body, allowMalformed: true)}');
  }

  return PushNotificationResponse(
    pushNotification: notification,
    accepted: false,
    statusCode: response.statusCode,
    apnsId: apnsId,
    apnsUniqueId: apnsUniqueId,
    rejectionReason: error.reason,
    tokenInvalidationTimestamp: error.timestamp,
  );
}
