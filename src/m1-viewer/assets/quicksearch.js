/* quicksearch.js — 搜索范围切换（Eagle 3.6.13）与快速搜索浮层（Eagle 3.6.12）。
   两者都是「搜索」这件事的口子：范围切换只改请求参数（api.js 的 buildParams），
   不动任何筛选状态；快速搜索是独立的轻量浮层，输入即查全库，不动主搜索框。 */

/* ==========================================================================
   搜索范围（3.6.13）：当前视图 / 全库
   历史行为 = 在当前位置里搜（文件夹/标签/视图都算范围），所以默认是「当前视图」；
   切到全库后 buildParams 丢掉导航参数，标题上写明「全库范围」。
   ========================================================================== */
function paintScope(){
  const b = $('#scopeBtn'); if(!b) return;
  const lib = state.scope === 'library';
  b.textContent = lib ? '全库' : '当前视图';
  b.classList.toggle('on', lib);
  b.title = lib
    ? '搜索范围：全库 —— 忽略文件夹/标签/视图，在整库范围内搜（点击切回当前视图）'
    : '搜索范围：当前视图 —— 只在当前文件夹/标签/视图范围内搜（点击切到全库）';
  b.setAttribute('aria-label', b.title);
  b.setAttribute('aria-pressed', lib ? 'true' : 'false');
}
function setScope(s){
  const v = s === 'library' ? 'library' : 'view';
  if(state.scope === v) return;
  state.scope = v;
  /* 范围变了就是换了一次查询：与改筛选同一套收尾（重渲 chip / 标题 → 重查 → 记进导航历史）。
     renderFilterChips 内部会关掉筛选面板，所以不用另外关。 */
  paintScope(); renderFilterChips(); reload(); commitNav();
  toast(v === 'library' ? '搜索范围：全库（忽略文件夹/标签/视图）' : '搜索范围：当前视图');
}
function toggleScope(){ setScope(state.scope === 'library' ? 'view' : 'library'); }
/* 绑定就地写在模块里（脚本都在 </body> 前加载，DOM 已就绪）：取不到就跳过，不抛异常。 */
(() => { const b = $('#scopeBtn'); if(b) b.onclick = toggleScope; paintScope(); })();

/* ==========================================================================
   快速搜索浮层（3.6.12）：Ctrl+J 打开，输入即搜全库
   刻意不做模态：不压暗背景、不拦键盘，主搜索框里的词也不会被它改掉
   （Enter 只打开当前高亮的条目；想把关键词搬回主搜索框，用 Ctrl+Enter）。
   ========================================================================== */
