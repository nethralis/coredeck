const DEFAULT_WS_URL = 'ws://127.0.0.1:51820/ws/browser-ext';
const EXTENSION_VERSION = '0.17.0';
const COMMAND_TIMEOUT_MS = 10000;
const RECONNECT_DELAY_MS = 1500;
const KEEPALIVE_PING_MS = 20000;

let ws = null;
let reconnectTimer = null;
let keepAliveInterval = null;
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

function startKeepAliveLoop() {
  if (keepAliveInterval) return;
  keepAliveInterval = setInterval(() => {
    if (ws && ws.readyState === WebSocket.OPEN) {
      try {
        ws.send(JSON.stringify({ type: 'ping', ts: Date.now() }));
      } catch (_) {
        try { ws.close(); } catch (_) {}
        ws = null;
        scheduleReconnect();
      }
    } else if (!ws || ws.readyState === WebSocket.CLOSED) {
      connectWs();
    }
  }, KEEPALIVE_PING_MS);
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

  // Strictly allow only localhost ws://127.0.0.1 or ws://localhost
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
    startKeepAliveLoop();
    try {
      ws.send(JSON.stringify({ type: 'hello', browser: cfg.browserName, version: EXTENSION_VERSION }));
    } catch (_) {}
  };

  ws.onmessage = async (event) => {
    let msg;
    try {
      msg = JSON.parse(event.data);
    } catch (_) {
      return;
    }

    if (msg?.type === 'pong') return;
    if (msg?.type === 'ping') {
      try {
        if (ws && ws.readyState === WebSocket.OPEN) {
          ws.send(JSON.stringify({ type: 'pong', ts: Date.now() }));
        }
      } catch (_) {}
      return;
    }

    const reqId = msg?.reqId || msg?.id;
    const command = msg?.command;
    const payload = msg?.payload || {};
    if (!reqId || !command) return;

    try {
      const result = await withTimeout(handleCommand(command, payload), COMMAND_TIMEOUT_MS);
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
  }, RECONNECT_DELAY_MS);
}

async function resolveTargetTab(tabId) {
  if (typeof tabId === 'number' && Number.isFinite(tabId)) {
    return await chrome.tabs.get(tabId);
  }
  const tabs = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
  if (!tabs || tabs.length === 0) throw new Error('Tidak ada tab aktif.');
  return tabs[0];
}

async function getWindowTabsOrdered() {
  let tabs = await chrome.tabs.query({ lastFocusedWindow: true });
  if (!tabs || tabs.length === 0) {
    tabs = await chrome.tabs.query({});
  }
  return tabs.slice().sort((a, b) => (a.index ?? 0) - (b.index ?? 0));
}

