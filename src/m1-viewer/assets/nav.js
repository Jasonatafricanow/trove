/* nav.js — 导航与分页：分页加载、骨架屏、计数、空状态、历史前进/后退、选择集。 */

/* ==========================================================================
   加载 / 分页
   ========================================================================== */
async function loadPage(batch, prefetch){
  if(state.busy || state.done) return;
  const myGen = state.gen;
  state.busy = true;
  if(state.offset === 0) showSkeleton(true);
  let added = 0, rounds = 0;
  /* 随机模式：张数由面板给（RAND_ALL = 全部），顺序由服务端按 seed 打散。
     首次进随机视图先取一个 seed，「换一批」换的就是它。 */
  const shuffle = !!viewOf().shuffle;
  if(shuffle && !state.rand.seed) state.rand.seed = newRandSeed();
  const size = shuffle ? (state.rand.n === RAND_ALL ? FULL : state.rand.n) : (batch || FULL);
  try{
    while(true){
      rounds++;
      const {data} = await api('/api/items?'+buildParams(state.offset, size));
      /* 连点视图时旧请求会晚到：它的参数是上一轮的，写进 state 就是混合态数据。 */
      if(myGen !== state.gen) return;
      state.offset += data.items.length;
      state.total = data.total;
      if(rounds === 1){
        state.totalBytes = typeof data.totalBytes === 'number' ? data.totalBytes : null;
        state.groupMeta = new Map((data.groups || []).map(g => [g.key, g]));
      }
      state.scanned += data.items.length;
      if(rounds === 1) showSkeleton(false);      // 首帧到手就收起骨架屏
      let items = filterForView(data.items);
      if(hasClientFilter()) items = items.filter(clientOk);
      /* 随机视图不再在客户端洗牌：那只能洗「已经取回来的这一页」，库一大就永远抽不到后面的图。
         顺序由服务端 rand_window_order 决定，这里原样收下。 */
      for(const it of items){
        state.items.set(it.id, it);
        if(!state.ids.has(it.id)){ state.ids.add(it.id); state.order.push(it.id); }
      }
      added += items.length;
      const serverDone = data.items.length < size || state.offset >= data.total || shuffle;
      if(serverDone){ state.done = true; break; }
      if(state.group){
        /* 分组：组标题要覆盖整个结果集，否则滚动条和标题带都是半截的。
           条目本身很轻（缩略图另有虚拟化），整份拉进来代价可以接受。 */
        if(rounds >= 60) break;
      }else if(hasClientFilter()){
        if(added >= 60) break;               // 前端筛选：攒够一屏
        if(rounds >= 8) break;               // 单次最多扫 8 页
      }else if(!prefetch) break;             // 非预取：一页即够（预取则按 PREFETCH 分片继续读到读完）
    }
    /* 预取只往后追加条目、不动已有卡片：reflow(true) 复用节点，
       否则每一轮预取都会整片重建可见卡片（缩略图 opacity 从 0 重放一次）。 */
    reflow(!!prefetch);
    updateCount();
    if(!state.order.length && state.done) emptyState();
    updateInspectorIfSummary(true);
  }catch(e){
    if(myGen !== state.gen) return;      // 过期轮次失败了，不该往新界面上写「加载失败」
    showSkeleton(false);
    /* 后端没响应 → 离线态（自带重试与自动恢复）；后端回了错 → 普通失败面板。
       两者混在一起的话，「服务挂了」会伪装成「这次请求不行」，用户没有任何恢复路径。 */
    if(state.offset === 0){
      if(e.offline) offlineState(e.message);
      else $('#grid').innerHTML = `<div class="empty" style="position:relative"><b>加载失败</b>${esc(e.message)}</div>`;
    } else toast('加载失败：'+e.message, 'err');
    state.done = true;
  }finally{
    /* 只有还是当前代次时才复位加载锁：否则会把新一轮刚锁上的 busy 抹掉，
       两个 loadPage 同时往 state 里写，就又回到混合态了。 */
    if(myGen === state.gen){
      state.busy = false;
      // 前端筛选可能把首屏筛空，继续自动补几轮
      if(!state.done && hasClientFilter() && state.autoRounds < 30 && added < 40){
        state.autoRounds++;
        setTimeout(loadPage, 60);
      }else if(!state.done && state.autoRounds < 30 && isSentinelNear() && added < 20){
        state.autoRounds++;
        setTimeout(loadPage, 80);
      }
      /* 一次请求上限（FULL）之外的条目，首屏画完后用空闲时间按 PREFETCH 分片继续读进内存，
         直到读完 —— 计数不会停在「已载 20,000」。
         只在「无分组 / 无前端筛选 / 非随机 / 不是预取自己」且刚好载满一页时排一次：
         offset === size 这个条件天然只成立一次（预取完 offset 就更大了），不用额外标志位。 */
      else if(!state.done && !prefetch && !state.group && !shuffle && !hasClientFilter()
              && state.offset === size){
        const idle = window.requestIdleCallback || (fn => setTimeout(fn, 0));
        idle(() => loadPage(PREFETCH, true));
      }
    }
  }
}
function isSentinelNear(){
  const r = $('#sentinel').getBoundingClientRect();
  return r.top < innerHeight + 400;
}
/* 骨架屏 200ms 门槛（方案 C3）：本地库正常加载远快于 200ms，立即显示只会制造「闪一下」的
   假加载感。延迟到 200ms 才亮；若数据先到（showSkeleton(false)）就取消定时器，骨架屏从不出现。
   200ms 是感知性能研究给出的门槛，不是随手取的数。 */
