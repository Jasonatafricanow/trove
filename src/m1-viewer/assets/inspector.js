/* inspector.js — 检查器与写入：右侧检查器、条目详情/多选汇总、批量写回与撤销、定位原文件。 */

/* ==========================================================================
   检查器
   ========================================================================== */
/* 手动开合的唯一入口（工具栏按钮 / 快捷键 / 设置里的勾选 / 关闭按钮都走它）：
   这里同时记下「用户希望检查器是开是关」，自动路径只读这个意愿，不反过来改它。 */
function setInspector(open){
  const changed = !!open !== !!state.inspector;
  state.inspector = open;
  state.inspectorPinned = open;
  if(changed && typeof markPanelTransition === 'function') markPanelTransition();
  $('#app').classList.toggle('with-inspector', open);
  if(typeof syncToolbarStates === 'function') syncToolbarStates();
  /* 偏好落盘：savePrefs 的载荷里有 inspector（theme.js:77-85），启动时也读回来（main.js:1056）。
     这里不写就出现「关掉检查器 → 刷新又打开」：只有中途碰过别的设置才会被顺带存下来（N-3）。 */
  savePrefs();
}
/* 自动路径（选中条目 / 分页 / 写入后刷新）专用的展开：用户手动收起过就不再弹回来（P1-1）。 */
function ensureInspector(){
  if(!state.inspectorPinned) return;
  const changed = !state.inspector;
  state.inspector = true;
  if(changed && typeof markPanelTransition === 'function') markPanelTransition();
  $('#app').classList.add('with-inspector');
  if(typeof syncToolbarStates === 'function') syncToolbarStates();
}
/* 侧栏折叠：CSS 里本来就有 #app.no-sidebar，只是没人切它。
   折起来之后在左上角留一个小按钮，否则用户就没路把它打开了。 */
function setSidebar(open){
  const changed = !!open !== !!state.sidebar;
  state.sidebar = open;
  if(changed && typeof markPanelTransition === 'function') markPanelTransition();
  $('#app').classList.toggle('no-sidebar', !open);
  const b = $('#sideOpen'); if(b) b.style.display = open ? 'none' : 'flex';
  savePrefs();
}
function viewTitleText(){
  const base = viewTitleBase();
  /* 全库范围必须写在标题上（3.6.13）：否则站在「文件夹 A」里看到的是全库结果，界面在说谎。 */
  return state.scope === 'library' ? base + ' · 全库范围' : base;
}
function viewTitleBase(){
  const v = viewOf();
  if(state.folder){ const f = (state.folders||[]).find(x=>x.id===state.folder); return f ? f.name : '文件夹'; }
  if(state.tag) return '标签 · ' + state.tag;
  return v.label || '全部';
}
function renderViewTitle(){ $('#viewTitle').textContent = viewTitleText(); }

/* 汇总缓存：key → {count, bytes} */
const summaryCache = new Map();
let summaryKeyShown = null;
/* 汇总缓存的 key 必须覆盖全部会改变命中集合的状态：颜色/形状是纯前端筛选，
   智能文件夹与条件树只在 buildParams 里 —— 漏掉任何一个，切完筛选检查器显示的还是上一次的数字（P1-11）。
   排除态（state.ex）与搜索范围（state.scope）同样是命中集合的输入：ex 的颜色/形状/人物走纯前端过滤
   （clientOk / hasClientFilter 读 state.ex），scope='library' 会忽略导航位置（api.js:299 buildParams），
   两者漏出 key 会让检查器沿用上一轮的计数。 */
