/* ==========================================================================
   状态
   ========================================================================== */
/* 排除态的空形状工厂：state 初始化、清除筛选、历史回退三处共用一份，别各写一个字面量 */
function emptyEx(){ return { tag:null, folder:null, ext:null, star:null, colors:[], shapes:[], people:[] }; }
const state = {
  /* 页面维度（2026-10-07）：'library' = 库视图（工具栏 + 网格），'people' = 人物管理页。
     人物管理是一等页面而不是弹层：它要虚拟滚动、要留住滚动位置、要一整套搜索/筛选/排序，
     还要就地改名不跳走 —— 这些弹层都给不了。这一维进进退栈，Alt+←/→ 能回到人物页。 */
  page:'library',
  view:'all', folder:null, tag:null, ext:null, q:'', sort:'btime_desc',
  /* 搜索范围（3.6.13）：'view' = 在当前文件夹/标签/视图范围内搜（历史行为，默认），
     'library' = 忽略导航位置、在整库范围内搜。它只影响请求参数，不是筛选，不进 chip 列表。 */
  scope:'view',
  offset:0, total:0, totalBytes:null, scanned:0, items:new Map(), order:[], ids:new Set(), sel:new Set(), focus:null,
  itemCount:0, unfiledCount:null, untaggedCount:null, starCounts:null,
  layout:'masonry', zoom:ZOOM_DEFAULT, inspector:true, sidebar:true, write:null, busy:false, done:false,
  cards:new Map(), cols:1, thumbW:thumbWFor(ZOOM_DEFAULT), filterBar:true, viewerId:null,
  /* 库元数据（loadLibrary / refreshLibraryMeta 填充）：先给默认值，别处不必再防 undefined。
     inspectorPinned：用户是否希望检查器展开 —— 只有手动开合改它，自动路径只读它（P1-1）。 */
  tags:[], folders:[], exts:[], smartFolders:[], tagGroups:[], sf:null, inspectorPinned:true,
  /* gen：每次 reload 自增，用来作废还在飞的旧请求（连点视图时旧响应会盖住新 state）。
     writing：写操作的互斥锁。以前跟加载共用 busy，结果「加载还没完时点标签/评分」
     会被静默丢掉，用户以为点了没反应。 */
  gen:0, writing:false,
  f:{ colors:[], shapes:[], star:null, adv:{ wMin:null, hMin:null, pxMin:null, sizeMin:null, sizeMax:null, dateFrom:null, dateTo:null } },
  /* 排除态（右键排除）：与包含态互斥 —— 同一个值不可能既筛又排，切换时先清另一侧。
     颜色/形状是纯前端过滤维度；人物走 person!= 记号，其余走各自字段的 != 记号。 */
  ex:emptyEx(),
  /* 条件树（eagle_conditions 格式）：多组之间 AND、组内 AND/OR、可嵌套子组、单组 boolean=FALSE 取反 */
  conditions:null,
  /* 分组方式（eagle_group 的键）。分组只影响排列，不影响命中集合。 */
  group:null, groupMeta:new Map(), bands:[], bandEls:new Map(),
  hist:[], histIdx:-1, restoring:false, autoRounds:0,
  /* 卡片信息项与间距：默认值就是这次改动前的行为（图名 2 行 + ★评分 + 分辨率 + 角标，
     间距 18/28，列表行间距 4），所以老偏好里没有这两个字段时界面不会有任何变化。
     规范化（脏值收口）统一走 theme.js 的 cardInfoFrom() / clampGap()。 */
  cardInfo:cardInfoInit(), gaps:Object.assign({}, GAP_DEF),
  /* 列表布局显示哪几列（LIST_COLS 的 key）。默认全开就是本轮之前的样子；规范化走
     theme.js 的 listColsFrom()。它只在列表布局有可见效果（选择器都挂在 .card.row 里）。 */
  listCols:LIST_COLS_DEF.slice(),
  /* 悬停预览（grid.js 的 #hprev）：默认开（P2 体验项 3.3.18 的行为），关掉的口子在
     布局面板上 —— 鼠标扫过就弹大图必须能关。布尔值脏值回退在 main.js 的偏好恢复里。 */
  hoverPrev:true,
  /* 灰度模式（Eagle 3.3.16）：纯显示偏好，默认关。只切 body.gray 一个类，去色交给 CSS ——
     卡片盒子尺寸完全不变，所以开关它不重排也不重建。脏值回退在 main.js 的偏好恢复里。 */
  gray:false,
  /* 自定义键位（Eagle 3.12.5 / 3.13.11）：只存「改过的」命令 {命令id: 键位规格}，
     空对象 = 全部默认（未改的命令走 main.js 原有分支，行为零变化）。
     规范化走 keys.js 的 keysFrom()，脏值一律回退默认 —— 与 cardInfoFrom / listColsFrom 同口径。 */
  keys:{},
  /* 随机模式（视图栏「随机模式」的右键面板）：n 张数（RAND_ALL=全部）、spread 打散半径、
     seed 本次种子。seed 不持久化 —— 刷新后应该是新的一批，而不是永远同一批。 */
  rand:{ n: RAND_DEF.n, spread: RAND_DEF.spread, seed: 0 },
};
const $ = s => document.querySelector(s);
const $$ = s => Array.from(document.querySelectorAll(s));
const esc = s => String(s ?? '').replace(/[&<>"]/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const clamp = (v, a, b) => Math.max(a, Math.min(b, v));
const extOf = it => (it && it._ext !== undefined) ? it._ext : (it ? (it._ext = String(it.ext || '').toLowerCase()) : '');
/* 扩展名白名单与后端 eagle_types.py:56-64 的 FORMAT_GROUPS 对齐：
   video 组 11 种、image 组 13 种；用 Set 做 O(1) 判定，避免万级图库重排热循环反复扫数组。 */
const VIDEO_EXT_SET = new Set(['mp4','mov','avi','mkv','webm','m4v','wmv','flv','mpg','mpeg','3gp']);
const TEXT_EXT_SET  = new Set(TEXT_EXTS);
const IMG_EXT_SET   = new Set(['jpg','jpeg','png','gif','webp','bmp','tif','tiff','svg','avif','heic','heif','ico']);
const isVideo = it => VIDEO_EXT_SET.has(extOf(it));
const isText = it => TEXT_EXT_SET.has(extOf(it));
const isImgExt = e => IMG_EXT_SET.has(e);
/* 体积格式化只有一套实现（fmtBytes）；fmtSize 是卡片/检查器用的紧凑写法（无空格）。
   两套各自实现过（P2-79），合并成一个来源，避免同一个数字两种口径。 */
function fmtSize(b){ return b == null ? '-' : fmtBytes(b).replace(/ /g, ''); }
function fmtBytes(b){ b = b||0;
  if(b >= 1073741824) return (b/1073741824).toFixed(2)+' GB';
  if(b >= 1048576) return (b/1048576).toFixed(2)+' MB';
  if(b >= 1024) return (b/1024).toFixed(0)+' KB';
  return b+' B'; }
function fmtDate(v){ const d = new Date(Number(v)); return isNaN(d) ? '-' :
  d.toLocaleDateString('zh-CN',{year:'2-digit',month:'2-digit',day:'2-digit'}); }
function fmtDur(s){ if(!s) return ''; s = Math.round(Number(s));
  return Math.floor(s/60) + ':' + String(s%60).padStart(2,'0'); }

