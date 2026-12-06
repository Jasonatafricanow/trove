/* Trove 采集 v4 —— 工具条图标弹层：
 * 总开关 + 批量/框选/区域截图/可见截图/滚屏全页长图/视频截帧/纯净 Markdown/书签/离线归档/色板入口
 * + 8770–8779 健康探活与版本兼容提示 + GET /api/tags 标签自动补全（复用 shared.js）+ 离线队列展示与手动补发。
 */
'use strict';

function q(id) { return document.getElementById(id); }
const SHARED = window.TroveShared;
const DISABLED_HOSTS_KEY = SHARED.DISABLED_HOSTS_KEY;
const tr = SHARED.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };

let busy = false;
let allTags = [];
let foldersLoaded = false;
let currentSiteHost = '';
let currentSiteCanvasDefault = false;
let lastQueuePending = 0;
let lastQueueFailed = 0;
let lastQueueRetryableFailed = false;

function applyI18n() {
  document.title = tr('extName', 'Trove Collector');
  const els = document.querySelectorAll('[data-i18n]');
  for (let i = 0; i < els.length; i++) {
    const key = els[i].getAttribute('data-i18n');
    if (key) els[i].textContent = tr(key, els[i].textContent);
  }
  const phs = document.querySelectorAll('[data-i18n-placeholder]');
  for (let i = 0; i < phs.length; i++) {
    const key = phs[i].getAttribute('data-i18n-placeholder');
    if (key) phs[i].setAttribute('placeholder', tr(key, phs[i].getAttribute('placeholder') || ''));
  }
  const tls = document.querySelectorAll('[data-i18n-title]');
  for (let i = 0; i < tls.length; i++) {
    const key = tls[i].getAttribute('data-i18n-title');
    if (key) tls[i].setAttribute('title', tr(key, tls[i].getAttribute('title') || ''));
  }
}

function paintSiteToggle(disabled) {
  const tog = q('siteDragTog');
  const hostEl = q('siteHost');
  if (!tog || !hostEl) return;
  tog.setAttribute('aria-checked', disabled ? 'true' : 'false');
  tog.title = disabled
    ? tr('siteDragDisabledTitle', 'Click to re-enable drag-to-collect on this site')
    : tr('siteDragEnabledTitle', 'Click to disable drag-to-collect on this site');
  const suffix = disabled
    ? tr('siteDragDisabledSuffix', ' (drag disabled)')
    : (currentSiteCanvasDefault ? tr('siteCanvasExemptSuffix', ' (auto-exempt canvas app)') : '');
  hostEl.textContent = currentSiteHost + suffix;
}

async function refreshSiteToggle() {
  const row = q('siteDragRow');
  if (!row) return;
  currentSiteHost = '';
  currentSiteCanvasDefault = false;
  try {
    const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
    const tab = tabs && tabs[0];
    if (tab && /^https?:/i.test(tab.url || '')) {
      const u = new URL(tab.url);
      currentSiteHost = (u.hostname || '').toLowerCase();
      currentSiteCanvasDefault = SHARED.isBuiltInCanvasUrl(tab.url);
    }
  } catch (e) {}
  if (!currentSiteHost) {
    row.className = 'site-row';
    return;
  }
  const st = await chrome.storage.local.get({ [DISABLED_HOSTS_KEY]: [] });
  const hosts = SHARED.normalizeDisabledHosts(st[DISABLED_HOSTS_KEY]);
  paintSiteToggle(hosts.indexOf(currentSiteHost) >= 0);
  row.className = 'site-row on';
}

function setTip(msg, ok) {
  const el = q('tip');
  el.textContent = msg || '';
  el.className = ok ? 'tip ok' : 'tip';
}

function paint(on) {
  const t = q('tog');
  t.setAttribute('aria-checked', on ? 'true' : 'false');
  t.title = on ? tr('toggleOnTitle', 'Click to disable collector') : tr('toggleOffTitle', 'Click to enable collector');
  const s = q('state');
  s.textContent = on ? tr('stateEnabled', 'On') : tr('stateDisabled', 'Off');
  s.className = 'state' + (on ? '' : ' off');
  ['batch', 'sel', 'capRegion', 'capVisible', 'capFullPage', 'capVideoFrame', 'readerMarkdown', 'bookmark', 'archivePage', 'extractPalette'].forEach(function (id) {
    const btn = q(id);
    if (btn) btn.disabled = !on;
  });
}

