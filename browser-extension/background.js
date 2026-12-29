const DEFAULT_WS_URL = 'ws://127.0.0.1:51820/ws/browser-ext';
const EXTENSION_VERSION = '0.18.2';
const COMMAND_TIMEOUT_MS = 10000;
const RECONNECT_INITIAL_MS = 1000;
const RECONNECT_STEADY_MS = 1500;
const KEEPALIVE_PING_MS = 16000;
const STALE_PONG_THRESHOLD_MS = 45000;

let ws = null;
let reconnectTimer = null;
let keepAliveInterval = null;
let reconnectAttempts = 0;
let lastActivityTs = Date.now();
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
      // Detect half-open/zombie socket after agent restart or system sleep
      if (Date.now() - lastActivityTs > STALE_PONG_THRESHOLD_MS) {
        try { ws.close(); } catch (_) {}
        ws = null;
        currentState = { ...currentState, connected: false };
        scheduleReconnect(true);
        return;
      }
      try {
        ws.send(JSON.stringify({ type: 'ping', ts: Date.now() }));
      } catch (_) {
        try { ws.close(); } catch (_) {}
        ws = null;
        scheduleReconnect(true);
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
    scheduleReconnect(false);
    return;
  }

  ws.onopen = () => {
    reconnectAttempts = 0;
    lastActivityTs = Date.now();
    currentState = { connected: true, lastError: null, browserName: cfg.browserName };
    startKeepAliveLoop();
    try {
      ws.send(JSON.stringify({ type: 'hello', browser: cfg.browserName, version: EXTENSION_VERSION }));
    } catch (_) {}
  };

  ws.onmessage = async (event) => {
    lastActivityTs = Date.now();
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

    // Special instant-response handler so reload never drops/refreshes tabs and replies before reloading
    if (command === 'reload_extension') {
      sendResponse(reqId, { ok: true, message: 'Extension reloading...' }, msg?.id);
      setTimeout(() => {
        try { chrome.runtime.reload(); } catch (_) {}
      }, 120);
      return;
    }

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
    scheduleReconnect(false);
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

function scheduleReconnect(immediate) {
  if (reconnectTimer) clearTimeout(reconnectTimer);
  const delay = immediate
    ? 350
    : (reconnectAttempts <= 2 ? RECONNECT_INITIAL_MS : RECONNECT_STEADY_MS);
  reconnectAttempts += 1;
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    connectWs();
  }, delay);
}

async function resolveTargetTab(tabId) {
  if (typeof tabId === 'number' && Number.isFinite(tabId)) {
    return await chrome.tabs.get(tabId);
  }
  const tabs = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
  if (!tabs || tabs.length === 0) throw new Error('Tidak ada tab aktif.');
  return tabs[0];
}

function assertHttpTab(tab, actionLabel) {
  if (!tab.url || (!tab.url.startsWith('http://') && !tab.url.startsWith('https://'))) {
    throw new Error(`Halaman internal browser tidak mendukung ${actionLabel}.`);
  }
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

async function execAllFramesSafe(tabId, func, args = []) {
  try {
    return await chrome.scripting.executeScript({
      target: { tabId, allFrames: true },
      func,
      args
    });
  } catch (_) {
    // Fallback to top frame if a cross-origin frame blocks injection
    return await chrome.scripting.executeScript({
      target: { tabId, allFrames: false },
      func,
      args
    });
  }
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
      assertHttpTab(tab, 'auto-scroll');
      const res = await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: injectedAutoScroll,
        args: [payload || {}]
      });
      return res?.[0]?.result || { active: false, message: 'Auto-scroll diperbarui.' };
    }

    case 'get_page_snapshot': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'snapshot halaman');
      const results = await execAllFramesSafe(tab.id, injectedGetPageSnapshot, []);
      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      const top = valid.find((r) => r.isTopFrame) || valid[0] || {};

      // Prefer a real playing/visible <video> from any frame (including cross-origin player iframes)
      const videoPlayers = valid
        .filter((r) => r.player && r.player.found && r.player.kind === 'video')
        .sort((a, b) => {
          const ap = a.player.playing ? 1 : 0;
          const bp = b.player.playing ? 1 : 0;
          if (ap !== bp) return bp - ap;
          return (b.player.area || 0) - (a.player.area || 0);
        });
      const fallbackPlayers = valid
        .filter((r) => r.player && r.player.found)
        .sort((a, b) => (b.player.priority || 0) - (a.player.priority || 0));
      const bestPlayer = videoPlayers[0]?.player || fallbackPlayers[0]?.player || {
        found: false,
        kind: 'none',
        playing: false,
        muted: false,
        volume: 1,
        currentTime: 0,
        duration: 0,
        iframeSrc: null,
        hasPlayOverlay: false,
        playOverlayRef: null,
        rect: null
      };

      const topIframeSrc = top.player?.iframeSrc || bestPlayer.iframeSrc || null;
      const topOverlay = top.player?.hasPlayOverlay ? top.player : null;
      const mergedPlayer = {
        found: !!bestPlayer.found,
        kind: bestPlayer.kind || (bestPlayer.found ? 'video' : 'none'),
        playing: !!bestPlayer.playing,
        muted: !!bestPlayer.muted,
        volume: Number(bestPlayer.volume ?? 1),
        currentTime: Number(bestPlayer.currentTime ?? 0),
        duration: Number(bestPlayer.duration ?? 0),
        iframeSrc: topIframeSrc,
        hasPlayOverlay: !!(bestPlayer.hasPlayOverlay || topOverlay?.hasPlayOverlay),
        playOverlayRef: bestPlayer.playOverlayRef || topOverlay?.playOverlayRef || null,
        rect: bestPlayer.rect || top.player?.rect || null
      };

      const containers = Array.isArray(top.containers) ? top.containers.slice(0, 8) : [];
      const videos = Array.isArray(top.videos) ? top.videos.slice(0, 12) : [];
      const controls = Array.isArray(top.controls) ? top.controls.slice(0, 12) : [];

      return {
        url: top.url || tab.url || '',
        title: top.title || tab.title || '',
        domVersion: Number(top.domVersion ?? 0),
        wasStale: !!top.wasStale,
        player: mergedPlayer,
        containers,
        videos,
        controls,
        // Backward-compatible aliases
        activeVideo: {
          found: mergedPlayer.found,
          playing: mergedPlayer.playing,
          muted: mergedPlayer.muted,
          volume: mergedPlayer.volume,
          currentTime: mergedPlayer.currentTime,
          duration: mergedPlayer.duration
        },
        actions: controls
      };
    }

    case 'scroll_container': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'scroll container');
      const results = await execAllFramesSafe(tab.id, injectedScrollContainer, [payload || {}]);
      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      const acted = valid.filter((r) => r.acted).sort((a, b) => (b.priority || 0) - (a.priority || 0))[0];
      if (acted) return acted;
      return valid[0] || { acted: false, message: 'Container yang bisa di-scroll tidak ditemukan.' };
    }

    case 'list_videos': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'daftar video');
      const maxCount = Math.max(1, Math.min(15, Number(payload.limit || 15)));
      const results = await execAllFramesSafe(tab.id, injectedListVideos, [maxCount]);
      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      const top = valid.find((r) => r.isTopFrame);
      const chosen = (top && top.videos && top.videos.length > 0)
        ? top
        : (valid.sort((a, b) => (b.videos?.length || 0) - (a.videos?.length || 0))[0] || { videos: [] });
      return {
        url: tab.url || '',
        title: tab.title || '',
        count: chosen.videos?.length || 0,
        videos: (chosen.videos || []).slice(0, maxCount)
      };
    }

    case 'click_video': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'klik video');
      const results = await execAllFramesSafe(tab.id, injectedClickVideo, [payload || {}]);
      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      const acted = valid.find((r) => r.acted);
      if (acted) return acted;
      return valid[0] || { acted: false, message: 'Video tidak ditemukan.' };
    }

    case 'read_video_info': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'info video');
      const results = await execAllFramesSafe(tab.id, injectedReadVideoInfo, []);
      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      const top = valid.find((r) => r.isTopFrame) || valid[0] || {};
      const bestVidFrame = valid
        .filter((r) => r.video && r.video.found)
        .sort((a, b) => {
          const ap = a.video.playing ? 1 : 0;
          const bp = b.video.playing ? 1 : 0;
          if (ap !== bp) return bp - ap;
          return (b.video.area || 0) - (a.video.area || 0);
        })[0];
      const v = bestVidFrame?.video || top.video || { found: false, playing: false, muted: false, volume: 1, currentTime: 0, duration: 0 };
      return {
        url: top.url || tab.url || '',
        title: top.title || tab.title || '',
        channel: top.channel || '',
        stats: top.stats || '',
        description: top.description || '',
        duration: v.durationFormatted || top.duration || '',
        playback: {
          found: !!v.found,
          playing: !!v.playing,
          paused: v.found ? !v.playing : true,
          muted: !!v.muted,
          volume: Number(v.volume ?? 1),
          currentTime: Number(v.currentTime ?? 0),
          duration: Number(v.duration ?? 0)
        }
      };
    }

    case 'read_page_text':
    case 'extract_page': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'baca teks halaman');
      if (tab.status && tab.status !== 'complete') {
        throw new Error('Halaman masih dimuat, coba lagi sebentar.');
      }
      const maxChars = Math.max(500, Math.min(6000, Number(payload.maxChars || 4000)));
      const res = await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: injectedReadPageText,
        args: [maxChars]
      });
      return res?.[0]?.result || { title: tab.title || '', url: tab.url || '', text: '', charCount: 0 };
    }

    case 'search_on_page': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'pencarian di halaman');
      const query = String(payload.query ?? payload.text ?? '').trim();
      if (!query) throw new Error('Kata kunci pencarian kosong.');
      const results = await execAllFramesSafe(tab.id, injectedSearchOnPage, [{ query, submit: payload.submit !== false }]);
      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      const acted = valid.filter((r) => r.acted).sort((a, b) => (b.priority || 0) - (a.priority || 0))[0];
      if (acted) return acted;
      return valid[0] || { acted: false, message: 'Kotak pencarian tidak ditemukan di halaman ini.' };
    }

    case 'player_control': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'kontrol pemutar');
      const results = await execAllFramesSafe(tab.id, injectedPlayerControl, [payload || {}]);
      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      const acted = valid.filter((r) => r.acted).sort((a, b) => (b.priority || 0) - (a.priority || 0))[0];
      if (acted) return acted;
      return valid[0] || { acted: false, message: 'Pemutar video tidak ditemukan di halaman ini.' };
    }

    case 'click_element': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'klik elemen');
      const results = await execAllFramesSafe(tab.id, injectedClickElement, [payload || {}]);
      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      const acted = valid.filter((r) => r.acted).sort((a, b) => (b.priority || 0) - (a.priority || 0))[0];
      if (acted) return acted;
      return valid[0] || { acted: false, message: 'Elemen target tidak ditemukan.' };
    }

    case 'dom_action': {
      const action = String(payload?.action || '').toLowerCase();
      // Route universal v0.18.0 actions seamlessly when invoked through dom_action too
      if (action === 'get_page_snapshot') return await handleCommand('get_page_snapshot', payload);
      if (action === 'list_videos') return await handleCommand('list_videos', payload);
      if (action === 'click_video') return await handleCommand('click_video', payload);
      if (action === 'read_video_info') return await handleCommand('read_video_info', payload);
      if (action === 'read_page_text') return await handleCommand('read_page_text', payload);
      if (action === 'search_on_page') return await handleCommand('search_on_page', payload);
      if (action === 'scroll_container') return await handleCommand('scroll_container', payload);
      if (action === 'click_element') return await handleCommand('click_element', payload);
      if (action === 'player_control') return await handleCommand('player_control', payload);

      const playerActions = new Set([
        'like', 'comment', 'save', 'bookmark', 'bookmark_video', 'save_video',
        'share', 'mute', 'unmute', 'toggle_mute', 'volume_up', 'volume_down',
        'play', 'pause', 'toggle_play', 'play_pause', 'fullscreen', 'seek'
      ]);
      if (playerActions.has(action)) {
        return await handleCommand('player_control', { ...payload, control: action });
      }

      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'kontrol DOM');
      if (tab.status && tab.status !== 'complete') {
        throw new Error('Halaman tab masih dimuat, tunggu selesai dulu.');
      }
      const results = await execAllFramesSafe(tab.id, injectedDomAction, [payload]);
      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      if (valid.length === 0) return { acted: false, message: `Aksi ${action} selesai` };
      const actedList = valid.filter((r) => r.acted).sort((a, b) => (b.priority || 0) - (a.priority || 0));
      return actedList[0] || valid[0];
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

  if (prev && prev.rafId) cancelAnimationFrame(prev.rafId);
  if (prev && prev.keyHandler) window.removeEventListener('keydown', prev.keyHandler, true);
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
      if (scrollTarget === window) window.scrollBy(0, whole);
      else scrollTarget.scrollTop += whole;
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

