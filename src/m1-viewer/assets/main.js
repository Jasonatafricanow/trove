/* main.js — 启动与全局事件：启动 IIFE、setView、智能文件夹入口、写入后刷新、toast/debounce 等公共工具。 */

/* ==========================================================================
   事件
   ========================================================================== */
function setView(id, first){
  const v = VIEWS.find(x=>x.id === id); if(!v) return;
  leavePeoplePage();        /* 视图是库视图的东西：在人物页上点侧栏视图 = 回库 */
  state.view = id;
  if(v.sort){ state.sort = v.sort; $('#sort').value = sortField(v.sort); paintSortDir(); }
  $$('#views li').forEach(li=>li.classList.toggle('active', li.dataset.view === id));
  $('#viewkbd').textContent = keyText(v.kbd);
  renderFilterChips(); reload();
  if(!first) commitNav();
}
document.addEventListener('click', e => {
  const card = e.target.closest('.card');
  const inPanel = e.target.closest('#fpanel');
  const fbtn = e.target.closest('[data-fk]');
  /* 人物页的照片墙也是 .card（与主图库同一份引擎），但单击/双击语义完全不同：
     单击只选中、双击回全库定位，由 people-page.js 的 #ppDetail 处理。这里必须让开，
     否则在人物页双击一张图会顺手 openViewer —— 正是用户 m00791 抱怨的「瞬间弹大图」。 */
  const inPeople = !!e.target.closest('#ppDetail');
  // 布局菜单是点 #layoutBtn 打开的，菜单自己的 onclick 稍后才跑，这里不能把它关掉
  if(!e.target.closest('#ctxMenu') && !e.target.closest('#layoutBtn')) closeMenu();
  if(!e.target.closest('#sortPop') && !e.target.closest('#sortBtn')) $('#sortPop').classList.remove('open');
  if(!e.target.closest('#morePop') && !e.target.closest('#moreBtn')) $('#morePop').classList.remove('open');
  syncToolbarStates();
  if(inPanel) return;
  if(fbtn){
    const kind = fbtn.dataset.fk;
    if(fpanelKind === kind) return closeFilterPanel();
    return openFilterPanel(kind, fbtn);
  }
  if(!e.target.closest('#ctxMenu') && !e.target.closest('#viewer')) closeFilterPanel();
  const hb = e.target.closest('.hbtn');
  if(hb){ e.stopPropagation(); runAction(hb.dataset.act, [card?.dataset.id]); return; }
  if(card && !inPeople){
    const id = card.dataset.id;
    /* 列头 #listHead 复用了 .card row：没有 data-id 就不是卡片，不能进选择集，
       否则 selectOnly(undefined) 会造出「1 项」的幽灵选中（P1-2）。 */
    if(!id) return;
    if(e.detail >= 2){
      // 双击文件名 = 就地重命名（交给 #grid 的 dblclick），不要再叠一层查看器
      if(e.target.closest(".card .nm")) return;
      return openViewer(id), selectOnly(id);
    }
    if(e.ctrlKey || e.metaKey) return toggleSel(id);
    if(e.shiftKey) return selectRange(id);
    return selectOnly(id);
  }
  if(e.target.closest('#scroll') && !e.target.closest('.empty')) clearSel();
  if(e.target.closest('[data-close]')) closeDlg();
  const fc = e.target.closest('[data-fclear]');
  if(fc) return removeFilter(fc.dataset.fclear);
  if(e.target.closest('#resetAll')) return clearFilters();
});
$('#fpanel').addEventListener('click', e => { e.stopPropagation(); panelClick(e); });
/* 面板里的右键 = 排除这一项（左键包含、右键排除，同一维度互斥；见 filterpanel.js 的 panelContext）。
   输入框保留系统右键菜单（要能粘贴筛选词），已存筛选行没有可筛项，也不拦。 */
