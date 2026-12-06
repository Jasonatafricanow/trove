#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
eagle_atomic —— JSON 读写 / 原子写 / 进程内写锁（从 eagle_core.py 拆出）

搬运自 eagle_core.py，代码一字未改：
    1. jload / jdump_compact                按 Eagle 风格读写 JSON
    2. _WRITE_LOCKS / _write_lock           64 分片路径锁（同路径写入串行化）
    3. _replace_with_retry                  Windows 瞬时占用下的退避重试
    4. atomic_write_bytes / atomic_write_json   同目录临时文件 + os.replace
    5. now_ms / ts_name                     时间戳工具

只依赖标准库；被 eagle_thumb / eagle_library / eagle_core 单向引用。
"""

from __future__ import annotations

import json
import os
import threading
import time
from datetime import datetime
from pathlib import Path


# --------------------------------------------------------------------------
# JSON 读写
# --------------------------------------------------------------------------

def jload(path: Path):
    with Path(path).open("r", encoding="utf-8", errors="replace") as f:
        return json.load(f)


def jdump_compact(obj, path: Path) -> int:
    """按 Eagle 的风格写 JSON：单行、紧凑、中文直出。返回字节数。

    与 atomic_write_json 是同一实现（只留一处格式定义，避免两处 ensure_ascii /
    separators 各写一遍后分叉）。
    """
    return atomic_write_json(obj, path)


# 同一路径的写入在进程内串行化：M1 是 ThreadingHTTPServer，多个请求线程可能
# 同时写同一个文件。分片锁只按路径散列取锁，不随写入次数增长。
_WRITE_LOCKS = [threading.Lock() for _ in range(64)]
# 跨进程写同一目标时，Windows 的 MoveFileEx 遇到目标被瞬时占用会报 ERROR_ACCESS_DENIED，
# 短暂退避后重试即可成功。
_REPLACE_RETRIES = 10
_REPLACE_RETRY_DELAY = 0.02


def write_lock(path: Path) -> threading.Lock:
    """按路径散列取进程内写锁（64 分片，同路径写入串行化）。"""
    return _WRITE_LOCKS[hash(str(path)) % len(_WRITE_LOCKS)]


def replace_with_retry(src: Path, dst: Path) -> None:
    """Windows 瞬时占用下的退避重试 os.replace。"""
    for attempt in range(_REPLACE_RETRIES):
        try:
            os.replace(src, dst)
            return
        except PermissionError:
            if attempt == _REPLACE_RETRIES - 1:
                raise
            time.sleep(_REPLACE_RETRY_DELAY * (attempt + 1))


# 保留旧私有别名，避免外部直接引用时破坏兼容
_write_lock = write_lock
_replace_with_retry = replace_with_retry


def atomic_save(path: Path, writer) -> None:
    """同目录临时文件 + 写锁 + 重试替换：供非纯字节写入器（如 Pillow Image.save）复用。

    writer(tmp_path) 负责把内容写到 tmp_path；任意异常都会清理 tmp_path，不留残留。
    """
    path = Path(path)
    tmp = path.with_name(f".{path.name}.tmp-{os.getpid()}-{os.urandom(6).hex()}")
    with write_lock(path):
        try:
            writer(tmp)
            replace_with_retry(tmp, path)
        except BaseException:
            try:
                tmp.unlink(missing_ok=True)
            except OSError:
                pass
            raise


def atomic_write_bytes(data: bytes, path: Path) -> None:
    """同目录临时文件 + os.replace，保证不会留下半截文件。

    临时名带 pid + 随机后缀：同一进程内多个线程（M1 是 ThreadingHTTPServer）
    并发写同一目标时，各自用不同的临时文件，不会互相踩踏。
    任何一步失败（write / fsync / replace）都会清掉临时文件，不留残留。
    """
    def _write(tmp: Path) -> None:
        with tmp.open("wb") as f:
            f.write(data)
            f.flush()
            os.fsync(f.fileno())

    atomic_save(path, _write)


def atomic_write_json(obj, path: Path) -> int:
    text = json.dumps(obj, ensure_ascii=False, separators=(",", ":"))
    data = text.encode("utf-8")
    atomic_write_bytes(data, path)
    return len(data)


def now_ms() -> int:
    return int(time.time() * 1000)


def ts_name() -> str:
    return datetime.now().strftime("%Y-%m-%d %H.%M.%S.%f")[:-3]