async function handleCloseTabs(payload = {}) {
  // 1. Explicit tabId (direct close from Tabs UI or programmatic call)
  if (typeof payload.tabId === 'number' && Number.isFinite(payload.tabId)) {
    const tab = await chrome.tabs.get(payload.tabId);
    await chrome.tabs.remove(tab.id);
    return {
      closedTabId: tab.id,
      closedTabIds: [tab.id],
      closedCount: 1,
      closedTitles: [tab.title || ''],
      message: `Tab "${tab.title || tab.id}" ditutup.`
    };
  }

  // 2. Explicit name / title / URL query -> allows closing pinned tab when matched by name (unless allowPinned === false)
  const rawQuery = String(payload.query || payload.titleMatch || '').trim().toLowerCase();
  if (rawQuery) {
    const allowPinned = payload.allowPinned !== false;
    const windowTabs = await getWindowTabsOrdered();
    const allTabs = await chrome.tabs.query({});
    const searchOrder = [
      ...windowTabs,
      ...allTabs.filter((t) => !windowTabs.some((wt) => wt.id === t.id))
    ];
    const matches = searchOrder.filter((t) => {
      if (!allowPinned && t.pinned) return false;
      const hay = `${t.title || ''} ${t.url || ''}`.toLowerCase();
      return hay.includes(rawQuery);
    });
    if (matches.length === 0) {
      throw new Error(`Tab dengan nama "${payload.query || payload.titleMatch}" tidak ditemukan.`);
    }
    const targets = payload.closeAll ? matches : [matches[0]];
    const targetIds = targets.map((t) => t.id).filter((id) => typeof id === 'number');
    await chrome.tabs.remove(targetIds);
    return {
      closedTabId: targetIds[0],
      closedTabIds: targetIds,
      closedCount: targetIds.length,
      closedTitles: targets.map((t) => t.title || ''),
      message: targetIds.length === 1
        ? `Tab "${targets[0].title || rawQuery}" ditutup.`
        : `${targetIds.length} tab cocok "${rawQuery}" ditutup.`
    };
  }

  // 3. 1-based index or indices list -> skip pinned tabs by default so WhatsApp/pinned tabs stay safe!
  const rawIndices = [];
  if (Array.isArray(payload.indices)) {
    for (const v of payload.indices) {
      const n = Number(v);
      if (Number.isInteger(n) && n >= 1) rawIndices.push(n);
    }
  }
  if (payload.index !== undefined && payload.index !== null) {
    const n = Number(payload.index);
    if (Number.isInteger(n) && n >= 1) rawIndices.push(n);
  }

  if (rawIndices.length > 0) {
    const includePinned = payload.allowPinned === true || payload.includePinned === true;
    const ordered = await getWindowTabsOrdered();
    const pool = includePinned ? ordered : ordered.filter((t) => !t.pinned);
    const uniqueIndices = Array.from(new Set(rawIndices)).sort((a, b) => a - b);
    const targets = [];
    const missing = [];
    for (const oneBased of uniqueIndices) {
      const tab = pool[oneBased - 1];
      if (tab && typeof tab.id === 'number') {
        targets.push(tab);
      } else {
        missing.push(oneBased);
      }
    }
    if (targets.length === 0) {
      throw new Error(
        `Tab #${uniqueIndices.join(', #')} tidak ditemukan (hanya ada ${pool.length} tab non-pin di jendela aktif).`
      );
    }
    // Resolve ALL target tabIds first before removing so tab indices never shift!
    const targetIds = targets.map((t) => t.id);
    await chrome.tabs.remove(targetIds);
    const note = missing.length > 0 ? ` (tab #${missing.join(', #')} tidak ada)` : '';
    return {
      closedTabId: targetIds[0],
      closedTabIds: targetIds,
      closedCount: targetIds.length,
      closedTitles: targets.map((t) => t.title || ''),
      skippedPinned: !includePinned,
      message: `${targetIds.length} tab (#${uniqueIndices.filter((i) => !missing.includes(i)).join(', #')}) ditutup${note}.`
    };
  }

  // 4. Default: close active tab in lastFocusedWindow, protecting pinned tabs unless allowPinned === true
  const activeTab = await resolveTargetTab(undefined);
  if (activeTab.pinned && payload.allowPinned !== true) {
    throw new Error(`Tab aktif "${activeTab.title || 'Pinned Tab'}" di-pin dan dilindungi. Sebutkan nama tab jika benar-benar ingin menutupnya.`);
  }
  await chrome.tabs.remove(activeTab.id);
  return {
    closedTabId: activeTab.id,
    closedTabIds: [activeTab.id],
    closedCount: 1,
    closedTitles: [activeTab.title || ''],
    message: `Tab "${activeTab.title || 'aktif'}" ditutup.`
  };
}