$('#fpanel').addEventListener('contextmenu', e => {
  if(e.target.closest('input, textarea')) return;
  if(!panelContext(e)) return;
  e.preventDefault(); e.stopPropagation();
});
$('#overlay').addEventListener('click', e => { if(e.target.id === 'overlay') closeDlg(); });
document.addEventListener('contextmenu', e => {
  const card = e.target.closest('.card');
  /* 人物页的照片墙也是 .card：右键不该改主库的选择集、也不该弹库动作菜单
     （people-page.js:68 已把 hoverBtns/draggable 关掉，人物页有自己的选取集与批量条），
     与上面单击/双击的 inPeople 让位保持同一口径（D5）。 */
  const inPeople = !!e.target.closest('#ppDetail');
  if(card && !inPeople){
    const id = card.dataset.id;
    if(!state.sel.has(id)) selectOnly(id);
    e.preventDefault();
    openMenu(e.clientX, e.clientY, {ids:selectedIds()});
  }else if(e.target.closest('#scroll')){
    e.preventDefault();
    openMenu(e.clientX, e.clientY, {ids:[]});
  }
});
$('#ctxMenu').addEventListener('click', e => {
  const ids = ($('#ctxMenu').dataset.ids || '').split(',').filter(Boolean);
  const sub = e.target.closest('[data-sub]');
  if(sub){
    const act = ACTIONS.find(a=>a.submenu && a.submenu.some(s=>s.label === sub.dataset.sub));
    const item = act?.submenu.find(s=>s.label === sub.dataset.sub);
    closeMenu();
    if(item) item.run({ids: ids.length ? ids : selectedIds()});
    return;
  }
  const mi = e.target.closest('[data-act]'); if(!mi) return;
  const a = actById(mi.dataset.act); closeMenu();
  if(a) a.run({ids: ids.length ? ids : selectedIds()});
});
document.addEventListener('keydown', e => {
  /* 自定义键位（Eagle 3.12.5 / 3.13.11）：只有「改过的」命令在这里被接管，
     没改过的一律照旧走下面的分支 —— 不碰键盘映射的用户的体验与本轮之前逐字相同。 */
  if(keysHandle(e)) return;
  if(e.key === 'Escape'){
    /* 快速搜索浮层在最上面（非模态）：先关它，别顺手把选择也清了 */
    if(qsIsOpen()) return closeQuickSearch();
    if($('#viewer').classList.contains('open')) return closeViewer();
    if($('#overlay').classList.contains('open')) return closeDlg();
    /* 人物页：先让页面自己收（批量条 / 详情里的二级面板 / 清空选择），
       它没接住才轮到「清空主网格选择」那一套。 */
    if(state.page === 'people' && typeof peoplePageEsc === 'function' && peoplePageEsc()) return;
    if(fpanelKind) return closeFilterPanel();
    const sp = $('#sortPop'), mp = $('#morePop');
    const popOpen = (sp && sp.classList.contains('open')) || (mp && mp.classList.contains('open'));
    if(popOpen){ if(sp) sp.classList.remove('open'); if(mp) mp.classList.remove('open'); syncToolbarStates(); return; }
    closeMenu(); runAction('clearSel'); return;
  }
  if($('#viewer').classList.contains('open')){
    const k = eventKeyNorm(e);
    if(k === 'ArrowRight' || k === 'ArrowDown'){ e.preventDefault(); return viewerStep(1); }
    if(k === 'ArrowLeft'  || k === 'ArrowUp'){ e.preventDefault(); return viewerStep(-1); }
    if(k === '0'){ e.preventDefault(); return vFit(); }
    if(k === '1'){ e.preventDefault(); return vActual(); }
    if(k === 'r' || k === 'R'){ e.preventDefault(); return vRotate(); }
    if(k === '+' || k === '='){ e.preventDefault(); const c = vCenter(); return vZoomAt(c[0], c[1], 1.2); }
    if(k === '-' || k === '_'){ e.preventDefault(); const c = vCenter(); return vZoomAt(c[0], c[1], 1/1.2); }
    /* F5 = 幻灯片（Eagle 3.3.15 的同一个键）。只在查看器里接管：没开查看器时 F5 仍是刷新。 */
    if(k === 'F5'){ e.preventDefault(); return toggleSlideshow(); }
    /* 空格在幻灯片态是「暂停/继续」，否则仍是适应↔1:1 切换。 */
    if(k === ' '){ e.preventDefault(); if(slideshowOn()) return slideTogglePause(); return vToggleFit(); }
    if(k === 'Delete' || k === 'Backspace'){ e.preventDefault(); return viewerTrash(); }
    return;
  }
  /* 模态打开时键盘属于对话框：document 上这份处理器管的是卡片区（方向键选中/移动焦点、
     空格与 Enter 派发 ACTIONS），对话框浮在它上面，背后不该有任何响应。
     Escape 已在上方处理，不受影响；对话框内部的按键（列表行、路径输入框）由各自的
     handler 处理 —— 此前这条缺失，实测在「切换库」列表里按 ↑/↓ 会把焦点抢到背后的卡片上。 */
  if($('#overlay').classList.contains('open')){
    /* Tab 要在这里兜住：焦点陷阱不能只靠「不处理」，浏览器会照默认顺序把焦点送出对话框 ——
       实测第 3 次 Tab 落到 body，第 5 次起跑到侧栏按钮 / 文件夹行上，此时打字还会改到背后的
       筛选框（T3-BUG-2）。规则与查看器的陷阱一致（viewer.js:321-331）。 */
    if(e.key === 'Tab'){
      const dlg = $('#dialog');
      const f = Array.from(dlg.querySelectorAll('button, [href], input, select, textarea, [tabindex]:not([tabindex="-1"])'))
        .filter(el => !el.disabled && el.getClientRects().length);
      if(!f.length){ e.preventDefault(); dlg.focus({preventScroll:true}); return; }
      const first = f[0], last = f[f.length - 1], cur = document.activeElement;
      if(e.shiftKey && (cur === first || !dlg.contains(cur))){ e.preventDefault(); last.focus({preventScroll:true}); }
      else if(!e.shiftKey && (cur === last || !dlg.contains(cur))){ e.preventDefault(); first.focus({preventScroll:true}); }
    }
    return;
  }
  const typing = /INPUT|TEXTAREA|SELECT/.test(document.activeElement.tagName);
  const ctrl = e.ctrlKey || e.metaKey;
  const k = eventKeyNorm(e);
  if(k === '/' && !typing){
    e.preventDefault();
    /* 人物页上没有库搜索框，'/' 应该落到人物搜索框上（与 Ctrl+F 同一条口径） */
    const i = state.page === 'people' ? $('#ppSearch') : $('#q');
    if(i){ i.focus(); if(state.page === 'people') i.select(); }
    return;
  }
  if((e.altKey && k === 'ArrowLeft') || (IS_MAC && e.metaKey && !e.shiftKey && !e.altKey && k === '[')){
    e.preventDefault(); return nav(-1);
  }
  if((e.altKey && k === 'ArrowRight') || (IS_MAC && e.metaKey && !e.shiftKey && !e.altKey && k === ']')){
    e.preventDefault(); return nav(1);
  }
  if(ctrl && e.altKey && k === '2'){ e.preventDefault(); return setInspector(!state.inspector); }
  if(ctrl && e.altKey && k === '1'){ e.preventDefault(); return setSidebar(!state.sidebar); }
  /* Ctrl+Alt+4…8 切换列表列（Eagle 3.3.14 的同一组快捷键）：4…8 = 评分 / 分辨率 / 体积 / 时长 / 类型，
     名称列不给快捷键。与 Ctrl+Alt+1/2 同族，先于 typing 判定（和上面两条一样不吃输入框）。 */
  if(ctrl && e.altKey && ['4','5','6','7','8'].includes(k)){
    e.preventDefault();
    return toggleListCol(['star','dims','size','dur','ext'][Number(k) - 4]);
  }
  /* Ctrl+J：快速搜索浮层；Ctrl+F：聚焦搜索框（在其它输入框内同样跳转聚焦）。 */
  if(ctrl && k.toLowerCase() === 'j'){ e.preventDefault(); return openQuickSearch(); }
  if(ctrl && !e.altKey && !e.shiftKey && k.toLowerCase() === 'f'){
    e.preventDefault();
    const i = state.page === 'people' ? $('#ppSearch') : $('#q');
    if(i){ i.focus(); i.select && i.select(); }
    return;
  }
  /* macOS Electron 主菜单刻意不注册 selectAll / undo / redo 以免抢走网格快捷键；
     这里在输入框聚焦时为 ⌘A / ⌘Z / ⌘⇧Z 补齐原生编辑语义。 */
  if(typing && IS_MAC && window.eagleShell && e.metaKey && !e.altKey){
    const kl = k.toLowerCase();
    const el = document.activeElement;
    if(kl === 'a' && !e.shiftKey && el && typeof el.select === 'function'){
      e.preventDefault(); el.select(); return;
    }
    if(kl === 'z'){
      e.preventDefault();
      try{ document.execCommand(e.shiftKey ? 'redo' : 'undo'); }catch(_){}
      return;
    }
  }
  /* 布局与缩放（Alt+1..4 / Ctrl+= · Ctrl+- · Ctrl+0）在人物页也是共享的 */
  if(!typing && e.altKey && ['1','2','3','4'].includes(k)){
    const m = {'1':'grid','2':'justified','3':'masonry','4':'list'};
    e.preventDefault(); return setLayout(m[k]);
  }
  if(!typing && ctrl && (k === '=' || k === '+')){ e.preventDefault(); return setZoom(state.zoom + zoomStep()); }
  if(!typing && ctrl && k === '-'){ e.preventDefault(); return setZoom(state.zoom - zoomStep()); }
  if(!typing && ctrl && k === '0'){ e.preventDefault(); return setZoom(ZOOM_DEFAULT); }
  if(state.page === 'people'){
    if(ctrl && !e.shiftKey && k.toLowerCase() === 'z'){
      const undo = ACTIONS.find(a => a.kbd === 'Ctrl+Z' && a.run);
      if(undo){ e.preventDefault(); undo.run({ids:selectedIds()}); return; }
    }
    if(typeof peoplePageKeys === 'function') peoplePageKeys(e);
    return;
  }
  if(typing) return;
  if(e.shiftKey && !ctrl && !e.altKey && k.toLowerCase() === 't' && ontopSupported()){
    e.preventDefault(); return toggleOnTop();
  }
  const ids = selectedIds();
  // —— 快捷键统一由 ACTIONS 注册表派发（契约：菜单 / 浮动条 / 快捷键唯一来源）——
  const ebKbd = (kbd, ev) => {
    const c = ev.ctrlKey || ev.metaKey;
    const ek = eventKeyNorm(ev);
    switch(kbd){
      case 'Space':  return ek === ' ' && !c && !ev.altKey && !ev.shiftKey;
      case 'Enter':  return ek === 'Enter' && !c && !ev.altKey && !ev.shiftKey;
      case 'Delete': return ek === 'Delete' || (ek === 'Backspace' && !ev.altKey && !ev.shiftKey);
      case 'T':      return !c && !ev.altKey && !ev.shiftKey && ek.toLowerCase() === 't';
      case 'Ctrl+A': return c && !ev.shiftKey && ek.toLowerCase() === 'a';
      case 'Ctrl+Z': return c && !ev.shiftKey && ek.toLowerCase() === 'z';
      case 'Esc':    return ek === 'Escape';
      default:       return false;
    }
  };
  const ebHit = ACTIONS.find(a=>a.kbd && a.run && ebKbd(a.kbd, e));
  if(ebHit){
    if(!canRun(ebHit, {ids})){
      if(ebHit.write && !canWrite()) toast('只读模式：库不可写，修改未保存', 'err');
      return;
    }
    e.preventDefault(); ebHit.run({ids}); return;
  }
  // 按键 → 视图 id（与 VIEWS 数组顺序解耦，重排顺序不会错位）
  const vid = {'1':'all','2':'unfiled','3':'untagged','4':'recent','5':'random','7':'trash','8':'missing'}[k];
  if(ctrl && vid !== undefined){ e.preventDefault(); return setView(vid); }
  if(ctrl && k === '6'){ e.preventDefault(); const tm = $('#tagManage'); if(tm) tm.click(); return; }
  if(ctrl && e.shiftKey && (k === 'P' || k === 'p')){ e.preventDefault(); return enterPeoplePage(); }
  if(/^[0-5]$/.test(k) && !e.altKey && ids.length){
    if(!canWrite()){ toast('只读模式：库不可写，修改未保存', 'err'); return; }
    write({ids, star:Number(e.key)}, `评分 ${e.key}`); return;
  }
  /* Alt+方向键留给系统 / 布局快捷键（Alt+←/→ 已在上面处理），不参与卡片导航（P2-35）。 */
  if(!e.altKey && ['ArrowRight','ArrowLeft','ArrowUp','ArrowDown','Home','End','PageUp','PageDown'].includes(e.key)){
    e.preventDefault();
    const cur = state.focus ? state.order.indexOf(state.focus) : -1;
    const perRow = state.layout === 'list' ? 1 : (state.cols || 1);
    let n = cur;
    if(e.key === 'ArrowRight') n = cur + 1;
    if(e.key === 'ArrowLeft') n = cur - 1;
    if(e.key === 'ArrowDown') n = cur + perRow;
    if(e.key === 'ArrowUp') n = cur - perRow;
    if(e.key === 'Home') n = 0;
    if(e.key === 'End') n = state.order.length - 1;
    if(e.key === 'PageDown') n = cur + perRow*4;
    if(e.key === 'PageUp') n = cur - perRow*4;
    n = clamp(n, 0, state.order.length - 1);
    const id = state.order[n]; if(!id) return;
    e.shiftKey ? selectRange(id) : selectOnly(id);
    const cel = state.cards.get(id);
    /* 卡片进了 Tab 序列（roving tabindex）之后，方向键除了选中还要真的把 DOM 焦点挪过去，
       否则焦点仍停在上一个可聚焦元素上，Tab 出去再回来就回不到这张卡。
       preventScroll 避免焦点移动自己滚一次、和下面那句 scrollIntoView 抢。 */
    if(cel) cel.focus({preventScroll:true});
    cel?.scrollIntoView({block:'nearest'});
  }
});
$('#q').oninput = debounce(e => { state.q = e.target.value.trim(); renderFilterChips(); reload(); commitNav(); }, 240);
/* 下拉换字段，方向沿用当前值；方向按钮单独切 */
/* 两个弹层互斥：onclick 里的 stopPropagation 让 document 委托里的「点别处就关」不会执行，
   不在这里互相关掉的话，先开一个再开另一个会让两层同时展开、后者被前者盖住点不到。 */
$('#sortBtn').onclick = e => { e.stopPropagation(); $('#morePop').classList.remove('open'); $('#sortPop').classList.toggle('open'); syncToolbarStates(); };
$('#moreBtn').onclick = e => { e.stopPropagation(); $('#sortPop').classList.remove('open'); $('#morePop').classList.toggle('open'); syncToolbarStates(); };
/* 收起 #morePop 会让里面正在聚焦的 #settingsBtn 变隐藏，浏览器随即把焦点丢给 body；
   openDlg 记录 opener 时明确排除 body，于是关闭设置后焦点无处可还（P3-1）。
   先把焦点交还给弹层自己的触发按钮，openDlg 就能正常记录它。 */
$('#settingsBtn').onclick = e => { e.stopPropagation(); $('#morePop').classList.remove('open'); syncToolbarStates(); $('#moreBtn').focus({preventScroll:true}); dlgSettings(); };
/* 人物（人脸识别）是一等入口，不再只挂在右键菜单的「人物管理…」上 —— 之前打开库
   根本看不到人脸功能存在。按钮上带人数徽标，扫描完一眼能看出结果。 */
