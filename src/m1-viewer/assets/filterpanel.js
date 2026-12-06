/* filterpanel.js — 筛选面板：筛选 chip、锚定筛选面板、评分档计数、卡片内文本预览。 */

/* ==========================================================================
   筛选 chip 与锚定面板
   ========================================================================== */
function activeFilterList(){
  const out = [];
  const v = viewOf();
  if(v.id !== 'all') out.push({key:'view', text:'视图：'+v.label});
  if(state.folder) out.push({key:'folder', text:'文件夹：'+((state.folders||[]).find(f=>f.id===state.folder)?.name || state.folder)});
  if(state.tag) out.push({key:'tag', text:'标签：'+state.tag});
  if(state.ext) out.push({key:'ext', text:'格式：'+state.ext});
  if(state.f.star != null) out.push({key:'star', text: state.f.star ? `评分 ≥ ${state.f.star}` : '无评分'});
  state.f.colors.forEach(c=>out.push({key:'color:'+c, text:'颜色：'+(COLORS.find(x=>x.id===c)?.label || c)}));
  state.f.shapes.forEach(s=>out.push({key:'shape:'+s, text:'形状：'+(SHAPES.find(x=>x.id===s)?.label || s)}));
  const a = state.f.adv;
  if(a.wMin) out.push({key:'wMin', text:`宽 ≥ ${a.wMin}px`});
  if(a.hMin) out.push({key:'hMin', text:`高 ≥ ${a.hMin}px`});
  if(a.pxMin) out.push({key:'pxMin', text:`像素 ≥ ${a.pxMin}M`});
  if(a.sizeMin) out.push({key:'sizeMin', text:`体积 ≥ ${a.sizeMin}MB`});
  if(a.sizeMax) out.push({key:'sizeMax', text:`体积 ≤ ${a.sizeMax}MB`});
  /* 时间维度（A1-1）：两端合成一个 chip —— 清掉它就是「不再按时间筛」，不给两个 ✕ 添乱。 */
  if(a.dateFrom || a.dateTo){
    const t = (a.dateFrom && a.dateTo) ? `${a.dateFrom} ~ ${a.dateTo}`
            : (a.dateFrom ? `≥ ${a.dateFrom}` : `≤ ${a.dateTo}`);
    out.push({key:'date', text:'时间：'+t});
  }
  /* 排除项（右键排除）：key 一律带 ! 前缀，removeFilter 按前缀认；文本带「排除」前缀，
     跟包含项并排显示时也能一眼分清是筛还是排。 */
  const ex = state.ex;
  if(ex.folder) out.push({key:'!folder', text:'排除 文件夹：'+((state.folders||[]).find(f=>f.id===ex.folder)?.name || ex.folder)});
  if(ex.tag) out.push({key:'!tag', text:'排除 标签：'+ex.tag});
  if(ex.ext) out.push({key:'!ext', text:'排除 格式：'+ex.ext});
  if(ex.star != null) out.push({key:'!star', text: ex.star ? `排除 评分 ≥ ${ex.star}` : '排除 无评分'});
  ex.colors.forEach(c=>out.push({key:'!color:'+c, text:'排除 颜色：'+(COLORS.find(x=>x.id===c)?.label || c)}));
  ex.shapes.forEach(s=>out.push({key:'!shape:'+s, text:'排除 形状：'+(SHAPES.find(x=>x.id===s)?.label || s)}));
  (ex.people||[]).forEach(p=>out.push({key:'!person:'+p, text:'排除 人物：'+p}));
  if(state.q) out.push({key:'q', text:'搜索：'+state.q});
  /* 智能文件夹与条件树同样是「当前生效的筛选」。inspector 的「生效条件」整栏就是按
     本列表是否为空决定渲不渲染的，漏掉这两项时那一栏会整块消失。 */
  if(state.sf) out.push({key:'sf', text:'智能文件夹：' + (((state.smartFolders||[]).find(s=>s.id===state.sf)||{}).name || state.sf)});
  if(state.conditions && state.conditions.length) out.push({key:'conditions', text:'条件：'+condSummary(state.conditions)});
  return out;
}
// 颜色筛选入口的彩色圆环图标已随筛选按钮渲染收敛到 assets/menu.js
function renderFilterChips(){
  $('#fbtns').innerHTML = filterButtonsHtml();   // 唯一渲染函数：assets/menu.js
  $('#fchips').innerHTML = filterChipsHtml();
  renderViewTitle();
  closeFilterPanel();
}
function removeFilter(key){
  /* 排除 chip（! 前缀）：只清 state.ex 的对应槽位，包含态不动 */
  if(key.startsWith('!')){
    const k = key.slice(1), ex = state.ex;
    if(k === 'folder') ex.folder = null;
    if(k === 'tag') ex.tag = null;
    if(k === 'ext') ex.ext = null;
    if(k === 'star') ex.star = null;
    if(k.startsWith('color:')) ex.colors = ex.colors.filter(x=>x !== k.slice(6));
    if(k.startsWith('shape:')) ex.shapes = ex.shapes.filter(x=>x !== k.slice(6));
    if(k.startsWith('person:')) ex.people = ex.people.filter(x=>x !== k.slice(7));
    renderFilterChips(); reload(); commitNav(); return;
  }
  if(key === 'view') return setView('all');
  if(key === 'folder'){ state.folder = null; }
  if(key === 'tag'){ state.tag = null; }
  if(key === 'ext'){ state.ext = null; }
  if(key === 'star') state.f.star = null;
  if(key.startsWith('color:')) state.f.colors = state.f.colors.filter(x=>x !== key.slice(6));
  if(key.startsWith('shape:')) state.f.shapes = state.f.shapes.filter(x=>x !== key.slice(6));
  if(key === 'wMin') state.f.adv.wMin = null;
  if(key === 'hMin') state.f.adv.hMin = null;
  if(key === 'pxMin') state.f.adv.pxMin = null;
  if(key === 'sizeMin') state.f.adv.sizeMin = null;
  if(key === 'sizeMax') state.f.adv.sizeMax = null;
  if(key === 'date'){ state.f.adv.dateFrom = state.f.adv.dateTo = null; }
  if(key === 'q'){ state.q = ''; $('#q').value = ''; }
  if(key === 'sf'){ state.sf = null; $$('#smartfolders li.active').forEach(x=>x.classList.remove('active')); }
  if(key === 'conditions'){ state.conditions = null; renderCondBar(); renderTags(); }
  state.folder === null && $$('#folders li.active').forEach(x=>x.classList.remove('active'));
  state.tag === null && $$('#tags li.active').forEach(x=>x.classList.remove('active'));
  renderFilterChips(); reload(); commitNav();
}
let fpanelKind = null;
function closeFilterPanel(){ const p = $('#fpanel'); p.classList.remove('open'); p.innerHTML = ''; fpanelKind = null;
  /* 这里曾经顺手把 #fbtns 的 .active 全清掉：renderFilterChips() 先重建按钮、紧接着调本函数，
     刚渲染出的高亮立刻被抹掉 —— 只有面板开着时筛选按钮才亮（N-1）。按钮的 active/dot 完全由
     filterButtonsHtml() 按 state 渲染，这里不再动它。 */ }
