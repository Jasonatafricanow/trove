#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
eagle_write —— Eagle 库的写入引擎（M2 CLI 与 M1 服务端共用同一套实现）

设计原则（都是踩坑换来的）
    1. **写前守卫**：若 Eagle 正开着目标库，默认拒绝写入 —— 它的内存状态会覆盖你的修改。
    2. **原子替换**：同目录临时文件 + os.replace + fsync，不留半截 JSON。
    3. **撤销日志**：写前把所有涉及文件的原始字节存进日志目录（连同 sha256），可字节级还原；
       撤销前先核对摘要与搬运源，不一致就拒绝，绝不把坏字节或半截状态静默写回库。
    4. **Eagle 兼容**：紧凑单行 JSON + 中文直出；同步刷新 modificationTime/lastModified 与
       库级 mtime.json[id]；默认往 backup/ 放一份库级配置快照（与 Eagle 自身行为一致）。
    5. **只改元数据**：不重命名、不移动、不删除原文件（那些需要单独的事务设计）。
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import shutil
import socket
import urllib.request
from pathlib import Path
from urllib.parse import urlparse

from eagle_core import (Library, atomic_write_bytes, atomic_write_json, jload,  # noqa: F401
                        load_item, now_ms, ts_name)
from eagle_platform import IS_APPLE, is_process_running, norm_path

API = "http://localhost:41595/api/v2"

# 写前守卫要用毫秒级探测，先从 API 里解析出主机与端口。
_API_U = urlparse(API)
_EAGLE_PORT = _API_U.port or 80
_EAGLE_HOST = _API_U.hostname or "localhost"


class WriteRefused(RuntimeError):
    """守卫拒绝写入（Eagle 正开着该库 / 不是合法库 / 拿不准它是否在运行）。"""


class UndoRefused(RuntimeError):
    """拒绝撤销：日志越界 / 摘要不符 / 搬运源缺失 / 属于别的库 / 已被撤销过。

    M1 服务端（src/m1-viewer/server.py 的 do_POST）显式捕获本类型回 409
    undo_refused；继承 RuntimeError 让 CLI 与其它调用方也有同一套兜底。
    """


# --------------------------------------------------------------------------
# 守卫
# --------------------------------------------------------------------------

def _eagle_port_state(timeout: float = 0.05) -> str:
    """Eagle 本地 API 端口的状态：'open' / 'closed' / 'unknown'。

    Windows 上 urllib 连未监听的 localhost:41595 会一直等到 timeout
    （实测 4.1s），所以先探测端口。只有明确的"连接被拒绝"才算 Eagle 没运行；
    超时或其它异常一律算 'unknown'（拿不准），交给调用方 fail-closed。
    """
    hosts = ["127.0.0.1", "::1"] if _EAGLE_HOST in ("localhost", "127.0.0.1", "::1") \
        else [_EAGLE_HOST]
    unknown = False
    for host in hosts:
        try:
            with socket.socket(socket.AF_INET6 if ":" in host else socket.AF_INET,
                               socket.SOCK_STREAM) as s:
                s.settimeout(timeout)
                s.connect((host, _EAGLE_PORT))
                return "open"
        except (ConnectionRefusedError, ConnectionResetError, ConnectionAbortedError):
            continue          # 明确没在监听
        except Exception:
            unknown = True    # 超时之类：不确定
            continue
    return "unknown" if unknown else "closed"


def _eagle_process_running() -> bool:
    """系统里有没有 Eagle 进程（端口探测"拿不准"时的兜底判据）。

    这台机器上未监听的端口不是"拒绝连接"而是被直接丢弃（实测 127.0.0.1:41595
    总是 TimeoutError），所以端口超时既可能是"Eagle 没开"，也可能是"Eagle 开着
    但探测不通"。用进程表把这两种情况分开：
        Eagle 进程不在 → 确实没运行，可以写；
        Eagle 进程在   → 拿不准它开着哪个库，拒绝写（fail-closed）。
    枚举交给 eagle_platform.is_process_running（Windows ctypes 快照 / POSIX ps），
    它拿不准时返回 None —— 这里一律当作"在"（宁可信其有），fail-closed 语义不变。
    """
    try:
        running = is_process_running(("eagle.exe", "eagle", "eagle helper", "eagle helper (renderer)"))
    except Exception:  # noqa: BLE001 —— 枚举工具异常也不能放行写入
        return True
    return True if running is None else bool(running)


