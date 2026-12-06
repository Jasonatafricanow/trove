/* Trove 采集 v3 —— 网页色板提取器（纯原生 ES，零构建、零新增权限）
 * 职责：
 *   1) 基于可见区截图 Canvas 6 色 K-Means 聚类提取主色调与点缀色；
 *   2) 提取页面 :root / html CSS 自定义变量（--* 颜色与设计 Token）；
 *   3) 打包直传 POST /api/collect/asset（kind: 'palette'）。
 */
(function () {
  'use strict';
  const T = (window.Trove = window.Trove || {});

  function clampByte(v) {
    const n = Math.round(Number(v) || 0);
    return n < 0 ? 0 : (n > 255 ? 255 : n);
  }

  function rgbToHex(r, g, b) {
    return '#' + [clampByte(r), clampByte(g), clampByte(b)].map(function (c) {
      const h = c.toString(16).toUpperCase();
      return h.length === 1 ? ('0' + h) : h;
    }).join('');
  }

  function parseCssColorToHex(raw) {
    const s = String(raw || '').trim();
    if (!s) return '';
    const mHex6 = /^#([0-9a-f]{6})$/i.exec(s);
    if (mHex6) return '#' + mHex6[1].toUpperCase();
    const mHex3 = /^#([0-9a-f]{3})$/i.exec(s);
    if (mHex3) {
      const h = mHex3[1].toUpperCase();
      return '#' + h[0] + h[0] + h[1] + h[1] + h[2] + h[2];
    }
    const mRgb = /^rgba?\(\s*([\d.]+)\s*[,\s]\s*([\d.]+)\s*[,\s]\s*([\d.]+)(?:\s*[,/]\s*([\d.]+%?))?\s*\)$/i.exec(s);
    if (mRgb) {
      if (mRgb[4] !== undefined) {
        const a = String(mRgb[4]).indexOf('%') >= 0 ? parseFloat(mRgb[4]) / 100 : parseFloat(mRgb[4]);
        if (a <= 0.05) return '';
      }
      return rgbToHex(parseFloat(mRgb[1]), parseFloat(mRgb[2]), parseFloat(mRgb[3]));
    }
    return '';
  }

  function colorDistSq(a, b) {
    const dr = a[0] - b[0];
    const dg = a[1] - b[1];
    const db = a[2] - b[2];
    // Perceptually weighted RGB distance
    return dr * dr * 0.299 + dg * dg * 0.587 + db * db * 0.114;
  }

  function saturationOf(rgb) {
    const mx = Math.max(rgb[0], rgb[1], rgb[2]);
    const mn = Math.min(rgb[0], rgb[1], rgb[2]);
    return mx <= 0 ? 0 : (mx - mn) / mx;
  }

  // Deterministic K-Means++ 6-color clustering on sampled RGB pixels
  function clusterSixColors(samples) {
    const K = 6;
    if (!samples || !samples.length) return [];
    if (samples.length <= K) {
      return samples.map(function (p) { return rgbToHex(p[0], p[1], p[2]); });
    }

    // Seed 1: pick highest-chroma mid-tone sample (or first sample) for deterministic vibrant anchor
    let firstIdx = 0;
    let bestSeedScore = -1;
    for (let i = 0; i < samples.length; i++) {
      const p = samples[i];
      const sat = saturationOf(p);
      const lum = (p[0] * 0.299 + p[1] * 0.587 + p[2] * 0.114) / 255;
      const sc = sat * (1 - Math.abs(lum - 0.52));
      if (sc > bestSeedScore) {
        bestSeedScore = sc;
        firstIdx = i;
      }
    }

    const centroids = [samples[firstIdx].slice()];
    // Furthest-point seeding (deterministic K-Means++)
    while (centroids.length < K) {
      let bestIdx = 0;
      let bestMinD = -1;
      for (let i = 0; i < samples.length; i++) {
        let minD = Infinity;
        for (let c = 0; c < centroids.length; c++) {
          const d = colorDistSq(samples[i], centroids[c]);
          if (d < minD) minD = d;
        }
        if (minD > bestMinD) {
          bestMinD = minD;
          bestIdx = i;
        }
      }
      centroids.push(samples[bestIdx].slice());
    }

    const counts = new Array(K).fill(0);
    for (let iter = 0; iter < 8; iter++) {
      const sumR = new Array(K).fill(0);
      const sumG = new Array(K).fill(0);
      const sumB = new Array(K).fill(0);
      for (let c = 0; c < K; c++) counts[c] = 0;

      for (let i = 0; i < samples.length; i++) {
        const p = samples[i];
        let bestC = 0;
        let bestD = Infinity;
        for (let c = 0; c < K; c++) {
          const d = colorDistSq(p, centroids[c]);
          if (d < bestD) { bestD = d; bestC = c; }
        }
        counts[bestC]++;
        sumR[bestC] += p[0];
        sumG[bestC] += p[1];
        sumB[bestC] += p[2];
      }
      for (let c = 0; c < K; c++) {
        if (counts[c] > 0) {
          centroids[c][0] = sumR[c] / counts[c];
          centroids[c][1] = sumG[c] / counts[c];
          centroids[c][2] = sumB[c] / counts[c];
        }
      }
    }

    const ranked = [];
    for (let c = 0; c < K; c++) {
      if (counts[c] <= 0) continue;
      ranked.push({
        hex: rgbToHex(centroids[c][0], centroids[c][1], centroids[c][2]),
        rgb: centroids[c],
        count: counts[c]
      });
    }
    ranked.sort(function (a, b) { return b.count - a.count; });

    const out = [];
    const seen = Object.create(null);
    for (let i = 0; i < ranked.length; i++) {
      if (!seen[ranked[i].hex]) {
        seen[ranked[i].hex] = 1;
        out.push(ranked[i].hex);
      }
    }
    return out.slice(0, 6);
  }

  function samplePixelsFromDataUrl(dataUrl) {
    return new Promise(function (resolve) {
      if (!dataUrl) { resolve([]); return; }
      const img = new Image();
      img.onload = function () {
        try {
          const w = 120;
          const h = 72;
          const cv = document.createElement('canvas');
          cv.width = w;
          cv.height = h;
          const ctx = cv.getContext('2d', { willReadFrequently: true });
          ctx.drawImage(img, 0, 0, w, h);
          const data = ctx.getImageData(0, 0, w, h).data;
          const samples = [];
          for (let i = 0; i < data.length; i += 8) { // stride 2 pixels -> ~4,320 samples
            if (data[i + 3] < 200) continue;
            samples.push([data[i], data[i + 1], data[i + 2]]);
          }
          resolve(samples);
        } catch (e) {
          resolve([]);
        }
      };
      img.onerror = function () { resolve([]); };
      img.src = dataUrl;
    });
  }

  function sampleColorsFromDomFallback() {
    const samples = [];
    const nodes = document.querySelectorAll('body, header, main, nav, section, button, a, h1, h2, div');
    const maxNodes = Math.min(nodes.length, 240);
    for (let i = 0; i < maxNodes; i++) {
      let cs;
      try { cs = getComputedStyle(nodes[i]); } catch (e) { continue; }
      const props = [cs.backgroundColor, cs.color, cs.borderTopColor];
      for (let p = 0; p < props.length; p++) {
        const hex = parseCssColorToHex(props[p]);
        if (!hex) continue;
        const v = parseInt(hex.slice(1), 16);
        samples.push([(v >> 16) & 255, (v >> 8) & 255, v & 255]);
      }
    }
    return samples;
  }

  function extractRootCssVariables() {
    const vars = Object.create(null);
    let count = 0;
    const MAX_VARS = 64;

    function recordProp(name, val) {
      if (count >= MAX_VARS) return;
      const k = String(name || '').trim();
      const v = String(val || '').trim();
      if (!k || k.indexOf('--') !== 0 || !v || vars[k]) return;
      // Keep color-like tokens and concise design tokens
      if (v.length > 96) return;
      vars[k] = v;
      count++;
    }

    // 1. Inline styles on :root (<html>)
    if (document.documentElement && document.documentElement.style) {
      const st = document.documentElement.style;
      for (let i = 0; i < st.length; i++) {
        const name = st[i];
        if (name && name.indexOf('--') === 0) {
          recordProp(name, st.getPropertyValue(name));
        }
      }
    }

    // 2. Same-origin stylesheet :root / html rules
    const sheets = document.styleSheets || [];
    for (let s = 0; s < sheets.length && count < MAX_VARS; s++) {
      let rules = null;
      try { rules = sheets[s].cssRules; } catch (e) { continue; }
      if (!rules) continue;
      for (let r = 0; r < rules.length && count < MAX_VARS; r++) {
        const rule = rules[r];
        if (!rule || rule.type !== 1 || !rule.selectorText || !rule.style) continue;
        if (!/(^|,)\s*(:root|html)\s*(,|$)/i.test(rule.selectorText)) continue;
        for (let p = 0; p < rule.style.length && count < MAX_VARS; p++) {
          const propName = rule.style[p];
          if (propName && propName.indexOf('--') === 0) {
            recordProp(propName, rule.style.getPropertyValue(propName));
          }
        }
      }
    }
    return vars;
  }

  T.extractPagePalette = async function () {
    let samples = [];
    try {
      const cap = await T.send({ type: 'captureVisibleRaw' });
      if (cap && cap.ok && cap.dataUrl) {
        samples = await samplePixelsFromDataUrl(cap.dataUrl);
      }
    } catch (e) {}

    if (!samples.length) {
      samples = sampleColorsFromDomFallback();
    }
    const colors = clusterSixColors(samples);
    const cssVariables = extractRootCssVariables();

    // Supplement with color-valued :root CSS variables if fewer than 6 colors were found
    if (colors.length < 6) {
      const keys = Object.keys(cssVariables);
      for (let i = 0; i < keys.length && colors.length < 6; i++) {
        const hex = parseCssColorToHex(cssVariables[keys[i]]);
        if (hex && colors.indexOf(hex) === -1) colors.push(hex);
      }
    }

    return {
      ok: colors.length > 0 || Object.keys(cssVariables).length > 0,
      colors: colors,
      cssVariables: cssVariables,
      title: (document.title || location.hostname || 'Web Palette').slice(0, 100),
      pageUrl: location.href
    };
  };

  T.collectPagePalette = async function (opts) {
    opts = opts || {};
    const tr = T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };
    if (!T.enabled) return { ok: false, off: true, error: tr('errCollectorDisabled', 'Collector is turned off') };
    try {
      const extracted = await T.extractPagePalette();
      if (!extracted.ok) {
        const noColorErr = tr('errPaletteNone', 'No valid colors extracted from this page');
        if (T.toast) T.toast(noColorErr);
        return { ok: false, error: noColorErr };
      }

      const varKeys = Object.keys(extracted.cssVariables);
      const cssLines = [];
      for (let i = 0; i < extracted.colors.length; i++) {
        cssLines.push('  --palette-' + (i + 1) + ': ' + extracted.colors[i] + ';');
      }
      for (let i = 0; i < Math.min(varKeys.length, 32); i++) {
        cssLines.push('  ' + varKeys[i] + ': ' + extracted.cssVariables[varKeys[i]] + ';');
      }
      const bodyText = ':root {\n' + cssLines.join('\n') + '\n}';
      const previewText = extracted.colors.join(' ') + (varKeys.length ? (' · ' + varKeys.length + ' CSS vars') : '');
      const title = tr('paletteTitlePrefix', 'Palette · ') + extracted.title;

      const r = await T.send({
        type: 'collectAsset',
        kind: 'palette',
        payloadKind: 'palette',
        domain: 'creative_ai',
        name: title,
        title: title,
        pageUrl: extracted.pageUrl,
        url: extracted.pageUrl,
        bodyText: bodyText,
        bodyJson: {
          colors: extracted.colors,
          cssVariables: extracted.cssVariables,
          sourceUrl: extracted.pageUrl,
          extractedAt: new Date().toISOString()
        },
        previewText: previewText,
        folderId: opts.folderId !== undefined ? opts.folderId : undefined,
        tags: Array.isArray(opts.tags) ? opts.tags : undefined
      });

      if (r && r.ok) {
        if (T.toast) {
          T.toast(varKeys.length
            ? tr('toastPaletteSavedWithVars', 'Extracted page palette ($1 colors + $2 CSS vars)', [extracted.colors.length, varKeys.length])
            : tr('toastPaletteSaved', 'Extracted page palette ($1 colors)', [extracted.colors.length]));
        }
      } else if (r && r.queued) {
        if (T.toast) T.toast(r.error);
      } else if (r && r.error) {
        if (T.toast) T.toast(tr('toastPaletteSaveFailed', 'Failed to save palette: $1', [r.error]));
      }
      return r || { ok: false, error: tr('errPaletteSubmitFailed', 'Failed to submit palette') };
    } catch (e) {
      const msg = String((e && e.message) || e);
      if (T.toast) T.toast(tr('toastPaletteExtractFailed', 'Palette extraction failed: $1', [msg]));
      return { ok: false, error: msg };
    }
  };
})();
