/// Live Activity notifications: push-to-start, updates, endings and broadcast
/// push to channels (iOS 18+).
library;

import 'dart:convert';

import 'notification.dart';
import 'json_snapshot.dart';
import 'payload_builder.dart';

export 'payload_builder.dart' show LiveActivityEvent;

/// The `apns-topic` suffix Apple requires for Live Activity notifications sent
/// to a push token.
const liveActivityTopicSuffix = '.push-type.liveactivity';

/// Returns the `apns-topic` for Live Activity notifications to an app:
/// `<bundle ID>.push-type.liveactivity`.
String liveActivityTopic(String bundleId) => bundleId.endsWith(liveActivityTopicSuffix)
    ? bundleId
    : '$bundleId$liveActivityTopicSuffix';

int _epochSeconds(DateTime date) => date.millisecondsSinceEpoch ~/ 1000;

/// Live Activity alert text: a literal string, or a localized string key with
/// format arguments.
class LiveActivityAlertText {
  final String? _literal;
  final String? _locKey;
  final List<String>? _locArgs;

  const LiveActivityAlertText.literal(String text)
      : _literal = text,
        _locKey = null,
        _locArgs = null;

  const LiveActivityAlertText.localized(String locKey, [List<String> locArgs = const []])
      : _literal = null,
        _locKey = locKey,
        _locArgs = locArgs;

  Object toJson() {
    if (_literal != null) return _literal;
    return {
      'loc-key': _locKey,
      if (_locArgs != null && _locArgs.isNotEmpty) 'loc-args': List.of(_locArgs),
    };
  }

  /// Returns a copy with snapshotted localized arguments so mutating the
  /// caller's list after construction cannot change the payload (B4). The const
  /// constructors keep their compile-time usability; the builder snapshots here.
  LiveActivityAlertText snapshotted() {
    if (_literal != null) return LiveActivityAlertText.literal(_literal);
    return LiveActivityAlertText.localized(_locKey!, List.of(_locArgs ?? const []));
  }
}

/// A Live Activity notification sent to a single Live Activity push token (or
/// push-to-start token). Sets the headers Apple requires:
/// `apns-push-type: liveactivity` and
/// `apns-topic: <bundle ID>.push-type.liveactivity`.
///
/// Use [DeliveryPriority.conservePower] (5) for updates that aren't urgent:
/// they don't count toward the hourly Live Activity budget, so mixing 5 and 10
/// avoids throttling.
///
/// See https://developer.apple.com/documentation/activitykit/starting-and-updating-live-activities-with-activitykit-push-notifications
class LiveActivityPushNotification implements ApnsPushNotification {
  @override
  final String token;
  @override
  final String topic;
  @override
  final String payload;
  @override
  final PushType pushType = PushType.liveActivity;
  @override
  final DeliveryPriority priority;
  @override
  final Object? expiration;
  @override
  final String? collapseId;
  @override
  final String? apnsId;

  /// [token] is the Live Activity's push token, or a push-to-start token for
  /// `start` events. [bundleId] is the app's bundle ID; the
  /// `.push-type.liveactivity` topic suffix is added for you.
  LiveActivityPushNotification({
    required this.token,
    required String bundleId,
    required this.payload,
    this.priority = DeliveryPriority.immediate,
    this.expiration,
    this.collapseId,
    this.apnsId,
  }) : topic = liveActivityTopic(bundleId) {
    if (priority != DeliveryPriority.immediate &&
        priority != DeliveryPriority.conservePower) {
      throw ArgumentError.value(priority, 'priority',
          'Live Activity notifications must use priority 5 or 10');
    }
    checkExpiration(expiration);
  }
}

