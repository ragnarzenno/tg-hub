import 'dart:io';

import 'package:flutter_foreground_task/flutter_foreground_task.dart';

/// Android: служба с постоянным уведомлением держит приложение живым в фоне,
/// чтобы связь с ядром не рвалась и сообщения приходили при свёрнутом окне.
/// Если приложение смахнуть из списка недавних, служба останавливается вместе с ним.
class Background {
  static bool _inited = false;

  static Future<void> start() async {
    if (!Platform.isAndroid) return;
    try {
      if (!_inited) {
        FlutterForegroundTask.init(
          androidNotificationOptions: AndroidNotificationOptions(
              channelId: 'link', channelName: 'Связь с ядром', channelDescription: 'Держит приложение на связи в фоне'),
          iosNotificationOptions: const IOSNotificationOptions(),
          foregroundTaskOptions: ForegroundTaskOptions(
              eventAction: ForegroundTaskEventAction.nothing(), allowWifiLock: true, stopWithTask: true),
        );
        _inited = true;
      }
      if (await FlutterForegroundTask.isRunningService) return;
      await FlutterForegroundTask.startService(
          serviceTypes: [ForegroundServiceTypes.remoteMessaging],
          notificationTitle: 'TG Hub',
          notificationText: 'На связи, ждёт сообщений');
    } catch (_) {}
  }

  static Future<void> stop() async {
    if (!Platform.isAndroid) return;
    try {
      await FlutterForegroundTask.stopService();
    } catch (_) {}
  }
}
