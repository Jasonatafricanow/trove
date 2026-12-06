/* dialogs.js — 弹层（模态）：标签/文件夹/评分/重命名等对话框、多库切换、缺失文件、缓存、设置、导入、查重、清空回收站。 */

/* ==========================================================================
   弹层（模态）
   ========================================================================== */
/* 打开对话框的那个元素：关闭后要把焦点还回去，键盘用户才不会掉到 body 上（焦点丢失）。
   只在它确实是页面里的元素时才记，点 div / 卡片打开的对话框（activeElement 是 body）不记。 */
let DLG_OPENER = null;
/* 最近一个「页面里」的焦点元素：右键菜单项是 div.mi（不可聚焦），从菜单打开对话框时 activeElement
   已经是 body，opener 记不到，Esc 后焦点就掉到 body（T4-B3）。这份记录做它的兜底：菜单项与弹层内部
   的焦点都不算（前者马上会被关掉，后者是被打开的那个对话框自己）。 */
let DLG_LAST_FOCUS = null;
document.addEventListener('focusin', function(e){
  const t = e.target;
  if(!t || t === document.body || t === document.documentElement) return;
  if(t.closest('#overlay') || t.closest('#ctxMenu')) return;
  DLG_LAST_FOCUS = t;
}, true);
let DLG_SEQ = 0;
function closeDlg(){
  DLG_SEQ++;
  const dlg = $('#dialog');
  $('#overlay').classList.remove('open');
  if(dlg){ dlg.onclick = null; dlg.innerHTML = ''; }
  /* 焦点归还：opener 可能已经被重渲染掉（列表刷新会重建卡片），所以先确认它还在文档里。
     preventScroll 是必需的 —— 默认的聚焦会把元素滚进视口，那会让「关闭对话框」变成一次页面跳转。 */
  let back = DLG_OPENER; DLG_OPENER = null;
  /* opener 还可能「在文档里但不可见」：设置对话框就是从 #morePop 里的 #settingsBtn 打开的，
     而 main.js 的处理器先收起 #morePop 再开弹层（main.js:254）。对隐藏元素 focus() 是静默
     no-op，焦点会掉到 body（P3-1）。这时退回到所属弹层的触发按钮。 */
  if(back && back.getClientRects().length === 0){
    const trigger = back.closest('#morePop') ? '#moreBtn' : (back.closest('#sortPop') ? '#sortBtn' : null);
    const alt = trigger ? document.querySelector(trigger) : null;
    if(alt) back = alt;
  }
  /* 还是没有可用的 opener（右键菜单这类入口）：退回到最近一个页面焦点元素（T4-B3）。 */
  if((!back || back.getClientRects().length === 0) && DLG_LAST_FOCUS && document.contains(DLG_LAST_FOCUS)
     && DLG_LAST_FOCUS.getClientRects().length) back = DLG_LAST_FOCUS;
  if(back && document.contains(back) && typeof back.focus === 'function') back.focus({preventScroll:true});
}
function openDlg(html){
  DLG_SEQ++;
  const dlg = $('#dialog');
  /* 弹层已经打开时是「对话框内重渲染」（设置里切分区），此时 activeElement 是对话框内的
     按钮、马上会被下面的 innerHTML 删掉；不要用它覆盖真正把弹层打开的那个 opener。 */
  if(!$('#overlay').classList.contains('open')){
    const act = document.activeElement;
    DLG_OPENER = (act && act !== document.body && act !== document.documentElement) ? act : null;
  }
  dlg.onclick = null;
  dlg.innerHTML = html;
  /* 可访问名：标题元素（<h3> 或 .dtitle）是运行时才拼出来的，就地补一个 id 供 aria-labelledby 引用
     —— 只加属性、不改渲染结构；个别没有标题的对话框退回 aria-label。 */
  const t = dlg.querySelector('h3,.dtitle');
  if(t){
    if(!t.id) t.id = 'dlgTitle';
    dlg.setAttribute('aria-labelledby', t.id); dlg.removeAttribute('aria-label');
  }else{
    dlg.removeAttribute('aria-labelledby'); dlg.setAttribute('aria-label', '对话框');
  }
  $('#overlay').classList.add('open');
  /* 焦点进入对话框：优先沿用原来的「第一个输入框」（不改变鼠标用户的第一落点），没有输入框就退到
     第一个可聚焦元素，再没有就把焦点给对话框本身（#dialog 上的 tabindex="-1" 就为这一步）。
     延时 30ms 与原实现一致：对话框是刚插进 DOM 的，等一帧再聚焦更稳。 */
  const f = dlg.querySelector('input,textarea')
        || dlg.querySelector('button:not([disabled]),[href],select,[tabindex]:not([tabindex="-1"])');
  /* 只有输入类控件才允许 focus 顺带滚动（用户确实要看见它）；按钮/对话框自身一律
     preventScroll —— 快捷键速查这类纯文本对话框里唯一可聚焦的是底部「关闭」，
     默认的 focus() 会把 #dialog 一路滚到底，标题和前半页内容直接滚出视野。 */
  setTimeout(()=>{
    const scrollable = f && /^(INPUT|TEXTAREA|SELECT)$/.test(f.tagName);
    (f || dlg).focus({preventScroll:!scrollable});
  }, 30);
}
function dlgTags(ids, remove){
  const all = (state.tags||[]).map(t=>t.name);
  openDlg(`<h3>${remove?'移除标签':'添加标签'}（${ids.length} 项）</h3>
    <input class="inp" id="dlgTag" list="tagSuggest" placeholder="输入标签后回车（逗号可分隔多个）">
    <datalist id="tagSuggest">${all.map(t=>`<option value="${esc(t)}">`).join('')}</datalist>
    <div class="suggest">${all.length
      ? all.slice(0,60).map(t=>`<span class="tagchip" data-t="${esc(t)}">${esc(t)}</span>`).join('')
      : '<span class="sugempty">库里还没有标签。在上面的输入框里打一个名字回车，就会新建并加到选中项上。</span>'}</div>
    <div class="row"><button class="btn" data-close>取消</button>
      <button class="btn primary" id="dlgOk">${remove?'移除':'添加'}</button></div>`);
  const fire = () => {
    const v = $('#dlgTag').value.trim();
    if(!v){ toast('请先填写标签名', 'err'); return; }   // 与 askText 一致：给提示，不静默关掉
    const body = {ids}; body[remove ? 'removeTags' : 'addTags'] = v.split(/[,，]/).map(s=>s.trim()).filter(Boolean);
    closeDlg(); write(body, (remove?'移除标签 ':'添加标签 ')+v);
  };
  $('#dlgOk').onclick = fire;
  $('#dlgTag').onkeydown = e => { if(e.key === 'Enter') fire(); };
  $('#dialog').querySelectorAll('[data-t]').forEach(c=>c.onclick=()=>{ $('#dlgTag').value = c.dataset.t; });
}
function dlgFolder(ids, mode){
  const fs = (state.folders||[]);
  openDlg(`<h3>${mode==='add'?'加入文件夹':'移出文件夹'}（${ids.length} 项）</h3>
    ${fs.length
      ? `<select class="inp" id="dlgFolder" style="width:100%">${fs.map(f=>`<option value="${esc(f.id)}">${'　'.repeat(f.depth)}${esc(f.name)}</option>`).join('')}</select>`
      : '<div class="sugempty">库里还没有文件夹。用左侧「文件夹」分区标题旁的 + 新建一个，再回来。</div>'}
    <div class="row"><button class="btn" data-close>取消</button>
      <button class="btn primary" id="dlgOk"${fs.length ? '' : ' disabled'}>确定</button></div>`);
  $('#dlgOk').onclick = () => {
    const fid = $('#dlgFolder').value; closeDlg();
    if(!fid) return;
    const body = {ids}; body[mode==='add' ? 'addFolders' : 'removeFolders'] = [fid];
    write(body, (mode==='add'?'加入文件夹':'移出文件夹'));
  };
}
function dlgText(field, ids){
  const it = state.items.get(ids[0]) || {};
  const val = field==='annotation' ? (it.annotation||'') : (it.url||'');
  openDlg(`<h3>${field==='annotation'?'编辑备注':'编辑来源 URL'}（${ids.length} 项）</h3>
    <textarea class="inp" id="dlgText" rows="4" style="width:100%">${esc(val)}</textarea>
    <div class="row"><button class="btn" data-close>取消</button>
      <button class="btn primary" id="dlgOk">保存</button></div>`);
  $('#dlgOk').onclick = () => { const v = $('#dlgText').value; closeDlg();
    write({ids, [field]:v}, field==='annotation'?'更新备注':'更新 URL'); };
}
function dlgRate(ids){
  openDlg(`<h3>评分（${ids.length} 项）</h3>
    <div class="suggest">${[1,2,3,4,5,0].map(v=>`<span class="fopt" data-v="${v}">${v?'★'.repeat(v):'清除'}</span>`).join('')}</div>
    <div class="row"><button class="btn" data-close>取消</button></div>`);
  $('#dialog').querySelectorAll('[data-v]').forEach(c=>c.onclick=()=>{ closeDlg();
    write({ids, star:Number(c.dataset.v)}, '评分'); });
}

/* ---- 批量重命名 ---- */
/* 模板变量：{name} 原名 · {n} 序号 · {ext} 扩展名 · {date} 今天。序号按当前视图顺序
   （所见即所得），不是库内顺序。同名/空名在前端就拦下，不等到后端报错。 */
function renderRenameTpl(tpl, it, n, digits){
  const d = new Date();
  const date = '' + d.getFullYear() + String(d.getMonth()+1).padStart(2,'0') + String(d.getDate()).padStart(2,'0');
  /* 一次替换：串行 replace 会把原名里含的 {n} / {date} 再替换一遍 */
  const vars = {name: String(it.name || ''), n: String(n).padStart(digits, '0'),
                ext: String(it.ext || ''), date: date};
  return String(tpl).replace(/\{(name|n|ext|date)\}/g, (m, k) => vars[k]).trim();
}
function dlgRename(ids){
  const list = ids.map(id => state.items.get(id)).filter(Boolean);
  if(!list.length){ toast('没有可重命名的条目','warn'); return; }
  openDlg('<h3>批量重命名（' + list.length + ' 项）</h3>'
    + '<input class="inp" id="dlgTpl" value="{name}_{n}" style="width:100%" placeholder="模板：{name} {n} {ext} {date}">'
    + '<div class="rrow"><span class="lbl">起始序号</span><input class="inp" id="dlgStart" type="number" value="1">'
    + '<span class="lbl">补零位数</span><input class="inp" id="dlgDigits" type="number" value="3"></div>'
    + '<div class="rprev" id="dlgPrev"></div>'
    + '<div class="row"><button class="btn" data-close>取消</button>'
    + '<button class="btn primary" id="dlgOk">重命名</button></div>');
  const names = () => {
    const tpl = $('#dlgTpl').value || '{name}';
    /* 空着才是「默认 1」；填 0 是合法起点，不能被 || 1 吃掉 */
    const sv = String($('#dlgStart').value).trim(), sn = Number(sv);
    const start = (sv === '' || !Number.isFinite(sn)) ? 1 : Math.max(0, sn);
    const digits = Math.min(8, Math.max(1, Number($('#dlgDigits').value) || 1));
    return list.map((it, i) => renderRenameTpl(tpl, it, start + i, digits));
  };
  const paint = () => {
    const ns = names();
    $('#dlgPrev').innerHTML = ns.slice(0, 6).map((n, i) =>
        '<div class="rpv"><span class="old">' + esc(list[i].name) + '</span><span class="arw">→</span><b>' + esc(n || '(空)') + '</b></div>').join('')
      + (ns.length > 6 ? '<div class="rpv more">… 其余 ' + (ns.length - 6) + ' 项同理</div>' : '');
    const seen = Object.create(null);   // 普通 {} 上 constructor / __proto__ 会撞原型，误判成重复
    const dup = ns.filter(n => { seen[n] = (seen[n] || 0) + 1; return seen[n] > 1; });
    const empty = ns.some(n => !n);
    const bad = dup.length || empty;
    $('#dlgOk').disabled = !!bad;
    $('#dlgPrev').classList.toggle('bad', !!bad);
    if(bad) $('#dlgPrev').insertAdjacentHTML('beforeend',
      '<div class="rpv err">' + (empty ? '有文件名为空，模板至少要有 {name} 或 {n}' : '模板产生了重复文件名：' + esc(dup[0])) + '</div>');
  };
  ['#dlgTpl', '#dlgStart', '#dlgDigits'].forEach(s => { $(s).oninput = paint; });
  $('#dlgOk').onclick = () => { const ns = names(); closeDlg(); batchRename(list.map(i => i.id), ns); };
  paint();
}
async function batchRename(ids, names){
  try{
    const r = await api('/api/item/rename-batch', {ids, names});
    const d = r.data || {};
    /* 后端逐条报告失败（重名 / 占用 / 权限），失败的条目磁盘上还是旧名字，
       界面上不能先把它改成新的。 */
    const bad = new Set((d.failed || []).map(f => f.id));
    ids.forEach((id, i) => { if(bad.has(id)) return; const it = state.items.get(id); if(it) it.name = names[i]; });
    ids.forEach(refreshCard);
    if(state.sel.size) showMulti();
    if((d.failed || []).length){
      toast('重命名 ' + d.renamed + ' 项，' + d.failed.length + ' 项失败：' + ((d.failed[0] || {}).error || ''), 'warn');
    }else{
      toast(macText('已重命名 ' + d.renamed + ' 项（Ctrl+Z 可整批撤销）'), 'ok');
    }
  }catch(e){ toast('重命名失败：' + e.message, 'err'); }
}

