#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_platform —— 平台差异的唯一收口点（stdlib only，零第三方依赖）。

设计约束（AGENTS.md）
    * 只放「同一意图、不同平台实现」的函数。业务逻辑一律不进来。
    * 每个函数体里最多一个 if IS_WINDOWS / elif IS_APPLE / else，不做插件化/注册表。
    * **只报事实**：枚举不出来返回 None / 空表，不在这一层替调用方做 fail-closed 决策
      （「Eagle 进程拿不准就当它在跑」是 eagle_write 的写前守卫策略，不是平台事实）。

为什么要有这个模块
    移植前的平台专有代码散在 4 类意图里（揭文件 / 分离子进程 / 枚举进程 / 管端口），
    散成 11 个 if 就是 AGENTS.md 点过名的「分叉」；收口后 macOS 分支只在这里加。

    python 解释器候选路径**故意不在这里**：找解释器发生在「外壳启动前」，
    消费者只有 shell 与 Electron main.js 两个非 Python 进程，写在这里是死代码。
    src/electron-shell/main.js 与 src/electron-shell/mac/run.sh 各自维护同一份候选顺序。
"""

from __future__ import annotations

import hashlib
import ntpath
import os
import posixpath
import re
import signal
import subprocess
import sys
import time
import unicodedata
from pathlib import Path

IS_WINDOWS = os.name == "nt"
IS_APPLE = sys.platform == "darwin"
IS_LINUX = sys.platform.startswith("linux")

# Windows 进程创建标志：DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP
_DETACHED = 0x00000008 | 0x00000200

_CASE_CACHE: dict[int, bool] = {}


def is_case_insensitive_fs(path) -> bool:
    """判断 path 所在文件系统是否大小写不敏感（按 st_dev 缓存，纯标准库）。"""
    if IS_WINDOWS:
        return True
    p = Path(os.path.expanduser(str(path)))
    cur = p
    while cur != cur.parent and not cur.exists():
        cur = cur.parent
    try:
        st = os.stat(cur)
    except OSError:
        return IS_APPLE
    dev = st.st_dev
    cached = _CASE_CACHE.get(dev)
    if cached is not None:
        return cached
    cands: list[Path] = []
    probe = cur
    while True:
        try:
            pst = os.stat(probe)
        except OSError:
            break
        if pst.st_dev != dev:
            break
        if any("a" <= c <= "z" or "A" <= c <= "Z" for c in probe.name):
            cands.append(probe)
            break
        if probe == probe.parent:
            break
        probe = probe.parent
    if not cands and cur.is_dir():
        try:
            with os.scandir(cur) as it:
                for i, entry in enumerate(it):
                    if i >= 24:
                        break
                    if any("a" <= c <= "z" or "A" <= c <= "Z" for c in entry.name):
                        cands.append(Path(entry.path))
                        break
        except OSError:
            pass
    res = IS_APPLE
    for cand in cands:
        swapped = cand.name.swapcase()
        if swapped == cand.name:
            continue
        try:
            st1 = os.lstat(cand)
            st2 = os.lstat(cand.with_name(swapped))
            res = (st1.st_dev == st2.st_dev and st1.st_ino == st2.st_ino)
        except OSError:
            res = False
        _CASE_CACHE[dev] = res
        return res
    return res


def norm_path(p) -> str:
    """跨平台路径规范化：展开 ~、解析符号链接、NFC 归一、按卷属性折叠大小写。"""
    if p is None:
        return ""
    s = str(p).strip()
    if not s:
        return ""
    expanded = os.path.expanduser(s)
    real = os.path.realpath(expanded)
    nfc = unicodedata.normalize("NFC", real)
    if is_case_insensitive_fs(real):
        nfc = nfc.lower()
    out = nfc.replace("\\", "/")
    if len(out) > 1 and not (len(out) == 3 and out[1:3] == ":/"):
        out = out.rstrip("/")
    return out


def same_path(a, b) -> bool:
    """比较两个路径是否指向同一位置（兼容符号链接、~、NFC/NFD 与 APFS 大小写策略）。"""
    na, nb = norm_path(a), norm_path(b)
    return bool(na) and na == nb


def library_key(path, length: int = 12) -> str:
    """库路径的稳定短哈希键（全仓库统一真源）。"""
    return hashlib.sha1(norm_path(path).encode("utf-8")).hexdigest()[:length]


def is_junk_name(name: str) -> bool:
    """识别 macOS / 系统派生垃圾文件（.DS_Store / AppleDouble ._* / __MACOSX）。"""
    return name in (".DS_Store", "__MACOSX", "Thumbs.db", "desktop.ini") or name.startswith("._")


# --------------------------------------------------------------------------
# 揭文件（资源管理器 / 访达 / xdg-open）
# --------------------------------------------------------------------------

def reveal_in_file_manager(path) -> tuple[bool, str]:
    """在系统文件管理器里定位某个文件。返回 (成功?, 说明)；说明在成功时为空串。"""
    p = Path(os.path.expanduser(str(path)))
    if not p.exists():
        return False, "文件不存在（可能已被外部移动或删除）"
    try:
        if IS_WINDOWS:
            subprocess.Popen(["explorer", "/select," + str(p)])
        elif IS_APPLE:
            r = subprocess.run(["open", "-R", str(p)], capture_output=True, text=True,
                               errors="replace", timeout=5)
            if r.returncode != 0:
                return False, (r.stderr or r.stdout or "open -R 退出码 %d" % r.returncode).strip()
        else:
            subprocess.Popen(["xdg-open", str(p.parent)])
    except Exception as e:
        return False, "%s: %s" % (type(e).__name__, e)
    return True, ""


# --------------------------------------------------------------------------
# 子进程：脱离父进程（关掉启动器后服务继续活着）
# --------------------------------------------------------------------------

def detached_popen_kwargs() -> dict:
    """subprocess.Popen 的「脱离父进程」关键字参数。

    Windows 用 creationflags；POSIX 上 creationflags 会抛 ValueError，改用
    start_new_session（setsid，独立进程组，与 DETACHED_PROCESS 语义最接近）。
    """
    if IS_WINDOWS:
        return {"creationflags": _DETACHED}
    return {"start_new_session": True}


# --------------------------------------------------------------------------
# 进程枚举
# --------------------------------------------------------------------------

def _win_process_names() -> list[str]:
    """Windows 进程名表（CreateToolhelp32Snapshot，纯 ctypes，不起子进程）。"""
    import ctypes
    from ctypes import wintypes

    class PROCESSENTRY32(ctypes.Structure):
        _fields_ = [("dwSize", wintypes.DWORD),
                    ("cntUsage", wintypes.DWORD),
                    ("th32ProcessID", wintypes.DWORD),
                    ("th32DefaultHeapID", ctypes.c_void_p),
                    ("th32ModuleID", wintypes.DWORD),
                    ("cntThreads", wintypes.DWORD),
                    ("th32ParentProcessID", wintypes.DWORD),
                    ("pcPriClassBase", ctypes.c_long),
                    ("dwFlags", wintypes.DWORD),
                    ("szExeFile", ctypes.c_char * 260)]

    k32 = ctypes.WinDLL("kernel32", use_last_error=True)
    k32.CreateToolhelp32Snapshot.restype = wintypes.HANDLE
    k32.CreateToolhelp32Snapshot.argtypes = [wintypes.DWORD, wintypes.DWORD]
    k32.Process32First.argtypes = [wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32)]
    k32.Process32Next.argtypes = [wintypes.HANDLE, ctypes.POINTER(PROCESSENTRY32)]
    k32.CloseHandle.argtypes = [wintypes.HANDLE]
    snap = k32.CreateToolhelp32Snapshot(0x00000002, 0)      # TH32CS_SNAPPROCESS
    if not snap or snap == ctypes.c_void_p(-1).value:
        raise OSError("CreateToolhelp32Snapshot 失败")
    names = []
    try:
        ent = PROCESSENTRY32()
        ent.dwSize = ctypes.sizeof(PROCESSENTRY32)
        ok = k32.Process32First(snap, ctypes.byref(ent))
        while ok:
            names.append(ent.szExeFile.decode("mbcs", "replace").lower())
            ok = k32.Process32Next(snap, ctypes.byref(ent))
    finally:
        k32.CloseHandle(snap)
    return names


def _posix_process_names() -> list[str]:
    """POSIX 进程名表（ps -Ao comm= 取可执行文件全路径，再取 basename 小写）。

    注意：Linux 的 ps comm 会被截到 15 字符（内核 comm 字段），macOS 不会；
    匹配时按「包含」无法救回来，所以调用方给的短名（如 python3）在 Linux 上
    可能匹配不上 python3.12 —— 这一点对现有用途（Eagle / Trove 服务）无影响。
    """
    r = subprocess.run(["ps", "-Ao", "comm="], capture_output=True, text=True,
                       errors="replace", timeout=15)
    if r.returncode != 0:
        raise OSError("ps 退出码 %s" % r.returncode)
    out = []
    for line in (r.stdout or "").splitlines():
        s = line.strip()
        if s:
            out.append(os.path.basename(s).lower())
    return out


def is_process_running(names) -> bool | None:
    """进程表里有没有这些名字之一（大小写不敏感，按可执行文件 basename 精确匹配）。

    返回 True / False；枚举失败返回 None（拿不准）。**由调用方决定拿不准时怎么办。**
    """
    want = {str(n).strip().lower() for n in names if str(n).strip()}
    if not want:
        return None
    try:
        got = _win_process_names() if IS_WINDOWS else _posix_process_names()
    except Exception:
        return None
    return any(n in want for n in got)


# --------------------------------------------------------------------------
# 端口 -> PID -> 结束
# --------------------------------------------------------------------------

def _addr_port(addr: str):
    """本地地址列 -> 端口整数（'127.0.0.1:8770' / '[::]:8770'）。"""
    s = (addr or "").strip()
    i = s.rfind(":")
    if i < 0:
        return None
    try:
        return int(s[i + 1:])
    except ValueError:
        return None


def listening_pids(port: int) -> list[int]:
    """正在监听本机某端口的进程 PID（去重升序）；查不到返回空表。

    Windows 用 netstat -ano；macOS/Linux 用 lsof（macOS 自带；Linux 上缺 lsof 时返回空表）。
    """
    pids = []
    if IS_WINDOWS:
        try:
            r = subprocess.run(["netstat", "-ano"], capture_output=True, text=True,
                               errors="replace", timeout=20)
        except Exception:
            return []
        for line in (r.stdout or "").splitlines():
            parts = line.split()
            if len(parts) < 5 or parts[0].upper() != "TCP" or parts[3].upper() != "LISTENING":
                continue
            if _addr_port(parts[1]) != port:
                continue
            if parts[4].isdigit():
                pids.append(int(parts[4]))
    else:
        try:
            r = subprocess.run(["lsof", "-nP", "-iTCP:%d" % port, "-sTCP:LISTEN", "-t"],
                               capture_output=True, text=True, errors="replace", timeout=20)
        except Exception:
            return []
        for line in (r.stdout or "").splitlines():
            s = line.strip()
            if s.isdigit():
                pids.append(int(s))
    return sorted(set(pids))


def _pid_alive(pid: int) -> bool:
    if IS_WINDOWS:
        try:
            r = subprocess.run(["tasklist", "/FI", "PID eq %d" % pid, "/NH"],
                               capture_output=True, text=True, errors="replace", timeout=15)
            return bool(re.search(r"\b%d\b" % pid, r.stdout or ""))
        except Exception:
            return True
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except Exception:
        return True
    return True


def _posix_kill(pid: int, tree: bool, sig: int) -> None:
    if tree:
        try:
            pgid = os.getpgid(pid)
            if pgid != os.getpgrp():
                os.killpg(pgid, sig)
                return
        except Exception:
            pass
    os.kill(pid, sig)


def _wait_gone(pid: int, secs: float) -> bool:
    end = time.time() + secs
    while time.time() < end:
        if not _pid_alive(pid):
            return True
        time.sleep(0.05)
    return not _pid_alive(pid)


def terminate_pids(pids, force: bool = False, tree: bool = False) -> list[str]:
    """结束这些 PID。返回失败说明列表（空列表 = 全部成功）。

    Windows 一律 taskkill /F：不加 /F 的 taskkill 只给 GUI 进程发 WM_CLOSE，
    对后台 python 无效（实测），所以这里保持移植前行为。
    POSIX 先 SIGTERM 并等待最多 1.5s；force=True 且仍未退出再 SIGKILL。
    tree=True 时连带子进程（Windows /T；POSIX 在独立进程组时杀进程组）。
    """
    fails = []
    for pid in sorted({int(p) for p in pids}):
        try:
            if IS_WINDOWS:
                cmd = ["taskkill", "/PID", str(pid)]
                if tree:
                    cmd.append("/T")
                cmd.append("/F")
                r = subprocess.run(cmd, capture_output=True, text=True,
                                   errors="replace", timeout=20)
                if r.returncode != 0 and _pid_alive(pid):
                    fails.append("PID %d: %s" % (pid, ((r.stderr or r.stdout or "").strip()[:200]
                                                       or "taskkill 失败")))
            else:
                _posix_kill(pid, tree, signal.SIGTERM)
                if not _wait_gone(pid, 1.5) and force:
                    _posix_kill(pid, tree, signal.SIGKILL)
                    _wait_gone(pid, 1.0)
                if _pid_alive(pid):
                    fails.append("PID %d: 仍然存活" % pid)
        except Exception as e:
            fails.append("PID %d: %s: %s" % (pid, type(e).__name__, e))
    return fails


# --------------------------------------------------------------------------
# 登录自启
# --------------------------------------------------------------------------

AUTOSTART_EXT = ".lnk" if IS_WINDOWS else (".plist" if IS_APPLE else ".desktop")

_LAUNCHD_TMPL = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>%s</string>
  <key>ProgramArguments</key>
  <array>
%s
  </array>
  <key>RunAtLoad</key><true/>
  <key>WorkingDirectory</key><string>%s</string>
  <key>StandardOutPath</key><string>%s</string>
  <key>StandardErrorPath</key><string>%s</string>
</dict>
</plist>
"""


