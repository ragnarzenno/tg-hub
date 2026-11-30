class Account {
  final int id;
  final String phone, label, project, state, error, username, name;
  final bool enabled;
  Account.fromJson(Map<String, dynamic> j)
      : id = j['id'],
        phone = j['phone'] ?? '',
        label = j['label'] ?? '',
        project = j['project'] ?? '',
        state = j['state'] ?? 'off',
        error = j['error'] ?? '',
        username = j['username'] ?? '',
        name = j['name'] ?? '',
        enabled = (j['enabled'] ?? 0) == 1;
  String get title => label.isNotEmpty ? label : (name.isNotEmpty ? name : '+$phone');
}

const stateRu = {
  'off': 'выключен',
  'connecting': 'подключается',
  'online': 'в сети',
  'error': 'нет связи',
  'dead': 'сессия мертва',
};

class ChatRef {
  final int accountId;
  final Object peer; // числовой id диалога или @username
  final String title, kind, tag, sub;
  final double date;
  final int unread;
  final bool lastOut;
  ChatRef(this.accountId, this.peer, this.title,
      {this.kind = '', this.tag = '', this.sub = '', this.date = 0, this.unread = 0, this.lastOut = false});
  String get key => '$accountId:$peer';
}

const mediaRu = {
  'photo': 'Фото',
  'voice': 'Голосовое',
  'round': 'Кружок',
  'video': 'Видео',
  'sticker': 'Стикер',
  'audio': 'Аудио',
  'file': 'Файл',
};

class Reaction {
  final String emoji;
  final int count;
  final bool mine;
  Reaction(this.emoji, this.count, this.mine);
}

class Broadcast {
  final int id, accountId, sent, failed, total, dailyCap, paceMin, paceMax;
  final String status, detail;
  final bool dryRun;
  final List<String> texts;
  Broadcast.fromJson(Map<String, dynamic> j)
      : id = j['id'],
        accountId = j['account_id'],
        status = j['status'] ?? '',
        detail = j['detail'] ?? '',
        dryRun = (j['dry_run'] ?? 0) == 1,
        dailyCap = j['daily_cap'] ?? 0,
        paceMin = j['pace_min'] ?? 0,
        paceMax = j['pace_max'] ?? 0,
        texts = [for (final t in (j['texts'] as List? ?? [])) '$t'],
        sent = (j['counts']?['sent'] ?? 0),
        failed = (j['counts']?['failed'] ?? 0),
        total = (j['counts']?['total'] ?? 0);
  int get done => sent + failed;
}

const broadcastStatusRu = {
  'running': 'идёт',
  'paused': 'пауза',
  'done': 'готово',
  'stopped': 'остановлена',
};

class Msg {
  final int id;
  final double date;
  final bool out, service, edited;
  final String sender, text, media, fileName, mime;
  final int fileSize, duration, width, height;
  final int? replyTo;
  final List<Reaction> reactions;
  Msg.fromJson(Map<String, dynamic> j)
      : id = j['id'],
        date = (j['date'] ?? 0).toDouble(),
        out = j['out'] ?? false,
        service = j['service'] ?? false,
        edited = j['edited'] ?? false,
        sender = j['sender'] ?? '',
        text = j['text'] ?? '',
        media = j['media'] ?? '',
        fileName = j['file_name'] ?? '',
        mime = j['mime'] ?? '',
        fileSize = j['file_size'] ?? 0,
        duration = ((j['duration'] ?? 0) as num).round(),
        width = j['width'] ?? 0,
        height = j['height'] ?? 0,
        replyTo = j['reply_to'],
        reactions = [
          for (final r in (j['reactions'] as List? ?? []))
            Reaction(r['emoji'], r['count'] ?? 0, r['mine'] ?? false)
        ];
  String get preview => text.isNotEmpty ? text : (mediaRu[media] ?? media);
}
