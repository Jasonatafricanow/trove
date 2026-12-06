/* Trove 采集 v3 —— Instagram 站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'instagram',
    hosts: /(^|\.)instagram\.com$/i,
    card: 'article, [role="dialog"] [role="presentation"], ._aagv, ._aagu',
    mark: 'article, ._aagu',
    requireCard: true,
    preferSrcset: true,
    preferUpload: true,
    metaOf: function (card, img) {
      const art = card && card.closest ? (card.closest('article') || card) : null;
      let user = '';
      let pageUrl = location.href;
      if (art) {
        const hA = art.querySelector('header a[href^="/"]');
        if (hA) user = String(hA.textContent || '').trim();
        const postA = art.querySelector('a[href*="/p/"], a[href*="/reel/"]');
        if (postA && postA.href) pageUrl = postA.href;
      }
      const alt = (img && img.alt) ? String(img.alt).trim() : '';
      return {
        title: [user, alt].filter(Boolean).join('_').slice(0, 120),
        pageUrl: pageUrl,
        annotation: alt.slice(0, 300)
      };
    }
  });
})();
