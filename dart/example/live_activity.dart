// Updates (or ends) a Live Activity, or broadcasts an update to a channel.
//
//   APNS_KEY_PATH=./AuthKey_ABC.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
//   APNS_TOPIC=com.example.app DEVICE_TOKEN=<activity hex token> dart run example/live_activity.dart
//
// Set CHANNEL_ID=<base64 channel ID> to broadcast to a channel (iOS 18+), END=1
// to end the activity, and APNS_PRODUCTION=1 for production. The content state
// must match your app's ActivityAttributes.ContentState.
import 'dart:io';

import 'package:apns_kit/apns_kit.dart';

String env(String name) {
  final value = Platform.environment[name];
  if (value == null || value.isEmpty) {
    stderr.writeln('missing environment variable $name');
    exit(1);
  }
  return value;
}

Future<void> main() async {
  final host = Platform.environment['APNS_PRODUCTION'] != null
      ? productionApnsHost
      : developmentApnsHost;
  final bundleId = env('APNS_TOPIC');
  final ending = Platform.environment['END'] != null;

  final status = ending ? 'Delivered' : 'On its way';
  final builder = LiveActivityPayloadBuilder()
      .setEvent(ending ? LiveActivityEvent.end : LiveActivityEvent.update)
      .setContentState({'status': status, 'progress': ending ? 1.0 : 0.5})
      .setAlert(
        title: const LiveActivityAlertText.literal('apns-kit'),
        body: LiveActivityAlertText.literal(status),
        sound: 'default',
      );
  if (ending) {
    builder.setDismissalDate(DateTime.now().add(const Duration(hours: 1)));
  } else {
    builder.setStaleDate(DateTime.now().add(const Duration(minutes: 15)));
  }
  final payload = builder.build();

  final client = ApnsClient(ApnsHttp2ClientOptions(
    host: host,
    signingKey: await ApnsSigningKey.loadFromPkcs8File(
        env('APNS_KEY_PATH'), env('APNS_TEAM_ID'), env('APNS_KEY_ID')),
    connectionTimeout: const Duration(seconds: 10),
  ));

  try {
    final channelId = Platform.environment['CHANNEL_ID'];
    final bool accepted;
    if (channelId != null && channelId.isNotEmpty) {
      final response = await client.sendBroadcastNotification(
          ApnsBroadcastNotification(
              bundleId: bundleId, channelId: channelId, payload: payload));
      accepted = response.accepted;
    } else {
      final response = await client.sendNotification(LiveActivityPushNotification(
          token: env('DEVICE_TOKEN'), bundleId: bundleId, payload: payload));
      accepted = response.accepted;
    }
    print(accepted ? 'Accepted' : 'Rejected');
  } finally {
    await client.close();
  }
}
