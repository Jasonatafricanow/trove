#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Trove 全仓单一事实源（SSoT）与工程红线静态校验工具（纯 Python 3.10+ 标准库）。

用法：
    python3 -X utf8 tools/check_ssot.py                       # 打印全仓契约统计报告
    python3 -X utf8 tools/check_ssot.py --strict              # CI 门禁：任一红线失败返回 1
    python3 -X utf8 tools/check_ssot.py --strict --skip-app   # 跳过 dist/TroveNative.app 扫描（门禁预检）
    python3 -X utf8 tools/check_ssot.py --strict --require-app # 要求 dist/TroveNative.app 存在并通过检查
    python3 -X utf8 tools/check_ssot.py --max-readonly-guard 0 --strict --json
"""

from __future__ import annotations

import argparse
import json
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tools"))
import sync_version  # noqa: E402

C_ABI_BUDGET_MIN, C_ABI_BUDGET_MAX = 67, 78
APP_WARN_MIB = 25.0
EXPECTED_MIN_SITE_ADAPTERS = 21
EXPECTED_NS_SERVICES = (
    "collectToTrove",
    "collectFilesToTrove",
    "collectURLToTrove",
    "clipTextToTrove",
)

FFI_HEADER = ROOT / "trove-rs" / "crates" / "trove-ffi" / "include" / "trove_ffi.h"
SWIFT_FFI_HEADER = ROOT / "native" / "TroveMac" / "Sources" / "CTroveFFI" / "include" / "trove_ffi.h"
FFI_SRC_DIR = ROOT / "trove-rs" / "crates" / "trove-ffi" / "src"
ACTIONS_CATALOG = ROOT / "trove-rs" / "crates" / "trove-write" / "src" / "actions" / "catalog.rs"
RUST_TYPES_LIB = ROOT / "trove-rs" / "crates" / "trove-types" / "src" / "lib.rs"
RUST_TAXONOMY_RS = ROOT / "trove-rs" / "crates" / "trove-types" / "src" / "taxonomy.rs"
SWIFT_PROD_DIR = ROOT / "native" / "TroveMac" / "Sources" / "TroveNative"
SWIFT_TAXONOMY_FILE = SWIFT_PROD_DIR / "Core" / "AssetTaxonomy.swift"
SWIFT_LIBRARY_MODELS = SWIFT_PROD_DIR / "Core" / "LibraryModels.swift"
SWIFT_VIEWS_DIR = SWIFT_PROD_DIR / "Views"
SWIFT_VERIFY_DIR = ROOT / "native" / "TroveMac" / "Verify"
SWIFT_RES_DIRS = (ROOT / "native" / "TroveMac" / "Resources", SWIFT_PROD_DIR / "Resources")
EXT_DIR = ROOT / "extension"
EXT_MANIFEST = EXT_DIR / "manifest.json"
RAYCAST_DIR = ROOT / "integrations" / "raycast"
RAYCAST_PKG = RAYCAST_DIR / "package.json"
DEFAULT_APP = ROOT / "dist" / "TroveNative.app"

VERIFY_FORBIDDEN_SYMBOLS = (
    "VerifyLoopbackHTTPServer",
    "E2EProbeUtil",
    "runLiveUITest",
    "runScale500kStressProbe",
    "runStorageLifecycleProbeSuite",
    "runV09TaxonomyBaseProbeSuite",
)

_C_HEADER_FN_RE = re.compile(r"^(?:const\s+)?[A-Za-z_][A-Za-z0-9_\s\*]*?\b(trove_[A-Za-z0-9_]+)\s*\(")
_RUST_EXPORT_RE = re.compile(
    r'#\[\s*(?:unsafe\s*\(\s*)?no_mangle\s*(?:\)\s*)?\]\s*(?:#\[[^\]]*\]\s*)*pub\s+(?:unsafe\s+)?extern\s+"C"\s+fn\s+([A-Za-z0-9_]+)',
    re.S,
)
_OBSERVABLE_RE = re.compile(r"(^|[^\w])@Observable\b")
_RO_DEF_RE = re.compile(r"\b(?:static\s+)?(?:let|var)\s+readOnlyGuardMessage\b")
_RO_REF_RE = re.compile(r"\breadOnlyGuardMessage\b")
_STRINGS_KV_RE = re.compile(r'"((?:[^"\\]|\\.)*)"\s*=\s*"(?:[^"\\]|\\.)*"\s*;')


_C_COMMENT_OR_STR_RE = re.compile(r'("(?:[^"\\]|\\.)*")|//[^\n]*|/\*.*?\*/', flags=re.S)


def _strip_c_comments(text: str) -> str:
    return _C_COMMENT_OR_STR_RE.sub(lambda m: m.group(1) or "", text)


def _norm_ident(name: str) -> str:
    return re.sub(r"[^a-z0-9]", "", name.lower())


def _extract_delimited_block(text: str, anchor_regex: str, open_ch: str, close_ch: str) -> str | None:
    m = re.search(anchor_regex, text, flags=re.S)
    start = text.find(open_ch, m.end() - 1) if m else -1
    if start < 0:
        return None
    depth = 0
    for i in range(start, len(text)):
        if text[i] == open_ch:
            depth += 1
        elif text[i] == close_ch:
            depth -= 1
            if depth == 0:
                return text[start + 1 : i]
    return None


def _parse_int_map(text: str, header_regex: str, item_regex: str) -> dict[int, str]:
    block = _extract_delimited_block(text, header_regex, "{", "}")
    if block is None:
        return {}
    return {int(m.group(2)): m.group(1) for m in re.finditer(item_regex, _strip_c_comments(block))}


def _parse_string_array_literal(text: str, anchor_regex: str) -> list[str]:
    block = _extract_delimited_block(text, anchor_regex, "[", "]")
    return re.findall(r'"([^"]*)"', _strip_c_comments(block)) if block is not None else []


def inspect_c_abi() -> dict[str, Any]:
    header_funcs: list[str] = []
    if FFI_HEADER.is_file():
        cleaned = _strip_c_comments(FFI_HEADER.read_text(encoding="utf-8"))
        body = re.sub(r'extern\s+"C"\s*\{', "", "\n".join(ln for ln in cleaned.splitlines() if not ln.lstrip().startswith("#")))
        for stmt in body.split(";"):
            s = " ".join(stmt.split()).strip()
            if s and not s.startswith(("typedef ", "}")):
                m = _C_HEADER_FN_RE.match(s)
                if m:
                    header_funcs.append(m.group(1))

    rust_funcs: list[str] = []
    if FFI_SRC_DIR.is_dir():
        for rs in sorted(FFI_SRC_DIR.rglob("*.rs")):
            rust_funcs.extend(_RUST_EXPORT_RE.findall(rs.read_text(encoding="utf-8")))

    hset, rset = set(header_funcs), set(rust_funcs)
    synced = FFI_HEADER.is_file() and SWIFT_FFI_HEADER.is_file() and FFI_HEADER.read_bytes() == SWIFT_FFI_HEADER.read_bytes()
    return {
        "headerCount": len(header_funcs),
        "rustExportCount": len(rust_funcs),
        "headerUniqueCount": len(hset),
        "rustUniqueCount": len(rset),
        "onlyInHeader": sorted(hset - rset),
        "onlyInRust": sorted(rset - hset),
        "swiftHeaderSynced": synced,
        "budgetMin": C_ABI_BUDGET_MIN,
        "budgetMax": C_ABI_BUDGET_MAX,
        "withinBudget": C_ABI_BUDGET_MIN <= len(header_funcs) <= C_ABI_BUDGET_MAX,
    }


def inspect_rust_actions() -> dict[str, Any]:
    names = re.findall(r'ActionDef\s*\{\s*name:\s*"([^"]+)"', ACTIONS_CATALOG.read_text(encoding="utf-8"), flags=re.S) if ACTIONS_CATALOG.is_file() else []
    return {"count": len(names), "actions": names}


def _check_int_map_parity(
    rust_label: str,
    swift_label: str,
    pair_label: str,
    r_map: dict[int, str],
    s_map: dict[int, str],
    want_len: int,
    has_swift: bool,
    mismatches: list[str],
    keys: list[int] | range | None = None,
) -> None:
    if len(r_map) != want_len:
        mismatches.append(f"Rust {rust_label} count={len(r_map)} != {want_len}")
    if has_swift and len(s_map) != want_len:
        mismatches.append(f"Swift {swift_label} count={len(s_map)} != {want_len}")
    if has_swift:
        for code in (keys if keys is not None else sorted(set(r_map) | set(s_map))):
            rn, sn = r_map.get(code), s_map.get(code)
            if rn is None or sn is None or _norm_ident(rn) != _norm_ident(sn):
                mismatches.append(f"{pair_label} {code} mismatch: Rust={rn!r} vs Swift={sn!r}")


def inspect_taxonomy_ssot() -> dict[str, Any]:
    """Validate 1:1 parity between Rust trove-types SSoT and Swift AssetTaxonomy/LibraryModels."""
    mismatches: list[str] = []
    rust_tax = RUST_TAXONOMY_RS.read_text(encoding="utf-8") if RUST_TAXONOMY_RS.is_file() else ""
    rust_lib = RUST_TYPES_LIB.read_text(encoding="utf-8") if RUST_TYPES_LIB.is_file() else ""
    swift_tax = SWIFT_TAXONOMY_FILE.read_text(encoding="utf-8") if SWIFT_TAXONOMY_FILE.is_file() else ""
    swift_models = SWIFT_LIBRARY_MODELS.read_text(encoding="utf-8") if SWIFT_LIBRARY_MODELS.is_file() else ""

    if not rust_tax:
        mismatches.append("missing trove-rs/crates/trove-types/src/taxonomy.rs")
    if not swift_tax:
        mismatches.append("missing native/TroveMac/Sources/TroveNative/Core/AssetTaxonomy.swift")

    enum_summary: dict[str, dict[str, int]] = {}
    for ename, want_len in (("AssetDomain", 9), ("AssetRepresentation", 4), ("CardGrammar", 8), ("CompoundKind", 16)):
        r_map = _parse_int_map(rust_tax, rf"\bpub\s+enum\s+{re.escape(ename)}\s*\{{", r"\b([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(\d+)\s*,?")
        s_map = _parse_int_map(swift_tax, rf"\benum\s+{re.escape(ename)}\b[^{{]*\{{", r"\bcase\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(\d+)\b")
        enum_summary[ename] = {"rust": len(r_map), "swift": len(s_map), "expected": want_len}
        _check_int_map_parity(ename, ename, ename, r_map, s_map, want_len, bool(swift_tax), mismatches)

    r_traits = _parse_int_map(rust_tax, r"\bpub\s+mod\s+trait_bits\s*\{", r"\bpub\s+const\s+([A-Z0-9_]+)\s*:\s*u64\s*=\s*1\s*<<\s*(\d+)\s*;")
    s_traits = _parse_int_map(swift_tax, r"\bstruct\s+AssetTraits\b[^{]*\{", r"\bstatic\s+let\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*AssetTraits\s*\(\s*rawValue\s*:\s*1\s*<<\s*(\d+)\s*\)")
    _check_int_map_parity("trait_bits", "AssetTraits", "AssetTraits bit", r_traits, s_traits, 64, bool(swift_tax), mismatches, range(64))

    rust_ext = _parse_string_array_literal(rust_lib, r"pub\s+const\s+KNOWN_EXT_TABLE\s*:\s*&\[&str\]\s*=\s*&\[")
    swift_ext = _parse_string_array_literal(swift_tax, r"static\s+let\s+staticLowerExtTable\s*:\s*\[String\]\s*=\s*\[")
    seen: set[str] = set()
    dup_exts = sorted({e for e in rust_ext if e and (e in seen or seen.add(e))})
    if dup_exts:
        mismatches.append(f"Rust KNOWN_EXT_TABLE contains duplicate extensions: {dup_exts}")
    if len(rust_ext) < 98:
        mismatches.append(f"Rust KNOWN_EXT_TABLE length={len(rust_ext)} < 98")
    if swift_tax:
        if len(swift_ext) < 98:
            mismatches.append(f"Swift staticLowerExtTable length={len(swift_ext)} < 98")
        elif rust_ext != swift_ext:
            if len(rust_ext) != len(swift_ext):
                mismatches.append(f"KNOWN_EXT_TABLE length drift: Rust={len(rust_ext)} vs Swift={len(swift_ext)}")
            n = min(len(rust_ext), len(swift_ext))
            diffs = [f"[{i}] {rust_ext[i]!r}!={swift_ext[i]!r}" for i in range(n) if rust_ext[i] != swift_ext[i]]
            if diffs:
                mismatches.append(f"KNOWN_EXT_TABLE[0..{n}] drift vs Swift: {', '.join(diffs[:6])}")

    mk_map = _parse_int_map(swift_models, r"\benum\s+MediaKind\b[^{]*\{", r"\bcase\s+([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(\d+)\b")
    has_model3d_8 = _norm_ident(mk_map.get(8, "")) == "model3d"
    if swift_models and not has_model3d_8:
        mismatches.append(f"Swift MediaKind missing case model3d = 8 (found: {mk_map.get(8)!r})")

    return {
        "rustTaxonomyPresent": bool(rust_tax),
        "swiftTaxonomyPresent": bool(swift_tax),
        "enums": enum_summary,
        "rustTraitBits": len(r_traits),
        "swiftTraitBits": len(s_traits),
        "rustExtTableLen": len(rust_ext),
        "swiftStaticExtTableLen": len(swift_ext),
        "duplicateRustExts": dup_exts,
        "swiftMediaKindModel3d": has_model3d_8,
        "mismatches": mismatches,
        "aligned": not mismatches,
    }


def inspect_swift() -> dict[str, Any]:
    prod_files = sorted(SWIFT_PROD_DIR.rglob("*.swift")) if SWIFT_PROD_DIR.is_dir() else []
    view_files = sorted(SWIFT_VIEWS_DIR.rglob("*.swift")) if SWIFT_VIEWS_DIR.is_dir() else []
    verify_files = sorted(SWIFT_VERIFY_DIR.rglob("*.swift")) if SWIFT_VERIFY_DIR.is_dir() else []

    observable_hits: list[str] = []
    readonly_defs: list[str] = []
    readonly_refs: dict[str, int] = {}

    # Single-pass scan over prod_files (checks @Observable and readOnlyGuardMessage together).
    for sf in prod_files:
        raw = sf.read_text(encoding="utf-8")
        rel = str(sf.relative_to(ROOT))
        if _OBSERVABLE_RE.search(_strip_c_comments(raw)):
            observable_hits.append(rel)
        if "readOnlyGuardMessage" in raw:
            refs = 0
            for line in raw.splitlines():
                code = re.sub(r"//.*$", "", line)
                if "readOnlyGuardMessage" not in code:
                    continue
                if _RO_DEF_RE.search(code):
                    readonly_defs.append(rel)
                else:
                    refs += len(_RO_REF_RE.findall(code))
            if refs:
                readonly_refs[rel] = refs

    for sf in verify_files:
        if _OBSERVABLE_RE.search(_strip_c_comments(sf.read_text(encoding="utf-8"))):
            observable_hits.append(str(sf.relative_to(ROOT)))

    xcstrings = (
        sorted(str(p.relative_to(ROOT)) for p in (ROOT / "native").rglob("*.xcstrings") if ".build" not in p.parts)
        if (ROOT / "native").is_dir()
        else []
    )

    lproj_langs: dict[str, int] = {}
    lproj_sets: dict[str, set[str]] = {}
    for res_dir in SWIFT_RES_DIRS:
        if not res_dir.is_dir():
            continue
        for lp in sorted(res_dir.glob("*.lproj")):
            sf = lp / "Localizable.strings"
            if lp.is_dir() and sf.is_file():
                keys = set(_STRINGS_KV_RE.findall(_strip_c_comments(sf.read_text(encoding="utf-8"))))
                lproj_langs[lp.name] = len(keys)
                lproj_sets[lp.name] = keys

    lproj_missing: dict[str, list[str]] = {}
    if len(lproj_sets) > 1:
        union_keys = set().union(*lproj_sets.values())
        lproj_missing = {lang: sorted(union_keys - ks)[:20] for lang, ks in lproj_sets.items() if union_keys - ks}

    return {
        "prodFiles": len(prod_files),
        "viewFiles": len(view_files),
        "verifyFiles": len(verify_files),
        "observableMacroFiles": observable_hits,
        "readOnlyGuardMessageDefs": readonly_defs,
        "readOnlyGuardMessageRefCount": sum(readonly_refs.values()),
        "readOnlyGuardMessageRefFiles": readonly_refs,
        "xcstringsFiles": xcstrings,
        "lprojLocalizations": lproj_langs,
        "lprojMissingKeys": lproj_missing,
    }


def inspect_extension() -> dict[str, Any]:
    if not EXT_MANIFEST.is_file():
        return {"manifestValid": False, "error": "extension/manifest.json missing"}
    try:
        m = json.loads(EXT_MANIFEST.read_text(encoding="utf-8"))
    except Exception as exc:
        return {"manifestValid": False, "error": str(exc)}

    missing = [js for cs in m.get("content_scripts", []) for js in cs.get("js", []) if not (EXT_DIR / js).is_file()]
    bg = (m.get("background") or {}).get("service_worker")
    if bg and not (EXT_DIR / bg).is_file():
        missing.append(bg)
    site_files = sorted((EXT_DIR / "sites").glob("*.js")) if (EXT_DIR / "sites").is_dir() else []
    registered_sites = {
        js
        for cs in m.get("content_scripts", [])
        for js in cs.get("js", [])
        if isinstance(js, str) and js.startswith("sites/") and js.endswith(".js")
    }
    unregistered_sites = sorted(f"sites/{p.name}" for p in site_files if f"sites/{p.name}" not in registered_sites)
    locale_counts: dict[str, int] = {}
    locale_sets: dict[str, set[str]] = {}
    locale_errors: list[str] = []
    locales_dir = EXT_DIR / "_locales"
    if locales_dir.is_dir():
        for lp in sorted(locales_dir.iterdir()):
            mf = lp / "messages.json"
            if lp.is_dir() and mf.is_file():
                try:
                    data = json.loads(mf.read_text(encoding="utf-8"))
                    if not isinstance(data, dict):
                        locale_errors.append(f"{lp.name}/messages.json is not a JSON object")
                        continue
                    locale_counts[lp.name] = len(data)
                    locale_sets[lp.name] = set(data.keys())
                except Exception as exc:
                    locale_errors.append(f"{lp.name}/messages.json invalid JSON: {exc}")
    locale_missing: dict[str, list[str]] = {}
    if len(locale_sets) > 1:
        union_keys = set().union(*locale_sets.values())
        locale_missing = {lang: sorted(union_keys - ks)[:20] for lang, ks in locale_sets.items() if union_keys - ks}
    return {
        "manifestValid": True,
        "version": m.get("version"),
        "defaultLocale": m.get("default_locale"),
        "commandsCount": len(m.get("commands") or {}),
        "siteAdapterCount": len(site_files),
        "expectedMinSiteAdapters": EXPECTED_MIN_SITE_ADAPTERS,
        "siteAdapters": [p.stem for p in site_files],
        "unregisteredSiteAdapters": unregistered_sites,
        "missingFiles": missing,
        "locales": locale_counts,
        "localeErrors": locale_errors,
        "localeMissingKeys": locale_missing,
    }


def inspect_raycast_extension() -> dict[str, Any]:
    if not RAYCAST_PKG.is_file():
        return {"present": False}
    try:
        pkg = json.loads(RAYCAST_PKG.read_text(encoding="utf-8"))
        if not isinstance(pkg, dict):
            return {"present": True, "valid": False, "error": "package.json is not a JSON object"}
    except Exception as exc:
        return {"present": True, "valid": False, "error": str(exc)}

    commands = pkg.get("commands") if isinstance(pkg.get("commands"), list) else []
    missing_entries: list[str] = []
    cmd_names: list[str] = []
    for cmd in commands:
        if not isinstance(cmd, dict) or not isinstance(cmd.get("name"), str) or not cmd["name"].strip():
            missing_entries.append("<invalid-command-entry>")
            continue
        cname = cmd["name"].strip()
        cmd_names.append(cname)
        if not any((RAYCAST_DIR / "src" / f"{cname}{ext}").is_file() for ext in (".tsx", ".ts", ".jsx", ".js")):
            missing_entries.append(f"src/{cname}.tsx")

    icon = pkg.get("icon")
    if isinstance(icon, str) and icon.strip() and not (RAYCAST_DIR / "assets" / icon.strip()).is_file():
        missing_entries.append(f"assets/{icon.strip()}")

    deps = pkg.get("dependencies") if isinstance(pkg.get("dependencies"), dict) else {}
    unexpected_deps = sorted(k for k in deps if k != "@raycast/api")
    return {
        "present": True,
        "valid": True,
        "name": pkg.get("name"),
        "commandsCount": len(cmd_names),
        "commands": cmd_names,
        "missingFiles": missing_entries,
        "unexpectedRuntimeDeps": unexpected_deps,
    }


def _inspect_macho_archs(bin_path: Path) -> list[str]:
    if bin_path.is_file() and shutil.which("lipo"):
        p = subprocess.run(["lipo", "-archs", str(bin_path)], capture_output=True, text=True)
        if p.returncode == 0 and p.stdout.strip():
            return p.stdout.strip().split()
    return []


def _inspect_macho_binary(bin_path: Path) -> tuple[list[str], list[str]]:
    verify_hits: list[str] = []
    if bin_path.is_file() and shutil.which("nm"):
        # Inspect all Mach-O slices (-arch all covers thin arm64, thin x86_64, and fat binaries).
        p_nm = subprocess.run(["nm", "-arch", "all", str(bin_path)], capture_output=True, text=True)
        sym_dump = (
            p_nm.stdout
            if p_nm.returncode == 0
            else (subprocess.run(["nm", str(bin_path)], capture_output=True, text=True).stdout or "")
        )
        verify_hits = [tok for tok in VERIFY_FORBIDDEN_SYMBOLS if tok in sym_dump]

    non_sys: list[str] = []
    if bin_path.is_file() and shutil.which("otool"):
        p = subprocess.run(["otool", "-arch", "all", "-L", str(bin_path)], capture_output=True, text=True)
        if p.returncode != 0:
            p = subprocess.run(["otool", "-L", str(bin_path)], capture_output=True, text=True)
        if p.returncode == 0:
            seen_non_sys: set[str] = set()
            for ln in p.stdout.splitlines():
                stripped = ln.strip()
                if not stripped or stripped.endswith(":"):
                    continue
                lib = stripped.split(" (")[0].strip()
                if lib and not lib.startswith(("/System/Library/Frameworks/", "/usr/lib/", "@rpath/libswift")):
                    if lib not in seen_non_sys:
                        seen_non_sys.add(lib)
                        non_sys.append(lib)
    return verify_hits, non_sys


def inspect_app_bundle(app_path: Path, max_mib: float | None = None) -> dict[str, Any]:
    if not app_path.is_dir():
        return {"present": False, "path": str(app_path)}

    du_kib: int | None = None
    if shutil.which("du"):
        p = subprocess.run(["du", "-sk", str(app_path)], capture_output=True, text=True)
        if p.returncode == 0 and p.stdout.strip():
            du_kib = int(p.stdout.split()[0])
    size_mib = (
        round(du_kib / 1024.0, 2)
        if du_kib is not None
        else round(sum(p.stat().st_size for p in app_path.rglob("*") if p.is_file() and not p.is_symlink()) / (1024.0 * 1024.0), 2)
    )

    macos_dir = app_path / "Contents" / "MacOS"
    exe = macos_dir / "TroveNative"
    cli = macos_dir / "trove"
    exe_archs = _inspect_macho_archs(exe)
    verify_hits, non_sys = _inspect_macho_binary(exe)

    cli_present = cli.is_file()
    cli_archs = _inspect_macho_archs(cli) if cli_present else []
    cli_size_mib = round(cli.stat().st_size / (1024.0 * 1024.0), 2) if cli_present else 0.0
    cli_verify_hits, cli_non_sys = _inspect_macho_binary(cli) if cli_present else ([], [])

    # Also guard any other executable in Contents/MacOS/ so no extra companion leaks symbols or non-system dylibs.
    extra_verify_hits: dict[str, list[str]] = {}
    extra_non_sys: dict[str, list[str]] = {}
    macos_bins: list[str] = []
    if macos_dir.is_dir():
        for cand in sorted(macos_dir.iterdir()):
            if not cand.is_file():
                continue
            macos_bins.append(cand.name)
            if cand.name in ("TroveNative", "trove"):
                continue
            ev, en = _inspect_macho_binary(cand)
            if ev:
                extra_verify_hits[cand.name] = ev
            if en:
                extra_non_sys[cand.name] = en

    plist_path = app_path / "Contents" / "Info.plist"
    ns_services_msgs: list[str] = []
    min_os_ver: str | None = None
    plist_error: str | None = None
    if plist_path.is_file():
        try:
            with plist_path.open("rb") as pf:
                plist_doc = plistlib.load(pf)
            if isinstance(plist_doc, dict):
                raw_min_os = plist_doc.get("LSMinimumSystemVersion")
                if isinstance(raw_min_os, str) and raw_min_os.strip():
                    min_os_ver = raw_min_os.strip()
            raw_services = plist_doc.get("NSServices") if isinstance(plist_doc, dict) else None
            if isinstance(raw_services, list):
                for entry in raw_services:
                    if isinstance(entry, dict) and isinstance(entry.get("NSMessage"), str):
                        ns_services_msgs.append(entry["NSMessage"])
        except Exception as exc:
            plist_error = str(exc)
    missing_ns_services = [s for s in EXPECTED_NS_SERVICES if s not in ns_services_msgs]

    res_dir = app_path / "Contents" / "Resources"
    return {
        "present": True,
        "path": str(app_path),
        "archs": exe_archs,
        "minimumSystemVersion": min_os_ver,
        "sizeMiB": size_mib,
        "warnMiB": APP_WARN_MIB,
        "maxMiB": max_mib,
        "exceedsWarn": size_mib > APP_WARN_MIB,
        "exceedsMax": bool(max_mib is not None and size_mib > max_mib),
        "macosBinaries": macos_bins,
        "verifySymbolsLeaked": verify_hits,
        "nonSystemDylibs": non_sys,
        "bundledCliPresent": cli_present,
        "bundledCliArchs": cli_archs,
        "bundledCliSizeMiB": cli_size_mib,
        "bundledCliVerifySymbolsLeaked": cli_verify_hits,
        "bundledCliNonSystemDylibs": cli_non_sys,
        "extraBinVerifySymbolsLeaked": extra_verify_hits,
        "extraBinNonSystemDylibs": extra_non_sys,
        "infoPlistError": plist_error,
        "nsServicesMessages": ns_services_msgs,
        "missingNsServices": missing_ns_services,
        "hasPrecompiledMetallib": any((res_dir / n).is_file() for n in ("TroveWall.metallib", "default.metallib")),
        "bundledLproj": sorted(p.name for p in res_dir.glob("*.lproj") if p.is_dir()) if res_dir.is_dir() else [],
    }


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description="Trove 全仓 SSoT 与工程红线静态检查")
    ap.add_argument("--strict", action="store_true", help="严格模式：违反任一工程红线返回退出码 1")
    ap.add_argument("--require-app", action="store_true", help="要求 dist/TroveNative.app 必须存在并通过检查")
    ap.add_argument("--skip-app", action="store_true", help="跳过 dist/TroveNative.app 包体扫描（与 --require-app 互斥）")
    ap.add_argument("--app", default=str(DEFAULT_APP), help="指定待检查的 TroveNative.app 路径")
    ap.add_argument("--max-readonly-guard", type=int, default=0, help="限制 readOnlyGuardMessage 静态调用点上限（默认 0）")
    ap.add_argument("--max-app-mib", type=float, default=None, help="可选：显式指定 TroveNative.app 体积硬上限（MiB）")
    ap.add_argument("--json", action="store_true", help="以 JSON 格式输出完整报告")
    args = ap.parse_args(argv[1:])
    if args.skip_app and args.require_app:
        ap.error("--skip-app 与 --require-app 不能同时使用")

    c_abi, actions, taxonomy = inspect_c_abi(), inspect_rust_actions(), inspect_taxonomy_ssot()
    swift, ext, raycast = inspect_swift(), inspect_extension(), inspect_raycast_extension()
    ver, ver_src, ver_diffs, ver_targets = sync_version.check_or_sync(source="auto", check=True)
    app_path = Path(args.app)
    app: dict[str, Any] = (
        {"present": False, "skipped": True, "path": str(app_path)}
        if args.skip_app
        else inspect_app_bundle(app_path, max_mib=args.max_app_mib)
    )

    errors: list[str] = []
    warnings: list[str] = []
    if c_abi["onlyInHeader"] or c_abi["onlyInRust"]:
        errors.append(f"C-ABI 声明与 Rust 导出不一致: onlyInHeader={c_abi['onlyInHeader']} onlyInRust={c_abi['onlyInRust']}")
    if not c_abi["withinBudget"]:
        errors.append(f"C-ABI 函数数 {c_abi['headerCount']} 超出预算 [{c_abi['budgetMin']}, {c_abi['budgetMax']}]")
    if not c_abi["swiftHeaderSynced"]:
        errors.append("native/TroveMac/Sources/CTroveFFI/include/trove_ffi.h 与 trove-rs 源头文件不同步")
    if not taxonomy["aligned"]:
        errors.append(f"资产分类体系 SSoT（Rust trove-types <-> Swift AssetTaxonomy）漂移: {'; '.join(taxonomy['mismatches'][:6])}")
    if swift["observableMacroFiles"]:
        errors.append(f"检测到禁止的 @Observable 宏: {swift['observableMacroFiles']}")
    if swift["xcstringsFiles"]:
        errors.append(f"检测到破坏纯 CLT 构建的 .xcstrings 文件: {swift['xcstringsFiles']}")
    if swift["lprojMissingKeys"]:
        errors.append(f"本地化 .lproj 存在缺失键: {list(swift['lprojMissingKeys'].keys())}")
    if swift["readOnlyGuardMessageRefCount"] > args.max_readonly_guard:
        errors.append(f"readOnlyGuardMessage 静态调用残留 {swift['readOnlyGuardMessageRefCount']} 处，超过上限 {args.max_readonly_guard}")
    elif swift["readOnlyGuardMessageRefCount"] > 0:
        warnings.append(f"readOnlyGuardMessage 静态调用仍有 {swift['readOnlyGuardMessageRefCount']} 处（分布在 {len(swift['readOnlyGuardMessageRefFiles'])} 个文件中）")
    if not ext.get("manifestValid"):
        errors.append(f"extension/manifest.json 无效: {ext.get('error')}")
    if ext.get("missingFiles"):
        errors.append(f"extension/manifest.json 引用了缺失文件: {ext['missingFiles']}")
    if ext.get("unregisteredSiteAdapters"):
        errors.append(f"extension/sites/ 存在未在 manifest.json 注册的站点适配器: {ext['unregisteredSiteAdapters']}")
    if ext.get("manifestValid") and ext.get("siteAdapterCount", 0) < EXPECTED_MIN_SITE_ADAPTERS:
        errors.append(f"extension/sites/ 站点适配器数量 {ext.get('siteAdapterCount', 0)} < 预期基线 {EXPECTED_MIN_SITE_ADAPTERS}")
    if ext.get("localeErrors"):
        errors.append(f"extension/_locales 无效: {ext['localeErrors']}")
    if ext.get("localeMissingKeys"):
        errors.append(f"extension/_locales 存在缺失键: {list(ext['localeMissingKeys'].keys())}")
    if raycast.get("present"):
        if not raycast.get("valid"):
            errors.append(f"integrations/raycast/package.json 无效: {raycast.get('error')}")
        if raycast.get("missingFiles"):
            errors.append(f"integrations/raycast 缺失声明文件: {raycast['missingFiles']}")
        if raycast.get("unexpectedRuntimeDeps"):
            errors.append(f"integrations/raycast 引入了非轻量运行时依赖（仅允许 @raycast/api）: {raycast['unexpectedRuntimeDeps']}")
    if ver_diffs:
        errors.append("版本不一致: " + "; ".join(ver_diffs))

    if app["present"]:
        if args.max_app_mib is not None and app["exceedsMax"]:
            errors.append(f"TroveNative.app 体积 {app['sizeMiB']} MiB 超过显式上限 {args.max_app_mib} MiB")
        elif app["exceedsWarn"]:
            warnings.append(f"TroveNative.app 体积 {app['sizeMiB']} MiB 超过软预算预警线 {APP_WARN_MIB} MiB（仅提示，不阻断）")
        if app["verifySymbolsLeaked"]:
            errors.append(f"生产二进制泄漏验证符号: {app['verifySymbolsLeaked']}")
        if app["nonSystemDylibs"]:
            errors.append(f"生产二进制链接了非系统库: {app['nonSystemDylibs']}")
        if app["bundledCliVerifySymbolsLeaked"]:
            errors.append(f"内置伴生 CLI (Contents/MacOS/trove) 泄漏验证符号: {app['bundledCliVerifySymbolsLeaked']}")
        if app["bundledCliNonSystemDylibs"]:
            errors.append(f"内置伴生 CLI (Contents/MacOS/trove) 链接了非系统库: {app['bundledCliNonSystemDylibs']}")
        if app["extraBinVerifySymbolsLeaked"]:
            errors.append(f"Contents/MacOS 附加二进制泄漏验证符号: {app['extraBinVerifySymbolsLeaked']}")
        if app["extraBinNonSystemDylibs"]:
            errors.append(f"Contents/MacOS 附加二进制链接了非系统库: {app['extraBinNonSystemDylibs']}")
        if app["infoPlistError"]:
            errors.append(f"Contents/Info.plist 解析失败: {app['infoPlistError']}")
        elif app["missingNsServices"]:
            errors.append(f"Contents/Info.plist 缺少 NSServices 声明: {app['missingNsServices']}")
    elif args.require_app:
        errors.append(f"未找到待验证的 App 包体: {app['path']}")

    report = {
        "version": {"value": ver, "source": ver_src, "targets": ver_targets, "diffs": ver_diffs},
        "cAbi": c_abi,
        "rustActions": {"count": actions["count"]},
        "taxonomy": taxonomy,
        "swift": swift,
        "extension": ext,
        "raycast": raycast,
        "app": app,
        "warnings": warnings,
        "errors": errors,
        "passed": not errors,
    }
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        print("=== Trove SSoT 契约与工程红线检查 ===")
        print(f"版本同步     : {ver}（主源 {ver_src}，{ver_targets} 处目标，差异 {len(ver_diffs)}）")
        print(f"C-ABI 函数   : 头文件 {c_abi['headerCount']} / Rust 导出 {c_abi['rustExportCount']}（预算 {C_ABI_BUDGET_MIN}..={C_ABI_BUDGET_MAX}，CTroveFFI 同步={'OK' if c_abi['swiftHeaderSynced'] else 'DIFF'}）")
        print(f"Rust Actions : {actions['count']} 个（catalog.rs）")
        print(f"资产分类SSoT : {'OK' if taxonomy['aligned'] else 'DIFF'}（Traits {taxonomy['rustTraitBits']}/{taxonomy['swiftTraitBits']}b / EXT {taxonomy['rustExtTableLen']} 项 / MediaKind.model3d={'OK' if taxonomy['swiftMediaKindModel3d'] else 'MISS'}）")
        print(f"Swift 源码   : 生产 {swift['prodFiles']} 文件 / Views {swift['viewFiles']} / Verify {swift['verifyFiles']} / @Observable={len(swift['observableMacroFiles'])} / .xcstrings={len(swift['xcstringsFiles'])}")
        print(f"只读静态文案 : readOnlyGuardMessage 调用点 {swift['readOnlyGuardMessageRefCount']} 处（定义 {len(swift['readOnlyGuardMessageDefs'])} 处）")
        if swift["lprojLocalizations"]:
            print(f"本地化资源   : {swift['lprojLocalizations']}")
        print(f"浏览器扩展   : v{ext.get('version', '?')} / {ext.get('siteAdapterCount', 0)} 个站点适配器 / {ext.get('commandsCount', 0)} 个快捷键命令")
        if raycast.get("present"):
            print(f"Raycast 扩展 : {raycast.get('commandsCount', 0)} 个命令（{', '.join(raycast.get('commands', []))}）/ 轻量依赖={'OK' if not raycast.get('unexpectedRuntimeDeps') else 'DIFF'}")
        if app["present"]:
            budget = f"软预算 <= {APP_WARN_MIB} MiB / 显式上限 <= {args.max_app_mib} MiB" if args.max_app_mib is not None else f"软预算预警线 <= {APP_WARN_MIB} MiB，无硬阻断"
            cli_tag = f"YES({app['bundledCliSizeMiB']:.2f} MiB)" if app["bundledCliPresent"] else "NO"
            total_verify = len(app["verifySymbolsLeaked"]) + len(app["bundledCliVerifySymbolsLeaked"]) + sum(len(v) for v in app["extraBinVerifySymbolsLeaked"].values())
            total_nonsys = len(app["nonSystemDylibs"]) + len(app["bundledCliNonSystemDylibs"]) + sum(len(v) for v in app["extraBinNonSystemDylibs"].values())
            arch_tag = "+".join(app["archs"]) if app.get("archs") else "?"
            min_os_tag = app.get("minimumSystemVersion") or "?"
            print(f"生产包体     : {app['sizeMiB']:.2f} MiB（{budget}） / arch={arch_tag} / minOS={min_os_tag} / CLI={cli_tag} / NSServices={len(app['nsServicesMessages'])} / 验证符号={total_verify} / 非系统库={total_nonsys} / metallib={'YES' if app['hasPrecompiledMetallib'] else 'NO(CLT fallback)'}")
        elif app.get("skipped"):
            print(f"生产包体     : 已跳过（--skip-app，{app['path']}）")
        else:
            print(f"生产包体     : 未构建（{app['path']}）")
        for w in warnings:
            print(f"[WARN] {w}")
        for e in errors:
            print(f"[FAIL] {e}", file=sys.stderr)
        if not errors:
            print("[PASS] 全部 SSoT 与工程红线校验通过")
    return 1 if (args.strict and errors) else 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
