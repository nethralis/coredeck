const DEFAULT_WS_URL = 'ws://127.0.0.1:51820/ws/browser-ext';

let ws = null;
let reconnectTimer = null;
let currentState = { connected: false, lastError: null, browserName: 'Helium / Chromium' };

function detectBrowserName() {
  const ua = navigator.userAgent || '';
  if (ua.includes('Helium')) return 'Helium';
  if (ua.includes('Edg/')) return 'Edge';
  if (ua.includes('Brave')) return 'Brave';
  return 'Helium / Chrome';
}

async function getConfig() {
  const data = await chrome.storage.local.get(['token', 'wsUrl', 'browserName']);
  return {
    token: (data.token || '').trim(),
    wsUrl: (data.wsUrl || DEFAULT_WS_URL).trim(),
    browserName: (data.browserName || detectBrowserName()).trim()
  };
}

async function connectWs() {
  if (ws && (ws.readyState === WebSocket.OPEN || ws.readyState === WebSocket.CONNECTING)) {
    return;
  }

  const cfg = await getConfig();
  currentState.browserName = cfg.browserName;
  if (!cfg.token) {
    currentState = { connected: false, lastError: 'Token belum diisi', browserName: cfg.browserName };
    return;
  }

  // Strictly allow only localhost ws://127.0.0.1
  if (!cfg.wsUrl.startsWith('ws://127.0.0.1:') && !cfg.wsUrl.startsWith('ws://localhost:')) {
    currentState = { connected: false, lastError: 'Hanya localhost 127.0.0.1 yang diizinkan', browserName: cfg.browserName };
    return;
  }

  const fullUrl = `${cfg.wsUrl}?token=${encodeURIComponent(cfg.token)}&browser=${encodeURIComponent(cfg.browserName)}`;
  try {
    ws = new WebSocket(fullUrl);
  } catch (err) {
    currentState = { connected: false, lastError: String(err), browserName: cfg.browserName };
    scheduleReconnect();
    return;
  }

  ws.onopen = () => {
    currentState = { connected: true, lastError: null, browserName: cfg.browserName };
    try {
      ws.send(JSON.stringify({ type: 'hello', browser: cfg.browserName, version: '0.14.0' }));
    } catch (_) {}
  };

  ws.onmessage = async (event) => {
    let msg;
    try {
      msg = JSON.parse(event.data);
    } catch (_) {
      return;
    }
    const reqId = msg?.reqId || msg?.id;
    const command = msg?.command;
    const payload = msg?.payload || {};
    if (!reqId || !command) return;

    try {
      const result = await withTimeout(handleCommand(command, payload), 4500);
      sendResponse(reqId, { ok: true, ...result }, msg?.id);
    } catch (err) {
      sendResponse(reqId, { ok: false, error: err?.message || String(err) }, msg?.id);
    }
  };

  ws.onerror = () => {
    currentState = { connected: false, lastError: 'Gagal terhubung ke CoreDeck Agent (127.0.0.1:51820)', browserName: cfg.browserName };
  };

  ws.onclose = () => {
    ws = null;
    currentState = { ...currentState, connected: false };
    scheduleReconnect();
  };
}

function withTimeout(promise, ms) {
  return new Promise((resolve, reject) => {
    const timer = setTimeout(() => {
      reject(new Error('Tab target tidak merespons tepat waktu. Pastikan halaman sudah selesai dimuat.'));
    }, ms);
    Promise.resolve(promise).then(
      (val) => {
        clearTimeout(timer);
        resolve(val);
      },
      (err) => {
        clearTimeout(timer);
        reject(err);
      }
    );
  });
}

function sendResponse(reqId, body, legacyId) {
  if (!ws || ws.readyState !== WebSocket.OPEN) return;
  try {
    const out = { reqId, id: legacyId ?? reqId, ...body };
    ws.send(JSON.stringify(out));
  } catch (_) {}
}

function scheduleReconnect() {
  if (reconnectTimer) clearTimeout(reconnectTimer);
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    connectWs();
  }, 5000);
}

async function resolveTargetTab(tabId) {
  if (typeof tabId === 'number') {
    return await chrome.tabs.get(tabId);
  }
  const tabs = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
  if (!tabs || tabs.length === 0) throw new Error('Tidak ada tab aktif.');
  return tabs[0];
}