let skelTimer = 0;
function showSkeleton(on){
  const sk = $('#skel');
  clearTimeout(skelTimer);
  if(on){
    skelTimer = setTimeout(()=>{
      sk.innerHTML = Array.from({length:14},()=>'<div class="skel"></div>').join('');
      sk.classList.add('show');
    }, 200);
  } else {
    sk.classList.remove('show');
  }
}
/* 离线态（《UI知识应用方案》§4.3 八态里的 Offline：落地前全项目 0 命中）。本地后端是子进程，
   会退出；后端没响应时不能只丢一句英文报错就停在那里 —— 它是本地服务，重启后立刻可用，
   所以面板自己探测 /api/stats，通了就重载页面，用户不需要知道发生了什么。
   「立即重试」是给不想等下一轮探测的人兜底；探测与 api() 的 offline 判定是同一条分界：
   「连不上」与「后端回了错」分开处理，不混成一个「加载失败」。 */
function serverAlive(){
  return fetch('/api/stats', {cache:'no-store'}).then(r=>r.ok).catch(()=>false);
}
let offlineTimer = 0;
function offlineState(msg){
  clearInterval(offlineTimer);
  $('#grid').innerHTML = '<div class="empty" style="position:relative">'
    + '<div class="eico">' + ICON.alert + '</div>'
    + '<b>本地服务没有响应</b>'
    + '<span class="esub">' + esc(msg || 'Trove 后端可能已退出。') + ' 正在自动等待它回来…</span>'
    + '<button class="btn" onclick="retryOffline()">立即重试</button></div>';
  offlineTimer = setInterval(()=>{ serverAlive().then(ok=>{ if(ok) location.reload(); }); }, 2000);
}
function retryOffline(){ serverAlive().then(ok=>{ if(ok) location.reload(); }); }
/* 随机面板说明行：把「数量 + 随机性」翻译成一句人话（面板懒渲染，没有面板就什么都不做）。 */
function randNote(){
  const el = document.querySelector('[data-rnote]'); if(!el) return;
  const total = state.total || 0, r = state.rand;
  const fmt = v => Number(v).toLocaleString('en-US');
  const take = r.n === RAND_ALL ? total : Math.min(r.n, total);
  const how = r.spread >= 100 ? '整池洗牌' : (r.spread <= 0 ? '保持默认排序' : `每 ${r.spread}% 一段内部随机`);
  el.textContent = take >= total ? `${fmt(total)} 张全部 · ${how}` : `从 ${fmt(total)} 张里取 ${fmt(take)} 张 · ${how}`;
}
function updateCount(){
  /* 计数语义：主信息永远是「结果总数」，副信息才是「已加载到第几条」。
     以前写成「120 / 1507」，分页没拉完时前面那个数字一直在涨，
     看起来像「只显示 120 张」或「筛出 120 条」，跟实际含义完全相反。 */
  const n = state.order.length, total = state.total;
  const fmt = v => Number(v).toLocaleString('en-US');
  /* total 为 0 时原本什么都不写：空库确实该空着，但「搜索没结果」是另一回事，
     顶栏空着会让人以为页面没加载出来，所以只要有筛选就仍然写「0 项」。 */
  const filtering = activeFilterList().length > 0 || !!state.sf || !!(state.conditions && state.conditions.length);
  let txt = '';
  if(total || filtering){
    if(hasClientFilter()) txt = `${fmt(n)} / ${fmt(total)}（前端筛选）`;
    else if(viewOf().shuffle){
      /* 随机视图显示「要抽多少 / 全池多少」：n 是已载条数，抽 500 张时它是分批涨的，
         不是用户关心的数。 */
      const take = state.rand.n === RAND_ALL ? total : Math.min(state.rand.n, total);
      txt = take >= total ? `随机排序 ${fmt(total)}` : `随机 ${fmt(take)} / ${fmt(total)}`;
    }
    else if(n < total) txt = `${fmt(total)} 项（已载 ${fmt(n)}）`;
    else txt = `${fmt(total)} 项`;
  }
  $('#count').textContent = txt;
  /* 人物页也在用 #countTitle（写的是「共 N 人 · 已命名 X · 未命名 Y」，见 people-page.js 的
     ppvPaintStat）。库页的计数管线在人物页仍会跑（refreshLibraryMeta 等），不加这道守卫
     就会把人物页的计数覆盖成库的计数。 */
  const ct = $('#countTitle'); if(ct && state.page !== 'people') ct.textContent = txt;
  randNote();
}
function emptyState(){
  // 空状态分场景：有筛选就说"没匹配到"，视图自身语义则说"这里本来就是空的"，空库才引导导入
  const v = viewOf();
  const filtered = activeFilterList().some(c => c.key !== 'view')
    || !!state.sf || !!(state.conditions && state.conditions.length);
  const clr = '<button class="btn" onclick="clearFilters()">清除全部筛选</button>';
  let ico = ICON.image, title = '库里还没有条目', sub = '用左侧「导入文件…」把图片加进来。', btn = '';
  if(filtered){
    ico = ICON.funnel; title = '没有符合条件的条目'; sub = '换个关键词，或者放宽筛选条件。'; btn = clr;
  } else if(v.deleted){
    ico = ICON.trashEmpty; title = '回收站是空的'; sub = '移入回收站的条目会出现在这里，随时都能恢复。';
  } else if(v.missing){
    ico = ICON.ok; title = '没有缺失文件'; sub = '库里每个条目的原始文件都还在。';
  } else if(v.unfiled){
    ico = ICON.folderQ; title = '没有未分类条目'; sub = '所有条目都已经放进文件夹了。';
  } else if(v.untagged){
    ico = ICON.tagQ; title = '没有未标签条目'; sub = '所有条目都已经打过标签了。';
  } else if(state.total){
    ico = ICON.funnel; title = '没有符合条件的条目'; sub = '换个关键词，或者放宽筛选条件。'; btn = clr;
  }
  $('#grid').innerHTML = '<div class="empty" style="position:relative">'
    + '<div class="eico">' + ico + '</div>'
    + '<b>' + esc(title) + '</b>'
    + '<span class="esub">' + esc(sub) + '</span>'
    + btn + '</div>';
}
/* 侧栏高亮与 #viewkbd 的统一同步点。原先项目里有 6 处手写 active（main.js 视图/文件夹/标签/
   智能文件夹、filterpanel.js toggleExclude/afterFilterChange、people-page.js ppvForceAllView），
   applyNav / clearFilters 谁也不管 —— 于是「历史回退后侧栏亮着上一项」「清除筛选顺手清掉 #views 高亮」
   都出在这里。#people/#tools 不属于导航态，不动。 */
