#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_backup —— 库级快照与回滚（S4）。

**为什么存在**：批量操作（批量改标签、文件夹搬移、导入）目前只有 journal 的单次撤销。
日志一旦被消费、进程重启、或者用户中途又改了别的东西，库级配置就回不去了。
这里提供"任意时刻的整库级还原点"：操作前把库根的几个文件原样复制到**库外**，
恢复时逐字节写回并重校验 sha256 —— 拿得出"字节一致"的证明。

**覆盖范围（有意为之，不是遗漏）**：只覆盖库根的文件：
    metadata.json（库级配置 / 文件夹 / 智能文件夹）、tags.json、
    saved-filters.json、mtime.json
条目的 images/<id>.info/metadata.json **不在**范围内 —— 那是 journal 的活；
整库打包 1500+ 个条目既慢，也不是"配置回滚"要解决的问题。

**与 journal 的分工**：journal = 单次操作的撤销（条目级 + 库级，base64 存在日志里，
随日志被消费）；backup = 长期保留的还原点（库外目录，显式入口，不随操作消失）。

**与 eagle_snapshot.py 无关**：那个是 eagle-probe 的开发期快照/差分工具，不是备份。

**恢复前重校验**（历史事故教训：只校验一次，导致写落到真实库）：
    1. 目标路径仍存在、仍是库（metadata.json 在）
    2. 目标路径与快照里记的库路径一致（normcase 比较，Windows 大小写不敏感）
    3. 快照里每个文件的 sha256 与磁盘上的一致
三步全过才动库。另外恢复前自动再做一份"恢复前自动备份"，让恢复本身也能退回去。
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
from datetime import datetime
from pathlib import Path

from eagle_atomic import atomic_write_bytes, atomic_write_json
from eagle_platform import library_key, norm_path
from eagle_write import ensure_writable

# 库根参与快照的文件。顺序固定 → manifest 与测试都稳定。
LIB_FILES = ("metadata.json", "tags.json", "saved-filters.json", "mtime.json")
SNAP_VERSION = 1
# 快照 id：YYYYMMDD-HHMMSS（同一秒重复则加 -2、-3…）
SID_RE = re.compile(r"^[0-9]{8}-[0-9]{6}(-[0-9a-z]{1,8})?\Z")   # \Z 而非 $：$ 放行尾部换行
SAFETY_LABEL = "恢复前自动备份"


class BackupError(Exception):
    """带机器可读 code 的失败；handler 直接把 code 映射成 HTTP 状态码。"""

    def __init__(self, code: str, message: str) -> None:
        super().__init__(message)
        self.code = code
        self.message = message


def _norm(p) -> str:
    return norm_path(p)


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _lib_root_name(name) -> str | None:
    """manifest 里的文件名必须是库根下的普通文件名。

    拒绝空名、路径分隔符、盘符与上跳 —— 否则被改过的 manifest 能让 restore
    写到库外、或让 verify/delete 删掉库外文件。
    """
    n = str(name or "")
    if (not n or n in (".", "..") or n.startswith(("/", "\\"))
            or "/" in n or "\\" in n or (len(n) > 1 and n[1] == ":")):
        return None
    return n


def _slug(name: str) -> str:
    s = re.sub(r'[\\/:*?"<>|\s]+', "-", str(name).strip())
    return (s[:40].strip("-") or "library")


