import 'dart:io';

// В 0.6.0 API 0.5.x (LaunchAtStartup.instance) переехал в legacy.dart —
// это штатный мост для существующих приложений.
import 'package:launch_at_startup/legacy.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Автозапуск при входе в систему на десктопе, чтобы хаб был на связи, как
/// Telegram Desktop. Включаем один раз при первом запуске и больше не трогаем,
/// чтобы не перебивать ручной выбор пользователя.
class Autostart {
  static bool get _desktop => Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  static Future<void> init() async {
    if (!_desktop) return;
    try {
      final startup = LaunchAtStartup.instance;
      startup.setup(appName: 'TG Hub', appPath: Platform.resolvedExecutable);
      final prefs = await SharedPreferences.getInstance();
      if (!(prefs.getBool('autostart_set') ?? false)) {
        await startup.enable();
        await prefs.setBool('autostart_set', true);
      }
    } catch (_) {}
  }
}
