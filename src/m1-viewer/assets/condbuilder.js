/* condbuilder.js — 条件构建器：Eagle 条件元数据、条件树渲染与编辑、应用/存为智能文件夹。 */

/* ==========================================================================
   条件构建器：多组之间「且」，组内可切「且/或」，支持嵌套子组与整组取反。
   属性、方法、取值选项全部来自 /api/conditions/fields —— 前端不维护对照表，
   后端加了属性/方法，这里自动就有。
   ========================================================================== */
let COND_META = null;   /* {byProp:Map, aliases, maxConditions, maxRules} */
let condDraft = null;   /* 弹层里的工作副本，点「应用」才写回 state.conditions */

async function loadCondMeta(){
  if(COND_META) return COND_META;
  const {data} = await api('/api/conditions/fields');
  const byProp = new Map();
  (data.fields || []).forEach(f => byProp.set(f.property, f));
  COND_META = {
    byProp: byProp,
    aliases: data.aliases || {},
    maxConditions: data.maxConditions || 30,
    maxRules: data.maxRules || 30,
  };
  return COND_META;
}

/* 别名（如 ext → type）归一后再取元数据 */
function condKey(prop){ return COND_META ? (COND_META.aliases[prop] || prop) : prop; }
function condField(prop){ return COND_META ? (COND_META.byProp.get(condKey(prop)) || null) : null; }

function newRule(prop){
  const f = condField(prop);
  const r = (f && f.default) ? JSON.parse(JSON.stringify(f.default)) : {property: prop, method: 'contain', value: ''};
  r.property = prop;
  return r;
}

function condSummary(conds){
  let groups = 0, rules = 0, neg = 0;
  const walk = list => (list || []).forEach(c => {
    groups++;
    if(c && c.boolean === 'FALSE') neg++;
    ((c && c.rules) || []).forEach(r => {
      if(r && Array.isArray(r.rules)) walk([r]);   /* 嵌套子组 */
      else rules++;
    });
  });
  walk(conds);
  return `${groups} 组 · ${rules} 条规则` + (neg ? ` · ${neg} 组取反` : '');
}

function renderCondBar(){
  const el = $('#condbar');
  if(!el) return;
  if(!state.conditions || !state.conditions.length){ el.innerHTML = ''; if(typeof syncToolbarStates === 'function') syncToolbarStates(); return; }
  el.innerHTML = `<span class="condchip" id="condChip" title="点开修改条件树">`
    + `<b>条件</b>${esc(condSummary(state.conditions))}`
    + `<button data-condclear title="清除条件">×</button></span>`;
  if(typeof syncToolbarStates === 'function') syncToolbarStates();
}

/* ---------- 弹层 ---------- */

/* 路径模型："" = 顶层数组，"0" = 第 0 组，"0.1" = 第 0 组里的第 1 条（可能是子组） */
function cbNode(path){
  const segs = String(path).split('.').filter(s => s !== '').map(Number);
  let list = condDraft;
  for(let i = 0; i < segs.length - 1; i++){
    const n = list[segs[i]];
    if(!n || !Array.isArray(n.rules)) return {list: null, node: null};
    list = n.rules;
  }
  const node = segs.length ? list[segs[segs.length - 1]] : null;
  return {list: list, node: node};
}

function cbValueHtml(r, f, path){
  if(!f) return '';
  if((f.noValueMethods || []).includes(r.method)) return '';
  const vt = f.valueType;
  /* valueType 为 null 的属性（如 fontActivated）后端根本不校验值
     （eagle_conditions_spec.py:135-136），多渲染一个输入框只会让人以为必须填。 */
  if(vt == null) return '';

  if(vt === 'string_array'){
    const v = Array.isArray(r.value) ? r.value.join(', ') : (r.value || '');
    return `<input class="cbv" data-field="value" data-list="1" data-path="${path}" value="${esc(v)}"
      placeholder="逗号分隔" style="width:160px">`;
  }

  if(vt === 'number_pair'){
    const arr = Array.isArray(r.value) ? r.value
      : (r.value === undefined || r.value === null || r.value === '' ? [] : [r.value]);
    const box = i => `<input class="cbv" type="number" step="any" data-field="value" data-idx="${i}"
      data-path="${path}" value="${arr[i] === undefined || arr[i] === null ? '' : esc(arr[i])}">`;
    let html = box(0) + (r.method === 'between' ? ` 到 ${box(1)}` : '');
    if(f.unit && f.unit.length){
      const cur = r.unit || f.unitDefault || f.unit[0];
      html += `<select class="cbunit" data-field="unit" data-path="${path}">`
        + f.unit.map(u => `<option value="${esc(u)}"${u === cur ? ' selected' : ''}>${esc(u)}</option>`).join('')
        + `</select>`;
    }
    return html;
  }

  if(f.options && f.options.length){
    const labels = f.optionLabels || {};
    let html = `<select class="cbv" data-field="value" data-path="${path}" style="width:auto">`
      + f.options.map(o => `<option value="${esc(o)}"${String(r.value) === String(o) ? ' selected' : ''}>${esc(labels[o] || o)}</option>`).join('')
      + `</select>`;
    /* 自定义比例：Eagle 用 rule.width / rule.height 存宽高比 */
    if(r.property === 'shape' && r.value === 'custom'){
      const num = (field, val, ph) => `<input class="cbv" type="number" step="any" data-field="${field}"
        data-path="${path}" value="${val === undefined || val === null ? '' : esc(val)}" placeholder="${ph}">`;
      html += ' 比例 ' + num('width', r.width, '宽') + ' : ' + num('height', r.height, '高');
    }
    return html;
  }

  return `<input class="cbv" data-field="value" data-path="${path}" value="${esc(r.value ?? '')}"`
    + `${r.property === 'color' ? ' placeholder="#0087EF"' : ''} style="width:110px">`;
}