function syncSidebarActive(){
  const v = viewOf();
  $$('#views li').forEach(li => li.classList.toggle('active', li.dataset.view === state.view));
  $$('#folders li').forEach(li => li.classList.toggle('active', !!state.folder && li.dataset.folder === state.folder));
  $$('#tags li').forEach(li => li.classList.toggle('active', !!state.tag && li.dataset.tag === state.tag));
  $$('#smartfolders li').forEach(li => li.classList.toggle('active', !!state.sf && li.dataset.sf === state.sf));
  const k = $('#viewkbd'); if(k) k.textContent = keyText(v.kbd) || '';
}
function clearFilters(){
  state.q = ''; $('#q').value = '';
  state.folder = null; state.tag = null; state.ext = null;
  state.sf = null;                     // 智能文件夹也算筛选，不清掉的话"清除全部筛选"是假的
  state.conditions = null;             // 条件树同理
  state.f = { colors:[], shapes:[], star:null, adv:{ wMin:null,hMin:null,pxMin:null,sizeMin:null,sizeMax:null, dateFrom:null,dateTo:null } };
  state.ex = emptyEx();                // 排除态同属筛选，不清掉的话"清除全部筛选"是假的
  /* 原先清的是 `ul.list li.active`（覆盖 #views/#people/#tools），但这里想清的是「筛选类」高亮：
     视图不是筛选，clearFilters 不动 state.view，却删掉了它唯一的高亮标记。改走统一同步点。 */
  syncSidebarActive();
  closeFilterPanel(); renderFilterChips(); renderCondBar(); reload(); commitNav();
}
/* 人物页的接管缝（2026-10-07）：人物页有自己的数据源（/api/face/people 与
   /api/items + 条件树），但筛选 chip / 搜索框 / 排序 / 分组这些控件的尾部一律是
   renderFilterChips(); reload(); commitNav() —— 它们不知道当前在哪一页。
   所以 reload 在人物页不重载库网格（那会把「改名后停在原地」又变成「刷新到主页面」），
   而是把「数据该重取了」转交给人物页自己的墙：people-page.js 把 ppvWallReload 挂在这里。
   这样人物页的墙与主图库共用同一份筛选态，点一下 chip 两边同步收窄（用户 m01210 要的
   「同一套筛选」就是这么落地的，不是再写一套 chip）。 */
