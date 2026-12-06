/* theme.js — 主题与偏好：主题/主色切换、布局与缩放档、排序方向、侧栏图标，localStorage 持久化。 */

/* 布局图标：瀑布流 / 自适应 / 网格 / 列表。Eagle 用 ic-layout-{pinterest,justified,grid,list}
   四张图区分「瀑布流」和「等高自适应」，我们以前两个都画成一样的方块，看不出区别。 */
const LAYOUT_ICON = {masonry:'pinterest', justified:'justified', grid:'grid', list:'list'};
function renderStyle(){
  const L = LAYOUTS.find(x=>x.id===state.layout) || LAYOUTS[0];
  $('#layoutIcon').innerHTML = ICON[LAYOUT_ICON[L.id]];
  $('#layoutName').textContent = L.label;
  /* 缩放控件与 state 同步：范围 / 步长也在这里写回，HTML 里的属性只是首帧前的初始值。
     （原来这里还把目标列宽写成 documentElement 的 --card，全项目没有任何读取方，随离散档位一起删。） */
  const z = $('#zoom');
  z.min = ZOOM_MIN; z.max = ZOOM_MAX; z.step = ZOOM_STEP; z.value = state.zoom;
  const pct = Math.max(0, Math.min(100, ((state.zoom - ZOOM_MIN) / (ZOOM_MAX - ZOOM_MIN)) * 100));
  z.style.setProperty('--zoom-pct', pct.toFixed(1) + '%');
  if(typeof syncZoomLens === 'function') syncZoomLens();
}
/* ---- 主题 / 主色：只改 token，组件自动跟随（Eagle 的 theme 分区同样是「暗色 + 主色」） ---- */
/* 主色两套值必须与 tokens.css 的 --accent 成对一致：暗色系 #3297FF（:root）、
   亮色系 #0072EF（body[data-theme=light|lightgray]）。applyAccent() 会把选中的主色写成
   body 的内联样式，内联优先级高于主题块 —— 值一旦对不上，就会把 CSS 里的对标色盖回旧值
   （此前 hex 还是 #3D82F6，实测 computed --accent 正是这个旧值，而 documentElement 上是 CSS 的 #3297FF）。
   hover/hoverLight 与 text/textLight 同理：tokens.css 里这两对值只对应蓝色（:34/:46 暗、:219/:224 亮），
   applyAccent() 不跟着写，选非蓝主色时 hover 的按钮与十余处选中态文字就回落到蓝色。blue 四项沿用
   tokens.css 现有值，其余四色按同一档位派生（hover 提亮 5% / 9%，text 暗色向白混 72%、亮色向黑混 10%）。 */
const ACCENTS = [
  {id:'blue',   name:'蓝', hex:'#3B9BFF', light:'#0055FF', hover:'#5CA9FF', hoverLight:'#1E6BFF', text:'#CFE4FF', textLight:'#0044CC'},
  {id:'purple', name:'紫', hex:'#8B5CF6', light:'#7C4DEF', hover:'#9C74F7', hoverLight:'#9B77F3', text:'#DFD1FC', textLight:'#7045D7'},
  {id:'green',  name:'绿', hex:'#31A76C', light:'#10B981', hover:'#37BB79', hoverLight:'#059669', text:'#C5E6D6', textLight:'#047857'},
  {id:'orange', name:'橙', hex:'#E08A2D', light:'#D07E1E', hover:'#E39643', hoverLight:'#E39539', text:'#F6DEC4', textLight:'#BB711B'},
  {id:'pink',   name:'粉', hex:'#E0559A', light:'#D14A8E', hover:'#E46BA7', hoverLight:'#DA6FA5', text:'#F6CFE3', textLight:'#BC4380'},
];
/* 六套主题与 tokens.css 的覆盖块一一对应（dark 由 :root 承担）。light 字段用来分叉主色、
   图标等明暗相关逻辑 —— 亮色系有 light / lightgray 两套，不能再用 THEME === 'light' 判断。 */