function cbRuleHtml(r, path){
  const f = condField(r.property);
  if(!f){
    return `<div class="cbrule"><span class="cbtag" style="color:var(--danger-text)">未知属性：${esc(r.property)}</span>`
      + `<button class="cbdrop" data-act="del" data-path="${path}" title="删除这条规则">×</button></div>`;
  }
  const key = condKey(r.property);
  const propSel = [...COND_META.byProp.keys()].map(p => {
    const fd = COND_META.byProp.get(p);
    return `<option value="${esc(p)}"${p === key ? ' selected' : ''}>${esc(fd.label)}${fd.unsupported ? '（本库无数据）' : ''}</option>`;
  }).join('');
  const methSel = (f.methods || []).map(m =>
    `<option value="${esc(m)}"${m === r.method ? ' selected' : ''}>${esc((f.methodLabels || {})[m] || m)}</option>`).join('');
  return `<div class="cbrule">
    <select class="cbp" data-field="property" data-path="${path}">${propSel}</select>
    <select class="cbm" data-field="method" data-path="${path}">${methSel}</select>
    ${cbValueHtml(r, f, path)}
    <button class="cbdrop" data-act="del" data-path="${path}" title="删除这条规则">×</button>
  </div>`;
}

function cbGroupHtml(c, path, depth){
  const g = c || {};
  const rules = ((g.rules) || []).map((r, i) => {
    const p = path ? `${path}.${i}` : String(i);
    return (r && Array.isArray(r.rules)) ? cbGroupHtml(r, p, depth + 1) : cbRuleHtml(r, p);
  }).join('');
  const neg = g.boolean === 'FALSE';
  return `<div class="cbgrp${neg ? ' neg' : ''}">
    <div class="cbhead">
      <span class="cbidx">${depth === 0 ? `第 ${Number(path) + 1} 组` : '子组'}</span>
      <button class="cbmini${g.match === 'OR' ? '' : ' on'}" data-act="match" data-val="AND" data-path="${path}">且</button>
      <button class="cbmini${g.match === 'OR' ? ' on' : ''}" data-act="match" data-val="OR" data-path="${path}">或</button>
      <button class="cbmini neg${neg ? ' on' : ''}" data-act="neg" data-path="${path}" title="整组取反">非</button>
      <span style="flex:1"></span>
      <button class="cbmini" data-act="addrule" data-path="${path}">＋规则</button>
      ${depth < 3 ? `<button class="cbmini" data-act="addsub" data-path="${path}">＋子组</button>` : ''}
      ${depth > 0 ? `<button class="cbmini danger" data-act="del" data-path="${path}">删除</button>` : ''}
    </div>
    ${rules || '<div style="color:var(--text-3);font-size:var(--f12);padding:4px 0">（空组，请加一条规则）</div>'}
  </div>`;
}

function renderCondDlg(){
  const w = $('#cbwrap');
  if(!w) return;
  w.innerHTML = (condDraft || []).map((c, i) => cbGroupHtml(c, String(i), 0)).join('');
}

function cbDelete(path){
  const segs = String(path).split('.').filter(s => s !== '').map(Number);
  if(!segs.length) return;
  let arr = condDraft;
  if(segs.length > 1){
    const parent = cbNode(segs.slice(0, -1).join('.'));
    arr = parent.node && parent.node.rules;
  }
  if(!Array.isArray(arr)) return;
  /* 顶层至少留一组，组内至少留一条规则：删空了要等点「应用」才报错，太晚 */
  if(arr.length <= 1){ toast(arr === condDraft ? '至少要留一个条件组' : '一组里至少要留一条规则', 'err'); return; }
  arr.splice(segs[segs.length - 1], 1);
  renderCondDlg();
}

