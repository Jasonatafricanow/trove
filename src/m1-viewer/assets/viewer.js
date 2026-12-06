/* viewer.js — 大图查看器：缩放/平移/旋转、上一张下一张、查看器内删除。 */

/* ==========================================================================
   大图预览（卡片悬浮层的「预览」）
   ========================================================================== */
/* ---- 查看器几何状态：缩放/平移/旋转 ---- */
const VZ = {scale:1, x:0, y:0, rot:0, fit:true};
let vDrag = null;
/* 人脸框开关：默认开，用户关过一次就记进 localStorage —— 这是偏好，不是一次会话的状态。 */
let vFaceOn = (()=>{ try{ return localStorage.getItem('faceBoxes') !== '0'; }catch(_){ return true; } })();
let vTrashTimer = null;   // 查看器内删除后的轮询句柄：关闭查看器必须清掉（P2-55）
function vImg(){ return $('#vStage').querySelector('img'); }
function vCenter(){ const st = $('#vStage'); return [st.clientWidth/2, st.clientHeight/2]; }
function vApply(){
  const im = vImg(); if(!im) return;
  const tf = `translate3d(${Math.round(VZ.x)}px,${Math.round(VZ.y)}px,0) scale(${VZ.scale}) rotate(${VZ.rot}deg)`;
  im.style.transform = tf;
  /* 人脸框图层套**同一串** transform：图层的 left/top 与 transform-origin 跟 <img> 一样（0 0），
     尺寸又是原图像素，所以它天然就是图片的坐标系 —— 缩放/平移/旋转三件事同步这一行就全跟上了，
     不需要在别处再算一次几何。 */
  const fl = vFaceLayer(); if(fl) fl.style.transform = tf;
  const dpr = window.devicePixelRatio || 1;
  const z = $('#vZoom'); if(z) z.textContent = Math.round(VZ.scale * dpr * 100) + '%';
}
function vFit(){
  const im = vImg(), st = $('#vStage'); if(!im) return;
  const w = im.naturalWidth || im.clientWidth, h = im.naturalHeight || im.clientHeight;
  if(!w || !h) return;
  const dpr = window.devicePixelRatio || 1;
  const s = Math.min(st.clientWidth / w, st.clientHeight / h, 1 / dpr);
  VZ.rot = 0; VZ.scale = s; VZ.fit = true;
  VZ.x = (st.clientWidth - w*s) / 2; VZ.y = (st.clientHeight - h*s) / 2;
  vApply();
}
function vActual(){
  const im = vImg(), st = $('#vStage'); if(!im) return;
  const w = im.naturalWidth || im.clientWidth, h = im.naturalHeight || im.clientHeight;
  const s = 1 / (window.devicePixelRatio || 1);
  VZ.rot = 0; VZ.scale = s; VZ.fit = false;
  VZ.x = (st.clientWidth - w * s) / 2; VZ.y = (st.clientHeight - h * s) / 2;
  vApply();
}
function vZoomAt(cx, cy, f){
  if(!vImg()) return;
  const s2 = clamp(VZ.scale * f, 0.05, 16), k = s2 / VZ.scale;
  VZ.x = cx - (cx - VZ.x) * k;
  VZ.y = cy - (cy - VZ.y) * k;
  VZ.scale = s2; VZ.fit = false;
  vApply();
}
/* 旋转要绕「当前显示中心」转：.stage>img 是 transform-origin:0 0 的绝对定位元素，
   只改角度会让整张图绕左上角转出视口（旋转 90° 后约 39% 移出，P1-3）。 */
function vRotate(){
  const im = vImg(); if(!im) return;
  const w = im.naturalWidth || im.clientWidth, h = im.naturalHeight || im.clientHeight;
  if(w && h){
    const a0 = VZ.rot * Math.PI / 180;
    const cx = VZ.x + VZ.scale * (w/2*Math.cos(a0) - h/2*Math.sin(a0));
    const cy = VZ.y + VZ.scale * (w/2*Math.sin(a0) + h/2*Math.cos(a0));
    VZ.rot = (VZ.rot + 90) % 360;
    const a1 = VZ.rot * Math.PI / 180;
    VZ.x = cx - VZ.scale * (w/2*Math.cos(a1) - h/2*Math.sin(a1));
    VZ.y = cy - VZ.scale * (w/2*Math.sin(a1) + h/2*Math.cos(a1));
  }else{
    VZ.rot = (VZ.rot + 90) % 360;
  }
  vApply();
}
function vToggleFit(){ VZ.fit ? vActual() : vFit(); }

