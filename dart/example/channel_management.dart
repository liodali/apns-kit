// Creates, reads, lists and deletes a broadcast channel (iOS 18+). Channel
// management uses its own APNs hosts (ports 2195/2196).
//
//   APNS_KEY_PATH=./AuthKey_ABC.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
//   APNS_TOPIC=com.example.app dart run example/channel_management.dart
//
// Set APNS_PRODUCTION=1 for the production management host.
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
      ? productionChannelManagementHost
      : developmentChannelManagementHost;
  final bundleId = env('APNS_TOPIC');

  final client = ApnsChannelManagementClient(ApnsHttp2ClientOptions(
    host: host,
    signingKey: await ApnsSigningKey.loadFromPkcs8File(
        env('APNS_KEY_PATH'), env('APNS_TEAM_ID'), env('APNS_KEY_ID')),
    connectionTimeout: const Duration(seconds: 10),
  ));

  try {
    final created =
        await client.createChannel(bundleId, MessageStoragePolicy.noMessageStored);
    print('Created channel ${created.channelId}');

    final config = await client.readChannel(bundleId, created.channelId);
    print('Read channel: push-type=${config.pushType} '
        'storage-policy=${config.messageStoragePolicy}');

    final listed = await client.listChannels(bundleId);
    print('App has ${listed.channels.length} channel(s)');

    await client.deleteChannel(bundleId, created.channelId);
    print('Deleted channel');
  } finally {
    await client.close();
  }
}
