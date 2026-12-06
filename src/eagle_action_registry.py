#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_action_registry —— 领域 action 注册表（数据表 + 机器可读清单）

需求二「整体是原生能被 AI 轻松操纵的软件」：领域能力原来散落在 eagle_organize
的 13 个 op、eagle_files 的导入、eagle_write 的 undo、eagle_conditions 的筛选里，
AI 想操纵只能读源码猜。本模块把这些能力收成**一张数据表**：

    ACTIONS            每个 action 一条：name / doc / params / needs_write / dry_run / run
    list_actions()     机器可读清单（不含可调用对象，可直接 json.dumps）
    get_action(name)   取单条（含 run / preview），未知名字抛 KeyError

两条硬约束：

1. **run 只调用现有领域模块的公开 API**（eagle_folder / eagle_smartfolder /
   eagle_tag / eagle_item_write / eagle_files / eagle_write / eagle_core），
   本模块不复制任何写实现，只做「action 名 → 公开函数」的映射（_adapter）。
2. **import 期零副作用**：模块顶层只有常量与函数定义，不读库、不写文件、不起服务。

dry_run 的预览实现在 eagle_action_preview；统一调用入口在 eagle_action_engine。
"""

from __future__ import annotations

import copy

from eagle_action_preview import (
    _pv_condition_filter, _pv_folder_create, _pv_folder_delete, _pv_folder_move,
    _pv_folder_rename, _pv_folder_set_order_by, _pv_folder_sort, _pv_import_files,
    _pv_import_tree, _pv_readonly, _pv_rename_batch, _pv_rename_item,
    _pv_smartfolder_create, _pv_smartfolder_delete, _pv_smartfolder_update,
    _pv_tag_delete, _pv_tag_merge, _pv_tag_rename, _pv_tag_set, _pv_trash_empty, _pv_undo)
from eagle_conditions import unsupported_properties, validate_conditions
from eagle_core import Library
from eagle_export import export_transform, preview_export
from eagle_files import (find_duplicates, import_files, import_tree, list_trash,
                         rename_batch, rename_item, trash_empty)
from eagle_files_dup import merge_duplicates, merge_plan
from eagle_folder import (FOLDER_ORDER_BY, folder_create, folder_delete, folder_move,
                          folder_rename, folder_set_order_by, folder_sort)
from eagle_item_write import tag_set
from eagle_smartfolder import (smartfolder_create, smartfolder_delete,
                               smartfolder_update)
from eagle_tag import library_tags, tag_delete, tag_merge, tag_rename
from eagle_write import undo


# --------------------------------------------------------------------------
# 参数描述符
# --------------------------------------------------------------------------

def _p(type_: str, doc: str, required: bool = False, default=None) -> dict:
    """一个参数的机器可读描述：type / required / default / doc。"""
    return {"type": type_, "required": required, "default": default, "doc": doc}


_JOURNAL = _p("path|None", "撤销日志目录；省略时用 <库父目录>/m2-journal", default=None)
_FORCE = _p("bool", "True 时跳过「Eagle 正开着这个库」写前守卫（危险，默认 False）", default=False)
_BACKUP = _p("bool", "写库前留一份库根 metadata.json 快照，撤销时用", default=True)
_CAND = _p("list[str]|None", "候选条目 id（用 tag_usage 预先圈好，省一次全库扫描）", default=None)

# 多数写 action 共用的三个参数（rename.batch / trash.empty 只收 journal_dir + force）
_W = {"journal_dir": _JOURNAL, "force": _FORCE, "emulate_backup": _BACKUP}


# --------------------------------------------------------------------------
# run：只调用领域模块的公开 API
# --------------------------------------------------------------------------

def _adapter(fn):
    """把注册表 params 直接转成领域公开函数的调用（不复制实现）。"""
    def run(lib, **kw):
        return fn(lib, **kw)
    run.__name__ = f"run::{getattr(fn, '__name__', 'fn')}"
    run.__doc__ = getattr(fn, "__doc__", None)
    return run


def _list_run(fn, key):
    """只读查询类：把 list 结果包成 {"<key>": [...], "count": n}。"""
    def run(lib, **kw):
        rows = fn(lib, **kw)
        return {key: rows, "count": len(rows)}
    run.__name__ = f"run::{getattr(fn, '__name__', 'fn')}"
    return run


def _run_folder_list(lib, **kw):
    rows = Library(lib).flat_folders()
    return {"folders": rows, "count": len(rows)}


def _run_tag_list(lib, **kw):
    rows = library_tags(lib)
    return {"tags": rows, "count": len(rows)}


def _run_condition_filter(lib, **kw):
    conds = kw.get("conditions")
    ok, err = validate_conditions(conds)
    if not ok:
        raise ValueError(f"conditions 非法：{err}")
    L = Library(lib)
    limit = int(kw.get("limit") or len(L.order) or 1)
    if limit < 0:                    # 负 limit 在切片里是「去掉末尾 N 条」，必须归零
        limit = 0
    offset = int(kw.get("offset") or 0)
    if offset < 0:
        offset = 0
    rows, total = L.query(folder=kw.get("folder"), tag=kw.get("tag"), ext=kw.get("ext"),
                          q=kw.get("q"), sort=kw.get("sort") or "btime_desc",
                          offset=offset, limit=limit,
                          include_deleted=bool(kw.get("include_deleted")),
                          conditions=conds)
    return {"total": total, "count": len(rows), "ids": [m["_id"] for m in rows],
            "items": [L.brief(m) for m in rows],
            "notes": [f"{p} 在库里没有对应数据，恒不匹配"
                      for p in unsupported_properties(conds)]}


def _pv_dup_merge(lib, keep, ids, **kw):
    """dup.merge 的 dry_run 预览（只读）：把合并计划翻成中文行。

    放在注册表而不是 eagle_action_preview：本波写作用域不含后者（docs/plan.md §2 W4），
    逻辑与 _pv_* 同构，后续流可原样搬进 eagle_action_preview。
    """
    plan = merge_plan(lib, keep, ids)
    lines = [f"保留 {plan['keep']}「{plan['keepName']}」，合并 {len(plan['ids'])} 条重复条目"]
    for row in plan["extras"]:
        bits = []
        if row["addTags"]:
            bits.append("并进标签：" + "、".join(row["addTags"]))
        if row["addFolders"]:
            bits.append(f"并进 {len(row['addFolders'])} 个文件夹")
        if row["star"]:
            bits.append(f"星级 {row['star']}")
        bits.append("已在回收站" if row["alreadyDeleted"] else "移入回收站")
        lines.append(f"{row['id']}「{row['name']}」：" + "；".join(bits))
    if not plan["specs"]:
        lines.append("没有需要写盘的改动（标签 / 文件夹 / 回收站状态已一致）")
    return lines


# --------------------------------------------------------------------------
# 注册表
# --------------------------------------------------------------------------

def _action(name: str, doc: str, params: dict, run, preview,
            needs_write: bool = True, category: str = "", returns: str = "") -> dict:
    """一条 action。run 只允许是领域公开 API 的适配器。"""
    return {"name": name, "doc": doc, "params": params, "needs_write": bool(needs_write),
            "dry_run": True, "run": run, "preview": preview,
            "category": category, "returns": returns}


_R = "{updated, journal, touched, notes, ids, result}（eagle_meta_tx.RESULT_KEYS）"

ACTIONS = [
    # ---------------------------------------------------------- 文件夹（6 个写 op；folder.list 在只读查询段）
    _action(
        "folder.create",
        "在库根或某个文件夹下新建文件夹（Eagle 字段顺序：id,name,description,children,"
        "modificationTime,tags,password,passwordTips）。",
        {"name": _p("str", "新文件夹名，不能为空", required=True),
         "parent_id": _p("str|None", "父文件夹 id；None/省略 = 建在库根", default=None),
         **_W},
        _adapter(folder_create), _pv_folder_create, category="folder",
        returns=_R + "，result={id, name, parent}"),
    _action(
        "folder.rename",
        "给文件夹改名，并刷新它的 modificationTime。",
        {"fid": _p("str", "文件夹 id", required=True),
         "name": _p("str", "新名字，不能为空", required=True),
         **_W},
        _adapter(folder_rename), _pv_folder_rename, category="folder",
        returns=_R + "，result={id, old, name}"),
    _action(
        "folder.delete",
        "删除文件夹：recursive=True 连子孙一起删（被牵连条目的 folders 摘掉这些 id）；"
        "recursive=False 时子文件夹上移到被删节点的原位置。",
        {"fid": _p("str", "文件夹 id", required=True),
         "recursive": _p("bool", "True = 连子孙文件夹一起删", default=False),
         "strip_ids": _p("list[str]|None", "候选条目 id（用 Library.children 预先圈好，省一次全库扫描）",
                         default=None),
         **_W},
        _adapter(folder_delete), _pv_folder_delete, category="folder",
        returns=_R + "，result={id, name, items_unfiled}"),
    _action(
        "folder.move",
        "把文件夹移到另一个文件夹下或库根，可指定插入位置；拒绝移入自己或自己的子孙。",
        {"fid": _p("str", "要移动的文件夹 id", required=True),
         "parent_id": _p("str|None", "目标父文件夹 id；None = 库根", default=None),
         "index": _p("int|None", "插入位置；None/负数 = 追加到末尾", default=None),
         **_W},
        _adapter(folder_move), _pv_folder_move, category="folder",
        returns=_R + "，result={id, parent, index}"),
    _action(
        "folder.sort",
        "按给定 id 顺序重排某一层文件夹（手动排序 MANUAL）。",
        {"parent_id": _p("str|None", "要重排的那一层；None = 库根", default=None),
         "order": _p("list[str]", "目标顺序（不在列表里的排到最后）", required=True),
         **_W},
        _adapter(folder_sort), _pv_folder_sort, category="folder",
        returns=_R + "，result={before, after}"),
    _action(
        "folder.set_order_by",
        f"设置文件夹的自动排序方式，取值只能是 {list(FOLDER_ORDER_BY)}。",
        {"fid": _p("str", "文件夹 id", required=True),
         "order_by": _p("str", f"{list(FOLDER_ORDER_BY)} 之一", default="BTIME"),
         "sort_increase": _p("bool", "True = 升序", default=True),
         **_W},
        _adapter(folder_set_order_by), _pv_folder_set_order_by, category="folder",
        returns=_R + "，result={id, orderBy, sortIncrease}"),
    # ------------------------------------------------------ 智能文件夹（3 个 op）
    _action(
        "smartfolder.create",
        "新建智能文件夹（写库根 metadata.json 的 smartFolders）；conditions 先过 "
        "eagle_conditions 的 DSL 校验，非法条件在写入前就被拒。",
        {"name": _p("str", "智能文件夹名，不能为空", required=True),
         "conditions": _p("list", "条件树（eagle_conditions 统一模型），不能为空", required=True),
         "icon": _p("str", "图标名", default=""),
         "icon_color": _p("str", "图标颜色", default=""),
         **_W},
        _adapter(smartfolder_create), _pv_smartfolder_create, category="smartfolder",
        returns=_R + "，result={id, name, count}"),
    _action(
        "smartfolder.update",
        "改智能文件夹的 name / icon / iconColor / description / conditions（只写 patch 里出现的字段）。",
        {"sfid": _p("str", "智能文件夹 id", required=True),
         "patch": _p("dict", "要改的字段，支持 name/icon/iconColor/description/conditions",
                     required=True),
         **_W},
        _adapter(smartfolder_update), _pv_smartfolder_update, category="smartfolder",
        returns=_R + "，result={id, name}"),
    _action(
        "smartfolder.delete",
        "删除智能文件夹（只删这个保存的筛选器，条目本身不动）。",
        {"sfid": _p("str", "智能文件夹 id", required=True), **_W},
        _adapter(smartfolder_delete), _pv_smartfolder_delete, category="smartfolder",
        returns=_R + "，result={id, name}"),
    # ------------------------------------------------------------- 标签（4 个 op）
    _action(
        "tag.set",
        "整体覆盖某个条目的标签（UI 的标签编辑器）。",
        {"iid": _p("str", "条目 id", required=True),
         "tags": _p("list[str]", "新标签列表（去空、去重、保序）", required=True),
         **_W},
        _adapter(tag_set), _pv_tag_set, category="tag",
        returns=_R + "，result={id, tags}"),
    _action(
        "tag.rename",
        "全库重命名一个标签，并同步 tags.json 的 historyTags。",
        {"old": _p("str", "旧标签名", required=True),
         "new": _p("str", "新标签名", required=True),
         "candidates": _CAND, **_W},
        _adapter(tag_rename), _pv_tag_rename, category="tag",
        returns=_R + "，result={items, old, new}"),
    _action(
        "tag.merge",
        "把 src 标签并入 dst 标签（src 消失，dst 计数增加）。",
        {"src": _p("str", "源标签名", required=True),
         "dst": _p("str", "目标标签名", required=True),
         "candidates": _CAND, **_W},
        _adapter(tag_merge), _pv_tag_merge, category="tag",
        returns=_R + "，result={items, src, dst}"),
    _action(
        "tag.delete",
        "全库删除一个标签，并把它从 historyTags 里剔除。",
        {"name": _p("str", "标签名", required=True), "candidates": _CAND, **_W},
        _adapter(tag_delete), _pv_tag_delete, category="tag",
        returns=_R + "，result={items, name}"),
    # --------------------------------------------------------------- 导入 / 改名
    _action(
        "import.files",
        "把一个或多个外部文件导入库（复制；move=True 则搬移，且失败时不动源文件）。"
        "导入条目写 Eagle 形状 metadata.json 并登记 mtime.json，缩略图按需生成、不落库。",
        {"paths": _p("list[str]", "外部文件路径列表", required=True),
         "folder_id": _p("str|None", "导入到哪个文件夹；None = 不归档", default=None),
         "tags": _p("list[str]|None", "给导入条目打的标签", default=None),
         "move": _p("bool", "True = 把源文件搬进库（原位置移走）", default=False),
         **_W},
        _adapter(import_files), _pv_import_files, category="import",
        returns="{imported, ids, skipped, journal, folder, notes}"),
    _action(
        "import.tree",
        "把一个目录树导入库并保留目录结构：目录 → 文件夹（同名复用），每个目录的文件合并成一次导入。",
        {"root": _p("str", "源目录", required=True),
         "folder_id": _p("str|None", "容器文件夹的父；None = 库根", default=None),
         "tags": _p("list[str]|None", "给导入条目打的标签", default=None),
         "move": _p("bool", "True = 把源文件搬进库", default=False),
         **_W},
        _adapter(import_tree), _pv_import_tree, category="import",
        returns="{imported, ids, skipped, folders, dirs, tree, folder, notes}"),
    _action(
        "rename.item",
        "给条目改名：images/<id>.info/ 里的原文件 + 缩略图 + metadata.json 的 name 三处同步。",
        {"iid": _p("str", "条目 id", required=True),
         "new_name": _p("str", "新名字（会过 clean_name 清理）", required=True),
         **_W},
        _adapter(rename_item), _pv_rename_item, category="files",
        returns="{id, old, new, journal, touched}"),
    _action(
        "rename.batch",
        "批量改条目名，整批共用一份撤销日志（一次 Ctrl+Z 全回滚）；单条失败不影响其余。",
        {"pairs": _p("list[list]", "[(iid, new_name), ...]", required=True),
         "journal_dir": _JOURNAL, "force": _FORCE},
        _adapter(rename_batch), _pv_rename_batch, category="files",
        returns="{renamed, failed, touched, items, journal}"),
    # ------------------------------------------------------------------ 回收站
    _action(
        "trash.empty",
        "清空回收站：把 images/<id>.info 整个搬到库外隔离区（永远不 rm 用户数据），"
        "并写一份 manifest.json 说明这批是谁。",
        {"ids": _p("list[str]|None", "只清这几个条目；None = 清空整个回收站", default=None),
         "journal_dir": _JOURNAL, "force": _FORCE},
        _adapter(trash_empty), _pv_trash_empty, category="trash",
        returns="{removed, ids, quarantine, journal, manifest, notes}"),
    _action(
        "trash.list",
        "列出回收站里的条目（只看元数据，不动文件）。",
        {}, _list_run(list_trash, "items"), _pv_readonly, needs_write=False, category="trash",
        returns="{items, count}"),
    # ------------------------------------------------------------ 撤销 / 只读查询
    _action(
        "undo",
        "撤销最近一份尚未消费的日志：先把搬出去的搬回来、把改名的改回来，再按字节还原文件，"
        "最后删掉本次新建的文件/目录；撤销后日志被标记 consumed。",
        {"journal_path": _p("path|None", "指定某一份日志；None = 该库最新未消费的一份", default=None),
         "journal_dir": _p("path|None", "日志目录；省略时用 <库父目录>/m2-journal，与真跑一致", default=None)},
        _adapter(undo), _pv_undo, category="undo",
        returns="{journal, restored, removed, moved_back, unadopted, unrenamed, rmdirs, op, time}"),
    _action(
        "condition.filter",
        "按 eagle_conditions 的条件树筛选条目（只读，不写盘）；和智能文件夹、"
        "前端筛选器共用同一套求值器。",
        {"conditions": _p("list", "条件树（不能为空）", required=True),
         "folder": _p("str|None", "限定文件夹（含子文件夹）", default=None),
         "tag": _p("str|None", "限定标签", default=None),
         "ext": _p("str|None", "限定扩展名", default=None),
         "q": _p("str|None", "自由词（name/annotation/url/tags 模糊匹配）", default=None),
         "sort": _p("str", "字段_方向，如 btime_desc / name_asc", default="btime_desc"),
         "offset": _p("int", "跳过前 N 条", default=0),
         "limit": _p("int", "最多返回几条；0 = 全部", default=0),
         "include_deleted": _p("bool", "True = 连回收站条目一起筛", default=False)},
        _run_condition_filter, _pv_condition_filter, needs_write=False, category="query",
        returns="{total, count, ids, items, notes}"),
    _action(
        "folder.list",
        "列出全部文件夹（含子文件夹的 id / 名字 / 层级 / 条目数）。",
        {}, _run_folder_list, _pv_readonly, needs_write=False, category="query",
        returns="{folders, count}"),
    _action(
        "tag.list",
        "列出库里的全部标签与计数（含 count=0 的历史标签）。",
        {}, _run_tag_list, _pv_readonly, needs_write=False, category="query",
        returns="{tags, count}"),
    _action(
        "dup.find",
        "按 size 分组 → 组内算 sha1，找出内容真正重复的组（只读）。",
        {"min_size": _p("int", "只查不小于这个字节数的文件", default=1024),
         "max_items": _p("int|None", "跳过超过这么多条的 size 组（防止整库哈希）", default=None)},
        _adapter(find_duplicates), _pv_readonly, needs_write=False, category="query",
        returns="{groups, dup_items, wasted, scanned, hashed, min_size}"),
    _action(
        "dup.merge",
        "把重复条目合并进保留项：标签 / 文件夹 / 星级 / 备注 / URL 取并集，其余移入回收站；"
        "一次写一条 dup-merge 日志（含每条 metadata 字节备份），可 undo 撤销。",
        {"keep": _p("str", "保留哪一条（条目 id）", required=True),
         "ids": _p("list[str]", "要合并进 keep 并移入回收站的重复条目 id", required=True),
         **_W},
        _adapter(merge_duplicates), _pv_dup_merge, needs_write=True, category="files",
        returns=_R),
    _action(
        "export.transform",
        "把选中条目的原文件按格式 / 尺寸上限 / 质量导出到**库外**目录：只读原文件，不改库内"
        "任何字节，也不覆盖已有文件（重名自动加 -1 / -2 后缀）。默认 dry_run 只回计划"
        "（条数 / 目标文件名 / 预计体积）；真跑要显式 force=True。格式转换 / 缩放用可选的"
        "Pillow，缺依赖时只有「原格式字节复制」可用，需要转换则显式报错。",
        {"out_dir": _p("path", "库外目标目录（必须已存在的绝对路径，且不在库内）", required=True),
         "ids": _p("list[str]", "要导出的条目 id", required=True),
         "format": _p("str", "original / jpeg / png / webp", default="original"),
         "max_size": _p("int|None", "最长边像素上限；None = 不缩放", default=None),
         "quality": _p("int|None", "JPEG / WebP 质量 1..100；None = 88 / 86", default=None),
         "force": _p("bool", "True = 用户已确认真写库外产物（导出不改库，这里的 force 只表示显式确认）",
                     default=False),
         "journal_dir": _JOURNAL, "emulate_backup": _BACKUP},
        _adapter(export_transform), preview_export, needs_write=True, category="files",
        returns="{exported, failed, skipped, bytes, out_dir, files, errors, notes}"),
]

_BY_NAME = {a["name"]: a for a in ACTIONS}

_CALLABLE_KEYS = ("run", "preview")


# --------------------------------------------------------------------------
# 公开 API
# --------------------------------------------------------------------------

def list_actions() -> list:
    """机器可读的 action 清单：只有数据，没有可调用对象（可直接 json.dumps）。"""
    out = []
    for a in ACTIONS:
        row = {k: copy.deepcopy(v) for k, v in a.items() if k not in _CALLABLE_KEYS}
        out.append(row)
    return out


def get_action(name: str) -> dict:
    """取一条 action（含 run / preview）。未知名字抛 KeyError。"""
    key = str(name)
    if key not in _BY_NAME:
        raise KeyError(f"未知 action：{name}（可用：{', '.join(sorted(_BY_NAME))}）")
    return dict(_BY_NAME[key])
