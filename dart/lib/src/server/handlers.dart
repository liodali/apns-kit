/// Handlers that decide whether the mock APNs server accepts a notification.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../auth.dart';
import '../channel_management.dart';
import '../notification.dart';
import '../rejection_reason.dart';
import '../util.dart';

/// Thrown by a [PushNotificationHandler] to make the mock server reject a
/// notification.
class RejectedNotificationError implements Exception {
  final RejectionReason rejectionReason;

  /// For [RejectedNotificationError]s with reason `Unregistered`: when the
  /// device token stopped being valid.
  final DateTime? deviceTokenExpirationTimestamp;

  RejectedNotificationError(this.rejectionReason,
      {this.deviceTokenExpirationTimestamp});

  @override
  String toString() => 'Notification rejected: ${rejectionReason.reason}';
}

/// Information about the client connection a handler is built for.
class MockApnsSession {
  /// The verified client certificate for TLS-authenticated connections, or
  /// `null` for token-authenticated ones.
  final X509Certificate? clientCertificate;

  MockApnsSession(this.clientCertificate);
}

/// Decides whether the mock server accepts a notification. Return (or resolve)
/// to accept it; throw a [RejectedNotificationError] to reject it.
abstract interface class PushNotificationHandler {
  FutureOr<void> handlePushNotification(Map<String, String> headers, Uint8List payload);
}

/// Builds one [PushNotificationHandler] per client connection.
abstract interface class PushNotificationHandlerFactory {
  PushNotificationHandler buildHandler(MockApnsSession session);
}

/// A raw response the mock server sends for a channel management request.
class MockChannelResponse {
  final int statusCode;
  final Map<String, String> headers;
  final Uint8List body;

  MockChannelResponse(this.statusCode,
      {this.headers = const {}, List<int>? body})
      : body = Uint8List.fromList(body ?? const []);
}

/// A handler factory that also serves channel management requests
/// (`/1/apps/...`). The mock server routes those paths here when the factory
/// implements this interface.
abstract interface class ChannelManagementHandler {
  FutureOr<MockChannelResponse> handleChannelManagement(
      MockApnsSession session, Map<String, String> headers, Uint8List body);
}

/// A handler factory whose handlers accept every notification, as fast as
/// possible. Useful for benchmarks.
class AcceptAllPushNotificationHandlerFactory implements PushNotificationHandlerFactory {
  @override
  PushNotificationHandler buildHandler(MockApnsSession session) => _AcceptAllHandler();
}

class _AcceptAllHandler implements PushNotificationHandler {
  @override
  void handlePushNotification(Map<String, String> headers, Uint8List payload) {}
}

const _apnsPathPrefix = '/3/device/';
const _broadcastPathPrefix = '/4/broadcasts/apps/';
final _deviceTokenPattern = RegExp(r'^[0-9a-fA-F]{64}$');
final _uuidPattern =
    RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$');
final _base64Pattern = RegExp(r'^[A-Za-z0-9+/]+={0,2}$');
const _maxPayloadSize = 4096;
const _maxVoipPayloadSize = 5120;
const _maxBroadcastPayloadSize = 5120;
const _maxCollapseIdSize = 64;
const _authenticationTokenExpiration = Duration(hours: 1);

/// Topic suffixes Apple uses for push types; a bundle ID authorizes each of them.
const _topicSuffixes = [
  '.push-type.liveactivity',
  '.push-type.widgets',
  '.push-type.controls',
  '.push-type.accessory',
  '.pushkit.fileprovider',
  '.location-query',
  '.complication',
  '.voip-ptt',
  '.voip',
];

/// The bundle ID a topic belongs to, e.g. `com.example.app` for
/// `com.example.app.push-type.liveactivity`.
String _baseTopic(String topic) {
  for (final suffix in _topicSuffixes) {
    if (topic.endsWith(suffix)) {
      return topic.substring(0, topic.length - suffix.length);
    }
  }
  return topic;
}

/// A broadcast channel registered with the mock server.
class MockBroadcastChannel {
  final String bundleId;
  final String channelId;
  final MessageStoragePolicy? messageStoragePolicy;

  MockBroadcastChannel(this.bundleId, this.channelId, [this.messageStoragePolicy]);
}

/// A verification key and the topics it may send to.
class MockVerificationKey {
  final ApnsVerificationKey key;
  final List<String> topics;

  MockVerificationKey(this.key, this.topics);
}