/* 右键菜单（menuHtml / openMenu / closeMenu）已收敛到 assets/menu.js，这里只保留调用点 */
function runAction(id, ids){
  /* 前置断言：卡片悬浮按钮 / 检查器动作按钮 / 查看器 Delete / Esc 清选择都从这里进，
     与菜单、浮动条、快捷键共用 canRun —— 只读库或选中数不符时一律不执行。
     ctxIds 与实际执行用的 ids 用同一个表达式，避免判定与执行看两份数据。 */
  const a = actById(id);
  const ctxIds = ids && ids.length ? ids : selectedIds();
  if(!a || !canRun(a, {ids: ctxIds})) return;
  a.run({ids: ctxIds});
}

function askText(title, value, cb){
  openDlg(`<div class="dtitle">${esc(title)}</div>
    <input class="inp" id="dlgAsk" style="width:100%" value="${esc(value || '')}">
    <div class="drow"><button class="btn" data-close>取消</button><button class="btn primary" id="dlgOk">确定</button></div>`);
  const fire = () => { const v = $('#dlgAsk').value.trim();
    if(!v){ toast('不能为空', 'err'); return; }     // 静默 return 会让人以为按钮坏了
    closeDlg(); cb(v); };
  $('#dlgOk').onclick = fire;
  $('#dlgAsk').onkeydown = e => { if(e.key === 'Enter') fire(); };
}

function tagMergeDlg(src){
  const others = (state.tags || []).filter(t => t.name !== src);
  if(!others.length){ toast('没有别的标签可以合并', 'err'); return; }
  openDlg(`<div class="dtitle">把「${esc(src)}」合并到</div>
    <select class="inp" id="dlgMerge" style="width:100%">${others.map(t => `<option value="${esc(t.name)}">${esc(t.name)} (${t.count})</option>`).join('')}</select>
    <div class="drow"><button class="btn" data-close>取消</button><button class="btn primary" id="dlgOk">合并</button></div>`);
  $('#dlgOk').onclick = () => {
    const dst = $('#dlgMerge').value;
    closeDlg();
    /* 合并的源标签正被筛选时，把筛选跟到目标标签上（与改名/删除同一条路径，T4-B1）。 */
    postOp('/api/tag/merge', { src: src, dst: dst }, `已合并到「${dst}」`,
      () => { if(state.tag !== src) return false; state.tag = dst; return true; });
  };
}

function tagMenu(tg, x, y){
  showCtx(x, y, [
    /* 右键排除（与筛选面板里的右键同一条路径）：包含 A 的同时可以排除 B */
    { label: '排除此标签', icon: 'close', run: () => toggleExclude('tag', tg) },
    { label: '重命名…', icon: 'tag', run: () => askText('重命名标签', tg, n => postOp('/api/tag/rename', { old: tg, new: n }, '已重命名标签',
        /* 改名后内存里的筛选还指着旧名：重载会按旧名查、结果 0 项，标题与 chip 也停在旧名（T4-B1）。 */
        () => { if(state.tag !== tg) return false; state.tag = n; return true; })) },
    { label: '合并到…', icon: 'folder', run: () => tagMergeDlg(tg) },
    { label: '删除标签', icon: 'trash', danger: 1, run: () => {
        if(confirm(`从所有条目上移除标签「${tg}」？`)) postOp('/api/tag/delete', { name: tg }, '已删除标签',
          /* 删掉的正是当前筛选的那个标签：筛选跟着清掉，否则结果空、标题与 chip 挂着不存在的标签（T4-B1）。 */
          () => { if(state.tag !== tg) return false; state.tag = null; return true; });
      } }
  ]);
}

/* ===== 标签分组（Eagle 3.5.8）=====
   分组只记「哪些标签算一类」，存在库根 metadata.json 的 tagsGroups 里；
   删除分组不会动任何条目的标签（后端 eagle_taggroup.taggroup_delete 同样只删分组）。 */
/* 分组颜色调色板（3.5.9）：展开哪一个分组由 TGG_COLOR_FOR 记着（同一时刻只开一个），
   点色块直接 POST /api/taggroup/update 的 patch.color；「清除」传空串 ——
   后端 eagle_taggroup.py:150-156 见空值是把键删掉，不是写空串。 */
let TGG_COLOR_FOR = null;
function tagGroupRowsHtml(){
  const groups = state.tagGroups || [];
  if(!groups.length) return '<div class="sugempty">还没有分组。分组只是把标签归归类，删分组不会删掉任何标签。</div>';
  const have = new Set((state.tags || []).map(t => String(t.name).toLowerCase()));
  const out = [];
  for(const g of groups){
    const tags = g.tags || [];
    const miss = tags.filter(x => !have.has(String(x).toLowerCase())).length;
    const n = tags.length + (miss ? '（' + miss + ' 个已不在库里）' : '');
    /* 颜色圆点走内联 --tgc；颜色为空时不留 style，无颜色的分组行与加颜色功能之前逐字节一致。 */
    out.push('<div class="mi" data-tgg="' + esc(g.id) + '">'
      + '<button class="tggdot" data-tggcolor title="分组颜色"' + (g.color ? ' style="--tgc:' + esc(g.color) + '"' : '') + '></button>'
      + '<span>' + esc(g.name) + '</span>'
      + '<span style="margin-inline-start:auto;color:var(--text-3)">' + n + '</span>'
      + '<button class="fsx" data-tggtag title="选择组里的标签">' + ICON.tag + '</button>'
      + '<button class="fsx" data-tggname title="重命名分组">' + ICON.rename + '</button>'
      + '<button class="fsx" data-tggdel title="删除分组">' + ICON.trash + '</button></div>');
    if(TGG_COLOR_FOR === g.id)
      out.push('<div class="tggpal" data-tggpal="' + esc(g.id) + '">'
        + TAG_COLORS.map(c => '<button class="tgsw' + (String(g.color || '').toLowerCase() === c.hex.toLowerCase() ? ' on' : '')
            + '" data-tggc="' + c.hex + '" title="' + c.label + '" style="background:' + c.hex + '"></button>').join('')
        + '<button class="tgsw tgswx" data-tggcx title="清除颜色">' + ICON.close + '</button></div>');
  }
  return out.join('');
}
function dlgTagGroupColor(gid){
  TGG_COLOR_FOR = (TGG_COLOR_FOR === gid) ? null : gid;
  const host = $('#dlgTggList'); if(host) host.innerHTML = tagGroupRowsHtml();
}
function dlgTagGroupSetColor(gid, hex){
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  const g = (state.tagGroups || []).find(x => x.id === gid); if(!g) return;
  TGG_COLOR_FOR = null;
  postOp('/api/taggroup/update', { id: gid, patch: { color: hex } },
    hex ? '已设置分组「' + g.name + '」的颜色' : '已清除分组「' + g.name + '」的颜色');
}
function dlgTagGroupNew(){
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  askText('新建标签分组', '', n => postOp('/api/taggroup/create', { name: n, tags: [] }, '已新建分组「' + n + '」'));
}
function dlgTagGroupRename(gid){
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  const g = (state.tagGroups || []).find(x => x.id === gid); if(!g) return;
  askText('重命名分组', g.name, n => postOp('/api/taggroup/update', { id: gid, patch: { name: n } }, '已改名为「' + n + '」'));
}
function dlgTagGroupDelete(gid){
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  const g = (state.tagGroups || []).find(x => x.id === gid); if(!g) return;
  if(!confirm('删除分组「' + g.name + '」？组里的标签不会被删掉。')) return;
  postOp('/api/taggroup/delete', { id: gid }, '已删除分组「' + g.name + '」（标签保留）');
}
function dlgTagGroupTags(gid){
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  const g = (state.tagGroups || []).find(x => x.id === gid); if(!g) return;
  const cur = new Set((g.tags || []).map(s => String(s).toLowerCase()));
  const have = (state.tags || []).map(t => t.name);
  /* 组里有、但库里已经找不到的标签名也列出来：保存时不该把它们静默丢掉。 */
  const extra = (g.tags || []).filter(n => !have.some(h => h.toLowerCase() === String(n).toLowerCase()));
  const all = have.concat(extra);
  openDlg('<div class="dtitle">分组「' + esc(g.name) + '」的标签</div>'
    + '<div class="suggest" id="dlgGgChips">' + (all.length
      ? all.map(t => '<span class="tagchip' + (cur.has(String(t).toLowerCase()) ? ' on' : '') + '" data-gt="' + esc(t) + '">' + esc(t) + '</span>').join('')
      : '<span class="sugempty">库里还没有标签。先在条目上打标签，再回来归类。</span>') + '</div>'
    + '<div class="sethint">点标签切换是否归入本组。分组只是归类，不会改动任何条目的标签。</div>'
    + '<div class="drow"><button class="btn" data-close>取消</button><button class="btn primary" id="dlgGgOk">保存</button></div>');
  $('#dlgGgChips').onclick = e => { const c = e.target.closest('[data-gt]'); if(c) c.classList.toggle('on'); };
  $('#dlgGgOk').onclick = () => {
    const tags = [...$('#dlgGgChips').querySelectorAll('[data-gt].on')].map(c => c.dataset.gt);
    closeDlg();
    postOp('/api/taggroup/update', { id: gid, patch: { tags: tags } }, '已更新分组「' + g.name + '」的标签');
  };
}

$('#folders').oncontextmenu = e => {
  const li = e.target.closest('li'); if(!li || !li.dataset.folder) return;
  e.preventDefault();
  const fid = li.dataset.folder;
  const f = state.folders.find(x => x.id === fid) || {};
  showCtx(e.clientX, e.clientY, [
    /* 右键排除：与筛选面板里的 folder!= 记号同一条路径（含全部子孙） */
    { label: '排除此文件夹', icon: 'close', run: () => toggleExclude('folder', fid) },
    { label: '新建子文件夹…', icon: 'plus', run: () => askText('新建子文件夹', '',
        n => postOp('/api/folder/create', { name: n, parentId: fid }, `已新建「${n}」`)) },
    { label: '重命名…', icon: 'tag', run: () => askText('重命名文件夹', f.name || '',
        n => postOp('/api/folder/rename', { id: fid, name: n }, '已重命名文件夹')) },
    { label: '排序方式…', icon: 'rows', run: () => dlgFolderSort(fid, f.name) },
    { label: '删除文件夹', icon: 'trash', danger: 1, run: () => {
        if(confirm(macText(`删除文件夹「${f.name || fid}」？里面的条目会变成未分类（可用 Ctrl+Z 撤销）。`)))
          postOp('/api/folder/delete', { id: fid, recursive: false }, '已删除文件夹');
      } }
  ]);
};

/* ===== 多库切换：最近打开 + 目录浏览 + 手填路径 =====
   切库是服务端做的（它换掉内存里的索引，并把新路径写回 library.txt），
   前端拿到成功响应后 reload 一下就进新库了。 */
async function switchLibrary(path){
  try{
    const res = await api('/api/library/switch', { path });
    const d = res.data || {};
    closeDlg();
    /* 服务端说「已经在这个库里了」也要 reload：DOM 可能落后于服务端（上一次切换没走到
       reload / 在别处切过库），而侧栏与右上角的人物计数都来自服务端 —— 重载是唯一能保证
       两者一致的动作。 */
    if(typeof clearHiBmpPool === 'function') clearHiBmpPool();
    if(d.changed === false){ toast('已经在这个库里了'); setTimeout(()=>location.reload(), 350); return; }
    toast('已切到「' + d.name + '」· ' + d.itemCount + ' 条');
    setTimeout(()=>location.reload(), 350);
  }catch(e){ toast('切换失败：' + e.message, 'err'); }
}