/* 面板位置只在打开时算一次是不够的：打开时 #fchips 往往是空的，选中第一项后 chip 行才凭空
   出现，面板仍停在按钮行下面，正好压住新出现的 chip 的 ✕ 与「重置」——想清筛选得先关面板，
   点下去还会命中面板里的选项（T3-BUG-3）。所以位置算法单独抽出来，凡是 chips 行可能变化
   （afterFilterChange）都要重算一次；面板要落在 chip 行下面，且始终夹在视口内。 */
function placeFilterPanel(kind, anchor){
  const p = $('#fpanel');
  if(!p || !p.classList.contains('open')) return;
  if(!anchor){
    const btns = $('#fbtns');
    anchor = btns ? btns.querySelector('[data-fk="' + kind + '"]') : null;
  }
  if(!anchor) return;
  const r = anchor.getBoundingClientRect(), pr = p.getBoundingClientRect();
  p.style.left = Math.max(8, Math.min(r.left, innerWidth - pr.width - 8)) + 'px';
  const chips = $('#fchips'), cr = chips ? chips.getBoundingClientRect() : null;
  const below = Math.max(r.bottom, (cr && cr.height) ? cr.bottom : r.bottom);
  p.style.top = Math.min(below + 6, Math.max(8, innerHeight - pr.height - 8)) + 'px';
}
function openFilterPanel(kind, anchor){
  fpanelKind = kind; renderFilterPanel(kind);
  $('#fpanel').classList.add('open');
  placeFilterPanel(kind, anchor);
}
/* 面板项的三态 class：未选 / 已包含 .on / 已排除 .off（样式见 panels.css 的 .fopt / .frow 段）。
   包含与排除同一维度互斥，所以两个布尔不会同时为真。 */
