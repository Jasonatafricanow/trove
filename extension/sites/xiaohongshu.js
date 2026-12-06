/* Trove 采集 v3 —— 小红书（RedNote）站点高画质适配器 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;
  T.defineSiteAdapter({
    id: 'xiaohongshu',
    flag: 'xhsInstalled',
    hosts: /(^|\.)xiaohongshu\.com$|(^|\.)rednote\.com$/i,
    card: 'section.note-item, .note-item, #noteContainer, .note-container, .note-detail-mask',
    mark: 'section.note-item, .note-item',
    requireCard: true,
    meta: {
      titleSel: ['#detail-title', '.title', 'a.title', '.desc'],
      authorSel: ['a.author', '.author', 'a.name', '.name', '.username']
    }
  });
})();
