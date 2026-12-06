/* Trove 采集 v4 —— Are.na（are.na）站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'arena',
    hosts: /(^|\.)are\.na$/i,
    card: '[data-testid="block"], [class*="Block"], a[href*="/block/"], figure',
    mark: '[data-testid="block"], a[href*="/block/"]',
    preferSrcset: true,
    urlMatch: /(d2w9rnfcy7mm78\.cloudfront\.net|images\.are\.na|are\.na)/i,
    urlReject: /\/avatars?\//i,
    referer: 'https://www.are.na/',
    upgradeUrl: function (raw, el, card) {
      // Check if block detail exposes an explicit original CloudFront link
      if (card && card.querySelector) {
        const origA = card.querySelector('a[href*="d2w9rnfcy7mm78.cloudfront.net/"][href*="/original_"]');
        if (origA && origA.href) return origA.href;
      }
      if (/d2w9rnfcy7mm78\.cloudfront\.net\//i.test(raw)) {
        if (/\/original_/i.test(raw)) return raw;
        return raw.replace(/\/(thumb|square|display|medium)_/i, '/large_');
      }
      if (/images\.are\.na\//i.test(raw)) {
        try {
          const u = new URL(raw);
          ['w', 'h', 'width', 'height', 'dpr', 'fit'].forEach(function (k) { u.searchParams.delete(k); });
          return u.href;
        } catch (e) {}
      }
      return raw;
    },
    metaOf: function (card, img) {
      const link = card && card.matches && card.matches('a[href*="/block/"]')
        ? card
        : (card && card.querySelector ? card.querySelector('a[href*="/block/"]') : null);
      const pageUrl = (link && link.href) ? link.href : location.href;
      let blockTitle = (img && img.alt) ? String(img.alt).trim() : '';
      if (!blockTitle && card && card.querySelector) {
        const tEl = card.querySelector('[class*="Title"], figcaption, h2, h3');
        if (tEl) blockTitle = String(tEl.textContent || '').replace(/\s+/g, ' ').trim();
      }
      const chEl = document.querySelector('h1, [class*="ChannelTitle"]');
      const channel = chEl ? String(chEl.textContent || '').replace(/\s+/g, ' ').trim() : '';
      const title = (blockTitle && channel && blockTitle.indexOf(channel) < 0)
        ? (blockTitle + '_' + channel)
        : (blockTitle || channel || document.title || 'Are.na');
      return {
        title: title.slice(0, 120),
        pageUrl: pageUrl,
        annotation: channel ? ('Are.na Channel: ' + channel) : ''
      };
    }
  });
})();