function injectedScrollContainer(payload) {
  const isTopFrame = window === window.top;
  const rawQuery = String(payload?.query || payload?.target || '').trim().toLowerCase();
  const dir = String(payload?.direction || 'down').trim().toLowerCase();
  const explicitAmount = Number(payload?.amount);

  const flashHighlight = (el) => {
    if (!el || !el.getBoundingClientRect) return;
    try {
      const r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) return;
      const box = document.createElement('div');
      box.setAttribute('data-coredeck-flash', '1');
      Object.assign(box.style, {
        position: 'fixed',
        left: `${Math.max(0, r.left)}px`,
        top: `${Math.max(0, r.top)}px`,
        width: `${Math.min(window.innerWidth, Math.max(8, r.width))}px`,
        height: `${Math.min(window.innerHeight, Math.max(8, r.height))}px`,
        border: '2px solid #10B981',
        borderRadius: '10px',
        boxShadow: '0 0 0 3px rgba(16, 185, 129, 0.22)',
        pointerEvents: 'none',
        zIndex: '2147483647',
        boxSizing: 'border-box',
        opacity: '1',
        transition: 'opacity 240ms ease-out'
      });
      (document.body || document.documentElement).appendChild(box);
      setTimeout(() => { box.style.opacity = '0'; }, 180);
      setTimeout(() => { try { box.remove(); } catch (_) {} }, 430);
    } catch (_) {}
  };

  const queryAllDeep = (selector) => {
    const out = [];
    const visit = (root) => {
      try { out.push(...root.querySelectorAll(selector)); } catch (_) {}
      try {
        for (const el of root.querySelectorAll('*')) {
          if (el.shadowRoot) visit(el.shadowRoot);
        }
      } catch (_) {}
    };
    visit(document);
    return out;
  };

  const isHorizontal = dir === 'left' || dir === 'right';
  const isVisible = (el) => {
    if (!el || el === document.body || el === document.documentElement) return false;
    const r = el.getBoundingClientRect();
    if (r.width < 80 || r.height < 80) return false;
    if (r.bottom <= 0 || r.top >= (window.innerHeight || 900) || r.right <= 0 || r.left >= (window.innerWidth || 1600)) {
      return false;
    }
    const st = getComputedStyle(el);
    return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.02;
  };

  const describeContainer = (el) => {
    const aria = el.getAttribute('aria-label') || '';
    const id = el.id || '';
    const cls = typeof el.className === 'string' ? el.className : '';
    const heading = el.querySelector('h1, h2, h3, h4, [class*="header"], [class*="title"]')?.innerText || '';
    const prevHeading = el.previousElementSibling?.innerText || '';
    const sample = (el.innerText || '').slice(0, 220);
    const label = (aria || heading || prevHeading || id || cls.split(/\s+/)[0] || el.tagName.toLowerCase())
      .replace(/\s+/g, ' ').trim().slice(0, 64);
    const haystack = `${aria} ${id} ${cls} ${heading} ${prevHeading} ${sample}`.toLowerCase();
    return { label, haystack };
  };

  const querySynonyms = (q) => {
    if (!q) return [];
    const tokens = q.split(/\s+/).filter((t) => t.length >= 2);
    const extra = [];
    if (q.includes('episode') || q.includes('ep')) extra.push('episode', 'episodes', 'ep ', 'eps', 'daftar episode', 'season');
    if (q.includes('komentar') || q.includes('comment')) extra.push('comment', 'comments', 'komentar', 'reply', 'balas');
    if (q.includes('chat')) extra.push('chat', 'message', 'pesan', 'live chat');
    if (q.includes('sidebar') || q.includes('samping') || q.includes('playlist')) extra.push('sidebar', 'playlist', 'list', 'queue', 'aside');
    return Array.from(new Set([...tokens, ...extra]));
  };

  const terms = querySynonyms(rawQuery);
  const candidates = [];
  for (const el of queryAllDeep('div, section, aside, ul, ol, main, nav, [role="list"], [role="listbox"], [role="region"]')) {
    if (!isVisible(el)) continue;
    const st = getComputedStyle(el);
    if (isHorizontal) {
      if (!['auto', 'scroll', 'overlay'].includes(st.overflowX)) continue;
      if (el.scrollWidth <= el.clientWidth + 12) continue;
    } else {
      if (!['auto', 'scroll', 'overlay'].includes(st.overflowY)) continue;
      if (el.scrollHeight <= el.clientHeight + 12) continue;
    }
    const r = el.getBoundingClientRect();
    const { label, haystack } = describeContainer(el);
    let score = 0;
    if (terms.length > 0) {
      for (const t of terms) {
        if (haystack.includes(t)) score += 30;
      }
      if (label.toLowerCase().includes(rawQuery)) score += 50;
    } else {
      // No explicit query: prefer episode/comment/list inner scroll boxes, then largest inner scroll area
      if (/episode|comment|komentar|playlist|chat|list/i.test(haystack)) score += 25;
      score += Math.min(40, (r.width * r.height) / 15000);
    }
    // Prefer tighter inner scroll containers over full-viewport wrappers when scores tie
    const overflowRatio = isHorizontal
      ? (el.scrollWidth - el.clientWidth)
      : (el.scrollHeight - el.clientHeight);
    score += Math.min(15, overflowRatio / 120);
    candidates.push({ el, label, score, rect: r });
  }

  candidates.sort((a, b) => b.score - a.score);
  const chosen = (rawQuery && candidates.length > 0 && candidates[0].score > 15)
    ? candidates[0]
    : (!rawQuery && candidates.length > 0 ? candidates[0] : null);

  if (chosen) {
    const el = chosen.el;
    const step = Number.isFinite(explicitAmount) && explicitAmount > 0
      ? Math.max(40, Math.min(3000, Math.round(explicitAmount)))
      : Math.max(180, Math.round((isHorizontal ? el.clientWidth : el.clientHeight) * 0.72));

    if (dir === 'top') {
      el.scrollTo({ top: 0, behavior: 'smooth' });
    } else if (dir === 'bottom') {
      el.scrollTo({ top: el.scrollHeight, behavior: 'smooth' });
    } else if (dir === 'up') {
      el.scrollBy({ top: -step, behavior: 'smooth' });
    } else if (dir === 'left') {
      el.scrollBy({ left: -step, behavior: 'smooth' });
    } else if (dir === 'right') {
      el.scrollBy({ left: step, behavior: 'smooth' });
    } else {
      el.scrollBy({ top: step, behavior: 'smooth' });
    }
    flashHighlight(el);
    window.__coredeckSnapshotStale = true;
    const maxScrollTop = Math.max(0, el.scrollHeight - el.clientHeight);
    return {
      acted: true,
      priority: rawQuery ? 18 : 14,
      containerLabel: chosen.label,
      scrollTop: Math.round(el.scrollTop),
      maxScrollTop: Math.round(maxScrollTop),
      atTop: el.scrollTop <= 2,
      atBottom: el.scrollTop >= maxScrollTop - 2,
      message: `Scroll container "${chosen.label}" ke ${dir}.`
    };
  }

  // Fallback to top-frame window scroll only when no matching inner container exists
  if (isTopFrame) {
    const step = Number.isFinite(explicitAmount) && explicitAmount > 0
      ? Math.max(40, Math.min(3000, Math.round(explicitAmount)))
      : Math.round((window.innerHeight || 800) * 0.72);
    if (dir === 'top') window.scrollTo({ top: 0, behavior: 'smooth' });
    else if (dir === 'bottom') window.scrollTo({ top: document.documentElement.scrollHeight, behavior: 'smooth' });
    else if (dir === 'up') window.scrollBy({ top: -step, behavior: 'smooth' });
    else if (dir === 'left') window.scrollBy({ left: -step, behavior: 'smooth' });
    else if (dir === 'right') window.scrollBy({ left: step, behavior: 'smooth' });
    else window.scrollBy({ top: step, behavior: 'smooth' });
    window.__coredeckSnapshotStale = true;
    return {
      acted: true,
      priority: 4,
      containerLabel: 'page',
      scrollTop: Math.round(window.scrollY || 0),
      maxScrollTop: Math.max(0, (document.documentElement.scrollHeight || 0) - (window.innerHeight || 0)),
      atTop: (window.scrollY || 0) <= 2,
      atBottom: false,
      message: `Scroll halaman ke ${dir}.`
    };
  }

  return { acted: false, priority: 0, message: 'Container tidak ditemukan.' };
}

