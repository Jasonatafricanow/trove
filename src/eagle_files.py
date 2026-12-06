"""eagle_files —— 文件级操作：导入 / 重命名 / 清空回收站 / 查重

和 eagle_write / eagle_organize 共用同一套铁律：

  1. 写前守卫：Eagle 正开着这个库就拒绝写（ensure_writable）
  2. 原子替换：临时文件 + os.replace + fsync（atomic_write_json）
  3. 撤销日志：每次操作写一份 Journal，可逐条撤销，撤销后字节级还原
  4. Eagle 兼容：紧凑单行 JSON、中文直出、刷新 modificationTime / lastModified
     + 库级 mtime.json
  5. 隔离而非删除：清空回收站是把 images/<id>.info 整个搬到库外的隔离区，
     永远不 rm 用户数据

本模块和 eagle_write 的区别：eagle_write 只改元数据，本模块会动原文件
（复制 / 搬移 / 改名）。因此 Journal 多了一类记录 `adopt`（库外文件收进库内，
撤销时搬回库外）——`move_out` 是反方向（库内搬出去，撤销时搬回来）。

命令行：
    python eagle_files.py import  LIB  FILE...  [--folder ID] [--tags a,b] [--move] [--commit]
    python eagle_files.py rename  LIB  ITEM_ID  NEW_NAME [--commit]
    python eagle_files.py trash   LIB  [--commit]          # 清空回收站
    python eagle_files.py dup     LIB  [--min-size BYTES]
    python eagle_files.py trashlist LIB
默认 dry-run，必须显式 --commit 才落盘。

拆分（task-26 机械等价重构）：重命名 / 回收站 / 查重分别搬到 eagle_files_rename、
eagle_files_trash、eagle_files_dup，共享的路径小工具搬到 eagle_files_util；本模块
保留导入实现（import_files / import_tree）与对外入口层。import_files 的 write_json
注入点必须留在本模块——test_import_move_safety 猴子补丁 eagle_files.atomic_write_json
才有效。旧名字一律继续可用（重导出），对外符号集合与拆分前完全一致。
"""

from __future__ import annotations

import os
import shutil
from pathlib import Path

from eagle_asset import (clean_name, image_dims, image_dims_stdlib,
                         image_palette, ingest_one, load_mtime, mtime_path,
                         new_meta, sha1_file)

from eagle_core import (Library, atomic_write_json, jload, load_item, now_ms, ts_name)
from eagle_organize import folder_create, new_id
from eagle_platform import is_junk_name
from eagle_write import Journal, ensure_writable

# 拆分模块的重导出：外部调用方（eagle_actions / m1-viewer / work 脚本 / 测试）
# 仍然可以 from eagle_files import 这些名字。依赖单向：子模块不 import 本模块。
from eagle_files_dup import find_duplicates
from eagle_files_rename import rename_batch, rename_item
from eagle_files_trash import list_trash, trash_empty, trash_purge
from eagle_files_util import _item_dir, _original_of, quarantine_root

# Eagle 条目 metadata.json 的主字段顺序（1520 条真库样本统计出来的众数顺序）
META_ORDER = ("id", "name", "size", "btime", "mtime", "ext", "tags", "folders",
              "isDeleted", "url", "annotation", "modificationTime", "height",
              "width", "lastModified", "palettes")

# --------------------------------------------------------------------------
# 向后兼容垫片（私有名重导出）
#
# 下面这些名字原来定义在本模块，现在迁到 eagle_asset 并用公开名（L3 审查 #8：
# eagle_pack 曾跨模块 import 六个私有名）。外部调用方（work/ 下的脚本、别处的
# 工具）仍可能按老名字 import，所以保留同名别名；本模块内部一律用公开名。
# 真正需要改行为时改 eagle_asset，这里只是别名。
# --------------------------------------------------------------------------
_clean_name = clean_name
_dims = image_dims
_dims_stdlib = image_dims_stdlib
_palette = image_palette
_sha1 = sha1_file
_mtime_path = mtime_path
_load_mtime = load_mtime
_new_meta = new_meta