/// Builds ActivityKit push notification payloads that start, update or end
/// Live Activities, following Apple's spec:
///
/// - every payload carries an `event` and a `timestamp` (defaulting to the time
///   of [build]);
/// - `start` payloads require `attributes-type`, `attributes`, `content-state`
///   and an alert, and may ask for an update push token (`input-push-token`) or
///   subscribe the new activity to a broadcast channel (`input-push-channel`);
/// - `update` payloads require `content-state`;
/// - alerts carry a `title`, `body` and `sound`, where title and body may be
///   localized.
///
/// [build] throws [StateError] if the payload breaks one of these rules.
class LiveActivityPayloadBuilder {
  LiveActivityEvent? _event;
  DateTime? _timestamp;
  Map<String, Object?>? _contentState;
  DateTime? _staleDate;
  DateTime? _dismissalDate;
  double? _relevanceScore;
  LiveActivityAlertText? _alertTitle;
  LiveActivityAlertText? _alertBody;
  String? _alertSound;
  String? _attributesType;
  Map<String, Object?>? _attributes;
  bool _inputPushToken = false;
  String? _inputPushChannel;
  final Map<String, Object?> _customProperties = {};

  /// Sets whether this payload starts, updates or ends a Live Activity.
  /// Required.
  LiveActivityPayloadBuilder setEvent(LiveActivityEvent event) {
    _event = event;
    return this;
  }

  /// Sets when the update was generated. The system ignores updates older than
  /// the one it already shows, so this must increase with every update.
  /// Defaults to the time [build] is called.
  LiveActivityPayloadBuilder setTimestamp(DateTime? timestamp) {
    _timestamp = timestamp;
    return this;
  }

  /// Sets the content state. It must match your `ActivityAttributes.ContentState`
  /// type, encoded with the default `JSONDecoder` strategies.
  LiveActivityPayloadBuilder setContentState(Map<String, Object?>? contentState) {
    _contentState = snapshotJsonMap(contentState);
    return this;
  }

  /// Sets when the Live Activity becomes stale (outdated) if no further update
  /// arrives.
  LiveActivityPayloadBuilder setStaleDate(DateTime? staleDate) {
    _staleDate = staleDate;
    return this;
  }

  /// For `end` events: when to remove the ended Live Activity from the Lock
  /// Screen. A date in the past removes it immediately; without one, the system
  /// keeps it for up to four hours.
  LiveActivityPayloadBuilder setDismissalDate(DateTime? dismissalDate) {
    _dismissalDate = dismissalDate;
    return this;
  }

  /// Sets the relevance score that orders your app's Live Activities; the
  /// highest appears in the Dynamic Island.
  LiveActivityPayloadBuilder setRelevanceScore(double? relevanceScore) {
    if (relevanceScore != null && !relevanceScore.isFinite) {
      throw ArgumentError.value(
          relevanceScore, 'relevanceScore', 'Must be a finite number');
    }
    _relevanceScore = relevanceScore;
    return this;
  }

  /// Sets an alert that lights up the device and shows the expanded
  /// presentation. Required for `start` events.
  LiveActivityPayloadBuilder setAlert({
    LiveActivityAlertText? title,
    LiveActivityAlertText? body,
    String? sound,
  }) {
    _alertTitle = title?.snapshotted();
    _alertBody = body?.snapshotted();
    _alertSound = sound;
    return this;
  }

  LiveActivityPayloadBuilder setAlertTitle(LiveActivityAlertText? title) {
    _alertTitle = title?.snapshotted();
    return this;
  }

  LiveActivityPayloadBuilder setAlertBody(LiveActivityAlertText? body) {
    _alertBody = body?.snapshotted();
    return this;
  }

  /// Sets the alert sound: a file in the app bundle, or `"default"`.
  LiveActivityPayloadBuilder setAlertSound(String? sound) {
    _alertSound = sound;
    return this;
  }

  /// For `start` events: the name of your `ActivityAttributes` type.
  LiveActivityPayloadBuilder setAttributesType(String? attributesType) {
    _attributesType = attributesType;
    return this;
  }

