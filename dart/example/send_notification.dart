// Sends one alert notification with token-based auth.
//
//   APNS_KEY_PATH=./AuthKey_ABC.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
//   APNS_TOPIC=com.example.app DEVICE_TOKEN=<hex token> dart run example/send_notification.dart
//
// Set APNS_PRODUCTION=1 for the production gateway. The .p8 is a real secret:
// keep it out of version control (see the repository .gitignore).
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

  final client = ApnsClient(ApnsHttp2ClientOptions(
    host: host,
    signingKey: await ApnsSigningKey.loadFromPkcs8File(
        env('APNS_KEY_PATH'), env('APNS_TEAM_ID'), env('APNS_KEY_ID')),
    connectionTimeout: const Duration(seconds: 10),
  ));

  try {
    final response = await client.sendNotification(SimpleApnsPushNotification(
      token: env('DEVICE_TOKEN'),
      topic: env('APNS_TOPIC'),
      pushType: PushType.alert,
      payload: ApnsPayloadBuilder()
          .setAlertTitle('apns-kit')
          .setAlertBody('Hello from Dart!')
          .setSound('default')
          .build(),
    ));
    if (response.accepted) {
      print('Accepted (apns-id ${response.apnsId})');
    } else {
      print('Rejected: ${response.rejectionReason}');
    }
  } finally {
    await client.close();
  }
}