const THEMES = [
  {id:'dark',      name:'深色', light:false},
  {id:'gray',      name:'深灰', light:false},
  {id:'blue',      name:'深蓝', light:false},
  {id:'purple',    name:'深紫', light:false},
  {id:'light',     name:'浅色', light:true},
  {id:'lightgray', name:'浅灰', light:true},
];
const THEME_IDS = THEMES.map(t => t.id);
const themeMeta = id => THEMES.find(t => t.id === id) || THEMES[0];
const isLightTheme = id => themeMeta(id).light;
/* 图标只有两套：亮色系太阳、暗色系月亮（六套主题差在配色，不在图标语义） */
const THEME_ICON = {
  light: '<circle cx="12" cy="12" r="4.2"/><path d="M12 2.5v2.2M12 19.3v2.2M2.5 12h2.2M19.3 12h2.2M5.2 5.2l1.6 1.6M17.2 17.2l1.6 1.6M18.8 5.2l-1.6 1.6M6.8 17.2l-1.6 1.6"/>',
  dark: '<path d="M20 14.5A8.5 8.5 0 1 1 9.5 4a7 7 0 0 0 10.5 10.5z"/>',
};
let THEME = 'light', ACCENT = 0;
let TAGS_FOLD = false;                    // 标签分区是否折叠（默认展开：标签是绝大多数库里唯一整理过的一维，折起来等于侧栏没有内容入口）
let PEOPLE_FOLD = false;                  // 人物分区是否折叠（默认展开：这是本轮新增的一等入口）
let FOLDED_FOLDERS = new Set();           // 已折叠的文件夹 id
let FOLDER_FILTER = '';                   // 侧栏文件夹筛选词（只影响显示，不持久化）
/* 卡片信息项 / 间距的规范化：脏值一律回退默认，不写迁移表（与 main.js 的启动恢复块同一条口径）。
   信息项取交集 —— 只保留表里还认得的 key，顺序一律沿用 INFO_ITEMS 的表内顺序（顺序即优先级，
   渲染顺序必须稳定，不能让 localStorage 里的排列决定界面）。 */
function clampGap(id, v){
  const d = GAPS.find(g => g.id === id); if(!d) return 0;
  const n = Number(v);
  if(!Number.isFinite(n)) return d.def;
  return clamp(Math.round(n / d.step) * d.step, d.min, d.max);
}
function cardInfoFrom(v){
  const o = (v && typeof v === 'object') ? v : {};
  return {
    name: typeof o.name === 'boolean' ? o.name : CARD_INFO_DEF.name,
    nameLines: Number.isInteger(o.nameLines) ? clamp(o.nameLines, 1, NAME_LINES_MAX) : CARD_INFO_DEF.nameLines,
    items: Array.isArray(o.items) ? INFO_KEYS.filter(k => o.items.indexOf(k) >= 0) : CARD_INFO_DEF.items.slice(),
    badges: typeof o.badges === 'boolean' ? o.badges : CARD_INFO_DEF.badges,
  };
}
/* 列表列开关的规范化：与 cardInfoFrom 的 items 同一条口径 —— 只保留表里还认得的 key，
   顺序一律沿用 LIST_COLS 的表内顺序（列顺序不能由 localStorage 决定）。
   只有「字段缺失/不是数组」才回退全开；显式存下来的空数组是「全关」，要照实保留。 */
