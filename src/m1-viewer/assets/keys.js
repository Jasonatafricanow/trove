/* ==========================================================================
   快捷键自定义（Eagle 3.12.5 / 3.13.11）
   --------------------------------------------------------------------------
   唯一来源是下面的 KEY_COMMANDS：设置面板的改键清单、速查对话框的「已改键位」都读它，
   不再各写一份表（与 actions.js 的 ACTIONS 同一条口径：一处定义、多处引用）。

   只存「改过的」键位（state.keys: {命令id: 键位规格}）—— 没改的命令一律走 main.js 原有
   的 keydown 分支，行为与本轮之前逐字相同；改过的命令由 keysHandle() 在 main.js 的
   keydown 最前面接管，同时把它的默认键位吞掉（否则旧键位还活着，一个命令会有两个键）。

   键位规格（spec）的规范写法：修饰键固定按 Ctrl / Alt / Shift 顺序拼，基础键用
   KeyboardEvent.key 的规范名（字母统一大写、空格记作 Space）。界面展示再经 keyLabel()
   换成习惯写法（← ↑ → ↓ / 空格 / Esc / PgUp / PgDn）。
   ========================================================================== */
function specOf(e){
  if(!e || !e.key) return null;
  let k = eventKeyNorm(e);
  /* 只按了修饰键：这不是一个完整键位，录制时要继续等下一个键 */
  if(k === 'Control' || k === 'Alt' || k === 'Shift' || k === 'Meta') return null;
  if(k === ' ') k = 'Space';
  else if(k.length === 1 && /[a-z]/.test(k)) k = k.toUpperCase();
  const parts = [];
  if(e.ctrlKey || e.metaKey) parts.push('Ctrl');
  if(e.altKey) parts.push('Alt');
  /* 符号键的 Shift 不单独记：US 布局上 + 本来就是 Shift+=，把 Shift 记进去会让
     「+」「!」「?」这类键的规格与默认表对不上（默认表里写的是字符本身）。字母与数字仍记 Shift。 */
  const sym = (k.length === 1 && !/[a-zA-Z0-9]/.test(k));
  if(e.shiftKey && !sym) parts.push('Shift');
  parts.push(k);
  return parts.join('+');
}
const KEY_LABEL = {
  ArrowLeft:'←', ArrowRight:'→', ArrowUp:'↑', ArrowDown:'↓',
  Space:'空格', Escape:'Esc', PageUp:'PgUp', PageDown:'PgDn',
};
function keyLabel(spec){
  /* keyText 先做平台展示映射（macOS 的 ⌘/⌥），再查习惯写法表（← / 空格 / Esc…）。 */
  return String(keyText(spec) || '').split('+').map(x => KEY_LABEL[x] || x).join('+');
}
/* 能不能当快捷键：单字符键（字母/数字/符号）必须带 Ctrl 或 Alt —— 否则把 Ctrl+1 改成 a 之后，
   在主搜索框里打 a 就会切视图。功能键与方向键这类不带修饰键也不会和打字冲突。 */
function keySpecOk(spec){
  if(!spec) return false;
  const parts = String(spec).split('+');
  const base = parts[parts.length - 1];
  if(parts.length > 1) return true;
  if(/^F([1-9]|1[0-2])$/.test(base)) return true;
  return ['ArrowLeft','ArrowRight','ArrowUp','ArrowDown','Home','End','PageUp','PageDown',
          'Delete','Insert','Backspace'].indexOf(base) >= 0;
}
function viewerOpen(){ const v = $('#viewer'); return !!(v && v.classList.contains('open')); }

/* 可改键的命令表。def 是展示用的默认键位，defs 是这个命令占用的全部默认键位
   （查看器的 ← ↑ 与 → ↓ 是同一条命令的两个键）；when 不成立时既不派发也不吞键。 */