function summaryKey(){
  const ex = state.ex;
  return [buildQuery(), state.scope, state.folder, state.tag, state.ext, state.view,
    state.f.colors.join(','), state.f.shapes.join(','), state.sf || '',
    ex.tag || '', ex.folder || '', ex.ext || '', ex.star == null ? '' : ex.star,
    ex.colors.join(','), ex.shapes.join(','), ex.people.join(','),
    state.conditions ? JSON.stringify(state.conditions) : ''].join('|');
}
/* 空闲态（没有选中任何条目）渲染成一份「库概览」：库规模 / 类型分布 / 当前结果 /
   生效条件 / 快捷操作。Eagle 在这个位置只有「文件数 + 占用空间」两行，下面一大片留白；
   这里把它铺满，数据全部来自已有来源，没有为此新增任何接口。
   原先这里还有一块「标签订阅」标签云，已删除：Eagle 的检查器空闲态没有这一块
   （方案 P-08 / B2-7），而且标签列表在侧栏已有独立入口，检查器里再铺一遍只是重复。
   标签筛选能力没有丢 —— 侧栏 #tags 列表仍可点选。 */
/* 动态氛围光底：单选条目时把主色 RGB 写进根变量并点亮 #ambientBg；空闲/多选态回到纯雕塑底 */
/* 优先挑选色谱里最具代表性的彩色色相，跳过纯黑白灰以免白底发灰 */
function pickAuraColor(palettes, fallback){
  const list = Array.isArray(palettes) ? palettes : [];
  for(const p of list){
    const c = p && p.color;
    if(!Array.isArray(c) || c.length < 3) continue;
    const chroma = Math.max(c[0], c[1], c[2]) - Math.min(c[0], c[1], c[2]);
    if(chroma >= 28) return c;
  }
  return (list[0] && list[0].color) || fallback;
}
function setAmbientAura(rgb){
  if(Array.isArray(rgb) && rgb.length >= 3){
    const r = Math.round(Number(rgb[0]) || 0);
    const g = Math.round(Number(rgb[1]) || 0);
    const b = Math.round(Number(rgb[2]) || 0);
    /* 过滤极暗接近纯黑的主色，避免在白底上形成灰污感 */
    const lum = (r * 0.299 + g * 0.587 + b * 0.114);
    const lift = lum < 56 ? (56 - lum) * 0.75 : 0;
    const s = document.documentElement.style;
    s.setProperty('--aura-r', String(Math.min(255, Math.round(r + lift))));
    s.setProperty('--aura-g', String(Math.min(255, Math.round(g + lift))));
    s.setProperty('--aura-b', String(Math.min(255, Math.round(b + lift))));
    document.body.classList.add('has-aura');
  }else{
    clearAmbientAura();
  }
}
function clearAmbientAura(){
  document.body.classList.remove('has-aura');
}
/* 释放检查器预览区内的视频解码器与媒体管线句柄，防止切换条目/合拢时占用解码内存 */
function _teardownVideos(root){
  if(!root || !root.querySelectorAll) return;
  root.querySelectorAll('video').forEach(v => {
    try{ v.pause(); v.removeAttribute('src'); v.load(); }catch(_){}
  });
}
/* 检查器液态分裂状态切换：split=true 展开右上预览玻璃模块；false 合回一整块 */
function setInspectorSplit(on, topHtml){
  const insp = $('#inspector'), top = $('#inspTop');
  if(!insp || !top) return;
  _teardownVideos(top);
  if(on){
    top.innerHTML = topHtml || '';
    top.setAttribute('aria-hidden', 'false');
    insp.classList.add('split');
  }else{
    insp.classList.remove('split');
    top.setAttribute('aria-hidden', 'true');
    top.innerHTML = '';
  }
}
function summaryFromLoaded(){
  if(!hasClientFilter() && !viewOf().shuffle && typeof state.totalBytes === 'number'){
    return {count: state.total, bytes: state.totalBytes, truncated: false};
  }
  if(state.done){
    let bytes = 0;
    for(const id of state.order){
      const it = state.items.get(id);
      if(it) bytes += (+it.size || 0);
    }
    return {count: state.order.length, bytes, truncated: false};
  }
  return null;
}
function paintSummaryResult(res){
  const c = $('#sumCount'), b = $('#sumBytes');
  if(c) c.textContent = res.count.toLocaleString();
  if(b) b.textContent = fmtBytes(res.bytes);
  const tr = $('#sumTrunc'); if(tr) tr.hidden = !res.truncated;
}
async function showSummary(){
  ensureInspector();
  setInspectorSplit(false);
  clearAmbientAura();
  $('#iname').textContent = viewTitleText();
  const key = summaryKey();
  summaryKeyShown = key;
  const ready = summaryCache.get(key) || summaryFromLoaded();
  if(ready) summaryCache.set(key, ready);
  $('#ibody').innerHTML = summaryHtml(ready);
  const hb = $('#inspHelp'); if(hb) hb.onclick = dlgShortcuts;
  if(!state.itemCount && state.total > 0) fillLibCount(key);
  if(ready || state.busy) return;
  const res = await computeSummary(key);
  if(!res || summaryKeyShown !== key) return;
  summaryCache.set(key, res);
  paintSummaryResult(res);
}
function summaryHtml(cached){
  const exts = (state.exts || []).filter(e => e.count > 0);
  const topExts = exts.slice(0, 6);
  const rest = exts.slice(6).reduce((s, e) => s + e.count, 0);
  const maxCnt = Math.max(1, ...topExts.map(e => e.count), rest);
  const extBars = topExts.map(e => {
    const pct = Math.max(6, Math.round((e.count / maxCnt) * 100));
    return `<div class="ext-row"><span class="ext-name">${esc(e.ext || '—')}</span>
      <span class="ext-track"><i class="ext-fill" style="width:${pct}%"></i></span>
      <span class="ext-cnt">${e.count.toLocaleString()}</span></div>`;
  }).join('') + (rest ? `<div class="ext-row"><span class="ext-name">其他</span>
      <span class="ext-track"><i class="ext-fill" style="width:${Math.max(6, Math.round((rest / maxCnt) * 100))}%"></i></span>
      <span class="ext-cnt">${rest.toLocaleString()}</span></div>` : '');
  const libItemsTxt = state.itemCount ? state.itemCount.toLocaleString() : '—';
  return `
    <div class="sec">
      <div class="subhead">库概览</div>
      <div class="stat-grid">
        <div class="stat-card"><span class="stat-lbl">条目总数</span><span class="stat-val" id="sumItems">${libItemsTxt}</span></div>
        <div class="stat-card"><span class="stat-lbl">文件夹</span><span class="stat-val">${(state.folders || []).length.toLocaleString()}</span></div>
      </div>
      <table class="kv num">
        <tr><td>标签</td><td>${(state.tags || []).length.toLocaleString()}</td></tr>
        <tr><td>智能文件夹</td><td>${(state.smartFolders || []).length.toLocaleString()}</td></tr>
      </table>
    </div>
    ${extBars ? `<div class="sec"><div class="subhead">类型分布</div><div class="ext-bars">${extBars}</div></div>` : ''}
    <div class="sec">
      <div class="subhead">当前结果</div>
      <table class="kv num">
        <tr><td>文件数</td><td id="sumCount">${cached ? cached.count.toLocaleString() : '计算中…'}</td></tr>
        <tr><td>占用空间</td><td id="sumBytes">${cached ? fmtBytes(cached.bytes) : '…'}</td></tr>
        <tr id="sumTrunc"${cached && cached.truncated ? '' : ' hidden'}><td colspan="2" style="color:var(--text-3)">已达统计上限（6000 条），以下为部分统计</td></tr>
      </table>
    </div>
    ${activeFilterList().length ? `<div class="sec"><div class="subhead">生效条件</div>
      <div style="display:flex;flex-wrap:wrap;gap:4px">${activeFilterList().map(c=>`<span class="fchip">${esc(c.text)}</span>`).join('')}</div></div>` : ''}
    <div class="sec">
      <div class="subhead">快捷操作</div>
      <div class="insp-acts">${idleActionsHtml()}</div>
    </div>
    <button class="insphelp" id="inspHelp" title="快捷键与操作速查" aria-label="快捷键与操作速查">?</button>`;
}
/* 空闲态能用的 ACTIONS 只有这两个：其余动作都要求先选中条目（sel:'n' / sel:1），
   摆在这里只会是点了没反应的死按钮。按钮走 #inspector 的 [data-act] 委托
   （dialogs.js 的 runAction → canRun），与条目面板、多选面板共用同一套分发。 */
