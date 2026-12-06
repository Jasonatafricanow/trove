/* ==========================================================================
   人物管理页（2026-10-07）
   --------------------------------------------------------------------------
   形态：一等页面（#peopleView），不是弹层。理由写在 nav.js 的「页面维度」一节：
   它要虚拟滚动、要留住滚动位置、要一整套搜索/筛选/排序，弹层给不了这三样。

   数据：GET /api/face/people 一次拿全量（真库实测 1418 人 / 213KB / 68ms），
   搜索、筛选、排序全在前端做；服务端分页等真有需要再加。GET /api/face/status
   要 615ms（它得遍历 398MB 的运行时与模型目录），所以它只补顶部那行状态，
   绝不挡列表 —— 列表先画，状态后到。

   渲染：左侧固定行高虚拟滚动（head 34 / row 56 / fold 40 + 480px 过扫），
   只把可视窗口里的行挂在 DOM 上；行节点按「条目下标」缓存，数据一变整批换掉。
   右侧详情的照片墙就是主图库那一套（grid.js 的 wall*）的第二个实例：卡片、瀑布流摆位、
   虚拟滚动窗口、悬停放大预览全部同一份代码，连缩放 / 布局 / 筛选都共用同一份工具栏与
   state（见 nav.js 的 altPageReload 与 people.css 里 header 的取舍）；差别只有三条 ——
   单击选中、双击回全库看位置、没有右侧检查器。点图协议见 ppvWallOpen。

   改名（用户抱怨的核心）：只就地打补丁 —— 改这条数据、改它那一行 DOM、改详情头、
   改侧栏那一行、改生效中的筛选条件，然后收工。不重建列表、不重排序、不 reload：
   改完名字那一行立刻从眼皮底下跳走，正是原来那个「改一次名就刷新到主页面」的毛病。
   ========================================================================== */

const PP_ROW_H = 56, PP_HEAD_H = 34, PP_FOLD_H = 40;
const PP_OVERSCAN = 480;      /* 上下各多渲染 480px：滚轮快甩时不至于露白 */
const PP_MARK_MAX = 300;      /* 批量操作的上限：再多就该用「按标签筛选」而不是手点 */
const PPV_FILTER_LABEL = {all:'全部', named:'已命名', unnamed:'未命名', single:'单张脸'};

const PPV = {
  loaded:false, loading:false, err:'',
  st:null, setup:null,            /* /api/face/status 与 /api/face/setup/status */
  people:[], byId:new Map(),      /* 服务端原始清单 */
  rows:[], entries:[], tops:[], total:0, index:new Map(),
  q:'', filter:'all', sort:'count', foldSingle:true, folded:new Set(),
  sel:null, marks:new Set(), anchor:null,
  detail:null, dtoken:0, wtok:0,
  noopHinted:false,               /* 人物列表态「主工具栏控件不作用于这一面」的提示只给一次 */
  nodes:new Map(), wired:false,
  scanRunning:false, scanTimer:0, installTimer:0, scanFails:0,
  scanInFlight:false, installInFlight:false, searchTimer:0,
};

function ppvEl(id){ return document.getElementById(id); }
/* 打标签是人脸功能里唯一会写库的动作：门禁只读时按钮置灰（服务端也会再拦一道）。
   改名 / 合并 / 拆分 / 移动只写库外索引（决策 53），只读模式下照常可用。 */
function ppvCanWrite(){ return (typeof canWrite === 'function') ? !!canWrite() : true; }
function ppvPerson(pid){ return PPV.byId.get(pid) || null; }
function ppvAttr(s){ return esc(s); }
function ppvCover(p){
  return p.hasCrop ? '<img src="/api/face/crop/' + encodeURIComponent(p.id) + '" alt="" loading="lazy">' : '<span class="ppph">人</span>';
}
function ppvNameHTML(p){
  return p.name ? esc(p.name) : '<span class="ppunnamed">' + esc(p.label) + '</span>';
}

/* ==========================================================================
   照片墙：与主图库同一份引擎（grid.js 的 wall*）
   --------------------------------------------------------------------------
   用户 2026-10-07 的架构要求：这里不许再写第二套图片墙（m00841），也不许是一面
   「什么都改不了」的墙（m01210：没有缩放、没有筛选、没有布局切换）。所以详情里的
   照片墙就是 LIBW 那一套 —— 卡片模板、瀑布流摆位、虚拟滚动窗口、悬停放大预览、
   缩放 / 布局 / 间距 / 卡片信息全部复用；工具栏也是主图库那一份（people.css 让 header
   在人物页照常显示），筛选 / 搜索 / 排序 / 分组共用同一份 state 与同一条查询管线
   （见 ppvWallLoad 与 nav.js 的 altPageReload）。
   与库视图的差别只剩三条：卡片上没有悬浮按钮、不可拖拽、不挂列表列头 / 图集 / 哨兵。
   layout 也共享 —— 在库视图选的瀑布流 / 对齐流 / 裁切流，人物页看到的同一套。
   ========================================================================== */
/* 提示语刻意收短：照片墙说明行右边还有四个动作按钮，提示一长就换行、把这行撑成两条。
   「缩放/布局/筛选」不必再说 —— 它们就在上面那条共享工具条上，看得见。 */
const PPW_HINT = macText('单击选中 · Ctrl/Shift 多选 · 双击回图库看位置');
const PPW = wallRegister(wallMake('#ppdWall', '#ppdWallScroll', {
  share: ['layout', 'cardInfo', 'zoom', 'gaps', 'hoverPrev'],
  opts: {hoverBtns:false, draggable:false},
}));
/* 换人 / 换页时把墙清干净：优先走 wallClearHost 回收卡片与中止在途缩略图，避免 DOM/连接泄漏 */
function ppvWallReset(){
  if(typeof hideHoverPreview === 'function') hideHoverPreview();
  if(typeof wallClearHost === 'function') wallClearHost(PPW);
  else{ PPW.cards.clear(); PPW.bandEls.clear(); }
  PPW.items = new Map(); PPW.order = []; PPW.place = []; PPW.bands = [];
  PPW.sel.clear(); PPW.focus = null; PPW.anchor = null;
}

/* ==========================================================================
   入口（nav.js 的 renderPage / enterPeoplePage 调这里）
   ========================================================================== */
function peoplePageRender(){
  ppvWire();
  if(PPV.loaded){
    ppvPaint();                 /* 先用缓存把界面立起来 */
    ppvLoad(true);              /* 再悄悄重拉一遍（68ms），保持数据新鲜 */
  }else{
    ppvSkeleton();
    ppvLoad(false);
  }
}

function ppvSkeleton(){
  const host = ppvEl('ppRows');
  if(host){
    host.style.height = (PP_ROW_H * 8) + 'px';
    const sk = [];
    for(let i=0;i<8;i++) sk.push('<div class="ppskel"><i></i><i></i><i></i></div>');
    host.innerHTML = sk.join('');
  }
  const st = ppvEl('ppState');
  if(st){ st.hidden = true; st.innerHTML = ''; }
  ppvDetailEmpty();
}

async function ppvLoad(silent){
  if(PPV.loading) return;
  PPV.loading = true;
  let ok = false;
  try{
    const j = await api('/api/face/people');
    const d = (j && j.data) || {};
    PPV.people = Array.isArray(d.people) ? d.people : [];
    PPV.byId = new Map();
    for(let i=0;i<PPV.people.length;i++) PPV.byId.set(PPV.people[i].id, PPV.people[i]);
    PPV.loaded = true; PPV.err = ''; ok = true;
  }catch(e){
    PPV.loaded = false; PPV.people = []; PPV.byId = new Map();
    PPV.err = (e && e.message) || '读取人物清单失败';
  }finally{
    PPV.loading = false;
  }
  if(state.page !== 'people') return;
  ppvBuild();
  ppvPaint({keepScroll:silent});
  ppvStatusLoad();
  if(!ok || !PPV.people.length) ppvSetupLoad();
}

async function ppvStatusLoad(){
  try{ PPV.st = (await api('/api/face/status')).data; }
  catch(_){ PPV.st = null; }
  if(state.page !== 'people') return;
  ppvPaintStat();
  ppvStateCheck();
  const pr = (PPV.st && PPV.st.progress) || {};
  if(pr.running && !PPV.scanRunning){ PPV.scanRunning = true; ppvScanStart(); }
}

/* ==========================================================================
   计算：搜索 / 筛选 / 排序 → 条目数组（head / row / fold）
   ========================================================================== */