$('#peopleBtn').onclick = e => { e.stopPropagation(); $('#morePop').classList.remove('open'); $('#sortPop').classList.remove('open'); syncToolbarStates(); paintPeopleBtn(); enterPeoplePage(); };
async function paintPeopleBtn(){
  const el = $('#peopleName');
  try{
    const d = ((await api('/api/face/status')) || {}).data || {};
    const n = d.available ? ((((d.index || {}).counts) || {}).people || 0) : 0;
    if(el) el.textContent = n > 0 ? ('人物 ' + n) : '人物';
    const b = $('#peopleBtn');
    if(b) b.title = n > 0
      ? ('人物管理：已识别 ' + n + ' 个人（扫描 / 命名 / 合并 / 拆分 / 按人筛选）')
      : '人物管理：人脸识别（扫描 / 命名 / 合并 / 拆分）';
  }catch(err){ if(el) el.textContent = '人物'; }
}
paintPeopleBtn();
$('#sort').onchange = e => { state.sort = e.target.value + '_' + sortDirOf(state.sort); paintSortDir(); reload(); commitNav(); };
$('#sortDir').onclick = toggleSortDir;
/* 分组只改排列，不改命中集合，所以直接重排即可 */
$('#group').onchange = e => { state.group = e.target.value || null; syncToolbarStates(); reload(); commitNav(); };
$('#views').onclick = e => { const li = e.target.closest('li'); if(li) setView(li.dataset.view); };
$('#folders').onclick = e => {
  const fa = e.target.closest('[data-farr]');
  if(fa){ const id = fa.dataset.farr; if(FOLDED_FOLDERS.has(id)) FOLDED_FOLDERS.delete(id); else FOLDED_FOLDERS.add(id); renderFolders(); savePrefs(); return; }
  const li = e.target.closest('li'); if(!li || !li.dataset.folder) return;
  leavePeoplePage();
  $$('#folders li').forEach(x=>x.classList.remove('active'));
  state.folder = state.folder === li.dataset.folder ? null : li.dataset.folder;
  if(state.folder) li.classList.add('active');
  renderFilterChips(); reload(); commitNav(); };
$('#folderFilter').oninput = e => { FOLDER_FILTER = e.target.value || ''; renderFolders(); };
$('#tagsSect').onclick = toggleTagsFold;
$('#tags').onclick = e => { const li = e.target.closest('li'); if(!li) return;
  if(li.dataset.taggroup){ leavePeoplePage(); tagGroupView(li.dataset.taggroup); return; }   // 分组行：按这个组筛选
  const name = li.dataset.tag; if(!name) return;
  leavePeoplePage();
  /* 标签筛选与分组筛选互斥（Eagle 的 filterMode 也是一次只认一种）：点标签时清掉纯分组条件树。
     手搭的条件树（condTagUnion 认不出来）不动，免得把用户自己编的条件顺手删了。 */
  const hadGroup = !!condTagUnion(state.conditions);
  if(hadGroup) state.conditions = null;
  state.tag = state.tag === name ? null : name;
  if(hadGroup){ renderTags(); renderCondBar(); }   // 重建过 DOM：按名字标高亮，并清掉条件栏里那条分组 chip
  $$('#tags li').forEach(x => x.classList.toggle('active', !!state.tag && x.dataset.tag === state.tag));
  renderFilterChips(); reload(); commitNav(); };
$('#smartfolders').onclick = e => { const li = e.target.closest('li'); if(!li || !li.dataset.sf) return;
  leavePeoplePage();
  $$('#smartfolders li').forEach(x=>x.classList.remove('active'));
  state.sf = state.sf === li.dataset.sf ? null : li.dataset.sf;
  if(state.sf) li.classList.add('active');
  renderFilterChips(); reload(); commitNav(); };

/* ==========================================================================
   键盘可达性：侧栏列表的 roving tabindex（ARIA listbox 模式）
   39 个 li 全部 tabindex=0 会让用户按 39 次 Tab 才穿过侧栏，比不可达更糟。
   所以每段只留「当前项」在 Tab 序列里，段内移动靠方向键（roving tabindex）。
   容器的 role / aria-label 只设一次（容器本身不被 innerHTML 重写）；li 的属性在每次
   内容重建后由 MutationObserver 重新同步 —— loadLibrary / renderFolders / renderTags /
   renderSmartFolders 都是整体重写 innerHTML，逐个改模板既散又容易漏。
   ========================================================================== */
const EBLISTS = [
  {sel:'#views',        label:'视图'},
  {sel:'#smartfolders', label:'智能文件夹'},
  {sel:'#folders',      label:'文件夹', tree:1},
  {sel:'#tags',         label:'标签'},
  {sel:'#tools',        label:'工具'},
];
/* 空态占位 li（「（无）」/「无匹配」）不是选项，用 data-* 把它们排除掉 */
const EB_OPT_SEL = 'li[data-view],li[data-folder],li[data-tag],li[data-sf],li[data-tool]';
const ebOpts = ul => Array.from(ul.querySelectorAll(EB_OPT_SEL));
const ebKeyOf = li => li.dataset.view || li.dataset.folder || li.dataset.tag || li.dataset.sf || li.dataset.tool || '';
/* setAttribute 即使写同一个值也会产生一条 mutation 记录，会让下面的 observer 自激，
   所以只在真的变了才写。 */
function ebSetAttr(el, k, v){ if(el.getAttribute(k) !== v) el.setAttribute(k, v); }
/* 段内当前项：记住上一次的位置，内容重建后回到同一项，而不是每次跳回第一项 */
const ebRoving = new Map();
function ebSyncList(ul){
  const opts = ebOpts(ul);
  const want = ebRoving.get(ul.id);
  /* 优先跟随各段的选中项（.active）：鼠标点某项之后 roving 应该落在刚点的那一项上，
     下次 Tab 进来才回到用户最后交互的位置；没有选中项时退回上次的位置 / 当前 tabindex=0 / 第一项。 */
  const cur = opts.find(li => li.classList.contains('active'))
    || (want && opts.find(li => ebKeyOf(li) === want))
    || opts.find(li => li.tabIndex === 0) || opts[0] || null;
  for(const li of opts){
    ebSetAttr(li, 'role', 'option');
    /* 选中态以各段自己的 .active 类为准（views 由 setView 切，folders / tags / smartfolders 由各自 onclick 切）。
       方向键只移动焦点，不改选中 —— 否则 aria-selected 会与视觉高亮、实际筛选状态脱节，
       屏幕阅读器会读出错误的选中项。 */
    ebSetAttr(li, 'aria-selected', li.classList.contains('active') ? 'true' : 'false');
    ebSetAttr(li, 'tabindex', li === cur ? '0' : '-1');
  }
  if(cur) ebRoving.set(ul.id, ebKeyOf(cur));
}
function ebFocusOpt(ul, li){
  if(!li) return;
  ebRoving.set(ul.id, ebKeyOf(li));
  for(const x of ebOpts(ul)) ebSetAttr(x, 'tabindex', x === li ? '0' : '-1');
  li.focus();
}
/* 文件夹树的左右键：折叠 / 展开 + 父子上行，与 Eagle 的树形行为一致。
   折叠动作直接点 .farr，复用 #folders 上那份 click 委托（不复制逻辑）；它内部会 renderFolders()
   整体重写 innerHTML，所以返回的是「按 key 找回来」而不是节点引用。 */
function ebFolderStep(opts, cur, dir){
  const li = opts[cur]; if(!li) return null;
  const depthMap = new Map();
  for(const f of (state.folders || [])) depthMap.set(String(f.id), f.depth);
  const depthOf = el => { const d = depthMap.get(el.dataset.folder); return d === undefined ? -1 : d; };
  const farr = li.querySelector('[data-farr]');
  const folded = !!(farr && farr.classList.contains('folded'));
  if(dir > 0){
    if(farr && folded){ farr.click(); return ebKeyOf(li); }        /* 展开，焦点留在原项 */
    const nx = opts[cur + 1];
    return (nx && depthOf(nx) > depthOf(li)) ? ebKeyOf(nx) : null;  /* 进第一个子项 */
  }
  if(farr && !folded){ farr.click(); return ebKeyOf(li); }          /* 折叠 */
  const curD = depthOf(li);
  for(let i = cur - 1; i >= 0; i--) if(depthOf(opts[i]) < curD) return ebKeyOf(opts[i]);  /* 回父项 */
  return null;
}
function ebListKey(e, ul, cfg){
  const opts = ebOpts(ul);
  if(!opts.length) return;
  const li = e.target.closest('li');
  const cur = opts.indexOf(li);
  const k = e.key;
  if(k === 'Enter' || k === ' '){
    /* 复用各段自己的 click 委托：合成一次点击，而不是在这里再写一份动作表。
       （#tools 的动作表在 dialogs.js 里，同样靠冒泡吃到这次点击。） */
    if(cur >= 0){ e.preventDefault(); e.stopPropagation(); opts[cur].click(); }
    return;
  }
  const byIndex = i => (i >= 0 && i < opts.length) ? ebKeyOf(opts[i]) : null;
  let key = null;
  if(k === 'ArrowDown')    key = byIndex(cur < 0 ? 0 : Math.min(cur + 1, opts.length - 1));
  else if(k === 'ArrowUp') key = byIndex(cur < 0 ? opts.length - 1 : Math.max(cur - 1, 0));
  else if(k === 'Home')    key = byIndex(0);
  else if(k === 'End')     key = byIndex(opts.length - 1);
  else if(cfg.tree && (k === 'ArrowRight' || k === 'ArrowLeft'))
                           key = ebFolderStep(opts, cur, k === 'ArrowRight' ? 1 : -1);
  else return;
  /* 方向键 / Home / End 必须挡住冒泡：document 上还有一份「卡片区方向键」的处理器
     （main.js 的 keydown），不挡的话在侧栏里按一下方向键会连带把网格里的卡片选中。 */
  e.preventDefault();
  e.stopPropagation();
  if(!key) return;
  ebSyncList(ul);                                     /* 折叠/展开刚重写过 innerHTML，先重新同步 */
  const to = ebOpts(ul).find(x => ebKeyOf(x) === key);
  if(to) ebFocusOpt(ul, to);
}
for(const cfg of EBLISTS){
  const ul = $(cfg.sel); if(!ul) continue;
  ul.setAttribute('role', 'listbox');
  ul.setAttribute('aria-label', cfg.label);
  ul.addEventListener('keydown', e => ebListKey(e, ul, cfg));
  /* 微任务合并同一帧内的多次 class/childList 变动，避免重复整表同步 */
  let syncQueued = false;
  const scheduleSync = () => {
    if(syncQueued) return;
    syncQueued = true;
    queueMicrotask(() => { syncQueued = false; ebSyncList(ul); });
  };
  new MutationObserver(scheduleSync)
    .observe(ul, {childList:true, subtree:true, attributes:true, attributeFilter:['class']});
  ebSyncList(ul);
}