function listColsFrom(v){
  return Array.isArray(v) ? LIST_COL_KEYS.filter(k => v.indexOf(k) >= 0) : LIST_COLS_DEF.slice();
}
function savePrefs(){
  try{
    const obj = {
      layout:state.layout, zoom:state.zoom, theme:THEME, accent:ACCENT,
      inspector:state.inspector, sidebar:state.sidebar, tagsFold:TAGS_FOLD, peopleFold:PEOPLE_FOLD,
      foldedFolders:[...FOLDED_FOLDERS],
      cardInfo:state.cardInfo, gaps:state.gaps, listCols:state.listCols, hoverPrev:state.hoverPrev,
      gray:state.gray, keys:state.keys,
      rand:{n:state.rand.n, spread:state.rand.spread},
    };
    if(typeof panelWidthsSnapshot === 'function'){
      const pw = panelWidthsSnapshot();
      obj.sidebarW = pw.sidebarW;
      obj.inspectorW = pw.inspectorW;
    }
    localStorage.setItem('eagleProbe.prefs.v1', JSON.stringify(obj));
  }catch(e){ console.warn('prefs 保存失败', e); }
}
/* 灰度模式（Eagle 3.3.16）：改的是显示偏好，落盘 + 只切 body 上的一个类（去色在 CSS 里）。
   不重排、不重建 —— filter 不改变任何盒子的尺寸，卡片节点无需动。 */
function applyGray(){ document.body.classList.toggle('gray', !!state.gray); }
function setGray(on){
  const v = !!on;
  if(state.gray === v) return;
  state.gray = v;
  applyGray(); savePrefs();
}
/* 随机模式的规范化与写入口。脏值一律回退默认（与 cardInfoFrom 同一条口径）：
   n 允许 RAND_ALL，其余吸附 10 的整数倍；spread 0-100 吸附 10；seed 是运行期量，不从偏好读。 */
function randFrom(v){
  const o = (v && typeof v === 'object') ? v : {};
  const n = Number(o.n);
  const norm = (n === RAND_ALL) ? RAND_ALL
    : (Number.isFinite(n) ? clamp(Math.round(n / 10) * 10, RAND_MIN, RAND_MAX) : RAND_DEF.n);
  const sp = Number(o.spread);
  return { n: norm, spread: Number.isFinite(sp) ? clamp(Math.round(sp / 10) * 10, 0, 100) : RAND_DEF.spread, seed: 0 };
}
/* 换一批靠换 seed，不靠重新洗同一批（seed 相同 → 服务端顺序相同，可复现）。 */
function newRandSeed(){ return 1 + Math.floor(Math.random() * 2147483646); }
function applyTheme(){
  document.body.dataset.theme = THEME;
  const ic = $('#themeIcon');
  if(ic) ic.innerHTML = isLightTheme(THEME) ? THEME_ICON.light : THEME_ICON.dark;
  const tn = $('#themeName'); if(tn) tn.textContent = themeMeta(THEME).name + '主题';
}
/* 排序 token 是「字段_方向」，下拉只选字段，方向交给 #sortDir 按钮 —— Eagle 也是这么分的
   （字段列表 + ic-sortIncreace / ic-sortDecreace 两个方向图标）。 */
const sortField = s => (String(s || "").split("_")[0] || "btime");
const sortDirOf = s => (String(s || "").endsWith("_asc") ? "asc" : "desc");
function paintSortDir(){
  const b = $('#sortDir'); if(!b) return;
  const desc = sortDirOf(state.sort) === 'desc';
  b.innerHTML = desc ? ICON.sortDesc : ICON.sortAsc;
  b.title = desc ? '排序方向：降序（点击切升序）' : '排序方向：升序（点击切降序）';
  b.setAttribute('aria-label', b.title);
}
function toggleSortDir(){
  state.sort = sortField(state.sort) + '_' + (sortDirOf(state.sort) === 'desc' ? 'asc' : 'desc');
  paintSortDir(); reload(); commitNav();
}
/* 静态骨架里的图标按钮：ICON 表在脚本里，静态 HTML 用不上模板字符串，启动时补一次。
   以前这里是 ⟨ ⟩ ⇄ ＋ ⚙ 这些字形，粗细、基线、hover 都不统一。 */
