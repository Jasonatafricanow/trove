/* Trove 采集 v3 —— 区域选框截图入库（captureVisibleTab → Canvas 精准裁剪 → POST /api/collect/upload）
 * 入口：快捷键 Alt+Shift+A、右键菜单『区域截图入库…』或弹窗按钮。
 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || T.captureInstalled) return;
  T.captureInstalled = true;
  const tr = T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };

  let activeOverlay = null;

  function stop() {
    if (activeOverlay) {
      const ov = activeOverlay;
      activeOverlay = null;
      ov.stop();
    }
  }

  function waitNextTwoFrames() {
    return new Promise(function (resolve) {
      requestAnimationFrame(function () {
        requestAnimationFrame(resolve);
      });
    });
  }

  function cropDataUrl(dataUrl, rect) {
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
        cv.getContext('2d').drawImage(img, sx, sy, sw, sh, 0, 0, sw, sh);
        resolve(cv.toDataURL('image/png'));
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
    const st = await T.storageGet({ folderId: null, tags: '' });
    const baseTags = T.parseTagStr(st.tags);
    const shotTag = tr('tagScreenshot', 'screenshot');
    if (baseTags.indexOf(shotTag) < 0) baseTags.push(shotTag);
    const title = tr('regionTitlePrefix', 'RegionShot_') + (document.title || location.hostname).slice(0, 60);
    const filename = T.safeFile(title, '.png');
    if (T.toast) T.toast(tr('toastUploadingRegion', 'Uploading region screenshot to Trove\u2026'));
    const res = await T.send({
      type: 'uploadBlob',
      dataBase64: cropped,
      filename: filename,
      mimeType: 'image/png',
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
  T.stopRegionCapture = stop;
  if (T.onDisabled) T.onDisabled(stop);
})();