/* 路径只取父目录：库名已经在左边一列里，整条路径会把名称挤扁 —— 实测最近打开第 8 行
   名称被压到 35px 并折行压到路径上。父目录足够区分同名库，也更短。 */
const libDir = p => {
  const s = String(p || '');
  const i = Math.max(s.lastIndexOf('\\'), s.lastIndexOf('/'));
  if(i === 0) return s[0];
  return i > 0 ? s.slice(0, i) : s;
};

async function dlgLibrary(){
  let info = null;
  try{ info = (await api('/api/libraries')).data || {}; }
  catch(e){ toast('读库列表失败：' + e.message, 'err'); return; }
  const cur = info.current || {}, recent = info.recent || [];
  const start = info.hint || '';
  const normPath = p => {
    let s = String(p || '').trim().replace(/\\/g, '/');
    if(s.length > 1) s = s.replace(/\/+$/, '');
    return (IS_MAC ? s : s.toLowerCase());
  };
  const browseRoot = normPath(info.hint || '');
  const curKey = normPath(cur.path || '');
  const isCur = p => normPath(p) === curKey;
  /* 最近打开行：名称吃满剩余宽度 + 省略号，父目录只作消歧（单独截断）。
     当前库整行高亮并挂「当前」标记，省得点下去才发现「已经在这个库里了」。 */
  const libRow = (p, name) =>
    '<div class="mi librow" data-lib="' + esc(p) + '" tabindex="0"' + (isCur(p) ? ' aria-current="true"' : '') + '>'
      + '<span class="libname">' + esc(name || '') + '</span>'
      + (isCur(p) ? '<span class="libnow">当前</span>' : '')
      + '<span class="libdir">' + esc(libDir(p)) + '</span></div>';
  openDlg('<div class="dtitle">切换库</div>'
    + '<div class="libcur"><span class="libcur-name">' + esc(cur.name || '') + '</span>'
    + '<span class="libcur-path">' + esc(cur.path || '') + '</span></div>'
    + '<div class="libsect"><span>最近打开</span></div>'
    + '<div class="fcol liblist" id="dlgLibRecent">'
    + (recent.length ? recent.map(r => libRow(r.path, r.name)).join('')
        : '<div class="sugempty">还没有打开过别的库。用下面的「浏览」或直接粘贴 .library 路径。</div>')
    + '</div>'
    + '<div class="libsect"><span>浏览</span><span class="libcwd" id="dlgLibCwd"></span></div>'
    + '<div class="fcol liblist" id="dlgLibList"></div>'
    + '<input class="inp" id="dlgLibPath" placeholder="也可以直接粘贴 .library 路径后回车" autocomplete="off">'
    + '<div class="drow"><button class="btn" data-close>关闭</button>'
    + '<button class="btn primary" id="dlgLibOpen">打开</button></div>');

  const showDir = d => {
    $('#dlgLibCwd').textContent = d.path || '';
    const rows = [];
    /* 已在边界目录（库的父目录）时，再往上必被服务端拒绝：标成 .off，别让用户白点。 */
    const atRoot = !!browseRoot && normPath(d.path) === browseRoot;
    if(d.parent) rows.push('<div class="mi librow' + (atRoot ? ' off' : '') + '"'
      + (atRoot ? '' : ' tabindex="0"') + ' data-nav="' + esc(d.parent) + '"><span class="libname">↑ 上级目录</span></div>');
    (d.libraries || []).forEach(l => rows.push('<div class="mi librow' + (l.valid ? '' : ' off') + '"'
      + (l.valid ? ' tabindex="0"' : '') + ' data-lib="' + esc(l.path) + '"' + (l.valid ? '' : ' data-nolib="1"') + '>'
      + '<span class="libname">' + esc(l.name) + '</span>'
      + '<span class="libdir">' + (l.valid ? '库' : '不是库') + '</span></div>'));
    (d.dirs || []).forEach(x => rows.push('<div class="mi librow" tabindex="0" data-nav="' + esc(x.path) + '">'
      + '<span class="libname">' + esc(x.name) + '</span><span class="libdir">目录</span></div>'));
    $('#dlgLibList').innerHTML = rows.join('') || '<div class="sugempty">（没有子目录）</div>';
  };
  let browseSeq = 0;
  const browse = async p => {
    const my = ++browseSeq;                    // 连点目录时晚到的响应不能覆盖新的
    try{
      const d = (await api('/api/fs?path=' + encodeURIComponent(p))).data || {};
      if(my !== browseSeq) return;
      showDir(d);
    }
    catch(e){
      if(my !== browseSeq) return;
      /* 越界（服务端 api_handlers_read.py 的 code=outside_browse_root）不是故障，是走到了
         允许浏览的边界：换成一条可执行的出路，而不是「打不开目录」。 */
      if(e.code === 'outside_browse_root')
        toast('已到允许浏览的边界，请粘贴完整 .library 路径，或从上方『最近打开』选择', 'err');
      else toast('打不开目录：' + e.message, 'err');
    }
  };
  const onPick = e => {
    const lib = e.target.closest('[data-lib]');
    /* 「不是库」的行（data-nolib）不能当库切过去；渲染侧也加了 .off（不可点、不进 Tab） */
    if(lib){ if(lib.classList.contains('off')) return; switchLibrary(lib.dataset.lib); return; }
    const nav = e.target.closest('[data-nav]');
    if(nav){ if(nav.classList.contains('off')) return; browse(nav.dataset.nav); }
  };
  $('#dlgLibRecent').onclick = onPick;
  $('#dlgLibList').onclick = onPick;
  /* 键盘：行本身可聚焦（tabindex=0），↑/↓ 在同一列表内移动，Enter / 空格 选中。
     原先列表行不进 Tab 序列，只能靠鼠标点。 */
  $('#dialog').onkeydown = e => {
    const row = e.target.closest && e.target.closest('.librow');
    if(e.key === 'Enter' || e.key === ' '){
      if(row && !row.classList.contains('off')){ e.preventDefault(); onPick({ target: row }); }
      return;
    }
    if((e.key !== 'ArrowDown' && e.key !== 'ArrowUp') || !row) return;
    e.preventDefault();
    const rows = Array.from(row.parentElement.querySelectorAll('.librow:not(.off)'));
    const next = rows[rows.indexOf(row) + (e.key === 'ArrowDown' ? 1 : -1)];
    if(next) next.focus();
  };
  $('#dlgLibOpen').onclick = () => {
    const v = $('#dlgLibPath').value.trim();
    if(!v){ toast('请先填写库路径', 'err'); return; }
    switchLibrary(v);
  };
  $('#dlgLibPath').onkeydown = e => { if(e.key === 'Enter') $('#dlgLibOpen').onclick(); };
  browse(start);
}

$('#libSwitch').onclick = dlgLibrary;
$('#libname').onclick = dlgLibrary;
/* cursor:pointer 与省略号规则在 layout.css 的 #libname 上；title 这里只是初始值，
   api.js:21 加载完库信息后会换成「路径 · Eagle 版本」。 */
$('#libname').title = '切换库…';

/* 缺失文件报告：原文件被外部删掉/挪走时，Eagle 里条目还在、图还在，但打不开原图。
   这里列出"本来该在哪"，方便自己去把文件找回来。 */
async function dlgMissing(){
  let data;
  try{ data = (await api('/api/missing')).data || {}; }
  catch(e){ toast('扫描失败：' + e.message, 'err'); return; }
  const items = data.items || [];
  openDlg(`<div class="dtitle">缺失文件（${data.alive || 0} 个可用 / 共 ${data.total || 0} 个）</div>
    <div style="color:var(--text-3);font-size:var(--f12);margin-bottom:6px">
      条目还在库里（标签、评分、备注都保留），但原文件已不在磁盘上。</div>
    <div class="fcol" id="dlgMissList" style="max-height:min(52vh,420px)">${items.length ? items.map(it =>
      `<div style="border-bottom:1px solid var(--line);padding:6px 0">
         <div style="font-size:var(--f12)">${esc(it.name || '')}${it.isDeleted ? '（回收站）' : ''}</div>
         <div style="color:var(--text-3);font-size:var(--f11,11px);word-break:break-all">${esc(it.expectPath || '')}</div>
         ${canWrite() ? '<button class="btn" data-relink="' + esc(it.id) + '">重新定位…</button>' : ''}
       </div>`).join('') : '<div style="color:var(--text-3)">没有缺失的文件</div>'}</div>
    <div class="drow"><button class="btn" data-close>关闭</button>
      ${items.length ? '<button class="btn" id="dlgMissCopy">复制路径列表</button>' : ''}
      <button class="btn primary" id="dlgMissView">只看缺失</button></div>`);
  if(items.length){
    $('#dlgMissCopy').onclick = () => copyText(
      items.map(it => it.expectPath).filter(Boolean).join('\n'), `已复制 ${items.length} 条路径`);
  }
  $('#dlgMissList').onclick = e => {
    const b = e.target.closest('[data-relink]');
    if(b) dlgRelink(items.find(x => x.id === b.dataset.relink));
  };
  $('#dlgMissView').onclick = () => { closeDlg(); setView('missing'); };
}

/* 重新定位（方案 §3.1 3.1.6）：原文件被外部挪走后，把它复制回条目原本该在的位置。
   只往库里复制一份 —— 你选的那个文件不会被移动、改名或删除，库里多出来的这份走撤销日志，
   随时能撤（eagle_missing.relink → op=missing-relink）。绝对路径只能从 Electron 的 preload 拿
   （webUtils.getPathForFile，见 dnd.js 的同一约定）；纯浏览器里退回手动粘贴完整路径。 */
function dlgRelink(it){
  if(!it) return;
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  openDlg('<div class="dtitle">重新定位原文件</div>'
    + '<div style="font-size:var(--f12)">' + esc(it.name || '') + '</div>'
    + '<div style="color:var(--text-3);font-size:var(--f11,11px);word-break:break-all;margin:4px 0 8px">'
    + '会复制到：' + esc(it.expectPath || '') + '</div>'
    + '<div class="row"><button class="btn" id="dlgRlPick">选择文件…</button>'
    + '<input type="file" id="dlgRlFile" style="display:none"></div>'
    + '<input class="inp" id="dlgRlPath" placeholder="或直接粘贴文件的完整路径" style="width:100%">'
    + '<div style="color:var(--text-3);font-size:var(--f11,11px);margin-top:6px">'
    + '只往库里复制一份，原文件保留；写库会记撤销日志。</div>'
    + '<div class="row"><button class="btn" data-close>取消</button>'
    + '<button class="btn primary" id="dlgRlGo">复制到库内</button></div>');
  $('#dlgRlPick').onclick = () => $('#dlgRlFile').click();
  $('#dlgRlFile').onchange = e => {
    const fl = (e.target.files || [])[0];
    if(!fl) return;
    const br = window.eagleShell;
    const p = br ? br.getPathForFile(fl) : (fl.path || '');
    if(p) $('#dlgRlPath').value = p;
    else toast('这个环境拿不到绝对路径，请手动粘贴完整路径', 'err');
  };
  $('#dlgRlGo').onclick = async () => {
    const p = $('#dlgRlPath').value.trim();
    if(!p){ toast('请先选择文件或粘贴完整路径', 'err'); return; }
    if(!confirm('把\n' + p + '\n复制到库内：\n' + (it.expectPath || '') + '\n\n原文件保留，可撤销。')) return;
    closeDlg();
    await postOp('/api/missing/relink', { id: it.id, path: p }, '已重新定位：' + (it.name || ''));
  };
}

/* 缩略图缓存：Eagle 自带的 320px 图是库里的，我们只在库外缓存"更大尺寸 + 库里没有的"。
   清掉只是让它们下次重新生成，库本身一个字节不动。 */