function cbClick(e){
  const btn = e.target.closest('[data-act]');
  if(!btn) return;
  const act = btn.dataset.act, path = btn.dataset.path || '';
  const {node} = cbNode(path);
  if(!node) return;
  if(act === 'match'){ node.match = btn.dataset.val; renderCondDlg(); return; }
  if(act === 'neg'){ node.boolean = node.boolean === 'FALSE' ? 'TRUE' : 'FALSE'; renderCondDlg(); return; }
  if(act === 'del'){ cbDelete(path); return; }
  if(act === 'addrule' || act === 'addsub'){
    if(((node.rules) || []).length >= COND_META.maxRules){ toast(`一组最多 ${COND_META.maxRules} 条`, 'err'); return; }
    node.rules = node.rules || [];
    node.rules.push(act === 'addrule'
      ? newRule('name')
      : {match: 'AND', boolean: 'TRUE', rules: [newRule('name')]});
    renderCondDlg();
  }
}

/* 输入期间不重渲染，免得焦点和光标位置丢掉 */
function cbInput(e){
  const el = e.target.closest('[data-field]');
  if(!el) return;
  const {node} = cbNode(el.dataset.path || '');
  if(!node) return;
  const field = el.dataset.field, raw = el.value;
  if(field === 'value'){
    if(el.dataset.list === '1'){
      node.value = raw.split(',').map(s => s.trim()).filter(Boolean);
    }else if(el.dataset.idx !== undefined){
      const i = Number(el.dataset.idx);
      const arr = Array.isArray(node.value) ? node.value.slice() : [];
      arr[i] = raw === '' ? null : Number(raw);
      while(arr.length && (arr[arr.length - 1] === null || arr[arr.length - 1] === undefined)) arr.pop();
      node.value = arr;
    }else{
      node.value = raw;
    }
    return;
  }
  if(field === 'width' || field === 'height'){ node[field] = raw === '' ? null : Number(raw); return; }
  if(field === 'unit'){ node.unit = raw; return; }
}

/* 结构变化才重渲染 */
function cbChange(e){
  const el = e.target.closest('[data-field]');
  if(!el) return;
  const path = el.dataset.path || '';
  const {node} = cbNode(path);
  if(!node) return;
  const field = el.dataset.field, raw = el.value;
  if(field === 'unit'){ node.unit = raw; return; }
  if(field === 'property'){
    const fresh = newRule(raw);
    Object.keys(node).forEach(k => delete node[k]);
    Object.assign(node, fresh);
    renderCondDlg(); return;
  }
  if(field === 'method'){
    node.method = raw;
    const f = condField(node.property);
    if(f && f.valueType === 'number_pair'){
      const arr = Array.isArray(node.value) ? node.value.slice() : [];
      node.value = raw === 'between' ? [arr[0] ?? null, arr[1] ?? null] : arr.slice(0, 1);
    }
    renderCondDlg(); return;
  }
  if(field === 'value'){
    /* 列表 / 数值数组由 input 事件按分支写进 node.value（:206-218），change 再拿 raw
       覆盖就会把它打回字符串 —— 点「应用」会先触发 change，这类条件因此永远被拦。 */
    if(el.dataset.list === '1' || el.dataset.idx !== undefined) return;
    /* 只有「形状 = 自定义比例」会因取值改变输入框数量，才需要重建；其余下拉原地更新即可，
       否则每选一次都整块重渲染，焦点掉到 body。 */
    const structural = node.property === 'shape' && (raw === 'custom' || node.value === 'custom');
    node.value = raw;                 /* 下拉（枚举 / 自定义比例） */
    if(structural) renderCondDlg();
    return;
  }
}

/* 前端先挑一遍毛病，比等服务端 400 友好 */
function cbFirstProblem(conds){
  const check = list => {
    for(const c of (list || [])){
      if(!c || typeof c !== 'object') return '条件格式不对';
      const rules = c.rules || [];
      if(!rules.length) return '有空的组：至少放一条规则';
      for(const r of rules){
        if(r && Array.isArray(r.rules)){
          const sub = check([r]);
          if(sub) return sub;
          continue;
        }
        if(!r || !r.property) return '有规则没选属性';
        const f = condField(r.property);
        if(!f) return `不认识的属性：${r.property}`;
        if((f.noValueMethods || []).includes(r.method)) continue;
        if(f.valueType == null) continue;   /* 后端不校验值，前端也不拦（与后端同一处语义） */
        if(r.property === 'shape' && r.value === 'custom'){
          if(typeof r.width !== 'number' || typeof r.height !== 'number') return '自定义比例要填宽和高';
          continue;
        }
        const v = r.value, vt = f.valueType;
        if(vt === 'number_pair'){
          const arr = Array.isArray(v) ? v : (v === undefined || v === null || v === '' ? [] : [v]);
          if(!arr.length) return `「${f.label}」还没填值`;
          if(arr.some(x => typeof x !== 'number' || Number.isNaN(x))) return `「${f.label}」的值要填数字`;
          if(r.method === 'between' && arr.length < 2) return `「${f.label}」的「介于」需要两个值`;
        }else if(vt === 'string_array'){
          if(!Array.isArray(v) || !v.length) return `「${f.label}」还没填值`;
        }else if(v === undefined || v === null || v === ''){
          return `「${f.label}」还没填值`;
        }
      }
    }
    return null;
  };
  return check(conds);
}