async function handleCommand(command, payload) {
  switch (command) {
    case 'list_tabs': {
      const tabs = await chrome.tabs.query({});
      return {
        tabs: tabs.map((t) => ({
          id: t.id,
          windowId: t.windowId,
          index: t.index,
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

    case 'close_tab':
    case 'close_tabs': {
      return await handleCloseTabs(payload || {});
    }

    case 'auto_scroll': {
      const tab = await resolveTargetTab(payload.tabId);
      if (!tab.url || (!tab.url.startsWith('http://') && !tab.url.startsWith('https://'))) {
        throw new Error('Halaman internal browser tidak mendukung auto-scroll.');
      }
      const res = await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: injectedAutoScroll,
        args: [payload || {}]
      });
      return res?.[0]?.result || { active: false, message: 'Auto-scroll diperbarui.' };
    }

    case 'dom_action': {
      const tab = await resolveTargetTab(payload.tabId);
      if (!tab.url || (!tab.url.startsWith('http://') && !tab.url.startsWith('https://'))) {
        throw new Error('Halaman internal browser tidak bisa dikontrol DOM.');
      }
      if (tab.status && tab.status !== 'complete') {
        throw new Error('Halaman tab masih dimuat, tunggu selesai dulu.');
      }
      const action = String(payload?.action || '').toLowerCase();
      const mediaAllFrames = new Set([
        'play_pause', 'mute', 'unmute', 'toggle_mute', 'volume_up', 'volume_down',
        'bookmark_video', 'save_video', 'like'
      ]);
      const useAllFrames = mediaAllFrames.has(action);
      const results = await chrome.scripting.executeScript({
        target: { tabId: tab.id, allFrames: useAllFrames },
        func: injectedDomAction,
        args: [payload]
      });

      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      if (valid.length === 0) return { acted: false, message: `Aksi ${action} selesai` };

      // Prefer frames that actually acted with highest priority (e.g. iframe holding the <video> player)
      const actedList = valid.filter((r) => r.acted).sort((a, b) => (b.priority || 0) - (a.priority || 0));
      if (actedList.length > 0) {
        return actedList[0];
      }
      return valid[0];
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

function injectedAutoScroll(payload) {
  const prev = window.__coredeckAutoScroll;
  const rawDir = String(payload?.direction || '').trim().toLowerCase();
  const rawAdj = String(payload?.adjustment || payload?.speedMode || '').trim().toLowerCase();

  let dir = rawDir || (prev?.direction || 'down');
  let speed = prev?.speed || 110;
  let adj = rawAdj;

  // Allow direction itself to carry speed commands ("slower"/"faster") while preserving active direction
  if (rawDir === 'slower' || rawDir === 'slow' || rawDir === 'decrease' || rawDir === 'pelan' || rawDir === 'lambat') {
    adj = 'slower';
    dir = prev?.direction || 'down';
  } else if (rawDir === 'faster' || rawDir === 'fast' || rawDir === 'increase' || rawDir === 'cepat') {
    adj = 'faster';
    dir = prev?.direction || 'down';
  }

  if (adj === 'slower' || adj === 'slow' || adj === 'decrease' || adj === 'pelan' || adj === 'lambat') {
    speed = Math.max(15, Math.round(speed * 0.5));
  } else if (adj === 'faster' || adj === 'fast' || adj === 'increase' || adj === 'cepat') {
    speed = Math.min(600, Math.max(speed + 40, Math.round(speed * 1.6)));
  } else if (payload?.speed !== undefined && payload?.speed !== null && Number.isFinite(Number(payload.speed))) {
    speed = Math.max(15, Math.min(600, Math.round(Number(payload.speed))));
  } else {
    speed = Math.max(15, Math.min(600, speed));
  }

  if (prev && prev.rafId) {
    cancelAnimationFrame(prev.rafId);
  }
  if (prev && prev.keyHandler) {
    window.removeEventListener('keydown', prev.keyHandler, true);
  }
  window.__coredeckAutoScroll = null;

  if (dir === 'stop') {
    return { active: false, direction: 'stop', speed: 0, message: 'Auto-scroll stopped.' };
  }

  const sign = dir === 'up' ? -1 : 1;
  let lastTs = performance.now();
  let carry = 0;

  const findScrollableTarget = () => {
    const docEl = document.scrollingElement || document.documentElement;
    if (docEl && docEl.scrollHeight > window.innerHeight + 24) return window;
    // Fallback for SPA containers (e.g. Discord/Twitter/Reader panes)
    const candidates = Array.from(document.querySelectorAll('main, [role="main"], article, div')).filter((el) => {
      const style = getComputedStyle(el);
      if (style.overflowY !== 'auto' && style.overflowY !== 'scroll') return false;
      const r = el.getBoundingClientRect();
      return r.width > 240 && r.height > 240 && el.scrollHeight > el.clientHeight + 32;
    });
    candidates.sort((a, b) => (b.clientWidth * b.clientHeight) - (a.clientWidth * a.clientHeight));
    return candidates[0] || window;
  };

  const scrollTarget = findScrollableTarget();
  const state = { active: true, direction: dir, speed, rafId: 0, keyHandler: null };

  state.keyHandler = (e) => {
    if (e.key === 'Escape') {
      if (state.rafId) cancelAnimationFrame(state.rafId);
      window.removeEventListener('keydown', state.keyHandler, true);
      window.__coredeckAutoScroll = null;
    }
  };
  window.addEventListener('keydown', state.keyHandler, true);

  const step = (now) => {
    if (!window.__coredeckAutoScroll || window.__coredeckAutoScroll !== state) return;
    const dt = Math.min(0.1, Math.max(0, (now - lastTs) / 1000));
    lastTs = now;
    carry += sign * speed * dt;
    const whole = carry >= 0 ? Math.floor(carry) : Math.ceil(carry);
    if (whole !== 0) {
      carry -= whole;
      if (scrollTarget === window) {
        window.scrollBy(0, whole);
      } else {
        scrollTarget.scrollTop += whole;
      }
    }
    state.rafId = requestAnimationFrame(step);
  };

  window.__coredeckAutoScroll = state;
  state.rafId = requestAnimationFrame(step);
  return {
    active: true,
    direction: dir,
    speed,
    message: `Auto-scroll ${dir} (${speed} px/s) active.`
  };
}

function injectedDomAction(payload) {
  const action = String(payload?.action || '').toLowerCase();
  const isTopFrame = window === window.top;

  const isVisible = (el) => {
    if (!el) return false;
    const r = el.getBoundingClientRect();
    if (r.width <= 4 || r.height <= 4) return false;
    const st = getComputedStyle(el);
    return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.02;
  };

  const queryAllDeep = (selector) => {
    const out = [];
    const visit = (root) => {
      try {
        out.push(...root.querySelectorAll(selector));
      } catch (_) {}
      try {
        const all = root.querySelectorAll('*');
        for (const el of all) {
          if (el.shadowRoot) visit(el.shadowRoot);
        }
      } catch (_) {}
    };
    visit(document);
    return out;
  };

  const findBestInViewport = (selectors) => {
    const vh = window.innerHeight || 900;
    const centerY = vh / 2;
    let best = null;
    let bestDist = Infinity;

    for (const sel of selectors) {
      const nodes = queryAllDeep(sel).filter(isVisible);
      for (const el of nodes) {
        const r = el.getBoundingClientRect();
        const inView = r.bottom > 0 && r.top < vh && r.right > 0 && r.left < (window.innerWidth || 1600);
        if (!inView) continue;
        const dist = Math.abs((r.top + r.bottom) / 2 - centerY);
        if (dist < bestDist) {
          bestDist = dist;
          best = el;
        }
      }
      if (best) return best;
    }
    return null;
  };

  const findBestVideo = () => {
    const vids = queryAllDeep('video').filter((v) => {
      const r = v.getBoundingClientRect();
      return r.width > 40 && r.height > 40;
    });
    if (vids.length === 0) return queryAllDeep('video')[0] || null;
    const vh = window.innerHeight || 900;
    vids.sort((a, b) => {
      const ra = a.getBoundingClientRect();
      const rb = b.getBoundingClientRect();
      const aIn = ra.bottom > 0 && ra.top < vh ? 1 : 0;
      const bIn = rb.bottom > 0 && rb.top < vh ? 1 : 0;
      if (aIn !== bIn) return bIn - aIn;
      const aPlaying = !a.paused ? 1 : 0;
      const bPlaying = !b.paused ? 1 : 0;
      if (aPlaying !== bPlaying) return bPlaying - aPlaying;
      return (rb.width * rb.height) - (ra.width * ra.height);
    });
    return vids[0];
  };

  const clickClickable = (el) => {
    const target = el.closest?.('button, a, [role="button"]') || el;
    target.click();
    return target;
  };

  if (action === 'scroll_down') {
    if (!isTopFrame) return { acted: false, priority: 0 };
    window.scrollBy({ top: Math.round(window.innerHeight * 0.72), behavior: 'smooth' });
    return { acted: true, priority: 5, message: 'Scroll turun' };
  }
  if (action === 'scroll_up') {
    if (!isTopFrame) return { acted: false, priority: 0 };
    window.scrollBy({ top: -Math.round(window.innerHeight * 0.72), behavior: 'smooth' });
    return { acted: true, priority: 5, message: 'Scroll naik' };
  }

  if (action === 'play_pause') {
    const playerBtn = findBestInViewport([
      'button.ytp-play-button',
      '.bpx-player-ctrl-play',
      '.bilibili-player-video-btn-start',
      '[data-e2e="video-play-icon"]',
      '.xgplayer-play',
      '[data-plyr="play"]',
      '.vjs-play-control',
      '.jw-icon-playback',
      '.dplayer-play-icon',
      '.art-control-playAndPause'
    ]);
    const video = findBestVideo();
    if (playerBtn) {
      clickClickable(playerBtn);
      return { acted: true, priority: 14, message: 'Toggle Play/Pause pemutar video' };
    }
    if (video) {
      if (video.paused) {
        video.play().catch(() => {});
        return { acted: true, priority: 12, message: 'Video diputar' };
      } else {
        video.pause();
        return { acted: true, priority: 12, message: 'Video dijeda' };
      }
    }
    const audio = document.querySelector('audio');
    if (audio) {
      if (audio.paused) audio.play().catch(() => {}); else audio.pause();
      return { acted: true, priority: 8, message: audio.paused ? 'Audio dijeda' : 'Audio diputar' };
    }
    return { acted: false, priority: 0, message: 'Tidak ada pemutar media di halaman ini' };
  }

  if (action === 'mute' || action === 'unmute' || action === 'toggle_mute') {
    const video = findBestVideo();
    const muteBtn = findBestInViewport([
      'button.ytp-mute-button',
      '[data-e2e="video-sound"]',
      '[data-e2e="browse-sound"]',
      '.bpx-player-ctrl-mute',
      '.bpx-player-ctrl-volume .bpx-player-ctrl-btn-icon',
      '.bilibili-player-video-btn-volume',
      '[data-plyr="mute"]',
      '.vjs-mute-control',
      '.jw-icon-volume',
      '.dplayer-volume-icon',
      '.art-control-volume',
      'button[aria-label*="Unmute" i]',
      'button[aria-label*="Mute" i]',
      'button[aria-label*="Bisukan" i]',
      'button[aria-label*="Suara" i]'
    ]);

    const currentlyMuted = video ? (video.muted || video.volume === 0) : null;
    if (action === 'mute' && currentlyMuted === true) {
      return { acted: true, priority: 10, message: 'Video sudah dalam kondisi mute' };
    }
    if (action === 'unmute' && currentlyMuted === false) {
      return { acted: true, priority: 10, message: 'Suara video sudah aktif' };
    }

    if (muteBtn) {
      clickClickable(muteBtn);
      // Sync underlying <video> property if explicit mute/unmute didn't flip immediately
      if (video) {
        if (action === 'mute' && !video.muted) video.muted = true;
        if (action === 'unmute') {
          video.muted = false;
          if (video.volume === 0) video.volume = 0.6;
        }
      }
      const stateLabel = action === 'mute'
        ? 'Video dibisukan'
        : (action === 'unmute' ? 'Suara video dinyalakan' : (video?.muted ? 'Video dibisukan' : 'Suara video dinyalakan'));
      return { acted: true, priority: 15, message: stateLabel };
    }

    if (video) {
      const nextMuted = action === 'mute' ? true : (action === 'unmute' ? false : !video.muted);
      video.muted = nextMuted;
      if (!nextMuted && video.volume === 0) video.volume = 0.6;
      return { acted: true, priority: 12, message: nextMuted ? 'Video dibisukan' : 'Suara video dinyalakan' };
    }

    // Fallback keyboard 'm' on top frame only (low priority so any real <video> iframe wins)
    if (isTopFrame) {
      const target = document.activeElement || document.body;
      target.dispatchEvent(new KeyboardEvent('keydown', { key: 'm', code: 'KeyM', keyCode: 77, bubbles: true }));
      target.dispatchEvent(new KeyboardEvent('keyup', { key: 'm', code: 'KeyM', keyCode: 77, bubbles: true }));
      return { acted: true, priority: 2, message: 'Toggle mute (tombol M) dikirim' };
    }
    return { acted: false, priority: 0, message: 'Pemutar video tidak ditemukan' };
  }

  if (action === 'volume_up' || action === 'volume_down') {
    const media = findBestVideo() || document.querySelector('audio');
    if (!media) {
      return { acted: false, priority: 0, message: 'Tidak ada elemen video/audio di halaman ini' };
    }
    const rawStep = Number(payload?.step);
    const step = Number.isFinite(rawStep) && rawStep > 0 ? Math.min(0.5, rawStep) : 0.18;
    const delta = action === 'volume_up' ? step : -step;
    if (delta > 0 && media.muted) media.muted = false;
    const nextVol = Math.max(0, Math.min(1, Number((media.volume + delta).toFixed(2))));
    media.volume = nextVol;
    if (nextVol === 0) media.muted = true;
    return { acted: true, priority: 13, message: `Volume pemutar video diatur ke ${Math.round(nextVol * 100)}%` };
  }

  if (action === 'bookmark_video' || action === 'save_video') {
    const selectors = [
      '[data-e2e="undefined-icon"]',
      '[data-e2e="bookmark-icon"]',
      '[data-e2e="browse-bookmark-icon"]',
      'button[aria-label*="Add to Favorites" i]',
      'button[aria-label*="Remove from Favorites" i]',
      'button[aria-label*="Bookmark" i]',
      'button[aria-label*="Save" i]',
      'button[aria-label*="Simpan" i]',
      'button[aria-label*="Favorit" i]'
    ];
    const btn = findBestInViewport(selectors);
    if (btn) {
      clickClickable(btn);
      return { acted: true, priority: 15, message: 'Tombol Save/Bookmark video diklik' };
    }
    return { acted: false, priority: 0, message: 'Tombol Save/Bookmark tidak ditemukan di halaman ini' };
  }

  if (action === 'like') {
    const selectors = [
      'like-button-view-model button',
      'button[aria-label*="like this video" i]',
      'button[aria-label*="Suka" i]',
      '[data-e2e="like-icon"]',
      '[data-e2e="browse-like-icon"]',
      '[data-testid="like"]',
      'button[aria-label*="Like" i]'
    ];
    const btn = findBestInViewport(selectors);
    if (btn) {
      clickClickable(btn);
      return { acted: true, priority: 14, message: 'Tombol Like diklik' };
    }
    return { acted: false, priority: 0, message: 'Tombol Like tidak ditemukan' };
  }

  if (action === 'next') {
    if (!isTopFrame) return { acted: false, priority: 0 };
    const btn = findBestInViewport([
      'a.ytp-next-button',
      'button[aria-label*="Next" i]',
      'button[aria-label*="Berikutnya" i]',
      '[data-e2e="arrow-right"]',
      'button[data-e2e="nav-down"]'
    ]);
    if (btn) {
      clickClickable(btn);
      return { acted: true, priority: 10, message: 'Next diklik' };
    }
    window.scrollBy({ top: window.innerHeight, behavior: 'smooth' });
    return { acted: true, priority: 5, message: 'Lanjut ke item berikutnya' };
  }

  if (action === 'prev') {
    if (!isTopFrame) return { acted: false, priority: 0 };
    const btn = findBestInViewport([
      'a.ytp-prev-button',
      'button[aria-label*="Previous" i]',
      'button[aria-label*="Sebelumnya" i]',
      'button[data-e2e="nav-up"]'
    ]);
    if (btn) {
      clickClickable(btn);
      return { acted: true, priority: 10, message: 'Previous diklik' };
    }
    history.back();
    return { acted: true, priority: 5, message: 'Kembali ke halaman sebelumnya' };
  }

  if (action === 'click_video') {
    if (!isTopFrame) return { acted: false, priority: 0 };
    const idx = Math.max(1, Number(payload?.index || 1)) - 1;
    const cards = Array.from(document.querySelectorAll(
      'ytd-rich-item-renderer a#video-title-link, ytd-video-renderer a#video-title, ytd-compact-video-renderer a#thumbnail, a[href*="/watch?v="]'
    )).filter(isVisible);
    if (cards[idx]) {
      cards[idx].click();
      return { acted: true, priority: 10, message: `Membuka video #${idx + 1}` };
    }
    return { acted: false, priority: 0, message: `Video #${idx + 1} tidak ditemukan` };
  }

  if (action === 'click_text') {
    if (!isTopFrame) return { acted: false, priority: 0 };
    const q = String(payload?.text || '').trim().toLowerCase();
    if (!q) return { acted: false, priority: 0, message: 'Target teks kosong' };
    const candidates = Array.from(document.querySelectorAll('a, button, [role="button"], input[type="submit"]')).filter(isVisible);
    const match = candidates.find((el) => {
      const t = ((el.innerText || el.getAttribute('aria-label') || el.getAttribute('title') || '')).toLowerCase();
      return t.includes(q);
    });
    if (match) {
      match.click();
      return { acted: true, priority: 10, message: `Mengklik "${(match.innerText || match.getAttribute('aria-label') || q).trim().slice(0, 40)}"` };
    }
    return { acted: false, priority: 0, message: `Elemen "${q}" tidak ditemukan` };
  }

  return { acted: false, priority: 0, message: `Aksi ${action} tidak dikenali` };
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

// Keepalive alarm (30s) + 20s ping interval to prevent MV3 service worker sleep in Helium/Chromium
chrome.alarms.create('coredeck_keepalive', { periodInMinutes: 0.5 });
chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === 'coredeck_keepalive') {
    if (ws && ws.readyState === WebSocket.OPEN) {
      try { ws.send(JSON.stringify({ type: 'ping', ts: Date.now() })); } catch (_) { connectWs(); }
    } else {
      connectWs();
    }
  }
});

chrome.runtime.onMessage.addListener((req, _sender, sendResponseCb) => {
  if (req?.type === 'get_status') {
    getConfig().then((cfg) => sendResponseCb({ ...currentState, version: EXTENSION_VERSION, hasToken: !!cfg.token, wsUrl: cfg.wsUrl }));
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
startKeepAliveLoop();
connectWs();