function selCls(included, excluded){ return included ? ' on' : (excluded ? ' off' : ''); }
function renderFilterPanel(kind){
  const p = $('#fpanel');
  const f = state.f;
  /* 每个分支都是整块重写 p.innerHTML，正在输入的筛选词与焦点会被一起丢掉：
     重建前收起来，末尾还回去。 */
  const prevSearch = p.querySelector('#fpSearch');
  const keepVal = prevSearch ? prevSearch.value : '';
  const keepFocus = !!prevSearch && document.activeElement === prevSearch;
  const fpHead = (title, hint) => `<div class="fphead"><h4>${title}</h4>${hint ? `<span class="fphint">${hint}</span>` : ''}</div>`;
  if(kind === 'color'){
    p.innerHTML = `${fpHead('颜色', '左键包含 · 右键排除')}<div class="fgrid">${COLORS.map(c=>
      `<span class="fopt${selCls(f.colors.includes(c.id), state.ex.colors.includes(c.id))}" data-c="${c.id}">
        <span class="c" style="background:rgb(${c.rgb.join(',')})"></span>${c.label}</span>`).join('')}</div>`;
  }else if(kind === 'shape'){
    p.innerHTML = `${fpHead('形状', '左键包含 · 右键排除')}<div class="fgrid">${SHAPES.map(s=>
      `<span class="fopt${selCls(f.shapes.includes(s.id), state.ex.shapes.includes(s.id))}" data-s="${s.id}">${s.label}<span class="n">${s.hint}</span></span>`).join('')}</div>`;
  }else if(kind === 'rate'){
    p.innerHTML = `${fpHead('评分', '左键包含 · 右键排除')}<div class="fgrid">${RATINGS.map(r=>
      `<span class="fopt${selCls(f.star === r.v, state.ex.star === r.v)}" data-r="${r.v}">${r.label}<span class="n" data-rc="${r.v}"></span></span>`).join('')}</div>`;
    loadRateCounts();     // 各档命中数：某档为 0 时用户一眼就能看出来，不会以为是坏了
  }else if(kind === 'format'){
    const exts = state.exts || [];
    p.innerHTML = `${fpHead('格式', '左键包含 · 右键排除')}<input class="inp finput" id="fpSearch" placeholder="筛选扩展名">
      <div class="fcol" id="fpExtList">${exts.map(e=>
        `<div class="frow${selCls(state.ext === e.ext, state.ex.ext === e.ext)}" data-e="${esc(e.ext)}"><span>${esc(e.ext)}</span><span class="n">${e.count}</span></div>`).join('')}</div>`;
    const inp = $('#fpSearch');
    if(inp){
      const rows = Array.from(p.querySelectorAll('#fpExtList .frow')).map(r => [r, (r.dataset.e || '').toLowerCase()]);
      const applyFilter = () => {
        const v = inp.value.trim().toLowerCase();
        for(let i = 0; i < rows.length; i++){
          rows[i][0].classList.toggle('hidden', !!v && !rows[i][1].includes(v));
        }
      };
      let rafId = 0;
      inp._applyFilter = applyFilter;
      inp.oninput = () => {
        if(rafId) cancelAnimationFrame(rafId);
        rafId = requestAnimationFrame(() => { rafId = 0; applyFilter(); });
      };
    }
  }else if(kind === 'tag'){
    const tags = state.tags || [];
    p.innerHTML = `${fpHead('标签', '左键包含 · 右键排除')}<input class="inp finput" id="fpSearch" placeholder="筛选标签">
      <div class="fcol" id="fpTagList">${tags.map(t=>
        `<div class="frow${selCls(state.tag === t.name, state.ex.tag === t.name)}" data-t="${esc(t.name)}"><span>${esc(t.name)}</span><span class="n">${t.count}</span></div>`).join('')}</div>`;
    const inp = $('#fpSearch');
    if(inp){
      const rows = Array.from(p.querySelectorAll('#fpTagList .frow')).map(r => [r, (r.dataset.t || '').toLowerCase()]);
      const applyFilter = () => {
        const v = inp.value.trim().toLowerCase();
        for(let i = 0; i < rows.length; i++){
          rows[i][0].classList.toggle('hidden', !!v && !rows[i][1].includes(v));
        }
      };
      let rafId = 0;
      inp._applyFilter = applyFilter;
      inp.oninput = () => {
        if(rafId) cancelAnimationFrame(rafId);
        rafId = requestAnimationFrame(() => { rafId = 0; applyFilter(); });
      };
    }
  }else if(kind === 'folder'){
    p.innerHTML = `${fpHead('文件夹', '左键包含 · 右键排除')}<div class="fcol">${(state.folders||[]).map(x=>
      `<div class="frow${selCls(state.folder === x.id, state.ex.folder === x.id)}" data-f="${esc(x.id)}" style="padding-inline-start:${8+x.depth*12}px">
        ${ICON.folder}<span>${esc(x.name)}</span>${x.own ? `<span class="n">${x.count}</span>` : ''}</div>`).join('')}</div>`;
  }else if(kind === 'saved'){
    p.innerHTML = `<h4>已存筛选</h4>
      <button class="btn" id="fsSave" style="width:100%;margin-bottom:var(--s2)">保存当前筛选…</button>
      <div class="fcol" id="fsList"></div>`;
    const sv = $('#fsSave');
    if(sv){
      if(!canWrite()){ sv.disabled = true; sv.title = '只读模式：库不可写，不能保存筛选'; }
      sv.onclick = () => savedFilterSave();
    }
    fillSavedFilterList(true);   // 每次打开都重拉：库根文件可能被 Eagle 或手工改过
  }else if(kind === 'date'){
    /* 时间维度（A1-1）：快捷区间只往两个日期框里填值，应用与否由用户决定 ——
       与「更多筛选」的数值框同一个交互模型；值一律本地 YYYY-MM-DD。 */
    const a = f.adv;
    p.innerHTML = `<h4>时间</h4>
      <div class="fgrid">${DATE_QUICK.map(q=>`<span class="fopt" data-dq="${q.k}">${q.label}</span>`).join('')}</div>
      <div class="fnum"><span style="width:44px">从</span><input class="inp" id="fpD1" type="date" value="${esc(a.dateFrom||'')}"></div>
      <div class="fnum"><span style="width:44px">到</span><input class="inp" id="fpD2" type="date" value="${esc(a.dateTo||'')}"></div>
      <div class="dhint">按「添加日期」筛（btime）。快捷区间会填进上面两个框；留空的一端不限制。</div>
      <div class="row" style="display:flex;gap:8px;justify-content:flex-end">
        <button class="btn" id="fpClear">清空</button><button class="btn primary" id="fpApply">应用</button></div>`;
    const d1 = $('#fpD1'), d2 = $('#fpD2');
    const mark = () => $$('#fpanel [data-dq]').forEach(el => {
      const r = dateQuickRange(el.dataset.dq);
      el.classList.toggle('on', !!r && d1.value === r[0] && d2.value === r[1]);
    });
    $$('#fpanel [data-dq]').forEach(el => { el.onclick = () => {
      const r = dateQuickRange(el.dataset.dq); if(!r) return;
      d1.value = r[0]; d2.value = r[1]; mark();
    };});
    if(d1 && d2){ d1.onchange = mark; d2.onchange = mark; mark(); }
    $('#fpApply').onclick = () => {
      f.adv.dateFrom = d1.value || null;
      f.adv.dateTo = d2.value || null;
      /* 起止选反了直接对调：否则是 0 条，用户会以为筛坏了 */
      if(f.adv.dateFrom && f.adv.dateTo && f.adv.dateFrom > f.adv.dateTo){
        const t = f.adv.dateFrom; f.adv.dateFrom = f.adv.dateTo; f.adv.dateTo = t;
      }
      closeFilterPanel(); renderFilterChips(); reload(); commitNav();
    };
    $('#fpClear').onclick = () => {
      f.adv.dateFrom = f.adv.dateTo = null;
      closeFilterPanel(); renderFilterChips(); reload(); commitNav();
    };
  }else{
    p.innerHTML = `<h4>更多筛选</h4>
      <div class="fnum"><span style="width:58px">宽 ≥</span><input class="inp" id="fpW" type="number" min="0" value="${f.adv.wMin||''}"><span>px</span></div>
      <div class="fnum"><span style="width:58px">高 ≥</span><input class="inp" id="fpH" type="number" min="0" value="${f.adv.hMin||''}"><span>px</span></div>
      <div class="fnum"><span style="width:58px">像素 ≥</span><input class="inp" id="fpPx" type="number" min="0" step="0.1" value="${f.adv.pxMin||''}"><span>Mpx</span></div>
      <div class="fnum"><span style="width:58px">体积</span><input class="inp" id="fpSmin" type="number" min="0" step="0.1" value="${f.adv.sizeMin||''}" placeholder="≥MB">
        <input class="inp" id="fpSmax" type="number" min="0" step="0.1" value="${f.adv.sizeMax||''}" placeholder="≤MB"></div>
      <div class="row" style="display:flex;gap:8px;justify-content:flex-end">
        <button class="btn" id="fpClear">清空</button><button class="btn primary" id="fpApply">应用</button></div>`;
    $('#fpApply').onclick = () => {
      f.adv.wMin = numberOrNull($('#fpW').value);
      f.adv.hMin = numberOrNull($('#fpH').value);
      f.adv.pxMin = numberOrNull($('#fpPx').value);
      f.adv.sizeMin = numberOrNull($('#fpSmin').value);
      f.adv.sizeMax = numberOrNull($('#fpSmax').value);
      closeFilterPanel(); renderFilterChips(); reload(); commitNav();
    };
    $('#fpClear').onclick = () => {
      f.adv = { wMin:null,hMin:null,pxMin:null,sizeMin:null,sizeMax:null, dateFrom:null,dateTo:null };
      closeFilterPanel(); renderFilterChips(); reload(); commitNav();
    };
  }
  const restore = p.querySelector('#fpSearch');
  if(restore && keepVal){
    restore.value = keepVal;
    if(typeof restore._applyFilter === 'function') restore._applyFilter();
    else if(typeof restore.oninput === 'function') restore.oninput();   // 按旧词重新过滤一遍
  }
  if(restore && keepFocus) restore.focus();
}
const numberOrNull = v => { const n = Number(v); return (v === '' || !isFinite(n) || n <= 0) ? null : n; };

