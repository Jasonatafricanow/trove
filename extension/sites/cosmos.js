/* Trove 采集 v4 —— Cosmos（cosmos.so）站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'cosmos',
    hosts: /(^|\.)cosmos\.so$/i,
    card: '[data-testid*="element" i], [data-testid*="card" i], a[href*="/e/"], figure, article',
    mark: '[data-testid*="element" i], a[href*="/e/"], figure',
    preferSrcset: true,
    urlMatch: /(cdn\.cosmos\.so|cosmos\.so)/i,
    urlReject: /\/avatars?\//i,
    referer: 'https://www.cosmos.so/',
    upgradeUrl: function (raw) {
      if (!/cdn\.cosmos\.so\//i.test(raw)) return raw;
      try {
        const u = new URL(raw);
        ['w', 'h', 'width', 'height', 'q', 'quality', 'fit', 'dpr', 'auto'].forEach(function (k) {
          u.searchParams.delete(k);
        });
        return u.href;
      } catch (e) {
        return raw.split('?')[0];
      }
    },
    metaOf: function (card, img) {
      const link = card && card.querySelector ? card.querySelector('a[href*="/e/"]') : (card && card.tagName === 'A' ? card : null);
      const pageUrl = (link && link.href) ? link.href : location.href;
      const alt = (img && img.alt) ? String(img.alt).trim() : '';
      const heading = document.querySelector('h1');
      const title = (alt || (heading && heading.textContent) || document.title || 'Cosmos').replace(/\s+/g, ' ').trim();
      const srcLink = document.querySelector('a[rel~="noopener"][href^="http"]:not([href*="cosmos.so"])');
      const annotation = srcLink && srcLink.href ? ('Cosmos Source: ' + srcLink.href) : '';
      return {
        title: title.slice(0, 120),
        pageUrl: pageUrl,
        annotation: annotation
      };
    }
  });
})();