def _eagle_alive(timeout: float = 0.05) -> bool:
    """Eagle 的本地 API 端口是否**确定**在监听（毫秒级）。"""
    return _eagle_port_state(timeout) == "open"


def eagle_open_library(timeout: float = 4.0) -> str | None:
    """Eagle 正在运行且打开了某个库时返回其路径；没运行/查不到返回 None。"""
    if not _eagle_alive():
        return None
    try:
        with urllib.request.urlopen(f"{API}/library/info", timeout=timeout) as r:
            return (json.loads(r.read().decode("utf-8")).get("data") or {}).get("path")
    except Exception:
        return None


def norm(p) -> str:
    # 空路径不能落到 str(Path("")) == "."：老日志没有 library 字段时会因此被判成"另一个库"
    if p is None or str(p).strip() == "":
        return ""
    return norm_path(p)


def ensure_writable(lib: Path, force: bool = False) -> None:
    lib = Path(lib)
    if not force:
        state = _eagle_port_state()
        if (state == "unknown" or (IS_APPLE and state == "closed")) and _eagle_process_running():
            # 端口探测超时（或 macOS 上本地 API 未开启但 Eagle 进程仍在运行）→ fail-closed
            raise WriteRefused(
                "无法确认 Eagle 是否正在运行（本地 API 未响应，但系统里有 "
                "Eagle 进程）。拿不准的时候拒绝写入：请退出 Eagle 后重试。")
        if state == "open":
            opened = eagle_open_library()
            if not opened:
                # 端口确认在监听、却查不到它打开哪个库 —— 这正是最该拒绝的情形
                # （那个监听者可能就是开着本库的 Eagle）。拿不准就 fail-closed。
                raise WriteRefused(
                    "Eagle 的本地 API 端口在监听，但查不到它打开的是哪个库。"
                    "拿不准的时候拒绝写入：请退出 Eagle 后重试。")
            if norm(opened) == norm(lib):
                raise WriteRefused(
                    f"Eagle 当前正打开这个库（{opened}）。它的内存状态会覆盖你的修改，"
                    f"请先在 Eagle 里切到别的库或退出 Eagle。")
    if not (lib / "metadata.json").is_file() or not (lib / "images").is_dir():
        raise WriteRefused(f"这不像一个 Eagle 库（缺 metadata.json 或 images/）：{lib}")


# --------------------------------------------------------------------------
# 变更计算（供前端/CLI 复用，保证语义一致）
# --------------------------------------------------------------------------

def _as_list(v) -> list:
    """标签类参数统一成列表：前端传字符串时别被逐字符拆开。"""
    if v is None:
        return []
    if isinstance(v, str):
        return [v]
    if isinstance(v, (list, tuple, set)):
        return list(v)
    return [v]


def _want_bool(v) -> bool:
    """spec 里的布尔：字符串 "false"/"0"/"no"/"off" 都算 False（前端传的是字符串）。"""
    if isinstance(v, str):
        return v.strip().lower() not in ("", "false", "0", "no", "off", "null", "none")
    return bool(v)


