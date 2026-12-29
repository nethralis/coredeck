const tokenEl = document.getElementById('token');
const browserEl = document.getElementById('browserName');
const badgeEl = document.getElementById('badge');
const badgeTextEl = document.getElementById('badgeText');
const statusEl = document.getElementById('status');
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
    setStatus(detail || 'Terhubung ke CoreDeck Agent lokal.', 'ok');
  } else {
    badgeEl.classList.remove('online');
    badgeTextEl.textContent = 'Offline';
    setStatus(detail || 'Belum terhubung ke Agent PC.', detail ? 'err' : '');
  }
}

async function refresh() {
  const saved = await chrome.storage.local.get(['token', 'browserName', 'mediaGuardianEnabled']);
  if (saved.token) tokenEl.value = saved.token;
  browserEl.value = saved.browserName || 'Helium';
  if (mediaGuardianToggle) mediaGuardianToggle.checked = !!saved.mediaGuardianEnabled;

  chrome.runtime.sendMessage({ type: 'get_status' }, (res) => {
    if (chrome.runtime.lastError || !res) {
      setConnectedState(false, 'Service worker belum siap.');
      return;
    }
    setConnectedState(Boolean(res.connected), res.connected ? '' : (res.lastError || 'Belum terhubung.'));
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
    setStatus('Token wajib diisi dulu.', 'err');
    tokenEl.focus();
    return;
  }
  await chrome.storage.local.set({ token, browserName });
  setStatus('Menghubungkan ke 127.0.0.1:51820...');
  chrome.runtime.sendMessage({ type: 'reconnect' }, () => {
    setTimeout(refresh, 650);
  });
});

reconnectBtn.addEventListener('click', () => {
  setStatus('Menyambung ulang...');
  chrome.runtime.sendMessage({ type: 'reconnect' }, () => {
    setTimeout(refresh, 650);
  });
});

if (mediaGuardianToggle) {
  mediaGuardianToggle.addEventListener('change', () => {
    const enabled = !!mediaGuardianToggle.checked;
    chrome.runtime.sendMessage({ type: 'set_media_guardian', enabled }, () => {
      setStatus(enabled ? 'Media Guardian aktif (0-token auto skip).' : 'Media Guardian dimatikan.', enabled ? 'ok' : '');
    });
  });
}

refresh();
