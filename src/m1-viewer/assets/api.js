/* ==========================================================================
   API
   ========================================================================== */
async function api(path, body){
  const opt = body===undefined ? {} : {method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify(body)};
  /* 连不上与「后端回了错」必须分开：服务没起来时 fetch 抛的是 TypeError("Failed to fetch")，
     对用户是一句英文天书，对调用方也没法判断该不该给「重试」。统一在这里翻译成 offline 错误。 */
  let r;
  try{ r = await fetch(path, opt); }
  catch(_){
    const e = new Error('本地服务没有响应（Trove 后端可能已退出）');
    e.code = 'offline'; e.offline = true; throw e;
  }
  let j = null; try{ j = await r.json(); }catch(_){}
  if(!r.ok){ const e = new Error((j&&j.message)||`HTTP ${r.status}`); e.code = j&&j.code; e.status = r.status; throw e; }
  return j;
}

/* ==========================================================================
   库信息 / 侧栏
   ========================================================================== */
async function loadLibrary(){
  const {data} = await api('/api/library');
  /* 切库 / 启动：上一次被关掉的告警不该继续压住新库的状态；条目全换了，颜色缓存必须作废。 */
  bannerDismissed = '';
  clearColorKeyCache();
  applyLibraryData(data, true);
}
/* 库元数据 → 界面。loadLibrary（首屏 / 切库）与 refreshLibraryMeta（写操作后）共用这一份实现，
   避免两条路径更新范围不同（P1-15）：库名、标题、智能文件夹、侧栏计数、告警条、视图计数都在这里。 */