def build_changes(m: dict, spec: dict) -> tuple[dict, list[str]]:
    """把前端/CLI 的意图翻译成"要写入的字段"。spec 支持：

        tags / removeTags / addTags     标签（set 优先，其次增删）
        star                            0..5
        annotation / url                文本（None 表示清空）
        addFolders / removeFolders      文件夹 ID 增删
        isDeleted                       移入/移出回收站
    """
    changes: dict = {}
    notes: list[str] = []

    if "tags" in spec and spec["tags"] is not None:
        new = list(dict.fromkeys(_as_list(spec["tags"])))
        if new != list(m.get("tags") or []):
            changes["tags"] = new
            notes.append(f"tags→{len(new)}")
    else:
        cur = list(m.get("tags") or [])
        new = cur[:]
        for t in _as_list(spec.get("removeTags")):
            if t in new:
                new.remove(t)
                notes.append(f"-{t}")
        for t in _as_list(spec.get("addTags")):
            if t not in new:
                new.append(t)
                notes.append(f"+{t}")
        if new != cur:
            changes["tags"] = new

    if spec.get("star") is not None:
        v = int(spec["star"])
        if not 0 <= v <= 5:
            raise ValueError("star 必须在 0..5")
        if m.get("star") != v:
            changes["star"] = v
            notes.append(f"★{v}")
    if "annotation" in spec:
        v = spec["annotation"]
        if v is not None and not isinstance(v, str):
            raise ValueError("annotation 只能是字符串或 null")
        if (m.get("annotation") or "") != (v or ""):
            changes["annotation"] = v or None      # None → 落盘时删掉这个字段（清空）
            notes.append("备注")
    if "url" in spec:
        v = spec["url"]
        if v is not None and not isinstance(v, str):
            raise ValueError("url 只能是字符串或 null")
        if (m.get("url") or "") != (v or ""):
            changes["url"] = v or None
            notes.append("URL")

    if spec.get("addFolders") or spec.get("removeFolders"):
        cur = list(m.get("folders") or [])
        new = cur[:]
        for f in _as_list(spec.get("removeFolders")):   # 字符串别被逐字符拆开
            if f in new:
                new.remove(f)
                notes.append("−文件夹")
        for f in _as_list(spec.get("addFolders")):
            if f not in new:
                new.append(f)
                notes.append("+文件夹")
        if new != cur:
            changes["folders"] = new

    if spec.get("isDeleted") is not None:
        want = _want_bool(spec["isDeleted"])
        if bool(m.get("isDeleted")) != want:
            changes["isDeleted"] = want
            changes["deletedTime"] = now_ms() if want else None
            notes.append("回收站" if want else "恢复")
    return changes, notes


# --------------------------------------------------------------------------
# 撤销日志
# --------------------------------------------------------------------------

