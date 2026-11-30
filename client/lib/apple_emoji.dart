import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Apple-эмодзи (как в Telegram): один webp-спрайт + карта позиций.
/// Рисуем нужную ячейку спрайта, поэтому выглядят одинаково на всех платформах.

class EmojiItem {
  final String e; // сам символ эмодзи
  final int x, y, c; // колонка, строка в спрайте; индекс категории
  final String n; // короткие имена для поиска
  const EmojiItem(this.e, this.x, this.y, this.c, this.n);
}

class EmojiGrid {
  final int cols, rows, pad, inner;
  final double pitch;
  final List<String> cats;
  const EmojiGrid(this.cols, this.rows, this.pitch, this.pad, this.inner, this.cats);
}

class AppleEmojiStore {
  AppleEmojiStore._();
  static final AppleEmojiStore instance = AppleEmojiStore._();

  final ValueNotifier<bool> ready = ValueNotifier<bool>(false);
  ui.Image? sheet;
  EmojiGrid grid = const EmojiGrid(1, 1, 66, 1, 64, []);
  List<EmojiItem> items = [];
  final Map<String, List<int>> _cell = {};
  bool _loading = false;

  Future<void> ensureLoaded() async {
    if (ready.value || _loading) return;
    _loading = true;
    try {
      final js = jsonDecode(await rootBundle.loadString('assets/emoji/emoji_map.json')) as Map<String, dynamic>;
      final g = js['grid'] as Map<String, dynamic>;
      grid = EmojiGrid(g['cols'], g['rows'], (g['pitch'] as num).toDouble(), g['pad'], g['inner'],
          List<String>.from(g['cats']));
      items = [
        for (final it in js['items'] as List) EmojiItem(it['e'], it['x'], it['y'], it['c'], (it['n'] ?? '') as String)
      ];
      for (final it in items) {
        _cell[it.e] = [it.x, it.y];
      }
      final data = await rootBundle.load('assets/emoji/emoji_sheet.webp');
      final codec = await ui.instantiateImageCodec(data.buffer.asUint8List());
      sheet = (await codec.getNextFrame()).image;
      ready.value = true;
    } catch (_) {
      // останемся с текстовым фолбэком (системные эмодзи)
    } finally {
      _loading = false;
    }
  }

  /// Позиция ячейки [col,row] для символа, или null если такого нет в наборе.
  List<int>? cell(String e) {
    var c = _cell[e];
    if (c != null) return c;
    const vs = '️';
    if (e.endsWith(vs)) {
      c = _cell[e.substring(0, e.length - 1)];
    } else {
      c = _cell[e + vs];
    }
    return c;
  }

  bool isEmoji(String grapheme) => cell(grapheme) != null;
}

class _EmojiPainter extends CustomPainter {
  final ui.Image sheet;
  final double sx, sy, sw;
  _EmojiPainter(this.sheet, this.sx, this.sy, this.sw);
  @override
  void paint(Canvas c, Size size) {
    final src = Rect.fromLTWH(sx, sy, sw, sw);
    final dst = Rect.fromLTWH(0, 0, size.width, size.height);
    c.drawImageRect(sheet, src, dst, Paint()..filterQuality = FilterQuality.medium..isAntiAlias = true);
  }

  @override
  bool shouldRepaint(_EmojiPainter o) => o.sheet != sheet || o.sx != sx || o.sy != sy || o.sw != sw;
}

/// Один Apple-эмодзи заданного размера. Пока спрайт не загружен — системный символ.
class AppleEmoji extends StatelessWidget {
  final String emoji;
  final double size;
  const AppleEmoji(this.emoji, {super.key, this.size = 22});

  @override
  Widget build(BuildContext context) {
    final store = AppleEmojiStore.instance;
    return ValueListenableBuilder<bool>(
      valueListenable: store.ready,
      builder: (_, ready, __) {
        final cell = ready ? store.cell(emoji) : null;
        if (cell == null || store.sheet == null) {
          return Text(emoji, style: TextStyle(fontSize: size * 0.92));
        }
        final g = store.grid;
        final sx = cell[0] * g.pitch + g.pad;
        final sy = cell[1] * g.pitch + g.pad;
        return SizedBox(
          width: size,
          height: size,
          child: CustomPaint(painter: _EmojiPainter(store.sheet!, sx, sy, g.inner.toDouble())),
        );
      },
    );
  }
}

/// Текст с Apple-эмодзи внутри: обычные символы остаются текстом, эмодзи рисуются спрайтом.
List<InlineSpan> appleEmojiSpans(String text, {double size = 20, TextStyle? style}) {
  final store = AppleEmojiStore.instance;
  final spans = <InlineSpan>[];
  final buf = StringBuffer();
  void flush() {
    if (buf.isNotEmpty) {
      spans.add(TextSpan(text: buf.toString(), style: style));
      buf.clear();
    }
  }

  for (final ch in text.characters) {
    if (store.isEmoji(ch)) {
      flush();
      spans.add(WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: Padding(padding: const EdgeInsets.symmetric(horizontal: 0.5), child: AppleEmoji(ch, size: size)),
      ));
    } else {
      buf.write(ch);
    }
  }
  flush();
  return spans;
}