function ppvMatch(p, qLow){
  const q = qLow !== undefined ? qLow : PPV.q.trim().toLowerCase();
  if(q){
    const hay = (p.label + ' ' + (p.name || '') + ' ' + p.id + ' ' + p.seq).toLowerCase();
    if(hay.indexOf(q) < 0) return false;
  }
  const f = PPV.filter;
  if(f === 'named') return !!p.name;
  if(f === 'unnamed') return !p.name;
  if(f === 'single') return p.faces <= 1;
  return true;
}
function ppvSortFn(a, b){
  if(PPV.sort === 'name'){
    const c = String(a.label).localeCompare(String(b.label), 'zh');
    if(c) return c;
    return b.items - a.items;
  }
  if(PPV.sort === 'seq') return a.seq - b.seq;
  return (b.items - a.items) || (a.seq - b.seq);
}
function ppvEntryHFor(e){ return e.k === 'row' ? PP_ROW_H : (e.k === 'head' ? PP_HEAD_H : PP_FOLD_H); }
function ppvEntryH(i){ return ppvEntryHFor(PPV.entries[i]); }
function ppvBuild(){
  const qLow = PPV.q.trim().toLowerCase();
  const hit = [];
  for(let i=0;i<PPV.people.length;i++){
    const p = PPV.people[i];
    if(ppvMatch(p, qLow)) hit.push(p);
  }
  hit.sort(ppvSortFn);
  const named = [], multi = [], single = [];
  if(PPV.filter === 'all'){
    for(let i=0;i<hit.length;i++){
      const p = hit[i];
      if(p.name) named.push(p);
      else if(p.faces > 1) multi.push(p);
      else single.push(p);
    }
  }
  const entries = [];
  const searching = !!qLow;
  const collapsed = function(key){ return !searching && PPV.folded.has(key); };
  const head = function(key, label, n){ entries.push({k:'head', key:key, fold:collapsed(key), n:{label:label, n:n}}); };
  const rowsOf = function(list){ for(let i=0;i<list.length;i++) entries.push({k:'row', p:list[i]}); };
  if(PPV.filter !== 'all'){
    head(PPV.filter, PPV_FILTER_LABEL[PPV.filter] || '结果', hit.length);
    if(!collapsed(PPV.filter)) rowsOf(hit);
  }else{
    if(named.length){ head('named', '已命名', named.length); if(!collapsed('named')) rowsOf(named); }
    if(multi.length){ head('multi', '未命名 · 多张脸', multi.length); if(!collapsed('multi')) rowsOf(multi); }
    if(single.length){
      const open = (!PPV.foldSingle && !collapsed('single')) || searching;
      if(open){ head('single', '未命名 · 单张脸', single.length); if(!collapsed('single')) rowsOf(single); }
      else entries.push({k:'fold', n:{label:'未命名 · 单张脸', n:single.length}});
    }
  }
  const tops = new Array(entries.length);
  let y = 0;
  for(let i=0;i<entries.length;i++){ tops[i] = y; y += ppvEntryHFor(entries[i]); }
  PPV.entries = entries; PPV.tops = tops; PPV.total = y; PPV.rows = hit;
  PPV.index = new Map();
  for(let i=0;i<entries.length;i++) if(entries[i].k === 'row') PPV.index.set(entries[i].p.id, i);
}
function ppvCounts(){
  let named = 0, single = 0;
  for(let i=0;i<PPV.people.length;i++){
    if(PPV.people[i].name) named++;
    if(PPV.people[i].faces <= 1) single++;
  }
  return {all:PPV.people.length, named:named, unnamed:PPV.people.length - named, single:single};
}

/* ==========================================================================
   渲染
   ========================================================================== */
function ppvPaint(opts){
  const host = ppvEl('ppRows'); if(!host) return;
  const sc = ppvEl('ppScroll');
  const keep = !!(opts && opts.keepScroll);
  const top = keep && sc ? sc.scrollTop : 0;
  ppvClearNodes();
  host.style.height = PPV.total + 'px';
  ppvRenderWindow();
  if(sc && sc.scrollTop !== top){ sc.scrollTop = top; ppvRenderWindow(); }
  ppvPaintBar();
  ppvPaintStat();
  ppvPaintFoot();
  ppvPaintBatch();
  ppvPaintDetail();
  ppvStateCheck();
}
function ppvClearNodes(){
  PPV.nodes.forEach(function(el){ el.remove(); });
  PPV.nodes.clear();
}
function ppvFirstAt(y){
  let lo = 0, hi = PPV.entries.length - 1, ans = PPV.entries.length;
  while(lo <= hi){
    const mid = (lo + hi) >> 1;
    if(PPV.tops[mid] + ppvEntryH(mid) > y){ ans = mid; hi = mid - 1; } else lo = mid + 1;
  }
  return ans;
}
function ppvRenderWindow(){
  const sc = ppvEl('ppScroll'), host = ppvEl('ppRows');
  if(!sc || !host) return;
  const top = sc.scrollTop, h = sc.clientHeight || 600;
  const i0 = Math.max(0, ppvFirstAt(Math.max(0, top - PP_OVERSCAN)));
  const i1 = Math.min(PPV.entries.length - 1, ppvFirstAt(top + h + PP_OVERSCAN));
  PPV.nodes.forEach(function(el, i){
    if(i < i0 || i > i1){ el.remove(); PPV.nodes.delete(i); }
  });
  let frag = null;
  for(let i=i0;i<=i1;i++){
    const y = PPV.tops[i];
    let el = PPV.nodes.get(i);
    if(!el){
      el = ppvMakeNode(i);
      PPV.nodes.set(i, el);
      if(!frag) frag = document.createDocumentFragment();
      frag.appendChild(el);
    }else if(el._y !== y){
      el._y = y;
      el.style.transform = 'translateY(' + y + 'px)';
    }
  }
  if(frag) host.appendChild(frag);
}
function ppvMakeNode(i){
  const e = PPV.entries[i];
  const el = document.createElement('div');
  if(e.k === 'head'){
    el.className = 'pphead' + (e.fold ? ' folded' : '');
    el.dataset.fold = e.key;
    el.setAttribute('role', 'button');
    el.setAttribute('tabindex', '-1');
    el.setAttribute('aria-expanded', e.fold ? 'false' : 'true');
    el.innerHTML = '<span class="ppchev">' + (e.fold ? '▸' : '▾') + '</span>'
      + '<span>' + esc(e.n.label) + '</span><span class="pphn">' + e.n.n + '</span>';
  }else if(e.k === 'fold'){
    el.className = 'ppfold';
    el.dataset.act = 'fold';
    el.setAttribute('role','button');
    el.setAttribute('tabindex','-1');
    el.innerHTML = '<span class="ppchev">▸</span><span>' + esc(e.n.label) + '</span>'
      + '<span class="pphn">' + e.n.n + ' 人</span><span class="pphint">点开显示</span>';
  }else{
    const p = e.p;
    el.className = 'pprow' + (PPV.sel === p.id ? ' sel' : '') + (PPV.marks.has(p.id) ? ' mark' : '');
    el.dataset.pid = p.id;
    el.id = 'pprow-' + p.id;
    el.setAttribute('role','option');
    el.setAttribute('aria-selected', PPV.sel === p.id ? 'true' : 'false');
    el.innerHTML = '<span class="ppcover">' + ppvCover(p) + '</span>'
      + '<span class="ppname">' + ppvNameHTML(p) + '</span>'
      + '<span class="ppmeta">' + p.items + ' 张图</span>'
      + '<button class="ppmini" data-act="view" title="按此人筛选主视图">筛选</button>';
  }
  el.dataset.k = e.k;
  el._y = PPV.tops[i];
  el.style.transform = 'translateY(' + el._y + 'px)';
  return el;
}
function ppvMarkSel(){
  PPV.nodes.forEach(function(el, i){
    const e = PPV.entries[i];
    if(!e || e.k !== 'row') return;
    const on = PPV.sel === e.p.id;
    el.classList.toggle('sel', on);
    el.classList.toggle('mark', PPV.marks.has(e.p.id));
    el.setAttribute('aria-selected', on ? 'true' : 'false');
  });
  const sc = ppvEl('ppScroll');
  if(sc) sc.setAttribute('aria-activedescendant', PPV.sel ? 'pprow-' + PPV.sel : '');
}
function ppvPaintBar(){
  const host = ppvEl('ppFilter');
  if(host){
    const btns = host.querySelectorAll('[data-ppf]');
    for(let i=0;i<btns.length;i++){
      const k = btns[i].dataset.ppf;
      const on = k === PPV.filter;
      btns[i].classList.toggle('active', on);
      btns[i].setAttribute('aria-pressed', on ? 'true' : 'false');
      /* chip 上不再挂计数：4 个 chip 加计数就超出 320px 的列表面板宽度（实测 227px 是不带
         计数的宽度），而「共 N 人 · 已命名 X · 未命名 Y」已经写在顶栏的 #countTitle 上。 */
      btns[i].textContent = PPV_FILTER_LABEL[k] || k;
    }
  }
  const so = ppvEl('ppSort');
  if(so && so.value !== PPV.sort) so.value = PPV.sort;
  const sn = ppvEl('ppScanBtn');
  if(sn) sn.textContent = PPV.scanRunning ? '停止扫描' : '扫描人脸';
}
/* 人物页的计数写在共享顶栏的 #countTitle 上（原来是自己那条 .ppbar 里的 #ppStat）。
   #countTitle 的 aria-live 由 nav.js 的 setPage() 切成 polite，扫描进度因此照旧播报。 */