/* 时间面板（A1-1）用到的日期工具。一律走本地时区：toISOString 是 UTC，
   东八区在 08:00 之前取到的是前一天，日期筛选会整体偏一天。 */
const DATE_QUICK = [
  {k:'today',  label:'今天'},
  {k:'d7',     label:'近 7 天'},
  {k:'d30',    label:'近 30 天'},
  {k:'month',  label:'本月'},
  {k:'lmonth', label:'上月'},
  {k:'year',   label:'今年'},
];
function ymdStr(d){
  const p = n => String(n).padStart(2,'0');
  return `${d.getFullYear()}-${p(d.getMonth()+1)}-${p(d.getDate())}`;
}
function dayShift(d, n){
  const x = new Date(d.getFullYear(), d.getMonth(), d.getDate());
  x.setDate(x.getDate() + n);
  return x;
}
function dateQuickRange(k){
  const t = new Date();
  if(k === 'today')  return [ymdStr(t), ymdStr(t)];
  if(k === 'd7')     return [ymdStr(dayShift(t, -6)), ymdStr(t)];
  if(k === 'd30')    return [ymdStr(dayShift(t, -29)), ymdStr(t)];
  if(k === 'month')  return [ymdStr(new Date(t.getFullYear(), t.getMonth(), 1)), ymdStr(t)];
  if(k === 'lmonth') return [ymdStr(new Date(t.getFullYear(), t.getMonth()-1, 1)),
                             ymdStr(new Date(t.getFullYear(), t.getMonth(), 0))];
  if(k === 'year')   return [ymdStr(new Date(t.getFullYear(), 0, 1)), ymdStr(t)];
  return null;
}
/* 评分面板各档命中数：优先直接用 /api/library 返回的 O(1) starCounts（零 HTTP 请求），缺失时并行兜底 */
async function loadRateCounts(){
  const sc = state.starCounts;
  if(Array.isArray(sc) && sc.length >= 6){
    let cum = 0;
    for(let v = 5; v >= 1; v--){
      cum += (+sc[v] || 0);
      const el = document.querySelector(`#fpanel [data-rc="${v}"]`);
      if(el) el.textContent = cum;
    }
    const el0 = document.querySelector('#fpanel [data-rc="0"]');
    if(el0) el0.textContent = (+sc[0] || 0);
    return;
  }
  const specs = [[5,'star>=5'],[4,'star>=4'],[3,'star>=3'],[2,'star>=2'],[1,'star>=1'],[0,'star<1']];
  await Promise.all(specs.map(async ([v,q]) => {
    try{
      const {data} = await api('/api/items?limit=1&q='+encodeURIComponent(q));
      const el = document.querySelector(`#fpanel [data-rc="${v}"]`);
      if(el) el.textContent = data.total;
    }catch(_){}
  }));
}
/* ==========================================================================
   已存筛选（Eagle 3.6.11）
   库根 saved-filters.json（顶层数组，rule = q / f / conditions）。服务端只管存取，
   应用筛选是纯前端动作：把 rule 写回 state.q / state.f / state.conditions，
   再走 clearFilters 的同一条收尾路径（面板会关、chip 会重渲）。
   ========================================================================== */