/* ==========================================================================
   人脸框叠加
   与检查器同一份数据（GET /api/face/item/<id>，box 是原图像素）。索引没建 / 运行时缺失时
   faces 是空数组，不是错误，静默跳过。图层只在图片条目里建，随 #vStage 的 innerHTML 一起重建，
   所以切图、关闭时旧框自动消失，不存在需要手动清的状态。
   ========================================================================== */
function vFaceLayer(){ return document.getElementById('vFace'); }
function vFaceSync(){
  const fl = vFaceLayer(); if(fl) fl.classList.toggle('on', vFaceOn);
  const b = document.getElementById('vFaceBtn'); if(b) b.setAttribute('aria-pressed', vFaceOn ? 'true' : 'false');
}
function vFaceToggle(){
  vFaceOn = !vFaceOn;
  try{ localStorage.setItem('faceBoxes', vFaceOn ? '1' : '0'); }catch(_){}
  vFaceSync();
  /* 只在打开时才去拉：关着的时候白拉一次请求没有意义，用户可能整场都不开。 */
  if(vFaceOn && state.viewerId) vFaceLoad(state.viewerId);
}
async function vFaceLoad(id){
  if(!vFaceOn) return;
  const layer = vFaceLayer();
  if(!layer || layer.dataset.for !== id) return;
  let faces = [];
  try{ faces = ((await api('/api/face/item/' + encodeURIComponent(id))).data || {}).faces || []; }
  catch(_){ return; }
  /* 请求回来时用户可能已经切到别的条目：图层是按 id 重建的，dataset.for 对不上就直接丢
     （与 inspector.js 的 cur.dataset.for !== m.id 同一做法）。 */
  const cur = vFaceLayer();
  if(!cur || cur.dataset.for !== id || !faces.length) return;
  const im = vImg(); if(!im) return;
  const draw = () => {
    const c = vFaceLayer();
    if(!c || c.dataset.for !== id) return;
    const w = im.naturalWidth, h = im.naturalHeight;
    if(!w || !h) return;
    /* 图层尺寸 = 原图像素，层内用百分比 —— box 是原图像素坐标，除以原图宽高正好落进图层坐标系。 */
    c.style.width = w + 'px'; c.style.height = h + 'px';
    c.innerHTML = faces.map(f => {
      const b = f.box || [];
      if(b.length < 4) return '';
      const bw = (b[2] - b[0]) / w * 100, bh = (b[3] - b[1]) / h * 100;
      if(!(bw > 0) || !(bh > 0)) return '';
      const lab = String(f.label || '');
      return `<i${lab ? ` data-person="${esc(lab)}"` : ''} style="left:${(b[0]/w*100).toFixed(3)}%;top:${(b[1]/h*100).toFixed(3)}%;width:${bw.toFixed(3)}%;height:${bh.toFixed(3)}%" title="${esc(lab)} ${(Number(f.score) || 0).toFixed(2)}"></i>`;
    }).join('');
    /* 点框 = 看这个人的其它照片。查看器是全屏层，不先关掉就看不到筛选结果；
       关掉再走 ppView —— 与检查器的框、「人物」区、左栏人物列表是同一条路径。 */
    c.onclick = e => {
      const el = e.target.closest('i[data-person]');
      if(!el) return;
      e.preventDefault();
      closeViewer();
      if(typeof ppView === 'function') ppView(el.dataset.person);
    };
    vApply();   // 图层刚有尺寸，立刻补上当前 transform
  };
  /* 原图可能还没解码完（faces 比 load 先回来），等 load 再画一次。 */
  if(im.naturalWidth) draw(); else im.addEventListener('load', draw, {once:true});
}
/* 顶部开关按钮由 JS 建：只为它改 index.html 不值得，.vbtn 的样式直接复用。 */
function vFaceBtnInit(){
  const rot = document.getElementById('vRot');
  if(!rot || document.getElementById('vFaceBtn')) return;
  const b = document.createElement('button');
  b.className = 'vbtn'; b.id = 'vFaceBtn'; b.type = 'button';
  b.textContent = '人脸'; b.title = '人脸框';
  b.addEventListener('click', vFaceToggle);
  rot.after(b);   // 挨着「旋转」放，跟缩放/旋转同组
  vFaceSync();
}

