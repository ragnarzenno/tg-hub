import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';

import 'api.dart';

/// Фоновый обработчик нужен firebase_messaging обязательно. Сообщение с полем
/// notification систему показывает сама, поэтому тут делать ничего не нужно.
@pragma('vm:entry-point')
Future<void> _bgHandler(RemoteMessage message) async {}

/// Пуши FCM: приходят на мобильный, даже когда приложение закрыто.
/// Включаем на Android. На десктопе FCM не нужен (постоянное соединение +
/// автозапуск), на iOS нужен Apple Developer (пока выключено).
class Push {
  static bool get _supported => Platform.isAndroid;
  static String? _token;

  /// Токен этого устройства (null, если не поддержано или ещё не получен).
  static String? get token => _supported ? _token : null;

  static Future<void> init(HubApi api) async {
    if (!_supported) return;
    try {
      await Firebase.initializeApp();
      FirebaseMessaging.onBackgroundMessage(_bgHandler);
      final fm = FirebaseMessaging.instance;
      await fm.requestPermission();
      final t = await fm.getToken();
      if (t != null) {
        _token = t;
        await _register(api, t);
      }
      fm.onTokenRefresh.listen((t) {
        _token = t;
        _register(api, t);
      });
    } catch (_) {}
  }

  static Future<void> _register(HubApi api, String token) async {
    try {
      await api.post('/devices', {'token': token, 'platform': Platform.operatingSystem});
    } catch (_) {}
  }

  /// При выходе снимаем токен с ядра, чтобы пуши на это устройство прекратились.
  static Future<void> unregister(HubApi? api) async {
    if (!_supported || api == null || _token == null) return;
    try {
      await api.post('/devices/remove', {'token': _token});
    } catch (_) {}
    _token = null;
  }
}