async function cbApply(){
  const problem = cbFirstProblem(condDraft);
  if(problem){ toast(problem, 'err'); return; }
  const conds = JSON.parse(JSON.stringify(condDraft));
  /* dry-run 期间把按钮挡住：连点两次会让两个请求各写一遍 state.conditions */
  const btn = $('#cbApply');
  if(btn && btn.disabled) return;
  if(btn){ btn.disabled = true; btn.textContent = '应用中…'; }
  /* 拿 limit=1 试一下：没有 dry-run 端点，这一枪最省事 */
  try{
    await api('/api/items?limit=1&conditions=' + encodeURIComponent(JSON.stringify(conds)));
  }catch(e){
    if(btn){ btn.disabled = false; btn.textContent = '应用'; }
    toast('条件不合法：' + e.message, 'err'); return;
  }
  state.conditions = conds;
  closeDlg(); renderCondBar(); reload(); commitNav();
}

let cbSavingSf = false;               /* 建智能文件夹的请求在飞时不要再发第二次 */
function cbSaveAsSf(){
  if(cbSavingSf) return;
  const problem = cbFirstProblem(condDraft);
  if(problem){ toast(problem, 'err'); return; }
  const conds = JSON.parse(JSON.stringify(condDraft));
  closeDlg();
  askText('智能文件夹名称', '', async n => {
    const name = (n || '').trim();
    if(!name) return;
    if(cbSavingSf) return;
    cbSavingSf = true;
    try{
      await api('/api/smartfolder/create', {name: name, conditions: conds});
      toast('智能文件夹已创建：' + name);
      await refreshLibraryMeta();
      await reload();
      commitNav();
    }catch(e){
      if(e.code === 'write_refused') toast('被守卫拒绝：' + e.message, 'err');
      else if(e.code === 'read_only') toast('只读模式：' + e.message, 'err');
      else toast('创建失败：' + e.message, 'err');
    }finally{ cbSavingSf = false; }
  });
}

async function dlgConditions(){
  try{ await loadCondMeta(); }
  catch(e){ toast('拿不到条件元数据：' + e.message, 'err'); return; }
  condDraft = (state.conditions && state.conditions.length)
    ? JSON.parse(JSON.stringify(state.conditions))
    : [{match: 'AND', boolean: 'TRUE', rules: [newRule('name')]}];
  openDlg(`<div class="dtitle">条件构建器</div>
    <div style="color:var(--text-3);font-size:var(--f12);margin-bottom:8px">
      多组之间是「且」；组内可切「且 / 或」，能加嵌套子组，整组可用「非」取反。
      上限 ${COND_META.maxConditions} 组 / 每组 ${COND_META.maxRules} 条。</div>
    <div class="cbwrap" id="cbwrap"></div>
    <div style="display:flex;gap:6px;margin:8px 0 4px">
      <button class="btn" id="cbAddGroup">＋条件组</button>
      <button class="btn" id="cbClear">清空</button>
    </div>
    <div class="drow"><button class="btn" data-close>取消</button>
      <button class="btn" id="cbSave">存为智能文件夹</button>
      <button class="btn primary" id="cbApply">应用</button></div>`);
  renderCondDlg();
  /* 监听挂在 #cbwrap 自己身上：renderCondDlg 只换它的 innerHTML */
  const w = $('#cbwrap');
  w.onclick = cbClick; w.oninput = cbInput; w.onchange = cbChange;
  $('#cbAddGroup').onclick = () => {
    if(condDraft.length >= COND_META.maxConditions){ toast(`最多 ${COND_META.maxConditions} 组`, 'err'); return; }
    condDraft.push({match: 'AND', boolean: 'TRUE', rules: [newRule('name')]});
    renderCondDlg();
  };
  $('#cbClear').onclick = () => {
    condDraft = [{match: 'AND', boolean: 'TRUE', rules: [newRule('name')]}];
    renderCondDlg();
  };
  $('#cbApply').onclick = cbApply;
  $('#cbSave').onclick = cbSaveAsSf;
}

$('#condBtn').onclick = () => dlgConditions();
$('#condbar').onclick = e => {
  if(e.target.closest('[data-condclear]')){
    state.conditions = null; renderCondBar(); renderTags(); reload(); commitNav(); return;
  }
  if(e.target.closest('#condChip')) dlgConditions();
};

