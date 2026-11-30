import 'dart:async';

import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import 'broadcast_screen.dart';
import 'main.dart';
import 'models.dart';

String fmtTime(double ts) {
  if (ts == 0) return '';
  final d = DateTime.fromMillisecondsSinceEpoch((ts * 1000).round());
  final n = DateTime.now();
  final hm = DateFormat('HH:mm').format(d);
  return (d.year == n.year && d.month == n.month && d.day == n.day) ? hm : '${DateFormat('dd.MM').format(d)} $hm';
}

void toast(BuildContext context, Object e) =>
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('$e')));

Future<void> guard(BuildContext context, Future<void> Function() f) async {
  try {
    await f();
  } catch (e) {
    if (context.mounted) toast(context, e);
  }
}

class Badge extends StatelessWidget {
  final int n;
  const Badge(this.n, {super.key});
  @override
  Widget build(BuildContext context) => n <= 0
      ? const SizedBox.shrink()
      : Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
          decoration: BoxDecoration(color: cBadge, borderRadius: BorderRadius.circular(10)),
          child: Text('$n', style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)));
}

class Avatar extends StatelessWidget {
  final ChatRef c;
  const Avatar(this.c, {super.key});
  @override
  Widget build(BuildContext context) {
    final letter = c.title.trim().isEmpty ? '?' : c.title.trim().characters.first.toUpperCase();
    final fallback = CircleAvatar(radius: 22, backgroundColor: cAccent, child: Text(letter));
    return ClipOval(
      child: SizedBox(
        width: 44,
        height: 44,
        child: Image.network(app.api!.photoUrl(c.accountId, c.peer),
            headers: app.api!.headers,
            fit: BoxFit.cover,
            errorBuilder: (_, __, ___) => fallback,
            loadingBuilder: (_, child, p) => p == null ? child : fallback),
      ),
    );
  }
}

// ---------------------------------------------------------------- аккаунты
class AccountsPane extends StatefulWidget {
  final VoidCallback onOpen;
  const AccountsPane({super.key, required this.onOpen});
  @override
  State<AccountsPane> createState() => _AccountsPaneState();
}

class _AccountsPaneState extends State<AccountsPane> {
  bool _deadOpen = false; // папка «Отвалившиеся» свёрнута по умолчанию

  static const _dot = {
    'online': Color(0xFF4FAE4E),
    'connecting': Color(0xFFD9A441),
    'error': Color(0xFFD9A441),
    'dead': Color(0xFFE0574F),
  };

  // Отвалившиеся: мёртвая сессия или давно нет связи. Их убираем из наборов в свою папку.
  bool _dropped(Account a) => a.state == 'dead';

