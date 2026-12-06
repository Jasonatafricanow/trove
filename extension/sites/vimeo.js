/* Trove 采集 v4 —— Vimeo 站点适配器（高清封面 + MSE 视频当前帧与时间戳参考） */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;

  function cleanVimeoPageUrl(rawUrl) {
    try {
      const u = new URL(rawUrl || location.href);
      u.hash = '';
      return u.href;
    } catch (e) {
      return rawUrl || location.href;
    }
  }

  T.defineSiteAdapter({
    id: 'vimeo',
    hosts: /(^|\.)vimeo\.com$/i,
    card: 'article, [class*="VideoCard"], [class*="clip"], .iris_video-vital, figure',
    mark: '[class*="VideoCard"], .iris_video-vital',
    preferSrcset: true,
    urlMatch: /i\.vimeocdn\.com\/video\//i,
    referer: 'https://vimeo.com/',
    upgradeUrl: function (raw) {
      if (!/i\.vimeocdn\.com\/video\//i.test(raw)) return raw;
      try {
        const u = new URL(raw);
        ['mw', 'mh', 'q'].forEach(function (k) { u.searchParams.delete(k); });
        const m = /_(\d+)x(\d+)(\.[a-z0-9]+)?$/i.exec(u.pathname);
        if (m && parseInt(m[1], 10) < 1280) {
          u.pathname = u.pathname.replace(/_(\d+)x(\d+)(\.[a-z0-9]+)?$/i, '_1920x1080$3');
        }
        return u.href;
      } catch (e) {
        return raw;
      }
    },
    meta: {
      titleFromAlt: true,
      linkSel: 'a[href*="vimeo.com/"], a[href^="/"]',
      titleSel: ['h2', 'h3', '[class*="title"]'],
      docTitleSel: ['h1', '[data-testid="video-title"]'],
      authorSel: ['[class*="author"]', '[class*="owner"]', 'a[rel="author"]'],
      docAuthorSel: ['[data-testid="owner-name"]', '.clip_info-subline a', 'a[rel="author"]']
    },
    videoMetaOf: function (video, ctx) {
      const titleEl = document.querySelector('h1, [data-testid="video-title"]');
      const ogTitle = document.querySelector('meta[property="og:title"]');
      const authorEl = document.querySelector('[data-testid="owner-name"], .clip_info-subline a, a[rel="author"]');
      const title = (
        (titleEl && titleEl.textContent) ||
        (ogTitle && ogTitle.getAttribute('content')) ||
        document.title ||
        'Vimeo Video'
      ).replace(/\s+on\s+Vimeo\s*$/i, '').replace(/\s+/g, ' ').trim();
      const author = authorEl ? String(authorEl.textContent || '').replace(/\s+/g, ' ').trim() : '';
      const base = cleanVimeoPageUrl(location.href);
      const sec = (ctx && typeof ctx.sec === 'number') ? ctx.sec : Math.floor((video && video.currentTime) || 0);
      const tsUrl = sec > 0 ? (base + '#t=' + sec + 's') : base;
      return {
        site: 'vimeo',
        title: title,
        author: author,
        pageUrl: base,
        timestampUrl: tsUrl
      };
    }
  });
})();
