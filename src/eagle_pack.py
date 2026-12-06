"""eagle_pack —— 把 Eagle 导出的图包导入我们的库，标签 / 文件夹 / 星级全保留。

背景：我们的库本身就是 Eagle 的 .library 磁盘格式（images/<id>.info/metadata.json
+ mtime.json），所以「导入 Eagle 图包」= 把包里的条目元数据 + 原文件重写成同构的
条目目录，字段照抄，不做有损映射。

Eagle 导出的包有两种已知布局（社区逆向 + Eagle 4.0 真库样本）：

  1. pack.json + 每条目一个 <ITEM_ID>.info/ 目录
     pack.json = {"images": [ <item metadata> … ]}
  2. 直接就是 .library 布局（库根 metadata.json + images/<id>.info/…），
     可能整体嵌在一层顶层目录里

本模块两种都认：按 JSON 内容的形状分类（有 images 数组 = 包清单；有字符串 id =
条目元数据；有 folders/smartFolders 且无 id = 库头），不靠文件名猜。

命令行：
    python eagle_pack.py scan   PACK                       # 只看包里有什么，不写库
    python eagle_pack.py import LIB PACK [--folder ID] [--tags a,b]
                                        [--move] [--commit] [--force]
    python eagle_pack.py export LIB OUT [--ids a,b] [--no-thumbs]   # 写 .eaglepack
导入默认 dry-run，必须显式 --commit 才落盘；导出只读库（包必须写在库外）。
"""

from __future__ import annotations

import contextlib
import json
import os
import shutil
import tempfile
import unicodedata
import zipfile
from pathlib import Path

from eagle_core import Library, atomic_write_json, jload, now_ms, ts_name
from eagle_asset import clean_name, ingest_one, load_mtime, mtime_path
from eagle_organize import folder_create, new_id
from eagle_platform import is_junk_name
from eagle_types import format_key
from eagle_write import Journal, ensure_writable

ZIP_SUFFIXES = (".eaglepack", ".zip")
SKIP_DIR_NAMES = {"__MACOSX", ".DS_Store"}


# --------------------------------------------------------------------------
# JSON 形状识别
# --------------------------------------------------------------------------

def _read_json(p: Path, bad: list[str] | None = None):
    """读一份 JSON；解析失败返回 None，并把失败摘要追加到 bad（若提供）。"""
    try:
        obj = jload(p)
    except Exception as e:
        if bad is not None:
            bad.append(f"{p.name}（{type(e).__name__}: {str(e)[:80]}）")
        return None
    return obj if isinstance(obj, dict) else None


def classify(obj) -> str | None:
    """按内容给一份 JSON 定性：pack / item / library / None。"""
    if not isinstance(obj, dict):
        return None
    if isinstance(obj.get("images"), list):
        return "pack"
    iid = obj.get("id")
    if isinstance(iid, str) and iid.strip():
        return "item"
    if (isinstance(obj.get("folders"), list)
            or isinstance(obj.get("smartFolders"), list)
            or isinstance(obj.get("orderedList"), list)):
        return "library"
    return None


def _fix_zip_name(info: zipfile.ZipInfo) -> str:
    """zip 没标 UTF-8 标志位时，文件名按 cp437 → utf-8 复原（中文名常见）。"""
    name = info.filename
    if info.flag_bits & 0x800:
        return name
    try:
        return name.encode("cp437").decode("utf-8")
    except Exception:
        return name


def _safe_member_parts(rel: str) -> tuple[list[str] | None, str]:
    """把 zip 成员名折成安全的相对路径段；不安全时返回 (None, 原因)。

    拒绝绝对路径 / 盘符、父目录上跳（两个点）、含冒号的段（Windows 上可写成
    NTFS 数据流）。空段、单个点和 SKIP_DIR_NAMES 直接丢弃。
    """
    rel = rel.replace("\\", "/")
    if rel.startswith("/") or (len(rel) > 1 and rel[1] == ":"):
        return None, "绝对路径或盘符"
    parts: list[str] = []
    for p in rel.split("/"):
        if not p or p == ".":
            continue
        if p in SKIP_DIR_NAMES or is_junk_name(p):
            return None, ""
        if p == "..":
            return None, "含父目录上跳"
        if ":" in p:
            return None, "含冒号（盘符或 NTFS 数据流）"
        parts.append(p)
    if not parts:
        return None, ""
    return parts, ""


