
/* ==========================================================================
   常量
   ========================================================================== */
/* 一次请求要多少条：默认整库一次读进来 —— 「全部」就是全部，不留「先载 120」的中间态。
   FULL 同时是服务端一次请求的条目上限（api_handlers_read.py 的 LIMIT_MAX，同值）：1502 张的库
   实测 ≈ 1MB / 20ms，本地服务扛得住；比 FULL 还大的库由下面的空闲预取按 PREFETCH 分片继续补。
   条目进内存不影响渲染：DOM 与缩略图仍是虚拟化的。 */
const FULL = 20000;
/* 预取分片：一次请求上限之外剩下的条目，用空闲时间按 PREFETCH 一片继续读进内存，直到读完。
   PREFETCH 取服务端单次分片的条数（500），一次拿满。只影响 state.order 的长度。 */
const PREFETCH = 500;
/* 随机模式：随机性 = 打散半径（百分比）。100 = 整池洗牌；30 = 每 30% 一段内部随机、段序不变；
   0 = 保持默认排序（此时「换一批」不换）。数量 RAND_ALL 表示全部，也是默认值。 */
const RAND_MIN = 10, RAND_MAX = 1000, RAND_ALL = -1;
const RAND_DEF = { n: RAND_ALL, spread: 100 };
/* 缩放：连续可调，state.zoom = 目标列宽（px）。
   对齐 Eagle 的连续缩放滑杆（ref/eagle-frontend/index.html:602-613：min=75、max=MAX_LIST_WIDTH=900、
   step=5，绑的是缩略图高度）。我们的单位是目标列宽，所以下限取 75 在 step 5 上的相邻值 80；
   上限保持原最大档 440 —— Eagle 的 900 是高度上限，照搬会让单张卡片占满整屏，不在本次诉求内。
   范围/步长与 index.html 的 #zoom 属性同源，改这里要同步改那边（theme.js 的 renderStyle 会把它们写回控件）。 */
const ZOOM_MIN = 80, ZOOM_MAX = 440, ZOOM_STEP = 5, ZOOM_DEFAULT = 190;
/* 取图宽度桶：target < 320 全部命中 Eagle 自带缩略图（零生成零写入）；320 及以上按 2× 目标宽取，
   高分屏（DPR 2）下不放大。桶值必须落在后端 ALLOWED_WIDTHS（server.py:61）里，否则 /thumb 会再就近
   吸附一次，与前端记下的 src 对不上、每次 reflow 都重发请求。旧 5 档表 [320,320,320,640,1280]
   与这套规则在 150/190/240/320/440 五个点上完全一致。 */
const THUMBW_STEPS = [96, 160, 320, 640, 1280, 2560];
function thumbWFor(target, actualW){
  /* 按「目标列宽 × 受控 DPR」与「实际渲染列宽 × 1.1~1.25」取较大值选档：
     - 1x/1.25x/1.5x 默认 190px（实宽 ~254px）仍命中 Eagle 原生 320 缩略图（零 Pillow 开销）；
     - 放大到 2 列（实宽 ~390px）或 1 列（实宽 ~797px）时及时升档 640 / 1280，绝不把小图强行拉伸发糊。 */
  const dpr = Math.min(1.5, window.devicePixelRatio || 1);
  const effW = actualW || target;
  const need = Math.max(target * dpr, effW * Math.min(1.25, Math.max(1.1, dpr)));
  for(const w of THUMBW_STEPS) if(w >= need) return w;
  return THUMBW_STEPS[THUMBW_STEPS.length - 1];
}
const LIST_H = 122;
/* LIST_H 的语义：列表布局一行的占位高度（grid.js 的列表分支按 y + i*(LIST_H + 行间距) 绝对定位）。
   122 = 缩略图 90（--lc-thumb）+ .card.row 的 padding 16px×2，正是卡片实测高度。
   原值 140 没有依据，比实际卡片高出 18px，每行都多留一段看不见的空档 —— 列表是密度
   敏感视图，这个差值直接吃掉 12% 的可视行数。 */