function paintEngineBadge(engine, ver) {
  const b = q('engineBadge');
  if (engine === 'trove-native') {
    b.textContent = 'Trove Native' + (ver ? (' v' + ver) : '');
    b.className = 'badge native';
  } else if (engine === 'legacy') {
    b.textContent = 'Legacy';
    b.className = 'badge legacy';
  } else {
    b.textContent = '';
    b.className = 'badge';
  }
}

function paintCompat(compat) {
  const el = q('compat');
  if (compat && compat.message) {
    el.textContent = compat.message;
    el.className = 'compat on';
  } else {
    el.textContent = '';
    el.className = 'compat';
  }
}

async function refreshQueue() {
  let r = null;
  try { r = await chrome.runtime.sendMessage({ type: 'getQueue' }); } catch (e) { r = null; }
  const bar = q('queueBar');
  const sub = q('queueSub');
  const flushBtn = q('flushQueue');
  const count = (r && r.count) || 0;
  const failedCount = (r && r.failedCount) || 0;
  const failedItems = (r && Array.isArray(r.failedItems)) ? r.failedItems : [];
  const warning = (r && r.warning) || '';

  lastQueuePending = count;
  lastQueueFailed = failedCount;
  lastQueueRetryableFailed = failedItems.some(function (it) { return it && it.retryable; });

  if (count > 0 || failedCount > 0 || warning) {
    const parts = [];
    if (count > 0) parts.push(tr('queuePendingCount', '$1 pending', [count]));
    if (failedCount > 0) parts.push(tr('queueFailedCount', '$1 failed', [failedCount]));
    if (!parts.length && warning) parts.push(tr('queueSpaceNotice', 'Queue space notice'));
    q('queueTxt').textContent = tr('queueLabel', 'Offline queue: $1', [parts.join(' · ')]);

    if (flushBtn) {
      if (count > 0) {
        flushBtn.style.display = '';
        flushBtn.textContent = tr('queueFlush', 'Retry Now');
      } else if (lastQueueRetryableFailed) {
        flushBtn.style.display = '';
        flushBtn.textContent = tr('queueRetryFailed', 'Retry Failed');
      } else {
        flushBtn.style.display = 'none';
      }
    }

    const detailLines = [];
    if (failedItems.length) {
      const latest = failedItems[failedItems.length - 1];
      const label = latest.title ? ('"' + latest.title.slice(0, 20) + '" ') : '';
      detailLines.push(tr('queueLatestFailure', 'Latest error: $1$2', [label, latest.error || ('HTTP ' + latest.status)]));
    }
    if (warning) detailLines.push(warning);
    if (sub) {
      sub.textContent = detailLines.join(' · ');
      sub.className = detailLines.length ? 'queue-sub on' : 'queue-sub';
    }
    bar.className = 'queue on' + ((failedCount > 0 || warning) ? ' has-err' : '');
  } else {
    if (sub) { sub.textContent = ''; sub.className = 'queue-sub'; }
    bar.className = 'queue';
  }
}

async function loadTags() {
  let r = null;
  try { r = await chrome.runtime.sendMessage({ type: 'tags' }); } catch (e) { r = null; }
  if (r && r.ok && Array.isArray(r.tags)) {
    allTags = r.tags;
  }
}

function resetFolderSelect() {
  const sel = q('targetFolder');
  if (!sel) return;
  sel.textContent = '';
  const o0 = document.createElement('option');
  o0.value = '';
  o0.textContent = tr('folderUncategorized', 'Uncategorized (Root)');
  sel.appendChild(o0);
}

async function loadFolders(savedFolderId) {
  const sel = q('targetFolder');
  if (!sel) return;
  resetFolderSelect();
  let r = null;
  try { r = await chrome.runtime.sendMessage({ type: 'folders' }); } catch (e) { r = null; }
  const flat = (r && r.ok && Array.isArray(r.flat)) ? r.flat : [];
  for (let i = 0; i < flat.length; i++) {
    const o = document.createElement('option');
    o.value = flat[i].id;
    o.textContent = new Array(Math.min(flat[i].depth || 0, 4) + 1).join('\u3000') + flat[i].name;
    sel.appendChild(o);
  }
  foldersLoaded = !!(r && r.ok);
  const want = savedFolderId ? String(savedFolderId) : '';
  const hasVal = !!want && Array.from(sel.options).some(function (op) { return op.value === want; });
  sel.value = hasVal ? want : '';
}