function applyLibraryData(data, rebuildViews){
  state.write = data.write; state.exts = data.exts; state.tags = data.tags; state.folders = data.folders;
  state.smartFolders = data.smartFolders || [];
  state.tagGroups = data.tagGroups || [];
  state.itemCount = +data.itemCount || 0;
  state.unfiledCount = typeof data.unfiledCount === 'number' ? data.unfiledCount : null;
  state.untaggedCount = typeof data.untaggedCount === 'number' ? data.untaggedCount : null;
  state.starCounts = Array.isArray(data.starCounts) ? data.starCounts : null;
  document.title = `Trove · ${data.name}`;   /* 产品名在前：Electron 窗口标题取的就是 document.title */
  $('#libname').textContent = data.name;
  $('#libname').title = data.path + '  ·  Eagle ' + (data.applicationVersion || '?');
  /* Eagle 侧栏：只有 全部/未分类/未标签/缺失/回收站 显示条数；后端已直接给出 O(1) 缓存计数 */
  const vcount = {
    all: data.aliveCount,
    unfiled: state.unfiledCount,
    untagged: state.untaggedCount,
    missing: data.missingCount,
    trash: Math.max(0, data.itemCount - (data.aliveCount ?? data.itemCount)),
  };
  if(rebuildViews){
    $('#views').innerHTML = VIEWS.map(v=>`<li data-view="${v.id}"><span>${v.label}</span><span class="n" data-vc="${v.id}">${vcount[v.id] ?? ''}</span></li>`).join('');
    paintViewIcons();
  }else{
    /* 不重建 #views：重建会把当前视图的高亮和侧栏滚动打回去，刷新计数就够了。 */
    for(const k in vcount){
      const el = document.querySelector(`[data-vc="${k}"]`);
      if(el) el.textContent = vcount[k] ?? '';
    }
  }
  renderFolders(); renderTags(); renderSmartFolders(); fillGroupSelect();
  /* 侧栏「人物」跟着库元数据一起刷新（人脸索引在库外，读不到就整段隐藏）。
     people.js 在本文件之后加载，用 typeof 兜住「元数据比它先到」的情况。 */
  if(typeof renderPeople === 'function') renderPeople();
  /* 只读模式的承诺是「不写库」：--read-only 关掉的是会修改库数据的那批路由
     （server.py 的 _guard_write），库外缓存（人脸索引、快照仓库）按设计仍可写
     （决策 53）。横幅以前写「写入 API 已禁用」，与人物页能改名 / 合并 / 拆分 / 移动
     的实际行为不符（P2-1），这里把边界说清楚。 */
  if(state.write && !state.write.enabled) banner('服务以只读模式启动：不会写入库文件（人脸索引等库外缓存除外）。');
  else if(state.write && state.write.blockedByEagle)
    banner('Eagle 正打开这个库 —— 写入会被守卫拒绝（保护措施：Eagle 的内存状态会覆盖修改）。请先在 Eagle 里切走或退出 Eagle。');
  /* 库结构提示（N-8）：Eagle 换大版本或第三方工具写的库，某些字段的形状可能和我们的
     假设不同（例如 folders 写成对象）。这类库照样能读，但用户得知道哪些地方已按空处理。
     排在两条写入告警之后：那两条更要紧，同一条告警条只能显示一句话。 */
  else {
    const notes = data.compatNotes || [];
    banner(notes.length
      ? ('库结构提示：' + notes[0] + (notes.length > 1 ? ('（另有 ' + (notes.length - 1) + ' 条）') : ''))
      : '');
  }
  if(rebuildViews) setView(state.view, true);
  fillViewCounts();
}
function renderFolders(){
  const all = state.folders || [];
  const q = (FOLDER_FILTER || '').trim().toLowerCase();
  let list = all;
  if (q){
    /* 命中项 + 它的祖先链一起留下，否则树会被拦腰切断 */
    const keep = new Set();
    for (let i = 0; i < all.length; i++){
      if (String(all[i].name || '').toLowerCase().indexOf(q) < 0) continue;
      keep.add(all[i].id);
      let d = all[i].depth;
      for (let j = i - 1; j >= 0 && d > 0; j--){
        if (all[j].depth < d){ keep.add(all[j].id); d = all[j].depth; }
      }
    }
    list = all.filter(f => keep.has(f.id));
  }
  const nf = all.length;
  $('#foldersTitle').textContent = '文件夹' + (nf ? ' (' + nf + ')' : '');
  let hideBelow = -1;
  const rows = [];
  const hasAnyKids = list.some((f, idx) => (idx + 1 < list.length) && list[idx + 1].depth > f.depth);
  for (let i = 0; i < list.length; i++){
    const f = list[i];
    if (hideBelow >= 0 && f.depth > hideBelow) continue;
    hideBelow = -1;
    const hasKids = (i + 1 < list.length) && list[i + 1].depth > f.depth;
    const folded = !q && hasKids && FOLDED_FOLDERS.has(f.id);   // 筛选时一律展开，免得命中项藏在折叠里
    const arrow = hasKids
      ? '<b class="farr' + (folded ? ' folded' : '') + '" data-farr="' + esc(f.id) + '">' + ICON.chevRight + '</b>'
      : (hasAnyKids ? '<b class="farr"></b>' : '');
    const indent = hasAnyKids ? (8 + f.depth * 14) : 12;
    rows.push('<li data-folder="' + esc(f.id) + '" draggable="true" style="padding-inline-start:' + indent + 'px" title="' + esc(f.name) + '">' + arrow + TICO.folder + '<span>' + esc(f.name) + '</span>' + (f.own ? '<span class="n">' + f.count + '</span>' : '') + '</li>');
    if (folded) hideBelow = f.depth;
  }
  $('#folders').innerHTML = rows.join('') || '<li class="side-empty">' + (q ? '无匹配' : '（无）') + '</li>';
}
function renderTags(){
  const tags = state.tags || [];
  const nt = tags.length;
  const tt = $('#tagsTitle');
  if(tt) tt.textContent = '标签' + (nt ? ' (' + nt + ')' : '');
  const tagMap = new Map();
  const tagObjMap = new Map();
  for(const t of tags){
    const k = String(t.name).toLowerCase();
    tagMap.set(k, String(t.name));
    tagObjMap.set(k, t);
  }
  const active = tagGroupMatch(state.conditions, tagMap);
  const used = new Set();
  const out = [];
  for(const g of (state.tagGroups || [])){
    const names = tagGroupVisible(g, tagMap);
    if(!names.length) continue;
    const members = [];
    for(const n of names){
      const k = n.toLowerCase();
      const obj = tagObjMap.get(k);
      if(!obj) continue;
      used.add(k);
      members.push(obj);
    }
    if(!members.length) continue;
    out.push('<li class="tgg' + (active === g.id ? ' active' : '') + '" data-taggroup="' + esc(g.id) + '" title="' + esc(g.name) + '">' + TICO.folder + '<span>' + esc(g.name) + '</span>' + (g.color ? '<i class="tgdot" style="--tgc:' + esc(g.color) + '"></i>' : '') + '<span class="n">' + members.length + '</span></li>');
    for(const t of members)
      out.push('<li class="intg" data-tag="' + esc(t.name) + '" title="' + esc(t.name) + '">' + TICO.tag + '<span>' + esc(t.name) + '</span><span class="n">' + t.count + '</span></li>');
  }
  for(const t of tags){
    if(used.has(String(t.name).toLowerCase())) continue;
    out.push('<li data-tag="' + esc(t.name) + '" title="' + esc(t.name) + '">' + TICO.tag + '<span>' + esc(t.name) + '</span><span class="n">' + t.count + '</span></li>');
  }
  $('#tags').innerHTML = out.join('') || '<li class="side-empty">（无）</li>';
  applyTagsFold();
}
/* 标签区折叠：Eagle 侧栏只有「标签管理」入口，不铺整张标签表。
   默认折叠，点分区标题展开，展开状态记进偏好。 */
