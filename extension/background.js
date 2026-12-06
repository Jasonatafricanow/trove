/* Trove 采集 v4 —— background service worker（MV3）
 * 职责：
 *   1) 自动发现本机 Trove（端口 8770..=8779 全范围探测，与 trove-ingest 完全对齐；
 *      优先 Trove Native，兼容 Legacy Python / trove-server，并输出服务端版本兼容提示）。
 *   2) 透传可选本地配对码 X-Trove-Token，清晰区分 authRequired 与 not_running。
 *   3) 代理全套采集接口：/api/folders、/api/tags、/api/collect、/api/collect/check、/api/collect/upload、/api/collect/asset。
 *   4) 区域截图、可见区域截图、滚屏全页长截图节流采样、MSE 视频当前帧与时间戳书签、Reader Clean Markdown、离线网页归档与色板采集，优雅降级兼容旧端。
 *   5) 统一有界存储队列（BoundedStorageQueue）管理 chrome.storage.local 离线重试与失败记录。
 *   6) 键盘快捷键（commands，保留 4 快捷键上限）、右键菜单与工具条徽标。
 */
'use strict';

const DEFAULT_CFG = { host: '127.0.0.1', port: 8770, token: '' };
const PORT_MIN = 8770;
const PORT_MAX = 8779;
const MAX_UPLOAD_BYTES = 16 * 1024 * 1024;
const MAX_FETCH_IMAGE_BYTES = 15 * 1024 * 1024;
const MAX_FETCH_FONT_BYTES = 350 * 1024;
const MAX_PREVIEW_BYTES = 4 * 1024 * 1024;
const RETINA_PNG_FALLBACK_B64_CHARS = Math.floor(2.4 * 1024 * 1024);
const QUEUE_STORAGE_KEY = 'offlineQueue';
const QUEUE_FAILED_STORAGE_KEY = 'offlineQueueFailed';
const QUEUE_WARNING_STORAGE_KEY = 'offlineQueueWarning';
const QUEUE_ALARM_NAME = 'trove-queue-retry';
const MAX_QUEUE_ITEMS = 50;
const MAX_QUEUE_STORAGE_BYTES = 4 * 1024 * 1024;
const MAX_FAILED_QUEUE_ITEMS = 20;
const MAX_FAILED_QUEUE_BYTES = 1536 * 1024;
const TAG_CACHE_TTL_MS = 30000;
const INTERNAL_PAGE_RE = /^(chrome|edge|arc|about|chrome-extension):/i;

let activePort = null;
let lastProbeInfo = null;
let tagsCache = { key: '', ts: 0, tags: [] };
let flushingQueue = false;
let lastCaptureTabTs = 0;

function bgT(key, fallback, subs) {
  try {
    if (typeof chrome !== 'undefined' && chrome.i18n && typeof chrome.i18n.getMessage === 'function') {
      const arg = (subs !== undefined && subs !== null)
        ? (Array.isArray(subs) ? subs.map(String) : [String(subs)])
        : undefined;
      const m = arg !== undefined ? chrome.i18n.getMessage(key, arg) : chrome.i18n.getMessage(key);
      if (m) return m;
    }
  } catch (e) {}
  let out = fallback !== undefined ? String(fallback) : String(key || '');
  if (subs !== undefined && subs !== null) {
    const arr = Array.isArray(subs) ? subs : [subs];
    for (let i = 0; i < arr.length; i++) {
      out = out.replace('$' + (i + 1), String(arr[i]));
    }
  }
  return out;
}

function extVersion() {
  try {
    return (chrome.runtime.getManifest && chrome.runtime.getManifest().version) || '0.9.5';
  } catch (e) {
    return '0.9.5';
  }
}

function parseSemver(v) {
  const m = /(\d+)\.(\d+)(?:\.(\d+))?/.exec(String(v || ''));
  if (!m) return null;
  return [parseInt(m[1], 10) || 0, parseInt(m[2], 10) || 0, parseInt(m[3], 10) || 0];
}

function compareSemver(a, b) {
  const pa = parseSemver(a);
  const pb = parseSemver(b);
  if (!pa || !pb) return 0;
  for (let i = 0; i < 3; i++) {
    if (pa[i] !== pb[i]) return pa[i] > pb[i] ? 1 : -1;
  }
  return 0;
}

function hasCap(caps, names) {
  if (!caps) return null;
  if (Array.isArray(caps)) {
    for (let i = 0; i < names.length; i++) {
      if (caps.indexOf(names[i]) >= 0) return true;
    }
    return false;
  }
  if (typeof caps === 'object') {
    for (let i = 0; i < names.length; i++) {
      if (typeof caps[names[i]] === 'boolean') return caps[names[i]];
    }
  }
  return null;
}

function evaluateCompat(engine, serverVer, caps) {
  const ev = extVersion();
  const sv = String(serverVer || '').trim();
  const capUpload = hasCap(caps, ['collect_upload', 'upload', 'collectUpload']);
  const capCheck = hasCap(caps, ['collect_check', 'check', 'collectCheck']);
  const capTags = hasCap(caps, ['tags']);
  const capAsset = hasCap(caps, ['collect_asset', 'collectAsset', 'virtual_asset']);
  const hasV08 = engine === 'trove-native' && (
    capUpload === true || capCheck === true || (sv && compareSemver(sv, '0.8.0') >= 0)
  );
  const supportsUpload = capUpload !== null ? capUpload : hasV08;
  const supportsCheck = capCheck !== null ? capCheck : hasV08;
  const supportsTags = capTags !== null ? capTags : (hasV08 || engine === 'legacy');
  const supportsAsset = capAsset !== null ? capAsset : (engine === 'trove-native' && sv && compareSemver(sv, '0.8.5') >= 0);

  const base = {
    level: 'ok',
    extVersion: ev,
    serverVersion: sv,
    supportsUpload: supportsUpload,
    supportsCheck: supportsCheck,
    supportsTags: supportsTags,
    supportsAsset: !!supportsAsset,
    message: ''
  };
  if (engine === 'legacy') {
    return Object.assign(base, {
      level: 'info',
      serverVersion: sv || 'legacy',
      supportsUpload: false,
      supportsCheck: false,
      supportsTags: true,
      supportsAsset: false,
      message: bgT('compatLegacy', 'Legacy server: standard URL capture & tag autocomplete work; direct upload & duplicate check require Trove Native v0.8.0+')
    });
  }
  if (!sv) return base;
  if (compareSemver(sv, '0.8.0') < 0 && !supportsUpload) {
    return Object.assign(base, {
      level: 'info',
      supportsUpload: false,
      supportsCheck: false,
      supportsTags: false,
      supportsAsset: false,
      message: bgT('compatOldServer', 'Server v$1: standard URL capture works; upgrade to Trove v0.8.0+ for direct upload, duplicate check, and tag autocomplete', [sv])
    });
  }
  if (compareSemver(sv, ev) > 0 && parseSemver(sv)[0] > parseSemver(ev)[0]) {
    return Object.assign(base, {
      level: 'warn',
      message: bgT('compatNewerServer', 'Server (v$1) is newer than extension (v$2); update the extension for all features', [sv, ev])
    });
  }
  return base;
}

function cfg() {
  return chrome.storage.local.get(DEFAULT_CFG).then(function (c) {
    const host = String((c && c.host) || '127.0.0.1').trim() || '127.0.0.1';
    const p = parseInt(c && c.port, 10);
    const port = (p >= 1 && p <= 65535) ? p : PORT_MIN;
    const token = String((c && c.token) || '').trim();
    return { host: host, port: port, token: token };
  });
}

function candidatePorts(primaryPort) {
  const out = [];
  function push(p) {
    p = parseInt(p, 10);
    if (p >= 1 && p <= 65535 && out.indexOf(p) === -1) out.push(p);
  }
  push(primaryPort);
  for (let p = PORT_MIN; p <= PORT_MAX; p++) push(p);
  return out;
}

async function fetchJson(host, port, path, opts, token) {
  opts = opts || {};
  const ac = new AbortController();
  const timer = setTimeout(function () { ac.abort(); }, opts.timeout || 120000);
  try {
    const headers = {};
    let body;
    if (opts.rawBody != null) {
      if (opts.contentType) headers['Content-Type'] = opts.contentType;
      body = opts.rawBody;
    } else if (opts.body !== undefined) {
      headers['Content-Type'] = 'application/json; charset=utf-8';
      body = JSON.stringify(opts.body);
    }
    if (opts.extraHeaders) Object.assign(headers, opts.extraHeaders);
    if (token) headers['X-Trove-Token'] = token;
    const res = await fetch('http://' + host + ':' + port + path, {
      method: opts.method || 'GET',
      headers: Object.keys(headers).length ? headers : undefined,
      body: body,
      signal: ac.signal,
      cache: 'no-store'
    });
    const text = await res.text();
    let data = null;
    try { data = JSON.parse(text); } catch (e) { data = { raw: text }; }
    return { ok: res.ok, status: res.status, data: data };
  } catch (e) {
    return { ok: false, status: 0, error: String((e && e.message) || e) };
  } finally {
    clearTimeout(timer);
  }
}

function makeAuthProbeResult(host, port, version, compat) {
  const res = {
    alive: false,
    authRequired: true,
    reason: 'auth_required',
    engine: 'trove-native',
    host: host,
    port: port,
    compat: compat || evaluateCompat('trove-native', version || '', null),
    error: bgT('connAuthRequired', 'Pairing Token Required (X-Trove-Token)')
  };
  if (version !== undefined) res.version = version;
  return res;
}

