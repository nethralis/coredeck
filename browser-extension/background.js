const DEFAULT_WS_URL = 'ws://127.0.0.1:51820/ws/browser-ext';
const EXTENSION_VERSION =
  (typeof chrome !== 'undefined' && chrome.runtime && typeof chrome.runtime.getManifest === 'function'
    ? chrome.runtime.getManifest()?.version
    : null) || '0.21.2';
const COMMAND_TIMEOUT_MS = 10000;
const RECONNECT_INITIAL_MS = 1000;
const RECONNECT_STEADY_MS = 1500;
const KEEPALIVE_PING_MS = 16000;
const STALE_PONG_THRESHOLD_MS = 45000;
const SW_STARTED_AT = Date.now();

let ws = null;
let reconnectTimer = null;
let keepAliveInterval = null;
let reconnectAttempts = 0;
let lastActivityTs = Date.now();
let lastPongTs = Date.now();
let lastExecFrameStats = { ok: 0, failed: 0 };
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

function runKeepAliveCheck() {
  if (ws && ws.readyState === WebSocket.OPEN) {
    // Detect half-open/zombie socket after agent restart or system sleep
    if (Date.now() - lastActivityTs > STALE_PONG_THRESHOLD_MS) {
      const stale = ws;
      ws = null;
      try { stale.close(); } catch (_) {}
      currentState = { ...currentState, connected: false };
      scheduleReconnect(true);
      return;
    }
    try {
      ws.send(JSON.stringify({ type: 'ping', ts: Date.now() }));
    } catch (_) {
      const broken = ws;
      ws = null;
      try { broken.close(); } catch (_) {}
      currentState = { ...currentState, connected: false };
      scheduleReconnect(true);
    }
  } else if (!ws || ws.readyState === WebSocket.CLOSED) {
    connectWs();
  }
}

