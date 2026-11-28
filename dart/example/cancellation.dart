// Sends a notification with a per-request cancellation deadline, and shows how
// to cancel a request manually. Cancelling resets only that HTTP/2 stream, never
// the shared connection, and a cancelled request is never replayed.
//
//   APNS_KEY_PATH=./AuthKey_ABC.p8 APNS_KEY_ID=ABC123DEFG APNS_TEAM_ID=TEAMID1234 \
//   APNS_TOPIC=com.example.app DEVICE_TOKEN=<hex token> dart run example/cancellation.dart
//
// Set APNS_PRODUCTION=1 for the production gateway. The .p8 is a real secret:
// keep it out of version control (see the repository .gitignore).
import 'dart:async';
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

  SimpleApnsPushNotification notification() => SimpleApnsPushNotification(
        token: env('DEVICE_TOKEN'),
        topic: env('APNS_TOPIC'),
        pushType: PushType.alert,
        payload: ApnsPayloadBuilder().setAlertBody('Hello from Dart!').build(),
      );

  try {
    // 1) A deadline: cancel automatically if no reply within 5 seconds.
    try {
      final response = await client.sendNotification(
        notification(),
        cancellation: ApnsCancellation.after(const Duration(seconds: 5)),
      );
      print(response.accepted
          ? 'Accepted (apns-id ${response.apnsId})'
          : 'Rejected: ${response.rejectionReason}');
    } on RequestCancelledError catch (e) {
      // deliveryUnknown == true means APNs may already have processed it; do NOT
      // blindly resend. false means it was cancelled before submission.
      print('Cancelled (deliveryUnknown=${e.deliveryUnknown}): ${e.message}');
    }

    // 2) Manual cancellation from your own logic (timer, user action, shutdown).
    final cancel = ApnsCancellation();
    final future = client.sendNotification(notification(), cancellation: cancel);
    Timer(const Duration(seconds: 2), cancel.cancel);
    try {
      await future;
      print('Second notification accepted');
    } on RequestCancelledError catch (e) {
      print('Second cancelled (deliveryUnknown=${e.deliveryUnknown})');
    }
  } finally {
    await client.close();
  }
}