def _extract_zip(zp: Path, dest: Path, notes: list[str] | None = None) -> Path:
    """把 zip 解到 dest，逐成员挡住路径穿越（zip slip）。

    被拒绝的成员只跳过、不中断整包，原因记进 notes（若提供）。
    """
    if notes is None:
        notes = []
    dest.mkdir(parents=True, exist_ok=True)
    dest_r = dest.resolve()
    with zipfile.ZipFile(zp) as z:
        for info in z.infolist():
            rel = _fix_zip_name(info)
            parts, why = _safe_member_parts(rel)
            if parts is None:
                if why:
                    notes.append(f"跳过不安全的包成员 {rel!r}：{why}")
                continue
            target = dest.joinpath(*parts)
            try:
                inside = dest_r in target.resolve().parents
            except OSError:
                inside = False
            if not inside:
                notes.append(f"跳过越界的包成员 {rel!r}：落在解包目录之外")
                continue
            if info.is_dir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with z.open(info) as src, open(target, "wb") as out:
                shutil.copyfileobj(src, out)
    return dest


def _content_root(root: Path) -> Path:
    """zip 解开后若只有一层目录，把它当内容根（Eagle 打包时常套一层库名）。

    只在当前层看不到包内容标记（*.info 目录 / pack.json / metadata.json）时才继续
    下沉，最多 8 层（原上限 4 层会让更深嵌套的包停在中间层）。
    """
    for _ in range(8):
        entries = [p for p in root.iterdir() if p.name not in SKIP_DIR_NAMES]
        marked = (any(p.is_dir() and p.name.endswith(".info") for p in entries)
                  or any(p.name in ("pack.json", "metadata.json") for p in entries))
        if marked or len(entries) != 1 or not entries[0].is_dir():
            break
        root = entries[0]
    return root


# --------------------------------------------------------------------------
# 扫描
# --------------------------------------------------------------------------

def _scan_zip_meta_only(pack: Path, notes: list[str]) -> tuple[dict, dict, list, list, list]:
    """不解压全包到磁盘：直接在 ZipFile 内读取 JSON 元数据与成员路径映射（dry_run 秒返）。"""
    metas: dict[str, dict] = {}
    pseudo_dirs: dict[str, str] = {}
    pack_lists: list[dict] = []
    lib_headers: list[dict] = []
    bad_json: list[str] = []
    member_files: dict[str, list[tuple[str, int]]] = {}
    all_files: list[str] = []

    with zipfile.ZipFile(pack) as z:
        infos = sorted(z.infolist(), key=lambda i: i.filename)
        for info in infos:
            if info.is_dir():
                continue
            rel = _fix_zip_name(info)
            parts, why = _safe_member_parts(rel)
            if parts is None:
                if why:
                    notes.append(f"跳过不安全的包成员 {rel!r}：{why}")
                continue
            norm_rel = "/".join(parts)
            all_files.append(norm_rel)
            parent_rel = "/".join(parts[:-1])
            fname = parts[-1]
            member_files.setdefault(parent_rel, []).append((fname, info.file_size))
            if fname.lower().endswith(".json"):
                try:
                    with z.open(info) as f:
                        obj = json.load(f)
                except Exception as e:
                    bad_json.append(f"{fname}: {e}")
                    continue
                if not isinstance(obj, dict):
                    continue
                c = classify(obj)
                if c == "pack":
                    pack_lists.append(obj)
                elif c == "item":
                    iid = str(obj["id"])
                    metas[iid] = obj
                    pseudo_dirs[iid] = parent_rel
                elif c == "library":
                    lib_headers.append(obj)
    return metas, pseudo_dirs, pack_lists, lib_headers, bad_json, member_files, all_files


