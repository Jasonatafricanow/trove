/* Trove 采集 v3 —— Behance 站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'behance',
    hosts: /(^|\.)behance\.net$/i,
    card: '.ProjectCoverNeue-root-B1h, .project-module, .ImageElement-root-kir, [class*="ProjectCover"], [class*="ImageElement"]',
    mark: '[class*="ProjectCover"], .project-module, [class*="ImageElement"]',
    urlMatch: /behance\.net/i,
    upgradeUrl: function (raw) {
      if (!/behance\.net\//i.test(raw) || /\/project_modules\/(source|max_3840|fs)\//i.test(raw)) return raw;
      return raw.replace(
        /\/project_modules\/(disp|max_1200|max_1200_webp|1400|1400_opt_1|hd|2800_opt_1)\//i,
        '/project_modules/fs/'
      );
    },
    meta: {
      linkSel: 'a[href*="/gallery/"]',
      titleSel: '[class*="Title-title"], a[class*="title"]',
      docTitleSel: 'h1',
      authorSel: '[class*="Owners-owner"], [class*="owner"]'
    }
  });
})();