async function handleCommand(command, payload) {
  switch (command) {
    case 'list_tabs': {
      const tabs = await chrome.tabs.query({});
      return {
        tabs: tabs.map((t) => ({
          id: t.id,
          windowId: t.windowId,
          title: t.title || '(Tanpa judul)',
          url: t.url || '',
          active: !!t.active,
          pinned: !!t.pinned,
          audible: !!t.audible
        }))
      };
    }

    case 'switch_tab': {
      const tabId = Number(payload.tabId);
      if (!Number.isFinite(tabId)) throw new Error('tabId tidak valid');
      const tab = await chrome.tabs.update(tabId, { active: true });
      if (tab && tab.windowId) {
        await chrome.windows.update(tab.windowId, { focused: true });
      }
      return { tabId };
    }

    case 'close_tab': {
      const tab = await resolveTargetTab(payload.tabId);
      await chrome.tabs.remove(tab.id);
      return { closedTabId: tab.id };
    }

    case 'dom_action': {
      const tab = await resolveTargetTab(payload.tabId);
      if (!tab.url || (!tab.url.startsWith('http://') && !tab.url.startsWith('https://'))) {
        throw new Error('Halaman internal browser tidak bisa dikontrol DOM.');
      }
      if (tab.status && tab.status !== 'complete') {
        throw new Error('Halaman tab masih dimuat, tunggu selesai dulu.');
      }
      const res = await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: injectedDomAction,
        args: [payload]
      });
      return res?.[0]?.result || { acted: true };
    }

    case 'extract_page': {
      const tab = await resolveTargetTab(payload.tabId);
      if (!tab.url || (!tab.url.startsWith('http://') && !tab.url.startsWith('https://'))) {
        throw new Error('Halaman internal tidak bisa dirangkum.');
      }
      if (tab.status && tab.status !== 'complete') {
        throw new Error('Halaman masih dimuat, coba lagi sebentar.');
      }
      const res = await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: () => {
          const title = document.title || '';
          const url = location.href;
          const main = document.querySelector('article, main, [role="main"]') || document.body;
          const raw = (main?.innerText || '').replace(/\n{3,}/g, '\n\n').trim();
          return { title, url, text: raw.slice(0, 4000) };
        }
      });
      return res?.[0]?.result || { title: tab.title, url: tab.url, text: '' };
    }

    case 'whatsapp_read': {
      const waTabs = await chrome.tabs.query({ url: 'https://web.whatsapp.com/*' });
      if (!waTabs || waTabs.length === 0) {
        throw new Error('Buka tab WhatsApp Web di Helium dulu.');
      }
      const waTab = waTabs[0];
      if (waTab.status && waTab.status !== 'complete') {
        throw new Error('WhatsApp Web masih loading, tunggu sebentar lalu refresh.');
      }
      const res = await chrome.scripting.executeScript({
        target: { tabId: waTab.id },
        func: injectedWhatsAppRead
      });
      return res?.[0]?.result || { chatName: null, messages: [] };
    }

    case 'whatsapp_send': {
      const text = String(payload.text || '').trim();
      if (!text) throw new Error('Teks pesan kosong.');
      const waTabs = await chrome.tabs.query({ url: 'https://web.whatsapp.com/*' });
      if (!waTabs || waTabs.length === 0) {
        throw new Error('Buka tab WhatsApp Web di Helium dulu.');
      }
      const waTab = waTabs[0];
      if (waTab.status && waTab.status !== 'complete') {
        throw new Error('WhatsApp Web masih loading, tunggu sebentar.');
      }
      const res = await chrome.scripting.executeScript({
        target: { tabId: waTab.id },
        func: injectedWhatsAppSend,
        args: [text]
      });
      const out = res?.[0]?.result;
      if (!out || !out.sent) {
        throw new Error(out?.error || 'Gagal mengirim pesan di WhatsApp Web.');
      }
      return out;
    }

    default:
      throw new Error(`Command '${command}' tidak dikenali.`);
  }
}

