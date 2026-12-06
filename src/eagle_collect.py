"""浏览器扩展采集入口的服务端半边（规划 D2 / D3 / D4）。

分工：URL 发现与元数据归扩展（吃浏览器登录态——小红书笔记页服务端只能拿到
36 KB 登录墙，实测），字节下载归这里：服务端出网，按站点规则把缩略图 / 签名
URL 还原成原图，再带上站点 Referer 绕开防盗链。

对外函数：
    enlarge_url(url, rules=None)        还原原图 URL（纯字符串，不出网）
    rule_for(url, rules=None)           命中哪条站点规则
    effective_rules(rules_file=None)    内置规则 + 用户规则文件的合并结果
    download(url, dest, ...)            下载一个 URL 到 dest 目录，返回落盘路径
    collect(lib, items, ...)            批量：还原 → 下载到库外临时目录 → ef.import_files

内置规则只放两条（小红书 / Pinterest，都是探针实测过的，出处见下）；其余站点原样
返回——不做预防性抽象（项目规则 4）。要加站点不用改代码：写一个 JSON 规则文件，
服务端默认读 <state-dir>/collect-rules.json（可用 --collect-rules 换路径），形状见
load_rules()。用户规则排在内置之前，所以同一站点可以被用户规则覆盖。

collect 会如实报告「用的是哪张图」：matched 命中站点规则的条数、enlarged 成功换成
原图的条数、fallback 退回页面 URL 成功的条数（原图被防盗链拒绝时），后者同时进
notes —— 画质差别不再静默。

实测数据（2026-10-08，见 docs/规划-浏览器扩展.md §2.1）：
    sns-webpic-qc 签名 URL      服务端 403（带 Referer 也 403）
    sns-img-al/<fileid>         无 Referer 403；带 Referer 200（webp 394946 B / jpeg 868754 B）
    i.pinimg.com/originals/...  无 Referer 200 image/png（44 KB）
"""
from __future__ import annotations

import contextlib
from concurrent.futures import ThreadPoolExecutor
import hashlib
import ipaddress
import json
import os
import re
import shutil
import socket
import tempfile
import threading
import urllib.parse
import urllib.request
from pathlib import Path

import eagle_files as ef

UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
      "(KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36")
TIMEOUT = 30
MAX_BYTES = 512 * 1024 * 1024
MAX_ITEMS = 200

# 扩展名白名单：URL 后缀命中就直接用，省一次嗅探（视频几十 MB 不重复读盘）。
_EXT_OK = {"jpg", "jpeg", "png", "webp", "gif", "avif", "bmp", "svg",
           "mp4", "mov", "webm", "m4v"}
_EXT_BY_MIME = {
    "image/jpeg": ".jpg", "image/png": ".png", "image/webp": ".webp",
    "image/gif": ".gif", "image/avif": ".avif", "image/bmp": ".bmp",
    "video/mp4": ".mp4", "video/webm": ".webm", "video/quicktime": ".mov",
}

# ---- 站点原图还原规则（出处：Eagle for Chrome js/lib/api/url-enlarger.js）----
_PIN_HOST = re.compile(r"^https?://[^/]*pinimg\.com/", re.I)
_XHS_HOST = re.compile(r"^https?://[^/]*xhscdn\.com/", re.I)
# url-enlarger.js:632 —— 换 sns-img-al 主机 + 只留文件名（去掉 ! 参数后缀）。
_XHS_PATH = re.compile(
    r"://[^/]+(\.xhscdn\.com/+)\d+/+[0-9a-f]{10,}/([^/.?#!]+)(?:[?#!].*)?", re.I)


def _pin_orig(url: str) -> str:
    # url-enlarger.js:309 —— 尺寸段换成 originals。75x75_RS 是头像缩略图，
    # 换掉必 404，Eagle 也是直接返回原 URL。
    if "75x75_RS" in url:
        return url
    return re.sub(r"\d+x", "originals", url)


def _xhs_orig(url: str) -> str:
    return _XHS_PATH.sub(r"://sns-img-al\1\2", url).split("!")[0]


# referer=None 表示实测不需要（带上反而可能被判定盗链）。
RULES = (
    {"name": "pinterest", "match": _PIN_HOST, "orig": _pin_orig, "referer": None},
    {"name": "xiaohongshu", "match": _XHS_HOST, "orig": _xhs_orig,
     "referer": "https://www.xiaohongshu.com/"},
)