function ppvPaintStat(){
  const el = ppvEl('countTitle'); if(!el) return;
  const c = ppvCounts();
  let s = '共 ' + c.all + ' 人 · 已命名 ' + c.named + ' · 未命名 ' + c.unnamed;
  const st = PPV.st;
  const ic = (st && st.index && st.index.counts) || null;
  if(ic && ic.faces) s += ' · ' + ic.faces + ' 张脸';
  const pr = (st && st.progress) || {};
  if(pr.running){
    const pct = pr.total ? Math.round((pr.done || 0) * 100 / pr.total) : 0;
    s += ' · 扫描中 ' + (pr.done || 0) + (pr.total ? '/' + pr.total + '（' + pct + '%）' : '')
       + (pr.found ? ' · 已找到 ' + pr.found + ' 张脸' : '');
  }
  el.textContent = s;
}
/* 详情区：选中的人变了才重画（重画会打断正在输入的名字，也会重发一次照片请求） */
function ppvPaintDetail(){
  if(PPV.detail && PPV.detail.mode !== 'main') return;      /* 二级面板（合并/拆分）不动 */
  if(PPV.sel && ppvPerson(PPV.sel)){
    if(!PPV.detail || PPV.detail.pid !== PPV.sel) ppvDetailShow(ppvPerson(PPV.sel));
    return;
  }
  ppvDetailEmpty();
}
function ppvPaintFoot(){
  const el = ppvEl('ppFoot'); if(!el) return;
  /* 一行到底（面板只有 320px）：正文留最常用的三条，完整的写进 title。 */
  el.textContent = '显示 ' + PPV.rows.length + ' / ' + PPV.people.length + ' 人 · ↑↓ 选人 · Enter 改名';
  el.title = macText('↑↓ 选人 · Enter 改名 · 空格多选 · Shift+↑↓ 连选 · Ctrl+F 搜索');
}
function ppvPaintBatch(){
  const el = ppvEl('ppBatch'); if(!el) return;
  const n = PPV.marks.size;
  if(!n){ el.hidden = true; el.innerHTML = ''; return; }
  el.hidden = false;
  el.innerHTML = '<span>已选 ' + n + ' 人</span>'
    + '<button class="btn" data-b="tag"' + (ppvCanWrite() ? '' : ' disabled title="当前是只读模式"') + '>批量打标签</button>'
    + '<button class="btn" data-b="merge">合并到…</button>'
    + '<button class="btn" data-b="markall">选中当前结果的全部</button>'
    + '<button class="btn" data-b="clear">取消选择</button>'
    + '<span id="ppBatchAct"></span>';
}
/* ==========================================================================
   选中 / 多选 / 滚动定位
   ========================================================================== */
function ppvRowIndexes(){
  const out = [];
  for(let i=0;i<PPV.entries.length;i++) if(PPV.entries[i].k === 'row') out.push(i);
  return out;
}
function ppvSelect(pid){
  const p = ppvPerson(pid); if(!p) return;
  const changed = PPV.sel !== pid;
  PPV.sel = pid;
  PPV.anchor = pid;
  ppvMarkSel();
  if(changed || !PPV.detail || PPV.detail.mode !== 'main' || PPV.detail.pid !== pid) ppvDetailShow(p);
}
function ppvSelectIndex(i, opts){
  if(i == null || i < 0 || i >= PPV.entries.length) return;
  const e = PPV.entries[i]; if(e.k !== 'row') return;
  if(opts && opts.shift && PPV.anchor){ ppvSelectRange(PPV.anchor, e.p.id); return; }
  ppvSelect(e.p.id);
  ppvScrollTo(e.p.id);
}
function ppvStep(dir, opts){
  const list = ppvRowIndexes(); if(!list.length) return;
  const cur = PPV.sel ? PPV.index.get(PPV.sel) : null;
  const pos = cur == null ? -1 : list.indexOf(cur);
  let next = pos < 0 ? (dir > 0 ? 0 : list.length - 1) : pos + dir;
  next = clamp(next, 0, list.length - 1);
  ppvSelectIndex(list[next], opts);
}
function ppvScrollTo(pid){
  const i = PPV.index.get(pid); if(i == null) return;
  const sc = ppvEl('ppScroll'); if(!sc) return;
  if(PPV.nodes.has(i)) return;                 /* 已经在窗口里 */
  sc.scrollTop = Math.max(0, PPV.tops[i] - Math.round((sc.clientHeight - ppvEntryH(i)) / 2));
  ppvRenderWindow();
}
function ppvSelectRange(a, b){
  const ia = PPV.index.get(a), ib = PPV.index.get(b);
  if(ia == null || ib == null){ ppvSelect(b); return; }
  const lo = Math.min(ia, ib), hi = Math.max(ia, ib);
  for(let i=lo;i<=hi;i++){
    const e = PPV.entries[i];
    if(e.k !== 'row' || PPV.marks.has(e.p.id)) continue;
    if(PPV.marks.size >= PP_MARK_MAX){ toast('一次最多选 ' + PP_MARK_MAX + ' 人', 'warn'); break; }
    PPV.marks.add(e.p.id);
  }
  ppvSelect(b);
  ppvPaintBatch();
}
function ppvToggleMark(pid){
  if(PPV.marks.has(pid)) PPV.marks.delete(pid);
  else if(PPV.marks.size < PP_MARK_MAX) PPV.marks.add(pid);
  else toast('一次最多选 ' + PP_MARK_MAX + ' 人', 'warn');
  PPV.anchor = pid;
  ppvMarkSel();
  ppvPaintBatch();
}
function ppvClearMarks(){
  PPV.marks.clear();
  ppvMarkSel();
  ppvPaintBatch();
}
function ppvMarkAll(){
  const list = PPV.rows;
  let capped = false;
  for(let i=0;i<list.length;i++){
    if(PPV.marks.has(list[i].id)) continue;
    if(PPV.marks.size >= PP_MARK_MAX){ capped = true; break; }
    PPV.marks.add(list[i].id);
  }
  if(capped) toast('结果超过 ' + PP_MARK_MAX + ' 人，只选了前 ' + PP_MARK_MAX + ' 个', 'warn');
  ppvMarkSel();
  ppvPaintBatch();
}
function ppvFocusList(){ const sc = ppvEl('ppScroll'); if(sc) sc.focus(); }

/* ==========================================================================
   交互绑定（只绑一次）
   ========================================================================== */
function ppvWire(){
  if(PPV.wired) return;
  PPV.wired = true;
  const sc = ppvEl('ppScroll');
  if(sc){
    sc.addEventListener('scroll', function(){ PPV.scrollTop = sc.scrollTop; ppvRenderWindow(); }, {passive:true});
    sc.addEventListener('click', ppvClick);
    sc.addEventListener('dblclick', ppvDblClick);
    /* 右键一行 = 排除此人（与行内「筛选」按钮的 ppView 互斥，同 people.js 的 ppExclude） */
    sc.addEventListener('contextmenu', function(e){
      const row = e.target.closest('.pprow'); if(!row) return;
      const p = ppvPerson(row.dataset.pid); if(!p) return;
      e.preventDefault();
      ppExclude(p.label);
    });
  }
  /* 没有封面时 /api/face/crop 会 404，图片就是一个破图标：error 不冒泡，用捕获阶段接住藏掉 */
  document.addEventListener('error', function(e){
    const t = e.target;
    if(t && t.tagName === 'IMG' && t.closest && t.closest('#peopleView')) t.classList.add('ppimgfail');
  }, true);
  const s = ppvEl('ppSearch');
  if(s) s.addEventListener('input', function(){
    PPV.q = s.value;
    if(PPV.searchTimer) clearTimeout(PPV.searchTimer);
    PPV.searchTimer = setTimeout(function(){ PPV.searchTimer = 0; ppvBuild(); ppvPaint(); }, 120);
  });
  const f = ppvEl('ppFilter');
  if(f) f.addEventListener('click', function(e){
    const b = e.target.closest('[data-ppf]'); if(!b) return;
    PPV.filter = b.dataset.ppf;
    ppvBuild(); ppvPaint();
  });
  const so = ppvEl('ppSort');
  if(so) so.addEventListener('change', function(){ PPV.sort = so.value; ppvBuild(); ppvPaint(); });
  const sn = ppvEl('ppScanBtn'); if(sn) sn.addEventListener('click', ppvScan);
  const cb = ppvEl('ppClearBtn'); if(cb) cb.addEventListener('click', ppvClearCache);
  /* 人物页原来还有一颗「返回库」：回库已有顶栏的 #navBack 与侧栏的视图两条路径，
     同一个动作不需要第三个入口（那个按钮连同 #ppStat 一起删了）。 */
  const bt = ppvEl('ppBatch'); if(bt) bt.addEventListener('click', ppvBatchClick);
  const dt = ppvEl('ppDetail'); if(dt) dt.addEventListener('click', ppvDetailClick);
  /* Ctrl/Cmd + 滚轮缩放：复用 main.js 的 wheelZoom（与主图库同一套手感）。
     #ppDetail 是静态元素、ppvWire 每次进人物页都跑，用标记防重复挂。 */
  if(dt && !dt.__wheelZoom){ dt.__wheelZoom = true; dt.addEventListener('wheel', wheelZoom, {passive:false}); }
}
function ppvClick(e){
  const head = e.target.closest('[data-fold]');
  if(head){
    const k = head.dataset.fold;
    if(PPV.folded.has(k)) PPV.folded.delete(k); else PPV.folded.add(k);
    ppvBuild(); ppvPaint({keepScroll:true});
    return;
  }
  const fold = e.target.closest('[data-act="fold"]');
  if(fold){ PPV.foldSingle = false; PPV.folded.delete('single'); ppvBuild(); ppvPaint({keepScroll:true}); return; }
  const row = e.target.closest('.pprow'); if(!row) return;
  const pid = row.dataset.pid;
  if(e.target.closest('[data-act="view"]')){ const p = ppvPerson(pid); if(p) ppView(p.label); return; }
  if(e.shiftKey && PPV.anchor) ppvSelectRange(PPV.anchor, pid);
  else if(e.ctrlKey || e.metaKey) ppvToggleMark(pid);
  else ppvSelect(pid);
}
function ppvDblClick(e){
  const row = e.target.closest('.pprow'); if(!row) return;
  const p = ppvPerson(row.dataset.pid); if(p) ppView(p.label);
}

