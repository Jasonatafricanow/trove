#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""声明式路由表 + 路由元数据自省（HTTP 路由唯一真源）。

ROUTES 是本服务唯一的路由真源：method / path（支持 <name> 与 <name:path> 占位）/
handler / needs_write / allow_dry_run / lock_free / doc / params。
具体 handler 实现分别收敛在 api_handlers_read.py 与 api_handlers_write.py 中。
"""

from __future__ import annotations

from dataclasses import dataclass, field
import re
from pathlib import Path
import sys
from typing import Callable

HERE = Path(__file__).resolve().parent
if str(HERE.parent) not in sys.path:
    sys.path.insert(0, str(HERE.parent))
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import api_handlers_read as _read  # noqa: E402
import api_handlers_write as _write  # noqa: E402


@dataclass
class Route:
    """一条路由的元数据 + 实现。"""
    method: str
    path: str
    handler: Callable
    needs_write: bool = False
    allow_dry_run: bool = False
    lock_free: bool = False
    doc: str = ""
    params: tuple = ()
    aliases: tuple = ()
    regex: re.Pattern | None = field(default=None, repr=False)


# <param> 匹配单个路径段 [^/]+；<param:path> 匹配含 / 的多段路径 .+
_TOK = re.compile(r"<([A-Za-z_][A-Za-z0-9_]*)(?::([A-Za-z_][A-Za-z0-9_]*))?>")


def _compile_path(path: str) -> re.Pattern:
    """将路由模板编译为严格正则：<id> 限定单段 [^/]+，<rel:path>/<id:path> 允许跨段 .+。"""
    out, pos = [], 0
    for m in _TOK.finditer(path):
        out.append(re.escape(path[pos:m.start()]))
        kind = m.group(2) or ""
        pat = ".+" if kind == "path" else "[^/]+"
        out.append(f"(?P<{m.group(1)}>{pat})")
        pos = m.end()
    out.append(re.escape(path[pos:]))
    return re.compile("^" + "".join(out) + "$")


_EXACT: dict[tuple[str, str], Route] = {}
_DYNAMIC: dict[str, tuple[Route, ...]] = {}


def _index() -> None:
    _EXACT.clear()
    _DYNAMIC.clear()
    dyn: dict[str, list[Route]] = {}
    for r in ROUTES:
        if _TOK.search(r.path):
            if r.regex is None:
                r.regex = _compile_path(r.path)
            dyn.setdefault(r.method, []).append(r)
        else:
            _EXACT[(r.method, r.path)] = r
        for a in r.aliases:
            _EXACT[(r.method, a)] = r
    for method, items in dyn.items():
        _DYNAMIC[method] = tuple(items)


def match(method: str, path: str) -> tuple:
    """返回 (route, params)；未命中返回 (None, {})。"""
    r = _EXACT.get((method, path))
    if r is not None:
        return r, {}
    for r in _DYNAMIC.get(method, ()):
        m = r.regex.match(path)
        if m:
            return r, m.groupdict()
    return None, {}


def routes_meta() -> list:
    """路由表的机器可读视图（/api/capabilities 的数据源）。"""
    return [
        {"method": r.method, "path": r.path, "doc": r.doc,
         "params": [{"name": n, "in": w, "doc": d} for n, w, d in r.params],
         "needs_write": bool(r.needs_write)}
        for r in ROUTES
    ]


# ---------- 路由表（87 条 Route；GET 34 / POST 53）----------
ROUTES = (
    # ===== GET（页面 / 静态资源 / 库 / 条目 / 媒体 / 诊断）=====
    Route("GET", "/", _read.get_index, lock_free=True,
          doc="单页 UI（index.html；/index.html 与 /ui.html 是同一 handler 的别名）",
          aliases=("/index.html", "/ui.html")),
    Route("GET", "/assets/<rel:path>", _read.get_asset, lock_free=True,
          doc="静态资源（.css/.js/.svg/.ico/.png，限 m1-viewer/assets/ 内；越界 400、不存在 404）",
          params=(("rel", "path", "相对 assets/ 的资源路径"),)),
    Route("GET", "/api/library", _read.get_library,
          doc="库信息：名称 / 路径 / 文件夹树 / 标签 / 类型 / 统计 / 写入状态（支持 ETag/304）"),
    Route("GET", "/api/groups", _read.get_groups, lock_free=True,
          doc="分组方式清单（key / 中文 label / 是否一条多组）"),
    Route("GET", "/api/items", _read.get_items, lock_free=True,
          doc="条目列表：筛选 / 排序 / 分组 / 分页；sf 与 conditions 按 AND 合并（快照后释放读锁）",
          params=(("folder", "query", "文件夹 id"), ("tag", "query", "标签名"),
                  ("ext", "query", "扩展名"), ("q", "query", "关键词"),
                  ("sort", "query", "排序方式，默认 btime_desc"),
                  ("offset", "query", "分页起点，默认 0"),
                  ("limit", "query", "每页条数，默认 120，上限 20000（同 api_handlers_read.LIMIT_MAX）"),
                  ("includeDeleted", "query", "1 = 含回收站"),
                  ("deletedOnly", "query", "1 = 只看回收站"),
                  ("untagged", "query", "1 = 只看无标签"),
                  ("unfiled", "query", "1 = 只看未归档"),
                  ("missing", "query", "1 = 只看原文件缺失"),
                  ("ids", "query", "逗号分隔的条目 id 白名单"),
                  ("sf", "query", "智能文件夹 id（取其 conditions）"),
                  ("conditions", "query", "条件树 JSON（或条件数组）"),
                  ("group", "query", "分组方式 key，给了就返回 groups 元数据"))),
    Route("GET", "/api/export.csv", _read.get_export_csv, lock_free=True,
          doc="按同一套筛选条件导出全部命中项为 CSV（BOM + CRLF，快照后释放读锁）",
          params=(("folder", "query", "文件夹 id"), ("tag", "query", "标签名"),
                  ("ext", "query", "扩展名"), ("q", "query", "关键词"),
                  ("sort", "query", "排序方式，默认 btime_desc"),
                  ("includeDeleted", "query", "1 = 含回收站"),
                  ("deletedOnly", "query", "1 = 只看回收站"),
                  ("untagged", "query", "1 = 只看无标签"),
                  ("unfiled", "query", "1 = 只看未归档"),
                  ("missing", "query", "1 = 只看原文件缺失"),
                  ("ids", "query", "逗号分隔的条目 id 白名单"),
                  ("sf", "query", "智能文件夹 id"),
                  ("conditions", "query", "条件树 JSON"))),
    Route("GET", "/api/item/<id:path>", _read.get_item,
          doc="单条目完整元数据（去掉 _ 前缀私有键，补 _hasThumb/_hasOriginal/_dir）",
          params=(("id", "path", "条目 id（前缀匹配，可含 /）"),)),
    Route("GET", "/api/stats", _read.get_stats,
          doc="诊断统计：条目数 / 缩略图缺失 / hashkey 泄漏 / 缩略图缓存命中"),
    Route("GET", "/thumb/<id>", _read.get_media, lock_free=True,
          doc="缩略图（按真实内容格式发；w 只接受白名单宽度，就近取整）",
          params=(("id", "path", "条目 id"), ("w", "query", "目标宽度，默认 320"))),
    Route("GET", "/file/<id>", _read.get_media, lock_free=True,
          doc="原文件（支持 Range / sendfile，供视频/大图）",
          params=(("id", "path", "条目 id"),)),
    Route("GET", "/api/folders", _read.get_folders, doc="文件夹扁平清单 + 树"),
    Route("GET", "/api/smartfolders", _read.get_smartfolders,
          doc="智能文件夹清单（含 icon / conditions）"),
    Route("GET", "/api/conditions/fields", _read.get_condition_fields, lock_free=True,
          doc="条件构建器元数据：属性 / 方法 / 值域 / 别名 / 上限"),
    Route("GET", "/api/duplicates", _read.get_duplicates, lock_free=True,
          doc="重复文件报告：快照库映射后在锁外算哈希；mode=exact / similar",
          params=(("minSize", "query", "最小字节数，默认 1024"),
                  ("mode", "query", "exact（默认）或 similar"),
                  ("threshold", "query", "similar 模式的汉明距离阈值，0…7，默认 3"))),
    Route("GET", "/api/trash", _read.get_trash, doc="回收站条目清单"),
    Route("GET", "/api/savedfilters", _read.get_savedfilters,
          doc="已存筛选清单（库根 saved-filters.json；rule = q/f/conditions）"),
    Route("GET", "/api/tags", _read.get_tags, doc="标签清单（库级 tags.json）"),
    Route("GET", "/api/missing", _read.get_missing,
          doc="缺失的文件报告（原文件不在磁盘上，含 expectPath）"),
    Route("GET", "/api/libraries", _read.get_libraries,
          doc="当前库 + 同级目录提示 + 最近打开列表"),
    Route("GET", "/api/fs", _read.get_fs,
          doc="打开库对话框的目录浏览（只列子目录；越界 403）",
          params=(("path", "query", "绝对目录路径，默认当前库父目录"),)),
    Route("GET", "/api/cache", _read.get_cache, lock_free=True,
          doc="缓存统计：缩略图 + 人脸索引（库外，随时可清）"),
    Route("GET", "/atlas", _read.get_atlas_webp, lock_free=True,
          doc="图片墙图集：命中缓存发 WebP；未生成回 503（前端回退单张路径）",
          params=(("w", "query", "档位 96/160/320，默认 96"),
                  ("ids", "query", "逗号分隔的条目 id，最多 200"))),
    Route("GET", "/atlas.json", _read.get_atlas_json, lock_free=True,
          doc="图集几何清单（每格 id/x/y/w/h），与 /atlas 同键同缓存",
          params=(("w", "query", "档位 96/160/320，默认 96"),
                  ("ids", "query", "逗号分隔的条目 id，最多 200"))),

    # ===== POST（核心写操作 / 整理 / 导入 / 回收站）=====
    Route("POST", "/api/item/update", _write.post_item_update, needs_write=True,
          doc="批量改条目字段（标签 / 评分 / 注释 / URL / 文件夹 / 回收站），走 eagle_write",
          params=(("ids", "body", "条目 id 数组，最多 1000"),
                  ("tags", "body", "整体替换标签"), ("addTags", "body", "追加标签"),
                  ("removeTags", "body", "移除标签"), ("star", "body", "评分"),
                  ("annotation", "body", "注释"), ("url", "body", "来源 URL"),
                  ("addFolders", "body", "加入文件夹"), ("removeFolders", "body", "移出文件夹"),
                  ("isDeleted", "body", "是否进回收站"))),
    Route("POST", "/api/undo", _write.post_undo, needs_write=True,
          doc="撤销一份日志（默认最近一份未撤销的；日志属于别的库 / 已撤销过 → 409）",
          params=(("journal", "body", "指定日志文件路径，可省略"),)),
    Route("POST", "/api/library/switch", _write.post_library_switch, lock_free=True,
          doc="切库：在锁外预加载目标库再持切换锁与旧库写锁切换，写回 library.txt",
          params=(("path", "body", "目标 .library 绝对路径"),)),
    Route("POST", "/api/cache/clear", _write.post_cache_clear, lock_free=True,
          doc="清空库外缩略图缓存（不碰库数据，因此不排队）"),
    Route("POST", "/api/cache/prune", _write.post_cache_prune, lock_free=True,
          doc="把库外缓存（缩略图 + 图集）裁剪到上限：按 mtime 从最旧开始删，"
              "只删能重新生成的派生数据，库内一个字节都不动",
          params=(("maxMb", "body", "本次上限 MB，省略用服务启动时的 --cache-max-mb（0 = 不限）"),
                  ("keepSec", "body", "新文件保护窗口秒数，默认 60"))),
    Route("POST", "/api/reveal", _write.post_reveal, lock_free=True,
          doc="在系统文件管理器里定位文件（只认库内或条目登记过的原文件；越界 403）",
          params=(("path", "body", "目标路径"),
                  ("ids", "body", "按条目 id 取原文件（path 为空时用）"))),
    Route("POST", "/api/folder/create", _write.post_folder_create, needs_write=True,
          doc="新建文件夹",
          params=(("name", "body", "文件夹名"), ("parentId", "body", "父文件夹 id"))),
    Route("POST", "/api/folder/rename", _write.post_folder_rename, needs_write=True,
          doc="重命名文件夹",
          params=(("id", "body", "文件夹 id"), ("name", "body", "新名字"))),
    Route("POST", "/api/folder/delete", _write.post_folder_delete, needs_write=True,
          doc="删文件夹（recursive=真则连同子文件夹），并清掉条目里的 folders 引用",
          params=(("id", "body", "文件夹 id"), ("recursive", "body", "是否递归"))),
    Route("POST", "/api/folder/move", _write.post_folder_move, needs_write=True,
          doc="移动文件夹",
          params=(("id", "body", "文件夹 id"), ("parentId", "body", "新父 id"),
                  ("index", "body", "在父下的位置"))),
    Route("POST", "/api/folder/sort", _write.post_folder_sort, needs_write=True,
          doc="按给定顺序重排同级文件夹",
          params=(("parentId", "body", "父文件夹 id"), ("order", "body", "id 顺序数组"))),
    Route("POST", "/api/folder/order", _write.post_folder_order, needs_write=True,
          doc="设置文件夹的排序方式（BTIME 等）",
          params=(("id", "body", "文件夹 id"), ("orderBy", "body", "排序键，默认 BTIME"),
                  ("sortIncrease", "body", "是否升序，默认 true"))),
    Route("POST", "/api/tag/rename", _write.post_tag_rename, needs_write=True,
          doc="重命名标签（全库同步）",
          params=(("old", "body", "旧名"), ("new", "body", "新名"))),
    Route("POST", "/api/tag/merge", _write.post_tag_merge, needs_write=True,
          doc="合并标签（src 并入 dst）",
          params=(("src", "body", "源标签"), ("dst", "body", "目标标签"))),
    Route("POST", "/api/tag/delete", _write.post_tag_delete, needs_write=True,
          doc="删除标签（从所有条目里摘掉）", params=(("name", "body", "标签名"),)),
    Route("POST", "/api/tag/set", _write.post_tag_set, needs_write=True,
          doc="整体替换某条目的标签",
          params=(("id", "body", "条目 id"), ("tags", "body", "标签数组"))),
    Route("POST", "/api/item/rename-batch", _write.post_item_rename_batch, needs_write=True,
          doc="批量重命名条目（改名磁盘文件 + metadata）",
          params=(("ids", "body", "条目 id 数组，最多 500"),
                  ("names", "body", "与 ids 等长的新名字数组"))),
    Route("POST", "/api/smartfolder/create", _write.post_smartfolder_create, needs_write=True,
          doc="新建智能文件夹",
          params=(("name", "body", "名字"), ("conditions", "body", "条件树"),
                  ("icon", "body", "图标"), ("iconColor", "body", "图标色"))),
    Route("POST", "/api/smartfolder/update", _write.post_smartfolder_update, needs_write=True,
          doc="改智能文件夹（patch 合并）",
          params=(("id", "body", "智能文件夹 id"), ("patch", "body", "要改的字段"))),
    Route("POST", "/api/smartfolder/delete", _write.post_smartfolder_delete, needs_write=True,
          doc="删智能文件夹", params=(("id", "body", "智能文件夹 id"),)),
    Route("POST", "/api/savedfilter/create", _write.post_savedfilter_create, needs_write=True,
          doc="把当前筛选存成命名条目（改库根 saved-filters.json，可撤销）",
          params=(("name", "body", "名字"),
                  ("rule", "body", "筛选内容 {q, f{colors,shapes,star,adv}, conditions}"))),
    Route("POST", "/api/savedfilter/update", _write.post_savedfilter_update, needs_write=True,
          doc="改已存筛选（patch 只认 name / rule）",
          params=(("id", "body", "已存筛选 id"),
                  ("patch", "body", "要改的字段 {name?, rule?}"))),
    Route("POST", "/api/savedfilter/delete", _write.post_savedfilter_delete, needs_write=True,
          doc="删已存筛选", params=(("id", "body", "已存筛选 id"),)),
    Route("POST", "/api/taggroup/create", _write.post_taggroup_create, needs_write=True,
          doc="新建标签分组（改库根 metadata.json 的 tagsGroups，可撤销）",
          params=(("name", "body", "分组名"),
                  ("tags", "body", "组里的标签名数组"),
                  ("color", "body", "可选颜色"),
                  ("description", "body", "可选说明"))),
    Route("POST", "/api/taggroup/update", _write.post_taggroup_update, needs_write=True,
          doc="改标签分组（patch 认 name / tags / color / description）",
          params=(("id", "body", "分组 id"), ("patch", "body", "要改的字段"))),
    Route("POST", "/api/taggroup/delete", _write.post_taggroup_delete, needs_write=True,
          doc="删标签分组（只删分组，组里标签一个都不动）",
          params=(("id", "body", "分组 id"),)),
    Route("POST", "/api/missing/relink", _write.post_missing_relink, needs_write=True,
          doc="缺失文件重定位：把指定文件复制回条目原本的原图位置（原文件保留，可撤销）",
          params=(("id", "body", "条目 id"),
                  ("path", "body", "要复制进来的文件绝对路径"))),
    Route("POST", "/api/trash/empty", _write.post_trash_empty, needs_write=True,
          doc="清空回收站（把条目搬进库外隔离区，永不 rm；走日志可撤销）",
          params=(("ids", "body", "只清这些 id，省略则清空"),)),
    Route("POST", "/api/trash/purge", _write.post_trash_purge, needs_write=True,
          doc="按保留期清理回收站：删除时间早于 N 天的条目搬进库外隔离区；没有 deletedTime 的条目一律跳过",
          params=(("days", "body", "保留天数（≥1）"),)),
    Route("POST", "/api/item/rename", _write.post_item_rename, needs_write=True,
          doc="重命名单个条目",
          params=(("id", "body", "条目 id"), ("name", "body", "新名字"))),
    Route("POST", "/api/import", _write.post_import, needs_write=True,
          doc="导入文件 / 目录树（move=真则移动而非复制）；meta 可按源路径给逐条元数据",
          params=(("paths", "body", "文件或目录路径数组"),
                  ("folderId", "body", "导入到哪个文件夹"),
                  ("tags", "body", "导入时打的标签（与 meta 里的逐条 tags 合并）"),
                  ("move", "body", "是否移动原文件"),
                  ("meta", "body", "可选 {源路径:{name,url,annotation,star(0…5),tags}}，"
                                   "只作用于 paths 里的文件；目录树不支持逐条覆盖"))),

    # ===== 能力自省 =====
    Route("GET", "/api/capabilities", _read.get_capabilities, lock_free=True,
          doc="服务端能力清单：全部路由的 method / path / doc / params / needs_write"),
    Route("GET", "/api/actions", _read.get_actions, lock_free=True,
          doc="动作清单（eagle_actions.list_actions()；模块不存在时降级为空清单 + note）"),
    Route("GET", "/api/journal", _read.get_journal,
          doc="当前库的撤销日志清单（路径 / mtime / 大小 / state / consumed；只读）"),

    # ===== 人脸（库外索引）=====
    Route("GET", "/api/face/status", _read.get_face_status, lock_free=True,
          doc="人脸索引状态：可用性 / 模型 / 索引摘要 / 扫描进度 / 缓存占用"),
    Route("GET", "/api/face/people", _read.get_face_people, lock_free=True,
          doc="人物清单（id / 名字 / 标签 / 张数 / 封面所在条目）",
          params=(("sort", "query", "排序：count（默认，按张数）或 name"),)),
    Route("GET", "/api/face/item/<id>", _read.get_face_item, lock_free=True,
          doc="单个条目的人脸框与人物（检查器叠加用）",
          params=(("id", "path", "条目 id"),)),
    Route("GET", "/api/face/crop/<person>", _read.get_face_crop, lock_free=True,
          doc="人物封面裁切图（库外 webp；该人物还没封面时 404）",
          params=(("person", "path", "人物 id"),)),
    Route("POST", "/api/face/scan", _write.post_face_scan, lock_free=True,
          doc="建 / 增量更新人脸索引（后台跑；进度看 /api/face/status）",
          params=(("limit", "body", "只扫前 N 个条目（0 = 全部）"),
                  ("force", "body", "true = 忽略增量全部重算"),
                  ("device", "body", "auto（默认）/ coreml / dml / cpu"))),
    Route("POST", "/api/face/cancel", _write.post_face_cancel, lock_free=True,
          doc="取消正在跑的人脸扫描"),
    Route("POST", "/api/face/person/name", _write.post_face_person_name, lock_free=True,
          doc="给人物起名（只写库外索引，不动库）",
          params=(("id", "body", "人物 id"), ("name", "body", "名字；空串 = 恢复默认标签"))),
    Route("POST", "/api/face/person/merge", _write.post_face_person_merge, lock_free=True,
          doc="把 src 人物并进 dst（纠正聚类过分裂）",
          params=(("src", "body", "被并入的人物 id"), ("dst", "body", "保留的人物 id"))),
    Route("POST", "/api/face/person/split", _write.post_face_person_split, lock_free=True,
          doc="把选定的人脸拆成新人物（纠正聚类过合并）",
          params=(("person", "body", "原人物 id"), ("rows", "body", "人脸行号数组"))),
    Route("POST", "/api/face/person/move", _write.post_face_person_move, lock_free=True,
          doc="把某人物名下选定的若干张脸移到另一个人物（行级合并，只写库外索引）",
          params=(("person", "body", "原人物 id"), ("rows", "body", "人脸行号数组"),
                  ("dst", "body", "目标人物 id"))),
    Route("POST", "/api/face/person/tag", _write.post_face_person_tag, needs_write=True,
          doc="给某个人物名下的条目批量加 / 去一个标签（写库，可撤销）",
          params=(("person", "body", "人物 id"), ("tag", "body", "标签名"),
                  ("remove", "body", "true = 去掉该标签而不是加上"))),
    Route("GET", "/api/face/setup/status", _read.get_face_setup_status, lock_free=True,
          doc="人脸运行时与模型的安装状态（首启引导用；只读）"),
    Route("POST", "/api/face/setup/runtime", _write.post_face_setup_runtime,
          needs_write=True, lock_free=True,
          doc="安装 onnxruntime 运行时（后台跑，幂等）",
          params=(("force", "body", "true = 已经就绪也重装"),)),
    Route("POST", "/api/face/setup/models", _write.post_face_setup_models,
          needs_write=True, lock_free=True,
          doc="下载模型包权重（后台跑；进度看 setup/status）",
          params=(("pack", "body", "模型包名，默认 buffalo_l"),
                  ("force", "body", "true = 已经就绪也重下"))),

    # ===== 库级快照与回滚 =====
    Route("GET", "/api/snapshot/list", _read.get_snapshot_list, lock_free=True,
          doc="本库的还原点清单 + 快照目录 / 占用（只读）"),
    Route("POST", "/api/snapshot/create", _write.post_snapshot_create, lock_free=True,
          doc="给当前库留一个库级还原点（只写库外，只读模式下也可用）",
          params=(("label", "body", "可选备注"),)),
    Route("POST", "/api/snapshot/restore", _write.post_snapshot_restore, needs_write=True,
          doc="把库级文件逐字节还原到某个快照（写库；恢复前自动再留一份）",
          params=(("id", "body", "快照 id"), ("safety", "body", "false = 不自动留恢复前备份"))),
    Route("POST", "/api/snapshot/delete", _write.post_snapshot_delete, lock_free=True,
          doc="删掉一个快照（只删库外目录，不动库）",
          params=(("id", "body", "快照 id"),)),

    # ===== 监视文件夹 =====
    Route("GET", "/api/watch/status", _read.get_watch_status, lock_free=True,
          doc="监视文件夹状态：开关 / 目录 / 间隔 / 上次扫描 / 上次导入 / 上次错误"),
    Route("POST", "/api/watch/dirs", _write.post_watch_dirs, lock_free=True,
          doc="添加或移除一个监视目录（只写库外配置，不动库）",
          params=(("dir", "body", "目录绝对路径"),
                  ("remove", "body", "true = 移除该目录，默认 false = 添加"))),
    Route("POST", "/api/watch/toggle", _write.post_watch_toggle, lock_free=True,
          doc="打开 / 关闭监视（默认关闭，必须显式打开；只写库外配置）",
          params=(("enabled", "body", "true = 启用，false = 关闭"),)),

    # ===== 库外文件操作通道 =====
    Route("POST", "/api/fs-ops", _write.post_fs_ops, needs_write=True,
          doc="库外文件操作：复制 / 移出库 / 隔离删除 / 从隔离区恢复（目标目录必须显式指定）",
          params=(("op", "body", "copy | move | quarantine | restore"),
                  ("ids", "body", "条目 id 列表；restore 省略 = 恢复该隔离区全部条目"),
                  ("dest", "body", "目标目录绝对路径（copy / move 必填，无默认值）"),
                  ("quarantineRoot", "body", "隔离区根目录绝对路径（quarantine / restore 必填，无默认值）"))),

    # ===== 浏览器扩展采集 =====
    Route("POST", "/api/collect", _write.post_collect, needs_write=True, lock_free=True,
          doc="采集远端 URL 进库（浏览器扩展用）：服务端下载 + 站点原图还原",
          params=(("items", "body", "[{url, title, pageUrl, tags, referer}]"),
                  ("folderId", "body", "导入到哪个文件夹"),
                  ("tags", "body", "整批附加的标签"))),

    # ===== 打包导出 =====
    Route("POST", "/api/pack/export", _write.post_pack_export, needs_write=False, lock_free=True,
          doc="把条目导成一个 .eaglepack（省略 ids = 整库），返回包路径与条数",
          params=(("ids", "body", "条目 id 数组；省略 = 整库存活条目"),
                  ("name", "body", "文件名前缀，默认库名"),
                  ("noThumbs", "body", "true = 不带库内已有的缩略图"))),

    # ===== 本机生命周期：优雅退出 =====
    Route("POST", "/api/shutdown", _write.post_shutdown, needs_write=False, lock_free=True,
          doc="优雅停止本服务（tools/stop_viewer.py 与 Electron 外壳用它代替强杀进程）",
          params=()),

    # ===== 通用动作入口 =====
    Route("POST", "/api/action", _write.post_action, needs_write=True, allow_dry_run=True,
          doc="通用动作入口：按注册表执行一个 action（写 action 默认只预览）",
          params=(("action", "body", "action 名，见 GET /api/actions（如 folder.create / tag.set）"),
                  ("params", "body", "该 action 的参数对象（键名与默认值见 /api/actions）"),
                  ("dryRun", "body", "写 action：true（默认）= 只回 would_change 预览；false = 真写库"))),

    # ===== 条目级重复合并 =====
    Route("POST", "/api/dup/merge", _write.post_dup_merge, needs_write=True, allow_dry_run=True,
          doc="条目级重复合并：标签/文件夹/星级/备注/URL 取并集，其余移入回收站（可 undo）",
          params=(("keep", "body", "保留哪一条（条目 id）"),
                  ("ids", "body", "要合并进 keep 并移入回收站的重复条目 id 列表"),
                  ("dryRun", "body", "true（默认）= 只回 would_change 预览；false = 真写库"))),

    # ===== 语义检索 =====
    Route("GET", "/api/semantic/status", _read.get_semantic_status, lock_free=True,
          doc="语义索引状态：可用性 / 模型与运行时 / 索引摘要 / 增量缺口 / 建索引进度"),
    Route("POST", "/api/semantic/search", _write.post_semantic_search, lock_free=True,
          doc="自然语言找图：文本编码 → 与索引向量点积 → 按相似度排序（只读）",
          params=(("q", "body", "查询文本（≤200 字）"),
                  ("limit", "body", "最多返回几条（默认 60，上限 500）"))),
    Route("POST", "/api/semantic/build", _write.post_semantic_build, lock_free=True,
          doc="建 / 增量更新语义索引（后台跑；进度看 /api/semantic/status）",
          params=(("limit", "body", "只处理前 N 个条目（0 = 全部）"),
                  ("force", "body", "true = 忽略增量全部重算"),
                  ("fake", "body", "true = 假向量（测试缝，不需要 onnxruntime / 模型）"))),
)

_index()
