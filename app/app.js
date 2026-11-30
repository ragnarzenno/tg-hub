'use strict';
const $ = (id) => document.getElementById(id);
const el = (tag, cls, text) => {
  const n = document.createElement(tag);
  if (cls) n.className = cls;
  if (text !== undefined) n.textContent = text;
  return n;
};

const S = { token: localStorage.getItem('hub_token') || '', accounts: [], acc: null, peer: null, view: '', file: null, ws: null };
const STATE_RU = { off: 'выключен', connecting: 'подключается', online: 'в сети', error: 'нет связи', dead: 'сессия мертва' };

async function api(path, opt = {}) {
  const headers = { Authorization: 'Bearer ' + S.token };
  if (opt.json) { headers['Content-Type'] = 'application/json'; opt.body = JSON.stringify(opt.json); }
  const r = await fetch('/api' + path, { method: opt.method || (opt.body ? 'POST' : 'GET'), headers, body: opt.body });
  if (r.status === 401) { logout(); throw new Error('нужен ключ доступа'); }
  if (opt.blob) { if (!r.ok) throw new Error('файл не получен'); return r.blob(); }
  const d = await r.json();
  if (!d.ok) throw new Error(d.error);
  return d;
}

const fmtTime = (ts) => {
  if (!ts) return '';
  const d = new Date(ts * 1000), now = new Date();
  const hm = d.toLocaleTimeString('ru', { hour: '2-digit', minute: '2-digit' });
  return d.toDateString() === now.toDateString() ? hm : d.toLocaleDateString('ru', { day: '2-digit', month: '2-digit' }) + ' ' + hm;
};
const MEDIA_RU = { photo: 'Фото', voice: 'Голосовое', round: 'Кружок', video: 'Видео', sticker: 'Стикер', audio: 'Аудио', file: 'Файл' };
const pane = (p) => { $('shell').dataset.pane = p; };

// ---------- вход
function logout() {
  S.token = ''; localStorage.removeItem('hub_token');
  if (S.ws) S.ws.close();
  $('shell').hidden = true; $('login').hidden = false;
}
$('loginForm').onsubmit = async (e) => {
  e.preventDefault();
  S.token = $('token').value.trim();
  try { await start(); localStorage.setItem('hub_token', S.token); $('token').value = ''; }
  catch (x) { $('loginErr').textContent = x.message; }
};

async function start() {
  await loadAccounts();
  $('login').hidden = true; $('shell').hidden = false;
  connectWs();
  refreshBadge();
}

// ---------- аккаунты
async function loadAccounts() {
  const d = await api('/accounts');
  S.accounts = d.accounts;
  const box = $('accountList');
  box.replaceChildren();
  if (!d.accounts.length) box.append(el('div', 'empty', 'В реестре нет аккаунтов'));
  let project = null;
  for (const a of d.accounts) {
    if (a.project !== project) {
      project = a.project;
      const h = el('div', 'project');
      h.append(el('span', '', project || 'Без набора'));
      if (project) {
        const on = el('button', '', 'подгрузить'), off = el('button', '', 'убрать');
        on.onclick = () => projectAct(project, 'load');
        off.onclick = () => projectAct(project, 'unload');
        h.append(on, off);
      }
      box.append(h);
    }
    const row = el('div', 'row acc' + (S.acc === a.id && S.view === 'acc' ? ' sel' : ''));
    const who = el('div', 'who');
    who.append(el('b', '', a.label || a.name || '+' + a.phone));
    who.append(el('small', '', (a.username ? '@' + a.username + ' · ' : '') + STATE_RU[a.state] + (a.error && a.state !== 'online' ? ': ' + a.error : '')));
    const tg = el('button', 'toggle', a.enabled ? 'убрать' : 'подгрузить');
    tg.onclick = async (e) => { e.stopPropagation(); await act(() => api('/accounts/' + a.id + (a.enabled ? '/unload' : '/load'), { method: 'POST' })); };
    row.append(el('span', 'dot ' + a.state), who, tg);
    row.onclick = () => openAccount(a.id);
    box.append(row);
  }
}
async function act(fn) {
  try { await fn(); await loadAccounts(); } catch (x) { alert(x.message); }
}
const projectAct = (p, what) => act(() => api('/projects/' + encodeURIComponent(p) + '/' + what, { method: 'POST' }));