def scan_pack(pack, *, extract_assets: bool = True) -> dict:
    """解析导出包，返回 {kind, root, items, folder_names, notes, tmp}。

    items 里每项：{id, meta, dir, asset}；folder_names 是 fid → 名称路径。
    extract_assets=False 时（用于 zip 包 dry_run 预览）直接从 ZipFile 流式读 JSON，不在磁盘建临时副本。
    """
    pack = Path(pack).expanduser().resolve()
    notes: list[str] = []
    tmp: Path | None = None
    if not pack.exists():
        raise ValueError(f"包不存在：{pack}")

    if pack.is_file():
        if pack.suffix.lower() not in ZIP_SUFFIXES:
            raise ValueError(f"不认识的包格式（不是 .eaglepack/.zip 也不是目录）：{pack}")
        kind = "eaglepack"
        if not extract_assets:
            metas, pseudo_dirs, pack_lists, lib_headers, bad_json, member_files, all_files = _scan_zip_meta_only(pack, notes)
            if bad_json:
                notes.append("包里有 %d 个 JSON 解析失败，已跳过：%s" % (len(bad_json), "、".join(bad_json[:5])))
            if not metas and not pack_lists:
                return {"kind": kind, "root": pack, "items": [], "folder_names": {},
                        "notes": notes + ["包里找不到条目元数据，只能用目录结构导入"],
                        "tmp": None, "bare_tree": True}
            folder_names: dict[str, list[str]] = {}
            for hdr in lib_headers:
                for node, path in _walk_named(hdr.get("folders") or []):
                    folder_names[str(node.get("id"))] = path
            for lst in pack_lists:
                for node, path in _walk_named(lst.get("folders") or []):
                    key = str(node.get("id") or "").strip()
                    if key and key not in folder_names:
                        folder_names[key] = path
            for lst in pack_lists:
                for obj in lst.get("images") or []:
                    if isinstance(obj, dict):
                        iid = str(obj.get("id") or "").strip()
                        if iid and iid not in metas:
                            metas[iid] = obj
            items = []
            for iid, meta in metas.items():
                d_rel = pseudo_dirs.get(iid)
                name = unicodedata.normalize("NFC", str(meta.get("name") or "").strip())
                ext = str(meta.get("ext") or "").strip().lower()
                cands = [fn for fn, _ in (member_files.get(d_rel, ()) if d_rel is not None else ())
                         if not fn.startswith(".") and not is_junk_name(fn)
                         and not fn.lower().endswith((".json", ".url", ".webloc"))
                         and "_thumbnail" not in fn.lower()]
                asset_name = None
                if cands:
                    if name and ext:
                        want = f"{name}.{ext}".lower()
                        asset_name = next((fn for fn in cands if unicodedata.normalize("NFC", fn).lower() == want), None)
                    if asset_name is None:
                        asset_name = cands[0]
                items.append({"id": iid, "meta": meta, "dir": d_rel, "asset": asset_name})
            items.sort(key=lambda it: (_as_int(it["meta"].get("btime")), it["id"]))
            return {"kind": kind, "root": pack, "items": items, "folder_names": folder_names,
                    "notes": notes, "tmp": None, "bare_tree": False,
                    "pack_count": len(pack_lists), "headers": len(lib_headers)}
        tmp = Path(tempfile.mkdtemp(prefix="eaglepack-"))
    elif pack.is_dir():
        kind = "dir"
    else:
        raise ValueError(f"不认识的包：{pack}")

    try:
        if kind == "eaglepack":
            root = _content_root(_extract_zip(pack, tmp, notes))
        else:
            root = _content_root(pack)

        metas: dict[str, dict] = {}
        dirs: dict[str, Path] = {}
        pack_lists: list[dict] = []
        lib_headers: list[dict] = []

        bad_json: list[str] = []
        for p in sorted(root.rglob("*.json")):
            if any(part in SKIP_DIR_NAMES or is_junk_name(part) for part in p.parts):
                continue
            obj = _read_json(p, bad_json)
            if obj is None:
                continue
            c = classify(obj)
            if c == "pack":
                pack_lists.append(obj)
                continue
            if c == "item":
                iid = str(obj["id"])
                metas[iid] = obj
                dirs[iid] = p.parent
                continue
            if c == "library":
                lib_headers.append(obj)

        if bad_json:
            notes.append("包里有 %d 个 JSON 解析失败，已跳过：%s"
                         % (len(bad_json), "、".join(bad_json[:5])))

        pack_entries: list[tuple[Path | None, dict]] = []
        for lst in pack_lists:
            for obj in lst.get("images") or []:
                if not isinstance(obj, dict):
                    continue
                iid = str(obj.get("id") or "").strip()
                d = None
                if iid and iid in dirs:
                    d = dirs[iid]
                    if iid not in metas:
                        metas[iid] = obj
                    continue
                # 没有同名 .info 目录：按 <id>.info / <id> 找
                cands = [root / f"{iid}.info", root / iid]
                for c in cands:
                    if iid and c.is_dir():
                        d = c
                        break
                if iid and iid not in metas:
                    metas[iid] = obj
                    if d is not None:
                        dirs[iid] = d
                pack_entries.append((d, obj))

        # 纯树状目录（没有任何元数据）：退化成"按目录结构导入"
        if not metas:
            files = [p for p in root.rglob("*") if p.is_file()]
            if any(p.suffix.lower() in (".json",) for p in files[:1]) or not files:
                notes.append("包里没有条目元数据")
            return {"kind": kind, "root": root, "items": [], "folder_names": {},
                    "notes": notes + ["包里找不到条目元数据，只能用目录结构导入"],
                    "tmp": tmp, "bare_tree": True}

        folder_names: dict[str, list[str]] = {}
        for hdr in lib_headers:
            for node, path in _walk_named(hdr.get("folders") or []):
                folder_names[str(node.get("id"))] = path
        for lst in pack_lists:                      # pack.json 里也可能夹带文件夹树
            for node, path in _walk_named(lst.get("folders") or []):
                key = str(node.get("id") or "").strip()
                if key and key not in folder_names:
                    folder_names[key] = path

        items = []
        for iid, meta in metas.items():
            d = dirs.get(iid)
            asset = _pick_asset(d, meta) if d else None
            items.append({"id": iid, "meta": meta, "dir": d, "asset": asset})
            if asset is None and d is not None:
                notes.append(f"{iid} 目录里没有找到原文件（可能是在线书签条目）")
        # btime 是毫秒时间戳；按字符串排会把 999 排在 1000 之后，改按数值排。
        items.sort(key=lambda it: (_as_int(it["meta"].get("btime")), it["id"]))

        return {"kind": kind, "root": root, "items": items, "folder_names": folder_names,
                "notes": notes, "tmp": tmp, "bare_tree": False,
                "pack_count": len(pack_lists), "headers": len(lib_headers)}
    except Exception:
        if tmp is not None:
            shutil.rmtree(tmp, ignore_errors=True)
        raise


