import 'dart:io';

import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';

import 'api.dart';

/// Версия этой сборки. Сверяется с ядром (`GET /version`): если там больше, показываем обновление.
const kAppVersion = '1.1.2';

/// true, если версия a строго новее b (обе вида "1.2.3").
bool isNewer(String a, String b) {
  List<int> parse(String s) => s.split('.').map((x) => int.tryParse(x.trim()) ?? 0).toList();
  final pa = parse(a), pb = parse(b);
  final n = pa.length > pb.length ? pa.length : pb.length;
  for (var i = 0; i < n; i++) {
    final x = i < pa.length ? pa[i] : 0, y = i < pb.length ? pb[i] : 0;
    if (x != y) return x > y;
  }
  return false;
}

/// Качает новую сборку и запускает установку. Android: системный установщик.
/// Windows: распаковка и подмена файлов через апдейтер, затем перезапуск.
class Updater {
  static Future<void> run(HubApi api, Map<String, dynamic> files) async {
    if (Platform.isAndroid) {
      final name = (files['android'] ?? '') as String;
      if (name.isEmpty) throw Exception('нет сборки под Android');
      final dir = await getTemporaryDirectory();
      final apk = File('${dir.path}/$name');
      await api.download('/dl/$name', apk);
      final r = await OpenFilex.open(apk.path);
      if (r.type != ResultType.done) throw Exception('установщик не открылся: ${r.message}');
    } else if (Platform.isWindows) {
      final name = (files['windows'] ?? '') as String;
      if (name.isEmpty) throw Exception('нет сборки под Windows');
      final dir = await getTemporaryDirectory();
      final zip = File('${dir.path}\\$name');
      await api.download('/dl/$name', zip);
      await _windowsSwap(zip, dir.path);
    } else {
      throw Exception('автообновление доступно на Android и Windows');
    }
  }

  // Апдейтер ждёт выхода приложения, распаковывает zip (внутри папка "TG Hub"),
  // зеркалит её в каталог установки и перезапускает. Пути в кавычках: в них есть пробел.
  static Future<void> _windowsSwap(File zip, String tmp) async {
    final exe = Platform.resolvedExecutable; // ...\TG Hub\TG Hub.exe
    final installDir = File(exe).parent.path; // ...\TG Hub
    final extract = '$tmp\\tg_hub_update';
    final bat = File('$tmp\\tg_hub_update.bat');
    final content = '@echo off\r\n'
        'timeout /t 2 /nobreak >nul\r\n'
        'rmdir /s /q "$extract" 2>nul\r\n'
        'powershell -NoProfile -Command "Expand-Archive -LiteralPath \'${zip.path}\' -DestinationPath \'$extract\' -Force"\r\n'
        'robocopy "$extract\\TG Hub" "$installDir" /MIR /R:10 /W:1 /NFL /NDL /NJH /NJS >nul\r\n'
        'start "" "$installDir\\TG Hub.exe"\r\n'
        'rmdir /s /q "$extract" 2>nul\r\n'
        'del "%~f0"\r\n';
    await bat.writeAsString(content);
    await Process.start('cmd', ['/c', bat.path], mode: ProcessStartMode.detached);
    exit(0);
  }
}