# --------------------------------------------------------------------------
# 导入
# --------------------------------------------------------------------------

def import_files(lib: Path, paths, folder_id: str | None = None, tags=None,
                 journal_dir: Path | None = None, force: bool = False,
                 move: bool = False, emulate_backup: bool = True,
                 L: Library | None = None, overrides: dict | None = None) -> dict:
    """把一个或多个外部文件导入库。

    复制（默认）或搬移（move=True）到 images/<新id>.info/，写 Eagle 形状的
    metadata.json，登记 mtime.json。缩略图不落库——由 ThumbProvider 按需生成到
    库外缓存，所以这里标 noThumbnail。

    overrides 按源路径字符串给元数据覆盖 {路径: {字段: 值}}——采集入口用它把
    来源页 URL 写进条目的 url 字段（import_files 本身不认 URL，只有本地文件）。

    返回 {imported, ids, skipped, journal, folder, notes}
    """
    lib = Path(lib).resolve()
    ensure_writable(lib, force=force)
    # L 只用来查已占用的 id 与文件夹节点；调用方（import_tree）复用同一个
    # 内存库可以省掉每个目录一次全库扫描（约 0.5s）。
    if L is None:
        L = Library(lib)
    if folder_id and folder_id not in L.folder_nodes():
        raise ValueError(f"文件夹不存在：{folder_id}")
    tags = [str(t).strip() for t in (tags or []) if str(t).strip()]

    jd = Path(journal_dir) if journal_dir else lib.parent / "m2-journal"
    jd.mkdir(parents=True, exist_ok=True)
    t = now_ms()
    j = Journal(jd / f"{ts_name()}-import.json")
    j.backup(mtime_path(lib), lib)
    if emulate_backup:
        # 导入不改库根 metadata.json，只是留一份字节快照；标记不可还原，
        # 否则撤销一次导入会把之后对文件夹/标签的改动一起回滚掉。
        j.backup(lib / "metadata.json", lib, restorable=False)

    mtime = load_mtime(lib)
    used = set(L.items.keys())
    imported: list[str] = []
    skipped: list[dict] = []
    notes: list[str] = []

    for src in paths:
        p = Path(src)
        if not p.is_file():
            skipped.append({"path": str(src), "reason": "文件不存在或不是文件"})
            continue
        iid = new_id(used)
        used.add(iid)
        ext = p.suffix[1:].lower() if p.suffix else ""
        # 落盘骨架与图包导入共用（eagle_asset.ingest_one）：建目录 → 登记日志 →
        # 复制（move 也先复制）→ 写元数据 → 成功后才删源文件。任何中途失败只
        # 清掉库内副本，用户原文件仍在原位置（铁律：隔离而非删除）。
        r = ingest_one(lib, iid, j, mtime, t, src=p, name=p.stem, ext=ext,
                       tags=tags, folders=[folder_id] if folder_id else [],
                       move=move, adopt=True,
                       overrides=(overrides or {}).get(str(src)),
                       write_json=atomic_write_json)
        if not r["ok"]:                      # 单个文件失败不该毁掉整批
            skipped.append({"path": str(src), "reason": r["reason"]})
            continue
        imported.append(iid)
        # 登记进内存库（保证 _id / _dir / _original / _thumb / _px 完整，供同一批次去重或调用方复用）。
        loaded = load_item(lib, iid)
        L.items[iid] = loaded if loaded is not None else r["obj"]
        if move:
            notes.append(f"{p.name} 已移入（原文件从原位置移走）")

    if imported:
        mtime["all"] = t
        atomic_write_json(mtime, mtime_path(lib))
    jp = j.save(lib, "import", [f"images/{i}.info" for i in imported])
    return {"imported": len(imported), "ids": imported, "skipped": skipped,
            "journal": str(jp), "folder": folder_id, "notes": notes}


