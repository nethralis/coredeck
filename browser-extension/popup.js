const tokenEl = document.getElementById('token');
const browserEl = document.getElementById('browserName');
const badgeEl = document.getElementById('badge');
const badgeTextEl = document.getElementById('badgeText');
const statusEl = document.getElementById('status');
const brandSubEl = document.getElementById('brandSub');
const saveBtn = document.getElementById('saveBtn');
const reconnectBtn = document.getElementById('reconnectBtn');
const toggleTokenBtn = document.getElementById('toggleTokenBtn');
const mediaGuardianToggle = document.getElementById('mediaGuardianToggle');

function setStatus(text, tone = '') {
  statusEl.textContent = text;
  statusEl.className = 'status-bar' + (tone ? ` ${tone}` : '');
}

function setConnectedState(connected, detail) {
  if (connected) {
    badgeEl.classList.add('online');
    badgeTextEl.textContent = 'Online';
    setStatus(detail || 'Connected to local Qove Agent.', 'ok');
  } else {
    badgeEl.classList.remove('online');
    badgeTextEl.textContent = 'Offline';
    setStatus(detail || 'Not connected to PC agent.', detail ? 'err' : '');
  }
}

async function refresh() {
  const saved = await chrome.storage.local.get(['token', 'browserName', 'mediaGuardianEnabled']);
  if (saved.token) tokenEl.value = saved.token;
  browserEl.value = saved.browserName || 'Helium';
  if (mediaGuardianToggle) mediaGuardianToggle.checked = !!saved.mediaGuardianEnabled;

  const manifestVer = chrome.runtime?.getManifest?.()?.version;
  if (brandSubEl && manifestVer) {
    brandSubEl.textContent = `127.0.0.1:51820 · v${manifestVer}`;
  }

  chrome.runtime.sendMessage({ type: 'get_status' }, (res) => {
    if (chrome.runtime.lastError || !res) {
      setConnectedState(false, 'Service worker not ready.');
      return;
    }
    if (brandSubEl && res.version) {
      brandSubEl.textContent = `127.0.0.1:51820 · v${res.version}`;
    }
    setConnectedState(Boolean(res.connected), res.connected ? '' : (res.lastError || 'Not connected.'));
  });
}

toggleTokenBtn.addEventListener('click', () => {
  const showing = tokenEl.type === 'text';
  tokenEl.type = showing ? 'password' : 'text';
  toggleTokenBtn.textContent = showing ? 'Show' : 'Hide';
});

saveBtn.addEventListener('click', async () => {
  const token = tokenEl.value.trim();
  const browserName = (browserEl.value || 'Helium').trim();
  if (!token) {
    setStatus('Token is required.', 'err');
    tokenEl.focus();
    return;
  }
  await chrome.storage.local.set({ token, browserName });
  setStatus('Connecting to 127.0.0.1:51820...');
  chrome.runtime.sendMessage({ type: 'reconnect' }, () => {
    if (chrome.runtime.lastError) {
      setStatus('Waiting for service worker...', '');
    }
    setTimeout(refresh, 650);
  });
});

reconnectBtn.addEventListener('click', () => {
  setStatus('Reconnecting...');
  chrome.runtime.sendMessage({ type: 'reconnect' }, () => {
    if (chrome.runtime.lastError) {
      setStatus('Waiting for service worker...', '');
    }
    setTimeout(refresh, 650);
  });
});

if (mediaGuardianToggle) {
  mediaGuardianToggle.addEventListener('change', () => {
    const enabled = !!mediaGuardianToggle.checked;
    chrome.runtime.sendMessage({ type: 'set_media_guardian', enabled }, () => {
      if (chrome.runtime.lastError) {
        setStatus('Failed to update Media Guardian. Try again.', 'err');
        return;
      }
      setStatus(enabled ? 'Media Guardian enabled (0-token auto-skip).' : 'Media Guardian disabled.', enabled ? 'ok' : '');
    });
  });
}

refresh();