function makeOfflineProbeResult(host, port, error) {
  return {
    alive: false,
    authRequired: false,
    reason: 'not_running',
    engine: null,
    host: host,
    port: port,
    error: error || bgT('errTroveNotRunning', 'Trove is not running')
  };
}

async function probeSinglePort(host, port, token) {
  // 1) Prefer Trove Native lightweight /api/health endpoint
  const h = await fetchJson(host, port, '/api/health', { timeout: 1800 }, token);
  if (h.ok && h.data && h.data.status === 'success' && h.data.data && h.data.data.engine === 'trove-native') {
    const d = h.data.data;
    const compat = evaluateCompat('trove-native', d.version || '', d.capabilities);
    if (d.tokenRequired && !d.authenticated) {
      return makeAuthProbeResult(host, port, d.version || '', compat);
    }
    return {
      alive: true,
      authRequired: false,
      reason: 'ok',
      engine: 'trove-native',
      host: host,
      port: port,
      version: d.version || '',
      compat: compat,
      library: d.library || { name: d.libraryName || '' }
    };
  }
  if (h.status === 401) return makeAuthProbeResult(host, port);
  if (h.status === 0) return makeOfflineProbeResult(host, port, h.error);

  // 2) Fallback: Legacy Python server.py / trove-server via /api/library
  const r = await fetchJson(host, port, '/api/library', { timeout: 2500 }, token);
  if (r.status === 401) return makeAuthProbeResult(host, port);
  if (r.ok && r.data && r.data.status === 'success') {
    const lib = r.data.data || {};
    const eng = lib.engine === 'trove-native' ? 'trove-native' : 'legacy';
    const ver = lib.version || '';
    return {
      alive: true,
      authRequired: false,
      reason: 'ok',
      engine: eng,
      host: host,
      port: port,
      version: ver,
      compat: evaluateCompat(eng, ver, lib.capabilities),
      library: lib
    };
  }
  return makeOfflineProbeResult(host, port, r.error || ('HTTP ' + r.status));
}

async function probe(opts) {
  opts = opts || {};
  const c = await cfg();
  const ports = candidatePorts(c.port);
  const results = await Promise.all(ports.map(function (p) {
    return probeSinglePort(c.host, p, c.token);
  }));

  const picked =
    results.find(function (x) { return x.alive && x.engine === 'trove-native'; }) ||
    results.find(function (x) { return x.authRequired; }) ||
    results.find(function (x) { return x.alive; }) ||
    null;

  if (picked) {
    activePort = picked.port;
    lastProbeInfo = picked;
    if (picked.alive && !opts.skipQueueFlush) {
      flushOfflineQueue({ alreadyProbed: true }).catch(function () {});
    }
    return picked;
  }

  activePort = null;
  lastProbeInfo = null;
  return Object.assign(
    makeOfflineProbeResult(c.host, c.port, (results[0] && results[0].error) || bgT('errTroveNotRunningScanned', 'Trove is not running (scanned 8770–8779)')),
    { scannedPorts: ports, compat: evaluateCompat(null, '', null) }
  );
}

async function api(path, opts) {
  const c = await cfg();
  let port = activePort || c.port;
  let r = await fetchJson(c.host, port, path, opts, c.token);
  if (!r.ok && r.status === 0) {
    const p = await probe({ skipQueueFlush: true });
    if (p && p.alive && p.port && p.port !== port) {
      port = p.port;
      r = await fetchJson(c.host, port, path, opts, c.token);
    } else if (p && p.authRequired) {
      return {
        ok: false,
        status: 401,
        authRequired: true,
        error: bgT('errTokenNeedValid', 'A valid X-Trove-Token is required (configure it in the extension popup)')
      };
    }
  }
  if (r.status === 401) {
    r.authRequired = true;
    r.error = bgT('errTokenInvalid', 'Invalid or missing pairing token (enter X-Trove-Token in the extension popup)');
  }
  return r;
}

// ---------------- 有界离线重试队列（BoundedStorageQueue） ----------------
function estimateJsonBytes(obj) {
  try { return JSON.stringify(obj).length; } catch (e) { return 0; }
}

class BoundedStorageQueue {
  constructor(opts) {
    this.key = opts.key;
    this.maxItems = opts.maxItems;
    this.maxBytes = opts.maxBytes;
    this.keepTail = !!opts.keepTail;
    this.trimPayloadFirst = !!opts.trimPayloadFirst;
    this.onSave = opts.onSave || null;
  }

  async load() {
    const st = await chrome.storage.local.get({ [this.key]: [] });
    return Array.isArray(st[this.key]) ? st[this.key] : [];
  }

  async save(list) {
    const arr = Array.isArray(list)
      ? (this.keepTail ? list.slice(-this.maxItems) : list.slice(0, this.maxItems))
      : [];
    if (this.trimPayloadFirst) {
      let bytes = estimateJsonBytes(arr);
      while (bytes > this.maxBytes && arr.length > 0) {
        let trimmed = false;
        for (let i = 0; i < arr.length; i++) {
          if (arr[i] && arr[i].payload && (arr[i].payload.dataBase64 || arr[i].payload.previewDataBase64)) {
            arr[i] = Object.assign({}, arr[i], { payload: null, payloadDropped: true });
            trimmed = true;
            break;
          }
        }
        if (!trimmed) arr.shift();
        bytes = estimateJsonBytes(arr);
      }
    }
    await chrome.storage.local.set({ [this.key]: arr });
    if (this.onSave) await this.onSave(arr);
    return arr;
  }

  async enqueue(entry, tooLargeReason) {
    const q = await this.load();
    const newSize = estimateJsonBytes(entry);
    if (newSize > this.maxBytes) {
      return { queued: false, reason: tooLargeReason, length: q.length, evicted: 0 };
    }
    let evicted = 0;
    const evictedTitles = [];
    let curBytes = estimateJsonBytes(q);
    while ((q.length >= this.maxItems || curBytes + newSize > this.maxBytes) && q.length > 0) {
      const dropped = q.shift();
      curBytes -= estimateJsonBytes(dropped);
      evicted++;
      if (dropped && dropped.title) evictedTitles.push(dropped.title);
    }
    q.push(entry);
    await this.save(q);
    return { queued: true, length: q.length, id: entry.id, evicted: evicted, evictedTitles: evictedTitles };
  }
}

async function syncQueueAlarm(count) {
  try {
    if (!chrome.alarms) return;
    if (count > 0) {
      const existing = await chrome.alarms.get(QUEUE_ALARM_NAME);
      if (!existing) chrome.alarms.create(QUEUE_ALARM_NAME, { periodInMinutes: 1 });
    } else {
      await chrome.alarms.clear(QUEUE_ALARM_NAME);
    }
  } catch (e) {}
}

const pendingQueue = new BoundedStorageQueue({
  key: QUEUE_STORAGE_KEY,
  maxItems: MAX_QUEUE_ITEMS,
  maxBytes: MAX_QUEUE_STORAGE_BYTES,
  keepTail: false,
  onSave: async function (list) {
    await syncQueueAlarm(list.length);
    await paintBadge();
  }
});

const failedQueue = new BoundedStorageQueue({
  key: QUEUE_FAILED_STORAGE_KEY,
  maxItems: MAX_FAILED_QUEUE_ITEMS,
  maxBytes: MAX_FAILED_QUEUE_BYTES,
  keepTail: true,
  trimPayloadFirst: true,
  onSave: async function () {
    await paintBadge();
  }
});

async function loadQueueWarning() {
  const st = await chrome.storage.local.get({ [QUEUE_WARNING_STORAGE_KEY]: '' });
  return String(st[QUEUE_WARNING_STORAGE_KEY] || '');
}

async function setQueueWarning(msg) {
  await chrome.storage.local.set({ [QUEUE_WARNING_STORAGE_KEY]: String(msg || '') });
}

async function enqueueOffline(kind, payload, title) {
  const defaultTitle = kind === 'upload'
    ? bgT('queueDefaultUploadTitle', 'Local image/archive')
    : (kind === 'asset' ? bgT('queueDefaultAssetTitle', 'Web asset') : bgT('queueDefaultWebTitle', 'Web capture'));
  const entry = {
    id: Date.now().toString(36) + '-' + Math.random().toString(36).slice(2, 8),
    kind: kind,
    title: String(title || '').slice(0, 80) || defaultTitle,
    payload: payload,
    createdAt: Date.now(),
    attempts: 0,
    lastError: ''
  };
  const enq = await pendingQueue.enqueue(entry, bgT('queueTooLarge', 'File is too large for the offline queue (launch Trove and try again)'));
  if (enq.queued && enq.evicted > 0) {
    const sample = enq.evictedTitles.slice(0, 2).map(function (t) { return '"' + t.slice(0, 16) + '"'; }).join(', ');
    const incl = sample ? bgT('queueEvictedIncluding', ' (including $1)', [sample]) : '';
    await setQueueWarning(bgT('queueEvictedWarning', 'Offline queue full — evicted $1 oldest item(s)$2', [enq.evicted, incl]));
  }
  return enq;
}

function formatQueuedNotice(enq) {
  if (enq && enq.evicted > 0) {
    return bgT('queueAddedWithEviction', 'Local Trove is not running — queued offline (queue full, evicted $1 oldest; $2 pending)', [enq.evicted, enq.length]);
  }
  return bgT('queueAddedNotice', 'Local Trove is not running — queued offline ($1 pending)', [(enq && enq.length) || 1]);
}