# 用户规则文件（JSON）的形状：{"rules": [{"name", "match", "sub"?, "strip"?, "referer"?}]}
#   match    正则（re.I），命中该站点
#   sub      [pattern, replacement]，对 URL 做 re.sub —— 还原原图的那一步
#   strip    字符串，从它第一次出现处截断（例如小红书的 "!" 参数后缀）
#   referer  出网时带的 Referer，缺省不带
# 任何一项形状不对就跳过那一条；整个文件读不出来就当没有用户规则（绝不抛）。
def _make_orig(pair, strip):
    def orig(url: str) -> str:
        s = re.sub(pair[0], pair[1], url) if pair else url
        if strip:
            s = s.split(strip)[0]
        return s
    return orig


def load_rules(path) -> list:
    """读用户规则文件；文件不存在 / 坏 JSON / 坏条目一律忽略（返回 []，不抛）。"""
    if not path:
        return []
    try:
        data = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return []
    raw = data.get("rules") if isinstance(data, dict) else data
    if not isinstance(raw, list):
        return []
    out = []
    for i, r in enumerate(raw):
        if not isinstance(r, dict):
            continue
        pat = r.get("match")
        if not isinstance(pat, str) or not pat.strip():
            continue
        try:
            rx = re.compile(pat, re.I)
        except re.error:
            continue
        sub = r.get("sub")
        pair = (sub[0], sub[1]) if (isinstance(sub, (list, tuple)) and len(sub) == 2
                                    and all(isinstance(x, str) for x in sub)) else None
        strip = r.get("strip")
        ref = r.get("referer")
        out.append({
            "name": str(r.get("name") or "user-%d" % (i + 1)),
            "match": rx,
            "orig": _make_orig(pair, strip if isinstance(strip, str) and strip else None),
            "referer": ref.strip() if isinstance(ref, str) and ref.strip() else None,
            "user": True,
        })
    return out


def effective_rules(rules_file=None) -> list:
    """用户规则 + 内置规则（用户在前，同站点以用户规则为准）。"""
    return load_rules(rules_file) + list(RULES)


def rule_for(url: str, rules=None):
    """返回命中的站点规则，没命中返回 None。rules=None 时只看内置规则。"""
    for r in (RULES if rules is None else rules):
        if r["match"].search(url or ""):
            return r
    return None


def enlarge_url(url: str, rules=None) -> str:
    """把缩略图 / 带签名的 URL 还原成原图 URL；命不中规则原样返回。"""
    r = rule_for(url, rules)
    return r["orig"](url) if r else url


def safe_name(name: str, fallback: str = "image") -> str:
    """把标题洗成能当文件名用的短名（Windows 非法字符 + 尾部的点/空格）。"""
    s = re.sub(r'[\\/:*?"<>|\x00-\x1f]', "_", str(name or "")).strip()
    s = re.sub(r"\s+", " ", s).strip(" .")
    if not s:
        s = fallback
    return s[:120].strip(" .") or fallback


def _ext_for(url: str, ctype: str, head: bytes) -> str:
    path = (url or "").split("?")[0].split("#")[0]
    suf = path.rsplit(".", 1)[-1].lower() if "." in path.rsplit("/", 1)[-1] else ""
    if suf in _EXT_OK:
        return "." + suf
    if ctype in _EXT_BY_MIME:
        return _EXT_BY_MIME[ctype]
    if head:
        try:
            import eagle_mime as em
            m = em.sniff_mime(head, "")
        except Exception:
            m = ""
        if m in _EXT_BY_MIME:
            return _EXT_BY_MIME[m]
    return ".bin"


# ---- SSRF 防护 ----
# 服务端出网 = 「让本机替调用方去取任意 URL」：内网服务、云元数据、本机其它端口全在
# 这条路径后面。默认只允许公网地址（域名解析出的每个 IP 都校验，重定向每一跳再校验）；
# 本机自检（tests/m2-edit/test_collect.py 用 127.0.0.1 的 http.server 供图）用环境变量
# TROVE_ALLOW_PRIVATE_FETCH=1 打开，属于本机主动选择，不是可以远程触发的东西。
ALLOW_PRIVATE_NET = os.environ.get("TROVE_ALLOW_PRIVATE_FETCH") == "1"


