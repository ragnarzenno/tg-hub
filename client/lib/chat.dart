import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'apple_emoji.dart';
import 'main.dart';
import 'media.dart';
import 'models.dart';
import 'panes.dart';

const quickReactions = ['👍', '❤️', '🔥', '😁', '🙏', '👎'];

class ChatPane extends StatefulWidget {
  final VoidCallback? onBack;
  const ChatPane({super.key, this.onBack});
  @override
  State<ChatPane> createState() => _ChatPaneState();
}

class _ChatPaneState extends State<ChatPane> {
  final _text = TextEditingController();
  final _scroll = ScrollController();
  final _focus = FocusNode();
  bool _sending = false;
  bool _emojiOpen = false;
  String _key = '';
  int? _editingId;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() {
      // Список перевёрнут: «верх» истории находится у maxScrollExtent.
      if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 300 && app.hasMore && !_loadingMore) {
        _loadingMore = true;
        app.loadMore().whenComplete(() => _loadingMore = false);
      }
    });
  }

  bool _loadingMore = false;

  // Автопрокрутка средней кнопкой, как в браузере: нажал колесо — лента едет сама,
  // скорость зависит от того, насколько курсор ушёл от точки нажатия; клик — стоп.
  bool _autoOn = false;
  Offset _anchor = Offset.zero;
  double _pointerY = 0;
  Timer? _autoTimer;

  void _onPointerDown(PointerDownEvent e) {
    if (_autoOn) {
      _stopAuto();
    } else if (e.buttons == kMiddleMouseButton) {
      setState(() {
        _autoOn = true;
        _anchor = e.localPosition;
        _pointerY = e.localPosition.dy;
      });
      _autoTimer = Timer.periodic(const Duration(milliseconds: 16), (_) => _autoTick());
    }
  }

  void _autoTick() {
    if (!_scroll.hasClients) return;
    final d = _pointerY - _anchor.dy;
    const dead = 16.0;
    if (d.abs() < dead) return;
    final v = d.sign * ((d.abs() - dead) / 7).clamp(0.0, 45.0);
    final p = _scroll.position;
    // Лента перевёрнута: курсор ниже точки -> к новым (меньше offset), выше -> к старым.
    final target = (p.pixels - v).clamp(p.minScrollExtent, p.maxScrollExtent);
    _scroll.jumpTo(target);
  }

  void _stopAuto() {
    _autoTimer?.cancel();
    _autoTimer = null;
    if (mounted && _autoOn) setState(() => _autoOn = false);
  }

  Widget _autoScroll(Widget child) {
    return Listener(
      onPointerDown: _onPointerDown,
      onPointerMove: (e) => _pointerY = e.localPosition.dy,
      onPointerHover: (e) => _pointerY = e.localPosition.dy,
      child: Stack(children: [
        child,
        if (_autoOn)
          Positioned(
            left: _anchor.dx - 14,
            top: _anchor.dy - 14,
            child: IgnorePointer(
              child: Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                    color: Colors.black38, shape: BoxShape.circle, border: Border.all(color: cDim)),
                child: const Icon(Icons.unfold_more, size: 18, color: Colors.white70),
              ),
            ),
          ),
      ]),
    );
  }

  @override
  void dispose() {
    _autoTimer?.cancel();
    _text.dispose();
    _scroll.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final t = _text.text.trim();
    if (t.isEmpty || _sending) return;
    setState(() => _sending = true);
    try {
      await app.sendText(t);
      _text.clear();
    } catch (e) {
      if (mounted) toast(context, e);
    }
    if (mounted) setState(() => _sending = false);
    _focus.requestFocus();
  }

  Future<void> _attach() async {
    final r = await FilePicker.pickFiles();
    final path = r.isEmpty ? null : r.first.path;
    if (path == null || !mounted) return;
    setState(() => _sending = true);
    try {
      await app.sendFile(File(path), text: _text.text.trim());
      _text.clear();
    } catch (e) {
      if (mounted) toast(context, e);
    }
    if (mounted) setState(() => _sending = false);
  }

  Future<void> _voice(File f) async {
    setState(() => _sending = true);
    try {
      await app.sendFile(f, voice: true);
    } catch (e) {
      if (mounted) toast(context, e);
    }
    if (mounted) setState(() => _sending = false);
  }

  Future<void> _leaveChat(ChatRef c) async {
    final ok = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
              backgroundColor: cPanel,
              title: const Text('Выйти из чата?'),
              content: Text('Аккаунт покинет «${c.title}». Переписка уберётся из списка.'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Отмена')),
                TextButton(
                    onPressed: () => Navigator.pop(d, true),
                    style: TextButton.styleFrom(foregroundColor: const Color(0xFFE0574F)),
                    child: const Text('Выйти')),
              ],
            ));
    if (ok != true || !mounted) return;
    await guard(context, () => app.leaveChat(c));
  }

  Future<void> _searchInChat() async {
    final ctl = TextEditingController();
    List<Msg>? found;
    await showDialog(
        context: context,
        builder: (c) => StatefulBuilder(
            builder: (c, set) => AlertDialog(
                  backgroundColor: cPanel,
                  title: TextField(
                      controller: ctl,
                      autofocus: true,
                      decoration: const InputDecoration(hintText: 'Поиск по чату'),
                      onSubmitted: (q) async {
                        if (q.trim().isEmpty) return;
                        try {
                          final r = await app.searchInChat(q.trim());
                          set(() => found = r);
                        } catch (e) {
                          if (c.mounted) toast(c, e);
                        }
                      }),
                  content: SizedBox(
                    width: 420,
                    height: 360,
                    child: found == null
                        ? const Center(child: Text('Введите запрос и нажмите Enter', style: TextStyle(color: cDim)))
                        : found!.isEmpty
                            ? const Center(child: Text('Ничего не найдено', style: TextStyle(color: cDim)))
                            : ListView(children: [
                                for (final m in found!)
                                  ListTile(
                                      dense: true,
                                      title: Text(m.preview, maxLines: 2, overflow: TextOverflow.ellipsis),
                                      subtitle: Text('${m.out ? 'Вы' : m.sender} · ${fmtTime(m.date)}',
                                          style: const TextStyle(color: cDim, fontSize: 12)))
                              ]),
                  ),
                )));
  }

  Future<void> _menu(Msg m, Offset pos) async {
    final size = MediaQuery.of(context).size;
    final v = await showMenu<String>(
        context: context,
        color: cPanel,
        position: RelativeRect.fromLTRB(pos.dx, pos.dy, size.width - pos.dx, size.height - pos.dy),
        items: [
          PopupMenuItem(
              enabled: false,
              height: 40,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                for (final e in quickReactions)
                  InkWell(
                      onTap: () => Navigator.pop(context, 'r:$e'),
                      child: Padding(padding: const EdgeInsets.all(5), child: AppleEmoji(e, size: 24)))
              ])),
          const PopupMenuItem(value: 'reply', child: Text('Ответить')),
          if (m.text.isNotEmpty) const PopupMenuItem(value: 'copy', child: Text('Копировать')),
          const PopupMenuItem(value: 'fwd', child: Text('Переслать')),
          if (m.out && m.text.isNotEmpty) const PopupMenuItem(value: 'edit', child: Text('Изменить')),
          const PopupMenuItem(value: 'del', child: Text('Удалить')),
        ]);
    if (v == null || !mounted) return;
    if (v.startsWith('r:')) {
      guard(context, () => app.react(m, v.substring(2)));
    } else if (v == 'reply') {
      app.setReply(m);
      _focus.requestFocus();
    } else if (v == 'copy') {
      Clipboard.setData(ClipboardData(text: m.text));
    } else if (v == 'edit') {
      app.setEditing(m);
      _focus.requestFocus();
    } else if (v == 'del') {
      final ok = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
                backgroundColor: cPanel,
                content: const Text('Удалить сообщение у всех?'),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Отмена')),
                  TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Удалить')),
                ],
              ));
      if (ok == true && mounted) guard(context, () => app.deleteMsg(m));
    } else if (v == 'fwd') {
      final to = await showDialog<ChatRef>(
          context: context,
          builder: (c) => SimpleDialog(backgroundColor: cPanel, title: const Text('Переслать в'), children: [
                SizedBox(
                    width: 360,
                    height: 420,
                    child: ListView(children: [
                      for (final d in app.chats.where((x) => x.accountId == app.chat!.accountId))
                        ListTile(dense: true, leading: Avatar(d), title: Text(d.title), onTap: () => Navigator.pop(c, d))
                    ]))
              ]));
      if (to != null && mounted) {
        guard(context, () async {
          await app.forward(m, to);
          if (mounted) toast(context, 'Переслано: ${to.title}');
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = app.chat;
    if (c == null) {
      return const ColoredBox(color: cBg, child: Center(child: Text('Выберите чат', style: TextStyle(color: cDim))));
    }
    if (c.key != _key) {
      _key = c.key;
      _text.clear();
      _editingId = null;
    }
    if (app.editing?.id != _editingId) {
      _editingId = app.editing?.id;
      if (app.editing != null) _text.text = app.editing!.text;
    }
    final acc = app.account(c.accountId);
    final msgs = app.messages;
    final byId = {for (final m in msgs) m.id: m};
    final bar = app.replyTo ?? app.editing;

    Widget body;
    if (app.messagesLoading) {
      body = const Center(child: CircularProgressIndicator(strokeWidth: 2));
    } else if (app.messagesError.isNotEmpty) {
      body = Center(child: Padding(padding: const EdgeInsets.all(20), child: Text(app.messagesError, style: const TextStyle(color: cDim))));
    } else {
      body = ListView.builder(
          controller: _scroll,
          reverse: true,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          itemCount: msgs.length,
          itemBuilder: (_, i) {
            final m = msgs[msgs.length - 1 - i];
            return Bubble(m, c, replied: m.replyTo == null ? null : byId[m.replyTo], onMenu: (pos) => _menu(m, pos));
          });
    }

    return ColoredBox(
      color: cBg,
      child: Column(children: [
        Container(
          height: 52,
          color: cPanel,
          child: Row(children: [
            if (widget.onBack != null) IconButton(icon: const Icon(Icons.arrow_back), onPressed: widget.onBack) else const SizedBox(width: 14),
            Expanded(
                child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(c.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
              Text('от имени: ${acc?.title ?? c.accountId}', maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: cDim, fontSize: 12)),
            ])),
            IconButton(tooltip: 'Поиск по чату', icon: const Icon(Icons.search, size: 20), onPressed: _searchInChat),
            IconButton(
                tooltip: 'Отметить прочитанным',
                icon: const Icon(Icons.done_all, size: 20),
                onPressed: () => guard(context, app.markRead)),
            PopupMenuButton<String>(
              tooltip: 'Ещё',
              icon: const Icon(Icons.more_vert, size: 20),
              color: cPanel,
              onSelected: (v) {
                if (v == 'leave') _leaveChat(c);
              },
              itemBuilder: (_) => const [
                PopupMenuItem(value: 'leave', child: Text('Выйти из чата')),
              ],
            ),
          ]),
        ),
        Expanded(child: _autoScroll(body)),
        if (bar != null)
          Container(
            color: cPanel,
            padding: const EdgeInsets.fromLTRB(14, 6, 4, 0),
            child: Row(children: [
              Icon(app.editing != null ? Icons.edit : Icons.reply, size: 18, color: cAccent),
              const SizedBox(width: 10),
              Expanded(
                  child: Text('${app.editing != null ? 'Правка' : 'Ответ'}: ${bar.preview}',
                      maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: cDim))),
              IconButton(
                  icon: const Icon(Icons.close, size: 18),
                  onPressed: () {
                    if (app.editing != null) _text.clear();
                    app.setReply(null);
                  }),
            ]),
          ),
        Container(
          color: cPanel,
          padding: const EdgeInsets.fromLTRB(6, 6, 8, 8),
          child: SafeArea(
            top: false,
            child: Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
              IconButton(
                  tooltip: 'Смайлики',
                  icon: Icon(_emojiOpen ? Icons.keyboard : Icons.emoji_emotions_outlined),
                  onPressed: _toggleEmoji),
              IconButton(tooltip: 'Файл', icon: const Icon(Icons.attach_file), onPressed: _sending ? null : _attach),
              Expanded(
                child: CallbackShortcuts(
                  bindings: {const SingleActivator(LogicalKeyboardKey.enter): _send},
                  child: TextField(
                    controller: _text,
                    focusNode: _focus,
                    minLines: 1,
                    maxLines: 6,
                    textCapitalization: TextCapitalization.sentences,
                    onTap: () {
                      if (_emojiOpen) setState(() => _emojiOpen = false);
                    },
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                        isDense: true,
                        hintText: 'Сообщение',
                        filled: true,
                        fillColor: cBg,
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none)),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              if (_text.text.trim().isEmpty && app.editing == null)
                VoiceButton(onDone: _voice, busy: _sending)
              else
                IconButton.filled(icon: const Icon(Icons.send, size: 20), onPressed: _sending ? null : _send),
            ]),
          ),
        ),
        if (_emojiOpen) _emojiPanel(),
      ]),
    );
  }

  void _toggleEmoji() {
    if (_emojiOpen) {
      setState(() => _emojiOpen = false);
      _focus.requestFocus();
    } else {
      _focus.unfocus(); // спрятать клавиатуру, показать панель
      setState(() => _emojiOpen = true);
    }
  }

  Widget _emojiPanel() => SizedBox(
        height: 300,
        child: AppleEmojiPicker(
          background: cBg,
          panel: cPanel,
          accent: cAccent,
          dim: cDim,
          onPick: _insertEmoji,
        ),
      );

  void _insertEmoji(String emoji) {
    final sel = _text.selection;
    final text = _text.text;
    final start = sel.start < 0 ? text.length : sel.start;
    final end = sel.end < 0 ? text.length : sel.end;
    final newText = text.replaceRange(start, end, emoji);
    _text.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: start + emoji.length),
    );
    setState(() {});
  }
}