function paintChromeIcons(){
  const set = (sel, svg) => { const el = $(sel); if(el) el.innerHTML = svg; };
  set('#sideToggle', ICON.chevLeft);
  set('#sideOpen', ICON.chevRight);
  set('#libSwitch', ICON.swap);
  set('#folderNew', ICON.plus);
  set('#tagManage', ICON.gear);
  set('#sfNew', ICON.plus);
  set('#peopleManage', ICON.person);   /* 侧栏「人物」段的管理按钮：静态 HTML 里是空按钮，漏了这行它就没有 svg、高度塌成 0（T2-B2） */
  set('#filtIco', ICON.search);        // 侧栏底部筛选框的 14px 放大镜，清晰利落
  const toolIcon = {import: ICON.plus, dup: ICON.copy, missing: ICON.alert,
                    cache: ICON.image, trash: ICON.trashEmpty};
  $$('#tools li').forEach(li => {
    const svg = toolIcon[li.dataset.tool];
    if(svg && !li.querySelector('svg')) li.insertAdjacentHTML('afterbegin', svg.replace('<svg ', '<svg class="tico" '));
  });
  paintViewIcons();
  paintSortDir();
}
/* 侧栏视图项的图标：Eagle 每个视图项都有独立图标，纯文字列表看起来像 HTML 原型。
   #views 的内容由 loadLibrary 重绘，所以做成幂等函数、每次重绘后补一次。 */
function paintViewIcons(){
  const m = {all: ICON.folder, unfiled: ICON.folderQ, untagged: ICON.tagQ,
             recent: ICON.clock, random: ICON.shuffle, trash: ICON.trash, missing: ICON.alert};
  $$('#views li').forEach(li => {
    const svg = m[li.dataset.view];
    if(svg && !li.querySelector('svg')) li.insertAdjacentHTML('afterbegin', svg.replace('<svg ', '<svg class="tico" '));
  });
}
function applyAccent(){
  const a = ACCENTS[ACCENT] || ACCENTS[0];
  const v = isLightTheme(THEME) ? a.light : a.hex;
  const root = document.body.style;   // 必须写在 body 上：body[data-theme=...] 自己定义了
                                      // --accent，写在 documentElement 上的内联值会被它盖掉
  root.setProperty('--accent', v);
  // 亮暗两系都是 20%：此前亮色写 '1A'(10%)，比 tokens.css 的 --accent-soft 低一半，运行时被写回 10%
  root.setProperty('--accent-soft', v + '33');
  root.setProperty('--accent-line', v + '66');
  // 框选矩形填充：Eagle `.box-container .rect{background-color:var(--color-primary-15)}` 是 15% 档
  root.setProperty('--accent-15', v + '26');
  root.setProperty('--accent-10', v + '1A');   // 列表行的选中底色，对应 Eagle --color-primary-10
  // 这两对值在 tokens.css 里只按「暗色 / 亮色」硬编码成蓝色，必须跟随主色一起写，
  // 否则选非蓝主色后 .btn.primary:hover（layout.css:290）与十余处选中态文字（panels.css:179 等）回落成蓝。
  root.setProperty('--accent-hover', isLightTheme(THEME) ? a.hoverLight : a.hover);
  root.setProperty('--accent-text', isLightTheme(THEME) ? a.textLight : a.text);
  const an = $('#accentName'); if(an) an.textContent = '主色 · ' + a.name;
}
function setLayout(l, silent){
  if(state.layout === l) return;
  /* 列表与网格族的卡片结构不同（列表是行式数据表），跨族必须重建节点；
     网格族内部（masonry / justified / grid）结构一致，就地重排即可 —— 少一次整片重建。 */
  const rebuild = (state.layout === 'list') !== (l === 'list');
  state.layout = l;
  savePrefs();
  renderStyle(); renderFilterChips();
  if(rebuild) rebuildAll(); else reflow(true);
  if(!silent) commitNav();
}
/* 卡片信息项：改的是全局配置，非拖动场景一律落盘。 */
function setCardInfo(patch, live){
  const next = cardInfoFrom(Object.assign({}, state.cardInfo, patch));
  const same = next.name === state.cardInfo.name && next.nameLines === state.cardInfo.nameLines
    && next.badges === state.cardInfo.badges && next.items.join() === state.cardInfo.items.join();
  if(same) return;
  state.cardInfo = next;
  if(!live) savePrefs();
  /* 行数 / 图名开关 / 元信息项都会改变卡片高度预算，必须让窗口重建节点（reflow(false)）——
     只重排已有节点的话，旧的 -webkit-line-clamp 与 .sub 结构会留在 DOM 上。 */
  reflow(false);
}
let _liveReflowRaf = 0, _liveThumbTimer = 0, _livePrefsTimer = 0;
function _markWallsZooming(ms){
  const until = performance.now() + ms;
  if(typeof WALLS !== 'undefined'){
    for(let i = 0; i < WALLS.length; i++) WALLS[i]._zoomUntil = until;
  }
}
function scheduleLiveReflow(){
  if(_liveReflowRaf) return;
  _liveReflowRaf = requestAnimationFrame(() => {
    _liveReflowRaf = 0;
    reflow(true, true);
    /* 缩放过程中每帧即时触发「仅可见区」渐进高清升档（不等待滚轮停下）：
       仅在屏少数卡片并发去重升档并 110ms 柔和平滑溶入，做到边放大边清晰、自然无感。 */
    syncThumbs(true);
  });
}
function flushLiveZoom(){
  _markWallsZooming(0);
  if(_liveReflowRaf){ cancelAnimationFrame(_liveReflowRaf); _liveReflowRaf = 0; reflow(true, true); }
  if(_liveThumbTimer){ clearTimeout(_liveThumbTimer); _liveThumbTimer = 0; syncThumbs(false); }
  if(_livePrefsTimer){ clearTimeout(_livePrefsTimer); _livePrefsTimer = 0; savePrefs(); }
}
/* 间距：同值早退 + 只重排不重建（照 setZoom 的路径）。live=true 是滑杆拖动中的调用 ——
   不落盘也不触发缩略图预载风暴（同步更新 state.place 保证程序化调用与断言一致），松手 change 时落盘。 */
