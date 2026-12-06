/* ==========================================================================
   people.js —— 人物数据层 + 侧栏「人物」段
   --------------------------------------------------------------------------
   界面搬去了 people-page.js（#peopleView，一等页面）。这里只剩两件事：
     1) 「按某人筛选」——把 state.conditions 设成一条 person 规则，与手工在条件
        构建器里选「人物」完全等价（renderCondBar / reload / commitNav 同一条路径）。
     2) 侧栏那一段（标题计数 + 头像行 + 折叠态），以及给人物页用的就地补丁入口
        ppSidePatch()：人物页改完名只改这一行，不再整段重建。
   数据全部来自 /api/face/*（人脸索引落在**库外**，这里一个字节都不写库）。
   经典 <script>（非 ES module），依赖 state.js / api.js / nav.js / main.js 的 toast。
   ========================================================================== */

/* 人物条件与条件构建器同形状：多组 AND、组内 AND、单组 boolean=TRUE。
   value 用**标签**（_people 里存的就是标签），method=intersection 表示「包含任一个」。 */
function ppCondition(label){
  return [{match:'AND', boolean:'TRUE',
           rules:[{property:'person', method:'intersection', value:[label]}]}];
}
/* 在人物页上点「筛选」/双击一行时，先回库视图再筛 —— 否则条件设好了，
   人还站在人物页上，主区根本没在显示。 */
function ppView(label){
  if(typeof leavePeoplePage === 'function') leavePeoplePage();
  /* 包含与排除互斥（对齐筛选面板里的左右键）：按此人筛选时，先把同一个人的排除撤掉 */
  if(state.ex.people.includes(label)) state.ex.people = state.ex.people.filter(x => x !== label);
  state.conditions = ppCondition(label);
  closeDlg(); renderCondBar(); reload(); commitNav();
  toast('已筛选：' + label);
}

/* 改名 / 合并 / 拆分 / 扫完 / 清缓存之后，左栏「人物」和工具栏上的计数都得跟着变：
   它们由 applyLibraryData 里的 renderPeople() 画，而 reload()（nav.js:198）只重载网格，
   根本不会走到那里 —— 于是左栏留着旧名字。点那行筛的是旧标签，主区直接 0 项。
   这里走 refreshLibraryMeta()（与写操作 postOp 完全同一条路径），不另开刷新逻辑。 */
async function ppSyncSide(){
  if(typeof refreshLibraryMeta === 'function') await refreshLibraryMeta();
  else if(typeof renderPeople === 'function') await renderPeople();
  if(typeof paintPeopleBtn === 'function') await paintPeopleBtn();
}
/* 正在生效的 person 条件还指着旧标签时（改名/合并后），就地换成新标签，
   否则主区会因为「按一个已经不存在的名字筛」变成 0 项。 */
function ppRetarget(oldLabel, newLabel){
  if(!state.conditions || !oldLabel || !newLabel || oldLabel === newLabel) return false;
  let hit = false;
  for(const g of state.conditions){
    for(const r of (g.rules || [])){
      if(r.property !== 'person') continue;
      const v = Array.isArray(r.value) ? r.value : [r.value];
      const i = v.indexOf(oldLabel);
      if(i >= 0){ v[i] = newLabel; r.value = v; hit = true; }
    }
  }
  if(hit && typeof renderCondBar === 'function') renderCondBar();
  return hit;
}

/* 右键排除某人：与「按某人筛选」（ppView → conditions 里一条 person 规则）互斥 ——
   排除同一个人时先把指向 TA 的那条包含规则摘掉，否则「既筛又排」必然是 0 项。
   排除本身走 state.ex.people → person!= 记号（api.js excludeTokens），条件树不动。 */
function ppExclude(label){
  if(typeof leavePeoplePage === 'function') leavePeoplePage();
  const ex = state.ex;
  if(ex.people.includes(label)){
    ex.people = ex.people.filter(x => x !== label);
    toast('已取消排除：' + label);
  }else{
    ex.people = ex.people.concat(label);
    ppDropPersonCondition(label);
    toast('已排除：' + label);
  }
  renderFilterChips(); renderCondBar(); reload(); commitNav();
}
/* 摘掉包含侧指着这个人的 person 规则：同一条规则里还有别人时只摘这一个值，
   组里规则被摘空就把整组去掉（与 ppRetarget 就地改写同一处条件树）。 */
