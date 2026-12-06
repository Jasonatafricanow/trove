#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_export —— 库外导出变换（格式 / 尺寸上限 / 质量）

只读库内原文件，产物一律写进用户显式给出的**库外**目录：不建 journal、不改库索引、
不改库内任何字节，也永不覆盖已有文件（重名自动让位加 -1 / -2 后缀）。因此这里没有
undo —— 库内零改动，撤销就是删掉导出的产物（与 eagle_fsops 的「库外通道」同一口径）。

两条硬约束：

1. 计划与字节搬运只用标准库；真正的格式转换 / 缩放用 PIL，**可选导入**（照
   eagle_thumb.py 的 Pillow 先例，缺失即降级，不新增安装步骤）。缺 PIL 时：
   format=original 且不设 max_size → 字节复制照旧可用；需要转换 / 缩放则显式报错，
   不静默降级成错误格式。
2. out_dir 必须落在被操作的库之外（与 eagle_write._in_lib 同口径的路径判据）：
   空 / 相对 / 无盘符 / 盘符根 / 不存在的目录一律拒绝。

dry_run 默认：export_plan() 与 preview_export() 只算计划（条数、目标文件名、预计体积），
零写盘；export_transform() 真跑，并要求显式 force=True。

已知限制：多帧图（GIF / 动态 WebP）只导出第一帧；预计体积是按像素与质量的粗估，
写盘前的真实体积以实际产物为准。
"""
from __future__ import annotations

from concurrent.futures import ThreadPoolExecutor
import io
import os
import shutil
from pathlib import Path

from eagle_core import load_item

_FORMATS = ("original", "jpeg", "png", "webp")
_EXT_OF = {"jpeg": "jpg", "png": "png", "webp": "webp"}
_QUALITY_DEFAULT = {"jpeg": 88, "webp": 86}
_PIL_FORMATS = {"jpeg": "JPEG", "png": "PNG", "webp": "WEBP"}
_RECODABLE = ("JPEG", "PNG", "WEBP", "BMP", "TIFF", "GIF")
_ILLEGAL = '<>:"/\\|?*'
_MAX_SUFFIX = 200


def _load_pil():
    """PIL 可选导入：缺失返回 None，由调用方决定降级还是显式报错。"""
    try:
        from PIL import Image
    except Exception:
        return None
    return Image


def _id_list(ids) -> list:
    """条目 id 列表：容忍 "a,b" 串、去重保序。"""
    if isinstance(ids, str):
        parts = [p.strip() for p in ids.replace(";", ",").split(",")]
    elif isinstance(ids, (list, tuple)):
        parts = [str(p).strip() for p in ids]
    else:
        parts = []
    out, seen = [], set()
    for p in parts:
        if p and p not in seen:
            seen.add(p)
            out.append(p)
    return out


def _safe_name(name, iid: str) -> str:
    """只替换 Windows 非法字符 / 去尾部点空格；Unicode 形态由 eagle_library 负责。"""
    s = "".join(("_" if (c in _ILLEGAL or ord(c) < 32) else c) for c in str(name or ""))
    s = s.strip().rstrip(". ")
    return s or iid


def _fmt_size(n) -> str:
    f = float(n or 0)
    for unit in ("B", "KB", "MB", "GB"):
        if f < 1024 or unit == "GB":
            return ("%d B" % int(f)) if unit == "B" else ("%.1f %s" % (f, unit))
        f /= 1024.0
    return "%d B" % int(n or 0)


def _path_key(p) -> str:
    """路径归一化：委托 eagle_platform.norm_path（realpath + NFC + 卷大小写）。"""
    from eagle_platform import norm_path
    return norm_path(p)


def _check_out_dir(lib: Path, out_dir) -> Path:
    """库外目录判据（与 eagle_write._in_lib 同口径）：库内 / 相对 / 根目录 / 不存在都拒绝。"""
    if out_dir is None or not str(out_dir).strip():
        raise ValueError("export.transform：out_dir 不能为空（必须是库外已存在的绝对路径）")
    raw = str(out_dir).strip()
    p = Path(raw).expanduser()
    if not p.is_absolute():
        raise ValueError("export.transform：out_dir 必须是绝对路径（收到 %r）" % raw)
    ap = p.resolve()
    if ap.parent == ap:
        raise ValueError("export.transform：out_dir 不能是根目录（收到 %r）" % raw)
    try:
        Path(_path_key(ap)).relative_to(Path(_path_key(lib)))
    except ValueError:
        pass
    else:
        raise ValueError("export.transform：out_dir 在库内，拒绝（%s）" % raw)
    if not ap.is_dir():
        raise ValueError("export.transform：out_dir 必须是已存在的目录（%s）" % raw)
    return ap


def _check_opts(fmt, max_size, quality) -> str:
    f = str(fmt or "original").strip().lower()
    if f not in _FORMATS:
        raise ValueError("export.transform：format 只支持 %s（收到 %r）" % (" / ".join(_FORMATS), fmt))
    if max_size is not None and (isinstance(max_size, bool) or not isinstance(max_size, int) or max_size <= 0):
        raise ValueError("export.transform：max_size 必须是正整数或 None（收到 %r）" % (max_size,))
    if quality is not None and (isinstance(quality, bool) or not isinstance(quality, int) or not 1 <= quality <= 100):
        raise ValueError("export.transform：quality 必须是 1..100 的整数或 None（收到 %r）" % (quality,))
    return f


def _fit(w: int, h: int, max_size):
    """等比缩放到最长边不超过 max_size（不放大）。"""
    if not max_size or max(w, h) <= max_size:
        return w, h
    s = max_size / float(max(w, h))
    return max(1, int(round(w * s))), max(1, int(round(h * s)))


def _estimate(w: int, h: int, fmt: str, quality) -> int:
    """粗估产物体积：只用于预览给数量级，不代表真实字节数。"""
    if fmt == "png":
        return max(4096, int(w * h * 1.1))
    if fmt == "webp":
        return max(2048, int(w * h * 0.30 * float(quality or _QUALITY_DEFAULT["webp"]) / 86.0))
    if fmt == "jpeg":
        return max(2048, int(w * h * 0.40 * float(quality or _QUALITY_DEFAULT["jpeg"]) / 88.0))
    return max(2048, int(w * h * 1.2))


def _free_name(out: Path, base: str, taken: set) -> str:
    """目标文件名：与已有文件或本批已占用的名字冲突时加 -1 / -2 后缀，绝不覆盖。"""
    stem, dot, ext = base.rpartition(".")
    if not dot:
        stem, ext = base, ""
    cand, n = base, 0
    while cand.lower() in taken or (out / cand).exists():
        n += 1
        if n > _MAX_SUFFIX:
            raise ValueError("export.transform：目标目录里同名文件太多（%s）" % base)
        cand = "%s-%d%s" % (stem, n, ("." + ext) if dot else "")
    return cand


def export_plan(lib: Path, ids=None, out_dir=None, format: str = "original", max_size=None,
                quality=None, journal_dir=None, force: bool = False,
                emulate_backup: bool = True) -> dict:
    """只读计划：校验参数 + 逐条算目标文件名 / 是否重新编码 / 预计体积。零写盘。

    journal_dir / force / emulate_backup 只为与 _W 公共参数同形，导出不写库、不建 journal，
    这三个参数在这里不参与任何写盘决策（force 只在 export_transform 里表示「已确认」）。
    返回 {out_dir, format, max_size, quality, count, items, missing, skipped, total_est,
    targets, notes, need_pil}。
    """
    lib = Path(lib)
    out = _check_out_dir(lib, out_dir)
    fmt = _check_opts(format, max_size, quality)
    want = _id_list(ids)
    if not want:
        raise ValueError("export.transform：ids 不能为空")
    need_pil = fmt != "original" or max_size is not None
    Image = _load_pil()
    if need_pil and Image is None:
        raise ValueError("export.transform：转换格式 / 缩放需要 Pillow，当前环境没有可导入的 PIL；"
                         "缺依赖时只能用 format=original 且不设 max_size 做字节复制")
    q = quality if quality is not None else _QUALITY_DEFAULT.get(fmt)
    items, missing, taken, notes = [], [], set(), []
    for iid in sorted(want):
        m = load_item(lib, iid)
        if m is None:
            raise ValueError("export.transform：条目不在本库（%s）" % iid)
        name = _safe_name(m.get("name"), iid)
        src = Path(str(m.get("_original") or ""))
        ext = str(m.get("ext") or "").strip().lower()
        row = {"id": iid, "name": name, "src": str(src), "ext": ext,
               "size": int(m.get("size") or 0), "exists": src.is_file(),
               "is_deleted": bool(m.get("isDeleted")), "transform": False,
               "mode": fmt if fmt != "original" else (ext or "bin"),
               "target": "", "src_w": None, "src_h": None, "dst_w": None, "dst_h": None,
               "est_bytes": 0}
        if not row["exists"]:
            missing.append(iid)
            items.append(row)
            continue
        if need_pil:
            try:
                from PIL import ImageOps
                with Image.open(src) as im:
                    im = ImageOps.exif_transpose(im)
                    row["src_w"], row["src_h"] = int(im.size[0]), int(im.size[1])
            except Exception as e:
                raise ValueError("export.transform：读不出图片尺寸（%s）：%s: %s"
                                 % (iid, type(e).__name__, e))
            row["dst_w"], row["dst_h"] = _fit(row["src_w"], row["src_h"], max_size)
            row["transform"] = True
            row["est_bytes"] = _estimate(row["dst_w"], row["dst_h"], fmt, q)
        else:
            row["est_bytes"] = row["size"]
        dst_ext = _EXT_OF.get(fmt) if fmt != "original" else (ext or "bin")
        row["target"] = _free_name(out, "%s.%s" % (name, dst_ext), taken)
        taken.add(row["target"].lower())
        items.append(row)
    if missing:
        notes.append("%d 条源文件不在原位，导出时跳过" % len(missing))
    if not need_pil:
        notes.append("原样字节复制：不重新编码，也不改库内字节")
    if quality is not None and fmt == "png":
        notes.append("PNG 无损，quality 被忽略")
    if quality is not None and not need_pil:
        notes.append("quality 只在重新编码（指定 format 或设 max_size）时有意义")
    if any(r["is_deleted"] for r in items):
        notes.append("含已进回收站的条目：原文件若已离开原位会跳过")
    return {"out_dir": str(out), "format": fmt, "max_size": max_size, "quality": q,
            "count": len(items), "items": items, "missing": missing,
            "skipped": list(missing), "total_est": sum(r["est_bytes"] for r in items),
            "targets": [r["target"] for r in items if r["target"]],
            "notes": notes, "need_pil": need_pil}


def preview_export(lib: Path, ids=None, out_dir=None, format: str = "original", max_size=None,
                   quality=None, journal_dir=None, force: bool = False,
                   emulate_backup: bool = True) -> list:
    """dry_run 预览行（中文，逐条列出目标文件名与预计体积）。零写盘。"""
    p = export_plan(lib, ids=ids, out_dir=out_dir, format=format, max_size=max_size,
                    quality=quality, journal_dir=journal_dir, force=force,
                    emulate_backup=emulate_backup)
    head = "导出 %d 条到 %s（格式 %s" % (p["count"], p["out_dir"], p["format"])
    if p["max_size"]:
        head += "，最长边上限 %dpx" % p["max_size"]
    if p["quality"] is not None and p["format"] in ("jpeg", "webp"):
        head += "，质量 %d" % p["quality"]
    lines = [head + "）"]
    for r in p["items"]:
        if not r["target"]:
            lines.append("%s「%s」源文件不在原位，跳过（%s）" % (r["id"], r["name"], r["src"]))
        elif r["transform"]:
            lines.append("%s「%s」→ %s（缩放 %d×%d → %d×%d，约 %s）"
                         % (r["id"], r["name"], r["target"], r["src_w"], r["src_h"],
                            r["dst_w"], r["dst_h"], _fmt_size(r["est_bytes"])))
        else:
            lines.append("%s「%s」→ %s（原样复制 %s）"
                         % (r["id"], r["name"], r["target"], _fmt_size(r["size"])))
    lines.append("预计总量约 %s（估算，实际以写盘为准）" % _fmt_size(p["total_est"]))
    lines.extend(p["notes"])
    return lines


def _render(src: Path, fmt: str, max_size, quality):
    """PIL 转换 / 缩放，返回 (bytes, (w, h), (tw, th))。缺 PIL 显式报错。"""
    Image = _load_pil()
    if Image is None:
        raise ValueError("需要 Pillow 才能转换格式 / 缩放，当前环境没有可导入的 PIL")
    from PIL import ImageOps
    with Image.open(src) as im:
        orig_fmt = (im.format or "").upper()
        im = ImageOps.exif_transpose(im)
        w, h = int(im.size[0]), int(im.size[1])
        tw, th = _fit(w, h, max_size)
        out_fmt = _PIL_FORMATS.get(fmt) or orig_fmt
        if out_fmt not in _RECODABLE:
            raise ValueError("原格式 %s 不支持重新编码，请显式指定 format" % (im.format or "?"))
        im2 = im.resize((tw, th), Image.LANCZOS) if (tw != w or th != h) else im
        if out_fmt == "JPEG":
            if im2.mode not in ("RGB", "L"):
                im2 = im2.convert("RGB")
        elif out_fmt == "WEBP":
            if im2.mode not in ("RGB", "RGBA", "L", "LA"):
                im2 = im2.convert("RGBA")
        elif out_fmt == "PNG":
            if im2.mode not in ("1", "L", "LA", "P", "RGB", "RGBA", "I", "I;16"):
                im2 = im2.convert("RGBA")
        buf = io.BytesIO()
        kw = {}
        if out_fmt in ("JPEG", "WEBP"):
            kw["quality"] = int(quality or _QUALITY_DEFAULT.get(fmt) or 88)
        if out_fmt == "JPEG":
            kw["optimize"] = True
        if out_fmt == "WEBP":
            kw["method"] = 4
        im2.save(buf, format=out_fmt, **kw)
    return buf.getvalue(), (w, h), (tw, th)


def _open_new(out: Path, base: str):
    """独占创建新文件：已存在就让位加后缀，绝不覆盖；返回 (fd, 目标Path)。"""
    cand, n = base, 0
    while True:
        p = out / cand
        try:
            fd = os.open(str(p), os.O_CREAT | os.O_EXCL | os.O_WRONLY | getattr(os, "O_BINARY", 0), 0o644)
        except FileExistsError:
            n += 1
            if n > _MAX_SUFFIX:
                raise ValueError("export.transform：目标目录里同名文件太多（%s）" % base)
            stem, dot, ext = base.rpartition(".")
            cand = "%s-%d%s" % (stem, n, ("." + ext) if dot else "")
            continue
        return fd, p


def _write_new(out: Path, base: str, data: bytes) -> Path:
    fd, p = _open_new(out, base)
    with os.fdopen(fd, "wb") as fh:
        fh.write(data)
    return p


def _copy_new(out: Path, base: str, src: Path) -> tuple[Path, int]:
    """分块流式复制原文件到 out（不整文件读入内存），返回 (目标Path, 字节数)。"""
    fd, p = _open_new(out, base)
    with src.open("rb") as sf, os.fdopen(fd, "wb") as df:
        shutil.copyfileobj(sf, df, 1 << 20)
    return p, p.stat().st_size


def export_transform(lib: Path, ids=None, out_dir=None, format: str = "original", max_size=None,
                     quality=None, journal_dir=None, force: bool = False,
                     emulate_backup: bool = True) -> dict:
    """真跑：把原文件字节复制 / 重新编码写进库外目录；force 不是 True 就拒绝。

    这里不写库、不建 journal、不改库内字节；force 只表示「用户已确认真写产物」，
    与 _W 里那个「跳过 Eagle 占用守卫」的 force 不同义（导出本来就不需要那个守卫）。
    返回 {exported, failed, skipped, bytes, out_dir, files, errors, notes}。
    """
    plan = export_plan(lib, ids=ids, out_dir=out_dir, format=format, max_size=max_size,
                       quality=quality, journal_dir=journal_dir, force=force,
                       emulate_backup=emulate_backup)
    if force is not True:
        raise ValueError("export.transform：真跑需要显式 force=True（默认 dry_run，先看计划再确认）")
    out = Path(plan["out_dir"])
    files, errors = [], []
    notes = list(plan["notes"])
    exported = failed = nbytes = 0
    todo = [r for r in plan["items"] if r["target"]]
    fmt, msz, qual = plan["format"], plan["max_size"], plan["quality"]
    xform_rows = [r for r in todo if r["transform"]]
    rendered: dict[str, tuple[object, object]] = {}
    if len(xform_rows) >= 4:
        def _job(row):
            try:
                return row["id"], _render(Path(row["src"]), fmt, msz, qual), None
            except Exception as exc:
                return row["id"], None, exc

        workers = max(2, min(4, os.cpu_count() or 2))
        with ThreadPoolExecutor(max_workers=workers) as pool:
            for iid, res, err in pool.map(_job, xform_rows):
                rendered[iid] = (res, err)

    for r in todo:
        try:
            if r["transform"]:
                if r["id"] in rendered:
                    res, err = rendered[r["id"]]
                    if err is not None:
                        raise err
                    data, (w, h), (tw, th) = res
                else:
                    data, (w, h), (tw, th) = _render(Path(r["src"]), fmt, msz, qual)
                target = _write_new(out, r["target"], data)
                sz = len(data)
            else:
                target, sz = _copy_new(out, r["target"], Path(r["src"]))
                w = h = tw = th = None
            nbytes += sz
            exported += 1
            files.append({"id": r["id"], "name": r["name"], "target": str(target),
                          "bytes": sz, "mode": fmt,
                          "src_w": r["src_w"] if w is None else w,
                          "src_h": r["src_h"] if h is None else h,
                          "dst_w": r["dst_w"] if tw is None else tw,
                          "dst_h": r["dst_h"] if th is None else th})
        except Exception as e:
            failed += 1
            errors.append({"id": r["id"], "reason": "%s: %s" % (type(e).__name__, e)})
    skipped = len(plan["missing"])
    if skipped:
        notes.append("%d 条源文件不在原位，已跳过" % skipped)
    if failed:
        notes.append("%d 条导出失败（见 errors）" % failed)
    return {"exported": exported, "failed": failed, "skipped": skipped, "bytes": nbytes,
            "out_dir": str(out), "files": files, "errors": errors, "notes": notes}
