"""Проверка ядра без Telegram: реестр, доступ, наборы, замена, ящик. Клиент Telegram заменён заглушкой.

  python tests/smoke.py     (из папки tg_hub)
"""
import asyncio
import json
import os
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from aiohttp import ClientSession, web  # noqa: E402

from core import manager as M  # noqa: E402
from core.server import Hub  # noqa: E402

TOKEN = "t" * 32
DEV = dict(device_model="X", system_version="Y", app_version="1", lang_code="en", system_lang_code="en-US", lang_pack="tdesktop")
built = []


class FakeClient:
    """Стоит на месте TelegramClient: запоминает, с чем его создали, в сеть не ходит."""
    def __init__(self, acc):
        self.acc, self.connected = acc, False
        self.disconnected = asyncio.get_event_loop().create_future()
        self.session = type("S", (), {"save": lambda s: acc["session"]})()

    async def connect(self):
        self.connected = True

    def is_connected(self):
        return self.connected

    async def is_user_authorized(self):
        return self.acc["session"] != "DEADKEY"

    async def get_me(self):
        return M.types.User(id=1000 + self.acc["id"], first_name="Тест%s" % self.acc["id"], username="u%s" % self.acc["id"])

    def add_event_handler(self, *a):
        pass

    async def disconnect(self):
        self.connected = False


def fake_build(self, acc):
    M.parse_proxy(acc["proxy"])
    built.append((acc["phone"], acc["proxy"], json.loads(acc["device"])))
    return FakeClient(acc)


