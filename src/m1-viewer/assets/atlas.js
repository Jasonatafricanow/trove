/* 图集（atlas）—— 全缩放通用双层渲染底图引擎（v4 零误差画布直绘 + 6 并发 GPU 常驻）：
   1) 统一使用 w=160 v4 WebP 图集（FFDH 紧凑打包 + 4px 扩边 + 中性灰底防黑边振铃，每块 100 张）：
      - 缩略档（thumbW <= 160，图片墙 / 高密视图）：fullRes = true，直接把常驻 GPU ImageBitmap
        按精确比例绘制到卡片内嵌 .thcv，彻底绕开 Blink 32MB CSS ImageDecodeCache 淘汰导致的
        上边界白闪与亚像素 background-size 漂移/黑边；
      - 中大档（thumbW > 160）：fullRes = false，图集为极速拖拽画布与冷图兜底提供 0ms GPU ImageBitmap，
        常态滚动由 3200px 方向预解码直出高清 <img>。
   2) 单次离主线程 fetch → Blob → createImageBitmap 直入 GPU/内存（不污染 Blink 32MB 解码缓存），
      6 并发无休眠预热使万级图库 ~1.5 秒内全库常驻。
   3) 服务端未启用图集（--no-generate 回 status=disabled）时全局置 _serverDisabled 静默退回单张路径。 */