/// Текстовый виджет с Apple-эмодзи, перерисовывается когда спрайт догрузился.
class AppleText extends StatelessWidget {
  final String text;
  final TextStyle? style;
  final double emojiSize;
  final int? maxLines;
  final TextOverflow? overflow;
  const AppleText(this.text, {super.key, this.style, this.emojiSize = 20, this.maxLines, this.overflow});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: AppleEmojiStore.instance.ready,
      builder: (_, __, ___) => Text.rich(
        TextSpan(children: appleEmojiSpans(text, size: emojiSize, style: style)),
        style: style,
        maxLines: maxLines,
        overflow: overflow,
      ),
    );
  }
}

/// Панель выбора Apple-эмодзи: недавние, категории, поиск.
class AppleEmojiPicker extends StatefulWidget {
  final void Function(String emoji) onPick;
  final Color background;
  final Color panel;
  final Color accent;
  final Color dim;
  const AppleEmojiPicker({
    super.key,
    required this.onPick,
    required this.background,
    required this.panel,
    required this.accent,
    required this.dim,
  });

  @override
  State<AppleEmojiPicker> createState() => _AppleEmojiPickerState();
}

class _AppleEmojiPickerState extends State<AppleEmojiPicker> {
  final _store = AppleEmojiStore.instance;
  final _search = TextEditingController();
  int _cat = 0; // 0 = недавние, далее категории +1
  List<String> _recents = [];
  String _query = '';

  static const _catIcons = [
    Icons.access_time, // недавние
    Icons.emoji_emotions_outlined,
    Icons.emoji_people_outlined,
    Icons.pets_outlined,
    Icons.restaurant_outlined,
    Icons.sports_basketball_outlined,
    Icons.directions_car_outlined,
    Icons.lightbulb_outline,
    Icons.emoji_symbols_outlined,
    Icons.flag_outlined,
  ];

  @override
  void initState() {
    super.initState();
    _store.ensureLoaded().then((_) {
      if (mounted) setState(() {});
    });
    _loadRecents();
  }

  Future<void> _loadRecents() async {
    final p = await SharedPreferences.getInstance();
    if (mounted) setState(() => _recents = p.getStringList('emoji_recents') ?? []);
  }

  Future<void> _pick(String e) async {
    widget.onPick(e);
    final p = await SharedPreferences.getInstance();
    final r = [e, ..._recents.where((x) => x != e)].take(32).toList();
    await p.setStringList('emoji_recents', r);
    if (mounted) setState(() => _recents = r);
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  List<String> get _visible {
    if (_query.isNotEmpty) {
      final q = _query.toLowerCase();
      return [for (final it in _store.items) if (it.n.contains(q)) it.e];
    }
    if (_cat == 0) return _recents;
    return [for (final it in _store.items) if (it.c == _cat - 1) it.e];
  }

  @override
  Widget build(BuildContext context) {
    final emojis = _visible;
    return Container(
      color: widget.panel,
      child: Column(children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 8, 8, 4),
          child: TextField(
            controller: _search,
            onChanged: (v) => setState(() => _query = v.trim()),
            style: const TextStyle(fontSize: 14),
            decoration: InputDecoration(
              isDense: true,
              hintText: 'Поиск эмодзи',
              prefixIcon: Icon(Icons.search, size: 18, color: widget.dim),
              filled: true,
              fillColor: widget.background,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
            ),
          ),
        ),
        Expanded(
          child: emojis.isEmpty
              ? Center(
                  child: Text(_cat == 0 && _query.isEmpty ? 'Недавних пока нет' : 'Ничего не найдено',
                      style: TextStyle(color: widget.dim, fontSize: 13)))
              : GridView.builder(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  gridDelegate:
                      const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: 44, mainAxisExtent: 44),
                  itemCount: emojis.length,
                  itemBuilder: (_, i) => InkWell(
                    borderRadius: BorderRadius.circular(8),
                    onTap: () => _pick(emojis[i]),
                    child: Padding(padding: const EdgeInsets.all(5), child: AppleEmoji(emojis[i], size: 30)),
                  ),
                ),
        ),
        if (_query.isEmpty)
          Container(
            height: 44,
            color: widget.background,
            child: Row(
              children: [
                for (var i = 0; i < _catIcons.length; i++)
                  Expanded(
                    child: IconButton(
                      padding: EdgeInsets.zero,
                      icon: Icon(_catIcons[i], size: 20, color: _cat == i ? widget.accent : widget.dim),
                      onPressed: () => setState(() => _cat = i),
                    ),
                  ),
              ],
            ),
          ),
      ]),
    );
  }
}