function injectedGetPageSnapshot() {
  const isTopFrame = window === window.top;

  // Idempotent MutationObserver auto-invalidate (marks snapshot stale on episode switch / modal / SPA route change)
  if (!window.__coredeckObserverInstalled) {
    window.__coredeckObserverInstalled = true;
    window.__coredeckDomVersion = 1;
    window.__coredeckSnapshotStale = false;
    let pendingBump = null;
    const markStale = () => {
      window.__coredeckSnapshotStale = true;
      if (pendingBump) return;
      pendingBump = setTimeout(() => {
        pendingBump = null;
        window.__coredeckDomVersion = (window.__coredeckDomVersion || 1) + 1;
        window.__coredeckRefsStale = true;
      }, 150);
    };
    try {
      const target = document.body || document.documentElement;
      if (target && typeof MutationObserver !== 'undefined') {
        const obs = new MutationObserver((mutations) => {
          for (const m of mutations) {
            if (m.type === 'childList' && (m.addedNodes.length > 0 || m.removedNodes.length > 0)) {
              // Ignore our own emerald flash box
              const onlyFlash = Array.from(m.addedNodes).concat(Array.from(m.removedNodes))
                .every((n) => n?.nodeType === 1 && n.getAttribute?.('data-coredeck-flash') === '1');
              if (!onlyFlash) {
                markStale();
                return;
              }
            } else if (m.type === 'attributes') {
              markStale();
              return;
            }
          }
        });
        obs.observe(target, {
          childList: true,
          subtree: true,
          attributes: true,
          attributeFilter: ['src', 'class', 'style', 'hidden', 'aria-hidden', 'open', 'data-episode', 'data-state']
        });
        window.__coredeckMutationObserver = obs;
      }
      window.addEventListener('popstate', markStale, { passive: true });
      window.addEventListener('hashchange', markStale, { passive: true });
    } catch (_) {}
  }

  const wasStale = !!window.__coredeckSnapshotStale;
  const domVersion = Number(window.__coredeckDomVersion || 1);
  if (window.__coredeckRefsStale) {
    window.__coredeckRefs = Object.create(null);
    window.__coredeckRefsStale = false;
  }
  window.__coredeckSnapshotStale = false;
  window.__coredeckRefs = window.__coredeckRefs || Object.create(null);

  const queryAllDeep = (selector) => {
    const out = [];
    const visit = (root) => {
      try { out.push(...root.querySelectorAll(selector)); } catch (_) {}
      try {
        for (const el of root.querySelectorAll('*')) {
          if (el.shadowRoot) visit(el.shadowRoot);
        }
      } catch (_) {}
    };
    visit(document);
    return out;
  };
  const isVisible = (el) => {
    if (!el) return false;
    const r = el.getBoundingClientRect();
    if (r.width <= 4 || r.height <= 4) return false;
    const st = getComputedStyle(el);
    return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.02;
  };

  const vh = window.innerHeight || 900;
  const vw = window.innerWidth || 1600;

  // 1. Player detection: <video> + lazy/embed <iframe> + fake poster/overlay Play button
  const vids = queryAllDeep('video').filter((v) => {
    const r = v.getBoundingClientRect();
    return r.width > 40 && r.height > 40;
  });
  vids.sort((a, b) => {
    const ra = a.getBoundingClientRect();
    const rb = b.getBoundingClientRect();
    const aIn = ra.bottom > 0 && ra.top < vh ? 1 : 0;
    const bIn = rb.bottom > 0 && rb.top < vh ? 1 : 0;
    if (aIn !== bIn) return bIn - aIn;
    const aPlay = !a.paused ? 1 : 0;
    const bPlay = !b.paused ? 1 : 0;
    if (aPlay !== bPlay) return bPlay - aPlay;
    return (rb.width * rb.height) - (ra.width * ra.height);
  });
  const bestVid = vids[0] || queryAllDeep('video')[0] || null;

  // Detect player / embed <iframe> (Miruro TV, HiAnime, JWPlayer, VidPlay, MegaCloud, etc.)
  const playerIframes = queryAllDeep('iframe').filter((f) => {
    if (!isVisible(f)) return false;
    const r = f.getBoundingClientRect();
    return r.width >= 260 && r.height >= 150 && r.bottom > 0 && r.top < vh;
  }).sort((a, b) => {
    const scoreFrame = (f) => {
      const src = `${f.src || ''} ${f.id || ''} ${f.className || ''} ${f.title || ''}`.toLowerCase();
      let s = 0;
      if (/embed|player|stream|vid|mega|cloud|bunny|kwik|miruro|anime|video|jw|plyr|art|watch/.test(src)) s += 50;
      if (f.allowFullscreen || (f.getAttribute('allow') || '').includes('fullscreen')) s += 20;
      const r = f.getBoundingClientRect();
      return s + (r.width * r.height) / 10000;
    };
    return scoreFrame(b) - scoreFrame(a);
  });
  const bestIframe = playerIframes[0] || null;

  // Detect center overlay / poster Play button (fake player before click)
  const overlaySelectors = [
    '.vjs-big-play-button',
    '.plyr__control--overlaid',
    '.art-state',
    '.jw-display-icon-container',
    '.jw-icon-display',
    '.dplayer-play-icon',
    'button.ytp-large-play-button',
    '[class*="play-overlay" i]',
    '[class*="play-btn" i]',
    '[class*="play_btn" i]',
    '[class*="player-play" i]',
    '[data-plyr="play"]',
    'button[aria-label*="Play" i]',
    '[role="button"][aria-label*="Play" i]'
  ];
  let playOverlayEl = null;
  for (const sel of overlaySelectors) {
    const found = queryAllDeep(sel).find((el) => {
      if (!isVisible(el)) return false;
      const r = el.getBoundingClientRect();
      return r.bottom > 0 && r.top < vh && r.right > 0 && r.left < vw;
    });
    if (found) {
      playOverlayEl = found;
      break;
    }
  }
  let playOverlayRef = null;
  if (playOverlayEl) {
    playOverlayRef = 'player_play_overlay';
    window.__coredeckRefs[playOverlayRef] = typeof WeakRef !== 'undefined' ? new WeakRef(playOverlayEl) : playOverlayEl;
  }

  let player = {
    found: false,
    kind: 'none',
    priority: 0,
    playing: false,
    muted: false,
    volume: 1,
    currentTime: 0,
    duration: 0,
    area: 0,
    iframeSrc: bestIframe?.src || null,
    hasPlayOverlay: !!playOverlayEl,
    playOverlayRef,
    rect: null
  };

  if (bestVid) {
    const vr = bestVid.getBoundingClientRect();
    player = {
      found: true,
      kind: 'video',
      priority: 20,
      playing: !bestVid.paused && !bestVid.ended,
      muted: !!bestVid.muted,
      volume: Number((bestVid.volume ?? 1).toFixed(2)),
      currentTime: Number((bestVid.currentTime || 0).toFixed(1)),
      duration: Number.isFinite(bestVid.duration) ? Number(bestVid.duration.toFixed(1)) : 0,
      area: Math.round(vr.width * vr.height),
      iframeSrc: bestIframe?.src || null,
      hasPlayOverlay: !!playOverlayEl,
      playOverlayRef,
      rect: { x: Math.round(vr.left), y: Math.round(vr.top), w: Math.round(vr.width), h: Math.round(vr.height) }
    };
  } else if (bestIframe) {
    const fr = bestIframe.getBoundingClientRect();
    player = {
      found: true,
      kind: 'iframe',
      priority: 12,
      playing: false,
      muted: false,
      volume: 1,
      currentTime: 0,
      duration: 0,
      area: Math.round(fr.width * fr.height),
      iframeSrc: bestIframe.src || '',
      hasPlayOverlay: !!playOverlayEl,
      playOverlayRef,
      rect: { x: Math.round(fr.left), y: Math.round(fr.top), w: Math.round(fr.width), h: Math.round(fr.height) }
    };
  } else if (playOverlayEl) {
    const pr = playOverlayEl.getBoundingClientRect();
    player = {
      found: true,
      kind: 'overlay',
      priority: 10,
      playing: false,
      muted: false,
      volume: 1,
      currentTime: 0,
      duration: 0,
      area: Math.round(pr.width * pr.height),
      iframeSrc: null,
      hasPlayOverlay: true,
      playOverlayRef,
      rect: { x: Math.round(pr.left), y: Math.round(pr.top), w: Math.round(pr.width), h: Math.round(pr.height) }
    };
  }

  let containers = [];
  let videos = [];
  let controls = [];

  if (isTopFrame) {
    // 2. Scrollable inner containers (episode lists, comments, sidebars)
    const scrollEls = queryAllDeep('div, section, aside, ul, ol, main, [role="list"], [role="listbox"]')
      .filter((el) => {
        if (!isVisible(el) || el === document.body || el === document.documentElement) return false;
        const st = getComputedStyle(el);
        if (!['auto', 'scroll', 'overlay'].includes(st.overflowY)) return false;
        const r = el.getBoundingClientRect();
        return r.width >= 100 && r.height >= 100 && el.scrollHeight > el.clientHeight + 16 && r.bottom > 0 && r.top < vh;
      });
    for (const el of scrollEls) {
      if (containers.length >= 8) break;
      const aria = el.getAttribute('aria-label') || '';
      const heading = el.querySelector('h1, h2, h3, h4')?.innerText || el.previousElementSibling?.innerText || '';
      const label = (aria || heading || el.id || (typeof el.className === 'string' ? el.className.split(/\s+/)[0] : '') || 'container')
        .replace(/\s+/g, ' ').trim().slice(0, 48);
      const maxScrollTop = Math.max(0, el.scrollHeight - el.clientHeight);
      const refId = `cnt_${containers.length + 1}`;
      window.__coredeckRefs[refId] = typeof WeakRef !== 'undefined' ? new WeakRef(el) : el;
      containers.push({
        index: containers.length + 1,
        label,
        role: el.getAttribute('role') || el.tagName.toLowerCase(),
        scrollTop: Math.round(el.scrollTop),
        maxScrollTop: Math.round(maxScrollTop),
        canScrollUp: el.scrollTop > 4,
        canScrollDown: el.scrollTop < maxScrollTop - 4,
        clickRef: refId
      });
    }

    // 3. Compact visible video / episode items
    const epOrVidLinks = queryAllDeep(
      'a[href*="/watch"], a[href*="/episode"], a[href*="/ep"], a[href*="/video/"], [class*="episode" i] a, [class*="episode" i] button, ytd-rich-item-renderer a#video-title-link, ytd-compact-video-renderer a#video-title'
    ).filter((el) => {
      if (!isVisible(el)) return false;
      const r = el.getBoundingClientRect();
      return r.bottom > 0 && r.top < vh && r.right > 0 && r.left < vw;
    });
    const seenVid = new Set();
    for (const el of epOrVidLinks) {
      if (videos.length >= 12) break;
      const title = (el.getAttribute('title') || el.getAttribute('aria-label') || el.innerText || '')
        .replace(/\s+/g, ' ').trim().slice(0, 72);
      if (!title) continue;
      const key = `${el.href || ''}|${title.toLowerCase()}`;
      if (seenVid.has(key)) continue;
      seenVid.add(key);
      const refId = `vid_${videos.length + 1}`;
      window.__coredeckRefs[refId] = typeof WeakRef !== 'undefined' ? new WeakRef(el) : el;
      videos.push({
        index: videos.length + 1,
        title,
        clickRef: refId
      });
    }

    // 4. Primary interactive controls
    const seenCtrl = new Set();
    const candidates = queryAllDeep('input[type="search"], [role="searchbox"], input[type="text"], button, [role="button"], a[href]')
      .filter((el) => {
        if (!isVisible(el)) return false;
        const r = el.getBoundingClientRect();
        return r.bottom > 0 && r.top < vh && r.right > 0 && r.left < vw;
      });

    for (const el of candidates) {
      if (controls.length >= 12) break;
      const tag = el.tagName.toLowerCase();
      const role = el.getAttribute('role') || (tag === 'input' ? (el.type || 'input') : tag);
      const label = (
        el.getAttribute('aria-label') ||
        el.getAttribute('placeholder') ||
        el.getAttribute('title') ||
        el.innerText ||
        ''
      ).replace(/\s+/g, ' ').trim().slice(0, 64);
      if (!label) continue;
      const key = `${role}:${label.toLowerCase()}`;
      if (seenCtrl.has(key)) continue;
      seenCtrl.add(key);

      const refId = `act_${controls.length + 1}`;
      window.__coredeckRefs[refId] = typeof WeakRef !== 'undefined' ? new WeakRef(el) : el;
      controls.push({
        index: controls.length + 1,
        role,
        label,
        tag,
        clickRef: refId
      });
    }
  }

  return {
    isTopFrame,
    url: location.href,
    title: document.title || '',
    domVersion,
    wasStale,
    player,
    containers,
    videos,
    controls
  };
}

