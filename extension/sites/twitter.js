/* Trove 采集 v3 —— X / Twitter 站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'twitter',
    hosts: /(^|\.)(x|twitter)\.com$/i,
    card: '[data-testid="tweetPhoto"], article[data-testid="tweet"], [data-testid="swipe-to-dismiss"]',
    mark: '[data-testid="tweetPhoto"]',
    requireCard: true,
    urlReject: /profile_images|emoji\/v2/i,
    upgradeUrl: function (raw) {
      if (!/pbs\.twimg\.com\/media\//i.test(raw)) return raw;
      try {
        const u = new URL(raw);
        if (u.searchParams.has('name') || u.searchParams.has('format')) {
          u.searchParams.set('name', 'orig');
          return u.href;
        }
        if (/:(thumb|small|medium|large|\d+x\d+)$/i.test(u.pathname)) {
          u.pathname = u.pathname.replace(/:[^/]+$/, ':orig');
          return u.href;
        }
        u.searchParams.set('name', 'orig');
        return u.href;
      } catch (e) {
        return raw.replace(/([?&]name=)[^&]+/i, '$1orig');
      }
    },
    metaOf: function (card) {
      const article = card && card.closest ? card.closest('article[data-testid="tweet"]') : null;
      if (!article) return { title: '', pageUrl: location.href };
      let handle = '';
      const userLinks = article.querySelectorAll('[data-testid="User-Name"] a[href^="/"]');
      for (let i = 0; i < userLinks.length; i++) {
        const txt = (userLinks[i].textContent || '').trim();
        if (txt.indexOf('@') === 0) { handle = txt; break; }
      }
      const textEl = article.querySelector('[data-testid="tweetText"]');
      const body = textEl ? String(textEl.textContent || '').replace(/\s+/g, ' ').trim() : '';
      const statusLink = article.querySelector('a[href*="/status/"]');
      const pageUrl = statusLink && statusLink.href ? statusLink.href : location.href;
      return {
        title: [handle, body].filter(Boolean).join('_').slice(0, 120),
        pageUrl: pageUrl,
        annotation: body.slice(0, 300)
      };
    }
  });
})();