/* 间距：滑块的范围 / 步长 / 默认值只写在这张表里，布局面板的控件、theme.js 的 clampGap
   全部从它派生，免得同一组数字在两处各写一遍。
   gapX / gapY 属于网格族（masonry / justified / grid）：gapX 是列间距、gapY 是行间距；
   列表族的行是全宽的，横向间距不存在，只有 listY 一个行间距。
   默认 18 / 28 就是这次改动前的实际值（原 GAPX / GAPY），老偏好缺失时界面不会变。 */
const GAPS = [
  {id:'gapX', label:'列间距', min:0, max:48, step:2, def:18},
  {id:'gapY', label:'行间距', min:0, max:64, step:2, def:28},
  {id:'listY', label:'行间距', min:0, max:24, step:2, def:4},
];
const GAP_IDS = GAPS.map(g => g.id);
const GAP_DEF = Object.fromEntries(GAPS.map(g => [g.id, g.def]));
/* 铺满态（.wall）的间距阈值：横纵间距都收到 2px 以内、且信息项全关时才触发（grid.js 的 isWall()）。 */
const WALL_GAP = 2;
/* 文字区高度预算的构成项，与 cards.css 的 .card .nm / .card .sub 一一对应：
   7 = 缩略图与文字区之间的间距、15 = 图名行高、20 = 元信息行第一行、13 = 之后每加一行。
   旧常量 META_H = 57 就是 7 + 15×2 + 20；拆开后由 grid.js 的 metaHeight() 按当前配置组合。
   元信息行上限 2 行：信息项超过 SUB_WRAP_AT 个就按 2 行算 —— 换行交给 CSS 的 flex-wrap，
   但卡片高度必须由配置决定（同一行的卡片共用一个行高）。 */
const NAME_LINE_H = 15, META_PAD_H = 7, SUB_H = 20, SUB_LINE_H = 13, SUB_ROWS_MAX = 2, NAME_LINES_MAX = 3;
const SUB_WRAP_AT = 3;
/* 卡片信息项表：元信息行的唯一来源。key 是持久化标识、label 给布局面板的 chip 用、
   icon 取 ICON 里的名字、get(it) 返回要显示的文本（空字符串 = 这张卡没有这一项，渲染时跳过）。
   表内顺序就是渲染顺序，也是面板里 chip 的顺序 —— 默认 ['star','dims'] 与原
   「★评分 + 分辨率」的先后完全一致。所有字段都已在 /api/items 的 payload 里
   （api_handlers_read.py:240 的 tags/folders/url/annotation/btime/mtime），零后端改动。
   注意 dims 只认宽高：原先是「没有宽高就退回体积」，在可配置的信息行里那是误导 ——
   体积有它自己的项，缺分辨率就老实不显示。 */
