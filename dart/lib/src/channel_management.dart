/// Management of broadcast channels for Live Activities (iOS 18+).
library;

import 'dart:convert';

import 'base_client.dart';
import 'cancellation.dart';
import 'constants.dart';
import 'errors.dart';
import 'notification.dart';

/// Whether APNs stores broadcasts for devices that are offline. Fixed when the
/// channel is created.
enum MessageStoragePolicy {
  /// Nothing is stored; allows a higher publishing budget. Suited to frequent
  /// updates such as live scores.
  noMessageStored(0),

  /// The most recent message is stored for up to 8 hours. Suited to infrequent
  /// updates such as flight status.
  mostRecentMessageStored(1);

  final int value;

  const MessageStoragePolicy(this.value);

  static MessageStoragePolicy? fromValue(int value) {
    for (final policy in values) {
      if (policy.value == value) return policy;
    }
    return null;
  }
}

/// A newly created channel.
class CreatedChannel {
  /// The new channel's base64 ID. Share it with your app, and send broadcasts
  /// to it.
  final String channelId;
  final String? apnsRequestId;

  CreatedChannel(this.channelId, this.apnsRequestId);
}

/// A channel's configuration.
class ChannelConfiguration {
  final String channelId;
  final MessageStoragePolicy? messageStoragePolicy;

  /// The channel's push type; currently always `LiveActivity`.
  final String pushType;
  final String? apnsRequestId;

  ChannelConfiguration(
      this.channelId, this.messageStoragePolicy, this.pushType, this.apnsRequestId);
}

const _channelPushType = 'LiveActivity';

int _defaultPortFor(String host) {
  if (host == productionChannelManagementHost) {
    return productionChannelManagementPort;
  }
  if (host == developmentChannelManagementHost) {
    return developmentChannelManagementPort;
  }
  return 443;
}

String _appPath(String bundleId, String resource) {
  if (bundleId.isEmpty || bundleId.contains('/')) {
    throw ArgumentError.value(bundleId, 'bundleId', 'Invalid bundle ID');
  }
  return '/1/apps/${Uri.encodeComponent(bundleId)}/$resource';
}

/// Manages the broadcast channels that Live Activities subscribe to (iOS 18+):
/// create a channel per event, share its ID with your app, send updates with
/// `ApnsClient.sendBroadcastNotification`, and delete the channel when the
/// event is over. Apps can have up to 10,000 channels per environment, and
/// channels can't be shared across environments.
///
/// Channel management uses its own APNs hosts:
/// [developmentChannelManagementHost] (port 2195) and
/// [productionChannelManagementHost] (port 2196). Methods complete with a
/// [ChannelManagementError] when APNs rejects a request, and with other errors
/// when the request could not be sent.
///
/// See https://developer.apple.com/documentation/usernotifications/sending-channel-management-requests-to-apns
class ApnsChannelManagementClient extends ApnsHttp2Client {
  ApnsChannelManagementClient(ApnsHttp2ClientOptions options)
      : super(options, _defaultPortFor(options.host));

  /// Creates a channel and returns its ID. The storage policy cannot be
  /// changed later.
  Future<CreatedChannel> createChannel(
      String bundleId, MessageStoragePolicy messageStoragePolicy,
      {String? apnsRequestId, ApnsCancellation? cancellation}) async {
    final response = await _send(
      {':method': 'POST', ':path': _appPath(bundleId, 'channels')},
      apnsRequestId,
      utf8.encode(jsonEncode({
        'message-storage-policy': messageStoragePolicy.value,
        'push-type': _channelPushType,
      })),
      201,
      cancellation: cancellation,
    );

    final channelId = response.header('apns-channel-id');
    if (channelId == null || channelId.isEmpty) {
      throw ApnsError('APNs created a channel but did not return its ID.');
    }
    return CreatedChannel(channelId, response.header('apns-request-id'));
  }

  /// Reads a channel's configuration.
  Future<ChannelConfiguration> readChannel(String bundleId, String channelId,
      {String? apnsRequestId, ApnsCancellation? cancellation}) async {
    final response = await _send(
      {
        ':method': 'GET',
        ':path': _appPath(bundleId, 'channels'),
        'apns-channel-id': channelId,
      },
      apnsRequestId,
      null,
      200,
      cancellation: cancellation,
    );

    final body = jsonDecode(utf8.decode(response.body)) as Map<String, Object?>;
    final policy = body['message-storage-policy'];
    return ChannelConfiguration(
      channelId,
      policy is int ? MessageStoragePolicy.fromValue(policy) : null,
      '${body['push-type']}',
      response.header('apns-request-id'),
    );
  }

  /// Deletes a channel. This can't be undone, and APNs may still deliver
  /// messages it already stored for the channel.
  Future<String?> deleteChannel(String bundleId, String channelId,
      {String? apnsRequestId, ApnsCancellation? cancellation}) async {
    final response = await _send(
      {
        ':method': 'DELETE',
        ':path': _appPath(bundleId, 'channels'),
        'apns-channel-id': channelId,
      },
      apnsRequestId,
      null,
      204,
      cancellation: cancellation,
    );
    return response.header('apns-request-id');
  }

  /// Lists the IDs of every active channel of an app.
  Future<({List<String> channels, String? apnsRequestId})> listChannels(
      String bundleId,
      {String? apnsRequestId, ApnsCancellation? cancellation}) async {
    final response = await _send(
      {':method': 'GET', ':path': _appPath(bundleId, 'all-channels')},
      apnsRequestId,
      null,
      200,
      cancellation: cancellation,
    );

    final body = response.body.isNotEmpty
        ? jsonDecode(utf8.decode(response.body)) as Map<String, Object?>
        : const <String, Object?>{};
    final channels = body['channels'];
    return (
      channels: channels is List ? channels.map((e) => '$e').toList() : <String>[],
      apnsRequestId: response.header('apns-request-id'),
    );
  }

  Future<ApnsRawResponse> _send(Map<String, String> headers,
      String? apnsRequestId, List<int>? body, int expectedStatus,
      {ApnsCancellation? cancellation}) async {
    final requestHeaders = apnsRequestId != null
        ? {...headers, 'apns-request-id': apnsRequestId}
        : headers;
    final response = await request(requestHeaders, body, cancellation: cancellation);

    if (response.statusCode != expectedStatus) {
      throw ChannelManagementError(
        response.statusCode,
        parseErrorBody(response.body).reason,
        response.header('apns-request-id'),
      );
    }
    return response;
  }
}
