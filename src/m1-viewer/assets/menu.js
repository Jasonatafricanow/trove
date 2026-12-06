/* ==========================================================================
   menu.js —— 菜单 / 浮动条 / 检查器按钮 / 筛选 chip 的唯一渲染函数

   按钮的 id、顺序、图标、可用性全部从 state.js 的 ACTIONS 派生（可用性统一走
   canRun），本文件不再复制任何按钮列表；main.js 只负责调用与事件委托。
   经典 <script>（非 ES module），依赖 constants.js 的 ICON、state.js 的
   ACTIONS / actById / canRun / state / esc / $，以及 main.js 的 activeFilterList。
   ========================================================================== */

/* ==========================================================================
   右键菜单（由 ACTIONS 生成）
   ========================================================================== */
function menuHtml(ctx){
  return ACTIONS.filter(a=>a.sep || !a.hideInMenu).map(a => {
    if(a.sep) return '<div class="sep"></div>';
    const dis = canRun(a, ctx) ? '' : 'style="opacity:.38;pointer-events:none"';
    if(a.submenu){
      return `<div class="mi sub" ${dis}>${ICON[a.icon]||''}<span>${a.label}</span><span class="k">›</span>
        <div class="menu fly">${a.submenu.map(s=>`<div class="mi" data-sub="${esc(s.label)}">${s.label}</div>`).join('')}</div></div>`;
    }
    return `<div class="mi ${a.danger?'danger':''}" data-act="${a.id}" ${dis}>${ICON[a.icon]||''}
      <span>${a.label}</span><span class="k">${keyText(a.kbd)}</span></div>`;
  }).join('');
}
function openMenu(x, y, ctx){
  const m = $('#ctxMenu');
  m.className = 'menu';                    // 清掉可能残留的 .lpanel（布局面板与菜单共用这个容器）
  m.innerHTML = menuHtml(ctx);
  m.classList.add('open');
  /* 尺寸必须量 offsetWidth/offsetHeight：入场动画（panels.css 的 popin，从 scale(.96) 起）这一帧
     还没结束，getBoundingClientRect() 拿到的是缩小后的值 —— 贴底弹出时漏算约 4%，菜单底边越过
     视口 17px，最后一项只剩 2px、点不到（T1-BUG-01）。 */
  const mw = m.offsetWidth, mh = m.offsetHeight;
  m.style.left = Math.max(4, Math.min(x, innerWidth - mw - 8)) + 'px';
  m.style.top = Math.max(4, Math.min(y, innerHeight - mh - 8)) + 'px';
  /* 子菜单向右展开（left:100%），主菜单贴住窗口右边时会飞出屏幕。
     子菜单此刻是 display:none，量不出真实宽度，按它的 min-width:196px 估算：
     剩余空间不够就整批加 .flip，改成向左展开。 */
  const room = innerWidth - (parseFloat(m.style.left) + m.offsetWidth) - 8;
  m.querySelectorAll('.fly').forEach(f => f.classList.toggle('flip', room < 196));
  m.dataset.ids = (ctx.ids||[]).join(',');
}
/* 关闭时连面板类与面板自己的委托一起清掉：.lpanel/.rpanel 只该在面板打开期间存在，
   oninput/onchange 也只有面板用（菜单条目走 #ctxMenu 上那个常驻的 click 委托）。 */
function closeMenu(){
  const m = $('#ctxMenu');
  m.classList.remove('open', 'lpanel', 'rpanel');
  m.onclick = m.oninput = m.onchange = null;
  m.style.maxHeight = m.style.overflowY = '';
  if(typeof syncToolbarStates === 'function') syncToolbarStates();
}

/* ==========================================================================
   通用项菜单：文件夹 / 标签 / 智能文件夹 / 布局菜单共用同一套 DOM 与定位
   item：{label, icon, danger, kbd, data, iconBr, run}
   - 省略 data → 渲染 data-i="<下标>"，点击后派发 items[下标].run()
   - 给出 data → 按 Object.keys 顺序渲染 data-*（布局菜单用 data-lay）
   ========================================================================== */
