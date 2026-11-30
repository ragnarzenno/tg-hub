"""Рассылка по списку из той же живой сессии: аккаунт и рассылает, и принимает ответы.

Правила (из опыта по аккаунтам): холодные ЛС по темпу с разбросом, суточный лимит на аккаунт,
тексты чередуются (анти-шаблон), стоп при PeerFlood, пауза при FloodWait и при достижении лимита.
"""
import asyncio
import logging
import random

from telethon import errors

log = logging.getLogger("hub.broadcast")

# Ошибки по конкретной цели: помечаем цель и идём дальше.
SKIP = (errors.UserPrivacyRestrictedError, errors.UserIsBlockedError, errors.InputUserDeactivatedError,
        errors.UserDeactivatedError, errors.UsernameNotOccupiedError, errors.UsernameInvalidError,
        errors.PeerIdInvalidError, errors.UserChannelsTooMuchError, ValueError)


def _is_phone(ref):
    r = ref.strip()
    return r.startswith("+") or (r.replace("+", "").replace(" ", "").replace("-", "").isdigit() and len(r) >= 10 and not r.startswith("-"))


class Broadcaster:
    def __init__(self, registry, manager, on_event):
        self.reg = registry
        self.mgr = manager
        self.on_event = on_event
        self.tasks = {}

    def _emit(self, bid):
        self.on_event({"type": "broadcast", "id": bid})

    def start_running(self):
        for b in self.reg.broadcasts():
            if b["status"] == "running":
                self.launch(b["id"])

    def launch(self, bid):
        t = self.tasks.get(bid)
        if t and not t.done():
            return
        self.tasks[bid] = asyncio.create_task(self._run(bid))

    async def stop(self, bid, status="stopped", detail=""):
        self.reg.broadcast_set(bid, status=status, detail=detail)
        t = self.tasks.pop(bid, None)
        if t:
            t.cancel()
            try:
                await t
            except (asyncio.CancelledError, Exception):
                pass
        self._emit(bid)

    async def stop_all(self):
        for bid in list(self.tasks):
            t = self.tasks.pop(bid, None)
            if t:
                t.cancel()
                try:
                    await t
                except (asyncio.CancelledError, Exception):
                    pass

    async def _send_one(self, acc_id, ref, text):
        if ref.startswith("@") or not _is_phone(ref):
            await self.mgr.send(acc_id, ref.lstrip("@") if ref.startswith("@") else ref, text=text)
        else:
            card = await self.mgr.resolve(acc_id, ref)   # телефон: заносим в контакты, берём id
            await self.mgr.send(acc_id, card["id"], text=text)

    async def _run(self, bid):
        try:
            while True:
                b = self.reg.broadcast(bid)
                if not b or b["status"] != "running":
                    return
                acc = self.reg.account(b["account_id"])
                if not acc:
                    await self.stop(bid, "stopped", "аккаунт удалён")
                    return
                if acc["state"] != "online":
                    if not acc["enabled"]:
                        await self.stop(bid, "paused", "аккаунт выключен")
                        return
                    await asyncio.sleep(10)
                    continue
                if self.reg.sent_last_24h(b["account_id"]) >= b["daily_cap"]:
                    self.reg.broadcast_set(bid, status="paused", detail="дневной лимит, продолжу через час")
                    self._emit(bid)
                    await asyncio.sleep(3600)
                    if self.reg.broadcast(bid)["status"] == "paused":
                        self.reg.broadcast_set(bid, status="running", detail="")
                    continue
                t = self.reg.next_target(bid)
                if not t:
                    await self.stop(bid, "done", "")
                    return
                text = random.choice(b["texts"])
                try:
                    if b["dry_run"]:
                        self.reg.target_set(t["id"], "sent", "dry-run")
                    else:
                        await self._send_one(b["account_id"], t["ref"], text)
                        self.reg.target_set(t["id"], "sent", "")
                        self.reg.log(b["account_id"], "broadcast_sent", t["ref"])
                except errors.FloodWaitError as e:
                    if e.seconds <= 3600:
                        self.reg.broadcast_set(bid, detail="FloodWait %sс, жду" % e.seconds)
                        self._emit(bid)
                        await asyncio.sleep(e.seconds + 5)
                        continue
                    await self.stop(bid, "paused", "FloodWait %sс, пауза" % e.seconds)
                    return
                except errors.PeerFloodError:
                    await self.stop(bid, "paused", "PeerFlood: Telegram ограничил рассылку с этого аккаунта")
                    return
                except SKIP as e:
                    self.reg.target_set(t["id"], "failed", type(e).__name__)
                except Exception as e:  # noqa: BLE001
                    log.warning("рассылка #%s, цель %s: %r", bid, t["ref"], e)
                    self.reg.target_set(t["id"], "failed", "%s" % type(e).__name__)
                self._emit(bid)
                lo, hi = b["pace_min"], b["pace_max"]
                await asyncio.sleep(random.uniform(min(lo, hi), max(lo, hi)) if not b["dry_run"] else 0.3)
        except asyncio.CancelledError:
            raise
        except Exception as e:  # noqa: BLE001
            log.exception("рассылка #%s упала: %r", bid, e)
            self.reg.broadcast_set(bid, status="paused", detail="сбой: %s" % type(e).__name__)
            self._emit(bid)
