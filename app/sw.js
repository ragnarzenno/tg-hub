// Нужен только для установки как приложения. Ничего не кэширует: переписка всегда берётся из ядра.
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil(self.clients.claim()));
self.addEventListener('fetch', () => {});