const IDLE_BTN_ORDER = ['selectAll', 'undo'];
function idleActionsHtml(){
  const ro = state.write && !state.write.enabled;
  return IDLE_BTN_ORDER.map(id => {
    const a = actById(id); if(!a) return '';
    const dis = (a.write && ro) ? ' disabled' : '';
    return `<button class="btn" data-act="${a.id}"${dis}>${ICON[a.icon] || ''}${esc(a.label.replace('…', ''))}</button>`;
  }).join('');
}
/* 仅当 state.itemCount 尚未同步时回退读一次 /api/library */
async function fillLibCount(key){
  try{
    const {data} = await api('/api/library');
    state.itemCount = +data.itemCount || 0;
    if(summaryKeyShown !== key) return;
    const el = $('#sumItems');
    if(el) el.textContent = state.itemCount.toLocaleString();
  }catch(_){}
}
/* 汇总上限：仅用于超大图库 + 纯前端过滤且未加载完的兜底路径。 */
const SUMMARY_MAX_PAGES = 12;
async function computeSummary(key){
  let off = 0, bytes = 0, count = 0, guard = 0, truncated = true;
  try{
    while(guard++ < SUMMARY_MAX_PAGES){
      const {data} = await api('/api/items?'+buildParams(off, 500));
      let items = filterForView(data.items);
      if(hasClientFilter()) items = items.filter(clientOk);
      for(const it of items){ bytes += (+it.size || 0); count++; }
      off += data.items.length;
      if(data.items.length < 500 || off >= data.total){ truncated = false; break; }
    }
  }catch(_){ return null; }
  return {count, bytes, truncated};
}
function updateInspectorIfSummary(fromLoaded){
  if(state.sel.size) return;
  const key = summaryKey();
  if(summaryKeyShown !== key){ showSummary(); return; }
  if(fromLoaded && !summaryCache.has(key)){
    const res = summaryFromLoaded();
    if(res){
      summaryCache.set(key, res);
      paintSummaryResult(res);
    }else if(!state.busy){
      computeSummary(key).then(r => {
        if(!r || summaryKeyShown !== key) return;
        summaryCache.set(key, r);
        paintSummaryResult(r);
      });
    }
  }
}
async function showMulti(){
  /* 取消最后一个选中时 nav.js 也会调到这里：没有选中就回落到汇总面板，
     不能显示「已选 0 项」并停住（P1-13）。 */
  if(!state.sel.size){ showSummary(); return; }
  ensureInspector();
  setInspectorSplit(false);
  clearAmbientAura();
  $('#iname').textContent = `已选 ${state.sel.size} 项`;
  const ids = selectedIds();
  let bytes = 0;
  for(const id of ids){ const it = state.items.get(id); if(it) bytes += (+it.size || 0); }
  $('#ibody').innerHTML = `
    <div class="sec">
      <div class="subhead">批量选择</div>
      <div class="bigstat">${ids.length.toLocaleString()} 项</div>
      <div class="sumrow"><span style="color:var(--text-3)">合计（已加载）</span><b>${fmtBytes(bytes)}</b></div>
    </div>
    <div class="subhead">批量操作</div>
    <div class="insp-acts">
      ${multiButtonsHtml()}
    </div>`;
}
async function showInspector(id, keepScroll){
  if(!id){ showSummary(); return; }
  const it = state.items.get(id);
  ensureInspector();
  let m = it;
  // 这里只把完整元数据交给渲染函数，不改 state.items（brief 里的 palette 等字段要留着）
  try{ const r = await api('/api/item/'+encodeURIComponent(id)); m = r.data; }
  catch(e){ toast('读取条目失败：'+e.message, 'err'); }
  /* 标题与正文一起在请求返回后才渲染：先写 #iname 再 await，框选 / 快速连点时会出现
     标题已是新条目、正文还是上一张（P1-12）。判定只看「这个 id 仍是当前唯一选中项」——
     框选（dnd.js:207）只写 state.sel、不写 state.focus，不能只看 focus。 */
  if(state.sel.size !== 1 || !state.sel.has(id)) return;
  $('#iname').textContent = (m && m.name) || it?.name || id;
  renderItemPane(m, keepScroll);
}
function renderItemPane(m, keepScroll){
  const pal = (m.palettes||[]).map(p=>{
    const grow = Math.max(8, Math.round(Number(p.ratio) || 15));
    return `<div class="sw" title="${esc((p.color||[]).join(','))} · ${esc(p.ratio)}%" data-color="${(p.color||[]).join(',')}"
      style="flex:${grow} 1 0;background:rgb(${(p.color||[]).join(',')})"></div>`;
  }).join('');
  const tags = (m.tags||[]).map(t=>`<span class="tag">${esc(t)}<button data-untag="${esc(t)}" title="移除" aria-label="移除">${ICON.close}</button></span>`).join('')
    || '<span style="color:var(--text-3);font-size:var(--f12)">无</span>';
  const stars = [1,2,3,4,5].map(v=>`<span class="${(m.star||0)>=v?'on':''}" data-star="${v}">★</span>`).join('');
  const rgb = (m.palettes||[{}])[0]?.color || state.items.get(m.id)?.palette;
  setAmbientAura(pickAuraColor(m.palettes, rgb));
  const tint = Array.isArray(rgb) ? `background:linear-gradient(155deg,rgba(${rgb.join(',')},.5),rgba(${rgb.join(',')},.2)),var(--tprev-bg)` : '';
  let stage;
  if(isVideo(m)) stage = `<video src="/file/${encodeURIComponent(m.id)}" controls preload="metadata"></video>`;
  else if(isText(m)) stage = `<pre class="vtext" data-vid="${esc(m.id)}">读取中…</pre>`;
  else if(m._hasThumb || isImgExt(extOf(m)))
    stage = `<img src="/thumb/${encodeURIComponent(m.id)}?w=1280" alt=""
      onerror="this.remove()">`;
  else stage = `<div class="ph" style="position:absolute;inset:0;display:flex;${tint}">${ICON.file}
      <span class="phext">${esc(extOf(m)||'?')}</span></div>`;
  const pillMeta = [m.width && m.height ? `${m.width}×${m.height}` : '', extOf(m) ? extOf(m).toUpperCase() : ''].filter(Boolean).join(' · ');
  const topHtml = `<div class="preview" style="position:relative${stage.indexOf('class="ph"') >= 0 ? ';min-height:150px' : ''}">${stage}<div class="facebox-layer" id="faceBox" data-for="${esc(m.id)}"></div>${pillMeta ? `<span class="prev-pill">${esc(pillMeta)}</span>` : ''}</div>`;
  setInspectorSplit(true, topHtml);
  $('#ibody').innerHTML = `
    <div id="facePeople" hidden>
      <div class="subhead">人物（点击筛选同一个人）</div>
      <div class="fplist" id="facePeopleList"></div>
    </div>
    ${pal ? `<div><div class="subhead">主色（点击按颜色筛选）</div><div class="swatches">${pal}</div></div>` : ''}
    <div>
      <div class="subhead">标签</div>
      <div class="taglist" id="taglist">${tags}<button class="tag-add" data-act="tag" title="添加标签" aria-label="添加标签">${ICON.plus}</button></div>
    </div>
    <div>
      <div class="subhead">文件夹</div>
      <div style="font-size:var(--f13);color:var(--text-2);line-height:1.5">${(m.folders||[]).map(fid=>esc((state.folders||[]).find(x=>x.id===fid)?.name || fid)).join('、')||'<span style="color:var(--text-3);font-size:var(--f12)">未归类</span>'}</div>
    </div>
    <div><div class="subhead">标注</div>
      <textarea class="inp" id="anno" rows="2" style="width:100%" placeholder="备注为空">${esc(m.annotation||'')}</textarea>
      <input class="inp" id="url" style="width:100%;margin-top:var(--s1)" placeholder="来源 URL" value="${esc(m.url||'')}"></div>
    <div>
      <div class="subhead">基本信息</div>
      <table class="kv">
        <tr><td>${ICON.star}评分</td><td><div class="stars" id="stars">${stars}<span class="star-clear${m.star ? '' : ' muted'}" data-star="0" title="清除评分">清除</span></div></td></tr>
        <tr><td>${ICON.fName}文件名</td><td>${esc(m.name)}</td></tr>
        <tr><td>${ICON.fDim}分辨率</td><td>${m.width||'?'} × ${m.height||'?'}</td></tr>
        <tr><td>${ICON.format}类型</td><td>${esc(extOf(m))}${m.duration ? ' · '+fmtDur(m.duration) : ''}</td></tr>
        <tr><td>${ICON.fSize}体积</td><td>${fmtSize(m.size)}</td></tr>
        <tr><td>${ICON.fDate}导入</td><td>${fmtDate(m.btime)}</td></tr>
        <tr><td>${ICON.fDate}文件</td><td>${fmtDate(m.mtime)}</td></tr>
        <tr><td>${ICON.trash}回收站</td><td>${m.isDeleted?'是':'否'}</td></tr>
        <tr><td>${ICON.folder}目录</td><td><code>${esc(m._dir)}</code></td></tr>
        <tr><td>${ICON.fTag}id</td><td><code>${esc(m.id)}</code></td></tr>
      </table>
    </div>
${inspectorButtonsHtml(m.isDeleted)}`;
  if(!keepScroll){ const ib = $('#ibody'); if(ib) ib.scrollTop = 0; }
  faceBoxes(m);
  faceClicks();   /* 框与「人物」区都刚进 DOM，委托挂上 */
  /* 液态分裂展开动画结束后再对齐一次人脸框，先摘旧监听避免快速连点叠出重复回调 */
  const topEl = $('#inspTop');
  if(topEl){
    topEl.removeEventListener('transitionend', fitFaceBoxes);
    topEl.addEventListener('transitionend', fitFaceBoxes, {once:true});
  }
  // 文本类条目：把内容填进右上预览槽
  const tp = ($('#inspTop') && $('#inspTop').querySelector('[data-vid]')) || $('#ibody').querySelector('[data-vid]');
  if(tp){
    fetchText(m).then(txt=>{
      const host = ($('#inspTop') && $('#inspTop').querySelector('[data-vid]')) || $('#ibody').querySelector('[data-vid]');
      if(host && host.dataset.vid === m.id) host.textContent = (txt && txt.length) ? txt : '（无法读取文本内容）';
    });
  }
}

