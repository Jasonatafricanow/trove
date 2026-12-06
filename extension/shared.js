/* Trove 采集 v3 —— 跨上下文共享原语（content_scripts 与 popup.html 共用，零构建原生 ES）
 * 统一维护：
 *   1) 单站拖拽停用列表键名、规范化与内置画布/地图应用自动豁免判定；
 *   2) 逗号分隔标签解析（兼容中英文逗号）；
 *   3) 通用标签自动补全组件（同时支持 Shadow DOM 浮层菜单与 popup.html 静态菜单容器）。
 */
(function (root) {
  'use strict';
  if (root.TroveShared) return;

  const DISABLED_HOSTS_KEY = 'trove.disabledHosts';
  const INTERACTIVE_CANVAS_HOST_RE = /(^|\.)(figma\.com|miro\.com|excalidraw\.com|photopea\.com|canva\.com|tldraw\.com|framer\.com|spline\.design|sketch\.com|whimsical\.com|lucid\.app|diagrams\.net|draw\.io|threejs\.org|playcanvas\.com|babylonjs\.com|shadertoy\.com|desmos\.com|geogebra\.org|openstreetmap\.org|amap\.com|map\.baidu\.com|maps\.apple\.com)$/i;

  function normalizeDisabledHosts(raw) {
    const out = [];
    const seen = Object.create(null);
    if (Array.isArray(raw)) {
      for (let i = 0; i < raw.length; i++) {
        const h = String(raw[i] || '').trim().toLowerCase();
        if (h && !seen[h]) { seen[h] = 1; out.push(h); }
      }
    } else if (raw && typeof raw === 'object') {
      const ks = Object.keys(raw);
      for (let i = 0; i < ks.length; i++) {
        if (raw[ks[i]]) {
          const h = String(ks[i] || '').trim().toLowerCase();
          if (h && !seen[h]) { seen[h] = 1; out.push(h); }
        }
      }
    }
    return out;
  }

  function isInteractiveCanvasHost(host, pathname) {
    const h = String(host || '').toLowerCase();
    if (!h) return false;
    if (INTERACTIVE_CANVAS_HOST_RE.test(h)) return true;
    if (/^maps\.google\.[a-z.]+$/i.test(h)) return true;
    if (/(^|\.)google\.[a-z.]+$/i.test(h) && /^\/maps(\/|$)/i.test(pathname || '')) return true;
    return false;
  }

  function isBuiltInCanvasUrl(rawUrl) {
    try {
      const u = new URL(rawUrl);
      return isInteractiveCanvasHost(u.hostname, u.pathname);
    } catch (e) {
      return false;
    }
  }

  function parseTagStr(str) {
    return String(str || '').split(/[,，]/).map(function (s) { return s.trim(); }).filter(Boolean);
  }

  function currentTagTokenInfo(inputEl) {
    const val = inputEl.value || '';
    const caret = typeof inputEl.selectionStart === 'number' ? inputEl.selectionStart : val.length;
    const left = val.slice(0, caret);
    const right = val.slice(caret);
    const sep = Math.max(left.lastIndexOf(','), left.lastIndexOf('，'));
    const tokenStart = sep + 1;
    const query = left.slice(tokenStart).trim().toLowerCase();
    const usedSet = Object.create(null);
    val.split(/[,，]/).forEach(function (t) {
      const s = t.trim().toLowerCase();
      if (s) usedSet[s] = 1;
    });
    return { val: val, left: left, right: right, tokenStart: tokenStart, query: query, usedSet: usedSet };
  }

  function filterTagMatches(allTags, info, maxScan, maxShow) {
    const prefixHits = [];
    const subHits = [];
    const q = info.query;
    for (let i = 0; i < allTags.length; i++) {
      const t = allTags[i];
      const low = t.name.toLowerCase();
      if (info.usedSet[low] && low !== q) continue;
      if (!q || low.indexOf(q) === 0) prefixHits.push(t);
      else if (low.indexOf(q) > 0) subHits.push(t);
      if (prefixHits.length + subHits.length >= maxScan) break;
    }
    return prefixHits.concat(subHits).slice(0, maxShow);
  }

  function attachTagAutocomplete(inputEl, opts) {
    if (!inputEl || inputEl._troveTagAcInstalled) return null;
    inputEl._troveTagAcInstalled = true;
    opts = opts || {};

    const getTags = opts.getTags;
    const maxScan = opts.maxScan || 24;
    const maxShow = opts.maxShow || 8;
    const staticMenu = opts.menuEl || null;
    const menuClass = opts.menuClass || 'tag-ac';
    const openClass = opts.openClass || 'on';
    const itemClass = opts.itemClass || 'tag-ac-it';

    let menu = staticMenu;
    if (!menu) {
      const host = opts.rootNode || document.body;
      menu = document.createElement('div');
      menu.className = 'trove-tag-ac';
      menu.style.cssText = 'position:fixed;display:none;z-index:2147483647;max-height:176px;overflow:auto;' +
        'background:#1b1d22;border:1px solid #4a505b;border-radius:8px;box-shadow:0 10px 26px rgba(0,0,0,.55);' +
        'padding:4px;font:12px/1.4 -apple-system,BlinkMacSystemFont,"PingFang SC",system-ui,sans-serif;color:#eef0f3';
      host.appendChild(menu);
    }

    let items = [];
    let activeIdx = -1;

    function isOpen() {
      return staticMenu ? menu.classList.contains(openClass) : (menu.style.display !== 'none');
    }

    function hide() {
      if (staticMenu) menu.className = menuClass;
      else menu.style.display = 'none';
      activeIdx = -1;
    }

    function highlight() {
      const children = menu.children;
      for (let i = 0; i < children.length; i++) {
        if (staticMenu) {
          children[i].className = itemClass + (i === activeIdx ? (' ' + openClass) : '');
        } else {
          children[i].style.background = (i === activeIdx) ? 'rgba(240,160,75,.22)' : 'transparent';
        }
      }
    }

    function positionFloating() {
      const r = inputEl.getBoundingClientRect();
      if (!r.width && !r.height) { hide(); return false; }
      menu.style.left = Math.round(r.left) + 'px';
      menu.style.width = Math.max(160, Math.round(r.width)) + 'px';
      const belowSpace = window.innerHeight - r.bottom - 12;
      if (belowSpace >= 120 || belowSpace >= r.top) {
        menu.style.top = Math.round(r.bottom + 4) + 'px';
        menu.style.bottom = 'auto';
      } else {
        menu.style.top = 'auto';
        menu.style.bottom = Math.round(window.innerHeight - r.top + 4) + 'px';
      }
      return true;
    }

    function applyChoice(tagName) {
      const info = currentTagTokenInfo(inputEl);
      const prefix = info.left.slice(0, info.tokenStart);
      const needSpace = prefix.length > 0 && !/\s$/.test(prefix);
      const suffix = info.right.replace(/^\s*[,，]?\s*/, '');
      const nextVal = prefix + (needSpace ? ' ' : '') + tagName + ', ' + suffix;
      inputEl.value = nextVal;
      const newPos = (prefix + (needSpace ? ' ' : '') + tagName + ', ').length;
      try { inputEl.setSelectionRange(newPos, newPos); } catch (e) {}
      if (typeof opts.onSelect === 'function') opts.onSelect(nextVal);
      if (opts.dispatchChange !== false) {
        inputEl.dispatchEvent(new Event('change', { bubbles: true }));
      }
      hide();
    }

    function render(list) {
      items = list;
      activeIdx = list.length ? 0 : -1;
      if (!list.length) { hide(); return; }
      menu.textContent = '';
      for (let i = 0; i < list.length; i++) {
        const t = list[i];
        const row = document.createElement('div');
        if (staticMenu) {
          row.className = itemClass + (i === activeIdx ? (' ' + openClass) : '');
        } else {
          row.style.cssText = 'display:flex;align-items:center;justify-content:space-between;gap:8px;' +
            'padding:5px 8px;border-radius:6px;cursor:pointer;white-space:nowrap;overflow:hidden;text-overflow:ellipsis';
          if (i === activeIdx) row.style.background = 'rgba(240,160,75,.22)';
        }
        const nm = document.createElement('span');
        nm.textContent = t.name;
        const ct = document.createElement('span');
        if (!staticMenu) ct.style.cssText = 'font-size:11px;color:#8e96a2;flex:none';
        ct.textContent = t.count ? String(t.count) : '';
        row.appendChild(nm);
        row.appendChild(ct);
        row.addEventListener('mousedown', function (ev) {
          ev.preventDefault();
          applyChoice(t.name);
        });
        row.addEventListener('mouseenter', function () {
          activeIdx = i;
          highlight();
        });
        menu.appendChild(row);
      }
      if (staticMenu) {
        menu.className = menuClass + ' ' + openClass;
      } else if (positionFloating()) {
        menu.style.display = 'block';
      }
    }

    async function update() {
      const all = typeof getTags === 'function' ? await getTags() : [];
      if (!all || !all.length) { hide(); return; }
      const info = currentTagTokenInfo(inputEl);
      render(filterTagMatches(all, info, maxScan, maxShow));
    }

    inputEl.addEventListener('focus', function () { update(); });
    inputEl.addEventListener('input', function () {
      if (typeof opts.onInput === 'function') opts.onInput(inputEl.value || '');
      update();
    });
    inputEl.addEventListener('blur', function () { setTimeout(hide, 140); });
    inputEl.addEventListener('keydown', function (e) {
      if (!isOpen() || !items.length) return;
      if (e.key === 'ArrowDown') {
        e.preventDefault();
        activeIdx = (activeIdx + 1) % items.length;
        highlight();
      } else if (e.key === 'ArrowUp') {
        e.preventDefault();
        activeIdx = (activeIdx - 1 + items.length) % items.length;
        highlight();
      } else if (e.key === 'Enter' || e.key === 'Tab') {
        if (activeIdx >= 0 && items[activeIdx]) {
          e.preventDefault();
          applyChoice(items[activeIdx].name);
        }
      } else if (e.key === 'Escape') {
        hide();
      }
    });

    return { hide: hide, update: update };
  }

  function t(key, fallback, subs) {
    try {
      if (typeof chrome !== 'undefined' && chrome.i18n && typeof chrome.i18n.getMessage === 'function') {
        const arg = (subs !== undefined && subs !== null)
          ? (Array.isArray(subs) ? subs.map(String) : [String(subs)])
          : undefined;
        const msg = arg !== undefined ? chrome.i18n.getMessage(key, arg) : chrome.i18n.getMessage(key);
        if (msg) return msg;
      }
    } catch (e) {}
    let out = fallback !== undefined ? String(fallback) : String(key || '');
    if (subs !== undefined && subs !== null) {
      const arr = Array.isArray(subs) ? subs : [subs];
      for (let i = 0; i < arr.length; i++) {
        out = out.replace('$' + (i + 1), String(arr[i]));
      }
    }
    return out;
  }

  root.TroveShared = {
    DISABLED_HOSTS_KEY: DISABLED_HOSTS_KEY,
    INTERACTIVE_CANVAS_HOST_RE: INTERACTIVE_CANVAS_HOST_RE,
    normalizeDisabledHosts: normalizeDisabledHosts,
    isInteractiveCanvasHost: isInteractiveCanvasHost,
    isBuiltInCanvasUrl: isBuiltInCanvasUrl,
    parseTagStr: parseTagStr,
    attachTagAutocomplete: attachTagAutocomplete,
    t: t
  };
  root.Trove = root.Trove || {};
  if (!root.Trove.t) root.Trove.t = t;
})(typeof window !== 'undefined' ? window : globalThis);
