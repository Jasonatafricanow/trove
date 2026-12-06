/* dnd.js — 拖拽与文件夹树：文件夹拖拽排序/移动、卡片拖入文件夹、网格框选、拖入导入、侧栏右键菜单。 */

/* ===== 文件夹排序 / 拖拽移动 =====
   flat_folders() 只给 {id,name,depth,count}，推不出真正的父子关系，
   所以拖拽时按需拉一次 /api/folders 的 tree，算准"同层第几个"。 */
let _folderTree = null;
async function folderTree(force){
  if(force || !_folderTree){
    try{ _folderTree = (await api('/api/folders')).data.tree || []; }
    catch(_){ _folderTree = []; }
  }
  return _folderTree;
}
function findFolderNode(nodes, id, parent){
  for(const n of (nodes || [])){
    if(n.id === id) return { node: n, parent: parent || null, sibs: nodes };
    const hit = findFolderNode(n.children, id, n);
    if(hit) return hit;
  }
  return null;
}

function dlgFolderSort(fid, name){
  openDlg(`<div class="dtitle">「${esc(name || '')}」的排序方式</div>
    <div style="color:var(--text-3);font-size:var(--f12);margin-bottom:6px">
      这个设置是给 Eagle 用的：Eagle 里打开这个文件夹时会按同样规则排。</div>
    <select class="inp" id="dlgOrd" style="width:100%">
      <option value="BTIME">按创建时间</option>
      <option value="NAME">按名称</option>
      <option value="RATING">按评分</option>
      <option value="MANUAL">手动（自己拖拽排序）</option>
    </select>
    <label style="display:flex;gap:6px;align-items:center;margin-top:8px;font-size:var(--f12);color:var(--text-3)">
      <input type="checkbox" id="dlgOrdInc" checked> 升序</label>
    <div class="drow"><button class="btn" data-close>取消</button>
      <button class="btn primary" id="dlgOk">应用</button></div>`);
  $('#dlgOk').onclick = () => {
    const orderBy = $('#dlgOrd').value, sortIncrease = $('#dlgOrdInc').checked;
    closeDlg();
    /* 只读库：把排序方式写回 Eagle 也是写操作，不落到 postOp 的失败分支上去 */
    if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
    postOp('/api/folder/order', { id: fid, orderBy, sortIncrease }, '已更新排序方式');
  };
}

async function moveFolderTo(dragId, targetId, where){
  /* 只读库：拖拽排序 / 移动文件夹不发写请求。提前退还能省掉一次 /api/folders 往返；
     drop 处理器在调用本函数前已经 dragId=null + clearMarks()，这里 return 不留高亮残留。 */
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  const tree = await folderTree();
  const src = findFolderNode(tree, dragId);
  if(!src){ toast('文件夹列表已变化，请重试', 'err'); return; }
  if(where === 'inside'){
    if(targetId === dragId) return;
    /* target 落在 src 的子树里 = 把文件夹移进它自己内部，会形成环 */
    if(findFolderNode(src.node.children, targetId)){ toast('不能把文件夹移进它自己的子文件夹', 'err'); return; }
    postOp('/api/folder/move', { id: dragId, parentId: targetId }, '已移动文件夹');
    return;
  }
  const dst = findFolderNode(tree, targetId);
  if(!dst) return;
  const sameParent = src.sibs === dst.sibs;
  const srcIdx = src.sibs.indexOf(src.node);
  let idx = dst.sibs.indexOf(dst.node) + (where === 'after' ? 1 : 0);
  // folder_move 是"先摘出来再插进去"，所以同层内往前挪时下标要减一
  if(sameParent && srcIdx < idx) idx -= 1;
  if(sameParent && idx === srcIdx) return;             // 位置没变，别白写一次
  postOp('/api/folder/move',
    { id: dragId, parentId: dst.parent ? dst.parent.id : null, index: idx }, '已移动文件夹');
}

/* 拖拽用的自定义 MIME：dragover 阶段只能读 types 读不到 data，类型就是唯一判据，
   用来区分"拖文件夹"和"拖卡片"。 */
const CARDS_MIME = 'application/x-eb-items';
/* 拖到空白提升到根级（3.4.7）：后端 folder_move(parent_id=None) 就是落根
   （src/eagle_folder.py:161-162 的 target = folders）。已经在根级的文件夹没有可提升的，
   静默跳过 —— 不白写一次盘、也不留一条撤销日志。 */
