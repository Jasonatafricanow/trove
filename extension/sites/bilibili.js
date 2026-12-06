/* Trove 采集 v3 —— B站（Bilibili）站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'bilibili',
    hosts: /(^|\.)bilibili\.com$/i,
    card: '.bili-video-card, .bili-album__preview__picture, .opus-module-content, .bili-dyn-item, .article-holder',
    mark: '.bili-video-card, .bili-album__preview__picture, .bili-dyn-item',
    urlMatch: /hdslb\.com/i,
    urlReject: /\/bfs\/face\//i,
    referer: 'https://www.bilibili.com/',
    upgradeUrl: function (raw) {
      if (!/hdslb\.com\//i.test(raw)) return raw;
      return raw.replace(/^http:\/\//i, 'https://').replace(/@[^/?#]+([?#].*)?$/, '');
    },
    meta: {
      linkSel: 'a[href*="/video/"], a[href*="/opus/"]',
      titleSel: '.bili-video-card__info--tit, .opus-module-title, .bili-rich-text__content',
      docTitleSel: 'h1.video-title, h1.title, h1',
      authorSel: '.bili-video-card__info--author, .bili-dyn-title__text, .up-name'
    }
  });
})();