let QS_ITEMS = [], QS_IDX = -1, QS_TIMER = 0, QS_SEQ = 0;
const QS_HINT = macText('输入关键词开始搜索全库 · ↑↓ 选择 · Enter 打开 · Ctrl+Enter 用它做主搜索 · Esc 关闭');
function qsIsOpen(){ const b = $('#qsearch'); return !!b && b.classList.contains('open'); }
function openQuickSearch(){
  const box = $('#qsearch'); if(!box) return;
  box.classList.add('open');
  QS_ITEMS = []; QS_IDX = -1; QS_SEQ++;
  if(QS_TIMER){ clearTimeout(QS_TIMER); QS_TIMER = 0; }
  const inp = $('#qsInput');
  if(inp){ inp.value = ''; inp.focus(); }
  qsRender([], QS_HINT);
}
function closeQuickSearch(){
  const box = $('#qsearch'); if(!box) return;
  box.classList.remove('open');
  if(QS_TIMER){ clearTimeout(QS_TIMER); QS_TIMER = 0; }
  const inp = $('#qsInput'); if(inp) inp.value = '';
  QS_ITEMS = []; QS_IDX = -1; QS_SEQ++;   // 作废还在飞的那一轮
}
function qsMeta(it){
  return [(it.width && it.height) ? (it.width + ' × ' + it.height) : '', fmtSize(it.size),
          extOf(it).toUpperCase()].filter(Boolean).join(' · ');
}
function qsRender(list, note){
  QS_ITEMS = list; QS_IDX = list.length ? 0 : -1;
  const box = $('#qsList');
  if(box){
    box.innerHTML = list.map((it, i) => `<div class="qsrow${i === 0 ? ' on' : ''}" data-qsid="${esc(it.id)}">
        <img class="qsthumb" src="/thumb/${encodeURIComponent(it.id)}?w=160" alt="" loading="lazy">
        <span class="qsn">${esc(it.name || it.id)}</span>
        <span class="qsd">${esc(qsMeta(it))}</span></div>`).join('');
  }
  const f = $('#qsFoot');
  if(f) f.textContent = note || (list.length ? list.length + ' 条命中 · ↑↓ 选择 · Enter 打开' : '没有命中');
}
function qsHighlight(i){
  if(!QS_ITEMS.length) return;
  QS_IDX = Math.max(0, Math.min(QS_ITEMS.length - 1, i));
  const box = $('#qsList'); if(!box) return;
  const rows = box.querySelectorAll('.qsrow');
  for(let k = 0; k < rows.length; k++) rows[k].classList.toggle('on', k === QS_IDX);
  const cur = rows[QS_IDX];
  if(cur && cur.scrollIntoView) cur.scrollIntoView({block:'nearest'});
}
async function qsRun(){
  const inp = $('#qsInput');
  const text = (inp ? inp.value : '').trim();
  if(!text){ qsRender([], QS_HINT); return; }
  const seq = ++QS_SEQ;
  try{
    /* 快速搜索本身就是全库的：只带关键词，不带 folder/tag/视图参数，
       与主搜索框的范围开关无关（那个开关管的是主搜索）。 */
    const p = new URLSearchParams({offset:'0', limit:'30', q:text});
    const {data} = await api('/api/items?' + p);
    if(seq !== QS_SEQ || !qsIsOpen()) return;   // 输入已变 / 浮层已关：这一轮作废
    const list = (data && data.items) || [];
    const total = (data && data.total != null) ? data.total : list.length;
    qsRender(list, list.length
      ? list.length + ' 条命中（共 ' + total + '） · ↑↓ 选择 · Enter 打开'
      : '没有命中「' + text + '」');
  }catch(e){
    if(seq !== QS_SEQ) return;
    qsRender([], '搜索失败：' + ((e && e.message) ? e.message : e));
  }
}
async function qsOpenItem(id){
  if(!id) return;
  closeQuickSearch();
  let it = state.items.get(id);
  if(!it){
    /* 全库搜索结果多半不在当前网格里，而 openViewer 只认 state.items：
       单独取一次条目塞进去（不重建网格，避免把用户当前的位置冲掉）。 */
    try{ const {data} = await api('/api/item/' + encodeURIComponent(id)); it = data; }catch(_){ it = null; }
    if(it) state.items.set(id, it);
  }
  if(it) openViewer(id);
  else toast('条目读不到了', 'err');
}
function qsApplyToSearch(){
  const inp = $('#qsInput');
  const text = (inp ? inp.value : '').trim();
  if(!text) return;
  state.q = text;
  const q = $('#q'); if(q) q.value = text;
  closeQuickSearch(); renderFilterChips(); reload(); commitNav();
}
(() => {
  const box = $('#qsearch'); if(!box) return;
  const inp = $('#qsInput');
  if(inp){
    inp.oninput = () => { if(QS_TIMER) clearTimeout(QS_TIMER); QS_TIMER = setTimeout(qsRun, 200); };
    inp.onkeydown = e => {
      if(e.key === 'ArrowDown'){ e.preventDefault(); qsHighlight(QS_IDX + 1); }
      else if(e.key === 'ArrowUp'){ e.preventDefault(); qsHighlight(QS_IDX - 1); }
      else if(e.key === 'Enter'){
        e.preventDefault();
        if(e.ctrlKey || e.metaKey) qsApplyToSearch();
        else if(QS_IDX >= 0 && QS_ITEMS[QS_IDX]) qsOpenItem(QS_ITEMS[QS_IDX].id);
        else qsApplyToSearch();
      }else if(e.key === 'Escape'){ e.preventDefault(); closeQuickSearch(); }
    };
  }
  const list = $('#qsList');
  if(list) list.onclick = e => { const row = e.target.closest('[data-qsid]'); if(row) qsOpenItem(row.dataset.qsid); };
  /* 点浮层外面关掉：用捕获阶段判一次，避免和卡片区自己的 pointerdown 手势抢事件 */
  document.addEventListener('pointerdown', e => {
    if(!qsIsOpen() || box.contains(e.target)) return;
    closeQuickSearch();
  }, true);
})();