def _autostart_slug(name: str) -> str:
    slug = re.sub(r"[^A-Za-z0-9._-]+", "-", str(name or "").strip()).strip("-")
    return slug or "trove"


def autostart_file(name: str) -> Path:
    """这条自启项的落盘位置（只看约定，不创建）。"""
    if IS_WINDOWS:
        return (Path(os.environ.get("APPDATA", str(Path.home()))) / "Microsoft" / "Windows"
                / "Start Menu" / "Programs" / "Startup" / (name + ".lnk"))
    if IS_APPLE:
        return Path.home() / "Library" / "LaunchAgents" / ("com.trove.%s.plist" % _autostart_slug(name))
    return Path.home() / ".config" / "autostart" / (_autostart_slug(name) + ".desktop")


def _xml(s: str) -> str:
    return (str(s).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;"))


def _ps_quote(s: str) -> str:
    return "'" + str(s).replace("'", "''") + "'"


def autostart_install(target, args=(), name: str = "trove", label: str = "Trove",
                      cwd=None) -> tuple[bool, str]:
    """把一条命令装成「登录时自动运行」。target 是可执行/脚本路径，args 是参数列表。

    macOS 走 LaunchAgents（RunAtLoad）：SMAppService 要求已签名 app，本项目不签名。
    """
    tgt = str(target)
    if IS_WINDOWS:
        tpath = ntpath
        if not ntpath.isabs(tgt):
            tgt = str(Path(tgt).resolve())
    else:
        tpath = posixpath
        if not posixpath.isabs(tgt):
            tgt = str(Path(tgt).expanduser().resolve())
    wd = str(Path(cwd).expanduser().resolve()) if cwd else tpath.dirname(tgt)
    args = [str(x) for x in args]

    if IS_WINDOWS:
        d = autostart_file(name).parent
        if not d.is_dir():
            return False, "找不到启动文件夹：%s" % d
        lnk = autostart_file(name)
        ps = ("$w = New-Object -ComObject WScript.Shell;"
              "$s = $w.CreateShortcut(%s);"
              "$s.TargetPath = %s;"
              "$s.Arguments = %s;"
              "$s.WorkingDirectory = %s;"
              "$s.WindowStyle = 7;"
              "$s.Description = %s;"
              "$s.Save()") % (_ps_quote(lnk), _ps_quote(tgt), _ps_quote(" ".join(args)),
                              _ps_quote(wd), _ps_quote(label))
        r = subprocess.run(["powershell", "-NoProfile", "-Command", ps],
                           capture_output=True, text=True, errors="replace")
        if r.returncode == 0 and lnk.exists():
            return True, "已加入开机自启：%s" % lnk
        return False, "安装失败：%s" % ((r.stderr or "").strip()[:400] or "未知原因")

    if IS_APPLE:
        slug = _autostart_slug(name)
        plist = autostart_file(name)
        plist.parent.mkdir(parents=True, exist_ok=True)
        logs = plist.parent.parent / "Logs"
        logs.mkdir(parents=True, exist_ok=True)
        argv = "".join("    <string>%s</string>\n" % _xml(s) for s in [tgt, *args])
        plist.write_text(_LAUNCHD_TMPL % ("com.trove.%s" % slug, argv, _xml(wd),
                                          _xml(logs / ("%s.out.log" % slug)),
                                          _xml(logs / ("%s.err.log" % slug))),
                         encoding="utf-8")
        msg = "已写入 LaunchAgent：%s" % plist
        domain = "gui/%d" % os.getuid()
        try:
            subprocess.run(["launchctl", "bootout", domain, str(plist)],
                           capture_output=True, text=True, errors="replace", timeout=15)
            r = subprocess.run(["launchctl", "bootstrap", domain, str(plist)],
                               capture_output=True, text=True, errors="replace", timeout=20)
            if r.returncode != 0:
                msg += "（本次未立即加载：%s；下次登录仍会自动运行）" % ((r.stderr or "").strip()[:200])
        except Exception as e:
            msg += "（本次未立即加载：%s；下次登录仍会自动运行）" % e
        return True, msg

    f = autostart_file(name)
    f.parent.mkdir(parents=True, exist_ok=True)
    exec_line = " ".join([tgt, *args])
    f.write_text("[Desktop Entry]\nType=Application\nName=%s\nExec=%s\nPath=%s\n"
                 "Terminal=false\nX-GNOME-Autostart-enabled=true\n" % (label, exec_line, wd),
                 encoding="utf-8")
    return True, "已加入开机自启：%s" % f


def autostart_remove(name: str = "trove") -> tuple[bool, str]:
    """撤销自启。没装过也算成功（幂等）。"""
    f = autostart_file(name)
    if IS_APPLE and f.exists():
        try:
            subprocess.run(["launchctl", "bootout", "gui/%d" % os.getuid(), str(f)],
                           capture_output=True, text=True, errors="replace", timeout=20)
        except Exception:
            pass
    if f.exists():
        try:
            f.unlink()
        except Exception as e:
            return False, "删除失败：%s: %s" % (type(e).__name__, e)
        return True, "已移除开机自启：%s" % f
    return True, "没有装过开机自启"