const INFO_ITEMS = [
  {key:'star',   label:'评分',     icon:'star',   cls:'st', get: it => it.star ? '★' + it.star : ''},
  {key:'dims',   label:'分辨率',   icon:'fDim',   get: it => (it.width && it.height) ? it.width + ' × ' + it.height : ''},
  {key:'size',   label:'体积',     icon:'fSize',  get: it => it.size ? fmtSize(it.size) : ''},
  {key:'dur',    label:'时长',     icon:'clock',  get: it => it.duration ? fmtDur(it.duration) : ''},
  {key:'ext',    label:'类型',     icon:'fName',  get: it => extOf(it)},
  /* 主色是表里唯一不渲染文字的项：它给的是色块（html 分支，见 grid.js subHtml）。
     palette 就是 /api/items payload 里的主色（eagle_library.py:476 取 palettes[0].color），
     没有主色的条目（视频/文本/没算过色的图）整项跳过。 */
  {key:'color',  label:'主色',     icon:'color',  html: it => (Array.isArray(it.palette) && it.palette.length >= 3)
    ? '<i class="it-color" style="background:rgb(' + it.palette.slice(0,3).join(',') + ')"></i>' : ''},
  {key:'ratio',  label:'宽高比',   icon:'shape',  get: it => (it.width && it.height) ? (it.width / it.height).toFixed(2) : ''},
  {key:'mtime',  label:'修改时间', icon:'fDate',  get: it => it.mtime ? fmtDate(it.mtime) : ''},
  {key:'btime',  label:'导入时间', icon:'fDate',  get: it => it.btime ? fmtDate(it.btime) : ''},
  {key:'tag',    label:'标签',     icon:'fTag',   get: it => (it.tags || []).length ? (it.tags.length + ' 标签') : ''},
  {key:'folder', label:'文件夹',   icon:'folder', get: it => (it.folders || []).length ? (it.folders.length + ' 文件夹') : ''},
  {key:'note',   label:'注释',     icon:'note',   get: it => it.annotation ? String(it.annotation).slice(0, 12) : ''},
  {key:'url',    label:'来源',     icon:'url',    get: it => { if(!it.url) return ''; try{ return new URL(it.url).hostname; }catch(_){ return '链接'; } }},
];
const INFO_KEYS = INFO_ITEMS.map(d => d.key);
const INFO_BY_KEY = Object.fromEntries(INFO_ITEMS.map(d => [d.key, d]));
/* 列表布局的列开关（Eagle 3.3.14「列表显示项」）。列表是数据表形态，与网格族的信息项是
   两套东西（grid.js placeCard 的列表分支：列结构固定，右侧那几列的定宽要对上 #listHead），
   所以单独一张表，key 与行/列头的类名一一对应：st/dims/sz 是 .sub 里的三个单元格，
   dur/ext 是两个 .extcell（行内靠 ec-dur / ec-ext 区分，列头靠 data-col）。
   表内顺序就是列顺序，也是布局面板里 chip 的顺序。默认全开 = 本轮之前的行为。
   一共 6 列，与 Eagle 的「6 个开关」对齐；Ctrl+Alt+4…8 切换后 5 列，名称列不给快捷键
   （Eagle 的快捷键也是 4…8 五个，名称列只能从面板里关）。 */
const LIST_COLS = [
  {key:'name', label:'名称',   cls:'nm'},
  {key:'star', label:'评分',   cls:'st'},
  {key:'dims', label:'分辨率', cls:'dims'},
  {key:'size', label:'体积',   cls:'sz'},
  {key:'dur',  label:'时长',   cls:'ec-dur'},
  {key:'ext',  label:'类型',   cls:'ec-ext'},
];
const LIST_COL_KEYS = LIST_COLS.map(d => d.key);
/* 出厂默认全开。state.js / theme.js 的偏好恢复都从这里取，切片拷贝防止共享常量被改脏。 */
const LIST_COLS_DEF = LIST_COL_KEYS.slice();
/* 出厂默认 = 「标准」预设（state.js 的 state.cardInfo 与 theme.js 的偏好恢复都从这里取）。
   cardInfoInit() 给的是深拷贝：items 是数组，直接共享常量会被后续改动污染。 */
const CARD_INFO_DEF = {name:true, nameLines:2, items:['star','dims'], badges:true};
function cardInfoInit(){
  return {name:CARD_INFO_DEF.name, nameLines:CARD_INFO_DEF.nameLines,
          items:CARD_INFO_DEF.items.slice(), badges:CARD_INFO_DEF.badges};
}
/* 密度预设：一键套用一组「间距 + 信息项」。只有图片墙会连布局和缩放一起改 ——
   justified 在零间距下是唯一「行内完全填满、无参差」的形态（masonry 每列独立高度，
   零间距仍会留竖向参差），缩放取 ZOOM_MIN 让每张图尽可能小、一屏尽可能多。
   预设的选中态判据见 theme.js 的 presetActive()：当前配置与预设完全一致才高亮。 */
const CARD_PRESETS = [
  {id:'slim', label:'简洁', gaps:{gapX:8,  gapY:14, listY:4}, info:{name:true,  nameLines:1, items:[], badges:false}},
  {id:'std',  label:'标准', gaps:{gapX:18, gapY:28, listY:4}, info:CARD_INFO_DEF},
  {id:'full', label:'详细', gaps:{gapX:24, gapY:36, listY:4},
   info:{name:true, nameLines:3, items:['star','dims','size','dur','ext','mtime','tag'], badges:true}},
  {id:'wall', label:'图片墙', layout:'justified', zoom:ZOOM_MIN, gaps:{gapX:0, gapY:0, listY:0},
   info:{name:false, nameLines:1, items:[], badges:false}},
];

