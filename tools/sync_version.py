#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""同步全仓版本号（主源 trove-rs/Cargo.toml，缺省回退 src/eagle_version.py）。

用法：
    python3 -X utf8 tools/sync_version.py [--check] [--source auto|cargo|python]
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CARGO_TOML = ROOT / "trove-rs" / "Cargo.toml"
PY_VERSION = ROOT / "src" / "eagle_version.py"
PACKAGE = ROOT / "src" / "electron-shell" / "package.json"
MANIFEST = ROOT / "extension" / "manifest.json"
MAC_SH = ROOT / "tools" / "build_mac_app.sh"
NATIVE_SH = ROOT / "tools" / "build_native_mac_app.sh"
HOMEBREW_CASK = ROOT / "tools" / "trove.rb"

_PLIST_RE = re.compile(r"^(plist CFBundle(?:ShortVersionString|Version) string )(\S+)$", re.M)
_CARGO_WS_VER_RE = re.compile(r'(^\[workspace\.package\][ \t]*(?:\n(?!\[).*)*?\nversion\s*=\s*")([^"]+)(")', re.M)
_PY_VER_RE = re.compile(r'^(VERSION\s*=\s*")([^"]+)(")', re.M)
_NATIVE_VER_RE = re.compile(r'^([ \t]*VERSION=")([^"$]+)(")$', re.M)
_CASK_VER_RE = re.compile(r'^([ \t]*version\s+")([^"]+)(")$', re.M)


def _read_regex_version(path: Path, pattern: re.Pattern[str]) -> str | None:
    if not path.is_file():
        return None
    m = pattern.search(path.read_text(encoding="utf-8"))
    return m.group(2).strip() if m else None


def read_cargo_version(path: Path = CARGO_TOML) -> str | None:
    return _read_regex_version(path, _CARGO_WS_VER_RE)


def read_python_version(path: Path = PY_VERSION) -> str | None:
    return _read_regex_version(path, _PY_VER_RE)


def resolve_version(source: str) -> tuple[str, str]:
    order = (
        (("trove-rs/Cargo.toml", read_cargo_version()),)
        if source == "cargo"
        else (("src/eagle_version.py", read_python_version()),)
        if source == "python"
        else (("trove-rs/Cargo.toml", read_cargo_version()), ("src/eagle_version.py", read_python_version()))
    )
    for label, val in order:
        if val:
            return val, label
    raise RuntimeError(f"无法解析版本号（source={source}）")


def _sync_json(path: Path, version: str, check: bool) -> list[str]:
    if not path.is_file():
        return []
    data = json.loads(path.read_text(encoding="utf-8"))
    old = data.get("version")
    if old == version:
        return []
    if not check:
        data["version"] = version
        path.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8", newline="\n")
    return [f"{path.relative_to(ROOT)}: version {old} -> {version}"]


def _sync_regex(path: Path, pattern: re.Pattern[str], expected_count: int, label: str, version: str, check: bool) -> list[str]:
    if not path.is_file():
        return []
    raw = path.read_text(encoding="utf-8")
    old_vals: list[str] = []

    def _repl(m: re.Match[str]) -> str:
        old_vals.append(m.group(2))
        return m.group(1) + version + (m.group(3) if m.lastindex and m.lastindex >= 3 else "")

    new, count = pattern.subn(_repl, raw)
    if count != expected_count:
        raise RuntimeError(f"{path.relative_to(ROOT)}: 期望匹配 {expected_count} 处 {label}，实际匹配 {count} 处")
    if new == raw:
        return []
    if not check:
        path.write_text(new, encoding="utf-8", newline="\n")
    return [f"{path.relative_to(ROOT)}: {label} {'/'.join(sorted(set(old_vals)))} -> {version}"]


def check_or_sync(source: str = "auto", check: bool = False) -> tuple[str, str, list[str], int]:
    version, src_label = resolve_version(source)
    diffs: list[str] = []
    targets = 0
    for path, pat, count, label in (
        (CARGO_TOML, _CARGO_WS_VER_RE, 1, "[workspace.package] version"),
        (PY_VERSION, _PY_VER_RE, 1, "VERSION"),
        (MAC_SH, _PLIST_RE, 2, "CFBundle*Version"),
        (NATIVE_SH, _NATIVE_VER_RE, 1, "fallback VERSION"),
        (HOMEBREW_CASK, _CASK_VER_RE, 1, "Homebrew Cask version"),
    ):
        if path.is_file():
            targets += 1
            diffs += _sync_regex(path, pat, count, label, version, check)
    for path in (PACKAGE, MANIFEST):
        if path.is_file():
            targets += 1
            diffs += _sync_json(path, version, check)
    return version, src_label, diffs, targets


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="检查或同步 Trove 全仓版本号")
    ap.add_argument("--check", action="store_true", help="仅检查版本一致性，不一致返回非零")
    ap.add_argument("--source", choices=("auto", "cargo", "python"), default="auto", help="版本主源：auto | cargo | python")
    args = ap.parse_args(argv[1:])

    version, src_label, diffs, targets = check_or_sync(source=args.source, check=args.check)
    if not diffs:
        print(f"版本一致：{version}（主源 {src_label}，共 {targets} 处目标全部一致）")
        return 0
    prefix = "不一致：" if args.check else "已同步："
    for d in diffs:
        print(prefix + d)
    return 1 if args.check else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