  /// For `start` events: the static attributes of the new Live Activity.
  LiveActivityPayloadBuilder setAttributes(Map<String, Object?>? attributes) {
    _attributes = snapshotJsonMap(attributes);
    return this;
  }

  /// For `start` events (iOS 18+): asks the system to create an update push
  /// token for the new Live Activity (`"input-push-token": 1`).
  LiveActivityPayloadBuilder setInputPushToken(bool inputPushToken) {
    _inputPushToken = inputPushToken;
    return this;
  }

  /// For `start` events (iOS 18+): subscribes the new Live Activity to updates
  /// broadcast on a channel (`"input-push-channel"`). Create the channel first
  /// with `ApnsChannelManagementClient`.
  LiveActivityPayloadBuilder setInputPushChannel(String? channelId) {
    _inputPushChannel = channelId;
    return this;
  }

  /// Adds a custom top-level property, outside the `aps` dictionary.
  LiveActivityPayloadBuilder addCustomProperty(String key, Object? value) {
    if (key == 'aps') {
      throw ArgumentError.value(key, 'key', 'Custom property key must not be aps');
    }
    _customProperties[key] = snapshotJsonValue(value);
    return this;
  }

  /// Builds the payload as a JSON string.
  ///
  /// Throws [StateError] if the payload is missing a key Apple requires for its
  /// event, or combines keys that conflict.
  String build() => jsonEncode(buildPayloadMap());

  /// Builds the payload as a map (before JSON serialization).
  Map<String, Object?> buildPayloadMap() {
    final event = _event;
    if (event == null) {
      throw StateError('Live Activity payloads require an event (start, update or end).');
    }

    final hasAlert = _alertTitle != null || _alertBody != null;

    if (event == LiveActivityEvent.start) {
      if (_attributesType == null || _attributes == null) {
        throw StateError('Starting a Live Activity requires attributes-type and attributes.');
      }
      if (_contentState == null) {
        throw StateError('Starting a Live Activity requires a content-state.');
      }
      if (!hasAlert) {
        throw StateError('Starting a Live Activity requires an alert.');
      }
      if (_inputPushToken && _inputPushChannel != null) {
        throw StateError('Use either input-push-token or input-push-channel, not both.');
      }
    } else {
      if (_attributesType != null || _attributes != null) {
        throw StateError(
            'attributes-type and attributes are only allowed when starting a Live Activity.');
      }
      if (_inputPushToken || _inputPushChannel != null) {
        throw StateError(
            'input-push-token and input-push-channel are only allowed when starting a Live Activity.');
      }
      if (event == LiveActivityEvent.update && _contentState == null) {
        throw StateError('Updating a Live Activity requires a content-state.');
      }
    }

    if (_dismissalDate != null && event != LiveActivityEvent.end) {
      throw StateError('dismissal-date is only allowed when ending a Live Activity.');
    }

    final aps = <String, Object?>{
      'timestamp': _epochSeconds(_timestamp ?? DateTime.now()),
      'event': event.headerValue,
    };

    if (_contentState != null) aps['content-state'] = snapshotJsonMap(_contentState);
    if (_staleDate != null) aps['stale-date'] = _epochSeconds(_staleDate!);
    if (_dismissalDate != null) aps['dismissal-date'] = _epochSeconds(_dismissalDate!);
    if (_relevanceScore != null) aps['relevance-score'] = _relevanceScore;
    if (_inputPushToken) aps['input-push-token'] = 1;
    if (_inputPushChannel != null) aps['input-push-channel'] = _inputPushChannel;
    if (_attributesType != null) aps['attributes-type'] = _attributesType;
    if (_attributes != null) aps['attributes'] = snapshotJsonMap(_attributes);

    if (hasAlert || _alertSound != null) {
      final alert = <String, Object?>{};
      if (_alertTitle != null) alert['title'] = _alertTitle!.toJson();
      if (_alertBody != null) alert['body'] = _alertBody!.toJson();
      if (_alertSound != null) alert['sound'] = _alertSound;
      aps['alert'] = alert;
    }

    return {
      'aps': aps,
      for (final entry in _customProperties.entries)
        entry.key: snapshotJsonValue(entry.value),
    };
  }
}

