/* grid.js — 网格与布局引擎：卡片构建与刷新、悬浮预览、虚拟滚动窗口、四种布局摆位、分组标题带。

   同一份引擎挂两处墙（2026-10-07 用户要求）：库视图 LIBW，与人物页详情里的照片墙 PPW。
   库视图那一份把 items / order / place / cards / sel / zoom … 全部代理回 state（同一个对象、
   同一处副作用，拆分前后行为逐字节相同）；人物页那一份自带数据，只共享显示配置
   （cardInfo / zoom / gaps / hoverPrev）—— 所以人物页的照片墙就是主图库那一套，不是第二套实现。
   两个实例的差别只有三样「库页面专属的挂件」—— 列表列头 / 图集 ATLAS / 底部哨兵 ——
   外加卡片上的悬浮按钮与可拖拽两项（人物页没有查看器与检查器，也没有接拖放）。
   卡片模板、四种摆位、虚拟滚动、悬停预览完全共用。人物页的点击语义（单击选中 / 双击回全库）
   由 people-page.js 自己的监听器决定，引擎不掺和。 */

/* ---- 墙实例 ----------------------------------------------------------------
   W 是引擎唯一的上下文：数据（items / order / place / cards）、选中集（sel / focus / anchor）、
   显示配置（layout / cardInfo / zoom / gaps / thumbW）、宿主元素（hostSel / scSel）。
   opts 里是两处墙的差异开关：
     listChrome 列表列头与列开关（#listHead / #grid 的 data-lc）—— 库页面专属
     atlas      图集 ATLAS 的贴图与作废 —— 库页面专属
     sentinel   底部「加载中… / 已到底部」哨兵 —— 库页面专属
     hoverBtns  卡片右上角那组悬浮按钮（预览 / 详情）—— 人物页没有查看器与检查器，不要
     draggable  卡片可拖到侧栏文件夹 —— 人物页没有接拖放，不要 */
function wallMake(hostSel, scSel, o){
  const W = {
    hostSel: hostSel, scSel: scSel,
    items: new Map(), order: [], place: [], cards: new Map(),
    bands: [], bandEls: new Map(), group: null, groupMeta: new Map(),
    sel: new Set(), focus: null, anchor: null,
    layout: 'masonry', cardInfo: {name:true, nameLines:2, items:[], badges:false},
    zoom: ZOOM_DEFAULT, gaps: {gapX:0, gapY:0}, thumbW: 320, cols: 1,
    done: false, hoverPrev: true, viewerId: null,
    _layoutVer: 0, _buckets: null, _bucketsPlace: null, _placeMap: null,
    _keep: new Set(), _rovingEl: null, _pinEl: null, _pinKey: null,
    _lastScrollTop: 0, _lastScrollT: 0, _lastDir: 1, _fastScroll: false, _fetchTimer: 0,
    _renderedSt: -1, _renderedLv: -1, _renderedH: 0, _shrunkOv: false,
    _suppressScrubUntil: 0, _lastGridW: 0, _prefetchTimer: 0, _zoomUntil: 0,
    _scrubStreak: 0, _scrubActive: false, _scrubGeo: null, _scrubStats: null,
    _thumbDragging: false, _revealTimer: 0, _revealRaf: 0, _revealCheck: null,
    _hiStreamTimer: 0, _scrubSpeed: 0,
    _scrubLastVis: null, _scrubLastSt: 0, _scrubRepaintPending: false,
    opts: Object.assign({listChrome:false, atlas:false, sentinel:false, hoverBtns:true, draggable:true},
                        (o && o.opts) || {}),
  };
  for(const k of ((o && o.share) || [])) Object.defineProperty(W, k, {
    get: function(){ return state[k]; }, set: function(v){ state[k] = v; },
    configurable: true, enumerable: true,
  });
  return W;
}
function wallHost(W){ return W.hostSel ? $(W.hostSel) : null; }
function wallSc(W){ return W.scSel ? $(W.scSel) : null; }
/* 库视图的墙：字段全部代理回 state —— 拆分前引擎直接读 state，这里必须等价。 */
const LIBW = wallMake('#grid', '#scroll', {
  share: ['layout','sel','focus','cardInfo','items','order','place','cards','bands','bandEls',
          'group','groupMeta','zoom','gaps','thumbW','cols','done','hoverPrev','viewerId'],
  opts: {listChrome:true, atlas:true, sentinel:true},
});

/* ---- 墙登记表：显示配置一处改，所有活着的墙一起变 ----------------------------
   两面墙共用 state 上的显示配置（layout / zoom / gaps / cardInfo / hoverPrev），但各算各的
   摆位。theme.js 的 setLayout / setZoom / setGap / setCardInfo 只调 reflow / rebuildAll，
   而文件尾那两个包装只认 LIBW —— 人物页的墙就会留在旧密度上（用户 m01210 抱怨的「人物页
   没有缩放、没有布局切换」正是这个）。这里登记所有墙，让这几个入口落到每一面可见的墙上。
   隐藏的墙（clientWidth === 0）跳过：它反正要等下次显示时由 people-page.js 的
   ppvWallLoad 整片重建。 */
const WALLS = [LIBW];
function wallRegister(W){ if(WALLS.indexOf(W) < 0) WALLS.push(W); return W; }
function wallAlive(W){ const sc = wallSc(W); return !!(sc && sc.clientWidth > 0); }
function wallEachOther(fn){
  for(let i=1;i<WALLS.length;i++){ const W = WALLS[i]; if(wallAlive(W)) fn(W); }
}

/* 单击的选取语义（人物页的墙用它）：Ctrl/Cmd 切换、Shift 连选、否则单选。
   库视图仍走 nav.js 的 selectOnly / toggleSel / selectRange —— 那三个还要顺带刷检查器与选择
   浮动条，而浮动条的 shift 语义是「往选择集里加」而不是「重选一段」，不能混。
   这里只动 W.sel / W.focus / W.anchor 与已渲染卡片的选中态，不碰页面。 */
/* 惰性 O(1) 位序查找：缓存于 W._orderPos，order 数组引用或长度变化时自动重建 */
function wallOrderPos(W){
  const ord = W && W.order;
  if(!ord || !ord.length) return null;
  if(W._orderPos && W._orderPosSrc === ord && W._orderPosLen === ord.length) return W._orderPos;
  const map = new Map();
  for(let i = 0; i < ord.length; i++) map.set(ord[i], i);
  W._orderPos = map; W._orderPosSrc = ord; W._orderPosLen = ord.length;
  return map;
}
function orderIndexOf(id){
  if(!id || typeof LIBW === 'undefined') return -1;
  const map = wallOrderPos(LIBW);
  const idx = map ? map.get(id) : undefined;
  return idx === undefined ? -1 : idx;
}
function wallPick(W, id, e){
  if(!id) return;
  if(e && (e.ctrlKey || e.metaKey)){
    if(W.sel.has(id)) W.sel.delete(id); else W.sel.add(id);
    W.focus = id; W.anchor = id;
  }else if(e && e.shiftKey && W.anchor){
    const map = wallOrderPos(W);
    const a = map ? map.get(W.anchor) : -1, b = map ? map.get(id) : -1;
    if(a === undefined || b === undefined || a < 0 || b < 0){ W.sel.clear(); W.sel.add(id); }
    else{
      const lo = Math.min(a, b), hi = Math.max(a, b);
      W.sel.clear();
      for(let i=lo;i<=hi;i++) W.sel.add(W.order[i]);
    }
    W.focus = id;
  }else{
    W.sel.clear(); W.sel.add(id); W.focus = id; W.anchor = id;
  }
  for(const cid of [...W.cards.keys()]) wallRefreshCard(W, cid);
}

/* ==========================================================================
   卡片
   ========================================================================== */
function wallThumbHeight(W, it, w){
  if(W.layout === 'grid') return w;                       // 网格：正方裁切
  if(isText(it)) return clamp(w*0.92, 110, 420);               // 文本条目：固定文字面板高度
  if(!it.hasThumb && !isImgExt(extOf(it))) return clamp(w*0.66, 96, 300);
  return w / aspectOf(it);
}
function aspectOf(it){
  if(it._ar !== undefined) return it._ar;
  const w = +it.width || 0, h = +it.height || 0;
  return (it._ar = (!w || !h) ? (isText(it) ? 0.9 : 1) : clamp(w/h, 0.3, 3.4));
}
function phColor(it){
  if(it._phCol !== undefined) return it._phCol;
  const rgb = Array.isArray(it.palette) && it.palette.length >= 3 ? it.palette : null;
  return (it._phCol = rgb ? `rgba(${rgb[0]},${rgb[1]},${rgb[2]},.32)` : '');
}
function phBg(it){
  if(it._phBg !== undefined) return it._phBg;
  const rgb = Array.isArray(it.palette) && it.palette.length >= 3 ? it.palette : null;
  if(!rgb) return (it._phBg = 'linear-gradient(155deg,var(--ph-a),var(--ph-b))');
  return (it._phBg = `linear-gradient(155deg,rgba(${rgb[0]},${rgb[1]},${rgb[2]},.62),rgba(${rgb[0]},${rgb[1]},${rgb[2]},.26)),var(--ph-tint)`);
}
/* ---- 惰性子模板 + 缩略图池 + 卡片 DOM 原地复用池 ------------------------------
   1) 惰性子模板（PH_TPL / HOVER_TPL / BL_TPL）：全会话只解析一次 SVG。
      99% 的缩略图卡片不需要常驻隐藏的 .ph（6 节点含 SVG）、.hover（9 节点含 2 枚 SVG）与未选中
      状态下的 .bl；图片墙模式下每张卡仅 2~3 个轻量 DOM 节点、0 枚 SVG，彻底消除 Blink 样式重算瓶颈。
   2) IMG_POOL：只缓存已解码 <img>（0ms 瞬显）；未完成的离屏请求立即中止释放连接；
      极速甩滚时未命中缓存的卡片先记 el._deferIt，不建 <img> DOM，停稳 45ms 后按视口优先拉取。
   3) 原地槽位复用：滚动时把本帧滚出视口的卡片节点就地重绑定给新滚入的条目（不 remove 也不 appendChild），
      保留 Blink ComputedStyle 缓存，稳态滚动实现零 DOM 树变更。 */
let _PH_TPL = null, _HOVER_TPL = null, _BL_TPL = null;
function ensureCardPh(r, it){
  if(!r) return null;
  if(!r.ph){
    if(!_PH_TPL){
      _PH_TPL = document.createElement('div');
      _PH_TPL.className = 'ph';
      _PH_TPL.innerHTML = `${ICON.file}<span class="phext"></span><span class="phname"></span>`;
    }
    const ph = _PH_TPL.cloneNode(true);
    r.ph = ph;
    r.phext = ph.children[1] || null;
    r.phname = ph.children[2] || null;
    r.th.insertBefore(ph, r.bExt || r.bl || null);
  }
  if(it && !r.phPop){
    r.phPop = true;
    if(r.phext) r.phext.textContent = extOf(it) || '?';
    if(r.phname) r.phname.textContent = it.name || it.id || '';
  }
  return r.ph;
}
function ensureCardHover(W, el){
  const r = el && el._r;
  if(!r || r.hover || !W || !W.opts.hoverBtns) return;
  if(!_HOVER_TPL){
    _HOVER_TPL = document.createElement('div');
    _HOVER_TPL.className = 'hover';
    _HOVER_TPL.innerHTML = `<button class="hbtn" tabindex="-1" data-act="preview" title="预览 (Space)" aria-label="预览 (Space)">${ICON.eye}</button><button class="hbtn" tabindex="-1" data-act="details" title="详情" aria-label="详情">${ICON.info}</button>`;
  }
  const hv = _HOVER_TPL.cloneNode(true);
  r.hover = hv;
  r.hbtns = Array.from(hv.children);
  const tv = el._roving ? 0 : -1;
  for(let i = 0; i < r.hbtns.length; i++) r.hbtns[i].tabIndex = tv;
  if(r.isList && r.rowend) r.rowend.appendChild(hv);
  else el.insertBefore(hv, r.meta || null);
}
function ensureCardSelmark(r){
  if(!r || r.isList) return null;
  if(!r.selmark){
    if(!_BL_TPL){
      _BL_TPL = document.createElement('div');
      _BL_TPL.className = 'bl';
      _BL_TPL.innerHTML = '<span class="selmark">✓</span>';
    }
    const bl = _BL_TPL.cloneNode(true);
    r.bl = bl;
    r.selmark = bl.firstElementChild;
    r.th.appendChild(bl);
  }
  return r.selmark;
}