let savedFilters = null;                 // null = 还没拉过 / 刚被写操作作废；数组 = 服务端最新清单
const SAVED_ADV_LABEL = { wMin:'宽≥', hMin:'高≥', pxMin:'像素≥', sizeMin:'体积≥', sizeMax:'体积≤',
                           dateFrom:'从 ', dateTo:'到 ' };
const savedById = id => (savedFilters || []).find(x => x.id === id) || null;
async function loadSavedFilters(force){
  if(savedFilters && !force) return savedFilters;
  try{
    const {data} = await api('/api/savedfilters');
    savedFilters = Array.isArray(data && data.items) ? data.items : [];
  }catch(_){ savedFilters = null; }       // 读不到（服务没起来）与「真的没有」必须分开
  return savedFilters;
}
/* 当前生效的筛选 —— 与 currentNavState 的区别是这里只取「筛什么」，
   view / folder / tag / ext / sf / group 属于「在哪看」，不往库里存（服务端同样只认这几个键）。
   ex 是右键排除项，也是「筛什么」，必须一起存 —— 否则存完再应用，排除就没了。 */
function savedRuleNow(){
  return { q: state.q || '',
           f: { colors: state.f.colors.slice(), shapes: state.f.shapes.slice(), star: state.f.star,
                adv: Object.assign({}, state.f.adv) },
           ex: JSON.parse(JSON.stringify(state.ex)),
           conditions: state.conditions ? JSON.parse(JSON.stringify(state.conditions)) : null };
}
function exCount(ex){
  if(!ex) return 0;
  return (ex.tag?1:0) + (ex.folder?1:0) + (ex.ext?1:0) + (ex.star != null?1:0)
       + (ex.colors||[]).length + (ex.shapes||[]).length + (ex.people||[]).length;
}
function savedRuleIsEmpty(r){
  const f = r.f || {}, adv = f.adv || {};
  return !(r.q || r.conditions || (f.colors||[]).length || (f.shapes||[]).length
           || f.star != null || Object.keys(SAVED_ADV_LABEL).some(k => adv[k]) || exCount(r.ex));
}
/* 一行摘要：存了什么，一眼能认出来（保存时也是默认名字的来源） */
function savedRuleText(r){
  r = r || {};
  const f = r.f || {}, out = [];
  if(r.q) out.push('搜索：' + r.q);
  if(f.star != null) out.push(f.star ? '评分 ≥ ' + f.star : '无评分');
  if((f.colors||[]).length) out.push('颜色 ' + f.colors.length + ' 项');
  if((f.shapes||[]).length) out.push('形状 ' + f.shapes.length + ' 项');
  const a = f.adv || {};
  Object.keys(SAVED_ADV_LABEL).forEach(k => { if(a[k]) out.push(SAVED_ADV_LABEL[k] + a[k]); });
  if(r.conditions && r.conditions.length) out.push('条件');
  const exN = exCount(r.ex);
  if(exN) out.push('排除 ' + exN + ' 项');
  return out.length ? out.join(' · ') : '空筛选';
}
function savedSuggestName(){
  const list = activeFilterList();
  return list.length ? list[0].text.replace(/^[^：]*：/, '').slice(0, 40) : '筛选';
}
async function fillSavedFilterList(force){
  if(!$('#fsList')) return;                 // 面板已经被关掉
  const list = await loadSavedFilters(force);
  const box = $('#fsList');                 // await 之后面板可能已被重建 / 关闭，重新取一次
  if(!box) return;
  if(list === null){
    box.innerHTML = '<div class="frow" style="cursor:default"><span>读取失败：本地服务没有响应</span></div>';
    return;
  }
  if(!list.length){
    box.innerHTML = '<div class="frow" style="cursor:default"><span>还没有已存筛选。先设好筛选，再点上面的按钮保存。</span></div>';
    return;
  }
  box.innerHTML = list.map(it => `<div class="frow" data-sfid="${esc(it.id)}">
      <span class="fsn">${esc(it.name || '（未命名）')}</span>
      <span class="fst">${esc(savedRuleText(it.rule))}</span>
      <button class="fsx" data-sfedit="${esc(it.id)}" title="重命名" aria-label="重命名">✎</button>
      <button class="fsx" data-sfdel="${esc(it.id)}" title="删除" aria-label="删除">✕</button>
    </div>`).join('');
}
/* 写操作后清单作废重拉：面板开着就就地重渲，不开就等下次打开 */
function savedFiltersChanged(){
  savedFilters = null;
  if(fpanelKind === 'saved') renderFilterPanel('saved');
}
/* 排除与包含互斥：已排除的值不能同时留在包含侧。
   正常操作（toggleFilter）不会产生这种组合，但「应用已存筛选」时包含侧来自当前状态
   （saved rule 不存 tag / folder / ext），完全可能撞上同一个值 —— 撞上就是 0 项，
   所以这里按同一套不变式把包含侧的重值摘掉。 */