/* 卡片网格：容器是 listbox（多选），卡片是 option，同样只有「当前卡」在 Tab 序列里。
   卡片由虚拟滚动动态建删，所以 role / aria-selected / tabindex 写在 grid.js 的
   cardEl() 与 refreshCard() 里，窗口重建后由 syncCardRoving() 兜底。 */
$('#grid').setAttribute('role', 'listbox');
$('#grid').setAttribute('aria-multiselectable', 'true');
$('#grid').setAttribute('aria-label', '图片列表');
/* 兜底：焦点真的落到某张卡上时，把 state.focus 对齐过去。正常情况下两者已经一致
   （roving 保证 tabindex=0 的那张就是 state.focus），只有当前卡滚出窗口、roving 临时
   交给了别的卡时才会走到这里，避免「焦点在一张卡上、方向键却从另一张卡起步」。 */
$('#grid').addEventListener('focusin', e => {
  const c = e.target.closest('.card'); if(!c || !c.dataset.id) return;
  if(typeof ensureCardHover === 'function' && LIBW.opts.hoverBtns) ensureCardHover(LIBW, c);
  if(state.focus === c.dataset.id) return;
  const prev = state.focus;
  state.focus = c.dataset.id;
  if(prev) refreshCard(prev);
  refreshCard(state.focus);
  /* 焦点换到别的卡时，已展开的检查器跟着刷新到新焦点；收起状态保持收起 ——
     主动展开是 P1-1 的语义，不在这里做（P2-32）。 */
  if(state.inspector && !state.sel.size) showInspector(state.focus);
});
/* Ctrl/Cmd+Space = 切换选中。actions.js 的 ACTIONS 把不带修饰键的 Space 定义成 preview
   （kbd:'Space'），所以多选切换只能挂在带修饰键的组合上 —— 这也是 ARIA listbox 多选的标准键。 */
$('#grid').addEventListener('keydown', e => {
  if(e.key !== ' ' || !(e.ctrlKey || e.metaKey)) return;
  const c = e.target.closest('.card'); if(!c || !c.dataset.id) return;
  e.preventDefault(); e.stopPropagation();
  toggleSel(c.dataset.id);
});

/* ===== 智能文件夹：把当前筛选存下来，条件交给服务端翻译成查询 token ===== */
/* 当前筛选 → Eagle 智能文件夹条件格式 {property, method, value:[...]} */
function curConditions(){
  const rules = [];
  const f = state.f || {}, adv = f.adv || {};
  if(state.q) rules.push({ property: 'name', method: 'contain', value: state.q });
  if(state.folder) rules.push({ property: 'folder', method: 'equal', value: state.folder });
  if(state.tag) rules.push({ property: 'tags', method: 'equal', value: state.tag });
  if(state.ext) rules.push({ property: 'ext', method: 'equal', value: state.ext });
  if(adv.wMin) rules.push({ property: 'width', method: '>=', value: [Number(adv.wMin)] });
  if(adv.hMin) rules.push({ property: 'height', method: '>=', value: [Number(adv.hMin)] });
  if(adv.pxMin) rules.push({ property: 'px', method: '>=', value: [Number(adv.pxMin) * 1000000] });
  /* 时间维度（A1-1）：智能文件夹存的是条件树格式，值必须是 epoch 毫秒。
     两端都有 → between（服务端 _match_date 的 between/before 会把右端再 +1 天，
     所以「到」传当天 0 点即可覆盖整天）；只有一端 → after / before。 */
  const dayMs = s => new Date(s + 'T00:00:00').getTime();
  if(adv.dateFrom && adv.dateTo) rules.push({ property: 'btime', method: 'between', value: [dayMs(adv.dateFrom), dayMs(adv.dateTo)] });
  else if(adv.dateFrom) rules.push({ property: 'btime', method: 'after', value: [dayMs(adv.dateFrom)] });
  else if(adv.dateTo) rules.push({ property: 'btime', method: 'before', value: [dayMs(adv.dateTo)] });
  if(f.star === 0) rules.push({ property: 'star', method: '<', value: [1] });
  else if(f.star > 0) rules.push({ property: 'star', method: '>=', value: [f.star] });
  return rules;
}
function sfMenu(sfid, x, y){
  const cur = (state.smartFolders || []).find(s => s.id === sfid) || {};
  showCtx(x, y, [
    { label: '重命名…', icon: 'tag', run: () =>
        askText('重命名智能文件夹', cur.name || '', n =>
          postOp('/api/smartfolder/update', { id: sfid, patch: { name: n } }, '已重命名')) },
    { label: '删除智能文件夹', icon: 'trash', danger: true, run: () => {
        if(!confirm('删除这个智能文件夹？（只删筛选条件，不影响任何素材）')) return;
        if(state.sf === sfid){ state.sf = null; $$('#smartfolders li').forEach(x=>x.classList.remove('active')); }
        postOp('/api/smartfolder/delete', { id: sfid }, '已删除');
      } },
  ]);
}
$('#smartfolders').oncontextmenu = e => {
  const li = e.target.closest('li'); if(!li || !li.dataset.sf) return;
  e.preventDefault(); sfMenu(li.dataset.sf, e.clientX, e.clientY);
};
$('#sfNew').onclick = () => {
  const rules = curConditions();
  if(!rules.length){ toast('当前没有可保存的筛选条件', 'err'); return; }
  askText('新建智能文件夹', '', n => postOp('/api/smartfolder/create',
    { name: n, conditions: [{ rules, match: 'AND', boolean: 'TRUE' }] }, '智能文件夹已创建'));
};

/* ===== 文件夹 / 标签管理 + 工具区（右键菜单、导入、查重、清空回收站） ===== */
/* 通用项菜单的渲染与定位在 assets/menu.js（openItemsMenu）；此处保留对外入口名 */
function showCtx(x, y, items){ openItemsMenu(x, y, items); }

async function postOp(path, body, label, after){
  /* 收敛点：智能文件夹增删改 / 标签合并·重命名·删除 / 文件夹新建·重命名·删除·排序·移动 /
     清空回收站 都从这里发写请求，只读库上在这一处挡掉即可（不静默，提示与下面的
     read_only 失败分支同风格）。 */
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  try{
    await api(path, body);
    toast(label || '已完成');
    /* after：写成功之后、重新加载之前，修正内存里已经过期的筛选状态。返回 true 表示改了筛选，
       需要重渲染标题 / chip（标签改名或删除后 state.tag 还指着旧名，重载会按旧名查、结果 0 项、
       标题与 chip 也停在旧名 —— T4-B1）。 */
    if(typeof after === 'function'){
      const touched = after();
      if(touched && typeof renderFilterChips === 'function') renderFilterChips();
    }
    await refreshLibraryMeta();
    await reload();
  }catch(e){
    if(e.code === 'write_refused') toast('被守卫拒绝：' + e.message, 'err');
    else if(e.code === 'read_only') toast('只读模式：' + e.message, 'err');
    else toast('操作失败：' + e.message, 'err');
  }
}

/* 缩放滑杆：拖动中走 live=true（rAF 合批重排 + 缩略图预载/落盘防抖），松手 flush 并记导航历史。 */
$('#zoom').oninput = e => setZoom(Number(e.target.value), true, true);
$('#zoom').onchange = () => { if(typeof flushLiveZoom === 'function') flushLiveZoom(); commitNav(); };
/* ==========================================================================
   布局面板：布局 / 密度预设 / 间距滑杆 / 图名与信息项开关
   挂在 #layoutBtn 上、复用 #ctxMenu 这个浮层容器（Eagle 也是把显示开关与布局、缩放放在
   同一个面板里，不另开工具栏按钮）。面板自己写 innerHTML 与 onclick —— 菜单那套
   menuItemsHtml 的「一行一个 .mi」装不下滑杆与 chip 矩阵。
   设置弹窗不放这组控件：它们是全局配置本身，不是「默认值」，两处维护必然漂移。
   ========================================================================== */
/* ==========================================================================
   窗口置顶（Eagle 3.3.17，Shift+T）
   浏览器里没有窗口控制：window.eagleShell.setAlwaysOnTop 由 Electron 的 preload 暴露
   （preload.js → 主进程的 ipcMain trove:alwaysOnTop），拿不到就整条禁用并写明原因。
   置顶是**会话状态**，不进 localStorage —— 重开窗口仍置顶属于意外行为。
   ========================================================================== */