/// A handler factory whose handlers validate notifications the way the real
/// APNs gateway does: headers, device tokens, payload size and authentication.
/// Connections that present a client certificate are validated with TLS-based
/// authentication (the allowed topics come from the certificate subject's
/// `UID`); all others with token-based authentication.
///
/// It also serves channel management requests, keeping channels in memory.
class ValidatingPushNotificationHandlerFactory
    implements PushNotificationHandlerFactory, ChannelManagementHandler {
  final Map<String, Set<String>> _deviceTokensByTopic;
  final Map<String, DateTime> _expirationTimestampsByDeviceToken;
  final Map<String, ApnsVerificationKey> _verificationKeysByKeyId = {};
  final Map<ApnsVerificationKey, Set<String>> _topicsByVerificationKey = {};

  /// Channels by bundle ID, then channel ID, then storage policy.
  final Map<String, Map<String, MessageStoragePolicy?>> _broadcastChannels = {};

  ValidatingPushNotificationHandlerFactory({
    Map<String, Iterable<String>> deviceTokensByTopic = const {},
    Map<String, DateTime> expirationTimestampsByDeviceToken = const {},
    List<MockVerificationKey> verificationKeys = const [],
    List<MockBroadcastChannel> broadcastChannels = const [],
  })  : _deviceTokensByTopic = {
          for (final entry in deviceTokensByTopic.entries)
            entry.key: entry.value.toSet(),
        },
        _expirationTimestampsByDeviceToken =
            Map.of(expirationTimestampsByDeviceToken) {
    for (final channel in broadcastChannels) {
      (_broadcastChannels[channel.bundleId] ??= {})[channel.channelId] =
          channel.messageStoragePolicy;
    }
    for (final entry in verificationKeys) {
      _verificationKeysByKeyId[entry.key.keyId] = entry.key;
      _topicsByVerificationKey[entry.key] = entry.topics.toSet();
    }
  }

  @override
  PushNotificationHandler buildHandler(MockApnsSession session) {
    final certificate = session.clientCertificate;
    if (certificate != null) {
      final match = RegExp(r'UID=([^,/]+)').firstMatch(certificate.subject);
      final topic = match?.group(1);
      if (topic == null || topic.isEmpty) {
        throw ArgumentError('Client certificate does not specify a base topic.');
      }
      return _TlsHandler(this, topic);
    }
    return _TokenHandler(this);
  }

  void _handlePushNotification(
      Map<String, String> headers, Uint8List payload, _AuthVerifier verifyAuth) {
    final path = headers[':path'];
    if (path != null && path.startsWith(_broadcastPathPrefix)) {
      _handleBroadcast(
          headers, path.substring(_broadcastPathPrefix.length), payload, verifyAuth);
      return;
    }

    final apnsId = headers['apns-id'];
    if (apnsId != null && !_uuidPattern.hasMatch(apnsId)) {
      throw RejectedNotificationError(RejectionReason.badMessageId);
    }
    if (headers[':method'] != 'POST') {
      throw RejectedNotificationError(RejectionReason.methodNotAllowed);
    }

    final topic = headers['apns-topic'];
    if (topic == null) {
      throw RejectedNotificationError(RejectionReason.missingTopic);
    }

    final collapseId = headers['apns-collapse-id'];
    if (collapseId != null && utf8.encode(collapseId).length > _maxCollapseIdSize) {
      throw RejectedNotificationError(RejectionReason.badCollapseId);
    }

    final priority = headers['apns-priority'];
    if (priority != null &&
        DeliveryPriority.fromHeaderValue(int.tryParse(priority) ?? -1) == null) {
      throw RejectedNotificationError(RejectionReason.badPriority);
    }

    final pushType = headers['apns-push-type'];
    if (pushType != null && PushType.fromHeaderValue(pushType) == null) {
      throw RejectedNotificationError(RejectionReason.invalidPushType);
    }

    if (path == _apnsPathPrefix) {
      throw RejectedNotificationError(RejectionReason.missingDeviceToken);
    } else if (path != null && path.startsWith(_apnsPathPrefix)) {
      final deviceToken = path.substring(_apnsPathPrefix.length);
      if (!_deviceTokenPattern.hasMatch(deviceToken)) {
        throw RejectedNotificationError(RejectionReason.badDeviceToken);
      }

      final expirationTimestamp = _expirationTimestampsByDeviceToken[deviceToken];
      if (expirationTimestamp != null) {
        throw RejectedNotificationError(RejectionReason.unregistered,
            deviceTokenExpirationTimestamp: expirationTimestamp);
      }

      final registered =
          (_deviceTokensByTopic[topic]?.contains(deviceToken) ?? false) ||
              (_deviceTokensByTopic[_baseTopic(topic)]?.contains(deviceToken) ?? false);
      if (!registered) {
        throw RejectedNotificationError(RejectionReason.deviceTokenNotForTopic);
      }
    } else {
      throw RejectedNotificationError(RejectionReason.badPath);
    }

    verifyAuth(topic, null);

    if (payload.isEmpty) {
      throw RejectedNotificationError(RejectionReason.payloadEmpty);
    }
    final maxSize = pushType == PushType.voip.headerValue
        ? _maxVoipPayloadSize
        : _maxPayloadSize;
    if (payload.length > maxSize) {
      throw RejectedNotificationError(RejectionReason.payloadTooLarge);
    }
  }

  void _handleBroadcast(Map<String, String> headers, String bundleId,
      Uint8List payload, _AuthVerifier verifyAuth) {
    final requestId = headers['apns-request-id'];
    if (requestId != null && !_uuidPattern.hasMatch(requestId)) {
      throw RejectedNotificationError(RejectionReason.badMessageId);
    }
    if (headers[':method'] != 'POST') {
      throw RejectedNotificationError(RejectionReason.methodNotAllowed);
    }
    if (bundleId.isEmpty || bundleId.contains('/')) {
      throw RejectedNotificationError(RejectionReason.badPath);
    }
    if (_baseTopic(bundleId) != bundleId) {
      throw RejectedNotificationError(RejectionReason.topicDisallowed);
    }

    final pushType = headers['apns-push-type'];
    if (pushType == null) {
      throw RejectedNotificationError(RejectionReason.missingPushType);
    }
    if (pushType.toLowerCase() != PushType.liveActivity.headerValue) {
      throw RejectedNotificationError(RejectionReason.invalidPushType);
    }

    final channelId = headers['apns-channel-id'];
    if (channelId == null) {
      throw RejectedNotificationError(RejectionReason.missingChannelId);
    }
    if (!_base64Pattern.hasMatch(channelId)) {
      throw RejectedNotificationError(RejectionReason.badChannelId);
    }

    final expiration = headers['apns-expiration'];
    if (expiration != null && !RegExp(r'^\d+$').hasMatch(expiration)) {
      throw RejectedNotificationError(RejectionReason.badExpirationDate);
    }

    final priority = headers['apns-priority'];
    if (priority != null &&
        DeliveryPriority.fromHeaderValue(int.tryParse(priority) ?? -1) == null) {
      throw RejectedNotificationError(RejectionReason.badPriority);
    }

    verifyAuth(bundleId, RejectionReason.topicMismatch);

    final channels = _broadcastChannels[bundleId];
    if (channels == null || !channels.containsKey(channelId)) {
      throw RejectedNotificationError(RejectionReason.channelNotRegistered);
    }
    if (channels[channelId] == MessageStoragePolicy.noMessageStored &&
        expiration != null &&
        expiration != '0') {
      throw RejectedNotificationError(RejectionReason.badExpirationDate);
    }

    if (payload.isEmpty) {
      throw RejectedNotificationError(RejectionReason.payloadEmpty);
    }
    if (payload.length > _maxBroadcastPayloadSize) {
      throw RejectedNotificationError(RejectionReason.payloadTooLarge);
    }
  }

  void _verifyTokenAuthentication(
      Map<String, String> headers, String topic, RejectionReason? topicMismatch) {
    final authorization = headers['authorization'];
    if (authorization == null || !authorization.startsWith('bearer')) {
      throw RejectedNotificationError(RejectionReason.missingProviderToken);
    }
    final encodedToken = authorization.substring('bearer'.length).trim();
    if (encodedToken.isEmpty) {
      throw RejectedNotificationError(RejectionReason.missingProviderToken);
    }

    final AuthenticationToken token;
    try {
      token = AuthenticationToken.parse(encodedToken);
    } catch (_) {
      throw RejectedNotificationError(RejectionReason.invalidProviderToken);
    }

    final verificationKey = _verificationKeysByKeyId[token.keyId];
    if (verificationKey == null || !token.verifySignature(verificationKey)) {
      throw RejectedNotificationError(RejectionReason.invalidProviderToken);
    }

    if (DateTime.now().isAfter(
        token.issuedAt.add(_authenticationTokenExpiration))) {
      throw RejectedNotificationError(RejectionReason.expiredProviderToken);
    }

    final allowedTopics = _topicsByVerificationKey[verificationKey];
    if (!(allowedTopics?.contains(topic) ?? false) &&
        !(allowedTopics?.contains(_baseTopic(topic)) ?? false)) {
      throw RejectedNotificationError(
          topicMismatch ?? RejectionReason.invalidProviderToken);
    }
  }

  @override
  MockChannelResponse handleChannelManagement(
      MockApnsSession session, Map<String, String> headers, Uint8List body) {
    final path = headers[':path'] ?? '';
    final method = headers[':method'];
    final requestId = headers['apns-request-id'];

    // Paths: /1/apps/<bundleId>/channels and /1/apps/<bundleId>/all-channels
    final match = RegExp(r'^/1/apps/([^/]+)/(channels|all-channels)$').firstMatch(path);
    if (match == null) {
      return _channelError(RejectionReason.badPath, requestId);
    }
    final bundleId = Uri.decodeComponent(match.group(1)!);
    final resource = match.group(2)!;

    try {
      if (session.clientCertificate != null) {
        final certMatch =
            RegExp(r'UID=([^,/]+)').firstMatch(session.clientCertificate!.subject);
        final certTopic = certMatch?.group(1);
        if (certTopic != bundleId) {
          throw RejectedNotificationError(RejectionReason.badTopic);
        }
      } else {
        _verifyTokenAuthentication(headers, bundleId, RejectionReason.topicMismatch);
      }

      final channels = _broadcastChannels[bundleId] ??= {};

      if (resource == 'all-channels') {
        if (method != 'GET') {
          throw RejectedNotificationError(RejectionReason.methodNotAllowed);
        }
        return MockChannelResponse(200,
            headers: _requestIdHeader(requestId),
            body: utf8.encode(jsonEncode({'channels': channels.keys.toList()})));
      }

      switch (method) {
        case 'POST':
          final decoded = body.isEmpty
              ? const <String, Object?>{}
              : jsonDecode(utf8.decode(body)) as Map<String, Object?>;
          final policyValue = decoded['message-storage-policy'];
          final policy = policyValue is int
              ? MessageStoragePolicy.fromValue(policyValue)
              : null;
          if (policy == null) {
            throw RejectedNotificationError(RejectionReason.badRequestParams);
          }
          final channelId = _generateChannelId();
          channels[channelId] = policy;
          return MockChannelResponse(201, headers: {
            ..._requestIdHeader(requestId),
            'apns-channel-id': channelId,
          });
        case 'GET':
          final channelId = headers['apns-channel-id'];
          if (channelId == null || !channels.containsKey(channelId)) {
            throw RejectedNotificationError(RejectionReason.channelNotRegistered);
          }
          return MockChannelResponse(200,
              headers: _requestIdHeader(requestId),
              body: utf8.encode(jsonEncode({
                'message-storage-policy': channels[channelId]?.value,
                'push-type': 'LiveActivity',
              })));
        case 'DELETE':
          final channelId = headers['apns-channel-id'];
          if (channelId == null || !channels.containsKey(channelId)) {
            throw RejectedNotificationError(RejectionReason.channelNotRegistered);
          }
          channels.remove(channelId);
          return MockChannelResponse(204, headers: _requestIdHeader(requestId));
        default:
          throw RejectedNotificationError(RejectionReason.methodNotAllowed);
      }
    } on RejectedNotificationError catch (error) {
      return _channelError(error.rejectionReason, requestId);
    }
  }

  Map<String, String> _requestIdHeader(String? requestId) =>
      {'apns-request-id': requestId ?? _generateRequestId()};

  MockChannelResponse _channelError(RejectionReason reason, String? requestId) {
    return MockChannelResponse(reason.status,
        headers: _requestIdHeader(requestId),
        body: utf8.encode(jsonEncode({'reason': reason.reason})));
  }

  String _generateChannelId() {
    // A base64 channel ID, as APNs returns.
    final random = Random.secure();
    final bytes = List<int>.generate(24, (_) => random.nextInt(256));
    return base64.encode(bytes);
  }

  String _generateRequestId() => randomUuid();
}

typedef _AuthVerifier = void Function(String topic, RejectionReason? topicMismatch);

class _TlsHandler implements PushNotificationHandler {
  final ValidatingPushNotificationHandlerFactory _factory;
  final Set<String> _allowedTopics;

  _TlsHandler(this._factory, String certificateTopic)
      : _allowedTopics = {
          certificateTopic,
          '$certificateTopic.voip',
          '$certificateTopic.complication',
        };

  @override
  void handlePushNotification(Map<String, String> headers, Uint8List payload) {
    _factory._handlePushNotification(headers, payload, (topic, topicMismatch) {
      if (!_allowedTopics.contains(topic)) {
        throw RejectedNotificationError(topicMismatch ?? RejectionReason.badTopic);
      }
    });
  }
}

class _TokenHandler implements PushNotificationHandler {
  final ValidatingPushNotificationHandlerFactory _factory;

  _TokenHandler(this._factory);

  @override
  void handlePushNotification(Map<String, String> headers, Uint8List payload) {
    _factory._handlePushNotification(headers, payload,
        (topic, topicMismatch) {
      _factory._verifyTokenAuthentication(headers, topic, topicMismatch);
    });
  }
}