// 文本类条目：卡片内直接渲染前若干字符
const TEXT_EXTS = ['txt', 'json', 'md', 'csv', 'log', 'yml', 'yaml', 'ini', 'py', 'js', 'ts', 'html', 'xml'];
const TEXT_LIMIT = 700;

// 顺序对齐 Eagle：全部 → 未分类 → 未标签 → 最近使用 → 随机模式 →(标签管理)→ 回收站；缺失文件是本项目增强，置于末尾
const VIEWS = [
  {id:'all',      label:'全部',      kbd:'Ctrl+1', q:''},
  {id:'unfiled',  label:'未分类',    kbd:'Ctrl+2', q:'', unfiled:true},
  {id:'untagged', label:'未标签',    kbd:'Ctrl+3', q:'', untagged:true},
  {id:'recent',   label:'最近使用',  kbd:'Ctrl+4', sort:'btime_desc', q:''},
  {id:'random',   label:'随机模式',  kbd:'Ctrl+5', q:'', shuffle:true},
  {id:'trash',    label:'回收站',    kbd:'Ctrl+7', q:'', deleted:true},
  {id:'missing',  label:'缺失文件',  kbd:'Ctrl+8', q:'', missing:true},
];
// 四种布局
const LAYOUTS = [
  {id:'masonry',   label:'瀑布流', kbd:'Alt+3'},
  {id:'justified', label:'对齐流', kbd:'Alt+2'},
  {id:'grid',      label:'网格',   kbd:'Alt+1'},
  {id:'list',      label:'列表',   kbd:'Alt+4'},
];
/* 颜色筛选：一组色块，前端对条目 palette[0] 做主色相近匹配。
   桶名与阈值必须与后端 eagle_types.py:141-155 同源（COLOR_BUCKETS / GRAY_SPAN /
   DARK_MAX / LIGHT_MIN / HUE_BUCKETS），否则同一张图两边归桶不同（P1-7 / P1-8）。
   后端还有一个 none 桶（没有可用色板）：它没有色块入口，由 colorKey 直接返回。 */
const COLORS = [
  {id:'red',    label:'红', rgb:[214,64,60]},
  {id:'orange', label:'橙', rgb:[226,138,45]},
  {id:'yellow', label:'黄', rgb:[226,199,60]},
  {id:'green',  label:'绿', rgb:[80,176,96]},
  {id:'cyan',   label:'青', rgb:[64,190,196]},
  {id:'blue',   label:'蓝', rgb:[70,120,224]},
  {id:'purple', label:'紫', rgb:[150,90,214]},
  {id:'magenta',label:'品红', rgb:[224,110,168]},
  {id:'white',  label:'白', rgb:[240,240,242]},
  {id:'gray',   label:'灰', rgb:[128,130,134]},
  {id:'black',  label:'黑', rgb:[20,20,22]},
];
/* 标签分组颜色（3.5.9）：Eagle 的「标签颜色」其实记在分组上 ——
   app.bundle.js:48648-48672 $scope.changeTagGroupColor() 写 tagGroup.color，再 saveGroup()
   落进 metadata.json 的 tagsGroups；单个标签的 color 是 calculateTags() 里 delete 掉的派生值
   （app.bundle.js:48036），tags.json 只存 historyTags / starredTags（:47168-47171）。
   调色板取 COLORS 的 8 个彩色桶，hex 与 COLORS 的 rgb 一一对应（行尾注释），
   与颜色筛选同色系，不另立一套色值。 */