let ONTOP = false;
function ontopSupported(){ return !!(window.eagleShell && typeof window.eagleShell.setAlwaysOnTop === 'function'); }
async function toggleOnTop(){
  if(!ontopSupported()) return;
  const next = !ONTOP;
  try{
    const r = await window.eagleShell.setAlwaysOnTop(next);
    ONTOP = (r === undefined || r === null) ? next : !!r;   // 主进程没回值时以请求为准
  }catch(e){ toast('窗口置顶失败：' + (e && e.message ? e.message : e), 'err'); return; }
  toast(ONTOP ? '窗口已置顶' : '已取消窗口置顶');
}
function layoutPanelHtml(){
  const c = state.cardInfo, g = state.gaps;
  const seg = (attr, val, cur, label) =>
    `<button class="btn sbtn${String(cur) === String(val) ? ' on' : ''}" data-${attr}="${val}">${label}</button>`;
  const lay = LAYOUTS.map(l =>
    `<button class="btn sbtn lay${state.layout === l.id ? ' on' : ''}" data-lay="${l.id}" title="${l.label} · ${keyText(l.kbd)}" aria-label="${l.label}">${ICON[LAYOUT_ICON[l.id]] || ''}</button>`).join('');
  const pres = CARD_PRESETS.map(p =>
    `<button class="btn sbtn" data-preset="${p.id}">${p.label}</button>`).join('');
  const gaps = GAPS.map(d =>
    `<div class="lrow" data-gaprow="${d.id}"><span class="lname">${d.label}</span>
      <input type="range" min="${d.min}" max="${d.max}" step="${d.step}" value="${g[d.id]}" data-gap="${d.id}" aria-label="${d.label}">
      <span class="lval" data-gapval="${d.id}">${g[d.id]}</span></div>`).join('');
  const items = INFO_ITEMS.map(d => {
    const on = c.items.indexOf(d.key) >= 0;
    return `<button class="btn sbtn it${on ? ' on' : ''}" data-info="${d.key}" aria-pressed="${on ? 'true' : 'false'}">${ICON[d.icon] || ''}${d.label}</button>`;
  }).join('');
  const lines = [1, 2, 3].map(n => seg('lines', n, c.nameLines, String(n))).join('');
  /* 列表列（Eagle 3.3.14）：与信息项同一套 chip 外观。列表列只影响列表布局，
     但面板不按布局隐藏 —— 在网格布局里也让人看得见、能预先配好，标题上注明作用范围。 */
  const cols = LIST_COLS.map(d => {
    const on = state.listCols.indexOf(d.key) >= 0;
    return `<button class="btn sbtn it${on ? ' on' : ''}" data-listcol="${d.key}" aria-pressed="${on ? 'true' : 'false'}">${d.label}</button>`;
  }).join('');
  return `<div class="lrow"><span class="lname">布局</span><div class="lbtns">${lay}</div></div>
    <div class="lrow"><span class="lname">密度</span><div class="lbtns">${pres}</div></div>
    <div class="lsep"></div>
    ${gaps}
    <div class="lsep"></div>
    <div class="lrow"><span class="lname">图名</span><div class="lbtns">${seg('nm', 'on', c.name ? 'on' : 'off', '显示')}${seg('nm', 'off', c.name ? 'on' : 'off', '隐藏')}${lines}</div></div>
    <div class="lrow"><span class="lname">角标</span><div class="lbtns">${seg('badge', 'on', c.badges ? 'on' : 'off', '显示')}${seg('badge', 'off', c.badges ? 'on' : 'off', '隐藏')}</div></div>
    <div class="lrow ltop"><span class="lname">信息</span><div class="lbtns">${items}</div></div>
    <div class="lrow ltop" title="${esc(macText('列表布局（Alt+4）里显示哪几列'))}"><span class="lname">列表列</span><div class="lbtns">${cols}</div></div>
    <div class="lrow"><span class="lname">悬停预览</span><div class="lbtns">${seg('hvprev', 'on', state.hoverPrev ? 'on' : 'off', '显示')}${seg('hvprev', 'off', state.hoverPrev ? 'on' : 'off', '隐藏')}</div></div>
    <div class="lsep"></div>
    <div class="lrow"><span class="lname">灰度模式</span><div class="lbtns">${seg('gray', 'on', state.gray ? 'on' : 'off', '开启')}${seg('gray', 'off', state.gray ? 'on' : 'off', '关闭')}</div></div>
    <div class="lrow"><span class="lname">窗口置顶</span><div class="lbtns">${seg('ontop', 'on', ONTOP ? 'on' : 'off', '开启')}${seg('ontop', 'off', ONTOP ? 'on' : 'off', '关闭')}</div></div>`;
}
function syncRangePct(inp){
  if(!inp) return;
  const min = Number(inp.min) || 0, max = Number(inp.max) || 100, val = Number(inp.value) || 0;
  const pct = Math.max(0, Math.min(100, ((val - min) / Math.max(1e-6, max - min)) * 100));
  inp.style.setProperty('--range-pct', pct.toFixed(1) + '%');
}
function syncToolbarStates(){
  const setOn = (sel, on) => {
    const el = $(sel); if(!el) return;
    el.classList.toggle('on', !!on);
    el.setAttribute('aria-pressed', on ? 'true' : 'false');
  };
  setOn('#filterToggle', !!state.filterBar);
  setOn('#toggleInsp', !!state.inspector);
  setOn('#condBtn', !!(state.conditions && state.conditions.length));
  const sp = $('#sortPop'), mp = $('#morePop'), cm = $('#ctxMenu');
  setOn('#sortBtn', !!state.group || (sp && sp.classList.contains('open')));
  setOn('#moreBtn', !!(mp && mp.classList.contains('open')));
  setOn('#layoutBtn', !!(cm && cm.classList.contains('open') && cm.classList.contains('lpanel') && !cm.classList.contains('rpanel')));
}
function wireLayoutPanel(){
  const m = $('#ctxMenu');
  /* 面板上的每一处改动都回写一遍控件状态：布局/预设/间距/信息项互相影响
     （例如预设会把间距与信息项一起改掉），只更新被点的那一个必然对不上。 */
  const sync = () => {
    m.querySelectorAll('[data-lay]').forEach(b => b.classList.toggle('on', b.dataset.lay === state.layout));
    m.querySelectorAll('[data-preset]').forEach(b => {
      const p = CARD_PRESETS.find(x => x.id === b.dataset.preset);
      b.classList.toggle('on', !!p && presetActive(p));
    });
    m.querySelectorAll('[data-gap]').forEach(i => {
      const v = state.gaps[i.dataset.gap];
      i.value = v;
      syncRangePct(i);
      const t = m.querySelector(`[data-gapval="${i.dataset.gap}"]`); if(t) t.textContent = v;
    });
    m.querySelectorAll('[data-info]').forEach(b => {
      const on = state.cardInfo.items.indexOf(b.dataset.info) >= 0;
      b.classList.toggle('on', on);
      b.setAttribute('aria-pressed', on ? 'true' : 'false');
    });
    m.querySelectorAll('[data-hvprev]').forEach(b => b.classList.toggle('on', b.dataset.hvprev === (state.hoverPrev ? 'on' : 'off')));
    m.querySelectorAll('[data-gray]').forEach(b => b.classList.toggle('on', b.dataset.gray === (state.gray ? 'on' : 'off')));
    /* 窗口置顶：宿主没有窗口控制时按钮禁用并写明原因（禁用按钮的 title 有些环境不弹，
       所以行上那条 title 也一起给）。 */
    const ok = ontopSupported();
    m.querySelectorAll('[data-ontop]').forEach(b => {
      b.disabled = !ok;
      b.classList.toggle('on', b.dataset.ontop === (ONTOP ? 'on' : 'off'));
      if(ok) b.removeAttribute('title'); else b.title = '仅桌面版可用（浏览器里没有窗口控制）';
    });
    m.querySelectorAll('[data-listcol]').forEach(b => {
      const on = state.listCols.indexOf(b.dataset.listcol) >= 0;
      b.classList.toggle('on', on);
      b.setAttribute('aria-pressed', on ? 'true' : 'false');
    });
    m.querySelectorAll('[data-nm]').forEach(b => b.classList.toggle('on', b.dataset.nm === (state.cardInfo.name ? 'on' : 'off')));
    m.querySelectorAll('[data-lines]').forEach(b => b.classList.toggle('on', Number(b.dataset.lines) === state.cardInfo.nameLines));
    m.querySelectorAll('[data-badge]').forEach(b => b.classList.toggle('on', b.dataset.badge === (state.cardInfo.badges ? 'on' : 'off')));
    /* 间距行按布局族切换：列表族只留「行间距」(listY)，网格族只留「列间距 / 行间距」(gapX/gapY)。
       两族同显会出现两个同名「行间距」滑杆，而且总有一个是拖不动的死控件。 */
    const isList = state.layout === 'list';
    m.querySelectorAll('[data-gaprow]').forEach(row => {
      row.hidden = isList ? row.dataset.gaprow !== 'listY' : row.dataset.gaprow === 'listY';
    });
  };
  /* 拖动中：只改内存里的间距 + 就地重排（setGap 的 live=true 不落盘），rAF 节流交给浏览器
     对 range 的 input 事件频率（拖动时约每帧一次），不做额外包装。 */
  m.oninput = e => {
    const i = e.target.closest('[data-gap]'); if(!i) return;
    const t = m.querySelector(`[data-gapval="${i.dataset.gap}"]`); if(t) t.textContent = i.value;
    setGap(i.dataset.gap, Number(i.value), true);
    sync();
  };
  /* 松手才落盘：拖动期间每秒几十次 localStorage 写没有意义。range 的 change 事件在
     拖动结束时触发，键盘操作（方向键）也会触发它 —— 两种输入都能存下来。 */
  m.onchange = e => { if(e.target.closest('[data-gap]')){ savePrefs(); sync(); } };
  m.onclick = e => {
    const b = e.target.closest('button'); if(!b) return;
    if(b.dataset.lay) return void (setLayout(b.dataset.lay), sync());
    if(b.dataset.preset) return void (applyPreset(b.dataset.preset), sync());
    if(b.dataset.info){
      const k = b.dataset.info, cur = state.cardInfo.items;
      setCardInfo({items: cur.indexOf(k) >= 0 ? cur.filter(x => x !== k) : cur.concat([k])});
      return void sync();
    }
    if(b.dataset.hvprev) return void (setHoverPrev(b.dataset.hvprev === 'on'), sync());
    if(b.dataset.gray) return void (setGray(b.dataset.gray === 'on'), sync());
    if(b.dataset.ontop){ toggleOnTop().then(sync); return; }
    if(b.dataset.listcol) return void (toggleListCol(b.dataset.listcol), sync());
    if(b.dataset.nm) return void (setCardInfo({name: b.dataset.nm === 'on'}), sync());
    if(b.dataset.lines) return void (setCardInfo({nameLines: Number(b.dataset.lines)}), sync());
    if(b.dataset.badge) return void (setCardInfo({badges: b.dataset.badge === 'on'}), sync());
  };
  sync();
}
function openLayoutPanel(btn){
  const m = $('#ctxMenu');
  /* 再点一次同一个按钮 = 收起（与 #sortBtn / #moreBtn 的 toggle 一致，P2-19） */
  /* 已经开着的随机面板不算「同一个按钮」：否则点布局按钮只会把随机面板收掉（P2-19 的 toggle 语义）。 */
  if(m.classList.contains('open') && m.classList.contains('lpanel') && !m.classList.contains('rpanel')) return closeMenu();
  m.className = 'menu lpanel';
  m.innerHTML = layoutPanelHtml();
  m.dataset.ids = '';
  m.classList.add('open');
  wireLayoutPanel();
  syncToolbarStates();
  const r = btn.getBoundingClientRect();
  placeMenu(m, r.left, r.bottom + 6, false);
  /* 信息项 12 个 chip 会换行、面板比视口高时自己滚动（placeMenu 只保证底边不出屏）。 */
  m.style.maxHeight = (innerHeight - 16) + 'px';
  m.style.overflowY = 'auto';
}
$('#layoutBtn').onclick = e => openLayoutPanel(e.currentTarget);
/* ==========================================================================
   随机面板：数量 / 随机性 / 换一批（视图栏「随机模式」的右键菜单）
   随机性 = 打散半径：100% 是整池洗牌，30% 是每 30% 一段内部随机、段序不变，0% 保持默认排序。
   顺序由服务端按 seed 打散（客户端只能洗已取回的那一页，库一大就永远抽不到后面的图）。
   控件沿用布局面板那套 .lrow/.lname/.lbtns，两个面板共用一个 #ctxMenu 浮层。
   ========================================================================== */
