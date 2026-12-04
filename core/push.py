"""Пуши FCM (Android): хранилище токенов устройств и отправитель.

Сервисный ключ Firebase берётся из HUB_FCM_SA или <data_dir>/fcm-service-account.json.
Без ключа или без google-auth отправка молча выключена (ядро работает как прежде).
"""
import asyncio
import json
import logging
import os
import time

import aiohttp

log = logging.getLogger("hub.push")

FCM_SCOPE = "https://www.googleapis.com/auth/firebase.messaging"


class DeviceStore:
    """Токены устройств для пушей: {token: {"platform", "scope", "ts"}}.

    scope — область ключа, которым устройство зарегистрировалось (None мастер,
    строка проект), чтобы слать пуш только по своим аккаунтам.
    """

    def __init__(self, path):
        self.path = path
        self.data = {}
        try:
            with open(path, encoding="utf-8") as f:
                self.data = json.load(f)
        except FileNotFoundError:
            pass
        except Exception as e:
            log.error("не прочитал %s: %s", path, e)

    def _save(self):
        tmp = self.path + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.data, f, ensure_ascii=False)
        os.replace(tmp, self.path)

    def add(self, token, platform, scope):
        self.data[token] = {"platform": platform, "scope": scope, "ts": int(time.time())}
        self._save()

    def remove(self, token):
        if self.data.pop(token, None) is not None:
            self._save()

    def tokens_for(self, proj):
        """Кому положено это событие. proj — проект аккаунта события (None если
        проектов нет/не нашли). Мастер-токены (scope None) получают всё; токен
        проекта — только события своего проекта."""
        out = []
        for tok, meta in self.data.items():
            sc = meta.get("scope")
            if sc is None or sc == proj:
                out.append(tok)
        return out


class Fcm:
    """Минимальный отправитель FCM HTTP v1. OAuth-токен берётся из сервисного ключа
    через google-auth; и ключ, и библиотека опциональны."""

    def __init__(self, sa_path):
        self.sa_path = sa_path
        self.project_id = None
        self._creds = None
        self.ready = False
        try:
            from google.oauth2 import service_account
            with open(sa_path, encoding="utf-8") as f:
                self.project_id = json.load(f)["project_id"]
            self._creds = service_account.Credentials.from_service_account_file(sa_path, scopes=[FCM_SCOPE])
            self.ready = True
            log.info("FCM готов, проект %s", self.project_id)
        except FileNotFoundError:
            log.info("нет сервисного ключа FCM (%s) — пуши выключены", sa_path)
        except ImportError:
            log.warning("нет google-auth — пуши FCM выключены (pip install google-auth)")
        except Exception as e:
            log.error("FCM не инициализирован: %s", e)

    def _access_token(self):
        from google.auth.transport.requests import Request
        if not self._creds.valid:
            self._creds.refresh(Request())
        return self._creds.token

    async def send(self, tokens, title, body, data=None):
        """Шлёт уведомление на список токенов. Возвращает мёртвые токены (на удаление)."""
        if not self.ready or not tokens:
            return []
        try:
            access = await asyncio.get_event_loop().run_in_executor(None, self._access_token)
        except Exception as e:
            log.error("не получил OAuth-токен FCM: %s", e)
            return []
        url = "https://fcm.googleapis.com/v1/projects/%s/messages:send" % self.project_id
        headers = {"Authorization": "Bearer %s" % access, "Content-Type": "application/json"}
        dead = []
        async with aiohttp.ClientSession() as s:
            for tok in tokens:
                msg = {"message": {
                    "token": tok,
                    "notification": {"title": title, "body": body},
                    "android": {"priority": "high"},
                }}
                if data:
                    msg["message"]["data"] = {k: str(v) for k, v in data.items() if v is not None}
                try:
                    async with s.post(url, headers=headers, json=msg, timeout=20) as r:
                        if r.status >= 400:
                            txt = await r.text()
                            if r.status == 404 or "UNREGISTERED" in txt or "InvalidRegistration" in txt:
                                dead.append(tok)  # токен мёртв — удалим
                            else:
                                log.warning("FCM %s: %s", r.status, txt[:200])
                except Exception as e:
                    log.warning("FCM отправка не удалась: %s", e)
        return dead
