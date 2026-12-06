/* Trove 采集 v4 —— Sketchfab 站点适配器（3D 模型高分辨率预览图 + 源链接与结构化备注） */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;

  function buildSketchfabAnnotation(pageUrl, author, statsText) {
    const lines = ['[Sketchfab 3D Model]'];
    if (author) lines.push('Author: ' + author);
    if (statsText) lines.push('Stats: ' + statsText);
    if (pageUrl) lines.push('3D Source: ' + pageUrl);
    return lines.join('\n');
  }

  T.defineSiteAdapter({
    id: 'sketchfab',
    hosts: /(^|\.)sketchfab\.com$/i,
    card: '.model-card, .c-model-card, [class*="model-card"], .card-model, figure',
    mark: '.model-card, .c-model-card, [class*="model-card"]',
    preferSrcset: true,
    urlMatch: /media\.sketchfab\.com\//i,
    urlReject: /\/avatars\//i,
    referer: 'https://sketchfab.com/',
    metaOf: function (card, img) {
      const link = card && card.querySelector ? card.querySelector('a[href*="/3d-models/"], a[href*="/models/"]') : null;
      const pageUrl = (link && link.href) ? link.href : location.href;
      const titleEl = card && card.querySelector ? card.querySelector('.model-name__label, .card-model__title, [class*="title"], h2, h3') : null;
      const authorEl = card && card.querySelector ? card.querySelector('.user-name__link, .card-model__author, [class*="author"] a') : null;
      const docTitle = document.querySelector('h1.model-name, h1');
      const docAuthor = document.querySelector('.author-name a, .user-name a');
      const title = (
        (titleEl && titleEl.textContent) ||
        (img && img.alt) ||
        (docTitle && docTitle.textContent) ||
        document.title ||
        'Sketchfab 3D'
      ).replace(/\s*-\s*3D model.*$/i, '').replace(/\s+/g, ' ').trim();
      const author = ((authorEl && authorEl.textContent) || (docAuthor && docAuthor.textContent) || '').replace(/\s+/g, ' ').trim();
      const statsEl = document.querySelector('.model-stats, .c-model-properties__stats');
      const stats = statsEl ? String(statsEl.textContent || '').replace(/\s+/g, ' ').trim().slice(0, 120) : '';
      const fullTitle = (title && author && title.indexOf(author) < 0) ? (title + '_' + author) : title;
      return {
        title: fullTitle.slice(0, 120),
        pageUrl: pageUrl,
        annotation: buildSketchfabAnnotation(pageUrl, author, stats)
      };
    }
  });

  // On 3D model detail pages, allow saving the high-res og:image preview + 3D model link when clicking near the WebGL viewer
  T.sourceHooks.push(function (el) {
    if (!/(^|\.)sketchfab\.com$/i.test(location.hostname)) return null;
    if (!/\/(3d-models|models)\//i.test(location.pathname)) return null;
    const inViewer = el && el.closest && el.closest('.viewer-container, .model-viewer, #js-viewer-container, .c-viewer');
    if (!inViewer) return null;
    const og = document.querySelector('meta[property="og:image"]');
    const url = og ? String(og.getAttribute('content') || '').trim() : '';
    if (!url || !/^https?:/i.test(url)) return null;
    const docTitle = document.querySelector('h1.model-name, h1');
    const docAuthor = document.querySelector('.author-name a, .user-name a');
    const title = ((docTitle && docTitle.textContent) || document.title || 'Sketchfab 3D')
      .replace(/\s*-\s*3D model.*$/i, '').replace(/\s+/g, ' ').trim();
    const author = docAuthor ? String(docAuthor.textContent || '').replace(/\s+/g, ' ').trim() : '';
    return {
      url: url,
      thumb: url,
      title: ((title && author) ? (title + '_' + author) : title).slice(0, 120),
      pageUrl: location.href,
      referer: 'https://sketchfab.com/',
      annotation: buildSketchfabAnnotation(location.href, author, ''),
      type: 'image',
      el: inViewer
    };
  });
})();
