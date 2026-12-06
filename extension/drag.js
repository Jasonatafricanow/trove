/* Trove 采集 —— 拖拽入库（D8：不依赖原生 dragstart）
 *
 * 为什么不用原生拖拽：小红书等瀑布流页面的封面常是 background-image 的 div，
 * 或站点自己吃掉 dragstart，或虚拟滚动重建了节点 —— Eagle 就是这么失效的
 * （只能拖单张图片笔记）。这里在 window 的 capture 阶段自己看 pointer 事件，
 * 位移 > 8px 就进入拖拽态，取图源走 util.js 的降级链。
 */
(function () {
  'use strict';
  const T = window.Trove;
  if (!T || T.dragInstalled) return;
  T.dragInstalled = true;

  const THRESHOLD = 8;      // D8：位移超过 8px 进入拖拽态
  const RECENT_MAX = 5;     // 面板里显示几个最近用过的文件夹
  const tr = T.t || function (k, fb) { return fb !== undefined ? String(fb) : String(k || ''); };

  const S = { down: false, x0: 0, y0: 0, el: null, active: false, src: null, at: null };
  const P = {
    host: null, root: null, rows: [], folders: [], recent: [],
    folderId: null, expanded: false, interactive: false, pickSubmit: false, submitting: false,
    tags: '', pending: []
  };
  let ghost = null;
  let lastAt = null;      // 最近一次按下的指针位置：非拖拽入口（右键/选区）也用它定位面板

  // ---------------- 面板（shadow DOM，免得被站点样式污染） ----------------
  const FONT_UI = '-apple-system,BlinkMacSystemFont,"PingFang SC","Microsoft YaHei",system-ui,sans-serif';
  const CSS = [
    '.card{position:fixed;top:12px;right:12px;width:300px;max-height:84vh;box-sizing:border-box;',
    'display:flex;flex-direction:column;gap:10px;padding:12px;border-radius:12px;',
    'font:14px/1.5 ' + FONT_UI + ';color:#eef0f3;background:#22242a;',
    'border:1px solid #3c414b;box-shadow:0 16px 44px rgba(0,0,0,.55)}',
    '.head{display:flex;align-items:center;justify-content:space-between;font:600 15px/1.3 ' + FONT_UI + '}',
    '.t{display:flex;align-items:center;gap:6px;min-width:0}',
    '.ver{flex:none;font:400 10px/1 ' + FONT_UI + ';color:#6f757f;border:1px solid #3b3f48;border-radius:4px;padding:1px 3px}',
    '.dup{display:none;flex:none;font:600 10px/1.2 ' + FONT_UI + ';color:#f6c978;background:rgba(240,160,75,.16);border:1px solid rgba(240,160,75,.4);border-radius:999px;padding:2px 6px}',
    '.dup.on{display:inline-block}',
    '.x{border:0;background:transparent;color:#8d939e;font-size:16px;line-height:1;cursor:pointer;padding:0 2px}',
    '.drop{border:1px dashed #565d69;border-radius:10px;padding:14px 10px;text-align:center;color:#cfd4db}',
    '.drop.on{border-color:#f0a04b;background:rgba(240,160,75,.12);color:#f5c48b}',
    '.sub{display:block;margin-top:4px;font-size:11px;color:#8d939e}',
    '.sub.bad{color:#ff9a8b}',
    '.sub.warn{color:#f6c978}',
    'input{width:100%;box-sizing:border-box;padding:8px 10px;border-radius:9px;border:1px solid #4a505b;',
    'background:#1b1d22;color:#eef0f3;font:13px/1.4 ' + FONT_UI + ';outline:none}',
    '.list{display:flex;flex-direction:column;gap:3px;overflow:auto;max-height:38vh}',
    '.row{padding:8px 10px;border-radius:9px;cursor:pointer;white-space:nowrap;overflow:hidden;border:1px solid transparent;',
    'text-overflow:ellipsis;color:#d6d9de}',
    '.row:hover{background:#2d313a;border-color:#3c414b}',
    '.row.sel{background:rgba(240,160,75,.16);border-color:rgba(240,160,75,.5);color:#f5c48b}',
    '.row.on{background:rgba(240,160,75,.28);border-color:#f0a04b;color:#f5c48b}',
    '.row.more{color:#8d939e}',
    '.status{font-size:12px;color:#9fd8a8;min-height:16px}',
    '.status.bad{color:#ff9a8b}',
    '.go{display:none;padding:10px 0;border:0;border-radius:10px;background:#f0a04b;color:#1b1d22;',
    'font:600 14px/1 ' + FONT_UI + ';cursor:pointer}',
    '.go:disabled{background:#3b3f48;color:#8e96a2;cursor:default}',
    '.go.on{display:block}'
  ].join('');

  function build() {
    if (P.host) return;
    const host = document.createElement('div');
    host.id = 'trove-drag-panel';   // 便于调试与自动化探针定位
    // popover=manual 让面板进入浏览器的 top layer：站点的图片、粘性头部，以及我们
    // 自己的拖拽缩略图（z-index 拉满 2147483647 且在 host 之后插入）都压不住它。
    // Eagle 用 <dialog>.showModal() 达到同样效果，但模态会让页面 inert，会打断我们
    // 基于 pointer 事件的自研拖拽，所以这里用非模态的 popover。
    host.setAttribute('popover', 'manual');
    host.style.cssText = 'position:fixed;top:0;left:0;right:auto;bottom:auto;width:0;height:0;' +
      'margin:0;border:0;padding:0;background:transparent;overflow:visible;display:none';
    const root = host.attachShadow({ mode: 'open' });
    root.innerHTML = '<style>' + CSS + '</style>' +
      '<div class="card" id="card">' +
      '<div class="head"><span class="t"><span id="title">' + tr('dragTitle', 'Save to Trove') + '</span><span class="ver">v4</span><span class="dup" id="dupBadge">' + tr('dragInLibrary', 'In Library') + '</span></span><button class="x" id="close">\u00d7</button></div>' +
      '<div class="drop" id="drop"><span id="droptext">' + tr('dragDropHere', 'Drop here to save') + '</span><span class="sub" id="lib">' + tr('dragDisconnected', 'Disconnected') + '</span></div>' +
      '<input id="tags" autocomplete="off" placeholder="' + tr('dragTagsPlaceholder', 'Tags (comma-separated, auto-complete)') + '">' +
      '<div class="list" id="list"></div>' +
      '<button class="go" id="go">' + tr('dragAdd', 'Save') + '</button>' +
      '<div class="status" id="status"></div>' +
      '</div>';
    document.documentElement.appendChild(host);
    P.host = host;
    P.root = root;
    root.getElementById('list').addEventListener('scroll', invalidateHitRects, { passive: true });
    root.getElementById('close').addEventListener('click', function () { hide(); });
    root.getElementById('go').addEventListener('click', function () { submit(P.folderId); });
    const tagsInput = root.getElementById('tags');
    tagsInput.addEventListener('change', function () {
      T.storageSet({ tags: tagsInput.value });
    });
    if (T.attachTagAutocomplete) T.attachTagAutocomplete(tagsInput, root);
  }

  function show() {
    build();
    invalidateHitRects();
    P.host.style.display = 'block';
    try { if (!P.host.matches(':popover-open')) P.host.showPopover(); } catch (e) {}
  }
  function hide() {
    invalidateHitRects();
    if (!P.host) return;
    try { if (P.host.matches(':popover-open')) P.host.hidePopover(); } catch (e) {}
    P.host.style.display = 'none';
    P.rows = [];
    P.expanded = false;
    P.interactive = false;
    P.pickSubmit = false;
    P.submitting = false;
    P.pending = [];
  }
  function setStatus(text, bad) {
    if (!P.root) return;
    const el = P.root.getElementById('status');
    el.textContent = text || '';
    el.className = bad ? 'status bad' : 'status';
  }

  // ---------------- 文件夹列表 ----------------
  function paintSelectedFolder() {
    if (!P.root) return;
    const cur = P.folderId || null;
    for (let i = 0; i < P.rows.length; i++) {
      const rw = P.rows[i];
      rw.el.classList.toggle('sel', rw.fid !== '__more' && (rw.fid || null) === cur);
    }
  }
  function addRow(fid, label, cls) {
    const el = document.createElement('div');
    el.className = 'row' + (cls ? ' ' + cls : '');
    el.textContent = label;
    P.root.getElementById('list').appendChild(el);
    P.rows.push({ fid: fid, el: el });
    if (fid === '__more') {
      el.addEventListener('click', function () {
        P.expanded = true;
        P.interactive = true;
        renderPending();
        renderFolders();
      });
    } else {
      el.addEventListener('click', function () {
        P.folderId = fid || null;
        paintSelectedFolder();
        T.storageSet({ folderId: P.folderId });
        if (P.pickSubmit && P.pending.length === 1 && !S.active) {
          P.pickSubmit = false;
          submit(P.folderId);
        }
      });
    }
  }
  function indent(d) {
    d = Math.min(d || 0, 4);
    return d > 0 ? new Array(d + 1).join('\u3000') : '';
  }
  function renderFolders() {
    if (!P.root) return;
    invalidateHitRects();
    const list = P.root.getElementById('list');
    list.textContent = '';
    P.rows = [];
    const flat = P.folders || [];
    const byId = {};
    for (let i = 0; i < flat.length; i++) byId[flat[i].id] = flat[i];
    const picked = {};
    addRow(null, tr('folderUncategorized', 'Uncategorized (Root)'));
    let used = 0;
    if (P.folderId && byId[P.folderId]) {
      picked[P.folderId] = true;
      used++;
      addRow(P.folderId, byId[P.folderId].name);
    }
    for (let i = 0; i < P.recent.length && used < RECENT_MAX; i++) {
      const id = P.recent[i];
      if (!id || !byId[id] || picked[id]) continue;
      picked[id] = true;
      used++;
      addRow(id, byId[id].name);
    }
    if (P.expanded) {
      for (let i = 0; i < flat.length; i++) {
        if (picked[flat[i].id]) continue;
        addRow(flat[i].id, indent(flat[i].depth) + flat[i].name);
      }
    } else if (flat.length > used) {
      addRow('__more', tr('dragAllFolders', 'All Folders\u2026'), 'more');
    }
    paintSelectedFolder();
  }

  // ---------------- 命中判定（缓存行矩形，避免每次 pointermove 全量 getBoundingClientRect） ----------------
  let hitRects = null;
  function invalidateHitRects() { hitRects = null; }
  function inside(r, x, y) { return x >= r.left && x <= r.right && y >= r.top && y <= r.bottom; }
  function hitTest(x, y) {
    if (!P.root) return null;
    if (!hitRects) {
      const rows = P.rows.map(function (rw) { return { row: rw, rect: rw.el.getBoundingClientRect() }; });
      const card = P.root.getElementById('card');
      hitRects = { rows: rows, card: card ? card.getBoundingClientRect() : null };
    }
    for (let i = 0; i < hitRects.rows.length; i++) {
      if (inside(hitRects.rows[i].rect, x, y)) return hitRects.rows[i].row;
    }
    if (hitRects.card && inside(hitRects.card, x, y)) return { fid: P.folderId, el: null };
    return null;
  }
  function highlight(row) {
    if (!P.root) return;
    for (let i = 0; i < P.rows.length; i++) P.rows[i].el.classList.toggle('on', !!row && P.rows[i] === row);
    P.root.getElementById('drop').classList.toggle('on', !!row && row.fid !== '__more');
  }

  // ---------------- 面板落点：贴着指针 ----------------
  // 用户反馈（m00001）：面板固定在视口右上角时，离光标太远，用起来难受；
  // Eagle 是把浮层摆在光标旁边。这里照做，但只在面板第一次出现时定位一次，
  // 之后不再跟着指针跑 —— 否则用户伸手去点文件夹时面板会一直溜走（Eagle 也一样）。
  // 默认放在光标上方：右下角是拖拽缩略图（+14,+14），这样两者互不遮挡。
  function placeAt(x, y) {
    if (!P.root || typeof x !== 'number' || typeof y !== 'number') return;
    const card = P.root.getElementById('card');
    const r = card.getBoundingClientRect();
    const w = r.width || 272;
    const h = r.height || 260;
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const M = 8;
    let left = x - w / 2;        // 横向以光标居中
    let top = y - h - 16;        // 竖向贴在光标上方，留 16px 空隙
    if (top < M) {               // 上方放不下 → 让开右下角的缩略图，摆在光标右侧同一行
      top = y - 24;
      left = x + 172;
      if (left + w > vw - M) {   // 右侧也放不下 → 退回光标正下方
        left = x - w / 2;
        top = y + 24;
      }
    }
    left = Math.max(M, Math.min(left, vw - w - M));
    top = Math.max(M, Math.min(top, vh - h - M));
    card.style.left = Math.round(left) + 'px';
    card.style.top = Math.round(top) + 'px';
    card.style.right = 'auto';
  }
  function placeCorner() {       // 没有指针位置可用（例如页面脚本直接调用）时退回右上角
    if (!P.root) return;
    const card = P.root.getElementById('card');
    card.style.left = 'auto';
    card.style.top = '12px';
    card.style.right = '12px';
  }

  // ---------------- 拖拽缩略图 / 提示 ----------------
  function makeGhost(src, el) {
    destroyGhost();
    // 跟手的关键：用 transform 位移（GPU 合成，不触发 layout），并在 pointerrawupdate 里更新
    const base = 'position:fixed;left:0;top:0;pointer-events:none;z-index:2147483647;will-change:transform;' +
      'border-radius:8px;box-shadow:0 10px 28px rgba(0,0,0,.5);opacity:.92;border:1px solid rgba(255,255,255,.35)';
    const img = el && (el.tagName === 'IMG' ? el : (el.closest ? el.closest('img') : null));
    if (img && img.naturalWidth) {
      try {   // Retina 2x 缩放渲染拖拽缩略图
        const w = 140;
        const h = Math.max(1, Math.round(img.naturalHeight * w / img.naturalWidth));
        const dpr = Math.min(2, window.devicePixelRatio || 1);
        const cv = document.createElement('canvas');
        cv.width = Math.round(w * dpr);
        cv.height = Math.round(h * dpr);
        const cx = cv.getContext('2d');
        cx.scale(dpr, dpr);
        cx.drawImage(img, 0, 0, w, h);
        cv.style.cssText = base + ';width:' + w + 'px;height:' + h + 'px';
        ghost = cv;
      } catch (e) { ghost = null; }
    } else if (src && src.type === 'video-frame' && src.el && src.el.videoWidth > 0 && src.el.videoHeight > 0) {
      try {
        const w = 140;
        const h = Math.max(1, Math.round(src.el.videoHeight * w / src.el.videoWidth));
        const cv = document.createElement('canvas');
        cv.width = w; cv.height = h;
        cv.getContext('2d').drawImage(src.el, 0, 0, w, h);
        cv.style.cssText = base + ';width:' + w + 'px;height:' + h + 'px';
        ghost = cv;
      } catch (e) { ghost = null; }
    } else if (src && src.type === 'canvas' && src.el && src.el.width) {
      try {
        const w = 140;
        const h = Math.max(1, Math.round(src.el.height * w / src.el.width));
        const cv = document.createElement('canvas');
        cv.width = w; cv.height = h;
        cv.getContext('2d').drawImage(src.el, 0, 0, w, h);
        cv.style.cssText = base + ';width:' + w + 'px;height:' + h + 'px';
        ghost = cv;
      } catch (e) { ghost = null; }
    }
    if (!ghost && src && /^(https?|data|blob):/i.test(src.thumb || src.url || '')) {
      const im = document.createElement('img');
      im.src = src.thumb || src.url;
      im.style.cssText = base + ';width:110px;height:auto;max-height:140px;object-fit:cover';
      ghost = im;
    }
    if (ghost) document.documentElement.appendChild(ghost);
  }
  function moveGhost(x, y) {
    if (!ghost) return;
    // 和 Eagle 的 setDragImage(o,0,0) 一致：预览图左上角就在指针上
    ghost.style.transform = 'translate3d(' + x + 'px,' + y + 'px,0)';
  }
  function destroyGhost() {
    if (ghost && ghost.parentNode) ghost.parentNode.removeChild(ghost);
    ghost = null;
  }
  function dismissToasts() {
    const nodes = document.querySelectorAll('[data-trove-toast]');
    for (let i = 0; i < nodes.length; i++) {
      if (nodes[i].parentNode) nodes[i].parentNode.removeChild(nodes[i]);
    }
  }
  function toast(msg) {
    const d = document.createElement('div');
    d.setAttribute('data-trove-toast', '1');
    d.setAttribute('data-trove-ui', '1');
    d.textContent = msg;
    d.style.cssText = 'position:fixed;left:50%;bottom:28px;transform:translateX(-50%);z-index:2147483647;' +
      'padding:8px 14px;border-radius:8px;background:#24262c;color:#e9e9ec;border:1px solid #3b3f48;' +
      'font:13px/1.4 ' + FONT_UI + ';box-shadow:0 8px 24px rgba(0,0,0,.45)';
    document.documentElement.appendChild(d);
    setTimeout(function () { if (d.parentNode) d.parentNode.removeChild(d); }, 2000);
  }

  // ---------------- 面板数据 ----------------
  async function loadState() {
    const st = await T.storageGet({ tags: '', folderId: null, recentFolders: [] });
    P.tags = st.tags || '';
    P.folderId = st.folderId || null;
    P.recent = st.recentFolders || [];
  }
  async function refreshBackend() {
    if (!P.root) return;
    const libEl = P.root.getElementById('lib');
    libEl.textContent = tr('dragConnecting', 'Connecting\u2026');
    libEl.className = 'sub';
    const pr = await T.send({ type: 'probe' });
    if (!pr || !pr.alive) {
      if (pr && pr.authRequired) {
        libEl.textContent = tr('dragAuthRequired', 'Pairing token required — enter Token in popup');
        libEl.className = 'sub bad';
      } else {
        libEl.textContent = tr('dragOfflineHint', 'Trove not running — drop to queue offline');
        libEl.className = 'sub warn';
      }
      P.folders = [];
      return;
    }
    const lib = pr.library || {};
    libEl.textContent = tr('dragLibStatus', 'Library: $1 ($2 items)', [lib.name || '?', lib.aliveCount || 0]);
    const fr = await T.send({ type: 'folders' });
    P.folders = (fr && fr.flat) || [];
  }
  async function checkPendingDuplicates(items) {
    if (!P.root) return;
    const badge = P.root.getElementById('dupBadge');
    if (!badge) return;
    badge.className = 'dup';
    const urls = (items || []).filter(function (s) { return s && /^https?:/i.test(s.url || ''); })
      .map(function (s) { return s.url; });
    if (!urls.length) return;
    const r = await T.send({ type: 'checkUrls', urls: urls });
    if (!P.root || !r || !r.ok || !r.existing) return;
    let hits = 0;
    for (let i = 0; i < urls.length; i++) if (r.existing[urls[i]]) hits++;
    if (hits > 0) {
      badge.textContent = urls.length > 1
        ? tr('dragDupPartial', 'In Library $1/$2', [hits, urls.length])
        : tr('dragInLibrary', 'In Library');
      badge.className = 'dup on';
    }
  }
  // items 传数组 = 已经定好要加什么（选区批量 / 右键）；不传 = 等拖拽松手
  // at 传 {x,y} = 面板贴着这个点出现（默认用拖拽起点，其次用最近一次按下的位置）
  async function openPanel(items, at, opts) {
    opts = opts || {};
    show();
    setStatus('');
    P.interactive = !!opts.interactive;
    P.pickSubmit = !!opts.pickSubmit;
    P.pending = items || [];
    renderPending();
    await loadState();
    P.root.getElementById('tags').value = P.tags;
    await refreshBackend();
    renderFolders();
    const p = at || S.at || lastAt;
    if (p) placeAt(p.x, p.y); else placeCorner();
    checkPendingDuplicates(P.pending).catch(function () {});
  }
  function renderPending() {
    if (!P.root) return;
    const n = P.pending.length;
    const showGo = n > 1 || (n >= 1 && (P.interactive || P.expanded));
    const baseTitle = tr('dragTitle', 'Save to Trove');
    P.root.getElementById('title').textContent = n > 1
      ? tr('dragTitleCount', '$1 · $2', [baseTitle, n])
      : baseTitle;
    const goBtn = P.root.getElementById('go');
    goBtn.className = showGo ? 'go on' : 'go';
    goBtn.disabled = !!P.submitting;
    if (n > 1) {
      P.root.getElementById('droptext').textContent = tr('dragPickFolder', 'Select a folder and click Save');
    } else if (showGo) {
      P.root.getElementById('droptext').textContent = tr('dragPickSingle', 'Click a folder below to save, or click Save');
    } else {
      P.root.getElementById('droptext').textContent = tr('dragDropHere', 'Drop here to save');
    }
  }

  // ---------------- 提交 ----------------
  function bumpRecent(recent, fid) {
    const out = [fid].concat(recent || []);
    const seen = {};
    const uniq = [];
    for (let i = 0; i < out.length; i++) {
      const v = out[i];
      if (!v || seen[v]) continue;
      seen[v] = 1;
      uniq.push(v);
    }
    return uniq.slice(0, RECENT_MAX);
  }
  async function submit(fid) {
    if (P.submitting) return;
    const items = P.pending || [];
    if (!items.length) { setStatus(tr('dragNoItems', 'No images to save'), true); return; }
    P.submitting = true;
    P.folderId = fid || null;
    paintSelectedFolder();
    const goBtn = P.root && P.root.getElementById('go');
    if (goBtn) goBtn.disabled = true;
    try {
      const tagText = P.root.getElementById('tags').value;
      setStatus(tr('dragSubmitting', 'Saving $1 item(s)\u2026', [items.length]));
      const r = await T.submitSmartCollect(items, fid || null, T.parseTagStr(tagText));
      if (r.queued && !r.imported) {
        setStatus(r.error || tr('dragQueuedStatus', 'Trove not running — queued offline, will import on reconnect'), false);
        toast(r.error || tr('dragQueuedToast', 'Added to offline retry queue'));
        P.recent = bumpRecent(P.recent, fid);
        await T.storageSet({ tags: tagText, folderId: fid || null, recentFolders: P.recent });
        setTimeout(hide, 1600);
        return;
      }
      if (!r.ok && !r.imported) {
        setStatus(tr('dragFailed', 'Failed: $1', [r.error || tr('errSubmitFailed', 'Submission failed')]), true);
        return;
      }
      const n = r.imported || 0;
      const sk = (r.skipped || []).length;
      const reason = sk ? ((r.skipped[0] && r.skipped[0].reason) || '') : '';
      setStatus(n
        ? (sk ? tr('statusImportedWithSkipped', 'Saved $1 item(s), skipped $2', [n, sk]) : tr('statusImported', 'Saved $1 item(s)', [n]))
        : (reason ? tr('statusNotImportedReason', 'Nothing imported ($1)', [reason]) : tr('statusNotImported', 'Nothing imported')), !n);
      const note = T.collectNote(r);      // 原图没拿到时如实说一声（A4-03）
      if (note) toast(note);
      P.recent = bumpRecent(P.recent, fid);
      await T.storageSet({
        tags: tagText,
        folderId: fid || null,
        recentFolders: P.recent
      });
      if (n) setTimeout(hide, 1200);
    } finally {
      P.submitting = false;
      if (goBtn) goBtn.disabled = false;
    }
  }

  // 右键菜单入口（content.js 调用）
  T.collectElement = async function (el, srcUrl) {
    if (!T.enabled) return;
    let src = T.resolveSource(el || document.body);
    if (!src && srcUrl) {
      const inline = T.isInlineMediaUri && T.isInlineMediaUri(srcUrl);
      src = { url: srcUrl, title: (el && el.alt) || document.title || 'image', type: 'image', needUpload: !!inline, el: el };
    }
    if (!src) { toast(tr('toastNoImageHere', 'No collectable image here')); return; }
    await openPanel([src]);
    submit(P.folderId);
  };

  // 选区批量入口（select.js 调用）：面板等用户选文件夹后点「加入」
  T.collectMany = async function (items, at) {
    if (!T.enabled) return;
    if (!items || !items.length) { toast(tr('toastSelectNone', 'No collectable images in selection')); return; }
    await openPanel(items, at, { interactive: true });
  };
  T.toast = toast;
  T.dismissToasts = dismissToasts;

  // ---------------- 指针拖拽（capture 阶段，压过站点自己的处理） ----------------
  const SHARED = window.TroveShared;
  const DISABLED_HOSTS_KEY = SHARED.DISABLED_HOSTS_KEY;
  let disabledHostSet = Object.create(null);

  function updateDisabledHosts(raw) {
    const list = SHARED.normalizeDisabledHosts(raw);
    const next = Object.create(null);
    for (let i = 0; i < list.length; i++) next[list[i]] = 1;
    disabledHostSet = next;
    if (isHostDragDisabled()) cancel();
  }

  function isHostDragDisabled() {
    const host = (location.hostname || '').toLowerCase();
    return !!host && !!disabledHostSet[host];
  }

  function isInteractiveCanvasHost() {
    return SHARED.isInteractiveCanvasHost(location.hostname, location.pathname);
  }

  T.storageGet({ [DISABLED_HOSTS_KEY]: [] }).then(function (r) {
    updateDisabledHosts(r && r[DISABLED_HOSTS_KEY]);
  });
  try {
    chrome.storage.onChanged.addListener(function (ch, area) {
      if (area === 'local' && ch && ch[DISABLED_HOSTS_KEY]) {
        updateDisabledHosts(ch[DISABLED_HOSTS_KEY].newValue);
      }
    });
  } catch (e) {}

  function skipTarget(el, e) {
    if (!el || el.nodeType !== 1) return true;
    if (isHostDragDisabled() || isInteractiveCanvasHost()) return true;
    const tag = el.tagName;
    if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || tag === 'OPTION' || tag === 'CANVAS') return true;
    if (el.isContentEditable) return true;
    if (el.closest && el.closest('canvas')) return true;
    if (e && typeof e.composedPath === 'function') {
      const path = e.composedPath();
      for (let i = 0; i < path.length; i++) {
        const node = path[i];
        if (node && node.tagName === 'CANVAS') return true;
      }
    }
    return false;
  }
  function onDown(e) {
    if (!T.enabled) return;                 // 工具条图标里关掉了采集
    if (e.button !== 0 || S.active) return;
    if (P.host && e.composedPath && e.composedPath().indexOf(P.host) >= 0) return;
    if (skipTarget(e.target, e)) return;
    S.down = true;
    S.x0 = e.clientX;
    S.y0 = e.clientY;
    S.el = e.target;
    S.src = null;
    S.at = null;
    lastAt = { x: e.clientX, y: e.clientY };
  }
  function onMove(e) {
    if (!S.down) return;
    if (!S.active) {
      if (Math.abs(e.clientX - S.x0) + Math.abs(e.clientY - S.y0) < THRESHOLD) return;
      const src = T.resolveSource(S.el);
      if (!src || src.type === 'canvas') { S.down = false; return; }   // 抓不到图源或命中画布就别打扰用户
      S.src = src;
      S.active = true;
      S.at = { x: e.clientX, y: e.clientY };
      openPanel([src]);
      makeGhost(src, S.el);
    }
    moveGhost(e.clientX, e.clientY);
    highlight(hitTest(e.clientX, e.clientY));
    if (e.cancelable) e.preventDefault();     // 拖拽期间别选中文字
  }
  function onUp(e) {
    if (!S.active) { S.down = false; return; }
    const hit = hitTest(e.clientX, e.clientY);
    S.active = false;
    S.down = false;
    S.src = null;
    destroyGhost();
    if (!hit) { hide(); return; }             // 松手在面板外 = 取消
    if (hit.fid === '__more') {
      P.expanded = true;
      P.interactive = true;
      P.pickSubmit = P.pending.length === 1;
      renderPending();
      renderFolders();
      highlight(null);
      return;
    }
    highlight(null);
    submit(hit.fid);
  }
  function cancel() {
    S.down = false;
    S.active = false;
    S.src = null;
    destroyGhost();
    hide();
  }

  // 用户在 popup 里关掉采集：立刻撤销正在进行的拖拽与面板
  if (T.onDisabled) T.onDisabled(function () { cancel(); });

  // Chrome 的 pointerrawupdate 频率远高于 pointermove：缩略图靠它才跟得住手
  if ('onpointerrawupdate' in window) {
    window.addEventListener('pointerrawupdate', function (e) {
      if (S.down && S.active) moveGhost(e.clientX, e.clientY);
    }, true);
  }

  window.addEventListener('pointerdown', onDown, true);
  window.addEventListener('pointermove', onMove, true);
  window.addEventListener('pointerup', onUp, true);
  window.addEventListener('pointercancel', cancel, true);
  window.addEventListener('keydown', function (e) {
    if (e.key === 'Escape' && (S.active || (P.host && P.host.style.display !== 'none'))) cancel();
  }, true);
})();