async function flushOfflineQueue(opts) {
  opts = opts || {};
  if (flushingQueue) return { ok: true, busy: true };
  let q = await pendingQueue.load();
  let prevFailed = await failedQueue.load();
  if (!q.length && opts.retryFailed && prevFailed.length) {
    const retryable = [];
    const stillFailed = [];
    for (let i = 0; i < prevFailed.length; i++) {
      if (prevFailed[i] && prevFailed[i].payload) retryable.push(prevFailed[i]);
      else stillFailed.push(prevFailed[i]);
    }
    if (retryable.length) {
      q = retryable;
      prevFailed = stillFailed;
    }
  }
  if (!q.length) {
    return { ok: true, sent: 0, remaining: 0, failed: 0, failedItems: [], totalFailed: prevFailed.length };
  }

  flushingQueue = true;
  let sent = 0;
  let failed = 0;
  const newlyFailed = [];
  try {
    if (!opts.alreadyProbed) {
      const p = await probe({ skipQueueFlush: true });
      if (!p || !p.alive) {
        return {
          ok: false,
          sent: 0,
          remaining: q.length,
          failed: 0,
          totalFailed: prevFailed.length,
          error: (p && p.error) || bgT('errTroveNotRunning', 'Trove is not running')
        };
      }
    }
    const remaining = [];
    for (let i = 0; i < q.length; i++) {
      const item = q[i];
      const r = item.kind === 'upload'
        ? await performUpload(item.payload, { skipQueue: true })
        : (item.kind === 'asset'
            ? await performCollectAsset(item.payload, { skipQueue: true })
            : await performCollect(item.payload, { skipQueue: true }));
      if (r && r.ok) {
        sent++;
      } else if (r && (r.status === 0 || r.status === 401 || r.status === 429 || r.status >= 500)) {
        item.attempts = (item.attempts || 0) + 1;
        item.lastError = (r && r.error) || ('HTTP ' + (r && r.status));
        remaining.push(item);
        if (r.status === 0 || r.status === 401) {
          for (let j = i + 1; j < q.length; j++) remaining.push(q[j]);
          break;
        }
      } else {
        failed++;
        const errMsg = (r && (r.error || (r.data && r.data.message))) || ('HTTP ' + ((r && r.status) || 400));
        newlyFailed.push({
          id: item.id,
          kind: item.kind,
          title: item.title,
          createdAt: item.createdAt,
          failedAt: Date.now(),
          status: (r && r.status) || 0,
          error: errMsg,
          payload: item.payload
        });
      }
    }
    await pendingQueue.save(remaining);
    const savedFailed = await failedQueue.save(prevFailed.concat(newlyFailed));
    if (remaining.length === 0 && savedFailed.length === 0) await setQueueWarning('');
    return {
      ok: true,
      sent: sent,
      remaining: remaining.length,
      failed: failed,
      failedItems: newlyFailed.map(function (it) {
        return { id: it.id, kind: it.kind, title: it.title, status: it.status, error: it.error };
      }),
      totalFailed: savedFailed.length
    };
  } finally {
    flushingQueue = false;
  }
}

// ---------------- 核心采集与上传实现 ----------------
function normalizeTagsList(raw) {
  let arr = [];
  if (Array.isArray(raw)) arr = raw;
  else if (raw && Array.isArray(raw.tags)) arr = raw.tags;
  else if (raw && raw.data && Array.isArray(raw.data.tags)) arr = raw.data.tags;
  else if (raw && Array.isArray(raw.data)) arr = raw.data;

  const out = [];
  const seen = Object.create(null);
  for (let i = 0; i < arr.length; i++) {
    const it = arr[i];
    let name = '';
    let count = 0;
    if (typeof it === 'string') {
      name = it.trim();
    } else if (it && typeof it === 'object') {
      name = String(it.name || it.tag || '').trim();
      count = parseInt(it.count || it.itemCount || 0, 10) || 0;
    }
    if (!name || seen[name]) continue;
    seen[name] = 1;
    out.push({ name: name, count: count });
  }
  out.sort(function (a, b) {
    if (b.count !== a.count) return b.count - a.count;
    return a.name.localeCompare(b.name);
  });
  return out;
}

function normalizeCheckResult(data) {
  const map = Object.create(null);
  const d = (data && data.data) || data || {};
  if (Array.isArray(d.existingUrls)) {
    for (let i = 0; i < d.existingUrls.length; i++) {
      const u = d.existingUrls[i];
      if (typeof u === 'string' && u) map[u] = { exists: true };
    }
  }
  if (Array.isArray(d.matches)) {
    for (let i = 0; i < d.matches.length; i++) {
      const m = d.matches[i];
      if (m && m.url && m.exists !== false) {
        map[m.url] = { exists: true, id: m.itemId || m.id || '', name: m.name || '' };
      }
    }
  }
  if (Array.isArray(d.existing)) {
    for (let i = 0; i < d.existing.length; i++) {
      const e = d.existing[i];
      if (typeof e === 'string') map[e] = { exists: true };
      else if (e && e.url) map[e.url] = { exists: true, id: e.id || e.itemId || '' };
    }
  } else if (d.existing && typeof d.existing === 'object') {
    const ks = Object.keys(d.existing);
    for (let i = 0; i < ks.length; i++) {
      const v = d.existing[ks[i]];
      if (v) map[ks[i]] = typeof v === 'object' ? { exists: true, id: v.id || v.itemId || '' } : { exists: true, id: typeof v === 'string' ? v : '' };
    }
  }
  if (Array.isArray(d.results)) {
    for (let i = 0; i < d.results.length; i++) {
      const r = d.results[i];
      if (r && r.url && (r.exists || r.duplicate || r.id)) {
        map[r.url] = { exists: true, id: r.id || r.itemId || '' };
      }
    }
  }
  if (d.urls && typeof d.urls === 'object' && !Array.isArray(d.urls)) {
    const ks = Object.keys(d.urls);
    for (let i = 0; i < ks.length; i++) {
      const v = d.urls[ks[i]];
      if (v) map[ks[i]] = typeof v === 'object' ? { exists: true, id: v.id || '' } : { exists: true };
    }
  }
  return map;
}

function stripDataUrlPrefix(b64) {
  return String(b64 || '').replace(/^data:[^,]+,/, '').trim();
}

function approxBase64Bytes(b64) {
  if (!b64) return 0;
  return Math.floor(stripDataUrlPrefix(b64).length * 0.75);
}

function bytesToBase64(bytes) {
  let bin = '';
  const chunk = 0x8000;
  for (let i = 0; i < bytes.length; i += chunk) {
    bin += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
  }
  return btoa(bin);
}

function utf8ToBase64Bg(str) {
  return bytesToBase64(new TextEncoder().encode(String(str || '')));
}

function mergeTags(baseTags, extraTags) {
  const seen = Object.create(null);
  const out = [];
  const all = (baseTags || []).concat(extraTags || []);
  for (let i = 0; i < all.length; i++) {
    const t = String(all[i] || '').trim();
    if (t && !seen[t]) { seen[t] = 1; out.push(t); }
  }
  return out;
}

function parseTagString(str) {
  return String(str || '').split(/[,，]/).map(function (s) { return s.trim(); }).filter(Boolean);
}

function attachOptionalPreview(body, payload) {
  if (!payload || !payload.previewDataBase64) return;
  const cleanPrev = stripDataUrlPrefix(payload.previewDataBase64);
  if (cleanPrev && approxBase64Bytes(cleanPrev) <= MAX_PREVIEW_BYTES) {
    body.previewDataBase64 = cleanPrev;
  }
}

async function dispatchWithOfflineFallback(spec) {
  const r = await api(spec.endpoint, {
    method: 'POST',
    body: spec.body,
    timeout: spec.timeout
  });
  if (spec.unsupportedError && (r.status === 404 || r.status === 405)) {
    return {
      ok: false,
      status: r.status,
      unsupported: true,
      error: spec.unsupportedError
    };
  }
  if (!r.ok && r.status === 0 && !r.authRequired && !spec.skipQueue) {
    const enq = await enqueueOffline(spec.kind, spec.body, spec.title);
    if (enq.queued) {
      return {
        ok: false,
        status: 0,
        queued: true,
        queueLength: enq.length,
        evicted: enq.evicted || 0,
        error: formatQueuedNotice(enq)
      };
    }
    if (enq.reason) {
      return { ok: false, status: 413, queued: false, error: enq.reason };
    }
  }
  if (r.ok) {
    tagsCache.ts = 0; // Invalidate tag cache after import
  }
  return r;
}

async function performCollect(payload, opts) {
  opts = opts || {};
  const body = {
    items: payload.items || [],
    folderId: payload.folderId || null,
    tags: payload.tags || []
  };
  const firstTitle = (body.items[0] && body.items[0].title) || bgT('collectImagesTitle', '$1 image(s)', [body.items.length]);
  return dispatchWithOfflineFallback({
    endpoint: '/api/collect',
    body: body,
    timeout: 600000,
    kind: 'collect',
    title: firstTitle,
    skipQueue: !!opts.skipQueue
  });
}

