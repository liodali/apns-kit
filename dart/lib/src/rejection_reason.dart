/// Reasons the APNs gateway gives for rejecting a notification, broadcast or
/// channel management request, with the HTTP status Apple sends for each.
///
/// See https://developer.apple.com/documentation/usernotifications/handling-notification-responses-from-apns
library;

/// A known APNs rejection reason and the HTTP status Apple associates with it.
class RejectionReason {
  /// The `reason` string APNs sends in the error body.
  final String reason;

  /// The HTTP status code Apple sends for this reason.
  final int status;

  const RejectionReason(this.reason, this.status);

  static const badChannelId = RejectionReason('BadChannelId', 400);
  static const badCollapseId = RejectionReason('BadCollapseId', 400);
  static const badDeviceToken = RejectionReason('BadDeviceToken', 400);
  static const badExpirationDate = RejectionReason('BadExpirationDate', 400);
  static const badMessageId = RejectionReason('BadMessageId', 400);
  static const badPriority = RejectionReason('BadPriority', 400);
  static const badRequestParams = RejectionReason('BadRequestParams', 400);
  static const badRequestPayload = RejectionReason('BadRequestPayload', 400);
  static const badTopic = RejectionReason('BadTopic', 400);
  static const cannotCreateChannelConfig = RejectionReason('CannotCreateChannelConfig', 400);
  static const channelNotRegistered = RejectionReason('ChannelNotRegistered', 400);
  static const deviceTokenNotForTopic = RejectionReason('DeviceTokenNotForTopic', 400);
  static const duplicateHeaders = RejectionReason('DuplicateHeaders', 400);
  static const featureNotEnabled = RejectionReason('FeatureNotEnabled', 400);
  static const idleTimeout = RejectionReason('IdleTimeout', 400);
  static const invalidPushType = RejectionReason('InvalidPushType', 400);
  static const missingChannelId = RejectionReason('MissingChannelId', 400);
  static const missingDeviceToken = RejectionReason('MissingDeviceToken', 400);
  static const missingPushType = RejectionReason('MissingPushType', 400);
  static const missingTopic = RejectionReason('MissingTopic', 400);
  static const payloadEmpty = RejectionReason('PayloadEmpty', 400);
  static const topicDisallowed = RejectionReason('TopicDisallowed', 400);
  static const badCertificate = RejectionReason('BadCertificate', 403);
  static const badCertificateEnvironment = RejectionReason('BadCertificateEnvironment', 403);
  static const expiredProviderToken = RejectionReason('ExpiredProviderToken', 403);
  static const forbidden = RejectionReason('Forbidden', 403);
  static const invalidProviderToken = RejectionReason('InvalidProviderToken', 403);
  static const missingProviderToken = RejectionReason('MissingProviderToken', 403);
  static const topicMismatch = RejectionReason('TopicMismatch', 403);
  static const badPath = RejectionReason('BadPath', 404);
  static const methodNotAllowed = RejectionReason('MethodNotAllowed', 405);
  static const expiredToken = RejectionReason('ExpiredToken', 410);
  static const unregistered = RejectionReason('Unregistered', 410);
  static const payloadTooLarge = RejectionReason('PayloadTooLarge', 413);
  static const tooManyProviderTokenUpdates = RejectionReason('TooManyProviderTokenUpdates', 429);
  static const tooManyRequests = RejectionReason('TooManyRequests', 429);
  static const internalServerError = RejectionReason('InternalServerError', 500);
  static const serviceUnavailable = RejectionReason('ServiceUnavailable', 503);
  static const shutdown = RejectionReason('Shutdown', 503);

  /// Every known reason, keyed by its `reason` string.
  static const Map<String, RejectionReason> byReason = {
    'BadChannelId': badChannelId,
    'BadCollapseId': badCollapseId,
    'BadDeviceToken': badDeviceToken,
    'BadExpirationDate': badExpirationDate,
    'BadMessageId': badMessageId,
    'BadPriority': badPriority,
    'BadRequestParams': badRequestParams,
    'BadRequestPayload': badRequestPayload,
    'BadTopic': badTopic,
    'CannotCreateChannelConfig': cannotCreateChannelConfig,
    'ChannelNotRegistered': channelNotRegistered,
    'DeviceTokenNotForTopic': deviceTokenNotForTopic,
    'DuplicateHeaders': duplicateHeaders,
    'FeatureNotEnabled': featureNotEnabled,
    'IdleTimeout': idleTimeout,
    'InvalidPushType': invalidPushType,
    'MissingChannelId': missingChannelId,
    'MissingDeviceToken': missingDeviceToken,
    'MissingPushType': missingPushType,
    'MissingTopic': missingTopic,
    'PayloadEmpty': payloadEmpty,
    'TopicDisallowed': topicDisallowed,
    'BadCertificate': badCertificate,
    'BadCertificateEnvironment': badCertificateEnvironment,
    'ExpiredProviderToken': expiredProviderToken,
    'Forbidden': forbidden,
    'InvalidProviderToken': invalidProviderToken,
    'MissingProviderToken': missingProviderToken,
    'TopicMismatch': topicMismatch,
    'BadPath': badPath,
    'MethodNotAllowed': methodNotAllowed,
    'ExpiredToken': expiredToken,
    'Unregistered': unregistered,
    'PayloadTooLarge': payloadTooLarge,
    'TooManyProviderTokenUpdates': tooManyProviderTokenUpdates,
    'TooManyRequests': tooManyRequests,
    'InternalServerError': internalServerError,
    'ServiceUnavailable': serviceUnavailable,
    'Shutdown': shutdown,
  };

  @override
  String toString() => reason;
}