/* ==========================================================================
   人脸框叠加
   库外索引里这个条目的人脸框（原图像素）叠在预览图上。索引没建、运行时没了、
   条目本来就没脸 —— 三种情况都只是没有框，不该弹任何错误。
   ========================================================================== */
/* 图层贴住图片的**实际渲染矩形**：图片被 max-width/max-height 居中缩放，
   用容器百分比会错位。窗口缩放 / 图片异步加载后都要重算一次。 */
function fitFaceBoxes(){
  const layer = document.getElementById('faceBox');
  if(!layer) return;
  const prev = layer.parentElement, img = prev && prev.querySelector('img');
  if(!img) return;
  const p = prev.getBoundingClientRect(), r = img.getBoundingClientRect();
  if(!r.width || !r.height) return;
  layer.style.left = (r.left - p.left) + 'px';
  layer.style.top = (r.top - p.top) + 'px';
  layer.style.width = r.width + 'px';
  layer.style.height = r.height + 'px';
}
async function faceBoxes(m){
  const layer = document.getElementById('faceBox');
  if(!layer || !m || !m.width || !m.height) return;
  if(!(m._hasThumb || isImgExt(extOf(m)))) return;
  let faces = [];
  try{ faces = ((await api('/api/face/item/' + encodeURIComponent(m.id))).data || {}).faces || []; }
  catch(_){ return; }
  /* 请求回来时用户可能已经切到别的条目：只有还是同一张图才画 */
  const cur = document.getElementById('faceBox');
  if(!cur || cur.dataset.for !== m.id || !faces.length) return;
  cur.innerHTML = faces.map(f => {
    const b = f.box || [];
    if(b.length < 4) return '';
    const w = (b[2] - b[0]) / m.width * 100, h = (b[3] - b[1]) / m.height * 100;
    if(!(w > 0) || !(h > 0)) return '';
    const x = b[0] / m.width * 100, y = b[1] / m.height * 100;
    const lab = String(f.label || '');
    return `<i${lab ? ` data-person="${esc(lab)}"` : ''} style="left:${x.toFixed(3)}%;top:${y.toFixed(3)}%;width:${w.toFixed(3)}%;height:${h.toFixed(3)}%"
      title="${esc(lab)} ${(Number(f.score) || 0).toFixed(2)}"></i>`;
  }).join('');
  fitFaceBoxes();
  const img = cur.parentElement.querySelector('img');
  if(img && !img.complete) img.addEventListener('load', fitFaceBoxes, {once:true});
  facePeopleList(faces);
}
/* 检查器里的两个人脸入口（预览上的框、下面的「人物」区）都挂这一份委托：
   点了走 ppView —— 与左栏人物列表、条件构建器里选「人物」是同一条路径。
   带 data-person 的值是**标签**（_people 里存的就是标签）；查不到人物的脸不挂，
   点了也筛不出东西，摆着只会骗人。 */