const KEY_COMMANDS = [
  { id:'nav.back', group:'浏览与视图', label:'后退', def:'Alt+ArrowLeft',
    run:function(){ nav(-1); return true; } },
  { id:'nav.fwd', group:'浏览与视图', label:'前进', def:'Alt+ArrowRight',
    run:function(){ nav(1); return true; } },
  { id:'view.all', group:'浏览与视图', label:'视图：全部', def:'Ctrl+1',
    run:function(){ setView('all'); return true; } },
  { id:'view.unfiled', group:'浏览与视图', label:'视图：未分类', def:'Ctrl+2',
    run:function(){ setView('unfiled'); return true; } },
  { id:'view.untagged', group:'浏览与视图', label:'视图：未加标签', def:'Ctrl+3',
    run:function(){ setView('untagged'); return true; } },
  { id:'view.recent', group:'浏览与视图', label:'视图：最近使用', def:'Ctrl+4',
    run:function(){ setView('recent'); return true; } },
  { id:'view.random', group:'浏览与视图', label:'视图：随机模式', def:'Ctrl+5',
    run:function(){ setView('random'); return true; } },
  { id:'view.trash', group:'浏览与视图', label:'视图：回收站', def:'Ctrl+7',
    run:function(){ setView('trash'); return true; } },
  { id:'view.missing', group:'浏览与视图', label:'视图：缺失文件', def:'Ctrl+8',
    run:function(){ setView('missing'); return true; } },
  { id:'tag.manage', group:'浏览与视图', label:'打开标签管理', def:'Ctrl+6',
    run:function(){ const b = $('#tagManage'); if(b) b.click(); return true; } },
  { id:'people.open', group:'浏览与视图', label:'打开人物管理', def:'Ctrl+Shift+P',
    run:function(){ enterPeoplePage(); return true; } },
  { id:'layout.grid', group:'浏览与视图', label:'布局：网格', def:'Alt+1',
    run:function(){ setLayout('grid'); return true; } },
  { id:'layout.justified', group:'浏览与视图', label:'布局：对齐流', def:'Alt+2',
    run:function(){ setLayout('justified'); return true; } },
  { id:'layout.masonry', group:'浏览与视图', label:'布局：瀑布流', def:'Alt+3',
    run:function(){ setLayout('masonry'); return true; } },
  { id:'layout.list', group:'浏览与视图', label:'布局：列表', def:'Alt+4',
    run:function(){ setLayout('list'); return true; } },
  { id:'panel.sidebar', group:'浏览与视图', label:'展开 / 收起侧栏', def:'Ctrl+Alt+1',
    run:function(){ setSidebar(!state.sidebar); return true; } },
  { id:'panel.inspector', group:'浏览与视图', label:'展开 / 收起检查器', def:'Ctrl+Alt+2',
    run:function(){ setInspector(!state.inspector); return true; } },
  { id:'list.star', group:'浏览与视图', label:'列表列：评分', def:'Ctrl+Alt+4',
    run:function(){ toggleListCol('star'); return true; } },
  { id:'list.dims', group:'浏览与视图', label:'列表列：分辨率', def:'Ctrl+Alt+5',
    run:function(){ toggleListCol('dims'); return true; } },
  { id:'list.size', group:'浏览与视图', label:'列表列：体积', def:'Ctrl+Alt+6',
    run:function(){ toggleListCol('size'); return true; } },
  { id:'list.dur', group:'浏览与视图', label:'列表列：时长', def:'Ctrl+Alt+7',
    run:function(){ toggleListCol('dur'); return true; } },
  { id:'list.ext', group:'浏览与视图', label:'列表列：类型', def:'Ctrl+Alt+8',
    run:function(){ toggleListCol('ext'); return true; } },
  { id:'search.focus', group:'浏览与视图', label:'聚焦搜索框', def:'Ctrl+F',
    /* 在人物页里 Ctrl+F 聚焦人物搜索框 —— 页面上没有库搜索框，聚焦一个不可见的输入框等于没反应。 */
    run:function(){
      if(state.page === 'people'){ const i = $('#ppSearch'); if(i){ i.focus(); i.select(); return true; } }
      $('#q').focus(); return true;
    } },
  { id:'search.quick', group:'浏览与视图', label:'快速搜索浮层', def:'Ctrl+J',
    run:function(){ openQuickSearch(); return true; } },
  { id:'zoom.in', group:'浏览与视图', label:'放大', def:'Ctrl+=',
    run:function(){ setZoom(state.zoom + zoomStep()); return true; } },
  { id:'zoom.out', group:'浏览与视图', label:'缩小', def:'Ctrl+-',
    run:function(){ setZoom(state.zoom - zoomStep()); return true; } },
  { id:'zoom.reset', group:'浏览与视图', label:'缩放复位', def:'Ctrl+0',
    run:function(){ setZoom(ZOOM_DEFAULT); return true; } },
  /* 窗口置顶只在桌面外壳里有意义：能力探测不通过时既不派发也不吞键（浏览器里 Shift+T 仍是原样）。 */
  { id:'window.ontop', group:'浏览与视图', label:'窗口置顶（仅桌面版）', def:'Shift+T',
    when:function(){ return ontopSupported(); },
    run:function(){ toggleOnTop(); return true; } },
  /* 查看器：只在查看器打开时占键 —— 关着的时候方向键仍是卡片导航（when 不成立就不吞）。 */
  { id:'viewer.next', group:'大图预览', label:'下一张', def:'ArrowRight',
    defs:['ArrowRight','ArrowDown'],
    when:viewerOpen,
    run:function(){ viewerStep(1); return true; } },
  { id:'viewer.prev', group:'大图预览', label:'上一张', def:'ArrowLeft',
    defs:['ArrowLeft','ArrowUp'],
    when:viewerOpen,
    run:function(){ viewerStep(-1); return true; } },
  { id:'viewer.fit', group:'大图预览', label:'适应窗口', def:'0',
    defs:['0'],
    when:viewerOpen,
    run:function(){ vFit(); return true; } },
  { id:'viewer.actual', group:'大图预览', label:'实际大小（1:1）', def:'1',
    defs:['1'],
    when:viewerOpen,
    run:function(){ vActual(); return true; } },
  { id:'viewer.rotate', group:'大图预览', label:'旋转', def:'R',
    defs:['R'],
    when:viewerOpen,
    run:function(){ vRotate(); return true; } },
  { id:'viewer.zoomIn', group:'大图预览', label:'放大', def:'+',
    defs:['+'],
    when:viewerOpen,
    run:function(){ const c = vCenter(); vZoomAt(c[0], c[1], 1.2); return true; } },
  { id:'viewer.zoomOut', group:'大图预览', label:'缩小', def:'-',
    defs:['-'],
    when:viewerOpen,
    run:function(){ const c = vCenter(); vZoomAt(c[0], c[1], 1/1.2); return true; } },
  { id:'viewer.space', group:'大图预览', label:'适应 ↔ 1:1（幻灯片中为暂停）', def:'Space',
    defs:['Space'],
    when:viewerOpen,
    run:function(){ if(slideshowOn()) slideTogglePause(); else vToggleFit(); return true; } },
  { id:'viewer.slideshow', group:'大图预览', label:'幻灯片播放 / 退出', def:'F5',
    defs:['F5'],
    when:viewerOpen,
    run:function(){ toggleSlideshow(); return true; } },
  { id:'viewer.trash', group:'大图预览', label:'移入回收站', def:'Delete',
    defs:['Delete','Backspace','Ctrl+Backspace'],
    when:viewerOpen,
    run:function(){ viewerTrash(); return true; } },
];
function keyById(id){ return KEY_COMMANDS.find(c => c.id === id) || null; }
/* 偏好里的 keys 收口：只留认得的命令、合法的键位规格，且与默认键位相同的直接丢掉（等于没改）。
   与 cardInfoFrom / listColsFrom 同一条口径 —— 不写迁移表，脏值一律回退默认。 */