const IMG_POOL = new Map();
const IMG_POOL_MAX = 2400;
function trimImgPool(){
  while(IMG_POOL.size > IMG_POOL_MAX) IMG_POOL.delete(IMG_POOL.keys().next().value);
}
let _PREFETCH_INFLIGHT = 0;
let _URGENT_INFLIGHT = 0;
const _PREFETCH_MAX_INFLIGHT = 6;
const _PREFETCH_PENDING = new Map();
function _releasePreSlot(im, repump){
  if(im && im._pre){
    im._pre = false;
    _PREFETCH_INFLIGHT = Math.max(0, _PREFETCH_INFLIGHT - 1);
    if(_PREFETCH_PENDING.get(im._id) === im) _PREFETCH_PENDING.delete(im._id);
    const W = im._preW;
    im._preW = null;
    if(repump && W) wallSchedulePrefetch(W);
  }
}
function _releaseUrgSlot(im){
  if(im && im._urg){
    im._urg = false;
    _URGENT_INFLIGHT = Math.max(0, _URGENT_INFLIGHT - 1);
    if(_URGENT_INFLIGHT === 0 && typeof LIBW !== 'undefined') wallSchedulePrefetch(LIBW);
  }
}
let _UPGRADE_INFLIGHT = 0;
const _UPGRADE_MAX = 6;
const _UPGRADE_WAIT = new Map();
function _finishCardUpgrade(el){
  if(!el) return;
  if(el._upFadeRaf){ cancelAnimationFrame(el._upFadeRaf); el._upFadeRaf = 0; }
  if(el._upFadeTimer){ clearTimeout(el._upFadeTimer); el._upFadeTimer = 0; }
  const r = el._r;
  if(!r) return;
  if(r.im && r.im.classList.contains('upgrade')){
    r.im.classList.remove('upgrade', 'in');
    r.im.classList.add('ready', 'instant');
  }
  if(r.prevIm){
    r.prevIm._r = null;
    r.prevIm.remove();
    r.prevIm = null;
  }
}
function _abortUpgrade(im){
  if(!im) return;
  const q = _UPGRADE_WAIT.get(im._id);
  if(q && q.im === im) _UPGRADE_WAIT.delete(im._id);
  delete im.dataset.pending;
  const pre = im._upPre;
  if(pre){
    im._upPre = null;
    pre._aborted = true;
    if(pre._upActive){
      pre._upActive = false;
      _UPGRADE_INFLIGHT = Math.max(0, _UPGRADE_INFLIGHT - 1);
    }
    if(!(pre.complete && pre.naturalWidth > 0)) pre.removeAttribute('src');
    _pumpUpgrades();
  }
}
function _pumpUpgrades(){
  while(_UPGRADE_INFLIGHT < _UPGRADE_MAX && _UPGRADE_WAIT.size > 0){
    let pickKey = null, pickJob = null;
    for(const [k, job] of _UPGRADE_WAIT){
      if(!pickJob){ pickKey = k; pickJob = job; }
      if(job.priority){ pickKey = k; pickJob = job; break; }
    }
    if(!pickJob) break;
    _UPGRADE_WAIT.delete(pickKey);
    if(!pickJob.im || pickJob.im._aborted || (pickJob.im._w || 0) >= pickJob.w) continue;
    _startUpgrade(pickJob.im, pickJob.id, pickJob.w);
  }
}
function _startUpgrade(im, id, w){
  if(!im || im._aborted || (im._w || 0) >= w) return;
  const url = thumbURL(id, w);
  if(im.getAttribute('src') === url){ im._w = Math.max(im._w || 0, w); return; }
  if(im.dataset.pending === url && im._upPre) return;
  if(im._upPre) _abortUpgrade(im);
  im.dataset.pending = url;
  const next = document.createElement('img');
  next.className = 'im ready instant'; next.decoding = 'async'; next.alt = '';
  next._id = id; next._w = w; next._aborted = false; next._upActive = true;
  im._upPre = next;
  _UPGRADE_INFLIGHT++;
  const release = () => {
    if(next._upActive){
      next._upActive = false;
      _UPGRADE_INFLIGHT = Math.max(0, _UPGRADE_INFLIGHT - 1);
      _pumpUpgrades();
      if(_UPGRADE_INFLIGHT === 0 && _URGENT_INFLIGHT === 0 && typeof LIBW !== 'undefined'){
        wallSchedulePrefetch(LIBW);
      }
    }
  };
  const commit = () => {
    if(next._aborted || im.dataset.pending !== url) return;
    delete im.dataset.pending;
    if(im._upPre === next) im._upPre = null;
    if(im._aborted || im._id !== id) return;
    next.decoding = 'sync';
    const prev = IMG_POOL.get(id);
    if(!(prev && prev !== next && prev.complete && prev.naturalWidth > 0 && (prev._w || 0) > w)){
      IMG_POOL.delete(id);
      IMG_POOL.set(id, next);
      trimImgPool();
    }
    const r = im._r;
    if(r && r.im === im && r.el && r.el.dataset.id === id && r.th && im.parentNode === r.th){
      const el = r.el;
      if(r.prevIm) _finishCardUpgrade(el);
      const oldVisible = im.classList.contains('ready') && im.style.display !== 'none';
      im._r = null;
      next._r = r;
      r.im = next;
      if(r.ph) r.ph.style.display = 'none';
      if(el._atlasTimer){ clearTimeout(el._atlasTimer); el._atlasTimer = 0; }
      el._atlasGrace = false;
      if(typeof ATLAS !== 'undefined') ATLAS._clearBg(el);
      wallHideCardCanvas(el);
      if(oldVisible){
        /* 绝不直接改写可见 <img>.src（避免 Blink 重载空帧白闪）：保留旧图在底层不透明垫底，
           把已 decode() 完成的新高清 <img> 叠在顶层以 110ms 柔和平滑溶入。 */
        r.prevIm = im;
        next.className = 'im ready upgrade';
        r.th.insertBefore(next, im.nextSibling);
        el._upFadeRaf = requestAnimationFrame(() => {
          el._upFadeRaf = requestAnimationFrame(() => {
            el._upFadeRaf = 0;
            if(r.im === next) next.classList.add('in');
          });
        });
        el._upFadeTimer = setTimeout(() => _finishCardUpgrade(el), 165);
      }else{
        im._aborted = true;
        _releaseUrgSlot(im);
        next.className = 'im ready instant';
        r.th.insertBefore(next, im);
        im.remove();
      }
    }
  };
  next.onload = () => {
    release();
    if(next._aborted || im.dataset.pending !== url) return;
    if(next.decode) next.decode().then(commit, commit);
    else commit();
  };
  next.onerror = () => {
    release();
    if(im.dataset.pending === url) delete im.dataset.pending;
    if(im._upPre === next) im._upPre = null;
  };
  next.src = url;
  if(next.complete && next.naturalWidth > 0) release();
}
function _upgradeThumbImg(im, id, w, it, priority){
  if(!im || im._aborted || (im._w || 0) >= w) return;
  /* 视频所有档位服务端均返回同一份 Eagle _thumb，>=320 后无需重复拉取 */
  if(it && typeof isVideo === 'function' && isVideo(it) && it.hasThumb && (im._w || 0) >= 320){
    im._w = w; return;
  }
  /* 原图短边已被当前缩略图覆盖时无需继续拉更高档 */
  if(it && it.width && it.height && (im._w || 0) >= Math.min(it.width, it.height)){
    im._w = w; return;
  }
  const url = thumbURL(id, w);
  if(im.getAttribute('src') === url){ im._w = Math.max(im._w || 0, w); return; }
  if(im.dataset.pending === url && im._upPre) return;
  const q = _UPGRADE_WAIT.get(id);
  if(q && q.im === im){
    if(w > q.w) q.w = w;
    if(priority) q.priority = true;
    return;
  }
  if(_UPGRADE_INFLIGHT < _UPGRADE_MAX){
    _startUpgrade(im, id, w);
  }else{
    _UPGRADE_WAIT.set(id, { im, id, w, priority: !!priority });
  }
}
function _revealThumbImg(im){
  if(im._aborted || !im.getAttribute('src')) return;
  im.decoding = 'sync';
  const id = im._id;
  const prev = IMG_POOL.get(id);
  if(!(prev && prev !== im && prev.complete && prev.naturalWidth > 0 && (prev._w || 0) > (im._w || 0))){
    IMG_POOL.delete(id);
    IMG_POOL.set(id, im);
    trimImgPool();
  }
  const r = im._r;
  if(r){
    const el = r.el;
    /* fullRes 下图集已成图且正在显示的 .thcv 与晚到的 w<=160 <img> 同分辨率：直接放弃切换，零多余闪动 */
    if(el && el._thcvOn && (im._w || 0) <= 160 && typeof ATLAS !== 'undefined' && ATLAS.isFullRes()){
      if(r.im === im) r.im = null;
      im._r = null;
      im.remove();
      return;
    }
    im.style.display = '';
    im.classList.add('ready', 'instant');
    if(r.ph) r.ph.style.display = 'none';
    if(el){
      if(el._atlasTimer){ clearTimeout(el._atlasTimer); el._atlasTimer = 0; }
      el._atlasGrace = false;
      if(typeof ATLAS !== 'undefined') ATLAS._clearBg(el);
      /* im.decode() 已完成且 decoding='sync'：同帧原子撤掉 .thcv，消除双层叠放 1 帧圆角描边重影闪动 */
      wallHideCardCanvas(el);
    }
  }else{
    im.style.display = '';
    im.classList.add('ready', 'instant');
    const p = im.parentNode && im.parentNode.querySelector('.ph');
    if(p) p.style.display = 'none';
  }
  if(typeof LIBW !== 'undefined' && LIBW._revealCheck) LIBW._revealCheck();
}
function _failThumbImg(im, id){
  _releasePreSlot(im, true);
  _releaseUrgSlot(im);
  if(im._aborted || !im.getAttribute('src')) return;
  const r = im._r;
  if(r){
    const ph = ensureCardPh(r, r.it);
    if(ph) ph.style.display = 'flex';
    if(r.im === im) r.im = null;
  }else{
    const p = im.parentNode && im.parentNode.querySelector('.ph');
    if(p) p.style.display = '';
  }
  im.remove();
  if(IMG_POOL.get(id) === im) IMG_POOL.delete(id);
  if(typeof LIBW !== 'undefined' && LIBW._revealCheck) LIBW._revealCheck();
}
function prewarmThumb(it, w, W){
  if(!it || isText(it) || !(it.hasThumb || isImgExt(extOf(it)))) return false;
  const id = it.id;
  if(W && W.opts.atlas && typeof ATLAS !== 'undefined' && ATLAS.isFullRes() && ATLAS.covers(id)) return false;
  const existing = IMG_POOL.get(id);
  if(existing && (existing._w || 0) >= w){
    if(existing.complete && existing.naturalWidth > 0) return false;
    if(!existing._aborted && existing.getAttribute('src')) return false;
  }
  const pend = _PREFETCH_PENDING.get(id);
  if(pend && !pend._aborted && (pend._w || 0) >= w) return false;
  if(_URGENT_INFLIGHT > 0 || _UPGRADE_INFLIGHT > 0 || _PREFETCH_INFLIGHT >= _PREFETCH_MAX_INFLIGHT) return false;
  const im = document.createElement('img');
  im.className = 'im'; im.decoding = 'async'; im.alt = '';
  im._id = id; im._w = w; im._aborted = false; im._pre = true; im._preW = W || null;
  _PREFETCH_INFLIGHT++;
  _PREFETCH_PENDING.set(id, im);
  const revealPre = () => _revealThumbImg(im);
  im.addEventListener('load', () => {
    _releasePreSlot(im, true);
    _releaseUrgSlot(im);
    if(im._aborted || !im.getAttribute('src')) return;
    if(im.decode) im.decode().then(revealPre, revealPre);
    else revealPre();
  });
  im.addEventListener('error', () => _failThumbImg(im, id));
  im.src = thumbURL(id, w);
  if(im.complete && im.naturalWidth > 0){
    _releasePreSlot(im, false);
    im.decoding = 'sync';
    im.classList.add('ready', 'instant');
    if(!(existing && existing.complete && existing.naturalWidth > 0 && (existing._w || 0) > w)){
      IMG_POOL.delete(id);
      IMG_POOL.set(id, im);
      trimImgPool();
    }
    return true;
  }
  /* 若 IMG_POOL 中尚无该图已解码副本才占位，绝不用未完成的高档请求覆盖已就绪的低档图 */
  if(!(existing && existing.complete && existing.naturalWidth > 0)){
    IMG_POOL.set(id, im);
    trimImgPool();
  }
  return true;
}
function wallSchedulePrefetch(W){
  if(!W || W._prefetchTimer || W._fastScroll || W._scrubActive) return;
  W._prefetchTimer = setTimeout(() => {
    W._prefetchTimer = 0;
    wallPumpPrefetch(W);
  }, 0);
}
let _PRE_STAMP = 0;
function _scanPrefetchRange(W, pFrom, pTo, dir, w, maxCards){
  if(pTo <= pFrom || maxCards <= 0) return;
  const buckets = W._buckets, place = W.place;
  const b0 = pFrom > 0 ? ((pFrom / BUCKET_H) | 0) : 0;
  const b1 = Math.min(buckets.length - 1, pTo > 0 ? ((pTo / BUCKET_H) | 0) : 0);
  const fullAtlas = !!(W.opts.atlas && typeof ATLAS !== 'undefined' && ATLAS.isFullRes());
  const stamp = ++_PRE_STAMP;
  let seen = 0;
  if(dir >= 0){
    for(let b = b0; b <= b1 && _URGENT_INFLIGHT === 0 && _PREFETCH_INFLIGHT < _PREFETCH_MAX_INFLIGHT && seen < maxCards; b++){
      const arr = buckets[b]; if(!arr) continue;
      for(let i = 0, len = arr.length; i < len && _URGENT_INFLIGHT === 0 && _PREFETCH_INFLIGHT < _PREFETCH_MAX_INFLIGHT && seen < maxCards; i++){
        const p = place[arr[i]];
        if(p._ps === stamp) continue;
        p._ps = stamp;
        if(p.y + p.h < pFrom || p.y > pTo) continue;
        if(W.cards.has(p.id)) continue;
        if(fullAtlas && ATLAS.covers(p.id)) continue;
        seen++;
        prewarmThumb(W.items.get(p.id), w, W);
      }
    }
  }else{
    for(let b = b1; b >= b0 && _URGENT_INFLIGHT === 0 && _PREFETCH_INFLIGHT < _PREFETCH_MAX_INFLIGHT && seen < maxCards; b--){
      const arr = buckets[b]; if(!arr) continue;
      for(let i = arr.length - 1; i >= 0 && _URGENT_INFLIGHT === 0 && _PREFETCH_INFLIGHT < _PREFETCH_MAX_INFLIGHT && seen < maxCards; i--){
        const p = place[arr[i]];
        if(p._ps === stamp) continue;
        p._ps = stamp;
        if(p.y + p.h < pFrom || p.y > pTo) continue;
        if(W.cards.has(p.id)) continue;
        if(fullAtlas && ATLAS.covers(p.id)) continue;
        seen++;
        prewarmThumb(W.items.get(p.id), w, W);
      }
    }
  }
}
/* 双向自泵式离屏预解码跑道：按宽度档位严格控制解码池预算（防止撑爆 Blink ImageDecodeCache），
   每完成一张自动续泵，确保视口前方 2~4 屏与后方 1 屏始终 100% 预解码就绪，滚动入屏零切换零闪动。 */
function wallPumpPrefetch(W){
  if(!W || W._fastScroll || W._scrubActive || !W._buckets || !W._buckets.length || !W.order.length) return;
  if(W._zoomUntil && performance.now() < W._zoomUntil) return;
  if(_URGENT_INFLIGHT > 0 || _UPGRADE_INFLIGHT > 0 || _PREFETCH_INFLIGHT >= _PREFETCH_MAX_INFLIGHT) return;
  const sc = wallSc(W); if(!sc) return;
  const host = wallHost(W);
  const hostOff = host ? (host.offsetTop || 0) : 0;
  const localTop = Math.max(0, sc.scrollTop - hostOff);
  const viewH = sc.clientHeight || 800;
  const localBot = localTop + viewH;
  const dir = W._lastDir || 1;
  const w = W.layout === 'list' ? 160 : W.thumbW;
  const maxAhead  = w <= 320 ? 64 : (w <= 640 ? 24 : 8);
  const maxBehind = w <= 320 ? 16 : (w <= 640 ? 8 : 4);
  const aheadPx   = w <= 320 ? 3600 : (w <= 640 ? 3000 : 2400);
  const behindPx  = w <= 320 ? 1400 : 1000;
  if(dir >= 0){
    _scanPrefetchRange(W, localBot, localBot + aheadPx, 1, w, maxAhead);
    if(_URGENT_INFLIGHT === 0 && _PREFETCH_INFLIGHT < _PREFETCH_MAX_INFLIGHT){
      _scanPrefetchRange(W, Math.max(0, localTop - behindPx), localTop, -1, w, maxBehind);
    }
  }else{
    _scanPrefetchRange(W, Math.max(0, localTop - aheadPx), localTop, -1, w, maxAhead);
    if(_URGENT_INFLIGHT === 0 && _PREFETCH_INFLIGHT < _PREFETCH_MAX_INFLIGHT){
      _scanPrefetchRange(W, localBot, localBot + behindPx, 1, w, maxBehind);
    }
  }
}
function wallPrefetchAhead(W, localTop, viewH, dir){
  if(W && dir) W._lastDir = dir >= 0 ? 1 : -1;
  wallPumpPrefetch(W);
}
function takeImg(it, w, onlyPooled){
  const id = it.id;
  let im = IMG_POOL.get(id);
  if(im && !im.parentNode){
    IMG_POOL.delete(id);                 // 取出即重新计时（Map 保持插入序 = LRU）
    if(im.complete && im.naturalWidth > 0){
      im._aborted = false;
      im.decoding = 'sync';
      im.classList.remove('upgrade', 'in');
      im.classList.add('ready', 'instant');
      IMG_POOL.set(id, im);
      trimImgPool();
      if((im._w || 0) < w && !onlyPooled) _upgradeThumbImg(im, id, w, it, true);
      return im;
    }
    /* 预解码正在飞的同档或更高档图：直接升级为在屏紧急请求，不重复发起第二次 HTTP 请求 */
    if(im._pre && !im._aborted && im.getAttribute('src') && (im._w || 0) >= w){
      _releasePreSlot(im, false);
      if(!im._urg){ im._urg = true; _URGENT_INFLIGHT++; }
      IMG_POOL.set(id, im);
      trimImgPool();
      return im;
    }
    im = null;
  }else{
    im = null;
  }
  const pend = _PREFETCH_PENDING.get(id);
  if(pend && !pend.parentNode && !pend._aborted && pend.getAttribute('src') && (pend._w || 0) >= w){
    _releasePreSlot(pend, false);
    if(pend.complete && pend.naturalWidth > 0){
      pend.decoding = 'sync';
      pend.classList.add('ready', 'instant');
    }else if(!pend._urg){
      pend._urg = true;
      _URGENT_INFLIGHT++;
    }
    IMG_POOL.set(id, pend);
    trimImgPool();
    return pend;
  }
  if(onlyPooled) return null;
  /* 若需要 >=640 且当前无图集底图兜底：先秒拉 Eagle 自带 320 缩略图避免 150ms 白图，再无缝溶入 640/1280 */
  const needFast320 = w >= 640 && it.hasThumb && !(typeof ATLAS !== 'undefined' && ATLAS.covers(id));
  const reqW = needFast320 ? 320 : w;
  im = document.createElement('img');
  im.className = 'im'; im.decoding = 'async'; im.alt = '';
  im._id = id; im._w = reqW; im._aborted = false; im._urg = true;
  _URGENT_INFLIGHT++;
  const revealImg = () => _revealThumbImg(im);
  im.addEventListener('load', () => {
    _releaseUrgSlot(im);
    if(im._aborted || !im.getAttribute('src')) return;
    /* 一律等 decode() 落入 GPU 纹理后再翻 .ready，杜绝异步解码期间露出底色白闪 */
    if(im.decode) im.decode().then(revealImg, revealImg);
    else revealImg();
  });
  im.addEventListener('error', () => _failThumbImg(im, id));
  im.src = thumbURL(id, reqW);
  /* 命中浏览器内存缓存时同步标记 .ready 并走 sync 解码，实现零帧白屏闪现 */
  if(im.complete && im.naturalWidth > 0){
    _releaseUrgSlot(im);
    im.decoding = 'sync';
    im.classList.add('ready', 'instant');
  }
  IMG_POOL.set(id, im);
  trimImgPool();
  if(needFast320) _upgradeThumbImg(im, id, w, it, true);
  return im;
}
function stashImg(id, el){
  if(el && el._thcvHideRaf){ cancelAnimationFrame(el._thcvHideRaf); el._thcvHideRaf = 0; }
  _finishCardUpgrade(el);
  const r = el._r;
  const im = r ? r.im : el.querySelector('.im');
  if(!im) return;
  _abortUpgrade(im);
  if(r) r.im = null;
  im._r = null;
  im.remove();
  _releasePreSlot(im, false);
  _releaseUrgSlot(im);
  if(im.complete && im.naturalWidth > 0){
    im.decoding = 'sync';
    im.classList.remove('upgrade', 'in');
    im.classList.add('ready', 'instant');
    const prev = IMG_POOL.get(id);
    if(!(prev && prev !== im && prev.complete && prev.naturalWidth > 0 && (prev._w || 0) > (im._w || 0))){
      IMG_POOL.delete(id);
      IMG_POOL.set(id, im);
      trimImgPool();
    }
  }else{
    /* 未完成的在途请求立即取消，释放 HTTP/1.1 连接与预解码槽位 */
    im._aborted = true;
    delete im.dataset.pending;
    im.removeAttribute('src');
    if(IMG_POOL.get(id) === im) IMG_POOL.delete(id);
  }
}
function attachThumb(el, it, w, text, defer){
  el._deferIt = null;
  if(text || !(it.hasThumb || isImgExt(extOf(it)))) return;
  const r = el._r;
  const th = r ? r.th : el.querySelector('.thumb'); if(!th) return;
  /* 图片墙（fullRes=true）下 160 图集即全分辨率最终图，完全跳过单张 <img>；
     中大缩放（fullRes=false）下 160 图集仅作 0ms 一级瞬显底图，仍叠加二级高清 <img>。 */
  if(typeof ATLAS !== 'undefined' && ATLAS.isFullRes() && ATLAS.covers(it.id)) return;
  const im = takeImg(it, w, defer);
  if(!im){
    /* 极速拖滑块期未命中已解码池：不发注定被中止的数千个单张请求（由一级图集 0ms 兜底成图），
       停稳后再无缝叠加二级高清 <img> */
    el._deferIt = it;
    return;
  }
  im._r = r || null;
  if(r) r.im = im;
  im.style.display = '';
  /* 永远插在 .thcv 之后、.ph / 角标之前，确保高清 <img> 覆在 .thcv 之上、1px 描边与角标之下 */
  const ref = (r && (r.ph || r.bExt || r.bDur || r.bl)) || null;
  th.insertBefore(im, ref);
  if(im.classList.contains('ready')){
    if(r && r.ph) r.ph.style.display = 'none';
    if(typeof ATLAS !== 'undefined') ATLAS._clearBg(el);
    wallHideCardCanvas(el);
  }
}
function wallFlushDeferredImgs(W){
  W._fetchTimer = 0;
  W._fastScroll = false;
  const sc = wallSc(W);
  if(!sc) return;
  /* 如果极速拖滑块期间收缩过缓冲区，停稳后先恢复完整缓冲区（顺便挂载相邻行与启动预解码） */
  if(W._shrunkOv){
    W._shrunkOv = false;
    W._renderedSt = -1;
    W._lastScrollTop = sc.scrollTop;
    W._lastScrollT = 0;
    wallRenderWindow(W, false, true);
  }
  if(!W.cards.size) return;
  const host = wallHost(W);
  const hostOff = host ? (host.offsetTop || 0) : 0;
  const w = W.layout === 'list' ? 160 : W.thumbW;
  const localTop = Math.max(0, sc.scrollTop - hostOff);
  const localBot = sc.scrollTop + sc.clientHeight - hostOff;
  const rest = [];
  /* 优先发起当前真正落在视口内的二级高清图片请求，其次再补缓冲区卡片 */
  for(const el of W.cards.values()){
    const it = el._deferIt;
    if(!it) continue;
    const y = el._y || 0, h = el._h || 0;
    if(y + h >= localTop && y <= localBot){
      attachThumb(el, it, w, false, false);
    }else{
      rest.push(el);
    }
  }
  for(let i = 0; i < rest.length; i++){
    const el = rest[i], it = el._deferIt;
    if(it) attachThumb(el, it, w, false, false);
  }
  wallSchedulePrefetch(W);
  if(W.opts.atlas && typeof ATLAS !== 'undefined') ATLAS.schedulePrewarm(20);
}