async function refresh() {
  const c = await chrome.storage.local.get({ enabled: true, host: '127.0.0.1', port: 8770, token: '', tags: '', folderId: null });
  paint(c.enabled !== false);
  q('portInput').value = String(c.port || 8770);
  q('tokenInput').value = String(c.token || '');
  q('quickTags').value = String(c.tags || '');
  q('addr').textContent = c.host + ':' + c.port;
  q('connText').textContent = tr('connDetecting', 'Detecting local Trove (8770–8779)\u2026');
  q('conn').className = 'conn';
  paintEngineBadge(null);
  paintCompat(null);
  foldersLoaded = false;
  resetFolderSelect();

  let r = null;
  try { r = await chrome.runtime.sendMessage({ type: 'probe' }); } catch (e) { r = null; }

  const showHost = (r && r.host) || c.host;
  const showPort = (r && r.port) || c.port;
  q('addr').textContent = showHost + ':' + showPort;
  paintCompat(r && r.compat);

  if (r && r.alive) {
    const n = (r.library && r.library.name) || '';
    q('connText').textContent = tr('connConnected', 'Connected') + (n ? ': ' + n : '');
    q('conn').className = 'conn';
    paintEngineBadge(r.engine, r.version);
    if (c.enabled !== false) setTip('');
    loadTags().catch(function () {});
    loadFolders(c.folderId).catch(function () {});
  } else if (r && r.authRequired) {
    q('connText').textContent = tr('connAuthRequired', 'Pairing Token Required (X-Trove-Token)');
    q('conn').className = 'conn warn';
    paintEngineBadge(r.engine || 'trove-native', r.version);
    q('cfgBox').open = true;
    setTip(tr('tipTokenHint', 'Enter the local pairing token from Trove Settings \u2192 Capture & Watch below'));
  } else {
    q('connText').textContent = tr('connNotRunning', 'Local Trove not running (scanned 8770–8779)');
    q('conn').className = 'conn bad';
    paintEngineBadge(null);
  }
  if (c.enabled === false) setTip(tr('tipTurnOnFirst', 'Collector is off: toggle the switch above to enable'));
  await refreshSiteToggle();
  await refreshQueue();
}

async function send(action, closeOnOk) {
  if (busy) return;
  busy = true;
  setTip('');
  const c = await chrome.storage.local.get({ enabled: true });
  if (c.enabled === false) { setTip(tr('tipTurnOnFirst', 'Collector is off: toggle the switch above to enable')); busy = false; return; }
  const toSave = { tags: q('quickTags').value || '' };
  if (foldersLoaded && q('targetFolder')) {
    toSave.folderId = q('targetFolder').value || null;
  }
  await chrome.storage.local.set(toSave);
  let r = null;
  try { r = await chrome.runtime.sendMessage({ type: action }); } catch (e) { r = null; }
  busy = false;
  await refreshQueue();
  if (r && r.ok) {
    if (closeOnOk) { window.close(); return; }
    setTip(tr('tipCollectedOk', 'Saved to Trove'), true);
    setTimeout(function () { window.close(); }, 650);
    return;
  }
  if (r && r.queued) {
    setTip(r.error || tr('tipQueuedOffline', 'Trove is not running — added to offline queue'), true);
    return;
  }
  setTip((r && r.error) || tr('errPageRestricted', 'Unavailable on this page (chrome:// or Web Store)'));
}

[
  ['batch', 'startBatch', true],
  ['sel', 'startSelect', true],
  ['capRegion', 'startCaptureRegion', true],
  ['capVisible', 'captureVisible', false],
  ['capFullPage', 'startCaptureFullPage', true],
  ['capVideoFrame', 'startCaptureVideoFrame', false],
  ['readerMarkdown', 'startReaderMarkdown', false],
  ['bookmark', 'collectBookmark', false],
  ['archivePage', 'startWebArchive', false],
  ['extractPalette', 'startExtractPalette', false]
].forEach(function (spec) {
  const btn = q(spec[0]);
  if (btn) btn.addEventListener('click', function () { send(spec[1], spec[2]); });
});

