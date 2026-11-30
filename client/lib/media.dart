import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';

import 'main.dart';
import 'models.dart';
import 'panes.dart';

String fmtDur(int s) => '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
String fmtSize(int b) => b >= 1 << 20 ? '${(b / (1 << 20)).toStringAsFixed(1)} МБ' : '${(b / 1024).ceil()} КБ';

/// Вложение сообщения: фото, голосовое, видео, файл.
class MediaView extends StatelessWidget {
  final Msg m;
  final ChatRef chat;
  const MediaView(this.m, this.chat, {super.key});

  String _url({bool thumb = false}) => app.api!.mediaUrl(chat.accountId, chat.peer, m.id, thumb: thumb);

  Future<void> _openFile(BuildContext context) async {
    try {
      final dir = await getTemporaryDirectory();
      final name = m.fileName.isNotEmpty ? m.fileName : '${m.media}_${m.id}';
      final f = await app.api!.download(
          '/accounts/${chat.accountId}/chats/${chat.peer}/media/${m.id}', File('${dir.path}/tg_hub/${m.id}_$name'));
      final r = await OpenFilex.open(f.path);
      if (r.type != ResultType.done && context.mounted) toast(context, 'Файл сохранён: ${f.path}');
    } catch (e) {
      if (context.mounted) toast(context, e);
    }
  }

  @override
  Widget build(BuildContext context) {
    switch (m.media) {
      case 'photo':
      case 'sticker':
        final ratio = (m.width > 0 && m.height > 0) ? m.width / m.height : 1.3;
        return Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: GestureDetector(
            onTap: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => Scaffold(
                    backgroundColor: Colors.black,
                    appBar: AppBar(backgroundColor: Colors.black),
                    body: InteractiveViewer(
                        maxScale: 6,
                        child: Center(child: Image.network(_url(), headers: app.api!.headers, fit: BoxFit.contain)))))),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: ConstrainedBox(
                constraints: BoxConstraints(maxHeight: m.media == 'sticker' ? 140 : 320, maxWidth: m.media == 'sticker' ? 140 : 420),
                child: AspectRatio(
                  aspectRatio: ratio,
                  child: Image.network(_url(thumb: true),
                      headers: app.api!.headers,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) =>
                          const ColoredBox(color: Colors.black26, child: Center(child: Text('не загрузилось', style: TextStyle(color: cDim))))),
                ),
              ),
            ),
          ),
        );
      case 'voice':
      case 'audio':
        return AudioTile(_url(), m);
      case 'video':
      case 'round':
        return _tile(context, Icons.play_circle_outline, '${mediaRu[m.media]} ${fmtDur(m.duration)}',
            () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => VideoScreen(_url()))));
      default:
        return _tile(
            context,
            Icons.insert_drive_file_outlined,
            '${m.fileName.isNotEmpty ? m.fileName : (mediaRu[m.media] ?? m.media)}${m.fileSize > 0 ? '\n${fmtSize(m.fileSize)}' : ''}',
            () => _openFile(context));
    }
  }

  Widget _tile(BuildContext context, IconData icon, String label, VoidCallback onTap) => InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 34, color: cAccent),
            const SizedBox(width: 8),
            Flexible(child: Text(label, style: const TextStyle(fontSize: 14))),
          ]),
        ),
      );
}

/// Проигрыватель голосового прямо в сообщении. Плеер создаётся по первому нажатию.
class AudioTile extends StatefulWidget {
  final String url;
  final Msg m;
  const AudioTile(this.url, this.m, {super.key});
  @override
  State<AudioTile> createState() => _AudioTileState();
}

class _AudioTileState extends State<AudioTile> {
  Player? _p;
  bool _playing = false;
  Duration _pos = Duration.zero, _dur = Duration.zero;
  final _subs = <StreamSubscription>[];