def import_tree(lib: Path, root, folder_id: str | None = None, tags=None,
                journal_dir: Path | None = None, force: bool = False,
                move: bool = False, emulate_backup: bool = True,
                L: Library | None = None) -> dict:
    """把一个目录树导入库，保留目录结构。

    行为：
      - 以 root 的目录名为容器文件夹名；指定 folder_id 时它作为该容器的父。
      - 逐层为子目录建文件夹；同名直接子文件夹复用，不重复创建。
      - 每个目录里的文件合并成一次 import_files 调用，挂到对应文件夹。

    返回 {imported, ids, skipped, folders, dirs, tree, folder, notes}
    """
    lib = Path(lib).resolve()
    ensure_writable(lib, force=force)
    src = Path(root).expanduser()
    if not src.is_dir():
        raise ValueError(f"不是目录：{src}")
    # 只建一次内存库：import_files 也要用它查已占用的 id，逐目录重建会把
    # 导入 N 个目录变成 2N 次全库扫描。调用方也可以把它传进来复用。
    if L is None:
        L = Library(lib)
    if folder_id and folder_id not in L.folder_nodes():
        raise ValueError(f"文件夹不存在：{folder_id}")

    buckets: dict[tuple, list[str]] = {}
    for dirpath, dirnames, filenames in os.walk(src):
        dirnames[:] = sorted(d for d in dirnames if not is_junk_name(d))
        rel = Path(dirpath).relative_to(src).parts
        buckets[rel] = sorted(str(Path(dirpath) / f) for f in filenames
                              if not is_junk_name(f) and (Path(dirpath) / f).is_file())

    rels = sorted(buckets.keys(), key=lambda x: (len(x), x))
    made: dict[tuple, str] = {}
    created: list[dict] = []

    for rel in rels:
        nm = src.name if not rel else rel[-1]
        parent = folder_id if not rel else made.get(rel[:-1])
        existing = None
        if parent:
            # 有父节点就在父节点的直接子级里找同名复用；指定 folder_id 时
            # 顶层容器也挂在它下面，不能再按库根的同名文件夹复用。
            pnode = L.folder_nodes().get(parent) or {}
            for n in (pnode.get("children") or []):
                if (n.get("name") or "").strip() == nm:
                    existing = n.get("id")
                    break
        elif not rel:
            for n in L.folders:
                if (n.get("name") or "").strip() == nm:
                    existing = n.get("id")
                    break
        if existing:
            made[rel] = existing
            created.append({"id": existing, "name": nm, "reused": True})
        else:
            fr = folder_create(lib, nm, parent, journal_dir=journal_dir,
                               force=force, emulate_backup=emulate_backup)
            made[rel] = (fr.get("result") or {})["id"]
            created.append({"id": (fr.get("result") or {})["id"], "name": nm, "reused": False})
            # 让下一轮迭代能看到刚建的文件夹（只重读库根 metadata.json，几毫秒）
            L.load_meta()

    imported: list[str] = []
    skipped: list[dict] = []
    notes: list[str] = []
    for rel in rels:
        files = buckets.get(rel) or []
        if not files:
            continue
        fr = import_files(lib, files, folder_id=made.get(rel), tags=tags,
                          journal_dir=journal_dir, force=force, move=move,
                          emulate_backup=emulate_backup, L=L)
        imported.extend(fr.get("ids") or [])
        skipped.extend(fr.get("skipped") or [])
        notes.extend(fr.get("notes") or [])

    return {"imported": len(imported), "ids": imported, "skipped": skipped,
            "folders": created, "dirs": len(rels), "tree": True,
            "folder": folder_id, "notes": notes}