def _walk_named(nodes, prefix=()):
    for n in nodes or []:
        if not isinstance(n, dict):
            continue
        path = list(prefix) + [str(n.get("name") or "").strip()]
        yield n, path
        yield from _walk_named(n.get("children") or [], path)


def _pick_asset(d: Path, meta: dict) -> Path | None:
    """在条目目录里挑原文件：先精确 <name>.<ext>，再 name.*，最后挑最大的非缩略图。"""
    cands = [p for p in d.iterdir()
             if p.is_file() and not p.name.startswith(".") and not is_junk_name(p.name)
             and p.suffix.lower() not in (".json", ".url", ".webloc")
             and not _is_thumb(p)]
    if not cands:
        return None
    name = unicodedata.normalize("NFC", str(meta.get("name") or "").strip())
    ext = str(meta.get("ext") or "").strip().lower()
    if name and ext:
        want = f"{name}.{ext}".lower()
        for p in cands:
            if unicodedata.normalize("NFC", p.name).lower() == want:
                return p
    if name:
        stem = name.lower()
        for p in cands:                      # 先精确匹配 stem（与 iterdir 顺序无关）
            if unicodedata.normalize("NFC", p.stem).lower() == stem:
                return p
        for p in cands:                      # 再退回前缀匹配
            if unicodedata.normalize("NFC", p.name).lower().startswith(stem):
                return p
    return max(cands, key=lambda p: p.stat().st_size)


def _is_thumb(p: Path) -> bool:
    n = p.name.lower()
    return n.endswith("_thumbnail.png") or n.endswith("_thumbnail.jpg") or "_thumbnail" in n


def _as_int(v, default: int = 0) -> int:
    """包元数据里的数字字段宽松转换：非数字（脏 JSON）退回默认值，不炸整批导入。"""
    try:
        return int(v)
    except (TypeError, ValueError):
        try:
            return int(float(v))
        except (TypeError, ValueError):
            return default


# --------------------------------------------------------------------------
# 导入
# --------------------------------------------------------------------------

def _target_folder_map(lib: Path, folder_id, wanted: list[list[str]], journal_dir,
                       force: bool, emulate_backup: bool, dry_run: bool) -> tuple[dict, list]:
    """把包里的文件夹名称路径映射成目标库的文件夹 id（同名复用，缺的建）。"""
    mp = lib / "metadata.json"
    meta = jload(mp) if mp.is_file() else {}
    tree = meta.setdefault("folders", []) if isinstance(meta, dict) else []
    mapping: dict[tuple, str] = {}
    created: list[str] = []

    def find(parents, name):
        for n in parents or []:
            if str(n.get("name") or "") == name:
                return n
        return None

    def find_id(parents, fid):
        for n in parents or []:
            if str(n.get("id") or "") == fid:
                return n
            sub = find_id(n.get("children"), fid)
            if sub is not None:
                return sub
        return None

    base_children = tree
    if folder_id:
        base_node = find_id(tree, str(folder_id))
        base_children = base_node.setdefault("children", []) if base_node is not None else tree

    for path in wanted:
        cur = base_children
        parent_id = folder_id
        key = ()
        for nm in path:
            if not nm:
                continue
            key = key + (nm,)
            node = find(cur, nm)
            if node is None:
                if dry_run:
                    created.append("/".join(key))
                    cur = []
                    continue
                r = folder_create(lib, nm, parent_id=parent_id, journal_dir=journal_dir,
                                  force=force, emulate_backup=emulate_backup)
                nid = r["result"]["id"]
                created.append("/".join(key))
                node = {"id": nid, "name": nm, "children": []}
                cur.append(node)
            parent_id = node.get("id")
            mapping[key] = str(node.get("id"))
            cur = node.setdefault("children", [])
    return mapping, created