function injectedListVideos(maxCount) {
  const isTopFrame = window === window.top;
  const queryAllDeep = (selector) => {
    const out = [];
    const visit = (root) => {
      try { out.push(...root.querySelectorAll(selector)); } catch (_) {}
      try {
        for (const el of root.querySelectorAll('*')) {
          if (el.shadowRoot) visit(el.shadowRoot);
        }
      } catch (_) {}
    };
    visit(document);
    return out;
  };
  const isVisible = (el) => {
    if (!el) return false;
    const r = el.getBoundingClientRect();
    if (r.width <= 12 || r.height <= 12) return false;
    const st = getComputedStyle(el);
    return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.02;
  };

  window.__coredeckRefs = window.__coredeckRefs || Object.create(null);
  const videos = [];
  const seenHref = new Set();
  const seenTitle = new Set();

  const pushItem = (clickEl, title, channel, duration, href) => {
    if (!clickEl || videos.length >= maxCount) return;
    const cleanTitle = String(title || '').replace(/\s+/g, ' ').trim().slice(0, 110);
    const cleanHref = String(href || '').trim();
    if (!cleanTitle && !cleanHref) return;
    if (cleanHref && seenHref.has(cleanHref)) return;
    if (!cleanHref && cleanTitle && seenTitle.has(cleanTitle.toLowerCase())) return;
    if (cleanHref) seenHref.add(cleanHref);
    if (cleanTitle) seenTitle.add(cleanTitle.toLowerCase());

    const idx = videos.length + 1;
    const refId = `vid_${idx}`;
    window.__coredeckRefs[refId] = typeof WeakRef !== 'undefined' ? new WeakRef(clickEl) : clickEl;
    videos.push({
      index: idx,
      title: cleanTitle || `Video #${idx}`,
      channel: String(channel || '').replace(/\s+/g, ' ').trim().slice(0, 60),
      duration: String(duration || '').replace(/\s+/g, ' ').trim().slice(0, 20),
      href: cleanHref,
      clickRef: refId
    });
  };

  // 1. Site-aware rich video cards (YouTube, TikTok, Bilibili)
  const richCardSelectors = [
    'ytd-rich-item-renderer',
    'ytd-video-renderer',
    'ytd-compact-video-renderer',
    'ytd-grid-video-renderer',
    'ytd-playlist-video-renderer',
    'ytd-reel-item-renderer',
    '[data-e2e="user-post-item"]',
    '[data-e2e="search_top-item"]',
    '[data-e2e="explore-item"]',
    '.bili-video-card',
    '.video-card',
    '.bstar-video-card'
  ];

  for (const card of queryAllDeep(richCardSelectors.join(','))) {
    if (videos.length >= maxCount) break;
    if (!isVisible(card)) continue;
    const titleEl = card.querySelector('a#video-title-link, a#video-title, h3 a, .bili-video-card__info--tit a, .bstar-video-card__title-text, [data-e2e="search-card-video-caption"], [data-e2e="user-post-item-desc"], a[title]');
    const linkEl = (titleEl && titleEl.closest('a')) || card.querySelector('a[href*="/watch"], a[href*="/shorts/"], a[href*="/video/"], a[href*="/play/"], a[href]');
    const clickTarget = titleEl || linkEl || card;
    const title = titleEl?.getAttribute('title') || titleEl?.innerText || linkEl?.getAttribute('aria-label') || linkEl?.getAttribute('title') || card.innerText?.split('\n')?.[0] || '';
    const channelEl = card.querySelector('ytd-channel-name a, #channel-name, .bili-video-card__info--author, [data-e2e="search-card-user-unique-id"], [data-e2e="video-author-uniqueid"]');
    const durEl = card.querySelector('ytd-thumbnail-overlay-time-status-renderer, badge-shape .badge-shape-wiz__text, .bili-video-card__stats__duration, .duration, [class*="duration"]');
    pushItem(clickTarget, title, channelEl?.innerText || '', durEl?.innerText || '', linkEl?.href || '');
  }

  // 2. Universal fallback for anime/streaming & any generic web page (thumbnail links & media cards)
  if (videos.length < maxCount) {
    const links = queryAllDeep('a[href], [role="link"]').filter(isVisible);
    for (const a of links) {
      if (videos.length >= maxCount) break;
      const href = a.href || a.getAttribute('href') || '';
      const img = a.querySelector('img, video, picture');
      const imgRect = img ? img.getBoundingClientRect() : null;
      const hasThumb = !!(imgRect && imgRect.width >= 90 && imgRect.height >= 55);
      const looksVideoUrl = /\/(watch|video|videos|play|episode|ep|anime|movie|film|stream|shorts|reel|v)\b/i.test(href);
      if (!hasThumb && !looksVideoUrl) continue;

      const card = a.closest('article, li, [class*="card"], [class*="item"], [class*="video"], [class*="episode"]') || a;
      const heading = a.querySelector('h1, h2, h3, h4, [class*="title"], [class*="name"]') ||
        card.querySelector('h1, h2, h3, h4, [class*="title"], [class*="name"]');
      const title = heading?.innerText || a.getAttribute('title') || a.getAttribute('aria-label') || img?.getAttribute('alt') || a.innerText || '';
      if (!title || title.trim().length < 2) continue;
      const durEl = card.querySelector('[class*="duration"], [class*="time"], [class*="ep"]');
      const chanEl = card.querySelector('[class*="channel"], [class*="author"], [class*="uploader"]');
      pushItem(a, title, chanEl?.innerText || '', durEl?.innerText || '', href);
    }
  }

  return { isTopFrame, videos };
}