async function performUpload(payload, opts) {
  opts = opts || {};
  const cleanB64 = stripDataUrlPrefix(payload.dataBase64 || payload.data || '');
  if (!cleanB64) return { ok: false, status: 400, error: bgT('errUploadEmpty', 'Upload payload is empty') };
  if (approxBase64Bytes(cleanB64) > MAX_UPLOAD_BYTES) {
    return { ok: false, status: 413, error: bgT('errUploadTooLarge', 'Image exceeds the 16 MiB direct upload limit') };
  }
  const body = {
    dataBase64: cleanB64,
    filename: payload.filename || 'capture.png',
    mimeType: payload.mimeType || 'image/png',
    title: payload.title || 'capture',
    pageUrl: payload.pageUrl || '',
    sourceUrl: payload.sourceUrl || payload.url || '',
    folderId: payload.folderId || null,
    tags: payload.tags || [],
    annotation: payload.annotation || '',
    kind: payload.kind || 'upload'
  };
  attachOptionalPreview(body, payload);
  return dispatchWithOfflineFallback({
    endpoint: '/api/collect/upload',
    body: body,
    timeout: 120000,
    kind: 'upload',
    title: body.title || body.filename,
    unsupportedError: bgT('errUploadUnsupported', 'Local Trove does not support direct Blob/screenshot uploads (upgrade to Trove v0.8.0+)'),
    skipQueue: !!opts.skipQueue
  });
}

async function performCollectAsset(payload, opts) {
  opts = opts || {};
  const kind = String(payload.kind || payload.payloadKind || payload.payload_kind || 'web_bookmark').trim();
  const title = String(payload.title || payload.name || bgT('assetDefaultTitle', 'Web Asset')).trim().slice(0, 140);
  const bodyText = String(payload.bodyText !== undefined ? payload.bodyText : (payload.body_text || ''));
  const bodyJson = payload.bodyJson !== undefined ? payload.bodyJson : (payload.body_json || null);
  const previewText = String(payload.previewText !== undefined ? payload.previewText : (payload.preview_text || payload.annotation || '')).slice(0, 320);

  const body = {
    kind: kind,
    payload_kind: kind,
    name: title,
    title: title,
    domain: payload.domain || '',
    pageUrl: payload.pageUrl || payload.url || '',
    url: payload.url || payload.pageUrl || '',
    bodyText: bodyText,
    body_text: bodyText,
    bodyJson: bodyJson,
    body_json: bodyJson,
    previewText: previewText,
    preview_text: previewText,
    annotation: payload.annotation || '',
    codeLang: payload.codeLang || '',
    folderId: payload.folderId || null,
    tags: Array.isArray(payload.tags) ? payload.tags : []
  };
  attachOptionalPreview(body, payload);
  return dispatchWithOfflineFallback({
    endpoint: '/api/collect/asset',
    body: body,
    timeout: 60000,
    kind: 'asset',
    title: title,
    unsupportedError: bgT('errAssetUnsupported', 'Local Trove does not support /api/collect/asset yet'),
    skipQueue: !!opts.skipQueue
  });
}