const CARD_TPL = new Map();
const CARD_POOL = new Map();
const CARD_POOL_MAX = 480;
function wallPoolKey(W){
  const hb = W.opts.hoverBtns ? 1 : 0, dr = W.opts.draggable ? 1 : 0;
  if(W.layout === 'list') return `L|${hb}|${dr}`;
  const c = W.cardInfo;
  return `G|${hb}|${dr}|${c.name ? c.nameLines : 0}|${c.badges ? 1 : 0}|${c.items.length ? 1 : 0}`;
}
function wallMakeTemplate(W, pk){
  let tpl = CARD_TPL.get(pk);
  if(tpl) return tpl;
  tpl = document.createElement('div');
  tpl.setAttribute('role', 'option');
  tpl.setAttribute('aria-selected', 'false');
  tpl.tabIndex = -1;
  tpl.draggable = !!W.opts.draggable;
  if(W.layout === 'list'){
    tpl.className = 'card row';
    tpl.innerHTML = `<div class="thumb"></div>
      <div class="meta"><div class="nm"></div></div>
      <div class="rowend">
        <div class="sub"><span class="st"></span><span class="dims"></span><span class="sz"></span><span class="rdel" style="display:none;color:var(--danger-text)">回收站</span></div>
        <span class="extcell ec-dur"></span>
        <span class="extcell ec-ext"></span>
      </div>`;
  }else{
    const c = W.cardInfo;
    const hasMeta = c.name || c.items.length > 0;
    tpl.className = 'card';
    /* 图片墙（无角标、无文字）下模板仅 <div class="card"><div class="thumb"></div></div> 两个节点，零 SVG */
    tpl.innerHTML = `<div class="thumb">${c.badges ? '<span class="b-ext" style="display:none"></span><span class="b-dur" style="display:none"></span><div class="bl"><span class="b-del" style="display:none">回收站</span><span class="b-miss" style="display:none">缺失</span><span class="selmark">✓</span></div>' : ''}</div>${hasMeta ? `<div class="meta">${c.name ? `<div class="nm" style="-webkit-line-clamp:${c.nameLines}"></div>` : ''}${c.items.length ? '<div class="sub"></div>' : ''}</div>` : ''}`;
  }
  CARD_TPL.set(pk, tpl);
  return tpl;
}
function wallInitCardRefs(el, pk, isList){
  const th = el.firstElementChild;
  const r = {
    el, isList, th,
    ph: null, phext: null, phname: null,
    bExt: isList ? null : th.querySelector('.b-ext'),
    bDur: isList ? null : th.querySelector('.b-dur'),
    bl: isList ? null : th.querySelector('.bl'),
    bDel: isList ? null : th.querySelector('.b-del'),
    bMiss: isList ? null : th.querySelector('.b-miss'),
    selmark: isList ? null : th.querySelector('.selmark'),
    hover: null, hbtns: [],
    meta: el.querySelector('.meta'),
    rowend: isList ? el.querySelector('.rowend') : null,
    nm: el.querySelector('.nm'),
    sub: el.querySelector('.sub'),
    st: isList ? el.querySelector('.st') : null,
    dims: isList ? el.querySelector('.dims') : null,
    sz: isList ? el.querySelector('.sz') : null,
    rdel: isList ? el.querySelector('.rdel') : null,
    ecDur: isList ? el.querySelector('.ec-dur') : null,
    ecExt: isList ? el.querySelector('.ec-ext') : null,
    im: null, prevIm: null, thcv: null, thctx: null, tprev: null, it: null, phPop: false,
  };
  el._pk = pk;
  el._r = r;
  el._lv = -1; el._x = NaN; el._y = NaN; el._w = ''; el._th = -1; el._h = 0; el._mini = false;
  el._sel = false; el._focus = false; el._roving = false; el._atlas = false; el._atlasBg = false; el._deferIt = null;
  el._atlasTimer = 0; el._atlasGrace = false; el._thcvOn = false;
  el._thcvId = null; el._thcvAr = 0; el._thcvTier = 0; el._thcvHideRaf = 0;
  el._upFadeRaf = 0; el._upFadeTimer = 0;
  return el;
}
function wallAcquireCard(W, it, defer){
  const pk = wallPoolKey(W);
  const bucket = CARD_POOL.get(pk);
  let el = (bucket && bucket.length) ? bucket.pop() : null;
  if(!el){
    el = wallMakeTemplate(W, pk).cloneNode(true);
    wallInitCardRefs(el, pk, W.layout === 'list');
  }
  wallBindCard(W, el, it, defer);
  return el;
}
function wallBindCard(W, el, it, defer){
  const r = el._r;
  const id = it.id;
  const sel = W.sel.has(id), foc = W.focus === id;
  el.dataset.id = id;
  r.it = it;
  r.phPop = false;
  if(el._sel !== sel){
    el._sel = sel;
    el.classList.toggle('sel', sel);
    el.setAttribute('aria-selected', sel ? 'true' : 'false');
    const sm = sel ? ensureCardSelmark(r) : r.selmark;
    if(sm) sm.style.display = sel ? 'flex' : 'none';
  }
  if(el._focus !== foc){
    el._focus = foc;
    el.classList.toggle('focus', foc);
  }
  setCardRoving(el, foc, W);

  const text = isText(it);
  const e = extOf(it);
  const nmText = it.name || id;
  const bg = phColor(it);
  if(r.th._bg !== bg){ r.th._bg = bg; r.th.style.backgroundColor = bg; }

  const showPh = (text && r.isList) || (!text && !it.hasThumb);
  if(showPh){
    const ph = ensureCardPh(r, it);
    if(ph.style.display !== 'flex') ph.style.display = 'flex';
  }else if(text && !r.isList){
    /* 文本卡读取失败时 filterpanel.js 会找 .ph 兜底显示，只给文本卡预挂隐藏 .ph */
    const ph = ensureCardPh(r, it);
    if(ph.style.display !== 'none') ph.style.display = 'none';
  }else if(r.ph){
    if(r.ph.style.display !== 'none') r.ph.style.display = 'none';
  }

  if(r.isList){
    if(text) el.classList.add('textcard'); else el.classList.remove('textcard');
    if(r.nm){ r.nm.textContent = nmText; r.nm.title = nmText; }
    if(r.st){
      if(it.star){ r.st.textContent = '★' + it.star; }
      else{ r.st.innerHTML = '<i class="none">—</i>'; }
    }
    if(r.dims) r.dims.textContent = (it.width && it.height) ? `${it.width} × ${it.height}` : (fmtSize(it.size) || '-');
    if(r.sz) r.sz.textContent = fmtSize(it.size);
    if(r.rdel) r.rdel.style.display = it.isDeleted ? '' : 'none';
    if(r.ecDur) r.ecDur.textContent = it.duration ? fmtDur(it.duration) : '—';
    if(r.ecExt) r.ecExt.textContent = e;
    attachThumb(el, it, 160, false, defer);
    return;
  }

  if(text){
    el.classList.add('textcard');
    if(!r.tprev){
      const pre = document.createElement('pre');
      pre.className = 'tprev';
      pre.textContent = '读取中…';
      r.th.insertBefore(pre, r.ph || r.th.firstChild);
      r.tprev = pre;
    }else{
      r.tprev.textContent = '读取中…';
    }
    textObserver.observe(el);
  }else if(r.tprev){
    textObserver.unobserve(el);
    r.tprev.remove();
    r.tprev = null;
    el.classList.remove('textcard');
  }

  const c = W.cardInfo;
  if(c.badges){
    if(r.bExt){
      const on = !!(e && e !== 'jpg' && e !== 'jpeg');
      r.bExt.style.display = on ? '' : 'none';
      if(on) r.bExt.textContent = e;
    }
    if(r.bDur){
      const on = !!it.duration;
      r.bDur.style.display = on ? '' : 'none';
      if(on) r.bDur.textContent = fmtDur(it.duration);
    }
    if(r.bDel) r.bDel.style.display = it.isDeleted ? '' : 'none';
    if(r.bMiss) r.bMiss.style.display = it.missing ? '' : 'none';
  }
  if(r.nm){ r.nm.textContent = nmText; r.nm.title = nmText; }
  if(r.sub){
    const html = wallSubInnerHtml(W, it);
    r.sub.style.display = html ? '' : 'none';
    r.sub.innerHTML = html;
  }
  attachThumb(el, it, W.thumbW, text, defer);
}
function wallCleanCard(W, id, el){
  stashImg(id, el);
  el._deferIt = null;
  if(el._atlasTimer){ clearTimeout(el._atlasTimer); el._atlasTimer = 0; }
  el._atlasGrace = false;
  wallHideCardCanvas(el);
  const r = el._r;
  if((el._atlas || el._atlasBg) && r && r.th){
    r.th.style.backgroundImage = '';
    r.th.style.backgroundSize = '';
    r.th.style.backgroundPosition = '';
    r.th.style.backgroundRepeat = '';
    delete r.th.dataset.atlas;
  }
  el._atlasBg = false;
  el._atlas = false;
  if(r && r.tprev){
    textObserver.unobserve(el);
    r.tprev.remove();
    r.tprev = null;
    el.classList.remove('textcard');
  }
  if(r && r.hover){
    r.hover.remove();
    r.hover = null;
    r.hbtns = [];
  }
  if(r && r.ph){
    r.ph.remove();
    r.ph = null; r.phext = null; r.phname = null; r.phPop = false;
  }
  if(W._rovingEl === el){ setCardRoving(el, false, W); W._rovingEl = null; }
  if(el.classList.contains('done')) el.classList.remove('done');
  if(el.classList.contains('dragging')) el.classList.remove('dragging');
  el._lv = -1;
  if(r) r.it = null;
}
function wallRecycleCard(W, id, el){
  wallCleanCard(W, id, el);
  const r = el._r;
  if(r && r.thcv){ r.thcv.remove(); r.thcv = null; r.thctx = null; }
  el.remove();
  /* 正在就地重命名的卡片不回收，避免把输入框带进池 */
  if(!el._pk || (r && r.nm && r.nm.firstElementChild)) return;
  let bucket = CARD_POOL.get(el._pk);
  if(!bucket){ bucket = []; CARD_POOL.set(el._pk, bucket); }
  if(bucket.length < CARD_POOL_MAX) bucket.push(el);
}
function wallCardEl(W, it){
  const el = wallAcquireCard(W, it, false);
  if(W.opts.hoverBtns) ensureCardHover(W, el);
  return el;
}
/* 元信息行的唯一渲染入口：按 state.cardInfo.items 的顺序拼接，取值为空的项直接跳过。 */
function wallSubInnerHtml(W, it){
  const c = W.cardInfo;
  if(!c.items.length) return '';
  let s = '';
  for(const k of c.items){
    const d = INFO_BY_KEY[k]; if(!d) continue;
    if(d.html){ const h = d.html(it); if(h) s += h; continue; }
    const v = d.get(it);
    if(!v) continue;
    s += `<span class="${d.cls || 'it-' + k}">${esc(String(v))}</span>`;
  }
  return s;
}
function wallSubHtml(W, it){
  const s = wallSubInnerHtml(W, it);
  return s ? `<div class="sub">${s}</div>` : '';
}
function wallRefreshCard(W, id){
  const el = W.cards.get(id);
  if(!el) return;
  const r = el._r;
  const sel = W.sel.has(id), foc = W.focus === id;
  if(el._sel !== sel){
    el._sel = sel;
    el.classList.toggle('sel', sel);
    el.setAttribute('aria-selected', sel ? 'true' : 'false');
    const m = r ? (sel ? ensureCardSelmark(r) : r.selmark) : el.querySelector('.selmark');
    if(m) m.style.display = sel ? 'flex' : 'none';
  }
  if(el._focus !== foc){
    el._focus = foc;
    el.classList.toggle('focus', foc);
  }
  setCardRoving(el, foc, W);
  if(foc) W._rovingEl = el;
}
/* 卡片的 roving 规则只有一条：当前焦点卡（连同它的两个悬浮按钮）= 0，其余 = -1。
   仅对真实焦点卡（W.focus 命中）预挂 .hover，滚动期间的自动兜底卡在 focusin/mouseover 时再挂，
   避免极速滚动每滚出一行就反复克隆/销毁悬浮按钮 SVG。 */