function applyTagsFold(){
  const ul = $('#tags'), sec = $('#tagsSect');
  if(!ul || !sec) return;
  const fold = TAGS_FOLD && !state.tag && !tagGroupMatch(state.conditions);   // 标签/分组筛选激活时强制展开
  ul.style.display = fold ? 'none' : '';
  sec.classList.toggle('folded', fold);
}
function toggleTagsFold(){
  TAGS_FOLD = !TAGS_FOLD;
  applyTagsFold();
  savePrefs();
}

/* ===== 标签分组（Eagle 3.5.8）===== */
function tagGroupVisible(g, tagMap){
  const have = tagMap || new Map((state.tags||[]).map(t => [String(t.name).toLowerCase(), String(t.name)]));
  const seen = new Set(), names = [];
  for(const n of (g && g.tags) || []){
    const k = String(n).toLowerCase();
    if(!have.has(k) || seen.has(k)) continue;
    seen.add(k); names.push(have.get(k));
  }
  return names;
}
function tagGroupCond(g){
  return [{match:'AND', boolean:'TRUE', rules:[{property:'tags', method:'union', value:tagGroupVisible(g)}]}];
}
function condTagUnion(conds){
  if(!Array.isArray(conds) || conds.length !== 1) return null;
  const g = conds[0];
  if(!g || !Array.isArray(g.rules) || g.rules.length !== 1) return null;
  const r = g.rules[0];
  if(!r || r.property !== 'tags' || r.method !== 'union' || !Array.isArray(r.value)) return null;
  return r.value.map(v => String(v));
}
function tagGroupMatch(conds, tagMap){
  const names = condTagUnion(conds);
  if(!names || !names.length) return null;
  const key = a => a.map(n => String(n).toLowerCase()).sort().join('\u0001');
  const k = key(names);
  const have = tagMap || new Map((state.tags||[]).map(t => [String(t.name).toLowerCase(), String(t.name)]));
  for(const g of (state.tagGroups || [])){
    const vis = tagGroupVisible(g, have);
    if(vis.length && key(vis) === k) return g.id;
  }
  return null;
}
function tagGroupView(gid){
  const g = (state.tagGroups || []).find(x => x.id === gid); if(!g) return;
  if(tagGroupMatch(state.conditions) === gid){
    state.conditions = null;                 // 再点一次 = 取消组筛选
  }else{
    state.tag = null;                        // 标签筛选与分组筛选互斥，一次只留一个指示器
    state.conditions = tagGroupCond(g);
  }
  renderTags(); renderFilterChips(); renderCondBar(); reload(); commitNav();
}
/* 分组下拉：键名和中文名都从服务端 /api/groups 来，前端不写死一张表。
   分组是锦上添花的功能，接口不通就静默保持「不分组」，不要打扰用户。 */