function injectedClickVideo(payload) {
  const flashClickHighlight = (el) => {
    if (!el || !el.getBoundingClientRect) return;
    try {
      const r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) return;
      const box = document.createElement('div');
      box.setAttribute('data-coredeck-flash', '1');
      Object.assign(box.style, {
        position: 'fixed',
        left: `${Math.max(0, r.left - 2)}px`,
        top: `${Math.max(0, r.top - 2)}px`,
        width: `${Math.max(8, r.width + 4)}px`,
        height: `${Math.max(8, r.height + 4)}px`,
        border: '2px solid #10B981',
        borderRadius: '8px',
        boxShadow: '0 0 0 4px rgba(16, 185, 129, 0.28), 0 0 18px rgba(16, 185, 129, 0.45)',
        pointerEvents: 'none',
        zIndex: '2147483647',
        boxSizing: 'border-box',
        opacity: '1',
        transition: 'opacity 220ms ease-out, transform 220ms ease-out'
      });
      (document.body || document.documentElement).appendChild(box);
      setTimeout(() => { box.style.opacity = '0'; box.style.transform = 'scale(1.03)'; }, 180);
      setTimeout(() => { try { box.remove(); } catch (_) {} }, 410);
    } catch (_) {}
  };

  const resolveRef = (refKey) => {
    if (!refKey || !window.__coredeckRefs) return null;
    const entry = window.__coredeckRefs[refKey];
    if (!entry) return null;
    const el = typeof entry.deref === 'function' ? entry.deref() : entry;
    return (el && el.isConnected) ? el : null;
  };

  const idx = Math.max(1, Number(payload?.index || 1));
  const clickRef = String(payload?.clickRef || '').trim();

  let target = resolveRef(clickRef) || resolveRef(`vid_${idx}`);

  // Fallback: live universal query if list_videos wasn't called yet
  if (!target) {
    const queryAllDeep = (selector) => {
      const out = [];
      const visit = (root) => {
        try { out.push(...root.querySelectorAll(selector)); } catch (_) {}
        try {
          for (const el of root.querySelectorAll('*')) {
            if (el.shadowRoot) visit(el.shadowRoot);
          }
        } catch (_) {}
      };
      visit(document);
      return out;
    };
    const isVisible = (el) => {
      if (!el) return false;
      const r = el.getBoundingClientRect();
      if (r.width <= 12 || r.height <= 12) return false;
      const st = getComputedStyle(el);
      return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.02;
    };

    const cards = queryAllDeep(
      'ytd-rich-item-renderer a#video-title-link, ytd-video-renderer a#video-title, ytd-compact-video-renderer a#thumbnail, [data-e2e="user-post-item"] a, .bili-video-card a[href], a[href*="/watch"], a[href*="/video/"], a[href*="/play/"], a[href*="/episode"]'
    ).filter(isVisible);
    const seen = new Set();
    const dedup = [];
    for (const c of cards) {
      const key = c.href || c.innerText?.trim();
      if (key && seen.has(key)) continue;
      if (key) seen.add(key);
      dedup.push(c);
    }
    target = dedup[idx - 1] || null;
  }

  if (!target) {
    return { acted: false, message: `Video #${idx} tidak ditemukan.` };
  }

  try { target.scrollIntoView({ behavior: 'instant', block: 'center' }); } catch (_) {}
  flashClickHighlight(target);
  const clickable = target.closest?.('a, button, [role="button"], [role="link"]') || target;
  clickable.click();

  const title = (target.getAttribute?.('title') || target.getAttribute?.('aria-label') || target.innerText || `Video #${idx}`)
    .replace(/\s+/g, ' ').trim().slice(0, 90);
  return {
    acted: true,
    index: idx,
    clickRef: clickRef || `vid_${idx}`,
    title,
    href: clickable.href || '',
    message: `Membuka video #${idx}: ${title}`
  };
}

function injectedReadVideoInfo() {
  const isTopFrame = window === window.top;
  const queryAllDeep = (selector) => {
    const out = [];
    const visit = (root) => {
      try { out.push(...root.querySelectorAll(selector)); } catch (_) {}
      try {
        for (const el of root.querySelectorAll('*')) {
          if (el.shadowRoot) visit(el.shadowRoot);
        }
      } catch (_) {}
    };
    visit(document);
    return out;
  };
  const firstText = (selectors) => {
    for (const sel of selectors) {
      const el = document.querySelector(sel);
      const t = (el?.innerText || el?.getAttribute?.('content') || el?.getAttribute?.('aria-label') || '').replace(/\s+/g, ' ').trim();
      if (t) return t;
    }
    return '';
  };
  const fmtTime = (sec) => {
    if (!Number.isFinite(sec) || sec <= 0) return '';
    const s = Math.floor(sec);
    const h = Math.floor(s / 3600);
    const m = Math.floor((s % 3600) / 60);
    const rem = s % 60;
    return h > 0
      ? `${h}:${String(m).padStart(2, '0')}:${String(rem).padStart(2, '0')}`
      : `${m}:${String(rem).padStart(2, '0')}`;
  };

  const vids = queryAllDeep('video');
  vids.sort((a, b) => {
    const aPlay = !a.paused ? 1 : 0;
    const bPlay = !b.paused ? 1 : 0;
    if (aPlay !== bPlay) return bPlay - aPlay;
    const ra = a.getBoundingClientRect();
    const rb = b.getBoundingClientRect();
    return (rb.width * rb.height) - (ra.width * ra.height);
  });
  const vid = vids[0] || null;
  let video = { found: false, playing: false, muted: false, volume: 1, currentTime: 0, duration: 0, durationFormatted: '', area: 0 };
  if (vid) {
    const vr = vid.getBoundingClientRect();
    const dur = Number.isFinite(vid.duration) ? vid.duration : 0;
    video = {
      found: true,
      playing: !vid.paused && !vid.ended,
      muted: !!vid.muted,
      volume: Number((vid.volume ?? 1).toFixed(2)),
      currentTime: Number((vid.currentTime || 0).toFixed(1)),
      duration: Number(dur.toFixed(1)),
      durationFormatted: fmtTime(dur),
      area: Math.round(vr.width * vr.height)
    };
  }

  if (!isTopFrame) {
    return { isTopFrame, video };
  }

  const title = firstText([
    'h1.ytd-watch-metadata yt-formatted-string',
    'ytd-watch-metadata h1',
    '[data-e2e="browse-video-desc"]',
    '[data-e2e="video-desc"]',
    'h1.video-title',
    '.bstar-meta__title',
    'meta[property="og:title"]',
    'h1'
  ]) || document.title || '';

  const channel = firstText([
    'ytd-watch-metadata ytd-channel-name a',
    '#owner ytd-channel-name a',
    '[data-e2e="browse-username"]',
    '[data-e2e="video-author-uniqueid"]',
    '.up-name',
    '.bstar-meta__author',
    'meta[name="author"]'
  ]);

  const statsParts = [];
  const views = firstText([
    '#info-container #info span',
    'ytd-video-view-count-renderer',
    '.view-text',
    '[data-e2e="video-views"]'
  ]);
  const likes = firstText([
    'like-button-view-model button',
    '[data-e2e="like-count"]',
    '[data-e2e="browse-like-count"]',
    '.video-like-info'
  ]);
  if (views) statsParts.push(views);
  if (likes) statsParts.push(`Likes: ${likes}`);

  const description = firstText([
    '#description-inline-expander',
    'ytd-text-inline-expander',
    '[data-e2e="video-desc"]',
    '.desc-info-text',
    'meta[name="description"]'
  ]).slice(0, 600);

  return {
    isTopFrame,
    url: location.href,
    title: title.slice(0, 180),
    channel: channel.slice(0, 80),
    stats: statsParts.join(' | ').slice(0, 160),
    description,
    duration: video.durationFormatted,
    video
  };
}