function randPanelHtml(){
  const r = state.rand, total = state.total || 0;
  /* 滑杆上限跟着库大小走（库比 RAND_MAX 大时「全部」只能靠按钮给）。 */
  const max = Math.max(RAND_MIN, Math.min(RAND_MAX, total || RAND_MAX));
  const n = r.n === RAND_ALL ? max : Math.min(r.n, max);
  return `<div class="lrow"><span class="lname">数量</span>
      <input type="range" min="${RAND_MIN}" max="${max}" step="10" value="${n}" data-rn aria-label="随机数量">
      <span class="lval" data-rnval>${r.n === RAND_ALL ? '全部' : n}</span></div>
    <div class="lrow"><span class="lname">随机性</span>
      <input type="range" min="0" max="100" step="10" value="${r.spread}" data-rs aria-label="随机性">
      <span class="lval" data-rsval>${r.spread}%</span></div>
    <div class="lrow"><span class="lname">操作</span><div class="lbtns">
      <button class="btn sbtn${r.n === RAND_ALL ? ' on' : ''}" data-rall>全部</button>
      <button class="btn sbtn" data-reroll>换一批</button></div></div>
    <div class="lnote" data-rnote></div>`;
}
function wireRandPanel(){
  const m = $('#ctxMenu');
  const sync = () => {
    const r = state.rand, total = state.total || 0;
    const max = Math.max(RAND_MIN, Math.min(RAND_MAX, total || RAND_MAX));
    const i = m.querySelector('[data-rn]'), t = m.querySelector('[data-rnval]');
    if(i){ i.max = max; i.value = r.n === RAND_ALL ? max : Math.min(r.n, max); syncRangePct(i); }
    if(t) t.textContent = r.n === RAND_ALL ? '全部' : (i ? i.value : r.n);
    const j = m.querySelector('[data-rs]'), u = m.querySelector('[data-rsval]');
    if(j){ j.value = r.spread; syncRangePct(j); }
    if(u) u.textContent = r.spread + '%';
    const all = m.querySelector('[data-rall]'); if(all) all.classList.toggle('on', r.n === RAND_ALL);
    randNote();
  };
  /* 拖动中只改读数：数量/随机性一变就要整轮重新问服务端，拖一次滑杆 reload 十几次不现实，
     落点交给 change（键盘方向键也会触发 change）。 */
  m.oninput = e => {
    const i = e.target.closest('[data-rn],[data-rs]'); if(!i) return;
    syncRangePct(i);
    const t = m.querySelector(i.hasAttribute('data-rn') ? '[data-rnval]' : '[data-rsval]'); if(!t) return;
    t.textContent = i.hasAttribute('data-rn') ? i.value : i.value + '%';
  };
  m.onchange = e => {
    const i = e.target.closest('[data-rn],[data-rs]'); if(!i) return;
    setRand(i.hasAttribute('data-rn') ? {n:Number(i.value)} : {spread:Number(i.value)});
    sync();
  };
  m.onclick = e => {
    const b = e.target.closest('button'); if(!b) return;
    if(b.hasAttribute('data-rall')) return void (setRand({n:RAND_ALL}), sync());
    if(b.hasAttribute('data-reroll')) return void (reroll(), sync());
  };
  sync();
}
function openRandPanel(btn){
  const m = $('#ctxMenu');
  if(m.classList.contains('open') && m.classList.contains('rpanel')) return closeMenu();
  m.className = 'menu lpanel rpanel';
  m.innerHTML = randPanelHtml();
  m.dataset.ids = '';
  m.classList.add('open');
  wireRandPanel();
  const r = btn.getBoundingClientRect();
  placeMenu(m, r.left, r.bottom + 6, false);
  m.style.maxHeight = (innerHeight - 16) + 'px';
  m.style.overflowY = 'auto';
}
/* 右键入口照 #smartfolders 的写法：视图栏里只有「随机模式」有可调参数。 */
$('#views').oncontextmenu = e => {
  const li = e.target.closest('li[data-view="random"]'); if(!li) return;
  e.preventDefault();
  if(state.view !== 'random') setView('random');
  openRandPanel(li);
};
$('#filterToggle').onclick = () => {
  state.filterBar = !state.filterBar;
  /* 这个按钮的语义是「显示/隐藏筛选栏」（title），对应的就是第二行 #fbar（筛选按钮栏 #fbtns 在它里面）；
     #fchips 是第三行「已生效条件」，不属于筛选栏，跟着隐藏会让用户看不到正在生效的筛选（P2-27）。 */
  $('#fbar').classList.toggle('hidden', !state.filterBar);
  syncToolbarStates();
};
$('#toggleInsp').onclick = () => setInspector(!state.inspector);
$('#sideToggle').onclick = () => setSidebar(false);
$('#sideOpen').onclick = () => setSidebar(true);
/* 「更多」菜单里的主题按钮：六套主题循环切换（原来只在深色/浅色之间对跳） */
$('#themeBtn').onclick = () => {
  THEME = THEME_IDS[(THEME_IDS.indexOf(THEME) + 1) % THEME_IDS.length];
  applyTheme(); applyAccent(); savePrefs();
  toast('已切换到' + themeMeta(THEME).name + '主题');
};
$('#accentBtn').onclick = () => {
  ACCENT = (ACCENT + 1) % ACCENTS.length;
  applyAccent(); savePrefs();
  toast('主色：' + ACCENTS[ACCENT].name);
};
$('#closeInsp').onclick = () => setInspector(false);
$('#vClose').onclick = closeViewer;
$('#vPrev').onclick = () => viewerStep(-1);
$('#vNext').onclick = () => viewerStep(1);
$('#vFit').onclick  = () => vFit();
$('#vOne').onclick  = () => vActual();
$('#vRot').onclick  = () => vRotate();
(() => {
  const st = $('#vStage');
  st.addEventListener('wheel', e => {
    if(!vImg()) return;
    e.preventDefault();
    const r = st.getBoundingClientRect();
    let dy = e.deltaY;
    if(e.deltaMode === 1) dy *= 32;
    else if(e.deltaMode === 2) dy *= 240;
    const factor = e.ctrlKey
      ? Math.exp(-Math.max(-60, Math.min(60, dy)) * 0.012)
      : Math.exp(-Math.max(-180, Math.min(180, dy)) * 0.0022);
    vZoomAt(e.clientX - r.left, e.clientY - r.top, factor);
  }, {passive:false});
  let vPanRaf = 0;
  st.addEventListener('mousedown', e => {
    if(!vImg() || e.button !== 0) return;
    vDrag = {px:e.clientX, py:e.clientY, x:VZ.x, y:VZ.y};
    st.classList.add('grabbing'); e.preventDefault();
  });
  st.addEventListener('dblclick', e => { if(vImg()){ e.preventDefault(); vToggleFit(); } });
  window.addEventListener('mousemove', e => {
    if(!vDrag) return;
    VZ.x = vDrag.x + (e.clientX - vDrag.px);
    VZ.y = vDrag.y + (e.clientY - vDrag.py);
    if(!vPanRaf) vPanRaf = requestAnimationFrame(() => { vPanRaf = 0; vApply(); });
  });
  const endVDrag = () => {
    if(!vDrag) return;
    if(vPanRaf){ cancelAnimationFrame(vPanRaf); vPanRaf = 0; vApply(); }
    vDrag = null; st.classList.remove('grabbing');
  };
  window.addEventListener('mouseup', endVDrag);
  /* 松手落在窗口外时浏览器不派发 mouseup：失焦兜底，否则 vDrag 残留，
     鼠标移回窗口后图片还会继续跟手（D3）。 */
  window.addEventListener('blur', endVDrag);
  window.addEventListener('resize', () => {
    if($('#viewer').classList.contains('open') && VZ.fit) vFit();
  });
})();
$('#viewer').addEventListener('click', e => { if(e.target.id === 'viewer') closeViewer(); });
$('#floatbar').onclick = e => {
  const b = e.target.closest('[data-act]'); if(!b) return;
  if(b.dataset.act === 'clear') return clearSel();
  const ctx = {ids:selectedIds()};
  const a = actById(b.dataset.act);
  if(a && !canRun(a, ctx)){
    /* 与菜单 / 快捷键同一判定：只读或选择数不符时不执行。只读时给一条提示，
       不要静默丢弃（P3-2）；选中数不符（例如刚清空选择后的残留点击）保持静默。 */
    if(a.write && !canWrite()) toast('只读模式：库不可写，修改未保存', 'err');
    return;
  }
  if(b.dataset.act === 'rate') return dlgRate(ctx.ids);
  runAction(b.dataset.act, ctx.ids);
};
/* —— 浮动条：按钮完全由 ACTIONS 生成（assets/menu.js），此处只调用 —— */
EBRenderFloatbar();
$('#inspector').addEventListener('click', e => {
  /* 检查器里的直写（评分 / 移除标签）不是 ACTIONS 成员，走不到 canRun，这里补同一道闸：
     只读库上一律不发起写请求。 */
  const st = e.target.closest('[data-star]');
  if(st && state.focus){
    if(!canWrite()){ toast('只读模式：库不可写，修改未保存', 'err'); return; }
    write({ids:[state.focus], star:Number(st.dataset.star)}, '评分'); return;
  }
  const un = e.target.closest('[data-untag]');
  if(un && state.focus){
    if(!canWrite()){ toast('只读模式：库不可写，修改未保存', 'err'); return; }
    write({ids:[state.focus], removeTags:[un.dataset.untag]}, '移除标签'); return;
  }
  const sw = e.target.closest('.sw');
  if(sw && sw.dataset.color){
    const c = colorKey({id:state.focus, palette:sw.dataset.color.split(',').map(Number)});
    if(c && !state.f.colors.includes(c)) state.f.colors = state.f.colors.concat(c);
    renderFilterChips(); reload(); commitNav(); return;
  }
  const b = e.target.closest('[data-act]');
  if(b) runAction(b.dataset.act, state.focus ? [state.focus] : selectedIds());
});
$('#inspector').addEventListener('change', e => {
  /* 备注 / URL 也是直写入口（同样不是 ACTIONS 成员）：只读库上不发请求。
     输入框本身仍可编辑，所以这里必须明确告知「没存上」，不能静默丢弃（P2-33）。 */
  if(!canWrite()){
    if(e.target.id === 'anno' || e.target.id === 'url') toast('只读模式：库不可写，修改未保存', 'err');
    return;
  }
  if(e.target.id === 'anno' && state.focus) write({ids:[state.focus], annotation:e.target.value}, '更新备注');
  if(e.target.id === 'url' && state.focus) write({ids:[state.focus], url:e.target.value}, '更新 URL');
});
/* Ctrl/Cmd + 滚轮 = 缩放。抽成具名函数是因为人物页的照片墙也要这一个行为
   （people-page.js 把它挂在 #ppDetail 上）—— 用户要的是同一套控件与同一套手感，
   不是再写一遍。返回 true 表示这次滚轮被缩放吃掉了。 */