async function fillGroupSelect(){
  const sel = $('#group'); if(!sel) return;
  try{
    const {data} = await api('/api/groups');
    sel.innerHTML = '<option value="">不分组</option>' +
      (data.groups||[]).map(g=>`<option value="${esc(g.key)}">按${esc(g.label)}分组</option>`).join('');
    sel.value = state.group || '';
  }catch(e){ /* 保持原样 */ }
}
/* 智能文件夹：Eagle 存在 metadata.json 的 smartFolders，条件由服务端翻译成查询 token */
function renderSmartFolders(){
  const ns = (state.smartFolders||[]).length;
  $('#sfTitle').textContent = '智能文件夹' + (ns ? ' (' + ns + ')' : '');
  $('#smartfolders').innerHTML = (state.smartFolders||[]).map(s=>
    `<li data-sf="${esc(s.id)}" title="${esc(s.name)}">${TICO.funnel}<span>${esc(s.name)}</span></li>`).join('');
}
/* 侧栏视图计数：优先直接用 /api/library 返回的 O(1) 缓存计数（零 HTTP 请求），仅在旧后端缺失字段时并行兜底 */
async function fillViewCounts(){
  const jobs = [];
  if(state.unfiledCount == null) jobs.push(['unfiled', {unfiled:1}]);
  if(state.untaggedCount == null) jobs.push(['untagged', {untagged:1}]);
  if(!jobs.length) return;
  await Promise.all(jobs.map(async ([view, extra]) => {
    try{
      const p = new URLSearchParams({limit:'1', ...extra});
      const {data} = await api('/api/items?'+p);
      const el = document.querySelector(`[data-vc="${view}"]`);
      if(el) el.textContent = data.total;
    }catch(_){}
  }));
}
/* 告警条的显隐由「当前文本是否被用户关掉」决定。关闭针对的是这一条内容，不是永久静音：
   后续状态更新产生不同的告警文本时仍然要重新显示，所以只记住被关掉的那一条文本。
   刻意不落 localStorage —— 告警描述的是本次运行时的库状态（只读启动、Eagle 占着库），
   跨会话记住会造成「明明有问题却不提示」。 */
let bannerDismissed = '';
function banner(text){
  const b = $('#banner');
  const t = text || '';
  $('#bannerText').textContent = t;
  b.classList.toggle('show', !!t && t !== bannerDismissed);
}
function dismissBanner(){
  bannerDismissed = $('#bannerText').textContent || '';
  $('#banner').classList.remove('show');
}
/* 关闭按钮的绑定就地写在这里：事件绑定集中在 main.js，但该文件归其他批次、本批次不能改。
   脚本都在 </body> 前加载，此处 DOM 已就绪；取不到就跳过，不要抛异常。 */
(() => { const b = $('#bannerClose'); if(b) b.onclick = dismissBanner; })();
/* 返回 Promise：调用方有 5 处 await，原来全部空转（P1-15）。
   更新范围走 applyLibraryData，与 loadLibrary 同一份实现（只是不重建 #views、不重设视图）。 */
function refreshLibraryMeta(){
  return api('/api/library').then(({data})=>{
    _folderTree = null;                 // 文件夹可能变了，拖拽用的树缓存作废
    applyLibraryData(data, false);
  }).catch(()=>{});
}

/* ==========================================================================
   查询：自由词 + 筛选条件 → 后端查询语法（空格分隔 AND）
   ========================================================================== */
