"""Ядро с выдуманными аккаунтами и чатами: только чтобы посмотреть интерфейс. В Telegram не ходит.

  python tests/demo_server.py     ->  http://127.0.0.1:8129 , ключ: demo-demo-demo-demo-demo-demo
"""
import os
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from aiohttp import web  # noqa: E402

from core import manager as M  # noqa: E402
from core.server import Hub  # noqa: E402
from smoke import DEV, fake_build  # noqa: E402,F401

sys.modules.pop("smoke", None)
TOKEN = "demo-demo-demo-demo-demo-demo"
CHATS = {}


async def dialogs(self, acc_id, limit=60):
    self.client(acc_id)
    return [{"id": 100 + i, "title": t, "kind": k, "username": "", "unread": u, "mentions": 0, "pinned": False,
             "date": time.time() - i * 4000, "last": last, "last_out": False}
            for i, (t, k, u, last) in enumerate([("Тестовый собеседник", "user", 2, "Добрый день"),
                                                 ("Тестовая группа", "group", 0, "photo"),
                                                 ("Тестовый канал", "channel", 14, "Новость дня")])]


async def messages(self, acc_id, peer, limit=50, before=0):
    self.client(acc_id)
    return CHATS.setdefault((acc_id, str(peer)), [
        {"id": 1, "date": time.time() - 900, "out": False, "sender": "Тестовый собеседник", "text": "Добрый день",
         "media": "", "file_name": "", "reply_to": None, "service": False},
        {"id": 2, "date": time.time() - 600, "out": True, "sender": "", "text": "Здравствуйте", "media": "",
         "file_name": "", "reply_to": None, "service": False},
        {"id": 3, "date": time.time() - 300, "out": False, "sender": "Тестовый собеседник", "text": "",
         "media": "file", "file_name": "документ.pdf", "reply_to": None, "service": False}])


async def send(self, acc_id, peer, text="", file=None, voice=False, reply_to=None):
    lst = await messages(self, acc_id, peer)
    m = {"id": lst[-1]["id"] + 1, "date": time.time(), "out": True, "sender": "", "text": text,
         "media": "file" if file else "", "file_name": os.path.basename(file) if file else "",
         "reply_to": reply_to, "service": False}
    lst.append(m)
    self.on_event({"type": "message", "account_id": acc_id, "chat_id": int(peer), "message": m})
    return m


M.Manager._build = fake_build
M.Manager.dialogs, M.Manager.messages, M.Manager.send = dialogs, messages, send
M.CONNECT_GAP = 0
hub = Hub(TOKEN, tempfile.mkdtemp(prefix="hub_demo_"))
for phone, project, label, sess in [("70000000001", "Визы", "Тест 1", "K"), ("70000000002", "Визы", "Тест 2", "K"),
                                    ("70000000003", "Добродом", "Тест 3", "K"), ("70000000004", "Добродом", "Тест 4", "DEADKEY"),
                                    ("70000000005", "", "Запасной", "K")]:
    hub.reg.add(phone, sess, 2040, "h", DEV, "socks5://u:p@10.0.0.1:1080", project=project, label=label)
for i in (1, 3):
    hub.reg.update(i, enabled=1)
hub.reg.inbox_add(account_id=1, chat_id=100, chat_title="Тестовый собеседник", chat_kind="user", msg_id=1,
                  sender="Тестовый собеседник", date=time.time() - 900, text="Добрый день", media="", mention=0)
hub.reg.inbox_add(account_id=3, chat_id=101, chat_title="Тестовая группа", chat_kind="group", msg_id=9,
                  sender="Участник", date=time.time() - 200, text="вопрос к вам", media="", mention=1)
web.run_app(hub.app(), host="127.0.0.1", port=8129, print=None)