let _wheelZoomAcc = 0, _wheelZoomAt = 0;
function wheelZoom(e){
  if(!(e.ctrlKey || e.metaKey)) return false;
  e.preventDefault();
  let dy = e.deltaY;
  if(e.deltaMode === 1) dy *= 32;
  else if(e.deltaMode === 2) dy *= 240;
  /* 传统鼠标滚轮一格通常 |deltaY| >= 50；macOS 触控板捏合（ctrlKey）每帧仅有 0.5~4px 连续小增量，
     累计过阈值才步进一档，避免一捏直撞极值。 */
  const now = performance.now();
  if(now - _wheelZoomAt > 240) _wheelZoomAcc = 0;
  _wheelZoomAt = now;
  const thresh = (e.deltaMode === 0 && Math.abs(dy) < 28) ? 24 : 1;
  _wheelZoomAcc += dy;
  if(Math.abs(_wheelZoomAcc) < thresh) return true;
  const dir = _wheelZoomAcc > 0 ? -1 : 1;
  _wheelZoomAcc = thresh > 1 ? (_wheelZoomAcc % thresh) : 0;
  setZoom(state.zoom + dir * zoomStep(), true, true);
  return true;
}
$('#scroll').addEventListener('wheel', wheelZoom, {passive:false});
let _sentRaf = 0;
$('#scroll').addEventListener('scroll', () => {
  /* 同步在 scroll 事件当帧完成虚拟窗口更新（Chromium 原生已按 BeginMainFrame 节流 scroll）：
     原先外包一层 requestAnimationFrame 会把卡片落位推迟整整 1 帧，拖动右侧滑块横跨百万像素时
     每帧视口都比已渲染卡片领先上万像素，造成 99.5% 帧纯白屏。 */
  renderWindow(false);
  if(state.done || state.busy || _sentRaf) return;
  _sentRaf = requestAnimationFrame(() => {
    _sentRaf = 0;
    if(!state.done && !state.busy && isSentinelNear()) loadPage();
  });
}, {passive:true});
/* 启动完成前哨兵不许起一轮：它在启动 IIFE 的 loadLibrary() 期间就会触发一次，
   而 loadLibrary → applyLibraryData → setView 里的 reload() 会把这一轮作废（gen++），
   白拉一整库（实测 1489 条 = 961KB，请求在 58ms 发出、173ms 就被作废）。
   启动那一轮由 setView 的 reload 负责，这里只负责「启动完成后的续读」。 */
let booted = false;
new IntersectionObserver(en => { if(en[0].isIntersecting && booted) loadPage(); },
  {root: $('#scroll'), rootMargin: '600px'}).observe($('#sentinel'));
/* 双侧栏收放过渡期间暂缓中途多次重排，过渡结束（transitionend）一次性精确 reflow(true, true)；
   仅容器高度变化（如开关筛选栏 / 告警条）只刷虚拟窗口，不触发布局重排与缩略图重载。 */
let _panelTrans = false, _panelTransTimer = 0;
function _syncScrollViewportChange(){
  const sc = $('#scroll');
  if(!sc || !state.order.length) return;
  const gw = typeof wallGridW === 'function' ? wallGridW(LIBW) : sc.clientWidth;
  if(gw !== LIBW._lastGridW){
    reflow(true, true);
  }else if(sc.clientHeight !== LIBW._renderedH){
    renderWindow(false);
  }
}
function _finishPanelTransition(){
  if(!_panelTrans) return;
  _panelTrans = false;
  if(_panelTransTimer){ clearTimeout(_panelTransTimer); _panelTransTimer = 0; }
  _syncScrollViewportChange();
}
function markPanelTransition(){
  const app = $('#app');
  if(!app || !state.order.length || panelDrag) return;
  const dur = parseFloat(getComputedStyle(app).transitionDuration) || 0;
  if(dur < 0.02) return;
  _panelTrans = true;
  if(_panelTransTimer) clearTimeout(_panelTransTimer);
  _panelTransTimer = setTimeout(_finishPanelTransition, Math.ceil(dur * 1000) + 60);
}
$('#app').addEventListener('transitionend', e => {
  if(e.target === $('#app') && e.propertyName === 'grid-template-columns') _finishPanelTransition();
});
const _onScrollResize = debounce(() => {
  if(_panelTrans) return;
  _syncScrollViewportChange();
}, 45);
new ResizeObserver(() => {
  if(_panelTrans || !state.order.length) return;
  _onScrollResize();
}).observe($('#scroll'));

/* ==========================================================================
   面板拖拽改宽（侧栏 / 检查器）
   ========================================================================== */
/* Eagle 两个面板都能拖宽（反编译 app.css 的 .sidebar .ui-resizable-e 与 .inspector .ui-resizable-w），
   我们此前是固定宽度、没有调整入口。这里只改 --sidebar / --inspector 两个 CSS 变量：
   layout.css:2-6 的列定义本来就引用它们，变量一变列宽跟着变，grid 结构不用动；
   手柄的横向位置也由同一个变量算出（viewer.css 的 #sideResize / #inspResize），
   所以拖动过程中 JS 不需要去挪手柄。
   范围：侧栏 240–480（Eagle 默认 300）、检查器 280–620（默认 377）。 */
const PANELS = {
  sidebar:   {sel:'#sideResize', cssVar:'--sidebar',   def:244, min:210, max:420, dir: 1, label:'调整侧栏宽度'},
  inspector: {sel:'#inspResize', cssVar:'--inspector', def:308, min:260, max:560, dir:-1, label:'调整检查器宽度'},
};
/* 当前宽度：缓存到 cfg._w，避免 savePrefs() 反复调 getComputedStyle(documentElement) 触发同步样式计算 */
function panelWidth(cfg){
  if(Number.isFinite(cfg._w)) return cfg._w;
  const v = parseFloat(getComputedStyle(document.documentElement).getPropertyValue(cfg.cssVar));
  return (cfg._w = Number.isFinite(v) ? v : cfg.def);
}
/* 写宽度并返回实际生效值。容错集中在这一处：偏好里的脏值（字符串 / NaN / 手改过的超大值）
   不是有限数就退回默认，越界就夹到边界 —— 夹住比整块丢弃更接近用户意图。 */
function setPanelWidth(cfg, w){
  const n = Number(w);
  const px = Number.isFinite(n) ? clamp(n, cfg.min, cfg.max) : cfg.def;
  cfg._w = px;
  document.documentElement.style.setProperty(cfg.cssVar, px + 'px');
  ebPaintPanel(cfg);   /* role=separator 带焦点时必须带 aria-valuenow/min/max，值跟着实际宽度走 */
  return px;
}
function panelWidthsSnapshot(){
  return { sidebarW: panelWidth(PANELS.sidebar), inspectorW: panelWidth(PANELS.inspector) };
}
/* 手柄的可访问名与值：拖动 / 双击复位 / 键盘调整都会经过 setPanelWidth，所以同步只写在那一处。 */
function ebPaintPanel(cfg){
  const el = $(cfg.sel); if(!el) return;
  el.setAttribute('aria-valuemin', String(cfg.min));
  el.setAttribute('aria-valuemax', String(cfg.max));
  el.setAttribute('aria-valuenow', String(Math.round(panelWidth(cfg))));
}
let panelDrag = null;   /* 拖拽会话：{cfg, el, startX, startW} */
for(const cfg of Object.values(PANELS)){
  const el = $(cfg.sel); if(!el) continue;
  /* 手柄原来只有鼠标：加一个键盘入口。分隔条是竖的（左右调宽），所以 role=separator +
     aria-orientation=vertical，当前宽度写在 aria-valuenow 上。 */
  el.setAttribute('tabindex', '0');
  el.setAttribute('role', 'separator');
  el.setAttribute('aria-orientation', 'vertical');
  el.setAttribute('aria-label', cfg.label);
  ebPaintPanel(cfg);
  /* 键盘调宽复用鼠标路径的 setPanelWidth（已带 clamp 与持久化）。
     dir 是「分隔条往右移时宽度的变化方向」：侧栏在左（+1，往右变宽）、检查器在右（-1，往右变窄）。
     Home/End 也按同一个方向映射到边界，物理位置才与直觉一致（Home=最左，End=最右）。 */
  el.addEventListener('keydown', e => {
    const k = e.key, w0 = panelWidth(cfg);
    let w = null;
    if(k === 'ArrowRight')     w = w0 + 10 * cfg.dir;
    else if(k === 'ArrowLeft') w = w0 - 10 * cfg.dir;
    else if(k === 'Home')      w = cfg.dir > 0 ? cfg.min : cfg.max;
    else if(k === 'End')       w = cfg.dir > 0 ? cfg.max : cfg.min;
    /* Enter 与双击等价：复位到对标默认宽度。Space 是 ARIA 里 Enter 的同义激活键，
       这里也一并复位 —— 否则它会冒泡到 document 的 ACTIONS 派发器，变成「按空格打开预览」。 */
    else if(k === 'Enter' || k === ' ') w = cfg.def;
    /* 上下键 / PageUp / PageDown 在手柄上没有语义（分隔条是竖的），但也不能放它们冒泡到
       document —— 那里有一份「卡片区方向键」的处理器，会连带选中网格里的卡片、把焦点抢走。 */
    if(!(w !== null || k === 'ArrowUp' || k === 'ArrowDown' || k === 'PageUp' || k === 'PageDown')) return;
    /* 与侧栏一样要挡住冒泡：document 上还有一份「卡片区方向键」的处理器 */
    e.preventDefault(); e.stopPropagation();
    if(w === null) return;
    setPanelWidth(cfg, w);
    savePrefs();
  });
  el.addEventListener('mousedown', e => {
    if(e.button !== 0) return;      /* 只响应左键，右键要留给上下文菜单 */
    e.preventDefault();             /* 挡掉拖拽时的文本选择与原生拖影 */
    /* preventDefault 连焦点一起挡掉了，手柄（role=separator）拿不到焦点，
       键盘调宽要用鼠标点一下才生效 —— 这里手动补一次焦点（P2-29）。 */
    el.focus({preventScroll:true});
    panelDrag = {cfg, el, startX:e.clientX, startW:panelWidth(cfg)};
    document.body.classList.add('resizing');
    el.classList.add('dragging');
    /* 拖动期间关掉 #app 的列宽过渡（layout.css:3），否则面板会滞后鼠标半个身位 */
    $('#app').style.transition = 'none';
  });
  /* 双击复位到对标默认宽度（Eagle 没有这个入口，但拖窄之后想一键回默认时很顺手） */
  el.addEventListener('dblclick', e => { e.preventDefault(); setPanelWidth(cfg, cfg.def); savePrefs(); });
}
/* mousemove / mouseup 挂在 document 上而不是手柄上：手柄只有 5px 宽，鼠标一快就离开它，
   挂在手柄上会在拖动中途丢事件。 */