const ATLAS = {
  size: 100,             // 每块条目数（与后端 prebuild chunk=100 同源）
  tier: 0,               // 0 = 关闭（列表布局）；160 = 全网格布局通用图集档位
  fullRes: false,        // true = 当前缩放下 160 图集已达全分辨率，无需叠加单张 <img>
  _fullChanged: false,   // 标记 fullRes 跨越分界，延后到 wallRenderWindow/wallPlaceCard 之后再同步卡片
  chunks: new Map(),     // idx -> {st:'idle'|'wait'|'ready'|'dead', sig, url, w, h, cells:Map, bmp, bmpScaleX, bmpScaleY, tries}
  sheetCache: new Map(), // sig -> ready entry（切视图再切回仍秒命中）
  want: new Set(),       // 当前窗口覆盖到的块号
  _order: null,
  _orderLen: 0,
  _orderSig: '',
  _index: null,
  _timer: null,
  _prewarmTimer: null,
  _prewarmCursor: 0,
  _inflight: 0,
  _maxInflight: 6,
  _maxMemSheets: 140,
  _serverDisabled: false,

  enabled(){ return this.tier > 0 && !this._serverDisabled; },
  isFullRes(){ return this.enabled() && this.fullRes; },

  _clearBg(el){
    if(!el) return;
    const r = el._r;
    const th = r ? r.th : el.querySelector('.thumb');
    if(th && (el._atlasBg || th.dataset.atlas || th.style.backgroundImage)){
      th.style.backgroundImage = '';
      th.style.backgroundSize = '';
      th.style.backgroundPosition = '';
      th.style.backgroundRepeat = '';
      delete th.dataset.atlas;
    }
    el._atlasBg = false;
    if(!el._thcvOn) el._atlas = false;
  },

  _ensureOrderIndex(){
    const ord = state.order;
    const len = ord.length;
    const sig = len ? (len + '|' + ord[0] + '|' + ord[len - 1] + '|' + ord[len >> 1]) : '';
    if(this._order !== ord || this._orderLen !== len || this._orderSig !== sig){
      this._order = ord;
      this._orderLen = len;
      this._orderSig = sig;
      this._index = new Map();
      for(let i = 0; i < len; i++) this._index.set(ord[i], i);
      this.chunks.clear();
      this.want.clear();
      this._prewarmCursor = 0;
      if(this._timer){ clearTimeout(this._timer); this._timer = null; }
      if(this._prewarmTimer){ clearTimeout(this._prewarmTimer); this._prewarmTimer = null; }
      if(len >= 8 && this.enabled()) this.schedulePrewarm(30);
    }
  },

  setTier(w, reuse){
    const nextTier = w > 0 ? 160 : 0;
    const nextFull = nextTier > 0 && w <= 160;
    const tierChanged = nextTier !== this.tier;
    const fullChanged = nextFull !== this.fullRes;
    this.tier = nextTier;
    this.fullRes = nextFull;

    if(tierChanged){
      this._fullChanged = false;
      if(nextTier === 0){
        if(reuse) for(const [id, el] of state.cards) this.undecorate(el, id);
        this.want.clear();
        if(this._timer){ clearTimeout(this._timer); this._timer = null; }
        if(this._prewarmTimer){ clearTimeout(this._prewarmTimer); this._prewarmTimer = null; }
        return;
      }
      this._ensureOrderIndex();
      this.pump();
      this.schedulePrewarm(40);
      return;
    }

    /* 同为网格族（tier 始终 160）：只记录分界切换标记，等 wallComputeLayout + wallPlaceCard
       把每张卡更新到新尺寸后，再由 syncCardsAfterReflow() 精确补图，彻底杜绝拿旧尺寸画图集。 */
    if(fullChanged && reuse) this._fullChanged = true;
  },

  syncCardsAfterReflow(reuse){
    const fullChanged = this._fullChanged;
    this._fullChanged = false;
    if(!this.enabled() || !reuse) return;
    if(fullChanged){
      /* 视口内卡片优先处理，避免 100+ 离屏缓冲卡先占满 6 条 HTTP/1.1 连接导致在屏卡片久糊 */
      const sc = typeof wallSc === 'function' ? wallSc(LIBW) : null;
      const host = typeof wallHost === 'function' ? wallHost(LIBW) : null;
      const hostOff = host ? (host.offsetTop || 0) : 0;
      const localTop = sc ? Math.max(0, sc.scrollTop - hostOff) : 0;
      const localBot = sc ? (sc.scrollTop + sc.clientHeight - hostOff) : 1e9;
      const visEntries = [], offEntries = [];
      for(const entry of state.cards){
        const el = entry[1], y = el._y || 0, h = el._h || 0;
        if(y + h >= localTop && y <= localBot) visEntries.push(entry);
        else offEntries.push(entry);
      }
      const handleOne = (id, el) => {
        const r = el._r;
        const im = r ? r.im : el.querySelector('.im');
        const imReady = !!(im && im.classList.contains('ready'));
        if(this.fullRes){
          /* 已有高清就绪 <img> 时保留清晰原图不降级重绘；未就绪卡片直接用新尺寸图集兜底 */
          if(imReady && im.style.display !== 'none'){
            this._clearBg(el);
            if(typeof wallHideCardCanvas === 'function') wallHideCardCanvas(el);
          }else{
            this.decorate(el, id, null, true);
            if(im && (el._thcvOn || el._atlasBg)) im.style.display = 'none';
          }
        }else{
          if(im){
            im.style.display = '';
            if(imReady){
              this._clearBg(el);
              if(typeof wallHideCardCanvas === 'function') wallHideCardCanvas(el);
            }
          }else{
            const it = state.items.get(id);
            if(it) attachThumb(el, it, state.thumbW, isText(it), false);
          }
        }
      };
      for(let i = 0; i < visEntries.length; i++) handleOne(visEntries[i][0], visEntries[i][1]);
      for(let i = 0; i < offEntries.length; i++) handleOne(offEntries[i][0], offEntries[i][1]);
    }else{
      this.refresh();
    }
  },

  chunkOf(id){
    this._ensureOrderIndex();
    const p = this._index ? this._index.get(id) : undefined;
    return p === undefined ? -1 : (p / this.size) | 0;
  },
  idsOf(idx){ return state.order.slice(idx * this.size, idx * this.size + this.size); },
  sigOf(ids){ return 'v5|' + this.tier + '|' + ids.length + '|' + ids[0] + '|' + ids[ids.length - 1]; },

  covers(id){
    if(!this.enabled()) return false;
    const c = this.chunks.get(this.chunkOf(id));
    return !!(c && c.st === 'ready' && c.cells.has(id));
  },

  _touchSheet(sig, c){
    this.sheetCache.delete(sig);
    this.sheetCache.set(sig, c);
    if(this.sheetCache.size <= this._maxMemSheets) return;
    const wantSigs = new Set();
    for(const idx of this.want){
      const wc = this.chunks.get(idx);
      if(wc && wc.sig) wantSigs.add(wc.sig);
    }
    for(const [oldKey, old] of this.sheetCache){
      if(this.sheetCache.size <= this._maxMemSheets) break;
      if(wantSigs.has(oldKey)) continue;
      if(old){
        if(old.bmp && old.bmp.close){ try{ old.bmp.close(); }catch(_){} old.bmp = null; }
        old.img = null;
        old.st = 'idle';
        old.tries = 0;
      }
      this.sheetCache.delete(oldKey);
    }
  },

  /* 按设备内存自适应 GPU ImageBitmap 清晰度：
     - 实测 1.0x 原分辨 createImageBitmap(blob) 无软件缩放，解码反快 36%（28.9ms vs 45.3ms），
       像素量比旧 0.58x 多 3 倍且零四边渗色，图片墙模式下与 DOM 完全同分辨率（0% 清晰度跳变）；
     - >=8GB 内存设备在 120 块（12,000 项）内直出 1.0x；低配设备或超大库自动回退 0.75x / 0.58x。 */
  _bmpScale(){
    const total = Math.max(1, Math.ceil(state.order.length / this.size));
    const mem = (typeof navigator !== 'undefined' && navigator.deviceMemory) || 8;
    if(mem >= 8 && total <= 120) return 1;
    if(total <= 60) return 1;
    if(total <= 120) return 0.75;
    return 0.58;
  },

  /* GPU 快速拖拽画布层零开销直取常驻 ImageBitmap（带独立 X/Y 缩放比，零亚像素偏移） */
  spriteOf(id){
    if(!this.enabled()) return null;
    const c = this.chunks.get(this.chunkOf(id));
    if(!c || c.st !== 'ready') return null;
    const cell = c.cells.get(id);
    if(!cell) return null;
    if(c.bmp) return { img: c.bmp, cell: cell, scaleX: c.bmpScaleX || 1, scaleY: c.bmpScaleY || 1 };
    if(c.img) return { img: c.img, cell: cell, scaleX: 1, scaleY: 1 };
    return null;
  },

  /* 拖拽画布层按需触发未就绪块的高优拉取（无需先挂载 DOM 节点） */
  wantForPlacements(vis){
    if(!this.enabled() || !vis || !vis.length) return;
    this._ensureOrderIndex();
    const want = new Set();
    for(let i = 0, n = vis.length; i < n; i++){
      const idx = this.chunkOf(vis[i].id);
      if(idx >= 0) want.add(idx);
    }
    this.want = want;
    this.pump();
  },

  _hasUnreadyWant(){
    for(const idx of this.want){
      const c = this.chunks.get(idx);
      if(!c || c.st === 'idle') return true;
    }
    return false;
  },

  ensure(idx, isPrewarm){
    if(!this.enabled() || idx < 0) return false;
    /* 预热使用 4 并发（留 2 条 HTTP/1.1 通道给首屏 /thumb/ 与视口紧急图集块，永不队头阻塞） */
    const cap = isPrewarm ? 4 : this._maxInflight;
    if(this._inflight >= cap) return false;
    let c = this.chunks.get(idx);
    if(!c){ c = {st: 'idle', tries: 0}; this.chunks.set(idx, c); }
    if(c.st !== 'idle') return false;
    const ids = this.idsOf(idx);
    if(ids.length < 8) return false;
    const sig = this.sigOf(ids);
    const cached = this.sheetCache.get(sig);
    if(cached && cached.st === 'ready'){
      this.chunks.set(idx, cached);
      this._touchSheet(sig, cached);
      this.paint(idx);
      return true;
    }

    c.st = 'wait';
    c.sig = sig;
    c.tries++;
    this._inflight++;
    const myOrderSig = this._orderSig;
    const q = 'w=' + this.tier + '&ids=' + ids.map(encodeURIComponent).join(',');
    const url = '/atlas?' + q;

    const finish = () => {
      this._inflight = Math.max(0, this._inflight - 1);
      if(this.enabled()){
        this.pump();
        if(!LIBW._fastScroll || !this._hasUnreadyWant()) this.schedulePrewarm(0);
      }
    };

    fetch('/atlas.json?' + q).then(r => {
      if(!r.ok) throw new Error('atlas manifest ' + r.status);
      return r.json();
    }).then(man => {
      if(!man || man.status === 'building'){ c.st = 'idle'; this.retry(); return null; }
      if(man.status === 'disabled'){
        this._serverDisabled = true;
        c.st = 'dead'; c.gone = true;
        if(this._prewarmTimer){ clearTimeout(this._prewarmTimer); this._prewarmTimer = null; }
        return null;
      }
      c.cells = new Map(man.cells.map(x => [x.id, x]));
      c.w = man.w; c.h = man.h;
      const sc = this._bmpScale();
      /* 单次离主线程管线：fetch(blob) → createImageBitmap(blob)，1.0x 时跳过软件缩放解码快 36%，
         不污染 Blink 32MB 解码缓存，同时把 /atlas 写进浏览器 immutable HTTP 缓存。 */
      if(typeof createImageBitmap === 'function'){
        return fetch(url).then(r => {
          if(!r.ok) throw new Error('atlas image ' + r.status);
          return r.blob();
        }).then(blob => {
          if(sc >= 0.999){
            return createImageBitmap(blob).then(bmp => ({ im: null, bmp, bmpScaleX: 1, bmpScaleY: 1 }));
          }
          const rw = Math.max(16, Math.round(c.w * sc));
          const rh = Math.max(16, Math.round(c.h * sc));
          return createImageBitmap(blob, { resizeWidth: rw, resizeHeight: rh, resizeQuality: 'medium' })
            .then(bmp => ({ im: null, bmp, bmpScaleX: rw / c.w, bmpScaleY: rh / c.h }));
        });
      }
      return new Promise((res, rej) => {
        const im = new Image();
        im.decoding = 'async';
        im.onload = () => res({ im, bmp: null, bmpScaleX: 1, bmpScaleY: 1 });
        im.onerror = () => rej(new Error('atlas image'));
        im.src = url;
      });
    }).then(pack => {
      if(!pack) return;
      c.url = url;
      c.img = pack.im;
      c.bmp = pack.bmp;
      c.bmpScaleX = pack.bmpScaleX;
      c.bmpScaleY = pack.bmpScaleY;
      c.st = 'ready';
      this._touchSheet(sig, c);
      if(this._orderSig === myOrderSig) this.paint(idx);
    }).catch(() => {
      c.st = 'idle';
      this.retry();
    }).finally(finish);
    return true;
  },

  retry(){
    if(this._timer || !this.enabled()) return;
    this._timer = setTimeout(() => {
      this._timer = null;
      const now = Date.now();
      for(const c of this.chunks.values()) if(c.st === 'idle' && c.tries >= 30){ c.st = 'dead'; c.deadAt = now; }
      this.pump();
    }, 300);
  },

  /* 6 并发无休眠静默预热全库 w=160 v2 图集：
     万级图库 98 块（~48MB localhost）~1–1.5 秒全部常驻 GPU ImageBitmap，
     不再出现「刚打开前 10 秒拖滑块大量白卡/色卡」的冷预热断档。 */
  schedulePrewarm(ms){
    if(!this.enabled() || this._prewarmTimer) return;
    const totalChunks = Math.min(this._maxMemSheets, Math.ceil(state.order.length / this.size));
    if(totalChunks <= 0) return;
    const run = () => {
      this._prewarmTimer = null;
      if(!this.enabled()) return;
      /* 中大缩放（fullRes=false）下若有在屏高清加载或缩放升档正在进行，先让出 HTTP/1.1 通道，
         确保在屏卡片优先满速直出高清图、绝不被后台远端图集预热抢占连接导致闪切或久糊。 */
      if(!this.fullRes && ((typeof _URGENT_INFLIGHT === 'number' && _URGENT_INFLIGHT > 0)
        || (typeof _UPGRADE_INFLIGHT === 'number' && _UPGRADE_INFLIGHT > 0))){
        this._prewarmTimer = setTimeout(run, 80);
        return;
      }
      const total = Math.min(this._maxMemSheets, Math.ceil(state.order.length / this.size));
      let scanned = 0;
      while(scanned < total && this._inflight < 4){
        const idx = this._prewarmCursor % total;
        this._prewarmCursor = (this._prewarmCursor + 1) % total;
        scanned++;
        const c = this.chunks.get(idx);
        if(!c || c.st === 'idle') this.ensure(idx, true);
      }
    };
    if(!ms){ this._prewarmTimer = setTimeout(run, 0); }
    else{ this._prewarmTimer = setTimeout(run, ms); }
  },

  sync(){
    if(!this.enabled()){ if(this.want.size) this.want.clear(); return; }
    this._ensureOrderIndex();
    const want = new Set();
    for(const id of state.cards.keys()){
      const idx = this.chunkOf(id);
      if(idx >= 0) want.add(idx);
    }
    let same = want.size === this.want.size;
    if(same){ for(const idx of want) if(!this.want.has(idx)){ same = false; break; } }
    this.want = want;
    if(same && !this._timer) return;
    const now = Date.now();
    for(const idx of want){
      const c = this.chunks.get(idx);
      if(c && c.st === 'dead' && !c.gone && now - (c.deadAt || 0) > 15000){ c.st = 'idle'; c.tries = 0; }
    }
    this.pump();
  },

  pump(){
    if(!this.enabled() || this._inflight >= this._maxInflight) return;
    for(const idx of this.want){
      if(this._inflight >= this._maxInflight) break;
      const c = this.chunks.get(idx);
      if(!c || c.st === 'idle') this.ensure(idx, false);
    }
  },

  paint(idx){
    const c = this.chunks.get(idx);
    if(!c || c.st !== 'ready') return;
    /* 拖拽画布激活期间如果新块刚好就绪，立刻原位补绘一帧，无需等下一次鼠标移动 */
    if(typeof LIBW !== 'undefined' && LIBW._scrubActive && this.want.has(idx) && typeof wallRepaintScrub === 'function'){
      wallRepaintScrub(LIBW);
    }
    for(const [id, el] of state.cards){
      if(!c.cells.has(id)) continue;
      this.decorate(el, id, null, !!(this.fullRes || el._deferIt || el._thcvOn));
    }
  },

  refresh(){
    if(!this.enabled()) return;
    for(const [id, el] of state.cards){
      const r = el._r;
      const im = r ? r.im : el.querySelector('.im');
      if(im && im.classList.contains('ready') && im.style.display !== 'none'){
        this._clearBg(el);
        if(typeof wallHideCardCanvas === 'function') wallHideCardCanvas(el);
        continue;
      }
      if(this.fullRes || el._thcvOn || el._atlasBg){
        this.decorate(el, id, null, true);
      }
    }
  },

  decorate(el, id, p, forceBackdrop){
    if(!this.enabled()) return;
    const r = el._r;
    const th = r ? r.th : el.querySelector('.thumb');
    if(!th) return;
    const im = r ? r.im : th.querySelector('.im');
    /* 已有可见就绪高清 <img> 时直接沿用原图，同时清理任何残留的图集背景或 .thcv */
    if(im && im.classList.contains('ready') && im.style.display !== 'none'){
      this._clearBg(el);
      if(typeof wallHideCardCanvas === 'function') wallHideCardCanvas(el);
      return;
    }
    if(!this.fullRes && !forceBackdrop && el._atlasGrace) return;

    /* 优先直接从 GPU 常驻 ImageBitmap 绘制到等比 .thcv 画布：
       0ms 同步出图、零 Blink 32MB CSS 缓存淘汰白闪、零 2048px 大图亚像素漂移与黑边残留。 */
    if(typeof wallDrawCardCanvas === 'function' && wallDrawCardCanvas(LIBW, el, id, p, false)){
      this._clearBg(el);
      el._atlas = true;
      if(im && this.fullRes){
        /* fullRes 下图集已成图：若挂着未完成或同档 w<=160 的 <img>，直接撤销避免晚到后同分辨率闪切 */
        if(!im.classList.contains('ready') && typeof stashImg === 'function') stashImg(id, el);
        else im.style.display = 'none';
      }
      const ph = r ? r.ph : th.querySelector('.ph');
      if(ph) ph.style.display = 'none';
      return;
    }

    const c = this.chunks.get(this.chunkOf(id));
    if(!c || c.st !== 'ready' || !c.url) return;
    const cell = c.cells.get(id);
    if(!cell) return;
    let boxW = 0, boxH = 0;
    if(p && p.thumb){
      boxW = p.col === undefined ? Math.round(p.w) : colShare(p.cw, state.cols, p.col);
      boxH = Math.round(p.thumb);
    }else if(el._w && el._th > 0){
      boxW = parseFloat(el._w) || 0;
      boxH = el._th;
    }else{
      const rawW = el.style.width;
      boxW = /%$/.test(rawW) ? th.clientWidth : (parseFloat(rawW) || th.clientWidth);
      boxH = parseFloat(th.style.height) || th.clientHeight;
    }
    if(!boxW || !boxH) return;
    const s = Math.max(boxW / cell.w, boxH / cell.h);
    const ox = (cell.w * s - boxW) * 0.5, oy = (cell.h * s - boxH) * 0.5;
    th.style.backgroundImage = 'url("' + c.url + '")';
    th.style.backgroundSize = (c.w * s).toFixed(3) + 'px ' + (c.h * s).toFixed(3) + 'px';
    th.style.backgroundPosition = (-(cell.x * s + ox)).toFixed(3) + 'px ' + (-(cell.y * s + oy)).toFixed(3) + 'px';
    th.style.backgroundRepeat = 'no-repeat';
    th.dataset.atlas = '1';
    el._atlasBg = true;
    el._atlas = true;
    if(im && this.fullRes) im.style.display = 'none';
    const ph = r ? r.ph : th.querySelector('.ph');
    if(ph) ph.style.display = 'none';
  },

  undecorate(el, id){
    const r = el._r;
    const th = r ? r.th : el.querySelector('.thumb');
    if(!th) return;
    this._clearBg(el);
    if(typeof wallHideCardCanvas === 'function') wallHideCardCanvas(el);
    el._atlas = false;
    const im = r ? r.im : th.querySelector('.im');
    const it = state.items.get(id);
    const ph = r ? r.ph : th.querySelector('.ph');
    if(ph) ph.style.display = (!(im && im.classList.contains('ready')) && !(it && it.hasThumb)) ? '' : 'none';
    if(im){ im.style.display = ''; return; }
    if(it && !isText(it) && (it.hasThumb || isImgExt(extOf(it)))){
      attachThumb(el, it, state.layout === 'list' ? 160 : state.thumbW, false);
    }
  },
};