async function dlgCache(){
  let d;
  try{ d = (await api('/api/cache')).data || {}; }
  catch(e){ toast('读缓存信息失败：' + e.message, 'err'); return; }
  openDlg(`<div class="dtitle">缩略图缓存</div>
    <div style="font-size:var(--f12);line-height:1.9">
      <div>文件数：<b>${d.files || 0}</b></div>
      <div>占用：<b>${fmtSize(d.bytes || 0)}</b>${d.maxBytes
        ? ` <span style="color:${d.over ? 'var(--warn)' : 'var(--text-3)'}">/ 上限 ${fmtSize(d.maxBytes)}${
            d.over ? '（已超，生成时按最旧自动回收）' : ''}</span>` : ' <span style="color:var(--text-3)">/ 不限</span>'}</div>
      <div style="color:var(--text-3);word-break:break-all;margin-top:4px">${esc(d.dir || '')}</div>
      <div style="color:var(--text-3);margin-top:6px">
        ${d.generate ? '这些是库外生成的派生图（更大尺寸、或库里本来没缩略图的条目）。'
                     : '服务以 --no-generate 启动，不会生成新缓存。'}</div>
    </div>
    <div class="drow"><button class="btn" data-close>关闭</button>
      ${(d.maxBytes && d.over) ? '<button class="btn" id="dlgCachePrune">裁剪到上限</button>' : ''}
      ${d.files ? '<button class="btn primary" id="dlgCacheClear">清空缓存</button>' : ''}</div>`);
  const pruneBtn = $('#dlgCachePrune');
  if(pruneBtn) pruneBtn.onclick = async () => {
    try{
      const r = (await api('/api/cache/prune', {})).data || {};
      closeDlg();
      toast(`已回收 ${r.removed || 0} 个文件，释放 ${fmtSize(r.bytes || 0)}`
            + (r.over ? `；仍超出上限（${fmtSize(r.total || 0)}）—— 新写的文件有 60 秒保护期` : ''));
    }catch(e){ toast('裁剪失败：' + e.message, 'err'); }
  };
  if(d.files){
    $('#dlgCacheClear').onclick = async () => {
      if(!confirm(`清空 ${d.files} 个缓存文件（${fmtSize(d.bytes || 0)}）？\n库里的原图和 Eagle 自带缩略图都不受影响，只是下次看大图要重新生成。`)) return;
      try{
        const r = (await api('/api/cache/clear', {})).data || {};
        closeDlg();
        toast(`已清理 ${r.removed || 0} 个文件，释放 ${fmtSize(r.bytes || 0)}`);
      }catch(e){ toast('清理失败：' + e.message, 'err'); }
    };
  }
}

/* ===== 库级快照 / 回滚（S4，方案 §4.5）=====
   快照是库文件的逐字节副本，落在**库外**目录（eagle_backup.py:194）。create / delete 只写库外，
   只读模式下也能用；只有 restore 会写库。清单先拉进 SNAP，面板渲染只读 SNAP —— 换主题 / 主色
   会重渲染整个面板，不能每次都再请求一遍。 */
let SNAP = { list: [], status: {}, err: '' };
let SNAP_PENDING = null;                       /* 已渲染二次确认、等用户点「确认」的还原点操作 */
async function loadSnaps(){
  try{
    const d = (await api('/api/snapshot/list')).data || {};
    SNAP = { list: d.snapshots || [], status: d.status || {}, err: '' };
  }catch(e){
    /* 读不到不清空面板：把原因记下来，「数据」区照常渲染并说明（其余分区不受影响） */
    SNAP = { list: [], status: {}, err: e.message || '读取失败' };
  }
  return SNAP;
}
/* manifest 的时间是带时区的 ISO 串（eagle_backup.py:219），fmtDate 只认毫秒数；还原点的粒度
   到秒，日期不够用，这里按本地时区显示到分钟。 */
function snapWhen(v){
  const t = Date.parse(String(v || ''));
  if(!t) return String(v || '未知时间');
  const d = new Date(t), p = n => String(n).padStart(2, '0');
  return d.getFullYear() + '-' + p(d.getMonth()+1) + '-' + p(d.getDate())
       + ' ' + p(d.getHours()) + ':' + p(d.getMinutes());
}
/* 二次确认：恢复是写库操作，必须先让用户看见「恢复到哪个点」与「恢复前会自动再留一份」。
   就地渲染确认块（不用 confirm()）—— 设置面板的 onclick 分派能直接接管这两个按钮。 */
function snapConfirm(kind, id){
  const m = (SNAP.list || []).find(x => String(x.id) === String(id));
  if(!m){ toast('还原点已不在列表里，请重新打开设置面板', 'err'); return; }
  const box = $('#setSnapConfirm'); if(!box) return;
  SNAP_PENDING = { kind: kind, id: id };
  const what = esc(snapWhen(m.time)) + (m.label ? '（' + esc(m.label) + '）' : '');
  box.innerHTML = kind === 'restore'
    ? '<div class="sethint" style="color:var(--text-2);line-height:1.7">恢复到还原点 ' + what
      + '？会把库里的索引 / 标签 / 收藏夹 / 排序（metadata.json、tags.json、saved-filters.json、mtime.json）'
      + '逐字节写回快照那一刻。<b>恢复前会自动再留一份</b>当前状态的还原点，出问题还能再滚回来，'
      + '恢复完成后会把那份还原点的 id 告诉你。</div>'
      + '<div class="sethint" style="color:var(--text-3);line-height:1.7">注意：快照只覆盖库根这 4 个索引文件，'
      + '快照之后新导入的图片文件不会被删除 —— 恢复后条目数不一定等于快照那一刻。</div>'
      + '<div class="setseg"><button class="btn" id="setSnapConfirmNo">取消</button>'
      + '<button class="btn primary" id="setSnapConfirmGo">确认恢复</button></div>'
    : '<div class="sethint" style="color:var(--text-2);line-height:1.7">删除还原点 ' + what
      + '？只删库外目录里的这份副本，库本身一个字节不动。</div>'
      + '<div class="setseg"><button class="btn" id="setSnapConfirmNo">取消</button>'
      + '<button class="btn primary" id="setSnapConfirmGo">确认删除</button></div>';
}
async function snapRun(kind, id){
  const box = $('#setSnapConfirm'); if(box) box.innerHTML = '';
  SNAP_PENDING = null;
  /* restore 走 /api/snapshot/restore（写库，服务端 _guard_write），只读模式下按钮已禁用，
     这里再挡一次是为了「说明原因」而不是静默失败。 */
  if(kind === 'restore' && !canWrite()){ toast('只读模式：不能恢复到库（恢复要写库）', 'err'); return; }
  try{
    if(kind === 'restore'){
      const r = (await api('/api/snapshot/restore', {id: id, safety: true})).data || {};
      toast('已恢复 ' + ((r.restored || []).length) + ' 个索引文件'
            + ((r.removed || []).length ? '，删掉 ' + r.removed.length + ' 个' : '')
            + '；恢复前自动留了一份还原点' + (r.safety ? '：' + r.safety + '（出问题可以用它再滚回来）' : ''));
      await refreshLibraryMeta(); await reload();
    }else{
      await api('/api/snapshot/delete', {id: id});
      toast('已删除还原点（只删了库外副本，库本身不动）');
    }
    dlgSettings();
  }catch(e){ toast((kind === 'restore' ? '恢复失败：' : '删除还原点失败：') + e.message, 'err'); }
}

/* ===== 回收站保留期（3.10.6）=====
   复用 S4 那套「就地渲染二次确认」：先拉 /api/trash 算出「早于 N 天的有几条」，让用户看见
   数字再确认；清理走 /api/trash/purge → 后端复用 trash_empty（库外隔离区，永不 rm）。
   前端只做提示与钳制，days 的合法性由后端再判一次（0 / 负数 → 400 bad_days）。 */
function trashDays(){
  const el = $('#setTrashDays');
  const n = parseInt((el && el.value) || '30', 10);
  return (isFinite(n) && n >= 1) ? Math.min(n, 3650) : 30;
}
function trashPurgeClear(){
  const box = $('#setTrashConfirm'); if(box) box.innerHTML = '';
}
async function trashPurgeConfirm(){
  const box = $('#setTrashConfirm'); if(!box) return;
  const days = trashDays();
  let rows = [];
  try{ rows = (((await api('/api/trash')).data || {}).items) || []; }
  catch(e){ toast('读回收站失败：' + e.message, 'err'); return; }
  const cut = Date.now() - days * 86400000;
  const has = r => typeof r.deletedTime === 'number' && r.deletedTime > 0;
  const old = rows.filter(r => has(r) && r.deletedTime <= cut);
  const noT = rows.filter(r => !has(r));
  box.innerHTML = '<div class="sethint" style="color:var(--text-2);line-height:1.7">'
    + (old.length
        ? '把回收站里删除时间早于 ' + days + ' 天前的 <b>' + old.length + '</b> 条搬进库外隔离区？'
          + '不是真删 —— 隔离区里的 <id>.info 可以直接搬回来，同时会写一条撤销日志。'
        : '回收站里没有删除时间早于 ' + days + ' 天前的条目，点了不会发生任何变化。')
    + (noT.length ? '<br>另有 ' + noT.length + ' 条没有删除时间（老数据），一律跳过。' : '')
    + '</div>'
    + '<div class="setseg"><button class="btn" id="setTrashPurgeNo">取消</button>'
    + '<button class="btn primary" id="setTrashPurgeGo"' + (old.length ? '' : ' disabled')
    + '>确认清理</button></div>';
}
async function trashPurgeRun(){
  trashPurgeClear();
  const days = trashDays();
  try{
    const r = (await api('/api/trash/purge', {days: days})).data || {};
    toast('已清理 ' + (r.removed || 0) + ' 条（搬到库外隔离区）'
          + (r.skippedNoTime ? '；跳过 ' + r.skippedNoTime + ' 条没有删除时间的' : ''));
    await refreshLibraryMeta(); await reload(); dlgSettings();
  }catch(e){ toast('清理失败：' + e.message, 'err'); }
}

/* 设置面板：外观 / 浏览 / 缓存 / 数据 / 关于，改动即时生效并持久化 */
async function dlgSettings(){
  const seq = ++DLG_SEQ;
  const [libR, cacheR, watchR] = await Promise.all([
    api('/api/library').catch(e => ({_err: e})),
    api('/api/cache').catch(() => null),
    api('/api/watch/status').catch(() => null),
    loadSnaps(),
  ]);
  if(seq !== DLG_SEQ) return;
  if(libR && libR._err){ toast('读库信息失败：' + libR._err.message, 'err'); return; }
  const lib = (libR && libR.data) || {};
  const cache = (cacheR && cacheR.data) || {};
  const watch = (watchR && watchR.data) || null;
  renderSettings(lib, cache, watch);
}

/* 设置面板分区（Eagle 3.12.4）：面板已经很长（外观 / 快捷键 / 缓存 / 监视 / 数据 / 关于），
   一次只显示一区，顶部横排入口切换。所有分区始终渲染进 DOM，非当前区带 hidden ——
   冒烟脚本与其它代码都按 id 直接读控件，隐藏不影响；切换也不需要重建面板之外的任何东西。 */
const SETSECS = [
  { id:'appearance', label:'外观' },
  { id:'keys',       label:'快捷键' },
  { id:'cache',      label:'缓存' },
  { id:'watch',      label:'监视' },
  { id:'data',       label:'数据' },
  { id:'about',      label:'关于' },
];
let SETSEC = 'appearance';
function setsecOpen(id){
  return '<div class="setsec" data-setsec-body="' + id + '"' + (id === SETSEC ? '' : ' hidden') + '>';
}
/* 快捷键分区（3.12.5 / 3.13.11）：清单来自 keys.js 的 KEY_COMMANDS —— 一处定义、多处引用，
   改键入口与速查对话框不会再各写一份表。只显示「当前生效键位」，改过的多一个「恢复默认」。 */