class BackupStore:
    """快照仓库。root=None 表示禁用（--no-backup），方法一律报 no_root / 返回空。

    布局（全在库外）：
        <root>/<库名>-<路径哈希>/<快照 id>/manifest.json
        <root>/<库名>-<路径哈希>/<快照 id>/files/<库根文件名>
    manifest.json **最后**落盘，所以它是"快照完整"的标记：半截快照没有 manifest，
    list() 会跳过，restore() 也拿不到它。
    """

    def __init__(self, root=None) -> None:
        self.root = Path(root).expanduser().resolve() if root else None

    # ---------------- 路径 ----------------

    def lib_key(self, lib) -> str:
        """库名 + 路径哈希。同一台机器上多个库互不干扰，重名库也不会撞。"""
        p = Path(lib).expanduser().resolve()
        h = library_key(p, length=8)
        return "%s-%s" % (_slug(p.name), h)

    def key_dir(self, lib) -> Path | None:
        return (self.root / self.lib_key(lib)) if self.root else None

    def _reserve_snap_dir(self, key_dir: Path) -> tuple[str, Path]:
        """用原子 os.mkdir 抢占唯一快照目录，消除并发 create() 之间的 TOCTOU 竞争。"""
        key_dir.mkdir(parents=True, exist_ok=True)
        base = datetime.now().strftime("%Y%m%d-%H%M%S")
        cands = [base] + [f"{base}-{i}" for i in range(2, 100)]
        for sid in cands:
            d = key_dir / sid
            try:
                os.mkdir(d)
                return sid, d
            except FileExistsError:
                continue
        raise BackupError("busy", "同一秒内快照过多，请稍后重试")

    def _new_sid(self, key_dir: Path) -> str:
        base = datetime.now().strftime("%Y%m%d-%H%M%S")
        if not (key_dir / base).exists():
            return base
        for i in range(2, 100):
            cand = "%s-%d" % (base, i)
            if not (key_dir / cand).exists():
                return cand
        raise BackupError("busy", "同一秒内快照过多，请稍后重试")

    def _snap_dir(self, lib, sid) -> Path:
        """定位快照目录。

        先查本库的 key 目录；找不到就**全仓按 id 找**（库被改名/搬走后 key 会变，
        旧快照不该因此凭空消失）。按 id 全局找是有意的：找到之后 restore 还会用
        manifest.library 重校验归属，属于别的库的快照会在这里被认领、随后被拒绝 ——
        这正是"恢复前重校验目标"要拦的情况，而不是让它在查找阶段就变成"不存在"。
        """
        if not self.root:
            raise BackupError("no_root", "未配置快照目录")
        sid = str(sid or "")
        if not SID_RE.fullmatch(sid):
            raise BackupError("bad_id", "非法快照 id")
        lib = Path(lib).expanduser().resolve()
        kd = (self.root / self.lib_key(lib)).resolve()
        d = (kd / sid).resolve()
        # sid 已过白名单（不含分隔符），这里再确认结果真的落在本库的快照目录下
        if str(d).startswith(str(kd) + os.sep) and d.is_dir():
            return d
        if self.root.is_dir():
            for other in sorted(self.root.iterdir()):
                cand = other / sid
                if other.is_dir() and cand.is_dir():
                    return cand
        raise BackupError("not_found", "快照不存在：%s" % sid)

    def _read_manifest(self, d: Path):
        try:
            m = json.loads((d / "manifest.json").read_text(encoding="utf-8"))
        except Exception:
            return None
        if not isinstance(m, dict) or not isinstance(m.get("files"), list):
            return None
        return m

    # ---------------- 读 ----------------

    def list(self, lib) -> list[dict]:
        """按时间倒序返回**本库**的快照 manifest（跳过没有 manifest 的半截目录）。

        除了本库 key 目录，还会看其它 key 目录里 library 指向本库的快照 —— 库改名/搬走
        之后旧还原点仍然列得出来，不会看着像丢了。
        """
        if not self.root or not self.root.is_dir():
            return []
        lib = Path(lib).expanduser().resolve()
        lib_norm = _norm(lib)
        kd_resolved = (self.root / self.lib_key(lib)).resolve()
        out = []
        try:
            with os.scandir(self.root) as parents:
                for parent in parents:
                    if not parent.is_dir():
                        continue
                    same_key = Path(parent.path).resolve() == kd_resolved
                    try:
                        with os.scandir(parent.path) as snaps:
                            for entry in snaps:
                                if not entry.is_dir():
                                    continue
                                m = self._read_manifest(Path(entry.path))
                                if not m:
                                    continue
                                if same_key or _norm(m.get("library")) == lib_norm:
                                    out.append(m)
                    except OSError:
                        continue
        except OSError:
            return []
        out.sort(key=lambda m: (str(m.get("time") or ""), str(m.get("id") or "")), reverse=True)
        return out

    def status(self, lib, snaps: list[dict] | None = None) -> dict:
        """snaps 可由调用方复用 list() 结果，避免 /api/snapshot/list 扫盘两遍。"""
        if snaps is None:
            snaps = self.list(lib)
        return {"ok": bool(self.root), "dir": str(self.root or ""),
                "key": self.lib_key(lib) if self.root else "",
                "count": len(snaps),
                "totalBytes": sum(int(s.get("total") or 0) for s in snaps),
                "latest": snaps[0] if snaps else None}

    def _verify_and_read(self, d: Path, m: dict) -> tuple[list[dict], list[tuple[str, bytes]]]:
        """一次性读取并校验快照内所有文件的 sha256，供 verify / restore 共用。"""
        bad: list[dict] = []
        blobs: list[tuple[str, bytes]] = []
        fdir = d / "files"
        for f in m.get("files") or []:
            name = str(f.get("name") or "")
            safe = _lib_root_name(name)
            if safe is None:
                bad.append({"name": name, "reason": "unsafe"})
                continue
            p = fdir / safe
            if not p.is_file():
                bad.append({"name": name, "reason": "missing"})
                continue
            data = p.read_bytes()
            if _sha256(data) != f.get("sha256"):
                bad.append({"name": name, "reason": "sha256"})
                continue
            blobs.append((safe, data))
        return bad, blobs

    def verify(self, lib, sid) -> dict:
        """重算快照里每个文件的 sha256，与 manifest 比对。不改任何东西。"""
        d = self._snap_dir(lib, sid)
        m = self._read_manifest(d)
        if not m:
            raise BackupError("corrupt", "快照缺少 manifest.json，无法校验")
        bad, _ = self._verify_and_read(d, m)
        return {"ok": not bad, "id": str(sid), "library": m.get("library"),
                "files": len(m.get("files") or []), "bad": bad}

    # ---------------- 写 ----------------

    def create(self, lib, label: str = "") -> dict:
        if not self.root:
            raise BackupError("no_root", "未配置快照目录")
        lib = Path(lib).expanduser().resolve()
        if not (lib / "metadata.json").is_file():
            raise BackupError("not_a_library", "不是 Eagle 库（缺少 metadata.json）：%s" % lib)
        # 快照目录必须在库外：落在库内会被扫描/备份自己，越滚越大
        if _norm(self.root) == _norm(lib) or _norm(self.root).startswith(_norm(lib) + os.sep):
            raise BackupError("root_inside_lib", "快照目录不能放在库内：%s" % self.root)
        kd = self.root / self.lib_key(lib)
        sid, d = self._reserve_snap_dir(kd)
        fdir = d / "files"
        files, missing = [], []
        try:
            fdir.mkdir(exist_ok=True)
            for name in LIB_FILES:
                src = lib / name
                if not src.is_file():
                    missing.append(name)
                    continue
                data = src.read_bytes()
                atomic_write_bytes(data, fdir / name)
                files.append({"name": name, "bytes": len(data), "sha256": _sha256(data)})
            man = {"v": SNAP_VERSION, "id": sid,
                   "time": datetime.now().astimezone().isoformat(timespec="seconds"),
                   "library": str(lib), "label": (label or "").strip()[:80],
                   "files": files, "missing": missing,
                   "total": sum(f["bytes"] for f in files)}
            # manifest 最后落盘 = 完成标记（半截快照没有它 → 不会被 list/restore 认领）
            atomic_write_json(man, d / "manifest.json")
        except BaseException:
            shutil.rmtree(d, ignore_errors=True)
            raise
        return man

    def restore(self, lib, sid, safety: bool = True, force: bool = False) -> dict:
        """把库根文件逐字节还原到快照状态。返回 restored / removed / safety。"""
        lib = Path(lib).expanduser().resolve()
        # 底线一：恢复会直接覆写库根 metadata.json/tags.json/mtime.json，
        # 无论是否经由 HTTP，都必须过 ensure_writable（Eagle 正开着同库时拒绝写入）。
        ensure_writable(lib, force=force)
        d = self._snap_dir(lib, sid)
        m = self._read_manifest(d)
        if not m:
            raise BackupError("corrupt", "快照缺少 manifest.json，无法恢复")
        # 1) 目标仍是一个库
        if not lib.is_dir() or not (lib / "metadata.json").is_file():
            raise BackupError("not_a_library", "目标不再是 Eagle 库：%s" % lib)
        # 2) 目标就是快照记的那个库（只校验一次是历史事故的根因，这里每次恢复都查）
        if _norm(m.get("library")) != _norm(lib):
            raise BackupError("lib_mismatch", "快照属于另一个库：%s" % m.get("library"))
        # 3) 一次读取并校验所有快照文件（避免 verify + restore 双重读盘）
        bad, blobs = self._verify_and_read(d, m)
        if bad:
            raise BackupError("corrupt", "快照校验失败（%d 个文件不一致），已拒绝恢复" % len(bad))
        # 预校验 missing 列表文件名，防止中途报 corrupt 时已部分写库
        to_remove: list[str] = []
        for name in m.get("missing") or []:
            safe = _lib_root_name(name)
            if safe is None:
                raise BackupError("corrupt", "快照清单里的文件名非法：%r" % name)
            to_remove.append(safe)
        # 4) 恢复前给"现在"留一份 —— 恢复本身也能退回去
        safety_man = self.create(lib, label=SAFETY_LABEL) if safety else None
        restored, removed = [], []
        total_bytes = 0
        for safe, data in blobs:
            atomic_write_bytes(data, lib / safe)
            restored.append(safe)
            total_bytes += len(data)
        # 快照时"不存在"的文件，现在若存在就删掉 —— 否则不叫还原到那一刻
        for safe in to_remove:
            p = lib / safe
            if p.is_file():
                p.unlink()
                removed.append(safe)
        return {"ok": True, "id": str(sid), "restored": restored, "removed": removed,
                "bytes": total_bytes, "safety": (safety_man or {}).get("id")}

    def delete(self, lib, sid) -> dict:
        lib = Path(lib).expanduser().resolve()
        d = self._snap_dir(lib, sid)
        m = self._read_manifest(d)
        kd_resolved = (self.root / self.lib_key(lib)).resolve()
        in_own_key_dir = d.parent.resolve() == kd_resolved
        # _snap_dir 会全仓按 id 找快照（库改名/搬走后旧快照不该消失）→ 删除前必须
        # 严格校验归属：manifest 损坏/缺失且落在别的库 key 目录下时绝不能 rmtree。
        if m is None:
            if not in_own_key_dir:
                raise BackupError("lib_mismatch", "快照清单缺失且不属于当前库，已拒绝删除")
        else:
            owner = _norm(m.get("library"))
            if owner:
                if owner != _norm(lib):
                    raise BackupError("lib_mismatch", "快照属于另一个库：%s" % m.get("library"))
            elif not in_own_key_dir:
                raise BackupError("lib_mismatch", "快照缺少库归属信息且不属于当前库，已拒绝删除")
        shutil.rmtree(d)
        return {"ok": True, "id": str(sid), "deleted": True}
