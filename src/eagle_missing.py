#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_missing —— 缺失文件重定位（方案 §3.1 3.1.6 / 差距文档 P1）

条目的原图被外部删掉或挪走后，条目本身还在（metadata.json 里的 name / ext 还在），
只是 images/<id>.info/<name>.<ext> 不存在了 —— eagle_library.load_item 把这种情况
标成 _original=None，brief() 里 missing=true，GET /api/missing 会把它列出来。

本模块把用户指过来的库外文件**复制**回这个位置：复制完 missing 自然消失，原文件
原地保留（不删、不移动），撤销时删掉库内这份副本。

边界（沿用 eagle_fsops 的四条）
    1. 独立模块，不复用 /api/item/update 的写守卫链，自己 ensure_writable；
    2. 源路径必须由调用方显式给出，没有默认值；
    3. 非破坏性：只复制，不动源文件；
    4. 目标位置不是参数：从条目元数据推出 images/<id>.info/<name>.<ext>，
       调用方没法把文件写到库内任意位置。

与 Eagle 的差别：Eagle 的重定位是界面里选文件后原地换掉引用；这里没有「引用」可换
（原图路径就是 id + name 推出来的），所以「重定位」只能是把文件放回那个位置。
"""

from __future__ import annotations

import os
import shutil
from pathlib import Path

from eagle_asset import clean_name, image_dims, load_mtime, mtime_path
from eagle_core import atomic_write_json, load_item, now_ms, ts_name
from eagle_meta_tx import OP_MISSING_RELINK, op_result
from eagle_types import format_key
from eagle_video import probe as video_probe
from eagle_write import Journal, ensure_writable


class MissingError(RuntimeError):
    """重定位失败（参数不对 / 条目不该重定位 / 源文件不合法）。

    code 是给前端判错用的稳定串，message 直接给用户看。
    """

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def target_of(m: dict) -> Path | None:
    """条目原图**应该**在的位置（不看它现在在不在）。

    与 eagle_library.load_item 的派生规则同一套：images/<id>.info/<name>.<ext>。
    条目没有 ext（在线书签条目）时返回 None —— 那种条目本来就没有原文件。
    """
    d = m.get("_dir")
    ext = (m.get("ext") or "").lower()
    if d is None or not ext or "/" in ext or "\\" in ext or ".." in ext:
        return None
    raw_name = str(m.get("name") or "")
    try:
        safe_name = clean_name(raw_name)
    except ValueError:
        safe_name = "".join("_" if c in '<>:"/\\|?*' or ord(c) < 32 else c for c in raw_name).strip().rstrip(" .")
        if not safe_name or safe_name in (".", ".."):
            return None
    d_path = Path(d)
    cand = d_path / ("%s.%s" % (safe_name, ext))
    try:
        cand.resolve().relative_to(d_path.resolve())
    except ValueError:
        return None
    return cand


def relink(lib, item_id, src_path, journal_dir=None, force: bool = False) -> dict:
    """把 src_path 复制回条目 item_id 原本的原图位置。返回形状见 RESULT_KEYS。

    失败一律抛 MissingError（参数/状态问题）或 WriteRefused（守卫拒绝），
    不留下半截文件：复制先写同目录临时文件，再 os.replace 换名。
    """
    lib = Path(lib).expanduser().resolve()
    iid = str(item_id or "").strip()
    if not iid:
        raise MissingError("id_required", "缺少条目 id")
    raw = str(src_path or "").strip()
    if not raw:
        raise MissingError("path_required", "请选择要重新定位的文件")
    src = Path(raw).expanduser()
    if not src.exists():
        raise MissingError("src_not_found", "文件不存在：%s" % src)
    if not src.is_file():
        raise MissingError("src_not_file", "不是文件：%s" % src)

    ensure_writable(lib, force=force)

    m = load_item(lib, iid)
    if not m:
        raise MissingError("item_not_found", "条目不存在：%s" % iid)
    target = target_of(m)
    if target is None:
        raise MissingError("no_original", "这个条目本来就没有原文件（在线条目）")
    if m.get("_original"):
        raise MissingError("not_missing", "原文件已经在：%s" % m["_original"])

    d = Path(m["_dir"])
    meta_path = d / "metadata.json"
    mp = mtime_path(lib)

    jdir = Path(journal_dir) if journal_dir else (lib.parent / "m2-journal")
    jdir.mkdir(parents=True, exist_ok=True)
    journal = Journal(jdir / ("%s-%s.json" % (ts_name(), OP_MISSING_RELINK)))
    # 目标文件写前不存在 → backup() 把它记进 created，撤销时删掉它；
    # 同时备份条目 metadata.json 与库级 mtime.json，保证更新尺寸/mtime 后仍可精确回滚。
    journal.backup(target, lib)
    journal.backup(meta_path, lib)
    if mp.is_file():
        journal.backup(mp, lib)
    rel = str(target.relative_to(lib)).replace("\\", "/")
    meta_rel = str(meta_path.relative_to(lib)).replace("\\", "/")
    planned = [rel, meta_rel] + (["mtime.json"] if mp.is_file() else [])
    journal.save(lib, OP_MISSING_RELINK, planned, state="pending")

    tmp = target.with_name(f".{target.name}.relink-{os.getpid()}-{os.urandom(4).hex()}")
    try:
        shutil.copy2(str(src), str(tmp))     # copy2 保留 mtime，与导入同一套
        os.replace(str(tmp), str(target))
    except Exception:
        try:
            tmp.unlink()
        except OSError:
            pass
        raise

    t = now_ms()
    st = target.stat()
    obj = {k: v for k, v in m.items() if not k.startswith("_")}
    obj["size"] = st.st_size
    obj["mtime"] = int(st.st_mtime * 1000)
    obj["modificationTime"] = t
    obj["lastModified"] = t
    ext = (m.get("ext") or "").lower()
    if format_key(ext) == "video":
        vp = video_probe(target)
        if vp.get("width") and vp.get("height"):
            obj["width"] = int(vp["width"])
            obj["height"] = int(vp["height"])
            obj["resolutionWidth"] = int(vp.get("resolutionWidth") or vp["width"])
            obj["resolutionHeight"] = int(vp.get("resolutionHeight") or vp["height"])
        if vp.get("duration"):
            obj["duration"] = round(float(vp["duration"]), 6)
    else:
        w, h = image_dims(target)
        if w > 0 and h > 0:
            obj["width"] = w
            obj["height"] = h
            obj.pop("noPreview", None)
    atomic_write_json(obj, meta_path)
    if mp.is_file():
        mtime = load_mtime(lib)
        mtime[iid] = t
        mtime["all"] = t
        atomic_write_json(mtime, mp)

    jp = journal.save(lib, OP_MISSING_RELINK, planned, state="committed")

    return op_result(updated=1, journal=str(jp), touched=planned,
                     notes=["已把 %s 复制进库；原文件仍在 %s" % (src.name, src.parent)],
                     ids=[iid],
                     result={"id": iid, "src": str(src), "path": str(target),
                             "name": target.name, "bytes": st.st_size})