function keySectionHtml(){
  const groups = [];
  KEY_COMMANDS.forEach(c => { if(groups.indexOf(c.group) < 0) groups.push(c.group); });
  const row = c => {
    const custom = keyIsCustom(c.id);
    return '<div class="keyrow"><span class="keylbl">' + esc(c.label) + '</span>'
      + '<button class="btn keybtn' + (custom ? ' on' : '') + '" data-keyrec="' + c.id
      + '" title="点击后按下新的组合键">' + esc(keyLabel(keyOf(c.id))) + '</button>'
      + (custom ? '<button class="btn" data-keyreset="' + c.id + '">恢复默认</button>' : '')
      + '</div>';
  };
  const n = keyOverrideCount();
  return '<div class="setrow"><div class="setlbl">快捷键</div>'
    + groups.map(g => '<div class="keygrp">' + esc(g) + '</div>'
        + KEY_COMMANDS.filter(c => c.group === g).map(row).join('')).join('')
    + macText('<div class="sethint">点键位按钮后按下新的组合键（Esc 取消录制）。单字符键必须带 Ctrl 或 Alt，'
    + '否则在搜索框里打字会误触；与其它命令冲突会被拒绝。改键只影响本机这份偏好，随时可恢复默认。</div>')
    + '<div class="setseg"><button class="btn" id="setKeyResetAll"' + (n ? '' : ' disabled') + '>'
    + (n ? ('全部恢复默认（' + n + ' 项已改）') : '全部恢复默认') + '</button>'
    + '<button class="btn" id="setKeyHelp">快捷键速查</button></div>'
    + '</div>';
}
function renderSettings(lib, cache, watch){
  const seg = (attr, val, cur, label) =>
    '<button class="btn sbtn' + (String(cur) === String(val) ? ' on' : '') +
    '" data-' + attr + '="' + val + '">' + label + '</button>';
  const tc = cache.thumbCache || cache || {};
  const wr = lib.write || state.write || {};
  const wtext = !wr.enabled ? '只读（服务以 --read-only 启动）'
    : (wr.blockedByEagle ? '暂停写入（Eagle 正打开这个库）' : '可写');
  const cacheLine = (tc.files != null) ? (tc.files + ' 个文件 · ' + fmtSize(tc.bytes || 0))
    : (tc.generated != null ? ('已生成 ' + tc.generated + ' 张 · 命中 ' + (tc.hits || 0) + ' 次') : '暂无缓存统计');
  /* 监视文件夹：后端拿不到时 watch=null，整段退化成「未接线」说明，不影响其它分区 */
  const wch = watch || {};
  const wdirs = Array.isArray(wch.dirs) ? wch.dirs : [];
  const wOk = !!watch;
  const wStat = wOk
    ? ('上次扫描 ' + (wch.lastScanAt ? fmtDate(wch.lastScanAt) : '尚未扫描')
       + ' · 上次导入 ' + (wch.lastImported || 0) + ' 个' + (wch.scanning ? ' · 扫描中…' : ''))
    : '监视后端未接线（/api/watch/status 不可用）';
  const sw = ACCENTS.map((a, i) =>
    '<button class="swbtn' + (i === ACCENT ? ' on' : '') + '" data-setaccent="' + i +
    '" title="' + esc(a.name) + '" style="background:' + (isLightTheme(THEME) ? a.light : a.hex) + '"></button>').join('');
  /* 还原点清单来自 SNAP（dlgSettings 已拉过一次）：换主题 / 主色会重渲染面板，不能每次都再请求。
     恢复按钮在不可写时禁用（服务端 h_post_32 有 _guard_write，会 403 read_only）。 */
  const sl = SNAP.list || [], ss = SNAP.status || {}, canRestore = canWrite();
  /* 回收站条数不用再发请求：/api/library 的 itemCount 含回收站，aliveCount 不含（api.js:39 同一算法） */
  const trashN = Math.max(0, (lib.itemCount || 0) - (lib.aliveCount == null ? (lib.itemCount || 0) : lib.aliveCount));
  const snapRows = sl.length ? sl.map(m =>
      '<div class="setseg"><span class="setpath" style="flex:1 1 auto;min-width:0">'
        + esc(snapWhen(m.time)) + ' · ' + (m.label ? esc(m.label) : '无备注') + ' · '
        + fmtSize(m.total || m.bytes || 0) + '</span>'
      + '<button class="btn" data-snaprestore="' + esc(m.id) + '"' + (canRestore ? ''
          : ' disabled title="只读模式：恢复要写库，暂时不可用"') + '>恢复到这点</button>'
      + '<button class="btn" data-snapdel="' + esc(m.id) + '">删除</button></div>').join('')
    : '<div class="sethint">还没有还原点。第一次留一个，之后随时可以退回来。</div>';
  const html = [
    '<div class="dtitle">设置</div>',
    /* 分区入口（3.12.4）：一次显示一区，避免一屏滚到底还要找 */
    '<div class="setnav">' + SETSECS.map(s => '<button class="btn' + (s.id === SETSEC ? ' on' : '')
      + '" data-setsec="' + s.id + '">' + s.label + '</button>').join('') + '</div>',
    '<div class="setbody">',
    setsecOpen('appearance'),
    '<div class="setrow"><div class="setlbl">外观</div><div class="setseg">',
    THEMES.map(t => seg('settheme', t.id, THEME, t.name)).join(''),   // 六套主题，属性名沿用 data-settheme
    '</div></div>',
    '<div class="setrow"><div class="setlbl">主色</div><div class="setseg">' + sw + '</div></div>',
    '<div class="setrow"><div class="setlbl">默认布局</div><div class="setseg">',
    LAYOUTS.map(l => seg('setlay', l.id, state.layout, l.label)).join(''),
    '</div></div>',
    /* 「默认缩放」一行随 5 档模型一起删除：它本来就是工具栏滑杆的镜像，连续化后要么排 73 个按钮、
       要么再放第二个滑杆（还会在拖动中被 renderSettings 重建），两者都不值得（历史决策见 docs/_sealed/重构方案.md 第七轮）。 */
    '<div class="setrow"><div class="setlbl">启动显示</div><div class="setseg">',
    '<label class="setchk"><input type="checkbox" id="setInsp"' + (state.inspector ? ' checked' : '') + '> 检查器</label>',
    '<label class="setchk"><input type="checkbox" id="setSide"' + (state.sidebar ? ' checked' : '') + '> 侧栏</label>',
    '</div></div>',
    '</div>', setsecOpen('keys'), keySectionHtml(), '</div>', setsecOpen('cache'),
    '<div class="setrow"><div class="setlbl">缩略图缓存</div>',
    '<div class="setkv"><span>' + esc(cacheLine) + '</span></div>',
    '<div class="setpath">' + esc(tc.dir || '—') + '</div>',
    '<div class="sethint">清空只影响库外的缓存副本；原图与 Eagle 自带缩略图不受影响。</div>',
    '<div class="setseg"><button class="btn" id="setCacheClear">清空缓存</button></div></div>',
    '</div>', setsecOpen('watch'),
    '<div class="setrow"><div class="setlbl">监视文件夹</div>',
    '<label class="setchk"><input type="checkbox" id="setWatch"' + (wch.enabled ? ' checked' : '')
      + (wOk ? '' : ' disabled') + '> 启用轮询自动导入</label>',
    '<div class="setkv"><span>' + (wdirs.length
      ? wdirs.length + ' 个目录 · 每 ' + (wch.interval || 30) + ' 秒扫描一次' : '还没有添加目录')
      + '</span></div>',
    wdirs.map(dir => '<div class="setseg"><span class="setpath">' + esc(dir)
      + '</span><button class="btn" data-watchrm="' + esc(dir) + '">移除</button></div>').join(''),
    '<div class="setseg"><input class="inp" id="setWatchDir" placeholder="' + (IS_MAC ? '~/Pictures/收件箱' : 'D:\\图片\\收件箱') + '"'
      + ' style="flex:1 1 auto;min-width:0"' + (wOk ? '' : ' disabled')
      + '><button class="btn" id="setWatchAdd"' + (wOk ? '' : ' disabled') + '>添加</button></div>',
    '<div class="setkv"><span>' + esc(wStat) + '</span></div>',
    (wch.lastError ? '<div class="sethint" style="color:var(--danger)">上次错误：'
      + esc(wch.lastError) + '</div>' : ''),
    '<div class="sethint">轮询不是实时：文件最长要等一个扫描间隔才被发现；两次扫描之间出现又消失的临时文件会被漏掉。启用后目录里已有的文件会先被导入一次。</div></div>',
    '</div>', setsecOpen('data'),
    '<div class="setrow"><div class="setlbl">数据</div>',
    '<div class="setpath">' + esc(lib.path || '—') + '</div>',
    '<div class="setkv"><span>' + (lib.itemCount || 0) + ' 条目 · ' + (lib.aliveCount || 0) + ' 可用 · ' +
      (lib.folders || []).length + ' 文件夹 · ' + (lib.tags || []).length + ' 标签</span></div>',
    '<div class="sethint">写入状态：' + esc(wtext) + '</div>',
    /* ---- 库级还原点（S4）：留一个 / 恢复到这点 / 删除。恢复是唯一的写库操作 ---- */
    '<div class="setkv"><span>还原点 ' + sl.length + ' 个 · 占用 ' + fmtSize(ss.totalBytes || 0) + '</span></div>',
    '<div class="setpath">' + esc(ss.dir || '未配置快照目录') + '</div>',
    (SNAP.err ? '<div class="sethint" style="color:var(--danger)">还原点读取失败：' + esc(SNAP.err) + '</div>' : ''),
    snapRows,
    '<div class="setseg"><input class="inp" id="setSnapLabel" placeholder="可选备注（例如：改标签之前）"'
      + ' style="flex:1 1 auto;min-width:0" autocomplete="off">'
      + '<button class="btn" id="setSnapCreate">立即留一个还原点</button></div>',
    '<div class="sethint">还原点是库根 4 个索引文件（metadata.json / tags.json / saved-filters.json / mtime.json）'
      + '的逐字节副本，存在库外目录；快照之后新导入的图片不在其中。留 / 删还原点不动库，只读模式下也能用。'
      + (canRestore ? '恢复会写库，恢复前会自动再留一份。'
                    : '恢复要写库，只读模式（或 Eagle 正打开本库）下不可用 —— 按钮已禁用。') + '</div>',
    '<div id="setSnapConfirm"></div>',
    /* ---- 库外导出变换（W6）：只写库外产物，不改库内任何字节，入口与库外文件操作并列 ---- */
    '<div class="setseg"><button class="btn" id="setExport">导出变换…</button>'
      + '<span class="sethint">（按格式 / 尺寸 / 质量导出选中条目到库外目录，默认只预览）</span></div>',
    /* ---- 库外文件操作通道（S5）：独立入口，不复用条目更新链 / 写操作按钮 ---- */
    '<div class="setseg"><button class="btn" id="setFsOps">库外文件操作…</button>'
      + '<span class="sethint">' + (fsOpsAuth() === 'deny' ? '（已拒绝授权，入口不可用）'
          : (fsOpsAuth() === 'allow' ? '（已授权写入库外目录）' : '（首次使用会先问一次）')) + '</span></div>',
    '<div class="sethint">独立通道：把选中条目的原文件复制 / 移出 / 隔离到你填写的库外目录，'
      + '不改库索引；「移出 / 隔离」会让原文件离开原位，条目随之显示为缺失文件。'
      + '删除只走隔离区（不是真删，可从隔离区搬回）。</div>',
    /* ---- 回收站保留期（3.10.6）：只清「删除时间早于 N 天」的条目，无 deletedTime 的老条目跳过 ---- */
    '<div class="setkv"><span>回收站 ' + trashN + ' 条</span></div>',
    '<div class="setseg"><input class="inp" id="setTrashDays" type="number" min="1" max="3650" value="30"'
      + ' style="width:76px;flex:0 0 auto" autocomplete="off"><span class="sethint">天</span>'
      + '<button class="btn" id="setTrashPurge"' + (canRestore ? ''
          : ' disabled title="只读模式：清理要写库，暂时不可用"') + '>清理更早的条目…</button></div>',
    '<div class="sethint">清理 = 把条目整个搬进库外隔离区（不是真删，可从隔离区搬回）并写一条撤销日志；'
      + '没有删除时间的旧条目一律跳过。<b>不做后台自动清理</b> —— 只有点这个按钮才会动。</div>',
    '<div id="setTrashConfirm"></div>',
    '</div>',
    '</div>', setsecOpen('about'),
    '<div class="setrow"><div class="setlbl">关于</div>',
    '<div class="setkv"><span>Eagle ' + esc(lib.applicationVersion || '?') + ' · M1 浏览器（端口 ' + (location.port || '?') + '）</span></div>',
    macText('<div class="sethint">Ctrl+1…8 视图（6 为标签管理）· Alt+1…4 布局 · / 搜索 · Ctrl+Alt+1/2 侧栏与检查器 · Ctrl+Alt+4…8 列表列 · Ctrl+Z 撤销 · 改键见「快捷键」分区</div></div>'),
    '</div>',
    '</div>',
    '<div class="drow"><button class="btn primary" data-close>完成</button></div>'
  ].join('');
  openDlg(html);
  const d = $('#dialog');
  d.onclick = e => {
    /* ---- 设置分区切换（3.12.4）：原地切换 hidden 与 .on，保留已输入内容且零重建开销 ---- */
    const sc = e.target.closest('[data-setsec]');
    if(sc){
      keyRecCancel();
      SETSEC = sc.dataset.setsec;
      d.querySelectorAll('[data-setsec]').forEach(b => b.classList.toggle('on', b.dataset.setsec === SETSEC));
      d.querySelectorAll('[data-setsec-body]').forEach(sec => { sec.hidden = sec.dataset.setsecBody !== SETSEC; });
      return;
    }
    /* ---- 快捷键分区（3.12.5 / 3.13.11）：改键 / 恢复默认 / 速查 ---- */
    const kr = e.target.closest('[data-keyrec]');
    if(kr){ keyRecStart(kr.dataset.keyrec); return; }
    const kz = e.target.closest('[data-keyreset]');
    if(kz){ resetKey(kz.dataset.keyreset); renderSettings(lib, cache, watch); return; }
    if(e.target.closest('#setKeyResetAll')){ resetAllKeys(); renderSettings(lib, cache, watch); return; }
    if(e.target.closest('#setKeyHelp')){ dlgShortcuts(); return; }
    const th = e.target.closest('[data-settheme]');
    if(th){ THEME = th.dataset.settheme; applyTheme(); applyAccent(); savePrefs(); renderSettings(lib, cache, watch); return; }
    const ac = e.target.closest('[data-setaccent]');
    if(ac){ ACCENT = Number(ac.dataset.setaccent); applyAccent(); savePrefs(); renderSettings(lib, cache, watch); return; }
    const ly = e.target.closest('[data-setlay]');
    if(ly){ setLayout(ly.dataset.setlay, true); renderSettings(lib, cache, watch); return; }
    if(e.target.closest('#setWatchAdd')){
      const inp = $('#setWatchDir');
      const dir = ((inp && inp.value) || '').trim();
      if(!dir){ toast('请先填写要监视的目录路径', 'err'); return; }
      api('/api/watch/dirs', { dir: dir }).then(() => dlgSettings())
        .catch(err => toast('添加监视目录失败：' + err.message, 'err'));
      return;
    }
    const rm = e.target.closest('[data-watchrm]');
    if(rm){
      api('/api/watch/dirs', { dir: rm.dataset.watchrm, remove: true }).then(() => dlgSettings())
        .catch(err => toast('移除监视目录失败：' + err.message, 'err'));
      return;
    }
    if(e.target.closest('#setCacheClear')){
      if(!confirm('清空缩略图缓存？库里的原图和 Eagle 自带缩略图都不受影响，只是下次看大图要重新生成。')) return;
      api('/api/cache/clear', {}).then(r => {
        const rr = (r && r.data) || {};
        toast('已清理 ' + (rr.removed || 0) + ' 个文件，释放 ' + fmtSize(rr.bytes || 0));
        dlgSettings();
      }).catch(err => toast('清理失败：' + err.message, 'err'));
      return;
    }
    /* ---- S4 还原点：留 / 恢复 / 删除 ---- */
    if(e.target.closest('#setExport')){ dlgExport(); return; }
    if(e.target.closest('#setFsOps')){ dlgFsOps(); return; }
    if(e.target.closest('#setSnapCreate')){
      const el = $('#setSnapLabel');
      const label = ((el && el.value) || '').trim();
      api('/api/snapshot/create', { label: label }).then(r => {
        const m = (r && r.data) || {};
        toast('已留还原点' + (m.label ? '：' + m.label : '') + ' · ' + fmtSize(m.total || m.bytes || 0));
        dlgSettings();
      }).catch(err => toast('留还原点失败：' + err.message, 'err'));
      return;
    }
    const sr = e.target.closest('[data-snaprestore]');
    if(sr){ snapConfirm('restore', sr.dataset.snaprestore); return; }
    const sd = e.target.closest('[data-snapdel]');
    if(sd){ snapConfirm('delete', sd.dataset.snapdel); return; }
    if(e.target.closest('#setSnapConfirmNo')){
      const box = $('#setSnapConfirm'); if(box) box.innerHTML = '';
      SNAP_PENDING = null; return;
    }
    if(e.target.closest('#setSnapConfirmGo')){
      const p = SNAP_PENDING;
      if(p) snapRun(p.kind, p.id);
      return;
    }
    /* ---- 回收站保留期（3.10.6）---- */
    if(e.target.closest('#setTrashPurge')){ trashPurgeConfirm(); return; }
    if(e.target.closest('#setTrashPurgeNo')){ trashPurgeClear(); return; }
    if(e.target.closest('#setTrashPurgeGo')){ trashPurgeRun(); return; }
  };
  const ci = $('#setInsp'); if(ci) ci.onchange = e => { setInspector(e.target.checked); };
  const cs = $('#setSide'); if(cs) cs.onchange = e => { setSidebar(e.target.checked); };
  const cw = $('#setWatch'); if(cw) cw.onchange = e => {
    const want = e.target.checked;
    api('/api/watch/toggle', { enabled: want }).then(() => dlgSettings())
      .catch(err => {
        e.target.checked = !want;
        toast('切换监视开关失败：' + err.message, 'err');
      });
  };
}