function folderIsRoot(fid){
  const f = (state.folders || []).find(x => x.id === fid);
  return !!f && f.depth === 0;
}
function moveFolderToRoot(fid){
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  if(folderIsRoot(fid)) return;
  postOp('/api/folder/move', { id: fid, parentId: null }, '已提升到根目录');
}
function wireFolderDnD(){
  const ul = $('#folders');
  let dragId = null;
  let markedLi = null;
  let markedRoot = false;
  const clearMarks = () => {
    if(markedRoot){ ul.classList.remove('drop-root'); markedRoot = false; }
    if(markedLi){ markedLi.classList.remove('drop-before', 'drop-after', 'drop-inside'); markedLi = null; }
  };
  const markLi = (li, cls) => {
    if(markedLi === li && li.classList.contains(cls) && !markedRoot) return;
    clearMarks();
    li.classList.add(cls);
    markedLi = li;
  };
  const whereOf = li => li.classList.contains('drop-inside') ? 'inside'
    : li.classList.contains('drop-after') ? 'after'
    : li.classList.contains('drop-before') ? 'before' : null;
  const hasCards = e => !!e.dataTransfer && [...e.dataTransfer.types].includes(CARDS_MIME);

  ul.addEventListener('dragstart', e => {
    const li = e.target.closest('li'); if(!li || !li.dataset.folder) return;
    dragId = li.dataset.folder;
    e.dataTransfer.effectAllowed = 'move';
    try{ e.dataTransfer.setData('text/plain', dragId); }catch(_){}
    /* 拖拽源变淡，与卡片那批（#grid 的 dragstart）保持同一套反馈 */
    li.classList.add('dragging');
  });
  ul.addEventListener('dragover', e => {
    const li = e.target.closest('li');
    if(!canWrite()){ clearMarks(); return; }
    if(hasCards(e)){                       // 卡片拖过来：整块高亮 = 归入这个文件夹
      if(!li || !li.dataset.folder){ clearMarks(); return; }
      e.preventDefault();
      e.dataTransfer.dropEffect = 'move';
      markLi(li, 'drop-inside');
      return;
    }
    if(!dragId) return;
    if(!li || !li.dataset.folder){
      if(folderIsRoot(dragId)){ clearMarks(); return; }
      e.preventDefault();
      e.dataTransfer.dropEffect = 'move';
      if(!markedRoot || markedLi){ clearMarks(); ul.classList.add('drop-root'); markedRoot = true; }
      return;
    }
    if(li.dataset.folder === dragId){ clearMarks(); return; }
    e.preventDefault();
    e.dataTransfer.dropEffect = 'move';
    const r = li.getBoundingClientRect();
    const y = (e.clientY - r.top) / Math.max(1, r.height);
    markLi(li, y < 0.28 ? 'drop-before' : (y > 0.72 ? 'drop-after' : 'drop-inside'));
  });
  ul.addEventListener('drop', async e => {
    const li = e.target.closest('li');
    const targetId = li && li.dataset.folder;
    if(hasCards(e)){
      e.preventDefault();
      clearMarks();
      if(!targetId) return;
      /* 只读库：拖卡片进文件夹不发写请求。clearMarks() 已在上面跑过，
         这里 return 不会留下 drop-inside 高亮（dragend 也会再清一次）。 */
      if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
      let ids = [];
      try{ ids = JSON.parse(e.dataTransfer.getData(CARDS_MIME) || '[]'); }catch(_){}
      if(!ids.length) return;
      const fname = (state.folders.find(f => f.id === targetId) || {}).name || '';
      await write({ ids, addFolders: [targetId] }, `已把 ${ids.length} 项加入「${fname}」`);
      return;
    }
    if(!dragId) return;
    const id = dragId, where = li ? whereOf(li) : null;
    e.preventDefault();
    dragId = null; clearMarks();
    if(targetId && where){ await moveFolderTo(id, targetId, where); return; }
    if(targetId) return;              // 落在行上但不在三区（拖出去又松手）：什么也不做
    await moveFolderToRoot(id);       // 落在空白区 = 提升到根
  });
  ul.addEventListener('dragend', () => { dragId = null; clearMarks();
    ul.querySelectorAll('li.dragging').forEach(x => x.classList.remove('dragging')); });
}
wireFolderDnD();