/// A Live Activity update broadcast on a channel to every subscribed device
/// (iOS 18+). Broadcasts can update and end Live Activities, but not start them.
///
/// See https://developer.apple.com/documentation/usernotifications/sending-broadcast-push-notification-requests-to-apns
class ApnsBroadcastNotification {
  /// The app's bundle ID, without any push type suffix.
  final String bundleId;

  /// The base64 channel ID returned when the channel was created.
  final String channelId;

  /// The payload (at most 5 KB), e.g. built with [LiveActivityPayloadBuilder].
  final String payload;

  /// A [DateTime], the integer `0`, or `null`. Defaults to `0` (deliver once,
  /// don't store), the only value allowed on channels created with
  /// `MessageStoragePolicy.noMessageStored`.
  final Object? expiration;

  /// Defaults to [DeliveryPriority.immediate].
  final DeliveryPriority? priority;

  /// A canonical UUID identifying the request; APNs generates one when omitted.
  final String? apnsRequestId;

  ApnsBroadcastNotification({
    required this.bundleId,
    required this.channelId,
    required this.payload,
    this.expiration = 0,
    this.priority = DeliveryPriority.immediate,
    this.apnsRequestId,
  }) {
    if (bundleId.isEmpty || bundleId.contains('/')) {
      throw ArgumentError.value(bundleId, 'bundleId', 'Invalid bundle ID');
    }
    if (channelId.isEmpty) {
      throw ArgumentError.value(channelId, 'channelId',
          'Broadcast notifications require a channel ID');
    }
    checkExpiration(expiration);
  }
}

/// The APNs gateway's answer to a broadcast notification.
class BroadcastNotificationResponse {
  final ApnsBroadcastNotification broadcastNotification;
  final bool accepted;
  final int statusCode;

  /// The request ID that was sent, or the one APNs generated.
  final String? apnsRequestId;

  /// A unique ID APNs assigns to accepted broadcasts; quote it when raising
  /// issues with Apple.
  final String? apnsUniqueId;

  final String? rejectionReason;

  BroadcastNotificationResponse({
    required this.broadcastNotification,
    required this.accepted,
    required this.statusCode,
    this.apnsRequestId,
    this.apnsUniqueId,
    this.rejectionReason,
  });
}

const _broadcastPathPrefix = '/4/broadcasts/apps/';

/// Builds the HTTP/2 request headers for a broadcast notification.
Map<String, String> buildBroadcastHeaders(ApnsBroadcastNotification notification) {
  final headers = <String, String>{
    ':method': 'POST',
    ':path': '$_broadcastPathPrefix${notification.bundleId}',
    'apns-channel-id': notification.channelId,
    'apns-push-type': PushType.liveActivity.headerValue,
    'apns-expiration': formatExpiration(notification.expiration ?? 0) ?? '0',
    'apns-priority':
        '${(notification.priority ?? DeliveryPriority.immediate).headerValue}',
  };
  if (notification.apnsRequestId != null) {
    headers['apns-request-id'] = notification.apnsRequestId!;
  }
  return headers;
}

/// Interprets the gateway's reply to a broadcast notification.
BroadcastNotificationResponse parseBroadcastResponse(
    ApnsBroadcastNotification notification, ApnsRawResponse response) {
  final accepted = response.statusCode == 200;
  return BroadcastNotificationResponse(
    broadcastNotification: notification,
    accepted: accepted,
    statusCode: response.statusCode,
    apnsRequestId: response.header('apns-request-id'),
    apnsUniqueId: response.header('apns-unique-id'),
    rejectionReason: accepted ? null : parseErrorBody(response.body).reason,
  );
}