function injectedDomAction(payload) {
  const action = String(payload?.action || '').toLowerCase();

  const isVisible = (el) => {
    if (!el) return false;
    const r = el.getBoundingClientRect();
    return r.width > 4 && r.height > 4 && getComputedStyle(el).visibility !== 'hidden';
  };

  if (action === 'scroll_down') {
    window.scrollBy({ top: Math.round(window.innerHeight * 0.72), behavior: 'smooth' });
    return { message: 'Scroll turun' };
  }
  if (action === 'scroll_up') {
    window.scrollBy({ top: -Math.round(window.innerHeight * 0.72), behavior: 'smooth' });
    return { message: 'Scroll naik' };
  }

  if (action === 'play_pause') {
    const ytBtn = document.querySelector('button.ytp-play-button');
    if (isVisible(ytBtn)) {
      ytBtn.click();
      return { message: 'Toggle Play/Pause YouTube' };
    }
    const media = document.querySelector('video, audio');
    if (media) {
      if (media.paused) media.play(); else media.pause();
      return { message: media.paused ? 'Paused' : 'Playing' };
    }
    return { message: 'Tidak ada pemutar media di halaman ini' };
  }

  if (action === 'like') {
    const selectors = [
      'like-button-view-model button',
      'button[aria-label*="like this video" i]',
      'button[aria-label*="Suka" i]',
      '[data-e2e="like-icon"]',
      '[data-testid="like"]',
      'button[aria-label*="Like" i]'
    ];
    for (const sel of selectors) {
      const btn = document.querySelector(sel);
      if (isVisible(btn)) {
        btn.click();
        return { message: 'Tombol Like diklik' };
      }
    }
    return { message: 'Tombol Like tidak ditemukan' };
  }

  if (action === 'next') {
    const selectors = [
      'a.ytp-next-button',
      'button[aria-label*="Next" i]',
      'button[aria-label*="Berikutnya" i]',
      '[data-e2e="arrow-right"]',
      'button[data-e2e="nav-down"]'
    ];
    for (const sel of selectors) {
      const btn = document.querySelector(sel);
      if (isVisible(btn)) {
        btn.click();
        return { message: 'Next diklik' };
      }
    }
    window.scrollBy({ top: window.innerHeight, behavior: 'smooth' });
    return { message: 'Lanjut ke item berikutnya' };
  }

  if (action === 'prev') {
    const selectors = [
      'a.ytp-prev-button',
      'button[aria-label*="Previous" i]',
      'button[aria-label*="Sebelumnya" i]',
      'button[data-e2e="nav-up"]'
    ];
    for (const sel of selectors) {
      const btn = document.querySelector(sel);
      if (isVisible(btn)) {
        btn.click();
        return { message: 'Previous diklik' };
      }
    }
    history.back();
    return { message: 'Kembali ke halaman sebelumnya' };
  }

  if (action === 'click_video') {
    const idx = Math.max(1, Number(payload?.index || 1)) - 1;
    const cards = Array.from(document.querySelectorAll(
      'ytd-rich-item-renderer a#video-title-link, ytd-video-renderer a#video-title, ytd-compact-video-renderer a#thumbnail, a[href*="/watch?v="]'
    )).filter(isVisible);
    if (cards[idx]) {
      cards[idx].click();
      return { message: `Membuka video #${idx + 1}` };
    }
    return { message: `Video #${idx + 1} tidak ditemukan` };
  }

  if (action === 'click_text') {
    const q = String(payload?.text || '').trim().toLowerCase();
    if (!q) return { message: 'Target teks kosong' };
    const candidates = Array.from(document.querySelectorAll('a, button, [role="button"], input[type="submit"]')).filter(isVisible);
    const match = candidates.find((el) => {
      const t = ((el.innerText || el.getAttribute('aria-label') || el.getAttribute('title') || '')).toLowerCase();
      return t.includes(q);
    });
    if (match) {
      match.click();
      return { message: `Mengklik "${(match.innerText || match.getAttribute('aria-label') || q).trim().slice(0, 40)}"` };
    }
    return { message: `Elemen "${q}" tidak ditemukan` };
  }

  return { message: `Aksi ${action} selesai` };
}

function injectedWhatsAppRead() {
  const headerEl = document.querySelector('#main header span[dir="auto"], #main header [title]');
  const chatName = (headerEl?.innerText || headerEl?.getAttribute('title') || 'Chat Aktif').trim();

  const rows = Array.from(document.querySelectorAll('#main div.message-in, #main div.message-out'));
  const slice = rows.slice(-15);
  const messages = slice.map((row) => {
    const outgoing = row.classList.contains('message-out');
    const textEl = row.querySelector('span.selectable-text');
    const text = (textEl?.innerText || '').trim();
    const metaEl = row.querySelector('div[data-pre-plain-text]');
    const pre = metaEl?.getAttribute('data-pre-plain-text') || '';
    const senderMatch = pre.match(/\]\s*([^:]+):/);
    const timeMatch = pre.match(/\[([^\]]+)\]/);
    return {
      outgoing,
      sender: outgoing ? 'Kamu' : (senderMatch ? senderMatch[1].trim() : chatName),
      time: timeMatch ? timeMatch[1].trim() : '',
      text
    };
  }).filter((m) => m.text.length > 0);

  return { chatName, messages };
}

function injectedWhatsAppSend(text) {
  const input = document.querySelector('#main footer div[contenteditable="true"][role="textbox"], #main footer div[contenteditable="true"]');
  if (!input) {
    return { sent: false, error: 'Buka dulu satu chat di WhatsApp Web sebelum membalas.' };
  }
  input.focus();
  document.execCommand('selectAll', false, null);
  document.execCommand('insertText', false, text);
  input.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertText', data: text }));

  setTimeout(() => {
    const sendBtn = document.querySelector('#main footer button[aria-label*="Send" i], #main footer button[aria-label*="Kirim" i], #main footer span[data-icon="send"]')?.closest('button');
    if (sendBtn) {
      sendBtn.click();
    } else {
      input.dispatchEvent(new KeyboardEvent('keydown', { key: 'Enter', code: 'Enter', keyCode: 13, bubbles: true }));
    }
  }, 120);

  return { sent: true, text };
}

// Keepalive alarm (1 min) to wake MV3 service worker cleanly if disconnected
chrome.alarms.create('coredeck_keepalive', { periodInMinutes: 1 });
chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === 'coredeck_keepalive') connectWs();
});

chrome.runtime.onMessage.addListener((req, _sender, sendResponseCb) => {
  if (req?.type === 'get_status') {
    getConfig().then((cfg) => sendResponseCb({ ...currentState, hasToken: !!cfg.token, wsUrl: cfg.wsUrl }));
    return true;
  }
  if (req?.type === 'reconnect') {
    if (ws) {
      try { ws.close(); } catch (_) {}
      ws = null;
    }
    connectWs().then(() => sendResponseCb({ ok: true }));
    return true;
  }
});

chrome.runtime.onStartup.addListener(connectWs);
chrome.runtime.onInstalled.addListener(connectWs);
connectWs();
