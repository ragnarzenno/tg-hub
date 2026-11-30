import 'package:flutter/material.dart';

import 'main.dart';
import 'models.dart';
import 'panes.dart';

class BroadcastScreen extends StatefulWidget {
  final int accountId;
  final String title;
  const BroadcastScreen({super.key, required this.accountId, required this.title});
  @override
  State<BroadcastScreen> createState() => _BroadcastScreenState();
}

class _BroadcastScreenState extends State<BroadcastScreen> {
  final _targets = TextEditingController();
  final _text = TextEditingController();
  final _paceMin = TextEditingController(text: '45');
  final _paceMax = TextEditingController(text: '90');
  final _cap = TextEditingController(text: '15');
  bool _dry = false;
  bool _busy = false;
  bool _formOpen = true;

  List<Broadcast> _list = [];
  int _lastTick = -1;

  @override
  void initState() {
    super.initState();
    app.addListener(_onApp);
    _reload();
  }

  @override
  void dispose() {
    app.removeListener(_onApp);
    _targets.dispose();
    _text.dispose();
    _paceMin.dispose();
    _paceMax.dispose();
    _cap.dispose();
    super.dispose();
  }

  void _onApp() {
    if (app.broadcastTick != _lastTick) _reload();
  }

  Future<void> _reload() async {
    _lastTick = app.broadcastTick;
    try {
      final r = await app.broadcastsFor(widget.accountId);
      if (mounted) setState(() => _list = r);
    } catch (_) {/* покажется при следующем событии */}
  }

  Future<void> _start() async {
    final targets = _targets.text
        .replaceAll(',', '\n')
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    final texts = _text.text
        .split('===')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (texts.isEmpty) {
      toast(context, 'Нет текста рассылки');
      return;
    }
    if (targets.isEmpty) {
      toast(context, 'Нет получателей');
      return;
    }
    final n = int.tryParse(_cap.text) ?? 15;
    if (!_dry && targets.length > 5) {
      final ok = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
                backgroundColor: cPanel,
                title: const Text('Запустить рассылку?'),
                content: Text('Получателей: ${targets.length}. Темп ${_paceMin.text}-${_paceMax.text} сек, '
                    'лимит $n в сутки на аккаунт. Писать живым людям?'),
                actions: [
                  TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('Отмена')),
                  TextButton(onPressed: () => Navigator.pop(c, true), child: const Text('Запустить')),
                ],
              ));
      if (ok != true) return;
    }
    setState(() => _busy = true);
    try {
      await app.createBroadcast(widget.accountId,
          texts: texts,
          targets: targets,
          paceMin: int.tryParse(_paceMin.text) ?? 45,
          paceMax: int.tryParse(_paceMax.text) ?? 90,
          dailyCap: n,
          dryRun: _dry);
      _targets.clear();
      _text.clear();
      setState(() => _formOpen = false);
      await _reload();
    } catch (e) {
      if (mounted) toast(context, e);
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('Рассылка: ${widget.title}', overflow: TextOverflow.ellipsis),
        actions: [
          IconButton(
              tooltip: _formOpen ? 'Свернуть форму' : 'Новая рассылка',
              icon: Icon(_formOpen ? Icons.expand_less : Icons.add),
              onPressed: () => setState(() => _formOpen = !_formOpen)),
        ],
      ),
      body: Column(children: [
        if (_formOpen) _form(),
        const Divider(height: 1),
        Expanded(
          child: _list.isEmpty
              ? const Center(child: Text('Рассылок ещё не было', style: TextStyle(color: cDim)))
              : ListView(padding: const EdgeInsets.all(12), children: [for (final b in _list) _card(b)]),
        ),
      ]),
    );
  }

  InputDecoration _deco(String hint) => InputDecoration(
      hintText: hint,
      filled: true,
      fillColor: cBg,
      isDense: true,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none));

  Widget _num(TextEditingController c, String label) => SizedBox(
        width: 92,
        child: TextField(
            controller: c,
            keyboardType: TextInputType.number,
            decoration: _deco(label).copyWith(labelText: label, hintText: null)),
      );

  Widget _form() => SingleChildScrollView(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          TextField(controller: _targets, minLines: 2, maxLines: 5, decoration: _deco('Получатели: @имя, +телефон или id, по одному в строке')),
          const SizedBox(height: 10),
          TextField(controller: _text, minLines: 3, maxLines: 8, decoration: _deco('Текст. Несколько вариантов раздели строкой === (чередуются)')),
          const SizedBox(height: 10),
          Wrap(spacing: 10, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, children: [
            _num(_paceMin, 'Пауза от, с'),
            _num(_paceMax, 'до, с'),
            _num(_cap, 'Лимит/сутки'),
            Row(mainAxisSize: MainAxisSize.min, children: [
              Switch(value: _dry, onChanged: (v) => setState(() => _dry = v)),
              const Text('Проверка (не слать)'),
            ]),
          ]),
          const SizedBox(height: 10),
          Align(
            alignment: Alignment.centerRight,
            child: FilledButton.icon(
                onPressed: _busy ? null : _start,
                icon: const Icon(Icons.send, size: 18),
                label: Text(_dry ? 'Проверить' : 'Запустить')),
          ),
          const Text('Холодные ЛС: не больше ~15 в сутки на аккаунт, с паузами. Аккаунт в это время остаётся в мессенджере, ответы видно сразу.',
              style: TextStyle(color: cDim, fontSize: 12)),
        ]),
      );

  static const _chip = {
    'running': cAccent,
    'paused': Color(0xFFD9A441),
    'done': Color(0xFF4FAE4E),
    'stopped': Color(0xFF7F91A4),
  };

  Widget _card(Broadcast b) {
    final frac = b.total == 0 ? 0.0 : b.done / b.total;
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: cPanel, borderRadius: BorderRadius.circular(10)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(color: _chip[b.status] ?? cDim, borderRadius: BorderRadius.circular(8)),
            child: Text((broadcastStatusRu[b.status] ?? b.status) + (b.dryRun ? ' · проверка' : ''),
                style: const TextStyle(fontSize: 12)),
          ),
          const Spacer(),
          Text('#${b.id}', style: const TextStyle(color: cDim, fontSize: 12)),
        ]),
        const SizedBox(height: 8),
        if (b.texts.isNotEmpty)
          Text(b.texts.first, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
        const SizedBox(height: 8),
        LinearProgressIndicator(value: frac, minHeight: 4, backgroundColor: cBg),
        const SizedBox(height: 6),
        Row(children: [
          Text('отправлено ${b.sent}${b.failed > 0 ? ', ошибок ${b.failed}' : ''} из ${b.total}',
              style: const TextStyle(color: cDim, fontSize: 12)),
          const Spacer(),
          if (b.status == 'paused')
            TextButton(onPressed: () => _act(() => app.resumeBroadcast(b.id)), child: const Text('Продолжить')),
          if (b.status == 'running' || b.status == 'paused')
            TextButton(
                onPressed: () => _act(() => app.stopBroadcast(b.id)),
                style: TextButton.styleFrom(foregroundColor: const Color(0xFFE0574F)),
                child: const Text('Стоп')),
        ]),
        if (b.detail.isNotEmpty) Text(b.detail, style: const TextStyle(color: Color(0xFFD9A441), fontSize: 12)),
      ]),
    );
  }

  Future<void> _act(Future<void> Function() f) async {
    try {
      await f();
      await _reload();
    } catch (e) {
      if (mounted) toast(context, e);
    }
  }
}
