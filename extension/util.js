/* Trove 采集 v2 —— content script 公共工具（经典脚本，零构建、无模块系统）
 * 职责：
 *   1) 与 background 通信、chrome.storage 读写；
 *   2) 媒体源降级链：站点适配器 → video → img（含 data:/blob:）→ canvas → inline SVG → background-image → 链接；
 *   3) Canvas / SVG / data: / blob: / 登录态受限图提取为 Base64 Blob 走 POST /api/collect/upload 兜底；
 *   4) 统一智能提交（自动分流 /api/collect 与 /api/collect/upload，兼容旧端优雅降级）；
 *   5) 接入 GET /api/tags 的通用标签自动补全组件（兼容 Shadow DOM 与普通弹窗）。
 */
(function () {
  'use strict';
  const T = (window.Trove = window.Trove || {});

  // 站点插件往这里塞钩子：function (el) -> {url, title, type, referer?, preferUpload?, annotation?, thumb?} | null
  T.sourceHooks = T.sourceHooks || [];
  T.siteAdapters = T.siteAdapters || Object.create(null);
  T.registerSite = function (name, meta) {
    if (name) T.siteAdapters[name] = meta || { installed: true };
  };

  T.send = function (msg) {
    return new Promise(function (resolve) {
      try {
        chrome.runtime.sendMessage(msg, function (r) {
          void chrome.runtime.lastError;   // 扩展重载时 lastError 会响，吞掉
          resolve(r || null);
        });
      } catch (e) { resolve(null); }
    });
  };
  T.storageGet = function (dflt) {
    return new Promise(function (res) {
      chrome.storage.local.get(dflt, function (r) { void chrome.runtime.lastError; res(r || dflt); });
    });
  };
  T.storageSet = function (obj) {
    return new Promise(function (res) {
      chrome.storage.local.set(obj, function () { void chrome.runtime.lastError; res(true); });
    });
  };
  // 采集结果的「话外音」：服务端拿原图失败、退回页面图时会写 notes（A4-03）。
  T.collectNote = function (d) {
    const ns = (d && d.notes) || [];
    return ns.length ? String(ns[0]) : '';
  };

  function abs(u) {
    try { return new URL(u, location.href).href; } catch (e) { return u; }
  }
  function isInlineMediaUri(u) {
    if (!u) return false;
    u = String(u).trim();
    return /^data:image\//i.test(u) || /^blob:/i.test(u);
  }
  // 服务端远端下载用的 URL 校验（排除 data:/blob:/javascript:）
  function usable(u) {
    if (!u) return false;
    u = String(u).trim();
    if (!u || u === 'none' || u === 'about:blank') return false;
    if (/^(data|blob|javascript|about|chrome|chrome-extension):/i.test(u)) return false;
    return true;
  }
  function pickSrcset(v) {
    if (!v) return '';
    const entries = String(v).split(',').map(function (s) {
      const parts = s.trim().split(/\s+/);
      const u = parts[0] || '';
      const desc = parts[1] || '';
      let score = 0;
      const mw = /^(\d+)w$/i.exec(desc);
      const mx = /^([\d.]+)x$/i.exec(desc);
      if (mw) score = parseInt(mw[1], 10);
      else if (mx) score = Math.round(parseFloat(mx[1]) * 1000);
      return { url: u, score: score };
    }).filter(function (e) { return !!e.url; });
    if (!entries.length) return '';
    entries.sort(function (a, b) { return a.score - b.score; });
    return entries[entries.length - 1].url;   // 取分辨率最高那张
  }
  function imgUrl(img) {
    if (!img) return '';
    const cands = [
      pickSrcset(img.getAttribute && img.getAttribute('srcset')),
      img.getAttribute && img.getAttribute('data-original'),
      img.getAttribute && img.getAttribute('data-src'),
      img.getAttribute && img.getAttribute('data-lazy-src'),
      img.getAttribute && img.getAttribute('data-actualsrc'),
      img.currentSrc,
      img.src
    ];
    for (let i = 0; i < cands.length; i++) if (usable(cands[i])) return abs(cands[i]);
    return '';
  }
  function rawImgInlineUrl(img) {
    if (!img) return '';
    const cands = [img.currentSrc, img.src];
    for (let i = 0; i < cands.length; i++) {
      if (isInlineMediaUri(cands[i])) return String(cands[i]).trim();
    }
    return '';
  }
  // 瀑布流封面常是 background-image 的 div —— 向上找 4 层
  function bgUrl(el, depth) {
    let n = el;
    for (let i = 0; i < depth && n && n.nodeType === 1; i++) {
      const v = getComputedStyle(n).backgroundImage || '';
      const m = /url\((['"]?)(.*?)\1\)/.exec(v);
      if (m && m[2]) {
        if (usable(m[2])) return { url: abs(m[2]), needUpload: false };
        if (isInlineMediaUri(m[2])) return { url: m[2].trim(), needUpload: true };
      }
      n = n.parentElement;
    }
    return null;
  }
  function anchorUrl(el) {
    const a = el.closest ? el.closest('a[href]') : null;
    if (!a) return '';
    const href = a.getAttribute('href') || '';
    if (/\.(jpe?g|png|webp|gif|avif|bmp|svg|mp4|mov|webm|m4v)([?#].*)?$/i.test(href)) return abs(href);
    return '';
  }
  function titleOf(el, img) {
    const cands = [];
    if (img) cands.push(img.alt);
    if (el && el.getAttribute) cands.push(el.getAttribute('title'), el.getAttribute('aria-label'));
    if (img && img.getAttribute) cands.push(img.getAttribute('title'));
    for (let i = 0; i < cands.length; i++) {
      const s = (cands[i] || '').trim();
      if (s) return s.slice(0, 120);
    }
    const a = el && el.closest ? el.closest('a[href]') : null;
    if (a) {
      const s = (a.textContent || '').replace(/\s+/g, ' ').trim();
      if (s) return s.slice(0, 120);
    }
    return (document.title || 'image').slice(0, 120);
  }
  function elementRectLargeEnough(el, minPx) {
    if (!el || !el.getBoundingClientRect) return false;
    try {
      const r = el.getBoundingClientRect();
      return r.width >= minPx && r.height >= minPx;
    } catch (e) { return false; }
  }

  // D8 取图源降级链：站点钩子 → video → img（远端/inline）→ canvas → inline SVG → background-image → 链接
  T.resolveSource = function (el) {
    if (!el || el.nodeType !== 1) return null;
    for (let i = 0; i < T.sourceHooks.length; i++) {
      let r = null;
      try { r = T.sourceHooks[i](el); } catch (e) { r = null; }
      if (r && (usable(r.url) || r.needUpload || isInlineMediaUri(r.url))) {
        const inline = isInlineMediaUri(r.url);
        return {
          url: inline ? String(r.url).trim() : abs(r.url),
          thumb: r.thumb || '',
          title: (r.title || titleOf(el, null)),
          type: r.type || 'image',
          pageUrl: r.pageUrl || location.href,
          referer: r.referer || '',
          annotation: r.annotation || '',
          preferUpload: !!r.preferUpload,
          needUpload: !!(r.needUpload || inline),
          el: r.el || el
        };
      }
    }
    const video = el.tagName === 'VIDEO' ? el : (el.closest ? el.closest('video') : null);
    if (video) {
      const u = usable(video.currentSrc) ? video.currentSrc : (usable(video.src) ? video.src : '');
      if (u) return { url: abs(u), title: titleOf(el, null), type: 'video', el: video };
    }
    const img = el.tagName === 'IMG' ? el : (el.querySelector ? el.querySelector('img') : null);
    if (img) {
      const u = imgUrl(img);
      if (u) return { url: u, thumb: img.currentSrc || img.src || '', title: titleOf(el, img), type: 'image', el: img };
      const inl = rawImgInlineUrl(img);
      if (inl) return { url: inl, thumb: inl, title: titleOf(el, img), type: 'image', needUpload: true, el: img };
    }
    const aimg = el.closest ? el.closest('img') : null;
    if (aimg) {
      const u = imgUrl(aimg);
      if (u) return { url: u, thumb: aimg.currentSrc || aimg.src || '', title: titleOf(el, aimg), type: 'image', el: aimg };
      const inl = rawImgInlineUrl(aimg);
      if (inl) return { url: inl, thumb: inl, title: titleOf(el, aimg), type: 'image', needUpload: true, el: aimg };
    }
    const canvas = el.tagName === 'CANVAS' ? el : (el.closest ? el.closest('canvas') : null);
    if (canvas && canvas.width > 0 && canvas.height > 0 && elementRectLargeEnough(canvas, 32)) {
      return {
        url: 'canvas://' + location.hostname + '/' + canvas.width + 'x' + canvas.height,
        title: titleOf(canvas, null),
        type: 'canvas',
        needUpload: true,
        el: canvas
      };
    }
    const svg = (el.tagName && el.tagName.toLowerCase() === 'svg') ? el : (el.closest ? el.closest('svg') : null);
    if (svg && elementRectLargeEnough(svg, 32)) {
      return {
        url: 'svg://' + location.hostname + '/' + Math.round(svg.getBoundingClientRect().width) + 'x' + Math.round(svg.getBoundingClientRect().height),
        title: titleOf(svg, null),
        type: 'svg',
        needUpload: true,
        el: svg
      };
    }
    const bg = bgUrl(el, 4);
    if (bg) {
      return {
        url: bg.url,
        thumb: bg.needUpload ? bg.url : '',
        title: titleOf(el, null),
        type: 'image',
        needUpload: !!bg.needUpload,
        el: el
      };
    }
    const a = anchorUrl(el);
    if (a) return { url: a, title: titleOf(el, null), type: 'image', el: el };
    return null;
  };

  // 给站点插件用的公开入口
  T.imageUrlOf = imgUrl;
  T.titleOf = titleOf;
  T.usableUrl = usable;
  T.pickSrcset = pickSrcset;
  T.isInlineMediaUri = isInlineMediaUri;
  T.biggestImage = function (root) {
    if (!root || !root.querySelectorAll) return null;
    const imgs = root.querySelectorAll('img');
    let best = null, bestA = 0;
    for (let i = 0; i < imgs.length; i++) {
      const im = imgs[i];
      let a = (im.naturalWidth || 0) * (im.naturalHeight || 0);
      if (!a) {
        const b = im.getBoundingClientRect();
        a = b.width * b.height;
      }
      if (a > bestA) { bestA = a; best = im; }
    }
    return best;
  };

  // ---------------- Canvas / SVG / data: / blob: / 登录态图 → Base64 提取 ----------------
  function utf8ToBase64(str) {
    const bytes = new TextEncoder().encode(str);
    let bin = '';
    const chunk = 0x8000;
    for (let i = 0; i < bytes.length; i += chunk) {
      bin += String.fromCharCode.apply(null, bytes.subarray(i, i + chunk));
    }
    return btoa(bin);
  }
  function extFromMime(mime) {
    const m = String(mime || '').toLowerCase().split(';')[0].trim();
    if (m === 'image/jpeg' || m === 'image/jpg') return '.jpg';
    if (m === 'image/webp') return '.webp';
    if (m === 'image/gif') return '.gif';
    if (m === 'image/avif') return '.avif';
    if (m === 'image/svg+xml') return '.svg';
    if (m === 'image/bmp') return '.bmp';
    if (m === 'image/heic') return '.heic';
    return '.png';
  }
  function safeFile(title, ext) {
    const stem = String(title || 'image').replace(/[\\/:*?"<>|\x00-\x1f]/g, '_').replace(/\s+/g, ' ').trim().slice(0, 80) || 'image';
    return stem + (ext || '.png');
  }
  function blobToDataUrl(blob) {
    return new Promise(function (resolve, reject) {
      const fr = new FileReader();
      fr.onload = function () { resolve(String(fr.result || '')); };
      fr.onerror = function () { reject(new Error(T.t('errBlobRead', 'Failed to read image Blob'))); };
      fr.readAsDataURL(blob);
    });
  }
  function parseDataUri(uri) {
    const m = /^data:([^;,]+)?(;base64)?,(.*)$/is.exec(String(uri || ''));
    if (!m) return null;
    const mime = (m[1] || 'image/png').toLowerCase();
    const isB64 = !!m[2];
    const body = m[3] || '';
    if (isB64) {
      return { mimeType: mime, dataBase64: body };
    }
    try {
      const decoded = decodeURIComponent(body);
      return { mimeType: mime, dataBase64: utf8ToBase64(decoded) };
    } catch (e) {
      return null;
    }
  }
  function drawImgToDataUrl(img) {
    if (!img || !img.naturalWidth || !img.naturalHeight) return null;
    try {
      const cv = document.createElement('canvas');
      cv.width = img.naturalWidth;
      cv.height = img.naturalHeight;
      const cx = cv.getContext('2d');
      cx.drawImage(img, 0, 0);
      return cv.toDataURL('image/png');
    } catch (e) {
      return null;
    }
  }
  function serializeSvgNode(svg) {
    const clone = svg.cloneNode(true);
    if (!clone.getAttribute('xmlns')) clone.setAttribute('xmlns', 'http://www.w3.org/2000/svg');
    const r = svg.getBoundingClientRect();
    if (!clone.getAttribute('width') && r.width > 0) clone.setAttribute('width', String(Math.round(r.width)));
    if (!clone.getAttribute('height') && r.height > 0) clone.setAttribute('height', String(Math.round(r.height)));
    return new XMLSerializer().serializeToString(clone);
  }

  T.extractUploadPayload = async function (src) {
    if (!src) throw new Error(T.t('errInvalidMedia', 'Invalid media source'));
    const title = src.title || document.title || 'image';

    if (src.type === 'canvas' && src.el && typeof src.el.toDataURL === 'function') {
      let du;
      try { du = src.el.toDataURL('image/png'); }
      catch (e) { throw new Error(T.t('errCanvasCrossOrigin', 'Canvas is cross-origin restricted — use Region Screenshot instead')); }
      const p = parseDataUri(du);
      return {
        dataBase64: p.dataBase64,
        mimeType: 'image/png',
        filename: safeFile(title, '.png'),
        title: title,
        pageUrl: src.pageUrl || location.href,
        sourceUrl: '',
        annotation: src.annotation || '',
        kind: 'canvas'
      };
    }

    if (src.type === 'svg' && src.el) {
      const xml = serializeSvgNode(src.el);
      return {
        dataBase64: utf8ToBase64(xml),
        mimeType: 'image/svg+xml',
        filename: safeFile(title, '.svg'),
        title: title,
        pageUrl: src.pageUrl || location.href,
        sourceUrl: '',
        annotation: src.annotation || '',
        kind: 'svg'
      };
    }

    if (/^data:/i.test(src.url || '')) {
      const p = parseDataUri(src.url);
      if (!p) throw new Error(T.t('errParseDataImage', 'Unable to parse data: image'));
      return {
        dataBase64: p.dataBase64,
        mimeType: p.mimeType,
        filename: safeFile(title, extFromMime(p.mimeType)),
        title: title,
        pageUrl: src.pageUrl || location.href,
        sourceUrl: '',
        annotation: src.annotation || '',
        kind: 'inline'
      };
    }

    // http(s): prefer MV3 background SW fetch (host_permissions bypasses page CORS/CORB),
    // then fall back to page-context fetch / canvas draw.
    if (/^https?:/i.test(src.url || '')) {
      try {
        const bg = await T.send({
          type: 'FETCH_IMAGE_DATA',
          url: src.url,
          referer: src.referer || location.href
        });
        if (bg && bg.ok && bg.dataUrl) {
          const p = parseDataUri(bg.dataUrl);
          if (p) {
            const mime = bg.mime || p.mimeType || 'image/png';
            return {
              dataBase64: p.dataBase64,
              mimeType: mime,
              filename: safeFile(title, extFromMime(mime)),
              title: title,
              pageUrl: src.pageUrl || location.href,
              sourceUrl: src.url,
              annotation: src.annotation || '',
              kind: 'upload'
            };
          }
        }
      } catch (e) {}
    }

    // blob: or fallback http(s): fetch in page context (with site cookies & real Referer)
    if (/^(blob|https?):/i.test(src.url || '')) {
      try {
        const resp = await fetch(src.url, { credentials: 'include' });
        if (resp.ok) {
          const blob = await resp.blob();
          if (blob && blob.size > 0 && blob.size <= 15 * 1024 * 1024) {
            const du = await blobToDataUrl(blob);
            const p = parseDataUri(du);
            if (p) {
              const mime = blob.type || p.mimeType || 'image/png';
              return {
                dataBase64: p.dataBase64,
                mimeType: mime,
                filename: safeFile(title, extFromMime(mime)),
                title: title,
                pageUrl: src.pageUrl || location.href,
                sourceUrl: /^https?:/i.test(src.url) ? src.url : '',
                annotation: src.annotation || '',
                kind: /^blob:/i.test(src.url) ? 'blob' : 'upload'
              };
            }
          }
        }
      } catch (e) {}

      // Fallback: draw already-loaded <img> element to canvas if CORS-clean
      const imgEl = src.el && src.el.tagName === 'IMG' ? src.el : null;
      const du = drawImgToDataUrl(imgEl);
      if (du) {
        const p = parseDataUri(du);
        if (p) {
          return {
            dataBase64: p.dataBase64,
            mimeType: 'image/png',
            filename: safeFile(title, '.png'),
            title: title,
            pageUrl: src.pageUrl || location.href,
            sourceUrl: /^https?:/i.test(src.url) ? src.url : '',
            annotation: src.annotation || '',
            kind: 'upload'
          };
        }
      }
    }
    throw new Error(T.t('errExtractImage', 'Unable to extract image data (cross-origin or expired) — try Region Screenshot'));
  };

  // ---------------- 智能统一采集提交（URL /api/collect + Blob /api/collect/upload 自动分流与兜底） ----------------
  T.submitSmartCollect = async function (items, folderId, tags, opts) {
    opts = opts || {};
    const onProgress = typeof opts.onProgress === 'function' ? opts.onProgress : null;
    const remoteItems = [];
    const uploadItems = [];
    for (let i = 0; i < items.length; i++) {
      const it = items[i];
      if (!it) continue;
      if (it.needUpload || it.preferUpload || isInlineMediaUri(it.url) || it.type === 'canvas' || it.type === 'svg') {
        uploadItems.push(it);
      } else if (usable(it.url)) {
        remoteItems.push(it);
      }
    }

    const total = remoteItems.length + uploadItems.length;
    let done = 0;
    let imported = 0;
    let skipped = [];
    let notes = [];
    let queued = false;
    let queueLength = 0;
    let lastError = '';
    let unsupported = false;

    function reportProgress() {
      if (!onProgress) return;
      try {
        onProgress({ done: Math.min(done, total), total: total, imported: imported, skipped: skipped.length });
      } catch (e) {}
    }

    function mapRemotePayload(list) {
      return list.map(function (s) {
        const obj = { url: s.url, title: s.title, pageUrl: s.pageUrl || location.href, type: s.type || 'image' };
        if (s.referer) obj.referer = s.referer;
        if (s.annotation) {
          const ann = String(s.annotation).trim();
          if (ann) obj.annotation = ann;
        }
        return obj;
      });
    }

    reportProgress();

    // 1) Remote URLs via /api/collect (with automatic SW/page Blob upload fallback on 401/403 login-gated CDN)
    if (remoteItems.length) {
      const chunkSize = (onProgress && remoteItems.length > 8) ? 5 : remoteItems.length;
      for (let start = 0; start < remoteItems.length; start += chunkSize) {
        const chunk = remoteItems.slice(start, start + chunkSize);
        const r = await T.send({
          type: 'collect',
          items: mapRemotePayload(chunk),
          folderId: folderId || null,
          tags: tags || []
        });
        if (r && r.ok) {
          const d = (r.data && r.data.data) || {};
          imported += d.imported || 0;
          const rSkipped = Array.isArray(d.skipped) ? d.skipped : [];
          if (Array.isArray(d.notes)) notes = notes.concat(d.notes);

          // Retry login-gated / hotlink-blocked (401/403) remote items via SW/page Blob upload!
          const byUrl = Object.create(null);
          for (let i = 0; i < chunk.length; i++) byUrl[chunk[i].url] = chunk[i];
          let retried = 0;
          for (let i = 0; i < rSkipped.length; i++) {
            const sk = rSkipped[i];
            const reason = String((sk && sk.reason) || '');
            const orig = sk && sk.url ? byUrl[sk.url] : null;
            if (orig && (orig.preferUpload || /\b(401|403|forbidden|unauthorized|拒绝)\b/i.test(reason))) {
              uploadItems.push(orig);
              retried++;
            } else {
              skipped.push(sk);
            }
          }
          done += Math.max(0, chunk.length - retried);
        } else if (r && r.queued) {
          queued = true;
          queueLength = r.queueLength || queueLength;
          lastError = r.error || lastError;
          done += chunk.length;
        } else {
          const d = (r && r.data) || {};
          lastError = (r && r.error) || d.message || ('HTTP ' + (r && r.status));
          done += chunk.length;
        }
        reportProgress();
      }
    }

    // 2) preferUpload / Inline / Canvas / SVG / Blob / Login-gated items via SW FETCH_IMAGE_DATA -> POST /api/collect/upload
    const fallbackRemoteItems = [];
    for (let i = 0; i < uploadItems.length; i++) {
      const src = uploadItems[i];
      let up = null;
      try {
        up = await T.extractUploadPayload(src);
      } catch (e) {
        if (src.preferUpload && !src.needUpload && usable(src.url)) {
          fallbackRemoteItems.push(src);
          continue;
        }
        const msg = String((e && e.message) || e);
        skipped.push({ url: src.url || src.title, reason: msg });
        lastError = msg;
        done++;
        reportProgress();
        continue;
      }

      try {
        up.folderId = folderId || null;
        up.tags = tags || [];
        const r = await T.send(Object.assign({ type: 'uploadBlob' }, up));
        if (r && r.ok) {
          const d = (r.data && r.data.data) || {};
          const cnt = typeof d.count === 'number' ? d.count : (Array.isArray(d.imported) ? d.imported.length : (d.imported || 1));
          imported += cnt;
        } else if (r && r.queued) {
          queued = true;
          queueLength = r.queueLength || queueLength;
          lastError = r.error || lastError;
        } else {
          if (r && r.unsupported) unsupported = true;
          const msg = (r && r.error) || ((r && r.data && r.data.message) || T.t('errUploadFailed', 'Upload failed'));
          skipped.push({ url: src.url || src.title, reason: msg });
          lastError = msg;
        }
      } catch (e) {
        const msg = String((e && e.message) || e);
        skipped.push({ url: src.url || src.title, reason: msg });
        lastError = msg;
      }
      done++;
      reportProgress();
    }

    // 3) Fallback to /api/collect (with explicit Referer) if a preferUpload item could not be fetched in browser
    if (fallbackRemoteItems.length) {
      const r = await T.send({
        type: 'collect',
        items: mapRemotePayload(fallbackRemoteItems),
        folderId: folderId || null,
        tags: tags || []
      });
      if (r && r.ok) {
        const d = (r.data && r.data.data) || {};
        imported += d.imported || 0;
        if (Array.isArray(d.skipped)) skipped = skipped.concat(d.skipped);
        if (Array.isArray(d.notes)) notes = notes.concat(d.notes);
      } else if (r && r.queued) {
        queued = true;
        queueLength = r.queueLength || queueLength;
        lastError = r.error || lastError;
      } else {
        const d = (r && r.data) || {};
        const msg = (r && r.error) || d.message || ('HTTP ' + (r && r.status));
        lastError = msg;
        for (let i = 0; i < fallbackRemoteItems.length; i++) {
          skipped.push({ url: fallbackRemoteItems[i].url, reason: msg });
        }
      }
      done += fallbackRemoteItems.length;
      reportProgress();
    }

    const ok = imported > 0 || (skipped.length > 0 && !lastError && !queued);
    return {
      ok: ok,
      imported: imported,
      skipped: skipped,
      notes: notes,
      queued: queued,
      queueLength: queueLength,
      unsupported: unsupported,
      error: imported > 0 ? '' : lastError
    };
  };

  T.utf8ToBase64 = utf8ToBase64;
  T.safeFile = safeFile;

  // ---------------- 页面元信息（网页书签采集） ----------------
  T.collectPageMeta = function () {
    function metaContent(sel) {
      const el = document.querySelector(sel);
      return el ? String(el.getAttribute('content') || '').trim() : '';
    }
    const canonicalEl = document.querySelector('link[rel="canonical"]');
    const canonical = canonicalEl && canonicalEl.href ? canonicalEl.href : location.href;
    const ogImg = metaContent('meta[property="og:image"]') ||
      metaContent('meta[name="twitter:image"]') ||
      metaContent('meta[property="og:image:secure_url"]');
    return {
      ok: true,
      title: (metaContent('meta[property="og:title"]') || document.title || location.hostname).slice(0, 120),
      url: canonical,
      description: (metaContent('meta[property="og:description"]') || metaContent('meta[name="description"]')).slice(0, 300),
      ogImage: ogImg ? abs(ogImg) : ''
    };
  };

  // ---------------- 选中文本/代码/Prompt 摘录元信息 ----------------
  T.collectSelectionMeta = function (fallbackText) {
    let text = '';
    let anchorNode = null;
    try {
      const sel = window.getSelection ? window.getSelection() : null;
      if (sel && sel.rangeCount > 0) {
        text = String(sel.toString() || '');
        anchorNode = sel.anchorNode;
      }
    } catch (e) {}
    if (!text.trim() && fallbackText) text = String(fallbackText);
    text = text.trim();

    let el = anchorNode && anchorNode.nodeType === 1
      ? anchorNode
      : (anchorNode && anchorNode.parentElement ? anchorNode.parentElement : null);
    const codeHost = el && el.closest ? el.closest('pre, code, .hljs, .monaco-editor, .cm-content, .CodeMirror') : null;
    let codeLang = '';
    if (codeHost) {
      const cls = String(codeHost.className || '') + ' ' +
        String((codeHost.parentElement && codeHost.parentElement.className) || '');
      const m = /\b(?:language|lang)-([a-z0-9_+#.-]+)\b/i.exec(cls);
      if (m && m[1]) codeLang = m[1].toLowerCase();
    }

    let detectedKind = 'markdown_note';
    if (codeHost || /^(?:import |export |const |let |var |function |class |def |fn |pub fn |struct |enum |interface |SELECT |#include )/m.test(text)) {
      detectedKind = 'code_snippet';
    } else if (/\{\{\s*[A-Za-z0-9_\-\u4e00-\u9fff]+\s*\}\}|(?:^|\n)(?:System|Prompt|Negative prompt|Role)\s*:/i.test(text)) {
      detectedKind = 'prompt_template';
    }

    const firstLine = text.split(/\r?\n/)[0].replace(/\s+/g, ' ').trim();
    const baseTitle = firstLine ? firstLine.slice(0, 64) : (document.title || location.hostname || T.t('tagClip', 'clip'));
    return {
      ok: !!text,
      text: text,
      detectedKind: detectedKind,
      codeLang: codeLang,
      title: baseTitle,
      pageTitle: (document.title || location.hostname || '').slice(0, 120),
      pageUrl: location.href
    };
  };

  // ---------------- 通用标签自动补全（接入 GET /api/tags，核心逻辑复用 shared.js） ----------------
  const SHARED = window.TroveShared || null;
  T.t = (SHARED && SHARED.t) || T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };
  T.parseTagStr = SHARED && SHARED.parseTagStr
    ? SHARED.parseTagStr
    : function (str) { return String(str || '').split(/[,，]/).map(function (s) { return s.trim(); }).filter(Boolean); };

  let cachedTags = null;
  let cachedTagsTs = 0;

  async function fetchTagSuggestions() {
    const now = Date.now();
    if (cachedTags && (now - cachedTagsTs) < 25000) return cachedTags;
    const r = await T.send({ type: 'tags' });
    if (r && r.ok && Array.isArray(r.tags)) {
      cachedTags = r.tags;
      cachedTagsTs = now;
      return cachedTags;
    }
    return cachedTags || [];
  }

  T.attachTagAutocomplete = function (inputEl, rootNode) {
    if (!SHARED || !SHARED.attachTagAutocomplete) return null;
    return SHARED.attachTagAutocomplete(inputEl, {
      rootNode: rootNode,
      getTags: fetchTagSuggestions,
      maxScan: 24,
      maxShow: 8,
      dispatchChange: true
    });
  };

  // ---------------- 声明式站点高画质适配器工厂（14 站共用） ----------------
  function firstText(root, sels) {
    if (!root || !sels) return '';
    const list = Array.isArray(sels) ? sels : [sels];
    for (let i = 0; i < list.length; i++) {
      const el = root.querySelector(list[i]);
      if (!el) continue;
      const t = String(el.textContent || '').replace(/\s+/g, ' ').trim();
      if (t) return t;
    }
    return '';
  }

  function extractSiteMeta(cfg, card, img) {
    let title = (cfg && cfg.titleFromAlt && img && img.alt) ? String(img.alt).trim() : '';
    let author = '';
    let pageUrl = location.href;
    if (card && cfg) {
      if (cfg.linkSel) {
        const a = (card.tagName === 'A' && card.matches && card.matches(cfg.linkSel))
          ? card
          : card.querySelector(cfg.linkSel);
        if (a && a.href) pageUrl = a.href;
      }
      if (!title && cfg.titleSel) title = firstText(card, cfg.titleSel);
      if (cfg.authorSel) author = firstText(card, cfg.authorSel);
    }
    if (!title && cfg && cfg.docTitleSel) title = firstText(document, cfg.docTitleSel);
    if (!author && cfg && cfg.docAuthorSel) author = firstText(document, cfg.docAuthorSel);
    const out = (title && author && title.indexOf(author) < 0) ? (title + '_' + author) : (title || author);
    return { title: out.replace(/\s+/g, ' ').trim().slice(0, 120), pageUrl: pageUrl };
  }

  T.defineSiteAdapter = function (spec) {
    if (!spec || !spec.id || !spec.hosts || !spec.hosts.test(location.hostname)) return false;
    const flag = spec.flag || (spec.id + 'Installed');
    if (T[flag]) return false;
    T[flag] = true;
    if (T.registerSite) T.registerSite(spec.id, { host: location.hostname });

    T.sourceHooks.push(function (el) {
      let card = null;
      if (spec.card && el && el.closest) {
        try { card = el.closest(spec.card); } catch (e) { card = null; }
      }
      if (spec.requireCard && !card) return null;
      const img = (el && el.tagName === 'IMG') ? el : (card ? T.biggestImage(card) : null);
      if (!img) return null;
      let raw = '';
      if (spec.preferSrcset) {
        const srcsetHi = pickSrcset(img.getAttribute && img.getAttribute('srcset'));
        raw = (srcsetHi && usable(srcsetHi)) ? srcsetHi : imgUrl(img);
      } else {
        raw = imgUrl(img);
      }
      if (!raw) return null;
      if (spec.urlMatch && !spec.urlMatch.test(raw)) return null;
      if (spec.urlReject && spec.urlReject.test(raw)) return null;
      const hi = spec.upgradeUrl ? spec.upgradeUrl(raw, el, card) : raw;
      const meta = spec.metaOf
        ? spec.metaOf(card, img, el)
        : (spec.meta ? extractSiteMeta(spec.meta, card, img) : null);
      const res = {
        url: hi,
        thumb: img.currentSrc || img.src || raw,
        title: (meta && meta.title) || titleOf(img, img),
        pageUrl: (meta && meta.pageUrl) || location.href,
        type: 'image',
        el: img
      };
      if (spec.referer) res.referer = spec.referer;
      if (meta && meta.annotation) res.annotation = meta.annotation;
      if (spec.preferUpload) res.preferUpload = true;
      return res;
    });

    if (spec.mark && T.watchCollectables) {
      T.watchCollectables(function () {
        const nodes = document.querySelectorAll(spec.mark);
        for (let i = 0; i < nodes.length; i++) {
          if (!nodes[i].hasAttribute('data-trove-collectable')) {
            nodes[i].setAttribute('data-trove-collectable', '');
          }
        }
      }, spec.watchDelay || 300);
    }
    return true;
  };

  // ---------------- 全屏矩形框选浮层（select.js 与 capture.js 共用） ----------------
  T.startRectOverlay = function (opts) {
    opts = opts || {};
    const z = opts.zIndex || 2147483645;
    const state = { on: true, down: false, x0: 0, y0: 0 };

    const layer = document.createElement('div');
    if (opts.layerId) layer.id = opts.layerId;
    layer.style.cssText = 'position:fixed;left:0;top:0;right:0;bottom:0;z-index:' + z +
      ';cursor:crosshair;background:' + (opts.layerBg || 'rgba(0,0,0,0.03)');

    const box = document.createElement('div');
    if (opts.boxId) box.id = opts.boxId;
    box.style.cssText = 'position:fixed;display:none;z-index:' + (z + 1) + ';' +
      (opts.boxCss || 'border:2px dashed rgb(240,160,75);background:rgba(240,160,75,0.12)') + ';pointer-events:none';

    let badge = null;
    if (opts.showBadge) {
      badge = document.createElement('div');
      if (opts.badgeId) badge.id = opts.badgeId;
      badge.style.cssText = 'position:fixed;display:none;z-index:' + (z + 2) +
        ';padding:3px 7px;border-radius:6px;background:#1b1d22;color:#f5c48b;border:1px solid #4a505b;' +
        'font:600 11px/1.2 -apple-system,system-ui,sans-serif;pointer-events:none;font-variant-numeric:tabular-nums';
    }

    function stop() {
      if (!state.on) return;
      state.on = false;
      state.down = false;
      if (layer.parentNode) layer.parentNode.removeChild(layer);
      if (box.parentNode) box.parentNode.removeChild(box);
      if (badge && badge.parentNode) badge.parentNode.removeChild(badge);
      window.removeEventListener('keydown', onKey, true);
      if (typeof opts.onStop === 'function') opts.onStop();
    }

    function onKey(e) {
      if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        stop();
      }
    }

    function draw(x, y) {
      const l = Math.min(state.x0, x);
      const t = Math.min(state.y0, y);
      const w = Math.abs(x - state.x0);
      const h = Math.abs(y - state.y0);
      box.style.left = l + 'px';
      box.style.top = t + 'px';
      box.style.width = w + 'px';
      box.style.height = h + 'px';
      if (badge) {
        badge.style.display = 'block';
        badge.textContent = Math.round(w) + ' \u00d7 ' + Math.round(h) + ' px';
        badge.style.left = Math.min(window.innerWidth - 110, Math.max(8, l)) + 'px';
        badge.style.top = (t >= 30 ? (t - 28) : (t + h + 6)) + 'px';
      }
    }

    layer.addEventListener('pointerdown', function (e) {
      if (e.button !== 0) return;
      state.down = true;
      state.x0 = e.clientX;
      state.y0 = e.clientY;
      box.style.display = 'block';
      draw(e.clientX, e.clientY);
      e.preventDefault();
      e.stopPropagation();
    }, true);

    layer.addEventListener('pointermove', function (e) {
      if (!state.down) return;
      draw(e.clientX, e.clientY);
      if (e.cancelable) e.preventDefault();
    }, true);

    layer.addEventListener('pointerup', function (e) {
      if (!state.down) return;
      state.down = false;
      const rect = {
        left: Math.min(state.x0, e.clientX),
        top: Math.min(state.y0, e.clientY),
        right: Math.max(state.x0, e.clientX),
        bottom: Math.max(state.y0, e.clientY)
      };
      stop();
      if (typeof opts.onSelect === 'function') opts.onSelect(rect, e);
    }, true);

    document.documentElement.appendChild(layer);
    document.documentElement.appendChild(box);
    if (badge) document.documentElement.appendChild(badge);
    window.addEventListener('keydown', onKey, true);
    return { stop: stop };
  };

  // ---------------- 总开关（工具条图标里的 popup.html） ----------------
  T.enabled = true;
  T.disabledHooks = [];
  T.enabledHooks = [];
  T.onDisabled = function (fn) {
    if (typeof fn !== 'function') return;
    T.disabledHooks.push(fn);
    if (!T.enabled) {
      try { fn(); } catch (e) {}
    }
  };
  T.onEnabled = function (fn) {
    if (typeof fn !== 'function') return;
    T.enabledHooks.push(fn);
  };
  T.watchCollectables = function (markFn, delayMs) {
    if (typeof markFn !== 'function') return null;
    const ms = (typeof delayMs === 'number' && delayMs >= 0) ? delayMs : 300;
    let timer = 0;
    let active = false;
    function runMark() {
      if (!T.enabled) return;
      try { markFn(); } catch (e) {}
    }
    function schedule() {
      if (!T.enabled || timer) return;
      timer = setTimeout(function () { timer = 0; runMark(); }, ms);
    }
    const obs = new MutationObserver(schedule);
    function connect() {
      if (active || !document.documentElement) return;
      active = true;
      runMark();
      obs.observe(document.documentElement, { childList: true, subtree: true });
    }
    function disconnect() {
      if (timer) { clearTimeout(timer); timer = 0; }
      if (!active) return;
      active = false;
      obs.disconnect();
    }
    if (T.enabled) connect();
    T.onDisabled(disconnect);
    T.onEnabled(connect);
    return { connect: connect, disconnect: disconnect, observer: obs };
  };
  function applyEnabled(v) {
    const on = v !== false;
    if (on === T.enabled) return;
    T.enabled = on;
    const hooks = on ? T.enabledHooks : T.disabledHooks;
    for (let i = 0; i < hooks.length; i++) {
      try { hooks[i](); } catch (e) {}
    }
  }
  T.storageGet({ enabled: true }).then(function (r) { applyEnabled(r.enabled); });
  try {
    chrome.storage.onChanged.addListener(function (ch, area) {
      if (area === 'local' && ch && ch.enabled) applyEnabled(ch.enabled.newValue);
    });
  } catch (e) {}
})();