def _as_list(v) -> list:
    """folders/tags 这类字段该是数组；脏数据里可能是字符串，
    直接迭代会把 "a/b" 拆成 'a','/','b' 三个假 id。"""
    if isinstance(v, (list, tuple)):
        return list(v)
    if isinstance(v, str):
        return [v] if v.strip() else []
    return []


def import_pack(lib, pack, folder_id: str | None = None, tags=None,
                journal_dir: Path | None = None, force: bool = False,
                move: bool = False, dry_run: bool = False,
                emulate_backup: bool = True) -> dict:
    """把 Eagle 导出的图包导入库。

    保留：tags / folders（按名称重建文件树）/ star / url / annotation / btime / mtime
    / 原尺寸 / 调色板。原文件复制进 images/<新id>.info/，缩略图不落库
    （由 ThumbProvider 按需生成，标 noThumbnail）。

    返回 {imported, ids, skipped, folders_created, notes, journal, kind, root}
    """
    lib = Path(lib).expanduser().resolve()
    scan = scan_pack(pack, extract_assets=not dry_run)
    items = scan["items"]
    extra_tags = [str(t).strip() for t in (tags or []) if str(t).strip()]

    wanted: list[list[str]] = []
    unnamed: list[str] = []
    for it in items:
        for fid in _as_list(it["meta"].get("folders")):
            path = scan["folder_names"].get(str(fid))
            if path:
                wanted.append([p for p in path if p])
            elif str(fid).strip():
                unnamed.append(str(fid).strip())
    # 去重但保序
    seen = set()
    uniq = []
    for p in wanted:
        k = tuple(p)
        if k not in seen:
            seen.add(k)
            uniq.append(p)

    notes = list(scan["notes"])
    if unnamed:
        notes.append("包里有 %d 个文件夹没有名称定义（导出包未带文件夹树），"
                     "这些条目改放 --folder 指定位置，未指定则放库根"
                     % len(set(unnamed)))

    try:
        if dry_run:
            return {"dry_run": True, "kind": scan["kind"], "items": len(items),
                    "with_tags": sum(1 for it in items if it["meta"].get("tags")),
                    "folders": ["/".join(p) for p in uniq],
                    "notes": notes, "root": str(scan["root"])}

        L = Library(lib)
        ensure_writable(lib, force=force)
        if folder_id and folder_id not in L.folder_nodes():
            raise ValueError(f"目标文件夹不存在：{folder_id}")

        mapping, folders_created = _target_folder_map(
            lib, folder_id, uniq, journal_dir, force, emulate_backup, False)

        jd = Path(journal_dir) if journal_dir else lib.parent / "m2-journal"
        jd.mkdir(parents=True, exist_ok=True)
        t = now_ms()
        j = Journal(jd / f"{ts_name()}-import-pack.json")
        j.backup(mtime_path(lib), lib)
        j.backup(lib / "metadata.json", lib, restorable=False)

        mtime = load_mtime(lib)
        used = set(L.items.keys())
        imported: list[str] = []
        skipped: list[dict] = []

        for it in items:
            src_meta = it["meta"]
            iid = new_id(used)
            used.add(iid)
            ext = str(src_meta.get("ext") or "").strip().lower()
            name = str(src_meta.get("name") or "").strip() or iid
            asset = it["asset"]
            if asset is None and ext:
                notes.append(f"{iid} 只有元数据没有原文件（ext={ext}，按在线书签导入）")

            # 库内文件名：照抄源包的 name.ext；名字非法（含 : / \ 等）时退回源文件名
            dest_name = None
            if asset is not None:
                try:
                    dest_name = clean_name(f"{name}.{ext}" if ext else asset.name)
                except Exception:
                    dest_name = asset.name

            # 源包里已有的尺寸 / 主色优先，缺了才在落盘时从文件算（ingest_one）
            dims = (_as_int(src_meta.get("width")), _as_int(src_meta.get("height")))
            palettes = (src_meta.get("palettes")
                        if isinstance(src_meta.get("palettes"), list) else [])

            fids = []
            for fid in _as_list(src_meta.get("folders")):
                path = scan["folder_names"].get(str(fid))
                if not path:
                    continue        # 没有文件夹定义就不拿 id 冒充文件夹名
                key = tuple([p for p in path if p])
                if key in mapping:
                    fids.append(mapping[key])
            if folder_id and not fids:
                fids = [folder_id]

            btime = _as_int(src_meta.get("btime"), t)
            overrides = {
                "btime": btime,
                "mtime": _as_int(src_meta.get("mtime"), btime),
                "tags": _merge_tags(src_meta.get("tags"), extra_tags),
                "url": str(src_meta.get("url") or ""),
                "annotation": str(src_meta.get("annotation") or ""),
                "folders": fids,
            }
            if src_meta.get("star") is not None:
                overrides["star"] = src_meta["star"]
            # 视频字段照抄源包（width/height 已在 dims 里；resolutionWidth /
            # resolutionHeight / duration 只在 new_meta 的视频分支里才写得出位置正确的
            # 字段顺序，所以不能塞进 overrides —— 那会挂到 JSON 最后）。
            video = None
            if format_key(ext) == "video":
                video = {}
                for k in ("width", "height", "resolutionWidth", "resolutionHeight"):
                    v = _as_int(src_meta.get(k))
                    if v:
                        video[k] = v
                if src_meta.get("duration"):
                    video["duration"] = src_meta["duration"]
                if not video:
                    video = None

            # 落盘骨架与 eagle_files.import_files 共用（eagle_asset.ingest_one）：
            # 建目录 → 登记日志 → 复制 → 写元数据（失败只清库内副本）
            # zip 包解出来的 src 在临时目录里：撤销时若按 adopt 搬回去，会落进一个
            # 已被删掉的临时目录。只有目录形态的包（src 是用户真实文件）才登记收编。
            r = ingest_one(lib, iid, j, mtime, t, src=asset, dest_name=dest_name,
                           move=move, adopt=not scan.get("tmp"), name=name, ext=ext, dims=dims,
                           palettes=palettes, overrides=overrides, video=video)
            if not r["ok"]:                   # 单条失败不毁整批
                skipped.append({"id": it["id"], "dir": str(it["dir"]),
                                "reason": r["reason"]})
                continue
            imported.append(iid)

        if imported:
            mtime["all"] = t
            atomic_write_json(mtime, mtime_path(lib))
        jp = j.save(lib, "import-pack", [f"images/{i}.info" for i in imported])

        return {"imported": len(imported), "ids": imported, "skipped": skipped,
                "folders_created": folders_created, "notes": notes, "journal": str(jp),
                "kind": scan["kind"], "root": str(scan["root"]), "folder": folder_id}
    finally:
        tmp_dir = scan.get("tmp")
        if tmp_dir:
            shutil.rmtree(tmp_dir, ignore_errors=True)


