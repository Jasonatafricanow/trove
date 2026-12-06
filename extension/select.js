/* Trove 采集 v3 —— 矩形选区批量采集
 * 用法：右键『批量选择图片』或页面脚本调 T.startSelect()。
 * 命中判定：与选区矩形相交，且元素短边 >= MIN；按 URL 去重，按文档顺序。
 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || T.selectInstalled) return;
  T.selectInstalled = true;
  const tr = T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };

  const MIN = 48;              // 小于 48px 的元素当图标/头像忽略
  let activeOverlay = null;

  // 收集与矩形 r 相交的可采集元素，去重后返回 items
  function collect(r) {
    const nodes = document.querySelectorAll(
      'img, video, picture, canvas, svg, [data-trove-collectable], a[href], [style*="background"]'
    );
    const seen = Object.create(null);
    const items = [];
    for (let i = 0; i < nodes.length; i++) {
      const el = nodes[i];
      let b;
      try { b = el.getBoundingClientRect(); } catch (e) { continue; }
      if (b.width < MIN || b.height < MIN) continue;                       // 先按尺寸/相交筛，避免无谓的 getComputedStyle
      if (!(b.left < r.right && b.right > r.left && b.top < r.bottom && b.bottom > r.top)) continue;
      const tag = (el.tagName || '').toUpperCase();
      let cand = (tag === 'IMG' || tag === 'VIDEO' || tag === 'CANVAS' || tag === 'SVG' || el.hasAttribute('data-trove-collectable'));
      if (!cand && tag === 'A') {
        const href = el.getAttribute('href') || '';
        cand = /\.(jpe?g|png|webp|gif|avif|bmp|svg|mp4|mov|webm|m4v)([?#].*)?$/i.test(href);
      }
      if (!cand) {
        const bg = getComputedStyle(el).backgroundImage || '';
        if (bg.indexOf('url(') < 0) continue;
      }
      const src = T.resolveSource(el);
      if (!src || (!src.url && !src.needUpload)) continue;
      const dedupKey = src.needUpload && (src.type === 'canvas' || src.type === 'svg')
        ? (src.url + '#' + i)
        : src.url;
      if (seen[dedupKey]) continue;
      seen[dedupKey] = 1;
      items.push({
        url: src.url,
        thumb: src.thumb || (tag === 'IMG' ? (el.currentSrc || el.src || '') : ''),
        title: src.title,
        pageUrl: src.pageUrl || location.href,
        referer: src.referer || '',
        annotation: src.annotation || '',
        preferUpload: !!src.preferUpload,
        needUpload: !!src.needUpload,
        el: src.el || el,
        type: src.type || 'image'
      });
    }
    return items;
  }

  function stop() {
    if (activeOverlay) {
      const ov = activeOverlay;
      activeOverlay = null;
      ov.stop();
    }
  }

  T.startSelect = function () {
    if (!T.enabled) { if (T.toast) T.toast(tr('errCollectorDisabledHint', 'Trove Collector is turned off (click the toolbar icon to enable)')); return; }
    if (activeOverlay || !T.startRectOverlay) return;
    if (T.toast) T.toast(tr('toastSelectHint', 'Drag a rectangle over images to download (Esc to cancel)'));
    activeOverlay = T.startRectOverlay({
      layerId: 'trove-select-layer',
      boxId: 'trove-select-box',
      zIndex: 2147483645,
      layerBg: 'rgba(0,0,0,0.03)',
      boxCss: 'border:2px dashed rgb(240,160,75);background:rgba(240,160,75,0.12)',
      showBadge: false,
      onStop: function () { activeOverlay = null; },
      onSelect: function (r, e) {
        if (r.right - r.left < 6 && r.bottom - r.top < 6) return;   // 只是点了一下，不算选区
        const items = collect(r);
        if (!items.length) { if (T.toast) T.toast(tr('toastSelectNone', 'No collectable images in selection')); return; }
        if (T.openBatch) T.openBatch(items, { at: { x: e.clientX, y: e.clientY } });
        else if (T.collectMany) T.collectMany(items, { x: e.clientX, y: e.clientY });
      }
    });
  };

  T.selectItems = collect;   // 供探针与站点插件复用
  T.collectAll = function () {   // 整页检测（弹层「批量下载此页图片」用）
    return collect({ left: -1e7, top: -1e7, right: 1e7, bottom: 1e7 });
  };
  T.stopSelect = stop;       // 供总开关与探针调用
  if (T.onDisabled) T.onDisabled(stop);
})();
