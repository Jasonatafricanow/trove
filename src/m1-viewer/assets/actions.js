/* ==========================================================================
   Action registry —— 右键菜单 / 浮动条 / 快捷键 / 卡片悬浮层 共用同一份定义
   ========================================================================== */
const ACTIONS = [
  {id:'preview', label:'预览', icon:'eye', kbd:'Space', sel:'n', run:c=>openViewer(c.ids[0])},
  {id:'details', label:'详情', icon:'info', sel:'n', run:c=>showInspector(c.ids[0], true)},
  {id:'open',    label:'打开原文件', icon:'open', kbd:'Enter', sel:1,
   run:c=>c.ids.forEach(id=>window.open('/file/'+encodeURIComponent(id),'_blank'))},
  {id:'reveal',  label:(IS_MAC ? '在访达中显示' : '在文件夹中显示'), icon:'folderFind', sel:'n', run:c=>revealItems(c.ids)},
  {sep:1},
  {id:'tag',     label:'添加标签…', icon:'tag', kbd:'T', float:'标签', sel:'n', write:1, run:c=>dlgTags(c.ids)},
  {id:'untag',   label:'移除标签…', icon:'tag', sel:'n', write:1, run:c=>dlgTags(c.ids, true)},
  {id:'rate',    label:'评分', icon:'star', float:'评分', sel:'n', write:1, run:c=>dlgRate(c.ids),
   submenu:[0,1,2,3,4,5].map(v=>({
      label:'★'.repeat(v)+'☆'.repeat(5-v), run:c=>write({ids:c.ids, star:v}, `评分 ${v}`)}))},
  {id:'folder',  label:'加入文件夹…', icon:'folder', float:'文件夹', sel:'n', write:1, run:c=>dlgFolder(c.ids, 'add')},
  {id:'unfolder',label:'移出文件夹…', icon:'folder', sel:'n', write:1, run:c=>dlgFolder(c.ids, 'remove')},
  {sep:1},
  {id:'copyName',label:'复制名称', icon:'copy', float:'复制名称', sel:'n', run:c=>copyText(c.ids.map(i=>state.items.get(i)?.name).join('\n'), '已复制名称')},
  {id:'copyJson',label:'复制元数据 JSON', icon:'copy', sel:1, run:c=>copyText(JSON.stringify(state.items.get(c.ids[0]), null, 1), '已复制 JSON')},
  {id:'copyPath',label:'复制文件路径', icon:'copy', float:'复制路径', sel:'n',
   run:c=>copyText(c.ids.map(i=>state.items.get(i)?.path).filter(Boolean).join('\n'), '已复制文件路径')},
  {id:'copyDir', label:'复制所在文件夹路径', icon:'copy', sel:'n',
   run:c=>copyText(c.ids.map(i=>state.items.get(i)?.dir).filter(Boolean).join('\n'), '已复制文件夹路径')},
  /* 不带 sel：空白处右键也要能导出「当前筛选的全部命中项」（P2-82）。 */
  {id:'exportCsv', label:'导出 CSV（当前筛选）', icon:'copy', run:()=>exportCsv()},
  /* 也不带 sel：没选中 = 整库导出。刻意不挂 write:1 —— 导出只往库外的 exports
     目录写包，只读库上照样能用（这正是它和 exportCsv 的区别）。 */
  {id:'exportPack', label:'导出 .eaglepack（选中项 / 整库）', icon:'pack', run:c=>exportPack(c.ids)},
  {id:'note',    label:'编辑备注…', icon:'note', sel:'n', write:1, run:c=>dlgText('annotation', c.ids)},
  {id:'url',     label:'编辑来源 URL…', icon:'url', sel:'n', write:1, run:c=>dlgText('url', c.ids)},
  {id:'rename',  label:'批量重命名…', icon:'rename', sel:'n', write:1, run:c=>dlgRename(c.ids)},
  /* 人物面板：库外人脸索引的浏览 / 命名 / 合并 / 拆分 / 扫描。不带 sel —— 空白处
     右键也要能打开（人物是全库维度，与选中项无关）。 */
  {id:'people',  label:'人物管理…', icon:'tag', run:()=>enterPeoplePage()},
  {sep:1},
  {id:'trash',   label:'移入回收站', icon:'trash', kbd:'Delete', float:'回收站', sel:'n', danger:1, write:1,
   run:c=>write({ids:c.ids, isDeleted:true}, `移入回收站 ${c.ids.length} 项`)},
  {id:'restore', label:'从回收站恢复', icon:'restore', sel:'n', write:1,
   run:c=>write({ids:c.ids, isDeleted:false}, `恢复 ${c.ids.length} 项`)},
  {sep:1},
  {id:'selectAll', label:'全选已加载', icon:'check', kbd:'Ctrl+A', run:()=>{
      state.sel.clear();          // 换视图/筛选后旧选中已不可见，先清空再全选（P1-23）
      state.order.forEach(id=>state.sel.add(id));
      state.cards.forEach((_, id)=>refreshCard(id));
      renderSelection(); showMulti(); }},
  {id:'undo', label:'撤销上次写入', icon:'undo', kbd:'Ctrl+Z', write:1, run:()=>doUndo()},
  {id:'clearSel', label:'清除选择', icon:'close', kbd:'Esc', hideInMenu:1, run:()=>clearSel()},
];
const actById = id => ACTIONS.find(a=>a.id===id);
/* 写权限判定：库只读（服务以 --read-only 启动）、或 Eagle 正开着这个库（写入必被守卫拒绝）
   时返回 false。ACTIONS 成员经 canRun 走这里；不在 ACTIONS 里的直写入口（检查器评分 /
   移除标签、数字键评分、查看器 Delete 等）在发起写请求前直接调 canWrite()。 */