function setCardRoving(el, on, W){
  const flag = !!on;
  if(flag && W && W.opts.hoverBtns && W.focus && el.dataset.id === W.focus) ensureCardHover(W, el);
  if(el._roving === flag && el.tabIndex === (flag ? 0 : -1)) return;
  el._roving = flag;
  const v = flag ? 0 : -1;
  if(el.tabIndex !== v) el.tabIndex = v;
  const btns = el._r ? el._r.hbtns : el.querySelectorAll('.hbtn');
  for(let i = 0; i < btns.length; i++) if(btns[i].tabIndex !== v) btns[i].tabIndex = v;
}
/* O(1) 兜底 roving tabindex：优先保持 W.focus 卡，未变时零遍历；否则只切换旧卡与新卡两张。 */
function wallSyncCardRoving(W){
  if(!W.cards.size){ W._rovingEl = null; return; }
  let cur = (W.focus && W.cards.get(W.focus)) || null;
  if(!cur){
    if(W._rovingEl && W._rovingEl.isConnected && W.cards.get(W._rovingEl.dataset.id) === W._rovingEl){
      cur = W._rovingEl;
    }else{
      cur = W.cards.values().next().value;
    }
  }
  if(W._rovingEl === cur && cur._roving) return;
  if(W._rovingEl && W._rovingEl !== cur) setCardRoving(W._rovingEl, false, W);
  setCardRoving(cur, true, W);
  W._rovingEl = cur;
}
/* 就地重命名：双击卡片文件名变成输入框，回车写回后端（Eagle 同款交互）。 */
function startInlineRename(card, nmEl){
  if(nmEl.querySelector('input')) return;
  const id = card.dataset.id;
  const it = state.items.get(id); if(!it) return;
  const oldName = it.name || '';
  const inp = document.createElement('input');
  inp.className = 'nminp'; inp.value = oldName; inp.spellcheck = false;
  let done = false;
  const finish = async commit => {
    if(done) return; done = true;
    card.draggable = true;
    const v = (inp.value || '').trim();
    if(!commit || !v || v === oldName){ nmEl.textContent = oldName; return; }
    inp.disabled = true;
    try{
      const r = await api('/api/item/rename', {id: id, name: v});
      const nn = (r && r.data && r.data.new) || v;
      it.name = nn; nmEl.textContent = nn; nmEl.title = nn;
      toast('已重命名为 ' + nn, 'ok');
    }catch(err){
      nmEl.textContent = oldName;
      toast('重命名失败：' + ((err && err.message) || err), 'err');
    }
  };
  inp.addEventListener('keydown', e => {
    e.stopPropagation();
    if(e.key === 'Enter'){ e.preventDefault(); finish(true); }
    else if(e.key === 'Escape'){ e.preventDefault(); finish(false); }
  });
  inp.addEventListener('blur', () => finish(true));
  inp.addEventListener('click', e => e.stopPropagation());
  inp.addEventListener('dblclick', e => e.stopPropagation());
  card.draggable = false;
  nmEl.textContent = '';
  nmEl.appendChild(inp);
  inp.focus(); inp.select();
}

/* 写操作成功后的「刚改过」标记（主网格 Success 态，方案 §4.3）。
   加/移除标签、改注释这类操作不改变卡片外观，只靠 toast 用户没法在网格内确认；
   write() 走 refreshItems()（只重绘已渲染的卡片），节点是复用的，所以类名能直接加。
   删除/移动/回收站这类操作后卡片已不在当前视图，找不到就静默跳过 —— 那本身就是成功的可见表达。 */
function markCardsDone(ids, ms){
  if(!ids || !ids.length) return;
  const dur = ms || 1200;
  for(let i = 0; i < ids.length; i++){
    const c = LIBW.cards.get(ids[i]);
    if(!c) continue;
    c.classList.add('done');
    if(c._doneTimer) clearTimeout(c._doneTimer);
    c._doneTimer = setTimeout(() => { c._doneTimer = 0; c.classList.remove('done'); }, dur);
  }
}

/* 悬停预览：卡片上停一会儿弹出大图，纯展示层、不吃事件。
   开关在布局面板（state.hoverPrev，默认开）：关掉时立刻收起已经弹出的面板，并且不再起计时器。 */
let HOVER_T = 0, HOVER_ID = null, HOVER_ON = false;
/* 两个时间：380ms 是「停稳」判定（决定弹不弹），120ms 是 hover intent（决定要不要提前取图）。
   预热在 380ms 之前就把这张卡片的 w=640 取回来（new Image + decode，进浏览器缓存），
   380ms 到点再 showHoverPreview，同一个 URL 直接命中 —— 空窗从「380ms + 取图」压到「380ms」。
   不到 120ms 就划走的不预热：不会因为鼠标扫过一排卡片就触发一串 640 的现场生成。 */
const HOVER_DELAY = 380, HOVER_WARM_DELAY = 120;
/* 预热表只保引用、不自己存位图：解码结果在浏览器自己的图片缓存里，这里保引用是让
   进行中的请求不被 GC 掉，同时给 Map 一个上限（超出按插入序淘汰最旧的一张）。 */
const HOVER_WARM_MAX = 12;
const HOVER_WARMED = new Map();
let HOVER_WARM_T = 0;
/* 只留一张在飞：连着划过一排卡片时，后一张顶掉前一张还没回来的请求。不顶的话 12 张 640
   会一起排队（同源连接数上限 6），真正停下来的那张排在队尾 —— 而划过的那 11 张是废请求，
   真库里每一张都是 Pillow 现场生成 + 落盘。已经解码完的照旧留在表里当缓存。 */
let HOVER_WARM_LAST = null;
/* 预热与 showHoverPreview 必须用同一个 URL，否则命中不了同一份缓存 */
function hoverThumbSrc(it){ return '/thumb/' + encodeURIComponent(it.id) + '?w=640'; }
/* 垫图：卡片自己那张已解码的缩略图。URL 与卡片同源、必然已在浏览器缓存 —— 拿它先把面板摆出来
   不产生任何新请求、也不用等解码。位图太小（<200px，例如图标类原图）放大到 360 会糊，宁可不垫。 */
function hoverPlaceholderSrc(card, src){
  const im = card.querySelector('.thumb img');
  if(!im || !im.complete || im.naturalWidth < 200) return null;
  const s = im.getAttribute('src');
  return s && s !== src ? s : null;
}
function warmHoverPreview(it){
  if(HOVER_WARMED.has(it.id)) return;
  if(HOVER_WARM_LAST){
    const prev = HOVER_WARMED.get(HOVER_WARM_LAST);
    if(prev && !prev.complete){ prev.removeAttribute('src'); HOVER_WARMED.delete(HOVER_WARM_LAST); }
  }
  const im = new Image();
  im.src = hoverThumbSrc(it);
  if(im.decode) im.decode().catch(() => {});
  HOVER_WARMED.set(it.id, im);
  HOVER_WARM_LAST = it.id;
  while(HOVER_WARMED.size > HOVER_WARM_MAX) HOVER_WARMED.delete(HOVER_WARMED.keys().next().value);
}
function setHoverPrev(on){
  state.hoverPrev = !!on;
  savePrefs();
  if(!state.hoverPrev) hideHoverPreview();
}
function hideHoverPreview(){
  if(!HOVER_T && !HOVER_WARM_T && HOVER_ID === null && !HOVER_ON) return;
  if(HOVER_T){ clearTimeout(HOVER_T); HOVER_T = 0; }
  if(HOVER_WARM_T){ clearTimeout(HOVER_WARM_T); HOVER_WARM_T = 0; }
  HOVER_ID = null;
  if(HOVER_ON){
    HOVER_ON = false;
    const p = document.getElementById('hprev'); if(p) p.classList.remove('on');
  }
}
function showHoverPreview(card, it){
  /* 380ms 的等待里卡片可能已被虚拟滚动重建（旧节点脱离文档），
     此时 getBoundingClientRect() 全是 0，预览会飘到左上角（P2-48）。 */
  if(!card.isConnected) return;
  let p = document.getElementById('hprev');
  if(!p){ p = document.createElement('div'); p.id = 'hprev'; p.innerHTML = '<img alt="">'; document.body.appendChild(p); }
  const ar = aspectOf(it) || 1, W = 360;
  let iw = ar >= 1 ? W : Math.round(W * ar);
  let ih = ar >= 1 ? Math.round(W / ar) : W;
  iw = clamp(iw, 120, 460); ih = clamp(ih, 120, 460);
  const img = p.querySelector('img');
  img.style.width = iw + 'px'; img.style.height = ih + 'px';
  const src = hoverThumbSrc(it);
  /* 摆位置与显示都推迟到这张图真的解码完。p 是常驻单元素、里面只有一个 <img>：
     设完新 src 之后，浏览器在新图就绪前一直画着上一张的位图（实测设 src 的同一帧
     img.complete=false 而 naturalWidth 仍是上一张的 640）。面板此时若已经 .on，
     鼠标移到 B 就会先闪出 A —— 640 图命中缓存时只闪几毫秒，没命中（首次请求 / 要生成）
     就是几十到几百毫秒，这正是它「偶发」的原因。
     另外先把面板收起来、并断掉上一张的位图，任何时刻都不会露出别的卡片。 */
  const place = () => {
    /* 380ms 的等待之外，图片本身也可能要等一会儿才回来；这段时间里卡片同样可能被
       虚拟滚动重建（旧节点脱离文档），此时 rect 全是 0，预览会飘到左上角（P2-48）。 */
    if(!card.isConnected) return;
    const r = card.getBoundingClientRect();
    /* 量不到时按面板自己的 chrome 估：2 × var(--s-half)=6px padding + 2 × 1px 边框 = 14 */
    const pw = p.offsetWidth || (iw + 14), ph = p.offsetHeight || (ih + 14);
    let x = r.right + 12;
    if(x + pw > window.innerWidth - 8) x = r.left - pw - 12;
    if(x < 8) x = Math.max(8, Math.min(window.innerWidth - pw - 8, r.left));
    const y = clamp(r.top + (r.height - ph) / 2, 8, Math.max(8, window.innerHeight - ph - 8));
    p.style.left = Math.round(x) + 'px'; p.style.top = Math.round(y) + 'px';
    p.classList.add('on');
    HOVER_ON = true;
  };
  p.classList.remove('on');
  HOVER_ON = false;
  /* 回到刚看过的卡片：同一张图已解码，直接摆；否则只重挂回调，等它自己回来 */
  if(img.getAttribute('src') === src && img.complete && img.naturalWidth){ place(); return; }
  /* 渐进占位：卡片自己那张缩略图已经在缓存里（同 URL，不发新请求），先把它挂上 ——
     「面板可见」这一步就从「等一次 640」提前到「等一次已解码的缓存命中」：首次悬停要现场
     生成 640 时，那是几百毫秒的空白框。面板仍然只在 load 之后才 .on（摆的时候画的就是这张
     卡自己的位图，不会露出上一张），640 在垫图到位之后再升。 */
  const phSrc = hoverPlaceholderSrc(card, src);
  let upTried = false;                         /* 640 失败过就不再升，否则 404 会垫图↔640 来回重试 */
  if(phSrc){
    if(img.getAttribute('src') === phSrc && img.complete && img.naturalWidth){
      place(); img.src = src; return;          /* 面板上已经就是这张卡的垫图 */
    }
    img.removeAttribute('src');
    img.src = phSrc;
  }
  img.onload = () => {
    /* 等图期间鼠标可能已经移走（HOVER_ID 被清）或移到别的卡片：只认自己这一次请求。
       垫图与 640 都算「这一次」：垫图先到位就先摆出来，再把 src 升到 640。 */
    if(HOVER_ID !== it.id) return;
    const cur = img.getAttribute('src');
    if(cur === phSrc){ place(); if(!upTried && src !== phSrc) img.src = src; return; }
    if(cur === src) place();
  };
  /* 放行 hasThumb=false 的图片条目之后，服务端也可能给不出图（现场生成失败 / 原图缺失）：
     没有 onerror 就会把空面板或上一张的残留位图留在屏幕上。判据与 onload 对齐。
     有垫图时 640 失败不算失败：退回垫图继续显示，比整个面板闪掉好。 */
  img.onerror = () => {
    if(HOVER_ID !== it.id) return;
    const cur = img.getAttribute('src');
    if(cur !== src && cur !== phSrc) return;   /* 不是自己这一次的请求 */
    if(cur === src){ upTried = true; if(phSrc){ img.src = phSrc; return; } }
    hideHoverPreview();
  };
  if(!phSrc && img.getAttribute('src') !== src){
    img.removeAttribute('src');
    img.src = src;
  }
}
let _HOVER_GLOBAL_WIRED = false;
function wallWireHoverPreview(W){
  const g = wallHost(W); if(!g) return;
  g.addEventListener('mouseover', e => {
    const card = e.target.closest('.card');
    if(!card || !card.dataset.id) return;
    if(W.opts.hoverBtns) ensureCardHover(W, card);
    if(!W.hoverPrev) return;
    if(card.dataset.id === HOVER_ID) return;
    hideHoverPreview();
    if(W.viewerId != null) return;
    const it = W.items.get(card.dataset.id);
    /* 与卡片取图判定（attachThumb）对齐：hasThumb=false 的图片条目服务端能按原图现场生成，
       卡片显示得出图，悬停预览却拿不到 —— 同一含义两处取值不同。文本条目没有预览可言。 */
    if(!it || isText(it) || !(it.hasThumb || isImgExt(extOf(it)))) return;
    HOVER_ID = it.id;
    HOVER_T = setTimeout(() => { HOVER_T = 0; if(card.isConnected) showHoverPreview(card, it); }, HOVER_DELAY);
    /* hover intent：停住 120ms 就先取图。缓存按 URL 走，卡片这期间被虚拟滚动重建也不影响。 */
    HOVER_WARM_T = setTimeout(() => { HOVER_WARM_T = 0; warmHoverPreview(it); }, HOVER_WARM_DELAY);
  });
  g.addEventListener('mouseout', e => {
    const card = e.target.closest('.card'); if(!card) return;
    const to = e.relatedTarget;
    if(to && card.contains(to)) return;
    hideHoverPreview();
  });
  g.addEventListener('mousedown', hideHoverPreview);
  g.addEventListener('dragstart', hideHoverPreview);
  /* window 上的「一滚就收起」只挂一次：多面墙与人物页切人重建宿主时不重复注册全局捕获监听。 */
  if(W.hoverGlobal || _HOVER_GLOBAL_WIRED) return;
  W.hoverGlobal = true;
  _HOVER_GLOBAL_WIRED = true;
  window.addEventListener('scroll', hideHoverPreview, true);
}
wallWireHoverPreview(LIBW);
function wallWireThumbDrag(W){
  const sc = wallSc(W);
  if(!sc || sc.__thumbDragWired) return;
  sc.__thumbDragWired = true;
  sc.addEventListener('mousedown', e => {
    if(e.target !== sc) return;
    const r = sc.getBoundingClientRect();
    /* 点击落在右侧原生滚动条轨道/滑块区域：首帧即锁定极速画布通道 */
    if(e.clientX >= r.left + sc.clientWidth - 2) W._thumbDragging = true;
  }, {passive: true});
  sc.addEventListener('pointerdown', () => {
    /* 若正处于双缓冲落点等待窗内被点击，0ms 立即揭示真实 DOM 承接点击 */
    if(W._revealTimer || W._revealRaf) wallRevealDomNow(W);
  }, {passive: true});
}
wallWireThumbDrag(LIBW);

/* 滚动重画：库页面在 main.js 自己挂了 #scroll 的 scroll→renderWindow（还要顺带判哨兵翻页），
   这里给另一面墙用。人物页的滚动容器每次换人都重建，所以挂一次即可（挂过的元素上打标记）。 */
function wallWireScroll(W){
  const sc = wallSc(W); if(!sc || sc.__wallScroll) return;
  sc.__wallScroll = true;
  wallWireThumbDrag(W);
  sc.addEventListener('scroll', function(){ wallRenderWindow(W, false); }, {passive:true});
}

function wallClearHost(W){
  if(W._fetchTimer){ clearTimeout(W._fetchTimer); W._fetchTimer = 0; }
  if(W._prefetchTimer){ clearTimeout(W._prefetchTimer); W._prefetchTimer = 0; }
  if(W._scrubActive || W._revealTimer || W._revealRaf) wallHideScrubCanvas(W);
  W._thumbDragging = false;
  for(const [id, el] of W.cards) wallRecycleCard(W, id, el);
  W.cards.clear();
  for(const el of W.bandEls.values()) el.remove();
  W.bandEls.clear();
  W._pinEl = null; W._pinKey = null; W._rovingEl = null;
  W._renderedSt = -1; W._shrunkOv = false; W._scrubStreak = 0;
  W.place = []; W._buckets = null; W._bucketsPlace = null; W._placeMap = null;
  const g = wallHost(W);
  if(g){ g.textContent = ''; g.style.height = '0px'; }
}
function wallRebuildAll(W){
  /* 宿主是动态建删的（人物页 #ppdWall 随详情面板生灭），在飞的渲染落地时宿主可能已不在。 */
  const g = wallHost(W); if(!g) return;
  wallClearHost(W);
  wallReflow(W);
}

/* ==========================================================================
   布局引擎：四种布局都在 #grid 里绝对定位，交给 transform 摆位
   ========================================================================== */
/* 文字区高度预算：与 cards.css 的 .card .nm / .card .sub 一一对应。
   图名 = 7 + nameLines × 15，元信息 = 1 行 20px / 2 行 33px（5 + 13×行数 + 2）。
   图名与信息项都关时返回 0 —— 铺满态靠的就是这个 0，否则每张图下方会白留 57px。
   行数按「配置了几个信息项」算，不按每张卡实际渲染出的项数：同一行的卡片共用一个行高，
   逐卡算会让卡片高低不齐。 */