function sanitizeFilename(title, ext) {
  const s = String(title || 'capture')
    .replace(/[\\/:*?"<>|\x00-\x1f]/g, '_')
    .replace(/\s+/g, ' ')
    .trim()
    .slice(0, 80);
  return (s || 'capture') + (ext || '.png');
}

function sendTabMessage(tabId, msg) {
  return new Promise(function (resolve, reject) {
    chrome.tabs.sendMessage(tabId, msg, function (resp) {
      const err = chrome.runtime.lastError;
      if (err) reject(new Error(err.message));
      else resolve(resp);
    });
  });
}

function toastInTab(tabId, text) {
  if (tabId == null) return;
  chrome.tabs.sendMessage(tabId, { type: 'trove:toast', text: text }, function () {
    void chrome.runtime.lastError;
  });
}

async function getActiveTab() {
  const tabs = await chrome.tabs.query({ active: true, currentWindow: true });
  return (tabs && tabs[0]) || null;
}

function dataUrlImageFormat(dataUrl) {
  if (/^data:image\/jpe?g;/i.test(String(dataUrl || ''))) {
    return { mimeType: 'image/jpeg', ext: '.jpg' };
  }
  return { mimeType: 'image/png', ext: '.png' };
}

function captureVisibleTabWithFormat(windowId, opts) {
  return new Promise(function (resolve, reject) {
    chrome.tabs.captureVisibleTab(windowId == null ? null : windowId, opts, function (dataUrl) {
      const err = chrome.runtime.lastError;
      if (err) reject(new Error(err.message));
      else if (!dataUrl) reject(new Error(bgT('errCapturePageFailed', 'Unable to capture the current page')));
      else resolve(dataUrl);
    });
  });
}

function sleepBg(ms) {
  return new Promise(function (resolve) { setTimeout(resolve, ms); });
}

async function captureVisibleTabThrottled(windowId, opts) {
  const maxPerSec = (chrome.tabs && typeof chrome.tabs.MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND === 'number' &&
    chrome.tabs.MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND > 0)
    ? chrome.tabs.MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND
    : 2;
  const minIntervalMs = Math.ceil(1000 / maxPerSec) + 45;
  for (let attempt = 0; attempt < 3; attempt++) {
    const elapsed = Date.now() - lastCaptureTabTs;
    if (elapsed < minIntervalMs) {
      await sleepBg(minIntervalMs - elapsed);
    }
    try {
      const url = await captureVisibleTabWithFormat(windowId, opts);
      lastCaptureTabTs = Date.now();
      return url;
    } catch (e) {
      const msg = String((e && e.message) || e);
      if (attempt < 2 && /MAX_CAPTURE_VISIBLE_TAB_CALLS_PER_SECOND|quota/i.test(msg)) {
        lastCaptureTabTs = Date.now();
        await sleepBg(minIntervalMs + 150 * (attempt + 1));
        continue;
      }
      throw e;
    }
  }
  throw new Error(bgT('errCapturePageFailed', 'Unable to capture the current page'));
}

async function reencodeDataUrlToJpeg(dataUrl, quality) {
  if (typeof OffscreenCanvas === 'undefined' || typeof createImageBitmap === 'undefined') {
    return '';
  }
  const resp = await fetch(dataUrl);
  const blob = await resp.blob();
  const bitmap = await createImageBitmap(blob);
  try {
    const cv = new OffscreenCanvas(bitmap.width, bitmap.height);
    const ctx = cv.getContext('2d');
    if (!ctx) return '';
    ctx.drawImage(bitmap, 0, 0);
    const outBlob = await cv.convertToBlob({ type: 'image/jpeg', quality: quality });
    const buf = await outBlob.arrayBuffer();
    return 'data:image/jpeg;base64,' + bytesToBase64(new Uint8Array(buf));
  } finally {
    if (typeof bitmap.close === 'function') bitmap.close();
  }
}

async function captureVisibleTabPng(windowId) {
  const pngUrl = await captureVisibleTabWithFormat(windowId, { format: 'png' });
  const pngB64Len = stripDataUrlPrefix(pngUrl).length;
  if (pngB64Len > RETINA_PNG_FALLBACK_B64_CHARS) {
    let jpgUrl = '';
    try { jpgUrl = await reencodeDataUrlToJpeg(pngUrl, 0.88); } catch (e) { jpgUrl = ''; }
    if (!jpgUrl) {
      try { jpgUrl = await captureVisibleTabWithFormat(windowId, { format: 'jpeg', quality: 88 }); } catch (e) { jpgUrl = ''; }
    }
    if (jpgUrl) {
      const jpgB64Len = stripDataUrlPrefix(jpgUrl).length;
      if (jpgB64Len > Math.floor(4.5 * 1024 * 1024)) {
        try {
          const smaller = await reencodeDataUrlToJpeg(pngUrl, 0.78);
          if (smaller && stripDataUrlPrefix(smaller).length < jpgB64Len) jpgUrl = smaller;
        } catch (e) {}
      }
      if (stripDataUrlPrefix(jpgUrl).length < pngB64Len) return jpgUrl;
    }
  }
  return pngUrl;
}

async function handleCaptureVisible(msg, explicitTab) {
  const st = await chrome.storage.local.get({ enabled: true, folderId: null, tags: '' });
  if (st.enabled === false) return { ok: false, error: bgT('errCollectorDisabled', 'Collector is turned off') };
  const tab = explicitTab || await getActiveTab();
  if (!tab || tab.id == null) return { ok: false, error: bgT('errNoActiveTab', 'Active tab not found') };
  if (INTERNAL_PAGE_RE.test(tab.url || '')) {
    return { ok: false, error: bgT('errInternalPageCapture', 'Screenshots are not supported on built-in browser pages') };
  }
  let dataUrl;
  try {
    dataUrl = await captureVisibleTabPng(tab.windowId);
  } catch (e) {
    return { ok: false, error: bgT('errCaptureFailed', 'Screenshot failed: $1', [String((e && e.message) || e)]) };
  }
  const title = (msg && msg.title) || (bgT('screenshotTitlePrefix', 'Screenshot_') + (tab.title || bgT('defaultPageName', 'Page')));
  const folderId = (msg && msg.folderId !== undefined) ? msg.folderId : (st.folderId || null);
  const tags = (msg && Array.isArray(msg.tags)) ? msg.tags : mergeTags(parseTagString(st.tags), [bgT('tagScreenshot', 'screenshot')]);
  const fmt = dataUrlImageFormat(dataUrl);
  const res = await performUpload({
    dataBase64: dataUrl,
    filename: sanitizeFilename(title, fmt.ext),
    mimeType: fmt.mimeType,
    title: title,
    pageUrl: tab.url || '',
    sourceUrl: tab.url || '',
    folderId: folderId,
    tags: tags,
    kind: 'screenshot'
  });
  if (res && res.ok) toastInTab(tab.id, bgT('toastVisibleCaptured', 'Saved visible area screenshot to Trove'));
  else if (res && res.queued) toastInTab(tab.id, res.error);
  else if (res && res.error) toastInTab(tab.id, bgT('toastScreenshotSaveFailed', 'Failed to save screenshot: $1', [res.error]));
  return res;
}

async function handleCollectBookmark(msg, explicitTab) {
  const st = await chrome.storage.local.get({ enabled: true, folderId: null, tags: '' });
  if (st.enabled === false) return { ok: false, error: bgT('errCollectorDisabled', 'Collector is turned off') };
  const tab = explicitTab || await getActiveTab();
  if (!tab || tab.id == null) return { ok: false, error: bgT('errNoActiveTab', 'Active tab not found') };
  if (!/^https?:/i.test(tab.url || '')) {
    return { ok: false, error: bgT('errBookmarkHttpOnly', 'Only http/https pages can be bookmarked') };
  }

  let meta = { title: tab.title || tab.url, url: tab.url, description: '', ogImage: '' };
  try {
    const m = await sendTabMessage(tab.id, { type: 'trove:page-meta' });
    if (m && m.ok) {
      meta.title = m.title || meta.title;
      meta.url = m.url || meta.url;
      meta.description = m.description || '';
      meta.ogImage = m.ogImage || '';
    }
  } catch (e) {}

  const folderId = (msg && msg.folderId !== undefined) ? msg.folderId : (st.folderId || null);
  const baseTags = (msg && Array.isArray(msg.tags)) ? msg.tags : parseTagString(st.tags);
  const tags = mergeTags(baseTags, [bgT('tagBookmark', 'bookmark')]);

  let dataUrl = '';
  try { dataUrl = await captureVisibleTabPng(tab.windowId); } catch (e) { dataUrl = ''; }

  const assetRes = await performCollectAsset({
    kind: 'web_bookmark',
    domain: 'web_archive',
    name: meta.title,
    title: meta.title,
    url: meta.url,
    pageUrl: meta.url,
    bodyText: meta.url,
    bodyJson: {
      url: meta.url,
      title: meta.title,
      description: meta.description,
      ogImage: meta.ogImage
    },
    previewText: meta.description || meta.url,
    previewDataBase64: dataUrl,
    folderId: folderId,
    tags: tags
  });
  if (assetRes && (assetRes.ok || assetRes.queued)) {
    toastInTab(tab.id, assetRes.ok ? bgT('toastBookmarkSaved', 'Saved bookmark: $1', [meta.title.slice(0, 32)]) : assetRes.error);
    return assetRes;
  }

  // Automatic 404/405 fallback to legacy POST /api/collect/upload (and then og:image /api/collect)
  if (assetRes && assetRes.unsupported && dataUrl) {
    const bmFmt = dataUrlImageFormat(dataUrl);
    const up = await performUpload({
      dataBase64: dataUrl,
      filename: sanitizeFilename(meta.title, bmFmt.ext),
      mimeType: bmFmt.mimeType,
      title: meta.title,
      pageUrl: meta.url,
      sourceUrl: meta.url,
      folderId: folderId,
      tags: tags,
      annotation: meta.description,
      kind: 'bookmark'
    });
    if (up && (up.ok || up.queued)) {
      toastInTab(tab.id, up.ok ? bgT('toastBookmarkCompatSaved', 'Saved bookmark (compatibility mode): $1', [meta.title.slice(0, 32)]) : up.error);
      if (up.ok) up.downgraded = true;
      return up;
    }
    if (up && up.unsupported && meta.ogImage && /^https?:/i.test(meta.ogImage)) {
      const fb = await performCollect({
        items: [{ url: meta.ogImage, title: meta.title, pageUrl: meta.url, type: 'image' }],
        folderId: folderId,
        tags: tags
      });
      if (fb && fb.ok) {
        toastInTab(tab.id, bgT('toastBookmarkCoverSaved', 'Saved bookmark via cover image: $1', [meta.title.slice(0, 28)]));
        fb.downgraded = true;
      }
      return fb;
    }
    if (up && up.error) toastInTab(tab.id, bgT('toastBookmarkFailed', 'Failed to save bookmark: $1', [up.error]));
    return up;
  }

  if (assetRes && assetRes.unsupported && meta.ogImage && /^https?:/i.test(meta.ogImage)) {
    const r = await performCollect({
      items: [{ url: meta.ogImage, title: meta.title, pageUrl: meta.url, type: 'image' }],
      folderId: folderId,
      tags: tags
    });
    if (r && r.ok) toastInTab(tab.id, bgT('toastBookmarkSaved', 'Saved bookmark: $1', [meta.title.slice(0, 32)]));
    return r;
  }
  if (assetRes && assetRes.error) toastInTab(tab.id, bgT('toastBookmarkFailed', 'Failed to save bookmark: $1', [assetRes.error]));
  return assetRes || { ok: false, error: bgT('errBookmarkFailed', 'Failed to save bookmark') };
}

async function handleCollectSelection(info, tab, forcedKind) {
  const st = await chrome.storage.local.get({ enabled: true, folderId: null, tags: '' });
  if (st.enabled === false) return { ok: false, error: bgT('errCollectorDisabled', 'Collector is turned off') };
  const targetTab = tab || await getActiveTab();
  const fallbackText = String((info && info.selectionText) || '').trim();

  let selMeta = {
    ok: !!fallbackText,
    text: fallbackText,
    detectedKind: 'markdown_note',
    codeLang: '',
    title: fallbackText.split(/\r?\n/)[0].slice(0, 64) || ((targetTab && targetTab.title) || bgT('clipDefaultTitle', 'Text Clip')),
    pageTitle: (targetTab && targetTab.title) || '',
    pageUrl: (info && info.pageUrl) || (targetTab && targetTab.url) || ''
  };
  if (targetTab && targetTab.id != null) {
    try {
      const m = await sendTabMessage(targetTab.id, { type: 'trove:selection-meta', selectionText: fallbackText });
      if (m && m.ok && m.text) selMeta = m;
    } catch (e) {}
  }
  if (!selMeta.text) return { ok: false, error: bgT('errNoSelection', 'No text selected') };

  const kind = forcedKind || selMeta.detectedKind || 'markdown_note';
  const kindTag = kind === 'code_snippet' ? bgT('tagCode', 'code') : (kind === 'prompt_template' ? 'Prompt' : bgT('tagClip', 'clip'));
  const tags = mergeTags(parseTagString(st.tags), [kindTag]);
  const res = await performCollectAsset({
    kind: kind,
    domain: 'text_code',
    name: selMeta.title,
    title: selMeta.title,
    pageUrl: selMeta.pageUrl,
    url: selMeta.pageUrl,
    bodyText: selMeta.text,
    bodyJson: {
      sourceUrl: selMeta.pageUrl,
      pageTitle: selMeta.pageTitle,
      codeLang: selMeta.codeLang || '',
      clippedAt: new Date().toISOString()
    },
    previewText: selMeta.text.replace(/\s+/g, ' ').slice(0, 240),
    codeLang: selMeta.codeLang || '',
    folderId: st.folderId || null,
    tags: tags
  });

  if (res && (res.ok || res.queued)) {
    if (targetTab && targetTab.id != null) {
      toastInTab(targetTab.id, res.ok ? bgT('toastClipSaved', 'Clipped as $1: $2', [kindTag, selMeta.title.slice(0, 28)]) : res.error);
    }
    return res;
  }

  if (res && res.unsupported) {
    const ext = kind === 'code_snippet' ? '.txt' : '.md';
    const up = await performUpload({
      dataBase64: utf8ToBase64Bg(selMeta.text),
      filename: sanitizeFilename(selMeta.title, ext),
      mimeType: ext === '.md' ? 'text/markdown' : 'text/plain',
      title: selMeta.title,
      pageUrl: selMeta.pageUrl,
      sourceUrl: selMeta.pageUrl,
      folderId: st.folderId || null,
      tags: tags,
      annotation: selMeta.pageTitle,
      kind: kind
    });
    if (targetTab && targetTab.id != null) {
      if (up && up.ok) toastInTab(targetTab.id, bgT('toastClipCompatSaved', 'Saved text clip (compatibility mode): $1', [selMeta.title.slice(0, 28)]));
      else if (up && up.error) toastInTab(targetTab.id, bgT('toastClipFailed', 'Clip failed: $1', [up.error]));
    }
    return up;
  }

  if (targetTab && targetTab.id != null && res && res.error) {
    toastInTab(targetTab.id, bgT('toastClipFailed', 'Clip failed: $1', [res.error]));
  }
  return res;
}

async function dispatchActiveTab(opts) {
  const tab = await getActiveTab();
  if (!tab || tab.id == null) return { ok: false, error: bgT('errNoActiveTab', 'Active tab not found') };
  if (opts.requireHttp && !/^https?:/i.test(tab.url || '')) {
    return { ok: false, error: opts.urlError };
  }
  if (opts.rejectInternal && INTERNAL_PAGE_RE.test(tab.url || '')) {
    return { ok: false, error: opts.urlError };
  }
  try {
    const r = await sendTabMessage(tab.id, { type: opts.msgType });
    if (r && r.off) return { ok: false, error: bgT('errCollectorDisabled', 'Collector is turned off') };
    return opts.onResponse ? opts.onResponse(r) : { ok: true };
  } catch (e) {
    return { ok: false, error: opts.catchError };
  }
}

async function applyStoredDefaults(msg, overrides, extraTagsFn) {
  const st = await chrome.storage.local.get({ folderId: null, tags: '' });
  const payload = Object.assign({}, msg || {}, overrides || {});
  if (payload.folderId === undefined) payload.folderId = st.folderId || null;
  if (!Array.isArray(payload.tags)) {
    payload.tags = mergeTags(parseTagString(st.tags), extraTagsFn ? extraTagsFn(payload) : []);
  }
  return payload;
}

function sniffImageMime(bytes, contentType, url) {
  const ct = String(contentType || '').toLowerCase().split(';')[0].trim();
  if (ct && ct.indexOf('image/') === 0) return ct;
  if (bytes && bytes.length >= 12) {
    if (bytes[0] === 0x89 && bytes[1] === 0x50 && bytes[2] === 0x4e && bytes[3] === 0x47) return 'image/png';
    if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) return 'image/jpeg';
    if (bytes[0] === 0x47 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x38) return 'image/gif';
    if (bytes[0] === 0x52 && bytes[1] === 0x49 && bytes[2] === 0x46 && bytes[3] === 0x46 &&
        bytes[8] === 0x57 && bytes[9] === 0x45 && bytes[10] === 0x42 && bytes[11] === 0x50) return 'image/webp';
    if (bytes[0] === 0x42 && bytes[1] === 0x4d) return 'image/bmp';
    if (bytes[4] === 0x66 && bytes[5] === 0x74 && bytes[6] === 0x79 && bytes[7] === 0x70) {
      const brand = String.fromCharCode(bytes[8], bytes[9], bytes[10], bytes[11]);
      if (brand === 'avif' || brand === 'avis') return 'image/avif';
      if (brand === 'heic' || brand === 'mif1' || brand === 'msf1') return 'image/heic';
    }
  }
  const u = String(url || '').toLowerCase();
  if (/\.jpe?g([?#].*)?$/.test(u)) return 'image/jpeg';
  if (/\.webp([?#].*)?$/.test(u)) return 'image/webp';
  if (/\.gif([?#].*)?$/.test(u)) return 'image/gif';
  if (/\.avif([?#].*)?$/.test(u)) return 'image/avif';
  if (/\.svg([?#].*)?$/.test(u)) return 'image/svg+xml';
  if (/\.bmp([?#].*)?$/.test(u)) return 'image/bmp';
  return 'image/png';
}

function defaultRefererForImageUrl(url, explicitReferer) {
  if (explicitReferer && /^https?:/i.test(explicitReferer)) return explicitReferer;
  try {
    const h = new URL(url).hostname.toLowerCase();
    if (/(^|\.)pximg\.net$/.test(h)) return 'https://www.pixiv.net/';
    if (/(^|\.)sinaimg\.cn$/.test(h)) return 'https://weibo.com/';
    if (/(^|\.)midjourney\.com$/.test(h)) return 'https://www.midjourney.com/';
    if (/(^|\.)cdninstagram\.com$/.test(h)) return 'https://www.instagram.com/';
    if (/(^|\.)zcool\.cn$|(^|\.)zcool\.com\.cn$/.test(h)) return 'https://www.zcool.com.cn/';
    if (/(^|\.)sketchfab\.com$/.test(h)) return 'https://sketchfab.com/';
    if (/(^|\.)polyhaven\.(com|org)$/.test(h)) return 'https://polyhaven.com/';
    if (/(^|\.)vimeocdn\.com$/.test(h)) return 'https://vimeo.com/';
    if (/(^|\.)cosmos\.so$/.test(h)) return 'https://www.cosmos.so/';
  } catch (e) {}
  return '';
}

function sniffSafeFontMagicBg(bytes) {
  if (!bytes || bytes.length < 4) return null;
  if (bytes[0] === 0x77 && bytes[1] === 0x4f && bytes[2] === 0x46 && bytes[3] === 0x32) {
    return { mime: 'font/woff2', format: 'woff2' };
  }
  if (bytes[0] === 0x77 && bytes[1] === 0x4f && bytes[2] === 0x46 && bytes[3] === 0x46) {
    return { mime: 'font/woff', format: 'woff' };
  }
  if (bytes[0] === 0x4f && bytes[1] === 0x54 && bytes[2] === 0x54 && bytes[3] === 0x4f) {
    return { mime: 'font/otf', format: 'opentype' };
  }
  if ((bytes[0] === 0x00 && bytes[1] === 0x01 && bytes[2] === 0x00 && bytes[3] === 0x00) ||
      (bytes[0] === 0x74 && bytes[1] === 0x72 && bytes[2] === 0x75 && bytes[3] === 0x65)) {
    return { mime: 'font/ttf', format: 'truetype' };
  }
  return null;
}

async function fetchFontDataInWorker(msg) {
  const rawUrl = String((msg && msg.url) || '').trim();
  if (!/^https?:\/\//i.test(rawUrl)) {
    return { ok: false, status: 400, error: 'Only http/https font URLs are supported' };
  }
  const maxBytes = (msg && typeof msg.maxBytes === 'number' && msg.maxBytes > 0)
    ? Math.min(msg.maxBytes, MAX_FETCH_FONT_BYTES)
    : MAX_FETCH_FONT_BYTES;
  const timeoutMs = (msg && typeof msg.timeout === 'number' && msg.timeout > 0)
    ? Math.min(msg.timeout, 15000)
    : 5000;
  const ac = new AbortController();
  const timer = setTimeout(function () { ac.abort(); }, timeoutMs);
  try {
    const res = await fetch(rawUrl, { method: 'GET', credentials: 'omit', cache: 'force-cache', signal: ac.signal });
    if (!res.ok) return { ok: false, status: res.status, error: 'HTTP ' + res.status };
    const cl = parseInt(res.headers.get('content-length') || '0', 10);
    if (cl > maxBytes) return { ok: false, status: 413, error: 'Font exceeds size cap' };
    const buf = await res.arrayBuffer();
    if (!buf || !buf.byteLength || buf.byteLength > maxBytes) {
      return { ok: false, status: 413, error: 'Font empty or exceeds size cap' };
    }
    const bytes = new Uint8Array(buf);
    const info = sniffSafeFontMagicBg(bytes);
    if (!info) return { ok: false, status: 415, error: 'Invalid font binary magic' };
    return {
      ok: true,
      dataUrl: 'data:' + info.mime + ';base64,' + bytesToBase64(bytes),
      mime: info.mime,
      format: info.format,
      size: bytes.byteLength
    };
  } catch (e) {
    return { ok: false, status: 0, error: String((e && e.message) || e) };
  } finally {
    clearTimeout(timer);
  }
}

async function fetchImageDataInWorker(msg) {
  const rawUrl = String((msg && msg.url) || '').trim();
  if (!/^https?:\/\//i.test(rawUrl)) {
    return { ok: false, status: 400, error: bgT('errFetchHttpOnly', 'Only http/https image URLs are supported') };
  }
  const timeoutMs = (msg && typeof msg.timeout === 'number' && msg.timeout > 0) ? Math.min(msg.timeout, 60000) : 25000;
  const referer = defaultRefererForImageUrl(rawUrl, msg && msg.referer);
  const baseHeaders = { Accept: 'image/avif,image/webp,image/apng,image/*,*/*;q=0.8' };

  async function attemptFetch(credentials, useReferer) {
    const ac = new AbortController();
    const timer = setTimeout(function () { ac.abort(); }, timeoutMs);
    try {
      const opts = {
        method: 'GET',
        credentials: credentials,
        cache: 'no-store',
        headers: baseHeaders,
        signal: ac.signal
      };
      if (useReferer && referer) {
        opts.referrer = referer;
        opts.referrerPolicy = 'unsafe-url';
      }
      return await fetch(rawUrl, opts);
    } finally {
      clearTimeout(timer);
    }
  }

  let res = null;
  let lastErr = '';
  try {
    res = await attemptFetch('include', !!referer);
  } catch (e) {
    lastErr = String((e && e.message) || e);
    if (referer) {
      try { res = await attemptFetch('include', false); } catch (e2) { lastErr = String((e2 && e2.message) || e2); }
    }
  }
  if (res && (res.status === 401 || res.status === 403)) {
    try {
      const alt = await attemptFetch('omit', false);
      if (alt && alt.ok) res = alt;
    } catch (e) {}
  }
  if (!res) {
    return { ok: false, status: 0, error: lastErr || bgT('errFetchSwFailed', 'Service Worker image fetch failed') };
  }
  if (!res.ok) {
    return { ok: false, status: res.status, error: 'HTTP ' + res.status };
  }

  const contentLength = parseInt(res.headers.get('content-length') || '0', 10);
  if (contentLength > MAX_FETCH_IMAGE_BYTES) {
    return { ok: false, status: 413, error: bgT('errFetchTooLarge', 'Image exceeds the 15 MiB fetch limit') };
  }
  const rawCt = String(res.headers.get('content-type') || '').toLowerCase().split(';')[0].trim();
  if (rawCt && (rawCt.indexOf('text/html') === 0 || rawCt.indexOf('application/json') === 0 || rawCt.indexOf('text/plain') === 0)) {
    return { ok: false, status: 415, error: bgT('errFetchNotImage', 'Response is not an image ($1)', [rawCt]) };
  }

  let buf;
  try {
    buf = await res.arrayBuffer();
  } catch (e) {
    return { ok: false, status: 0, error: String((e && e.message) || e) };
  }
  if (!buf || !buf.byteLength) {
    return { ok: false, status: 422, error: bgT('errFetchEmpty', 'Image response is empty') };
  }
  if (buf.byteLength > MAX_FETCH_IMAGE_BYTES) {
    return { ok: false, status: 413, error: bgT('errFetchTooLarge', 'Image exceeds the 15 MiB fetch limit') };
  }
  const bytes = new Uint8Array(buf);
  const mime = sniffImageMime(bytes, rawCt, rawUrl);
  const dataUrl = 'data:' + mime + ';base64,' + bytesToBase64(bytes);
  return { ok: true, dataUrl: dataUrl, mime: mime, size: bytes.byteLength };
}

const HANDLERS = {
  probe: function () { return probe(); },
  FETCH_IMAGE_DATA: function (msg) { return fetchImageDataInWorker(msg || {}); },
  FETCH_FONT_DATA: function (msg) { return fetchFontDataInWorker(msg || {}); },
  folders: async function () {
    const r = await api('/api/folders', { timeout: 8000 });
    return {
      ok: r.ok,
      authRequired: !!r.authRequired,
      flat: (r.data && r.data.data && r.data.data.flat) || [],
      error: r.error
    };
  },
  tags: async function (msg) {
    const c = await cfg();
    const cacheKey = c.host + ':' + (activePort || c.port);
    const now = Date.now();
    if (!(msg && msg.force) && tagsCache.key === cacheKey && (now - tagsCache.ts) < TAG_CACHE_TTL_MS && tagsCache.tags.length) {
      return { ok: true, tags: tagsCache.tags, cached: true };
    }
    const r = await api('/api/tags', { timeout: 5000 });
    if (r.status === 404 || r.status === 405) return { ok: false, unsupported: true, tags: [] };
    if (!r.ok) return { ok: false, authRequired: !!r.authRequired, tags: [], error: r.error };
    const list = normalizeTagsList(r.data);
    tagsCache = { key: cacheKey, ts: now, tags: list };
    return { ok: true, tags: list };
  },
  checkUrls: async function (msg) {
    const urls = (msg && Array.isArray(msg.urls)) ? msg.urls.filter(Boolean).slice(0, 200) : [];
    if (!urls.length) return { ok: true, existing: {} };
    const r = await api('/api/collect/check', { method: 'POST', body: { urls: urls }, timeout: 8000 });
    if (r.status === 404 || r.status === 405) return { ok: false, unsupported: true, existing: {} };
    if (!r.ok) return { ok: false, authRequired: !!r.authRequired, existing: {}, error: r.error };
    return { ok: true, existing: normalizeCheckResult(r.data) };
  },
  collect: function (msg) {
    return performCollect(msg || {}, { skipQueue: !!(msg && msg.skipQueue) });
  },
  uploadBlob: function (msg) {
    return performUpload(msg || {}, { skipQueue: !!(msg && msg.skipQueue) });
  },
  collectAsset: async function (msg) {
    const payload = await applyStoredDefaults(msg, null, function (p) { return p.kind === 'palette' ? [bgT('tagPalette', 'palette')] : []; });
    return performCollectAsset(payload, { skipQueue: !!(msg && msg.skipQueue) });
  },
  uploadWebArchive: async function (msg) {
    const payload = await applyStoredDefaults(msg, { kind: 'web_archive', mimeType: 'text/html' }, function () { return [bgT('tagWebArchive', 'web-archive')]; });
    return performUpload(payload, { skipQueue: !!(msg && msg.skipQueue) });
  },
  uploadVideoFrame: async function (msg) {
    const payload = await applyStoredDefaults(msg, { kind: 'video_frame' }, function () {
      return [bgT('tagVideoFrame', 'video-frame'), bgT('tagTimestamp', 'timestamp')];
    });
    const res = await performUpload(payload, { skipQueue: !!(msg && msg.skipQueue) });
    if (res && res.unsupported && payload.pageUrl && /^https?:/i.test(payload.pageUrl)) {
      const fb = await performCollectAsset({
        kind: 'web_bookmark',
        domain: 'web_archive',
        name: payload.title || 'Video Bookmark',
        title: payload.title || 'Video Bookmark',
        url: payload.pageUrl,
        pageUrl: payload.pageUrl,
        bodyText: payload.pageUrl,
        bodyJson: payload.videoMeta || { url: payload.pageUrl, title: payload.title },
        previewText: payload.annotation || payload.pageUrl,
        annotation: payload.annotation || '',
        folderId: payload.folderId || null,
        tags: payload.tags || []
      }, { skipQueue: !!(msg && msg.skipQueue) });
      if (fb && fb.ok) fb.downgraded = true;
      return fb;
    }
    return res;
  },
  collectReaderMarkdown: async function (msg) {
    const payload = await applyStoredDefaults(msg, {
      kind: 'markdown_note',
      domain: 'text_code',
      codeLang: 'markdown'
    }, function () {
      return [bgT('tagReader', 'reader'), 'markdown'];
    });
    return performCollectAsset(payload, { skipQueue: !!(msg && msg.skipQueue) });
  },
  startWebArchive: function () {
    return dispatchActiveTab({
      msgType: 'trove:archive-page',
      requireHttp: true,
      urlError: bgT('errArchiveHttpOnly', 'Offline web archive only supports http/https pages'),
      catchError: bgT('errArchiveCannotRun', 'Unable to archive this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, error: bgT('errArchiveNoResponse', 'No response from web archive') }; }
    });
  },
  startReaderMarkdown: function () {
    return dispatchActiveTab({
      msgType: 'trove:reader-markdown',
      requireHttp: true,
      urlError: bgT('errReaderHttpOnly', 'Reader Markdown only supports http/https pages'),
      catchError: bgT('errReaderCannotRun', 'Unable to extract Markdown on this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, error: bgT('errReaderNoResponse', 'No response from Reader Markdown') }; }
    });
  },
  startCaptureVideoFrame: function () {
    return dispatchActiveTab({
      msgType: 'trove:capture-video-frame',
      rejectInternal: true,
      urlError: bgT('errVideoInternal', 'Video frame capture is not supported on built-in browser pages'),
      catchError: bgT('errVideoCannotRun', 'Unable to capture video frame on this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, error: bgT('errNoVideoFound', 'No active video found on this page') }; }
    });
  },
  startCaptureFullPage: function () {
    return dispatchActiveTab({
      msgType: 'trove:capture-fullpage',
      rejectInternal: true,
      urlError: bgT('errInternalPageCapture', 'Screenshots are not supported on built-in browser pages'),
      catchError: bgT('errFullPageCannotRun', 'Full-page screenshot is unavailable on this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, error: bgT('errCapturePageFailed', 'Unable to capture the current page') }; }
    });
  },
  startExtractPalette: function () {
    return dispatchActiveTab({
      msgType: 'trove:extract-palette',
      rejectInternal: true,
      urlError: bgT('errPaletteInternal', 'Palette extraction is not supported on built-in browser pages'),
      catchError: bgT('errPaletteCannotRun', 'Unable to extract palette on this page (refresh and try again)'),
      onResponse: function (r) { return r || { ok: false, error: bgT('errPaletteNoResponse', 'No response from palette extractor') }; }
    });
  },
  captureVisibleRaw: async function (msg, sender) {
    const winId = (sender && sender.tab && sender.tab.windowId != null) ? sender.tab.windowId : null;
    try {
      if (msg && (msg.throttled || msg.rawPng)) {
        const dataUrl = msg.throttled
          ? await captureVisibleTabThrottled(winId, { format: 'png' })
          : await captureVisibleTabWithFormat(winId, { format: 'png' });
        lastCaptureTabTs = Date.now();
        return { ok: true, dataUrl: dataUrl };
      }
      const dataUrl = await captureVisibleTabPng(winId);
      lastCaptureTabTs = Date.now();
      return { ok: true, dataUrl: dataUrl };
    } catch (e) {
      return { ok: false, error: String((e && e.message) || e) };
    }
  },
  captureVisible: function (msg) { return handleCaptureVisible(msg || {}); },
  collectBookmark: function (msg) { return handleCollectBookmark(msg || {}); },
  getQueue: async function () {
    const q = await pendingQueue.load();
    const failed = await failedQueue.load();
    const warning = await loadQueueWarning();
    return {
      ok: true,
      count: q.length,
      items: q.map(function (it) {
        return {
          id: it.id,
          kind: it.kind,
          title: it.title,
          createdAt: it.createdAt,
          attempts: it.attempts || 0,
          lastError: it.lastError || ''
        };
      }),
      failedCount: failed.length,
      failedItems: failed.map(function (it) {
        return {
          id: it.id,
          kind: it.kind,
          title: it.title,
          status: it.status || 0,
          error: it.error || '',
          failedAt: it.failedAt || 0,
          retryable: !!it.payload
        };
      }),
      warning: warning
    };
  },
  flushQueue: function (msg) {
    return flushOfflineQueue({ retryFailed: !!(msg && msg.retryFailed) });
  },
  clearQueue: async function () {
    await pendingQueue.save([]);
    await failedQueue.save([]);
    await setQueueWarning('');
    return { ok: true, count: 0, failedCount: 0 };
  },
  config: cfg,
  startBatch: function () {
    return dispatchActiveTab({
      msgType: 'trove:batch',
      catchError: bgT('errBatchCannotRun', 'Unable to scan this page (chrome:// or Web Store)'),
      onResponse: function (r) {
        if (r && !r.count) return { ok: false, error: bgT('errBatchNoneDetected', 'No downloadable images detected on this page — try Box-Select') };
        return { ok: true, count: (r && r.count) || 0 };
      }
    });
  },
  startSelect: function () {
    return dispatchActiveTab({
      msgType: 'trove:select',
      catchError: bgT('errSelectCannotRun', 'Box-select is unavailable on this page (chrome:// or Web Store)')
    });
  },
  startCaptureRegion: function () {
    return dispatchActiveTab({
      msgType: 'trove:capture-region',
      catchError: bgT('errRegionCannotRun', 'Region screenshot is unavailable on this page (chrome:// or Web Store)')
    });
  }
};

chrome.runtime.onMessage.addListener(function (msg, sender, reply) {
  if (!msg || !msg.type || !HANDLERS[msg.type]) return false;
  HANDLERS[msg.type](msg, sender).then(
    function (r) { reply(r); },
    function (e) { reply({ ok: false, status: 0, error: String(e) }); }
  );
  return true;
});

// ---------------- 快捷键命令（manifest.json commands） ----------------
if (chrome.commands && chrome.commands.onCommand) {
  chrome.commands.onCommand.addListener(function (command, tab) {
    chrome.storage.local.get({ enabled: true }).then(function (c) {
      if (c && c.enabled === false) return;
      if (command === 'collect-page') {
        handleCollectBookmark({}, tab).catch(function () {});
      } else if (command === 'capture-visible') {
        handleCaptureVisible({}, tab).catch(function () {});
      } else if (command === 'capture-region' || command === 'batch-collect') {
        const msgType = command === 'capture-region' ? 'trove:capture-region' : 'trove:batch';
        const fallback = command === 'capture-region' ? HANDLERS.startCaptureRegion : HANDLERS.startBatch;
        if (tab && tab.id != null) sendTabMessage(tab.id, { type: msgType }).catch(function () {});
        else fallback().catch(function () {});
      }
    });
  });
}

// ---------------- 定时重试离线队列 ----------------
if (chrome.alarms && chrome.alarms.onAlarm) {
  chrome.alarms.onAlarm.addListener(function (alarm) {
    if (alarm && alarm.name === QUEUE_ALARM_NAME) {
      flushOfflineQueue({}).catch(function () {});
    }
  });
}

// ---------------- 右键菜单与徽标：都跟着工具条图标里的总开关走 ----------------
function getContextMenus() {
  return [
    { id: 'trove-collect', title: bgT('menuCollect', 'Save to Trove'), contexts: ['image', 'video', 'page', 'link'] },
    { id: 'trove-capture-video-frame', title: bgT('menuCaptureVideoFrame', 'Capture Video Frame & Timestamp'), contexts: ['video', 'page'] },
    { id: 'trove-select', title: bgT('menuSelect', 'Box-Select Batch Download\u2026'), contexts: ['page', 'image', 'video'] },
    { id: 'trove-capture-region', title: bgT('menuCaptureRegion', 'Capture Region Screenshot\u2026'), contexts: ['page', 'image', 'video'] },
    { id: 'trove-capture-visible', title: bgT('menuCaptureVisible', 'Capture Visible Area'), contexts: ['page'] },
    { id: 'trove-capture-fullpage', title: bgT('menuCaptureFullPage', 'Capture Full Page (Scroll)'), contexts: ['page'] },
    { id: 'trove-bookmark', title: bgT('menuBookmark', 'Save Page Bookmark'), contexts: ['page'] },
    { id: 'trove-reader-markdown', title: bgT('menuReaderMarkdown', 'Save Clean Markdown (Reader)'), contexts: ['page'] },
    { id: 'trove-web-archive', title: bgT('menuWebArchive', 'Save Offline Web Archive'), contexts: ['page'] },
    { id: 'trove-extract-palette', title: bgT('menuExtractPalette', 'Extract Page Palette (6 Colors + CSS Vars)'), contexts: ['page'] },
    { id: 'trove-clip-selection', title: bgT('menuClipSelection', 'Clip Selection to Trove (Auto Text/Code/Prompt)'), contexts: ['selection'] },
    { id: 'trove-clip-code', title: bgT('menuClipCode', 'Clip Selection as Code Snippet'), contexts: ['selection'] },
    { id: 'trove-clip-prompt', title: bgT('menuClipPrompt', 'Clip Selection as Prompt Template'), contexts: ['selection'] }
  ];
}

const MENU_TAB_MESSAGES = {
  'trove-web-archive': 'trove:archive-page',
  'trove-reader-markdown': 'trove:reader-markdown',
  'trove-capture-fullpage': 'trove:capture-fullpage',
  'trove-extract-palette': 'trove:extract-palette',
  'trove-select': 'trove:select',
  'trove-capture-region': 'trove:capture-region'
};

let menusOn = null;
let menuSyncPromise = Promise.resolve();

function ensureMenus(force) {
  menuSyncPromise = menuSyncPromise.then(async function () {
    const c = await chrome.storage.local.get({ enabled: true });
    const want = c.enabled !== false;
    if (!force && menusOn === want) return want;
    await new Promise(function (res) {
      chrome.contextMenus.removeAll(function () { void chrome.runtime.lastError; res(); });
    });
    if (want) {
      const menus = getContextMenus();
      for (let i = 0; i < menus.length; i++) {
        await new Promise(function (res) {
          chrome.contextMenus.create(menus[i], function () { void chrome.runtime.lastError; res(); });
        });
      }
    }
    menusOn = want;
    return want;
  }).catch(function () { return menusOn; });
  return menuSyncPromise;
}

async function paintBadge() {
  const c = await chrome.storage.local.get({
    enabled: true,
    [QUEUE_STORAGE_KEY]: [],
    [QUEUE_FAILED_STORAGE_KEY]: []
  });
  const on = c.enabled !== false;
  const qLen = Array.isArray(c[QUEUE_STORAGE_KEY]) ? c[QUEUE_STORAGE_KEY].length : 0;
  const fLen = Array.isArray(c[QUEUE_FAILED_STORAGE_KEY]) ? c[QUEUE_FAILED_STORAGE_KEY].length : 0;
  if (!on) {
    chrome.action.setBadgeText({ text: bgT('badgeOffText', 'OFF') });
    chrome.action.setBadgeBackgroundColor({ color: '#868e96' });
    chrome.action.setTitle({ title: bgT('badgeOffTitle', 'Trove Collector: Off (click icon to enable)') });
  } else if (qLen > 0) {
    chrome.action.setBadgeText({ text: String(qLen > 99 ? '99+' : qLen) });
    chrome.action.setBadgeBackgroundColor({ color: fLen > 0 ? '#e06c65' : '#f0a04b' });
    chrome.action.setTitle({
      title: fLen > 0
        ? bgT('badgeQueueWithFailedTitle', 'Trove Collector: $1 pending, $2 failed in offline queue', [qLen, fLen])
        : bgT('badgeQueueTitle', 'Trove Collector: $1 pending in offline queue', [qLen])
    });
  } else if (fLen > 0) {
    chrome.action.setBadgeText({ text: '!' });
    chrome.action.setBadgeBackgroundColor({ color: '#e06c65' });
    chrome.action.setTitle({ title: bgT('badgeFailedOnlyTitle', 'Trove Collector: $1 failed in offline queue (click to view)', [fLen]) });
  } else {
    chrome.action.setBadgeText({ text: '' });
    chrome.action.setTitle({ title: bgT('actionDefaultTitle', 'Trove Collector (click icon to toggle)') });
  }
}

paintBadge();
pendingQueue.load().then(function (q) { return syncQueueAlarm(q.length); }).catch(function () {});

chrome.runtime.onInstalled.addListener(function () {
  menusOn = null;
  ensureMenus(true);
  paintBadge();
});

if (chrome.runtime.onStartup) {
  chrome.runtime.onStartup.addListener(function () {
    menusOn = null;
    ensureMenus(true);
    paintBadge();
  });
}

chrome.storage.onChanged.addListener(function (ch, area) {
  if (area !== 'local' || !ch) return;
  if (ch.enabled || ch[QUEUE_STORAGE_KEY] || ch[QUEUE_FAILED_STORAGE_KEY]) {
    if (ch.enabled) ensureMenus(false);
    paintBadge();
  }
  if (ch.host || ch.port || ch.token) {
    activePort = null;
    tagsCache.ts = 0;
  }
});

chrome.contextMenus.onClicked.addListener(function (info, tab) {
  if (!tab || tab.id == null) return;
  const id = info.menuItemId;
  if (id === 'trove-capture-visible') {
    handleCaptureVisible({}, tab).catch(function () {});
  } else if (id === 'trove-bookmark') {
    handleCollectBookmark({}, tab).catch(function () {});
  } else if (id === 'trove-clip-selection' || id === 'trove-clip-code' || id === 'trove-clip-prompt') {
    const forced = id === 'trove-clip-code' ? 'code_snippet' : (id === 'trove-clip-prompt' ? 'prompt_template' : null);
    handleCollectSelection(info, tab, forced).catch(function () {});
  } else if (id === 'trove-capture-video-frame') {
    sendTabMessage(tab.id, { type: 'trove:capture-video-frame', fromContext: true }).catch(function () {});
  } else if (id === 'trove-collect') {
    chrome.tabs.sendMessage(tab.id, {
      type: 'trove:context-collect',
      srcUrl: info.srcUrl || '',
      linkUrl: info.linkUrl || ''
    }, function () { void chrome.runtime.lastError; });
  } else if (MENU_TAB_MESSAGES[id]) {
    sendTabMessage(tab.id, { type: MENU_TAB_MESSAGES[id] }).catch(function () {});
  }
});
