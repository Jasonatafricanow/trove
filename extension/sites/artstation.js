/* Trove 采集 v3 —— ArtStation 站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'artstation',
    hosts: /(^|\.)artstation\.com$/i,
    card: '.artwork-image, .asset-image, gallery-grid-item, projects-list-item, .gallery-grid-item, .project-asset',
    mark: 'gallery-grid-item, projects-list-item, .gallery-grid-item, .artwork-image, .project-asset',
    urlMatch: /artstation\.com/i,
    upgradeUrl: function (raw) {
      if (!/artstation\.com\/p\/assets\//i.test(raw) || /\/4k\//i.test(raw)) return raw;
      return raw.replace(/\/(micro_square|smaller_square|small_square|small|medium)\//i, '/large/');
    },
    meta: {
      linkSel: 'a[href*="/artwork/"]',
      titleSel: '.gallery-grid-title, .project-title, figcaption',
      docTitleSel: 'h1.project-title, h1',
      authorSel: '.gallery-grid-name, .artist-name',
      docAuthorSel: '.artist-name a, .user-name'
    }
  });
})();
