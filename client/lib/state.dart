import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'api.dart';
import 'background.dart';
import 'models.dart';
import 'notify.dart';
import 'push.dart';
import 'sound.dart';
import 'update.dart';

/// Всё состояние приложения в одном месте.
class AppState extends ChangeNotifier {
  HubApi? api;
  bool online = false;
  bool appFocused = true;
  List<Account> accounts = [];

  // средняя колонка
  bool inboxMode = false;
  int? accountId;
  List<ChatRef> chats = [];
  bool chatsLoading = false;
  String chatsError = '';
  int unseen = 0; // всего непрочитанных диалогов (личные + упоминания)
  Map<int, int> unreadByAccount = {}; // id аккаунта -> сколько у него непрочитанных диалогов

  // чат
  ChatRef? chat;
  List<Msg> messages = [];
  bool messagesLoading = false, hasMore = false;
  String messagesError = '';
  Msg? replyTo, editing;

  int broadcastTick = 0; // растёт на каждое событие рассылки, экран перечитывает список

  String? updateVersion; // версия новее нашей, если ядро её отдаёт
  bool updating = false; // идёт скачивание/установка обновления

  StreamSubscription? _sub;
  static const _secure = FlutterSecureStorage();

  Account? account(int? id) {
    for (final a in accounts) {
      if (a.id == id) return a;
    }
    return null;
  }

