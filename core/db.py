"""Реестр аккаунтов: единственное место, где лежат сессии, прокси и параметры клиента."""
import json
import os
import sqlite3
import time

SCHEMA = """
CREATE TABLE IF NOT EXISTS accounts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    phone TEXT NOT NULL UNIQUE,
    label TEXT NOT NULL DEFAULT '',
    project TEXT NOT NULL DEFAULT '',
    session TEXT NOT NULL,
    api_id INTEGER NOT NULL,
    api_hash TEXT NOT NULL,
    device TEXT NOT NULL,
    proxy TEXT NOT NULL,
    enabled INTEGER NOT NULL DEFAULT 0,
    state TEXT NOT NULL DEFAULT 'off',
    error TEXT NOT NULL DEFAULT '',
    tg_id INTEGER,
    username TEXT,
    name TEXT,
    added_at REAL NOT NULL,
    updated_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS removed (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    removed_at REAL NOT NULL,
    reason TEXT NOT NULL DEFAULT '',
    row TEXT NOT NULL
);
CREATE TABLE IF NOT EXISTS inbox (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id INTEGER NOT NULL,
    chat_id INTEGER NOT NULL,
    chat_title TEXT NOT NULL DEFAULT '',
    chat_kind TEXT NOT NULL DEFAULT '',
    msg_id INTEGER NOT NULL,
    sender TEXT NOT NULL DEFAULT '',
    date REAL NOT NULL,
    text TEXT NOT NULL DEFAULT '',
    media TEXT NOT NULL DEFAULT '',
    mention INTEGER NOT NULL DEFAULT 0,
    seen INTEGER NOT NULL DEFAULT 0,
    UNIQUE(account_id, chat_id, msg_id)
);
CREATE INDEX IF NOT EXISTS inbox_date ON inbox(date DESC);
CREATE TABLE IF NOT EXISTS journal (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    ts REAL NOT NULL,
    account_id INTEGER,
    kind TEXT NOT NULL,
    detail TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS broadcasts (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    account_id INTEGER NOT NULL,
    created_at REAL NOT NULL,
    status TEXT NOT NULL DEFAULT 'running',
    texts TEXT NOT NULL,
    pace_min INTEGER NOT NULL DEFAULT 45,
    pace_max INTEGER NOT NULL DEFAULT 90,
    daily_cap INTEGER NOT NULL DEFAULT 15,
    dry_run INTEGER NOT NULL DEFAULT 0,
    note TEXT NOT NULL DEFAULT '',
    detail TEXT NOT NULL DEFAULT ''
);
CREATE TABLE IF NOT EXISTS broadcast_targets (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    broadcast_id INTEGER NOT NULL,
    ref TEXT NOT NULL,
    status TEXT NOT NULL DEFAULT 'pending',
    detail TEXT NOT NULL DEFAULT '',
    sent_at REAL
);
CREATE INDEX IF NOT EXISTS bt_bcast ON broadcast_targets(broadcast_id, status);
CREATE TABLE IF NOT EXISTS holds (
    phone TEXT PRIMARY KEY,
    holder TEXT NOT NULL,
    since REAL NOT NULL,
    until REAL NOT NULL
);
"""

# Поля, которые никогда не уходят наружу через API.
SECRET = ("session", "api_hash")


