/* Trove 采集 v3 —— SingleFile-Lite 离线网页归档器（纯原生 ES，零构建）
 * 职责：
 *   1) 克隆当前页面 DOM，内联同源 CSS 样式表与可视区域图片/画布 DataURI；
 *   2) 出站前强制剥离全部 <script> / <iframe> / <object> / <embed>、全部 on* 事件属性与 javascript: URI；
 *   3) 严格遵守 12 MiB 硬体积预算（超限时自动剔除最大内联图回退轻量骨架）；
 *   4) 搭配首屏截图直传 POST /api/collect/upload（kind: 'web_archive', mimeType: 'text/html'）。
 */
(function () {
  'use strict';
  const T = (window.Trove = window.Trove || {});

  const MAX_ARCHIVE_BYTES = 12 * 1024 * 1024;
  const MAX_INLINED_IMAGE_BUDGET = 10 * 1024 * 1024;
  const MAX_SINGLE_IMAGE_BYTES = 1800 * 1024;
  const MAX_INLINED_IMAGES = 100;
  const MAX_CSS_BYTES = 1536 * 1024;
  const CROSS_ORIGIN_FETCH_TIMEOUT_MS = 2200;
  const FETCH_CONCURRENCY = 6;

  function buildArchiveCsp(opts) {
    opts = opts || {};
    const imgSrc = opts.hasExternalImages ? 'data: trove-sandbox: https: http:' : 'data: trove-sandbox:';
    const styleSrc = opts.hasExternalStyles ? "'unsafe-inline' trove-sandbox: https: http:" : "'unsafe-inline' trove-sandbox:";
    const fontSrc = opts.hasExternalStyles ? 'data: trove-sandbox: https: http:' : 'data: trove-sandbox:';
    return "default-src 'none'; img-src " + imgSrc + '; style-src ' + styleSrc + '; ' +
      'font-src ' + fontSrc + "; script-src 'none'; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none';";
  }

  function resolveAbsUrl(raw, baseHref) {
    const s = String(raw || '').trim();
    if (!s) return '';
    try {
      return new URL(s, baseHref || location.href).href;
    } catch (e) {
      return s;
    }
  }

  function rewriteCssRelativeUrls(cssText, sheetBaseHref) {
    if (!cssText || !sheetBaseHref) return cssText || '';
    return String(cssText).replace(/url\(\s*(['"]?)([^)'"]+)\1\s*\)/gi, function (match, quote, rawUrl) {
      const u = String(rawUrl || '').trim();
      if (!u || /^(data:|blob:|https?:|#|about:)/i.test(u)) return match;
      const abs = resolveAbsUrl(u, sheetBaseHref);
      if (!abs || isDangerousUri(abs)) return match;
      const q = quote || '"';
      return 'url(' + q + abs + q + ')';
    });
  }

  function sanitizeCssBlock(cssText, sheetBaseHref) {
    if (!cssText) return '';
    let out = String(cssText).replace(/^\s*@import\b[^;\n]*;?/gim, '');
    if (sheetBaseHref) out = rewriteCssRelativeUrls(out, sheetBaseHref);
    return out.replace(/<\/style/gi, '<\\/style');
  }

  async function fetchTextWithTimeout(url, timeoutMs) {
    const ac = new AbortController();
    const timer = setTimeout(function () { ac.abort(); }, timeoutMs || CROSS_ORIGIN_FETCH_TIMEOUT_MS);
    try {
      const resp = await fetch(url, { credentials: 'omit', signal: ac.signal });
      if (!resp.ok) return '';
      return await resp.text();
    } catch (e) {
      return '';
    } finally {
      clearTimeout(timer);
    }
  }

  async function runPool(items, concurrency, worker) {
    let cursor = 0;
    const n = Math.min(concurrency || FETCH_CONCURRENCY, items.length);
    const workers = [];
    for (let w = 0; w < n; w++) {
      workers.push((async function () {
        while (cursor < items.length) {
          const idx = cursor++;
          await worker(items[idx], idx);
        }
      })());
    }
    await Promise.all(workers);
  }

  function byteLengthUtf8(str) {
    try {
      return new TextEncoder().encode(str).length;
    } catch (e) {
      return str.length * 2;
    }
  }

  function escapeAttr(str) {
    return String(str || '')
      .replace(/&/g, '&amp;')
      .replace(/"/g, '&quot;')
      .replace(/</g, '&lt;')
      .replace(/>/g, '&gt;');
  }

  function isDangerousUri(val) {
    const cleaned = String(val || '').replace(/[\u0000-\u0020]+/g, '').toLowerCase();
    return cleaned.indexOf('javascript:') === 0 ||
      cleaned.indexOf('vbscript:') === 0 ||
      cleaned.indexOf('data:text/html') === 0 ||
      cleaned.indexOf('data:application/xhtml') === 0;
  }

  function stripActiveElementsAndHandlers(root) {
    if (!root || !root.querySelectorAll) return;

    // 1. Remove active/executable elements completely
    const removeSel = 'script, noscript, iframe, frame, frameset, object, embed, applet, base, ' +
      'meta[http-equiv="refresh" i], meta[http-equiv="content-security-policy" i], ' +
      'link[rel="preload" i][as="script" i], link[rel="modulepreload" i]';
    const badNodes = root.querySelectorAll(removeSel);
    for (let i = 0; i < badNodes.length; i++) {
      if (badNodes[i].parentNode) badNodes[i].parentNode.removeChild(badNodes[i]);
    }

    // 2. Strip every `on*` event handler attribute & dangerous URI on every element
    const all = root.querySelectorAll('*');
    const uriAttrs = ['href', 'src', 'xlink:href', 'action', 'formaction', 'poster', 'data', 'cite'];
    for (let i = 0; i < all.length; i++) {
      const el = all[i];
      if (!el.attributes) continue;
      const toRemove = [];
      for (let j = 0; j < el.attributes.length; j++) {
        const attr = el.attributes[j];
        const name = String(attr.name || '').toLowerCase();
        if (name.indexOf('on') === 0 || name === 'srcdoc') {
          toRemove.push(attr.name);
        } else if (uriAttrs.indexOf(name) >= 0 && isDangerousUri(attr.value)) {
          toRemove.push(attr.name);
        } else if (name === 'style' && /expression\s*\(|javascript\s*:/i.test(attr.value || '')) {
          toRemove.push(attr.name);
        }
      }
      for (let k = 0; k < toRemove.length; k++) {
        el.removeAttribute(toRemove[k]);
      }
    }
  }

  async function collectStylesheetsBestEffort() {
    const chunks = [];
    const inlinedHrefs = Object.create(null);
    const crossOriginHrefs = [];
    const seenCross = Object.create(null);
    let totalBytes = 0;
    const sheets = document.styleSheets || [];

    for (let i = 0; i < sheets.length; i++) {
      if (totalBytes >= MAX_CSS_BYTES) break;
      const sheet = sheets[i];
      const sheetHref = sheet && sheet.href ? resolveAbsUrl(sheet.href, location.href) : '';
      let rules = null;
      try {
        rules = sheet.cssRules;
      } catch (e) {
        if (sheetHref && /^https?:/i.test(sheetHref) && !seenCross[sheetHref]) {
          seenCross[sheetHref] = 1;
          crossOriginHrefs.push(sheetHref);
        }
        continue;
      }
      if (!rules || !rules.length) {
        if (sheetHref) inlinedHrefs[sheetHref] = 1;
        continue;
      }
      let sheetCss = '';
      let truncated = false;
      for (let r = 0; r < rules.length; r++) {
        const txt = String((rules[r] && rules[r].cssText) || '');
        if (!txt) continue;
        if (/^\s*@import\b/i.test(txt)) continue;
        sheetCss += txt + '\n';
        if (totalBytes + sheetCss.length > MAX_CSS_BYTES) {
          truncated = true;
          break;
        }
      }
      if (sheetCss) {
        const cleaned = sanitizeCssBlock(sheetCss, sheetHref || location.href);
        chunks.push(cleaned);
        totalBytes += cleaned.length;
      }
      if (sheetHref && !truncated) {
        inlinedHrefs[sheetHref] = 1;
      }
    }

    // Best-effort CORS fetch for cross-origin CDN stylesheets (e.g. CDNs serving ACAO:* without crossorigin attr)
    if (crossOriginHrefs.length && totalBytes < MAX_CSS_BYTES) {
      const fetchedByIdx = new Array(crossOriginHrefs.length);
      await runPool(crossOriginHrefs, FETCH_CONCURRENCY, async function (href, idx) {
        const rawCss = await fetchTextWithTimeout(href, CROSS_ORIGIN_FETCH_TIMEOUT_MS);
        if (rawCss && rawCss.length <= MAX_CSS_BYTES) {
          fetchedByIdx[idx] = { href: href, css: sanitizeCssBlock(rawCss, href) };
        }
      });
      for (let i = 0; i < fetchedByIdx.length; i++) {
        const item = fetchedByIdx[i];
        if (!item || !item.css) continue;
        if (totalBytes + item.css.length > MAX_CSS_BYTES) continue;
        chunks.push(item.css);
        totalBytes += item.css.length;
        inlinedHrefs[item.href] = 1;
      }
    }

    return {
      css: chunks.join('\n').replace(/<\/style/gi, '<\\/style'),
      inlinedHrefs: inlinedHrefs
    };
  }

  function buildRootFallbackStyle() {
    try {
      const htmlCs = document.documentElement ? getComputedStyle(document.documentElement) : null;
      const bodyCs = document.body ? getComputedStyle(document.body) : null;
      const bg = (bodyCs && bodyCs.backgroundColor && bodyCs.backgroundColor !== 'rgba(0, 0, 0, 0)' && bodyCs.backgroundColor !== 'transparent')
        ? bodyCs.backgroundColor
        : (htmlCs && htmlCs.backgroundColor ? htmlCs.backgroundColor : '');
      const fg = bodyCs && bodyCs.color ? bodyCs.color : '';
      const ff = bodyCs && bodyCs.fontFamily ? bodyCs.fontFamily : '';
      const rules = [];
      if (bg) rules.push('background-color:' + bg);
      if (fg) rules.push('color:' + fg);
      if (ff) rules.push('font-family:' + ff);
      return rules.length ? ('body{' + rules.join(';') + ';}\nimg{max-width:100%;height:auto;}') : '';
    } catch (e) {
      return '';
    }
  }

  function isElementNearViewport(el) {
    if (!el || !el.getBoundingClientRect) return false;
    try {
      const r = el.getBoundingClientRect();
      const vh = window.innerHeight || 900;
      const vw = window.innerWidth || 1440;
      return r.bottom >= -vh * 0.5 && r.top <= vh * 2.2 && r.right >= -100 && r.left <= vw + 100;
    } catch (e) {
      return false;
    }
  }

  function isElementArchiveCandidate(el, hasSrcUrl) {
    if (!el || !el.getBoundingClientRect) return false;
    try {
      const cs = getComputedStyle(el);
      if (cs && (cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0')) return false;
      const r = el.getBoundingClientRect();
      if (r.width >= 12 && r.height >= 12) return true;
      if (el.tagName === 'IMG') {
        if (el.naturalWidth >= 12 && el.naturalHeight >= 12) return true;
        // Offscreen lazy-loaded images may have 0x0 layout box before scroll; allow them if they have a real URL
        // and no explicit tiny icon attribute (e.g. 1x1 pixel tracker).
        if (hasSrcUrl && el.naturalWidth === 0) {
          const aw = parseInt(el.getAttribute('width') || '0', 10);
          const ah = parseInt(el.getAttribute('height') || '0', 10);
          if ((aw > 0 && aw < 12) || (ah > 0 && ah < 12)) return false;
          return true;
        }
      }
      return false;
    } catch (e) {
      return false;
    }
  }

  function rasterizeImageToDataUri(img, maxDim) {
    if (!img || !img.complete || !img.naturalWidth || !img.naturalHeight) return '';
    try {
      const nw = img.naturalWidth;
      const nh = img.naturalHeight;
      const scale = Math.min(1, maxDim / Math.max(nw, nh));
      const tw = Math.max(1, Math.round(nw * scale));
      const th = Math.max(1, Math.round(nh * scale));
      const cv = document.createElement('canvas');
      cv.width = tw;
      cv.height = th;
      const ctx = cv.getContext('2d');
      if (!ctx) return '';
      ctx.drawImage(img, 0, 0, tw, th);
      let du = '';
      try { du = cv.toDataURL('image/webp', 0.82); } catch (e) { du = ''; }
      if (!du || du.indexOf('data:image/webp') !== 0) {
        du = cv.toDataURL('image/jpeg', 0.82);
      }
      return du;
    } catch (e) {
      // Cross-origin tainted canvas
      return '';
    }
  }

  function rasterizeCanvasToDataUri(canvas, maxDim) {
    if (!canvas || !canvas.width || !canvas.height) return '';
    try {
      if (Math.max(canvas.width, canvas.height) <= maxDim) {
        return canvas.toDataURL('image/png');
      }
      const scale = maxDim / Math.max(canvas.width, canvas.height);
      const tmp = document.createElement('canvas');
      tmp.width = Math.max(1, Math.round(canvas.width * scale));
      tmp.height = Math.max(1, Math.round(canvas.height * scale));
      const ctx = tmp.getContext('2d');
      ctx.drawImage(canvas, 0, 0, tmp.width, tmp.height);
      return tmp.toDataURL('image/png');
    } catch (e) {
      return '';
    }
  }

  function blobToDataUrl(blob) {
    return new Promise(function (resolve) {
      const fr = new FileReader();
      fr.onload = function () { resolve(String(fr.result || '')); };
      fr.onerror = function () { resolve(''); };
      fr.readAsDataURL(blob);
    });
  }

  async function reencodeBlobAsDataUri(blob, maxDim, maxBytes) {
    if (!blob || !blob.size) return '';
    const mime = String(blob.type || '').toLowerCase();
    if (mime && mime.indexOf('image/') !== 0) return '';
    if (mime === 'image/svg+xml' || mime === 'image/gif') {
      if (blob.size * 1.38 > maxBytes) return '';
      return await blobToDataUrl(blob);
    }
    if (typeof createImageBitmap === 'function') {
      const bmp = await createImageBitmap(blob);
      try {
        const scale = Math.min(1, maxDim / Math.max(bmp.width || 1, bmp.height || 1));
        const tw = Math.max(1, Math.round(bmp.width * scale));
        const th = Math.max(1, Math.round(bmp.height * scale));
        const cv = document.createElement('canvas');
        cv.width = tw;
        cv.height = th;
        const ctx = cv.getContext('2d');
        if (!ctx) return '';
        ctx.drawImage(bmp, 0, 0, tw, th);
        let du = '';
        try { du = cv.toDataURL('image/webp', 0.82); } catch (e) { du = ''; }
        if (!du || du.indexOf('data:image/webp') !== 0) {
          du = cv.toDataURL('image/jpeg', 0.82);
        }
        return du && du.length <= maxBytes ? du : '';
      } finally {
        if (typeof bmp.close === 'function') bmp.close();
      }
    }
    if (blob.size * 1.38 <= maxBytes) {
      return await blobToDataUrl(blob);
    }
    return '';
  }

  async function fetchImageAsDataUri(absUrl, maxDim, maxBytes) {
    if (!absUrl || !/^https?:/i.test(absUrl)) return '';
    const ac = new AbortController();
    const timer = setTimeout(function () { ac.abort(); }, CROSS_ORIGIN_FETCH_TIMEOUT_MS);
    try {
      const resp = await fetch(absUrl, { credentials: 'omit', signal: ac.signal });
      if (resp.ok) {
        const blob = await resp.blob();
        const du = await reencodeBlobAsDataUri(blob, maxDim, maxBytes);
        if (du) return du;
      }
    } catch (e) {
    } finally {
      clearTimeout(timer);
    }
    // Fallback via MV3 background SW fetch (host_permissions bypasses CORS on supported creative CDNs)
    if (T.send) {
      try {
        const bg = await T.send({
          type: 'FETCH_IMAGE_DATA',
          url: absUrl,
          referer: location.href,
          timeout: CROSS_ORIGIN_FETCH_TIMEOUT_MS
        });
        if (bg && bg.ok && bg.dataUrl) {
          if (bg.dataUrl.length <= maxBytes) return bg.dataUrl;
          const resp = await fetch(bg.dataUrl);
          const blob = await resp.blob();
          return await reencodeBlobAsDataUri(blob, maxDim, maxBytes);
        }
      } catch (e) {}
    }
    return '';
  }

  function stripClonePictureSources(dstImg) {
    if (!dstImg || !dstImg.parentElement) return;
    if ((dstImg.parentElement.tagName || '').toUpperCase() !== 'PICTURE') return;
    const sources = dstImg.parentElement.querySelectorAll('source');
    for (let i = 0; i < sources.length; i++) {
      if (sources[i].parentNode) sources[i].parentNode.removeChild(sources[i]);
    }
  }

  function finalStripCheck(html) {
    // Belt-and-suspenders sweep ensuring zero `<script>` blocks survive serialization
    return String(html || '').replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi, '');
  }

  T.captureSingleFileArchive = async function () {
    const meta = T.collectPageMeta ? T.collectPageMeta() : {
      title: document.title || location.hostname || 'Web Archive',
      url: location.href,
      description: ''
    };

    const liveImgs = document.querySelectorAll('img');
    const liveCanvases = document.querySelectorAll('canvas');

    const clone = document.documentElement.cloneNode(true);
    const cloneImgs = clone.querySelectorAll('img');
    const cloneCanvases = clone.querySelectorAll('canvas');

    // Reserve budget for HTML skeleton + CSS + metadata overhead, capped at 10 MiB for images
    const cssResult = await collectStylesheetsBestEffort();
    const inlinedCss = cssResult.css;
    const inlinedHrefs = cssResult.inlinedHrefs;
    let imageBudget = Math.min(
      MAX_INLINED_IMAGE_BUDGET,
      Math.max(0, MAX_ARCHIVE_BYTES - (inlinedCss.length + 512 * 1024))
    );
    let inlinedImages = 0;
    let hasExternalImages = false;
    const inlinedImgRefs = [];
    const crossOriginImgJobs = [];

    // First pass: normalize all image URLs across the full document and partition into
    // viewport-near (priority) and offscreen full-document candidates so long pages stay intact offline.
    const nearEntries = [];
    const docEntries = [];
    const imgCount = Math.min(liveImgs.length, cloneImgs.length);
    for (let i = 0; i < imgCount; i++) {
      const live = liveImgs[i];
      const dst = cloneImgs[i];
      const bestRaw = String(live.currentSrc || (T.imageUrlOf && T.imageUrlOf(live)) || live.src || '').trim();
      const absSrc = /^data:/i.test(bestRaw) ? bestRaw : resolveAbsUrl(bestRaw, location.href);
      if (absSrc && /^https?:/i.test(absSrc)) {
        dst.setAttribute('src', absSrc);
        dst.removeAttribute('loading');
        dst.removeAttribute('srcset');
      }
      const hasHttp = !!(absSrc && /^https?:/i.test(absSrc));
      if (!isElementArchiveCandidate(live, hasHttp)) {
        if (hasHttp) hasExternalImages = true;
        continue;
      }
      const entry = { live: live, dst: dst, bestRaw: bestRaw, absSrc: absSrc, hasHttp: hasHttp };
      if (isElementNearViewport(live)) nearEntries.push(entry);
      else docEntries.push(entry);
    }

    const orderedEntries = nearEntries.concat(docEntries);
    for (let i = 0; i < orderedEntries.length; i++) {
      const ent = orderedEntries[i];
      if (inlinedImages >= MAX_INLINED_IMAGES || imageBudget <= 4096) {
        if (ent.hasHttp) hasExternalImages = true;
        continue;
      }
      let dataUri = '';
      if (/^data:image\//i.test(ent.bestRaw) && ent.bestRaw.length <= Math.min(MAX_SINGLE_IMAGE_BYTES, imageBudget)) {
        dataUri = ent.bestRaw;
      } else {
        dataUri = rasterizeImageToDataUri(ent.live, 1400);
      }
      if (dataUri && dataUri.length <= Math.min(MAX_SINGLE_IMAGE_BYTES, imageBudget)) {
        ent.dst.setAttribute('src', dataUri);
        ent.dst.removeAttribute('srcset');
        ent.dst.removeAttribute('loading');
        stripClonePictureSources(ent.dst);
        imageBudget -= dataUri.length;
        inlinedImages++;
        inlinedImgRefs.push({ el: ent.dst, size: dataUri.length });
      } else if (ent.hasHttp) {
        crossOriginImgJobs.push({ dst: ent.dst, url: ent.absSrc });
      }
    }

    // Best-effort CORS / SW fetch for CDN-backed & offscreen lazy images across the document
    if (crossOriginImgJobs.length && inlinedImages < MAX_INLINED_IMAGES && imageBudget > 4096) {
      const capJobs = crossOriginImgJobs.slice(0, MAX_INLINED_IMAGES - inlinedImages);
      const fetchedImgs = new Array(capJobs.length);
      await runPool(capJobs, FETCH_CONCURRENCY, async function (job, idx) {
        const du = await fetchImageAsDataUri(job.url, 1400, MAX_SINGLE_IMAGE_BYTES);
        if (du) fetchedImgs[idx] = du;
      });
      for (let i = 0; i < capJobs.length; i++) {
        const du = fetchedImgs[i];
        if (du && du.length <= Math.min(MAX_SINGLE_IMAGE_BYTES, imageBudget) && inlinedImages < MAX_INLINED_IMAGES) {
          capJobs[i].dst.setAttribute('src', du);
          capJobs[i].dst.removeAttribute('srcset');
          capJobs[i].dst.removeAttribute('loading');
          stripClonePictureSources(capJobs[i].dst);
          imageBudget -= du.length;
          inlinedImages++;
          inlinedImgRefs.push({ el: capJobs[i].dst, size: du.length });
        } else {
          hasExternalImages = true;
        }
      }
      if (crossOriginImgJobs.length > capJobs.length) hasExternalImages = true;
    }

    // Snapshot same-origin canvases across the document as static <img> elements
    const canvasCount = Math.min(liveCanvases.length, cloneCanvases.length);
    for (let i = 0; i < canvasCount && imageBudget > 8192; i++) {
      const liveCv = liveCanvases[i];
      const dstCv = cloneCanvases[i];
      if (!isElementArchiveCandidate(liveCv, false)) continue;
      const du = rasterizeCanvasToDataUri(liveCv, 1200);
      if (du && du.length <= Math.min(MAX_SINGLE_IMAGE_BYTES, imageBudget) && dstCv.parentNode) {
        const replacement = document.createElement('img');
        replacement.setAttribute('src', du);
        const r = liveCv.getBoundingClientRect();
        replacement.setAttribute('style', 'width:' + Math.round(r.width) + 'px;height:' + Math.round(r.height) + 'px;display:block;');
        dstCv.parentNode.replaceChild(replacement, dstCv);
        imageBudget -= du.length;
        inlinedImgRefs.push({ el: replacement, size: du.length });
      }
    }

    // Only remove external stylesheet <link> tags that were actually inlined;
    // keep un-inlined cross-origin CDN stylesheets with absolute href as fallback!
    let head = clone.querySelector('head');
    if (!head) {
      head = document.createElement('head');
      clone.insertBefore(head, clone.firstChild);
    }
    let hasExternalStyles = false;
    const extLinks = clone.querySelectorAll('link[rel="stylesheet" i]');
    for (let i = 0; i < extLinks.length; i++) {
      const link = extLinks[i];
      const rawHref = link.getAttribute('href') || '';
      const absHref = resolveAbsUrl(rawHref, location.href);
      if (absHref && inlinedHrefs[absHref]) {
        if (link.parentNode) link.parentNode.removeChild(link);
      } else if (absHref && /^https?:/i.test(absHref)) {
        link.setAttribute('href', absHref);
        link.removeAttribute('integrity');
        link.removeAttribute('nonce');
        hasExternalStyles = true;
      } else if (link.parentNode) {
        link.parentNode.removeChild(link);
      }
    }

    // Remove all Trove extension overlay hosts if any exist on the page
    const troveHosts = clone.querySelectorAll('[data-trove-ui], .trove-tag-ac, #trove-drag-panel, #trove-batch-window');
    for (let i = 0; i < troveHosts.length; i++) {
      if (troveHosts[i].parentNode) troveHosts[i].parentNode.removeChild(troveHosts[i]);
    }

    // Hard sanitize: strip ALL <script> and on* handlers before serialization
    stripActiveElementsAndHandlers(clone);

    const archiveCsp = buildArchiveCsp({
      hasExternalStyles: hasExternalStyles,
      hasExternalImages: hasExternalImages
    });

    // Inject offline metadata & sandbox CSP header into <head>
    const metaCharset = document.createElement('meta');
    metaCharset.setAttribute('charset', 'utf-8');
    const metaCsp = document.createElement('meta');
    metaCsp.setAttribute('http-equiv', 'Content-Security-Policy');
    metaCsp.setAttribute('content', archiveCsp);
    const metaSrc = document.createElement('meta');
    metaSrc.setAttribute('name', 'trove-archived-from');
    metaSrc.setAttribute('content', meta.url || location.href);
    const metaAt = document.createElement('meta');
    metaAt.setAttribute('name', 'trove-archived-at');
    metaAt.setAttribute('content', new Date().toISOString());

    head.insertBefore(metaAt, head.firstChild);
    head.insertBefore(metaSrc, head.firstChild);
    head.insertBefore(metaCsp, head.firstChild);
    head.insertBefore(metaCharset, head.firstChild);

    if (hasExternalStyles) {
      const fbStyleText = buildRootFallbackStyle();
      if (fbStyleText) {
        const fbStyleEl = document.createElement('style');
        fbStyleEl.setAttribute('data-trove-fallback', '1');
        fbStyleEl.textContent = fbStyleText;
        head.appendChild(fbStyleEl);
      }
    }

    if (inlinedCss) {
      const styleEl = document.createElement('style');
      styleEl.setAttribute('data-trove-inlined', '1');
      styleEl.textContent = inlinedCss;
      head.appendChild(styleEl);
    }

    let html = '<!doctype html>\n' + finalStripCheck(clone.outerHTML);
    let totalBytes = byteLengthUtf8(html);

    // Enforce strict 12 MiB cap by pruning largest inlined DataURIs if needed
    if (totalBytes > MAX_ARCHIVE_BYTES && inlinedImgRefs.length) {
      inlinedImgRefs.sort(function (a, b) { return b.size - a.size; });
      for (let i = 0; i < inlinedImgRefs.length && totalBytes > MAX_ARCHIVE_BYTES; i++) {
        inlinedImgRefs[i].el.removeAttribute('src');
        inlinedImgRefs[i].el.setAttribute('data-trove-pruned', 'budget');
        totalBytes -= inlinedImgRefs[i].size;
      }
      html = '<!doctype html>\n' + finalStripCheck(clone.outerHTML);
      totalBytes = byteLengthUtf8(html);
    }

    if (totalBytes > MAX_ARCHIVE_BYTES) {
      // Extreme DOM fallback: preserve clean readable body text within 12 MiB hard budget
      const safeTitle = escapeAttr(meta.title || document.title || 'Web Archive');
      const plain = String((document.body && document.body.innerText) || '').slice(0, 200000);
      html = '<!doctype html>\n<html><head><meta charset="utf-8">' +
        '<meta http-equiv="Content-Security-Policy" content="' + buildArchiveCsp() + '">' +
        '<title>' + safeTitle + '</title>' +
        '<style>body{max-width:860px;margin:24px auto;padding:0 16px;font:15px/1.6 -apple-system,sans-serif;background:#14161b;color:#eef0f3;white-space:pre-wrap}</style>' +
        '</head><body><h1>' + safeTitle + '</h1><p>' + escapeAttr(meta.url || location.href) + '</p><hr>' +
        escapeAttr(plain) + '</body></html>';
      totalBytes = byteLengthUtf8(html);
    }

    const title = meta.title || document.title || location.hostname || 'Web Archive';
    const filename = T.safeFile ? T.safeFile(title, '.html') : 'archive.html';
    return {
      ok: true,
      html: html,
      filename: filename,
      title: title,
      pageUrl: meta.url || location.href,
      description: meta.description || '',
      byteLength: totalBytes,
      inlinedImages: inlinedImages
    };
  };

  T.collectWebArchive = async function (opts) {
    opts = opts || {};
    const tr = T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };
    if (!T.enabled) return { ok: false, off: true, error: tr('errCollectorDisabled', 'Collector is turned off') };
    try {
      const snap = await T.captureSingleFileArchive();
      const htmlBase64 = T.utf8ToBase64 ? T.utf8ToBase64(snap.html) : '';
      if (!htmlBase64) return { ok: false, error: tr('errArchiveSerialize', 'Failed to serialize offline archive') };

      // Capture above-the-fold screenshot via background (optional preview companion)
      let previewBase64 = '';
      try {
        const cap = await T.send({ type: 'captureVisibleRaw' });
        if (cap && cap.ok && cap.dataUrl) {
          previewBase64 = cap.dataUrl;
        }
      } catch (e) {}

      const r = await T.send({
        type: 'uploadWebArchive',
        dataBase64: htmlBase64,
        previewDataBase64: previewBase64,
        filename: snap.filename,
        mimeType: 'text/html',
        title: snap.title,
        pageUrl: snap.pageUrl,
        sourceUrl: snap.pageUrl,
        annotation: snap.description,
        folderId: opts.folderId !== undefined ? opts.folderId : undefined,
        tags: Array.isArray(opts.tags) ? opts.tags : undefined,
        kind: 'web_archive'
      });

      if (r && r.ok) {
        if (T.toast) {
          const kb = Math.max(1, Math.round(snap.byteLength / 1024));
          T.toast(tr('toastArchiveSaved', 'Saved offline web archive ($1 KB, scripts stripped)', [kb]));
        }
      } else if (r && r.queued) {
        if (T.toast) T.toast(r.error);
      } else if (r && r.error) {
        if (T.toast) T.toast(tr('toastArchiveFailed', 'Web archive failed: $1', [r.error]));
      }
      return r || { ok: false, error: tr('errArchiveSendFailed', 'Failed to send web archive') };
    } catch (e) {
      const msg = String((e && e.message) || e);
      if (T.toast) T.toast(tr('toastArchiveFailed', 'Web archive failed: $1', [msg]));
      return { ok: false, error: msg };
    }
  };
})();