  @override
  Widget build(BuildContext context) {
    final live = app.accounts.where((a) => !_dropped(a)).toList();
    final dead = app.accounts.where(_dropped).toList();
    final items = <Widget>[];
    String? project;
    for (final a in live) {
      if (a.project != project) {
        project = a.project;
        items.add(_projectHeader(a.project));
      }
      items.add(_accountTile(a));
    }
    if (dead.isNotEmpty) {
      items.add(InkWell(
        onTap: () => setState(() => _deadOpen = !_deadOpen),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(10, 14, 14, 2),
          child: Row(children: [
            Icon(_deadOpen ? Icons.expand_more : Icons.chevron_right, size: 18, color: cDim),
            const SizedBox(width: 2),
            Expanded(
                child: Text('ОТВАЛИВШИЕСЯ · ${dead.length}',
                    style: const TextStyle(color: cDim, fontSize: 12, letterSpacing: .5))),
          ]),
        ),
      ));
      if (_deadOpen) {
        for (final a in dead) items.add(_accountTile(a));
      }
    }
    return Material(
      color: cPanel,
      child: Column(children: [
        if (app.updateVersion != null) _updateBanner(context),
        SizedBox(
          height: 52,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: Row(children: [
              const Expanded(child: Text('Аккаунты', style: TextStyle(fontWeight: FontWeight.w600, fontSize: 16))),
              Tooltip(
                  message: app.online ? 'ядро на связи' : 'нет связи с ядром',
                  child: CircleAvatar(radius: 5, backgroundColor: app.online ? _dot['online'] : _dot['dead'])),
              PopupMenuButton<String>(
                icon: const Icon(Icons.more_vert, size: 20),
                onSelected: (_) => app.logout(),
                itemBuilder: (_) => const [PopupMenuItem(value: 'out', child: Text('Выйти'))],
              ),
            ]),
          ),
        ),
        const Divider(height: 1),
        ListTile(
          selected: app.inboxMode,
          selectedTileColor: cOut,
          selectedColor: Colors.white,
          leading: const Icon(Icons.inbox_outlined),
          title: const Text('Входящие'),
          trailing: Badge(app.unseen),
          onTap: () {
            app.openInbox();
            widget.onOpen();
          },
        ),
        const Divider(height: 1),
        Expanded(
            child: app.accounts.isEmpty
                ? const Center(child: Text('В реестре нет аккаунтов', style: TextStyle(color: cDim)))
                : ListView(children: items)),
      ]),
    );
  }

  Widget _updateBanner(BuildContext context) => Material(
        color: cOut,
        child: InkWell(
          onTap: app.updating ? null : () => guard(context, app.applyUpdate),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            child: Row(children: [
              const Icon(Icons.system_update, size: 18, color: Colors.white),
              const SizedBox(width: 10),
              Expanded(
                  child: Text(app.updating ? 'Обновляю…' : 'Доступно обновление ${app.updateVersion}',
                      style: const TextStyle(color: Colors.white, fontSize: 13))),
              if (!app.updating)
                const Text('Обновить',
                    style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 13)),
            ]),
          ),
        ),
      );

  Widget _projectHeader(String p) => Padding(
        padding: const EdgeInsets.fromLTRB(14, 14, 6, 2),
        child: Row(children: [
          Expanded(
              child: Text(p.isEmpty ? 'БЕЗ НАБОРА' : p.toUpperCase(),
                  style: const TextStyle(color: cDim, fontSize: 12, letterSpacing: .5))),
          if (p.isNotEmpty) ...[
            _link('подгрузить', () => guard(context, () => app.projectAct(p, true))),
            _link('убрать', () => guard(context, () => app.projectAct(p, false))),
          ],
        ]),
      );

  Widget _accountTile(Account a) {
    final sub = [
      if (a.username.isNotEmpty) '@${a.username}',
      '${stateRu[a.state]}${a.error.isNotEmpty && a.state != 'online' ? ': ${a.error}' : ''}'
    ].join(' · ');
    return ListTile(
      dense: true,
      selected: !app.inboxMode && app.accountId == a.id,
      selectedTileColor: cOut,
      selectedColor: Colors.white,
      leading: CircleAvatar(radius: 5, backgroundColor: _dot[a.state] ?? const Color(0xFF4A5866)),
      minLeadingWidth: 10,
      title: Text(a.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15)),
      subtitle: Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: cDim, fontSize: 12)),
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        Badge(app.unreadByAccount[a.id] ?? 0),
        const SizedBox(width: 6),
        _link(a.enabled ? 'убрать' : 'подгрузить', () => guard(context, () => app.toggleAccount(a))),
      ]),
      onTap: () {
        app.openAccount(a.id);
        widget.onOpen();
      },
    );
  }

  Widget _link(String t, VoidCallback f) => TextButton(
      onPressed: f,
      style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: const Size(0, 32), foregroundColor: cAccent),
      child: Text(t, style: const TextStyle(fontSize: 12)));
}

// ---------------------------------------------------------------- диалоги
class ChatsPane extends StatefulWidget {
  final VoidCallback? onBack;
  const ChatsPane({super.key, this.onBack});
  @override
  State<ChatsPane> createState() => _ChatsPaneState();
}

class _ChatsPaneState extends State<ChatsPane> {
  final _q = TextEditingController();
  List<ChatRef>? _found;
  Timer? _debounce;
  String _scope = '';

  void _search(String q) {
    _debounce?.cancel();
    if (q.trim().isEmpty) {
      setState(() => _found = null);
      return;
    }
    _debounce = Timer(const Duration(milliseconds: 450), () async {
      try {
        final r = await app.searchChats(q.trim());
        if (mounted && _q.text.trim() == q.trim()) setState(() => _found = r);
      } catch (e) {
        if (mounted) toast(context, e);
      }
    });
  }