let altPageReload = null;
/* 最近一次 reload 是否真的落地。人物页的接管缝在没有墙可刷新时返回 false（人物列表态）：
   控件改了 state、也有视觉反馈，但可见内容没动 —— 这条状态不该压进历史（见 commitNav，u5-nav P3）。 */
let reloadLanded = true;
function reload(){
  if(state.page !== 'library'){
    /* 接管缝的返回值 = 这次「重取数据」有没有落地；老契约不返回时视为已处理。 */
    reloadLanded = !(typeof altPageReload === 'function') || altPageReload() !== false;
    return;
  }
  reloadLanded = true;
  /* 作废还在飞的那一轮：连点视图/筛选时，上一轮的响应回来会拿旧参数覆盖 state，
     界面就成了「上次的 total + 这次的 view」。加载锁也要一起放开，
     否则新的一轮被 busy 挡在门外，界面停在空白。 */
  state.gen++;
  state.busy = false;
  state.offset = 0; state.done = false; state.order = []; state.ids = new Set(); state.scanned = 0;
  /* total 也是「上一轮结果」：不重置的话 updateCount() 会拿旧 total + 新 order(0) 渲染出
     一个不属于任何视图的数字，请求失败/离线时它就一直留在顶栏。 */
  state.total = 0;
  state.totalBytes = null;
  if(typeof wallClearHost === 'function') wallClearHost(LIBW);
  else{ state.cards.clear(); state.bandEls.clear(); $('#grid').innerHTML = ''; $('#grid').style.height = '0px'; }
  state.items.clear(); state.autoRounds = 0;
  state.groupMeta = new Map(); state.bands = [];
  $('#sentinel').textContent = '';
  /* 选择集同属「上一轮结果集」：order 换了而 sel 不清，selectedIds() 立刻脱节 ——
     浮动条还显示旧「N 项」，批量操作对新结果集无交集则静默 return。 */
  state.sel.clear(); state.focus = null; lastClicked = null; renderSelection();
  /* 旧卡片连同它们的观察目标一起被丢掉，不清掉 observer 会一直持有这些已下线元素的引用。 */
  if(typeof resetTextObserver === 'function') resetTextObserver();
  updateCount(); loadPage();
  updateInspectorIfSummary();
}
function currentNavState(){
  return { page:state.page,
           view:state.view, folder:state.folder, tag:state.tag, ext:state.ext, q:state.q,
           scope:state.scope,
           sort:state.sort, layout:state.layout, zoom:state.zoom, group:state.group,
           f:JSON.parse(JSON.stringify(state.f)),
           ex:JSON.parse(JSON.stringify(state.ex)),
           conditions: state.conditions ? JSON.parse(JSON.stringify(state.conditions)) : null };
}
function commitNav(){
  if(state.restoring) return;
  /* 上一次 reload 没落地（人物列表态下的共享筛选/排序控件）：state 变了但可见内容没动，
     压进历史只会得到一条「回退后无效果」的条目。丢弃这次提交，标志复位（u5-nav P3）。 */
  if(!reloadLanded){ reloadLanded = true; return; }
  state.hist = state.hist.slice(0, state.histIdx + 1);
  state.hist.push(currentNavState());
  state.histIdx = state.hist.length - 1;
  updateNav();
}
function updateNav(){
  $('#navBack').disabled = state.histIdx <= 0;
  $('#navFwd').disabled = state.histIdx >= state.hist.length - 1;
}
function applyNav(s){
  state.restoring = true;
  setPage(s.page === 'people' ? 'people' : 'library');
  state.view = s.view; state.folder = s.folder; state.tag = s.tag; state.ext = s.ext;
  state.q = s.q; state.sort = s.sort; state.layout = s.layout; state.zoom = s.zoom;
  state.scope = s.scope === 'library' ? 'library' : 'view';
  state.f = JSON.parse(JSON.stringify(s.f));
  /* 老历史条目（本次改动之前存的）没有 ex 字段，按空排除态还原 */
  state.ex = s.ex ? JSON.parse(JSON.stringify(s.ex)) : emptyEx();
  state.conditions = s.conditions ? JSON.parse(JSON.stringify(s.conditions)) : null;
  state.group = s.group || null;
  $('#q').value = state.q; $('#sort').value = sortField(state.sort); paintSortDir();
  $('#group').value = state.group || '';
  renderStyle(); renderFilterChips(); renderCondBar(); paintScope();   /* renderStyle 负责把 state.zoom 写回滑杆 */
  syncSidebarActive();   /* 侧栏 active 与 #viewkbd 也要跟着历史一起回退 */
  if(typeof syncToolbarStates === 'function') syncToolbarStates();
  state.restoring = false;
  renderPage();
}
function nav(d){
  const i = state.histIdx + d;
  if(i < 0 || i >= state.hist.length) return;
  state.histIdx = i; applyNav(state.hist[i]); updateNav();
}
/* 这两个按钮原先只有 updateNav 在设 disabled，全项目没人绑 click，鼠标点了没反应
   （只有 Alt+←/→ 能走）。disabled 时浏览器本来就不派发 click，不用另加判断。 */