function startKeepAliveLoop() {
  if (keepAliveInterval) return;
  keepAliveInterval = setInterval(runKeepAliveCheck, KEEPALIVE_PING_MS);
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
  let socket;
  try {
    socket = new WebSocket(fullUrl);
  } catch (err) {
    currentState = { connected: false, lastError: String(err), browserName: cfg.browserName };
    scheduleReconnect(false);
    return;
  }
  ws = socket;

  socket.onopen = () => {
    if (ws !== socket) return;
    reconnectAttempts = 0;
    const now = Date.now();
    lastActivityTs = now;
    lastPongTs = now;
    currentState = { connected: true, lastError: null, browserName: cfg.browserName };
    startKeepAliveLoop();
    try {
      socket.send(JSON.stringify({ type: 'hello', browser: cfg.browserName, version: EXTENSION_VERSION }));
    } catch (_) {}
  };

  socket.onmessage = async (event) => {
    if (ws !== socket) return;
    lastActivityTs = Date.now();
    let msg;
    try {
      msg = JSON.parse(event.data);
    } catch (_) {
      return;
    }

    if (msg?.type === 'pong') {
      lastPongTs = Date.now();
      return;
    }
    if (msg?.type === 'ping') {
      lastPongTs = Date.now();
      try {
        if (ws === socket && socket.readyState === WebSocket.OPEN) {
          socket.send(JSON.stringify({ type: 'pong', ts: Date.now() }));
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
      sendExtLog({ reqId, command, ok: true, durationMs: 0, framesOk: 0, framesFailed: 0 });
      sendResponse(reqId, { ok: true, message: 'Extension reloading...' }, msg?.id);
      setTimeout(() => {
        try { chrome.runtime.reload(); } catch (_) {}
      }, 120);
      return;
    }

    const cmdStartTs = Date.now();
    lastExecFrameStats = { ok: 0, failed: 0 };
    try {
      const result = await withTimeout(handleCommand(command, payload), COMMAND_TIMEOUT_MS);
      sendExtLog({
        reqId,
        command,
        ok: true,
        durationMs: Date.now() - cmdStartTs,
        framesOk: lastExecFrameStats.ok,
        framesFailed: lastExecFrameStats.failed
      });
      sendResponse(reqId, { ok: true, ...result }, msg?.id);
    } catch (err) {
      const errText = err?.message || String(err);
      sendExtLog({
        reqId,
        command,
        ok: false,
        durationMs: Date.now() - cmdStartTs,
        framesOk: lastExecFrameStats.ok,
        framesFailed: lastExecFrameStats.failed,
        error: errText
      });
      sendResponse(reqId, { ok: false, error: errText }, msg?.id);
    }
  };

  socket.onerror = () => {
    if (ws !== socket) return;
    currentState = { connected: false, lastError: 'Gagal terhubung ke CoreDeck Agent (127.0.0.1:51820)', browserName: cfg.browserName };
  };

  socket.onclose = () => {
    if (ws !== socket) return;
    ws = null;
    currentState = { ...currentState, connected: false };
    scheduleReconnect(false);
  };
}

function sendExtLog(entry) {
  try {
    if (!ws || ws.readyState !== WebSocket.OPEN) return;
    const now = Date.now();
    ws.send(JSON.stringify({
      type: 'ext_log',
      reqId: entry.reqId || '-',
      command: entry.command || '-',
      ok: entry.ok !== false,
      durationMs: Math.max(0, Number(entry.durationMs || 0)),
      framesOk: Number(entry.framesOk || 0),
      framesFailed: Number(entry.framesFailed || 0),
      swAgeMs: Math.max(0, now - SW_STARTED_AT),
      lastPongMs: Math.max(0, now - lastPongTs),
      error: entry.error ? String(entry.error).slice(0, 160) : undefined
    }));
  } catch (_) {}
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

function isBlankOrNewTabUrl(rawUrl) {
  const u = String(rawUrl || '').trim().toLowerCase();
  if (!u) return true;
  if (u === 'about:blank' || u === 'about:newtab') return true;
  return /^(chrome|edge|helium|brave|vivaldi|opera|arc):\/\/(newtab|startpage|new-tab-page)\/?([?#].*)?$/.test(u);
}

function isBlankOrNewTabTab(tab) {
  if (!tab) return false;
  const pending = String(tab.pendingUrl || '').trim();
  if (pending && !isBlankOrNewTabUrl(pending)) return false;
  return isBlankOrNewTabUrl(tab.url);
}

function normalizeUrlForExactMatch(rawUrl) {
  const s = String(rawUrl || '').trim();
  if (!s) return null;
  try {
    const parsed = new URL(s);
    if (parsed.protocol !== 'http:' && parsed.protocol !== 'https:') return null;
    const host = parsed.hostname.toLowerCase().replace(/^www\./, '');
    const path = parsed.pathname.replace(/\/+$/, '') || '/';
    return `${parsed.protocol}//${host}${parsed.port ? ':' + parsed.port : ''}${path}${parsed.search}${parsed.hash}`;
  } catch (_) {
    return null;
  }
}

async function handleOpenUrl(payload = {}) {
  let rawUrl = String(payload.url || '').trim();
  if (!rawUrl) throw new Error('URL kosong.');
  if (!/^[a-zA-Z][a-zA-Z0-9+.-]*:/.test(rawUrl)) {
    if (!/\s/.test(rawUrl) && rawUrl.includes('.')) {
      rawUrl = `https://${rawUrl}`;
    } else {
      throw new Error('Format URL tidak valid.');
    }
  }
  let parsedTarget;
  try {
    parsedTarget = new URL(rawUrl);
  } catch (_) {
    throw new Error('Format URL tidak valid.');
  }
  if (parsedTarget.protocol !== 'http:' && parsedTarget.protocol !== 'https:') {
    throw new Error('Hanya URL http:// atau https:// yang didukung.');
  }
  const url = parsedTarget.toString();
  const targetNorm = normalizeUrlForExactMatch(url);
  const reuseBlank = payload.reuseBlank !== false;
  const reuseExisting = payload.reuseExisting !== false;

  const windowTabs = await getWindowTabsOrdered();
  const allTabs = await chrome.tabs.query({});
  const orderedAll = [
    ...windowTabs,
    ...allTabs.filter((t) => !windowTabs.some((wt) => wt.id === t.id))
  ];
  const activeTab = windowTabs.find((t) => t.active) || orderedAll.find((t) => t.active) || null;

  // 1. Reuse if an existing tab is already on the exact target URL (zero duplicate tabs)
  if (reuseExisting && targetNorm) {
    const exactCandidates = activeTab
      ? [activeTab, ...orderedAll.filter((t) => t.id !== activeTab.id)]
      : orderedAll;
    const exactMatch = exactCandidates.find((t) => {
      const curNorm = normalizeUrlForExactMatch(t.pendingUrl || t.url);
      return curNorm && curNorm === targetNorm;
    });
    if (exactMatch && typeof exactMatch.id === 'number') {
      const focused = await chrome.tabs.update(exactMatch.id, { active: true });
      if (focused?.windowId) {
        try { await chrome.windows.update(focused.windowId, { focused: true }); } catch (_) {}
      }
      return {
        opened: true,
        reused: true,
        reuseReason: 'exact_url',
        tabId: focused?.id ?? exactMatch.id,
        windowId: focused?.windowId ?? exactMatch.windowId,
        url: focused?.url || exactMatch.url || url,
        title: focused?.title || exactMatch.title || '',
        message: `Tab "${focused?.title || exactMatch.title || parsedTarget.hostname}" udah kebuka, langsung gue pindahin ke situ.`
      };
    }
  }

  // 2. Reuse active blank/newtab or an existing non-pinned blank/newtab in the current window
  if (reuseBlank) {
    let blankTarget = null;
    if (activeTab && !activeTab.pinned && isBlankOrNewTabTab(activeTab)) {
      blankTarget = activeTab;
    } else {
      blankTarget = windowTabs.find((t) => !t.pinned && isBlankOrNewTabTab(t)) || null;
    }
    if (blankTarget && typeof blankTarget.id === 'number') {
      const updated = await chrome.tabs.update(blankTarget.id, { url, active: true });
      if (updated?.windowId) {
        try { await chrome.windows.update(updated.windowId, { focused: true }); } catch (_) {}
      }
      return {
        opened: true,
        reused: true,
        reuseReason: 'blank_tab',
        tabId: updated?.id ?? blankTarget.id,
        windowId: updated?.windowId ?? blankTarget.windowId,
        url,
        title: updated?.title || '',
        message: `Udah gue buka ${parsedTarget.hostname} di tab kosong yang ada.`
      };
    }
  }

  // 3. No blank/exact tab available -> open a single new tab in the active window (or new window if none)
  const targetWindowId = activeTab?.windowId ?? windowTabs[0]?.windowId;
  try {
    const created = await chrome.tabs.create({
      url,
      active: true,
      ...(typeof targetWindowId === 'number' ? { windowId: targetWindowId } : {})
    });
    if (created?.windowId) {
      try { await chrome.windows.update(created.windowId, { focused: true }); } catch (_) {}
    }
    return {
      opened: true,
      reused: false,
      reuseReason: 'new_tab',
      tabId: created?.id,
      windowId: created?.windowId,
      url,
      title: created?.title || '',
      message: `Udah gue buka ${parsedTarget.hostname}.`
    };
  } catch (_) {
    const win = await chrome.windows.create({ url, focused: true });
    const firstTab = win?.tabs?.[0];
    return {
      opened: true,
      reused: false,
      reuseReason: 'new_window',
      tabId: firstTab?.id,
      windowId: win?.id,
      url,
      title: firstTab?.title || '',
      message: `Udah gue buka ${parsedTarget.hostname}.`
    };
  }
}

const TAB_QUERY_ALIASES = {
  wa: ['whatsapp', 'web.whatsapp.com'],
  whatsapp: ['whatsapp', 'web.whatsapp.com'],
  yt: ['youtube', 'youtu.be'],
  youtube: ['youtube', 'youtu.be'],
  ig: ['instagram'],
  fb: ['facebook'],
  tt: ['tiktok'],
  gh: ['github'],
  x: ['x.com', 'twitter.com', 'twitter'],
  twitter: ['twitter.com', 'x.com', 'twitter'],
  nf: ['netflix'],
  bili: ['bilibili'],
  gmail: ['mail.google.com', 'gmail'],
  mail: ['mail.google.com', 'gmail', 'outlook'],
  drive: ['drive.google.com'],
  gdrive: ['drive.google.com'],
  docs: ['docs.google.com'],
  gpt: ['chatgpt.com', 'chatgpt', 'openai'],
  chatgpt: ['chatgpt.com', 'chatgpt']
};

function bigramSimilarity(a, b) {
  if (!a || !b || a.length < 2 || b.length < 2) return 0;
  const map = new Map();
  for (let i = 0; i < a.length - 1; i++) {
    const bg = a.slice(i, i + 2);
    map.set(bg, (map.get(bg) || 0) + 1);
  }
  let overlap = 0;
  for (let i = 0; i < b.length - 1; i++) {
    const bg = b.slice(i, i + 2);
    const cnt = map.get(bg) || 0;
    if (cnt > 0) {
      overlap++;
      map.set(bg, cnt - 1);
    }
  }
  return (2 * overlap) / ((a.length - 1) + (b.length - 1));
}

function scoreTabForQuery(tab, rawQuery, inCurrentWindow) {
  const q = rawQuery.trim().toLowerCase();
  if (!q) return { score: 0, explicitMatch: false };

  const title = String(tab.title || '').toLowerCase();
  const url = String(tab.url || '').toLowerCase();
  let host = '';
  try {
    host = new URL(url).hostname.toLowerCase().replace(/^www\./, '');
  } catch (_) {}

  const aliases = TAB_QUERY_ALIASES[q] || [];
  let score = 0;
  let explicitMatch = false;

  if (aliases.length > 0) {
    for (const a of aliases) {
      if (host.includes(a) || title.includes(a)) {
        score = Math.max(score, host.includes(a) ? 110 : 100);
        explicitMatch = true;
      }
    }
  }

  if (host && (host === q || host.startsWith(q + '.') || host.includes(q))) {
    score = Math.max(score, host === q || host.startsWith(q + '.') ? 105 : 92);
    explicitMatch = true;
  }

  if (title.includes(q)) {
    score = Math.max(score, title === q ? 100 : 86);
    explicitMatch = true;
  } else if (url.includes(q) && q.length >= 3) {
    score = Math.max(score, 74);
    explicitMatch = true;
  }

  // Multi-word token matching
  const tokens = q.split(/\s+/).filter((t) => t.length >= 2);
  if (tokens.length > 0) {
    const hay = `${title} ${host} ${url}`;
    const expandedHits = tokens.filter((tok) => {
      if (hay.includes(tok)) return true;
      const tokAliases = TAB_QUERY_ALIASES[tok];
      return Array.isArray(tokAliases) && tokAliases.some((a) => hay.includes(a));
    });
    if (expandedHits.length === tokens.length) {
      score = Math.max(score, 78 + Math.min(12, tokens.length * 4));
      explicitMatch = true;
    } else if (expandedHits.length > 0) {
      const ratio = expandedHits.length / tokens.length;
      score = Math.max(score, Math.round(45 * ratio));
    }
  }

  // Fuzzy similarity against title words & domain stem (never marks pinned as explicitMatch)
  if (score < 45 && q.length >= 3) {
    const hostStem = host.split('.')[0] || '';
    const words = `${title} ${hostStem}`.split(/[^a-z0-9]+/).filter((w) => w.length >= 3);
    let bestSim = bigramSimilarity(q, hostStem);
    for (const w of words) {
      const sim = bigramSimilarity(q, w);
      if (sim > bestSim) bestSim = sim;
    }
    if (bestSim >= 0.52) {
      score = Math.max(score, Math.round(bestSim * 62));
    }
  }

  if (score > 0) {
    if (inCurrentWindow) score += 4;
    if (!tab.active) score += 1;
  }

  return { score, explicitMatch };
}

async function handleSwitchTab(payload = {}) {
  // 1. Explicit numeric tabId (direct click from mobile Tabs UI)
  if (payload.tabId !== undefined && payload.tabId !== null && String(payload.tabId).trim() !== '') {
    const tabId = Number(payload.tabId);
    if (!Number.isFinite(tabId)) throw new Error('ID tab tidak valid.');
    const tab = await chrome.tabs.update(tabId, { active: true });
    if (tab && tab.windowId) {
      try { await chrome.windows.update(tab.windowId, { focused: true }); } catch (_) {}
    }
    return {
      switched: true,
      tabId: tab?.id ?? tabId,
      title: tab?.title || '',
      url: tab?.url || '',
      pinned: Boolean(tab?.pinned),
      message: `Udah pindah ke tab "${tab?.title || tabId}".`
    };
  }

  const includePinned = payload.includePinned === true || payload.allowPinned === true;
  const windowTabs = await getWindowTabsOrdered();
  const windowTabIds = new Set(windowTabs.map((t) => t.id));
  const allTabs = await chrome.tabs.query({});
  const orderedAll = [
    ...windowTabs,
    ...allTabs.filter((t) => !windowTabIds.has(t.id))
  ];

  // 2. Fuzzy / title / domain query match
  const rawQuery = String(payload.query || payload.titleMatch || payload.name || '').trim();
  if (rawQuery) {
    const scored = [];
    for (const t of orderedAll) {
      const res = scoreTabForQuery(t, rawQuery, windowTabIds.has(t.id));
      if (res.score <= 0) continue;
      // Skip pinned tabs by default UNLESS includePinned === true OR query explicitly matches that pinned tab
      if (t.pinned && !includePinned && !res.explicitMatch) continue;
      scored.push({ tab: t, ...res });
    }
    scored.sort((a, b) => {
      if (b.score !== a.score) return b.score - a.score;
      const aPin = a.tab.pinned ? 1 : 0;
      const bPin = b.tab.pinned ? 1 : 0;
      return aPin - bPin;
    });
    if (scored.length === 0) {
      const visiblePool = includePinned ? windowTabs : windowTabs.filter((t) => !t.pinned);
      const preview = visiblePool
        .slice(0, 5)
        .map((t) => `"${(t.title || t.url || 'Tab').slice(0, 32)}"`)
        .join(', ');
      throw new Error(
        preview
          ? `Tab "${rawQuery}" nggak ketemu sekarang. Tab yang kebuka: ${preview}.`
          : `Tab "${rawQuery}" nggak ketemu di browser sekarang.`
      );
    }
    const target = scored[0].tab;
    const updated = await chrome.tabs.update(target.id, { active: true });
    if (updated?.windowId) {
      try { await chrome.windows.update(updated.windowId, { focused: true }); } catch (_) {}
    }
    return {
      switched: true,
      tabId: updated?.id ?? target.id,
      title: updated?.title || target.title || '',
      url: updated?.url || target.url || '',
      pinned: Boolean(updated?.pinned ?? target.pinned),
      skippedPinned: !includePinned,
      message: `Udah pindah ke tab "${updated?.title || target.title || rawQuery}".`
    };
  }

  // Build eligible pool for 1-based index & next/prev cycling (default skips pinned tabs!)
  const eligible = includePinned ? windowTabs : windowTabs.filter((t) => !t.pinned);

  // 3. 1-based index over eligible tabs
  if (payload.index !== undefined && payload.index !== null && String(payload.index).trim() !== '') {
    const idxNum = Number(payload.index);
    if (!Number.isInteger(idxNum) || (idxNum < 1 && idxNum !== -1)) {
      throw new Error('Nomor tab harus mulai dari 1.');
    }
    if (eligible.length === 0) {
      throw new Error(includePinned ? 'Nggak ada tab yang kebuka.' : 'Nggak ada tab non-pin yang bisa dipilih.');
    }
    const target = idxNum === -1 ? eligible[eligible.length - 1] : eligible[idxNum - 1];
    if (!target) {
      throw new Error(
        `Tab #${idxNum} nggak ada — sekarang cuma ada ${eligible.length} tab${includePinned ? '' : ' non-pin'}.`
      );
    }
    const updated = await chrome.tabs.update(target.id, { active: true });
    if (updated?.windowId) {
      try { await chrome.windows.update(updated.windowId, { focused: true }); } catch (_) {}
    }
    const resolvedIdx = idxNum === -1 ? eligible.length : idxNum;
    return {
      switched: true,
      tabId: updated?.id ?? target.id,
      index: resolvedIdx,
      title: updated?.title || target.title || '',
      url: updated?.url || target.url || '',
      pinned: Boolean(updated?.pinned ?? target.pinned),
      skippedPinned: !includePinned,
      message: `Udah pindah ke tab #${resolvedIdx} ("${updated?.title || target.title || 'Tab'}").`
    };
  }

  // 4. Directional cycling (next / prev / first / last) over eligible tabs
  const rawDir = String(payload.direction || payload.dir || 'next').trim().toLowerCase();
  if (eligible.length === 0) {
    throw new Error(includePinned ? 'Nggak ada tab yang kebuka.' : 'Nggak ada tab non-pin lain yang bisa dipindah.');
  }
  const activeIdx = eligible.findIndex((t) => t.active);
  let target;
  if (rawDir === 'first' || rawDir === 'pertama') {
    target = eligible[0];
  } else if (rawDir === 'last' || rawDir === 'terakhir') {
    target = eligible[eligible.length - 1];
  } else if (rawDir === 'prev' || rawDir === 'previous' || rawDir === 'left' || rawDir === 'kiri' || rawDir === 'back' || rawDir === 'sebelumnya') {
    target = activeIdx >= 0
      ? eligible[(activeIdx - 1 + eligible.length) % eligible.length]
      : eligible[eligible.length - 1];
  } else {
    target = activeIdx >= 0
      ? eligible[(activeIdx + 1) % eligible.length]
      : eligible[0];
  }

  const updated = await chrome.tabs.update(target.id, { active: true });
  if (updated?.windowId) {
    try { await chrome.windows.update(updated.windowId, { focused: true }); } catch (_) {}
  }
  return {
    switched: true,
    tabId: updated?.id ?? target.id,
    title: updated?.title || target.title || '',
    url: updated?.url || target.url || '',
    pinned: Boolean(updated?.pinned ?? target.pinned),
    skippedPinned: !includePinned,
    eligibleCount: eligible.length,
    message: `Udah pindah ke tab "${updated?.title || target.title || 'berikutnya'}".`
  };
}

async function execAllFramesSafe(tabId, func, args = [], opts = {}) {
  const frameTimeoutMs = Math.max(600, Number(opts?.frameTimeoutMs || 3500));
  const runWithFrameTimeout = (promise) =>
    new Promise((resolve, reject) => {
      const t = setTimeout(() => reject(new Error('frame_timeout')), frameTimeoutMs);
      Promise.resolve(promise).then(
        (v) => { clearTimeout(t); resolve(v); },
        (e) => { clearTimeout(t); reject(e); }
      );
    });

  // Omni-Eye v3: Isolated per-frame execution using chrome.webNavigation + Promise.allSettled
  // + bounded per-frame timeout so 1 broken/hung ad iframe NEVER drops or stalls the main video player iframe.
  if (chrome.webNavigation && typeof chrome.webNavigation.getAllFrames === 'function') {
    try {
      const frames = await chrome.webNavigation.getAllFrames({ tabId });
      const validFrames = (frames || []).filter((f) => {
        if (!f || typeof f.frameId !== 'number') return false;
        if (f.frameId === 0) return true;
        if (f.errorOccurred) return false;
        const u = String(f.url || '');
        if (!u || u === 'about:blank' || u.startsWith('chrome') || u.startsWith('javascript:')) return false;
        return u.startsWith('http://') || u.startsWith('https://');
      });
      if (validFrames.length > 0) {
        const settled = await Promise.allSettled(
          validFrames.map((f) =>
            runWithFrameTimeout(
              chrome.scripting.executeScript({
                target: { tabId, frameIds: [f.frameId] },
                func,
                args
              })
            )
          )
        );
        const merged = [];
        let okCount = 0;
        let failCount = 0;
        for (let i = 0; i < settled.length; i++) {
          const item = settled[i];
          if (item.status === 'fulfilled' && Array.isArray(item.value)) {
            okCount++;
            for (const r of item.value) {
              if (r && r.result && typeof r.result === 'object') {
                r.result.frameId = validFrames[i].frameId;
              }
              merged.push(r);
            }
          } else {
            failCount++;
          }
        }
        lastExecFrameStats = {
          ok: lastExecFrameStats.ok + okCount,
          failed: lastExecFrameStats.failed + failCount
        };
        if (merged.length > 0) return merged;
      }
    } catch (_) {
      // Fall through to standard scripting injection below
    }
  }

  try {
    return await runWithFrameTimeout(
      chrome.scripting.executeScript({
        target: { tabId, allFrames: true },
        func,
        args
      })
    );
  } catch (_) {
    return await runWithFrameTimeout(
      chrome.scripting.executeScript({
        target: { tabId, allFrames: false },
        func,
        args
      })
    );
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
          active: Boolean(t.active),
          pinned: Boolean(t.pinned),
          audible: Boolean(t.audible)
        }))
      };
    }

    case 'open_url': {
      return await handleOpenUrl(payload || {});
    }

    case 'switch_tab': {
      return await handleSwitchTab(payload || {});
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
      const controls = Array.isArray(top.controls) ? top.controls.slice(0, 20) : [];
      const sections = Array.isArray(top.sections) ? top.sections.slice(0, 6) : [];

      return {
        url: top.url || tab.url || '',
        title: top.title || tab.title || '',
        pageType: top.pageType || 'generic',
        summary: top.summary || '',
        sections,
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
        }
      };
    }

    case 'scroll_container': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'scroll container');
      const results = await execAllFramesSafe(tab.id, injectedScrollContainer, [payload || {}]);
      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      const acted = valid.filter((r) => r.acted).sort((a, b) => (b.priority || 0) - (a.priority || 0))[0];
      if (acted) return acted;
      const needsDrag = valid.find((r) => r.needsDrag);
      if (needsDrag) return needsDrag;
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

    case 'skip_ad': {
      return await handleCommand('player_control', { ...(payload || {}), action: 'skip_ad', control: 'skip_ad' });
    }

    case 'skip_intro': {
      return await handleCommand('player_control', { ...(payload || {}), action: 'skip_intro', control: 'skip_intro' });
    }

    case 'get_fullscreen_state': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'cek status fullscreen');
      const res = await chrome.scripting.executeScript({
        target: { tabId: tab.id, frameIds: [0] },
        func: () => ({
          isFullscreen: !!(document.fullscreenElement || document.webkitFullscreenElement)
        })
      });
      return res?.[0]?.result || { isFullscreen: false };
    }

    case 'player_control': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'kontrol pemutar');
      const rawAction = String(payload?.control || payload?.action || 'toggle_play').trim().toLowerCase();
      const isPlayIntent = rawAction === 'play' || rawAction === 'resume' || rawAction === 'toggle_play' || rawAction === 'play_pause';
      const isFullscreenIntent = rawAction === 'fullscreen' || rawAction === 'toggle_fullscreen' || rawAction === 'exit_fullscreen';

      // Layer 1: Check existing <video> / known players (Vidstack, ArtPlayer, Plyr, Shaka, DPlayer, Clappr, HTML5, iframes) across all frames
      const results = await execAllFramesSafe(tab.id, injectedPlayerControl, [payload || {}], { frameTimeoutMs: 1800 });
      const valid = (results || []).map((r) => r?.result).filter(Boolean);
      const acted = valid.filter((r) => r.acted).sort((a, b) => (b.priority || 0) - (a.priority || 0))[0];
      if (acted) return { layer: 1, ...acted };

      if (isFullscreenIntent) {
        const fsFallback = valid
          .filter((r) => r.needsCenterDoubleClick || r.needsFullscreenKey)
          .sort((a, b) => {
            const topDiff = (b.isTopFrame ? 1 : 0) - (a.isTopFrame ? 1 : 0);
            if (topDiff !== 0) return topDiff;
            const rectDiff = (b.rect ? 1 : 0) - (a.rect ? 1 : 0);
            if (rectDiff !== 0) return rectDiff;
            return (b.priority || 0) - (a.priority || 0);
          })[0];
        if (fsFallback) return fsFallback;
      }

      const adWait = valid.find((r) => r.adCountdown);
      if (adWait) return adWait;

      const needsClickList = valid
        .filter((r) => r.needsTrustedClick)
        .sort((a, b) => (b.priority || 0) - (a.priority || 0));
      const playerTrustedClick = needsClickList.find((r) => r.kind === 'video' || r.kind === 'iframe');
      if (playerTrustedClick) return { layer: 3, ...playerTrustedClick };

      // Layer 2: No playable <video>/player iframe found yet (e.g. detail page or lazy poster player)
      // -> search visible top-frame DOM for prominent Play / Watch / Tonton / Mulai CTA and click it!
      if (isPlayIntent) {
        try {
          const ctaRes = await chrome.scripting.executeScript({
            target: { tabId: tab.id, frameIds: [0] },
            func: injectedClickPlayCta,
            args: [{ action: rawAction }]
          });
          const cta = ctaRes?.[0]?.result;
          if (cta && cta.acted) {
            return { layer: 2, ...cta };
          }
        } catch (_) {}

        // Layer 3: Universal geometric Play overlay/icon in center/hero viewport (cursor:pointer, >=32px)
        // Works even when the Play icon has ZERO text and ZERO aria-label!
        try {
          const geoRes = await chrome.scripting.executeScript({
            target: { tabId: tab.id, frameIds: [0] },
            func: injectedClickGeometricPlayOverlay,
            args: [{ action: rawAction }]
          });
          const geo = geoRes?.[0]?.result;
          if (geo && geo.acted) {
            return { layer: 3, ...geo };
          }
        } catch (_) {}
      }

      // Layer 4: No real DOM player / CTA / geometric Play button found -> signal Windows Agent
      // for immediate same-turn Vision click fallback (never fake "Audio diputar"!)
      if (needsClickList[0]) {
        return { layer: 4, ...needsClickList[0] };
      }
      if (isPlayIntent || rawAction === 'pause') {
        const knownRect = valid.find((r) => r.rect)?.rect || null;
        return {
          acted: false,
          layer: 4,
          needsVisionFallback: isPlayIntent,
          needsTrustedClick: !!knownRect,
          rect: knownRect,
          message: 'Pemutar video atau tombol Play belum ketemu di DOM, lanjut fallback Vision.'
        };
      }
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

    case 'show_som_badges': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'tampilkan nomor elemen');
      const res = await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: injectedShowSomBadges,
        args: [{ maxCount: Number(payload.maxCount || 24) }]
      });
      return res?.[0]?.result || { count: 0, items: [], message: 'Tidak ada elemen yang bisa diberi nomor.' };
    }

    case 'hide_som_badges': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'sembunyikan nomor elemen');
      const res = await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: injectedHideSomBadges,
        args: []
      });
      return res?.[0]?.result || { hidden: true, removed: 0, message: 'Nomor di layar udah dimatiin.' };
    }

    case 'click_som_badge': {
      const tab = await resolveTargetTab(payload.tabId);
      assertHttpTab(tab, 'klik elemen bernomor');
      const num = Number(payload.number ?? payload.index);
      if (!Number.isFinite(num) || num < 1) throw new Error('Nomor elemen tidak valid.');
      const res = await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: injectedClickSomBadge,
        args: [Math.round(num)]
      });
      return res?.[0]?.result || { acted: false, message: `Nomor ${num} tidak ketemu.` };
    }

    case 'set_media_guardian': {
      const enabled = payload?.enabled !== false;
      await chrome.storage.local.set({ mediaGuardianEnabled: enabled });
      if (enabled) {
        await injectMediaGuardianOnActiveTab();
      } else {
        await disableMediaGuardianOnActiveTab();
      }
      return { enabled, message: enabled ? 'Auto-Pilot Media Guardian aktif (auto skip ad/intro 0-token).' : 'Auto-Pilot Media Guardian dimatikan.' };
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

      if (action === 'open_url') return await handleCommand('open_url', payload);
      if (action === 'switch_tab') return await handleCommand('switch_tab', payload);
      if (action === 'close_tab' || action === 'close_tabs') return await handleCommand('close_tabs', payload);
      if (action === 'show_som_badges') return await handleCommand('show_som_badges', payload);
      if (action === 'hide_som_badges') return await handleCommand('hide_som_badges', payload);
      if (action === 'click_som_badge') return await handleCommand('click_som_badge', payload);

      const playerActions = new Set([
        'like', 'comment', 'save', 'bookmark', 'bookmark_video', 'save_video',
        'share', 'mute', 'unmute', 'toggle_mute', 'volume_up', 'volume_down',
        'play', 'resume', 'pause', 'toggle_play', 'play_pause',
        'fullscreen', 'toggle_fullscreen', 'exit_fullscreen',
        'seek', 'skip_forward', 'forward', 'skip_backward', 'backward', 'rewind',
        'skip_ad', 'skip_intro', 'skip'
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
  const rawDir = String(payload?.direction || 'down').trim().toLowerCase();
  const dir = rawDir === 'next' || rawDir === 'kanan' || rawDir === 'forward'
    ? 'right'
    : (rawDir === 'prev' || rawDir === 'previous' || rawDir === 'kiri' || rawDir === 'back' ? 'left' : rawDir);
  const explicitAmount = Number(payload?.amount);
  const vw = window.innerWidth || 1600;
  const vh = window.innerHeight || 900;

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
        width: `${Math.min(vw, Math.max(8, r.width))}px`,
        height: `${Math.min(vh, Math.max(8, r.height))}px`,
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

  const walkElements = () => {
    const out = [];
    const stack = [document.body || document.documentElement].filter(Boolean);
    while (stack.length > 0 && out.length < 3500) {
      const node = stack.pop();
      if (!node || node.nodeType !== 1) continue;
      out.push(node);
      if (node.shadowRoot) {
        for (const ch of node.shadowRoot.children) stack.push(ch);
      }
      for (let i = node.children.length - 1; i >= 0; i--) {
        stack.push(node.children[i]);
      }
    }
    return out;
  };

  const isHorizontal = dir === 'left' || dir === 'right';
  const isRenderable = (el) => {
    if (!el || el === document.body || el === document.documentElement) return false;
    const r = el.getBoundingClientRect();
    if (r.width < 80 || r.height < 60) return false;
    const st = getComputedStyle(el);
    return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.02;
  };

  // Climbing ancestor heading lookup (up to 4 ancestor levels) for "Trending Now", "Latest Movies", etc.
  const findAncestorHeading = (el) => {
    let cur = el;
    for (let depth = 0; depth < 4 && cur && cur !== document.body; depth++) {
      const ownHeading = cur.querySelector?.(':scope > h1, :scope > h2, :scope > h3, :scope > h4, :scope > header h2, :scope > header h3, :scope > [class*="title" i], :scope > [class*="heading" i], :scope > [class*="header" i]');
      if (ownHeading && ownHeading !== el && !el.contains(ownHeading)) {
        const t = (ownHeading.innerText || ownHeading.textContent || '').replace(/\s+/g, ' ').trim();
        if (t && t.length <= 72) return t;
      }
      let prev = cur.previousElementSibling;
      for (let sib = 0; sib < 2 && prev; sib++) {
        const h = prev.matches?.('h1,h2,h3,h4') ? prev : prev.querySelector?.('h1,h2,h3,h4,[class*="title" i]');
        const t = ((h || prev).innerText || '').replace(/\s+/g, ' ').trim();
        if (t && t.length >= 2 && t.length <= 72) return t;
        prev = prev.previousElementSibling;
      }
      cur = cur.parentElement;
    }
    return '';
  };

  const describeContainer = (el) => {
    const aria = el.getAttribute('aria-label') || '';
    const id = el.id || '';
    const cls = typeof el.className === 'string' ? el.className : '';
    const heading = findAncestorHeading(el) || el.querySelector?.('h1, h2, h3, h4')?.innerText || '';
    const sample = (el.innerText || '').slice(0, 220);
    const label = (aria || heading || id || cls.split(/\s+/)[0] || el.tagName.toLowerCase())
      .replace(/\s+/g, ' ').trim().slice(0, 64);
    const haystack = `${aria} ${id} ${cls} ${heading} ${sample}`.toLowerCase();
    return { label, haystack, heading };
  };

  const querySynonyms = (q) => {
    if (!q) return [];
    const tokens = q.split(/\s+/).filter((t) => t.length >= 2);
    const extra = [];
    if (q.includes('episode') || q.includes('ep')) extra.push('episode', 'episodes', 'ep ', 'eps', 'daftar episode', 'season');
    if (q.includes('komentar') || q.includes('comment')) extra.push('comment', 'comments', 'komentar', 'reply', 'balas');
    if (q.includes('chat')) extra.push('chat', 'message', 'pesan', 'live chat');
    if (q.includes('trending') || q.includes('populer') || q.includes('popular')) extra.push('trending', 'popular', 'populer', 'hot', 'featured', 'top');
    if (q.includes('sidebar') || q.includes('samping') || q.includes('playlist')) extra.push('sidebar', 'playlist', 'list', 'queue', 'aside');
    return Array.from(new Set([...tokens, ...extra]));
  };

  const findCarouselArrow = (container, wantRight) => {
    const scope = container.parentElement || container;
    const selectors = wantRight
      ? [
          '.owl-next', '.swiper-button-next', '.slick-next', '.handleNext',
          '.splide__arrow--next', '.embla__next', '.flickity-next-button', '.glider-next',
          '[class*="carousel-control-next" i]',
          'button[aria-label*="next" i]', 'button[aria-label*="right" i]', 'button[aria-label*="kanan" i]',
          'button[title*="next" i]', 'button[title*="kanan" i]',
          '[class*="next" i][role="button"]', 'button[class*="next" i]', '[class*="arrow-right" i]', '[class*="chevron-right" i]'
        ]
      : [
          '.owl-prev', '.swiper-button-prev', '.slick-prev', '.handlePrev',
          '.splide__arrow--prev', '.embla__prev', '.flickity-prev-button', '.glider-prev',
          '[class*="carousel-control-prev" i]',
          'button[aria-label*="prev" i]', 'button[aria-label*="left" i]', 'button[aria-label*="kiri" i]',
          'button[title*="prev" i]', 'button[title*="kiri" i]',
          '[class*="prev" i][role="button"]', 'button[class*="prev" i]', '[class*="arrow-left" i]', '[class*="chevron-left" i]'
        ];
    for (const root of [container, scope, scope?.parentElement].filter(Boolean)) {
      for (const sel of selectors) {
        let btn = null;
        try { btn = root.querySelector?.(sel); } catch (_) {}
        if (!btn || btn.disabled || btn.getAttribute('aria-disabled') === 'true') continue;
        const cls = typeof btn.className === 'string' ? btn.className.toLowerCase() : '';
        if (/swiper-button-disabled|slick-disabled|owl-disabled|\bdisabled\b/.test(cls)) continue;
        const r = btn.getBoundingClientRect();
        const st = getComputedStyle(btn);
        if (r.width >= 10 && r.height >= 10 && st.display !== 'none' && st.visibility !== 'hidden' && Number(st.opacity || '1') > 0.05) {
          return btn;
        }
      }
    }
    return null;
  };

  const isTransformCarousel = (el, st) => {
    const cls = typeof el.className === 'string' ? el.className.toLowerCase() : '';
    if (/owl-carousel|owl-stage-outer|swiper|slick-slider|slick-list|embla|lolomorow|slider|carousel/.test(cls)) {
      return true;
    }
    if (st.overflowX === 'hidden') {
      const inner = el.querySelector?.('.owl-stage, .swiper-wrapper, .slick-track, [style*="translate3d"], [style*="translateX"]');
      if (inner) return true;
      if (el.children.length >= 4 && el.scrollWidth > el.clientWidth + 40) return true;
    }
    return false;
  };

  const terms = querySynonyms(rawQuery);
  const candidates = [];
  const allNodes = walkElements();

  for (const el of allNodes) {
    const tag = el.tagName.toLowerCase();
    const role = el.getAttribute('role') || '';
    if (!['div', 'section', 'aside', 'ul', 'ol', 'main', 'nav'].includes(tag) && !['list', 'listbox', 'region'].includes(role)) {
      continue;
    }
    if (!isRenderable(el)) continue;
    const st = getComputedStyle(el);
    let carouselKind = 'native';

    if (isHorizontal) {
      const nativeScroll = ['auto', 'scroll', 'overlay'].includes(st.overflowX) && el.scrollWidth > el.clientWidth + 12;
      const transformCarousel = isTransformCarousel(el, st);
      if (!nativeScroll && !transformCarousel) continue;
      carouselKind = nativeScroll ? 'native' : 'transform';
    } else {
      if (!['auto', 'scroll', 'overlay'].includes(st.overflowY)) continue;
      if (el.scrollHeight <= el.clientHeight + 12) continue;
    }

    const r = el.getBoundingClientRect();
    const inViewport = r.bottom > 0 && r.top < vh && r.right > 0 && r.left < vw;
    if (!inViewport && !rawQuery) continue;

    const { label, haystack, heading } = describeContainer(el);
    let score = inViewport ? 12 : 0;
    if (terms.length > 0) {
      for (const t of terms) {
        if (haystack.includes(t)) score += 32;
        if (heading && heading.toLowerCase().includes(t)) score += 45;
      }
      if (label.toLowerCase().includes(rawQuery)) score += 55;
    } else {
      if (isHorizontal && carouselKind === 'transform') score += 28;
      if (/episode|comment|komentar|playlist|chat|trending|popular|carousel|slider/i.test(haystack)) score += 25;
      score += Math.min(35, (r.width * r.height) / 16000);
    }
    const overflowRatio = isHorizontal
      ? Math.max(0, el.scrollWidth - el.clientWidth)
      : Math.max(0, el.scrollHeight - el.clientHeight);
    score += Math.min(15, overflowRatio / 120);
    candidates.push({ el, label, score, rect: r, carouselKind, inViewport });
  }

  candidates.sort((a, b) => b.score - a.score);
  const chosen = (rawQuery && candidates.length > 0 && candidates[0].score > 20)
    ? candidates[0]
    : (!rawQuery && candidates.length > 0 ? candidates[0] : null);

  if (chosen) {
    const el = chosen.el;
    if (!chosen.inViewport) {
      try { el.scrollIntoView({ block: 'center', behavior: 'instant' }); } catch (_) {}
    }

    const step = Number.isFinite(explicitAmount) && explicitAmount > 0
      ? Math.max(40, Math.min(3000, Math.round(explicitAmount)))
      : Math.max(200, Math.round((isHorizontal ? el.clientWidth : el.clientHeight) * 0.72));

    if (isHorizontal) {
      const wantRight = dir === 'right';
      // 1. Cascade Step 1: Click carousel next/prev arrow button if present
      const arrow = findCarouselArrow(el, wantRight);
      if (arrow) {
        flashHighlight(arrow);
        const ar = arrow.getBoundingClientRect();
        const common = {
          clientX: ar.left + ar.width / 2,
          clientY: ar.top + ar.height / 2,
          bubbles: true,
          cancelable: true,
          button: 0,
          view: window
        };
        try { arrow.dispatchEvent(new PointerEvent('pointerdown', { ...common, pointerId: 1 })); } catch (_) {}
        try { arrow.dispatchEvent(new MouseEvent('mousedown', common)); } catch (_) {}
        try { arrow.dispatchEvent(new PointerEvent('pointerup', { ...common, pointerId: 1 })); } catch (_) {}
        try { arrow.dispatchEvent(new MouseEvent('mouseup', common)); } catch (_) {}
        arrow.click();
        window.__coredeckSnapshotStale = true;
        return {
          acted: true,
          priority: 22,
          method: 'arrow_click',
          containerLabel: chosen.label,
          direction: dir,
          message: `Geser carousel "${chosen.label}" ke ${wantRight ? 'kanan (berikutnya)' : 'kiri (sebelumnya)'}.`
        };
      }

      // 2. Cascade Step 2: Native scrollBy + boundary guard + verify scrollLeft actually changed
      const beforeLeft = el.scrollLeft;
      const maxScrollLeft = Math.max(0, el.scrollWidth - el.clientWidth);
      if (chosen.carouselKind === 'native' && maxScrollLeft > 12) {
        if (wantRight && beforeLeft >= maxScrollLeft - 4) {
          return {
            acted: true,
            priority: 14,
            method: 'boundary',
            containerLabel: chosen.label,
            direction: dir,
            scrollLeft: Math.round(beforeLeft),
            atEnd: true,
            message: `"${chosen.label}" udah mentok paling kanan.`
          };
        }
        if (!wantRight && beforeLeft <= 4) {
          return {
            acted: true,
            priority: 14,
            method: 'boundary',
            containerLabel: chosen.label,
            direction: dir,
            scrollLeft: Math.round(beforeLeft),
            atStart: true,
            message: `"${chosen.label}" udah mentok paling kiri.`
          };
        }
      }
      el.scrollBy({ left: wantRight ? step : -step, behavior: 'instant' });
      const afterLeft = el.scrollLeft;
      if (Math.abs(afterLeft - beforeLeft) >= 8) {
        flashHighlight(el);
        window.__coredeckSnapshotStale = true;
        return {
          acted: true,
          priority: 18,
          method: 'native_scroll',
          containerLabel: chosen.label,
          direction: dir,
          scrollLeft: Math.round(afterLeft),
          message: `Geser "${chosen.label}" ke ${wantRight ? 'kanan' : 'kiri'}.`
        };
      }

      // 3. Cascade Step 3: Transform / drag-only carousel -> return normalized drag coordinates for Agent SendInput drag_mouse!
      const r = el.getBoundingClientRect();
      const startNx = wantRight
        ? Math.min(0.92, (r.left + r.width * 0.78) / vw)
        : Math.max(0.08, (r.left + r.width * 0.22) / vw);
      const endNx = wantRight
        ? Math.max(0.08, (r.left + r.width * 0.20) / vw)
        : Math.min(0.92, (r.left + r.width * 0.80) / vw);
      const cy = Math.max(0.08, Math.min(0.92, (r.top + r.height * 0.52) / vh));
      flashHighlight(el);
      return {
        acted: false,
        needsDrag: true,
        priority: 16,
        containerLabel: chosen.label,
        direction: dir,
        drag: {
          startX: Number(startNx.toFixed(4)),
          startY: Number(cy.toFixed(4)),
          endX: Number(endNx.toFixed(4)),
          endY: Number(cy.toFixed(4))
        },
        message: `Carousel "${chosen.label}" perlu drag mouse.`
      };
    }

    if (dir === 'top') el.scrollTo({ top: 0, behavior: 'smooth' });
    else if (dir === 'bottom') el.scrollTo({ top: el.scrollHeight, behavior: 'smooth' });
    else if (dir === 'up') el.scrollBy({ top: -step, behavior: 'smooth' });
    else el.scrollBy({ top: step, behavior: 'smooth' });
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

  if (isTopFrame) {
    const step = Number.isFinite(explicitAmount) && explicitAmount > 0
      ? Math.max(40, Math.min(3000, Math.round(explicitAmount)))
      : Math.round(vh * 0.72);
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
      maxScrollTop: Math.max(0, (document.documentElement.scrollHeight || 0) - vh),
      atTop: (window.scrollY || 0) <= 2,
      atBottom: false,
      message: `Scroll halaman ke ${dir}.`
    };
  }

  return { acted: false, priority: 0, message: 'Container tidak ditemukan.' };
}

function injectedGetPageSnapshot() {
  const isTopFrame = window === window.top;

  // Omni-Eye v3: Scoped MutationObserver (childList ONLY — zero style/class progress-bar thrashing!) + SPA Navigation API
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
      }, 220);
    };
    try {
      const target = document.body || document.documentElement;
      if (target && typeof MutationObserver !== 'undefined') {
        const obs = new MutationObserver((mutations) => {
          for (const m of mutations) {
            if (m.type === 'childList' && (m.addedNodes.length > 0 || m.removedNodes.length > 0)) {
              const onlyFlash = Array.from(m.addedNodes).concat(Array.from(m.removedNodes))
                .every((n) => n?.nodeType === 1 && n.getAttribute?.('data-coredeck-flash') === '1');
              if (!onlyFlash) {
                markStale();
                return;
              }
            }
          }
        });
        obs.observe(target, { childList: true, subtree: true });
        window.__coredeckMutationObserver = obs;
      }
      window.addEventListener('popstate', markStale, { passive: true });
      window.addEventListener('hashchange', markStale, { passive: true });
      if (window.navigation && typeof window.navigation.addEventListener === 'function') {
        window.navigation.addEventListener('navigatesuccess', markStale);
      } else if (!history.__coredeckHooked) {
        history.__coredeckHooked = true;
        const origPush = history.pushState.bind(history);
        const origReplace = history.replaceState.bind(history);
        history.pushState = function (...a) { const r = origPush(...a); markStale(); return r; };
        history.replaceState = function (...a) { const r = origReplace(...a); markStale(); return r; };
      }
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

  const vh = window.innerHeight || 900;
  const vw = window.innerWidth || 1600;

  // Single-pass Shadow DOM walker (collects all relevant elements in 1 traversal!)
  const allVideos = [];
  const allIframes = [];
  const allInteractive = [];
  const allScrollables = [];
  const allHeadings = [];

  const getShadow = (el) => {
    try {
      if (typeof chrome !== 'undefined' && chrome.dom && typeof chrome.dom.openOrClosedShadowRoot === 'function') {
        return chrome.dom.openOrClosedShadowRoot(el) || el.shadowRoot;
      }
    } catch (_) {}
    return el.shadowRoot || null;
  };

  const stack = [document.body || document.documentElement].filter(Boolean);
  let visited = 0;
  while (stack.length > 0 && visited < 4200) {
    const el = stack.pop();
    if (!el || el.nodeType !== 1) continue;
    visited++;

    const tag = el.tagName.toLowerCase();
    if (tag === 'script' || tag === 'style' || tag === 'noscript' || tag === 'svg') continue;

    if (tag === 'video') allVideos.push(el);
    else if (tag === 'iframe') allIframes.push(el);
    else if (tag === 'h1' || tag === 'h2' || tag === 'h3') allHeadings.push(el);

    const role = (el.getAttribute('role') || '').toLowerCase();
    if (
      tag === 'button' || tag === 'a' || tag === 'input' || tag === 'select' || tag === 'textarea' ||
      tag === 'media-play-button' || tag === 'media-gesture' ||
      ['button', 'tab', 'menuitem', 'option', 'switch', 'checkbox', 'radio', 'slider', 'combobox', 'searchbox'].includes(role) ||
      el.hasAttribute('contenteditable')
    ) {
      allInteractive.push(el);
    } else if (isTopFrame && ['div', 'section', 'aside', 'ul', 'ol', 'main', 'nav'].includes(tag)) {
      allScrollables.push(el);
    }

    const sr = getShadow(el);
    if (sr && sr.children) {
      for (let i = sr.children.length - 1; i >= 0; i--) stack.push(sr.children[i]);
    }
    if (el.children) {
      for (let i = el.children.length - 1; i >= 0; i--) stack.push(el.children[i]);
    }
  }

  const isVisible = (el) => {
    if (!el) return false;
    const r = el.getBoundingClientRect();
    if (r.width <= 4 || r.height <= 4) return false;
    const st = getComputedStyle(el);
    return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.02;
  };

  // 1. Player detection: <video> + lazy/embed <iframe> + fake poster/overlay Play button
  const vids = allVideos.filter((v) => {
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
  const bestVid = vids[0] || allVideos[0] || null;

  const playerIframes = allIframes.filter((f) => {
    if (!isVisible(f)) return false;
    const r = f.getBoundingClientRect();
    return r.width >= 260 && r.height >= 150 && r.bottom > 0 && r.top < vh;
  }).sort((a, b) => {
    const scoreFrame = (f) => {
      const src = `${f.src || ''} ${f.id || ''} ${f.className || ''} ${f.title || ''}`.toLowerCase();
      let s = 0;
      if (/embed|player|stream|vid|mega|cloud|bunny|kwik|miruro|anime|video|jw|plyr|art|watch|shaka|clappr/.test(src)) s += 50;
      if (f.allowFullscreen || (f.getAttribute('allow') || '').includes('fullscreen')) s += 20;
      const r = f.getBoundingClientRect();
      return s + (r.width * r.height) / 10000;
    };
    return scoreFrame(b) - scoreFrame(a);
  });
  const bestIframe = playerIframes[0] || null;

  const overlaySelectors = [
    'media-play-button',
    '.vjs-big-play-button',
    '.plyr__control--overlaid',
    '.shaka-play-button',
    '.art-state',
    '.jw-display-icon-container',
    '.jw-icon-display',
    '.dplayer-play-icon',
    '.player-poster',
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
    try {
      const found = Array.from(document.querySelectorAll(sel)).find((el) => {
        if (!isVisible(el)) return false;
        const r = el.getBoundingClientRect();
        return r.bottom > 0 && r.top < vh && r.right > 0 && r.left < vw;
      });
      if (found) { playOverlayEl = found; break; }
    } catch (_) {}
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

  const toNormRect = (r) => ({
    x: Math.round(r.left),
    y: Math.round(r.top),
    w: Math.round(r.width),
    h: Math.round(r.height),
    nx: Number(((r.left + r.width / 2) / vw).toFixed(4)),
    ny: Number(((r.top + r.height / 2) / vh).toFixed(4))
  });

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
      rect: toNormRect(vr)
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
      rect: toNormRect(fr)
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
      rect: toNormRect(pr)
    };
  }

  let containers = [];
  let videos = [];
  let controls = [];
  let sections = [];
  let pageType = 'generic';
  let summary = '';

  if (isTopFrame) {
    // 2. Scrollable containers (vertical lists + horizontal carousels)
    for (const el of allScrollables) {
      if (containers.length >= 8) break;
      if (!isVisible(el) || el === document.body || el === document.documentElement) continue;
      const st = getComputedStyle(el);
      const r = el.getBoundingClientRect();
      if (r.width < 100 || r.height < 80 || r.bottom <= 0 || r.top >= vh) continue;
      const vertScroll = ['auto', 'scroll', 'overlay'].includes(st.overflowY) && el.scrollHeight > el.clientHeight + 16;
      const horizScroll = (['auto', 'scroll', 'overlay'].includes(st.overflowX) && el.scrollWidth > el.clientWidth + 16) ||
        /owl-carousel|swiper|slick-slider|lolomorow|carousel/i.test(String(el.className || ''));
      if (!vertScroll && !horizScroll) continue;
      const aria = el.getAttribute('aria-label') || '';
      const heading = el.querySelector?.('h1, h2, h3, h4')?.innerText || el.previousElementSibling?.innerText || '';
      const label = (aria || heading || el.id || (typeof el.className === 'string' ? el.className.split(/\s+/)[0] : '') || 'container')
        .replace(/\s+/g, ' ').trim().slice(0, 48);
      const maxScrollTop = Math.max(0, el.scrollHeight - el.clientHeight);
      const refId = `cnt_${containers.length + 1}`;
      window.__coredeckRefs[refId] = typeof WeakRef !== 'undefined' ? new WeakRef(el) : el;
      containers.push({
        index: containers.length + 1,
        label,
        axis: horizScroll && !vertScroll ? 'horizontal' : 'vertical',
        role: el.getAttribute('role') || el.tagName.toLowerCase(),
        scrollTop: Math.round(el.scrollTop),
        maxScrollTop: Math.round(maxScrollTop),
        canScrollUp: el.scrollTop > 4,
        canScrollDown: el.scrollTop < maxScrollTop - 4,
        clickRef: refId
      });
    }

    // 3. Compact visible video / episode items
    const seenVid = new Set();
    for (const el of allInteractive) {
      if (videos.length >= 12) break;
      const href = el.href || '';
      const cls = typeof el.className === 'string' ? el.className : '';
      const isVidOrEp = /\/watch|\/episode|\/ep[/-]|\/video\/|\/movie\/|\/tv\//i.test(href) ||
        /episode|video-title/i.test(cls);
      if (!isVidOrEp || !isVisible(el)) continue;
      const r = el.getBoundingClientRect();
      if (r.bottom <= 0 || r.top >= vh || r.right <= 0 || r.left >= vw) continue;
      const title = (el.getAttribute('title') || el.getAttribute('aria-label') || el.innerText || '')
        .replace(/\s+/g, ' ').trim().slice(0, 72);
      if (!title) continue;
      const key = `${href}|${title.toLowerCase()}`;
      if (seenVid.has(key)) continue;
      seenVid.add(key);
      const refId = `vid_${videos.length + 1}`;
      window.__coredeckRefs[refId] = typeof WeakRef !== 'undefined' ? new WeakRef(el) : el;
      videos.push({ index: videos.length + 1, title, clickRef: refId });
    }

    // 4. Viewport-priority ranked interactive controls (player/skip-ad/search/episode/carousel ABOVE navbar!)
    const scoredControls = [];
    const seenCtrl = new Set();
    for (const el of allInteractive) {
      if (!isVisible(el)) continue;
      const r = el.getBoundingClientRect();
      if (r.bottom <= 0 || r.top >= vh || r.right <= 0 || r.left >= vw) continue;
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

      const lower = label.toLowerCase();
      const cls = typeof el.className === 'string' ? el.className.toLowerCase() : '';
      const inNavHeader = !!el.closest?.('header, nav, [role="navigation"]');
      let score = 10;
      if (/skip\s*(ad|iklan|intro|op|recap)|lewati\s*iklan/.test(lower) || /ytp-skip-ad|ytp-ad-skip/.test(cls)) score += 100;
      else if (/play|pause|fullscreen|mute|unmute|theater|sub|dub|quality|server|episode|next\s*ep|prev\s*ep/.test(lower) || /ytp-|plyr|vjs-|art-|jw-|shaka|media-play/.test(cls)) score += 75;
      else if (tag === 'input' || role === 'searchbox' || /search|cari/.test(lower)) score += 60;
      else if (/owl-next|owl-prev|swiper-button|slick-next|slick-prev/.test(cls)) score += 55;
      else if (tag === 'button' || role === 'button' || role === 'tab') score += 30;
      if (r.top >= vh * 0.14 && r.bottom <= vh * 0.90) score += 22; // Center viewport bonus
      if (inNavHeader) score -= 28; // Demote generic top-navbar links!

      scoredControls.push({ el, role, label, tag, score, rect: toNormRect(r) });
    }
    scoredControls.sort((a, b) => b.score - a.score);
    for (const item of scoredControls.slice(0, 20)) {
      const refId = `act_${controls.length + 1}`;
      window.__coredeckRefs[refId] = typeof WeakRef !== 'undefined' ? new WeakRef(item.el) : item.el;
      controls.push({
        index: controls.length + 1,
        role: item.role,
        label: item.label,
        tag: item.tag,
        nx: item.rect.nx,
        ny: item.rect.ny,
        clickRef: refId
      });
    }

    // 5. Compact Semantic Page Digest (pageType + sections + ~250-char anti-dump summary)
    const hrefLower = location.href.toLowerCase();
    for (const h of allHeadings) {
      if (sections.length >= 6) break;
      if (!isVisible(h)) continue;
      const label = (h.innerText || '').replace(/\s+/g, ' ').trim().slice(0, 48);
      if (!label || label.length < 2) continue;
      const parentSec = h.closest?.('section, [class*="row" i], [class*="module" i], [class*="list" i], [class*="carousel" i]') || h.parentElement;
      const cards = parentSec ? Array.from(parentSec.querySelectorAll('a[title], a[href*="/movie"], a[href*="/tv"], a[href*="/watch"], a[href*="/anime"], h3, h4')) : [];
      const sample = [];
      const seenT = new Set();
      for (const c of cards) {
        if (sample.length >= 4) break;
        const t = (c.getAttribute('title') || c.innerText || '').replace(/\s+/g, ' ').trim().slice(0, 42);
        if (!t || t === label || seenT.has(t.toLowerCase())) continue;
        seenT.add(t.toLowerCase());
        sample.push(t);
      }
      if (sample.length > 0 || sections.length < 3) {
        sections.push({ label, count: Math.max(sample.length, cards.length), sample });
      }
    }

    if (player.found || /\/watch|\/episode|\/play/.test(hrefLower)) pageType = 'watch';
    else if (/[?&](q|query|search_query|s)=|\/search/.test(hrefLower)) pageType = 'search';
    else if (sections.length >= 2 || videos.length >= 4) pageType = 'catalog';
    else if (document.querySelector('article, #mw-content-text')) pageType = 'article';
    else if (/x\.com|twitter\.com|reddit\.com|instagram\.com|tiktok\.com|discord\.com/.test(hrefLower)) pageType = 'social';

    const host = location.hostname.replace(/^www\./, '');
    const cleanTitle = (document.title || host).replace(/\s+/g, ' ').trim().slice(0, 80);
    const secPreview = sections.slice(0, 2).map((s) =>
      s.sample.length > 0 ? `${s.label} (${s.sample.slice(0, 2).join(', ')})` : s.label
    ).join('; ');
    const playerNote = player.found
      ? (player.playing ? 'video lagi play' : (player.kind === 'iframe' ? 'player iframe siap' : 'video lagi pause'))
      : '';
    summary = [cleanTitle, playerNote, secPreview].filter(Boolean).join(' · ').slice(0, 250);
  }

  return {
    isTopFrame,
    url: location.href,
    title: document.title || '',
    pageType,
    summary,
    sections,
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
  // Omni-Eye v3: Prioritize <main> / [role="main"] ABOVE <article> so catalog sites like IDLIX
  // never grab just the first movie card <article>, and read live visible DOM text directly!
  const root = document.querySelector('#mw-content-text, main, [role="main"]') ||
    document.querySelector('article') ||
    document.body;
  if (!root) return { title, url, text: '', charCount: 0 };

  const skipTags = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'SVG', 'CANVAS', 'IFRAME', 'NAV', 'HEADER', 'FOOTER', 'ASIDE']);
  const chunks = [];
  let total = 0;

  const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
    acceptNode(node) {
      const val = node.nodeValue;
      if (!val || !val.trim()) return NodeFilter.FILTER_REJECT;
      let cur = node.parentElement;
      while (cur && cur !== root) {
        if (skipTags.has(cur.tagName)) return NodeFilter.FILTER_REJECT;
        if (cur.hasAttribute('hidden') || cur.getAttribute('aria-hidden') === 'true') return NodeFilter.FILTER_REJECT;
        const st = getComputedStyle(cur);
        if (st.display === 'none' || st.visibility === 'hidden') return NodeFilter.FILTER_REJECT;
        cur = cur.parentElement;
      }
      return NodeFilter.FILTER_ACCEPT;
    }
  });

  let n;
  while ((n = walker.nextNode()) && total < maxChars + 200) {
    const cleaned = n.nodeValue.replace(/\s+/g, ' ').trim();
    if (!cleaned) continue;
    chunks.push(cleaned);
    total += cleaned.length + 1;
  }

  const text = chunks.join(' ').replace(/\s{2,}/g, ' ').trim().slice(0, maxChars);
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