function exDedupe(){
  const ex = state.ex;
  if(ex.tag && state.tag === ex.tag){ state.tag = null; $$('#tags li.active').forEach(li => li.classList.remove('active')); }
  if(ex.folder && state.folder === ex.folder){ state.folder = null; $$('#folders li.active').forEach(li => li.classList.remove('active')); }
  if(ex.ext && state.ext === ex.ext) state.ext = null;
  if(ex.star != null && state.f.star === ex.star) state.f.star = null;
  if(ex.colors.length) state.f.colors = state.f.colors.filter(c => !ex.colors.includes(c));
  if(ex.shapes.length) state.f.shapes = state.f.shapes.filter(s => !ex.shapes.includes(s));
}
function applySavedFilter(it){
  const r = it.rule || {}, f = r.f || {}, a = f.adv || {};
  state.q = typeof r.q === 'string' ? r.q : '';
  const qi = $('#q'); if(qi) qi.value = state.q;
  state.f = { colors: (f.colors||[]).slice(), shapes: (f.shapes||[]).slice(),
              star: typeof f.star === 'number' ? f.star : null,
              adv: { wMin:null, hMin:null, pxMin:null, sizeMin:null, sizeMax:null, dateFrom:null, dateTo:null } };
  Object.keys(SAVED_ADV_LABEL).forEach(k => { if(a[k]) state.f.adv[k] = a[k]; });
  const ex = r.ex || {};                     // 旧条目没有 ex → 空排除态，不能整块覆盖掉 state.ex 的函数形状
  state.ex = emptyEx();
  if(typeof ex.tag === 'string') state.ex.tag = ex.tag;
  if(typeof ex.folder === 'string') state.ex.folder = ex.folder;
  if(typeof ex.ext === 'string') state.ex.ext = ex.ext;
  if(typeof ex.star === 'number') state.ex.star = ex.star;
  state.ex.colors = (ex.colors || []).slice();
  state.ex.shapes = (ex.shapes || []).slice();
  state.ex.people = (ex.people || []).slice();
  exDedupe();
  state.conditions = r.conditions ? JSON.parse(JSON.stringify(r.conditions)) : null;
  /* 排除的人与包含侧那条 person 规则互斥（同 ppExclude 的不变式；人物模块没加载时跳过） */
  if(state.ex.people.length && typeof ppDropPersonCondition === 'function')
    state.ex.people.forEach(ppDropPersonCondition);
  closeFilterPanel(); renderFilterChips(); renderCondBar(); reload(); commitNav();
  toast('已应用筛选「' + (it.name || it.id) + '」');
}
function savedFilterSave(){
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  const rule = savedRuleNow();
  /* 空筛选不存（与 Eagle create() 同口径）；这里先挡一道，省得跑一趟必然 400 的请求 */
  if(savedRuleIsEmpty(rule)){
    toast('当前没有可保存的筛选：关键词 / 筛选 chip / 条件树至少要有一个', 'err'); return;
  }
  askText('保存当前筛选', savedSuggestName(), async name => {
    try{
      await api('/api/savedfilter/create', { name: name, rule: rule });
      savedFiltersChanged(); toast('已保存筛选「' + name + '」');
    }catch(e){ toast('保存失败：' + e.message, 'err'); }
  });
}
function savedFilterRename(it){
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  askText('重命名已存筛选', it.name || '', async name => {
    try{
      await api('/api/savedfilter/update', { id: it.id, patch: { name: name } });
      savedFiltersChanged(); toast('已重命名');
    }catch(e){ toast('重命名失败：' + e.message, 'err'); }
  });
}
function savedFilterDelete(it){
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  if(!confirm('删除已存筛选「' + (it.name || it.id) + '」？只删这条保存的筛选，条目一个都不动。')) return;
  api('/api/savedfilter/delete', { id: it.id })
    .then(() => { savedFiltersChanged(); toast('已删除筛选'); })
    .catch(e => toast('删除失败：' + e.message, 'err'));
}

