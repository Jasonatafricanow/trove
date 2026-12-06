/* platform.js — 平台展示层与键盘归一化单点。
   数据层统一保持规范写法（'Ctrl+…' / 'Delete'），只在显示（keyText / macText）
   与事件归一（eventKeyNorm）处按平台适配。 */
var IS_MAC = /mac|iphone|ipad/i.test(
  (navigator.userAgentData && navigator.userAgentData.platform) || navigator.platform || navigator.userAgent || ''
);
var MOD_LABEL = IS_MAC ? '⌘' : 'Ctrl';

/* macOS 上 Option(Alt)+数字/字母 会输入特殊字符（如 ¡™£¢），用 e.code 还原基础键名。 */
function eventKeyNorm(e){
  if(!e || !e.key) return '';
  if(IS_MAC && e.altKey && e.code){
    if(/^Digit([0-9])$/.test(e.code)) return RegExp.$1;
    if(/^Key([A-Z])$/.test(e.code)) return e.shiftKey ? RegExp.$1 : RegExp.$1.toLowerCase();
    if(e.code === 'Equal') return '=';
    if(e.code === 'Minus') return '-';
    if(e.code === 'BracketLeft') return '[';
    if(e.code === 'BracketRight') return ']';
  }
  return e.key;
}

/* 规格 → 显示文案（精确按 + 分段替换）。 */
function keyText(spec){
  var s = String(spec == null ? '' : spec);
  if(!IS_MAC) return s;
  return s.split('+').map(function(x){
    if(x === 'Ctrl') return '⌘';
    if(x === 'Alt') return '⌥';
    if(x === 'Delete' || x === 'Backspace') return '⌫';
    return x;
  }).join('+');
}

/* 整段散文 → 显示文案（toast / 确认框 / 提示里的 "Ctrl+Z"、"Alt+1"、"Delete" 等）。 */
function macText(s){
  var t = String(s == null ? '' : s);
  if(!IS_MAC) return t;
  return t.replace(/Ctrl/g, '⌘').replace(/Alt/g, '⌥').replace(/\bDelete\b|\bDel\b/g, '⌫');
}

/* 静态骨架里写死的快捷键文案（index.html 的 title/aria-label/.kbd 与 #vFoot）。 */
function applyPlatformLabels(){
  if(!IS_MAC) return;
  var need = /Ctrl|Alt|\bDel(ete)?\b/;
  var nodes = document.querySelectorAll('[title],[aria-label],.kbd');
  for(var i = 0; i < nodes.length; i++){
    var n = nodes[i];
    var t = n.getAttribute('title');
    if(t && need.test(t)) n.setAttribute('title', macText(t));
    var a = n.getAttribute('aria-label');
    if(a && need.test(a)) n.setAttribute('aria-label', macText(a));
    if(n.classList && n.classList.contains('kbd') && need.test(n.textContent)){
      n.textContent = macText(n.textContent);
    }
  }
  var vf = document.getElementById('vFoot');
  if(vf && need.test(vf.textContent)) vf.textContent = macText(vf.textContent);
}