// ---------- диалоги
async function openAccount(id) {
  S.acc = id; S.view = 'acc'; S.peer = null;
  const a = S.accounts.find((x) => x.id === id);
  $('dialogsTitle').textContent = a.label || a.name || '+' + a.phone;
  $('openInbox').classList.remove('sel');
  loadAccounts(); pane('dialogs'); clearChat();
  const box = $('dialogList');
  box.replaceChildren(el('div', 'empty', 'Загрузка'));
  try {
    const d = await api('/accounts/' + id + '/dialogs');
    if (S.acc !== id || S.view !== 'acc') return;
    box.replaceChildren();
    if (!d.dialogs.length) box.append(el('div', 'empty', 'Диалогов нет'));
    for (const g of d.dialogs) box.append(dialogRow(id, g.id, g.title, (g.last_out ? 'Вы: ' : '') + (MEDIA_RU[g.last] || g.last), g.date, g.unread));
  } catch (x) { box.replaceChildren(el('div', 'empty', x.message)); }
}
function dialogRow(accId, peer, title, sub, date, unread, tag) {
  const row = el('button', 'row dlg');
  const who = el('div', 'who');
  who.append(el('b', '', title || String(peer)));
  if (tag) who.append(el('span', 'tag', tag));
  who.append(el('small', '', sub || ''));
  row.append(who, el('time', '', fmtTime(date)));
  if (unread) row.append(el('i', '', String(unread)));
  row.dataset.key = accId + ':' + peer;
  row.onclick = () => openChat(accId, peer, title);
  return row;
}

// ---------- общий ящик
$('openInbox').onclick = openInbox;
async function openInbox() {
  S.view = 'inbox'; S.peer = null;
  $('dialogsTitle').textContent = 'Входящие';
  $('openInbox').classList.add('sel');
  loadAccounts(); pane('dialogs'); clearChat();
  const box = $('dialogList');
  try {
    const d = await api('/inbox?limit=200');
    if (S.view !== 'inbox') return;
    box.replaceChildren();
    if (!d.items.length) box.append(el('div', 'empty', 'Пока пусто'));
    const seen = new Set();
    for (const m of d.items) {       // по одному ряду на чат, сверху самое свежее
      const key = m.account_id + ':' + m.chat_id;
      if (seen.has(key)) continue;
      seen.add(key);
      const n = d.items.filter((x) => x.account_id === m.account_id && x.chat_id === m.chat_id && !x.seen).length;
      const tag = (m.project ? m.project + ' · ' : '') + (m.label || m.account_name || '+' + m.phone);
      const sub = (m.chat_kind !== 'user' && m.sender ? m.sender + ': ' : '') + (m.text || MEDIA_RU[m.media] || m.media);
      box.append(dialogRow(m.account_id, m.chat_id, m.chat_title, sub, m.date, n, tag));
    }
  } catch (x) { box.replaceChildren(el('div', 'empty', x.message)); }
}
async function refreshBadge() {
  try {
    const d = await api('/inbox?unseen=1&limit=500');
    $('inboxBadge').hidden = !d.items.length;
    $('inboxBadge').textContent = d.items.length;
  } catch (x) { /* покажется при следующем событии */ }
}

// ---------- чат
function clearChat() {
  $('chatTitle').textContent = ''; $('chatSub').textContent = '';
  $('messages').replaceChildren(); $('composer').hidden = true; $('markRead').hidden = true; setFile(null);
}
async function openChat(accId, peer, title) {
  S.acc = accId; S.peer = peer;
  const a = S.accounts.find((x) => x.id === accId);
  $('chatTitle').textContent = title || String(peer);
  $('chatSub').textContent = 'от имени: ' + (a ? (a.label || a.name || '+' + a.phone) : accId);
  $('composer').hidden = false; $('markRead').hidden = false;
  pane('chat');
  const box = $('messages');
  box.replaceChildren(el('div', 'empty', 'Загрузка'));
  try {
    const d = await api(`/accounts/${accId}/chats/${peer}/messages`);
    if (S.peer !== peer || S.acc !== accId) return;
    box.replaceChildren();
    if (d.messages.length >= 50) box.append(moreBtn());
    for (const m of d.messages) box.append(bubble(m));
    box.scrollTop = box.scrollHeight;
  } catch (x) { box.replaceChildren(el('div', 'empty', x.message)); }
}
function moreBtn() {
  const b = el('button', 'more', 'Показать раньше');
  b.onclick = async () => {
    const box = $('messages'), first = box.querySelector('.msg');
    if (!first) return;
    const d = await api(`/accounts/${S.acc}/chats/${S.peer}/messages?before=${first.dataset.id}`);
    const h = box.scrollHeight;
    b.after(...d.messages.map(bubble));
    if (d.messages.length < 50) b.remove();
    box.scrollTop = box.scrollHeight - h;
  };
  return b;
}
function bubble(m) {
  const n = el('div', 'msg' + (m.out ? ' out' : '') + (m.service ? ' service' : ''));
  n.dataset.id = m.id;
  if (m.service) { n.textContent = 'служебное сообщение'; return n; }
  if (m.sender) n.append(el('div', 'from', m.sender));
  const acc = S.acc, peer = S.peer;
  const url = (thumb) => `/accounts/${acc}/chats/${peer}/media/${m.id}` + (thumb ? '?thumb=1' : '');
  if (m.media === 'photo') {
    const img = el('img'); img.alt = 'Фото';
    api(url(true), { blob: true }).then((b) => { img.src = URL.createObjectURL(b); }).catch(() => { img.replaceWith(el('span', 'media', 'Фото не загрузилось')); });
    img.onclick = () => openMedia(url(false));
    n.append(img);
  } else if (m.media === 'voice' || m.media === 'audio') {
    const b = el('button', 'media', (MEDIA_RU[m.media]) + ': слушать');
    b.onclick = async () => {
      b.disabled = true;
      try { const au = el('audio'); au.controls = true; au.src = URL.createObjectURL(await api(url(false), { blob: true })); b.replaceWith(au); }
      catch (x) { b.disabled = false; alert(x.message); }
    };
    n.append(b);
  } else if (m.media) {
    const b = el('button', 'media', (MEDIA_RU[m.media] || m.media) + (m.file_name ? ': ' + m.file_name : '') + ' (открыть)');
    b.onclick = () => openMedia(url(false), m.file_name);
    n.append(b);
  }
  if (m.text) n.append(document.createTextNode(m.text));
  n.append(el('time', '', fmtTime(m.date)));
  return n;
}
async function openMedia(path, name) {
  try {
    const u = URL.createObjectURL(await api(path, { blob: true }));
    const a = el('a'); a.href = u; a.target = '_blank';
    if (name) a.download = name;
    a.click();
  } catch (x) { alert(x.message); }
}