$('#navBack').onclick = () => nav(-1);
$('#navFwd').onclick = () => nav(1);

/* ==========================================================================
   页面维度（2026-10-07）
   --------------------------------------------------------------------------
   人物管理是一等页面而不是弹层：它要虚拟滚动、要留住滚动位置、要一整套搜索/筛选/排序、
   还要就地改名不跳走 —— 这些弹层都给不了。这一节只管「哪一页在显示」，
   取数据与画界面在 people-page.js；人物页的入口是 enterPeoplePage()。
   它进进退栈（currentNavState/applyNav），所以 Alt+←/→ 能从人物页回到刚才的库视图。
   ========================================================================== */
function setPage(p){
  state.page = (p === 'people') ? 'people' : 'library';
  const people = state.page === 'people';
  const app = $('#app');
  if(app) app.classList.toggle('page-people', people);
  /* 人物页不留第二条工具条：页面的标题与计数就写在库视图原来的位置上
     （#viewTitle / #countTitle），两个页面级动作（扫描人脸 / 清理人脸缓存）
     并进共享的「更多」弹层 #morePop 里的一个分段（#morePeople）。 */
  const vt = $('#viewTitle');
  if(vt){
    if(people) vt.textContent = '人物';
    else if(typeof renderViewTitle === 'function') renderViewTitle();
  }
  const ct = $('#countTitle');
  if(ct){
    /* 人物页里 #countTitle 是扫描进度的播报点（原 #ppStat 的 aria-live 语义搬到这里） */
    ct.setAttribute('aria-live', people ? 'polite' : 'off');
    if(people) ct.textContent = '';
    else if(typeof updateCount === 'function') updateCount();
  }
  const mp = $('#morePeople'); if(mp) mp.hidden = !people;
  const mb = $('#moreBtn');
  if(mb){
    const t = people ? '更多：人物页动作与主题' : '更多：主题与主色';
    mb.title = t; mb.setAttribute('aria-label', t);
  }
  /* 两个弹层都收起来：它们装的是上一页的东西 */
  const sp = $('#sortPop'); if(sp) sp.classList.remove('open');
  const mpop = $('#morePop'); if(mpop) mpop.classList.remove('open');
  if(typeof syncToolbarStates === 'function') syncToolbarStates();
}
/* 进人物页：切页 + 记一步历史 + 画界面。已经在这一页就只重画（等于刷新）。 */
function enterPeoplePage(){
  const first = state.page !== 'people';
  setPage('people');
  if(first) commitNav();
  if(typeof peoplePageRender === 'function') peoplePageRender();
}
/* 回库视图：只切页，不取数据 —— 调用方后面本来就有 setView()/reload() 那一套，
   在这里再 reload 一次就成了两次请求。 */
