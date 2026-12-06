/* Trove 采集 v3 —— 花瓣（Huaban）站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'huaban',
    hosts: /(^|\.)huaban\.com$/i,
    card: '[data-pin-id], .pin-item, [class*="PinCard"], [class*="pin-view"]',
    mark: '[data-pin-id], .pin-item, [class*="PinCard"]',
    urlMatch: /(huaban\.com|huabanimg\.com)/i,
    referer: 'https://huaban.com/',
    upgradeUrl: function (raw) {
      if (!/(huaban\.com|huabanimg\.com)\//i.test(raw)) return raw;
      try {
        const u = new URL(raw);
        u.pathname = u.pathname
          .replace(/_(fw|sq)\d+(?:webp|jpg|png)?$/i, '')
          .replace(/\/(fw|sq)\/\d+.*$/i, '');
        u.search = '';
        return u.href;
      } catch (e) {
        return raw.replace(/_(fw|sq)\d+(?:webp)?([?#].*)?$/i, '');
      }
    },
    meta: {
      linkSel: 'a[href*="/pins/"]',
      titleSel: '.description, [class*="title"], [class*="desc"]',
      authorSel: 'a[href*="/boards/"]'
    }
  });
})();