function ppDropPersonCondition(label){
  if(!state.conditions || !state.conditions.length) return false;
  let hit = false;
  const keep = [];
  for(const g of state.conditions){
    const rules = [];
    for(const r of (g.rules || [])){
      if(r.property !== 'person'){ rules.push(r); continue; }
      const v = Array.isArray(r.value) ? r.value : [r.value];
      if(v.indexOf(label) < 0){ rules.push(r); continue; }
      hit = true;
      const rest = v.filter(x => x !== label);
      if(rest.length) rules.push(Object.assign({}, r, {value: rest}));
    }
    if(rules.length) keep.push(Object.assign({}, g, {rules}));
  }
  if(hit) state.conditions = keep.length ? keep : null;
  return hit;
}

/* ---- 侧栏「人物」----------------------------------------------------------
   一行一个真人脸缩略图 + 张数。点一行 = ppView(label)，把该人物作为条件筛进主视图。
   索引未就绪（没装运行时 / 没模型 / 没缓存）时整段隐藏，不留一个空标题。
   人物可能上千个（怨那 1418）：这里有三道闸，别让每次库元数据刷新都重建一遍 ——
     ① 列表内容没变就不动 DOM（签名比对；applyLibraryData 每次写操作都会调到这里）；
     ② 没有封面的行不发请求（以前不判 hasCrop，1418 个 404 破图）；
     ③ 段折叠着的时候只更新标题计数，不重建列表（反正看不见）。 */
