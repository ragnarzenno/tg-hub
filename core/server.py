"""Ядро мессенджера: HTTP API + WebSocket + раздача приложения.

Запуск:  python -m core.server        (из папки tg_hub)
Настройки из окружения:
  HUB_TOKEN   обязательный, ключ доступа к API
  HUB_DATA    папка данных (реестр, медиа), по умолчанию ./data
  HUB_HOST    по умолчанию 127.0.0.1
  HUB_PORT    по умолчанию 8120
"""
import asyncio
import collections
import hmac
import json
import logging
import os
import tempfile

from aiohttp import WSMsgType, web

from .broadcast import Broadcaster
from .db import Registry
from .manager import Manager, parse_proxy
from .push import DeviceStore, Fcm

HERE = os.path.dirname(os.path.abspath(__file__))
APP_DIR = os.path.join(os.path.dirname(HERE), "app")
RELEASES = os.environ.get("HUB_RELEASES", "/var/lib/tg-hub/releases")  # сборки для автообновления
log = logging.getLogger("hub.server")

DEVICE_KEYS = ("device_model", "system_version", "app_version", "lang_code", "system_lang_code")
# Текст вложения в пуше, когда у сообщения нет текста (как в клиенте, models.dart).
MEDIA_RU = {"photo": "Фото", "voice": "Голосовое", "round": "Кружок", "video": "Видео",
            "sticker": "Стикер", "audio": "Аудио", "file": "Файл"}


def err(status, text):
    return web.json_response({"ok": False, "error": text}, status=status)


def ok(**data):
    return web.json_response({"ok": True, **data}, dumps=lambda o: json.dumps(o, ensure_ascii=False))


