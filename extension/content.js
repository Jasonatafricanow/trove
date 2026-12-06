/* Trove 采集 v2 —— content script 入口：右键菜单、快捷键与页面元信息桥接。
 * 拖拽在 drag.js 里（D8：不依赖原生 dragstart），截图在 capture.js 里。
 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || T.contentInstalled) return;
  T.contentInstalled = true;
  const tr = T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };

  let lastTarget = null;
  window.addEventListener('contextmenu', function (e) { lastTarget = e.target; }, true);

  chrome.runtime.onMessage.addListener(function (msg, sender, reply) {
    if (!msg || !msg.type) return false;

    if (msg.type === 'trove:toast') {
      if (T.toast && msg.text) T.toast(msg.text);
      reply({ ok: true });
      return false;
    }
    if (msg.type === 'trove:page-meta') {
      reply(T.collectPageMeta ? T.collectPageMeta() : { ok: true, title: document.title, url: location.href });
      return false;
    }
    if (msg.type === 'trove:selection-meta') {
      reply(T.collectSelectionMeta ? T.collectSelectionMeta(msg.selectionText || '') : { ok: false, text: msg.selectionText || '' });
      return false;
    }
    if (msg.type === 'trove:archive-page') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (!T.collectWebArchive) { reply({ ok: false, error: tr('errArchiveModuleMissing', 'Archive module not loaded') }); return false; }
      T.collectWebArchive(msg).then(
        function (r) { reply(r); },
        function (e) { reply({ ok: false, error: String((e && e.message) || e) }); }
      );
      return true;
    }
    if (msg.type === 'trove:extract-palette') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (!T.collectPagePalette) { reply({ ok: false, error: tr('errPaletteModuleMissing', 'Palette module not loaded') }); return false; }
      T.collectPagePalette(msg).then(
        function (r) { reply(r); },
        function (e) { reply({ ok: false, error: String((e && e.message) || e) }); }
      );
      return true;
    }
    if (msg.type === 'trove:select') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (T.startSelect) T.startSelect();
      reply({ ok: true });
      return false;
    }
    if (msg.type === 'trove:capture-region') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      if (T.startRegionCapture) T.startRegionCapture();
      reply({ ok: true });
      return false;
    }
    if (msg.type === 'trove:batch') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      const items = T.collectAll ? T.collectAll() : [];
      if (T.openBatch) T.openBatch(items);
      reply({ ok: true, count: items.length });
      return false;
    }
    if (msg.type === 'trove:context-collect') {
      if (!T.enabled) { reply({ ok: false, off: true }); return false; }
      const url = msg.srcUrl || msg.linkUrl || '';
      const passUrl = (/^https?:/i.test(url) || (T.isInlineMediaUri && T.isInlineMediaUri(url))) ? url : '';
      T.collectElement(lastTarget, passUrl);
      reply({ ok: true });
      return false;
    }
    return false;
  });
})();