  Future<void> _newChat() async {
    final ctl = TextEditingController();
    final ref = await showDialog<String>(
        context: context,
        builder: (c) => AlertDialog(
              backgroundColor: cPanel,
              title: const Text('Новый чат'),
              content: TextField(
                  controller: ctl,
                  autofocus: true,
                  decoration: const InputDecoration(hintText: '@имя, номер или ссылка t.me'),
                  onSubmitted: (v) => Navigator.pop(c, v)),
              actions: [
                TextButton(onPressed: () => Navigator.pop(c), child: const Text('Отмена')),
                TextButton(onPressed: () => Navigator.pop(c, ctl.text), child: const Text('Открыть')),
              ],
            ));
    if (ref == null || ref.trim().isEmpty || !mounted) return;
    final v = ref.trim();
    final invite = RegExp(r't\.me/\+|joinchat/|tg://join').hasMatch(v);
    await guard(context, () async {
      if (invite) {
        final ok = await showDialog<bool>(
            context: context,
            builder: (c) => AlertDialog(
                  backgroundColor: cPanel,
                  content: const Text('Это ссылка-приглашение. Вступить в чат с этого аккаунта?'),
                  actions: [
                    TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Нет')),
                    TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Вступить')),
                  ],
                ));
        if (ok != true) return;
        app.openChat(await app.join(v));
      } else {
        app.openChat(await app.resolve(v));
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final scope = app.inboxMode ? 'inbox' : 'acc${app.accountId}';
    if (scope != _scope) {
      _scope = scope;
      _q.clear();
      _found = null;
    }
    final acc = app.account(app.accountId);
    final list = _found ?? app.chats;
    Widget body;
    if (!app.inboxMode && app.accountId == null) {
      body = const Center(child: Text('Выберите аккаунт', style: TextStyle(color: cDim)));
    } else if (app.chatsLoading) {
      body = const Center(child: CircularProgressIndicator(strokeWidth: 2));
    } else if (app.chatsError.isNotEmpty && _found == null) {
      body = Center(child: Padding(padding: const EdgeInsets.all(20), child: Text(app.chatsError, style: const TextStyle(color: cDim))));
    } else if (list.isEmpty) {
      body = Center(child: Text(_found != null ? 'Ничего не найдено' : 'Пока пусто', style: const TextStyle(color: cDim)));
    } else {
      body = ListView.separated(
          itemCount: list.length,
          separatorBuilder: (_, __) => const Divider(height: 1, indent: 70),
          itemBuilder: (_, i) {
            final c = list[i];
            return ListTile(
              selected: app.chat?.key == c.key,
              selectedTileColor: cOut,
              selectedColor: Colors.white,
              leading: Avatar(c),
              title: Text(c.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w500)),
              subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (c.tag.isNotEmpty) Text(c.tag, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: cAccent, fontSize: 12)),
                Text('${c.lastOut ? 'Вы: ' : ''}${c.sub}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: cDim, fontSize: 13)),
              ]),
              trailing: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.end, children: [
                Text(fmtTime(c.date), style: const TextStyle(color: cDim, fontSize: 12)),
                const SizedBox(height: 4),
                Badge(c.unread),
              ]),
              onTap: () => app.openChat(c),
            );
          });
    }
    return Material(
      color: cPanel,
      child: Column(children: [
        SizedBox(
          height: 52,
          child: Row(children: [
            if (widget.onBack != null) IconButton(icon: const Icon(Icons.arrow_back), onPressed: widget.onBack) else const SizedBox(width: 14),
            Expanded(
                child: Text(app.inboxMode ? 'Входящие' : (acc?.title ?? ''),
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16))),
            if (!app.inboxMode && acc != null)
              IconButton(
                  tooltip: 'Рассылка',
                  icon: const Icon(Icons.campaign_outlined, size: 20),
                  onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                      builder: (_) => BroadcastScreen(accountId: app.accountId!, title: acc.title)))),
            if (!app.inboxMode && acc != null) IconButton(tooltip: 'Новый чат', icon: const Icon(Icons.edit_outlined, size: 20), onPressed: _newChat),
            IconButton(tooltip: 'Обновить', icon: const Icon(Icons.refresh, size: 20), onPressed: () => app.reloadChats()),
          ]),
        ),
        if (!app.inboxMode && acc != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: TextField(
              controller: _q,
              onChanged: _search,
              decoration: InputDecoration(
                  isDense: true,
                  hintText: 'Поиск',
                  prefixIcon: const Icon(Icons.search, size: 18),
                  filled: true,
                  fillColor: cBg,
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(18), borderSide: BorderSide.none)),
            ),
          ),
        const Divider(height: 1),
        Expanded(child: body),
      ]),
    );
  }
}