function canWrite(){ return !(state.write && (!state.write.enabled || state.write.blockedByEagle)); }
/* 唯一可用性判定：右键菜单 / 浮动条 / 快捷键 / runAction 前置断言共用。
   sel:1 → 恰好 1 项；sel:'n' → 至少 1 项；write:1 → 库必须可写（只读库上不发写请求）。 */
function canRun(a, ctx){
  const n = ((ctx && ctx.ids) || []).length;
  const okSel = !a.sel || (a.sel === 'n' ? n > 0 : n === 1);
  const okWrite = !a.write || canWrite();
  return okSel && okWrite;
}

/* ==========================================================================
   导出 CSV
   ========================================================================== */
const CSV_COLS = ['id','name','ext','width','height','size','star','tags','folders','url','annotation','btime','mtime','isDeleted','path','dir'];
/* 客户端筛选（颜色/形状）与「缺失文件」视图后端 /api/export.csv 表达不了（它的 params 表里
   没有 missing/group，也没有 palette 分桶）：这两条路径按同一套列表参数取全量命中项，
   在前端生成同列 CSV；其余情况仍走后端导出，列与转义以后端为准（P1-10）。 */
async function exportCsv(){
  try{
    const text = (hasClientFilter() || !!viewOf().missing) ? csvText(await exportRows()) : await fetchCsv();
    const a = document.createElement('a');
    a.href = URL.createObjectURL(new Blob([text], {type:'text/csv;charset=utf-8'}));
    a.download = 'eagle-export.csv';
    document.body.appendChild(a); a.click();
    setTimeout(()=>{ URL.revokeObjectURL(a.href); a.remove(); }, 1500);
    toast('已导出 CSV','ok');
  }catch(e){ toast('导出失败：'+e.message,'err'); }
}
/* 打包成 .eaglepack（A4-02）：库 → 能再被 /api/import 读回来的库包。
   没选中就整库导出；只读库也能用。包落在库外的 state/exports 下 —— 那是用户看不到的
   目录，导完直接定位过去，省掉「导出了但找不到文件」这一步。 */
async function exportPack(ids){
  try{
    const body = {};
    if(ids && ids.length) body.ids = ids.slice(0, 20000);
    toast('正在打包…', 'ok');
    const {data} = await api('/api/pack/export', body);
    const sk = (data.skipped || []).length;
    toast('已导出 ' + data.name + '（' + data.count + ' 项' + (sk ? '，跳过 ' + sk + ' 项' : '') + '）', 'ok');
    try{ await api('/api/reveal', {path: data.path}); }catch(_){}
  }catch(e){ toast('打包失败：' + e.message, 'err'); }
}
async function fetchCsv(){
  const sp = buildParams(0,1);
  sp.delete('offset'); sp.delete('limit');
  /* export.csv 不认 missing / group，发了只会被静默忽略：直接不发（P1-10）。 */
  sp.delete('missing'); sp.delete('group');
  const r = await fetch('/api/export.csv?'+sp.toString());
  if(!r.ok){
    /* 裸 fetch 只拿得到状态码，真正的原因在后端错误体里（P2-81）。 */
    let msg = 'HTTP '+r.status;
    try{ const j = await r.json(); if(j && j.message) msg = j.message; }catch(_){}
    const e = new Error(msg); e.status = r.status; throw e;
  }
  return r.text();
}
async function exportRows(){
  const out = []; let off = 0;
  for(let i = 0; i < 40; i++){
    const {data} = await api('/api/items?'+buildParams(off, 500));
    let items = filterForView(data.items);
    if(hasClientFilter()) items = items.filter(clientOk);
    out.push(...items);
    off += data.items.length;
    if(!data.items.length || off >= data.total) break;
  }
  return out;
}
/* 列名 / 分隔符（BOM + CRLF）/ 数组用分号 / 引号转义都与后端 api_handlers_read.py:212-233 一致。 */
function csvText(items){
  /* 布尔按后端 str(v) 的写法输出（True/False）：同一份库两边导出内容必须一致。 */
  const cell = v => { const s = v == null ? '' : (typeof v === 'boolean' ? (v ? 'True' : 'False') : String(v));
    return /[",\r\n]/.test(s) ? '"' + s.replace(/"/g,'""') + '"' : s; };
  const lines = ['\ufeff' + CSV_COLS.join(',')];
  for(const it of items){
    lines.push(CSV_COLS.map(c=>{
      if(c === 'tags' || c === 'folders') return cell((it[c] || []).join(';'));
      if(c === 'btime' || c === 'mtime') return cell(csvTime(it[c]));
      return cell(it[c]);
    }).join(','));
  }
  return lines.join('\r\n') + '\r\n';
}
/* btime/mtime 与后端 api_handlers_read.py:247-251 一致：本地时间 %Y-%m-%d %H:%M:%S；
   空值 / 0 / 非法值后端都是原样 str(v)，这里也原样输出，避免同一个时间戳两边写法不同。 */
function csvTime(v){
  if(v == null) return '';
  const n = Number(v);
  if(!v || isNaN(n)) return String(v);
  const d = new Date(n);
  const p = x => String(x).padStart(2,'0');
  return `${d.getFullYear()}-${p(d.getMonth()+1)}-${p(d.getDate())} ${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}`;
}

