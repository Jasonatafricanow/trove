/* Trove 采集 v4 —— 区域选框截图与滚屏全页长截图入库
 * 1) 区域截图：captureVisibleTab → Canvas 精准裁剪 → POST /api/collect/upload；
 * 2) 滚屏全页长截图：防重影处理 fixed/sticky 头部 → 分段节流 captureVisibleTab → OffscreenCanvas/Canvas 拼接（防 OOM 上限）→ POST /api/collect/upload。
 * 入口：快捷键 Alt+Shift+A（区域截图）、右键菜单或弹窗按钮。
 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || T.captureInstalled) return;
  T.captureInstalled = true;
  const tr = T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };

  const MAX_FULLPAGE_CSS_HEIGHT = 24000;
  const MAX_FULLPAGE_SEGMENTS = 32;
  const MAX_CANVAS_WIDTH = 4096;
  const MAX_CANVAS_HEIGHT = 16384;
  const MAX_CANVAS_PIXELS = 36 * 1024 * 1024;
  const MAX_PNG_BYTES = 5 * 1024 * 1024;
  const MAX_UPLOAD_RAW_BYTES = 15 * 1024 * 1024;
  const FULLPAGE_STYLE_ID = 'trove-fullpage-capture-style';

  let activeOverlay = null;
  let fullPageState = null;

  function stop() {
    if (activeOverlay) {
      const ov = activeOverlay;
      activeOverlay = null;
      ov.stop();
    }
  }

  function stopFullPage() {
    if (fullPageState) {
      fullPageState.cancelled = true;
    }
  }

  function sleep(ms) {
    return new Promise(function (resolve) { setTimeout(resolve, ms); });
  }

  function waitNextFrame() {
    return new Promise(function (resolve) { requestAnimationFrame(resolve); });
  }

  function waitNextTwoFrames() {
    return new Promise(function (resolve) {
      requestAnimationFrame(function () {
        requestAnimationFrame(resolve);
      });
    });
  }

  function cropDataUrl(dataUrl, rect, opts) {
    opts = opts || {};
    return new Promise(function (resolve, reject) {
      const img = new Image();
      img.onload = function () {
        const sxRatio = img.naturalWidth / Math.max(1, window.innerWidth);
        const syRatio = img.naturalHeight / Math.max(1, window.innerHeight);
        const sx = Math.max(0, Math.round(rect.left * sxRatio));
        const sy = Math.max(0, Math.round(rect.top * syRatio));
        const sw = Math.max(1, Math.min(img.naturalWidth - sx, Math.round((rect.right - rect.left) * sxRatio)));
        const sh = Math.max(1, Math.min(img.naturalHeight - sy, Math.round((rect.bottom - rect.top) * syRatio)));
        const cv = document.createElement('canvas');
        cv.width = sw;
        cv.height = sh;
        const ctx = cv.getContext('2d');
        if (!ctx) { reject(new Error(tr('errDecodeScreenshot', 'Failed to decode page screenshot'))); return; }
        ctx.drawImage(img, sx, sy, sw, sh, 0, 0, sw, sh);
        const mime = opts.mimeType || 'image/png';
        const quality = typeof opts.quality === 'number' ? opts.quality : 0.92;
        let out = mime === 'image/jpeg' ? cv.toDataURL('image/jpeg', quality) : cv.toDataURL('image/png');
        if (mime === 'image/png' && out.length > Math.floor(8 * 1024 * 1024 * 1.37)) {
          try {
            const jpg = cv.toDataURL('image/jpeg', 0.90);
            if (jpg && jpg.length < out.length) out = jpg;
          } catch (e) {}
        }
        resolve(out);
      };
      img.onerror = function () { reject(new Error(tr('errDecodeScreenshot', 'Failed to decode page screenshot'))); };
      img.src = dataUrl;
    });
  }

  function dismissActiveToasts() {
    if (T.dismissToasts) {
      try { T.dismissToasts(); } catch (e) {}
    }
    const nodes = document.querySelectorAll('[data-trove-toast]');
    for (let i = 0; i < nodes.length; i++) {
      if (nodes[i].parentNode) nodes[i].parentNode.removeChild(nodes[i]);
    }
  }

  async function finishCapture(rect) {
    // 截屏前立刻清掉 Trove 自身的提示条，并等两帧重绘，避免选框或 toast 被拍进截图
    dismissActiveToasts();
    await waitNextTwoFrames();
    const raw = await T.send({ type: 'captureVisibleRaw' });
    if (!raw || !raw.ok || !raw.dataUrl) {
      if (T.toast) T.toast(tr('errCaptureFailed', 'Screenshot failed: $1', [(raw && raw.error) || tr('errCaptureNotAllowed', 'Permission denied or page restricted')]));
      return;
    }
    let cropped;
    try {
      cropped = await cropDataUrl(raw.dataUrl, rect);
    } catch (e) {
      if (T.toast) T.toast(tr('errCropScreenshot', 'Failed to crop screenshot: $1', [String((e && e.message) || e)]));
      return;
    }
    const isJpeg = /^data:image\/jpe?g;/i.test(cropped);
    const mimeType = isJpeg ? 'image/jpeg' : 'image/png';
    const ext = isJpeg ? '.jpg' : '.png';
    const st = await T.storageGet({ folderId: null, tags: '' });
    const baseTags = T.parseTagStr(st.tags);
    const shotTag = tr('tagScreenshot', 'screenshot');
    if (baseTags.indexOf(shotTag) < 0) baseTags.push(shotTag);
    const title = tr('regionTitlePrefix', 'RegionShot_') + (document.title || location.hostname).slice(0, 60);
    const filename = T.safeFile(title, ext);
    if (T.toast) T.toast(tr('toastUploadingRegion', 'Uploading region screenshot to Trove\u2026'));
    const res = await T.send({
      type: 'uploadBlob',
      dataBase64: cropped,
      filename: filename,
      mimeType: mimeType,
      title: title,
      pageUrl: location.href,
      sourceUrl: location.href,
      folderId: st.folderId || null,
      tags: baseTags,
      kind: 'screenshot'
    });
    if (res && res.ok) {
      if (T.toast) T.toast(tr('toastRegionSaved', 'Saved region screenshot to Trove'));
    } else if (res && res.queued) {
      if (T.toast) T.toast(res.error || tr('toastQueuedAutoImport', 'Added to offline queue — will import when Trove starts'));
    } else {
      if (T.toast) T.toast(tr('toastRegionSaveFailed', 'Failed to save region screenshot: $1', [(res && res.error) || tr('errConfirmTroveV08', 'Ensure Trove v0.8.0+ is running')]));
    }
  }

  // ---------------- 滚屏全页长截图（Fixed/Sticky 防重影 + 分段拼接 + 防 OOM 预算） ----------------
  function createWorkCanvas(w, h) {
    if (typeof OffscreenCanvas !== 'undefined') {
      try {
        const oc = new OffscreenCanvas(w, h);
        const ctx = oc.getContext('2d');
        if (ctx) return { canvas: oc, ctx: ctx, isOffscreen: true };
      } catch (e) {}
    }
    const cv = document.createElement('canvas');
    cv.width = w;
    cv.height = h;
    const ctx = cv.getContext('2d');
    if (!ctx) throw new Error(tr('errFullPageCanvas', 'Unable to allocate screenshot canvas'));
    return { canvas: cv, ctx: ctx, isOffscreen: false };
  }

  async function decodeDataUrlFrame(dataUrl) {
    if (typeof createImageBitmap === 'function') {
      try {
        const resp = await fetch(dataUrl);
        const blob = await resp.blob();
        const bmp = await createImageBitmap(blob);
        return {
          source: bmp,
          width: bmp.width,
          height: bmp.height,
          close: function () { try { bmp.close(); } catch (e) {} }
        };
      } catch (e) {}
    }
    return await new Promise(function (resolve, reject) {
      const img = new Image();
      img.onload = function () {
        resolve({ source: img, width: img.naturalWidth, height: img.naturalHeight, close: function () {} });
      };
      img.onerror = function () { reject(new Error(tr('errDecodeScreenshot', 'Failed to decode page screenshot'))); };
      img.src = dataUrl;
    });
  }

  function blobToDataUrl(blob) {
    return new Promise(function (resolve, reject) {
      const fr = new FileReader();
      fr.onload = function () { resolve(String(fr.result || '')); };
      fr.onerror = function () { reject(new Error(tr('errBlobRead', 'Failed to read image Blob'))); };
      fr.readAsDataURL(blob);
    });
  }

  async function canvasToBlob(work, mimeType, quality) {
    if (work.isOffscreen && typeof work.canvas.convertToBlob === 'function') {
      const opts = mimeType === 'image/png' ? { type: 'image/png' } : { type: mimeType, quality: quality };
      return await work.canvas.convertToBlob(opts);
    }
    return await new Promise(function (resolve, reject) {
      work.canvas.toBlob(function (b) {
        if (b) resolve(b);
        else reject(new Error(tr('errFullPageEncode', 'Failed to encode full-page screenshot')));
      }, mimeType, mimeType === 'image/png' ? undefined : quality);
    });
  }

  async function encodeStitchedCanvas(work) {
    const pixels = work.canvas.width * work.canvas.height;
    if (pixels <= 14 * 1024 * 1024) {
      try {
        const pngBlob = await canvasToBlob(work, 'image/png');
        if (pngBlob && pngBlob.size <= MAX_PNG_BYTES) {
          return {
            dataUrl: await blobToDataUrl(pngBlob),
            mimeType: 'image/png',
            ext: '.png',
            bytes: pngBlob.size
          };
        }
      } catch (e) {}
    }

    const qualities = [0.90, 0.82, 0.72, 0.62];
    let smallest = null;
    for (let i = 0; i < qualities.length; i++) {
      const blob = await canvasToBlob(work, 'image/jpeg', qualities[i]);
      if (!blob) continue;
      if (!smallest || blob.size < smallest.size) smallest = blob;
      if (blob.size <= MAX_UPLOAD_RAW_BYTES) {
        return {
          dataUrl: await blobToDataUrl(blob),
          mimeType: 'image/jpeg',
          ext: '.jpg',
          bytes: blob.size
        };
      }
    }
    if (smallest && smallest.size <= MAX_UPLOAD_RAW_BYTES) {
      return {
        dataUrl: await blobToDataUrl(smallest),
        mimeType: 'image/jpeg',
        ext: '.jpg',
        bytes: smallest.size
      };
    }
    throw new Error(tr('errFullPageTooLarge', 'Full-page screenshot exceeds the 16 MiB upload limit'));
  }

  function scanPinnedElements(vh) {
    const fixedEls = [];
    const stickyEls = [];
    const seen = new Set();
    const skipTags = { SCRIPT: 1, STYLE: 1, NOSCRIPT: 1, TEMPLATE: 1, LINK: 1, META: 1, OPTION: 1, SVG: 1, PATH: 1 };

    function inspect(el) {
      if (!el || el.nodeType !== 1 || seen.has(el)) return;
      seen.add(el);
      if (skipTags[el.tagName]) return;
      if (el.hasAttribute && (el.hasAttribute('data-trove-ui') || el.id === 'trove-drag-panel' || el.id === 'trove-batch-window')) return;
      let cs;
      try { cs = getComputedStyle(el); } catch (e) { return; }
      if (!cs || cs.display === 'none' || cs.visibility === 'hidden' || cs.opacity === '0') return;
      const pos = cs.position;
      if (pos !== 'fixed' && pos !== 'sticky') return;
      let r;
      try { r = el.getBoundingClientRect(); } catch (e) { return; }
      if (r.width < 4 || r.height < 4) return;
      if (pos === 'fixed') {
        const isBottomPinned = r.top > vh * 0.55 && r.bottom >= vh - 96 && r.height < vh * 0.55;
        fixedEls.push({ el: el, isBottomPinned: isBottomPinned });
      } else {
        stickyEls.push({ el: el });
      }
    }

    // 1) High-signal semantic landmarks & inline-styled candidates first
    const prioritySel = 'header, nav, footer, aside, [role="banner"], [role="navigation"], [role="contentinfo"], [role="dialog"], [style*="fixed"], [style*="sticky"]';
    try {
      const pri = document.querySelectorAll(prioritySel);
      for (let i = 0; i < pri.length; i++) inspect(pri[i]);
    } catch (e) {}

    // 2) Bounded BFS from document.body up to depth 7 & 4000 nodes (catches framework wrappers cleanly without stalling huge DOMs)
    if (document.body) {
      const queue = [{ node: document.body, depth: 0 }];
      let qIdx = 0;
      let visited = 0;
      while (qIdx < queue.length && visited < 4000) {
        const cur = queue[qIdx++];
        const children = cur.node.children;
        if (!children) continue;
        for (let i = 0; i < children.length && visited < 4000; i++) {
          const ch = children[i];
          if (skipTags[ch.tagName]) continue;
          visited++;
          inspect(ch);
          if (cur.depth < 6) {
            queue.push({ node: ch, depth: cur.depth + 1 });
          }
        }
      }
    }
    return { fixedEls: fixedEls, stickyEls: stickyEls };
  }

  function computeStitchedLayout(frameW, frameH, vw, vh, captureHeightCss) {
    const dprX = frameW / Math.max(1, vw);
    const dprY = frameH / Math.max(1, vh);
    const rawOutW = frameW;
    const rawOutH = Math.max(1, Math.round(captureHeightCss * dprY));
    let scale = 1.0;
    if (rawOutW * scale > MAX_CANVAS_WIDTH) {
      scale = Math.min(scale, MAX_CANVAS_WIDTH / rawOutW);
    }
    if (rawOutH * scale > MAX_CANVAS_HEIGHT) {
      scale = Math.min(scale, MAX_CANVAS_HEIGHT / rawOutH);
    }
    if ((rawOutW * scale) * (rawOutH * scale) > MAX_CANVAS_PIXELS) {
      scale = Math.min(scale, Math.sqrt(MAX_CANVAS_PIXELS / Math.max(1, rawOutW * rawOutH)));
    }
    return {
      dprX: dprX,
      dprY: dprY,
      scale: scale,
      outW: Math.max(1, Math.round(rawOutW * scale)),
      outH: Math.max(1, Math.round(rawOutH * scale))
    };
  }

  async function runFullPageCapture(opts) {
    opts = opts || {};
    const state = { cancelled: false };
    fullPageState = state;

    const origX = window.scrollX || window.pageXOffset || 0;
    const origY = window.scrollY || window.pageYOffset || 0;
    const hiddenMap = new Map();
    const seenSticky = new Set();
    let styleEl = null;

    function hideElement(el) {
      if (!el || hiddenMap.has(el)) return false;
      hiddenMap.set(el, {
        val: el.style.getPropertyValue('visibility'),
        pri: el.style.getPropertyPriority('visibility')
      });
      el.style.setProperty('visibility', 'hidden', 'important');
      return true;
    }

    function restoreHiddenElements() {
      hiddenMap.forEach(function (prev, el) {
        try {
          if (prev.val) el.style.setProperty('visibility', prev.val, prev.pri || '');
          else el.style.removeProperty('visibility');
        } catch (e) {}
      });
      hiddenMap.clear();
    }

    function onKey(e) {
      if (e.key === 'Escape') {
        state.cancelled = true;
      }
    }

    window.addEventListener('keydown', onKey, true);
    let resultWork = null;
    let paintedCssY = 0;
    let segments = 0;
    let truncated = false;
    let layout = null;

    try {
      stop();
      if (T.stopSelect) T.stopSelect();
      dismissActiveToasts();

      styleEl = document.createElement('style');
      styleEl.id = FULLPAGE_STYLE_ID;
      styleEl.textContent = 'html,body{scroll-behavior:auto!important;}' +
        '::-webkit-scrollbar{display:none!important;}' +
        '[data-trove-ui],#trove-drag-panel,#trove-batch-window{visibility:hidden!important;opacity:0!important;}';
      (document.head || document.documentElement).appendChild(styleEl);

      window.scrollTo(origX, 0);
      await waitNextTwoFrames();
      await sleep(80);

      const vw = Math.max(1, window.innerWidth || document.documentElement.clientWidth || 1280);
      const vh = Math.max(1, window.innerHeight || document.documentElement.clientHeight || 800);
      const docHeight = Math.max(
        document.documentElement ? document.documentElement.scrollHeight : 0,
        document.body ? document.body.scrollHeight : 0,
        vh
      );
      truncated = docHeight > MAX_FULLPAGE_CSS_HEIGHT;
      const captureHeightCss = Math.min(docHeight, MAX_FULLPAGE_CSS_HEIGHT);
      const isMultiSegment = captureHeightCss > vh + 16;

      const pinned = scanPinnedElements(vh);
      let prevActualY = -1;

      while (paintedCssY < captureHeightCss - 0.5 && segments < MAX_FULLPAGE_SEGMENTS && !state.cancelled) {
        const targetY = Math.min(Math.floor(paintedCssY), Math.max(0, docHeight - vh));
        window.scrollTo(origX, targetY);
        await waitNextTwoFrames();
        await sleep(segments === 0 ? 60 : 120);
        if (state.cancelled) break;

        const actualY = Math.max(0, window.scrollY || window.pageYOffset || 0);
        if (segments > 0 && actualY <= prevActualY + 0.5 && (actualY + vh) <= paintedCssY + 1) {
          break;
        }

        // Prevent fixed/sticky ghosting across scrolled slices
        let visChanged = false;
        if (segments === 0 && isMultiSegment) {
          for (let i = 0; i < pinned.fixedEls.length; i++) {
            if (pinned.fixedEls[i].isBottomPinned && hideElement(pinned.fixedEls[i].el)) {
              visChanged = true;
            }
          }
          for (let i = 0; i < pinned.stickyEls.length; i++) {
            const stEl = pinned.stickyEls[i].el;
            try {
              const r = stEl.getBoundingClientRect();
              if (r.top < vh && r.bottom > 0) seenSticky.add(stEl);
            } catch (e) {}
          }
        } else if (segments > 0) {
          for (let i = 0; i < pinned.fixedEls.length; i++) {
            if (hideElement(pinned.fixedEls[i].el)) visChanged = true;
          }
          for (let i = 0; i < pinned.stickyEls.length; i++) {
            const stEl = pinned.stickyEls[i].el;
            if (hiddenMap.has(stEl)) continue;
            try {
              const r = stEl.getBoundingClientRect();
              const stuckTop = r.top <= 48 && r.bottom > 0 && r.height < vh * 0.65;
              const stuckBot = r.bottom >= vh - 48 && r.top < vh && r.height < vh * 0.65;
              if ((stuckTop || stuckBot) && seenSticky.has(stEl)) {
                if (hideElement(stEl)) visChanged = true;
              } else if (r.top < vh && r.bottom > 0) {
                seenSticky.add(stEl);
              }
            } catch (e) {}
          }
        }
        if (visChanged) {
          await waitNextTwoFrames();
        }
        if (state.cancelled) break;

        dismissActiveToasts();
        const cap = await T.send({ type: 'captureVisibleRaw', rawPng: true, throttled: true });
        if (!cap || !cap.ok || !cap.dataUrl) {
          throw new Error((cap && cap.error) || tr('errCaptureNotAllowed', 'Permission denied or page restricted'));
        }
        if (state.cancelled) break;

        const frame = await decodeDataUrlFrame(cap.dataUrl);
        try {
          if (!layout) {
            layout = computeStitchedLayout(frame.width, frame.height, vw, vh, captureHeightCss);
            resultWork = createWorkCanvas(layout.outW, layout.outH);
            resultWork.ctx.fillStyle = '#ffffff';
            resultWork.ctx.fillRect(0, 0, layout.outW, layout.outH);
          }

          const srcTopCss = Math.max(0, paintedCssY - actualY);
          const availCss = Math.max(0, vh - srcTopCss);
          const remainCss = Math.max(0, captureHeightCss - paintedCssY);
          const sliceCssH = Math.min(availCss, remainCss);
          if (sliceCssH <= 0.5) break;

          const sy = Math.max(0, Math.min(frame.height - 1, Math.round(srcTopCss * layout.dprY)));
          const sh = Math.max(1, Math.min(frame.height - sy, Math.round(sliceCssH * layout.dprY)));
          const dy = Math.max(0, Math.min(layout.outH - 1, Math.round(paintedCssY * layout.dprY * layout.scale)));
          const dh = Math.max(1, Math.min(layout.outH - dy, Math.round(sliceCssH * layout.dprY * layout.scale)));

          resultWork.ctx.drawImage(frame.source, 0, sy, frame.width, sh, 0, dy, layout.outW, dh);
          paintedCssY += sliceCssH;
          prevActualY = actualY;
          segments++;
        } finally {
          frame.close();
        }
      }

      if (segments >= MAX_FULLPAGE_SEGMENTS && paintedCssY < docHeight - 4) {
        truncated = true;
      }
    } finally {
      window.removeEventListener('keydown', onKey, true);
      restoreHiddenElements();
      if (styleEl && styleEl.parentNode) styleEl.parentNode.removeChild(styleEl);
      try { window.scrollTo(origX, origY); } catch (e) {}
      if (fullPageState === state) fullPageState = null;
    }

    if (state.cancelled) {
      if (T.toast) T.toast(tr('toastFullPageCancelled', 'Full-page screenshot cancelled'));
      return { ok: false, cancelled: true };
    }
    if (!resultWork || !layout || paintedCssY <= 0) {
      const err = tr('errCapturePageFailed', 'Unable to capture the current page');
      if (T.toast) T.toast(tr('toastFullPageFailed', 'Full-page screenshot failed: $1', [err]));
      return { ok: false, error: err };
    }

    // Trim unused trailing canvas height if page stopped scrolling early
    const actualOutH = Math.max(1, Math.min(layout.outH, Math.round(paintedCssY * layout.dprY * layout.scale)));
    let finalWork = resultWork;
    if (actualOutH < layout.outH - 2) {
      const trimmed = createWorkCanvas(layout.outW, actualOutH);
      trimmed.ctx.drawImage(resultWork.canvas, 0, 0, layout.outW, actualOutH, 0, 0, layout.outW, actualOutH);
      finalWork = trimmed;
    }

    if (T.toast) T.toast(tr('toastUploadingFullPage', 'Stitching & uploading full-page screenshot ($1 slices)\u2026', [segments]));
    const encoded = await encodeStitchedCanvas(finalWork);
    const st = await T.storageGet({ folderId: null, tags: '' });
    const baseTags = Array.isArray(opts.tags) ? opts.tags.slice() : T.parseTagStr(st.tags);
    const fullTag = tr('tagFullPage', 'full-page');
    const shotTag = tr('tagScreenshot', 'screenshot');
    if (baseTags.indexOf(fullTag) < 0) baseTags.push(fullTag);
    if (baseTags.indexOf(shotTag) < 0) baseTags.push(shotTag);

    const title = (opts.title) || (tr('fullPageTitlePrefix', 'FullPage_') + (document.title || location.hostname || 'Page').slice(0, 60));
    const filename = T.safeFile(title, encoded.ext);
    const annotation = 'Full-page scroll capture · ' + finalWork.canvas.width + '\u00d7' + finalWork.canvas.height +
      ' px · ' + segments + ' slice(s)' + (truncated ? ' (capped at safe height limit)' : '');

    const res = await T.send({
      type: 'uploadBlob',
      dataBase64: encoded.dataUrl,
      filename: filename,
      mimeType: encoded.mimeType,
      title: title,
      pageUrl: location.href,
      sourceUrl: location.href,
      folderId: opts.folderId !== undefined ? opts.folderId : (st.folderId || null),
      tags: baseTags,
      annotation: annotation,
      kind: 'screenshot'
    });

    if (res && res.ok) {
      if (T.toast) {
        T.toast(truncated
          ? tr('toastFullPageSavedCapped', 'Saved full-page screenshot ($1 slices, capped at safe height)', [segments])
          : tr('toastFullPageSaved', 'Saved full-page screenshot ($1 slices, $2\u00d7$3)', [segments, finalWork.canvas.width, finalWork.canvas.height]));
      }
      return Object.assign({}, res, { segments: segments, width: finalWork.canvas.width, height: finalWork.canvas.height, truncated: truncated });
    }
    if (res && res.queued) {
      if (T.toast) T.toast(res.error || tr('toastQueuedAutoImport', 'Added to offline queue — will import when Trove starts'));
      return res;
    }
    const errMsg = (res && res.error) || tr('errConfirmTroveV08', 'Ensure Trove v0.8.0+ is running');
    if (T.toast) T.toast(tr('toastFullPageFailed', 'Full-page screenshot failed: $1', [errMsg]));
    return res || { ok: false, error: errMsg };
  }

  T.startFullPageCapture = function (opts) {
    if (!T.enabled) {
      const err = tr('errCollectorDisabledHint', 'Trove Collector is turned off (click the toolbar icon to enable)');
      if (T.toast) T.toast(err);
      return { ok: false, off: true, error: err };
    }
    if (fullPageState) {
      const busyErr = tr('toastFullPageBusy', 'Full-page screenshot is already running (press Esc to cancel)');
      if (T.toast) T.toast(busyErr);
      return { ok: false, busy: true, error: busyErr };
    }
    runFullPageCapture(opts || {}).catch(function (e) {
      const msg = String((e && e.message) || e);
      if (T.toast) T.toast(tr('toastFullPageFailed', 'Full-page screenshot failed: $1', [msg]));
    });
    return { ok: true, started: true };
  };

  T.startRegionCapture = function () {
    if (!T.enabled) { if (T.toast) T.toast(tr('errCollectorDisabledHint', 'Trove Collector is turned off (click the toolbar icon to enable)')); return; }
    if (activeOverlay || !T.startRectOverlay) return;
    if (T.stopSelect) T.stopSelect();
    if (T.toast) T.toast(tr('toastDragRegionHint', 'Drag to select the region to capture (Esc to cancel)'));
    activeOverlay = T.startRectOverlay({
      layerId: 'trove-capture-layer',
      boxId: 'trove-capture-box',
      badgeId: 'trove-capture-badge',
      zIndex: 2147483646,
      layerBg: 'rgba(10,12,16,0.28)',
      boxCss: 'border:2px solid #f0a04b;background:rgba(240,160,75,0.08);box-shadow:0 0 0 9999px rgba(10,12,16,0.32)',
      showBadge: true,
      onStop: function () { activeOverlay = null; },
      onSelect: function (rect) {
        if ((rect.right - rect.left) < 8 || (rect.bottom - rect.top) < 8) {
          if (T.toast) T.toast(tr('toastRegionTooSmall', 'Selected region is too small — cancelled'));
          return;
        }
        finishCapture(rect);
      }
    });
  };

  T.cropDataUrl = cropDataUrl;
  T.dismissActiveToasts = dismissActiveToasts;
  T.stopRegionCapture = stop;
  T.stopFullPageCapture = stopFullPage;
  if (T.onDisabled) {
    T.onDisabled(stop);
    T.onDisabled(stopFullPage);
  }
})();