class Registry:
    def __init__(self, path):
        os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
        new = not os.path.exists(path)
        self.db = sqlite3.connect(path)
        self.db.row_factory = sqlite3.Row
        self.db.execute("PRAGMA journal_mode=WAL")
        self.db.executescript(SCHEMA)
        self.db.commit()
        if new and os.name != "nt":
            os.chmod(path, 0o600)

    # ---------- реестр «кто держит номер» (один ключ Telegram = одна программа)
    def hold_claim(self, phone, holder, ttl):
        """Занять номер на ttl секунд или продлить своё занятие. Занят другим и не истёк: (False, кем)."""
        now = time.time()
        r = self.db.execute("SELECT holder, until FROM holds WHERE phone=?", (phone,)).fetchone()
        if r and r["holder"] != holder and r["until"] > now:
            return False, r["holder"]
        if r and r["holder"] == holder:
            self.db.execute("UPDATE holds SET until=? WHERE phone=?", (now + ttl, phone))
        else:
            self.db.execute("INSERT OR REPLACE INTO holds(phone, holder, since, until) VALUES(?,?,?,?)",
                            (phone, holder, now, now + ttl))
        self.db.commit()
        return True, holder

    def hold_release(self, phone, holder):
        self.db.execute("DELETE FROM holds WHERE phone=? AND holder=?", (phone, holder))
        self.db.commit()

    def holds(self):
        now = time.time()
        return [dict(r, live=r["until"] > now) for r in self.db.execute("SELECT * FROM holds ORDER BY phone")]

    # ---------- аккаунты
    def accounts(self, project=None):
        q, a = "SELECT * FROM accounts", ()
        if project is not None:
            q, a = q + " WHERE project=?", (project,)
        return [dict(r) for r in self.db.execute(q + " ORDER BY project='', project, id", a)]

    def account(self, ref):
        """ref: телефон либо id записи. Сначала ищем по телефону."""
        s = str(ref).lstrip("+")
        r = self.db.execute("SELECT * FROM accounts WHERE phone=?", (s,)).fetchone()
        if not r and s.isdigit() and len(s) <= 6:
            r = self.db.execute("SELECT * FROM accounts WHERE id=?", (int(s),)).fetchone()
        return dict(r) if r else None

    def add(self, phone, session, api_id, api_hash, device, proxy, project="", label=""):
        now = time.time()
        cur = self.db.execute(
            "INSERT INTO accounts(phone,label,project,session,api_id,api_hash,device,proxy,added_at,updated_at)"
            " VALUES(?,?,?,?,?,?,?,?,?,?)",
            (phone.lstrip("+"), label, project, session, int(api_id), api_hash,
             json.dumps(device, ensure_ascii=False), proxy, now, now))
        self.db.commit()
        self.log(cur.lastrowid, "added", "project=%s" % project)
        return cur.lastrowid

    def update(self, acc_id, **fields):
        if not fields:
            return
        fields["updated_at"] = time.time()
        cols = ",".join("%s=?" % k for k in fields)
        self.db.execute("UPDATE accounts SET %s WHERE id=?" % cols, (*fields.values(), acc_id))
        self.db.commit()

    def remove(self, acc_id, reason=""):
        """Строка не стирается, а переезжает в removed: ключ сессии не теряется."""
        r = self.db.execute("SELECT * FROM accounts WHERE id=?", (acc_id,)).fetchone()
        if not r:
            return False
        self.db.execute("INSERT INTO removed(removed_at,reason,row) VALUES(?,?,?)",
                        (time.time(), reason, json.dumps(dict(r), ensure_ascii=False)))
        self.db.execute("DELETE FROM accounts WHERE id=?", (acc_id,))
        self.db.commit()
        self.log(acc_id, "removed", reason)
        return True

    def projects(self):
        rows = self.db.execute(
            "SELECT project, COUNT(*) n, SUM(enabled) on_ FROM accounts GROUP BY project ORDER BY project")
        return [{"project": r["project"], "accounts": r["n"], "enabled": r["on_"] or 0} for r in rows]

    @staticmethod
    def public(row):
        d = {k: v for k, v in row.items() if k not in SECRET}
        d["device"] = json.loads(d["device"]) if isinstance(d.get("device"), str) else d.get("device")
        d["proxy"] = mask_proxy(d.get("proxy", ""))
        return d

    # ---------- входящие
    def inbox_add(self, **m):
        cur = self.db.execute(
            "INSERT OR IGNORE INTO inbox(account_id,chat_id,chat_title,chat_kind,msg_id,sender,date,text,media,mention)"
            " VALUES(:account_id,:chat_id,:chat_title,:chat_kind,:msg_id,:sender,:date,:text,:media,:mention)", m)
        self.db.commit()
        return cur.lastrowid if cur.rowcount else None

    def inbox(self, limit=100, before=None, project=None, unseen=False):
        q = ("SELECT i.*, a.phone, a.label, a.project, a.name AS account_name FROM inbox i"
             " JOIN accounts a ON a.id=i.account_id WHERE 1=1")
        a = []
        if before:
            q += " AND i.id<?"; a.append(int(before))
        if project:
            q += " AND a.project=?"; a.append(project)
        if unseen:
            q += " AND i.seen=0"
        q += " ORDER BY i.id DESC LIMIT ?"; a.append(int(limit))
        return [dict(r) for r in self.db.execute(q, a)]

    def inbox_seen(self, account_id, chat_id):
        self.db.execute("UPDATE inbox SET seen=1 WHERE account_id=? AND chat_id=?", (account_id, chat_id))
        self.db.commit()

    # ---------- журнал
    def log(self, account_id, kind, detail=""):
        self.db.execute("INSERT INTO journal(ts,account_id,kind,detail) VALUES(?,?,?,?)",
                        (time.time(), account_id, kind, str(detail)[:500]))
        self.db.commit()

    def journal(self, limit=100):
        return [dict(r) for r in self.db.execute("SELECT * FROM journal ORDER BY id DESC LIMIT ?", (int(limit),))]

    # ---------- рассылки
    def broadcast_create(self, account_id, texts, targets, pace_min=45, pace_max=90, daily_cap=15,
                         dry_run=False, note=""):
        now = time.time()
        cur = self.db.execute(
            "INSERT INTO broadcasts(account_id,created_at,texts,pace_min,pace_max,daily_cap,dry_run,note)"
            " VALUES(?,?,?,?,?,?,?,?)",
            (account_id, now, json.dumps(list(texts), ensure_ascii=False), int(pace_min), int(pace_max),
             int(daily_cap), 1 if dry_run else 0, note))
        bid = cur.lastrowid
        seen = set()
        for ref in targets:
            ref = ref.strip()
            if not ref or ref in seen:
                continue
            seen.add(ref)
            self.db.execute("INSERT INTO broadcast_targets(broadcast_id,ref) VALUES(?,?)", (bid, ref))
        self.db.commit()
        self.log(account_id, "broadcast_create", "#%s, целей %d" % (bid, len(seen)))
        return bid

    def _bcast_counts(self, bid):
        rows = self.db.execute(
            "SELECT status, COUNT(*) n FROM broadcast_targets WHERE broadcast_id=? GROUP BY status", (bid,))
        c = {"pending": 0, "sent": 0, "failed": 0}
        for r in rows:
            c[r["status"]] = r["n"]
        c["total"] = sum(c.values())
        return c

    def broadcasts(self, account_id=None):
        q, a = "SELECT * FROM broadcasts", ()
        if account_id is not None:
            q, a = q + " WHERE account_id=?", (account_id,)
        out = []
        for r in self.db.execute(q + " ORDER BY id DESC", a):
            d = dict(r)
            d["texts"] = json.loads(d["texts"])
            d["counts"] = self._bcast_counts(d["id"])
            out.append(d)
        return out

    def broadcast(self, bid):
        r = self.db.execute("SELECT * FROM broadcasts WHERE id=?", (bid,)).fetchone()
        if not r:
            return None
        d = dict(r)
        d["texts"] = json.loads(d["texts"])
        d["counts"] = self._bcast_counts(bid)
        return d

    def broadcast_targets(self, bid, limit=500):
        return [dict(r) for r in self.db.execute(
            "SELECT * FROM broadcast_targets WHERE broadcast_id=? ORDER BY id LIMIT ?", (bid, int(limit)))]

    def broadcast_set(self, bid, **fields):
        if not fields:
            return
        cols = ",".join("%s=?" % k for k in fields)
        self.db.execute("UPDATE broadcasts SET %s WHERE id=?" % cols, (*fields.values(), bid))
        self.db.commit()

    def next_target(self, bid):
        r = self.db.execute(
            "SELECT * FROM broadcast_targets WHERE broadcast_id=? AND status='pending' ORDER BY id LIMIT 1",
            (bid,)).fetchone()
        return dict(r) if r else None

    def target_set(self, tid, status, detail=""):
        self.db.execute("UPDATE broadcast_targets SET status=?, detail=?, sent_at=? WHERE id=?",
                        (status, detail, time.time() if status == "sent" else None, tid))
        self.db.commit()

    def sent_last_24h(self, account_id):
        since = time.time() - 86400
        r = self.db.execute(
            "SELECT COUNT(*) n FROM broadcast_targets t JOIN broadcasts b ON b.id=t.broadcast_id"
            " WHERE b.account_id=? AND t.status='sent' AND t.sent_at>=?", (account_id, since)).fetchone()
        return r["n"]


def mask_proxy(url):
    """socks5://user:pass@host:port -> socks5://host:port (логин и пароль наружу не отдаём)."""
    if "@" in url:
        scheme, rest = url.split("://", 1) if "://" in url else ("", url)
        return (scheme + "://" if scheme else "") + rest.rsplit("@", 1)[1]
    return url