/* ===== 库外文件操作通道（S5，方案 §4.6）=====
   为什么单独一条通道：条目的写操作（postOp / write）改的是库元数据，会被只读模式与「Eagle 正打开本库」
   拦下；把原文件复制 / 移出 / 隔离到库外是另一件事 —— 服务端（src/eagle_fsops.py）不建 journal、
   不改库元数据、也永不 unlink（删除 = 搬进隔离区，manifest.json 记 src/dst/sha256 供搬回）。
   代价是它必须自己管授权：授权只做「用户知情」这一层，真正的边界是服务端的 dest_* / quarantine_root_*
   校验（目标必须显式给出、绝对路径、已存在、不在库目录内、不是盘符根）。
   注意「移出 / 隔离」只搬原文件：条目仍留在库里，原文件不在磁盘上 —— 之后显示为缺失文件。 */
const FSOPS_GRANT_KEY = 'trove.fsops.grant.v1';   /* 独立 key：theme.js:68 的 savePrefs 是整体覆盖，不能混用 */
let FSOPS_OP = 'copy';
const FSOPS_OPS = {
  copy:       { label: '复制到库外', argLabel: '目标目录（必须是已存在的绝对路径）', argPh: IS_MAC ? '~/Pictures/导出' : 'D:\\导出\\2024-06' },
  move:       { label: '移出库外', argLabel: '目标目录（必须是已存在的绝对路径）', argPh: IS_MAC ? '~/Pictures/导出' : 'D:\\导出\\2024-06' },
  quarantine: { label: '隔离（不是真删）', argLabel: '隔离区根目录（不存在会自动创建）', argPh: IS_MAC ? '~/Pictures/Trove-隔离区' : 'D:\\Trove-隔离区' },
  restore:    { label: '从隔离区搬回', argLabel: '隔离区根目录（必须已存在）', argPh: IS_MAC ? '~/Pictures/Trove-隔离区' : 'D:\\Trove-隔离区' }
};
function fsOpsAuth(){
  let v = null;
  try{ v = localStorage.getItem(FSOPS_GRANT_KEY); }
  catch(_){ return 'unknown'; }        /* 隐私模式 / 禁用存储：每次都问，不假装已授权 */
  return v === 'allow' ? 'allow' : (v === 'deny' ? 'deny' : 'unknown');
}
function fsOpsSetAuth(v){
  try{ localStorage.setItem(FSOPS_GRANT_KEY, v); }catch(_){ }
}
/* 首次使用的授权说明：写清「写哪儿 / 不写哪儿 / 怎么撤」再给两个明确出口。 */
function fsOpsAuthDlg(after){
  openDlg('<div class="dtitle">允许写入库外目录？</div>'
    + '<div class="sethint" style="line-height:1.8">「库外文件操作」会把选中条目的<b>原文件</b>复制、移出或隔离到'
    + '你填写的库外目录。它只写你指定的那个目录，<b>不改库里的索引、标签、评分</b>，也没有默认目录。</div>'
    + '<div class="sethint" style="line-height:1.8;color:var(--text-3)">「移出」和「隔离」会改变原文件的位置：'
    + '移出后原位置不再有它；隔离是把它搬进隔离区，<b>不是真删</b>，之后可以从隔离区搬回原路径。</div>'
    + '<div class="drow"><button class="btn" id="fsOpsDeny">不允许</button>'
    + '<button class="btn primary" id="fsOpsAllow">允许</button></div>');
  $('#fsOpsAllow').onclick = () => { fsOpsSetAuth('allow'); closeDlg(); if(after) after(); };
  $('#fsOpsDeny').onclick = () => {
    fsOpsSetAuth('deny'); closeDlg();
    toast('已拒绝：库外文件操作入口不可用（入口里可以重新授权）', 'warn');
  };
}
function fsOpsDeniedDlg(){
  openDlg('<div class="dtitle">库外文件操作已关闭</div>'
    + '<div class="sethint" style="line-height:1.8">你之前拒绝过「允许写入库外目录」，所以这个入口不可用。'
    + '它只会写你确认过的库外目录，不会在后台自己动文件。</div>'
    + '<div class="drow"><button class="btn" data-close>关闭</button>'
    + '<button class="btn primary" id="fsOpsRegrant">重新授权</button></div>');
  $('#fsOpsRegrant').onclick = () => fsOpsAuthDlg(dlgFsOps);
}
/* 二次确认文案：抽成纯函数（不读 DOM、不发请求）—— 执行前必须先显示「将影响 N 个文件 · 目标目录是 X」，
   X 就是用户填的那个值；抽出来也让冒烟测试能直接断言这两段文字。 */
function fsOpsConfirmHtml(op, n, arg){
  const target = esc(String(arg || ''));
  if(op === 'restore'){
    return '<div class="sethint" style="line-height:1.8">将从隔离区 <b>' + target
      + '</b> 把能找到的条目搬回各自的原路径：sha256 不符的会被拒绝，原路径被占用时用「名字 (2)」让位，'
      + '绝不覆盖现有文件。</div>'
      + '<div class="setseg"><button class="btn" id="fsOpsConfirmNo">取消</button>'
      + '<button class="btn primary" id="fsOpsConfirmGo">确认搬回</button></div>';
  }
  const head = '将影响 ' + n + ' 个文件 · ' + (op === 'quarantine' ? '隔离区根目录是 ' : '目标目录是 ') + target;
  const body = op === 'copy'
    ? '原文件留在原地，只在上面那个目录里多一份副本；库本身不动。'
    : (op === 'move'
        ? '原文件会被移进上面那个目录，原位置不再有它；条目还留在库里，但会变成「缺失文件」。'
        : '原文件会被搬进上面那个目录下按时间新建的子目录；<b>不是真删</b>，之后可以从隔离区搬回原路径。');
  return '<div class="sethint" style="line-height:1.8"><b>' + head + '</b><br>' + body + '</div>'
    + '<div class="setseg"><button class="btn" id="fsOpsConfirmNo">取消</button>'
    + '<button class="btn primary" id="fsOpsConfirmGo">确认执行</button></div>';
}
/* 执行：授权 → 参数 → 只读，三步全过才发请求。空 ids 只在「从隔离区搬回」时合法（= 搬回隔离区全部）。 */
async function fsOpsRun(op, ids, arg){
  const box = $('#fsOpsConfirm'); if(box) box.innerHTML = '';
  if(!canWrite()){ toast('只读模式（或 Eagle 正打开本库）：库外文件操作需要可写模式', 'err'); return; }
  const body = { op: op };
  if(op === 'restore'){
    if(ids.length) body.ids = ids;
    body.quarantineRoot = arg;
  }else{
    body.ids = ids;
    if(op === 'quarantine') body.quarantineRoot = arg; else body.dest = arg;
  }
  try{
    const r = (await api('/api/fs-ops', body)).data || {};
    const done = (r.done || []).length, sk = (r.skipped || []).length, er = (r.errors || []).length;
    let msg = (op === 'copy' ? '已复制 ' : op === 'move' ? '已移出 ' : op === 'quarantine' ? '已隔离 ' : '已搬回 ')
            + done + ' 个' + (r.bytes ? ' · ' + fmtSize(r.bytes) : '');
    if(sk) msg += ' · 跳过 ' + sk + ' 个';
    if(er) msg += ' · 失败 ' + er + ' 个（' + (((r.errors || [])[0] || {}).reason || '') + '）';
    toast(msg, (sk || er) ? 'warn' : 'ok');
    /* move / quarantine 之后原文件不在原位，卡片要重新反映「缺失」；restore 会把文件搬回去 */
    if(op !== 'copy'){ await refreshLibraryMeta(); await reload(); }
  }catch(e){ toast('库外操作失败：' + e.message, 'err'); }
}
function dlgFsOps(){
  const a = fsOpsAuth();
  if(a === 'deny'){ fsOpsDeniedDlg(); return; }
  if(a !== 'allow'){ fsOpsAuthDlg(dlgFsOps); return; }   /* 首次：先问清楚，问了才打开面板 */
  const ids = selectedIds();
  const wOk = canWrite();
  openDlg('<div class="dtitle">库外文件操作</div>'
    + '<div class="sethint" style="line-height:1.8">把选中条目的<b>原文件</b>复制 / 移出 / 隔离到你填写的库外目录。'
    + '只写那个目录，不改库里的索引、标签、评分。</div>'
    + '<div class="setkv"><span id="fsOpsCount">' + (ids.length
        ? '已选中 ' + ids.length + ' 项' : '没有选中条目 —— 先回到列表里选几项再来') + '</span></div>'
    + '<div class="setrow"><div class="setlbl">操作</div><div class="setseg" id="fsOpsOp">'
    + Object.keys(FSOPS_OPS).map(k => '<button class="btn sbtn' + (k === FSOPS_OP ? ' on' : '')
        + '" data-fsop="' + k + '">' + FSOPS_OPS[k].label + '</button>').join('')
    + '</div></div>'
    + '<div class="setrow"><div class="setlbl" id="fsOpsArgLbl"></div>'
    + '<input class="inp" id="fsOpsDest" style="width:100%" autocomplete="off"></div>'
    + '<div class="sethint" id="fsOpsHint" style="line-height:1.8"></div>'
    + '<div id="fsOpsConfirm"></div>'
    + '<div class="drow"><button class="btn" data-close>关闭</button>'
    + '<button class="btn primary" id="fsOpsGo">执行…</button></div>');
  /* 目标目录输入框永远从空开始：这里没有任何默认值，服务端也没有（_resolve_dir_arg 缺参直接拒绝） */
  const paint = () => {
    const meta = FSOPS_OPS[FSOPS_OP] || FSOPS_OPS.copy;
    const lbl = $('#fsOpsArgLbl'), inp = $('#fsOpsDest'), h = $('#fsOpsHint'), go = $('#fsOpsGo');
    if(lbl) lbl.textContent = meta.argLabel;
    if(inp) inp.placeholder = meta.argPh;
    if(h) h.textContent = FSOPS_OP === 'copy'
      ? '复制：原文件留在原地，目标目录里多一份副本；库本身不动。'
      : FSOPS_OP === 'move'
        ? '移出：原文件被移到目标目录，条目仍留在库里、随后显示为「缺失文件」。'
        : FSOPS_OP === 'quarantine'
          ? '隔离：原文件被搬进隔离区下的 <时间戳> 子目录，不是真删，之后可以从隔离区搬回原路径。'
          : '从隔离区搬回：把隔离区里能找到的条目搬回各自的原路径；不选条目时搬回隔离区全部。';
    if(go){
      go.disabled = FSOPS_OP === 'restore' ? false : !ids.length;
      go.textContent = FSOPS_OP === 'restore' ? '从隔离区搬回…' : '执行…';
    }
    const box = $('#fsOpsConfirm'); if(box) box.innerHTML = '';
  };
  $('#dialog').querySelectorAll('[data-fsop]').forEach(b => {
    b.onclick = () => { FSOPS_OP = b.dataset.fsop; paint(); };
  });
  paint();
  $('#fsOpsGo').onclick = () => {
    if(fsOpsAuth() !== 'allow'){ fsOpsAuthDlg(dlgFsOps); return; }   /* 别的标签页撤了授权时再问一次 */
    const inp = $('#fsOpsDest');
    const arg = ((inp && inp.value) || '').trim();
    const isQ = FSOPS_OP === 'quarantine' || FSOPS_OP === 'restore';
    if(!arg){ toast('请先填写' + (isQ ? '隔离区根目录' : '目标目录') + '（必须是绝对路径，没有默认值）', 'err'); return; }
    if(!wOk){ toast('只读模式（或 Eagle 正打开本库）：库外文件操作需要可写模式', 'err'); return; }
    const box = $('#fsOpsConfirm'); if(!box) return;
    box.innerHTML = fsOpsConfirmHtml(FSOPS_OP, ids.length, arg);
    const no = $('#fsOpsConfirmNo'), go = $('#fsOpsConfirmGo');
    if(no) no.onclick = () => { box.innerHTML = ''; };
    if(go) go.onclick = () => fsOpsRun(FSOPS_OP, ids, arg);
  };
}