function advTokens(){
  const a = state.f.adv, out = [];
  if(a.wMin)    out.push('w>='+a.wMin);
  if(a.hMin)    out.push('h>='+a.hMin);
  if(a.pxMin)   out.push('px>='+a.pxMin+'M');
  if(a.sizeMin) out.push('size>='+a.sizeMin+'MB');
  if(a.sizeMax) out.push('size<='+a.sizeMax+'MB');
  /* 时间维度（A1-1）：后端 eagle_library.parse_date_value 认 2026 / 2026-06 / 2026-06-05 /
     今天 / 昨天 / 本周 / 本月 / 今年 / 7d / 2w / 3m / 1y；面板里给的是 YYYY-MM-DD。 */
  if(a.dateFrom) out.push('btime>='+a.dateFrom);
  if(a.dateTo)   out.push('btime<='+a.dateTo);
  return out;
}
function filterTokens(){
  const f = state.f, out = [];
  if(f.star != null) out.push(f.star === 0 ? 'star<1' : 'star>='+f.star);
  out.push(...advTokens());
  return out;
}
/* 排除记号（右键排除）：只读 state.ex —— 同一维度要么在包含侧要么在排除侧，
   后端 eagle_library.FILTER_RE 的 != 运算符就是给它用的。颜色/形状是纯前端维度，不走这里。 */
function excludeTokens(){
  const ex = state.ex, out = [];
  if(ex.tag)    out.push('tag!=' + qTokenValue(ex.tag));
  if(ex.folder) out.push('folder!=' + qTokenValue(ex.folder));
  if(ex.ext)    out.push('ext!=' + qTokenValue(ex.ext));
  if(ex.star != null) out.push('star!=' + ex.star);
  (ex.people || []).forEach(p => out.push('person!=' + qTokenValue(p)));
  return out;
}
/* 记号里的值：带空格时用双引号包住（后端 query 的切词器认引号），
   否则「排除 我的 标签」会被切成两个记号，一个错值 + 一个自由词。引号在值里无法表示。 */
