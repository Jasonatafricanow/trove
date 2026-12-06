/* Trove 采集 v4 —— Poly Haven（polyhaven.com）站点适配器（HDRI / 贴图 / 3D 模型高清预览 + CC0 源链接） */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || !T.defineSiteAdapter) return;

  function inferPolyHavenCategory(url, card) {
    const path = String(location.pathname || '').toLowerCase();
    const cardTxt = card ? String(card.textContent || '').toLowerCase() : '';
    if (path.indexOf('/hdris') >= 0 || /\bhdri\b/.test(cardTxt)) return 'HDRI';
    if (path.indexOf('/textures') >= 0 || /\btexture\b/.test(cardTxt)) return 'Texture';
    if (path.indexOf('/models') >= 0 || /\b3d model\b|\bmodel\b/.test(cardTxt)) return '3D Model';
    const crumb = document.querySelector('nav[aria-label*="breadcrumb" i], [class*="Breadcrumb"]');
    if (crumb) {
      const ct = String(crumb.textContent || '').toLowerCase();
      if (ct.indexOf('hdri') >= 0) return 'HDRI';
      if (ct.indexOf('texture') >= 0) return 'Texture';
      if (ct.indexOf('model') >= 0) return '3D Model';
    }
    return 'Asset';
  }

  T.defineSiteAdapter({
    id: 'polyhaven',
    hosts: /(^|\.)polyhaven\.com$/i,
    card: 'a[href*="/a/"], [class*="GridItem"], [class*="AssetCard"], figure, [class*="Preview"]',
    mark: 'a[href*="/a/"], [class*="GridItem"], [class*="AssetCard"]',
    preferSrcset: true,
    urlMatch: /(cdn\.polyhaven\.com|dl\.polyhaven\.org)\//i,
    referer: 'https://polyhaven.com/',
    upgradeUrl: function (raw) {
      if (!/cdn\.polyhaven\.com\/asset_img\//i.test(raw)) return raw;
      try {
        const u = new URL(raw);
        if (/^\/asset_img\/thumbs\//i.test(u.pathname)) {
          u.pathname = u.pathname.replace(/^\/asset_img\/thumbs\//i, '/asset_img/primary/');
        }
        ['width', 'height', 'w', 'h', 'resize'].forEach(function (k) { u.searchParams.delete(k); });
        return u.href;
      } catch (e) {
        return raw.replace(/\/asset_img\/thumbs\//i, '/asset_img/primary/').split('?')[0];
      }
    },
    metaOf: function (card, img) {
      const link = (card && card.tagName === 'A' && card.matches && card.matches('a[href*="/a/"]'))
        ? card
        : (card && card.querySelector ? card.querySelector('a[href*="/a/"]') : null);
      let pageUrl = (link && link.href) ? link.href : location.href;
      let slugMatch = /\/a\/([A-Za-z0-9_-]+)/.exec(pageUrl);
      if (!slugMatch && img && (img.currentSrc || img.src)) {
        slugMatch = /\/asset_img\/(?:thumbs|primary|renders)\/([A-Za-z0-9_-]+)\./i.exec(img.currentSrc || img.src);
      }
      if (slugMatch && slugMatch[1]) {
        pageUrl = 'https://polyhaven.com/a/' + slugMatch[1];
      }
      const titleEl = card && card.querySelector ? card.querySelector('h1, h2, h3, [class*="name"], [class*="title"]') : null;
      const docTitle = document.querySelector('h1');
      const rawTitle = (
        (titleEl && titleEl.textContent) ||
        (img && img.alt) ||
        (docTitle && docTitle.textContent) ||
        (slugMatch ? slugMatch[1].replace(/_/g, ' ') : '') ||
        'Poly Haven Asset'
      ).replace(/\s*•\s*Poly Haven\s*$/i, '').replace(/\s+/g, ' ').trim();
      const cat = inferPolyHavenCategory(pageUrl, card);
      const lines = [
        '[Poly Haven CC0 ' + cat + ']',
        'Source: ' + pageUrl
      ];
      return {
        title: (rawTitle + ' (' + cat + ')').slice(0, 120),
        pageUrl: pageUrl,
        annotation: lines.join('\n')
      };
    }
  });
})();