def _public_ip(ip) -> bool:
    return not (ip.is_private or ip.is_loopback or ip.is_link_local or ip.is_multicast
                or ip.is_reserved or ip.is_unspecified)


def check_url(url: str) -> None:
    """URL 必须是 http/https，且解析到的每个 IP 都是公网地址，否则抛 ValueError。

    只校验"字符串里没写 127.0.0.1"没用：域名可以解析到内网。所以取 getaddrinfo 的
    全部结果逐个判。重定向由 _GuardedRedirect 在每一跳再调一次。
    """
    if ALLOW_PRIVATE_NET:
        return
    u = urllib.parse.urlsplit(url)
    if u.scheme not in ("http", "https"):
        raise ValueError("只允许 http/https URL")
    host = u.hostname
    if not host:
        raise ValueError("URL 没有主机名")
    try:
        infos = socket.getaddrinfo(host, u.port or (443 if u.scheme == "https" else 80),
                                   proto=socket.IPPROTO_TCP)
    except OSError as e:
        raise ValueError("域名无法解析：%s" % e)
    for info in infos:
        try:
            ip = ipaddress.ip_address(info[4][0])
        except ValueError:
            raise ValueError("域名解析结果不是 IP：%s" % (info[4][0],))
        if not _public_ip(ip):
            raise ValueError("拒绝访问内网地址：%s → %s" % (host, ip))


class _GuardedRedirect(urllib.request.HTTPRedirectHandler):
    """每一跳重定向都重新校验目标地址。

    只查初始 URL 会被「302 到 http://127.0.0.1:41595/...」绕过 —— urllib 自己会
    跟跳转，所以校验必须挂在跳转回调上。
    """

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        check_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


_OPENER = urllib.request.build_opener(_GuardedRedirect)


_DL_NAME_LOCK = threading.Lock()
_COLLECT_WORKERS = 6