/* 键盘：main.js 的 keydown 在人物页把剩下的按键交给这里（见那里的注释） */
function peoplePageKeys(e){
  const ae = document.activeElement;
  const tag = ae ? ae.tagName : '';
  const typing = /INPUT|TEXTAREA|SELECT/.test(tag);
  const inSearch = !!(ae && ae.id === 'ppSearch');
  const ctrl = e.ctrlKey || e.metaKey;
  const key = e.key;
  if(ctrl && key.toLowerCase() === 'f'){ e.preventDefault(); const i = ppvEl('ppSearch'); if(i){ i.focus(); i.select(); } return; }
  if(key === '/' && !typing){ e.preventDefault(); const i = ppvEl('ppSearch'); if(i){ i.focus(); i.select(); } return; }
  if(key === 'Escape') return;                       /* 走 main.js 的 Esc 链 → peoplePageEsc */
  if(key === 'ArrowDown' || key === 'ArrowUp'){
    if(inSearch && key === 'ArrowUp') return;         /* 搜索框里的 ↑ 还给光标 */
    /* 二级面板（合并到… / 移到其他人物…）的搜索框里，↑↓ 属于输入框：接管会走 ppvStep → ppvSelect
       → ppvDetailShow 把面板整个重建（people-page.js:381 附近），面板里的候选与照片墙上已选的卡片
       一起静默消失（T2-B1）。 */
    if(typing && !inSearch) return;
    e.preventDefault();
    const dir = key === 'ArrowDown' ? 1 : -1;
    if(inSearch){ ppvStep(1, null); ppvFocusList(); return; }
    ppvStep(dir, {shift:e.shiftKey});
    return;
  }
  if(inSearch){
    if(key === 'Enter'){ e.preventDefault(); const list = ppvRowIndexes(); if(list.length) ppvSelectIndex(list[0], null); ppvFocusList(); }
    return;
  }
  if(typing) return;                                 /* 详情里的输入框自己处理 */
  if(key === 'Enter'){
    e.preventDefault();
    const i = ppvEl('ppNameInp');
    if(i && !PPV.marks.size){ i.focus(); i.select(); }
    return;
  }
  if(key === ' '){ e.preventDefault(); if(PPV.sel) ppvToggleMark(PPV.sel); return; }
  if(ctrl && key.toLowerCase() === 'a'){ e.preventDefault(); ppvMarkAll(); return; }
  if(key === 'Home'){ e.preventDefault(); const l = ppvRowIndexes(); if(l.length) ppvSelectIndex(l[0], null); return; }
  if(key === 'End'){ e.preventDefault(); const l = ppvRowIndexes(); if(l.length) ppvSelectIndex(l[l.length - 1], null); return; }
}
/* Esc：先收批量条，再收详情里的二级面板（合并/拆分），都没得收就交回 main.js */
function peoplePageEsc(){
  if(PPV.marks.size){ ppvClearMarks(); return true; }
  /* 照片墙上已选的卡片也要能被 Esc 收掉（批量条里的「取消选择」做的同一件事）：此前连按两次
     Esc 也清不掉，键盘用户只能去点按钮（T2-B5）。 */
  if(PPV.detail && PPV.detail.mode === 'main' && PPW.sel && PPW.sel.size){ ppvWallClearSel(); return true; }
  if(PPV.detail && PPV.detail.mode !== 'main'){
    if(PPV.sel) ppvDetailShow(ppvPerson(PPV.sel)); else ppvDetailEmpty();
    return true;
  }
  return false;
}

/* ==========================================================================
   右侧详情
   ========================================================================== */
function ppvDetailEmpty(){
  const host = ppvEl('ppDetail'); if(!host) return;
  PPV.detail = null;
  /* 内容用全应用同一套 .empty 词汇（cards.css:332 的 .eico + <b> + .esub），
     与库页的空态长得一样；键盘提示只留在 #ppFoot，这里不再重复一遍。 */
  host.innerHTML = '<div class="ppdempty"><div class="empty">'
    + '<div class="eico">' + ICON.person + '</div>'
    + '<b>左侧选中一个人物</b>'
    + '<span class="esub">这里有大封面、就地改名、打标签、合并 / 拆分，以及 TA 名下的全部照片。</span>'
    + '</div></div>';
}
function ppvDetailShow(p){
  const host = ppvEl('ppDetail'); if(!host || !p) return;
  const tok = ++PPV.dtoken;
  ppvWallReset();
  PPV.detail = {mode:'main', pid:p.id, faces:null};
  PPV.noopHinted = false;         /* 墙开了，主工具栏的控件又有了作用对象：提示资格复位 */
  host.innerHTML = ppvDetailHeadHTML(p) + ppvWallHTML();
  ppvDetailBindHead(p);
  wallWireHoverPreview(PPW);      /* 悬停放大预览：与主图库同一套（宿主每次重建，重新挂一遍） */
  wallWireScroll(PPW);            /* 滚动重画：库页面那套挂在 main.js，人物页的滚动容器每次都是新的 */
  ppvWallBarPaint();
  /* 人脸行号（拆 / 移要用）与照片清单（墙要画）分两条请求：前者只给人脸，后者给条目。 */
  api('/api/face/people?person=' + encodeURIComponent(p.id)).then(function(j){
    if(tok !== PPV.dtoken || state.page !== 'people') return;
    PPV.detail.faces = ((j && j.data && j.data.faces) || []);
    ppvWallBarPaint();
  }).catch(function(){});
  ppvWallLoad(p);
}
/* 详情里的照片墙：操作条 + 宿主。墙由 grid.js 的引擎画，这里只给容器与工具条。 */
function ppvWallHTML(){
  return '<div class="ppwbar" id="ppwBar">'
    + '<span class="ppwnote" id="ppwNote">读取中…</span>'
    + '<span class="ppsp"></span>'
    + '<span class="ppwsel" id="ppwSel">' + PPW_HINT + '</span>'
    + '<button class="btn" id="ppwTag" disabled' + (ppvCanWrite() ? '' : ' title="当前是只读模式"') + '>打标签</button>'
    + '<button class="btn" id="ppwSplit" disabled>拆成新人物</button>'
    + '<button class="btn" id="ppwMove" disabled>移到其他人物…</button>'
    + '<button class="btn" id="ppwClear" disabled>取消选择</button>'
    + '</div>'
    + '<div class="ppdwallwrap"><div class="ppdwallscroll" id="ppdWallScroll" tabindex="0">'
    + '<div class="ppdwall" id="ppdWall"></div></div></div>';
}
/* 当前叠加了库视图的筛选吗 —— 有的话 #ppwNote 要说明白，
   否则「共 12 张」看起来像这个人的照片数算错了。
   判据直接用应用自己的口径（filterpanel.js:209 savedRuleIsEmpty）：搜索词 / 评分 / 颜色 /
   形状 / 高级（宽高像素体积）/ 右键排除 / 条件树，一处不漏。手写一份平行清单必漏 ——
   第一版就漏了 state.f.adv（宽高像素体积），门禁上「被筛选滤空」的文案判据当场失败。
   ext（格式 chip）与 group（分组）不进 savedRule，但它们同样改变这一面墙看到的东西，补上。 */
function ppvFiltered(){
  return !!state.ext || !!state.group || !savedRuleIsEmpty(savedRuleNow());
}
/* 取这一位名下的照片。走 api.js 的 buildParams —— 与主图库同一条查询管线：搜索词、筛选 chip、
   条件树、排序、分组全部共用同一份 state，所以在人物页拧工具栏的结果与回主库看到的完全一致。
   只有「在哪看」的参数要丢掉：人物页不看当前文件夹 / 标签 / 智能文件夹 / 视图 / 随机种子。
   人物条件追加在用户条件树之后 —— 条件树是多组 AND，追加一组即 AND，两边同时生效。
   /api/face/people 只给人脸行号与条目 id，那是给「拆 / 移」用的。 */
