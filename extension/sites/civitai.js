/* Trove 采集 v3 —— Civitai 站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'civitai',
    hosts: /(^|\.)civitai\.(com|green)$/i,
    card: 'a[href*="/images/"], a[href*="/models/"], [class*="MasonryCard"], [class*="ImageGuard"], figure',
    mark: 'a[href*="/images/"], [class*="MasonryCard"]',
    urlMatch: /civitai\.(com|green)/i,
    upgradeUrl: function (raw) {
      if (!/image\.civitai\.(com|green)\//i.test(raw)) return raw;
      try {
        const u = new URL(raw);
        const segs = u.pathname.split('/');
        if (segs.length >= 5 && /=/.test(segs[3])) {
          segs[3] = 'original=true';
          u.pathname = segs.join('/');
          return u.href;
        }
      } catch (e) {}
      return raw.replace(/\/(anim=[^/]+|width=\d+[^/]*)\//i, '/original=true/');
    },
    meta: {
      linkSel: 'a[href*="/images/"], a[href*="/models/"]',
      titleSel: 'h1, h2, h3, [class*="title"]',
      docTitleSel: 'h1'
    }
  });
})();
