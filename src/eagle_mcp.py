#!/usr/bin/env python3
"""eagle_mcp —— Trove 的 MCP（Model Context Protocol）stdio 服务：把只读库查询交给 AI 客户端。

传输：stdio 上的「换行分隔 JSON-RPC 2.0」——一行一条消息，行内不能有换行。
stdout 只走协议，日志一律走 stderr（混一行进 stdout 客户端就解析失败）。

手写工具（永远可用，全部只读）7 个：
    library_info   库概况（名称 / 路径 / 条目数 / 标签 / 扩展名 / 缺失文件 / 结构提示）
    stats          库健康面板（回收站 / 无缩略图 / hashKey 泄漏 / 损坏条目 / 无原文件）
    search_items   走 Library.query 的查询语法（tag:  ext:  btime:2026-06  star>=3 …）
    item_get       单条目完整元数据 + 原文件路径
    list_folders   文件夹扁平清单 + 树 + 智能文件夹
    list_tags      标签清单（含别名 / 使用次数）
    duplicates     重复文件：mode=exact（size+sha1）或 mode=similar（dHash 近似）

不做 resources / prompts / HTTP+SSE，也没有鉴权层：stdio 由父进程独占，没有网络面
（HTTP 面刚补过 Origin / Host / SSRF 防护，MCP 不该把那扇门再开一次）。

第二阶段（写工具，2026-10-14）：--allow-write 打开后，把 eagle_action_registry 的
ACTIONS（24 条：19 写 + 5 只读）里的**写** action 派生成工具——工具名 = action 名把 "."
换成 "_"
（folder_create / tag_set / import_files / undo …），inputSchema 从注册表 params 生成，
调用一律走 eagle_action_engine.run_action（参数校验 → dry_run → 领域公开 API），
所以守卫（Eagle 占用 / 只读盘）、journal、撤销与 CLI / HTTP **完全同源**，没有第二份实现。
写 action 的 dry_run **默认 true**：不显式传 false 就只返回 would_change 预览，不落盘。
不打开 --allow-write 时写工具根本不出现在 tools/list 里；actions 工具列注册表全表
（含 params / returns / needs_write）供客户端自查（那 5 个只读 action 由上面的手写工具承担，
不重复暴露，actions 的 notes 里写着）。写日志默认落 <库父目录>/m2-journal——
库内仍然只读，一个字节都不进 .library。

客户端配置（Claude Desktop / 任意 MCP 客户端）：
    {"mcpServers": {"trove": {"command": "python",
        "args": ["-X", "utf8", "<repo>/src/eagle_mcp.py", "--lib", "<库目录>"]}}}

命令行：
    python -X utf8 src/eagle_mcp.py --lib D:\\TroveLibraries\\怨那.library [--cache-dir DIR]
    python -X utf8 src/eagle_mcp.py --lib <库> --allow-write      # 打开写工具（默认 dry_run）
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import eagle_action_engine as eae  # noqa: E402
import eagle_conditions as ec  # noqa: E402
import eagle_action_registry as ear  # noqa: E402
import eagle_files as ef  # noqa: E402
import eagle_organize as eo  # noqa: E402
import eagle_phash as eph  # noqa: E402
import eagle_version as EV  # noqa: E402
from eagle_library import ID_RE, Library  # noqa: E402

PROTOCOL_VERSION = "2024-11-05"
DEFAULT_LIMIT = 120
MAX_LIMIT = 500
MAX_TEXT = 200000
MAX_GROUPS = 200
MAX_GROUP_ITEMS = 50
MAX_TAG_ROWS = 500

INSTRUCTIONS = (
    "Trove 图片库（Eagle 目录）的访问。search_items 走查询语法"
    "（tag:猫 / ext:png / btime:2026-06 / star>=3 / 自由词），item_get 取单条完整元数据，"
    "duplicates 找重复（exact 字节相同 / similar 视觉相似）。"
)
WRITE_INSTRUCTIONS = (
    "写工具已启用（--allow-write）：folder_* / tag_* / import_* / rename_* / undo 等直接改库，"
    "默认 dry_run=true 只给预览；要真写必须显式传 dry_run=false。撤销用 undo"
    "（默认取该库最新一份未消费的日志）。库里只读的承诺仍然成立：写日志落在库外。"
)


class ToolError(Exception):
    """工具级错误：回给客户端 {content, isError:true}，而不是 JSON-RPC error。"""


class Session:
    """按需加载的库会话。

    默认只读。索引缓存与感知哈希缓存只在显式给了 --cache-dir 时才落盘，且一定落在库外；
    不给就一个字节都不写。allow_write=True（--allow-write）时写路径全部经
    eagle_action_engine.run_action，与 CLI / HTTP 同源；写日志落 <库父目录>/m2-journal。
    """

    def __init__(self, lib_path: Path, cache_dir: Path | None = None,
                 allow_write: bool = False) -> None:
        self.path = Path(lib_path)
        self.cache_dir = Path(cache_dir) if cache_dir else None
        self.allow_write = bool(allow_write)
        self._lib = None

    @property
    def lib(self) -> Library:
        if self._lib is None:
            idx = (self.cache_dir / "libindex") if self.cache_dir else None
            self._lib = Library(self.path, index_cache_dir=idx)
        return self._lib

    def forget(self) -> None:
        """丢掉内存里的库快照（写完之后调用）：下一次读重新索引，避免回陈旧数据。"""
        self._lib = None

    @property
    def phash_dir(self) -> Path | None:
        if self.cache_dir is None:
            return None
        d = self.cache_dir / "phash"
        d.mkdir(parents=True, exist_ok=True)
        return d


def _arg_str(args: dict, key: str, default=None):
    v = args.get(key)
    if v is None:
        return default
    if not isinstance(v, str):
        raise ToolError("%s 得是字符串（给了 %r）" % (key, v))
    return v


def _arg_int(args: dict, key: str, default=None, lo=None, hi=None):
    v = args.get(key)
    if v is None:
        return default
    try:
        n = int(v)
    except (TypeError, ValueError):
        raise ToolError("%s 得是整数（给了 %r）" % (key, v))
    if lo is not None and n < lo:
        raise ToolError("%s 不能小于 %d（给了 %d）" % (key, lo, n))
    if hi is not None and n > hi:
        raise ToolError("%s 不能大于 %d（给了 %d）" % (key, hi, n))
    return n


def _arg_bool(args: dict, key: str, default: bool = False) -> bool:
    v = args.get(key)
    return default if v is None else bool(v)


def _clip_list(g: dict, key: str) -> None:
    v = g.get(key)
    if isinstance(v, list) and len(v) > MAX_GROUP_ITEMS:
        g[key] = v[:MAX_GROUP_ITEMS]


def _t_library_info(sess: Session, args: dict) -> dict:
    lib = sess.lib
    return {
        "name": lib.name,
        "path": str(lib.path),
        "applicationVersion": lib.app_version,
        "compatNotes": lib.compat_notes[:5],
        "itemCount": len(lib.order),
        "aliveCount": lib._alive_count,
        "folderCount": len(lib._flat_folders),
        "smartFolders": [{"id": s.get("id"), "name": s.get("name")}
                         for s in lib.smart_folders],
        "tagGroups": list(lib.tag_groups),
        "tagTotal": len(lib.tags),
        "tags": [{"name": t, "count": c} for t, c in lib.tags.most_common(200)],
        "exts": [{"ext": e, "count": c} for e, c in lib.exts.most_common(40)],
        "missingCount": lib._missing_alive_count,
        "corrupt": lib.corrupt[:5],
    }


def _t_stats(sess: Session, args: dict) -> dict:
    return sess.lib.summary_stats()


def _t_search_items(sess: Session, args: dict) -> dict:
    lib = sess.lib
    limit = min(max(0, _arg_int(args, "limit", DEFAULT_LIMIT, lo=0)), MAX_LIMIT)
    offset = max(0, _arg_int(args, "offset", 0, lo=0))
    ids = args.get("ids")
    if ids is not None and not isinstance(ids, list):
        raise ToolError("ids 得是数组")
    conds = args.get("conditions")
    if conds is not None:
        okc, err = ec.validate_conditions(conds)
        if not okc:
            raise ToolError("conditions 非法：%s" % err)
    rows, total = lib.query(
        conditions=conds,
        q=_arg_str(args, "q"),
        folder=_arg_str(args, "folder"),
        tag=_arg_str(args, "tag"),
        ext=_arg_str(args, "ext"),
        sort=_arg_str(args, "sort", "btime_desc") or "btime_desc",
        offset=offset, limit=limit,
        include_deleted=_arg_bool(args, "includeDeleted"),
        deleted_only=_arg_bool(args, "deletedOnly"),
        untagged=_arg_bool(args, "untagged"),
        unfiled=_arg_bool(args, "unfiled"),
        missing=_arg_bool(args, "missing"),
        ids=[str(x) for x in ids] if ids is not None else None,
    )
    # query 可能给 brief 行，也可能给原始 meta（看调用方）；两种都收，统一成 brief。
    out = [lib.brief(r) if "_id" in r else r for r in rows]
    return {"total": total, "offset": offset, "limit": limit,
            "returned": len(out), "items": out}


def _t_item_get(sess: Session, args: dict) -> dict:
    lib = sess.lib
    iid = _arg_str(args, "id")
    if not iid:
        raise ToolError("要 id（条目 ID）")
    if not ID_RE.match(iid):
        raise ToolError("非法 ID：%r" % iid)
    m = lib.items.get(iid)
    if m is None:
        raise ToolError("条目不存在：%s" % iid)
    d = lib.brief(m)
    d["palettes"] = m.get("palettes") or []
    d["meta"] = {k: v for k, v in m.items() if not k.startswith("_")}
    return d


def _t_list_folders(sess: Session, args: dict) -> dict:
    lib = sess.lib
    return {
        "flat": lib.flat_folders(),
        "tree": lib.folders,
        "smartFolders": [{"id": s.get("id"), "name": s.get("name"),
                          "icon": s.get("icon", ""),
                          "conditions": s.get("conditions", [])}
                         for s in lib.smart_folders],
    }


def _t_list_tags(sess: Session, args: dict) -> dict:
    lib = sess.lib
    return {
        "tags": eo.library_tags(lib.path, lib),
        "counts": [{"name": t, "count": c}
                   for t, c in lib.tags.most_common(MAX_TAG_ROWS)],
        "total": len(lib.tags),
    }


def _t_duplicates(sess: Session, args: dict) -> dict:
    lib = sess.lib
    mode = (_arg_str(args, "mode", "exact") or "exact").lower()
    min_size = max(0, _arg_int(args, "minSize", 1024, lo=0))
    if mode == "similar":
        threshold = _arg_int(args, "threshold", eph.DEFAULT_THRESHOLD,
                             lo=0, hi=eph.MAX_THRESHOLD)
        data = eph.find_similar(lib.path, threshold=threshold, min_size=min_size,
                                cache_dir=sess.phash_dir, L=lib)
    elif mode == "exact":
        data = ef.find_duplicates(lib.path, min_size=min_size, L=lib)
    else:
        raise ToolError("mode 只能是 exact 或 similar（给了 %r）" % mode)
    data["mode"] = mode
    groups = data.get("groups") or []
    data["groupTotal"] = len(groups)
    out = []
    for g in groups[:MAX_GROUPS]:
        g = dict(g)
        for k in ("ids", "names", "paths", "sizes", "thumb", "dist"):
            _clip_list(g, k)
        out.append(g)
    data["groups"] = out
    return data


_STR = {"type": "string"}
_INT = {"type": "integer"}
_BOOL = {"type": "boolean"}


def _schema(props: dict, required=()) -> dict:
    return {"type": "object", "properties": props, "required": list(required),
            "additionalProperties": False}


TOOLS = [
    {"name": "library_info", "description": "库概况：名称、路径、Eagle 版本、条目数/存活数、"
     "文件夹数、智能文件夹、标签分组、标签与扩展名分布、缺失文件数、结构提示。",
     "inputSchema": _schema({}), "run": _t_library_info},
    {"name": "stats", "description": "库健康面板：条目/回收站/无缩略图（含是否有 noThumbnail "
     "标记）/调色板 hashKey 泄漏/有原文件的条目/标签数/损坏条目。",
     "inputSchema": _schema({}), "run": _t_stats},
    {"name": "search_items", "description": "按查询语法搜索条目（tag:X  ext:X  folder:ID或名字  "
     "person:X  star>=3  w>1000  size>1MB  btime:2026-06  mtime>=2026-06-01  今天/7d/1y  "
     "自由词；空格分隔即 AND，!= 是排除）。返回 brief 行（含 id/name/尺寸/标签/时间/路径）。",
     "inputSchema": _schema({
         "q": {**_STR, "description": "查询串，例：\"tag:猫 ext:png btime:2026-06\""},
         "folder": {**_STR, "description": "文件夹 id 或名字（含子孙）"},
         "tag": _STR, "ext": _STR,
         "sort": {**_STR, "description": "btime_desc（默认）/ btime_asc / mtime_desc / "
                  "mtime_asc / name_asc / name_desc / size_desc / size_asc / star_desc"},
         "offset": {**_INT, "description": "跳过条数，默认 0"},
         "limit": {**_INT, "description": "返回条数，默认 120，上限 500"},
         "ids": {"type": "array", "items": _STR, "description": "只取这些 id（空数组＝不返回）"},
         "includeDeleted": {**_BOOL, "description": "含回收站条目，默认 false"},
         "deletedOnly": {**_BOOL, "description": "只看回收站，默认 false"},
         "untagged": {**_BOOL, "description": "只看没有标签的，默认 false"},
         "unfiled": {**_BOOL, "description": "只看没进文件夹的，默认 false"},
         "missing": {**_BOOL, "description": "只看原文件不在磁盘上的，默认 false"},
         "conditions": {"type": "array", "description": "条件树（eagle_conditions 统一模型，"
                        "与 UI 智能文件夹同一套 DSL）；与 q 同时给就是 AND"},
     }), "run": _t_search_items},
    {"name": "item_get", "description": "单条目完整信息：brief 字段 + 调色板 + 原始 metadata "
     "（不含内部派生字段）。",
     "inputSchema": _schema({"id": {**_STR, "description": "条目 ID"}}, ["id"]),
     "run": _t_item_get},
    {"name": "list_folders", "description": "文件夹：扁平清单（含层级路径与计数）、"
     "库根 metadata.json 里的树、智能文件夹（含条件树）。",
     "inputSchema": _schema({}), "run": _t_list_folders},
    {"name": "list_tags", "description": "标签清单（含别名/使用次数）与全库标签计数。",
     "inputSchema": _schema({}), "run": _t_list_tags},
    {"name": "duplicates", "description": "重复文件分组。mode=exact 按字节（size 分组 + "
     "sha1）；mode=similar 按感知哈希 dHash + 汉明距离（改过 EXIF / 重存 / 缩放一档也能找到，"
     "阈值 0…7，默认 3）。",
     "inputSchema": _schema({
         "mode": {**_STR, "enum": ["exact", "similar"], "description": "默认 exact"},
         "minSize": {**_INT, "description": "忽略小于这个字节数的文件，默认 1024"},
         "threshold": {**_INT, "description": "similar 的汉明距离阈值 0…7，默认 3"},
     }), "run": _t_duplicates},
]

# --------------------------------------------------------------------------
# 派生工具：从 eagle_action_registry 的 ACTIONS 生成（一份定义，处处派生）
# --------------------------------------------------------------------------

# 只派生写 action：注册表里那 5 个只读 action（trash.list ≈ search_items deletedOnly、
# condition.filter ≈ search_items conditions、folder.list ≈ list_folders、tag.list ≈ list_tags、
# dup.find ≈ duplicates）由手写只读工具承担，再暴露一遍就是第二份定义了。
_READ_ACTIONS_NOTE = ("只读 action（trash.list / condition.filter / folder.list / tag.list / "
                      "dup.find）由手写只读工具承担，不重复暴露")

# 注册表参数类型 → JSON Schema；认不出来的不限制类型（run_action 的校验兜底）。
_JSON_TYPE = {
    "str": {"type": "string"},
    "path": {"type": "string"},
    "int": {"type": "integer"},
    "float": {"type": "number"},
    "bool": {"type": "boolean"},
    "dict": {"type": "object"},
    "list": {"type": "array"},
    "list[str]": {"type": "array", "items": {"type": "string"}},
    "list[list]": {"type": "array"},
}


def _json_type(type_str) -> dict:
    t = str(type_str or "").replace("|None", "").strip()
    return dict(_JSON_TYPE.get(t, {}))


def _derived_name(action_name: str) -> str:
    """action 名 → MCP 工具名：folder.create → folder_create。"""
    return action_name.replace(".", "_")


def _action_schema(a: dict) -> dict:
    """注册表 params → inputSchema（写 action 额外带 dry_run，默认 true）。"""
    props = {}
    for key, spec in a["params"].items():
        p = _json_type(spec.get("type"))
        doc = spec.get("doc") or ""
        if spec.get("default") is not None:
            doc = ("%s（默认 %r）" % (doc, spec["default"])).strip()
        if doc:
            p["description"] = doc
        props[key] = p
    required = [k for k, s in a["params"].items() if s.get("required")]
    if a["needs_write"]:
        props["dry_run"] = {"type": "boolean",
                            "description": "True（默认）= 只预览 would_change，不写库；"
                                           "要真正写必须显式传 false"}
    out = _schema(props, required)
    if a.get("returns"):
        out["x-returns"] = a["returns"]
    return out


def _action_desc(a: dict) -> str:
    """工具描述：action 名 + 读写 + 注册表 doc（一份定义，不手抄）。"""
    kind = "写库操作" if a["needs_write"] else "只读操作"
    tail = "默认 dry_run=true，传 false 才落盘。" if a["needs_write"] else ""
    return "[action %s · %s] %s%s" % (a["name"], kind, a["doc"], tail)


def _t_action(action_name: str):
    """派生工具的执行体：与 CLI / HTTP 同一个 eagle_action_engine.run_action。"""
    def run(sess: Session, args: dict) -> dict:
        a = ear.get_action(action_name)
        if a["needs_write"] and not sess.allow_write:
            raise ToolError("写操作未启用：服务端要用 --allow-write 启动才能写库（当前只读）")
        params = {k: v for k, v in args.items() if k != "dry_run"}
        dry = _arg_bool(args, "dry_run", True) if a["needs_write"] else False
        # 写 action 直接用 sess.path：不必为了改一个文件夹先把整库索引读一遍。
        res = eae.run_action(action_name, sess.path, params=params, dry_run=dry)
        if a["needs_write"]:
            if not dry:
                sess.forget()          # 写完丢掉内存快照，后面的读不会回陈旧数据
            if isinstance(res, dict):
                return {"dry_run": dry, **res}
        return res
    run.__name__ = "t_" + _derived_name(action_name)
    return run


def _t_actions(sess: Session, args: dict) -> dict:
    """注册表全表（只读元数据）：客户端据此自查每个 action 的参数与默认值。"""
    notes = [_READ_ACTIONS_NOTE]
    if not sess.allow_write:
        notes.append("写操作未启用：启动 eagle_mcp.py 时加 --allow-write 才会出现写工具")
    return {"actions": ear.list_actions(), "count": len(ear.list_actions()),
            "writeEnabled": bool(sess.allow_write), "notes": notes}


def build_tools(allow_write: bool) -> list:
    """手写只读工具 + 注册表派生工具；写工具只在 --allow-write 时出现。"""
    out = list(TOOLS)
    out.append({
        "name": "actions",
        "description": "领域 action 注册表（与 CLI / HTTP 同一份定义）：每条 action 的 "
                       "name / doc / params（类型、必填、默认值）/ needs_write / returns。"
                       "写 action 需要 --allow-write 才可用。",
        "inputSchema": _schema({}), "run": _t_actions,
    })
    if allow_write:
        for a in ear.list_actions():
            if not a["needs_write"]:
                continue
            out.append({"name": _derived_name(a["name"]), "description": _action_desc(a),
                        "inputSchema": _action_schema(a), "run": _t_action(a["name"])})
    return out


_TOOLS_CACHE: dict = {}
_TOOLS_MAP_CACHE: dict = {}


def tools_for(allow_write: bool) -> list:
    """按模式缓存的工具表（导入注册表有成本，只做一次）。"""
    key = bool(allow_write)
    if key not in _TOOLS_CACHE:
        tools = build_tools(key)
        _TOOLS_CACHE[key] = tools
        _TOOLS_MAP_CACHE[key] = {t["name"]: t for t in tools}
    return _TOOLS_CACHE[key]


def _ok(mid, result) -> dict:
    return {"jsonrpc": "2.0", "id": mid, "result": result}


def _rpc_err(mid, code: int, message: str) -> dict:
    return {"jsonrpc": "2.0", "id": mid, "error": {"code": code, "message": message}}


def _text(payload) -> str:
    s = json.dumps(payload, ensure_ascii=False, indent=1)
    if len(s) > MAX_TEXT:
        s = s[:MAX_TEXT] + "\n…（结果被截断；用 limit/offset 缩小范围）"
    return s


def call_tool(sess: Session, name, args) -> dict:
    """执行工具：任何失败都变成 isError 结果，绝不抛出去打死服务。"""
    key = bool(sess.allow_write)
    if key not in _TOOLS_MAP_CACHE:
        tools_for(key)
    t = _TOOLS_MAP_CACHE[key].get(name) if isinstance(name, str) else None
    if t is None:
        return {"content": [{"type": "text", "text": "没有这个工具：%r" % (name,)}],
                "isError": True}
    if not isinstance(args, dict):
        return {"content": [{"type": "text", "text": "arguments 得是对象"}], "isError": True}
    try:
        payload = t["run"](sess, args)
    except ToolError as e:
        return {"content": [{"type": "text", "text": str(e)}], "isError": True}
    except Exception as e:  # 库被外部改坏 / 文件消失也不该让服务退出
        print("[mcp] %s 失败：%s: %s" % (name, type(e).__name__, e),
              file=sys.stderr, flush=True)
        return {"content": [{"type": "text", "text": "%s: %s" % (type(e).__name__, e)}],
                "isError": True}
    return {"content": [{"type": "text", "text": _text(payload)}], "isError": False}


def handle(sess: Session, msg):
    """一条消息 → 一条响应；通知返回 None（不响应）。"""
    if not isinstance(msg, dict):
        return _rpc_err(None, -32600, "不是 JSON-RPC 对象")
    mid = msg.get("id")
    method = msg.get("method")
    params = msg.get("params")
    if not isinstance(params, dict):
        params = {}
    if method == "initialize":
        want = params.get("protocolVersion")
        mode = "可写" if sess.allow_write else "只读"
        return _ok(mid, {
            "protocolVersion": want if isinstance(want, str) and want else PROTOCOL_VERSION,
            "capabilities": {"tools": {"listChanged": False}},
            "serverInfo": {"name": "trove", "title": "Trove（Eagle 库·%s）" % mode,
                           "version": EV.VERSION},
            "instructions": INSTRUCTIONS + (WRITE_INSTRUCTIONS if sess.allow_write else ""),
        })
    if method in ("notifications/initialized", "notifications/cancelled",
                  "notifications/roots/list_changed"):
        return None
    if method == "ping":
        return _ok(mid, {})
    if method == "tools/list":
        return _ok(mid, {"tools": [{"name": t["name"], "description": t["description"],
                                    "inputSchema": t["inputSchema"]}
                                   for t in tools_for(sess.allow_write)]})
    if method == "tools/call":
        return _ok(mid, call_tool(sess, params.get("name"), params.get("arguments") or {}))
    if method == "resources/list":
        return _ok(mid, {"resources": []})
    if method == "prompts/list":
        return _ok(mid, {"prompts": []})
    return _rpc_err(mid, -32601, "不认识的方法：%r" % (method,))


def serve(sess: Session, stream_in=None, stream_out=None) -> int:
    """换行分隔 JSON-RPC 循环；EOF 即是正常退出。"""
    inp = sys.stdin if stream_in is None else stream_in
    out = sys.stdout if stream_out is None else stream_out

    def send(obj) -> None:
        out.write(json.dumps(obj, ensure_ascii=False, separators=(",", ":")) + "\n")
        out.flush()

    for raw in inp:
        line = raw.strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError as e:
            send(_rpc_err(None, -32700, "JSON 解析失败：%s" % e))
            continue
        has_id = isinstance(msg, dict) and "id" in msg
        resp = handle(sess, msg)
        if resp is not None and has_id:
            send(resp)
    return 0


def main(argv=None) -> int:
    argv = list(sys.argv if argv is None else argv)
    ap = argparse.ArgumentParser(prog="eagle_mcp",
                                 description="Trove 的 MCP stdio 服务（只读）")
    ap.add_argument("lib", nargs="?", default=None, help="Eagle 库路径")
    ap.add_argument("--lib", dest="lib_opt", default=None,
                    help="同上（MCP 客户端配置里用这个）")
    ap.add_argument("--cache-dir", default=None,
                    help="可选的库外缓存目录（索引 + 感知哈希）；不给就完全不落盘")
    ap.add_argument("--allow-write", action="store_true",
                    help="打开写工具（默认关）：folder_* / tag_* / import_* / rename_* / "
                         "trash_empty / undo 等；写 action 默认 dry_run=true 只预览，"
                         "显式传 dry_run=false 才落盘")
    ap.add_argument("--version", action="store_true", help="打印版本后退出")
    args = ap.parse_args(argv[1:])
    if args.version:
        print(EV.VERSION)
        return 0
    lib = args.lib_opt or args.lib
    if not lib:
        print("要库路径：eagle_mcp.py --lib <库目录>", file=sys.stderr)
        return 2
    p = Path(lib).expanduser()
    if not p.is_dir() or not (p / "metadata.json").is_file():
        print("[mcp] 不是 Eagle 库（找不到 metadata.json）：%s" % p, file=sys.stderr)
        return 2
    sess = Session(p.resolve(), Path(args.cache_dir) if args.cache_dir else None,
                   allow_write=args.allow_write)
    print("[mcp] 库 %s（%s）" % (p.resolve(), "写操作已启用" if args.allow_write else "只读"),
          file=sys.stderr, flush=True)
    if args.allow_write:
        print("[mcp] 写 action 默认 dry_run=true 只给预览；要真写请显式传 dry_run=false；"
              "日志默认落 <库父目录>/m2-journal", file=sys.stderr, flush=True)
    return serve(sess)


if __name__ == "__main__":
    sys.exit(main())