async function ppvWallLoad(p){
  const tok = ++PPV.wtok;
  const qs = buildParams(0, FULL);
  ['folder','tag','sf','untagged','unfiled','includeDeleted','deletedOnly','missing','rand','seed']
    .forEach(function(k){ qs.delete(k); });
  qs.set('conditions', JSON.stringify(ppCondition(p.label).concat(state.conditions || [])));
  let items = [], total = 0, err = '';
  try{
    const j = await api('/api/items?' + qs.toString());
    const d = (j && j.data) || {};
    items = d.items || [];
    total = d.total || items.length;
    if(hasClientFilter()) items = items.filter(clientOk);
    PPW.group = state.group || null;
    PPW.groupMeta = new Map((d.groups || []).map(function(g){ return [g.key, g]; }));
  }catch(e){ err = (e && e.message) || '读取这个人的照片失败'; }
  if(tok !== PPV.wtok || state.page !== 'people') return;
  ppvWallReset();
  PPW.order = items.map(function(it){ return it.id; });
  PPW.items = new Map();
  for(let i=0;i<items.length;i++) PPW.items.set(items[i].id, items[i]);
  const sc = ppvEl('ppdWallScroll'); if(sc) sc.scrollTop = 0;
  wallRebuildAll(PPW);
  ppvWallBarPaint();
  const note = ppvEl('ppwNote');
  if(note){
    const fl = ppvFiltered();
    if(err) note.textContent = err;
    else if(!items.length) note.textContent = fl
      ? '这个人的照片被当前筛选全滤掉了（清空搜索框或点筛选栏的「清除」）'
      : '这个人名下还没有照片';
    else note.textContent = '共 ' + items.length + ' 张'
      + (total > items.length ? '（这个人的全部 ' + total + ' 张）' : '')
      + (fl ? ' · 已叠加主图库的筛选' : '');
  }
}
/* 库视图的 reload() 在人物页会被 nav.js 转到这里（altPageReload）：筛选 chip / 搜索框 /
   排序 / 分组改完都调 reload()，人物页要用同一批 state 重取自己的墙。换人也走它。
   token 与详情头那条请求分开：筛选重取不该把还在飞的「人脸行号」一起作废（拆 / 移要用）。 */
function ppvWallReload(){
  if(state.page !== 'people') return false;
  const d = PPV.detail;
  if(!d || d.mode !== 'main' || !d.pid){
    /* 人物列表态：主工具栏的搜索 / 筛选 / 排序作用于「某人的照片墙」，这一面列表用的是
       它自己的 #ppSearch / #ppSort（PPV.q / PPV.filter / PPV.sort）。这里没有墙可刷新 ——
       给一次提示（每人一次，避免在主 #q 里打字时刷屏），并返回 false 让 nav.js 知道
       这次 reload 没落地、不要把它压进历史（u5-nav P3）。 */
    if(!PPV.noopHinted){
      PPV.noopHinted = true;
      toast('搜索 / 筛选 / 排序作用于某人的照片墙：先双击左侧一个人打开', 'warn');
    }
    return false;
  }
  const p = ppvPerson(d.pid);
  if(!p) return false;
  ppvWallLoad(p);
  return true;
}
altPageReload = ppvWallReload;
function ppvWallBarPaint(){
  const n = PPW.sel.size;
  const sel = ppvEl('ppwSel');
  if(sel) sel.textContent = n ? ('已选 ' + n + ' 张') : PPW_HINT;
  const can = ppvCanWrite();
  const t = ppvEl('ppwTag'); if(t) t.disabled = !n || !can;
  const s = ppvEl('ppwSplit'); if(s) s.disabled = !n;
  const m = ppvEl('ppwMove'); if(m) m.disabled = !n;
  const c = ppvEl('ppwClear'); if(c) c.disabled = !n;
}
function ppvWallClearSel(){
  PPW.sel.clear(); PPW.focus = null;
  const ids = Array.from(PPW.cards.keys());
  for(let i=0;i<ids.length;i++) wallRefreshCard(PPW, ids[i]);
  ppvWallBarPaint();
}
/* 选中的照片 → 人脸行号。拆 / 移都是按「行」操作的（face_worker.py 的 edit --rows），
   行号来自 /api/face/people?person=<pid>：同一张图上如果这个人有多张脸，选中一张就会
   把它们一起带走 —— 那本来就是同一个人在同一张图上的重复检出。 */
function ppvWallRows(){
  const p = (PPV.detail && PPV.detail.pid) ? ppvPerson(PPV.detail.pid) : null;
  const faces = (PPV.detail && PPV.detail.faces) || [];
  if(!p) return {p:null, rows:[]};
  const rows = [];
  for(let i=0;i<faces.length;i++){
    const f = faces[i];
    if(PPW.sel.has(f.item)) rows.push(f.row);
  }
  return {p:p, rows:rows};
}
function ppvWallTag(){
  const ids = Array.from(PPW.sel);
  if(!ids.length) return;
  dlgTags(ids, false);   /* 与库视图同一个标签对话框 → /api/item/update（可撤销） */
}
async function ppvWallSplit(){
  const cur = ppvWallRows();
  if(!cur.p || !cur.rows.length){ toast('先在照片墙上选几张', 'warn'); return; }
  if(cur.rows.length >= cur.p.faces){ toast('不能把全部 ' + cur.p.faces + ' 张脸都拆出去', 'warn'); return; }
  if(!confirm('从「' + cur.p.label + '」里拆出选中的 ' + cur.rows.length + ' 张脸？\n它们会变成一个全新的未命名人物，之后可以改名或再合并。')) return;
  try{
    await api('/api/face/person/split', {person:cur.p.id, rows:cur.rows});
    toast('已拆出 ' + cur.rows.length + ' 张脸');
  }catch(e){ toast((e && e.message) || '拆分失败', 'err'); return; }
  PPV.detail = null;
  await ppvAfterWrite();
}
function ppvWallMovePicker(){
  const cur = ppvWallRows();
  if(!cur.p || !cur.rows.length){ toast('先在照片墙上选几张', 'warn'); return; }
  const host = ppvEl('ppDetail'); if(!host) return;
  PPV.detail = {mode:'move', pid:cur.p.id, rows:cur.rows.slice()};
  host.innerHTML = '<div class="ppdsub"><div class="ppdsubtitle">把选中的 ' + cur.rows.length + ' 张脸移到…</div>'
    + '<div class="ppdsubnote">选中的脸会从「' + esc(cur.p.label) + '」转到目标人物名下（同一张图上的其它脸不动）。这一步只能靠「拆成新人物」分回去。</div>'
    + '<div class="ppdsubrow"><input id="ppMoveQ" placeholder="搜索目标人物：名字 / 编号" aria-label="搜索目标人物" autocomplete="off">'
    + '<button class="btn" data-sub="back">返回</button></div>'
    + '<div class="ppcands" id="ppCands"></div></div>';
  const inp = ppvEl('ppMoveQ');
  if(inp){
    let t = 0;
    inp.focus();
    inp.oninput = function(){
      if(t) clearTimeout(t);
      t = setTimeout(function(){ t = 0; ppvMoveCands(cur.p.id, inp.value); }, 100);
    };
  }
  ppvMoveCands(cur.p.id, '');
}
function ppvMoveCands(skipId, q){
  const host = ppvEl('ppCands'); if(!host) return;
  const kw = String(q || '').trim().toLowerCase();
  const list = [];
  for(let i=0;i<PPV.people.length && list.length < 60;i++){
    const p = PPV.people[i];
    if(p.id === skipId) continue;
    if(kw && (p.label + ' ' + (p.name || '') + ' ' + p.id).toLowerCase().indexOf(kw) < 0) continue;
    list.push(p);
  }
  if(!list.length){ host.innerHTML = '<div class="ppempty">没有匹配的人物</div>'; return; }
  host.innerHTML = list.map(function(p){
    return '<div class="ppcand" data-dst="' + ppvAttr(p.id) + '"><span class="ppcover">' + ppvCover(p) + '</span>'
      + '<span class="ppname">' + ppvNameHTML(p) + '</span><span class="ppmeta">' + p.items + ' 张图</span></div>';
  }).join('');
  host.onclick = function(e){
    const c = e.target.closest('[data-dst]'); if(!c) return;
    ppvWallMove(c.dataset.dst);
  };
}
async function ppvWallMove(dstId){
  const rows = (PPV.detail && PPV.detail.rows) || [];
  const pid = PPV.detail && PPV.detail.pid;
  if(!rows.length || !pid) return;
  const dst = ppvPerson(dstId);
  try{
    await api('/api/face/person/move', {person:pid, rows:rows, dst:dstId});
    toast('已把 ' + rows.length + ' 张脸移到「' + ((dst && dst.label) || dstId) + '」');
  }catch(e){ toast((e && e.message) || '移动失败', 'err'); return; }
  PPV.detail = null;
  await ppvAfterWrite();
}
/* 双击一张照片：回主图库看它在全库里的位置（用户 2026-10-07 定的交互）。
   与旧协议（点一下按这个人筛选 + 自动弹大图）的区别：
     · 回全库，不回「按此人筛选」的库 —— 用户要看的是它在整库里的位置；
     · 不自动开查看器、不弹大图，只选中 + 滚到它（要看大图在主图库里双击卡片）；
     · 条件树里若还压着「人物 = 这一位」，先清掉；还找不到就把文件夹 / 标签 / 搜索词也清掉。 */