function qTokenValue(v){
  const s = String(v == null ? '' : v).replace(/"/g, '');
  return /\s/.test(s) ? '"' + s + '"' : s;
}
function buildQuery(){
  return [state.q, ...filterTokens(), ...excludeTokens()].filter(Boolean).join(' ');
}
function viewOf(){ return VIEWS.find(x=>x.id===state.view) || {}; }
function buildParams(offset, limit){
  const v = viewOf();
  /* 搜索范围（3.6.13）：全库范围下丢掉一切「在哪看」的参数（视图、文件夹、标签、智能文件夹），
     只留「筛什么」（q / 格式 / 条件树）与排列方式。回收站、缺失、未分类这些视图派生标记
     同样要丢 —— 否则「全库搜索」会被当前视图悄悄裁掉一半结果，而界面还在说全库。
     格式（ext）留在原地：它是格式筛选 chip，不是导航位置。 */
  const lib = state.scope === 'library';
  const p = new URLSearchParams({offset:String(offset), limit:String(limit), sort:state.sort});
  const q = buildQuery(); if(q) p.set('q', q);
  if(state.folder && !lib) p.set('folder', state.folder);
  if(state.tag && !lib) p.set('tag', state.tag);
  if(state.ext) p.set('ext', state.ext);
  if(state.sf && !lib) p.set('sf', state.sf);
  if(state.conditions && state.conditions.length) p.set('conditions', JSON.stringify(state.conditions));
  if(state.group) p.set('group', state.group);
  if(v.untagged && !lib) p.set('untagged','1');
  if(v.unfiled && !lib) p.set('unfiled','1');
  // 回收站视图：让后端直接只返回已删除条目，total 才是回收站条数（13），
  // 而不是全库 1520；否则首屏只拉一页、还只捡到其中 8 条。
  if(v.deleted && !lib){ p.set('includeDeleted','1'); p.set('deletedOnly','1'); }
  if(v.missing && !lib) p.set('missing','1');
  /* 随机模式：rand = 打散半径（0-100），seed 决定这一批。服务端拿全池打散后再按 offset/limit 切片，
     所以随机视图的 limit 就是「数量」（RAND_ALL 时取服务端上限，一次拿完）。 */
  if(v.shuffle && !lib){ p.set('rand', String(state.rand.spread)); p.set('seed', String(state.rand.seed)); }
  return p;
}
function hasClientFilter(){
  const f = state.f, ex = state.ex;
  return f.colors.length > 0 || f.shapes.length > 0 || ex.colors.length > 0 || ex.shapes.length > 0;
}
/* 前端过滤：颜色（palette[0] 分桶）与形状（宽高比分档）。
   包含与排除同维度互斥，所以两侧都能直接判：命中排除侧的一律剔除。 */
function clientOk(it){
  const f = state.f, ex = state.ex;
  if(f.shapes.length && !f.shapes.includes(shapeOf(it))) return false;
  if(f.colors.length && !f.colors.includes(colorKey(it))) return false;
  if(ex.shapes.length && ex.shapes.includes(shapeOf(it))) return false;
  if(ex.colors.length && ex.colors.includes(colorKey(it))) return false;
  return true;
}
/* 形状分档：与后端 eagle_types.py:122-136 的 shape_of 同一套判定（含 unknown）。 */
function shapeOf(it){
  const w = +it.width || 0, h = +it.height || 0;
  if(w <= 0 || h <= 0) return 'unknown';
  if(w / h >= SHAPE_RATIO) return 'panoramic-landscape';
  if(h / w >= SHAPE_RATIO) return 'panoramic-portrait';
  if(w > h) return 'landscape';
  if(h > w) return 'portrait';
  return 'square';
}
/* palette[0] → 颜色桶：与后端 eagle_types.py:239-272 同一套算法
   （灰阶看 RGB 通道跨度，彩色看色相分档），桶名同为 COLOR_BUCKETS。 */
const colorKeyCache = new Map();
/* 失效入口：切库（loadLibrary）与写入后（inspector.js 的 write）调用。 */
function clearColorKeyCache(){ colorKeyCache.clear(); }
function colorKey(it){
  if(colorKeyCache.has(it.id)) return colorKeyCache.get(it.id);
  const key = colorBucketOf(it.palette);
  /* 只缓存「条目真实 palette」算出的结果：main.js:473 会拿检查器里的预设色块造一个
     {id, palette} 临时对象调进来，那种结果留在缓存里会永久改错这条条目的颜色（P1-14）；
     palette 缺失（none）的条目也不缓存，免得后端补上主色后前端还在用旧值（P2-80）。 */
  if(key !== 'none' && it.ext !== undefined && it.name !== undefined) colorKeyCache.set(it.id, key);
  return key;
}
function colorBucketOf(p){
  if(!Array.isArray(p) || p.length < 3 || !p.every(v => typeof v === 'number')) return 'none';
  const [r,g,b] = p;      // 不做取整：后端 color_bucket_of_rgb 直接拿原值比较，取整会在边界上分叉
  const mx = Math.max(r,g,b), mn = Math.min(r,g,b);
  if(mx - mn <= GRAY_SPAN) return mx < DARK_MAX ? 'black' : (mx > LIGHT_MIN ? 'white' : 'gray');
  const h = hueOf(r,g,b);
  if(h < 15 || h >= 345) return 'red';
  for(const [name, upper] of HUE_BUCKETS) if(h < upper) return name;
  return 'magenta';
}
function hueOf(r,g,b){
  const mx = Math.max(r,g,b), mn = Math.min(r,g,b), d = mx - mn;
  if(d <= 0) return 0;
  /* Python 的 % 对负数返回正数、JS 的不是 —— 这里要与后端 hue_of 逐位一致。 */
  const h = mx === r ? 60 * ((((g - b) / d) % 6 + 6) % 6)
          : mx === g ? 60 * ((b - r) / d + 2)
          : 60 * ((r - g) / d + 4);
  return (h % 360 + 360) % 360;
}
/* 视图自身的语义过滤（回收站视图只留 isDeleted 的条目） */
function filterForView(items){
  const v = viewOf();
  let out = items;
  if(v.deleted) out = out.filter(it=>it.isDeleted);
  return out;
}

