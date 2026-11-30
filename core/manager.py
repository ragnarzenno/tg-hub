"""Менеджер соединений: один аккаунт = один клиент = один прокси. Держатель сессий только он."""
import asyncio
import logging
import os
import random
import re
import time
from urllib.parse import unquote, urlsplit

from telethon import TelegramClient, errors, events, utils
from telethon.sessions import StringSession
from telethon.tl import functions, types

log = logging.getLogger("hub.manager")

# Ошибки, после которых сессию повторно не открываем: ключ мёртв или аккаунт закрыт.
FATAL = (errors.AuthKeyDuplicatedError, errors.AuthKeyUnregisteredError, errors.AuthKeyInvalidError,
         errors.SessionRevokedError, errors.SessionExpiredError, errors.UserDeactivatedError,
         errors.UserDeactivatedBanError, errors.PhoneNumberBannedError)

HOLD_TTL = 300        # на сколько хаб занимает номер в реестре; продлевается раз в минуту, пока соединение живо
CONNECT_GAP = 5       # пауза между подключениями аккаунтов, секунд
RETRY_START = 30      # первая пауза перед повтором после сетевой ошибки
RETRY_MAX = 900


def parse_proxy(url):
    """socks5://user:pass@host:port | http://user:pass@host:port -> словарь для Telethon."""
    u = urlsplit(url)
    if u.scheme not in ("socks5", "socks4", "http") or not u.hostname or not u.port:
        raise ValueError("прокси должен быть вида socks5://логин:пароль@хост:порт или http://...")
    return {"proxy_type": u.scheme, "addr": u.hostname, "port": u.port, "rdns": True,
            "username": unquote(u.username) if u.username else None,
            "password": unquote(u.password) if u.password else None}


def media_kind(msg):
    if msg.photo:
        return "photo"
    if msg.voice:
        return "voice"
    if msg.video_note:
        return "round"
    if msg.video:
        return "video"
    if msg.sticker:
        return "sticker"
    if msg.audio:
        return "audio"
    if msg.document:
        return "file"
    if msg.media and not isinstance(msg.media, types.MessageMediaWebPage):
        return type(msg.media).__name__.replace("MessageMedia", "").lower()
    return ""


def peer_kind(entity):
    if isinstance(entity, types.User):
        return "bot" if entity.bot else "user"
    if isinstance(entity, types.Channel):
        return "group" if entity.megagroup else "channel"
    return "group"