/* ---- W6 导出变换：走 /api/action（export.transform），默认 dry_run 预览，只写库外产物 ---- */
function expOpts(ids){
  const dir = (($('#expDir') || {}).value || '').trim();
  const fmt = (($('#expFmt') || {}).value || 'original');
  const mx = (($('#expMax') || {}).value || '').trim();
  const q = (($('#expQ') || {}).value || '').trim();
  const p = { ids: ids, out_dir: dir, format: fmt };
  if(mx) p.max_size = Number(mx);
  if(q) p.quality = Number(q);
  return p;
}
async function expCall(params, dryRun){
  const r = await api('/api/action', { action: 'export.transform', params: params, dryRun: !!dryRun });
  return (r && r.data) || {};
}
function dlgExport(){
  const ids = selectedIds();
  const wOk = canWrite();
  openDlg('<div class="dtitle">导出变换（只写库外产物）</div>'
    + '<div class="sethint" style="line-height:1.8">把选中条目的原文件按格式 / 尺寸 / 质量导出到你填写的<b>库外</b>目录。'
    + '只读原文件，不改库内任何字节，也不覆盖同名文件（自动加 -1 / -2 后缀）；默认先预览，确认后才落文件。</div>'
    + '<div class="setkv"><span>' + (ids.length ? '已选中 ' + ids.length + ' 项' : '没有选中条目 —— 先回到列表里选几项再来') + '</span></div>'
    + '<div class="setrow"><div class="setlbl">目标目录</div>'
    + '<input class="inp" id="expDir" style="width:100%" placeholder="必须是库外已存在的绝对路径（没有默认值）" autocomplete="off"></div>'
    + '<div class="setrow"><div class="setlbl">格式 / 尺寸 / 质量</div><div class="setseg">'
    + '<select class="inp" id="expFmt"><option value="original">保持原格式</option><option value="jpeg">JPEG</option>'
    + '<option value="png">PNG</option><option value="webp">WebP</option></select>'
    + '<input class="inp" id="expMax" type="number" min="1" placeholder="最长边（不填=不缩放）" style="width:160px">'
    + '<input class="inp" id="expQ" type="number" min="1" max="100" placeholder="质量 88 / 86" style="width:110px"></div></div>'
    + '<div class="sethint" id="expPlan" style="line-height:1.8">填好目录后点「预览计划」——预览只算计划，不写任何文件。</div>'
    + '<div class="drow"><button class="btn" data-close>关闭</button>'
    + '<button class="btn" id="expPreview">预览计划</button>'
    + '<button class="btn primary" id="expRun"' + (wOk ? '' : ' disabled') + '>确认导出</button></div>'
    + (wOk ? '' : '<div class="sethint" style="color:var(--danger)">只读模式（或 Eagle 正打开本库）：预览可用，真跑会被服务端拒绝。</div>'));
  const show = lines => {
    const box = $('#expPlan'); if(!box) return;
    box.innerHTML = (lines || []).map(l => '<div>' + esc(l) + '</div>').join('');
  };
  const plan = async () => {
    if(!ids.length){ toast('先回到列表里选中要导出的条目', 'err'); return null; }
    const p = expOpts(ids);
    if(!p.out_dir){ toast('请先填写库外目标目录（必须是绝对路径，没有默认值）', 'err'); return null; }
    try{
      const d = await expCall(p, true);
      show(d.would_change || []);
      return { p: p, d: d };
    }catch(e){ show(['预览失败：' + e.message]); toast('预览失败：' + e.message, 'err'); return null; }
  };
  const pv = $('#expPreview'); if(pv) pv.onclick = plan;
  const go = $('#expRun');
  if(go) go.onclick = async () => {
    if(!wOk){ toast('只读模式（或 Eagle 正打开本库）：导出真跑需要可写模式', 'err'); return; }
    const pre = await plan();
    if(!pre) return;
    if(!confirm('确认把 ' + ids.length + ' 条导出到：\n' + pre.p.out_dir + '\n\n只写这个目录，不改库内任何字节；同名文件自动让位加后缀。')) return;
    try{
      const d = await expCall(Object.assign({}, pre.p, { force: true }), false);
      const msg = '已导出 ' + (d.exported || 0) + ' 条 · ' + fmtSize(d.bytes || 0)
        + (d.skipped ? ' · 跳过 ' + d.skipped + ' 条（源文件不在原位）' : '')
        + (d.failed ? ' · 失败 ' + d.failed + ' 条' : '');
      toast(msg, d.failed ? 'warn' : 'ok');
      await refreshLibraryMeta(); await reload();
      show((d.files || []).map(f => '已写出 ' + f.target + '（' + fmtSize(f.bytes) + '）')
        .concat((d.errors || []).map(er => '失败 ' + er.id + '：' + er.reason)));
    }catch(e){ toast('导出失败：' + e.message, 'err'); }
  };
}
function dlgImport(){
  /* 只读 / Eagle 占用（canWrite() 为假）时不允许移动原文件：移动会把源文件移走，
     只读模式必须显式禁用，不能让用户以为勾了会生效。 */
  const canMove = canWrite();
  openDlg(`<div class="dtitle">导入文件</div>
    <div style="color:var(--text-3);font-size:var(--f12);margin-bottom:6px">每行一个文件或文件夹的绝对路径；文件夹会按目录结构逐层建好子文件夹再导入。默认复制进库并保留原文件，勾选下方选项则移动。</div>
    <textarea class="inp" id="dlgPaths" rows="6" style="width:100%" placeholder="${IS_MAC ? '~/Pictures/a.jpg 或 ~/Pictures/相册' : 'D:\\图片\\a.jpg 或 D:\\图片\\相册'}"></textarea>
    <label style="display:flex;align-items:center;gap:6px;font-size:var(--f12);color:var(--text-2);margin:6px 0${canMove ? '' : ';opacity:.55'}"><input type="checkbox" id="dlgMove"${canMove ? '' : ' disabled'}> 移动原文件（不保留副本）</label>
    <div class="sethint" style="margin-bottom:6px">勾选后原文件会从原位置移走：先复制进库、写入元数据成功后才移走（失败不动原文件），原目录里将不再有它。${canMove ? '' : '当前为只读模式（或 Eagle 正打开本库），此项不可用。'}</div>
    <div class="drow"><button class="btn" data-close>取消</button><button class="btn primary" id="dlgOk">导入</button></div>`);
  $('#dlgOk').onclick = async () => {
    const cleanPastedPath = raw => {
      let s = String(raw || '').trim();
      if((s.startsWith('"') && s.endsWith('"')) || (s.startsWith("'") && s.endsWith("'"))) s = s.slice(1, -1);
      if(IS_MAC) s = s.replace(/\\([ ()&'"[\]])/g, '$1');
      return s.trim();
    };
    const paths = $('#dlgPaths').value.split(/\r?\n/).map(cleanPastedPath).filter(Boolean);
    if(!paths.length){ toast('没有填写路径', 'err'); return; }
    /* 勾选值必须在 closeDlg() 之前读：closeDlg 会清空 #dialog，之后 #dlgMove 恒为 null */
    const move = !!($('#dlgMove') && $('#dlgMove').checked);
    closeDlg();
    try{
      const res = await api('/api/import', { paths: paths, move: move });
      const d = res.data || {};
      const nf = (d.folders && d.folders.length) || 0;
      toast(`已导入 ${d.imported || 0} 个文件` + (nf ? `，新建 ${nf} 个文件夹` : '')
            + ((d.skipped && d.skipped.length) ? `，跳过 ${d.skipped.length} 个` : ''));
      await refreshLibraryMeta();
      await reload();
    }catch(err){ toast('导入失败：' + err.message, 'err'); }
  };
}

/* 查重对话框：两套口径。
   exact（默认）走 /api/duplicates（eagle_files_dup：size 分组 + sha1，字节完全一样）；
   similar 走 mode=similar&threshold=3（eagle_phash：dHash + 汉明距离），能认出改过 EXIF、
   重存、缩放一档的同一张图 —— 这正是 exact 查不出来的那部分（A4-04）。
   每组第一条是建议保留的（时间最早），其余算多余项：可一键选中后用 Delete 移入回收站（Ctrl+Z 撤销）。 */
async function dlgDup(mode, dupCache){
  const m = mode === 'similar' ? 'similar' : 'exact';
  const sim = m === 'similar';
  const cache = dupCache || {};
  let data = cache[m];
  if(!data){
    const seq = ++DLG_SEQ;
    try{
      const res = await api('/api/duplicates?minSize=1024' + (sim ? '&mode=similar&threshold=3' : ''));
      if(seq !== DLG_SEQ) return;
      data = res.data || {};
      cache[m] = data;
    }catch(e){ toast('查重失败：' + e.message, 'err'); return; }
  }
  const gs = data.groups || [];
  const rows = gs.map((g, gi) => {
    const ids = g.ids || [], names = g.names || [];
    const head = sim
      ? `视觉距离 ${g.dist == null ? '?' : g.dist} · ${ids.length} 张（多余 ${Math.max(0, ids.length - 1)}）`
      : `${fmtSize(g.size || 0)} × ${ids.length} 份`;
    /* 合并向导入口：只有 2 条以上才谈得上合并（W4）。按钮带组序号，openDlg 之后统一绑 onclick。 */
    const mergeBtn = ids.length >= 2
      ? `<button class="btn" data-dupmerge="${gi}" style="margin-top:4px">合并…</button>` : '';
    return `<div style="border-bottom:1px solid var(--line);padding:6px 0">
         <div style="color:var(--text-3);font-size:var(--f12)">${head}</div>
         <div style="font-size:var(--f12)">${names.map((n, i) =>
           (i === 0 ? '<span style="color:var(--ok)">留 </span>' : '') + esc(n)).join('<br>')}</div>
         ${mergeBtn}
       </div>`;
  }).join('');
  openDlg(`<div class="dtitle">${sim ? '视觉相似' : '重复文件'}（${gs.length} 组）</div>
    <div class="drow">
      <button class="btn${sim ? '' : ' primary'}" data-dup="exact">字节相同</button>
      <button class="btn${sim ? ' primary' : ''}" data-dup="similar">视觉相似</button>
      <span style="flex:1"></span>
      <span style="color:var(--text-3);font-size:var(--f12)">已扫 ${data.scanned || 0} 条${
        data.skipped ? ` · 跳过 ${data.skipped}` : ''}</span>
    </div>
    <div class="fcol" id="dlgDupList" style="max-height:min(52vh,420px)">${gs.length ? rows
      : `<div style="color:var(--text-3)">${sim ? '没有找到视觉相似的图片' : '没有找到重复文件'}</div>`}</div>
    <div class="dhint">${sim
      ? '「视觉相似」比的是指纹（dHash），不是字节：改过尺寸、压缩过、加过水印的同一张图也算；距离越小越像（默认只看 ≤3）。'
      : '「字节相同」只认内容哈希完全一致的副本。'}每组第一条是建议保留的那条（时间最早）。</div>
    <div class="drow">
      <span style="color:var(--text-3);font-size:var(--f12)">${data.dup_items || 0} 个多余副本${
        data.wasted ? ` · 约 ${fmtSize(data.wasted)}` : ''}</span>
      <span style="flex:1"></span>
      <button class="btn" id="dlgDupPick"${gs.length ? '' : ' disabled'}>选中每组多余项</button>
      <button class="btn" data-close>关闭</button>
    </div>`);
  /* 模式按钮复用本对话框内的 mode 缓存，切回已算模式免重复全盘哈希 */
  $('#dialog').querySelectorAll('[data-dup]').forEach(b => { b.onclick = () => dlgDup(b.dataset.dup, cache); });
  $('#dialog').querySelectorAll('[data-dupmerge]').forEach(b => {
    b.onclick = () => dupMergeDlg(gs[Number(b.dataset.dupmerge)]);
  });
  const pick = $('#dlgDupPick');
  if(pick) pick.onclick = () => pickDupExtras(gs);
}

/* 合并向导（W4）：dry_run 预览 → 真跑 → undo，三步都在这个弹层里闭环。
   保留项固定取组内第一条（后端给的 keep = 时间最早的那条），其余进回收站（不是删除）。 */
async function dupMergeDlg(group){
  const ids = (group && group.ids) || [];
  const keep = ids[0], extras = ids.slice(1);
  if(!keep || !extras.length){ toast('这一组没有可合并的重复项', 'err'); return; }
  let data;
  try{
    /* dryRun 默认就是 true，这里显式写出来是为了让「预览」这件事在代码里看得见。 */
    const res = await api('/api/dup/merge', { keep: keep, ids: extras, dryRun: true });
    data = res.data || {};
  }catch(e){ toast('合并预览失败：' + e.message, 'err'); return; }
  const lines = (data.would_change || [])
    .map(t => `<div style="font-size:var(--f12)">${esc(t)}</div>`).join('');
  openDlg(`<div class="dtitle">合并重复条目（${ids.length} → 1）</div>
    <div class="drow"><span style="color:var(--text-3);font-size:var(--f12)">保留 ${esc(keep)}，其余 ${extras.length} 条移入回收站</span></div>
    <div class="fcol" style="max-height:min(40vh,300px)">${lines
      || '<div style="color:var(--text-3)">没有需要合并的改动</div>'}</div>
    <div class="dhint">合并会把标签 / 文件夹 / 星级 / 备注 / URL 并进保留项，其余条目移入回收站（不是删除）；
      整次合并写一条 op=dup-merge 的撤销日志，可原样撤销。</div>
    <div class="drow">
      <span style="flex:1"></span>
      <button class="btn" id="dlgDupMergeNo">取消</button>
      <button class="btn primary" id="dlgDupMergeYes">确认合并</button>
    </div>`);
  $('#dlgDupMergeNo').onclick = () => closeDlg();
  $('#dlgDupMergeYes').onclick = async () => {
    /* 不用 postOp：它把成功和失败都收成一个 toast，这里失败时不能弹「已完成」的结果层。 */
    if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
    closeDlg();
    try{
      const res = await api('/api/dup/merge', { keep: keep, ids: extras, dryRun: false });
      const jp = (res.data || {}).journal || '';
      toast(`已合并 ${extras.length} 条重复条目`);
      await refreshLibraryMeta();
      await reload();
      dupMergeDone(extras.length, keep, jp);
    }catch(e){
      if(e.code === 'write_refused') toast('被守卫拒绝：' + e.message, 'err');
      else if(e.code === 'read_only') toast('只读模式：' + e.message, 'err');
      else toast('合并失败：' + e.message, 'err');
    }
  };
}

/* 合并完成层：撤销按钮直接指定刚才那条日志（/api/undo 收 journal 路径），
   不依赖「最新一条日志就是这次合并」这个假设。 */
function dupMergeDone(n, keep, journal){
  openDlg(`<div class="dtitle">已合并 ${n} 条重复条目</div>
    <div class="dhint">保留项 ${esc(keep)} 已并进标签 / 文件夹 / 星级 / 备注 / URL，其余 ${n} 条进了回收站。</div>
    <div class="drow">
      <span style="flex:1"></span>
      <button class="btn" id="dlgDupUndo">撤销这次合并</button>
      <button class="btn primary" data-close>完成</button>
    </div>`);
  const u = $('#dlgDupUndo');
  if(u) u.onclick = async () => {
    if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
    try{
      await api('/api/undo', journal ? { journal: journal } : {});
      toast('已撤销这次合并');
      await refreshLibraryMeta();
      await reload();
      closeDlg();
    }catch(e){ toast('撤销失败：' + e.message, 'err'); }
  };
}

/* 把每组除第一条以外的 id 加进当前选择。只认 state.order（当前视图里已加载的卡片）：
   没加载出来的条目没有卡片可高亮，硬塞进 state.sel 会让「移入回收站」看起来没反应。 */
function pickDupExtras(groups){
  const visible = state.ids;
  const picked = new Set();
  let off = 0;
  for(const g of (groups || [])){
    for(const id of (g.ids || []).slice(1)){
      if(!visible.has(id)){ off++; continue; }
      picked.add(id);
    }
  }
  closeDlg();
  if(!picked.size){ toast(`这 ${off} 个多余副本不在当前视图里；先切到「全部」视图再试`, 'err'); return; }
  state.sel.clear();
  picked.forEach(id => state.sel.add(id));
  state.cards.forEach((_, id) => refreshCard(id));
  renderSelection(); showMulti();
  toast(macText(`已选中 ${picked.size} 个多余副本` + (off ? `（另有 ${off} 个不在当前视图）` : '')
        + '：按 Delete 移入回收站，Ctrl+Z 可撤销'));
}

/* 快捷键 / 操作速查：内容全部来自代码里真实绑定的键位 ——
   constants.js 的 VIEWS / LAYOUTS.kbd、actions.js 的 ACTIONS.kbd、main.js 的 keydown 分支，
   以及 #vStage 上的鼠标处理。不列「Eagle 有而这里没有实现」的项。
   用数组拼接而不是模板字符串，与同文件的 renderSettings() 保持同一种写法。 */
function dlgShortcuts(){
  const sec = t => '<div class="dsec">' + esc(t) + '</div>';
  /* 速查表里既有纯规格（Ctrl+A）也有散文（Ctrl+= / Ctrl+-、Ctrl+1…5、7、8），
     所以用 macText 整段替换，而不是只认整段的 keyText。 */
  const row = (k, t) => '<div class="mi"><span>' + esc(macText(t)) + '</span><span class="k">' + esc(macText(k)) + '</span></div>';
  openDlg('<div class="dtitle">快捷键 / 操作速查</div>'
    + sec('浏览与视图')
    + row('Ctrl+1…5、7、8', '切换视图：全部 / 未分类 / 未标签 / 最近使用 / 随机模式 / 回收站 / 缺失文件')
    + row('Ctrl+6', '打开标签管理')
    + row('Ctrl+Shift+P', '打开人物管理')
    + row('Ctrl+0', '缩放复位')
    + row('Alt+1…4', '切换布局：网格 / 对齐流 / 瀑布流 / 列表')
    + row('Alt+← / Alt+→', '后退 / 前进')
    + row('/ 或 Ctrl+F', '聚焦搜索框')
    + row('Ctrl+J', '快速搜索浮层（全库）：输入即搜，↑↓ 选择、Enter 打开查看器、Ctrl+Enter 搬回主搜索框')
    + row('搜索框右侧「当前视图 / 全库」', '切换搜索范围：只在当前位置里搜，或在整库范围内搜')
    + row('Ctrl+= / Ctrl+-', '放大 / 缩小（Ctrl+滚轮 同效）')
    + row('Ctrl+Alt+1 / Ctrl+Alt+2', '展开或收起 侧栏 / 检查器')
    + row('Ctrl+Alt+4…8', '列表布局：显示或隐藏 评分 / 分辨率 / 体积 / 时长 / 类型（名称列在布局面板里关）')
    + row('Shift+T', '窗口置顶（仅桌面版；浏览器里没有窗口控制，键与面板按钮都不可用）')
    + row('布局面板「灰度模式」', '以灰度浏览缩略图与内容图')
    + sec('选择与条目')
    + row('方向键 · Home · End · PageUp · PageDown', '移动焦点（按住 Shift = 连选一段）')
    + row('Space', '预览选中项')
    + row('Enter', '打开原文件（仅单选）')
    + row('T', '给选中项添加标签…')
    + row('0…5', '给选中项评分')
    + row('Delete', '移入回收站')
    + row('Ctrl+A', '全选已加载')
    + row('Ctrl+Z', '撤销上次写入')
    + row('Esc', '清除选择（有大图预览 / 对话框 / 筛选面板时先关它们）')
    + sec('大图预览')
    + row('← ↑ / → ↓', '上一张 / 下一张')
    + row('0 / 1 / Space', '适应窗口 / 实际大小 / 两者切换')
    + row('R', '旋转')
    + row('+ / -', '放大 / 缩小')
    + row('F5', '幻灯片播放（自动轮播，3 秒一张，到尾回第一张；再按 F5 退出）')
    + row('Space（幻灯片中）', '暂停 / 继续')
    + row('滚轮 · 拖拽 · 双击', '缩放 · 平移 · 适应与 1:1 切换')
    + row('Delete / Esc', '移入回收站 / 关闭预览')
    /* 改过的键位单独列一节：上面的表是默认键位，改了键的人要能看见自己现在的键 */
    + (keyOverrideCount()
        ? sec('已改键位') + keyOverrides().map(o =>
            row(keyLabel(o.spec), o.label + '（默认 ' + keyLabel(o.def) + '）')).join('')
        : '')
    + '<div class="dhint">带「选中项」的操作只在有选中项时生效；库只读时写入类操作不会执行。'
    + '上表是默认键位 —— 设置面板「快捷键」分区里可以改键（改过的键位会列在本页末尾）。</div>'
    + '<div class="drow"><button class="btn primary" data-close>关闭</button></div>');
}

function dlgTrashEmpty(){
  if(!canWrite()){ toast('只读模式：库不可写，操作已取消', 'err'); return; }
  if(!confirm(macText('彻底清空回收站？条目会被移到库外的隔离目录（可手动找回），此操作可用 Ctrl+Z 撤销。'))) return;
  postOp('/api/trash/empty', {}, '回收站已清空');
}

$('#tools').onclick = e => {
  const li = e.target.closest('li'); if(!li) return;
  const t = li.dataset.tool;
  if(t === 'import') dlgImport();
  else if(t === 'dup') dlgDup();
  else if(t === 'missing') dlgMissing();
  else if(t === 'cache') dlgCache();
  else if(t === 'trash') dlgTrashEmpty();
};