function setGap(id, v, live){
  const n = clampGap(id, v);
  if(state.gaps[id] === n) return;
  state.gaps[id] = n;
  if(!live) savePrefs();
  reflow(true, !!live);
}
/* 随机模式：改数量/随机性/换一批都要重新问服务端 —— 顺序由服务端按 seed 打散，
   客户端不再自己洗牌（原来只能洗已取回的那一页，库大了永远抽不到后面的图）。
   live=true 是滑杆拖动中：只改内存，落盘与重载都等 change —— 拖动期间反复全量 reload 会打断交互。 */
function setRand(patch, live){
  const next = Object.assign({}, state.rand, patch);
  const n = (next.n === RAND_ALL) ? RAND_ALL : clamp(Math.round(next.n / 10) * 10, RAND_MIN, RAND_MAX);
  const spread = clamp(Math.round(next.spread / 10) * 10, 0, 100);
  const seed = Number.isFinite(next.seed) ? next.seed : 0;
  if(n === state.rand.n && spread === state.rand.spread && seed === state.rand.seed) return;
  state.rand = { n, spread, seed };
  if(live) return;
  savePrefs();
  reload();
}
/* 换一批：只换 seed。同一批重新洗一遍不算换一批。 */
function reroll(){ setRand({ seed: newRandSeed() }); }
/* 预设高亮：当前配置与预设完全一致才算选中 —— 改一项就不该再亮着，不做「接近」判定。 */
function presetActive(p){
  const g = state.gaps, c = state.cardInfo, i = p.info;
  return Object.keys(p.gaps).every(k => g[k] === p.gaps[k])
    && c.name === i.name && c.nameLines === i.nameLines && c.badges === i.badges
    && c.items.join() === i.items.join()
    && (!p.layout || state.layout === p.layout) && (!p.zoom || state.zoom === p.zoom);
}
/* 一键套用预设。只有图片墙会连布局与缩放一起改 —— justified 在零间距下是唯一
   「行内完全填满、无参差」的形态，缩放取 ZOOM_MIN 让一屏装下尽可能多的图。
   中间步骤一律 live=true：最后一次落盘 + 一次 reflow，避免四次整片重建。 */
