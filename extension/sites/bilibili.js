/* Trove 采集 v4 —— B站（Bilibili）站点高画质适配器（原图 + MSE 视频截帧与时间戳参考） */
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
    },
    videoMetaOf: function (video, ctx) {
      const titleEl = document.querySelector('h1.video-title, .video-title, h1.title');
      const upEl = document.querySelector('.up-name, .up-info-container .name, a.up-name');
      const title = ((titleEl && titleEl.textContent) || document.title || 'Bilibili')
        .replace(/_哔哩哔哩_bilibili\s*$/i, '').replace(/\s+/g, ' ').trim();
      const author = upEl ? String(upEl.textContent || '').replace(/\s+/g, ' ').trim() : '';
      let baseUrl = location.href;
      let tsUrl = location.href;
      const sec = (ctx && typeof ctx.sec === 'number') ? ctx.sec : Math.floor((video && video.currentTime) || 0);
      try {
        const u = new URL(location.href);
        const keepP = u.searchParams.get('p');
        const clean = new URL(u.origin + u.pathname);
        if (keepP) clean.searchParams.set('p', keepP);
        baseUrl = clean.href;
        if (sec > 0) clean.searchParams.set('t', String(sec));
        tsUrl = clean.href;
      } catch (e) {}
      return {
        site: 'bilibili',
        title: title,
        author: author,
        pageUrl: baseUrl,
        timestampUrl: tsUrl
      };
    }
  });
})();