const TAG_COLORS = [
  {id:'red',    label:'红',   hex:'#D6403C'},   /* COLORS red     rgb(214, 64, 60) */
  {id:'orange', label:'橙',   hex:'#E28A2D'},   /* COLORS orange  rgb(226,138, 45) */
  {id:'yellow', label:'黄',   hex:'#E2C73C'},   /* COLORS yellow  rgb(226,199, 60) */
  {id:'green',  label:'绿',   hex:'#50B060'},   /* COLORS green   rgb( 80,176, 96) */
  {id:'cyan',   label:'青',   hex:'#40BEC4'},   /* COLORS cyan    rgb( 64,190,196) */
  {id:'blue',   label:'蓝',   hex:'#4678E0'},   /* COLORS blue    rgb( 70,120,224) */
  {id:'purple', label:'紫',   hex:'#965AD6'},   /* COLORS purple  rgb(150, 90,214) */
  {id:'magenta',label:'品红', hex:'#E06EA8'},   /* COLORS magenta rgb(224,110,168) */
];
/* 色桶阈值：后端 eagle_types.py:147-155 的同名常量，改这里必须同步改后端。 */
const GRAY_SPAN = 24, DARK_MAX = 60, LIGHT_MIN = 200;
const HUE_BUCKETS = [
  ['red',15], ['orange',45], ['yellow',70], ['green',165],
  ['cyan',195], ['blue',260], ['purple',300], ['magenta',360],
];
/* 形状分档：后端 eagle_types.py:114-119 同一套（SHAPE_RATIO 五档 + unknown）。 */
const SHAPE_RATIO = 2.5;
const SHAPES = [
  {id:'panoramic-landscape', label:'全景横图', hint:'宽 ≥ 2.5×高'},
  {id:'landscape',           label:'横图',     hint:'宽 > 高'},
  {id:'square',              label:'方图',     hint:'宽 = 高'},
  {id:'portrait',            label:'竖图',     hint:'高 > 宽'},
  {id:'panoramic-portrait',  label:'全景竖图', hint:'高 ≥ 2.5×宽'},
  {id:'unknown',             label:'未知',     hint:'无宽高信息'},
];
const RATINGS = [
  {v:5, label:'★★★★★'}, {v:4, label:'★★★★ 以上'}, {v:3, label:'★★★ 以上'},
  {v:2, label:'★★ 以上'}, {v:1, label:'★ 以上'}, {v:0, label:'无评分'},
];

/* 内联 SVG 图标（不引外部资源）
   统一规格 18px / 描边 1.5：对齐 Eagle 的 24×24 图标按钮与线性描边风格。
   改默认值即可批量覆盖下面约 50 个图标；显式传 w 的调用优先（如 file 的 26px 卡片占位图标）。 */