async function ppvWallOpen(id){
  if(!id) return;
  if(typeof hideHoverPreview === 'function') hideHoverPreview();
  leavePeoplePage();
  const v = viewOf();
  const wrongView = !!(v.deleted || v.missing || v.unfiled || v.untagged || v.shuffle);
  const hasCond = !!(state.conditions && state.conditions.length);
  if(wrongView || hasCond){
    if(wrongView) ppvForceAllView();
    state.conditions = null;
    renderCondBar(); reload(); commitNav();
  }else{
    /* 常见分支（视图与条件树都没问题）：leavePeoplePage() 只切页、不提交，栈顶会停在
       page:'people' —— state.page 与 hist[histIdx].page 脱节，Alt+← 按旧事实回放。
       这里补一步（u5-nav P3）。 */
    commitNav();
  }
  let it = await ppvWaitItem(id, 4000);
  if(!it && (state.folder || state.tag || state.sf || state.ext || state.q)){
    state.folder = null; state.tag = null; state.sf = null; state.ext = null; state.q = '';
    const qi = ppvEl('q'); if(qi) qi.value = '';
    renderFilterChips(); reload(); commitNav();
    it = await ppvWaitItem(id, 4000);
  }
  if(!it){
    /* 兜底：列表里确实没有它（索引刚变 / 加载失败）。直接读这一条塞进 state.items，
       至少让用户看见它在图库里的位置；它不在 state.order 里，←/→ 会关掉查看器。 */
    try{
      const j = await api('/api/item/' + encodeURIComponent(id));
      if(j && j.data) state.items.set(id, j.data);
    }catch(e){}
    if(!state.items.has(id)){ toast('这张照片在主图库里读不到了', 'err'); return; }
  }
  selectOnly(id);          /* 选中 → 检查器显示这张图的信息（人物页自己没有检查器） */
  ppvScrollGridTo(id);     /* 滚到它：位置一眼可见，不用自己找 */
  toast('已回到图库并定位到这张照片');
}
function ppvDetailHeadHTML(p){
  return '<div class="ppdhead">'
    + '<div class="ppdcover">' + ppvCover(p) + '</div>'
    + '<div class="ppdinfo">'
    + '<div class="ppdname"><input id="ppNameInp" value="' + ppvAttr(p.name || '') + '" placeholder="'
    + ppvAttr(p.label) + '" aria-label="人物名字" autocomplete="off">'
    + '<button class="btn primary" id="ppNameGo">保存</button></div>'
    + '<div class="ppdmeta">' + p.items + ' 张图 · ' + p.faces + ' 张脸 · 编号 ' + p.seq
    + (p.name ? '' : ' · 未命名') + '</div>'
    + '<div class="ppdacts">'
    + '<button class="btn" data-ppact="view">按此人筛选</button>'
    + '<button class="btn" data-ppact="tag"' + (ppvCanWrite() ? '' : ' disabled title="当前是只读模式"') + '>打标签</button>'
    + '<button class="btn" data-ppact="merge">合并到…</button>'
    + '<button class="btn" data-ppact="mark">多选</button>'
    + '</div><div id="ppAct"></div></div></div>';
}
function ppvDetailBindHead(p){
  const inp = ppvEl('ppNameInp'), go = ppvEl('ppNameGo');
  if(go) go.onclick = function(){ ppvRename(p.id, inp ? inp.value : ''); };
  if(inp) inp.onkeydown = function(e){
    if(e.key === 'Enter'){ e.preventDefault(); ppvRename(p.id, inp.value); }
    else if(e.key === 'Escape'){ e.preventDefault(); inp.value = p.name || ''; inp.blur(); }
  };
}
function ppvDetailClick(e){
  const back = e.target.closest('[data-sub="back"]');
  if(back){ if(PPV.sel) ppvDetailShow(ppvPerson(PPV.sel)); else ppvDetailEmpty(); return; }
  const b = e.target.closest('[data-ppact]');
  if(b){
    const p = ppvPerson(PPV.sel); if(!p) return;
    const a = b.dataset.ppact;
    if(a === 'view') ppView(p.label);
    else if(a === 'tag') ppvDetailTag(p);
    else if(a === 'merge') ppvMergePicker([p.id], '把「' + p.label + '」合并到…', '合并后两个人物并成一个（' + p.items + ' 张图会归到目标名下）。这一步只能靠「拆成新人物」分回去，先确认封面是不是同一个人。');
    else if(a === 'mark') ppvToggleMark(p.id);
    return;
  }
  /* 照片墙操作条 */
  if(e.target.closest('#ppwTag')){ ppvWallTag(); return; }
  if(e.target.closest('#ppwSplit')){ ppvWallSplit(); return; }
  if(e.target.closest('#ppwMove')){ ppvWallMovePicker(); return; }
  if(e.target.closest('#ppwClear')){ ppvWallClearSel(); return; }
  /* 照片墙：单击选中（Ctrl/Cmd 切换、Shift 连选）、双击回主图库看它在全库里的位置。
     与库视图同一套选取语义（grid.js 的 wallPick），只是选完不弹检查器 —— 人物页不设检查器。 */
  const card = e.target.closest('.card[data-id]');
  if(card){
    const id = card.dataset.id;
    if(e.detail >= 2){ ppvWallOpen(id); return; }
    wallPick(PPW, id, e);
    ppvWallBarPaint();
    return;
  }
}

/* 视图切回「全部」。不用 setView('all')：它自己会 reload 一次，而这里紧接着还要
   按条件树 reload，两次请求只为了同一件事。只做 setView 里与视图标记有关的两件事。 */
function ppvForceAllView(){
  state.view = 'all';
  $$('#views li').forEach(function(li){ li.classList.toggle('active', li.dataset.view === 'all'); });
  const k = ppvEl('viewkbd'); if(k) k.textContent = keyText(viewOf().kbd) || '';
  renderFilterChips();
}
/* 等这张照片进 state.order。reload() 之后是异步取数（真库一次请求拿全量），
   取完还是没有就说明这个人名下没有它 —— 别把 4 秒等满。 */
function ppvWaitItem(id, ms){
  const t0 = Date.now();
  return new Promise(function(res){
    (function tick(){
      if(state.items.has(id)) return res(state.items.get(id));
      if((state.done && !state.busy) || Date.now() - t0 > ms) return res(null);
      setTimeout(tick, 50);
    })();
  });
}
/* 滚到这张卡片：state.place 是布局引擎算好的绝对坐标数组（grid.js:660 赋值），
   直接拿 y 设滚动位置即可，不用等卡片节点建出来。 */
function ppvScrollGridTo(id){
  const sc = ppvEl('scroll'); if(!sc || !state.place) return;
  for(let i=0;i<state.place.length;i++){
    const pl = state.place[i];
    if(pl && pl.id === id){ sc.scrollTop = Math.max(0, pl.y - 80); return; }
  }
}
function ppvDetailTag(p){
  const host = ppvEl('ppAct'); if(!host) return;
  host.innerHTML = '<div class="ppdsub"><div class="ppdsubtitle">给「' + esc(p.label) + '」名下的 ' + p.items + ' 张图打标签</div>'
    + macText('<div class="ppdsubnote">这是人脸功能里唯一会写库的动作（可 Ctrl+Z 撤销）。标签名前缀 - 表示移除，例如 -未命名。</div>')
    + '<div class="ppdsubrow"><input id="ppTagInp" placeholder="标签名（前缀 - 表示移除）" aria-label="标签名" autocomplete="off">'
    + '<button class="btn primary" id="ppTagGo">应用</button><button class="btn" data-sub="back">返回</button></div></div>';
  const inp = ppvEl('ppTagInp');
  if(inp) inp.focus();
  const go = function(){ const v = inp ? inp.value.trim() : ''; if(v) ppvDoTag(p.id, v); };
  const b = ppvEl('ppTagGo'); if(b) b.onclick = go;
  if(inp) inp.onkeydown = function(e){ if(e.key === 'Enter'){ e.preventDefault(); go(); } };
}
function ppvMergePicker(srcIds, title, note){
  const host = ppvEl('ppDetail'); if(!host) return;
  PPV.detail = {mode:'merge', pid:srcIds[0] || null, src:srcIds.slice()};
  host.innerHTML = '<div class="ppdsub"><div class="ppdsubtitle">' + esc(title) + '</div>'
    + '<div class="ppdsubnote">' + esc(note) + '</div>'
    + '<div class="ppdsubrow"><input id="ppMergeQ" placeholder="搜索目标人物：名字 / 编号" aria-label="搜索目标人物" autocomplete="off">'
    + '<button class="btn" data-sub="back">返回</button></div>'
    + '<div class="ppcands" id="ppCands"></div></div>';
  const inp = ppvEl('ppMergeQ');
  if(inp){
    let t = 0;
    inp.focus();
    inp.oninput = function(){
      if(t) clearTimeout(t);
      t = setTimeout(function(){ t = 0; ppvMergeCands(srcIds, inp.value); }, 100);
    };
  }
  ppvMergeCands(srcIds, '');
}
function ppvMergeCands(srcIds, q){
  const host = ppvEl('ppCands'); if(!host) return;
  const skip = new Set(srcIds);
  const kw = String(q || '').trim().toLowerCase();
  const list = [];
  for(let i=0;i<PPV.people.length && list.length < 60;i++){
    const p = PPV.people[i];
    if(skip.has(p.id)) continue;
    if(kw && (p.label + ' ' + (p.name || '') + ' ' + p.id).toLowerCase().indexOf(kw) < 0) continue;
    list.push(p);
  }
  if(!list.length){ host.innerHTML = '<div class="ppempty">没有匹配的人物</div>'; return; }
  host.innerHTML = list.map(function(p){
    return '<div class="ppcand" data-dst="' + ppvAttr(p.id) + '"><span class="ppcover">' + ppvCover(p) + '</span>'
      + '<span class="ppname">' + ppvNameHTML(p) + '</span><span class="ppmeta">' + p.items + ' 张图</span></div>';
  }).join('');
  host.onclick = function(e){
    const c = e.target.closest('[data-dst]'); if(!c) return;
    ppvDoMerge(srcIds, c.dataset.dst);
  };
}

