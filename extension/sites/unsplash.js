/* Trove 采集 v3 —— Unsplash 站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'unsplash',
    hosts: /(^|\.)unsplash\.com$/i,
    card: 'figure[itemprop="image"], figure, [data-test="photo-grid-masonry-figure"]',
    mark: 'figure[itemprop="image"], [data-test="photo-grid-masonry-figure"]',
    urlMatch: /images\.unsplash\.com\/photo-/i,
    upgradeUrl: function (raw) {
      if (!/images\.unsplash\.com\/photo-/i.test(raw)) return raw;
      try {
        const u = new URL(raw);
        ['w', 'h', 'fit', 'crop', 'dpr', 'fm', 'auto', 'q'].forEach(function (k) { u.searchParams.delete(k); });
        u.searchParams.set('q', '100');
        return u.href;
      } catch (e) {
        return raw.split('?')[0];
      }
    },
    meta: {
      titleFromAlt: true,
      linkSel: 'a[href*="/photos/"]',
      authorSel: 'a[href^="/@"]'
    }
  });
})();
