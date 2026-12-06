"""eagle_files_util —— eagle_files 拆分包共享的私有小工具（路径换算）。

task-26 从 eagle_files.py 机械搬移：只做路径换算，不写盘、不碰元数据。
被 eagle_files_rename / eagle_files_trash / eagle_files_dup 共用，依赖单向（无环）。
"""

from __future__ import annotations

from pathlib import Path


# --------------------------------------------------------------------------
# 小工具
# --------------------------------------------------------------------------

def quarantine_root(lib: Path) -> Path:
    """隔离区根目录：<库的父目录>/<库名>.trash（在库外，Eagle 看不见）。"""
    lib = Path(lib)
    return lib.parent / (lib.name + ".trash")


def _item_dir(m: dict) -> Path:
    return Path(m["_dir"])


def _original_of(m: dict) -> Path | None:
    p = m.get("_original")
    return Path(p) if p else None