def _merge_tags(src, extra) -> list[str]:
    out: list[str] = []
    def _as_seq(v):
        if v is None:
            return []
        if isinstance(v, str):
            return [v]
        if isinstance(v, (list, tuple, set)):
            return list(v)
        return [v]
    for t in _as_seq(src) + _as_seq(extra):
        s = str(t).strip()
        if s and s not in out:
            out.append(s)
    return out


# --------------------------------------------------------------------------
# 打包写出（.eaglepack）——import_pack 的逆操作
# --------------------------------------------------------------------------
# 布局与 import_pack 认的形态 1 一致：
#   metadata.json                        库头：folders / smartFolders（文件夹归属靠它还原）
#   pack.json                            {"images": [条目元数据 …]}
#   <id>.info/metadata.json              每条目元数据（与 pack.json 那份同源）
#   <id>.info/<name>.<ext>               原文件
#   <id>.info/<name>_thumbnail.png       库里已有的缩略图（有就带上，包才自包含）
# 于是「导出 → 再导入」是本模块自己就能读回来的往返，也是 Eagle 导出包的一种已知形态。
# 库内全程只读：目标包必须落在库外（make_pack 会显式拒绝写进库内）。

EXPORT_DEFAULT_LIMIT = 20000     # 一次导出的条目上限（与 /api/items 的 FULL 同量级）
HEADER_KEYS = ("folders", "smartFolders", "foldersOrder", "tagsGroups",
               "quickAccess", "creationTime", "modificationTime")


def pack_meta(meta: dict) -> dict:
    """库条目元数据 → 包里那份：只去掉库对象上挂的私有派生字段（_ 开头）。"""
    return {k: v for k, v in meta.items() if not k.startswith("_")}