function faceClicks(){
  const go = e => {
    const el = e.target.closest('[data-person]');
    if(!el) return;
    e.preventDefault();
    e.stopPropagation();
    if(typeof ppView === 'function') ppView(el.dataset.person);
  };
  const fb = document.getElementById('faceBox'); if(fb) fb.onclick = go;
  const fp = document.getElementById('facePeopleList'); if(fp) fp.onclick = go;
}
/* 「人物」区：这张图里的每个人一行 —— 人物封面 + 名字 + 名下条目数。
   同一张脸出现两次（重复检测）只留一行；条目数是后端在同一个响应里给的，不额外发请求。 */
function facePeopleList(faces){
  const box = document.getElementById('facePeople');
  const host = document.getElementById('facePeopleList');
  if(!box || !host) return;
  const seen = new Set(), rows = [];
  for(const f of faces || []){
    const lab = String(f.label || '');
    if(!lab || seen.has(lab)) continue;
    seen.add(lab);
    const pid = String(f.person || '');
    const n = Number(f.items) || 0;
    rows.push(`<button type="button" class="fp" data-person="${esc(lab)}" title="按「${esc(lab)}」筛选">
      ${pid ? `<img src="/api/face/crop/${encodeURIComponent(pid)}" alt="" loading="lazy" onerror="this.remove()">` : ''}
      <span>${esc(lab)}</span>${n ? `<span class="n">${n.toLocaleString()}</span>` : ''}</button>`);
  }
  if(!rows.length){ box.hidden = true; host.innerHTML = ''; return; }
  box.hidden = false;
  host.innerHTML = rows.join('');
}
window.addEventListener('resize', fitFaceBoxes);