/* 面板项的左键 = 包含、右键 = 排除（对齐 Eagle 的 includes / excludes）。同一维度互斥：
   选包含先清这一维的排除，反之亦然 —— 同一个值不可能既筛又排，否则必然 0 项。
   颜色/形状走纯前端过滤（state.f / state.ex），其余走各自字段的 != 记号（见 api.js excludeTokens）。 */
function toggleFilter(kind, value, neg){
  const f = state.f, ex = state.ex;
  const without = (list, v) => list.filter(x => x !== v);
  const toggle  = (list, v) => list.includes(v) ? without(list, v) : list.concat(v);
  /* 颜色 / 形状是多选集合：互斥只对**同一个值**生效 */
  if(kind === 'color'){
    if(neg){ f.colors = without(f.colors, value); ex.colors = toggle(ex.colors, value); }
    else   { ex.colors = without(ex.colors, value); f.colors = toggle(f.colors, value); }
    return;
  }
  if(kind === 'shape'){
    if(neg){ f.shapes = without(f.shapes, value); ex.shapes = toggle(ex.shapes, value); }
    else   { ex.shapes = without(ex.shapes, value); f.shapes = toggle(f.shapes, value); }
    return;
  }
  /* 标量维度（标签/文件夹/格式/评分一次只有一个值）：互斥只对同一个值生效 */
  const scalar = {
    rate:   [f,     'star',   ex, 'star'],
    format: [state, 'ext',    ex, 'ext'],
    tag:    [state, 'tag',    ex, 'tag'],
    folder: [state, 'folder', ex, 'folder'],
  }[kind];
  if(scalar){
    const [incObj, incKey, exObj, exKey] = scalar;
    const [aObj, aKey, bObj, bKey] = neg ? [exObj, exKey, incObj, incKey] : [incObj, incKey, exObj, exKey];
    if(aObj[aKey] === value){ aObj[aKey] = null; }
    else { aObj[aKey] = value; if(bObj[bKey] === value) bObj[bKey] = null; }
  }
}
/* 侧栏右键菜单（标签 / 文件夹）用：把这一项直接切成「排除」，再点一次取消。
   走的是面板右键那套 toggleFilter，只多一步「重画 chip + 重载 + 侧栏 active 同步」。 */
function toggleExclude(kind, value){
  toggleFilter(kind, value, true);
  if(kind === 'tag')    $$('#tags li').forEach(li => li.classList.toggle('active', !!state.tag && li.dataset.tag === state.tag));
  if(kind === 'folder') $$('#folders li').forEach(li => li.classList.toggle('active', !!state.folder && li.dataset.folder === state.folder));
  const on = kind === 'tag' ? state.ex.tag === value : state.ex.folder === value;
  renderFilterChips(); reload(); commitNav();
  toast((on ? '已排除：' : '已取消排除：') + value);
}
/* 面板里可筛的项 → {kind, value}：左键与右键共用一套取值，别再各写一份 closest 链。
   kind 与 fpanelKind 同一套名字（color / shape / rate / format / tag / folder）。 */