class Bubble extends StatelessWidget {
  final Msg m;
  final ChatRef chat;
  final Msg? replied;
  final void Function(Offset) onMenu;
  const Bubble(this.m, this.chat, {super.key, this.replied, required this.onMenu});

  @override
  Widget build(BuildContext context) {
    if (m.service) {
      return const Padding(
          padding: EdgeInsets.symmetric(vertical: 6),
          child: Center(child: Text('служебное сообщение', style: TextStyle(color: cDim, fontSize: 13))));
    }
    final showSender = !m.out && m.sender.isNotEmpty && chat.kind != 'user' && chat.kind != 'bot';
    return Align(
      alignment: m.out ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onSecondaryTapDown: (d) => onMenu(d.globalPosition),
        onLongPressStart: (d) => onMenu(d.globalPosition),
        child: Container(
          constraints: BoxConstraints(maxWidth: (MediaQuery.of(context).size.width * .78).clamp(220, 560)),
          margin: const EdgeInsets.symmetric(vertical: 2),
          padding: const EdgeInsets.fromLTRB(10, 7, 10, 6),
          decoration: BoxDecoration(color: m.out ? cOut : cIn, borderRadius: BorderRadius.circular(12)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            if (showSender) Text(m.sender, style: const TextStyle(color: cAccent, fontSize: 13, fontWeight: FontWeight.w500)),
            if (m.replyTo != null)
              Container(
                margin: const EdgeInsets.only(bottom: 4),
                padding: const EdgeInsets.only(left: 8),
                decoration: const BoxDecoration(border: Border(left: BorderSide(color: cAccent, width: 2))),
                child: Text(replied?.preview ?? 'ответ на сообщение',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: cDim, fontSize: 13)),
              ),
            if (m.media.isNotEmpty) MediaView(m, chat),
            if (m.text.isNotEmpty) AppleText(m.text, emojiSize: 19, style: const TextStyle(fontSize: 15, height: 1.3)),
            const SizedBox(height: 2),
            Row(mainAxisSize: MainAxisSize.min, children: [
              for (final r in m.reactions)
                Container(
                  margin: const EdgeInsets.only(right: 4),
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(color: r.mine ? cAccent : Colors.white12, borderRadius: BorderRadius.circular(10)),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    AppleEmoji(r.emoji, size: 14),
                    const SizedBox(width: 3),
                    Text('${r.count}', style: const TextStyle(fontSize: 12)),
                  ]),
                ),
              Text('${m.edited ? 'изменено ' : ''}${fmtTime(m.date)}', style: const TextStyle(color: cDim, fontSize: 11)),
            ]),
          ]),
        ),
      ),
    );
  }
}
