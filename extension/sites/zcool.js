/* Trove 采集 v4 —— 站酷（Zcool）站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'zcool',
    hosts: /(^|\.)zcool\.com\.cn$/i,
    card: '.work-list-box .card-box, .card-box, .work-show-box .reveal-work-wrap, .photo-information-content, [class*="WorkCard"], [class*="workImg"], figure',
    mark: '.card-box, .reveal-work-wrap, [class*="WorkCard"]',
    urlMatch: /(img\.zcool\.cn|zcool\.cn)/i,
    urlReject: /(\/avatar\/|head\.jpg|\/icon\/|z_avatar)/i,
    referer: 'https://www.zcool.com.cn/',
    upgradeUrl: function (raw) {
      if (!/zcool\.cn\//i.test(raw)) return raw;
      try {
        const u = new URL(raw.replace(/^http:\/\//i, 'https://'));
        u.searchParams.delete('x-oss-process');
        u.pathname = u.pathname.replace(/@[^/?#]+$/, '');
        return u.href;
      } catch (e) {
        return raw.replace(/^http:\/\//i, 'https://').replace(/@[^/?#]+([?#].*)?$/, '');
      }
    },
    meta: {
      linkSel: 'a[href*="/work/"]',
      titleSel: ['.card-info-title a', '.title-content', 'a[title]', 'h2', 'h3'],
      docTitleSel: ['h1', '.work-title', '.details-contitle-box h2'],
      authorSel: ['.card-item a[href*="/u/"]', '.user-avatar a', 'a[href*="/u/"]'],
      docAuthorSel: ['.author-info a[href*="/u/"]', '.author-name', 'a[href*="/u/"]']
    }
  });
})();