function wallSubRows(W){
  const n = W.cardInfo.items.length;
  return n ? (n > SUB_WRAP_AT ? SUB_ROWS_MAX : 1) : 0;
}
function wallMetaHeight(W){
  const c = W.cardInfo, rows = wallSubRows(W);
  return (c.name ? META_PAD_H + c.nameLines * NAME_LINE_H : 0) + (rows ? SUB_H + (rows - 1) * SUB_LINE_H : 0);
}
/* 铺满态：横纵间距都收到 2px 以内 + 图名/元信息/角标全关，才让卡片自己吃掉圆角与 1px 描边
   （见 cards.css 的 .card.wall）。不设独立开关 —— 独立开关会造出「开了铺满但间距 24、
   信息全开」的矛盾态，还得再写一套互斥逻辑。 */
function wallIsWall(W){
  const c = W.cardInfo, g = W.gaps;
  return g.gapX <= WALL_GAP && g.gapY <= WALL_GAP && !c.name && !c.items.length && !c.badges;
}
/* 列宽取整：把可用宽度（W - 间距总和）按列分完，余数分给前 r 列。
   colW 是浮点、摆位走 Math.round，间距为 0 时用浮点宽度会露出 1px 白缝；改成整数分配后，
   前 c 列的累计宽度恒 ≥ 第 c 列的取整起点，误差只会变成重叠（图片不透明、看不见），
   不会变成缝。 */
function colShare(colW, n, col){
  const total = Math.round(colW * n);
  const base = Math.floor(total / n), r = total % n;
  return col < r ? base + 1 : base;
}
function wallGridW(W){
  const g = wallHost(W), sc = wallSc(W);
  return Math.max(120, (g ? g.clientWidth : 0) || (sc ? sc.clientWidth - 32 : 0));
}
function colCount(W, target, gx){
  return clamp(Math.floor((W + gx) / (target + gx)), 1, 24);
}
/* 分组标题带的高度（px）。插在每组条目上方，通栏一条。 */
const BAND_H = 34;
/* 按 state.order 扫出组边界；没开分组时返回 []。条目已由服务端按组排好，这里只找变化点。 */
function wallGroupBands(W){
  if(!W.group) return [];
  const bands = [];
  let prev = null;
  W.order.forEach((id, i) => {
    const it = W.items.get(id); if(!it) return;
    const g = it._group;
    if(g !== prev){
      const meta = W.groupMeta.get(g) || {};
      /* 三者皆缺时（服务端没给 label、items 里也没有 _groupLabel）别把 undefined 渲染到标题上（P2-45）。 */
      bands.push({key:g, label:it._groupLabel || meta.label || g || '未分组', count:meta.count || 0, at:i});
      prev = g;
    }
  });
  return bands;
}
/* 空间 Y 轴分桶索引：把万级条目按 BUCKET_H=512px 竖向切片，滚动时只扫命中视口的几个桶，
   将 wallRenderWindow 从 O(N) 降为严格 O(可见卡片数)。 */
const BUCKET_H = 512;
let _VIS_STAMP = 0;
function wallBuildBuckets(place){
  const buckets = [];
  for(let i = 0, n = place.length; i < n; i++){
    const p = place[i];
    const b0 = p.y > 0 ? ((p.y / BUCKET_H) | 0) : 0;
    const endY = p.y + p.h;
    const b1 = endY > 0 ? ((endY / BUCKET_H) | 0) : 0;
    for(let b = b0; b <= b1; b++){
      let arr = buckets[b];
      if(!arr) buckets[b] = arr = [];
      arr.push(i);
    }
  }
  return buckets;
}
function wallComputeLayout(W){
  const WID = wallGridW(W);
  const target = W.zoom;
  const g = W.gaps, gx = g.gapX, gy = g.gapY, mh = wallMetaHeight(W);
  const bands = wallGroupBands(W);
  /* 切成若干段：开分组时每组一段（段前挂一条标题带），不开分组时整块一段。
     段与段之间重置列高/行宽，这样每组都是从标题带下面重新开始排的。 */
  const segs = [];
  if(bands.length){
    for(let i = 0; i < bands.length; i++){
      const b = bands[i];
      const end = (i + 1 < bands.length) ? bands[i + 1].at : W.order.length;
      segs.push({band:b, ids:W.order.slice(b.at, end)});
    }
  }else{
    segs.push({band:null, ids:W.order});
  }
  const out = [], bandOut = [];
  const items = W.items, layout = W.layout;
  let y = 0, cols = 1;
  const targetH = target * 0.78;
  for(let si = 0; si < segs.length; si++){
    const seg = segs[si];
    if(seg.band){ bandOut.push(Object.assign({}, seg.band, {y, h:BAND_H})); y += BAND_H; }
    const ids = seg.ids, nIds = ids.length;
    if(!nIds) continue;
    if(layout === 'list'){
      const h = LIST_H, step = h + g.listY;
      for(let i = 0; i < nIds; i++) out.push({id:ids[i], x:0, y:y + i * step, w:WID, h});
      y += nIds * step;
    }else if(layout === 'grid'){
      cols = colCount(WID, target, gx);
      const colW = (WID - gx * (cols - 1)) / cols;
      /* 列起点用整数 colShare 累加：避免浮点 c*(colW+gx) 在 WID%cols===1 时舍入方向错位露 1px 白缝。 */
      const colX = new Int32Array(cols);
      for(let c = 1; c < cols; c++) colX[c] = colX[c - 1] + colShare(colW, cols, c - 1) + gx;
      const rowH = Math.round(colW) + mh + gy;
      for(let i = 0; i < nIds; i++){
        const c = i % cols;
        out.push({id:ids[i], x:colX[c], y:y + ((i / cols) | 0) * rowH, w:colW, cw:colW, col:c, h:rowH, thumb:colW});
      }
      y += Math.ceil(nIds / cols) * rowH;
    }else if(layout === 'justified'){
      const minH = targetH * 0.6, maxH = targetH * 1.8;
      let curIds = [], curArs = [], curLen = 0, sumAr = 0;
      const flushRow = () => {
        if(!curLen) return;
        const rh = Math.round(clamp((WID - gx * (curLen - 1)) / sumAr, minH, maxH));
        let total = gx * (curLen - 1);
        const ws = new Int32Array(curLen);
        for(let i = 0; i < curLen; i++){
          const wi = Math.round(rh * curArs[i]);
          ws[i] = wi;
          total += wi;
        }
        const fill = Math.abs(WID - total) <= 4;
        let x = 0;
        const rowH = rh + mh;
        for(let i = 0; i < curLen; i++){
          const w = (fill && i === curLen - 1) ? Math.max(1, WID - x) : ws[i];
          out.push({id:curIds[i], x, y, w, h:rowH, thumb:rh});
          x += w + gx;
        }
        if(curLen > cols) cols = curLen;
        y += rowH + gy;
        curLen = 0; sumAr = 0;
      };
      for(let i = 0; i < nIds; i++){
        const id = ids[i], it = items.get(id); if(!it) continue;
        const ar = aspectOf(it);
        curIds[curLen] = id; curArs[curLen] = ar; curLen++; sumAr += ar;
        if(sumAr * targetH + gx * (curLen - 1) >= WID) flushRow();
      }
      flushRow();
    }else{ // masonry（默认）
      cols = colCount(WID, target, gx);
      const colW = (WID - gx * (cols - 1)) / cols;
      /* 列起点与 colShare 整数宽度同源累加，任何宽度 / 列数下 0 间距严丝合缝 */
      const colX = new Int32Array(cols);
      for(let c = 1; c < cols; c++) colX[c] = colX[c - 1] + colShare(colW, cols, c - 1) + gx;
      const hs = new Float64Array(cols);
      const stepBase = mh + gy;
      for(let i = 0; i < nIds; i++){
        const id = ids[i], it = items.get(id); if(!it) continue;
        const th = Math.round(wallThumbHeight(W, it, colW));
        let c = 0, minV = hs[0];
        for(let j = 1; j < cols; j++) if(hs[j] < minV - 0.5){ c = j; minV = hs[j]; }
        out.push({id, x:colX[c], y:y + hs[c], w:colW, cw:colW, col:c, h:th + mh, thumb:th});
        hs[c] += th + stepBase;
      }
      let maxH = 0;
      for(let j = 0; j < cols; j++) if(hs[j] > maxH) maxH = hs[j];
      y += maxH;
    }
  }
  return {place:out, bands:bandOut, height:y, cols, buckets:wallBuildBuckets(out)};
}
/* ---- 虚拟滚动 --------------------------------------------------------------
   布局引擎算出绝对坐标与空间桶索引后，滚动每帧只处理「视口 ± 自适应缓冲区」：
   1) 空间分桶查询：O(可见卡片数)，万级与十万级图库帧耗时一致；
   2) 布局代际守卫 W._layoutVer：纯滚动期间已挂载卡片位置不变，跳过全部 DOM style 写入；
   3) 先回收离屏卡再挂载新卡：当帧直接从 CARD_POOL 复用节点，零 DOM 增长与零 innerHTML 解析；
   4) 极速甩滚节流（>3200px/s）：内存池与图集仍 0ms 瞬显，新图延迟 50ms 待停稳优先拉视口内。 */
const OVERSCAN = 700;
function wallOverscan(W){
  if(W.layout === 'list') return 720;
  /* 按列数动态预算 3~6 行（总计 ~72 张/侧上限），保底 520px、封顶 1150px：
     确保常规滚轮/触控板滑动与合成线程超前滚动永不追上未挂载区，且新卡在入屏前早已完成解码。 */
  const cols = Math.max(1, W.cols || 1);
  const avgRowH = Math.max(84, W.zoom * 1.25 + wallMetaHeight(W) + (W.gaps ? W.gaps.gapY : 0));
  const rows = Math.max(3, Math.floor(72 / cols));
  return clamp(Math.round(rows * avgRowH), 520, 1150);
}
function wallPlaceCard(W, el, p){
  const rx = Math.round(p.x), ry = Math.round(p.y);
  if(el._x !== rx || el._y !== ry){
    el._x = rx; el._y = ry;
    /* 用 2D translate 替代 translate3d：避免百卡同屏创建 200 个独立 GPU 合成层导致
       上边界 GPU 瓦片淘汰白闪与 1px 描边/圆角四边亚像素抖动。 */
    el.style.transform = `translate(${rx}px,${ry}px)`;
  }
  el._h = p.h;
  let sizeChanged = false;
  if(W.layout === 'list'){
    if(el._w !== '100%'){ el._w = '100%'; el.style.width = '100%'; sizeChanged = true; }
  }else{
    const wPx = (p.col === undefined ? Math.round(p.w) : colShare(p.cw, W.cols, p.col)) + 'px';
    if(el._w !== wPx){ el._w = wPx; el.style.width = wPx; sizeChanged = true; }
    const thPx = Math.round(p.thumb);
    if(el._th !== thPx){
      el._th = thPx;
      sizeChanged = true;
      const th = el._r ? el._r.th : el.querySelector('.thumb');
      if(th) th.style.height = thPx + 'px';
    }
    const isMini = p.w < 58 || p.thumb < 30;
    if(el._mini !== isMini){
      el._mini = isMini;
      el.classList.toggle('mini', isMini);
    }
    /* 卡片尺寸变化时原地同步内嵌 .thcv 或图集背景，杜绝缩放/收放侧栏后残留旧比例底边 */
    if(sizeChanged){
      if(el._thcvOn){
        wallDrawCardCanvas(W, el, p.id, p, false);
      }else if(el._atlasBg && W.opts.atlas && typeof ATLAS !== 'undefined' && ATLAS.enabled()){
        ATLAS.decorate(el, p.id, p, true);
      }
    }
  }
  el._lv = W._layoutVer;
}
/* ---- GPU 快速拖拽画布层（极速拖动右侧滚动滑块专用）-------------------------
   常规滚动 / 滑轮滚动 / 静止态 100% 使用真实语义 DOM 卡片；
   只有当用户按住右侧滑块暴力拖拽（连续 ≥2 帧单帧跨度 >0.65 屏或速度 >4500px/s）时，
   临时切入 GPU 2D <canvas> 直绘已解码的 w=160 图集与 IMG_POOL 位图：
     - 拖拽期间零 DOM 节点增删、零 RecalcStyle、零 Layout、零中止单张请求风暴；
     - 图片墙 220 张/帧耗时从 108ms 降至 ~1ms（稳锁 140~160fps）；
     - 指针松手（pointerup，0ms）或停顿 90ms 后同帧无缝交还真实 DOM，零白屏、零闪烁。 */
let _SCRUB_CANVAS = null, _SCRUB_CTX = null;
/* 拖拽画布高清 GPU ImageBitmap 池（w=320/640，LRU 320 张上限，淘汰/离页主动 close() 释放显存）：
   1) 已看过的卡片重拖回来 0ms 直绘全分辨高清图，绝不倒退回糊图；
   2) 慢拖扫视 / 减速停手 25ms 内直接在画布上流式补齐视口内高清图并预热 HTTP 缓存，松手零跳变。 */