/* ==========================================================================
   幻灯片播放（Eagle 3.3.15，F5）
   计时器每张一挂：无论手动翻页还是自动翻页都重新计时，所以「刚翻到这张」不会被立刻跳过。
   间隔固定 3s（Eagle 的默认档），不做速度设置 —— 没有证据表明 Eagle 4.0 暴露了它。
   ========================================================================== */
const SLIDE = {on:false, paused:false, timer:null, ms:3000};
function slideshowOn(){ return SLIDE.on; }
function slideStopTimer(){ if(SLIDE.timer){ clearTimeout(SLIDE.timer); SLIDE.timer = null; } }
function slideArm(){
  slideStopTimer();
  if(!SLIDE.on || SLIDE.paused) return;
  SLIDE.timer = setTimeout(()=>{ SLIDE.timer = null; slideNext(); }, SLIDE.ms);
}
function _orderIdx(id){
  return typeof orderIndexOf === 'function' ? orderIndexOf(id) : state.order.indexOf(id);
}
function _teardownStageVideo(){
  const st = $('#vStage');
  const v = st && st.querySelector('video');
  if(v){ try{ v.pause(); v.removeAttribute('src'); v.load(); }catch(_){} }
}
/* 幻灯片是**轮播**（与 viewerStep 的「停在最后一张」不同）：到尾回第一张。
   还没读完（state.done=false）时先续读一页 —— gen 作废判断与 viewerStep:225 同一套。 */
function slideNext(){
  if(!SLIDE.on) return;
  const i = _orderIdx(state.viewerId);
  if(i < 0) return stopSlideshow();
  const j = i + 1;
  if(j < state.order.length) return openViewer(state.order[j]);
  if(!state.done && !state.busy){
    const gen = state.gen;
    return loadPage().then(()=>{ if(!SLIDE.on || gen !== state.gen) return; if(state.order[j]) openViewer(state.order[j]); });
  }
  if(state.order.length) openViewer(state.order[0]);
}
/* 播放态的可见反馈只有两处：顶部按钮的 aria-pressed（.vbtn[aria-pressed=true] 就是主色实底）
   与 body.slideshow（把上下两条工具条淡出）。 */
function slidePaint(){
  document.body.classList.toggle('slideshow', SLIDE.on);
  const b = document.getElementById('vSlideBtn'); if(!b) return;
  b.setAttribute('aria-pressed', SLIDE.on ? 'true' : 'false');
  b.title = SLIDE.on
    ? (SLIDE.paused ? '幻灯片：已暂停（空格继续，F5 退出）' : '幻灯片：播放中（空格暂停，F5 退出）')
    : '幻灯片播放 (F5)';
}
function toggleSlideshow(){
  if(!$('#viewer').classList.contains('open')) return;
  SLIDE.on = !SLIDE.on; SLIDE.paused = false;
  slidePaint();
  if(SLIDE.on){ slideArm(); toast('幻灯片播放中 · 空格暂停 · F5 / Esc 退出'); }
  else slideStopTimer();
}
function slideTogglePause(){
  if(!SLIDE.on) return;
  SLIDE.paused = !SLIDE.paused;
  slidePaint();
  if(SLIDE.paused) slideStopTimer(); else slideArm();
  toast(SLIDE.paused ? '幻灯片已暂停' : '幻灯片继续');
}
function stopSlideshow(){
  if(!SLIDE.on && !SLIDE.paused) return;
  SLIDE.on = false; SLIDE.paused = false;
  slideStopTimer(); slidePaint();
}
/* 顶部按钮由 JS 建（与人脸按钮同一个理由与写法：.vbtn 样式直接复用，不为一个按钮改 index.html） */
function vSlideBtnInit(){
  const anchor = document.getElementById('vFaceBtn') || document.getElementById('vRot');
  if(!anchor || document.getElementById('vSlideBtn')) return;
  const b = document.createElement('button');
  b.className = 'vbtn'; b.id = 'vSlideBtn'; b.type = 'button';
  b.textContent = '幻灯片'; b.title = '幻灯片播放 (F5)';
  b.setAttribute('aria-pressed', 'false');
  b.addEventListener('click', toggleSlideshow);
  anchor.after(b);
}

