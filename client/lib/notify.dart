import 'dart:io';

import 'package:app_badge_plus/app_badge_plus.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

/// Системные уведомления о новых сообщениях.
class Notifier {
  static final _plugin = FlutterLocalNotificationsPlugin();
  static bool _ready = false;
  static int _n = 0;

  static Future<void> init() async {
    try {
      await _plugin.initialize(
          settings: const InitializationSettings(
        android: AndroidInitializationSettings('@mipmap/ic_launcher'),
        iOS: DarwinInitializationSettings(),
        macOS: DarwinInitializationSettings(),
        linux: LinuxInitializationSettings(defaultActionName: 'Открыть'),
        windows: WindowsInitializationSettings(
            appName: 'TG Hub', appUserModelId: 'TGHub.Messenger', guid: '6f1c2c1e-5a43-4b7b-9d0e-7a1f0c2b8e11'),
      ));
      if (Platform.isAndroid) {
        await _plugin
            .resolvePlatformSpecificImplementation<AndroidFlutterLocalNotificationsPlugin>()
            ?.requestNotificationsPermission();
      } else if (Platform.isIOS) {
        await _plugin
            .resolvePlatformSpecificImplementation<IOSFlutterLocalNotificationsPlugin>()
            ?.requestPermissions(alert: true, badge: true, sound: true);
      }
      _ready = true;
    } catch (_) {
      _ready = false;
    }
  }

  static Future<void> show(String title, String body) async {
    if (!_ready) return;
    try {
      await _plugin.show(
          id: _n++ % 1000,
          title: title,
          body: body,
          notificationDetails: const NotificationDetails(
            android: AndroidNotificationDetails('messages', 'Сообщения',
                importance: Importance.high, priority: Priority.high),
            iOS: DarwinNotificationDetails(presentSound: true),
            macOS: DarwinNotificationDetails(presentSound: true),
            linux: LinuxNotificationDetails(),
            windows: WindowsNotificationDetails(),
          ));
    } catch (_) {}
  }
}

/// Счётчик непрочитанных на иконке приложения (док macOS, таскбар Windows,
/// бейдж на иконке Android/iOS). Где не поддерживается — молча ничего не делает.
class AppIconBadge {
  static Future<void> set(int count) async {
    try {
      if (await AppBadgePlus.isSupported()) {
        await AppBadgePlus.updateBadge(count);
      }
    } catch (_) {}
  }
}