class Hub:
    def __init__(self, token, data_dir):
        self.token = token
        self.keys_path = os.path.join(data_dir, "project_keys.json")
        self.project_keys = self._load_keys()
        self.reg = Registry(os.path.join(data_dir, "registry.db"))
        self.mgr = Manager(self.reg, os.path.join(data_dir, "media"), on_event=self.broadcast)
        self.caster = Broadcaster(self.reg, self.mgr, self.broadcast)
        self.sockets = {}       # ws -> область (None мастер, строка - проект)
        self.devices = DeviceStore(os.path.join(data_dir, "device_tokens.json"))
        self.fcm = Fcm(os.environ.get("HUB_FCM_SA", os.path.join(data_dir, "fcm-service-account.json")))
        # Лента событий для служб без WebSocket (рассылка визы забирает её запросом /api/events?after=N).
        # Храним только личные чаты, прочтения и смену состояния аккаунтов: группы её бы забили.
        self.events = collections.deque(maxlen=5000)
        self.event_seq = 0

    # ---------- события в приложение
    def broadcast(self, ev):
        if ev.get("type") in ("read", "account") or (ev.get("type") in ("message", "edit") and (ev.get("chat_id") or 0) > 0):
            self.event_seq += 1
            self.events.append(dict(ev, seq=self.event_seq))
        data = json.dumps(ev, ensure_ascii=False)
        socks = list(self.sockets.items())
        proj = None
        if any(sc for _, sc in socks):          # проект события нужен, только если есть ключи-проекты
            aid = ev.get("account_id") or ev.get("id")
            a = self.reg.account(aid) if aid else None
            proj = a["project"] if a else None
        for ws, sc in socks:
            if sc and ev.get("type") != "accounts" and proj != sc:
                continue                         # чужой проект не видит событий; "accounts" шлём всем (список перезагрузят)
            asyncio.ensure_future(self._push(ws, data))
        if ev.get("type") == "message" and ev.get("notify"):
            asyncio.ensure_future(self._push_fcm(ev))   # пуш на мобильные (даже когда приложение закрыто)

    async def _push_fcm(self, ev):
        """Отправка входящего в FCM. Дубля с websocket нет: на мобильном клиент
        показывает локальное уведомление только когда он в фокусе, иначе его даёт
        пуш (см. state.dart)."""
        try:
            aid = ev.get("account_id")
            a = self.reg.account(aid) if aid else None
            tokens = self.devices.tokens_for(a["project"] if a else None)
            if not tokens:
                return
            m = ev.get("message") or {}
            sender = m.get("sender") or ""
            who = (sender + ": ") if sender and ev.get("chat_kind") != "user" else ""
            preview = m.get("text") or MEDIA_RU.get(m.get("media"), m.get("media") or "")
            acc_name = (a.get("label") or "+" + str(a.get("phone", ""))) if a else ""
            title = (ev.get("chat_title") or "")
            if acc_name:
                title = "%s · %s" % (title, acc_name)
            dead = await self.fcm.send(tokens, title, who + preview,
                                       data={"account_id": aid, "chat_id": ev.get("chat_id")})
            for t in dead:
                self.devices.remove(t)
        except Exception:
            log.exception("FCM push")

    async def _push(self, ws, data):
        try:
            await ws.send_str(data)
        except Exception:
            self.sockets.pop(ws, None)

    # ---------- доступ
    def _load_keys(self):
        """Ключи по проектам: {название проекта: ключ}. Файл может отсутствовать."""
        try:
            with open(self.keys_path, encoding="utf-8") as f:
                data = json.load(f)
            return {str(k): str(v) for k, v in data.items() if v}
        except FileNotFoundError:
            return {}
        except Exception as e:
            log.error("не прочитал project_keys.json: %s", e)
            return {}

    def authed(self, req):
        h = req.headers.get("Authorization", "")
        return h.startswith("Bearer ") and hmac.compare_digest(h[7:], self.token)

    def token_scope(self, tok):
        """Какой доступ даёт ключ: None - полный (мастер), строка - только этот проект, False - чужой."""
        if hmac.compare_digest(tok, self.token):
            return None
        for proj, key in self.project_keys.items():
            if hmac.compare_digest(tok, key):
                return proj
        return False

    def scope(self, req):
        h = req.headers.get("Authorization", "")
        if not h.startswith("Bearer "):
            return False
        return self.token_scope(h[7:])

    @staticmethod
    def _master_only(req):
        if req.get("scope"):
            raise RuntimeError("это действие доступно только мастер-ключом")

    @staticmethod
    def narrow_authed(req, env):
        """Узкие ключи (сторожа серверов, реестр номеров): каждый годится только для своих адресов."""
        h, nt = req.headers.get("Authorization", ""), os.environ.get(env, "")
        return len(nt) >= 24 and h.startswith("Bearer ") and hmac.compare_digest(h[7:], nt)

    @web.middleware
    async def guard(self, req, handler):
        if req.path == "/api/notify" and self.narrow_authed(req, "HUB_NOTIFY_TOKEN"):
            pass
        elif req.path.startswith("/api/holds") and self.narrow_authed(req, "HUB_HOLDS_TOKEN"):
            pass
        elif req.path.startswith("/api/"):
            sc = self.scope(req)
            if sc is False:
                return err(401, "нужен ключ доступа")
            req["scope"] = sc            # None - мастер (всё), строка - только этот проект
        try:
            return await handler(req)
        except web.HTTPException:
            raise
        except (KeyError, ValueError) as e:
            return err(400, str(e).strip("'"))
        except RuntimeError as e:
            return err(409, str(e))
        except Exception as e:
            log.exception("%s %s", req.method, req.path)
            return err(500, "%s: %s" % (type(e).__name__, e))

    def acc(self, req):
        a = self.reg.account(req.match_info["acc"])
        sc = req.get("scope")
        if not a or (sc and a["project"] != sc):   # чужой проект не выдаём даже существованием
            raise KeyError("нет такого аккаунта")
        return a

    # ---------- аккаунты
    async def accounts(self, req):
        sc = req.get("scope")
        accs = self.reg.accounts(project=sc) if sc else self.reg.accounts()
        projects = [p for p in self.reg.projects() if not sc or p["project"] == sc]
        return ok(accounts=[Registry.public(a) for a in accs], projects=projects)

    async def account_add(self, req):
        self._master_only(req)
        b = await req.json()
        for k in ("phone", "session", "api_id", "api_hash", "device", "proxy"):
            if not b.get(k):
                raise ValueError("не задано поле %s" % k)
        for k in DEVICE_KEYS:
            if not b["device"].get(k):
                raise ValueError("в device не задано %s" % k)
        parse_proxy(b["proxy"])
        phone = str(b["phone"]).lstrip("+")
        if self.reg.account(phone):
            raise RuntimeError("аккаунт %s уже есть в реестре" % phone)
        acc_id = self.reg.add(phone, b["session"], b["api_id"], b["api_hash"], b["device"], b["proxy"],
                              project=b.get("project", ""), label=b.get("label", ""))
        if b.get("load"):
            self.mgr.load(acc_id)
        self.broadcast({"type": "accounts"})
        return ok(id=acc_id)

    async def account_patch(self, req):
        self._master_only(req)
        a = self.acc(req)
        b = await req.json()
        fields = {k: b[k] for k in ("label", "project", "proxy") if k in b}
        if "proxy" in fields:
            parse_proxy(fields["proxy"])
        self.reg.update(a["id"], **fields)
        if "proxy" in fields and a["enabled"]:      # новый прокси вступает в силу переподключением
            await self.mgr.unload(a["id"], persist=False)
            self.mgr.load(a["id"], persist=False)
        self.broadcast({"type": "accounts"})
        return ok()

    async def account_load(self, req):
        a = self.acc(req)
        if a["state"] == "dead":
            self.reg.update(a["id"], state="off", error="")
        self.mgr.load(a["id"])
        return ok()

    async def account_unload(self, req):
        await self.mgr.unload(self.acc(req)["id"])
        return ok()

    async def account_remove(self, req):
        self._master_only(req)
        a = self.acc(req)
        await self.mgr.unload(a["id"])
        self.reg.remove(a["id"], reason=req.query.get("reason", ""))
        self.broadcast({"type": "accounts"})
        return ok()

    async def account_replace(self, req):
        """Заменить аккаунт в наборе: старый отключить, новый поставить в тот же проект и подключить."""
        self._master_only(req)
        old = self.acc(req)
        b = await req.json()
        new = self.reg.account(b.get("with", ""))
        if not new:
            raise KeyError("нет аккаунта на замену")
        if new["id"] == old["id"]:
            raise ValueError("заменять аккаунт самим собой нельзя")
        await self.mgr.unload(old["id"])
        self.reg.update(new["id"], project=old["project"])
        self.mgr.load(new["id"])
        self.reg.log(old["id"], "replaced", "на %s" % new["phone"])
        self.broadcast({"type": "accounts"})
        return ok(old=old["id"], new=new["id"])

    async def project_load(self, req):
        proj = req.match_info["project"]
        if req.get("scope") and req["scope"] != proj:
            raise KeyError("нет такого набора")
        accs = self.reg.accounts(project=proj)
        if not accs:
            raise KeyError("в наборе нет аккаунтов")
        skipped = []
        for a in accs:
            if a["state"] == "dead":
                skipped.append(a["phone"])
                continue
            self.mgr.load(a["id"])
        return ok(loaded=len(accs) - len(skipped), skipped_dead=skipped)

    async def project_unload(self, req):
        proj = req.match_info["project"]
        if req.get("scope") and req["scope"] != proj:
            raise KeyError("нет такого набора")
        accs = self.reg.accounts(project=proj)
        for a in accs:
            await self.mgr.unload(a["id"])
        return ok(unloaded=len(accs))

    # ---------- чаты
    async def dialogs(self, req):
        a = self.acc(req)
        return ok(dialogs=await self.mgr.dialogs(a["id"], limit=int(req.query.get("limit", 60))))

    async def messages(self, req):
        a = self.acc(req)
        msgs = await self.mgr.messages(a["id"], req.match_info["peer"],
                                       limit=int(req.query.get("limit", 50)),
                                       before=int(req.query.get("before", 0)))
        return ok(messages=msgs)

    async def send(self, req):
        a = self.acc(req)
        peer = req.match_info["peer"]
        if req.content_type.startswith("multipart/"):
            text, voice, reply_to, path = "", False, None, None
            async for part in (await req.multipart()):
                if part.name == "text":
                    text = await part.text()
                elif part.name == "voice":
                    voice = (await part.text()) == "1"
                elif part.name == "reply_to":
                    reply_to = int(await part.text())
                elif part.name == "file":
                    d = tempfile.mkdtemp(prefix="hub_up_")
                    path = os.path.join(d, os.path.basename(part.filename or "file"))
                    with open(path, "wb") as f:
                        while chunk := await part.read_chunk(1 << 16):
                            f.write(chunk)
            if not path:
                raise ValueError("файл не передан")
            try:
                m = await self.mgr.send(a["id"], peer, text=text, file=path, voice=voice, reply_to=reply_to)
            finally:
                os.remove(path)
                os.rmdir(os.path.dirname(path))
        else:
            b = await req.json()
            if not b.get("text"):
                raise ValueError("пустое сообщение")
            m = await self.mgr.send(a["id"], peer, text=b["text"], reply_to=b.get("reply_to"))
        return ok(message=m)

    async def edit(self, req):
        b = await req.json()
        if not b.get("text"):
            raise ValueError("пустой текст")
        m = await self.mgr.edit(self.acc(req)["id"], req.match_info["peer"], req.match_info["msg"], b["text"])
        return ok(message=m)

    async def delete(self, req):
        b = await req.json()
        if not b.get("ids"):
            raise ValueError("не указаны сообщения")
        await self.mgr.delete(self.acc(req)["id"], req.match_info["peer"], b["ids"], revoke=b.get("revoke", True))
        return ok()

    async def forward(self, req):
        b = await req.json()
        if not b.get("ids") or not b.get("to"):
            raise ValueError("нужны ids и to")
        return ok(messages=await self.mgr.forward(self.acc(req)["id"], req.match_info["peer"], b["ids"], b["to"]))

    async def react(self, req):
        b = await req.json()
        await self.mgr.react(self.acc(req)["id"], req.match_info["peer"], req.match_info["msg"], b.get("emoji", ""))
        return ok()

    async def leave(self, req):
        await self.mgr.leave(self.acc(req)["id"], req.match_info["peer"])
        return ok()

    async def version(self, req):
        """Последняя версия клиента и имена файлов сборок для автообновления."""
        p = os.path.join(RELEASES, "latest.json")
        if not os.path.exists(p):
            return ok(version="", files={})
        with open(p, encoding="utf-8") as f:
            return ok(**json.load(f))

    async def download(self, req):
        """Отдаёт файл сборки из каталога релизов (без выхода за его пределы)."""
        name = req.match_info["name"]
        if "/" in name or "\\" in name or ".." in name:
            raise ValueError("плохое имя файла")
        path = os.path.join(RELEASES, name)
        if not os.path.exists(path):
            return err(404, "нет такой сборки")
        return web.FileResponse(path)

    async def get_public(self, req):
        """Публичная отдача файла сборки для страницы загрузки (без ключа доступа)."""
        name = req.match_info["name"]
        if "/" in name or "\\" in name or ".." in name:
            raise ValueError("плохое имя файла")
        path = os.path.join(RELEASES, name)
        if not os.path.exists(path):
            return err(404, "нет такой сборки")
        return web.FileResponse(path)

    async def download_page(self, req):
        """Публичная страница загрузки: сама определяет ОС и даёт нужный файл."""
        return web.FileResponse(os.path.join(APP_DIR, "download.html"))

    async def search_messages(self, req):
        q = req.query.get("q", "").strip()
        if not q:
            raise ValueError("пустой запрос")
        return ok(messages=await self.mgr.search_messages(self.acc(req)["id"], req.match_info["peer"], q))

    async def search_chats(self, req):
        q = req.query.get("q", "").strip()
        if not q:
            raise ValueError("пустой запрос")
        return ok(chats=await self.mgr.search_chats(self.acc(req)["id"], q))

    async def resolve(self, req):
        b = await req.json()
        if not b.get("ref"):
            raise ValueError("нужен @username, ссылка или номер")
        return ok(chat=await self.mgr.resolve(self.acc(req)["id"], b["ref"]))

    async def join(self, req):
        b = await req.json()
        if not b.get("link"):
            raise ValueError("нужна ссылка")
        return ok(chat=await self.mgr.join(self.acc(req)["id"], b["link"]))

    async def photo(self, req):
        path = await self.mgr.photo(self.acc(req)["id"], req.match_info["peer"])
        if not path:
            return err(404, "фото нет")
        return web.FileResponse(path, headers={"Cache-Control": "private, max-age=86400"})

    async def read(self, req):
        await self.mgr.mark_read(self.acc(req)["id"], req.match_info["peer"])
        return ok()

    async def media(self, req):
        a = self.acc(req)
        path = await self.mgr.media(a["id"], req.match_info["peer"], req.match_info["msg"],
                                    thumb=req.query.get("thumb") == "1")
        if not path:
            return err(404, "у сообщения нет файла")
        return web.FileResponse(path)

    async def inbox(self, req):
        q = req.query
        project = req.get("scope") or q.get("project")   # ключ проекта видит только свои входящие
        return ok(items=self.reg.inbox(limit=int(q.get("limit", 100)), before=q.get("before"),
                                       project=project, unseen=q.get("unseen") == "1"))

    async def journal(self, req):
        self._master_only(req)
        return ok(items=self.reg.journal(int(req.query.get("limit", 100))))

    # ---------- для рассылки визы
    async def events_feed(self, req):
        """События после номера after (не больше 500). last: номер последнего, с него и спрашивать дальше."""
        after = int(req.query.get("after", 0))
        acc = req.query.get("account")
        acc_id = self.reg.account(acc)["id"] if acc and self.reg.account(acc) else None
        items = [e for e in self.events if e["seq"] > after and (acc_id is None or e.get("account_id") in (acc_id, None)
                                                                  or e.get("id") == acc_id)][:500]
        if req.get("scope"):        # ключ проекта - только события его аккаунтов
            mine = {a["id"] for a in self.reg.accounts(project=req["scope"])}
            items = [e for e in items if (e.get("account_id") in mine) or (e.get("id") in mine)]
        return ok(items=items, last=self.event_seq)

    async def lead_send(self, req):
        b = await req.json()
        if not b.get("user_id") or not b.get("texts"):
            raise ValueError("нужны user_id и texts")
        return ok(**await self.mgr.lead_send(self.acc(req)["id"], b, b["texts"], live=bool(b.get("live")),
                                             human=bool(b.get("human"))))

    async def lead_history(self, req):
        b = await req.json()
        if not b.get("user_id"):
            raise ValueError("нужен user_id")
        r = await self.mgr.lead_history(self.acc(req)["id"], b, limit=int(b.get("limit") or 300))
        return web.json_response(r, dumps=lambda o: json.dumps(o, ensure_ascii=False))

    # ---------- реестр «кто держит номер»
    @staticmethod
    def _hold_args(b):
        phone = "".join(ch for ch in str(b.get("phone") or "") if ch.isdigit())
        holder = str(b.get("holder") or "").strip()[:80]
        if not phone or not holder:
            raise ValueError("нужны phone и holder")
        if holder == "hub":
            raise ValueError("имя hub занято самим хабом")
        return phone, holder

    async def hold_claim(self, req):
        self._master_only(req)
        b = await req.json()
        phone, holder = self._hold_args(b)
        ok_, who = self.reg.hold_claim(phone, holder, max(60, min(7200, int(b.get("ttl") or 3600))))
        if not ok_:
            return err(409, who)
        return ok()

    async def hold_release(self, req):
        self._master_only(req)
        phone, holder = self._hold_args(await req.json())
        self.reg.hold_release(phone, holder)
        return ok()

    async def holds_list(self, req):
        self._master_only(req)
        return ok(holds=self.reg.holds())

    async def notify(self, req):
        """Тревога сторожа сервера → Александру в Избранное через tg-sender (его аккаунт, send_me.py)."""
        self._master_only(req)
        b = await req.json()
        text = str(b.get("text") or "").strip()[:3500]
        if not text:
            raise ValueError("пустой текст")
        cmd = os.environ.get("HUB_NOTIFY_SENDER", "/opt/tg-sender/venv/bin/python /opt/tg-sender/send_me.py").split()
        fd, path = tempfile.mkstemp(prefix="hub_notify_", suffix=".txt")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                f.write(text)
            p = await asyncio.create_subprocess_exec(*cmd, path, "me", stdout=asyncio.subprocess.PIPE,
                                                     stderr=asyncio.subprocess.PIPE)
            out, e = await asyncio.wait_for(p.communicate(), 90)
        finally:
            os.remove(path)
        if p.returncode:
            raise RuntimeError("не отправлено: %s" % e.decode(errors="replace")[-200:])
        return ok(result=out.decode(errors="replace").strip()[-200:])

    async def lead_read(self, req):
        b = await req.json()
        await self.mgr.lead_read(self.acc(req)["id"], b["user_id"])
        return ok()

    # ---------- устройства для пушей
    async def device_add(self, req):
        b = await req.json()
        tok = str(b.get("token") or "").strip()
        if not tok:
            raise ValueError("нет токена")
        self.devices.add(tok, str(b.get("platform") or ""), req.get("scope"))
        return ok()

    async def device_remove(self, req):
        b = await req.json()
        tok = str(b.get("token") or "").strip()
        if tok:
            self.devices.remove(tok)
        return ok()

    # ---------- рассылки
    async def broadcast_start(self, req):
        a = self.acc(req)
        b = await req.json()
        texts = b.get("texts") or ([b["text"]] if b.get("text") else [])
        texts = [t.strip() for t in texts if t and t.strip()]
        if not texts:
            raise ValueError("нет текста рассылки")
        targets = b.get("targets")
        if not targets and b.get("targets_text"):
            targets = b["targets_text"].replace(",", "\n").splitlines()
        targets = [t.strip() for t in (targets or []) if t and t.strip()]
        if not targets:
            raise ValueError("нет получателей")
        bid = self.reg.broadcast_create(
            a["id"], texts, targets,
            pace_min=int(b.get("pace_min", 45)), pace_max=int(b.get("pace_max", 90)),
            daily_cap=int(b.get("daily_cap", 15)), dry_run=bool(b.get("dry_run")), note=b.get("note", ""))
        self.caster.launch(bid)
        return ok(id=bid)

    def _bcast_in_scope(self, req, bid):
        """Рассылка в области ключа? Для мастера - всегда. Возвращает запись или None."""
        b = self.reg.broadcast(bid)
        if not b:
            return None
        sc = req.get("scope")
        if sc:
            a = self.reg.account(b["account_id"])
            if not a or a["project"] != sc:
                return None
        return b

    async def broadcasts_list(self, req):
        acc_id = None
        if req.query.get("account"):
            a = self.reg.account(req.query["account"])
            if not a or (req.get("scope") and a["project"] != req["scope"]):
                raise KeyError("нет такого аккаунта")
            acc_id = a["id"]
        bl = self.reg.broadcasts(acc_id)
        if req.get("scope") and acc_id is None:
            mine = {a["id"] for a in self.reg.accounts(project=req["scope"])}
            bl = [b for b in bl if b["account_id"] in mine]
        return ok(broadcasts=bl)

    async def broadcast_get(self, req):
        bid = int(req.match_info["bid"])
        b = self._bcast_in_scope(req, bid)
        if not b:
            raise KeyError("нет такой рассылки")
        b["targets"] = self.reg.broadcast_targets(bid)
        return ok(broadcast=b)

    async def broadcast_stop(self, req):
        bid = int(req.match_info["bid"])
        if not self._bcast_in_scope(req, bid):
            raise KeyError("нет такой рассылки")
        await self.caster.stop(bid)
        return ok()

    async def broadcast_resume(self, req):
        bid = int(req.match_info["bid"])
        if not self._bcast_in_scope(req, bid):
            raise KeyError("нет такой рассылки")
        self.reg.broadcast_set(bid, status="running", detail="")
        self.caster.launch(bid)
        return ok()

    # ---------- события
    async def ws(self, req):
        ws = web.WebSocketResponse(heartbeat=30)
        await ws.prepare(req)
        try:    # ключ приходит первым сообщением, а не в адресе
            first = await ws.receive(timeout=10)
        except asyncio.TimeoutError:
            await ws.close()
            return ws
        sc = self.token_scope(first.data) if first.type == WSMsgType.TEXT else False
        if sc is False:
            await ws.close(code=4401)
            return ws
        self.sockets[ws] = sc
        await ws.send_str('{"type":"hello"}')
        try:
            async for _ in ws:
                pass
        finally:
            self.sockets.pop(ws, None)
        return ws

    async def index(self, req):
        return web.FileResponse(os.path.join(APP_DIR, "index.html"))

    # ---------- сборка
    def app(self):
        app = web.Application(middlewares=[self.guard], client_max_size=1024 ** 3)
        r = app.router
        r.add_get("/api/accounts", self.accounts)
        r.add_post("/api/accounts", self.account_add)
        r.add_patch("/api/accounts/{acc}", self.account_patch)
        r.add_delete("/api/accounts/{acc}", self.account_remove)
        r.add_post("/api/accounts/{acc}/load", self.account_load)
        r.add_post("/api/accounts/{acc}/unload", self.account_unload)
        r.add_post("/api/accounts/{acc}/replace", self.account_replace)
        r.add_post("/api/projects/{project}/load", self.project_load)
        r.add_post("/api/projects/{project}/unload", self.project_unload)
        r.add_get("/api/accounts/{acc}/dialogs", self.dialogs)
        r.add_get("/api/accounts/{acc}/chats/{peer}/messages", self.messages)
        r.add_post("/api/accounts/{acc}/chats/{peer}/send", self.send)
        r.add_post("/api/accounts/{acc}/chats/{peer}/read", self.read)
        r.add_get("/api/accounts/{acc}/chats/{peer}/media/{msg}", self.media)
        r.add_post("/api/accounts/{acc}/chats/{peer}/messages/{msg}/edit", self.edit)
        r.add_post("/api/accounts/{acc}/chats/{peer}/messages/{msg}/react", self.react)
        r.add_post("/api/accounts/{acc}/chats/{peer}/delete", self.delete)
        r.add_post("/api/accounts/{acc}/chats/{peer}/forward", self.forward)
        r.add_post("/api/accounts/{acc}/chats/{peer}/leave", self.leave)
        r.add_get("/api/version", self.version)
        r.add_get("/api/dl/{name}", self.download)
        r.add_get("/api/accounts/{acc}/chats/{peer}/search", self.search_messages)
        r.add_get("/api/accounts/{acc}/chats/{peer}/photo", self.photo)
        r.add_get("/api/accounts/{acc}/search", self.search_chats)
        r.add_post("/api/accounts/{acc}/resolve", self.resolve)
        r.add_post("/api/accounts/{acc}/join", self.join)
        r.add_get("/api/inbox", self.inbox)
        r.add_get("/api/journal", self.journal)
        r.add_get("/api/events", self.events_feed)
        r.add_post("/api/notify", self.notify)
        r.add_get("/api/holds", self.holds_list)
        r.add_post("/api/holds/claim", self.hold_claim)
        r.add_post("/api/holds/release", self.hold_release)
        r.add_post("/api/accounts/{acc}/lead/send", self.lead_send)
        r.add_post("/api/accounts/{acc}/lead/history", self.lead_history)
        r.add_post("/api/accounts/{acc}/lead/read", self.lead_read)
        r.add_post("/api/devices", self.device_add)
        r.add_post("/api/devices/remove", self.device_remove)
        r.add_post("/api/accounts/{acc}/broadcast", self.broadcast_start)
        r.add_get("/api/broadcasts", self.broadcasts_list)
        r.add_get("/api/broadcasts/{bid}", self.broadcast_get)
        r.add_post("/api/broadcasts/{bid}/stop", self.broadcast_stop)
        r.add_post("/api/broadcasts/{bid}/resume", self.broadcast_resume)
        r.add_get("/ws", self.ws)
        r.add_get("/download", self.download_page)
        r.add_get("/get/{name}", self.get_public)
        r.add_get("/", self.index)
        r.add_static("/", APP_DIR)

        async def on_start(_):
            await self.mgr.start_enabled()
            self.caster.start_running()

        async def on_stop(_):
            await self.caster.stop_all()
            await self.mgr.stop()

        app.on_startup.append(on_start)
        app.on_cleanup.append(on_stop)
        return app


def main():
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(name)s %(levelname)s %(message)s")
    logging.getLogger("telethon").setLevel(logging.WARNING)
    token = os.environ.get("HUB_TOKEN", "")
    if len(token) < 24:
        raise SystemExit("HUB_TOKEN не задан или короче 24 знаков")
    hub = Hub(token, os.environ.get("HUB_DATA", os.path.join(os.path.dirname(HERE), "data")))
    web.run_app(hub.app(), host=os.environ.get("HUB_HOST", "127.0.0.1"),
                port=int(os.environ.get("HUB_PORT", "8120")))


if __name__ == "__main__":
    main()