/* ==========================================================================
   动作：改名 / 打标签 / 合并 / 拆分
   ========================================================================== */
/* 改名。用户抱怨的就是这里：以前改完一次名整表重建、滚动归零、人从眼皮底下跳走。
   现在只就地打补丁，一个 DOM 都不重建 —— 名字改完，那一行还停在原处。 */
async function ppvRename(pid, name){
  const p = ppvPerson(pid); if(!p) return;
  const nm = String(name == null ? '' : name).trim();
  if(nm === (p.name || '')){ toast('名字没有变化'); return; }
  const oldLabel = p.label;
  try{
    const j = await api('/api/face/person/name', {id:pid, name:nm});
    const d = (j && j.data) || {};
    p.name = nm;
    p.label = d.label || p.name || oldLabel;
  }catch(e){ toast((e && e.message) || '改名失败', 'err'); return; }
  ppvPatchRow(p);
  ppvPatchDetail(p);
  if(typeof ppSidePatch === 'function') ppSidePatch(p, oldLabel);
  ppRetarget(oldLabel, p.label);
  ppvPaintBar();
  ppvPaintStat();
  if(!ppvMatch(p)){ ppvBuild(); ppvPaint({keepScroll:true}); }
  toast(nm ? ('已改名：' + nm) : '已恢复默认名');
}
function ppvPatchRow(p){
  const idx = PPV.index.get(p.id);
  const el = (idx != null ? PPV.nodes.get(idx) : null) || ppvEl('pprow-' + p.id);
  if(el){
    const n = el.querySelector('.ppname');
    if(n) n.innerHTML = ppvNameHTML(p);
  }
}
function ppvPatchDetail(p){
  const inp = ppvEl('ppNameInp');
  if(inp && document.activeElement !== inp) inp.value = p.name || '';
  if(inp) inp.placeholder = p.label;
  const meta = ppvEl('ppDetail');
  if(!meta) return;
  const m = meta.querySelector('.ppdmeta');
  if(m) m.innerHTML = p.items + ' 张图 · ' + p.faces + ' 张脸 · 编号 ' + p.seq + (p.name ? '' : ' · 未命名');
  const d = ppvEl('ppNameInp');
  if(d) d.setAttribute('aria-label', '人物名字：' + p.label);
}
async function ppvDoTag(pid, raw){
  const p = ppvPerson(pid); if(!p) return;
  const v = String(raw || '').trim();
  if(!v) return;
  const remove = v.charAt(0) === '-';
  const tag = remove ? v.slice(1).trim() : v;
  if(!tag){ toast('标签名不能为空', 'warn'); return; }
  try{
    const j = await api('/api/face/person/tag', {person:pid, tag:tag, remove:remove});
    const d = (j && j.data) || {};
    toast(d.message || ((remove ? '已移除标签：' : '已打标签：') + tag + '（' + (d.updated || 0) + ' 张）'));
  }catch(e){ toast((e && e.message) || '打标签失败', 'err'); return; }
  if(PPV.sel === pid) ppvDetailShow(p);
  ppSyncSide();
}
async function ppvTagMany(ids, raw){
  const v = String(raw || '').trim();
  if(!v || !ids.length) return;
  const remove = v.charAt(0) === '-';
  const tag = remove ? v.slice(1).trim() : v;
  if(!tag){ toast('标签名不能为空', 'warn'); return; }
  let ok = 0, upd = 0, firstErr = '';
  for(let i=0;i<ids.length;i++){
    try{
      const j = await api('/api/face/person/tag', {person:ids[i], tag:tag, remove:remove});
      const d = (j && j.data) || {};
      ok++; upd += (d.updated || 0);
    }catch(e){ if(!firstErr) firstErr = (e && e.message) || '失败'; }
  }
  toast('已给 ' + ok + '/' + ids.length + ' 人打标签：' + tag + '（' + upd + ' 张图）' + (firstErr ? ' · 首个错误：' + firstErr : ''), firstErr ? 'warn' : 'ok');
  ppvClearMarks();
  ppSyncSide();
}
function ppvDoMerge(srcIds, dstId){
  const dst = ppvPerson(dstId); if(!dst) return;
  const srcs = srcIds.filter(function(id){ return id !== dstId; }).map(ppvPerson).filter(Boolean);
  if(!srcs.length) return;
  const total = srcs.reduce(function(a, p){ return a + p.items; }, 0);
  if(!confirm('把 ' + srcs.length + ' 个人物合并到「' + dst.label + '」？\n'
    + srcs.map(function(p){ return '· ' + p.label + '（' + p.items + ' 张图）'; }).join('\n')
    + '\n合并后这 ' + total + ' 张图会归到「' + dst.label + '」名下，共 ' + (dst.items + total) + ' 张。')) return;
  (async function(){
    let ok = 0;
    for(let i=0;i<srcs.length;i++){
      try{
        await api('/api/face/person/merge', {src:srcs[i].id, dst:dstId});
        ok++;
      }catch(e){ toast((e && e.message) || '合并失败', 'err'); break; }
    }
    if(ok) toast('已合并 ' + ok + ' 个人物到「' + dst.label + '」');
    ppvClearMarks();
    PPV.detail = null;
    PPV.sel = dstId;
    await ppvAfterWrite();
  })();
}

async function ppvAfterWrite(){
  PPV.detail = null;
  await ppvLoad(true);
  ppSyncSide();
  if(state.page === 'library') reload();
}

/* ==========================================================================
   扫描 / 清理缓存 / 退出
   ========================================================================== */
async function ppvScan(){
  if(PPV.scanRunning){
    try{ await api('/api/face/cancel', {}); toast('正在停止扫描…'); }
    catch(e){ toast((e && e.message) || '停止失败', 'err'); }
    return;
  }
  try{
    const j = await api('/api/face/scan', {force:false});
    const d = (j && j.data) || {};
    PPV.scanRunning = true;
    ppvPaintBar();
    ppvScanStart();
    if(d.total) toast('开始扫描 ' + d.total + ' 张图');
  }catch(e){
    const code = (e && e.code) || '';
    if(code === 'runtime_missing') toast('还没装人脸运行时：先在上面那两行里装好', 'warn');
    else if(code === 'model_missing') toast('还没装人脸模型：先在上面那两行里装好', 'warn');
    else if(code === 'busy') toast('已经在扫描了', 'warn');
    else toast((e && e.message) || '启动扫描失败', 'err');
    ppvStatusLoad();
  }
}
function ppvScanStart(){
  ppvScanStop();
  PPV.scanTimer = setInterval(ppvScanTick, 900);
  ppvScanTick();
}
function ppvScanStop(){
  if(PPV.scanTimer){ clearInterval(PPV.scanTimer); PPV.scanTimer = 0; }
}
async function ppvScanTick(){
  if(state.page !== 'people'){ ppvScanStop(); PPV.scanRunning = false; return; }
  if(PPV.scanInFlight) return;
  PPV.scanInFlight = true;
  let st = null;
  try{ st = (await api('/api/face/status')).data; PPV.scanFails = 0; }
  catch(_){
    PPV.scanFails = (PPV.scanFails || 0) + 1;
    if(PPV.scanFails < 3) return;
    ppvScanStop(); PPV.scanRunning = false; ppvPaintBar();
    toast('扫描状态查询连续失败，已停止轮询', 'err');
    return;
  }finally{
    PPV.scanInFlight = false;
  }
  PPV.st = st;
  const pr = (st && st.progress) || {};
  ppvPaintStat();
  ppvStateCheck();
  if(pr.running){
    PPV.scanRunning = true;
    ppvPaintBar();
    return;
  }
  ppvScanStop();
  const was = PPV.scanRunning;
  PPV.scanRunning = false;
  ppvPaintBar();
  if(was){
    toast(pr.error ? ('扫描结束：' + pr.error) : '扫描结束', pr.error ? 'err' : 'ok');
    await ppvAfterWrite();
  }
}
async function ppvClearCache(){
  const c = (PPV.st && PPV.st.cache) || {};
  if(!confirm('清掉人脸索引、' + (c.crops || 0) + ' 张人物封面与 embs？\n下一次扫描会重新生成（要花时间重算全库）。')) return;
  try{
    await api('/api/cache/clear', {face:true});
    toast('已清掉人脸缓存');
  }catch(e){ toast((e && e.message) || '清理失败', 'err'); return; }
  PPV.detail = null;
  PPV.sel = null;
  PPV.marks.clear();
  await ppvLoad(false);
  ppSyncSide();
}

/* ==========================================================================
   批量条
   ========================================================================== */