  Future<void> _toggle() async {
    if (_p == null) {
      final p = _p = Player();
      _subs.add(p.stream.playing.listen((v) => mounted ? setState(() => _playing = v) : null));
      _subs.add(p.stream.position.listen((v) => mounted ? setState(() => _pos = v) : null));
      _subs.add(p.stream.duration.listen((v) => mounted ? setState(() => _dur = v) : null));
      _subs.add(p.stream.completed.listen((v) {
        if (v) p.seek(Duration.zero).then((_) => p.pause());
      }));
      await p.open(Media(widget.url, httpHeaders: app.api!.headers));
      return;
    }
    await _p!.playOrPause();
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    _p?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final total = _dur.inMilliseconds > 0 ? _dur : Duration(seconds: widget.m.duration);
    final v = total.inMilliseconds == 0 ? 0.0 : (_pos.inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0);
    return SizedBox(
      width: 250,
      child: Row(children: [
        IconButton(icon: Icon(_playing ? Icons.pause_circle_filled : Icons.play_circle_fill, size: 36, color: cAccent), onPressed: _toggle),
        Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          LinearProgressIndicator(value: v, minHeight: 3, backgroundColor: Colors.white12),
          const SizedBox(height: 4),
          Text('${fmtDur(_pos.inSeconds)} / ${fmtDur(total.inSeconds)}', style: const TextStyle(color: cDim, fontSize: 12)),
        ])),
      ]),
    );
  }
}

class VideoScreen extends StatefulWidget {
  final String url;
  const VideoScreen(this.url, {super.key});
  @override
  State<VideoScreen> createState() => _VideoScreenState();
}

class _VideoScreenState extends State<VideoScreen> {
  late final _player = Player();
  late final _ctl = VideoController(_player);

  @override
  void initState() {
    super.initState();
    _player.open(Media(widget.url, httpHeaders: app.api!.headers));
  }

  @override
  void dispose() {
    _player.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
      backgroundColor: Colors.black, appBar: AppBar(backgroundColor: Colors.black), body: Center(child: Video(controller: _ctl)));
}

/// Запись голосового: нажал, говоришь, нажал ещё раз, ушло. Крестик отменяет.
class VoiceButton extends StatefulWidget {
  final Future<void> Function(File) onDone;
  final bool busy;
  const VoiceButton({super.key, required this.onDone, required this.busy});
  @override
  State<VoiceButton> createState() => _VoiceButtonState();
}

class _VoiceButtonState extends State<VoiceButton> {
  final _rec = AudioRecorder();
  bool _on = false;
  int _sec = 0;
  Timer? _t;
  String? _path;

  Future<void> _start() async {
    try {
      if (!await _rec.hasPermission()) {
        if (mounted) toast(context, 'Нет доступа к микрофону');
        return;
      }
      final dir = await getTemporaryDirectory();
      await Directory('${dir.path}/tg_hub').create(recursive: true);
      // Windows пишет WAV, остальные AAC. В голосовое Telegram запись превращает ядро.
      final win = Platform.isWindows;
      _path = '${dir.path}/tg_hub/voice_${DateTime.now().millisecondsSinceEpoch}.${win ? 'wav' : 'm4a'}';
      await _rec.start(RecordConfig(encoder: win ? AudioEncoder.wav : AudioEncoder.aacLc, numChannels: 1), path: _path!);
      setState(() {
        _on = true;
        _sec = 0;
      });
      _t = Timer.periodic(const Duration(seconds: 1), (_) => setState(() => _sec++));
    } catch (e) {
      if (mounted) toast(context, e);
    }
  }

  Future<void> _stop(bool send) async {
    _t?.cancel();
    final p = await _rec.stop() ?? _path;
    setState(() => _on = false);
    if (p == null) return;
    final f = File(p);
    if (send && _sec >= 1) {
      await widget.onDone(f);
    }
    if (await f.exists()) await f.delete();
  }

  @override
  void dispose() {
    _t?.cancel();
    _rec.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_on) {
      return IconButton(tooltip: 'Голосовое', icon: const Icon(Icons.mic_none), onPressed: widget.busy ? null : _start);
    }
    return Row(mainAxisSize: MainAxisSize.min, children: [
      Text(fmtDur(_sec), style: const TextStyle(color: Colors.redAccent)),
      IconButton(tooltip: 'Отменить', icon: const Icon(Icons.close), onPressed: () => _stop(false)),
      IconButton.filled(tooltip: 'Отправить', icon: const Icon(Icons.send, size: 20), onPressed: () => _stop(true)),
    ]);
  }
}