function injectedReadPageText(maxChars) {
  const title = document.title || '';
  const url = location.href;
  const root = document.querySelector('#mw-content-text, article, main, [role="main"]') || document.body;
  if (!root) return { title, url, text: '', charCount: 0 };

  const clone = root.cloneNode(true);
  const removeSelectors = [
    'script', 'style', 'noscript', 'svg', 'canvas', 'iframe',
    'nav', 'header', 'footer', 'aside',
    '.mw-editsection', '.navbox', '.vertical-navbox', '.reflist',
    '[aria-hidden="true"]', '[hidden]'
  ];
  try {
    for (const junk of clone.querySelectorAll(removeSelectors.join(','))) {
      junk.remove();
    }
  } catch (_) {}

  const raw = (clone.innerText || clone.textContent || '')
    .replace(/\r/g, '')
    .replace(/[ \t]+\n/g, '\n')
    .replace(/\n{3,}/g, '\n\n')
    .trim();

  const text = raw.slice(0, maxChars);
  return { title, url, text, charCount: text.length };
}

function injectedSearchOnPage(payload) {
  const query = String(payload?.query || '').trim();
  const shouldSubmit = payload?.submit !== false;
  if (!query) return { acted: false, priority: 0, message: 'Query pencarian kosong.' };

  const flashClickHighlight = (el) => {
    if (!el || !el.getBoundingClientRect) return;
    try {
      const r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) return;
      const box = document.createElement('div');
      box.setAttribute('data-coredeck-flash', '1');
      Object.assign(box.style, {
        position: 'fixed',
        left: `${Math.max(0, r.left - 2)}px`,
        top: `${Math.max(0, r.top - 2)}px`,
        width: `${Math.max(8, r.width + 4)}px`,
        height: `${Math.max(8, r.height + 4)}px`,
        border: '2px solid #10B981',
        borderRadius: '8px',
        boxShadow: '0 0 0 4px rgba(16, 185, 129, 0.28), 0 0 18px rgba(16, 185, 129, 0.45)',
        pointerEvents: 'none',
        zIndex: '2147483647',
        boxSizing: 'border-box',
        opacity: '1',
        transition: 'opacity 220ms ease-out, transform 220ms ease-out'
      });
      (document.body || document.documentElement).appendChild(box);
      setTimeout(() => { box.style.opacity = '0'; box.style.transform = 'scale(1.03)'; }, 180);
      setTimeout(() => { try { box.remove(); } catch (_) {} }, 410);
    } catch (_) {}
  };

  const queryAllDeep = (selector) => {
    const out = [];
    const visit = (root) => {
      try { out.push(...root.querySelectorAll(selector)); } catch (_) {}
      try {
        for (const el of root.querySelectorAll('*')) {
          if (el.shadowRoot) visit(el.shadowRoot);
        }
      } catch (_) {}
    };
    visit(document);
    return out;
  };

  const isVisible = (el) => {
    if (!el) return false;
    const r = el.getBoundingClientRect();
    if (r.width <= 12 || r.height <= 12) return false;
    const st = getComputedStyle(el);
    return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.02 && !el.disabled;
  };

  const searchSelectors = [
    'input[name="search_query"]',
    'input[data-e2e="search-user-input"]',
    'input[type="search"]',
    '[role="searchbox"]',
    'input[name="q"]',
    'input[name="search"]',
    'input[name="keyword"]',
    'input[aria-label*="search" i]',
    'input[aria-label*="cari" i]',
    'input[placeholder*="search" i]',
    'input[placeholder*="cari" i]',
    'form[role="search"] input[type="text"]',
    'header input[type="text"]'
  ];

  const findSearchInput = () => {
    for (const sel of searchSelectors) {
      const nodes = queryAllDeep(sel).filter(isVisible);
      if (nodes.length > 0) return nodes[0];
    }
    return null;
  };

  let input = findSearchInput();

  // If collapsed behind a search icon button, click it once and re-check
  if (!input) {
    const toggleBtn = queryAllDeep(
      'button[aria-label*="search" i], button[aria-label*="cari" i], [data-e2e="search-button"], .search-icon'
    ).filter(isVisible)[0];
    if (toggleBtn) {
      flashClickHighlight(toggleBtn);
      toggleBtn.click();
      input = findSearchInput();
    }
  }

  if (!input) {
    return { acted: false, priority: 0, message: 'Kotak pencarian tidak ditemukan di halaman ini.' };
  }

  try { input.scrollIntoView({ behavior: 'instant', block: 'center' }); } catch (_) {}
  flashClickHighlight(input);
  input.focus();

  // Use native value setter so React/Vue/Polymer/Lit inputs pick up the change reliably
  if (input.tagName === 'INPUT' || input.tagName === 'TEXTAREA') {
    const proto = input.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
    const setter = Object.getOwnPropertyDescriptor(proto, 'value')?.set;
    if (setter) setter.call(input, query);
    else input.value = query;
  } else if (input.isContentEditable) {
    input.textContent = query;
  }

  input.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, data: query, inputType: 'insertText' }));
  input.dispatchEvent(new Event('change', { bubbles: true, composed: true }));

  if (shouldSubmit) {
    const enterInit = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true, composed: true };
    input.dispatchEvent(new KeyboardEvent('keydown', enterInit));
    input.dispatchEvent(new KeyboardEvent('keypress', enterInit));
    input.dispatchEvent(new KeyboardEvent('keyup', enterInit));

    const form = input.closest?.('form');
    if (form) {
      const submitBtn = form.querySelector('button[type="submit"], input[type="submit"], button[aria-label*="search" i], button[aria-label*="cari" i], #search-icon-legacy');
      if (submitBtn && isVisible(submitBtn)) {
        submitBtn.click();
      } else if (typeof form.requestSubmit === 'function') {
        try { form.requestSubmit(); } catch (_) {}
      } else {
        try { form.submit(); } catch (_) {}
      }
    }
  }

  return {
    acted: true,
    priority: 15,
    query,
    message: `Mencari "${query}" di halaman ini.`
  };
}