const HI_BMP_POOL = new Map();
const HI_BMP_MAX = 320;
const HI_BMP_INFLIGHT = new Set();
function clearHiBmpPool(){
  HI_BMP_POOL.forEach(entry => {
    if(entry && entry.bmp && entry.bmp.close){ try{ entry.bmp.close(); }catch(_){} }
  });
  HI_BMP_POOL.clear();
}
if(typeof window !== 'undefined') window.addEventListener('pagehide', clearHiBmpPool);
function trimHiBmpPool(){
  while(HI_BMP_POOL.size > HI_BMP_MAX){
    const oldK = HI_BMP_POOL.keys().next().value;
    const old = HI_BMP_POOL.get(oldK);
    if(old && old.bmp && old.bmp.close){ try{ old.bmp.close(); }catch(_){} }
    HI_BMP_POOL.delete(oldK);
  }
}
function getHiBmp(id, w){
  const e = HI_BMP_POOL.get(id);
  if(!e || e.w !== w) return null;
  HI_BMP_POOL.delete(id);
  HI_BMP_POOL.set(id, e);
  return e.bmp;
}
function wallStreamScrubHiRes(W, vis){
  if(!vis || !vis.length || vis.length > 28) return;
  if(typeof ATLAS !== 'undefined' && ATLAS.isFullRes()) return;
  if(typeof createImageBitmap !== 'function') return;
  const w = W.layout === 'list' ? 160 : W.thumbW;
  for(let i = 0, n = vis.length; i < n && HI_BMP_INFLIGHT.size < 6; i++){
    const id = vis[i].id;
    const it = W.items.get(id);
    if(!it || isText(it) || !(it.hasThumb || isImgExt(extOf(it)))) continue;
    if(getHiBmp(id, w)) continue;
    const pim = IMG_POOL.get(id);
    if(pim && pim.complete && pim.naturalWidth > 0) continue;
    const key = id + '@' + w;
    if(HI_BMP_INFLIGHT.has(key)) continue;
    HI_BMP_INFLIGHT.add(key);
    fetch(thumbURL(id, w)).then(r => r.ok ? r.blob() : null)
      .then(blob => blob ? createImageBitmap(blob) : null)
      .then(bmp => {
        if(!bmp) return;
        const prev = HI_BMP_POOL.get(id);
        if(prev && prev.bmp && prev.bmp.close){ try{ prev.bmp.close(); }catch(_){} }
        HI_BMP_POOL.delete(id);
        HI_BMP_POOL.set(id, { bmp, w });
        trimHiBmpPool();
        if(W._scrubActive) wallRepaintScrub(W);
      }).catch(() => {}).finally(() => { HI_BMP_INFLIGHT.delete(key); });
  }
}
function wallDrawCardCanvas(W, el, id, p, forceRedraw){
  const r = el && el._r;
  if(!r || r.isList || !r.th) return false;
  const thumbW = W.thumbW;
  const fullAtlas = typeof ATLAS !== 'undefined' && ATLAS.isFullRes();
  let srcImg = null, sx = 0, sy = 0, sw = 0, sh = 0, srcTier = 0;
  if(!fullAtlas){
    const hbmp = getHiBmp(id, thumbW);
    if(hbmp){ srcImg = hbmp; sw = hbmp.width; sh = hbmp.height; srcTier = thumbW; }
  }
  if(!srcImg && typeof ATLAS !== 'undefined' && ATLAS.enabled()){
    const sp = ATLAS.spriteOf(id);
    if(sp){
      srcImg = sp.img;
      const scX = sp.scaleX || 1, scY = sp.scaleY || 1;
      sx = sp.cell.x * scX; sy = sp.cell.y * scY; sw = sp.cell.w * scX; sh = sp.cell.h * scY;
      srcTier = ATLAS.tier || 160;
    }
  }
  if(!srcImg || sw <= 0 || sh <= 0) return false;
  const dw = p ? (p.col === undefined ? Math.round(p.w) : colShare(p.cw, W.cols, p.col)) : (parseFloat(el._w) || 0);
  const dh = p ? Math.round(p.thumb) : (el._th || 0);
  if(!dw || !dh) return false;

  /* 严格按等比 cover 裁切并夹紧在源图块边界内，杜绝越界采样邻格/底色黑边 */
  const scale = Math.max(dw / sw, dh / sh);
  const cwSrc = Math.min(sw, dw / scale);
  const chSrc = Math.min(sh, dh / scale);
  const cxSrc = sx + (sw - cwSrc) * 0.5;
  const cySrc = sy + (sh - chSrc) * 0.5;
  const boxAr = dw / dh;

  /* 同卡、同档位及以上、且宽高比一致（如缩放/收放侧栏仅等比变大小）：复用现有全分辨画布，
     交给 CSS width:100%;height:100% 零开销平滑缩放，零重绘、零缩放跳变、零底边残留。 */
  if(!forceRedraw && el._thcvOn && el._thcvId === id && (el._thcvTier || 0) >= srcTier
     && (el._thcvDpr || 1) === (window.devicePixelRatio || 1)
     && Math.abs((el._thcvAr || 0) - boxAr) < 0.012 && r.thcv && r.thcv.style.display === 'block'){
    return true;
  }

  /* 缓冲尺寸严格保持 dw:dh 同比例且不超过源图分辨率（消除 384x384 方画布各向异性拉伸导致的
     位移/缩放跳变，同时保持在 Chromium 256x256 独立 GPU 合成层阈值下，消除四边闪烁）。 */
  const rawDpr = window.devicePixelRatio || 1;
  const dpr = Math.min(2, rawDpr);
  const maxLong = srcTier > 160 ? Math.min(480, Math.round(Math.max(dw, dh) * dpr)) : 320;
  const srcScale = Math.min(1, maxLong / Math.max(1, cwSrc, chSrc));
  const pw = Math.max(1, Math.round(cwSrc * srcScale));
  const ph = Math.max(1, Math.round(chSrc * srcScale));

  let cv = r.thcv, ctx = r.thctx;
  if(!cv){
    cv = document.createElement('canvas');
    cv.className = 'thcv';
    cv.width = pw; cv.height = ph;
    cv.setAttribute('aria-hidden', 'true');
    ctx = cv.getContext('2d', { alpha: false });
    r.thcv = cv; r.thctx = ctx;
    r.th.insertBefore(cv, r.th.firstChild);
  }else{
    if(cv.width !== pw) cv.width = pw;
    if(cv.height !== ph) cv.height = ph;
  }
  if(!ctx) return false;
  if(el._thcvHideRaf){ cancelAnimationFrame(el._thcvHideRaf); el._thcvHideRaf = 0; }
  ctx.imageSmoothingEnabled = true;
  ctx.imageSmoothingQuality = W._fastScroll ? 'low' : 'high';
  ctx.drawImage(srcImg, cxSrc, cySrc, cwSrc, chSrc, 0, 0, pw, ph);
  if(cv.style.display !== 'block') cv.style.display = 'block';
  el._thcvOn = true;
  el._thcvId = id;
  el._thcvAr = boxAr;
  el._thcvTier = srcTier;
  el._thcvDpr = rawDpr;
  if(r.ph) r.ph.style.display = 'none';
  return true;
}
function wallHideCardCanvas(el){
  if(el && el._thcvHideRaf){ cancelAnimationFrame(el._thcvHideRaf); el._thcvHideRaf = 0; }
  const r = el && el._r;
  if(r && r.thcv && r.thcv.style.display !== 'none') r.thcv.style.display = 'none';
  if(el){
    el._thcvOn = false;
    el._thcvId = null;
    el._thcvAr = 0;
    el._thcvTier = 0;
    if(!el._atlasBg) el._atlas = false;
  }
}
function ensureScrubCanvas(){
  if(!_SCRUB_CANVAS){
    _SCRUB_CANVAS = document.createElement('canvas');
    _SCRUB_CANVAS.id = 'scrubCanvas';
    _SCRUB_CANVAS.setAttribute('aria-hidden', 'true');
    _SCRUB_CANVAS.style.cssText = 'position:fixed;pointer-events:none;z-index:4;display:none;border-radius:var(--r4)';
    document.body.appendChild(_SCRUB_CANVAS);
    /* 严禁 desynchronized:true：Windows 真实 GPU 合成下会绕过 VSync 走前置叠加层导致 1 帧撕裂闪烁 */
    _SCRUB_CTX = _SCRUB_CANVAS.getContext('2d', { alpha: true });
  }
  return _SCRUB_CANVAS;
}
function _clearRevealWait(W){
  if(W._revealTimer){ clearTimeout(W._revealTimer); W._revealTimer = 0; }
  if(W._revealRaf){ cancelAnimationFrame(W._revealRaf); W._revealRaf = 0; }
  W._revealCheck = null;
}
function wallHideScrubCanvas(W){
  _clearRevealWait(W);
  if(W._hiStreamTimer){ clearTimeout(W._hiStreamTimer); W._hiStreamTimer = 0; }
  W._scrubActive = false;
  W._scrubGeo = null;
  W._scrubStats = null;
  W._scrubLastVis = null;
  W._scrubRepaintPending = false;
  const host = wallHost(W);
  if(host && host.style.visibility === 'hidden') host.style.visibility = '';
  if(_SCRUB_CANVAS && _SCRUB_CANVAS.style.display !== 'none') _SCRUB_CANVAS.style.display = 'none';
}
function wallRevealDomNow(W){
  _clearRevealWait(W);
  if(W._hiStreamTimer){ clearTimeout(W._hiStreamTimer); W._hiStreamTimer = 0; }
  /* 若仍有超慢冷图（如现生成 w=640）未完成，切换前先按精确等比用内嵌 .thcv 垫底，杜绝白卡 */
  if(W.opts.atlas && typeof ATLAS !== 'undefined' && ATLAS.enabled()){
    for(const [id, el] of W.cards){
      if(el._atlasGrace){
        el._atlasGrace = false;
        if(el._atlasTimer){ clearTimeout(el._atlasTimer); el._atlasTimer = 0; }
        ATLAS.decorate(el, id, null, true);
      }
    }
  }
  const host = wallHost(W);
  if(host && host.style.visibility === 'hidden') host.style.visibility = '';
  if(_SCRUB_CANVAS && _SCRUB_CANVAS.style.display !== 'none') _SCRUB_CANVAS.style.display = 'none';
  W._scrubActive = false;
  W._scrubGeo = null;
  W._scrubStats = null;
  W._scrubLastVis = null;
  W._scrubRepaintPending = false;
}
function wallEndScrub(W){
  if(W._fetchTimer){ clearTimeout(W._fetchTimer); W._fetchTimer = 0; }
  _clearRevealWait(W);
  if(W._hiStreamTimer){ clearTimeout(W._hiStreamTimer); W._hiStreamTimer = 0; }
  const wasScrub = W._scrubActive;
  const wasShrunk = W._shrunkOv;
  W._scrubActive = false;
  W._scrubStreak = 0;
  W._fastScroll = false;
  W._shrunkOv = false;
  W._renderedSt = -1;
  const sc = wallSc(W);
  if(sc){
    W._lastScrollTop = sc.scrollTop;
    W._lastScrollT = 0;
  }
  W._suppressScrubUntil = performance.now() + 120;
  if(wasScrub){
    /* 先在画布背后挂载落点真实 DOM（含同步绘制的 .thcv）并发起视口内高清图加载 */
    wallRenderWindow(W, false, true);
    wallFlushDeferredImgs(W);
    const fullAtlas = W.opts.atlas && typeof ATLAS !== 'undefined' && ATLAS.isFullRes();
    if(!sc){
      wallRevealDomNow(W);
      return;
    }
    if(fullAtlas){
      /* 图片墙全图集模式：DOM 内嵌 .thcv 已同步绘制完毕，等 1 次 vsync 提交即原子揭示 */
      W._revealRaf = requestAnimationFrame(() => { W._revealRaf = 0; wallRevealDomNow(W); });
      return;
    }
    const host = wallHost(W);
    const hostOff = host ? (host.offsetTop || 0) : 0;
    const localTop = Math.max(0, sc.scrollTop - hostOff);
    const localBot = sc.scrollTop + sc.clientHeight - hostOff;
    const countPending = () => {
      let n = 0;
      for(const el of W.cards.values()){
        const y = el._y || 0, h = el._h || 0;
        if(y + h < localTop || y > localBot) continue;
        const r = el._r, im = r ? r.im : null;
        if(im && !im.classList.contains('ready')) n++;
      }
      return n;
    };
    if(countPending() === 0){
      wallRevealDomNow(W);
    }else{
      /* 双缓冲原子落点：保持像素级对齐的画布最多 65ms 等视口内 w=320 高清图就绪，
         全部解码完成即同帧原子切换为 100% 清晰 DOM，杜绝松手后逐张闪烁重载。 */
      W._revealCheck = () => { if(countPending() === 0) wallRevealDomNow(W); };
      W._revealTimer = setTimeout(() => wallRevealDomNow(W), 65);
    }
    return;
  }
  if(wasShrunk) wallRenderWindow(W, false, true);
  wallFlushDeferredImgs(W);
}
function wallRepaintScrub(W){
  if(!W._scrubActive || !W._scrubLastVis || W._scrubRepaintPending) return;
  W._scrubRepaintPending = true;
  requestAnimationFrame(() => {
    W._scrubRepaintPending = false;
    if(!W._scrubActive || !W._scrubLastVis) return;
    const sc = wallSc(W), host = wallHost(W);
    if(sc && host) wallScrubDraw(W, sc, host, W._scrubLastVis, W._scrubLastSt);
  });
}
function wallScrubDraw(W, sc, host, vis, st){
  const cv = ensureScrubCanvas();
  const ctx = _SCRUB_CTX;
  if(!ctx) return false;
  if(!W._scrubActive || !W._scrubGeo){
    const sr = sc.getBoundingClientRect();
    const gr = host.getBoundingClientRect();
    const cw = Math.max(1, sc.clientWidth);
    const ch = Math.max(1, sc.clientHeight);
    const dpr = Math.min(2, window.devicePixelRatio || 1);
    const pw = Math.round(cw * dpr), ph = Math.round(ch * dpr);
    if(cv.width !== pw) cv.width = pw;
    if(cv.height !== ph) cv.height = ph;
    const cvL = sr.left, cvT = sr.top;
    cv.style.left = cvL + 'px';
    cv.style.top = cvT + 'px';
    cv.style.width = cw + 'px';
    cv.style.height = ch + 'px';
    cv.style.display = 'block';
    const cs = getComputedStyle(document.body);
    W._scrubGeo = {
      cw, ch, pw, ph, dpr,
      offX: gr.left - cvL,
      offY: (gr.top + st) - cvT,
      isWall: wallIsWall(W),
      panel2: cs.getPropertyValue('--panel-2').trim() || '#24262b',
      textCol: cs.getPropertyValue('--text').trim() || '#e4e6eb',
      text3: cs.getPropertyValue('--text-3').trim() || '#8691a6',
      cardBorder: cs.getPropertyValue('--card-border').trim() || 'rgba(255,255,255,.09)',
      overlayBg: cs.getPropertyValue('--overlay').trim() || 'rgba(10,12,18,.8)',
      onOverlay: cs.getPropertyValue('--on-overlay').trim() || '#f1f5f9',
      fontUi: cs.getPropertyValue('--font-ui').trim() || 'system-ui,sans-serif',
      rad: parseFloat(cs.getPropertyValue('--r2')) || 8,
      rad0: parseFloat(cs.getPropertyValue('--r0')) || 4,
    };
    W._scrubActive = true;
    host.style.visibility = 'hidden';
  }
  const g = W._scrubGeo;
  /* 用精确 pw/cw、ph/ch 缩放矩阵，消除 1.25x/1.5x 分屏下 Math.round(cw*dpr) 带来的全屏亚像素漂移 */
  ctx.setTransform(g.pw / g.cw, 0, 0, g.ph / g.ch, 0, 0);
  ctx.clearRect(0, 0, g.cw, g.ch);

  const hasAtlas = typeof ATLAS !== 'undefined' && ATLAS.enabled();
  const fullAtlas = hasAtlas && ATLAS.isFullRes();
  const richCard = !g.isWall && vis.length <= 36;
  const drawName = richCard && W.cardInfo.name;
  const drawSub = richCard && W.cardInfo.items.length > 0;
  const drawBadges = richCard && W.cardInfo.badges;
  const rad = g.isWall ? 0 : g.rad;
  const thumbW = W.layout === 'list' ? 160 : W.thumbW;
  let painted = 0, needAtlas = false, needHiRes = false;

  for(let i = 0, n = vis.length; i < n; i++){
    const p = vis[i];
    /* 严格与 DOM translate(Math.round(p.x), Math.round(p.y)) - sc.scrollTop 对齐，
       绝不对 p.y - st 二次取整，彻底消除高分屏 .5 滚动位上的 1 物理像素四边跳动。 */
    const dx = Math.round(p.x) + g.offX;
    const dy = Math.round(p.y) - st + g.offY;
    const dw = p.col === undefined ? Math.round(p.w) : colShare(p.cw, W.cols, p.col);
    const dh = Math.round(p.thumb);
    if(dy + p.h < -8 || dy > g.ch + 8 || dw <= 0 || dh <= 0) continue;

    let srcImg = null, sx = 0, sy = 0, sw = 0, sh = 0, isHi = false;
    /* 中大档优先使用已解码的高清 GPU HI_BMP_POOL / IMG_POOL（零降级回糊图），未命中再取 1.0x 图集 */
    if(!fullAtlas && vis.length <= 36){
      const hbmp = getHiBmp(p.id, thumbW);
      if(hbmp){
        srcImg = hbmp; sw = hbmp.width; sh = hbmp.height; isHi = true;
      }else{
        const pim = IMG_POOL.get(p.id);
        if(pim && pim.complete && pim.naturalWidth > 0){
          srcImg = pim; sw = pim.naturalWidth; sh = pim.naturalHeight; isHi = true;
        }
      }
    }
    if(!srcImg && hasAtlas){
      const sp = ATLAS.spriteOf(p.id);
      if(sp){
        srcImg = sp.img;
        const scX = sp.scaleX || 1, scY = sp.scaleY || 1;
        sx = sp.cell.x * scX; sy = sp.cell.y * scY; sw = sp.cell.w * scX; sh = sp.cell.h * scY;
        if(!fullAtlas && vis.length <= 28) needHiRes = true;
      }else{
        needAtlas = true;
        if(!fullAtlas && vis.length <= 28) needHiRes = true;
      }
    }
    if(!srcImg){
      const pim = IMG_POOL.get(p.id);
      if(pim && pim.complete && pim.naturalWidth > 0){
        srcImg = pim; sw = pim.naturalWidth; sh = pim.naturalHeight; isHi = true;
      }
    }

    if(srcImg && sw > 0 && sh > 0){
      painted++;
      /* 等比 cover 裁切并严格夹紧在源图块边界内（与 CSS object-fit:cover / .thcv 同口径） */
      const scale = Math.max(dw / sw, dh / sh);
      const cwSrc = Math.min(sw, dw / scale), chSrc = Math.min(sh, dh / scale);
      const cxSrc = sx + (sw - cwSrc) * 0.5, cySrc = sy + (sh - chSrc) * 0.5;
      if(rad > 0 && ctx.roundRect){
        ctx.save();
        ctx.beginPath();
        ctx.roundRect(dx, dy, dw, dh, rad);
        ctx.clip();
        ctx.drawImage(srcImg, cxSrc, cySrc, cwSrc, chSrc, dx, dy, dw, dh);
        ctx.restore();
      }else{
        ctx.drawImage(srcImg, cxSrc, cySrc, cwSrc, chSrc, dx, dy, dw, dh);
      }
    }else{
      const it = W.items.get(p.id);
      ctx.fillStyle = (it && phColor(it)) || g.panel2;
      if(rad > 0 && ctx.roundRect){
        ctx.beginPath(); ctx.roundRect(dx, dy, dw, dh, rad); ctx.fill();
      }else{
        ctx.fillRect(dx, dy, dw, dh);
      }
    }

    /* 还原 DOM .card .thumb::after 的 1px 内描边（--card-border），彻底消除切换瞬间四边外框闪烁 */
    if(!g.isWall && g.cardBorder){
      ctx.strokeStyle = g.cardBorder;
      ctx.lineWidth = 1;
      ctx.beginPath();
      if(rad > 0 && ctx.roundRect) ctx.roundRect(dx + 0.5, dy + 0.5, dw - 1, dh - 1, Math.max(0, rad - 0.5));
      else ctx.rect(dx + 0.5, dy + 0.5, dw - 1, dh - 1);
      ctx.stroke();
    }

    if(richCard){
      const it = W.items.get(p.id);
      if(it){
        if(drawBadges){
          const ext = extOf(it);
          if(ext && ext !== 'jpg' && ext !== 'jpeg'){
            const lbl = ext.toUpperCase();
            ctx.font = '700 10px ' + g.fontUi;
            const bw = Math.ceil(ctx.measureText(lbl).width) + 10;
            ctx.fillStyle = g.overlayBg;
            ctx.beginPath();
            if(ctx.roundRect) ctx.roundRect(dx + 6, dy + 6, bw, 18, g.rad0);
            else ctx.rect(dx + 6, dy + 6, bw, 18);
            ctx.fill();
            ctx.fillStyle = g.onOverlay;
            ctx.textAlign = 'center'; ctx.textBaseline = 'middle';
            ctx.fillText(lbl, dx + 6 + bw * 0.5, dy + 15);
          }
          if(it.duration){
            const dtxt = fmtDur(it.duration);
            ctx.font = '10px ' + g.fontUi;
            const bw = Math.ceil(ctx.measureText(dtxt).width) + 10;
            ctx.fillStyle = g.overlayBg;
            ctx.beginPath();
            if(ctx.roundRect) ctx.roundRect(dx + dw - 6 - bw, dy + dh - 6 - 15, bw, 15, g.rad0);
            else ctx.rect(dx + dw - 6 - bw, dy + dh - 6 - 15, bw, 15);
            ctx.fill();
            ctx.fillStyle = g.onOverlay;
            ctx.textAlign = 'center'; ctx.textBaseline = 'middle';
            ctx.fillText(dtxt, dx + dw - 6 - bw * 0.5, dy + dh - 13.5);
          }
        }
        let textY = dy + dh + 7;
        if(drawName && it.name){
          ctx.font = '13px ' + g.fontUi;
          ctx.fillStyle = g.textCol;
          ctx.textAlign = 'center'; ctx.textBaseline = 'top';
          const maxCh = Math.max(4, Math.floor((dw - 4) / 8.5));
          const txt = it.name.length > maxCh ? (it.name.slice(0, maxCh - 1) + '…') : it.name;
          ctx.fillText(txt, dx + dw * 0.5, textY, dw - 4);
          textY += 15;
        }
        if(drawSub){
          const parts = [];
          for(let k = 0; k < W.cardInfo.items.length; k++){
            const d = INFO_BY_KEY[W.cardInfo.items[k]];
            if(d && d.get){ const v = d.get(it); if(v) parts.push(String(v)); }
          }
          if(parts.length){
            ctx.font = '11px ' + g.fontUi;
            ctx.fillStyle = g.text3;
            ctx.textAlign = 'center'; ctx.textBaseline = 'top';
            ctx.fillText(parts.join('  '), dx + dw * 0.5, textY + 5, dw - 4);
          }
        }
      }
    }
  }
  W._scrubLastVis = vis;
  W._scrubLastSt = st;
  W._scrubStats = { vis: vis.length, painted };
  if(needAtlas && hasAtlas) ATLAS.wantForPlacements(vis);
  /* 慢拖扫视/减速阶段（<2800px/s）立刻在画布上流式补齐视口内 w=320 高清图；
     中高速拖拽阶段（>=2800px/s）发 0 请求保满帧，手速一停顿 25ms 立刻补清。 */
  if(W._hiStreamTimer){ clearTimeout(W._hiStreamTimer); W._hiStreamTimer = 0; }
  if(needHiRes){
    if(W._scrubSpeed < 2800){
      wallStreamScrubHiRes(W, vis);
    }else{
      W._hiStreamTimer = setTimeout(() => {
        W._hiStreamTimer = 0;
        if(W._scrubActive && W._scrubLastVis) wallStreamScrubHiRes(W, W._scrubLastVis);
      }, 25);
    }
  }
  return true;
}
function wallAttachAtlas(W, el, id, p, deferCard, inViewport){
  if(!W.opts.atlas || typeof ATLAS === 'undefined' || !ATLAS.enabled()) return;
  const r = el._r, im = r ? r.im : null;
  if(im && im.classList.contains('ready') && im.style.display !== 'none'){
    ATLAS._clearBg(el);
    wallHideCardCanvas(el);
    return;
  }
  if(ATLAS.isFullRes()){
    ATLAS.decorate(el, id, p, true);
    return;
  }
  const inZoom = !!(W._zoomUntil && performance.now() < W._zoomUntil);
  if(deferCard || !im || inViewport || inZoom){
    /* 卡片已落在可见视口内或正处于连续缩放期且 <img> 尚未就绪：0ms 立即用 GPU 常驻等比 .thcv 垫底，
       彻底消除旧 45ms 空白宽限窗导致的滚轮缩放与上下边界白色闪动。 */
    if(!wallDrawCardCanvas(W, el, id, p, false)) ATLAS.decorate(el, id, p, true);
    return;
  }
  /* 离屏缓冲区卡片：在宽限窗内等高清 <img> 直接解码完再入屏；超时则静默画好 .thcv 备底。 */
  el._atlasGrace = true;
  if(el._atlasTimer) clearTimeout(el._atlasTimer);
  el._atlasTimer = setTimeout(() => {
    el._atlasTimer = 0;
    if(!el._atlasGrace || el.dataset.id !== id) return;
    el._atlasGrace = false;
    const r2 = el._r, im2 = r2 ? r2.im : null;
    if(im2 && im2.classList.contains('ready') && im2.style.display !== 'none') return;
    if(!wallDrawCardCanvas(W, el, id, null, false)) ATLAS.decorate(el, id, null, true);
  }, 45);
}
const _endThumbScrub = () => {
  const wasThumb = LIBW._thumbDragging;
  LIBW._thumbDragging = false;
  if(LIBW._scrubActive || LIBW._shrunkOv || wasThumb) wallEndScrub(LIBW);
};
window.addEventListener('pointerup', _endThumbScrub, {passive:true});
window.addEventListener('mouseup', _endThumbScrub, {passive:true});
window.addEventListener('blur', _endThumbScrub, {passive:true});
window.addEventListener('mousemove', e => {
  /* 原生滚动条在某些平台会吞掉 mouseup：只要鼠标移动且左键已松开（buttons & 1 === 0），立刻解除锁定 */
  if(LIBW._thumbDragging && (e.buttons & 1) === 0) _endThumbScrub();
}, {passive:true});