let panelRaf = 0, panelPendingW = null;
document.addEventListener('mousemove', e => {
  if(!panelDrag) return;
  const {cfg, startX, startW} = panelDrag;
  /* dir = 鼠标往右拖时宽度的变化方向：侧栏在左（+1，往右变宽）、检查器在右（-1，往右变窄） */
  panelPendingW = startW + (e.clientX - startX) * cfg.dir;
  if(!panelRaf) panelRaf = requestAnimationFrame(() => {
    panelRaf = 0;
    if(panelDrag && panelPendingW !== null) setPanelWidth(panelDrag.cfg, panelPendingW);
  });
});
function endPanelDrag(){
  if(!panelDrag) return;
  if(panelRaf){
    cancelAnimationFrame(panelRaf);
    panelRaf = 0;
    if(panelPendingW !== null) setPanelWidth(panelDrag.cfg, panelPendingW);
  }
  panelPendingW = null;
  panelDrag.el.classList.remove('dragging');
  panelDrag = null;
  document.body.classList.remove('resizing');
  $('#app').style.transition = '';   /* 恢复 layout.css 的过渡，收起/展开面板仍有动画 */
  savePrefs();
}
document.addEventListener('mouseup', endPanelDrag);
/* 松手落在窗口外时没有 mouseup：失焦兜底，否则 panelDrag / .resizing / transition='' 全残留，
   鼠标移回窗口后继续跟手，要等下一次窗口内 mouseup 才自愈（D3）。 */
window.addEventListener('blur', endPanelDrag);
/* 面板宽度由 theme.js 的 savePrefs() 经 panelWidthsSnapshot() 单次合入 localStorage，
   避免原先「写两遍 + 读两遍 getComputedStyle」的冗余开销。 */

/* ==========================================================================
   小工具
   ========================================================================== */
function toast(msg, kind, withUndo){
  const el = document.createElement('div');
  el.className = 'toast ' + (kind || '');
  /* 状态图标：Eagle 的 toast 有 success/error/warning 三套图标，这里按 kind 选一个上色 */
  const tic = kind === 'err' ? ICON.err : (kind === 'ok' ? ICON.ok : (kind === 'warn' ? ICON.alert : ''));
  el.innerHTML = (tic ? `<span class="tico">${tic}</span>` : '') + `<span>${esc(msg)}</span>`;
  if(withUndo){
    const b = document.createElement('button'); b.className = 'btn'; b.textContent = '撤销';
    b.onclick = () => { el.remove(); doUndo(); };
    el.appendChild(b);
  }
  $('#toasts').appendChild(el);
  /* 悬停暂停计时（方案 §4.3 的已知空缺）：undo 窗口是 6 秒，而用户想撤销时正在读提示 ——
     计时却在走。mouseenter 记账剩余时间、mouseleave 续上；离开时若已耗尽就立即淡出。 */
  const remainMs = () => withUndo ? 6000 : 2800;
  let remain = remainMs(), startedAt = 0, hideTimer = 0;
  const fadeOut = () => { el.style.opacity = '0'; el.style.transition = 'opacity 300ms';
    setTimeout(()=>el.remove(), 320); };
  const resume = () => {
    if(remain <= 0){ fadeOut(); return; }
    startedAt = Date.now();
    hideTimer = setTimeout(fadeOut, remain);
  };
  el.addEventListener('mouseenter', () => { clearTimeout(hideTimer); remain -= Date.now() - startedAt; });
  el.addEventListener('mouseleave', resume);
  resume();
}
function debounce(fn, ms){ let t; return (...a)=>{ clearTimeout(t); t = setTimeout(()=>fn(...a), ms); }; }
window.clearFilters = clearFilters;

/* ==========================================================================
   启动
   ========================================================================== */
(async () => {
  try{                                     // 恢复上次的布局 / 缩放（localStorage 持久化）
    const p = JSON.parse(localStorage.getItem('eagleProbe.prefs.v1') || '{}');
    if(LAYOUTS.some(l=>l.id === p.layout)) state.layout = p.layout;
    /* 旧偏好存的是 5 档下标 zoomIdx，与连续模型对不上：按下面 theme 那行的既有做法直接忽略脏值，
       不写迁移表 —— 那等于把刚删掉的 5 档表重新留在代码里。 */
    if(Number.isFinite(p.zoom)) state.zoom = clampZoom(p.zoom);
    if(THEME_IDS.includes(p.theme)) THEME = p.theme;   // 旧偏好只有 dark/light，脏值一律回退默认 'dark'
    if(Number.isInteger(p.accent)) ACCENT = clamp(p.accent, 0, ACCENTS.length - 1);
    if(typeof p.inspector === 'boolean') state.inspector = p.inspector;
    if(typeof p.sidebar === 'boolean') state.sidebar = p.sidebar;
    if(typeof p.tagsFold === 'boolean') TAGS_FOLD = p.tagsFold;
    if(typeof p.peopleFold === 'boolean') PEOPLE_FOLD = p.peopleFold;   // 缺字段 → 默认展开
    if(Array.isArray(p.foldedFolders)) FOLDED_FOLDERS = new Set(p.foldedFolders);
    /* 卡片信息项与间距：cardInfoFrom 收口脏值（缺字段回退默认），间距逐项 clampGap，
       越界/非整步值都会收进合法档位 —— 与上面同一条「不写迁移表」的口径。 */
    state.cardInfo = cardInfoFrom(p.cardInfo);
    state.listCols = listColsFrom(p.listCols);     // 老偏好里没有这个字段 → 全开（本轮之前的行为）
    if(typeof p.hoverPrev === 'boolean') state.hoverPrev = p.hoverPrev;   // 缺字段 → 默认开
    if(typeof p.gray === 'boolean') state.gray = p.gray;   // 缺字段 → 默认关（本轮之前的行为）
    state.keys = keysFrom(p.keys);   // 缺字段 → 全部默认；认不得的命令 / 键位在 keysFrom 里丢掉
    if(p.gaps && typeof p.gaps === 'object') GAP_IDS.forEach(k => { if(k in p.gaps) state.gaps[k] = clampGap(k, p.gaps[k]); });
    /* 随机模式：seed 不持久化（刷新后该是新的一批），randFrom 只收 n 与 spread。 */
    state.rand = randFrom(p.rand);
    /* 面板宽度：脏值（非数字 / 越界）由 setPanelWidth 统一容错 */
    if('sidebarW' in p) setPanelWidth(PANELS.sidebar, p.sidebarW);
    if('inspectorW' in p) setPanelWidth(PANELS.inspector, p.inspectorW);
  }catch(_){}
  applyTheme(); applyAccent(); applyGray();   // applyGray 必须在偏好恢复之后：它只读 state.gray
  applyPlatformLabels();                    // macOS：静态骨架里的 Ctrl 文案换成 ⌘（Windows 上恒等）
  paintChromeIcons();                       // 静态骨架里的图标按钮补 SVG
  $('#sort').value = sortField(state.sort);
  setInspector(state.inspector); setSidebar(state.sidebar);
  applyTagsFold();                          // 标签分区折叠态
  applyPeopleFold();                        // 人物分区折叠态（默认展开）
  renderStyle();
  renderFilterChips();
  syncToolbarStates();
  state.hist = []; state.histIdx = -1;      // 历史为空，commitNav 推入第一条
  updateNav();
  try{
    await loadLibrary();
    booted = true;                        // 库元数据到手，哨兵/滚动此后才允许驱动续读
    if(typeof EBRenderFloatbar === 'function') EBRenderFloatbar();   // 写入状态已知后再定按钮可用性
    commitNav();
    await loadPage();
  }catch(e){
    /* 启动时连不上后端同样走离线态：这是最常见的离线场景（外壳先起来、后端还没就绪）。 */
    if(e.offline) offlineState(e.message);
    else $('#grid').innerHTML = `<div class="empty" style="position:relative"><b>无法启动</b>${esc(e.message)}</div>`;
    showSkeleton(false);
    /* 启动失败就停在这里：showSummary() 会 setInspector(true) 并渲染一份「库概览」，
       把上面的错误提示盖掉，看起来像加载成功但库是空的（P2-36）。 */
    updateNav();
    return;
  }
  showSummary();
  updateNav();
})();