SHARED.attachTagAutocomplete(q('quickTags'), {
  menuEl: q('tagAc'),
  menuClass: 'tag-ac',
  openClass: 'on',
  itemClass: 'tag-ac-it',
  maxScan: 20,
  maxShow: 7,
  dispatchChange: false,
  getTags: function () { return allTags; },
  onInput: function (val) { chrome.storage.local.set({ tags: val }); },
  onSelect: function (nextVal) { chrome.storage.local.set({ tags: nextVal }); }
});

q('flushQueue').addEventListener('click', async function () {
  if (busy) return;
  busy = true;
  const retryFailed = (lastQueuePending === 0 && lastQueueFailed > 0);
  setTip(retryFailed ? tr('queueRetryingFailed', 'Retrying failed items\u2026') : tr('queueFlushing', 'Sending offline queue\u2026'), true);
  let r = null;
  try { r = await chrome.runtime.sendMessage({ type: 'flushQueue', retryFailed: retryFailed }); } catch (e) { r = null; }
  busy = false;
  await refreshQueue();
  if (r && r.busy) {
    setTip(tr('queueBusy', 'Offline queue is already syncing\u2026'), true);
  } else if (r && r.ok) {
    const parts = [];
    if (r.sent || (!r.failed && !r.remaining)) parts.push(tr('queueSentCount', 'Sent $1', [r.sent || 0]));
    if (r.remaining) parts.push(tr('queueRemainingCount', '$1 remaining', [r.remaining]));
    if (r.failed) {
      const first = (r.failedItems && r.failedItems[0]) || null;
      const firstDesc = first
        ? ((first.title ? ('"' + first.title.slice(0, 16) + '" ') : '') + (first.error || ('HTTP ' + first.status)))
        : '';
      parts.push(tr('queueFlushFailedCount', '$1 failed$2', [r.failed, firstDesc ? (' (' + firstDesc + ')') : '']));
    }
    setTip(parts.join(', '), !r.failed);
  } else {
    setTip((r && r.error) || tr('queueFlushError', 'Sync failed — check that local Trove is open'));
  }
});

q('clearQueue').addEventListener('click', async function () {
  await chrome.runtime.sendMessage({ type: 'clearQueue' });
  await refreshQueue();
  setTip(tr('queueCleared', 'Cleared offline queue and failure log'), true);
});

q('siteDragTog').addEventListener('click', async function () {
  if (!currentSiteHost || busy) return;
  busy = true;
  try {
    const st = await chrome.storage.local.get({ [DISABLED_HOSTS_KEY]: [] });
    const hosts = SHARED.normalizeDisabledHosts(st[DISABLED_HOSTS_KEY]);
    const idx = hosts.indexOf(currentSiteHost);
    let nextDisabled;
    if (idx >= 0) {
      hosts.splice(idx, 1);
      nextDisabled = false;
    } else {
      hosts.push(currentSiteHost);
      hosts.sort();
      nextDisabled = true;
    }
    await chrome.storage.local.set({ [DISABLED_HOSTS_KEY]: hosts });
    paintSiteToggle(nextDisabled);
    setTip(nextDisabled
      ? tr('siteDragDisabledToast', 'Disabled drag-to-collect on $1', [currentSiteHost])
      : tr('siteDragEnabledToast', 'Re-enabled drag-to-collect on $1', [currentSiteHost]), true);
  } finally {
    busy = false;
  }
});

q('tog').addEventListener('click', async function () {
  if (busy) return;
  busy = true;
  try {
    const c = await chrome.storage.local.get({ enabled: true });
    const on = c.enabled !== false;
    await chrome.storage.local.set({ enabled: !on });
    paint(!on);
    setTip(!on ? '' : tr('tipTurnOnFirst', 'Collector is off: toggle the switch above to enable'));
  } finally { busy = false; }
});

q('saveCfg').addEventListener('click', async function () {
  const rawPort = parseInt(q('portInput').value, 10);
  if (!(rawPort >= 1 && rawPort <= 65535)) {
    setTip(tr('tipPortRange', 'Port must be between 1 and 65535'));
    return;
  }
  const token = String(q('tokenInput').value || '').trim();
  await chrome.storage.local.set({ port: rawPort, token: token });
  setTip('');
  await refresh();
});

q('resetCfg').addEventListener('click', async function () {
  await chrome.storage.local.set({ host: '127.0.0.1', port: 8770, token: '' });
  setTip('');
  await refresh();
});

if (q('targetFolder')) {
  q('targetFolder').addEventListener('change', function () {
    chrome.storage.local.set({ folderId: this.value || null });
  });
}

applyI18n();
refresh();