function wallRenderWindow(W, force, noScrub){
  const sc = wallSc(W); if(!sc || !W.place) return;
  const host = wallHost(W); if(!host) return;
  const st = sc.scrollTop;
  const viewH = sc.clientHeight;
  if(!force && W._renderedSt === st && W._renderedLv === W._layoutVer && W._renderedH === viewH){
    return;
  }
  if(force){
    if(W._scrubActive || W._revealTimer || W._revealRaf) wallHideScrubCanvas(W);
    for(const [id, el] of W.cards) wallRecycleCard(W, id, el);
    W.cards.clear();
    W._rovingEl = null;
    W._shrunkOv = false;
    W._scrubStreak = 0;
  }
  if(W._bucketsPlace !== W.place){
    W._buckets = wallBuildBuckets(W.place);
    W._bucketsPlace = W.place;
  }
  const hostOff = host.offsetTop || 0;
  const localTop = Math.max(0, st - hostOff);
  const localBot = st + viewH - hostOff;
  const now = performance.now();
  const dt = now - (W._lastScrollT || 0);
  const prevSt = W._lastScrollTop || 0;
  const jump = Math.abs(st - prevSt);
  const dir = st !== prevSt ? (st > prevSt ? 1 : -1) : (W._lastDir || 1);
  if(st !== prevSt) W._lastDir = dir;
  const suppressScrub = !!(force || noScrub || now < (W._suppressScrubUntil || 0));
  /* 限制最小 dt>=16ms，防止 120Hz/144Hz 或浏览器滚轮合批微抖动（dt=4ms）把普通小步滚动误算成极速 */
  const speed = (!suppressScrub && W._lastScrollT && dt > 0 && dt < 220) ? jump * (1000 / Math.max(16, dt)) : 0;
  const thumbDrag = !suppressScrub && !!W._thumbDragging;
  /* 仅真正拖滑块、单帧跨 1.35 屏大跳或持续 >14000px/s（且单步 >=320px）的暴力狂甩才进 scrub 通道；
     常规与快速滚轮连滑全程保留完整 overscan 与预解码直出，绝不塌缩缓冲区或误卸载相邻卡片。 */
  const bigJump = !suppressScrub && jump > Math.max(viewH * 1.35, 1100);
  const fastSpeed = !suppressScrub && W._lastScrollT && dt < 180 && jump >= 320 && speed > 14000;
  const fastJump = bigJump || fastSpeed;
  const hasReveal = !!(W._revealTimer || W._revealRaf);
  const keepScrub = !suppressScrub && (W._scrubActive || hasReveal) && (thumbDrag || (dt < 160 && jump > 0));
  const scrubbing = !suppressScrub && ((thumbDrag && jump > 16) || fastJump || keepScrub);
  if(scrubbing) W._scrubStreak = (W._scrubStreak || 0) + 1;
  else W._scrubStreak = 0;

  W._lastScrollTop = st;
  W._lastScrollT = now;
  W._scrubSpeed = speed;
  W._fastScroll = scrubbing;
  W._renderedSt = st;
  W._renderedLv = W._layoutVer;
  W._renderedH = viewH;

  /* 拖动右侧滑块、单帧跨屏大跳或连续极速跨屏且为主库网格视图：锁定 GPU <canvas> 直绘通道 */
  const canCanvasScrub = scrubbing && (thumbDrag || bigJump || W._scrubActive || hasReveal || W._scrubStreak >= 2)
    && W.opts.atlas && W.layout !== 'list';
  if(hasReveal){
    _clearRevealWait(W);
    if(!canCanvasScrub) wallRevealDomNow(W);
  }
  const baseOv = wallOverscan(W);
  /* 仅高密图墙真正走 #scrubCanvas 通道（>=8 列或已激活）时收紧至 32px；
     真实 DOM 留屏场景（中大缩放）至少保留 >=240px 缓冲，杜绝合成线程超前滚动露出空帧。 */
  const likelyOverlay = W._scrubActive || (canCanvasScrub && (W.cols || 1) >= 8);
  const ov = likelyOverlay ? Math.max(32, hostOff + 16)
    : (scrubbing ? Math.min(baseOv, Math.max(240, hostOff + 48)) : baseOv);
  W._shrunkOv = ov < baseOv;
  const from = Math.max(0, localTop - ov);
  const to   = localBot + ov;
  const keep = W._keep;
  keep.clear();
  const vis = [];
  const buckets = W._buckets;
  if(buckets && buckets.length){
    const b0 = from > 0 ? ((from / BUCKET_H) | 0) : 0;
    const b1 = Math.min(buckets.length - 1, to > 0 ? ((to / BUCKET_H) | 0) : 0);
    const stamp = ++_VIS_STAMP;
    const place = W.place;
    for(let b = b0; b <= b1; b++){
      const arr = buckets[b];
      if(!arr) continue;
      for(let i = 0, len = arr.length; i < len; i++){
        const p = place[arr[i]];
        if(p._vs === stamp) continue;
        p._vs = stamp;
        if(p.y + p.h < from || p.y > to) continue;
        keep.add(p.id);
        vis.push(p);
      }
    }
  }

  /* 高密度图片墙（>64 张同屏，带滞回锁定 W._scrubActive 防止在阈值附近来回闪切）才切入 #scrubCanvas；
     常态/中大网格全程保留真实 DOM 卡片与等比 .thcv，外浮影/1px 描边/圆角永不切换。 */
  const useOverlayScrub = canCanvasScrub && (W._scrubActive || vis.length > 64);
  if(useOverlayScrub && wallScrubDraw(W, sc, host, vis, st)){
    if(W._fetchTimer) clearTimeout(W._fetchTimer);
    W._fetchTimer = setTimeout(() => wallEndScrub(W), thumbDrag ? 85 : 65);
    return;
  }
  if(W._scrubActive) wallHideScrubCanvas(W);

  /* 原地槽位复用（零 remove / 零 appendChild）：把离屏卡片按同结构与同 mini 档位直接重绑定给新入屏条目 */
  const curPk = wallPoolKey(W);
  const dropNorm = [], dropMini = [], dropOther = [];
  if(W.cards.size){
    for(const [id, el] of W.cards){
      if(keep.has(id)) continue;
      const r = el._r;
      const canInPlace = el._pk === curPk && !(r && r.nm && r.nm.firstElementChild);
      if(!canInPlace) dropOther.push([id, el]);
      else if(el._mini) dropMini.push([id, el]);
      else dropNorm.push([id, el]);
    }
    for(let i = 0; i < dropOther.length; i++){
      wallRecycleCard(W, dropOther[i][0], dropOther[i][1]);
      W.cards.delete(dropOther[i][0]);
    }
  }

  const lver = W._layoutVer;
  const useAtlas = !!(W.opts.atlas && typeof ATLAS !== 'undefined');
  const thumbW = W.layout === 'list' ? 160 : W.thumbW;
  /* 慢拖滚动条（<2400px/s）照常直接流式出高清图，避免拖完松手整屏闪切 */
  const deferCard = scrubbing && (!thumbDrag || speed >= 2400);
  let frag = null, hasDeferred = false;
  const mountVis = [], mountAhead = [], mountBehind = [];
  for(let i = 0, n = vis.length; i < n; i++){
    const p = vis[i];
    const inVis = (p.y + p.h >= localTop && p.y <= localBot);
    const el = W.cards.get(p.id);
    if(el){
      if(el._lv !== lver) wallPlaceCard(W, el, p);
      if(!deferCard && el._deferIt) attachThumb(el, el._deferIt, thumbW, false, false);
      /* 原本在离屏缓冲区处于宽限窗的卡片刚滚入可见视口且 <img> 仍未就绪：立刻补绘 .thcv 消除白闪 */
      if(inVis && el._atlasGrace){
        const r = el._r, im = r ? r.im : null;
        if(!(im && im.classList.contains('ready') && im.style.display !== 'none')){
          el._atlasGrace = false;
          if(el._atlasTimer){ clearTimeout(el._atlasTimer); el._atlasTimer = 0; }
          if(!wallDrawCardCanvas(W, el, p.id, p, false) && useAtlas) ATLAS.decorate(el, p.id, p, true);
        }
      }
      continue;
    }
    if(inVis) mountVis.push(p);
    else if((dir >= 0) ? (p.y > localBot) : (p.y + p.h < localTop)) mountAhead.push(p);
    else mountBehind.push(p);
  }
  /* 优先挂载可见视口卡片，其次紧贴滚动方向前沿的缓冲卡（上滚反转使最靠近顶边的先取图），
     杜绝 6 条 HTTP/1.1 连接被远离视口的缓冲卡占满而让新入屏卡片落入 .thcv 闪切。 */
  if(dir < 0 && mountAhead.length > 1) mountAhead.reverse();
  const mountOne = (p, inVis) => {
    const it = W.items.get(p.id); if(!it) return;
    const wantMini = W.layout !== 'list' && (p.w < 58 || p.thumb < 30);
    let slot = null;
    if(wantMini) slot = dropMini.length ? dropMini.pop() : (dropNorm.length ? dropNorm.pop() : null);
    else slot = dropNorm.length ? dropNorm.pop() : (dropMini.length ? dropMini.pop() : null);
    let el;
    if(slot){
      W.cards.delete(slot[0]);
      el = slot[1];
      wallCleanCard(W, slot[0], el);
      wallBindCard(W, el, it, deferCard);
      W.cards.set(p.id, el);
      wallPlaceCard(W, el, p);
      if(useAtlas) wallAttachAtlas(W, el, p.id, p, deferCard, inVis);
      if(deferCard && el._deferIt) hasDeferred = true;
    }else{
      el = wallAcquireCard(W, it, deferCard);
      W.cards.set(p.id, el);
      wallPlaceCard(W, el, p);
      if(useAtlas) wallAttachAtlas(W, el, p.id, p, deferCard, inVis);
      if(deferCard && el._deferIt) hasDeferred = true;
      if(!frag) frag = document.createDocumentFragment();
      frag.appendChild(el);
    }
  };
  for(let i = 0; i < mountVis.length; i++) mountOne(mountVis[i], true);
  for(let i = 0; i < mountAhead.length; i++) mountOne(mountAhead[i], false);
  for(let i = 0; i < mountBehind.length; i++) mountOne(mountBehind[i], false);
  /* 多余未配对的离屏卡片归还 CARD_POOL */
  for(let i = 0; i < dropNorm.length; i++){ wallRecycleCard(W, dropNorm[i][0], dropNorm[i][1]); W.cards.delete(dropNorm[i][0]); }
  for(let i = 0; i < dropMini.length; i++){ wallRecycleCard(W, dropMini[i][0], dropMini[i][1]); W.cards.delete(dropMini[i][0]); }
  if(frag) host.appendChild(frag);

  if(hasDeferred || scrubbing){
    if(W._fetchTimer) clearTimeout(W._fetchTimer);
    W._fetchTimer = setTimeout(() => wallEndScrub(W), thumbDrag ? 60 : 45);
  }else if(W._fetchTimer){
    clearTimeout(W._fetchTimer);
    W._fetchTimer = 0;
    wallFlushDeferredImgs(W);
  }

  wallSyncCardRoving(W);
  wallRenderBands(W);
  if(useAtlas) ATLAS.sync();
  /* 正常/滑轮滚动期自泵式离屏双向预解码，确保新入屏卡片早已在 IMG_POOL 中完成解码 */
  if(!scrubbing) wallSchedulePrefetch(W);
}
/* 组标题带（差量复用）：不再每滚动帧整片销毁与 innerHTML 重建，只增删进出视口的分组条
   并原地更新吸顶条坐标。 */