/* 卡片拖拽：拖到侧栏文件夹上就归入它。 */
function wireCardDnD(){
  $('#grid').addEventListener('dragstart', e => {
    const card = e.target.closest('.card'); if(!card || !card.dataset.id) return;
    // 拖的是没选中的卡片 → 先只选它；拖的是已选中的 → 整批一起走
    if(!state.sel.has(card.dataset.id)) selectOnly(card.dataset.id);
    const ids = selectedIds();
    e.dataTransfer.effectAllowed = 'move';
    try{ e.dataTransfer.setData(CARDS_MIME, JSON.stringify(ids)); }catch(_){}
    try{ e.dataTransfer.setData('text/plain', ids.join('\n')); }catch(_){}
    /* 拖拽源变淡：被拖的那批卡片整体压到 .4，松开或取消时由 dragend 统一摘掉。
       只挂在已选中的卡上（拖未选中的会在上面 selectOnly 成唯一选中）。 */
    state.cards.forEach((el, id) => { if(state.sel.has(id)) el.classList.add('dragging'); });
  });
  $('#grid').addEventListener('dragend', () => {
    state.cards.forEach(el => el.classList.remove('dragging'));
  });
}
wireCardDnD();

/* 网格框选：空白处按下拖动圈选。卡片位置在 state.place 里（绝对定位 + transform），
   所以命中测试是纯算术，不碰 DOM 矩形。Ctrl/Shift 按下时在已有选择上追加。 */
function wireMarquee(){
  const g = $('#grid'); if(!g) return;
  const sc = document.getElementById('scroll');
  const box = document.createElement('div'); box.id = 'marq'; g.appendChild(box);
  let sx = 0, sy = 0, lx = 0, ly = 0, live = false, add = false, moved = false;
  let baseRect = null, baseSt = 0, baseSl = 0, rafId = 0;
  const local = e => {
    if(!baseRect) baseRect = g.getBoundingClientRect();
    const dx = sc ? (sc.scrollLeft - baseSl) : 0;
    const dy = sc ? (sc.scrollTop - baseSt) : 0;
    return [e.clientX - baseRect.left + dx, e.clientY - baseRect.top + dy];
  };
  const apply = (x0, y0, x1, y1) => {
    const ax = Math.min(x0,x1), bx = Math.max(x0,x1);
    const ay = Math.min(y0,y1), by = Math.max(y0,y1);
    const next = new Set(add ? state.sel : []);
    const buckets = (typeof LIBW !== 'undefined' && LIBW._bucketsPlace === state.place
      && LIBW._buckets && LIBW._buckets.length && typeof BUCKET_H === 'number') ? LIBW._buckets : null;
    if(buckets){
      const b0 = Math.max(0, Math.floor(ay / BUCKET_H));
      const b1 = Math.min(buckets.length - 1, Math.floor(by / BUCKET_H));
      const seen = new Set();
      for(let b = b0; b <= b1; b++){
        const arr = buckets[b];
        if(!arr) continue;
        for(let i = 0; i < arr.length; i++){
          const idx = arr[i];
          if(seen.has(idx)) continue;
          seen.add(idx);
          const p = state.place[idx];
          if(p && p.x < bx && p.x + p.w > ax && p.y < by && p.y + p.h > ay) next.add(p.id);
        }
      }
    }else{
      for(const p of state.place)
        if(p.x < bx && p.x + p.w > ax && p.y < by && p.y + p.h > ay) next.add(p.id);
    }
    const changed = [];
    for(const id of state.sel) if(!next.has(id)) changed.push(id);
    for(const id of next) if(!state.sel.has(id)) changed.push(id);
    if(!changed.length) return;
    state.sel.clear(); next.forEach(i => state.sel.add(i));
    for(let i = 0; i < changed.length; i++){
      if(state.cards.has(changed[i])) refreshCard(changed[i]);
    }
    renderSelection();
  };
  const flushMove = () => {
    rafId = 0;
    if(!live || !moved) return;
    box.style.transform = 'translate3d(' + Math.min(sx,lx) + 'px,' + Math.min(sy,ly) + 'px,0)';
    box.style.width  = Math.abs(lx - sx) + 'px';
    box.style.height = Math.abs(ly - sy) + 'px';
    apply(sx, sy, lx, ly);
  };
  const move = e => {
    if(!live) return;
    const [x, y] = local(e);
    if(!moved && Math.abs(x - sx) < 4 && Math.abs(y - sy) < 4) return;
    moved = true;
    lx = x; ly = y;
    if(!rafId) rafId = requestAnimationFrame(flushMove);
    e.preventDefault();
  };
  const up = () => {
    if(!live) return;
    if(rafId){ cancelAnimationFrame(rafId); rafId = 0; if(moved) flushMove(); }
    live = false; baseRect = null; box.classList.remove('on');
    document.removeEventListener('mousemove', move, true);
    document.removeEventListener('mouseup', up, true);
    if(!moved) return;            // 没拖动 = 普通点击，交给 document 的 click 分支处理
    /* mouseup 之后浏览器还会补发一次 click，它的 target 是 #scroll，main.js 的 document
       委托据此 clearSel()，刚框出来的选择会被立刻清空。用一次性 capture 监听吞掉这一次
       click（capture 先于冒泡阶段的委托），下一次任务里再摘掉。 */
    const swallow = ev => { ev.stopPropagation(); ev.preventDefault(); };
    document.addEventListener('click', swallow, true);
    setTimeout(() => document.removeEventListener('click', swallow, true), 0);
    const n = state.sel.size;
    if(n === 1) showInspector(selectedIds()[0]);
    else if(n > 1) showMulti();
  };
  g.addEventListener('mousedown', e => {
    if(live || e.button !== 0) return;
    if(e.target.closest('.card') || e.target.closest('.gband') || e.target.closest('.empty')) return;
    if(state.viewerId != null) return;
    if(!box.isConnected) g.appendChild(box);   // rebuildAll 会清空 #grid，框要自己回来
    baseRect = g.getBoundingClientRect();
    baseSt = sc ? sc.scrollTop : 0;
    baseSl = sc ? sc.scrollLeft : 0;
    const [x, y] = local(e);
    sx = lx = x; sy = ly = y; add = e.ctrlKey || e.metaKey || e.shiftKey; moved = false; live = true;
    box.style.transform = 'translate3d(' + x + 'px,' + y + 'px,0)';
    box.style.width = '0px'; box.style.height = '0px';
    box.classList.add('on');
    document.addEventListener('mousemove', move, true);
    document.addEventListener('mouseup', up, true);
    e.preventDefault();
  });
}
wireMarquee();