function leavePeoplePage(){
  if(state.page !== 'people') return;
  setPage('library');
}
/* 按当前页决定画哪一边：历史回放（applyNav）与人物页的显隐都走它。 */
function renderPage(){
  if(state.page === 'people'){
    if(typeof peoplePageRender === 'function') peoplePageRender();
    return;
  }
  reload();
}

/* ==========================================================================
   选择（O(变更可见卡)：彻底告别万级图库单击一次遍历 state.order 10,000 次）
   ========================================================================== */
let lastClicked = null;
function _refreshMountedCards(){
  for(const cid of state.cards.keys()) refreshCard(cid);
}
function selectOnly(id){
  const prevFocus = state.focus;
  const many = state.sel.size > state.cards.size;
  const prevSel = many ? null : Array.from(state.sel);
  state.sel.clear(); state.sel.add(id); state.focus = id; lastClicked = id;
  if(many){
    _refreshMountedCards();
  }else{
    for(let i = 0; i < prevSel.length; i++) if(prevSel[i] !== id) refreshCard(prevSel[i]);
    if(prevFocus && prevFocus !== id) refreshCard(prevFocus);
    refreshCard(id);
  }
  renderSelection(); showInspector(id);
}
function toggleSel(id){
  const prevFocus = state.focus;
  state.sel.has(id) ? state.sel.delete(id) : state.sel.add(id);
  state.focus = id; lastClicked = id;
  if(prevFocus && prevFocus !== id) refreshCard(prevFocus);
  refreshCard(id);
  renderSelection(); state.sel.size===1 ? showInspector(id) : showMulti();
}
function selectRange(id){
  const idxFn = typeof orderIndexOf === 'function' ? orderIndexOf : x => state.order.indexOf(x);
  const a = idxFn(lastClicked ?? id), b = idxFn(id);
  if(a < 0 || b < 0) return selectOnly(id);
  const [s,e] = a < b ? [a,b] : [b,a];
  for(let i=s;i<=e;i++) state.sel.add(state.order[i]);
  state.focus = id;
  _refreshMountedCards();
  renderSelection(); showMulti();
}
function clearSel(){
  if(!state.sel.size) return;
  const many = state.sel.size > state.cards.size;
  const prevSel = many ? null : Array.from(state.sel);
  state.sel.clear();
  if(many) _refreshMountedCards();
  else for(let i = 0; i < prevSel.length; i++) refreshCard(prevSel[i]);
  renderSelection(); showSummary();
}
function renderSelection(){
  const n = state.sel.size;
  $('#floatbar').classList.toggle('show', n > 0);
  const cnt = $('#fsCount');
  if(cnt) cnt.textContent = `${n} 项`;
  /* 浮动条按钮的可用性由 canRun 决定，而 canRun 的 sel:'n' 要看选中数（P1-1）。
     这个函数是「选中集变了」的唯一出口，重建按钮必须挂在这里 —— 只靠 main.js 启动时
     的两次 EBRenderFloatbar() 会把「启动那一刻 sel=0」算出的全灰状态永久固化。 */
  if(typeof EBRenderFloatbar === 'function') EBRenderFloatbar();
}
function selectedIds(){
  const n = state.sel.size;
  if(!n) return [];
  if(n === 1){
    const only = state.sel.values().next().value;
    return state.ids.has(only) ? [only] : [];
  }
  return state.order.filter(id=>state.sel.has(id));
}