function ppvBatchClick(e){
  const b = e.target.closest('[data-b]'); if(!b) return;
  const ids = Array.from(PPV.marks);
  const act = b.dataset.b;
  if(act === 'clear'){ ppvClearMarks(); return; }
  if(act === 'markall'){ ppvMarkAll(); return; }
  if(act === 'merge'){ if(ids.length) ppvMergePicker(ids, '把这 ' + ids.length + ' 个人物合并到…', '合并后都归到目标名下。这一步只能靠「拆成新人物」分回去，先确认它们确实是同一个人。'); return; }
  if(act === 'tag'){ ppvBatchTagUI(); return; }
}
function ppvBatchTagUI(){
  const host = ppvEl('ppBatchAct'); if(!host) return;
  if(ppvEl('ppBatchInp')){ host.innerHTML = ''; return; }
  host.innerHTML = '<input id="ppBatchInp" placeholder="标签名（前缀 - 表示移除）" aria-label="批量标签名" autocomplete="off">'
    + '<button class="btn primary" id="ppBatchGo">应用</button>';
  const inp = ppvEl('ppBatchInp');
  const go = function(){ const v = inp ? inp.value.trim() : ''; if(v) ppvTagMany(Array.from(PPV.marks), v); };
  const b = ppvEl('ppBatchGo'); if(b) b.onclick = go;
  if(inp){ inp.focus(); inp.onkeydown = function(e){ if(e.key === 'Enter'){ e.preventDefault(); go(); } }; }
}

/* ==========================================================================
   未就绪 / 安装引导 / 空态（#ppState）
   ========================================================================== */
function ppvStateCheck(){
  const el = ppvEl('ppState'); if(!el) return;
  /* 搜索 / 筛选把结果滤空：索引里有人、列表是空的 —— 与「索引是空的 / 还没就绪」不是一回事，
     此前这一支没有任何提示，只剩底栏一行「显示 0 / 1417 人」（T2-B3）。 */
  if(PPV.loaded && PPV.people.length && !PPV.rows.length){
    el.hidden = false;
    el.innerHTML = '<div class="empty">'
      + '<div class="eico">' + ICON.person + '</div>'
      + '<b>没有匹配的人物</b>'
      + '<span class="esub">当前搜索 / 筛选下一个人物都没有。换个词，或把筛选切回「全部」。</span>'
      + '<div class="ppactions"><button class="btn primary" data-ppstate="resetq">清除搜索与筛选</button></div>'
      + '</div>';
    return;
  }
  const has = PPV.loaded && PPV.people.length > 0;
  if(has){ el.hidden = true; el.innerHTML = ''; return; }
  el.hidden = false;
  const st = PPV.st || {};
  const ready = PPV.loaded && !PPV.err && st.available !== false;
  el.innerHTML = ready ? ppvEmptyHTML() : ppvNotReadyHTML();
}
function ppvEmptyHTML(){
  /* 空态用全应用同一套 .empty 词汇（.eico 48px 图标 + <b> 标题 + .esub 副文 + 一个主动作），
     与库页的「库里还没有条目」长得一样，不再自己拼一套灰字。 */
  return '<div class="empty">'
    + '<div class="eico">' + ICON.person + '</div>'
    + '<b>人物索引是空的</b>'
    + '<span class="esub">人脸索引里一个人物都没有。点「扫描人脸」扫一遍全库，新导入的图片会在扫描时加进来。</span>'
    + '<div class="ppactions"><button class="btn primary" data-ppstate="scan">扫描人脸</button>'
    + '<button class="btn" data-ppstate="refresh">重新读取</button></div>'
    + '</div>';
}
function ppvNotReadyHTML(){
  const st = PPV.st || {};
  const rs = st.reason || '';
  const rtPkg = IS_MAC ? 'onnxruntime (CoreML / CPU)' : 'onnxruntime-directml';
  const msg = {
    no_cache:'还没建过人脸索引。先装好运行时与模型，再扫一遍全库。',
    runtime_missing:'缺人脸运行时（' + rtPkg + '）。',
    model_missing:'缺人脸模型（buffalo_l）。',
    index_missing:'索引文件不在或读不出来，扫一遍就能重建。'
  }[rs] || (st.message || '人脸功能当前不可用。');
  /* 标题与说明用全应用同一套 .empty 词汇；下面的安装项卡片与进度条留在 .empty 之外 ——
     它们是两行可操作的清单（左对齐），不是空态文案。 */
  const parts = [];
  parts.push('<div class="empty">'
    + '<div class="eico">' + ICON.person + '</div>'
    + '<b>' + (PPV.err ? '读取人物清单失败' : '人脸功能还没就绪') + '</b>'
    + '<span class="esub">' + esc(PPV.err || msg) + '</span>'
    + '</div>');
  const s = PPV.setup;
  if(s){
    const rt = s.runtime || {}, md = s.models || {}, pr = s.progress || {};
    const running = !!pr.running;
    const line = function(title, sub, ready, what, bytes){
      return '<div class="pprow2"><div class="ppr2main"><div class="ppr2t">' + title + '</div>'
        + '<div class="ppr2s">' + sub + (bytes ? ' · ' + fmtBytes(bytes) : '') + '</div></div>'
        + (ready ? '<span class="ppnote">已就绪</span>'
          : '<button class="btn primary" data-ppstate="setup" data-what="' + what + '"' + (running ? ' disabled' : '') + '>安装</button>')
        + '</div>';
    };
    parts.push(line('人脸运行时', rtPkg, !!rt.ready, 'runtime', rt.depsBytes));
    const nFiles = typeof md.files === 'number' ? md.files
      : (Array.isArray(md.files) ? md.files.length : (md.files && typeof md.files === 'object' ? Object.keys(md.files).length : 0));
    parts.push(line('人脸模型', (md.pack || 'buffalo_l') + (nFiles ? '（' + nFiles + ' 个文件）' : ''), !!md.ready, 'models', md.bytes));
    if(pr.running){
      const pct = pr.total ? Math.round((pr.done || 0) * 100 / pr.total) : 0;
      parts.push('<div class="ppbar2"><i style="width:' + pct + '%"></i></div>');
      parts.push('<div class="ppssub">' + esc(pr.message || (what2label(pr.phase) + '下载中')) + ' ' + (pr.done || 0) + (pr.total ? '/' + pr.total : '') + '</div>');
    }else if(pr.error){
      parts.push('<div class="ppssub">上次安装失败：' + esc(pr.error) + '</div>');
    }
  }
  parts.push('<div class="ppactions">'
    + '<button class="btn" data-ppstate="refresh">重新检测</button>'
    + '<button class="btn" data-ppstate="scan">扫描人脸</button></div>');
  return parts.join('');
}
function what2label(phase){
  if(phase === 'runtime') return '运行时';
  if(phase === 'models') return '模型';
  return '人脸';
}
async function ppvSetupLoad(){
  try{ PPV.setup = (await api('/api/face/setup/status')).data; }
  catch(_){ PPV.setup = null; }
  if(state.page !== 'people') return;
  ppvStateCheck();
  const pr = (PPV.setup && PPV.setup.progress) || {};
  if(pr.running) ppvInstallStart();
}
async function ppvSetupRun(what){
  try{
    if(what === 'runtime') await api('/api/face/setup/runtime', {force:false});
    else await api('/api/face/setup/models', {pack:'buffalo_l', force:false});
    toast('开始安装' + (what === 'runtime' ? '人脸运行时' : '人脸模型'));
  }catch(e){
    if((e && e.code) === 'busy'){ toast('安装已经在跑'); ppvInstallStart(); return; }
    toast((e && e.message) || '安装启动失败', 'err');
    return;
  }
  ppvInstallStart();
}
function ppvInstallStart(){
  ppvInstallStop();
  PPV.installTimer = setInterval(ppvInstallTick, 900);
  ppvInstallTick();
}
function ppvInstallStop(){
  if(PPV.installTimer){ clearInterval(PPV.installTimer); PPV.installTimer = 0; }
}
async function ppvInstallTick(){
  if(state.page !== 'people'){ ppvInstallStop(); return; }
  if(PPV.installInFlight) return;
  PPV.installInFlight = true;
  try{ PPV.setup = (await api('/api/face/setup/status')).data; }
  catch(_){ return; }
  finally{ PPV.installInFlight = false; }
  const s = PPV.setup || {};
  const pr = s.progress || {};
  ppvStateCheck();
  if(pr.running) return;
  ppvInstallStop();
  if(pr.phase === 'done'){
    toast('安装完成');
    await ppvStatusLoad();
    await ppvLoad(false);
  }else if(pr.error){
    toast('安装失败：' + pr.error, 'err');
  }
}

/* #ppState 里的按钮：一个委托搞定 */
document.addEventListener('click', function(e){
  const b = e.target.closest && e.target.closest('#ppState [data-ppstate]');
  if(!b) return;
  const a = b.dataset.ppstate;
  if(a === 'resetq'){
    /* 空态里的「清除搜索与筛选」：与手点「全部」chip + 清空搜索框完全等价（T2-B3）。 */
    PPV.q = '';
    const s = ppvEl('ppSearch'); if(s) s.value = '';
    PPV.filter = 'all';
    const c = document.querySelector('#ppFilter [data-ppf="all"]');
    if(c){ c.classList.add('active'); c.setAttribute('aria-pressed', 'true');
      const other = document.querySelectorAll('#ppFilter [data-ppf]:not([data-ppf="all"])');
      for(let i=0;i<other.length;i++){ other[i].classList.remove('active'); other[i].setAttribute('aria-pressed', 'false'); } }
    ppvBuild(); ppvPaint();
  }
  else if(a === 'refresh'){ ppvStatusLoad(); ppvSetupLoad(); ppvLoad(false); }
  else if(a === 'scan') ppvScan();
  else if(a === 'setup') ppvSetupRun(b.dataset.what);
});
/* 页面卸载时收掉两个轮询，别让定时器在后台空转 */
window.addEventListener('beforeunload', function(){ ppvScanStop(); ppvInstallStop(); });