/* 双击卡片文件名 → 就地重命名（只认 .nm，给日后"双击卡片进查看器"留位） */
$('#grid').addEventListener('dblclick', e => {
  const nmEl = e.target.closest('.card .nm'); if(!nmEl) return;
  const card = nmEl.closest('.card'); if(!card || !card.dataset.id) return;
  e.preventDefault(); e.stopPropagation();
  startInlineRename(card, nmEl);
});

$('#tags').oncontextmenu = e => {
  const li = e.target.closest('li'); if(!li || !li.dataset.tag) return;
  e.preventDefault();
  tagMenu(li.dataset.tag, e.clientX, e.clientY);
};

$('#folderNew').onclick = () => {
  /* 只读库：先挡再弹输入框，别让用户输完名字才被拒 */
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  askText('新建文件夹', '',
    n => postOp('/api/folder/create', { name: n }, `已新建「${n}」`));
};

$('#tagManage').onclick = (e) => {
  e.stopPropagation();                    // 不要连带触发分区标题的折叠
  const list = [...state.tags].sort((a, b) => b.count - a.count);
  const groups = state.tagGroups || [];
  openDlg('<div class="dtitle">标签管理（' + list.length + ' 个）</div>'
    + '<div class="fcol" id="dlgTagList" style="flex:1 1 auto;min-height:0;max-height:none">' + (list.length
      ? list.map(t => '<div class="mi" data-tg="' + esc(t.name) + '"><span>' + esc(t.name) + '</span><span style="margin-inline-start:auto;color:var(--text-3)">' + t.count + '</span></div>').join('')
      : '<div class="sugempty">库里还没有标签。用工具栏的「标签」按钮给条目打上标签后，这里就能看到每个标签的用量。</div>') + '</div>'
    + '<div class="tggbar"><span>标签分组（' + groups.length + '）</span><button class="btn" id="dlgTggNew">+ 新建分组</button></div>'
    + '<div class="fcol" id="dlgTggList">' + tagGroupRowsHtml() + '</div>'
    + '<div class="drow"><button class="btn" data-close>关闭</button></div>');
  $('#dlgTagList').onclick = e => {
    const d = e.target.closest('[data-tg]'); if(!d) return;
    /* 这个 click 会继续冒泡到 document 的总控（main.js 里「点别处就关菜单」只豁免
       #ctxMenu / #layoutBtn），刚打开的标签菜单会被同一次点击立刻关掉（P1-2）。 */
    e.stopPropagation();
    const tg = d.dataset.tg, r = d.getBoundingClientRect();
    closeDlg();                       // 先关弹层，否则右键菜单会被遮住
    tagMenu(tg, r.left, r.bottom + 4);
  };
  $('#dlgTggNew').onclick = () => dlgTagGroupNew();
  $('#dlgTggList').onclick = e => {
    /* 色块与「清除」在调色板行里（不在分组行内），先判它们，再落到行委托上。 */
    const sw = e.target.closest('[data-tggc]');
    if(sw){
      const pal = sw.closest('[data-tggpal]');
      if(pal) dlgTagGroupSetColor(pal.dataset.tggpal, sw.dataset.tggc);
      return;
    }
    if(e.target.closest('[data-tggcx]')){
      const pal = e.target.closest('[data-tggpal]');
      if(pal) dlgTagGroupSetColor(pal.dataset.tggpal, '');
      return;
    }
    const row = e.target.closest('[data-tgg]'); if(!row) return;
    const gid = row.dataset.tgg;
    if(e.target.closest('[data-tggcolor]')){ dlgTagGroupColor(gid); return; }
    if(e.target.closest('[data-tggtag]')){ dlgTagGroupTags(gid); return; }
    if(e.target.closest('[data-tggname]')){ dlgTagGroupRename(gid); return; }
    if(e.target.closest('[data-tggdel]')){ dlgTagGroupDelete(gid); return; }
    closeDlg(); tagGroupView(gid);          // 点行本身 = 按这个分组筛选
  };
};

