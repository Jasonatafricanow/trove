/* ==========================================================================
   liquid-glass.js — Apple Liquid Glass 物理折射与色散引擎（零依赖原生 JS）
   职责单一、绝不与边框脱离：
     - 本引擎只生成物理 Snell 定律曲边折射位移场与 RGB 三通道色散 SVG <filter>
       （挂载到 backdrop-filter: var(--lg-filter)，preserveAspectRatio="none" 实时贴合）；
     - 45°/225° 对角双峰流光高光与反相暗边全部由纯 CSS ::after + border-radius:inherit
       + mask-composite:exclude 焊死在真实盒模型轮廓上，任意尺寸/动画下 0.00px 零脱离。
   ========================================================================== */
(function(){
  const SVG_NS = 'http://www.w3.org/2000/svg';
  const N_R = 0.98, N_G = 1.00, N_B = 1.02;

  const PRESETS = {
    /* 缩放滑杆透轨透镜：清晰 Snell 曲边弯曲 + 克制柔和 RGB 色散 */
    lens: {
      thickness: 10, ior: 1.42, distance: 10, dispersion: 4.5, blur: 0.45,
      dispersionPass: true, maxDim: 96,
    },
    /* 按钮 / 左侧玻璃胶囊 / 圆形图标钮 */
    pill: {
      thickness: 10, ior: 1.42, distance: 8, dispersion: 4.5, blur: 0.7,
      dispersionPass: false, maxDim: 96,
    },
    /* 浮动条（跨画布照片悬浮）：3 通道 RGB 色散 + Snell 曲边折射 */
    bar: {
      thickness: 16, ior: 1.42, distance: 12, dispersion: 5.5, blur: 1.1,
      dispersionPass: true, maxDim: 180,
    },
    /* 大面积 Bento 面板（侧栏 / 工具岛 / 检查器）：平滑高速折射 */
    panel: {
      thickness: 18, ior: 1.40, distance: 7, dispersion: 4.0, blur: 1.5,
      dispersionPass: false, maxDim: 180,
    },
  };

  let svgEl = null, defsEl = null;
  const cache = new Map();
  let seq = 0;

  function ensureSvg(){
    if(svgEl) return;
    svgEl = document.createElementNS(SVG_NS, 'svg');
    svgEl.id = 'lgSvg';
    svgEl.setAttribute('aria-hidden', 'true');
    svgEl.style.cssText = 'position:fixed;width:0;height:0;pointer-events:none;overflow:hidden';
    defsEl = document.createElementNS(SVG_NS, 'defs');
    svgEl.appendChild(defsEl);
    document.body.appendChild(svgEl);
  }

  /* 生成零越界、零黑斑的 Snell 定律曲边折射位移图（外沿平滑归零，内联向量计算零数组分配） */
  function buildDispMap(W, H, R, P){
    const rad = Math.max(2, Math.min(R, Math.min(W, H) * 0.5));
    const maxScale = Math.min(1, P.maxDim / Math.max(W, H));
    const minSideScale = Math.min(1, 40 / Math.max(1, Math.min(W, H)));
    const scaleDown = Math.min(1, Math.max(maxScale, minSideScale));
    const cw = Math.max(16, Math.min(220, Math.round(W * scaleDown)));
    const ch = Math.max(16, Math.min(220, Math.round(H * scaleDown)));

    const dCanvas = document.createElement('canvas');
    dCanvas.width = cw; dCanvas.height = ch;
    const dCtx = dCanvas.getContext('2d');
    const dImg = dCtx.createImageData(cw, ch);
    const dData = dImg.data;
    const nPix = cw * ch;
    const vx = new Float32Array(nPix);
    const vy = new Float32Array(nPix);

    const hw = W * 0.5, hh = H * 0.5;
    const innerW = hw - rad, innerH = hh - rad;
    const thick = Math.min(P.thickness, Math.min(hw, hh) * 0.88);
    const outerGuard = Math.min(3.0, thick * 0.28);
    const invGuard = 1.0 / Math.max(outerGuard, 1e-6);
    const invThick = 1.0 / Math.max(thick, 1e-6);
    const invIor = 1.0 / P.ior;
    let maxMag = 1e-4;

    for(let j = 0; j < ch; j++){
      const py = ((j + 0.5) / ch) * H - hh;
      const sy = py < 0 ? -1 : 1;
      const ay = (py < 0 ? -py : py) - innerH;
      const rowOff = j * cw;
      for(let i = 0; i < cw; i++){
        const px = ((i + 0.5) / cw) * W - hw;
        const sx = px < 0 ? -1 : 1;
        const ax = (px < 0 ? -px : px) - innerW;
        let sd, nx, ny;
        if(ax > 0 && ay > 0){
          const len = Math.sqrt(ax * ax + ay * ay);
          sd = len - rad;
          if(len > 1e-6){ nx = (ax / len) * sx; ny = (ay / len) * sy; }
          else { nx = 0.7071 * sx; ny = 0.7071 * sy; }
        }else if(ax > ay){
          sd = ax - rad; nx = sx; ny = 0;
        }else{
          sd = ay - rad; nx = 0; ny = sy;
        }
        const nmerged = -sd;
        if(nmerged > 0 && nmerged < thick){
          const t = nmerged >= outerGuard ? 1 : nmerged * invGuard;
          const edgeFade = t * t * (3 - 2 * t);
          const xRatio = 1.0 - nmerged * invThick;
          let sinI = xRatio * xRatio;
          if(sinI > 0.999) sinI = 0.999;
          const thetaI = Math.asin(sinI);
          const sinT = invIor * sinI;
          const thetaT = Math.asin(sinT > 0.999 ? 0.999 : sinT);
          const edgeFactor = -Math.tan(thetaT - thetaI) * edgeFade;
          const dx = -nx * edgeFactor;
          const dy = -ny * edgeFactor;
          const idx = rowOff + i;
          vx[idx] = dx; vy[idx] = dy;
          const adx = dx < 0 ? -dx : dx;
          const ady = dy < 0 ? -dy : dy;
          const m = adx > ady ? adx : ady;
          if(m > maxMag) maxMag = m;
        }
      }
    }

    const invScale = 0.5 / maxMag;
    for(let k = 0, p = 0; k < nPix; k++, p += 4){
      const rx = 0.5 + vx[k] * invScale;
      const ry = 0.5 + vy[k] * invScale;
      dData[p]     = rx <= 0 ? 0 : (rx >= 1 ? 255 : Math.round(rx * 255));
      dData[p + 1] = ry <= 0 ? 0 : (ry >= 1 ? 255 : Math.round(ry * 255));
      dData[p + 2] = 128;
      dData[p + 3] = 255;
    }
    dCtx.putImageData(dImg, 0, 0);
    return {
      dispUrl: dCanvas.toDataURL('image/png'),
      dispScale: Math.min(18, maxMag * P.distance),
    };
  }

  function makeSvgFilter(id, W, H, dispUrl, dispScale, P){
    const f = document.createElementNS(SVG_NS, 'filter');
    f.id = id;
    f.setAttribute('x', '0');
    f.setAttribute('y', '0');
    f.setAttribute('width', '100%');
    f.setAttribute('height', '100%');
    f.setAttribute('filterUnits', 'objectBoundingBox');
    f.setAttribute('primitiveUnits', 'userSpaceOnUse');
    f.setAttribute('color-interpolation-filters', 'sRGB');

    const el = (tag, attrs) => {
      const n = document.createElementNS(SVG_NS, tag);
      for(const k in attrs) n.setAttribute(k, String(attrs[k]));
      f.appendChild(n);
      return n;
    };

    const src = P.blur > 0.35 ? 'blur' : 'SourceGraphic';
    if(P.blur > 0.35){
      el('feGaussianBlur', {in:'SourceGraphic', stdDeviation:P.blur, result:'blur'});
    }
    el('feImage', {
      href: dispUrl,
      x: 0, y: 0, width: W, height: H,
      preserveAspectRatio: 'none',
      result: 'disp',
    });

    if(P.dispersionPass && dispScale > 0.5){
      const sR = (dispScale * (1 - (N_R - 1) * P.dispersion)).toFixed(2);
      const sG = (dispScale * (1 - (N_G - 1) * P.dispersion)).toFixed(2);
      const sB = (dispScale * (1 - (N_B - 1) * P.dispersion)).toFixed(2);

      el('feDisplacementMap', {in:src, in2:'disp', scale:sR, xChannelSelector:'R', yChannelSelector:'G', result:'dR'});
      el('feColorMatrix', {in:'dR', type:'matrix', values:'1 0 0 0 0  0 0 0 0 0  0 0 0 0 0  0 0 0 1 0', result:'cR'});

      el('feDisplacementMap', {in:src, in2:'disp', scale:sG, xChannelSelector:'R', yChannelSelector:'G', result:'dG'});
      el('feColorMatrix', {in:'dG', type:'matrix', values:'0 0 0 0 0  0 1 0 0 0  0 0 0 0 0  0 0 0 1 0', result:'cG'});

      el('feDisplacementMap', {in:src, in2:'disp', scale:sB, xChannelSelector:'R', yChannelSelector:'G', result:'dB'});
      el('feColorMatrix', {in:'dB', type:'matrix', values:'0 0 0 0 0  0 0 0 0 0  0 0 1 0 0  0 0 0 1 0', result:'cB'});

      el('feBlend', {in:'cR', in2:'cG', mode:'screen', result:'rg'});
      el('feBlend', {in:'rg', in2:'cB', mode:'screen', result:'out'});
    }else{
      el('feDisplacementMap', {
        in:src, in2:'disp', scale:dispScale.toFixed(2),
        xChannelSelector:'R', yChannelSelector:'G', result:'out',
      });
    }

    defsEl.appendChild(f);
    return id;
  }

  function quantize(v, step){ return Math.max(step, Math.round(v / step) * step); }

  function quantizeKey(w, h, r, preset){
    const step = preset === 'panel' ? 24 : (preset === 'bar' ? 16 : 4);
    const qw = quantize(w, step);
    const qh = quantize(h, step);
    const qr = Math.min(Math.round(r), Math.round(Math.min(qw, qh) * 0.5));
    return { qw, qh, qr, key: `${preset}|${qw}x${qh}r${qr}` };
  }

  function getFilterId(qw, qh, qr, preset, key){
    ensureSvg();
    if(cache.has(key)){
      const id = cache.get(key);
      cache.delete(key);
      cache.set(key, id);
      return id;
    }

    if(cache.size >= 48){
      /* 只淘汰当前 DOM 未引用的最旧滤镜，避免把活面板正在用的 <filter> 摘掉 */
      const liveKeys = new Set();
      document.querySelectorAll('[data-lg]').forEach(el => { if(el._lgKey) liveKeys.add(el._lgKey); });
      for(const k of cache.keys()){
        if(liveKeys.has(k)) continue;
        const oldId = cache.get(k);
        if(oldId){ const fn = document.getElementById(oldId); if(fn) fn.remove(); }
        cache.delete(k);
        if(cache.size < 48) break;
      }
    }

    const P = PRESETS[preset] || PRESETS.pill;
    const { dispUrl, dispScale } = buildDispMap(qw, qh, qr, P);
    const filterId = 'lg-f-' + (++seq);
    makeSvgFilter(filterId, qw, qh, dispUrl, dispScale, P);
    cache.set(key, filterId);
    return filterId;
  }

  const TARGETS = [
    ['.side-id', 'panel'],
    ['.side-nav', 'panel'],
    ['#app main > header', 'panel'],
    ['#inspTop', 'panel'],
    ['#inspBot', 'panel'],
    ['#floatbar', 'bar'],
    ['#zoomLens', 'lens'],
    ['#sideOpen', 'pill'],
    ['.side-id .icobtn', 'pill'],
    ['ul.list li.active', 'pill'],
    ['.tb .navbtn', 'pill'],
    ['.tb > .btn:not(.primary)', 'pill'],
    ['.tb > .tbwrap > .btn:not(.primary)', 'pill'],
    ['#ibody .stat-card', 'pill'],
    ['.insphelp', 'pill'],
  ];

  /* 严格读写分离 + 每帧最多新建 1 个未缓存滤镜：消除强制同步重排与启动长任务 */
  let refreshRaf = 0, pendingQueue = [];
  function flushGlassQueue(){
    refreshRaf = 0;
    if(document.hidden){ pendingQueue = []; return; }
    const jobs = [];
    let built = 0, idx = 0;
    /* 1) 只读测量阶段：整批取几何尺寸，不夹杂任何 DOM/style 写入 */
    while(idx < pendingQueue.length){
      const item = pendingQueue[idx];
      const el = item[0], preset = item[1];
      if(!el || !el.isConnected){ idx++; continue; }
      if(el.id === 'floatbar' && !el.classList.contains('show')){ idx++; continue; }
      const rect = el.getBoundingClientRect();
      if(rect.width < 12 || rect.height < 12){ idx++; continue; }
      const br = el._lgBr !== undefined ? el._lgBr : (el._lgBr = parseFloat(getComputedStyle(el).borderTopLeftRadius) || 12);
      const q = quantizeKey(rect.width, rect.height, br, preset);
      if(el._lgKey === q.key && cache.has(q.key)){ idx++; continue; }
      const hit = cache.has(q.key);
      if(!hit && built >= 1) break;
      idx++;
      if(!hit) built++;
      jobs.push([el, preset, q]);
    }
    pendingQueue = idx < pendingQueue.length ? pendingQueue.slice(idx) : [];
    /* 2) 写入阶段：统一生成滤镜并写入自定义属性 */
    for(let i = 0; i < jobs.length; i++){
      const el = jobs[i][0], preset = jobs[i][1], q = jobs[i][2];
      const filterId = getFilterId(q.qw, q.qh, q.qr, preset, q.key);
      const filterVal = `url(#${filterId}) saturate(1.22)`;
      if(el.style.getPropertyValue('--lg-filter') !== filterVal){
        el.style.setProperty('--lg-filter', filterVal);
      }
      el._lgKey = q.key;
      if(el.dataset.lg !== preset) el.dataset.lg = preset;
    }
    if(pendingQueue.length){
      refreshRaf = requestAnimationFrame(flushGlassQueue);
    }
  }
  function refreshAllLiquidGlass(scope){
    const root = scope || document;
    const list = [];
    for(const [sel, preset] of TARGETS){
      if(scope && root.matches && root.matches(sel)) list.push([root, preset]);
      const nodes = root.querySelectorAll ? root.querySelectorAll(sel) : [];
      for(const el of nodes) list.push([el, preset]);
    }
    pendingQueue = scope ? pendingQueue.concat(list) : list;
    if(!refreshRaf && pendingQueue.length) refreshRaf = requestAnimationFrame(flushGlassQueue);
  }

  /* 缓存滑杆轨道与透镜宽度（ResizeObserver 失效），拖动缩放滑杆零同步布局读取 */
  let _zoomWrapW = 0, _zoomLensW = 0;
  function invalidateZoomMetrics(){ _zoomWrapW = 0; _zoomLensW = 0; }
  function syncZoomLens(){
    const z = document.getElementById('zoom');
    const lens = document.getElementById('zoomLens');
    if(!z || !lens) return;
    const min = Number(z.min) || 80, max = Number(z.max) || 440, val = Number(z.value) || 190;
    const pct = Math.max(0, Math.min(1, (val - min) / Math.max(1, max - min)));
    z.style.setProperty('--zoom-pct', (pct * 100).toFixed(1) + '%');
    const wrap = lens.parentElement;
    if(wrap){
      if(!_zoomWrapW) _zoomWrapW = wrap.clientWidth || 120;
      if(!_zoomLensW) _zoomLensW = lens.offsetWidth || 44;
      lens.style.transform = `translate3d(${((_zoomWrapW - _zoomLensW) * pct).toFixed(1)}px, -50%, 0)`;
    }
  }

  window.refreshLiquidGlass = refreshAllLiquidGlass;
  window.syncZoomLens = syncZoomLens;

  function boot(){
    ensureSvg();
    syncZoomLens();
    /* 延迟一帧启动重滤镜生成，避免与首屏 API / 首卡渲染争抢主线程 */
    requestAnimationFrame(() => refreshAllLiquidGlass());

    const z = document.getElementById('zoom');
    if(z){
      z.addEventListener('input', syncZoomLens, {passive:true});
      z.addEventListener('change', syncZoomLens, {passive:true});
    }

    let mutTimer = 0;
    const mutScopes = new Set();
    const sched = scopeEl => {
      if(scopeEl) mutScopes.add(scopeEl);
      clearTimeout(mutTimer);
      mutTimer = setTimeout(() => {
        const list = Array.from(mutScopes);
        mutScopes.clear();
        if(!list.length || list.length > 2) refreshAllLiquidGlass();
        else for(const s of list) refreshAllLiquidGlass(s);
      }, 80);
    };

    const insp = document.getElementById('inspector');
    if(insp) new MutationObserver(() => sched(insp)).observe(insp, {attributes:true, attributeFilter:['class']});
    const side = document.querySelector('aside');
    if(side) new MutationObserver(() => sched(side)).observe(side, {attributes:true, subtree:true, attributeFilter:['class']});
    const fb = document.getElementById('floatbar');
    if(fb) new MutationObserver(() => sched(fb)).observe(fb, {attributes:true, attributeFilter:['class']});
    const fbtns = document.getElementById('fbtns');
    const hdr = document.querySelector('#app main > header');
    if(fbtns) new MutationObserver(() => sched(hdr || fbtns)).observe(fbtns, {attributes:true, subtree:true, attributeFilter:['class']});

    let rszTimer = 0;
    const ro = new ResizeObserver(() => {
      invalidateZoomMetrics();
      clearTimeout(rszTimer);
      rszTimer = setTimeout(() => { refreshAllLiquidGlass(); syncZoomLens(); }, 120);
    });
    const app = document.getElementById('app');
    if(app) ro.observe(app);
    if(hdr) ro.observe(hdr);
    if(side) ro.observe(side);
    if(insp) ro.observe(insp);
  }

  if(document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot);
  else boot();
})();