def pack_header(lib) -> dict:
    """包里的库头：只保留「恢复文件夹归属」需要的字段 + 来源信息。

    刻意不写 id 字段：classify() 见顶层有字符串 id 就判成「条目元数据」，库头一旦带
    id 就会被当成一个条目导进来（真 Eagle 库的 metadata.json 顶层也没有 id —— 怨那.library
    的顶层键只有 applicationVersion / folders / modificationTime / quickAccess /
    smartFolders / tagsGroups）。也不整份照抄：那份里可能有 orderedList 这类大数组，
    而 classify() 见到 images 数组就会把这份文件判成 pack 清单。
    """
    raw = {}
    mp = Path(lib.path) / "metadata.json"
    if mp.is_file():
        try:
            obj = jload(mp)
            if isinstance(obj, dict):
                raw = obj
        except Exception:
            raw = {}
    hdr = {"name": str(raw.get("name") or lib.name),
           "applicationVersion": raw.get("applicationVersion") or lib.app_version}
    for k in HEADER_KEYS:
        if k in raw:
            hdr[k] = raw[k]
    hdr.setdefault("folders", [])
    return hdr


def plan_export(lib, ids=None, thumbs=True, limit=EXPORT_DEFAULT_LIMIT) -> dict:
    """算出「要写进包的条目」（只读库、不写盘）。

    返回 {header, entries:[{id, meta, asset, thumb}], skipped, notes}。
    调用方应在库读锁内调用它、再出锁写 zip —— 整库打包要几十秒，不该占着库锁。
    """
    notes: list[str] = []
    skipped: list[dict] = []
    order = [str(x) for x in (ids if ids is not None else lib.order)]
    if len(order) > limit:
        raise ValueError(f"一次最多导出 {limit} 条（给了 {len(order)} 条）")
    entries = []
    for iid in order:
        m = lib.items.get(iid)
        if not isinstance(m, dict):
            skipped.append({"id": iid, "reason": "条目不存在"})
            continue
        if m.get("isDeleted"):
            skipped.append({"id": iid, "reason": "在回收站里"})
            continue
        asset = m.get("_original") or None
        thumb = m.get("_thumb") or None
        if asset is None and m.get("ext"):
            notes.append(f"{iid} 原文件不在磁盘上（缺失文件），只导出元数据")
        entries.append({"id": iid, "meta": pack_meta(m),
                        "asset": Path(asset) if asset else None,
                        "thumb": Path(thumb) if (thumbs and thumb) else None})
    return {"header": pack_header(lib), "entries": entries,
            "skipped": skipped, "notes": notes}


def write_pack(out, plan) -> dict:
    """把 plan_export 的结果写成 zip：先写临时文件再原子替换，不会留下半截包。"""
    out = Path(out).expanduser()
    if out.suffix.lower() not in ZIP_SUFFIXES:
        out = out.with_name(out.name + ".eaglepack")
    out.parent.mkdir(parents=True, exist_ok=True)
    tmp = out.with_name(".%s.tmp-%d-%s" % (out.name, os.getpid(), os.urandom(4).hex()))
    entries = plan["entries"]
    metas = [e["meta"] for e in entries]
    dumped = json.dumps({"images": metas}, ensure_ascii=False, indent=1)
    files = 0
    try:
        with zipfile.ZipFile(tmp, "w") as z:
            # JSON 压缩、媒体原样存：图片/视频再压一遍只是白烧 CPU（本来已是压缩格式）。
            z.writestr("metadata.json", json.dumps(plan["header"], ensure_ascii=False, indent=1),
                       compress_type=zipfile.ZIP_DEFLATED)
            z.writestr("pack.json", dumped, compress_type=zipfile.ZIP_DEFLATED)
            for e in entries:
                d = f"{e['id']}.info"
                z.writestr(f"{d}/metadata.json",
                           json.dumps(e["meta"], ensure_ascii=False, indent=1),
                           compress_type=zipfile.ZIP_DEFLATED)
                for p in (e["asset"], e["thumb"]):
                    if p is None or not p.is_file():
                        continue
                    z.write(p, f"{d}/{p.name}", compress_type=zipfile.ZIP_STORED)
                    files += 1
        os.replace(tmp, out)
    except Exception:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise
    return {"path": str(out), "name": out.name, "count": len(metas),
            "files": files, "bytes": out.stat().st_size}