function openViewer(id){
  if(!id) return;
  const it = state.items.get(id); if(!it) return;
  _teardownStageVideo();
  state.viewerId = id;
  if(isVideo(it)){
    $('#vStage').innerHTML = `<video src="/file/${encodeURIComponent(id)}" controls autoplay preload="metadata"></video>`;
  }else if(isText(it)){
    // 文本类条目：直接把内容读出来渲染，避免 <img> 拿到 text/plain 变破图
    $('#vStage').innerHTML = `<pre class="vtext">读取中…</pre>`;
    fetchText(it).then(txt=>{
      if(state.viewerId !== id) return;
      const host = $('#vStage').querySelector('.vtext');
      if(host) host.textContent = (txt && txt.length) ? txt : '（无法读取文本内容）';
    });
  }else{
    // 没有缩略图的图片条目直接看原文件，避免为预览生成一张 2560 的缓存图
    // 大图 = 原图：Eagle 的查看器就是原分辨率，只有原文件缺失才退回 2560 缩略图
    /* 列表 brief 里没有 _hasOriginal（只有 missing），原来恒走 /file，缺失原文件的条目全黑（P1-6）。 */
    const src = it.missing ? `/thumb/${encodeURIComponent(id)}?w=2560` : `/file/${encodeURIComponent(id)}`;
    $('#vStage').innerHTML = `<img src="${src}" alt="" draggable="false">`;
    /* 人脸框图层作为 <img> 的兄弟节点：图片加载失败时 onerror 只摘掉 <img>，
       这个新建的空图层跟着 innerHTML 一起换掉，不会残留上一张的框。 */
    const fl = document.createElement('div');
    fl.className = 'vface'; fl.id = 'vFace'; fl.dataset.for = id;
    $('#vStage').appendChild(fl);
    vFaceSync();
    vFaceLoad(id);
    VZ.scale = 1; VZ.x = 0; VZ.y = 0; VZ.rot = 0; VZ.fit = true;
    const im0 = vImg();
    if(im0){
      /* 原文件浏览器解不了码时退回库内缩略图，两个都失败才摘掉。<img onerror> 原来
         直接 remove()：HEIC / DNG / NEF 这类 Chromium 不认的格式（本机 545 张，5.3%）
         预览就是一片空白，而 Eagle 给每条都存了 *_thumbnail.png，退回 /thumb 必成功。 */
      im0.addEventListener('error', () => {
        if(im0.dataset.fb || src.startsWith('/thumb/')){ im0.remove(); return; }
        im0.dataset.fb = '1';
        im0.src = `/thumb/${encodeURIComponent(id)}?w=2560`;
        im0.addEventListener('load', vFit, {once:true});
      });
      if(im0.complete && im0.naturalWidth) requestAnimationFrame(vFit);
      else im0.addEventListener('load', vFit, {once:true});
    }
  }
  $('#vName').textContent = it.name || id;
  const vi = _orderIdx(id);
  $('#vIdx').textContent = (vi >= 0 ? (vi + 1) : '?') + ' / ' + (state.total || state.order.length);
  $('#vMeta').textContent = [(it.width && it.height) ? `${it.width} × ${it.height}` : '', fmtSize(it.size),
    extOf(it).toUpperCase(), it.star ? '★'.repeat(it.star) : ''].filter(Boolean).join('  ·  ');
  /* 非图片条目没有缩放概念：把上一张的百分比清掉，
     否则切到视频/文本后 #vZoom 还挂着上一张的数字（P2-54）。 */
  if(!vImg()){ const z = $('#vZoom'); if(z) z.textContent = '—'; }
  const wasOpen = $('#viewer').classList.contains('open');
  $('#viewer').classList.add('open');
  /* 焦点移进查看器：它是 aria-modal 的 dialog，不接管焦点的话屏幕阅读器
     仍停在后面的卡片上；preventScroll 避免浏览器把刚打开的全屏层滚偏。
     只在首次打开时聚焦 —— 翻页（openViewer 再次调用）不该把焦点抢回来（P2-57）。 */
  if(!wasOpen) $('#viewer').focus({preventScroll:true});
  /* 幻灯片：每切一张重新计时（slideArm 先清掉上一张的表）。 */
  if(SLIDE.on) slideArm();
}
function closeViewer(){
  const back = state.viewerId;
  $('#viewer').classList.remove('open');
  _teardownStageVideo();
  $('#vStage').innerHTML = '';
  state.viewerId = null;
  /* 删除轮询是查看器内的临时状态，关掉查看器就该停：否则它还会空转到 n>25（约 3s，P2-55）。 */
  if(vTrashTimer){ clearInterval(vTrashTimer); vTrashTimer = null; }
  /* 幻灯片是查看器里的临时状态：关掉查看器必须停表，否则计时器会继续开着下一张（P2-55 同类）。 */
  stopSlideshow();
  /* 焦点还给原来那张卡片（它还在窗口里的话），键盘用户不会掉回文档开头。
     .card 走 roving tabindex，本身可聚焦。先把查看器内的焦点清掉，
     否则关闭后 dialog 与卡片会同时显示焦点环（P2-57）。 */
  if($('#viewer').contains(document.activeElement)) document.activeElement.blur();
  const el = back != null ? state.cards.get(back) : null;
  if(el && document.contains(el)) el.focus({preventScroll:true});
  vDrag = null; VZ.scale = 1; VZ.x = 0; VZ.y = 0; VZ.rot = 0; VZ.fit = true;
}
/* 查看器内 Delete：移入回收站后自动前进到下一张（回收站视图里不处理，避免语义混乱） */
function viewerTrash(){
  const id = state.viewerId; if(!id) return;
  /* 只读库：Delete 不发写请求。runAction 的前置断言也会挡（trash 带 write:1），
     这里提前退出是为了不进入下面的轮询（否则会空转 25 次）。
     但必须给一句反馈：查看器里的 Delete 只走这条路径，静默会让人以为按键没生效（N-2）。 */
  if(!canWrite()){ toast('只读模式：库不可写，修改未保存', 'err'); return; }
  if(viewOf().deleted){ toast('回收站视图里请用右键菜单还原或彻底删除', 'err'); return; }
  const i = _orderIdx(id);
  runAction('trash', [id]);
  /* 上一次删除的轮询可能还没结束（最长 25×120ms ≈ 3s）：先停掉，避免两个轮询并存，
     也避免旧回调结束时的 vTrashTimer = null 把新句柄抹掉（P3 R7）。 */
  if(vTrashTimer){ clearInterval(vTrashTimer); vTrashTimer = null; }
  let n = 0;
  const t = setInterval(() => {
    n++;
    const gone = !state.order.includes(id);
    const del = !!(state.items.get(id) || {}).isDeleted;
    if(gone || del || n > 25){
      clearInterval(t);
      /* 只在句柄还是自己时才清：否则会把下一次删除刚建的轮询句柄抹掉（P3 R7）。 */
      if(vTrashTimer === t) vTrashTimer = null;
      if(!$('#viewer').classList.contains('open')) return;
      if(gone){
        const nx = state.order[i] || state.order[i-1] || state.order[0];
        if(nx) openViewer(nx); else closeViewer();
      }
    }
  }, 120);
  vTrashTimer = t;
}
function viewerStep(d){
  const i = _orderIdx(state.viewerId);
  if(i < 0) return closeViewer();
  const j = i + d;
  if(j < 0) return;
  if(j >= state.order.length){
    if(state.done || state.busy) return;
    /* 加载期间用户可能已经换了视图/筛选（gen 变了），旧闭包里的索引 j 不能再用来定位（P2-56）。 */
    const gen = state.gen;
    return loadPage().then(()=>{ if(gen !== state.gen) return; if(state.order[j]) openViewer(state.order[j]); });
  }
  openViewer(state.order[j]);
}

/* 查看器声明了 aria-modal，但 index.html 没有 inert：焦点陷阱只能用 JS 兜住，
   打开期间 Tab 只在查看器内部循环（P2-58）。 */
document.addEventListener('keydown', e => {
  if(e.key !== 'Tab') return;
  const host = $('#viewer');
  if(!host || !host.classList.contains('open')) return;
  const f = Array.from(host.querySelectorAll('button, [href], input, select, textarea, [tabindex]:not([tabindex="-1"])'))
    .filter(el => !el.disabled && el.getClientRects().length);
  if(!f.length){ e.preventDefault(); host.focus({preventScroll:true}); return; }
  const first = f[0], last = f[f.length - 1], cur = document.activeElement;
  if(e.shiftKey && (cur === first || !host.contains(cur))){ e.preventDefault(); last.focus(); }
  else if(!e.shiftKey && (cur === last || !host.contains(cur))){ e.preventDefault(); first.focus(); }
}, true);

vFaceBtnInit();
vSlideBtnInit();

