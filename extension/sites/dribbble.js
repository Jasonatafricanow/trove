/* Trove 采集 v3 —— Dribbble 站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'dribbble',
    hosts: /(^|\.)dribbble\.com$/i,
    card: 'li.shot-thumbnail, .shot-thumbnail-base, .media-shot, .v-img-block',
    mark: 'li.shot-thumbnail, .media-shot',
    urlMatch: /dribbble\.com/i,
    upgradeUrl: function (raw) {
      if (!/cdn\.dribbble\.com\//i.test(raw)) return raw;
      try {
        const u = new URL(raw);
        if (/\/(userupload|users\/\d+\/screenshots)\//i.test(u.pathname)) {
          ['resize', 'compress', 'vertical', 'format'].forEach(function (k) { u.searchParams.delete(k); });
          return u.href;
        }
        return raw;
      } catch (e) {
        return raw.split('?')[0];
      }
    },
    meta: {
      linkSel: 'a.shot-thumbnail-link, a[href*="/shots/"]',
      titleSel: '.shot-title, .accessibility-text',
      docTitleSel: 'h1.shot-header-title, h1',
      authorSel: '.display-name, .user-information a'
    }
  });
})();
