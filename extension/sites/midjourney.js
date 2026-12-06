/* Trove 采集 v3 —— Midjourney 站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'midjourney',
    hosts: /(^|\.)midjourney\.com$/i,
    card: 'a[href*="/jobs/"], [data-job-id], [class*="jobCard"], [role="dialog"], figure',
    mark: 'a[href*="/jobs/"], [data-job-id]',
    urlMatch: /midjourney\.com/i,
    referer: 'https://www.midjourney.com/',
    preferUpload: true,
    upgradeUrl: function (raw) {
      if (!/cdn\.midjourney\.com\//i.test(raw)) return raw;
      try {
        const u = new URL(raw);
        u.pathname = u.pathname.replace(/\/(\d+_\d+)_\d+_N\.(webp|jpe?g|png)$/i, '/$1.png');
        u.search = '';
        return u.href;
      } catch (e) {
        return raw.replace(/\/(\d+_\d+)_\d+_N\.(webp|jpe?g|png)([?#].*)?$/i, '/$1.png');
      }
    },
    metaOf: function (card, img) {
      let prompt = '';
      let pageUrl = location.href;
      if (card) {
        const a = card.tagName === 'A' ? card : card.querySelector('a[href*="/jobs/"]');
        if (a && a.href) pageUrl = a.href;
        const pEl = card.querySelector('#fullPrompt, [class*="prompt"], p');
        if (pEl) prompt = String(pEl.textContent || '').replace(/\s+/g, ' ').trim();
      }
      if (!prompt && img && img.alt) prompt = String(img.alt).trim();
      if (!prompt) {
        const dp = document.querySelector('#fullPrompt, [data-testid="prompt"]');
        if (dp) prompt = String(dp.textContent || '').replace(/\s+/g, ' ').trim();
      }
      return {
        title: (prompt || document.title || 'midjourney').slice(0, 120),
        annotation: prompt.slice(0, 600),
        pageUrl: pageUrl
      };
    }
  });
})();