async function injectedPlayerControl(payload) {
  const rawAction = String(payload?.control || payload?.action || '').trim().toLowerCase();
  const isTopFrame = window === window.top;
  const vw = window.innerWidth || 1600;
  const vh = window.innerHeight || 900;

  const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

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

  const toNormCenter = (el) => {
    const r = el.getBoundingClientRect();
    return {
      x: Math.round(r.left),
      y: Math.round(r.top),
      w: Math.round(r.width),
      h: Math.round(r.height),
      nx: Number(((r.left + r.width / 2) / vw).toFixed(4)),
      ny: Number(((r.top + r.height / 2) / vh).toFixed(4))
    };
  };

  const dispatchFullPointerClick = (el) => {
    const target = el.closest?.('button, a, [role="button"], media-play-button') || el;
    const r = target.getBoundingClientRect();
    const cx = r.left + r.width / 2;
    const cy = r.top + r.height / 2;
    flashClickHighlight(target);
    const common = { clientX: cx, clientY: cy, bubbles: true, cancelable: true, view: window };
    try { target.dispatchEvent(new PointerEvent('pointermove', common)); } catch (_) {}
    try { target.dispatchEvent(new MouseEvent('mousemove', common)); } catch (_) {}
    try { target.dispatchEvent(new PointerEvent('pointerdown', { ...common, pointerId: 1, button: 0 })); } catch (_) {}
    try { target.dispatchEvent(new MouseEvent('mousedown', { ...common, button: 0 })); } catch (_) {}
    try { target.dispatchEvent(new PointerEvent('pointerup', { ...common, pointerId: 1, button: 0 })); } catch (_) {}
    try { target.dispatchEvent(new MouseEvent('mouseup', { ...common, button: 0 })); } catch (_) {}
    try { target.click(); } catch (_) {}
    return target;
  };

  const findBestInViewport = (selectors) => {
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
      if (!isVisible(v)) return false;
      const r = v.getBoundingClientRect();
      return r.width > 40 && r.height > 40;
    });
    if (vids.length === 0) {
      if (rawAction === 'pause') {
        return queryAllDeep('video').find((v) => !v.paused && !v.ended) || null;
      }
      return null;
    }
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

  const findBestPlayerIframe = () => {
    const iframes = queryAllDeep('iframe').filter((f) => {
      if (!isVisible(f)) return false;
      const r = f.getBoundingClientRect();
      if (r.width < 260 || r.height < 150 || r.bottom <= 0 || r.top >= vh) return false;
      const src = `${f.src || ''} ${f.id || ''} ${f.className || ''} ${f.title || ''}`.toLowerCase();
      if (/ads|doubleclick|googlesyndication|facebook\.com\/plugins|disqus|recaptcha|hcaptcha|turnstile|chat/.test(src)) return false;
      return true;
    });
    iframes.sort((a, b) => {
      const ra = a.getBoundingClientRect();
      const rb = b.getBoundingClientRect();
      return (rb.width * rb.height) - (ra.width * ra.height);
    });
    return iframes[0] || null;
  };

  const clickWithFlash = (el) => dispatchFullPointerClick(el);

  // Deterministic YouTube / streaming skip_ad & skip_intro fast-path!
  if (rawAction === 'skip_ad' || rawAction === 'skip_intro' || rawAction === 'skip') {
    const skipSelectors = rawAction === 'skip_intro'
      ? [
          '[data-uia="player-skip-intro"]',
          '[data-uia="player-skip-recap"]',
          '[class*="skip-op" i]',
          '[class*="skip-intro" i]',
          '[class*="skip-ed" i]',
          '[class*="skip-outro" i]',
          'button[aria-label*="Skip Intro" i]',
          'button[aria-label*="Skip Opening" i]',
          'button[aria-label*="Skip Recap" i]',
          'button[aria-label*="Lewati Intro" i]'
        ]
      : [
          'button.ytp-skip-ad-button',
          'button.ytp-ad-skip-button',
          'button.ytp-ad-skip-button-modern',
          '.ytp-ad-skip-button-slot button',
          '.ytp-skip-ad-button__text',
          '[data-uia="player-skip-intro"]',
          '[data-uia="player-skip-recap"]',
          '[class*="skip-op" i]',
          '[class*="skip-intro" i]',
          '[class*="skip-ad" i]',
          'button[aria-label*="Skip Ad" i]',
          'button[aria-label*="Skip Ads" i]',
          'button[aria-label*="Lewati Iklan" i]',
          'button[aria-label*="Skip Intro" i]',
          'button[aria-label*="Skip" i]'
        ];
    let skipBtn = findBestInViewport(skipSelectors);
    if (!skipBtn) {
      const textPattern = rawAction === 'skip_intro'
        ? /^(skip\s*(intro|opening|op|ed|ending|outro|recap|credits)|lewati\s*(intro|pembukaan))(\s*[>›»→]*)?$/i
        : /^(skip(\s*(ad|ads|intro|opening|op|ed|ending|outro|recap))?|lewati\s*(iklan|intro))(\s*[>›»→]*)?$/i;
      const btnCandidates = queryAllDeep('button, [role="button"], a').filter((el) => {
        if (!isVisible(el) || el.disabled || el.getAttribute('aria-disabled') === 'true') return false;
        const r = el.getBoundingClientRect();
        if (r.width < 24 || r.height < 18 || r.width > 340 || r.height > 120) return false;
        if (r.bottom <= 0 || r.top >= vh || r.right <= 0 || r.left >= vw) return false;
        const txt = (el.innerText || el.getAttribute('aria-label') || '').replace(/\s+/g, ' ').trim();
        return txt.length >= 4 && txt.length <= 32 && textPattern.test(txt);
      });
      skipBtn = btnCandidates[0] || null;
    }
    if (skipBtn) {
      dispatchFullPointerClick(skipBtn);
      return {
        acted: true,
        priority: 25,
        message: rawAction === 'skip_intro' ? 'Intro/Opening udah di-skip.' : 'Iklan udah di-skip.'
      };
    }
    const previewEl = queryAllDeep('.ytp-ad-preview-text, .ytp-preview-ad__text, .ytp-ad-duration-remaining').find(isVisible);
    if (previewEl) {
      const countdown = (previewEl.innerText || '').replace(/\s+/g, ' ').trim();
      return {
        acted: false,
        priority: 12,
        adCountdown: countdown || 'countdown',
        message: countdown ? `Iklan belum bisa di-skip (${countdown}).` : 'Iklan masih countdown, belum bisa di-skip.'
      };
    }
    return { acted: false, priority: 0, message: 'Tombol skip iklan/intro nggak kelihatan sekarang.' };
  }

  const video = findBestVideo();

  if (rawAction === 'play' || rawAction === 'resume' || rawAction === 'pause' || rawAction === 'toggle_play' || rawAction === 'play_pause') {
    const playerBtn = findBestInViewport([
      'button.ytp-play-button',
      'button.ytp-large-play-button',
      'media-play-button',
      '[data-media-play-button]',
      'media-gesture[action="toggle:paused"]',
      '.bpx-player-ctrl-play',
      '.bilibili-player-video-btn-start',
      '[data-e2e="video-play-icon"]',
      '.xgplayer-play',
      '.plyr__control--overlaid',
      '[data-plyr="play"]',
      '.shaka-play-button',
      '.shaka-small-play-button',
      '.vjs-big-play-button',
      '.vjs-play-control',
      '.jw-display-icon-container',
      '.jw-icon-playback',
      '.dplayer-play-icon',
      '.art-state',
      '.art-control-playAndPause',
      '.art-video-player .art-icon-state',
      '.player-poster',
      '.media-control-button[data-playpause]',
      '[data-playpause]',
      '[class*="play-overlay" i]',
      '[class*="player-play" i]'
    ]);

    if (video) {
      const wantPlay = rawAction === 'play' || rawAction === 'resume' || ((rawAction === 'toggle_play' || rawAction === 'play_pause') && video.paused);
      if (!wantPlay) {
        if (!video.paused) {
          flashClickHighlight(video);
          video.pause();
        }
        return { acted: true, priority: 18, playing: false, message: 'Video dijeda' };
      }

      // Async verified Play: NEVER claim playing=true until !video.paused is verified!
      if (!video.paused && !video.ended) {
        return { acted: true, priority: 18, playing: true, message: 'Video udah lagi jalan' };
      }
      flashClickHighlight(video);
      try {
        await Promise.race([video.play().catch(() => {}), sleep(220)]);
      } catch (_) {}
      await sleep(120);
      if (!video.paused && !video.ended) {
        return { acted: true, priority: 20, playing: true, message: 'Video diputar' };
      }
      // Retry via full pointer sequence on player button or video surface
      if (playerBtn) {
        dispatchFullPointerClick(playerBtn);
        await sleep(140);
        if (!video.paused && !video.ended) {
          return { acted: true, priority: 19, playing: true, message: 'Video diputar lewat tombol player' };
        }
      }
      dispatchFullPointerClick(video);
      await sleep(140);
      if (!video.paused && !video.ended) {
        return { acted: true, priority: 18, playing: true, message: 'Video diputar' };
      }
      // Still paused (autoplay/user-gesture lock) -> signal Agent to click trusted OS coordinate!
      const rectTarget = playerBtn || video;
      return {
        acted: false,
        needsTrustedClick: true,
        kind: 'video',
        priority: 15,
        playing: false,
        rect: toNormCenter(rectTarget),
        message: 'Player butuh klik mouse asli (autoplay policy).'
      };
    }

    if (playerBtn) {
      dispatchFullPointerClick(playerBtn);
      return { acted: true, priority: 14, message: 'Tombol Play/Pause player diklik' };
    }

    // Fake player / lazy cross-origin iframe -> return needsTrustedClick + exact normalized center rect!
    const lazyIframe = findBestPlayerIframe();
    if (lazyIframe) {
      const wrapper = lazyIframe.parentElement;
      const overlayPlay = wrapper?.querySelector?.('button, [role="button"], [class*="play" i], media-play-button');
      if (overlayPlay && isVisible(overlayPlay)) {
        dispatchFullPointerClick(overlayPlay);
        return {
          acted: false,
          needsTrustedClick: true,
          kind: 'iframe',
          priority: 14,
          rect: toNormCenter(overlayPlay),
          message: 'Player iframe butuh klik OS langsung di tombol Play.'
        };
      }
      flashClickHighlight(lazyIframe);
      return {
        acted: false,
        needsTrustedClick: true,
        kind: 'iframe',
        priority: 12,
        rect: toNormCenter(lazyIframe),
        message: 'Player iframe lintas-domain butuh klik OS di tengah player.'
      };
    }

    // NEVER pick a hidden or tiny <audio> element during play/resume when no <video> is visible
    // (prevents false "Audio diputar" on streaming sites that embed hidden notification/ad <audio> tags!).
    const isRealAudioPlayer = (a) => {
      if (!a) return false;
      const activelyPlaying = !a.paused && !a.ended && a.currentTime > 0;
      if (rawAction === 'pause' && activelyPlaying) return true;
      if (!isVisible(a)) return false;
      const hasSource = a.readyState > 0 || Boolean(a.currentSrc || a.src || a.querySelector?.('source[src]'));
      if (!hasSource) return false;
      const r = a.getBoundingClientRect();
      if (r.width >= 120 && r.height >= 24) return true;
      if (a.controls && r.width >= 80 && r.height >= 20) return true;
      return false;
    };
    const audio = queryAllDeep('audio').find(isRealAudioPlayer);
    if (audio) {
      if (rawAction === 'play' || rawAction === 'resume') { try { await Promise.race([audio.play().catch(() => {}), sleep(200)]); } catch (_) {} }
      else if (rawAction === 'pause') audio.pause();
      else if (audio.paused) { try { await Promise.race([audio.play().catch(() => {}), sleep(200)]); } catch (_) {} }
      else audio.pause();
      return { acted: true, priority: 8, playing: !audio.paused, message: audio.paused ? 'Audio dijeda' : 'Audio diputar' };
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

  if (rawAction === 'fullscreen' || rawAction === 'toggle_fullscreen' || rawAction === 'exit_fullscreen') {
    const isCurrentlyFs = () => !!(document.fullscreenElement || document.webkitFullscreenElement);
    const wasFs = isCurrentlyFs();
    const bestIframe = findBestPlayerIframe();
    const bestVideoOrIframe = video || bestIframe;
    const bestVideoOrIframeRect = bestVideoOrIframe ? toNormCenter(bestVideoOrIframe) : null;

    // Cleanly exit fullscreen first if already fullscreen (exitFullscreen never needs user gesture and won't hang)
    if (wasFs) {
      const exitFn = document.exitFullscreen || document.webkitExitFullscreen;
      if (typeof exitFn === 'function') {
        try {
          await Promise.race([
            Promise.resolve(exitFn.call(document)).catch(() => false),
            sleep(240)
          ]);
        } catch (_) {}
        if (!isCurrentlyFs()) {
          return { acted: true, fullscreen: false, priority: 18, message: 'Udah keluar dari layar penuh.' };
        }
      }
    }

    if (rawAction === 'exit_fullscreen' && !wasFs) {
      return { acted: true, fullscreen: false, priority: 10, message: 'Layar udah nggak fullscreen kok.' };
    }

    // Strictly validate fullscreen button controls:
    // FORBIDDEN to click wrapper bars / containers with innerText length > 30 chars or oversized bounds!
    const isValidFullscreenControl = (el) => {
      if (!isVisible(el)) return false;
      const r = el.getBoundingClientRect();
      if (r.width <= 8 || r.height <= 8 || r.width > 220 || r.height > 120) return false;
      if (r.bottom <= 0 || r.top >= vh || r.right <= 0 || r.left >= vw) return false;
      const textLen = (el.innerText || '').replace(/\s+/g, ' ').trim().length;
      if (textLen > 30) return false;
      const tag = (el.tagName || '').toUpperCase();
      const role = (el.getAttribute?.('role') || '').toLowerCase();
      const isExplicitButton = tag === 'BUTTON' || role === 'button' || tag === 'MEDIA-FULLSCREEN-BUTTON';
      if (isExplicitButton) return true;
      const st = getComputedStyle(el);
      return r.width <= 120 && r.height <= 80 && st.cursor === 'pointer';
    };

    const findExactFullscreenButton = (selectors) => {
      const centerY = vh / 2;
      let best = null;
      let bestDist = Infinity;
      for (const sel of selectors) {
        const nodes = queryAllDeep(sel).filter(isValidFullscreenControl);
        for (const el of nodes) {
          const r = el.getBoundingClientRect();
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

    const fsBtn = findExactFullscreenButton([
      'button.ytp-fullscreen-button',
      '.ytp-fullscreen-button',
      'media-fullscreen-button',
      '[data-media-fullscreen-button]',
      'button[aria-label*="Full screen" i]',
      'button[aria-label*="Fullscreen" i]',
      'button[aria-label*="Layar penuh" i]',
      '[role="button"][aria-label*="Full screen" i]',
      '[role="button"][aria-label*="Fullscreen" i]',
      '[role="button"][aria-label*="Layar penuh" i]',
      'button[title*="Full screen" i]',
      'button[title*="Fullscreen" i]',
      'button[title*="Layar penuh" i]',
      '[role="button"][title*="Full screen" i]',
      '[role="button"][title*="Fullscreen" i]',
      '[role="button"][title*="Layar penuh" i]',
      'button.fullscreen',
      '[role="button"].fullscreen',
      '.fullscreen',
      '.bpx-player-ctrl-full',
      '.bilibili-player-video-btn-fullscreen',
      '[data-e2e="fullscreen-icon"]',
      '[data-plyr="fullscreen"]',
      '.shaka-fullscreen-button',
      '.vjs-fullscreen-control',
      '.jw-icon-fullscreen',
      '.dplayer-full-icon',
      '.art-control-fullscreen',
      '.media-control-button[data-fullscreen]',
      'button[data-fullscreen]',
      '[role="button"][data-fullscreen]',
      'button[data-uia="control-fullscreen-enter"]',
      'button[data-uia="control-fullscreen-exit"]'
    ]);
    if (fsBtn) {
      const beforeAria = `${fsBtn.getAttribute('aria-label') || ''}|${fsBtn.getAttribute('aria-pressed') || ''}|${fsBtn.getAttribute('title') || ''}`;
      const beforeClass = typeof fsBtn.className === 'string' ? fsBtn.className : '';
      clickWithFlash(fsBtn);
      await sleep(140);
      const nowFs = isCurrentlyFs();
      const afterAria = `${fsBtn.getAttribute('aria-label') || ''}|${fsBtn.getAttribute('aria-pressed') || ''}|${fsBtn.getAttribute('title') || ''}`;
      const afterClass = typeof fsBtn.className === 'string' ? fsBtn.className : '';
      if (nowFs !== wasFs || beforeAria !== afterAria || beforeClass !== afterClass) {
        return {
          acted: true,
          fullscreen: nowFs,
          priority: 18,
          message: nowFs ? 'Udah masuk layar penuh.' : 'Toggle fullscreen pemutar video.'
        };
      }
      // Button was clicked, try bounded requestFullscreen on player/video before reporting fallback
      const fsTarget = video?.closest?.('.html5-video-player, .plyr, .video-js, .art-video-player, .dplayer, .shaka-video-container, media-player') || video;
      if (!wasFs && fsTarget && typeof fsTarget.requestFullscreen === 'function') {
        try {
          await Promise.race([
            Promise.resolve(fsTarget.requestFullscreen()).catch(() => false),
            sleep(220)
          ]);
        } catch (_) {}
        if (isCurrentlyFs()) {
          return { acted: true, fullscreen: true, priority: 16, message: 'Udah masuk layar penuh.' };
        }
      }
      return {
        acted: false,
        fullscreen: wasFs,
        hasPlayer: true,
        isTopFrame,
        needsFullscreenKey: true,
        needsCenterDoubleClick: true,
        priority: isTopFrame ? 14 : 10,
        rect: bestVideoOrIframeRect || toNormCenter(fsBtn),
        message: 'Tombol fullscreen butuh input keyboard F / double-click asli dari sistem.'
      };
    }
    if (video && typeof video.requestFullscreen === 'function') {
      flashClickHighlight(video);
      try {
        await Promise.race([
          Promise.resolve(video.requestFullscreen()).catch(() => false),
          sleep(220)
        ]);
      } catch (_) {}
      if (isCurrentlyFs()) {
        return { acted: true, fullscreen: true, priority: 14, message: 'Udah masuk layar penuh.' };
      }
      return {
        acted: false,
        fullscreen: false,
        hasPlayer: true,
        isTopFrame,
        needsFullscreenKey: true,
        needsCenterDoubleClick: true,
        priority: isTopFrame ? 13 : 9,
        rect: bestVideoOrIframeRect || toNormCenter(video),
        message: 'Fullscreen diblokir autoplay/gesture policy, lanjut fallback tombol F / double-click.'
      };
    }
    if (bestIframe) {
      return {
        acted: false,
        fullscreen: false,
        hasPlayer: true,
        isTopFrame,
        needsFullscreenKey: true,
        needsCenterDoubleClick: true,
        priority: isTopFrame ? 15 : 8,
        rect: bestVideoOrIframeRect,
        message: 'Player iframe lintas-domain, lanjut fallback tombol F / double-click tengah player.'
      };
    }
    return {
      acted: false,
      fullscreen: false,
      hasPlayer: false,
      needsCenterDoubleClick: false,
      isTopFrame,
      priority: 0,
      message: 'Tombol fullscreen tidak ditemukan'
    };
  }

  if (rawAction === 'skip_forward' || rawAction === 'seek_forward' || rawAction === 'forward' ||
      rawAction === 'skip_backward' || rawAction === 'seek_backward' || rawAction === 'backward' || rawAction === 'rewind') {
    const isForward = rawAction === 'skip_forward' || rawAction === 'seek_forward' || rawAction === 'forward';
    const rawDelta = Number(payload?.deltaSeconds);
    const stepSec = Number.isFinite(rawDelta) && rawDelta !== 0 ? Math.abs(rawDelta) : 10;
    if (video && Number.isFinite(video.duration) && video.duration > 0) {
      const targetTime = Math.max(0, Math.min(video.duration, (video.currentTime || 0) + (isForward ? stepSec : -stepSec)));
      video.currentTime = targetTime;
      flashClickHighlight(video);
      return {
        acted: true,
        priority: 15,
        currentTime: Number(targetTime.toFixed(1)),
        duration: Number(video.duration.toFixed(1)),
        message: isForward ? `Video dimajuin ${stepSec} detik.` : `Video dimundurin ${stepSec} detik.`
      };
    }
    return { acted: false, priority: 0, message: 'Video tidak ditemukan untuk seek.' };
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

function injectedClickGeometricPlayOverlay() {
  const vw = window.innerWidth || 1600;
  const vh = window.innerHeight || 900;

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
        borderRadius: '10px',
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

  const dispatchFullPointerClick = (el) => {
    if (!el) return;
    flashClickHighlight(el);
    try {
      const r = el.getBoundingClientRect();
      const cx = Math.round(r.left + r.width / 2);
      const cy = Math.round(r.top + r.height / 2);
      const opts = { bubbles: true, cancelable: true, view: window, clientX: cx, clientY: cy, button: 0, buttons: 1 };
      if (typeof PointerEvent !== 'undefined') {
        el.dispatchEvent(new PointerEvent('pointerover', { ...opts, pointerId: 1, pointerType: 'mouse' }));
        el.dispatchEvent(new PointerEvent('pointerenter', { ...opts, pointerId: 1, pointerType: 'mouse' }));
        el.dispatchEvent(new PointerEvent('pointerdown', { ...opts, pointerId: 1, pointerType: 'mouse' }));
      }
      el.dispatchEvent(new MouseEvent('mousedown', opts));
      if (typeof PointerEvent !== 'undefined') {
        el.dispatchEvent(new PointerEvent('pointerup', { ...opts, buttons: 0, pointerId: 1, pointerType: 'mouse' }));
      }
      el.dispatchEvent(new MouseEvent('mouseup', { ...opts, buttons: 0 }));
      el.click();
    } catch (_) {
      try { el.click(); } catch (__) {}
    }
  };

  const hasCssTriangle = (el) => {
    try {
      const st = getComputedStyle(el);
      const bl = parseFloat(st.borderLeftWidth || '0');
      const bt = parseFloat(st.borderTopWidth || '0');
      const bb = parseFloat(st.borderBottomWidth || '0');
      const tTrans = /transparent|rgba\(0,\s*0,\s*0,\s*0\)/i.test(st.borderTopColor || '');
      const bTrans = /transparent|rgba\(0,\s*0,\s*0,\s*0\)/i.test(st.borderBottomColor || '');
      return bl >= 8 && bt >= 5 && bb >= 5 && tTrans && bTrans;
    } catch (_) {
      return false;
    }
  };

  const isCircleLike = (st, r) => {
    const rad = parseFloat(st.borderRadius || '0');
    const minSide = Math.min(r.width, r.height);
    return (st.borderRadius || '').includes('%') ? rad >= 40 : (minSide > 0 && rad >= minSide * 0.38);
  };

  const hasPlayVisualCue = (el) => {
    const txt = (el.textContent || '').trim();
    if (/^[▶►▸▷]$/.test(txt)) return true;
    const html = (el.innerHTML || '').toLowerCase();
    if (/fa-play|lucide-play|bi-play|icon-play|play-icon|play_arrow|play-fill|btn-play|play-btn/.test(html)) return true;
    if (hasCssTriangle(el)) return true;
    const child = el.firstElementChild;
    if (child && hasCssTriangle(child)) return true;
    const svg = el.tagName === 'SVG' ? el : el.querySelector?.('svg');
    if (svg) {
      if (svg.querySelector('polygon, path, circle')) return true;
    }
    return false;
  };

  const excludeCls = /\b(close|dismiss|cookie|consent|banner|ad-|ads|promo|chat|whatsapp|telegram|share|facebook|twitter|search|menu|nav|hamburger|avatar|profile|logo|prev|next|arrow|chevron|slider-arrow)\b/i;
  const candidates = [];
  const all = document.querySelectorAll('button, a, [role="button"], div, span, svg, i');

  for (const el of all) {
    if (!el || el.getAttribute?.('data-coredeck-som') === '1' || el.getAttribute?.('data-coredeck-flash') === '1') continue;
    if (el.closest('header, nav, footer')) continue;
    const r = el.getBoundingClientRect();
    if (r.width < 32 || r.height < 32) continue;
    if (r.width > vw * 0.45 || r.height > vh * 0.45) continue;
    if (r.bottom <= 4 || r.top >= vh * 0.85 || r.right <= 4 || r.left >= vw - 4) continue;

    const cx = r.left + r.width / 2;
    const cy = r.top + r.height / 2;
    // Must lie in central hero/player band of viewport
    if (cx < vw * 0.18 || cx > vw * 0.82 || cy < vh * 0.10 || cy > vh * 0.80) continue;

    const st = getComputedStyle(el);
    if (st.visibility === 'hidden' || st.display === 'none' || Number(st.opacity || '1') <= 0.05) continue;
    const isClickable = st.cursor === 'pointer' ||
      el.tagName === 'BUTTON' ||
      el.tagName === 'A' ||
      el.getAttribute('role') === 'button' ||
      typeof el.onclick === 'function' ||
      (el.parentElement && getComputedStyle(el.parentElement).cursor === 'pointer');
    if (!isClickable) continue;

    const cls = typeof el.className === 'string' ? el.className : (el.getAttribute?.('class') || '');
    const id = el.id || '';
    if (excludeCls.test(`${cls} ${id}`)) continue;

    const rawText = (el.innerText || '').replace(/\s+/g, ' ').trim();
    if (rawText.length > 24) continue; // Pure icon or very short overlay

    const aspect = r.width / Math.max(1, r.height);
    const squareOrCompact = aspect >= 0.65 && aspect <= 1.55 && r.width <= 180 && r.height <= 180;
    const circle = isCircleLike(st, r);
    const visualCue = hasPlayVisualCue(el);
    const playMeta = /play|player|watch|tonton|video|poster|embed|stream/i.test(`${cls} ${id}`);

    // Require at least one geometric/visual play cue so random clickable cards aren't misclicked
    if (!visualCue && !(squareOrCompact && (circle || playMeta))) continue;

    // Check if centered inside a larger hero/player container (>= 300x170)
    let insideHeroPlayer = false;
    let p = el.parentElement;
    for (let depth = 0; depth < 5 && p && p !== document.body; depth++, p = p.parentElement) {
      const pr = p.getBoundingClientRect();
      if (pr.width >= 300 && pr.height >= 170) {
        const pcx = pr.left + pr.width / 2;
        const pcy = pr.top + pr.height / 2;
        if (Math.abs(cx - pcx) <= pr.width * 0.22 && Math.abs(cy - pcy) <= pr.height * 0.22) {
          insideHeroPlayer = true;
          break;
        }
      }
    }

    const distCenter = Math.hypot((cx - vw * 0.5) / vw, (cy - vh * 0.45) / vh);
    let score = 40;
    if (visualCue) score += 35;
    if (squareOrCompact) score += 20;
    if (circle) score += 18;
    if (playMeta) score += 16;
    if (insideHeroPlayer) score += 28;
    score -= Math.round(distCenter * 60);
    if (r.width >= 44 && r.width <= 130 && r.height >= 44 && r.height <= 130) score += 12;

    candidates.push({ el, score, rect: r });
  }

  candidates.sort((a, b) => b.score - a.score);
  const best = candidates[0];
  if (!best || best.score < 70) {
    return { acted: false, message: 'Tidak ada overlay ikon Play geometris di tengah layar.' };
  }

  dispatchFullPointerClick(best.el);
  return {
    acted: true,
    kind: 'geometric_play',
    priority: 15,
    rect: {
      nx: Number(Math.max(0.02, Math.min(0.98, (best.rect.left + best.rect.width / 2) / vw)).toFixed(4)),
      ny: Number(Math.max(0.02, Math.min(0.98, (best.rect.top + best.rect.height / 2) / vh)).toFixed(4))
    },
    message: 'Tombol ikon Play di tengah layar diklik'
  };
}

function injectedClickPlayCta() {
  const vw = window.innerWidth || 1600;
  const vh = window.innerHeight || 900;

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
    if (!el || el.disabled || el.getAttribute('aria-disabled') === 'true') return false;
    const r = el.getBoundingClientRect();
    if (r.width < 24 || r.height < 20) return false;
    if (r.bottom <= 0 || r.top >= vh * 1.45 || r.right <= 0 || r.left >= vw) return false;
    const st = getComputedStyle(el);
    return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.05;
  };

  const hasPlayIcon = (el) => {
    const html = (el.innerHTML || '').toLowerCase();
    if (/[▶►▸]/.test(el.textContent || '')) return true;
    if (/fa-play|lucide-play|bi-play|icon-play|play-icon|play_arrow|play-fill/.test(html)) return true;
    const svg = el.querySelector?.('svg');
    if (svg) {
      const svgMeta = `${svg.getAttribute('class') || ''} ${svg.getAttribute('data-icon') || ''} ${svg.getAttribute('aria-label') || ''}`.toLowerCase();
      if (/play/.test(svgMeta)) return true;
      if (svg.querySelector('polygon') && (el.innerText || '').trim().length <= 28) return true;
    }
    return false;
  };

  const excludePattern = /\b(watchlist|watch\s*later|add\s*to\s*list|playlist|autoplay|google\s*play|app\s*store|playstation|gameplay|display|replay\s*chat|trailer|teaser|preview|share|download|login|log\s*in|sign\s*in|register|sign\s*up|subscribe|bookmark|favorite|favourite|comment|komentar)\b/i;
  const exactCtaPattern = /^(watch\s*now|play\s*now|play|watch|tonton(\s*sekarang)?|mulai(\s*nonton)?|putar(\s*sekarang)?|start\s*watching|continue\s*watching|lanjut(\s*nonton)?|lanjutkan|resume|nonton(\s*sekarang)?)$/i;
  const strongPhrasePattern = /\b(watch\s*now|play\s*now|tonton\s*sekarang|mulai\s*nonton|putar\s*sekarang|start\s*watching|continue\s*watching|watch\s*episode|nonton\s*sekarang|watch\s*free|play\s*movie|play\s*episode)\b/i;
  const ep1Pattern = /^(ep\.?\s*0*1|episode\s*0*1|eps\.?\s*0*1|e0*1|watch\s*ep\.?\s*0*1|nonton\s*ep\.?\s*0*1|1)$/i;
  const ep1PhrasePattern = /\b(episode\s*0*1\b|ep\.?\s*0*1\b|eps\.?\s*0*1\b)/i;
  const loosePlayPattern = /\b(play|watch|tonton|mulai|putar)\b/i;

  const nodes = queryAllDeep('a[href], button, [role="button"], [role="link"]');
  const scored = [];

  for (const el of nodes) {
    if (!isVisible(el)) continue;
    if (el.getAttribute('data-coredeck-som') === '1') continue;

    const rawText = (el.innerText || '').replace(/\s+/g, ' ').trim();
    const aria = (el.getAttribute('aria-label') || '').replace(/\s+/g, ' ').trim();
    const title = (el.getAttribute('title') || '').replace(/\s+/g, ' ').trim();
    const label = (rawText || aria || title).slice(0, 80);
    const href = (el.getAttribute('href') || '').toLowerCase();
    const cls = typeof el.className === 'string' ? el.className.toLowerCase() : '';
    const combined = `${rawText} ${aria} ${title}`.trim();

    if (combined.length > 96) continue;
    if (excludePattern.test(combined) || excludePattern.test(cls)) continue;

    let score = 0;
    const iconBonus = hasPlayIcon(el);

    if (exactCtaPattern.test(rawText) || exactCtaPattern.test(aria)) {
      score += 95;
    } else if (strongPhrasePattern.test(combined)) {
      score += 85;
    } else if (ep1Pattern.test(rawText) && (/\/watch|\/episode|\/ep[/-]|\/play/.test(href) || el.closest('[class*="episode" i]'))) {
      score += rawText === '1' ? 58 : 78;
    } else if (ep1PhrasePattern.test(combined)) {
      score += 72;
    } else if (loosePlayPattern.test(combined) && combined.length <= 36) {
      score += 54;
    } else if (iconBonus && (/\/watch|\/episode|\/play/.test(href) || /watch|play|cta|hero|primary/.test(cls))) {
      score += 56;
    } else {
      continue;
    }

    if (iconBonus) score += 22;
    if (/\/watch|\/play|\/episode|\/ep[/-]/.test(href)) score += 18;

    const r = el.getBoundingClientRect();
    const inViewport = r.bottom > 0 && r.top < vh;
    if (inViewport) score += 15;
    if (r.top >= vh * 0.08 && r.bottom <= vh * 0.86) score += 14;
    if (r.width >= 90 && r.height >= 34) score += 12;

    const inHeroOrMain = !!el.closest?.('main, [role="main"], [class*="hero" i], [class*="banner" i], [class*="detail" i], [class*="info" i], [class*="cta" i], [class*="action" i], [class*="watch" i]');
    if (inHeroOrMain) score += 18;

    const inNavOrFooter = !!el.closest?.('header, nav, footer, [role="navigation"]');
    if (inNavOrFooter) score -= 55;

    if (/primary|cta|watch|play/.test(cls)) score += 10;

    if (score >= 60) {
      scored.push({ el, score, label: label || 'Play', href });
    }
  }

  scored.sort((a, b) => b.score - a.score);
  const best = scored[0];
  if (!best) {
    return { acted: false, message: 'Tombol Play/Watch utama tidak ditemukan di halaman.' };
  }

  const target = best.el;
  try { target.scrollIntoView({ behavior: 'instant', block: 'center' }); } catch (_) {}
  flashClickHighlight(target);
  const r = target.getBoundingClientRect();
  const common = {
    clientX: r.left + r.width / 2,
    clientY: r.top + r.height / 2,
    bubbles: true,
    cancelable: true,
    button: 0,
    view: window
  };
  try { target.dispatchEvent(new PointerEvent('pointerdown', { ...common, pointerId: 1 })); } catch (_) {}
  try { target.dispatchEvent(new MouseEvent('mousedown', common)); } catch (_) {}
  try { target.dispatchEvent(new PointerEvent('pointerup', { ...common, pointerId: 1 })); } catch (_) {}
  try { target.dispatchEvent(new MouseEvent('mouseup', common)); } catch (_) {}
  try { target.click(); } catch (_) {}
  window.__coredeckSnapshotStale = true;

  return {
    acted: true,
    priority: 16,
    clickedLabel: best.label,
    href: target.href || '',
    message: `Udah gue klik tombol "${best.label}" buat mulai nonton.`
  };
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

  const textQuery = String(payload?.text || payload?.query || '').trim();
  let matchPriority = 12;
  if (!target && textQuery) {
    const q = textQuery.replace(/\s+/g, ' ').trim().toLowerCase();
    const isFullscreenQuery = /^(?:(?:toggle|enter|exit|tombol|button|icon|ikon|mode)\s+)*(?:full\s*screen|layar\s+penuh)(?:\s+(?:button|icon|ikon|tombol))?$/i.test(q);
    const escapeRegex = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
    const wordBoundaryRe = new RegExp(`(?:^|[^a-z0-9])${escapeRegex(q)}(?:$|[^a-z0-9])`, 'i');

    const selectorPool = isFullscreenQuery
      ? 'button, [role="button"], media-fullscreen-button, .ytp-fullscreen-button, .fullscreen'
      : 'a, button, [role="button"], [role="link"], input[type="submit"], [tabindex]';
    const candidates = queryAllDeep(selectorPool).filter((el) => {
      if (!isVisible(el)) return false;
      if (isFullscreenQuery) {
        const r = el.getBoundingClientRect();
        const innerLen = (el.innerText || '').replace(/\s+/g, ' ').trim().length;
        // FORBIDDEN to click wrapper bars / containers with innerText > 30 chars or oversized bounds
        if (innerLen > 30 || r.width > 220 || r.height > 120) return false;
      }
      return true;
    });

    const scored = [];
    for (const el of candidates) {
      const text = (el.innerText || '').replace(/\s+/g, ' ').trim().toLowerCase();
      const aria = (el.getAttribute('aria-label') || '').replace(/\s+/g, ' ').trim().toLowerCase();
      const title = (el.getAttribute('title') || '').replace(/\s+/g, ' ').trim().toLowerCase();
      const fields = [text, aria, title].filter(Boolean);
      if (fields.length === 0) continue;

      let tier = 0;
      const isCloseGlyphMatch = q === 'x' && fields.some((f) => f === '×' || f === '✕' || f === '✖');
      if (fields.some((f) => f === q) || isCloseGlyphMatch) {
        // Tier 1: Exact match
        tier = 3;
      } else if (fields.some((f) => wordBoundaryRe.test(f))) {
        // Tier 2: Strict word-boundary match (\bquery\b) — prevents "x" matching "NEXT Ep 2"!
        tier = 2;
      } else if (q.length >= 3 && fields.some((f) => f.includes(q))) {
        // Tier 3: Loose substring match ONLY when query.length >= 3
        tier = 1;
      }

      if (tier === 0) continue;
      const tag = (el.tagName || '').toUpperCase();
      const isPrimaryControl = tag === 'BUTTON' || tag === 'A' || el.getAttribute('role') === 'button';
      const r = el.getBoundingClientRect();
      const compactBonus = (r.width <= 360 && r.height <= 120) ? 4 : 0;
      const textLenPenalty = Math.min(20, Math.floor(text.length / 25));
      const score = tier * 100 + (isPrimaryControl ? 15 : 0) + compactBonus - textLenPenalty;
      scored.push({ el, tier, score });
    }

    scored.sort((a, b) => b.score - a.score);
    if (scored.length > 0) {
      target = scored[0].el;
      matchPriority = scored[0].tier === 3 ? 20 : (scored[0].tier === 2 ? 15 : 10);
    }
  }

  if (!target) {
    return { acted: false, priority: 0, message: 'Elemen target tidak ditemukan.' };
  }

  try { target.scrollIntoView({ behavior: 'instant', block: 'center' }); } catch (_) {}
  flashClickHighlight(target);
  const tr = target.getBoundingClientRect();
  const common = {
    clientX: tr.left + tr.width / 2,
    clientY: tr.top + tr.height / 2,
    bubbles: true,
    cancelable: true,
    button: 0,
    view: window
  };
  try { target.dispatchEvent(new PointerEvent('pointerdown', { ...common, pointerId: 1 })); } catch (_) {}
  try { target.dispatchEvent(new MouseEvent('mousedown', common)); } catch (_) {}
  try { target.dispatchEvent(new PointerEvent('pointerup', { ...common, pointerId: 1 })); } catch (_) {}
  try { target.dispatchEvent(new MouseEvent('mouseup', common)); } catch (_) {}
  target.click();
  window.__coredeckSnapshotStale = true;
  const label = (target.innerText || target.getAttribute('aria-label') || target.getAttribute('title') || clickRef || 'elemen')
    .replace(/\s+/g, ' ').trim().slice(0, 50);
  return { acted: true, priority: matchPriority, message: `Mengklik "${label}"` };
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

// ============================================================================
// Set-of-Mark ("kasih nomor") Visual Number Overlay + Click by Number
// Persistent dark frosted-glass badges, scroll/resize tracking, clickable × close
// ============================================================================
function injectedShowSomBadges(opts) {
  const maxCount = Math.max(6, Math.min(30, Number(opts?.maxCount || 24)));
  const vw = window.innerWidth || 1600;
  const vh = window.innerHeight || 900;

  // Clean up any previous overlay badges, timers, and scroll/resize listeners
  if (typeof window.__coredeckSomCleanup === 'function') {
    try { window.__coredeckSomCleanup(); } catch (_) {}
  } else {
    try {
      for (const old of document.querySelectorAll('[data-coredeck-som="1"]')) old.remove();
    } catch (_) {}
    if (window.__coredeckSomTimer) {
      clearTimeout(window.__coredeckSomTimer);
      window.__coredeckSomTimer = null;
    }
  }

  const isVisible = (el) => {
    if (!el || el.getAttribute?.('data-coredeck-som') === '1') return false;
    const r = el.getBoundingClientRect();
    if (r.width < 18 || r.height < 16) return false;
    if (r.bottom <= 4 || r.top >= vh - 4 || r.right <= 4 || r.left >= vw - 4) return false;
    const st = getComputedStyle(el);
    return st.visibility !== 'hidden' && st.display !== 'none' && Number(st.opacity || '1') > 0.05;
  };

  const isGeometricPlayIcon = (el, r) => {
    if (r.width < 32 || r.height < 32 || r.width > 220 || r.height > 220) return false;
    if (el.closest('header, nav, footer')) return false;
    const cx = r.left + r.width / 2;
    const cy = r.top + r.height / 2;
    if (cx < vw * 0.16 || cx > vw * 0.84 || cy < vh * 0.10 || cy > vh * 0.82) return false;
    const st = getComputedStyle(el);
    const clickable = st.cursor === 'pointer' || el.tagName === 'BUTTON' || el.tagName === 'A' || el.getAttribute('role') === 'button';
    if (!clickable) return false;
    const aspect = r.width / Math.max(1, r.height);
    if (aspect < 0.65 || aspect > 1.55) return false;
    const cls = `${typeof el.className === 'string' ? el.className : (el.getAttribute?.('class') || '')} ${el.id || ''}`.toLowerCase();
    if (/\b(close|dismiss|share|search|menu|avatar|logo|prev|next|arrow|chevron)\b/.test(cls)) return false;
    const hasCue = /play|player|watch|tonton|video/.test(cls) ||
      /[▶►▸▷]/.test(el.textContent || '') ||
      !!el.querySelector?.('svg polygon, svg path, svg circle');
    if (hasCue) return true;
    const rad = parseFloat(st.borderRadius || '0');
    const isCircle = (st.borderRadius || '').includes('%') ? rad >= 40 : rad >= Math.min(r.width, r.height) * 0.38;
    if (!isCircle) return false;
    let p = el.parentElement;
    for (let d = 0; d < 4 && p && p !== document.body; d++, p = p.parentElement) {
      const pr = p.getBoundingClientRect();
      if (pr.width >= 300 && pr.height >= 170) return true;
    }
    return false;
  };

  const candidates = [];
  const seenRect = [];
  const nodes = Array.from(document.querySelectorAll(
    'a[href], button, [role="button"], [role="tab"], input[type="search"], input[type="text"], article a, [class*="card" i] a, [class*="episode" i], [class*="play" i], div[onclick], span[onclick]'
  ));

  // Also include unlabeled clickable geometric Play icons centered over a player/hero area
  const seenEls = new Set(nodes);
  for (const el of document.querySelectorAll('div, span, svg, i')) {
    if (seenEls.has(el) || !isVisible(el)) continue;
    const r = el.getBoundingClientRect();
    if (isGeometricPlayIcon(el, r)) {
      nodes.push(el);
      seenEls.add(el);
    }
  }

  for (const el of nodes) {
    if (!isVisible(el)) continue;
    const r = el.getBoundingClientRect();
    const imgAlt = el.querySelector?.('img[alt]')?.getAttribute('alt') || '';
    let label = (
      el.getAttribute('title') ||
      el.getAttribute('aria-label') ||
      el.innerText ||
      el.getAttribute('placeholder') ||
      imgAlt ||
      ''
    ).replace(/\s+/g, ' ').trim().slice(0, 56);
    const geoPlay = isGeometricPlayIcon(el, r);
    if (!label && geoPlay) {
      label = 'Play';
    }
    if (!label) continue;
    // Avoid duplicate overlapping badges within 24px
    const dup = seenRect.some((o) => Math.abs(o.left - r.left) < 24 && Math.abs(o.top - r.top) < 24);
    if (dup) continue;
    seenRect.push(r);

    const inMain = !el.closest('header, nav, footer');
    let score = inMain ? 40 : 8;
    if (geoPlay) score += 95; // Center geometric Play icon gets top SoM priority
    if (r.width >= 90 && r.height >= 90) score += 25; // Poster/card priority
    if (r.top >= vh * 0.12 && r.bottom <= vh * 0.92) score += 18;
    candidates.push({ el, label, rect: r, score });
  }

  candidates.sort((a, b) => b.score - a.score);
  const picked = candidates.slice(0, maxCount).sort((a, b) => {
    const rowDiff = Math.round(a.rect.top / 60) - Math.round(b.rect.top / 60);
    return rowDiff !== 0 ? rowDiff : (a.rect.left - b.rect.left);
  });

  window.__coredeckSomRefs = Object.create(null);
  const entries = [];
  const items = [];
  const root = document.body || document.documentElement;

  picked.forEach((item, idx) => {
    const num = idx + 1;
    const elRef = typeof WeakRef !== 'undefined' ? new WeakRef(item.el) : item.el;
    window.__coredeckSomRefs[num] = elRef;

    const badge = document.createElement('div');
    badge.setAttribute('data-coredeck-som', '1');
    badge.setAttribute('data-coredeck-flash', '1');
    badge.textContent = String(num);
    Object.assign(badge.style, {
      position: 'fixed',
      left: `${Math.max(4, Math.min(vw - 32, Math.round(item.rect.left + 4)))}px`,
      top: `${Math.max(4, Math.min(vh - 28, Math.round(item.rect.top + 4)))}px`,
      minWidth: '24px',
      height: '24px',
      padding: '0 7px',
      borderRadius: '999px',
      background: 'rgba(14, 18, 26, 0.72)',
      backdropFilter: 'blur(8px)',
      webkitBackdropFilter: 'blur(8px)',
      border: '1px solid rgba(255, 255, 255, 0.24)',
      color: '#F8FAFC',
      fontFamily: 'system-ui, -apple-system, sans-serif',
      fontSize: '12px',
      fontWeight: '700',
      letterSpacing: '-0.01em',
      display: 'flex',
      alignItems: 'center',
      justifyContent: 'center',
      boxShadow: '0 4px 14px rgba(0, 0, 0, 0.48)',
      pointerEvents: 'none',
      zIndex: '2147483647'
    });
    root.appendChild(badge);
    entries.push({ num, elRef, badge });
    items.push({
      index: num,
      label: item.label,
      nx: Number(((item.rect.left + item.rect.width / 2) / vw).toFixed(4)),
      ny: Number(((item.rect.top + item.rect.height / 2) / vh).toFixed(4))
    });
  });

  // Live scroll/resize tracking so badges survive scrolling without drifting or leaking listeners
  let repositionRaf = 0;
  const repositionAll = () => {
    repositionRaf = 0;
    const curW = window.innerWidth || 1600;
    const curH = window.innerHeight || 900;
    for (const entry of entries) {
      const target = entry.elRef && typeof entry.elRef.deref === 'function' ? entry.elRef.deref() : entry.elRef;
      if (!target || !target.isConnected) {
        entry.badge.style.display = 'none';
        continue;
      }
      const r = target.getBoundingClientRect();
      const visibleNow = r.width >= 10 && r.height >= 10 && r.bottom > 4 && r.top < curH - 4 && r.right > 4 && r.left < curW - 4;
      if (!visibleNow) {
        entry.badge.style.display = 'none';
        continue;
      }
      entry.badge.style.display = 'flex';
      entry.badge.style.left = `${Math.max(4, Math.min(curW - 32, Math.round(r.left + 4)))}px`;
      entry.badge.style.top = `${Math.max(4, Math.min(curH - 28, Math.round(r.top + 4)))}px`;
    }
  };
  const scheduleReposition = () => {
    if (repositionRaf) return;
    repositionRaf = requestAnimationFrame(repositionAll);
  };

  const cleanup = () => {
    if (repositionRaf) {
      cancelAnimationFrame(repositionRaf);
      repositionRaf = 0;
    }
    if (window.__coredeckSomTimer) {
      clearTimeout(window.__coredeckSomTimer);
      window.__coredeckSomTimer = null;
    }
    try { window.removeEventListener('scroll', scheduleReposition, true); } catch (_) {}
    try { window.removeEventListener('resize', scheduleReposition); } catch (_) {}
    let removed = 0;
    try {
      const nodesToRemove = document.querySelectorAll('[data-coredeck-som="1"]');
      removed = nodesToRemove.length;
      for (const b of nodesToRemove) b.remove();
    } catch (_) {}
    window.__coredeckSomRefs = Object.create(null);
    window.__coredeckSomCleanup = null;
    return removed;
  };
  window.__coredeckSomCleanup = cleanup;

  // Persistent frosted-glass close pill (top-right) so user can dismiss manually anytime
  if (items.length > 0) {
    window.addEventListener('scroll', scheduleReposition, { capture: true, passive: true });
    window.addEventListener('resize', scheduleReposition, { passive: true });

    const closeBtn = document.createElement('button');
    closeBtn.type = 'button';
    closeBtn.setAttribute('data-coredeck-som', '1');
    closeBtn.setAttribute('data-coredeck-flash', '1');
    closeBtn.setAttribute('data-coredeck-som-close', '1');
    closeBtn.setAttribute('aria-label', 'Tutup angka CoreDeck');
    closeBtn.textContent = '×';
    Object.assign(closeBtn.style, {
      position: 'fixed',
      top: '16px',
      right: '16px',
      width: '32px',
      height: '32px',
      borderRadius: '999px',
      background: 'rgba(14, 18, 26, 0.76)',
      backdropFilter: 'blur(10px)',
      webkitBackdropFilter: 'blur(10px)',
      border: '1px solid rgba(255, 255, 255, 0.24)',
      color: '#F8FAFC',
      fontFamily: 'system-ui, -apple-system, sans-serif',
      fontSize: '18px',
      fontWeight: '600',
      lineHeight: '1',
      display: 'flex',
      alignItems: 'center',
      justifyContent: 'center',
      boxShadow: '0 6px 18px rgba(0, 0, 0, 0.5)',
      cursor: 'pointer',
      pointerEvents: 'auto',
      zIndex: '2147483647',
      padding: '0'
    });
    closeBtn.addEventListener('click', (ev) => {
      ev.preventDefault();
      ev.stopPropagation();
      cleanup();
    });
    root.appendChild(closeBtn);
  } else {
    window.__coredeckSomCleanup = null;
  }

  return {
    count: items.length,
    persistent: true,
    items,
    message: items.length > 0
      ? `Nomor [1] sampai [${items.length}] udah tampil di layar. Sebut nomornya, atau bilang "matikan angka" / klik × buat tutup.`
      : 'Nggak ada elemen yang kelihatan buat dikasih nomor.'
  };
}

function injectedHideSomBadges() {
  let removed = 0;
  try {
    if (typeof window.__coredeckSomCleanup === 'function') {
      removed = Number(window.__coredeckSomCleanup() || 0);
    } else {
      if (window.__coredeckSomTimer) {
        clearTimeout(window.__coredeckSomTimer);
        window.__coredeckSomTimer = null;
      }
      const nodes = document.querySelectorAll('[data-coredeck-som="1"]');
      removed = nodes.length;
      for (const b of nodes) b.remove();
      window.__coredeckSomRefs = Object.create(null);
    }
  } catch (_) {}
  return {
    hidden: true,
    removed,
    message: removed > 0 ? 'Oke, nomor di layar udah dimatiin.' : 'Nomornya udah nggak tampil kok.'
  };
}

function injectedClickSomBadge(num) {
  const refs = window.__coredeckSomRefs || {};
  const raw = refs[num];
  const el = raw && typeof raw.deref === 'function' ? raw.deref() : raw;
  if (typeof window.__coredeckSomCleanup === 'function') {
    try { window.__coredeckSomCleanup(); } catch (_) {}
  } else {
    try {
      for (const b of document.querySelectorAll('[data-coredeck-som="1"]')) b.remove();
    } catch (_) {}
  }
  if (!el || !el.isConnected) {
    return { acted: false, message: `Nomor ${num} udah nggak aktif. Bilang "kasih nomor" lagi ya.` };
  }
  const label = (el.getAttribute('title') || el.getAttribute('aria-label') || el.innerText || `#${num}`)
    .replace(/\s+/g, ' ').trim().slice(0, 64);
  try { el.scrollIntoView({ block: 'center', behavior: 'instant' }); } catch (_) {}
  const r = el.getBoundingClientRect();
  const common = { clientX: r.left + r.width / 2, clientY: r.top + r.height / 2, bubbles: true, cancelable: true, view: window };
  try { el.dispatchEvent(new PointerEvent('pointerdown', { ...common, button: 0 })); } catch (_) {}
  try { el.dispatchEvent(new MouseEvent('mousedown', { ...common, button: 0 })); } catch (_) {}
  try { el.dispatchEvent(new PointerEvent('pointerup', { ...common, button: 0 })); } catch (_) {}
  try { el.dispatchEvent(new MouseEvent('mouseup', { ...common, button: 0 })); } catch (_) {}
  el.click();
  window.__coredeckSnapshotStale = true;
  return { acted: true, number: num, label, message: `Udah gue buka nomor ${num} (${label}).` };
}

// ============================================================================
// Auto-Pilot Media Guardian (0-token opt-in auto Skip Ad / Intro & close ad overlay)
// ============================================================================
function injectedToggleMediaGuardian(enabled) {
  if (window.__coredeckMediaGuardianTimer) {
    clearInterval(window.__coredeckMediaGuardianTimer);
    window.__coredeckMediaGuardianTimer = null;
  }
  if (!enabled) {
    window.__coredeckMediaGuardianActive = false;
    return { active: false };
  }
  window.__coredeckMediaGuardianActive = true;
  const skipSelectors = [
    'button.ytp-skip-ad-button',
    'button.ytp-ad-skip-button',
    'button.ytp-ad-skip-button-modern',
    '.ytp-ad-skip-button-slot button',
    '[data-uia="player-skip-intro"]',
    '[data-uia="player-skip-recap"]',
    '[class*="skip-op" i]',
    '[class*="skip-intro" i]',
    '.ytp-ad-overlay-close-button',
    '[class*="close-ad" i]'
  ];
  window.__coredeckMediaGuardianTimer = setInterval(() => {
    if (document.hidden) return;
    for (const sel of skipSelectors) {
      try {
        const el = document.querySelector(sel);
        if (!el) continue;
        const r = el.getBoundingClientRect();
        const st = getComputedStyle(el);
        if (r.width >= 10 && r.height >= 10 && st.display !== 'none' && st.visibility !== 'hidden') {
          el.click();
          break;
        }
      } catch (_) {}
    }
  }, 1200);
  return { active: true };
}

async function injectMediaGuardianOnTab(tabId, url) {
  if (!tabId || !url) return;
  const lower = String(url).toLowerCase();
  if (!/(youtube\.com|miruro|idlix|netflix\.com|hianime|aniwatch|bilibili\.tv|bilibili\.com)/.test(lower)) return;
  const { mediaGuardianEnabled } = await chrome.storage.local.get(['mediaGuardianEnabled']);
  if (!mediaGuardianEnabled) return;
  try {
    await chrome.scripting.executeScript({
      target: { tabId },
      func: injectedToggleMediaGuardian,
      args: [true]
    });
  } catch (_) {}
}

async function injectMediaGuardianOnActiveTab() {
  try {
    const [tab] = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
    if (tab?.id && tab.url && /^https?:\/\//i.test(tab.url)) {
      await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: injectedToggleMediaGuardian,
        args: [true]
      });
    }
  } catch (_) {}
}

async function disableMediaGuardianOnActiveTab() {
  try {
    const [tab] = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
    if (tab?.id && tab.url && /^https?:\/\//i.test(tab.url)) {
      await chrome.scripting.executeScript({
        target: { tabId: tab.id },
        func: injectedToggleMediaGuardian,
        args: [false]
      });
    }
  } catch (_) {}
}

chrome.tabs.onUpdated.addListener((tabId, changeInfo, tab) => {
  if (changeInfo.status === 'complete' && tab?.url) {
    injectMediaGuardianOnTab(tabId, tab.url);
  }
});

// Keepalive alarm + 16s ping interval to prevent MV3 service worker sleep in Helium/Chromium
function ensureKeepAliveAlarm() {
  try {
    if (!chrome.alarms || typeof chrome.alarms.create !== 'function') return;
    chrome.alarms.get('coredeck_keepalive', (existing) => {
      if (chrome.runtime?.lastError) return;
      if (!existing) {
        try { chrome.alarms.create('coredeck_keepalive', { periodInMinutes: 0.5 }); } catch (_) {}
      }
    });
  } catch (_) {}
}

chrome.alarms.onAlarm.addListener((alarm) => {
  if (alarm.name === 'coredeck_keepalive') {
    startKeepAliveLoop();
    runKeepAliveCheck();
  }
});

chrome.runtime.onMessage.addListener((req, _sender, sendResponseCb) => {
  if (req?.type === 'get_status') {
    getConfig().then(async (cfg) => {
      const { mediaGuardianEnabled } = await chrome.storage.local.get(['mediaGuardianEnabled']);
      sendResponseCb({
        ...currentState,
        version: EXTENSION_VERSION,
        hasToken: !!cfg.token,
        wsUrl: cfg.wsUrl,
        mediaGuardianEnabled: !!mediaGuardianEnabled
      });
    });
    return true;
  }
  if (req?.type === 'set_media_guardian') {
    const enabled = !!req.enabled;
    chrome.storage.local.set({ mediaGuardianEnabled: enabled }).then(async () => {
      if (enabled) await injectMediaGuardianOnActiveTab();
      else await disableMediaGuardianOnActiveTab();
      sendResponseCb({ ok: true, enabled });
    });
    return true;
  }
  if (req?.type === 'reconnect') {
    if (ws) {
      const oldWs = ws;
      ws = null;
      try { oldWs.close(); } catch (_) {}
    }
    reconnectAttempts = 0;
    connectWs().then(() => sendResponseCb({ ok: true }));
    return true;
  }
});

chrome.runtime.onStartup.addListener(() => {
  ensureKeepAliveAlarm();
  startKeepAliveLoop();
  connectWs();
});
chrome.runtime.onInstalled.addListener(() => {
  ensureKeepAliveAlarm();
  startKeepAliveLoop();
  connectWs();
});
ensureKeepAliveAlarm();
startKeepAliveLoop();
connectWs();