/* ===== 拖拽导入 =====
   绝对路径只能从 Electron 的 preload（webUtils.getPathForFile）拿；
   Electron 32 起 File.path 已被移除。纯浏览器里拿不到路径，就引导用「导入文件…」。 */
function droppedPaths(dt){
  const files = [...((dt && dt.files) || [])];
  const bridge = window.eagleShell;
  return files.map(f => (bridge ? bridge.getPathForFile(f) : (f.path || ""))).filter(Boolean);
}

function wireDropImport(){
  const hint = $('#dropHint');
  const show = on => { hint.style.display = on ? 'flex' : 'none'; };
  let depth = 0;                       // dragenter/leave 会在子元素上反复触发，得计数
  /* 只读库上拖系统文件进窗口：既不显示导入 overlay，也不 preventDefault ——
     交给浏览器给原生「禁止放置」光标。少了 dragover 的 preventDefault，浏览器就不会派发
     drop，也就不会走到 POST /api/import 换回一句「导入失败」的误导提示。 */
  const hasFiles = e => !!(e.dataTransfer && [...e.dataTransfer.types].includes('Files'));
  document.addEventListener('dragenter', e => {
    if(!hasFiles(e) || !canWrite()) return;
    e.preventDefault(); depth++; show(true);
  });
  document.addEventListener('dragover', e => {
    if(!hasFiles(e) || !canWrite()) return;
    e.preventDefault(); e.dataTransfer.dropEffect = 'copy';
  });
  document.addEventListener('dragleave', e => {
    if(!hasFiles(e)) return;
    depth = Math.max(0, depth - 1); if(!depth) show(false);
  });
  const resetDrop = () => { if(depth){ depth = 0; show(false); } };
  window.addEventListener('dragend', resetDrop);
  window.addEventListener('blur', resetDrop);
  document.addEventListener('drop', async e => {
    if(!hasFiles(e)) return;
    e.preventDefault(); depth = 0; show(false);
    if(!canWrite()){ toast('只读模式：库不可写，无法导入', 'err'); return; }
    const paths = droppedPaths(e.dataTransfer);
    if(!paths.length){
      toast('拿不到文件路径：请在桌面窗口里拖拽，或用「工具 → 导入文件…」粘贴路径', 'err');
      return;
    }
    try{
      const res = await api('/api/import', { paths });
      const d = res.data || {};
      toast(`已导入 ${d.imported || 0} 个文件`
            + ((d.skipped && d.skipped.length) ? `，跳过 ${d.skipped.length} 个` : ''));
      await refreshLibraryMeta(); await reload();
    }catch(err){ toast('导入失败：' + err.message, 'err'); }
  });
}
wireDropImport();

