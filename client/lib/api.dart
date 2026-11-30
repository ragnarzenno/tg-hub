import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:web_socket_channel/io.dart';

class HubError implements Exception {
  final String message;
  final int status;
  HubError(this.message, this.status);
  @override
  String toString() => message;
}

/// Связь с ядром: все запросы и поток событий.
class HubApi {
  String base; // https://host или http://127.0.0.1:8120
  String token;
  HubApi(this.base, this.token);

  Map<String, String> get headers => {'Authorization': 'Bearer $token'};
  Uri _u(String path, [Map<String, String>? q]) =>
      Uri.parse('$base/api$path').replace(queryParameters: (q == null || q.isEmpty) ? null : q);

  Future<Map<String, dynamic>> _done(http.Response r) async {
    Map<String, dynamic> d;
    try {
      d = jsonDecode(utf8.decode(r.bodyBytes)) as Map<String, dynamic>;
    } catch (_) {
      throw HubError('ядро ответило ${r.statusCode}', r.statusCode);
    }
    if (d['ok'] != true) throw HubError('${d['error']}', r.statusCode);
    return d;
  }

  Future<Map<String, dynamic>> get(String path, [Map<String, String>? q]) async =>
      _done(await http.get(_u(path, q), headers: headers).timeout(const Duration(seconds: 90)));

  Future<Map<String, dynamic>> post(String path, [Object? body]) async => _done(await http
      .post(_u(path), headers: {...headers, 'Content-Type': 'application/json'}, body: jsonEncode(body ?? {}))
      .timeout(const Duration(seconds: 90)));

  Future<Map<String, dynamic>> sendFile(String path, File file,
      {String text = '', bool voice = false, int? replyTo}) async {
    final req = http.MultipartRequest('POST', _u(path))..headers.addAll(headers);
    req.fields['text'] = text;
    if (voice) req.fields['voice'] = '1';
    if (replyTo != null) req.fields['reply_to'] = '$replyTo';
    req.files.add(await http.MultipartFile.fromPath('file', file.path));
    final r = await http.Response.fromStream(await req.send().timeout(const Duration(minutes: 10)));
    return _done(r);
  }

  /// Скачивает файл сообщения во временную папку и отдаёт путь.
  Future<File> download(String path, File target) async {
    final r = await http.get(_u(path), headers: headers).timeout(const Duration(minutes: 10));
    if (r.statusCode != 200) throw HubError('файл не получен (${r.statusCode})', r.statusCode);
    await target.parent.create(recursive: true);
    return target.writeAsBytes(r.bodyBytes);
  }

  String mediaUrl(int acc, Object peer, int msg, {bool thumb = false}) =>
      '$base/api/accounts/$acc/chats/$peer/media/$msg${thumb ? '?thumb=1' : ''}';
  String photoUrl(int acc, Object peer) => '$base/api/accounts/$acc/chats/$peer/photo';

  /// Поток событий ядра. Сам переподключается, пока его слушают.
  Stream<Map<String, dynamic>> events(void Function(bool online) onState) {
    late StreamController<Map<String, dynamic>> ctl;
    IOWebSocketChannel? ch;
    var alive = true;

    Future<void> loop() async {
      while (alive) {
        try {
          final ws = await WebSocket.connect('${base.replaceFirst('http', 'ws')}/ws')
              .timeout(const Duration(seconds: 20));
          ws.pingInterval = const Duration(seconds: 25);
          ch = IOWebSocketChannel(ws);
          ch!.sink.add(token); // ключ первым сообщением, а не в адресе
          await for (final raw in ch!.stream) {
            final ev = jsonDecode(raw as String) as Map<String, dynamic>;
            if (ev['type'] == 'hello') onState(true);
            if (!ctl.isClosed) ctl.add(ev);
          }
        } catch (_) {/* переподключимся ниже */}
        onState(false);
        if (alive) await Future.delayed(const Duration(seconds: 3));
      }
    }

    ctl = StreamController<Map<String, dynamic>>(
        onListen: loop,
        onCancel: () {
          alive = false;
          ch?.sink.close();
        });
    return ctl.stream;
  }
}