  // ---------- вход
  Future<bool> restore() async {
    final p = await SharedPreferences.getInstance();
    var base = p.getString('hub_base');
    var token = await _secure.read(key: 'hub_token');
    // Для проверок сборки: адрес и ключ можно передать переменными окружения, они не сохраняются.
    final env = Platform.environment;
    if (env['TG_HUB_BASE'] != null && env['TG_HUB_TOKEN'] != null) {
      base = env['TG_HUB_BASE'];
      token = env['TG_HUB_TOKEN'];
    }
    if (base == null || token == null) return false;
    try {
      await login(base, token, save: env['TG_HUB_SAVE'] == '1');
      // Для проверок сборки: сразу открыть первый подключённый аккаунт и его первый чат.
      if (env['TG_HUB_AUTO_OPEN'] == '1') {
        final on = accounts.where((a) => a.state == 'online');
        if (on.isNotEmpty) {
          await openAccount(on.first.id);
          if (chats.isNotEmpty) await openChat(chats.first);
        }
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<void> login(String base, String token, {bool save = true}) async {
    base = base.trim().replaceAll(RegExp(r'/+$'), '');
    if (!base.startsWith('http')) base = 'https://$base';
    final a = HubApi(base, token.trim());
    final d = await a.get('/accounts'); // проверка ключа
    api = a;
    _setAccounts(d);
    if (save) {
      final p = await SharedPreferences.getInstance();
      await p.setString('hub_base', base);
      await _secure.write(key: 'hub_token', value: a.token);
    }
    _sub?.cancel();
    _sub = a.events((on) {
      online = on;
      notifyListeners();
    }).listen(_onEvent);
    refreshUnseen();
    Background.start();
    Push.init(a); // Android: регистрируем FCM-токен на ядре для пушей
    notifyListeners();
    checkUpdate();
  }

  // ---------- автообновление
  Future<void> checkUpdate() async {
    try {
      final d = await api!.get('/version');
      final v = (d['version'] ?? '') as String;
      if (v.isNotEmpty && isNewer(v, kAppVersion)) {
        updateVersion = v;
        notifyListeners();
      }
    } catch (_) {/* не критично */}
  }

  Future<void> applyUpdate() async {
    if (updating || api == null) return;
    updating = true;
    notifyListeners();
    try {
      final d = await api!.get('/version');
      final files = (d['files'] ?? {}) as Map<String, dynamic>;
      await Updater.run(api!, files);
      // Android: вернулись из установщика. Windows сюда не доходит (приложение перезапускается).
      updating = false;
      notifyListeners();
    } catch (e) {
      updating = false;
      notifyListeners();
      rethrow;
    }
  }

  Future<void> logout() async {
    await _sub?.cancel();
    Background.stop();
    await Push.unregister(api); // снять FCM-токен, пока api ещё жив
    await _secure.delete(key: 'hub_token');
    api = null;
    accounts = [];
    chats = [];
    chat = null;
    messages = [];
    notifyListeners();
  }

  // ---------- аккаунты
  void _setAccounts(Map<String, dynamic> d) =>
      accounts = [for (final j in d['accounts'] as List) Account.fromJson(j)];

  Future<void> loadAccounts() async {
    _setAccounts(await api!.get('/accounts'));
    notifyListeners();
  }

  Future<void> toggleAccount(Account a) async {
    await api!.post('/accounts/${a.id}/${a.enabled ? 'unload' : 'load'}');
    await loadAccounts();
  }

  Future<void> projectAct(String project, bool load) async {
    await api!.post('/projects/${Uri.encodeComponent(project)}/${load ? 'load' : 'unload'}');
    await loadAccounts();
  }

  // ---------- диалоги и общий ящик
  Future<void> openAccount(int id) async {
    inboxMode = false;
    accountId = id;
    chat = null;
    messages = [];
    await reloadChats();
  }

  Future<void> openInbox() async {
    inboxMode = true;
    accountId = null;
    chat = null;
    messages = [];
    await reloadChats();
  }

  Future<void> reloadChats({bool silent = false}) async {
    final wasInbox = inboxMode, wasAcc = accountId;
    if (!silent) {
      chatsLoading = true;
      chatsError = '';
      chats = [];
      notifyListeners();
    }
    try {
      final List<ChatRef> out = [];
      if (wasInbox) {
        final items = (await api!.get('/inbox', {'limit': '300'}))['items'] as List;
        final seen = <String>{};
        for (final m in items) {
          final key = '${m['account_id']}:${m['chat_id']}';
          if (!seen.add(key)) continue;
          final n = items
              .where((x) => x['account_id'] == m['account_id'] && x['chat_id'] == m['chat_id'] && x['seen'] == 0)
              .length;
          final who = (m['label'] as String).isNotEmpty ? m['label'] : (m['account_name'] ?? '+${m['phone']}');
          final text = (m['text'] as String).isNotEmpty ? m['text'] : (mediaRu[m['media']] ?? m['media']);
          out.add(ChatRef(m['account_id'], m['chat_id'], m['chat_title'],
              kind: m['chat_kind'],
              tag: '${(m['project'] as String).isNotEmpty ? '${m['project']} · ' : ''}$who',
              sub: '${m['chat_kind'] != 'user' && (m['sender'] as String).isNotEmpty ? '${m['sender']}: ' : ''}$text',
              date: (m['date'] as num).toDouble(),
              unread: n));
        }
      } else if (wasAcc != null) {
        final ds = (await api!.get('/accounts/$wasAcc/dialogs', {'limit': '100'}))['dialogs'] as List;
        for (final g in ds) {
          final last = g['last'] as String;
          out.add(ChatRef(wasAcc, g['id'], g['title'],
              kind: g['kind'],
              sub: mediaRu[last] ?? last,
              date: (g['date'] as num).toDouble(),
              unread: g['unread'] ?? 0,
              lastOut: g['last_out'] ?? false));
        }
      }
      if (wasInbox != inboxMode || wasAcc != accountId) return;
      chats = out;
    } catch (e) {
      chatsError = '$e';
    }
    chatsLoading = false;
    notifyListeners();
  }

  Future<void> refreshUnseen() async {
    try {
      final items = (await api!.get('/inbox', {'unseen': '1', 'limit': '500'}))['items'] as List;
      // Непрочитанные считаем по диалогам: разные чаты одного аккаунта, где есть непросмотренное.
      final perAcc = <int, Set<Object>>{};
      for (final m in items) {
        (perAcc[m['account_id'] as int] ??= <Object>{}).add(m['chat_id'] as Object);
      }
      unreadByAccount = {for (final e in perAcc.entries) e.key: e.value.length};
      unseen = perAcc.values.fold(0, (s, v) => s + v.length);
      AppIconBadge.set(unseen);
      notifyListeners();
    } catch (_) {}
  }

  Future<List<ChatRef>> searchChats(String q) async {
    final r = (await api!.get('/accounts/$accountId/search', {'q': q}))['chats'] as List;
    return [
      for (final c in r)
        ChatRef(accountId!, c['id'], c['title'],
            kind: c['kind'], sub: (c['username'] as String).isNotEmpty ? '@${c['username']}' : '')
    ];
  }

  Future<ChatRef> resolve(String ref) async {
    final c = (await api!.post('/accounts/$accountId/resolve', {'ref': ref}))['chat'];
    return ChatRef(accountId!, c['id'], c['title'], kind: c['kind']);
  }

  Future<ChatRef> join(String link) async {
    final c = (await api!.post('/accounts/$accountId/join', {'link': link}))['chat'];
    return ChatRef(accountId!, c['id'], c['title'], kind: c['kind']);
  }

  // ---------- рассылки
  Future<List<Broadcast>> broadcastsFor(int accId) async {
    final d = await api!.get('/broadcasts', {'account': '$accId'});
    return [for (final j in d['broadcasts'] as List) Broadcast.fromJson(j)];
  }

  Future<int> createBroadcast(int accId,
      {required List<String> texts,
      required List<String> targets,
      int paceMin = 45,
      int paceMax = 90,
      int dailyCap = 15,
      bool dryRun = false}) async {
    final d = await api!.post('/accounts/$accId/broadcast', {
      'texts': texts,
      'targets': targets,
      'pace_min': paceMin,
      'pace_max': paceMax,
      'daily_cap': dailyCap,
      'dry_run': dryRun,
    });
    return d['id'];
  }

  Future<void> stopBroadcast(int bid) async => api!.post('/broadcasts/$bid/stop');
  Future<void> resumeBroadcast(int bid) async => api!.post('/broadcasts/$bid/resume');

  // ---------- чат
  String get _cp => '/accounts/${chat!.accountId}/chats/${chat!.peer}';

  Future<void> openChat(ChatRef c) async {
    chat = c;
    messages = [];
    replyTo = editing = null;
    messagesLoading = true;
    messagesError = '';
    notifyListeners();
    try {
      final r = (await api!.get('$_cp/messages', {'limit': '50'}))['messages'] as List;
      if (chat?.key != c.key) return;
      messages = [for (final j in r) Msg.fromJson(j)];
      hasMore = r.length >= 50;
    } catch (e) {
      messagesError = '$e';
    }
    messagesLoading = false;
    notifyListeners();
  }

  void closeChat() {
    chat = null;
    messages = [];
    notifyListeners();
  }

  Future<void> loadMore() async {
    if (messages.isEmpty || !hasMore) return;
    final key = chat!.key;
    final r = (await api!.get('$_cp/messages', {'limit': '50', 'before': '${messages.first.id}'}))['messages'] as List;
    if (chat?.key != key) return;
    messages = [for (final j in r) Msg.fromJson(j), ...messages];
    hasMore = r.length >= 50;
    notifyListeners();
  }

  void _put(Msg m) {
    final i = messages.indexWhere((x) => x.id == m.id);
    if (i >= 0) {
      messages[i] = m;
    } else {
      messages.add(m);
    }
    notifyListeners();
  }

  Future<void> sendText(String text) async {
    if (editing != null) {
      final r = await api!.post('$_cp/messages/${editing!.id}/edit', {'text': text});
      editing = null;
      _put(Msg.fromJson(r['message']));
      return;
    }
    final r = await api!.post('$_cp/send', {'text': text, if (replyTo != null) 'reply_to': replyTo!.id});
    replyTo = null;
    _put(Msg.fromJson(r['message']));
  }

  Future<void> sendFile(File f, {String text = '', bool voice = false}) async {
    final r = await api!.sendFile('$_cp/send', f, text: text, voice: voice, replyTo: replyTo?.id);
    replyTo = null;
    _put(Msg.fromJson(r['message']));
  }

  Future<void> deleteMsg(Msg m) async {
    await api!.post('$_cp/delete', {
      'ids': [m.id]
    });
    messages.removeWhere((x) => x.id == m.id);
    notifyListeners();
  }

  Future<void> forward(Msg m, ChatRef to) async => api!.post('$_cp/forward', {
        'ids': [m.id],
        'to': to.peer
      });

  Future<void> react(Msg m, String emoji) async {
    final mine = m.reactions.any((r) => r.mine && r.emoji == emoji);
    await api!.post('$_cp/messages/${m.id}/react', {'emoji': mine ? '' : emoji});
  }

  Future<List<Msg>> searchInChat(String q) async =>
      [for (final j in (await api!.get('$_cp/search', {'q': q}))['messages'] as List) Msg.fromJson(j)];

  Future<void> markRead() async {
    await api!.post('$_cp/read');
    refreshUnseen();
    if (inboxMode) reloadChats(silent: true);
  }

  Future<void> leaveChat(ChatRef c) async {
    await api!.post('/accounts/${c.accountId}/chats/${c.peer}/leave');
    if (chat?.key == c.key) closeChat();
    await reloadChats(silent: true);
  }

  void setReply(Msg? m) {
    replyTo = m;
    editing = null;
    notifyListeners();
  }

  void setEditing(Msg? m) {
    editing = m;
    replyTo = null;
    notifyListeners();
  }

  // ---------- события ядра
  void _onEvent(Map<String, dynamic> ev) {
    switch (ev['type']) {
      case 'account':
      case 'accounts':
        loadAccounts();
      case 'inbox':
        refreshUnseen();
        if (inboxMode) reloadChats(silent: true);
      case 'broadcast':
        broadcastTick++;
        notifyListeners();
      case 'message':
        final m = Msg.fromJson(ev['message']);
        final here = chat != null && chat!.accountId == ev['account_id'] && '${chat!.peer}' == '${ev['chat_id']}';
        if (here) _put(m);
        if (!inboxMode && accountId == ev['account_id']) reloadChats(silent: true);
        if (ev['notify'] == true && !(here && appFocused)) {
          // На мобильном показываем локально только когда приложение в фокусе;
          // когда свёрнуто/закрыто — уведомление даёт пуш FCM (без дубля).
          final mobile = Platform.isAndroid || Platform.isIOS;
          if (!mobile || appFocused) {
            final a = account(ev['account_id']);
            final who = m.sender.isNotEmpty && ev['chat_kind'] != 'user' ? '${m.sender}: ' : '';
            Notifier.show('${ev['chat_title']} · ${a?.title ?? ''}', '$who${m.preview}');
            Sound.incoming();
          }
        }
      case 'edit':
        if (chat != null && chat!.accountId == ev['account_id'] && '${chat!.peer}' == '${ev['chat_id']}') {
          final m = Msg.fromJson(ev['message']);
          final i = messages.indexWhere((x) => x.id == m.id);
          if (i >= 0) {
            messages[i] = m;
            notifyListeners();
          }
        }
      case 'delete':
        // В личных чатах ядро не знает, из какого чата удалено: тогда сверяем только аккаунт.
        if (chat != null &&
            chat!.accountId == ev['account_id'] &&
            (ev['chat_id'] == null || '${chat!.peer}' == '${ev['chat_id']}')) {
          final ids = (ev['ids'] as List).toSet();
          if (ev['chat_id'] == null && chat!.kind != 'user' && chat!.kind != 'bot') return;
          final before = messages.length;
          messages.removeWhere((x) => ids.contains(x.id));
          if (messages.length != before) notifyListeners();
        }
    }
  }
}