const PEOPLE_SIDE_LIMIT = 120;
let PEOPLE_LIST = [];
let PEOPLE_SIG = '';
let PEOPLE_EXPANDED = false;
function applyPeopleFold(){
  const ul = $('#people'), sect = $('#peopleSect');
  if(ul) ul.style.display = PEOPLE_FOLD ? 'none' : '';
  if(sect) sect.classList.toggle('folded', PEOPLE_FOLD);
}
function togglePeopleFold(){
  PEOPLE_FOLD = !PEOPLE_FOLD;
  applyPeopleFold();
  savePrefs();
  if(!PEOPLE_FOLD && !PEOPLE_LIST.length) renderPeople();   /* 折起来时可能一直没画过 */
}
function peopleRowHTML(p){
  const name = p.name || p.label;
  const face = p.hasCrop
    ? '<img class="pface" src="/api/face/crop/' + encodeURIComponent(p.id) + '" alt="" loading="lazy">'
    : '<span class="pface pph">人</span>';
  return '<li class="person" data-person="' + esc(p.label) + '" title="'
    + esc(name + ' · ' + p.items + ' 张 · ' + p.faces + ' 张脸') + '">'
    + face + '<span>' + esc(name) + '</span><span class="n">' + p.items + '</span></li>';
}
function peopleSig(list){
  const a = [];
  for(const p of list) a.push(p.id + ':' + (p.name || '') + ':' + p.items + ':' + (p.hasCrop ? 1 : 0));
  return a.join('|');
}
function _paintPeopleList(ul, list, listErr){
  if(listErr){
    ul.innerHTML = '<li class="person none side-empty"><span>人物清单读取失败，稍后重试</span></li>';
    return;
  }
  if(!list.length){
    ul.innerHTML = '<li class="person none side-empty"><span>还没识别到人脸，点右侧按钮扫描</span></li>';
    return;
  }
  const sliced = (!PEOPLE_EXPANDED && list.length > PEOPLE_SIDE_LIMIT)
    ? list.slice(0, PEOPLE_SIDE_LIMIT) : list;
  let html = sliced.map(peopleRowHTML).join('');
  if(sliced.length < list.length){
    html += '<li class="person more" data-people-more="1" title="展开全部人物列表"><span class="pface pph">+</span><span>显示全部 ' + list.length + ' 人</span></li>';
  }
  ul.innerHTML = html;
}
async function renderPeople(){
  const ul = $('#people'), sect = $('#peopleSect'), title = $('#peopleTitle');
  if(!ul) return;
  const [stRes, listRes] = await Promise.all([
    api('/api/face/status').catch(e => { console.warn('people: 读取 /api/face/status 失败', e); return null; }),
    api('/api/face/people').catch(e => { console.warn('people: 读取 /api/face/people 失败', e); return {_err: true}; }),
  ]);
  const st = stRes ? stRes.data : null;
  const listErr = !!(listRes && listRes._err);
  const list = (!listErr && listRes && listRes.data && listRes.data.people) || [];
  /* 是否隐藏只看「索引在不在」：available 表示运行时能力，索引可能仍在（eagle_face.py:373-374
     明确两者是两件事）。st.index 为 null 表示索引文件不在/读不出来（eagle_face.py:390）。 */
  const hasIndex = !!(st && st.index) || list.length > 0 || listErr;
  if(!hasIndex){ if(sect) sect.style.display = 'none'; ul.innerHTML = ''; PEOPLE_LIST = []; PEOPLE_SIG = ''; return; }
  if(sect) sect.style.display = '';
  const n = (((st && st.index) || {}).counts || {}).people || list.length;
  if(title) title.textContent = n ? ('人物 · ' + n + ' 人') : '人物';
  const sig = peopleSig(list);
  PEOPLE_LIST = list;
  if(sig === PEOPLE_SIG && ul.childElementCount){ applyPeopleFold(); return; }
  PEOPLE_SIG = sig;
  if(PEOPLE_FOLD){ applyPeopleFold(); return; }   /* 折叠着：等展开时再画 */
  _paintPeopleList(ul, list, listErr);
  applyPeopleFold();   /* 渲染完再套折叠态：可用性可能刚变（切库 / 扫描完成后） */
}
/* 人物页改完名只动这一行：不重建列表、不重发 1418 个缩略图请求。 */
function ppSidePatch(p, oldLabel){
  const ul = $('#people'); if(!ul || !p) return;
  const li = ul.querySelector('li[data-person="' + (window.CSS && CSS.escape ? CSS.escape(oldLabel) : oldLabel) + '"]');
  if(!li) return;
  li.dataset.person = p.label;
  const name = p.name || p.label;
  const sp = li.querySelector('span:not(.pface):not(.n)');
  if(sp) sp.textContent = name;
  const cnt = li.querySelector('.n');
  if(cnt) cnt.textContent = p.items;
  li.title = name + ' · ' + p.items + ' 张 · ' + p.faces + ' 张脸';
  const img = li.querySelector('img.pface'), ph = li.querySelector('.pph');
  if(p.hasCrop && !img){
    const i = document.createElement('img');
    i.className = 'pface'; i.alt = ''; i.loading = 'lazy';
    i.src = '/api/face/crop/' + encodeURIComponent(p.id);
    if(ph) ph.replaceWith(i); else li.insertBefore(i, li.firstChild);
  }
  PEOPLE_SIG = '';   /* 下次库元数据刷新时按新数据重算 */
}
$('#people').onclick = e => {
  const more = e.target.closest('li[data-people-more]');
  if(more){ PEOPLE_EXPANDED = true; _paintPeopleList($('#people'), PEOPLE_LIST, false); return; }
  const li = e.target.closest('li[data-person]');
  if(li) ppView(li.dataset.person);
};
/* 侧栏右键 = 排除此人（与左键「按此人筛选」成对；人物页里的右键走同一条 ppExclude） */
$('#people').oncontextmenu = e => {
  const li = e.target.closest('li[data-person]'); if(!li) return;
  e.preventDefault();
  ppExclude(li.dataset.person);
};
$('#peopleManage').onclick = e => { e.stopPropagation(); enterPeoplePage(); };
$('#peopleSect').onclick = togglePeopleFold;   /* 点标题折叠/展开（管理按钮不会冒泡到这里） */
