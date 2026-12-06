/* Trove 采集 v4 —— YouTube 站点适配器（高清封面 + MSE 视频当前帧与时间戳参考） */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;

  function extractYouTubeVideoId(rawUrl) {
    try {
      const u = new URL(rawUrl || location.href);
      if (/^youtu\.be$/i.test(u.hostname)) {
        return u.pathname.replace(/^\/+/, '').split('/')[0] || '';
      }
      const v = u.searchParams.get('v');
      if (v) return v;
      const m = /^\/(?:shorts|embed|live|v)\/([A-Za-z0-9_-]{6,})/.exec(u.pathname);
      if (m && m[1]) return m[1];
    } catch (e) {}
    return '';
  }

  T.defineSiteAdapter({
    id: 'youtube',
    hosts: /(^|\.)youtube\.com$|^youtu\.be$/i,
    card: 'ytd-rich-item-renderer, ytd-video-renderer, ytd-compact-video-renderer, ytd-grid-video-renderer, ytd-playlist-video-renderer, ytd-thumbnail',
    mark: 'ytd-rich-item-renderer, ytd-video-renderer, ytd-grid-video-renderer',
    urlMatch: /ytimg\.com\/vi(?:_webp)?\//i,
    referer: 'https://www.youtube.com/',
    upgradeUrl: function (raw) {
      const m = /ytimg\.com\/vi(?:_webp)?\/([A-Za-z0-9_-]{6,})\/([^/?#]+)/i.exec(raw);
      if (!m || !m[1]) return raw;
      if (/^maxresdefault\./i.test(m[2])) return 'https://i.ytimg.com/vi/' + m[1] + '/maxresdefault.jpg';
      return 'https://i.ytimg.com/vi/' + m[1] + '/maxresdefault.jpg';
    },
    metaOf: function (card, img) {
      const link = card && card.querySelector ? card.querySelector('a#video-title, a#video-title-link, a#thumbnail, a[href*="/watch?v="], a[href*="/shorts/"]') : null;
      const pageUrl = (link && link.href) ? link.href : location.href;
      const titleEl = card && card.querySelector ? card.querySelector('#video-title, h3 a, span#video-title') : null;
      const chanEl = card && card.querySelector ? card.querySelector('ytd-channel-name #text a, #channel-name a, #channel-name #text') : null;
      const title = (titleEl ? String(titleEl.textContent || '') : ((img && img.alt) || document.title || '')).replace(/\s+/g, ' ').trim();
      const author = chanEl ? String(chanEl.textContent || '').replace(/\s+/g, ' ').trim() : '';
      const fullTitle = (title && author && title.indexOf(author) < 0) ? (title + '_' + author) : (title || author);
      return {
        title: fullTitle.slice(0, 120),
        pageUrl: pageUrl,
        annotation: author ? ('YouTube · ' + author + '\n' + pageUrl) : ('YouTube\n' + pageUrl)
      };
    },
    videoMetaOf: function (video, ctx) {
      const vid = extractYouTubeVideoId(location.href);
      const canonical = vid ? ('https://www.youtube.com/watch?v=' + vid) : location.href;
      const titleEl = document.querySelector('h1.ytd-watch-metadata yt-formatted-string, #title h1 yt-formatted-string, ytd-reel-video-renderer[is-active] h2');
      const chanEl = document.querySelector('ytd-watch-metadata ytd-channel-name #text a, #owner #channel-name a, #upload-info #channel-name a');
      const ogTitle = document.querySelector('meta[property="og:title"]');
      const title = (
        (titleEl && titleEl.textContent) ||
        (ogTitle && ogTitle.getAttribute('content')) ||
        document.title ||
        'YouTube Video'
      ).replace(/\s*-\s*YouTube\s*$/i, '').replace(/\s+/g, ' ').trim();
      const author = chanEl ? String(chanEl.textContent || '').replace(/\s+/g, ' ').trim() : '';
      const sec = (ctx && typeof ctx.sec === 'number') ? ctx.sec : Math.floor((video && video.currentTime) || 0);
      const tsUrl = sec > 0 ? (canonical + (canonical.indexOf('?') >= 0 ? '&' : '?') + 't=' + sec) : canonical;
      return {
        site: 'youtube',
        title: title,
        author: author,
        pageUrl: canonical,
        timestampUrl: tsUrl
      };
    }
  });
})();