function injectedPlayerControl(payload) {
  const rawAction = String(payload?.control || payload?.action || '').trim().toLowerCase();
  const isTopFrame = window === window.top;

  const flashClickHighlight = (el) => {
    if (!el || !el.getBoundingClientRect) return;
    try {
      const r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) return;
      const box = document.createElement('div');
      box.setAttribute('data-coredeck-flash', '1');
      Object.assign(box.style, {
        position: 'fixed',
        left: `${Math.max(0, r.left - 2)}px`,
        top: `${Math.max(0, r.top - 2)}px`,
        width: `${Math.max(8, r.width + 4)}px`,
        height: `${Math.max(8, r.height + 4)}px`,
        border: '2px solid #10B981',
        borderRadius: '8px',
        boxShadow: '0 0 0 4px rgba(16, 185, 129, 0.28), 0 0 18px rgba(16, 185, 129, 0.45)',
        pointerEvents: 'none',
        zIndex: '2147483647',
        boxSizing: 'border-box',
        opacity: '1',
        transition: 'opacity 220ms ease-out, transform 220ms ease-out'
      });
      (document.body || document.documentElement).appendChild(box);
      setTimeout(() => { box.style.opacity = '0'; box.style.transform = 'scale(1.03)'; }, 180);
      setTimeout(() => { try { box.remove(); } catch (_) {} }, 410);
    } catch (_) {}
  };

  const queryAllDeep = (selector) => {
    const out = [];
    const visit = (root) => {
      try { out.push(...root.querySelectorAll(selector)); } catch (_) {}
      try {
        for (const el of root.querySelectorAll('*')) {
          if (el.shadowRoot) visit(el.shadowRoot);
        }
      } catch (_) {}
    };
    visit(document);
    return out;
  };

  const isVisible = (el) => {
    if (!el) return false;
    const r = el.getBoundingClientRect();
    if (r.width <= 4 || r.height <= 4) return false;
    const st = getComputedStyle(el);
    return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.02;
  };

  const findBestInViewport = (selectors) => {
    const vh = window.innerHeight || 900;
    const vw = window.innerWidth || 1600;
    const centerY = vh / 2;
    let best = null;
    let bestDist = Infinity;

    for (const sel of selectors) {
      const nodes = queryAllDeep(sel).filter(isVisible);
      for (const el of nodes) {
        const r = el.getBoundingClientRect();
        if (r.bottom <= 0 || r.top >= vh || r.right <= 0 || r.left >= vw) continue;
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

  const clickWithFlash = (el) => {
    const target = el.closest?.('button, a, [role="button"]') || el;
    flashClickHighlight(target);
    target.click();
    return target;
  };

  const video = findBestVideo();

  if (rawAction === 'play' || rawAction === 'pause' || rawAction === 'toggle_play' || rawAction === 'play_pause') {
    const playerBtn = findBestInViewport([
      'button.ytp-play-button',
      'button.ytp-large-play-button',
      '.bpx-player-ctrl-play',
      '.bilibili-player-video-btn-start',
      '[data-e2e="video-play-icon"]',
      '.xgplayer-play',
      '.plyr__control--overlaid',
      '[data-plyr="play"]',
      '.vjs-big-play-button',
      '.vjs-play-control',
      '.jw-display-icon-container',
      '.jw-icon-playback',
      '.dplayer-play-icon',
      '.art-state',
      '.art-control-playAndPause',
      '[class*="play-overlay" i]',
      '[class*="play-btn" i]',
      '[class*="play_btn" i]',
      'button[aria-label*="Play" i]',
      'button[aria-label*="Pause" i]',
      '[role="button"][aria-label*="Play" i]'
    ]);
    if (video) {
      if (rawAction === 'play') {
        if (video.paused) {
          flashClickHighlight(video);
          video.play().catch(() => { if (playerBtn) clickWithFlash(playerBtn); });
        }
        return { acted: true, priority: 15, playing: true, message: 'Video diputar' };
      }
      if (rawAction === 'pause') {
        if (!video.paused) {
          flashClickHighlight(video);
          video.pause();
        }
        return { acted: true, priority: 15, playing: false, message: 'Video dijeda' };
      }
    }
    if (playerBtn) {
      clickWithFlash(playerBtn);
      return { acted: true, priority: 14, message: 'Toggle Play/Pause pemutar video' };
    }
    if (video) {
      flashClickHighlight(video);
      if (video.paused) {
        video.play().catch(() => {});
        return { acted: true, priority: 13, playing: true, message: 'Video diputar' };
      }
      video.pause();
      return { acted: true, priority: 13, playing: false, message: 'Video dijeda' };
    }
    // Fake player / lazy iframe fallback: click centered poster wrapper or player iframe overlay
    const lazyIframe = queryAllDeep('iframe').find((f) => {
      if (!isVisible(f)) return false;
      const r = f.getBoundingClientRect();
      return r.width >= 260 && r.height >= 150 && r.bottom > 0 && r.top < (window.innerHeight || 900);
    });
    if (lazyIframe) {
      const wrapper = lazyIframe.parentElement;
      const overlayPlay = wrapper?.querySelector?.('button, [role="button"], [class*="play" i], svg');
      if (overlayPlay && isVisible(overlayPlay)) {
        clickWithFlash(overlayPlay);
        return { acted: true, priority: 11, message: 'Tombol Play overlay anime diklik' };
      }
      flashClickHighlight(lazyIframe);
      try { lazyIframe.focus(); } catch (_) {}
      if (wrapper) {
        const r = lazyIframe.getBoundingClientRect();
        const cx = r.left + r.width / 2;
        const cy = r.top + r.height / 2;
        wrapper.dispatchEvent(new MouseEvent('click', { clientX: cx, clientY: cy, bubbles: true }));
      }
      return { acted: true, priority: 7, message: 'Player iframe difokuskan untuk mulai putar' };
    }
    const audio = queryAllDeep('audio')[0];
    if (audio) {
      if (rawAction === 'play') audio.play().catch(() => {});
      else if (rawAction === 'pause') audio.pause();
      else if (audio.paused) audio.play().catch(() => {});
      else audio.pause();
      return { acted: true, priority: 8, message: audio.paused ? 'Audio dijeda' : 'Audio diputar' };
    }
    return { acted: false, priority: 0, message: 'Tidak ada pemutar media di halaman ini' };
  }

  if (rawAction === 'mute' || rawAction === 'unmute' || rawAction === 'toggle_mute') {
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
    if (rawAction === 'mute' && currentlyMuted === true) {
      return { acted: true, priority: 10, muted: true, message: 'Video sudah dalam kondisi mute' };
    }
    if (rawAction === 'unmute' && currentlyMuted === false) {
      return { acted: true, priority: 10, muted: false, message: 'Suara video sudah aktif' };
    }
    if (muteBtn) {
      clickWithFlash(muteBtn);
      if (video) {
        if (rawAction === 'mute' && !video.muted) video.muted = true;
        if (rawAction === 'unmute') {
          video.muted = false;
          if (video.volume === 0) video.volume = 0.6;
        }
      }
      const nextMuted = rawAction === 'mute' ? true : (rawAction === 'unmute' ? false : !!video?.muted);
      return { acted: true, priority: 15, muted: nextMuted, message: nextMuted ? 'Video dibisukan' : 'Suara video dinyalakan' };
    }
    if (video) {
      flashClickHighlight(video);
      const nextMuted = rawAction === 'mute' ? true : (rawAction === 'unmute' ? false : !video.muted);
      video.muted = nextMuted;
      if (!nextMuted && video.volume === 0) video.volume = 0.6;
      return { acted: true, priority: 12, muted: nextMuted, message: nextMuted ? 'Video dibisukan' : 'Suara video dinyalakan' };
    }
    if (isTopFrame) {
      const t = document.activeElement || document.body;
      t.dispatchEvent(new KeyboardEvent('keydown', { key: 'm', code: 'KeyM', keyCode: 77, bubbles: true }));
      t.dispatchEvent(new KeyboardEvent('keyup', { key: 'm', code: 'KeyM', keyCode: 77, bubbles: true }));
      return { acted: true, priority: 2, message: 'Toggle mute (tombol M) dikirim' };
    }
    return { acted: false, priority: 0, message: 'Pemutar video tidak ditemukan' };
  }

  if (rawAction === 'volume_up' || rawAction === 'volume_down') {
    const media = video || queryAllDeep('audio')[0];
    if (!media) return { acted: false, priority: 0, message: 'Tidak ada elemen video/audio di halaman ini' };
    const rawStep = Number(payload?.step);
    const step = Number.isFinite(rawStep) && rawStep > 0 ? Math.min(0.5, rawStep) : 0.18;
    const delta = rawAction === 'volume_up' ? step : -step;
    if (delta > 0 && media.muted) media.muted = false;
    const nextVol = Math.max(0, Math.min(1, Number((media.volume + delta).toFixed(2))));
    media.volume = nextVol;
    if (nextVol === 0) media.muted = true;
    flashClickHighlight(media);
    return { acted: true, priority: 13, volume: nextVol, message: `Volume pemutar video diatur ke ${Math.round(nextVol * 100)}%` };
  }

  if (rawAction === 'fullscreen') {
    const fsBtn = findBestInViewport([
      'button.ytp-fullscreen-button',
      '.bpx-player-ctrl-full',
      '.bilibili-player-video-btn-fullscreen',
      '[data-e2e="fullscreen-icon"]',
      '[data-plyr="fullscreen"]',
      '.vjs-fullscreen-control',
      '.jw-icon-fullscreen',
      '.dplayer-full-icon',
      '.art-control-fullscreen',
      'button[aria-label*="Full screen" i]',
      'button[aria-label*="Fullscreen" i]',
      'button[aria-label*="Layar penuh" i]'
    ]);
    if (fsBtn) {
      clickWithFlash(fsBtn);
      return { acted: true, priority: 15, message: 'Toggle fullscreen pemutar video' };
    }
    if (document.fullscreenElement) {
      document.exitFullscreen().catch(() => {});
      return { acted: true, priority: 12, message: 'Keluar dari fullscreen' };
    }
    if (video && typeof video.requestFullscreen === 'function') {
      flashClickHighlight(video);
      video.requestFullscreen().catch(() => {});
      return { acted: true, priority: 12, message: 'Masuk fullscreen video' };
    }
    return { acted: false, priority: 0, message: 'Tombol fullscreen tidak ditemukan' };
  }

  if (rawAction === 'seek') {
    const hasPercent = payload?.percent !== undefined && payload?.percent !== null && Number.isFinite(Number(payload.percent));
    const hasDelta = payload?.deltaSeconds !== undefined && payload?.deltaSeconds !== null && Number.isFinite(Number(payload.deltaSeconds));
    if (video && Number.isFinite(video.duration) && video.duration > 0) {
      let targetTime = video.currentTime || 0;
      if (hasPercent) {
        const pct = Math.max(0, Math.min(100, Number(payload.percent)));
        targetTime = (pct / 100) * video.duration;
      } else if (hasDelta) {
        targetTime = Math.max(0, Math.min(video.duration, targetTime + Number(payload.deltaSeconds)));
      }
      video.currentTime = targetTime;
      const slider = findBestInViewport(['.ytp-progress-bar', '[role="slider"]', 'input[type="range"]']);
      flashClickHighlight(slider || video);
      return {
        acted: true,
        priority: 15,
        currentTime: Number(targetTime.toFixed(1)),
        duration: Number(video.duration.toFixed(1)),
        message: `Seek ke ${Math.round(targetTime)}s`
      };
    }
    // Fallback to role="slider" click if percent provided
    const slider = findBestInViewport(['.ytp-progress-bar', '[role="slider"]', 'input[type="range"]']);
    if (slider && hasPercent) {
      const pct = Math.max(0, Math.min(100, Number(payload.percent))) / 100;
      const r = slider.getBoundingClientRect();
      const clientX = r.left + r.width * pct;
      const clientY = r.top + r.height / 2;
      flashClickHighlight(slider);
      slider.dispatchEvent(new MouseEvent('mousedown', { clientX, clientY, bubbles: true }));
      slider.dispatchEvent(new MouseEvent('mouseup', { clientX, clientY, bubbles: true }));
      slider.dispatchEvent(new MouseEvent('click', { clientX, clientY, bubbles: true }));
      return { acted: true, priority: 10, message: `Seek slider ke ${Math.round(pct * 100)}%` };
    }
    return { acted: false, priority: 0, message: 'Pemutar/slider seek tidak ditemukan' };
  }

  if (rawAction === 'like') {
    const btn = findBestInViewport([
      'like-button-view-model button',
      'button[aria-label*="like this video" i]',
      '[data-e2e="like-icon"]',
      '[data-e2e="browse-like-icon"]',
      '[data-testid="like"]',
      '.video-like',
      'button[aria-label*="Suka" i]',
      'button[aria-label*="Like" i]'
    ]);
    if (btn) {
      clickWithFlash(btn);
      return { acted: true, priority: 14, message: 'Tombol Like diklik' };
    }
    return { acted: false, priority: 0, message: 'Tombol Like tidak ditemukan' };
  }

  if (rawAction === 'save' || rawAction === 'bookmark' || rawAction === 'bookmark_video' || rawAction === 'save_video') {
    const btn = findBestInViewport([
      '[data-e2e="undefined-icon"]',
      '[data-e2e="bookmark-icon"]',
      '[data-e2e="browse-bookmark-icon"]',
      '.video-fav',
      'button[aria-label*="Add to Favorites" i]',
      'button[aria-label*="Remove from Favorites" i]',
      'button[aria-label*="Bookmark" i]',
      'button[aria-label*="Save" i]',
      'button[aria-label*="Simpan" i]',
      'button[aria-label*="Favorit" i]'
    ]);
    if (btn) {
      clickWithFlash(btn);
      return { acted: true, priority: 15, message: 'Tombol Save/Bookmark diklik' };
    }
    return { acted: false, priority: 0, message: 'Tombol Save/Bookmark tidak ditemukan' };
  }

  if (rawAction === 'comment') {
    const btn = findBestInViewport([
      '[data-e2e="comment-icon"]',
      '[data-e2e="browse-comment-icon"]',
      '#placeholder-area',
      'button[aria-label*="Comment" i]',
      'button[aria-label*="Komentar" i]',
      '#comments'
    ]);
    if (btn) {
      try { btn.scrollIntoView({ behavior: 'smooth', block: 'center' }); } catch (_) {}
      clickWithFlash(btn);
      return { acted: true, priority: 14, message: 'Bagian komentar dibuka' };
    }
    return { acted: false, priority: 0, message: 'Tombol/kolom komentar tidak ditemukan' };
  }

  if (rawAction === 'share') {
    const btn = findBestInViewport([
      '[data-e2e="share-icon"]',
      '[data-e2e="browse-share-icon"]',
      '.video-share',
      'button[aria-label*="Share" i]',
      'button[aria-label*="Bagikan" i]'
    ]);
    if (btn) {
      clickWithFlash(btn);
      return { acted: true, priority: 14, message: 'Tombol Share diklik' };
    }
    return { acted: false, priority: 0, message: 'Tombol Share tidak ditemukan' };
  }

  return { acted: false, priority: 0, message: `Kontrol pemutar '${rawAction}' tidak dikenali` };
}

function injectedClickElement(payload) {
  const flashClickHighlight = (el) => {
    if (!el || !el.getBoundingClientRect) return;
    try {
      const r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) return;
      const box = document.createElement('div');
      box.setAttribute('data-coredeck-flash', '1');
      Object.assign(box.style, {
        position: 'fixed',
        left: `${Math.max(0, r.left - 2)}px`,
        top: `${Math.max(0, r.top - 2)}px`,
        width: `${Math.max(8, r.width + 4)}px`,
        height: `${Math.max(8, r.height + 4)}px`,
        border: '2px solid #10B981',
        borderRadius: '8px',
        boxShadow: '0 0 0 4px rgba(16, 185, 129, 0.28), 0 0 18px rgba(16, 185, 129, 0.45)',
        pointerEvents: 'none',
        zIndex: '2147483647',
        boxSizing: 'border-box',
        opacity: '1',
        transition: 'opacity 220ms ease-out, transform 220ms ease-out'
      });
      (document.body || document.documentElement).appendChild(box);
      setTimeout(() => { box.style.opacity = '0'; box.style.transform = 'scale(1.03)'; }, 180);
      setTimeout(() => { try { box.remove(); } catch (_) {} }, 410);
    } catch (_) {}
  };

  const queryAllDeep = (selector) => {
    const out = [];
    const visit = (root) => {
      try { out.push(...root.querySelectorAll(selector)); } catch (_) {}
      try {
        for (const el of root.querySelectorAll('*')) {
          if (el.shadowRoot) visit(el.shadowRoot);
        }
      } catch (_) {}
    };
    visit(document);
    return out;
  };

  const isVisible = (el) => {
    if (!el) return false;
    const r = el.getBoundingClientRect();
    if (r.width <= 4 || r.height <= 4) return false;
    const st = getComputedStyle(el);
    return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.02;
  };

  let target = null;
  const clickRef = String(payload?.clickRef || '').trim();
  if (clickRef && window.__coredeckRefs && window.__coredeckRefs[clickRef]) {
    const entry = window.__coredeckRefs[clickRef];
    const el = typeof entry.deref === 'function' ? entry.deref() : entry;
    if (el && el.isConnected) target = el;
  }

  if (!target && payload?.selector) {
    target = queryAllDeep(String(payload.selector)).filter(isVisible)[0] || null;
  }

  if (!target && payload?.text) {
    const q = String(payload.text).trim().toLowerCase();
    const candidates = queryAllDeep('a, button, [role="button"], [role="link"], input[type="submit"], [tabindex]').filter(isVisible);
    target = candidates.find((el) => {
      const hay = `${el.innerText || ''} ${el.getAttribute('aria-label') || ''} ${el.getAttribute('title') || ''}`.toLowerCase();
      return hay.includes(q);
    }) || null;
  }

  if (!target) {
    return { acted: false, priority: 0, message: 'Elemen target tidak ditemukan.' };
  }

  try { target.scrollIntoView({ behavior: 'instant', block: 'center' }); } catch (_) {}
  flashClickHighlight(target);
  target.click();
  const label = (target.innerText || target.getAttribute('aria-label') || target.getAttribute('title') || clickRef || 'elemen')
    .replace(/\s+/g, ' ').trim().slice(0, 50);
  return { acted: true, priority: 12, message: `Mengklik "${label}"` };
}

function injectedDomAction(payload) {
  const action = String(payload?.action || '').toLowerCase();
  const isTopFrame = window === window.top;

  const flashClickHighlight = (el) => {
    if (!el || !el.getBoundingClientRect) return;
    try {
      const r = el.getBoundingClientRect();
      if (r.width <= 0 || r.height <= 0) return;
      const box = document.createElement('div');
      box.setAttribute('data-coredeck-flash', '1');
      Object.assign(box.style, {
        position: 'fixed',
        left: `${Math.max(0, r.left - 2)}px`,
        top: `${Math.max(0, r.top - 2)}px`,
        width: `${Math.max(8, r.width + 4)}px`,
        height: `${Math.max(8, r.height + 4)}px`,
        border: '2px solid #10B981',
        borderRadius: '8px',
        boxShadow: '0 0 0 4px rgba(16, 185, 129, 0.28), 0 0 18px rgba(16, 185, 129, 0.45)',
        pointerEvents: 'none',
        zIndex: '2147483647',
        boxSizing: 'border-box',
        opacity: '1',
        transition: 'opacity 220ms ease-out, transform 220ms ease-out'
      });
      (document.body || document.documentElement).appendChild(box);
      setTimeout(() => { box.style.opacity = '0'; box.style.transform = 'scale(1.03)'; }, 180);
      setTimeout(() => { try { box.remove(); } catch (_) {} }, 410);
    } catch (_) {}
  };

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
      try { out.push(...root.querySelectorAll(selector)); } catch (_) {}
      try {
        for (const el of root.querySelectorAll('*')) {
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

  const clickClickable = (el) => {
    const target = el.closest?.('button, a, [role="button"]') || el;
    flashClickHighlight(target);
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
  if (action === 'click_text') {
    if (!isTopFrame) return { acted: false, priority: 0 };
    const q = String(payload?.text || '').trim().toLowerCase();
    if (!q) return { acted: false, priority: 0, message: 'Target teks kosong' };
    const candidates = queryAllDeep('a, button, [role="button"], input[type="submit"]').filter(isVisible);
    const match = candidates.find((el) => {
      const t = ((el.innerText || el.getAttribute('aria-label') || el.getAttribute('title') || '')).toLowerCase();
      return t.includes(q);
    });
    if (match) {
      clickClickable(match);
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

// Keepalive alarm + 16s ping interval to prevent MV3 service worker sleep in Helium/Chromium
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