async def main():
    M.Manager._build = fake_build
    M.CONNECT_GAP = 0
    tmp = tempfile.mkdtemp(prefix="hub_smoke_")
    hub = Hub(TOKEN, tmp)
    runner = web.AppRunner(hub.app())
    await runner.setup()
    site = web.TCPSite(runner, "127.0.0.1", 0)
    await site.start()
    base = "http://127.0.0.1:%s" % site._server.sockets[0].getsockname()[1]
    H = {"Authorization": "Bearer " + TOKEN}
    fails = []

    def check(name, cond):
        print(("ok   " if cond else "FAIL ") + name)
        if not cond:
            fails.append(name)

    async with ClientSession() as s:
        async def call(method, path, body=None, headers=H):
            async with s.request(method, base + path, json=body, headers=headers) as r:
                return r.status, await r.json()

        st, _ = await call("GET", "/api/accounts", headers={})
        check("без ключа 401", st == 401)
        st, _ = await call("GET", "/api/accounts", headers={"Authorization": "Bearer wrong"})
        check("чужой ключ 401", st == 401)

        def body(phone, proxy="socks5://u:p@10.0.0.1:1080", session="KEY", project="Визы"):
            return dict(phone=phone, session=session, api_id=2040, api_hash="h", device=DEV, proxy=proxy, project=project)

        st, d = await call("POST", "/api/accounts", {**body("111"), "proxy": ""})
        check("без прокси не принимает", st == 400)
        st, d = await call("POST", "/api/accounts", body("111"))
        check("добавлен 111", st == 200 and d["id"] == 1)
        st, d = await call("POST", "/api/accounts", body("111"))
        check("дубль отклонён", st == 409)
        await call("POST", "/api/accounts", body("222", proxy="http://u:p@10.0.0.2:8080"))
        await call("POST", "/api/accounts", body("333", project="", session="KEY3"))
        await call("POST", "/api/accounts", body("444", session="DEADKEY", project="Добродом"))

        st, d = await call("GET", "/api/accounts")
        raw = json.dumps(d)
        check("сессия, api_hash и пароль прокси наружу не уходят", "KEY" not in raw and '"h"' not in raw and "u:p" not in raw)
        check("новые аккаунты выключены", all(a["state"] == "off" and not a["enabled"] for a in d["accounts"]))

        await call("POST", "/api/projects/%D0%92%D0%B8%D0%B7%D1%8B/load")
        await asyncio.sleep(0.3)
        st, d = await call("GET", "/api/accounts")
        by = {a["phone"]: a for a in d["accounts"]}
        check("набор Визы подгружен", by["111"]["state"] == "online" and by["222"]["state"] == "online" and by["333"]["state"] == "off")
        check("каждый клиент собран со своим прокси и устройством",
              {(p, x) for p, x, _ in built} == {("111", "socks5://u:p@10.0.0.1:1080"), ("222", "http://u:p@10.0.0.2:8080")}
              and all(dv["lang_pack"] == "tdesktop" for _, _, dv in built))
        check("имя и id записаны", by["111"]["name"] == "Тест1" and by["111"]["tg_id"] == 1001)

        st, d = await call("POST", "/api/accounts/111/replace", {"with": "333"})
        await asyncio.sleep(0.3)
        st, d = await call("GET", "/api/accounts")
        by = {a["phone"]: a for a in d["accounts"]}
        check("замена: старый выключен, новый в наборе и в сети",
              by["111"]["state"] == "off" and not by["111"]["enabled"] and by["333"]["project"] == "Визы" and by["333"]["state"] == "online")

        await call("POST", "/api/accounts/444/load")
        await asyncio.sleep(0.3)
        st, d = await call("GET", "/api/accounts")
        by = {a["phone"]: a for a in d["accounts"]}
        check("неавторизованная сессия помечена мёртвой и не переподключается",
              by["444"]["state"] == "dead" and 4 not in hub.mgr.clients)

        st, d = await call("GET", "/api/accounts/111/dialogs")
        check("выключенный аккаунт чаты не отдаёт", st == 409)

        hub.reg.inbox_add(account_id=2, chat_id=77, chat_title="Клиент", chat_kind="user", msg_id=5, sender="Клиент",
                          date=1.0, text="привет", media="", mention=0)
        st, d = await call("GET", "/api/inbox?unseen=1")
        check("общий ящик отдаёт запись с набором", len(d["items"]) == 1 and d["items"][0]["project"] == "Визы")

        # рассылка в режиме dry-run: цели помечаются sent, статус становится done
        st, d = await call("POST", "/api/accounts/333/broadcast",
                           {"text": "привет", "targets": ["@a", "@b", "@c", "@a"], "dry_run": True})
        check("рассылка создана, дубль цели убран", st == 200 and bool(d["id"]))
        bid = d["id"]
        for _ in range(50):
            st, d = await call("GET", "/api/broadcasts/%s" % bid)
            if d["broadcast"]["status"] == "done":
                break
            await asyncio.sleep(0.1)
        check("dry-run завершился, 3 цели sent",
              d["broadcast"]["status"] == "done" and d["broadcast"]["counts"]["sent"] == 3 and d["broadcast"]["counts"]["total"] == 3)
        st, d = await call("POST", "/api/accounts/333/broadcast", {"text": "", "targets": ["@x"]})
        check("рассылка без текста отклонена", st == 400)

        st, d = await call("DELETE", "/api/accounts/222?reason=test")
        st, d = await call("GET", "/api/accounts")
        check("удалён из реестра", all(a["phone"] != "222" for a in d["accounts"]))
        row = hub.reg.db.execute("SELECT row FROM removed").fetchone()
        check("удалённый сохранён в архиве вместе с сессией", row and json.loads(row["row"])["session"] == "KEY")

        ws = await s.ws_connect(base + "/ws")
        await ws.send_str("wrong")
        m = await ws.receive()
        check("сокет с чужим ключом закрыт", m.type.name in ("CLOSE", "CLOSED", "CLOSING"))
        ws = await s.ws_connect(base + "/ws")
        await ws.send_str(TOKEN)
        check("сокет с ключом принят", json.loads((await ws.receive()).data)["type"] == "hello")
        await call("POST", "/api/accounts/333/unload")
        ev = json.loads((await ws.receive()).data)
        check("событие об аккаунте пришло в сокет", ev["type"] == "account" and ev["state"] == "off")
        await ws.close()

    await runner.cleanup()
    hub.reg.db.close()
    print("\nИТОГ:", "все проверки прошли" if not fails else "провалено: %s" % fails)
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    asyncio.run(main())