// ---------- отправка
function setFile(f) {
  S.file = f; $('file').value = '';
  const chip = $('fileChip');
  chip.hidden = !f;
  if (f) {
    chip.replaceChildren(document.createTextNode('Файл: ' + f.name));
    const x = el('button', '', 'убрать'); x.type = 'button'; x.onclick = () => setFile(null);
    chip.append(x);
  }
}
$('file').onchange = (e) => { if (e.target.files[0]) setFile(e.target.files[0]); };
$('text').oninput = (e) => { e.target.style.height = 'auto'; e.target.style.height = e.target.scrollHeight + 'px'; };
$('text').onkeydown = (e) => { if (e.key === 'Enter' && !e.shiftKey && !matchMedia('(max-width: 860px)').matches) { e.preventDefault(); $('composer').requestSubmit(); } };
$('composer').onsubmit = async (e) => {
  e.preventDefault();
  const text = $('text').value.trim();
  if (!text && !S.file) return;
  $('sendBtn').disabled = true;
  try {
    const path = `/accounts/${S.acc}/chats/${S.peer}/send`;
    if (S.file) {
      const fd = new FormData(); fd.append('text', text); fd.append('file', S.file);
      await api(path, { body: fd });
    } else {
      await api(path, { json: { text } });
    }
    $('text').value = ''; $('text').style.height = 'auto'; setFile(null);
  } catch (x) { alert(x.message); }
  $('sendBtn').disabled = false;
};
$('markRead').onclick = async () => {
  try { await api(`/accounts/${S.acc}/chats/${S.peer}/read`, { method: 'POST' }); refreshBadge(); } catch (x) { alert(x.message); }
};
document.querySelectorAll('.back').forEach((b) => { b.onclick = () => pane(b.dataset.to); });

// ---------- события ядра
function connectWs() {
  const ws = new WebSocket((location.protocol === 'https:' ? 'wss://' : 'ws://') + location.host + '/ws');
  S.ws = ws;
  ws.onopen = () => ws.send(S.token);
  ws.onmessage = (e) => {
    const ev = JSON.parse(e.data);
    if (ev.type === 'hello') $('conn').classList.add('on');
    if (ev.type === 'account' || ev.type === 'accounts') loadAccounts();
    if (ev.type === 'inbox') { refreshBadge(); if (S.view === 'inbox' && !S.peer) openInbox(); }
    if (ev.type === 'message' && ev.account_id === S.acc && String(ev.chat_id) === String(S.peer)) {
      const box = $('messages');
      if (!box.querySelector(`.msg[data-id="${ev.message.id}"]`)) {
        const stick = box.scrollHeight - box.scrollTop - box.clientHeight < 80;
        box.append(bubble(ev.message));
        if (stick) box.scrollTop = box.scrollHeight;
      }
    }
  };
  ws.onclose = () => { $('conn').classList.remove('on'); if (S.token) setTimeout(connectWs, 3000); };
}

if ('serviceWorker' in navigator) navigator.serviceWorker.register('sw.js').catch(() => {});
if (S.token) start().catch(() => { $('login').hidden = false; }); else $('login').hidden = false;