def _unique_path(path: Path) -> Path:
    """日志文件名唯一化：同毫秒内第二次写日志不再覆盖上一份。

    ts_name() 只到毫秒，连着两次写会撞名；撞名等于丢掉一份撤销记录
    （用户就少撤一步）。撞了就往后加序号。
    """
    path = Path(path)
    # 用 O_CREAT|O_EXCL 原子抢占文件名：先 exists() 再写是无锁 check-then-create，
    # 并发写请求可能同时判定"不存在"而选中同一路径，导致一份撤销日志被覆盖。
    for i in range(1, 1000):
        cand = path if i == 1 else path.with_name(f"{path.stem}-{i}{path.suffix}")
        try:
            fd = os.open(str(cand), os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
        except FileExistsError:
            continue
        except OSError:
            return cand
        os.close(fd)
        return cand
    return path.with_name(f"{path.stem}-{os.getpid()}{path.suffix}")


def _rel_in_root(p: Path, root: Path) -> str:
    """把库内绝对路径转为 POSIX 相对路径；兼容 Windows 8.3 短路径与大小写差异。"""
    p, root = Path(p), Path(root)
    try:
        return str(p.relative_to(root)).replace("\\", "/")
    except ValueError:
        return str(p.resolve().relative_to(root.resolve())).replace("\\", "/")


class Journal:
    def __init__(self, path: Path) -> None:
        self.path = Path(path)
        self._saved = False                        # 首次落盘前才做文件名唯一化
        self.files: list[dict] = []
        self._backed: set[str] = set()             # 已备份过的相对路径（批量操作共用
                                                   # 一份日志时，mtime.json 这类库级文件
                                                   # 会被每条各备份一次 → 必须去重）
        self.created: list[str] = []
        self.created_dirs: list[str] = []          # 新建的目录 → 撤销时整棵删掉
        self.renames: list[dict] = []              # 改名记录 → 撤销时改回来
        self.moves: list[dict] = []                # 目录搬移（回收站） → 撤销时搬回来
        self.adopts: list[dict] = []               # 库外文件收编入库 → 撤销时搬回库外

    def backup(self, p: Path, root: Path, restorable: bool = True) -> None:
        """restorable=False：只留一份字节做快照，撤销时不还原它。

        apply 会顺手备份库根 metadata.json（本次并不改它），撤销时若照还原，
        会把 apply 之后在 Eagle 里做的文件夹改动一并回滚掉。
        """
        rel = _rel_in_root(p, root)
        if rel in self._backed:
            return          # 一次操作里同一份文件只记一次改动前状态，语义不变
        self._backed.add(rel)
        p = Path(p)
        if not p.exists():
            # 只认"真的不存在"。原来用 except OSError 判定，读失败（占用/权限）
            # 也会被当成"新建文件"，undo 时就会把已经存在的文件删掉。
            self.created.append(rel)       # 原文件不存在 → 撤销时删掉它
            return
        data = p.read_bytes()
        # sha256 是撤销前的完整性凭据：日志被改一个 base64 字符也能在动手前查出来。
        # 老日志没有这个字段 → undo 跳过校验，行为与以前一致（不写 migration）。
        self.files.append({"rel": rel, "b64": base64.b64encode(data).decode("ascii"),
                           "sha256": hashlib.sha256(data).hexdigest(),
                           "restorable": restorable})

    def mkdir(self, p: Path, root: Path) -> None:
        """记录一个**本次新建**的目录；撤销时按深度倒序 rmtree 掉。"""
        self.created_dirs.append(_rel_in_root(p, root))

    def rename(self, src: Path, dst: Path, root: Path) -> None:
        self.renames.append({
            "from": _rel_in_root(src, root),
            "to": _rel_in_root(dst, root),
        })

    def move_out(self, src: Path, dst_abs: Path, root: Path) -> None:
        """把库内文件/目录搬到库外（回收站隔离区）；撤销时搬回来。"""
        self.moves.append({
            "from": _rel_in_root(src, root),
            "to": str(Path(dst_abs)),
        })

    def adopt(self, dst: Path, src_abs: Path, root: Path) -> None:
        """把库外文件收编入库（导入时 move=True）；撤销时搬回库外原位置。

        与 move_out 方向相反：move_out 的 from 在库内、to 在库外，
        adopt 的 from 在库内、to 在库外，语义都是"库内 <-> 库外"的搬运，
        只是撤销方向不同，所以单独记一份，避免 relative_to 对库外路径报错。
        """
        self.adopts.append({
            "from": _rel_in_root(dst, root),
            "to": str(Path(src_abs)),
        })

    def save(self, root: Path, op: str, touched: list[str], state: str = "committed") -> Path:
        """原子落盘（同目录临时文件 + os.replace），不留半截日志。

        state='pending' 是两阶段写入的第一阶段：库还没改，日志先落盘，
        写库中途崩溃时撤销记录已经在了；第二阶段用 'committed' 覆盖。
        """
        self.path.parent.mkdir(parents=True, exist_ok=True)
        if not self._saved:
            self.path = _unique_path(self.path)
            self._saved = True
        payload = {"time": ts_name(), "op": op, "library": str(root), "consumed": False,
                   "state": state,
                   "touched": touched, "created": self.created, "files": self.files,
                   "created_dirs": self.created_dirs, "renames": self.renames,
                   "moves": self.moves, "adopts": self.adopts}
        atomic_write_bytes(json.dumps(payload, ensure_ascii=False, indent=1).encode("utf-8"),
                           self.path)
        return self.path


def _read_journal_dict(path: Path) -> dict | None:
    """一次性读取并解析单份日志 JSON；非有效字典返回 None。"""
    try:
        d = json.loads(Path(path).read_text(encoding="utf-8"))
    except Exception:
        return None
    return d if isinstance(d, dict) else None


def _is_journal_dict(d: dict | None) -> bool:
    return isinstance(d, dict) and "op" in d and ("files" in d or "touched" in d)


def _is_consumed(path: Path) -> bool:
    d = _read_journal_dict(path)
    return True if d is None else bool(d.get("consumed"))


def _journal_lib(path: Path) -> str:
    """日志里记的库路径（归一化）。读不出来返回空串。"""
    d = _read_journal_dict(path)
    return norm(d.get("library") or "") if d else ""


def _journal_mtime(p: Path) -> float:
    """排序用 mtime；文件在 glob 之后消失也不能炸（stat 保护）。"""
    try:
        return p.stat().st_mtime
    except OSError:
        return 0.0


def _is_journal(path: Path) -> bool:
    """库根 JSON（metadata.json / mtime.json）不是日志：必须有 op 与 files/touched。

    日志目录里混进别的 JSON（或并发写留下的空占位文件）时，别把它当撤销记录。
    """
    return _is_journal_dict(_read_journal_dict(path))


def latest_journal(journal_dir: Path, lib: Path | None = None) -> Path | None:
    """最近一份**尚未被撤销过**的日志。撤销会把日志标记为 consumed，
    这样连续 undo 才能一次次往回走（否则永远撤销同一份）。

    传了 lib 就只认这个库自己的日志：一个日志目录可能同时服务多个库
    （切换库之后尤其如此），拿别的库的日志去撤销会写到错误的库上。
    没有 library 字段的老日志仍然接受，免得历史日志变成孤儿。
    """
    journal_dir = Path(journal_dir)
    if not journal_dir.is_dir():
        return None
    want = norm(lib) if lib else ""
    entries = []
    try:
        with os.scandir(journal_dir) as it:
            for e in it:
                if not e.name.endswith(".json"):
                    continue
                try:
                    mt = e.stat().st_mtime
                except OSError:
                    mt = 0.0
                entries.append((mt, Path(e.path)))
    except OSError:
        return None
    entries.sort(key=lambda pair: pair[0], reverse=True)
    for _, p in entries:
        d = _read_journal_dict(p)
        if not _is_journal_dict(d):        # 库根 JSON / 空占位文件不是日志
            continue
        if d.get("consumed"):
            continue
        owner = norm(d.get("library") or "")
        if want and owner not in ("", want):
            continue
        return p
    return None


def _in_lib(lib: Path, rel) -> Path:
    """把日志里的相对路径还原成库内路径；绝对路径/越界/符号链接逃逸一律拒绝。

    日志是普通文件，被改过之后 undo 可能写到库外去，这里做硬校验。
    """
    r = str(rel).replace("\\", "/")
    if not r or r.startswith("/") or (len(r) > 1 and r[1] == ":"):
        raise UndoRefused(f"日志里的路径不是库内相对路径：{rel}")
    lib_real = Path(os.path.realpath(lib))
    cand_real = Path(os.path.realpath(lib_real / r))
    try:
        cand_real.relative_to(lib_real)
    except ValueError:
        raise UndoRefused(f"日志里的路径越出库范围：{rel}") from None
    return lib / r


def _verify_journal(payload: dict, lib: Path) -> list[tuple[Path, bytes]]:
    """撤销前的完整性预检：所有检查都在写入任何字节之前完成。

    任一不通过 → UndoRefused（M1 回 409），此时库内零写入 —— 拒绝就是"库不动"，
    不做"还原一半再报错"。通过后返回已解码的 [(目标路径, 字节), ...]，undo 直接落盘，
    避免同一份日志再 base64 解码第二遍。
    """
    problems = []
    decoded_files: list[tuple[Path, bytes]] = []
    is_pending = payload.get("state") == "pending"

    def note(msg: str) -> None:
        problems.append(msg)

    def check_rel(rel):
        if rel is None or str(rel) == "":
            note("日志里有记录缺少路径（rel / from / to）")
            return None
        try:
            return _in_lib(lib, rel)
        except UndoRefused as e:
            note(str(e))
            return None

    for f in payload.get("files", []):
        rel = f.get("rel")
        dst = check_rel(rel)
        if dst is None:
            continue
        if f.get("restorable") is False:
            continue                       # undo 不会写它，没必要校验字节
        try:
            data = base64.b64decode(f.get("b64") or "", validate=True)
        except Exception:
            note(f"files {rel}：b64 不是合法 base64（字符或长度不对）")
            continue
        want = f.get("sha256")
        if want and hashlib.sha256(data).hexdigest() != want:
            note(f"files {rel}：字节摘要与日志记录不符（日志被改动过？）")
            continue
        decoded_files.append((dst, data))
    for rel in payload.get("created", []):
        check_rel(rel)
    for rel in payload.get("created_dirs", []):
        check_rel(rel)
    for rn in payload.get("renames", []):
        check_rel(rn.get("from"))
        check_rel(rn.get("to"))
    for mv in payload.get("moves", []):
        rel = str(mv.get("from") or "")
        if not rel:
            note("moves 记录缺少 from")
            continue
        orig = check_rel(rel)
        if orig is None:
            continue
        to = str(mv.get("to") or "")
        if not to or not Path(to).exists():
            # 两阶段 pending 日志中途崩溃时，尚未搬出的条目仍留在库内原处，允许跳过；
            # 若两头都不在则说明隔离区文件丢失，仍严格拒绝。
            if is_pending and orig.exists():
                continue
            note(f"moves 源不在：{to or '(空)'}（本应搬回 {rel}）")
    for ad in payload.get("adopts", []):
        rel = str(ad.get("from") or "")
        if not rel:
            note("adopts 记录缺少 from")
            continue
        src = check_rel(rel)
        if src is not None and not src.exists():
            note(f"adopts 源不在：{rel}（本应退回 {ad.get('to')}）")
    if problems:
        head = "；".join(problems[:5])
        more = f"（还有 {len(problems) - 5} 处）" if len(problems) > 5 else ""
        raise UndoRefused("撤销日志与当前状态不一致，已拒绝撤销：" + head + more)
    return decoded_files


def undo(lib: Path, journal_path: Path | None = None, journal_dir: Path | None = None,
         force: bool = False) -> dict:
    lib = Path(lib).expanduser().resolve()
    ensure_writable(lib, force=force)   # 撤销也是写路径：Eagle 正开着这个库时不能写
    # 默认日志目录必须与 apply 一致（lib.parent/m2-journal）：以前兜底用 lib 本身，
    # latest_journal 会把库根 metadata.json/mtime.json 当"没有 library 字段的老日志"
    # 选中，undo 尾部再把 consumed/undoneAt 写回 → 污染库元数据。
    jp = Path(journal_path) if journal_path else latest_journal(
        journal_dir or lib.parent / "m2-journal", lib)
    if not jp or not Path(jp).exists():
        raise FileNotFoundError("找不到可撤销的日志")
    payload = json.loads(Path(jp).read_text(encoding="utf-8"))
    owner = norm(payload.get("library") or "")
    if owner and owner != norm(lib):
        # 硬护栏：显式指定了别的库的日志也拒绝，别把 A 库的快照写进 B 库
        raise UndoRefused(f"这份日志属于另一个库：{owner}（当前库 {norm(lib)}）")
    if payload.get("consumed") and journal_path:
        raise UndoRefused(f"这份日志已经被撤销过了：{Path(jp).name}")
    # 预检必须在任何改动之前：摘要不符 / 源缺失时一次拒绝，库保持原样。
    decoded_files = _verify_journal(payload, lib)
    is_pending = payload.get("state") == "pending"
    # 撤销顺序有讲究：先把搬出去的搬回来、把改名的改回来，再按字节还原文件，
    # 最后删掉本次新建的文件/目录。反过来做会遇到"目标目录已经不存在"的情况。
    restored = 0
    moved_back = []
    for mv in reversed(payload.get("moves", [])):
        src, dst = Path(mv["to"]), _in_lib(lib, mv["from"])
        if not src.exists():
            if is_pending and dst.exists():
                continue                    # pending 崩溃时尚未搬走，原目录完好在位
            # 预检之后源又没了（并发清理）：不能当成"已经撤过"静默跳过。
            raise UndoRefused(f"隔离区里的源已经不在了：{src}（本应搬回 {mv['from']}）")
        dst.parent.mkdir(parents=True, exist_ok=True)
        if dst.exists():
            if dst.is_dir():
                shutil.rmtree(dst)
            else:
                dst.unlink()
        shutil.move(str(src), str(dst))
        moved_back.append(mv["from"])
    # 收编入库的文件（import --move）要搬回库外原位置。必须排在 created_dirs 之前：
    # 被收编的文件正躺在本次新建的 images/<id>.info/ 里，目录先删掉文件就没了。
    unadopted = []
    for ad in reversed(payload.get("adopts", [])):
        src, dst = _in_lib(lib, ad["from"]), Path(ad["to"])
        if not src.exists():
            raise UndoRefused(f"收编进库的文件已经不在了：{ad['from']}（本应退回 {ad['to']}）")
        dst.parent.mkdir(parents=True, exist_ok=True)
        if dst.exists():
            if dst.is_dir():
                shutil.rmtree(dst)
            else:
                dst.unlink()
        shutil.move(str(src), str(dst))
        unadopted.append(str(dst))
    unrenamed = []
    for rn in reversed(payload.get("renames", [])):
        src, dst = _in_lib(lib, rn.get("from")), _in_lib(lib, rn.get("to"))
        if not dst.exists():
            continue
        case_only = src.exists() and str(dst) != str(src) and os.path.samefile(dst, src)
        if case_only:
            tmp = src.with_name(f".undo-{os.getpid()}-{os.urandom(4).hex()}-{src.name}")
            dst.rename(tmp)
            tmp.rename(src)
            unrenamed.append(str(dst))
        elif not src.exists():
            src.parent.mkdir(parents=True, exist_ok=True)
            dst.rename(src)
            unrenamed.append(str(dst))
    # 只还原「备份就是为了恢复」的文件：直接用预检阶段已解码的字节，不二次解码。
    for dst_path, raw_bytes in decoded_files:
        atomic_write_bytes(raw_bytes, dst_path)
        restored += 1
    removed = []
    for rel in payload.get("created", []):
        p = _in_lib(lib, rel)
        if p.exists():
            p.unlink()
            removed.append(rel)
    # 新建目录按路径深度倒序删，避免父目录先没了子目录报错
    rmtree_dirs = []
    for rel in sorted(payload.get("created_dirs", []), key=lambda s: s.count("/"), reverse=True):
        p = _in_lib(lib, rel)
        if p.is_dir():
            shutil.rmtree(p, ignore_errors=True)
            rmtree_dirs.append(rel)
    payload["consumed"] = True
    payload["undoneAt"] = ts_name()
    # 原子写：标记写一半坏掉的话，这份日志会被 _is_consumed 判成不可用，
    # 用户就少一次撤销机会。
    atomic_write_bytes(json.dumps(payload, ensure_ascii=False, indent=1).encode("utf-8"),
                       Path(jp))
    return {"journal": str(jp), "restored": restored, "removed": removed,
            "moved_back": moved_back, "unadopted": unadopted, "unrenamed": unrenamed,
            "rmdirs": rmtree_dirs,
            "op": payload.get("op"), "time": payload.get("time")}


# --------------------------------------------------------------------------
# 写路径公共原语（eagle_write.apply / eagle_meta_tx.meta_apply / eagle_tag._tag_op 共用）
# --------------------------------------------------------------------------

def prepare_item_meta(m: dict, changes: dict, t: int) -> dict:
    """构造待落盘的条目 metadata.json：去掉 _ 派生键、合并改动、删显式 None 键、刷时间戳。"""
    obj = {k: v for k, v in m.items() if not k.startswith("_")}
    obj.update(changes)
    for k, v in changes.items():
        if v is None and k in obj:
            obj.pop(k)
    obj["modificationTime"] = t
    obj["lastModified"] = t
    return obj


def update_mtime_index(lib: Path, ids, t: int, touched: list[str]) -> None:
    """若库根 mtime.json 存在，则批量刷新指定条目的时间戳并记入 touched。"""
    mtime_path = lib / "mtime.json"
    if not ids or not mtime_path.is_file():
        return
    try:
        idx = jload(mtime_path)
        for iid in ids:
            idx[iid] = t
        atomic_write_json(idx, mtime_path)
        touched.append("mtime.json")
    except Exception as e:                      # 索引坏了不该阻断主写入
        touched.append(f"mtime.json(跳过:{e})")


def reserve_emulate_backup(lib: Path, journal: Journal) -> str:
    """预占唯一的 backup/backup-<ts>.json 相对路径并提前登记到 journal.created。"""
    bdir = lib / "backup"
    bdir.mkdir(exist_ok=True)
    backup_rel = "backup/" + _unique_path(bdir / f"backup-{ts_name()}.json").name
    journal.created.append(backup_rel)
    return backup_rel


def write_emulate_backup(lib: Path, backup_rel: str, touched: list[str]) -> None:
    """把库根 metadata.json 字节写入预占的 backup 路径并记入 touched。"""
    atomic_write_bytes((lib / "metadata.json").read_bytes(), lib / backup_rel)
    touched.append(backup_rel)


# --------------------------------------------------------------------------
# 应用写入
# --------------------------------------------------------------------------

def apply(lib: Path, specs: list[tuple[str, dict]], op: str = "update",
          journal_dir: Path | None = None, emulate_backup: bool = True,
          force: bool = False, refresh: bool = True) -> dict:
    """specs = [(item_id, changes_dict), ...]；changes 里值为 None 的字段会被删除。"""
    lib = Path(lib).expanduser().resolve()
    ensure_writable(lib, force=force)
    journal_dir = Path(journal_dir) if journal_dir else lib.parent / "m2-journal"
    # 只读点名的条目：Library() 要扫全库（1500+ 条约 0.5s），这里最多只碰
    # specs 里出现的那些 id。
    items = []
    for iid, ch in specs:
        m = load_item(lib, iid)
        if not m:
            continue
        items.append((m, dict(ch)))
    if not items:
        return {"updated": 0, "journal": None, "touched": [], "skipped": len(specs)}

    journal = Journal(journal_dir / f"{ts_name()}-{op}.json")
    meta_path = lib / "metadata.json"
    mtime_path = lib / "mtime.json"
    t = now_ms()

    journal.backup(meta_path, lib, restorable=False)   # 本次不改它，只留快照
    if mtime_path.is_file():
        journal.backup(mtime_path, lib)
    for m, _ in items:
        journal.backup(m["_meta_path"], lib)

    # ---- 两阶段落盘：先把撤销日志写下去，再改库 ----
    backup_rel = reserve_emulate_backup(lib, journal) if emulate_backup else None
    planned = [_rel_in_root(m["_meta_path"], lib) for m, _ in items]
    if mtime_path.is_file():
        planned.append("mtime.json")
    if backup_rel:
        planned.append(backup_rel)
    journal.save(lib, op, planned, state="pending")

    touched: list[str] = []
    for m, ch in items:
        obj = prepare_item_meta(m, ch, t)
        atomic_write_json(obj, m["_meta_path"])
        touched.append(_rel_in_root(m["_meta_path"], lib))

    changed_ids = [m["_id"] for m, _ in items]
    update_mtime_index(lib, changed_ids, t, touched)

    if backup_rel:
        write_emulate_backup(lib, backup_rel, touched)

    jp = journal.save(lib, op, touched, state="committed")   # 第二阶段：补全 touched
    return {"updated": len(items), "journal": str(jp), "touched": touched,
            "skipped": len(specs) - len(items), "ids": changed_ids}
