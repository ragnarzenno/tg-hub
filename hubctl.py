"""Управление ядром из командной строки (этим пользуется Клод по запросу Александра).

  hubctl.py status                          все аккаунты и наборы
  hubctl.py add --phone N --session ФАЙЛ.session --device ФАЙЛ.json --proxy URL
                (--tdesktop | --api-id N --api-hash H) [--project НАБОР] [--label ИМЯ] [--load]
  hubctl.py load АККАУНТ                    подгрузить (id или телефон)
  hubctl.py unload АККАУНТ                  убрать из работы, запись остаётся
  hubctl.py remove АККАУНТ [--reason ...]   убрать из реестра (строка уходит в архив removed)
  hubctl.py replace СТАРЫЙ НОВЫЙ            заменить в наборе одним запросом
  hubctl.py set АККАУНТ [--project ..] [--label ..] [--proxy URL]
  hubctl.py project-load НАБОР | project-unload НАБОР
  hubctl.py inbox [--unseen] | journal

Адрес и ключ: переменные HUB_URL и HUB_TOKEN либо файл .hubctl.json рядом ({"url": ..., "token": ...}).
"""
import argparse
import json
import os
import sys
import urllib.error
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
# Параметры официального Telegram Desktop: с ними создаются сессии через opentele (API.TelegramDesktop).
TDESKTOP = (2040, "b18441a1ff607e10a989891a5462e627")


def conf():
    url, token = os.environ.get("HUB_URL"), os.environ.get("HUB_TOKEN")
    p = os.path.join(HERE, ".hubctl.json")
    if (not url or not token) and os.path.exists(p):
        c = json.load(open(p, encoding="utf-8"))
        url, token = url or c.get("url"), token or c.get("token")
    if not url or not token:
        sys.exit("не заданы HUB_URL и HUB_TOKEN (или .hubctl.json)")
    return url.rstrip("/"), token


def call(method, path, body=None):
    url, token = conf()
    req = urllib.request.Request(url + "/api" + path, method=method,
                                 data=json.dumps(body).encode() if body is not None else None,
                                 headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=120) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        try:
            sys.exit("ошибка: " + json.load(e)["error"])
        except (ValueError, KeyError):
            sys.exit("ошибка HTTP %s" % e.code)


def session_string(path):
    """Файл .session Telethon -> строка. Только чтение файла, без подключения к Telegram."""
    from telethon.sessions import SQLiteSession, StringSession
    if not os.path.exists(path):
        sys.exit("нет файла сессии: " + path)
    s = SQLiteSession(path[:-8] if path.endswith(".session") else path)
    try:
        if not s.auth_key:
            sys.exit("в файле сессии нет ключа")
        return StringSession.save(s)
    finally:
        s.close()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("status")
    a = sub.add_parser("add")
    a.add_argument("--phone", required=True)
    a.add_argument("--session", required=True, help="файл .session либо готовая строка StringSession")
    a.add_argument("--device", required=True, help="json с device_model, system_version, app_version, lang_code, system_lang_code[, lang_pack]")
    a.add_argument("--proxy", required=True)
    a.add_argument("--tdesktop", action="store_true")
    a.add_argument("--api-id", type=int)
    a.add_argument("--api-hash")
    a.add_argument("--project", default="")
    a.add_argument("--label", default="")
    a.add_argument("--load", action="store_true")
    for name in ("load", "unload"):
        sub.add_parser(name).add_argument("account")
    r = sub.add_parser("remove"); r.add_argument("account"); r.add_argument("--reason", default="")
    r = sub.add_parser("replace"); r.add_argument("old"); r.add_argument("new")
    r = sub.add_parser("set"); r.add_argument("account")
    for k in ("project", "label", "proxy"):
        r.add_argument("--" + k)
    for name in ("project-load", "project-unload"):
        sub.add_parser(name).add_argument("project")
    sub.add_parser("inbox").add_argument("--unseen", action="store_true")
    sub.add_parser("journal")
    args = ap.parse_args()
    q = urllib.parse.quote

    if args.cmd == "status":
        d = call("GET", "/accounts")
        for a in d["accounts"]:
            print("%-3s %-14s %-12s %-10s %-22s %s %s" % (
                a["id"], a["phone"], a["project"] or "-", a["state"], a["label"] or a["name"] or "",
                a["proxy"], a["error"] if a["state"] != "online" else ""))
        print("наборы:", ", ".join("%s (%s из %s включено)" % (p["project"] or "без набора", p["enabled"], p["accounts"])
                                   for p in d["projects"]) or "нет")
    elif args.cmd == "add":
        if args.tdesktop:
            api_id, api_hash = TDESKTOP
        elif args.api_id and args.api_hash:
            api_id, api_hash = args.api_id, args.api_hash
        else:
            sys.exit("нужен --tdesktop либо --api-id и --api-hash: те, с которыми сессия создавалась")
        session = session_string(args.session) if os.path.exists(args.session) or args.session.endswith(".session") else args.session
        device = json.load(open(args.device, encoding="utf-8"))
        print(call("POST", "/accounts", dict(phone=args.phone, session=session, api_id=api_id, api_hash=api_hash,
                                             device=device, proxy=args.proxy, project=args.project,
                                             label=args.label, load=args.load)))
    elif args.cmd in ("load", "unload"):
        print(call("POST", "/accounts/%s/%s" % (q(args.account), args.cmd)))
    elif args.cmd == "remove":
        print(call("DELETE", "/accounts/%s?reason=%s" % (q(args.account), q(args.reason))))
    elif args.cmd == "replace":
        print(call("POST", "/accounts/%s/replace" % q(args.old), {"with": args.new}))
    elif args.cmd == "set":
        body = {k: getattr(args, k) for k in ("project", "label", "proxy") if getattr(args, k) is not None}
        print(call("PATCH", "/accounts/%s" % q(args.account), body))
    elif args.cmd in ("project-load", "project-unload"):
        print(call("POST", "/projects/%s/%s" % (q(args.project), args.cmd.split("-")[1])))
    elif args.cmd == "inbox":
        for m in call("GET", "/inbox" + ("?unseen=1" if args.unseen else ""))["items"]:
            print("%s | %s | %s | %s: %s" % (m["project"], m["label"] or m["phone"], m["chat_title"], m["sender"],
                                              (m["text"] or m["media"])[:120]))
    elif args.cmd == "journal":
        for j in call("GET", "/journal")["items"]:
            print(j["ts"], j["account_id"], j["kind"], j["detail"])


if __name__ == "__main__":
    main()
