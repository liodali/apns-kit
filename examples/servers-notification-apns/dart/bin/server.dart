import 'dart:async';
import 'dart:io';

import 'package:apns_kit_demo_server_dart/demo_server.dart';

Future<void> main() async {
  final config = DemoConfig.fromEnv();
  final server = DemoServer(config);
  final port = await server.start();
  print('[dart] apns-kit demo server on http://${config.host}:$port (mock=${config.mock})');

  final done = Completer<void>();
  void shutdown(ProcessSignal _) {
    if (!done.isCompleted) done.complete();
  }

  ProcessSignal.sigint.watch().listen(shutdown);
  if (!Platform.isWindows) ProcessSignal.sigterm.watch().listen(shutdown);
  await done.future;
  await server.stop();
}