def make_pack(lib, out, ids=None, thumbs=True, limit=EXPORT_DEFAULT_LIMIT,
              lock=None) -> dict:
    """把库里的条目导成一个 .eaglepack（只读库；包必须落在库外）。

    ids=None = 整库存活条目。lock 是「库读锁」工厂（可调用对象 → 上下文管理器）：
    读库状态在锁内、写 zip 在锁外。返回 {path, name, count, files, bytes, skipped, notes}。
    """
    lib_path = Path(lib.path).expanduser().resolve()
    target = Path(out).expanduser()
    if target.suffix.lower() not in ZIP_SUFFIXES:
        target = target.with_name(target.name + ".eaglepack")
    target = target.resolve()
    if target == lib_path or lib_path in target.parents:
        raise ValueError(f"导出包不能写进库内（库内只读）：{target}")
    ctx = lock() if lock is not None else contextlib.nullcontext()
    with ctx:
        plan = plan_export(lib, ids=ids, thumbs=thumbs, limit=limit)
    r = write_pack(target, plan)
    r["skipped"] = plan["skipped"]
    r["notes"] = plan["notes"]
    return r


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------

def _main(argv: list[str]) -> int:
    import argparse
    ap = argparse.ArgumentParser(prog="eagle_pack", description="导入 Eagle 导出的图包")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("scan", help="只看包里有什么")
    p.add_argument("pack")

    p = sub.add_parser("import", help="导入图包")
    p.add_argument("library")
    p.add_argument("pack")
    p.add_argument("--folder", default=None, help="挂到这个文件夹下")
    p.add_argument("--tags", default="", help="额外标签，逗号分隔")
    p.add_argument("--move", action="store_true")
    p.add_argument("--commit", action="store_true")
    p.add_argument("--force", action="store_true")

    p = sub.add_parser("export", help="把库里的条目打成 .eaglepack（库内只读）")
    p.add_argument("library")
    p.add_argument("out", help="输出的包路径（库外；省略扩展名时补 .eaglepack）")
    p.add_argument("--ids", default="", help="只导出这些 id，逗号分隔；省略 = 整库")
    p.add_argument("--no-thumbs", action="store_true", help="不把库内已有的缩略图带进包")

    a = ap.parse_args(argv)

    if a.cmd == "scan":
        s = scan_pack(a.pack)
        try:
            print(f"包形态：{s['kind']}  根：{s['root']}")
            print(f"条目 {len(s['items'])} 个，文件夹定义 {len(s['folder_names'])} 个")
            for it in s["items"][:20]:
                m = it["meta"]
                print(f"  {it['id']}  {m.get('name')}.{m.get('ext') or ''}  "
                      f"tags={m.get('tags') or []}  folders={m.get('folders') or []}  "
                      f"asset={'有' if it['asset'] else '无'}")
            for n in s["notes"][:10]:
                print(f"  ! {n}")
            return 0
        finally:
            # scan_pack 对 zip 会解到 %TEMP%/eaglepack-*：只 scan 也必须清掉
            tmp = s.get("tmp")
            if tmp:
                shutil.rmtree(tmp, ignore_errors=True)

    if a.cmd == "import":
        tags = [t for t in (a.tags or "").split(",") if t.strip()]
        if not a.commit:
            d = import_pack(a.library, a.pack, folder_id=a.folder, tags=tags, dry_run=True)
            print(f"[dry-run] {d['kind']} · {d['items']} 条目（{d['with_tags']} 个带标签）")
            for f in d["folders"][:30]:
                print(f"  文件夹 → {f}")
            for n in d["notes"][:10]:
                print(f"  ! {n}")
            print("加 --commit 才真正写入")
            return 0
        r = import_pack(a.library, a.pack, folder_id=a.folder, tags=tags,
                        move=a.move, force=a.force)
        print(f"导入 {r['imported']} 条，跳过 {len(r['skipped'])} 条，"
              f"新建文件夹 {len(r['folders_created'])} 个")
        for n in r["notes"][:10]:
            print(f"  ! {n}")
        for s in r["skipped"][:10]:
            print(f"  跳过 {s['id']}：{s['reason']}")
        print(f"日志：{r['journal']}")
        return 0

    if a.cmd == "export":
        L = Library(Path(a.library).expanduser())
        ids = [s.strip() for s in (a.ids or "").split(",") if s.strip()] or None
        r = make_pack(L, a.out, ids=ids, thumbs=not a.no_thumbs)
        print(f"导出 {r['count']} 条（含 {r['files']} 个媒体文件）→ {r['path']}"
              f"（{r['bytes']} 字节）")
        for n in r["notes"][:10]:
            print(f"  ! {n}")
        for s in r["skipped"][:10]:
            print(f"  跳过 {s['id']}：{s['reason']}")
        return 0

    return 2


if __name__ == "__main__":
    import sys
    raise SystemExit(_main(sys.argv[1:]))