function keysFrom(v){
  const o = (v && typeof v === 'object') ? v : {};
  const out = {};
  KEY_COMMANDS.forEach(c => {
    const s = o[c.id];
    if(typeof s !== 'string' || !keySpecOk(s)) return;
    if((c.defs || [c.def]).indexOf(s) >= 0) return;
    out[c.id] = s;
  });
  return out;
}
function keyOf(id){
  const c = keyById(id);
  return (c && state.keys[id]) || (c ? c.def : '');
}
function keyIsCustom(id){ return !!(keyById(id) && state.keys[id]); }
function keyOverrideCount(){ return Object.keys(state.keys).length; }
function keyOverrides(){
  return KEY_COMMANDS.filter(c => state.keys[c.id])
    .map(c => ({ id:c.id, group:c.group, label:c.label, spec:state.keys[c.id], def:c.def }));
}
/* 改一条键位。返回 {ok:true} 或 {ok:false, reason}（原因直接给用户看）。
   冲突只跟「当前生效的其它命令」比 —— 默认键位也算，所以不会出现一个键两个命令。
   一条命令「当前生效的键」是一个集合：改过就是那条覆盖值，没改过则是 defs 全部默认键
   （含别名，如 viewer.next 的 ArrowDown / viewer.prev 的 ArrowUp）。只比 keyOf() 的单一
   def 会漏判别名冲突，改完一个键两个命令都响应（P2-35）。 */