/* ==========================================================================
   写入
   ========================================================================== */
async function write(body, label){
  /* 写操作用自己的锁：以前跟加载共用 busy，加载还没完时点标签/评分会被静默丢掉。
     互斥本身是刻意设计，但命中锁时不能像以前那样静默 return —— 用户会以为点了没反应（P3）。 */
  if(state.writing){ toast('上一个写入还在进行，请稍候', 'warn'); return; }
  state.writing = true;
  try{
    const {data} = await api('/api/item/update', body);
    if(!data.updated){ toast('没有需要变更的条目'); return; }
    toast(`${label||'已更新'}（${data.updated} 条）`, 'ok', true);
    summaryCache.clear();
    clearColorKeyCache();          // 主色可能变了，颜色分桶缓存作废（P1-14）
    await refreshItems(body.ids || []);
    markCardsDone(body.ids);      // 网格 Success 态：受影响的卡片短暂标一下「刚改过」
    await refreshLibraryMeta();
  }catch(e){
    toast(e.code==='write_refused' ? '被守卫拒绝：'+e.message
        : e.code==='read_only' ? '只读模式：'+e.message
        : '写入失败：'+e.message, 'err');
  }finally{ state.writing = false; }
}
async function refreshItems(ids){
  /* 批量一次拉取（按 150 条分片避免 URL 过长），替代逐条发最多 300 个 GET /api/item/<id> 请求。
     同时原地重绑定卡片、离视图卡片走 wallRecycleCard 回收池，消除 DOM/缩略图泄漏与 O(K·N) splice。 */
  const targets = (ids || []).filter(id => state.cards.has(id)).slice(0, 300);
  if(targets.length){
    const freshMap = new Map();
    const chunks = [];
    for(let i = 0; i < targets.length; i += 150) chunks.push(targets.slice(i, i + 150));
    await Promise.all(chunks.map(async ch => {
      try{
        const qs = new URLSearchParams({ids: ch.join(','), includeDeleted: '1', limit: String(ch.length)});
        const {data} = await api('/api/items?' + qs);
        for(const row of (data && data.items) || []) freshMap.set(row.id, row);
      }catch(_){}
    }));
    const v = viewOf();
    const removed = new Set();
    const tagLow = state.tag ? state.tag.toLowerCase() : null;
    for(const id of targets){
      const data = freshMap.get(id);
      const it = state.items.get(id);
      if(!data || !it) continue;
      Object.assign(it, data);
      let stillInView = v.deleted ? data.isDeleted : !data.isDeleted;
      if(stillInView){
        const _tags = data.tags || [], _fds = data.folders || [];
        if(v.untagged) stillInView = _tags.length === 0;
        else if(v.unfiled) stillInView = _fds.length === 0;
        else if(tagLow) stillInView = _tags.some(t => String(t).toLowerCase() === tagLow);
      }
      const old = state.cards.get(id);
      if(!stillInView){
        if(old){ wallRecycleCard(LIBW, id, old); state.cards.delete(id); }
        removed.add(id);
        state.ids.delete(id); state.sel.delete(id);
        if(state.total > 0) state.total--;
        continue;
      }
      if(old && old.parentNode){
        wallCleanCard(LIBW, id, old);
        wallBindCard(LIBW, old, it, false);
        if(LIBW.opts.hoverBtns) ensureCardHover(LIBW, old);
      }
    }
    if(removed.size) state.order = state.order.filter(id => !removed.has(id));
  }
  reflow(true);
  updateCount();
  if(state.sel.size === 1) showInspector(selectedIds()[0], true);
  else if(state.sel.size > 1) showMulti();
  else showSummary();
}
async function doUndo(){
  try{
    const {data} = await api('/api/undo', {});
    toast(`已撤销「${data.op||''}」：还原 ${data.restored} 个文件`, 'ok');
    summaryCache.clear();
    clearColorKeyCache();
    await refreshLibraryMeta(); reload();
  }catch(e){
    toast(e.code==='no_journal' ? '没有可撤销的操作'
        : e.code==='read_only' ? '只读模式：'+e.message
        : '撤销失败：'+e.message, 'err');
  }
}
function copyText(text, label){
  navigator.clipboard.writeText(text).then(()=>toast(label||'已复制','ok'), ()=>toast('复制失败','err'));
}

/* 在系统文件管理器里定位原文件（Eagle 的"在访达中显示"）。
   多选时只定位第一条——一次弹出十几个资源管理器窗口比不弹更烦，用户多数
   也只想看"这个文件到底在哪"。失败只 toast，不影响库。 */
async function revealItems(ids){
  const id = (ids || []).find(i => state.items.get(i)?.path);
  if(!id){ toast('这些条目没有原文件（可能已被外部删除）','warn'); return; }
  try{
    await api('/api/reveal', {ids:[id]});
    const fm = IS_MAC ? '访达' : '文件管理器';
    toast(ids.length > 1 ? `已在${fm}中定位第 1 项（共 ${ids.length} 项）` : `已在${fm}中定位`,'ok');
  }catch(e){ toast('定位失败：'+e.message,'err'); }
}