function applyPreset(id){
  const p = CARD_PRESETS.find(x => x.id === id); if(!p) return;
  if(p.layout) setLayout(p.layout, true);
  if(p.zoom) setZoom(p.zoom, true);
  GAP_IDS.forEach(k => { if(p.gaps[k] !== undefined) setGap(k, p.gaps[k], true); });
  state.cardInfo = cardInfoFrom(p.info);
  savePrefs();
  reflow(false);
  commitNav();
}
/* 目标列宽 → 夹到 [ZOOM_MIN, ZOOM_MAX] 并对齐 ZOOM_STEP 网格：滑杆、快捷键、滚轮、偏好恢复的唯一入口。
   非整步值（旧偏好 / 手改 localStorage）也在这里收口，state.zoom 永远是 5 的倍数。 */
function clampZoom(v){
  const n = Number(v);
  if(!Number.isFinite(n)) return ZOOM_DEFAULT;
  return clamp(Math.round(n / ZOOM_STEP) * ZOOM_STEP, ZOOM_MIN, ZOOM_MAX);
}
/* 快捷键 / Ctrl+滚轮一次走多远：对齐 Eagle 的自适应步长（app.bundle.js:33916-33918：
   height<200 → 25、200..500 → 50、>500 → 100）。固定 5px 在 440 档只动 1%，滚一格看不出来；
   单位换成目标列宽后上限 440，第三档不会出现。 */
function zoomStep(){ return state.zoom < 200 ? 25 : 50; }
function setZoom(v, silent, live){
  const z = clampZoom(v);
  if(state.zoom === z) return;   /* 同值早退，与 setLayout:117 一致：否则滑杆回位/重复调用会白重建一次（P2-18） */
  state.zoom = z;
  if(live){
    /* 连续拖滑杆 / Ctrl+滚轮：立即同步滑杆与透镜位置，每帧合批重排并即时升档在屏高清图；
       离屏缓冲卡的升档与预解码跑道在停顿 140ms 后补齐，localStorage 写盘防抖到 220ms。 */
    _markWallsZooming(260);
    const el = $('#zoom');
    if(el){
      if(Number(el.value) !== z) el.value = z;
      const pct = Math.max(0, Math.min(100, ((z - ZOOM_MIN) / (ZOOM_MAX - ZOOM_MIN)) * 100));
      el.style.setProperty('--zoom-pct', pct.toFixed(1) + '%');
    }
    if(typeof syncZoomLens === 'function') syncZoomLens();
    scheduleLiveReflow();
    clearTimeout(_liveThumbTimer);
    _liveThumbTimer = setTimeout(() => {
      _liveThumbTimer = 0;
      _markWallsZooming(0);
      syncThumbs(false);
      if(typeof wallSchedulePrefetch === 'function' && typeof LIBW !== 'undefined') wallSchedulePrefetch(LIBW);
    }, 140);
    clearTimeout(_livePrefsTimer);
    _livePrefsTimer = setTimeout(() => { _livePrefsTimer = 0; savePrefs(); }, 220);
    return;
  }
  if(_liveReflowRaf){ cancelAnimationFrame(_liveReflowRaf); _liveReflowRaf = 0; }
  clearTimeout(_liveThumbTimer); _liveThumbTimer = 0;
  clearTimeout(_livePrefsTimer); _livePrefsTimer = 0;
  savePrefs();
  /* 只重排 + 就地换缩略图（reflow 里的 syncThumbs），不重建节点：程序化调用保持同步，兼容全部断言。 */
  renderStyle(); reflow(true);
  if(!silent) commitNav();
}

