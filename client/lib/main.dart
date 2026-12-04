import 'dart:io';

import 'package:flutter/material.dart';
import 'package:media_kit/media_kit.dart';

import 'apple_emoji.dart';
import 'autostart.dart';
import 'broadcast_screen.dart';
import 'chat.dart';
import 'notify.dart';
import 'panes.dart';
import 'state.dart';

const cBg = Color(0xFF0E1621);
const cPanel = Color(0xFF17212B);
const cLine = Color(0xFF101921);
const cAccent = Color(0xFF5288C1);
const cDim = Color(0xFF7F91A4);
const cOut = Color(0xFF2B5278);
const cIn = Color(0xFF182533);
const cBadge = Color(0xFFE0574F); // красный бейдж непрочитанных

final app = AppState();

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MediaKit.ensureInitialized();
  await Notifier.init();
  Autostart.init(); // десктоп: автозапуск при входе в систему (разово при первом старте)
  AppleEmojiStore.instance.ensureLoaded(); // Apple-эмодзи: грузим спрайт в фоне
  final restored = await app.restore();
  runApp(HubApp(restored: restored));
}

class HubApp extends StatefulWidget {
  final bool restored;
  const HubApp({super.key, required this.restored});
  @override
  State<HubApp> createState() => _HubAppState();
}

class _HubAppState extends State<HubApp> with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) => app.appFocused = s == AppLifecycleState.resumed;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'TG Hub',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: cBg,
        colorScheme: const ColorScheme.dark(primary: cAccent, surface: cPanel),
        dividerColor: cLine,
        dividerTheme: const DividerThemeData(color: cLine, thickness: 1),
        appBarTheme: const AppBarTheme(backgroundColor: cPanel, elevation: 0, scrolledUnderElevation: 0),
        inputDecorationTheme: const InputDecorationTheme(border: InputBorder.none),
      ),
      home: ListenableBuilder(
          listenable: app, builder: (_, __) => app.api == null ? const LoginScreen() : const HomeScreen()),
    );
  }
}

class LoginScreen extends StatefulWidget {
  const LoginScreen({super.key});
  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _base = TextEditingController(), _token = TextEditingController();
  String _err = '';
  bool _busy = false;

  Future<void> _go() async {
    setState(() {
      _busy = true;
      _err = '';
    });
    try {
      await app.login(_base.text, _token.text);
    } catch (e) {
      if (mounted) setState(() => _err = '$e');
    }
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    InputDecoration deco(String hint) => InputDecoration(
        hintText: hint,
        filled: true,
        fillColor: cPanel,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none));
    return Scaffold(
      body: Center(
        child: SizedBox(
          width: 340,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            const Text('TG Hub', style: TextStyle(fontSize: 24, fontWeight: FontWeight.w600)),
            const SizedBox(height: 20),
            TextField(controller: _base, decoration: deco('Адрес ядра'), autocorrect: false),
            const SizedBox(height: 12),
            TextField(controller: _token, decoration: deco('Ключ доступа'), obscureText: true, onSubmitted: (_) => _go()),
            const SizedBox(height: 16),
            FilledButton(onPressed: _busy ? null : _go, child: Text(_busy ? 'Вход' : 'Войти')),
            const SizedBox(height: 12),
            Text(_err, style: const TextStyle(color: Colors.redAccent)),
          ]),
        ),
      ),
    );
  }
}

/// Широкое окно: три колонки. Узкое (телефон): один экран за раз с кнопкой назад.
class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _showChats = false; // для узкого экрана: открыт ли список диалогов

  @override
  void initState() {
    super.initState();
    // Тестовый хук для снимков: сразу открыть экран рассылки первого аккаунта.
    if (Platform.environment['TG_HUB_AUTO_BROADCAST'] == '1') {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final a = app.account(app.accountId);
        if (a != null && mounted) {
          Navigator.of(context).push(MaterialPageRoute(
              builder: (_) => BroadcastScreen(accountId: a.id, title: a.title)));
        }
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    // Экран перерисовывается на каждое изменение состояния приложения.
    return ListenableBuilder(listenable: app, builder: (context, _) => _layout(context));
  }

  Widget _layout(BuildContext context) {
    return LayoutBuilder(builder: (context, box) {
      final wide = box.maxWidth >= 900;
      final accounts = AccountsPane(onOpen: () => setState(() => _showChats = true));
      final chats = ChatsPane(onBack: wide ? null : () => setState(() => _showChats = false));
      final chat = ChatPane(onBack: wide ? null : app.closeChat);
      if (wide) {
        return Scaffold(
          body: Row(children: [
            SizedBox(width: 280, child: accounts),
            const VerticalDivider(width: 1),
            SizedBox(width: 340, child: chats),
            const VerticalDivider(width: 1),
            Expanded(child: chat),
          ]),
        );
      }
      final Widget page = app.chat != null ? chat : (_showChats ? chats : accounts);
      return PopScope(
        canPop: app.chat == null && !_showChats,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          if (app.chat != null) {
            app.closeChat();
          } else {
            setState(() => _showChats = false);
          }
        },
        child: Scaffold(body: SafeArea(child: page)),
      );
    });
  }
}