function menuItemsHtml(items){
  return items.map((it, i) => {
    const d = it.data ? Object.keys(it.data).map(k => ` data-${k}="${esc(it.data[k])}"`).join('') : ` data-i="${i}"`;
    const kb = it.kbd ? `<span class="k">${keyText(it.kbd)}</span>` : '';
    const br = it.iconBr ? '\n    ' : '';
    return `<div class="mi${it.danger ? ' danger' : ''}"${d}>${ICON[it.icon] || ''}${br}<span>${esc(it.label)}</span>${kb}</div>`;
  }).join('');
}
function placeMenu(m, x, y, clampY){
  /* 同 openMenu：scale 动画期间 getBoundingClientRect 偏小，offsetWidth/Height 才是布局尺寸
     —— 普通项菜单（openItemsMenu）走的是这条路径，同样会越界（T1-BUG-01）。 */
  const mw = m.offsetWidth, mh = m.offsetHeight;
  m.style.left = Math.max(4, Math.min(x, innerWidth - mw - 8)) + 'px';
  /* clampY:false 只表示「不要为贴顶让位」，底边仍要留在视口内：
     否则工具栏最下一排弹出的菜单会整块溢出屏幕（P2-43）。 */
  const maxTop = Math.max(4, innerHeight - mh - 8);
  m.style.top = (clampY === false ? Math.min(y, maxTop) : Math.max(4, Math.min(y, maxTop))) + 'px';
}
function openItemsMenu(x, y, items, opts){
  const o = opts || {};
  const m = $('#ctxMenu');
  m.className = 'menu';                    // 同上：从布局面板切回普通菜单时要摘掉 .lpanel
  m.innerHTML = menuItemsHtml(items);
  m.dataset.ids = '';
  m.classList.add('open');
  placeMenu(m, x, y, o.clampY);
  m.onclick = e => {
    const d = e.target.closest(o.pick || '[data-i]'); if(!d) return;
    closeMenu();
    if(o.onPick) return o.onPick(d);
    /* o.pick 与 onPick 是配套的：只给 pick 不给 onPick 时 d.dataset.i 不存在，
       Number(undefined) 是 NaN、items[NaN] 是 undefined —— 跳过而不是抛 TypeError（P2-44）。 */
    const it = items[Number(d.dataset.i)];
    if(it && typeof it.run === 'function') it.run();
  };
}

/* ==========================================================================
   浮动条：按钮完全由 ACTIONS 生成，不再手写按钮列表
   ========================================================================== */
function floatbarHtml(){
  /* 与菜单、快捷键共用 canRun（选中数 + 写权限）：原来只看 state.write.enabled，
     只读库里「需要恰好选中一项」的按钮在多项选中时仍是可点的（P2-42）。 */
  const ctx = { ids: selectedIds() };
  const btns = ACTIONS.filter(a=>a.float).map(a=>{
    const dis = canRun(a, ctx) ? '' : ' disabled';
    const kb = a.kbd ? '（'+keyText(a.kbd)+'）' : '';
    return `<button class="btn${a.danger?' danger':''}" data-act="${a.id}" title="${esc(a.label)}${kb}"${dis}>${ICON[a.icon]||''}${esc(a.float)}</button>`;
  }).join('');
  return `<span class="n" id="fsCount">${state.sel.size} 项</span>${btns}
    <button class="btn icon" data-act="clear" title="清除选择（Esc）" aria-label="清除选择">${ICON.close}</button>`;
}
let _lastFbKey = '';
function EBRenderFloatbar(){
  const fb = $('#floatbar'); if(!fb) return;
  const n = state.sel.size;
  const key = (n === 0 ? 0 : (n === 1 ? 1 : 2)) + '|' + (canWrite() ? 1 : 0) + '|' + (viewOf().deleted ? 1 : 0);
  if(key === _lastFbKey && fb.childElementCount) return;
  _lastFbKey = key;
  fb.innerHTML = floatbarHtml();
}

/* ==========================================================================
   检查器按钮组：单项操作与批量操作，按钮 id / 顺序 / 图标全部由 ACTIONS 派生
   文案覆盖表只解决「按钮短文案 ≠ ACTIONS.label」，不重复按钮列表
   ========================================================================== */
const INSPECTOR_BTN_ORDER = ['preview','open','folder','copyName','copyJson','copyPath','copyDir','exportCsv'];
const MULTI_BTN_ORDER = ['tag','rate','folder','trash','restore','note','url','copyName','copyPath','undo'];
const INSPECTOR_BTN_LABEL = {
  folder:'文件夹', copyJson:'复制 JSON', copyPath:'复制路径', copyDir:'文件夹路径',
  exportCsv:'导出 CSV', restore:'恢复', trash:'回收站',
};
/* 可用性判定与浮动条 / 右键菜单同一条（canRun：选中数 + 写权限）。此前这里写死可点：
   只读库上检查器里 8 个写按钮既不置灰也没有任何反馈，点了静默（T1-BUG-02）。 */