def _reserve_download_path(dest_dir: Path, stem: str, ext: str) -> Path:
    """并发下载下用 O_EXCL 原子抢占目标文件名，避免同名图片互相覆盖。"""
    with _DL_NAME_LOCK:
        i = 1
        while True:
            cand = dest_dir / (f"{stem}{ext}" if i == 1 else f"{stem}-{i}{ext}")
            try:
                fd = os.open(str(cand), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
                os.close(fd)
                return cand
            except FileExistsError:
                i += 1


def download(url: str, dest_dir, name: str | None = None, referer: str | None = None,
             timeout: int = TIMEOUT, max_bytes: int = MAX_BYTES) -> Path:
    """下载 url 到 dest_dir，返回落盘路径。

    文件名用 name（条目名就取自文件名——ef.import_files 里 name=p.stem），
    所以扩展传的 title 会直接变成库里的条目名。失败抛异常，不留半个文件。
    """
    dest_dir = Path(dest_dir)
    dest_dir.mkdir(parents=True, exist_ok=True)
    check_url(url)
    req = urllib.request.Request(url, headers={"User-Agent": UA, "Accept": "*/*"})
    if referer:
        req.add_header("Referer", referer)
    out = None
    try:
        with _OPENER.open(req, timeout=timeout) as resp:
            try:
                n = int(resp.headers.get("Content-Length") or 0)
            except (TypeError, ValueError):
                n = 0
            if n > max_bytes:
                raise RuntimeError("文件过大（%d 字节），已跳过" % n)
            head = resp.read(4096)
            ctype = (resp.headers.get("Content-Type") or "").split(";")[0].strip().lower()
            stem = safe_name(name or hashlib.sha1(url.encode("utf-8")).hexdigest()[:16])
            ext = _ext_for(url, ctype, head)
            out = _reserve_download_path(dest_dir, stem, ext)
            with open(out, "wb") as f:
                f.write(head)
                total = len(head)
                while True:
                    chunk = resp.read(1 << 20)
                    if not chunk:
                        break
                    total += len(chunk)
                    if total > max_bytes:
                        raise RuntimeError("文件超过上限 %d 字节" % max_bytes)
                    f.write(chunk)
        return out
    except Exception:
        if out is not None:
            try:
                out.unlink()
            except OSError:
                pass
        raise


def collect(lib, items, folder_id=None, tags=None, journal_dir=None,
            force: bool = False, L=None, timeout: int = TIMEOUT,
            lock=None, rules=None, rules_file=None) -> dict:
    """把 [{url, title, pageUrl, tags, referer}] 批量采集进库。

    先并发下载到库外临时目录（最多 6 路并发，且在库锁之外），再按标签分组各调一次
    ef.import_files。返回 {imported, ids, skipped, notes, folder, matched, enlarged, fallback}。
    """
    base_tags = [str(t).strip() for t in (tags or []) if str(t).strip()]
    tmp = Path(tempfile.mkdtemp(prefix="trove-collect-"))
    skipped: list[dict] = []
    fellback: list[dict] = []
    groups: dict[tuple, list[str]] = {}
    overrides: dict[str, dict] = {}
    matched = 0
    enlarged = 0
    eff_rules = list(rules) if rules is not None else effective_rules(rules_file)
    try:
        # 1) 预处理与规则匹配（每条只匹配一次 rule_for）
        jobs = []
        for it in items:
            it = it or {}
            url = str(it.get("url") or "").strip()
            if not url.lower().startswith(("http://", "https://")):
                skipped.append({"url": url, "reason": "不是 http/https URL"})
                continue
            rule = rule_for(url, eff_rules)
            if rule is not None:
                matched += 1
                src = enlarge_url(url, [rule])
            else:
                src = url
            ref = (it.get("referer") or (rule or {}).get("referer")
                   or it.get("pageUrl") or None)
            title = it.get("title") or url.rsplit("/", 1)[-1].split("?")[0]
            t_key = tuple(dict.fromkeys(
                base_tags + [str(x).strip() for x in (it.get("tags") or []) if str(x).strip()]
            ))
            page = str(it.get("pageUrl") or "").strip()
            jobs.append((url, src, title, ref, t_key, page))

        # 2) 并发下载（保持输入顺序聚合结果）
        def _dl_one(job):
            url, src, title, ref, t_key, page = job
            try:
                p = download(src, tmp, name=title, referer=ref, timeout=timeout)
                return ("ok", p, src != url, None, url, t_key, page)
            except Exception as e:
                if src != url:
                    try:
                        p = download(url, tmp, name=title, referer=ref, timeout=timeout)
                        return ("fallback", p, False,
                                "%s: %s" % (type(e).__name__, e), url, t_key, page)
                    except Exception as e2:
                        return ("skip", None, False,
                                "%s: %s" % (type(e2).__name__, e2), url, t_key, page)
                return ("skip", None, False,
                        "%s: %s" % (type(e).__name__, e), url, t_key, page)

        if len(jobs) > 1:
            workers = min(_COLLECT_WORKERS, len(jobs))
            with ThreadPoolExecutor(max_workers=workers) as ex:
                dl_results = list(ex.map(_dl_one, jobs))
        else:
            dl_results = [_dl_one(j) for j in jobs]

        for status, p, was_enlarged, reason, url, t_key, page in dl_results:
            if status == "skip":
                skipped.append({"url": url, "reason": reason})
                continue
            if status == "fallback":
                fellback.append({"url": url, "reason": reason})
            elif was_enlarged:
                enlarged += 1
            ps = str(p)
            groups.setdefault(t_key, []).append(ps)
            if page:
                overrides[ps] = {"url": page}

        total = {"imported": 0, "ids": [], "skipped": list(skipped),
                 "notes": [], "folder": folder_id, "matched": matched,
                 "enlarged": enlarged, "fallback": fellback}
        for t, paths in groups.items():
            # 出网下载一律在库锁之外；只有真正改库的 import_files 才进锁。
            with (lock() if lock is not None else contextlib.nullcontext()):
                r = ef.import_files(lib, paths, folder_id=folder_id, tags=list(t),
                                    journal_dir=journal_dir, force=force, L=L,
                                    overrides=overrides)
            total["imported"] += r.get("imported") or 0
            total["ids"] += r.get("ids") or []
            total["skipped"] += r.get("skipped") or []
            total["notes"] += r.get("notes") or []
        if fellback:
            total["notes"].append(
                "有 %d 条用的是页面给的 URL（原图没拿到，画质可能不是原图）：%s"
                % (len(fellback), "；".join(x["url"] for x in fellback[:3])))
        return total
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