function wallMakeBandEl(b, y, cls){
  const el = document.createElement('div');
  el.className = 'gband' + (cls ? ' ' + cls : '');
  const ry = Math.round(y);
  el._y = ry; el._label = b.label; el._count = b.count || 0;
  el.style.transform = `translate(0,${ry}px)`;
  const gname = document.createElement('span');
  gname.className = 'gname'; gname.textContent = b.label;
  el.appendChild(gname);
  const gcount = document.createElement('span');
  gcount.className = 'gcount';
  gcount.textContent = b.count ? (b.count + ' 项') : '';
  gcount.style.display = b.count ? '' : 'none';
  el.appendChild(gcount);
  el._gn = gname; el._gc = gcount;
  return el;
}
const _BAND_KEEP = new Set();
function _bandLastLe(bands, yVal){
  let lo = 0, hi = bands.length - 1, ans = -1;
  while(lo <= hi){
    const mid = (lo + hi) >> 1;
    if(bands[mid].y <= yVal){ ans = mid; lo = mid + 1; }
    else hi = mid - 1;
  }
  return ans;
}
function wallRenderBands(W){
  if(!W.bands || !W.bands.length){
    if(W.bandEls.size){
      for(const el of W.bandEls.values()) el.remove();
      W.bandEls.clear();
      W._pinEl = null; W._pinKey = null;
    }
    return;
  }
  const sc = wallSc(W); if(!sc) return;
  const host = wallHost(W); if(!host) return;
  const ov = wallOverscan(W);
  const hostOff = host.offsetTop || 0;
  const localSt = Math.max(0, sc.scrollTop - hostOff);
  const from = localSt - ov, to = localSt + sc.clientHeight + ov;
  const bands = W.bands;
  const keep = _BAND_KEEP;
  keep.clear();
  let frag = null;
  let start = _bandLastLe(bands, from);
  while(start > 0 && bands[start - 1].y + bands[start - 1].h >= from) start--;
  if(start < 0) start = 0;
  for(let i = start; i < bands.length; i++){
    const b = bands[i];
    if(b.y > to) break;
    if(b.y + b.h < from) continue;
    const key = b.key;
    keep.add(key);
    let el = W.bandEls.get(key);
    const ry = Math.round(b.y);
    if(!el){
      el = wallMakeBandEl(b, ry, '');
      W.bandEls.set(key, el);
      if(!frag) frag = document.createDocumentFragment();
      frag.appendChild(el);
    }else{
      if(el._y !== ry){ el._y = ry; el.style.transform = `translate(0,${ry}px)`; }
      if(el._label !== b.label){ el._label = b.label; el._gn.textContent = b.label; }
      const cnt = b.count || 0;
      if(el._count !== cnt){
        el._count = cnt;
        el._gc.textContent = cnt ? (cnt + ' 项') : '';
        el._gc.style.display = cnt ? '' : 'none';
      }
    }
  }
  const curIdx = _bandLastLe(bands, localSt);
  const cur = curIdx >= 0 ? bands[curIdx] : null;
  if(cur && cur.y + cur.h < localSt){
    keep.add('__pin__');
    const ry = Math.round(localSt);
    let pin = W.bandEls.get('__pin__');
    if(!pin){
      pin = wallMakeBandEl(cur, ry, 'pinned');
      W.bandEls.set('__pin__', pin);
      if(!frag) frag = document.createDocumentFragment();
      frag.appendChild(pin);
    }else{
      if(pin._y !== ry){ pin._y = ry; pin.style.transform = `translate(0,${ry}px)`; }
      if(pin._label !== cur.label){ pin._label = cur.label; pin._gn.textContent = cur.label; }
      const cnt = cur.count || 0;
      if(pin._count !== cnt){
        pin._count = cnt;
        pin._gc.textContent = cnt ? (cnt + ' 项') : '';
        pin._gc.style.display = cnt ? '' : 'none';
      }
    }
  }
  W.bandEls.forEach((el, k) => {
    if(!keep.has(k)){ el.remove(); W.bandEls.delete(k); }
  });
  if(frag) host.appendChild(frag);
}
/* 列表布局的列头：回答「右边那串数字是什么、现在按哪一列在排」。列宽不在这里写 ——
   列头与卡片行共用 cards.css 的 --lc-* 和 .card.row 那一套列定义，所以逐列对齐。
   排序字段映射到列头：btime / mtime 在行内没有对应的列，此时不高亮任何列、也不出箭头。 */
const HEAD_COL = {name:'name', star:'st', px:'dims', size:'sz', duration:'dur', ext:'ext'};
/* 列表列开关：把「被关掉的列」写到各墙宿主与 #listHead 的 data-lc 上（空格分隔的 key 串），
   逐列隐藏交给 cards.css 的属性选择器。挂在两个容器上而不是逐格改 style —— 卡片行会被
   反复重建（reflow），重建后样式必须自动跟上；列头与卡片行也共用同一份判定，不会漂移。
   data-lc 在别的布局里留着也无害：那些选择器只在 .card.row 与 #listHead 里命中。 */
function applyListCols(){
  const off = LIST_COL_KEYS.filter(k => state.listCols.indexOf(k) < 0).join(' ');
  /* 库视图的宿主 + 每一面登记过的墙（#ppdWall）：列开关是纯 CSS 的属性选择器，
     宿主上没写 data-lc 的那一面就永远显示全部列（#grid 由 WALLS[0] 覆盖）。 */
  for(const W of WALLS){ const g = wallHost(W); if(g) g.dataset.lc = off; }
  const el = $('#listHead'); if(el) el.dataset.lc = off;
}
/* 列表列的开关入口：布局面板的 chip 与 Ctrl+Alt+4…8 共用这一条路径（改 state → 刷 data-lc → 落盘）。
   纯 CSS 生效，不重建卡片；顺序一律经 listColsFrom 收口，所以列顺序永远等于 LIST_COLS 的表内顺序。 */
function toggleListCol(k){
  const cur = state.listCols;
  state.listCols = listColsFrom(cur.indexOf(k) >= 0 ? cur.filter(x => x !== k) : cur.concat([k]));
  applyListCols();
  savePrefs();
}
function syncListHead(){
  applyListCols();                       // 列开合与列头显隐无关，先刷（早退时也要生效）
  const el = $('#listHead'); if(!el) return;
  /* 空结果时也要收起：列表布局下没有卡片，列头就是一条悬空的表头（空状态那屏最明显）。 */
  const on = state.layout === 'list' && state.order.length > 0;
  el.hidden = !on;
  if(!on) return;
  const col = HEAD_COL[sortField(state.sort)];
  const up = sortDirOf(state.sort) === 'asc';
  for(const c of $$('#listHead [data-col]')){
    const hit = c.dataset.col === col;
    c.classList.toggle('on', hit);
    const ic = c.querySelector('.hicon');
    if(ic) ic.innerHTML = hit ? (up ? ICON.sortAsc : ICON.sortDesc) : '';
  }
}
/* 列头点击排序。列头带 data-col、当前排序列还挂排序箭头，看上去就是可点的控件 ——
   只高亮不响应点击等于造了个假 affordance（实测 #listHead 上原本没有任何 click 监听）。
   点当前列翻方向，点别的列换字段；字段的默认方向按语义给：名称/类型升序更自然，
   时间/尺寸/体积这类数值降序更自然。 */
const HEAD_FIELD = {};                     // 反查：列头 data-col → 排序字段
for(const [f, c] of Object.entries(HEAD_COL)) HEAD_FIELD[c] = f;
const HEAD_DIR = {name:'asc', ext:'asc', star:'desc', px:'desc', size:'desc', duration:'desc'};
function wireListHeadSort(){
  const el = $('#listHead'); if(!el) return;
  el.addEventListener('click', e => {
    const c = e.target.closest('[data-col]'); if(!c) return;
    const f = HEAD_FIELD[c.dataset.col]; if(!f) return;
    state.sort = (sortField(state.sort) === f)
      ? f + '_' + (sortDirOf(state.sort) === 'desc' ? 'asc' : 'desc')
      : f + '_' + (HEAD_DIR[f] || 'desc');
    /* 工具栏「更多」里的排序下拉必须跟着走，否则同一份 state.sort 有两个显示源、
       下拉还停在旧字段上，看起来像点击没生效。 */
    const sel = $('#sort'); if(sel) sel.value = f;
    paintSortDir(); reload(); commitNav();
  });
}
wireListHeadSort();

/* 跨显示器拖拽（1x <-> 2x Retina）时重绘内嵌 .thcv 画布并刷新缩略图，保持锐利无糊 */
(function wireDprWatch(){
  if(typeof window === 'undefined' || !window.matchMedia) return;
  let mq = null;
  function onChange(){
    if(mq){
      if(mq.removeEventListener) mq.removeEventListener('change', onChange);
      else if(mq.removeListener) mq.removeListener(onChange);
    }
    for(const W of WALLS){
      if(!wallAlive(W)) continue;
      for(const [id, el] of W.cards){
        if(el && el._thcvOn) wallDrawCardCanvas(W, el, id, null, true);
      }
    }
    syncThumbs(true);
    listen();
  }
  function listen(){
    const dpr = window.devicePixelRatio || 1;
    mq = window.matchMedia('(resolution: ' + dpr + 'dppx)');
    if(mq.addEventListener) mq.addEventListener('change', onChange, {once:true});
    else if(mq.addListener) mq.addListener(onChange);
  }
  listen();
})();

/* 缩放换档只换缩略图且不重建卡片节点：先把新宽度的图预载并 decode() 完成，再叠在旧图顶层
   110ms 柔和平滑溶入（绝不改写可见 <img>.src），全程旧图不透明垫底，零白闪、零硬切、边缩放边变清。 */
function thumbURL(id, w){ return '/thumb/' + encodeURIComponent(id) + '?w=' + w; }
function wallSyncThumbs(W, visOnly){
  if(!W || !W.cards.size) return;
  const w = W.layout === 'list' ? 160 : W.thumbW;
  const sc = wallSc(W);
  const host = wallHost(W);
  const hostOff = host ? (host.offsetTop || 0) : 0;
  const localTop = sc ? Math.max(0, sc.scrollTop - hostOff) : 0;
  const localBot = sc ? (sc.scrollTop + sc.clientHeight - hostOff) : 1e9;
  const fullAtlas = !!(W.opts.atlas && typeof ATLAS !== 'undefined' && ATLAS.isFullRes());
  const visList = [], offList = [];
  for(const [id, el] of W.cards){
    const y = el._y || 0, h = el._h || 0;
    if(y + h >= localTop && y <= localBot) visList.push([id, el, y]);
    else if(!visOnly) offList.push([id, el]);
  }
  if(visList.length > 1) visList.sort((a, b) => a[2] - b[2]);
  const upgradeOne = (id, el, priority) => {
    const r = el._r;
    const im = r ? r.im : el.querySelector('.im');
    const it = (r && r.it) || W.items.get(id);
    if(!im){
      if(!fullAtlas && it && !isText(it) && (it.hasThumb || isImgExt(extOf(it)))){
        attachThumb(el, it, w, false, false);
      }
      return;
    }
    if(im._deferSrc){ im._deferSrc = thumbURL(id, w); return; }
    /* 只升档、不降档：已加载更高清缩略图（如 640/1280）缩小视图或收放侧栏时绝不回退重拉低档 */
    if((im._w || 0) >= w) return;
    _upgradeThumbImg(im, id, w, it, priority);
  };
  for(let i = 0; i < visList.length; i++) upgradeOne(visList[i][0], visList[i][1], true);
  if(!visOnly){
    for(let i = 0; i < offList.length; i++) upgradeOne(offList[i][0], offList[i][1], false);
  }
}
function wallAnchorOf(W, sc){
  if(!sc || sc.scrollTop <= 0 || !W.place || !W.place.length) return null;
  const host = wallHost(W);
  const hostOff = host ? (host.offsetTop || 0) : 0;
  const st = Math.max(0, sc.scrollTop - hostOff);
  const buckets = W._bucketsPlace === W.place ? W._buckets : null;
  if(buckets && buckets.length){
    const b0 = Math.min(buckets.length - 1, Math.max(0, (st / BUCKET_H) | 0));
    const b1 = Math.min(buckets.length - 1, b0 + 1);
    let best = null;
    for(let b = b0; b <= b1; b++){
      const arr = buckets[b];
      if(!arr) continue;
      for(let i = 0; i < arr.length; i++){
        const p = W.place[arr[i]];
        if(p.y + p.h >= st && (!best || p.y < best.y)) best = p;
      }
      if(best) break;
    }
    if(best) return { id: best.id, rel: clamp((st - best.y) / Math.max(1, best.h), 0, 1) };
  }
  return null;
}
function wallReflow(W, reuse, skipThumbs){
  if(W._scrubActive || W._revealTimer || W._revealRaf) wallHideScrubCanvas(W);
  W._scrubStreak = 0;
  const g = wallHost(W); if(g) g.dataset.layout = W.layout;
  if(g) g.classList.toggle('wall', W.layout !== 'list' && wallIsWall(W));
  if(W.opts.listChrome) syncListHead();
  W._lastGridW = wallGridW(W);
  if(!W.order.length){
    W.bands = []; wallRenderBands(W);
    W._buckets = null; W._bucketsPlace = null;
    if(g) g.style.height = '0px'; return;
  }
  const sc = wallSc(W);
  const hostOff = g ? (g.offsetTop || 0) : 0;
  const anchor = reuse ? wallAnchorOf(W, sc) : null;
  const {place, bands, height, cols, buckets} = wallComputeLayout(W);
  const gridW = W._lastGridW || wallGridW(W);
  const actualW = (W.layout === 'masonry' || W.layout === 'grid') && cols > 0
    ? (gridW - W.gaps.gapX * (cols - 1)) / cols
    : W.zoom;
  W.thumbW = thumbWFor(W.zoom, actualW);
  if(W.opts.atlas && typeof ATLAS !== 'undefined') ATLAS.setTier(W.layout === 'list' ? 0 : W.thumbW, reuse);
  W.cols = cols;
  W.place = place;
  W.bands = bands;
  W._buckets = buckets;
  W._bucketsPlace = place;
  W._layoutVer++;
  /* 先更新容器总高再还原滚动锚点，避免放大时旧 scrollHeight 截断新的 scrollTop */
  if(g) g.style.height = Math.max(0, Math.round(height)) + 'px';
  if(anchor && sc){
    for(let i = 0, n = place.length; i < n; i++){
      if(place[i].id === anchor.id){
        sc.scrollTop = Math.max(0, Math.round(place[i].y + anchor.rel * place[i].h + hostOff));
        break;
      }
    }
  }
  /* 程序化恢复滚动锚点绝不能被当成用户拖滑块跳滚：同步基准 scrollTop 并短时屏蔽 scrub 检测 */
  if(sc){
    W._lastScrollTop = sc.scrollTop;
    W._lastScrollT = 0;
  }
  W._suppressScrubUntil = performance.now() + 180;
  wallRenderWindow(W, !reuse, true);
  if(reuse && W.opts.atlas && typeof ATLAS !== 'undefined') ATLAS.syncCardsAfterReflow(true);
  if(!skipThumbs) wallSyncThumbs(W);
  const se = W.opts.sentinel ? $('#sentinel') : null;
  if(se) se.textContent = W.done ? (W.order.length ? '已到底部' : '') : '加载中…';
}

/* ---- 库视图的对外名字 ------------------------------------------------------ */
function cardEl(it){ return wallCardEl(LIBW, it); }
function refreshCard(id){
  wallRefreshCard(LIBW, id);
  wallEachOther(W => { if(W.items.has(id)) wallRefreshCard(W, id); });
}
function rebuildAll(){ wallRebuildAll(LIBW); wallEachOther(W => wallRebuildAll(W)); }
function renderWindow(force){ return wallRenderWindow(LIBW, force); }
function reflow(reuse, skipThumbs){
  wallReflow(LIBW, reuse, skipThumbs);
  wallEachOther(W => wallReflow(W, reuse, skipThumbs));
}
function subHtml(it){ return wallSubHtml(LIBW, it); }
function metaHeight(){ return wallMetaHeight(LIBW); }
function isWall(){ return wallIsWall(LIBW); }
function placeCard(el, p){ return wallPlaceCard(LIBW, el, p); }
function syncThumbs(visOnly){ wallSyncThumbs(LIBW, visOnly); wallEachOther(W => wallSyncThumbs(W, visOnly)); }
function syncCardRoving(){ return wallSyncCardRoving(LIBW); }
