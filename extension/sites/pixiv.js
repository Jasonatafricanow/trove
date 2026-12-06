/* Trove 采集 v3 —— Pixiv 站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'pixiv',
    hosts: /(^|\.)pixiv\.net$/i,
    card: 'figure, [role="presentation"], li[size], div[type="illust"], .ranking-item',
    mark: 'figure, div[type="illust"], .ranking-item',
    urlMatch: /pximg\.net/i,
    referer: 'https://www.pixiv.net/',
    preferUpload: true,
    upgradeUrl: function (raw, el, card) {
      const container = (el && el.tagName === 'IMG') ? el : card;
      if (container && container.closest) {
        const origA = container.closest('a[href*="i.pximg.net/img-original/"]') ||
          (container.querySelector ? container.querySelector('a[href*="i.pximg.net/img-original/"]') : null);
        if (origA && origA.href) return origA.href;
      }
      if (!/pximg\.net\//i.test(raw)) return raw;
      return raw
        .replace(/\/c\/[^/]+\/(img-master|custom-thumb)\//i, '/img-master/')
        .replace(/_(square|custom)1200(\.[a-z0-9]+)$/i, '_master1200$2');
    },
    metaOf: function (card, img, el) {
      const host = card || el;
      let title = '';
      let author = '';
      let pageUrl = location.href;
      const h1 = document.querySelector('main h1, figcaption h1');
      if (h1 && host && host.closest && host.closest('main, figure')) {
        title = String(h1.textContent || '').trim();
      }
      if (!title && host && host.querySelector) {
        const a = host.querySelector('a[href*="/artworks/"]');
        if (a) {
          pageUrl = a.href || pageUrl;
          title = (a.getAttribute('title') || a.textContent || '').trim();
        }
      }
      const userA = (host && host.querySelector && host.querySelector('a[href*="/users/"]')) ||
        document.querySelector('aside a[href*="/users/"]');
      if (userA) author = String(userA.textContent || '').trim();
      const out = (title && author && title.indexOf(author) < 0) ? (title + '_' + author) : (title || author);
      return { title: out.replace(/\s+/g, ' ').trim().slice(0, 120), pageUrl: pageUrl };
    }
  });
})();