const S = (d, w) => `<svg width="${w||18}" height="${w||18}" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round">${d}</svg>`;
const ICON = {
  tag: S('<path d="M3 12l9-9h9v9l-9 9z"/><circle cx="16" cy="8" r="1.4"/>'),
  star: S('<path d="M12 3l2.9 6 6.1.9-4.5 4.3 1.1 6.2L12 17.8 6.4 20.4l1.1-6.2L3 10l6.1-.9z"/>'),
  folder: S('<path d="M3 7a2 2 0 012-2h4l2 2h8a2 2 0 012 2v8a2 2 0 01-2 2H5a2 2 0 01-2-2z"/>'),
  /* 文件夹 + 放大镜："在文件夹中显示"。和 folder 同一轮廓，只是多一枚放大镜，
     两者并排出现在菜单里时不会认错。 */
  folderFind: S('<path d="M3 7a2 2 0 012-2h4l2 2h8a2 2 0 012 2v8a2 2 0 01-2 2H5a2 2 0 01-2-2z"/><circle cx="11.4" cy="13" r="2.7"/><path d="M13.4 15L16.2 17.8"/>'),
  rename: S('<path d="M4 6h9M4 12h6M4 18h9"/><path d="M14.5 16.5l5-5 2 2-5 5-2.5.5z"/>'),
  trash: S('<path d="M4 7h16M9 7V5h6v2M6 7l1 13h10l1-13"/>'),
  restore: S('<path d="M4 12a8 8 0 1 0 3-6.2"/><path d="M3 4v5h5"/>'),
  copy: S('<rect x="9" y="9" width="11" height="11" rx="2"/><path d="M5 15V5a2 2 0 012-2h8"/>'),
  /* 打包：一个系好的箱子（.eaglepack 是「能再导入的库包」，不是压缩包）。 */
  pack: S('<path d="M12 3l8 4v10l-8 4-8-4V7z"/><path d="M4 7l8 4 8-4"/><path d="M12 11v10"/>'),
  open: S('<path d="M14 4h6v6"/><path d="M20 4l-8 8"/><path d="M18 14v4a2 2 0 01-2 2H6a2 2 0 01-2-2V8a2 2 0 012-2h4"/>'),
  undo: S('<path d="M9 14L4 9l5-5"/><path d="M4 9h10a6 6 0 010 12h-3"/>'),
  eye: S('<path d="M2 12s3.6-6 10-6 10 6 10 6-3.6 6-10 6-10-6-10-6z"/><circle cx="12" cy="12" r="2.6"/>'),
  info: S('<circle cx="12" cy="12" r="9"/><path d="M12 11v5M12 8h.01"/>'),
  note: S('<path d="M5 4h14v12l-4 4H5z"/><path d="M8 9h8M8 13h5"/>'),
  url: S('<path d="M10 13a5 5 0 007 0l2-2a5 5 0 00-7-7l-1 1"/><path d="M14 11a5 5 0 00-7 0l-2 2a5 5 0 007 7l1-1"/>'),
  file: S('<path d="M6 3h8l4 4v14H6z"/><path d="M14 3v4h4"/>', 26),
  mosaic: S('<rect x="3" y="3" width="8" height="10" rx="1"/><rect x="13" y="3" width="8" height="6" rx="1"/><rect x="3" y="15" width="8" height="6" rx="1"/><rect x="13" y="11" width="8" height="10" rx="1"/>'),
  rows: S('<rect x="3" y="4" width="18" height="7" rx="1"/><rect x="3" y="13" width="18" height="7" rx="1"/>'),
  grid: S('<rect x="3" y="3" width="8" height="8" rx="1"/><rect x="13" y="3" width="8" height="8" rx="1"/><rect x="3" y="13" width="8" height="8" rx="1"/><rect x="13" y="13" width="8" height="8" rx="1"/>'),
  list: S('<path d="M4 6h16M4 12h16M4 18h16"/>'),
  /* 彩色圆环是独立定义（不走 S 工厂，因为三个色点要填充而非描边），
     尺寸与描边必须跟着主规格一起提到 18 / 1.5，否则筛选栏里它比邻居小一圈。 */
  color: `<svg width="18" height="18" viewBox="0 0 24 24" fill="none"><circle cx="12" cy="12" r="9" stroke="currentColor" stroke-width="1.5"/><circle cx="9" cy="9" r="2.4" fill="#E05C55"/><circle cx="15.5" cy="10" r="2.4" fill="#3D82F6"/><circle cx="11" cy="15.5" r="2.4" fill="#41B96B"/></svg>`,
  shape: S('<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M3 12h18M9 5v14"/>'),
  format: S('<rect x="3" y="4" width="18" height="16" rx="2"/><path d="M7 9h4M7 13h7"/>'),
  plus: S('<path d="M12 5v14M5 12h14"/>'),
  check: S('<path d="M20 6L9 17l-5-5"/>'),
  close: S('<path d="M6 6l12 12M18 6L6 18"/>'),
  /* —— 视觉完成度补齐 ——
     Eagle 里下面这些语义各有独立图标（ic-sortIncreace / ic_toggle-sidebar /
     ic-layout-pinterest / ic-trash-empty / ic-prop-* …）。这里用同一套内联 SVG
     自己画，语义对齐、笔画风格统一，不复制它的图形资源。 */
  sortAsc:   S('<path d="M7 20V5"/><path d="M4 8l3-3 3 3"/><path d="M13 7h7M13 12h5M13 17h3"/>'),
  sortDesc:  S('<path d="M7 4v15"/><path d="M4 16l3 3 3-3"/><path d="M13 7h7M13 12h5M13 17h3"/>'),
  chevLeft:  S('<path d="M14.5 6l-6 6 6 6"/>'),
  chevRight: S('<path d="M9.5 6l6 6-6 6"/>'),
  swap:      S('<path d="M4 8h13"/><path d="M14 5l3 3-3 3"/><path d="M20 16H7"/><path d="M10 13l-3 3 3 3"/>'),
  gear:      S('<circle cx="12" cy="12" r="3.2"/><path d="M12 3v2.2M12 18.8V21M3 12h2.2M18.8 12H21M5.6 5.6l1.6 1.6M16.8 16.8l1.6 1.6M18.4 5.6l-1.6 1.6M7.2 16.8l-1.6 1.6"/>'),
  pinterest: S('<rect x="3" y="3" width="8" height="11" rx="1"/><rect x="13" y="3" width="8" height="7" rx="1"/><rect x="3" y="16" width="8" height="5" rx="1"/><rect x="13" y="12" width="8" height="9" rx="1"/>'),
  justified: S('<rect x="3" y="4" width="18" height="7" rx="1"/><rect x="3" y="13" width="18" height="7" rx="1"/>'),
  trashEmpty: S('<path d="M4 7h16M9 7V5h6v2M6 7l1 13h10l1-13"/><path d="M10.5 11l3 6M13.5 11l-3 6"/>'),
  alert:     S('<path d="M12 3.5l9 16.5H3z"/><path d="M12 10v4.5M12 17.4h.01"/>'),
  image:     S('<rect x="3" y="4" width="18" height="16" rx="2"/><circle cx="8.5" cy="9.5" r="1.6"/><path d="M4 17.5l5-5 4 4 3-3 4 4"/>'),
  ok:        S('<circle cx="12" cy="12" r="9"/><path d="M8 12.4l2.6 2.6L16 9.6"/>'),
  err:       S('<circle cx="12" cy="12" r="9"/><path d="M12 7.5v6M12 16.5h.01"/>'),
  fName:     S('<path d="M7 3h7l4 4v14H7z"/><path d="M14 3v4h4"/>'),
  fSize:     S('<path d="M4 7l8-4 8 4v10l-8 4-8-4z"/><path d="M4 7l8 4 8-4M12 11v10"/>'),
  fDim:      S('<rect x="3" y="5" width="18" height="14" rx="2"/><path d="M7 9l-2 3 2 3M17 9l2 3-2 3"/>'),
  fDate:     S('<rect x="3" y="5" width="18" height="16" rx="2"/><path d="M3 10h18M8 3v4M16 3v4"/>'),
  fTag:      S('<path d="M3 12l9-9h9v9l-9 9z"/><circle cx="16" cy="8" r="1.4"/>'),
  clock:     S('<circle cx="12" cy="12" r="9"/><path d="M12 7v5.3l3.4 2"/>'),
  shuffle:   S('<path d="M4 7h4l8 10h4"/><path d="M4 17h4l8-10h4"/><path d="M17 4l3 3-3 3"/><path d="M17 14l3 3-3 3"/>'),
  folderQ:   S('<path d="M3 7.5A2 2 0 0 1 5 5.5h3.2l1.8 2H19a2 2 0 0 1 2 2v7a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2z"/><path d="M8.8 16.2l6.4-6.4"/>'),
  tagQ:      S('<path d="M3.5 12.5l9-9H21v8.5l-9 9z"/><path d="M9.6 14.4l4.8-4.8"/>'),
  funnel:    S('<path d="M3 5h18l-7 8v6l-4-2v-4z"/>'),
  search:    S('<circle cx="11" cy="11" r="7"/><path d="M20 20l-3.5-3.5"/>'),
  /* 人物：与顶栏 #peopleBtn 内联 svg 同一轮廓（一人正面 + 一人侧后）。人物页的空态
     因此与「人物」入口共用同一个视觉符号，而不是临时挑一个近似的图标。 */
  person:    S('<circle cx="9" cy="8" r="3"/><path d="M3.6 19c0-3.1 2.4-5.2 5.4-5.2s5.4 2.1 5.4 5.2"/><circle cx="17.2" cy="9.2" r="2.2"/><path d="M15.4 14.4c2.7 0 4.4 1.7 4.4 4.2"/>'),
};

/* 侧栏列表项图标：加 tico 类，统一尺寸与左边距 */
const TICO = {};
for (const k of ['folder','tag','trash','alert','clock','shuffle','folderQ','tagQ','funnel']) if (ICON[k]) TICO[k] = ICON[k].replace('<svg ', '<svg class="tico" ');