function setKey(id, spec){
  const c = keyById(id);
  if(!c) return { ok:false, reason:'没有这条命令' };
  if(!keySpecOk(spec)) return { ok:false, reason:macText('这个键不带 Ctrl / Alt，在搜索框里打字会误触') };
  const clash = KEY_COMMANDS.find(o => o.id !== id &&
    (state.keys[o.id] ? state.keys[o.id] === spec : (o.defs || [o.def]).indexOf(spec) >= 0));
  if(clash) return { ok:false, reason:'「' + clash.label + '」已经用了这个键' };
  if((c.defs || [c.def]).indexOf(spec) >= 0) delete state.keys[id];
  else state.keys[id] = spec;
  savePrefs();
  return { ok:true };
}
function resetKey(id){
  if(!state.keys[id]) return false;
  delete state.keys[id]; savePrefs(); return true;
}
function resetAllKeys(){
  if(!keyOverrideCount()) return false;
  state.keys = {}; savePrefs(); return true;
}

/* ---- 改键录制：设置面板点键位按钮后进入，下一个组合键就是新键位 ---- */
let KEY_REC = null;
function keyRecStart(id){
  if(!keyById(id)) return;
  KEY_REC = id; keyPaint();
}
function keyRecCancel(){
  if(KEY_REC === null) return;
  KEY_REC = null; keyPaint();
}
/* 录制态的就地刷新：不重渲染设置面板（重渲染会把焦点与滚动位置一起丢掉）。 */
function keyPaint(){
  $$('[data-keyrec]').forEach(b => {
    const id = b.dataset.keyrec, rec = (KEY_REC === id);
    b.textContent = rec ? '按下新键…' : keyLabel(keyOf(id));
    b.classList.toggle('rec', rec);
    b.title = rec ? '按下新的组合键（Esc 取消）' : '点击后按下新的组合键';
  });
  const all = $('#setKeyResetAll');
  if(all){
    const n = keyOverrideCount();
    all.disabled = !n;
    all.textContent = n ? ('全部恢复默认（' + n + ' 项已改）') : '全部恢复默认';
  }
}
/* 录制期间必须在捕获阶段拦下按键：否则新键位会同时被 main.js 的分支执行一遍。 */
document.addEventListener('keydown', function(e){
  if(KEY_REC === null) return;
  e.preventDefault(); e.stopImmediatePropagation();
  if(e.key === 'Escape'){ keyRecCancel(); return; }   /* Esc 固定是「取消录制」，不能被占用 */
  const spec = specOf(e);
  if(!spec) return;                                    /* 只按了修饰键：继续等 */
  const r = setKey(KEY_REC, spec);
  if(!r.ok){ toast('没保存：' + r.reason, 'err'); return; }
  KEY_REC = null; keyPaint();
  toast('已改为 ' + keyLabel(spec));
}, true);

/* ---- 派发：main.js 的 keydown 最前面调它 ----
   返回 true = 这次按键已经处理（或已被改键吞掉），不再往下走；false = 交给原有分支。
   只在「改过的」命令上生效 —— 没改过的命令仍走 main.js 原链，行为零变化。 */
function keysHandle(e){
  if(KEY_REC !== null) return true;                    /* 录制中：捕获阶段已处理，这里兜底 */
  const spec = specOf(e);
  if(!spec) return false;
  const modal = (function(){ const o = $('#overlay'); return !!(o && o.classList.contains('open')); })();
  const act = document.activeElement;
  const typing = !!(act && /INPUT|TEXTAREA|SELECT/.test(act.tagName));
  for(let i = 0; i < KEY_COMMANDS.length; i++){
    const c = KEY_COMMANDS[i];
    if(!state.keys[c.id] || state.keys[c.id] !== spec) continue;
    if(c.when && !c.when()) continue;
    if(modal) return true;                             /* 对话框浮在上面：吞掉，别在背后动界面 */
    /* 输入框里打字：不带 Ctrl / Alt 的新键位一律让给输入框（改键时的同一条约束） */
    if(typing && !/Ctrl\+|Alt\+/.test(spec)) return false;
    const done = c.run ? c.run(e) : true;
    if(done === false) return false;
    e.preventDefault();
    return true;
  }
  /* 默认键位已被改走：必须吞掉，否则旧键位与新键位会同时生效 */
  for(let i = 0; i < KEY_COMMANDS.length; i++){
    const c = KEY_COMMANDS[i];
    if(!state.keys[c.id]) continue;
    if(c.when && !c.when()) continue;
    /* 旧键位已经被改走：这个键现在是「没有命令」的键，但浏览器的默认行为（Ctrl+1 切标签页之类）
       也不该再发生 —— 用户改键的意图是「这个键不再做那件事」，不是「交给浏览器」。 */
    if((c.defs || [c.def]).indexOf(spec) >= 0){ e.preventDefault(); return true; }
  }
  return false;
}