function inspectorButton(a, ctx){
  const dis = canRun(a, ctx) ? '' : ' disabled';
  return `<button class="btn${a.danger ? ' danger' : ''}" data-act="${a.id}"${dis}>${ICON[a.icon] || ''}${INSPECTOR_BTN_LABEL[a.id] || a.label}</button>`;
}
function inspectorButtonsHtml(isDeleted){
  const ctx = { ids: selectedIds() };
  const btns = INSPECTOR_BTN_ORDER.map(id=>{
    const a = actById(id);
    return a ? '      ' + inspectorButton(a, ctx) : '';
  }).join('\n');
  const tail = actById(isDeleted ? 'restore' : 'trash');
  return `    <div class="insp-acts">\n${btns}\n      ${tail ? inspectorButton(tail, ctx) : ''}\n    </div>`;
}
function multiButtonsHtml(){
  const ctx = { ids: selectedIds() };
  return MULTI_BTN_ORDER.map(id=>{
    const a = actById(id);
    return a ? `<button class="btn" data-act="${a.id}"${canRun(a, ctx) ? '' : ' disabled'}>${ICON[a.icon]||''}${a.label.replace('…','')}</button>` : '';}).join('');
}

/* ==========================================================================
   筛选 chip 与筛选入口按钮：唯一一份 HTML
   ========================================================================== */
// 颜色筛选入口的彩色圆环图标（对齐 Eagle：只有「颜色」是彩色的，其余保持单色）
/* 圆环比工具栏主图标小一号（16）：它长在筛选 chip 里，跟着 13px 文字走；
   描边 1.8 与 16px 的比例和主规格 1.5/18 保持一致，圆环才不会显得糊。 */
const COLOR_RING = '<svg width="16" height="16" viewBox="0 0 24 24" fill="none" stroke-width="1.8" aria-hidden="true">' +
  '<defs><linearGradient id="acr" x1="0" y1="0" x2="1" y2="1">' +
  '<stop offset="0" stop-color="#FF6667"/><stop offset=".25" stop-color="#FFD60A"/>' +
  '<stop offset=".5" stop-color="#30D159"/><stop offset=".75" stop-color="#40CBE0"/>' +
  '<stop offset="1" stop-color="#C499FF"/></linearGradient></defs>' +
  '<circle cx="12" cy="12" r="8" stroke="url(#acr)"/></svg>';
function filterButtonsHtml(){
  // 第二行：筛选入口
  const btns = [
    /* n = 包含 + 排除（Eagle 的 filterBadge 同样两边都计）：按钮上那个点代表
       「这一维有筛选」，只算包含的话，纯排除状态下按钮会看着像没筛过。 */
    {k:'color', label:'颜色', icon:'color', n:state.f.colors.length + state.ex.colors.length},
    {k:'tag', label:'标签', icon:'tag', n:(state.tag ? 1 : 0) + (state.ex.tag ? 1 : 0)},
    {k:'folder', label:'文件夹', icon:'folder', n:(state.folder ? 1 : 0) + (state.ex.folder ? 1 : 0)},
    {k:'shape', label:'形状', icon:'shape', n:state.f.shapes.length + state.ex.shapes.length},
    {k:'rate', label:'评分', icon:'star', n:(state.f.star != null ? 1 : 0) + (state.ex.star != null ? 1 : 0)},
    {k:'format', label:'格式', icon:'format', n:(state.ext ? 1 : 0) + (state.ex.ext ? 1 : 0)},
    /* 时间（A1-1）：日期范围与条件树里的 btime 走同一套查询语法，独立成一维入口 ——
       在此之前时间只能通过 #sort / #group 弹层间接表达，没有「只记得上周」的收敛入口。 */
    {k:'date', label:'时间', icon:'fDate', n:(state.f.adv.dateFrom || state.f.adv.dateTo) ? 1 : 0},
    /* 已存筛选（3.6.11）：Eagle 把保存好的筛选放在筛选区，不另开工具栏按钮 ——
       这里同样挂在 #fbtns 上，点开就是锚定面板里的清单。 */
    {k:'saved', label:'已存', icon:'funnel', n:0},
    {k:'more', label:'', icon:'plus', n:0},
  ];
  return btns.map(b=>
    `<button class="fbtn${b.n ? ' active' : ''}" data-fk="${b.k}" title="${esc(b.label||'更多筛选')}" aria-label="${esc(b.label||'更多筛选')}">${b.icon === 'color' ? COLOR_RING : (ICON[b.icon]||'')}${b.label}${b.n && b.k!=='more' ? `<span class="dot"></span>` : ''}</button>`).join('');
}
function filterChipsHtml(){
  // 第三行：已生效条件
  const list = activeFilterList();
  return list.length
    ? list.map(c=>`<span class="fchip">${esc(c.text)}<button data-fclear="${esc(c.key)}" title="移除">✕</button></span>`).join('')
      + '<button class="btn" id="resetAll">重置</button>'
    : '';
}