function panelTarget(e){
  const c = e.target.closest('[data-c]');  if(c)  return {kind:'color',  value:c.dataset.c};
  const s = e.target.closest('[data-s]');  if(s)  return {kind:'shape',  value:s.dataset.s};
  const r = e.target.closest('[data-r]');  if(r)  return {kind:'rate',   value:Number(r.dataset.r)};
  const el = e.target.closest('[data-e]'); if(el) return {kind:'format', value:el.dataset.e};
  const t = e.target.closest('[data-t]');  if(t)  return {kind:'tag',    value:t.dataset.t};
  const fl = e.target.closest('[data-f]'); if(fl) return {kind:'folder', value:fl.dataset.f};
  return null;
}
function panelClick(e){
  /* 已存筛选行：两个小按钮要先于行本身判（否则点「删除」会顺带应用一次筛选） */
  const ed = e.target.closest('[data-sfedit]');
  if(ed){ const it = savedById(ed.dataset.sfedit); if(it) savedFilterRename(it); return; }
  const dl = e.target.closest('[data-sfdel]');
  if(dl){ const it = savedById(dl.dataset.sfdel); if(it) savedFilterDelete(it); return; }
  const ap = e.target.closest('[data-sfid]');
  if(ap){ const it = savedById(ap.dataset.sfid); if(it) applySavedFilter(it); return; }
  const t = panelTarget(e); if(!t) return;
  toggleFilter(t.kind, t.value, false);
  renderFilterPanel(t.kind); afterFilterChange();
}
/* 右键 = 排除。返回是否吃掉了这次右键：面板里的空处 / 已存筛选行不拦，系统菜单照常弹。 */
function panelContext(e){
  const t = panelTarget(e); if(!t) return false;
  toggleFilter(t.kind, t.value, true);
  renderFilterPanel(t.kind); afterFilterChange();
  return true;
}
function afterFilterChange(){
  const fbtn = $('#fbtns').querySelector(`[data-fk="${fpanelKind}"]`);
  $('#fchips').innerHTML = filterChipsHtml();   // 唯一渲染函数：assets/menu.js
  renderViewTitle();                            // 顶栏标题跟着文件夹 / 标签走
  /* 面板里选的文件夹 / 标签，侧栏对应行也要亮起来（原先只有侧栏自己点才切 active） */
  $$('#folders li').forEach(li => li.classList.toggle('active', !!state.folder && li.dataset.folder === state.folder));
  $$('#tags li').forEach(li => li.classList.toggle('active', !!state.tag && li.dataset.tag === state.tag));
  const btns = $('#fbtns');
  /* 按钮上的点 = 这一维「有筛选」，包含与排除都算（与 menu.js 的 n 同一口径） */
  const n = {color:state.f.colors.length + state.ex.colors.length,
             tag:(state.tag?1:0) + (state.ex.tag?1:0),
             folder:(state.folder?1:0) + (state.ex.folder?1:0),
             shape:state.f.shapes.length + state.ex.shapes.length,
             rate:(state.f.star!=null?1:0) + (state.ex.star!=null?1:0),
             format:(state.ext?1:0) + (state.ex.ext?1:0),
             date:((state.f.adv.dateFrom||state.f.adv.dateTo)?1:0)}[fpanelKind] || 0;
  if(fbtn) fbtn.classList.toggle('active', n > 0);
  /* chips 行刚被重建（可能从「没有」变成「一行」），面板位置要跟着重算（T3-BUG-3） */
  placeFilterPanel(fpanelKind);
  reload(); commitNav();
}

/* ==========================================================================
   文本类条目：卡片内文本预览
   ========================================================================== */
const textCache = new Map();            // id → Promise<string|null>（并发/重复请求共用同一个）
function fetchText(it){
  if(textCache.has(it.id)) return textCache.get(it.id);
  const task = readText(it);
  textCache.set(it.id, task);
  return task;
}
async function readText(it){
  const ctrl = new AbortController();
  const timer = setTimeout(()=>ctrl.abort(), 7000);
  let out = null, ok = false;
  try{
    const r = await fetch('/file/'+encodeURIComponent(it.id),
      {headers:{'Range':'bytes=0-4095'}, signal:ctrl.signal});
    if(r.ok){
      let s = await r.text();
      s = s.replace(/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/g, '').trim();
      out = s.slice(0, TEXT_LIMIT);
      ok = true;
    }
  }catch(_){ out = null; }
  finally{ clearTimeout(timer); }
  /* 缓存里只留 Promise（fetchText 的命中分支直接返回它，调用方要 .then）。
     失败 / 超时的结果不进缓存，否则这个 id 再也不会重新请求，预览永远空着。 */
  if(!ok) textCache.delete(it.id);
  return out;
}
const textObserver = new IntersectionObserver(async entries => {
  for(const en of entries){
    if(!en.isIntersecting) continue;
    const el = en.target;
    textObserver.unobserve(el);
    const id = el.dataset.id, it = state.items.get(id);
    if(!it) continue;
    const txt = await fetchText(it);
    const card = state.cards.get(id);
    const host = card?.querySelector('.tprev');
    if(!host) continue;
    if(txt && txt.length){
      host.textContent = txt;
      host.style.display = '';
    }else{
      host.remove();                               // 取不到文字 → 退回占位块（主色底 + 扩展名）
      const p = card.querySelector('.ph'); if(p) p.style.display = 'flex';
    }
  }
}, {root: $('#scroll'), rootMargin: '400px'});
/* 网格重建（reload）时旧卡片已被丢弃，观察目标不清掉会一直持有它们的引用。
   只 disconnect 不销毁 observer：新卡片渲染时会重新 observe，懒加载语义不变。 */
function resetTextObserver(){ textObserver.disconnect(); }