class Manager:
    def __init__(self, registry, media_dir, on_event=None):
        self.reg = registry
        self.media_dir = media_dir
        self.on_event = on_event or (lambda ev: None)
        self.clients = {}       # account_id -> TelegramClient
        self.tasks = {}         # account_id -> задача-сторож
        self.gate = asyncio.Lock()
        self.last_connect = 0.0

    # ---------- состояние
    def _state(self, acc_id, state, error=""):
        self.reg.update(acc_id, state=state, error=error)
        self.reg.log(acc_id, "state", "%s %s" % (state, error))
        self.on_event({"type": "account", "id": acc_id, "state": state, "error": error})

    def _build(self, acc):
        import json
        dev = json.loads(acc["device"])
        cl = TelegramClient(
            StringSession(acc["session"]), acc["api_id"], acc["api_hash"],
            proxy=parse_proxy(acc["proxy"]),
            device_model=dev["device_model"], system_version=dev["system_version"],
            app_version=dev["app_version"], lang_code=dev["lang_code"],
            system_lang_code=dev["system_lang_code"],
            connection_retries=3, retry_delay=5, auto_reconnect=True)
        # Сессии, созданные как Telegram Desktop, несут lang_pack: открываем их с тем же значением.
        if dev.get("lang_pack"):
            cl._init_request.lang_pack = dev["lang_pack"]
        return cl

    # ---------- запуск и остановка
    async def start_enabled(self):
        for acc in self.reg.accounts():
            if acc["enabled"] and acc["state"] != "dead":
                self.load(acc["id"], persist=False)
        self.beat_task = asyncio.create_task(self._hold_beat())

    async def _hold_beat(self):
        """Пока соединение живо, продлеваем занятие номера в реестре."""
        while True:
            await asyncio.sleep(60)
            for acc_id, cl in list(self.clients.items()):
                try:
                    if cl.is_connected():
                        acc = self.reg.account(acc_id)
                        ok_, who = self.reg.hold_claim(acc["phone"], "hub", HOLD_TTL)
                        if not ok_:
                            log.warning("acc %s: номер перехватил %s", acc_id, who)
                except Exception as e:
                    log.warning("acc %s продление занятия: %r", acc_id, e)

    def _release(self, acc_id):
        acc = self.reg.account(acc_id)
        if acc:
            self.reg.hold_release(acc["phone"], "hub")

    def load(self, acc_id, persist=True):
        """Подгрузить аккаунт: включить и держать соединение."""
        acc = self.reg.account(acc_id)
        if not acc:
            raise KeyError("нет такого аккаунта")
        if not acc["proxy"]:
            raise ValueError("у аккаунта нет прокси, без прокси не подключаем")
        parse_proxy(acc["proxy"])
        if persist:
            self.reg.update(acc_id, enabled=1)
        if acc_id in self.tasks and not self.tasks[acc_id].done():
            return
        self.tasks[acc_id] = asyncio.create_task(self._keeper(acc_id))

    async def unload(self, acc_id, persist=True):
        """Убрать аккаунт из работы: соединение закрыть, запись в реестре оставить."""
        t = self.tasks.pop(acc_id, None)
        if t:
            t.cancel()
            try:
                await t
            except (asyncio.CancelledError, Exception):
                pass
        await self._close(acc_id)
        self._release(acc_id)
        if persist:
            self.reg.update(acc_id, enabled=0)
        if self.reg.account(acc_id):
            self._state(acc_id, "off")

    async def _close(self, acc_id):
        cl = self.clients.pop(acc_id, None)
        if cl:
            try:
                # Сохраняем свежую строку сессии: после смены DC она меняется.
                self.reg.update(acc_id, session=cl.session.save())
                await cl.disconnect()
            except Exception as e:
                log.warning("acc %s disconnect: %r", acc_id, e)

    async def stop(self):
        if getattr(self, "beat_task", None):
            self.beat_task.cancel()
        for acc_id in list(self.tasks):
            await self.unload(acc_id, persist=False)

    async def _keeper(self, acc_id):
        delay = RETRY_START
        while True:
            try:
                await self._connect(acc_id)
                delay = RETRY_START
                await self.clients[acc_id].disconnected
                self._state(acc_id, "error", "соединение потеряно")
            except asyncio.CancelledError:
                raise
            except FATAL as e:
                await self._close(acc_id)
                self._release(acc_id)
                self._state(acc_id, "dead", type(e).__name__)
                return
            except _NotAuthorized:
                await self._close(acc_id)
                self._release(acc_id)
                self._state(acc_id, "dead", "сессия не авторизована")
                return
            except Exception as e:
                log.warning("acc %s: %r", acc_id, e)
                self._state(acc_id, "error", "%s: %s" % (type(e).__name__, e))
            await self._close(acc_id)
            await asyncio.sleep(delay)
            delay = min(delay * 2, RETRY_MAX)

    async def _connect(self, acc_id):
        async with self.gate:   # подключаемся по одному, с паузой
            wait = CONNECT_GAP - (time.time() - self.last_connect)
            if wait > 0:
                await asyncio.sleep(wait)
            acc = self.reg.account(acc_id)
            ok_, who = self.reg.hold_claim(acc["phone"], "hub", HOLD_TTL)
            if not ok_:   # ключ уже держит другая программа: второе подключение убьёт сессию
                raise RuntimeError("номер занят другой программой: %s" % who)
            self._state(acc_id, "connecting")
            cl = self._build(acc)
            self.clients[acc_id] = cl
            try:
                await asyncio.wait_for(cl.connect(), 60)
                if not await cl.is_user_authorized():
                    raise _NotAuthorized()
                me = await cl.get_me()
            finally:
                self.last_connect = time.time()
            self.reg.update(acc_id, tg_id=me.id, username=me.username or "",
                            name=utils.get_display_name(me), session=cl.session.save())
            cl.add_event_handler(lambda ev, a=acc_id: self._on_message(a, ev), events.NewMessage())
            cl.add_event_handler(lambda ev, a=acc_id: self._on_edit(a, ev), events.MessageEdited())
            cl.add_event_handler(lambda ev, a=acc_id: self._on_delete(a, ev), events.MessageDeleted())
            cl.add_event_handler(lambda ev, a=acc_id: self._on_read(a, ev), events.MessageRead(inbox=False))
            self._state(acc_id, "online")

    # ---------- входящие
    async def _on_message(self, acc_id, ev):
        try:
            msg = ev.message
            chat = await ev.get_chat()
            kind = peer_kind(chat) if chat else ""
            # В общий ящик и в уведомления идут личные входящие и упоминания в группах, боты нет.
            notify = not msg.out and (ev.is_private or msg.mentioned) and kind != "bot"
            self.on_event({
                "type": "message", "account_id": acc_id, "chat_id": ev.chat_id,
                "chat_title": utils.get_display_name(chat) if chat else "", "chat_kind": kind,
                "chat_username": (getattr(chat, "username", None) or "") if chat else "",
                "notify": bool(notify), "message": await self._msg(msg),
            })
            if not notify:
                return
            sender = await ev.get_sender()
            row_id = self.reg.inbox_add(
                account_id=acc_id, chat_id=ev.chat_id,
                chat_title=utils.get_display_name(chat) if chat else "", chat_kind=kind,
                msg_id=msg.id, sender=utils.get_display_name(sender) if sender else "",
                date=msg.date.timestamp(), text=msg.message or "", media=media_kind(msg),
                mention=1 if msg.mentioned else 0)
            if row_id:
                self.on_event({"type": "inbox", "id": row_id, "account_id": acc_id, "chat_id": ev.chat_id})
        except Exception as e:
            log.warning("acc %s on_message: %r", acc_id, e)

    async def _on_edit(self, acc_id, ev):
        try:
            self.on_event({"type": "edit", "account_id": acc_id, "chat_id": ev.chat_id,
                           "message": await self._msg(ev.message)})
        except Exception as e:
            log.warning("acc %s on_edit: %r", acc_id, e)

    async def _on_delete(self, acc_id, ev):
        # В личных чатах Telegram не сообщает, из какого чата удалено: chat_id тогда None.
        self.on_event({"type": "delete", "account_id": acc_id, "chat_id": ev.chat_id, "ids": list(ev.deleted_ids)})

    async def _on_read(self, acc_id, ev):
        """Собеседник прочитал наши сообщения в личке (нужно рассылке визы: «прочитано» в CRM)."""
        try:
            if ev.is_private and getattr(ev, "max_id", 0):
                self.on_event({"type": "read", "account_id": acc_id, "chat_id": ev.chat_id, "max_id": ev.max_id})
        except Exception as e:
            log.warning("acc %s on_read: %r", acc_id, e)

    # ---------- работа с чатами
    def client(self, acc_id):
        cl = self.clients.get(acc_id)
        if not cl or not cl.is_connected():
            raise RuntimeError("аккаунт не подключён")
        return cl

    async def entity(self, acc_id, peer):
        """peer: числовой id диалога либо @username. Кэш сущностей живёт в памяти клиента."""
        cl = self.client(acc_id)
        ref = int(peer) if str(peer).lstrip("-").isdigit() else peer
        try:
            return await cl.get_input_entity(ref)
        except ValueError:
            await cl.get_dialogs(limit=None)   # наполняем кэш и пробуем ещё раз
            return await cl.get_input_entity(ref)

    async def dialogs(self, acc_id, limit=60):
        cl = self.client(acc_id)
        out = []
        async for d in cl.iter_dialogs(limit=limit):
            m = d.message
            out.append({
                "id": d.id, "title": d.name, "kind": peer_kind(d.entity),
                "username": getattr(d.entity, "username", None) or "",
                "unread": d.unread_count, "mentions": d.unread_mentions_count, "pinned": bool(d.pinned),
                "date": m.date.timestamp() if m and m.date else 0,
                "last": (m.message or media_kind(m)) if m else "",
                "last_out": bool(m.out) if m else False,
            })
        return out

    async def _msg(self, m):
        sender = ""
        if not m.out:
            try:
                s = await m.get_sender()
                sender = utils.get_display_name(s) if s else ""
            except Exception:
                sender = ""
        f = m.file if m.media else None
        reactions = []
        if getattr(m, "reactions", None) and m.reactions.results:
            for r in m.reactions.results:
                emo = getattr(r.reaction, "emoticon", None)
                if emo:
                    reactions.append({"emoji": emo, "count": r.count, "mine": r.chosen_order is not None})
        return {"id": m.id, "date": m.date.timestamp() if m.date else 0, "out": bool(m.out),
                "sender": sender, "text": m.message or "", "media": media_kind(m),
                "file_name": (f.name or "") if f else "", "file_size": (f.size or 0) if f else 0,
                "mime": (f.mime_type or "") if f else "", "duration": (f.duration or 0) if f else 0,
                "width": (f.width or 0) if f else 0, "height": (f.height or 0) if f else 0,
                "reply_to": m.reply_to_msg_id, "edited": bool(getattr(m, "edit_date", None)),
                "reactions": reactions, "service": isinstance(m, types.MessageService)}

    async def messages(self, acc_id, peer, limit=50, before=0):
        cl = self.client(acc_id)
        ent = await self.entity(acc_id, peer)
        out = [await self._msg(m) async for m in cl.iter_messages(ent, limit=limit, offset_id=before)]
        out.reverse()
        return out

    async def send(self, acc_id, peer, text="", file=None, voice=False, reply_to=None):
        cl = self.client(acc_id)
        ent = await self.entity(acc_id, peer)
        if file and voice and not file.lower().endswith((".ogg", ".oga")):
            # Telegram показывает голосовым только OGG Opus: приводим запись к нему.
            ogg = file + ".ogg"
            p = await asyncio.create_subprocess_exec(
                "ffmpeg", "-loglevel", "error", "-y", "-i", file, "-vn", "-ac", "1", "-c:a", "libopus", "-b:a", "32k", ogg,
                stderr=asyncio.subprocess.PIPE)
            _, e = await p.communicate()
            if p.returncode:
                raise RuntimeError("не удалось подготовить голосовое: %s" % e.decode(errors="replace")[-200:])
            try:
                m = await cl.send_file(ent, ogg, caption=text or None, voice_note=True, reply_to=reply_to)
            finally:
                os.remove(ogg)
            return await self._msg(m)
        if file:
            m = await cl.send_file(ent, file, caption=text or None, voice_note=voice, reply_to=reply_to)
        else:
            m = await cl.send_message(ent, text, reply_to=reply_to)
        return await self._msg(m)

    async def edit(self, acc_id, peer, msg_id, text):
        cl = self.client(acc_id)
        m = await cl.edit_message(await self.entity(acc_id, peer), int(msg_id), text)
        return await self._msg(m)

    async def delete(self, acc_id, peer, msg_ids, revoke=True):
        cl = self.client(acc_id)
        await cl.delete_messages(await self.entity(acc_id, peer), [int(i) for i in msg_ids], revoke=revoke)

    async def forward(self, acc_id, peer, msg_ids, to_peer):
        cl = self.client(acc_id)
        sent = await cl.forward_messages(await self.entity(acc_id, to_peer), [int(i) for i in msg_ids],
                                         await self.entity(acc_id, peer))
        return [await self._msg(m) for m in sent if m]

    async def react(self, acc_id, peer, msg_id, emoji):
        """emoji пустой: снять свою реакцию."""
        cl = self.client(acc_id)
        await cl(functions.messages.SendReactionRequest(
            peer=await self.entity(acc_id, peer), msg_id=int(msg_id),
            reaction=[types.ReactionEmoji(emoticon=emoji)] if emoji else []))

    async def search_messages(self, acc_id, peer, query, limit=40):
        cl = self.client(acc_id)
        ent = await self.entity(acc_id, peer)
        return [await self._msg(m) async for m in cl.iter_messages(ent, search=query, limit=limit)]

    @staticmethod
    def _peer_card(e):
        return {"id": utils.get_peer_id(e), "title": utils.get_display_name(e), "kind": peer_kind(e),
                "username": getattr(e, "username", None) or ""}

    async def search_chats(self, acc_id, query, limit=20):
        """Свои диалоги и глобальный поиск Telegram по имени и @username."""
        cl = self.client(acc_id)
        r = await cl(functions.contacts.SearchRequest(q=query, limit=limit))
        mine = {utils.get_peer_id(p) for p in r.my_results}
        out = []
        for e in list(r.users) + list(r.chats):
            c = self._peer_card(e)
            c["mine"] = c["id"] in mine
            out.append(c)
        out.sort(key=lambda c: not c["mine"])
        return out

    async def resolve(self, acc_id, ref):
        """@username, ссылка t.me/имя либо номер. Номер добавляется в контакты аккаунта: иначе Telegram его не откроет."""
        cl = self.client(acc_id)
        ref = ref.strip()
        digits = ref.lstrip("+").replace(" ", "").replace("-", "")
        if digits.isdigit() and len(digits) >= 7:
            r = await cl(functions.contacts.ImportContactsRequest(
                [types.InputPhoneContact(client_id=0, phone="+" + digits, first_name="+" + digits, last_name="")]))
            if not r.users:
                raise ValueError("по этому номеру Telegram никого не показал")
            return self._peer_card(r.users[0])
        return self._peer_card(await cl.get_entity(ref))

    async def join(self, acc_id, link):
        """Вступить по ссылке: t.me/имя, @имя, t.me/+хэш, t.me/joinchat/хэш."""
        cl = self.client(acc_id)
        link = link.strip()
        m = re.search(r"(?:t\.me/\+|t\.me/joinchat/|tg://join\?invite=)([\w-]+)", link)
        if m:
            r = await cl(functions.messages.ImportChatInviteRequest(m.group(1)))
        else:
            r = await cl(functions.channels.JoinChannelRequest(await cl.get_input_entity(link)))
        # Ответ бывает Updates (есть .chats) либо messages.ChatInviteJoinResultOk
        # (новые слои: чат лежит в .updates.chats). Берём чат из любого варианта.
        chats = getattr(r, "chats", None) or getattr(getattr(r, "updates", None), "chats", None) or []
        if not chats:
            raise ValueError("Telegram не вернул чат по этой ссылке")
        return self._peer_card(chats[0])

    async def leave(self, acc_id, peer):
        """Выйти из канала/группы (для диалога с человеком - убрать переписку)."""
        cl = self.client(acc_id)
        await cl.delete_dialog(await self.entity(acc_id, peer))

    async def photo(self, acc_id, peer):
        """Маленькая аватарка чата, кэш на диске. Нет фото: None."""
        cl = self.client(acc_id)
        base = os.path.join(self.media_dir, str(acc_id), "avatars")
        os.makedirs(base, exist_ok=True)
        path = os.path.join(base, "%s.jpg" % str(peer).replace("@", "u"))
        if os.path.exists(path) and time.time() - os.path.getmtime(path) < 86400:
            return path if os.path.getsize(path) else None
        got = await cl.download_profile_photo(await self.entity(acc_id, peer), file=path, download_big=False)
        if not got:
            open(path, "wb").close()    # пустой файл значит «фото нет», чтобы не спрашивать Telegram каждый раз
            return None
        return path

    async def mark_read(self, acc_id, peer):
        cl = self.client(acc_id)
        ent = await self.entity(acc_id, peer)
        await cl.send_read_acknowledge(ent)
        self.reg.inbox_seen(acc_id, int(peer) if str(peer).lstrip("-").isdigit() else 0)

    async def media(self, acc_id, peer, msg_id, thumb=False):
        cl = self.client(acc_id)
        base = os.path.join(self.media_dir, str(acc_id))
        os.makedirs(base, exist_ok=True)
        stem = "%s_%s%s" % (str(peer).replace("@", "u"), int(msg_id), "_t" if thumb else "")
        for f in os.listdir(base):
            if f.rsplit(".", 1)[0] == stem:
                return os.path.join(base, f)
        ent = await self.entity(acc_id, peer)
        m = await cl.get_messages(ent, ids=int(msg_id))
        if not m or not m.media:
            return None
        return await cl.download_media(m, file=os.path.join(base, stem), thumb=-1 if thumb else None)


    # ---------- лиды рассылки визы (у неё своей сессии нет, ходит в Telegram только через хаб)
    async def reach(self, acc_id, user_id, username="", chat="", msg_id=0):
        """Достать человека так же, как tg_dm.resolve: @username, кэш, исходное сообщение в группе.
        (input_peer, способ) либо (None, причина). Ошибки FATAL пробрасываются."""
        cl = self.client(acc_id)
        uid = int(user_id)
        if username:
            try:
                ent = await cl.get_input_entity(username)
                if getattr(ent, "user_id", None) == uid:
                    return ent, "по @username"
            except FATAL:
                raise
            except Exception:
                pass
        try:
            return await cl.get_input_entity(uid), "по id из кэша"
        except Exception:
            pass
        chat = str(chat or "")
        if not chat or not msg_id:
            return None, "нет username и исходного сообщения"
        try:
            ch = await cl.get_input_entity(int(chat) if chat.lstrip("-").isdigit() else chat)
            msg = await cl.get_messages(ch, ids=int(msg_id))
        except FATAL:
            raise
        except Exception as e:
            return None, "группа закрыта для рассыльщика (%s)" % type(e).__name__
        if not msg:
            return None, "исходное сообщение удалено"
        if getattr(msg, "sender_id", None) != uid:
            return None, "исходное сообщение не от этого человека"
        try:
            return await cl.get_input_entity(uid), "через сообщение в группе"
        except Exception:
            if isinstance(ch, types.InputPeerChannel):
                return types.InputPeerUserFromMessage(peer=ch, msg_id=int(msg_id), user_id=uid), "через сообщение в группе"
            return None, "не удалось получить доступ к человеку"

    async def lead_send(self, acc_id, lead, texts, live=True, human=False):
        """Написать лиду. texts: основной текст и до двух дополнительных.
        human: пауза и «печатает» перед каждым сообщением (ответы менеджера и автоответы).
        Возвращает status sent|test|skipped|failed, via, reason, error_type, seconds, sent[]."""
        out = {"status": "failed", "via": "", "reason": "", "error_type": "", "seconds": 0, "sent": []}
        try:
            peer, via = await self.reach(acc_id, lead.get("user_id"), lead.get("username") or "",
                                         lead.get("chat") or "", lead.get("msg_id") or 0)
        except Exception as e:
            out.update(reason="%s: %s" % (type(e).__name__, str(e)[:100]), error_type=type(e).__name__)
            return out
        out["via"] = via
        if peer is None:
            out.update(status="skipped", reason=via)
            return out
        if not live:
            out.update(status="test", reason="тест: не отправлено")
            return out
        cl = self.client(acc_id)
        try:
            for i, t in enumerate([str(x)[:3500] for x in texts if x][:3]):
                if human:
                    await asyncio.sleep(random.uniform(2, 6) if i == 0 else random.uniform(4, 9))
                    async with cl.action(peer, "typing"):
                        await asyncio.sleep(min(6.0, 1.0 + len(t) / 40.0))
                        m = await cl.send_message(peer, t)
                else:
                    m = await cl.send_message(peer, t)
                out["sent"].append(await self._msg(m))
            out.update(status="sent", reason="")
        except Exception as e:
            out.update(reason="%s: %s" % (type(e).__name__, str(e)[:100]), error_type=type(e).__name__,
                       seconds=int(getattr(e, "seconds", 0) or 0))
        return out

    async def lead_history(self, acc_id, lead, limit=300):
        """Переписка с лидом целиком (старые сверху) и порог «прочитано» наших сообщений."""
        peer, via = await self.reach(acc_id, lead.get("user_id"), lead.get("username") or "",
                                     lead.get("chat") or "", lead.get("msg_id") or 0)
        if peer is None:
            return {"ok": False, "error": via}
        cl = self.client(acc_id)
        items = [await self._msg(m) async for m in cl.iter_messages(peer, limit=int(limit))]
        items.reverse()
        read_max = 0
        try:
            d = await cl(functions.messages.GetPeerDialogsRequest(peers=[types.InputDialogPeer(peer=peer)]))
            read_max = int(getattr(d.dialogs[0], "read_outbox_max_id", 0) or 0) if d.dialogs else 0
        except Exception as e:
            log.warning("acc %s история %s: порог прочтения не получен: %r", acc_id, lead.get("user_id"), e)
        return {"ok": True, "via": via, "items": items, "read_max": read_max}

    async def lead_read(self, acc_id, user_id):
        """Отметить прочитанной личку с человеком (автоответ ведёт себя как живой)."""
        cl = self.client(acc_id)
        await cl.send_read_acknowledge(await cl.get_input_entity(int(user_id)))


class _NotAuthorized(Exception):
    pass
