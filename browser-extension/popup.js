const tokenEl = document.getElementById('token');
const browserEl = document.getElementById('browserName');
const badgeEl = document.getElementById('badge');
const statusEl = document.getElementById('status');
const saveBtn = document.getElementById('saveBtn');

async function refresh() {
  const saved = await chrome.storage.local.get(['token', 'browserName']);
  if (saved.token) tokenEl.value = saved.token;
  browserEl.value = saved.browserName || 'Helium';

  chrome.runtime.sendMessage({ type: 'get_status' }, (res) => {
    if (!res) return;
    if (res.connected) {
      badgeEl.textContent = 'Connected';
      badgeEl.classList.add('online');
      statusEl.textContent = 'Terhubung ke CoreDeck Agent (127.0.0.1:51820).';
    } else {
      badgeEl.textContent = 'Offline';
      badgeEl.classList.remove('online');
      statusEl.textContent = res.lastError || 'Belum terhubung.';
    }
  });
}

saveBtn.addEventListener('click', async () => {
  const token = tokenEl.value.trim();
  const browserName = (browserEl.value || 'Helium').trim();
  if (!token) {
    statusEl.textContent = 'Token wajib diisi.';
    return;
  }
  await chrome.storage.local.set({ token, browserName });
  statusEl.textContent = 'Menghubungkan...';
  chrome.runtime.sendMessage({ type: 'reconnect' }, () => {
    setTimeout(refresh, 700);
  });
});

refresh();
