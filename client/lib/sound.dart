import 'package:audioplayers/audioplayers.dart';

/// Звук входящего сообщения (как в Telegram). Короткий, проигрывается, пока
/// приложение запущено. Системный тост, когда окно свёрнуто или закрыто, звучит
/// отдельно средствами ОС/пуша.
class Sound {
  static final AudioPlayer _player = AudioPlayer()..setReleaseMode(ReleaseMode.stop);

  /// Проиграть «дзинь» входящего. Путь берётся от assets/ (так работает AssetSource).
  static Future<void> incoming() async {
    try {
      await _player.stop();
      await _player.play(AssetSource('sounds/notify_in.wav'), volume: 1.0);
    } catch (_) {}
  }
}