# --------------------------------------------------------------------------
# 重命名 / 回收站 / 查重
#
# 实现已搬到 eagle_files_rename（rename_item / rename_batch）、
# eagle_files_trash（list_trash / trash_empty）、eagle_files_dup
# （find_duplicates），本模块只重导出，CLI 直接用重导出的名字。
# --------------------------------------------------------------------------


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def _main(argv: list[str]) -> int:
    import argparse
    ap = argparse.ArgumentParser(prog="eagle_files", description="Eagle 库文件级操作")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("import", help="导入文件")
    p.add_argument("library")
    p.add_argument("files", nargs="+")
    p.add_argument("--folder", default=None)
    p.add_argument("--tags", default="")
    p.add_argument("--move", action="store_true", help="搬移而不是复制")
    p.add_argument("--commit", action="store_true")
    p.add_argument("--force", action="store_true")

    p = sub.add_parser("rename", help="重命名条目")
    p.add_argument("library")
    p.add_argument("item")
    p.add_argument("name")
    p.add_argument("--commit", action="store_true")
    p.add_argument("--force", action="store_true")

    p = sub.add_parser("trash", help="清空回收站（搬进隔离区）")
    p.add_argument("library")
    p.add_argument("--commit", action="store_true")
    p.add_argument("--force", action="store_true")

    p = sub.add_parser("trashlist", help="列出回收站")
    p.add_argument("library")

    p = sub.add_parser("dup", help="查重")
    p.add_argument("library")
    p.add_argument("--min-size", type=int, default=1024, help="最小字节数，默认 1KB")

    a = ap.parse_args(argv)
    lib = Path(a.library)

    if a.cmd == "import":
        tags = [t for t in (a.tags or "").split(",") if t.strip()]
        if not a.commit:
            print(f"[dry-run] 将导入 {len(a.files)} 个文件到 {lib}")
            for f in a.files:
                print(f"  + {f}")
            print("加 --commit 才真正写入")
            return 0
        r = import_files(lib, a.files, folder_id=a.folder, tags=tags,
                         move=a.move, force=a.force)
        print(f"导入 {r['imported']} 个，跳过 {len(r['skipped'])} 个")
        for i in r["ids"]:
            print(f"  id={i}")
        for s in r["skipped"]:
            print(f"  跳过 {s['path']}：{s['reason']}")
        print(f"日志：{r['journal']}")
        return 0

    if a.cmd == "rename":
        if not a.commit:
            print(f"[dry-run] 把 {a.item} 改名为 {a.name}")
            return 0
        r = rename_item(lib, a.item, a.name, force=a.force)
        print(f"改名 {r['old']} → {r['new']}")
        print(f"日志：{r['journal']}")
        return 0

    if a.cmd == "trash":
        items = list_trash(lib)
        if not a.commit:
            print(f"[dry-run] 回收站有 {len(items)} 项，将被搬到隔离区")
            for it in items[:20]:
                print(f"  - {it['id']}  {it['name']}")
            print("加 --commit 才真正搬移（不会真删）")
            return 0
        r = trash_empty(lib, force=a.force)
        print(f"清空 {r['removed']} 项 → {r['quarantine']}")
        print(f"日志：{r['journal']}")
        return 0

    if a.cmd == "trashlist":
        items = list_trash(lib)
        print(f"回收站 {len(items)} 项")
        for it in items:
            print(f"  {it['id']}  {it['name']}.{it['ext']}  {it['size']}B")
        return 0

    if a.cmd == "dup":
        r = find_duplicates(lib, min_size=a.min_size)
        print(f"扫描 {r['scanned']} 个，哈希 {r['hashed']} 个，"
              f"重复组 {len(r['groups'])}，冗余 {r['dup_items']} 项 / {r['wasted']} 字节")
        for g in r["groups"][:20]:
            print(f"  {g['count']} 份 {g['size']}B  {g['names'][0]}")
        return 0

    return 2


if __name__ == "__main__":
    import sys
    raise SystemExit(_main(sys.argv[1:]))
