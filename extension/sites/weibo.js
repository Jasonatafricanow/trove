/* Trove 采集 v3 —— 微博（Weibo）站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'weibo',
    hosts: /(^|\.)weibo\.(com|cn)$/i,
    card: 'article, .woo-picture-main, .WB_cardwrap, [class*="Feed_wrap"], [class*="picture_item"]',
    mark: '.woo-picture-main, [class*="picture_item"]',
    urlMatch: /sinaimg\.cn/i,
    urlReject: /tvax\d\.sinaimg\.cn\/crop/i,
    referer: 'https://weibo.com/',
    preferUpload: true,
    upgradeUrl: function (raw) {
      if (!/sinaimg\.cn\//i.test(raw)) return raw;
      return raw.replace(
        /\/(orj\d+|mw690|mw1024|bmiddle|thumbnail|thumb\d+|wap\d+|small|square)\//i,
        '/large/'
      );
    },
    metaOf: function (card, img) {
      const target = card || img;
      const feed = target && target.closest ? target.closest('article, .WB_cardwrap, [class*="Feed_wrap"]') : null;
      if (!feed) return { title: '', pageUrl: location.href };
      const authorEl = feed.querySelector('[class*="head_name"], .WB_info a, header a');
      const textEl = feed.querySelector('[class*="detail_wbtext"], .WB_text');
      const author = authorEl ? String(authorEl.textContent || '').trim() : '';
      const body = textEl ? String(textEl.textContent || '').replace(/\s+/g, ' ').trim() : '';
      const link = feed.querySelector('a[class*="head-info_time"], a[href*="/detail/"]');
      return {
        title: [author, body].filter(Boolean).join('_').slice(0, 120),
        pageUrl: (link && link.href) ? link.href : location.href,
        annotation: body.slice(0, 300)
      };
    }
  });
})();
