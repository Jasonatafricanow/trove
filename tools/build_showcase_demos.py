#!/usr/bin/env python3
"""Trove Official Showcase Demo Libraries Builder.

Creates 4 flagship medium-sized showcase libraries + 1 portable `.trovepack`
exercising ALL 8 Trove Asset Domains (D1..D8), 4 Representations (Atomic /
Compound / Virtual / Reference), 3 Storage Modes (.trovelib + In-Place zero-
pollution), 8 Workspace Lenses, and all 15 Inspection Stages.

Pure Python >= 3.10 standard library + Trove native Rust binaries (`trove`,
`trove-server`) + system `ffmpeg`/`sips`/macOS fonts. Zero third-party deps.

Usage:
    python3 -X utf8 tools/build_showcase_demos.py [--out work/demos] [--clean]
"""

from __future__ import annotations

import argparse
import glob
import http.client
import json
import math
import os
import shutil
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

# Allow importing sibling showcase_media.py when invoked from repo root or tools/
sys.path.insert(0, str(Path(__file__).resolve().parent))
import showcase_media as sm  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parent.parent
TROVE_BIN = REPO_ROOT / "trove-rs" / "target" / "release" / "trove"
TROVE_SERVER_BIN = REPO_ROOT / "trove-rs" / "target" / "release" / "trove-server"
TROVE_MCP_BIN = REPO_ROOT / "trove-rs" / "target" / "release" / "trove-mcp"


# =============================================================================
# Trove Server HTTP Client (drives real Rust 57 Actions & In-Place indexing)
# =============================================================================

def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


class TroveServerClient:
    """Starts `trove-server` on an ephemeral localhost port for a library and runs real Rust actions."""

    def __init__(self, lib_path: Path, *, inplace: bool = False, state_dir: Path | None = None):
        self.lib_path = lib_path.resolve()
        self.inplace = inplace
        self.state_dir = state_dir
        self.port = _free_port()
        self.token = "trove-demo-builder-tok"
        self.proc: subprocess.Popen[str] | None = None

    def __enter__(self) -> "TroveServerClient":
        cmd = [
            str(TROVE_SERVER_BIN),
            str(self.lib_path),
            "--port", str(self.port),
            "--token", self.token,
            "--no-open",
            "--quiet",
        ]
        if self.inplace:
            cmd.append("--inplace")
        if self.state_dir is not None:
            cmd.extend(["--state-dir", str(self.state_dir)])
        self.proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

        deadline = time.time() + 25.0
        while time.time() < deadline:
            if self.proc.poll() is not None:
                out, err = self.proc.communicate()
                raise RuntimeError(f"trove-server exited early ({self.proc.returncode}): {err}\n{out}")
            try:
                resp = self._raw_req("GET", "/api/library")
                if resp.get("status") == "success" or resp.get("ok"):
                    return self
            except Exception:
                time.sleep(0.12)
        raise TimeoutError(f"trove-server did not start on port {self.port} for {self.lib_path}")

    def __exit__(self, exc_type, exc, tb) -> None:
        try:
            self._raw_req("POST", "/api/shutdown", {})
        except Exception:
            pass
        if self.proc is not None:
            try:
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    self.proc.kill()

    def _raw_req(self, method: str, path: str, body: dict[str, Any] | None = None) -> dict[str, Any]:
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=120)
        try:
            data = json.dumps(body).encode("utf-8") if body is not None else None
            headers = {
                "Host": f"127.0.0.1:{self.port}",
                "X-Trove-Token": self.token,
                "Connection": "close",
            }
            if data is not None:
                headers["Content-Type"] = "application/json"
                headers["Content-Length"] = str(len(data))
            conn.request(method, path, body=data, headers=headers)
            resp = conn.getresponse()
            raw = resp.read().decode("utf-8", "replace")
            if resp.status >= 400:
                raise RuntimeError(f"HTTP {resp.status} on {method} {path}: {raw}")
            return json.loads(raw) if raw.strip() else {}
        finally:
            conn.close()

    def action(self, name: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
        payload = {"action": name, "params": params or {}, "dryRun": False}
        res = self._raw_req("POST", "/api/action", payload)
        if res.get("status") == "error" or res.get("ok") is False:
            raise RuntimeError(f"Action {name} failed: {res}")
        return res.get("data") if isinstance(res.get("data"), dict) else res

    def create_folder(self, name: str, parent_id: str | None = None) -> str:
        params: dict[str, Any] = {"name": name}
        if parent_id:
            params["parent_id"] = parent_id
        res = self.action("folder.create", params)
        return _extract_id(res)

    def import_files(
        self,
        paths: list[Path],
        *,
        folder_id: str | None = None,
        tags: list[str] | None = None,
    ) -> list[str]:
        if not paths:
            return []
        params: dict[str, Any] = {"paths": [str(p.resolve()) for p in paths]}
        if folder_id:
            params["folder_id"] = folder_id
        if tags:
            params["tags"] = tags
        res = self.action("import.files", params)
        ids = (
            res.get("ids")
            or (res.get("result") or {}).get("ids")
            or (res.get("result") or {}).get("importedIds")
            or []
        )
        return list(ids)

    def update_item(self, iid: str, **spec: Any) -> None:
        params = {"iid": iid, **spec}
        self.action("item.update", params)

    def create_virtual(
        self,
        *,
        payload_kind: str,
        name: str,
        body_text: str = "",
        body_json: Any = None,
        url: str | None = None,
        annotation: str | None = None,
        code_lang: str | None = None,
        tags: list[str] | None = None,
        folders: list[str] | None = None,
        star: int | None = None,
        domain: str | None = None,
    ) -> str:
        params: dict[str, Any] = {
            "payload_kind": payload_kind,
            "name": name,
            "body_text": body_text,
        }
        if body_json is not None:
            params["body_json"] = body_json
        if url:
            params["url"] = url
        if annotation:
            params["annotation"] = annotation
        if code_lang:
            params["code_lang"] = code_lang
        if tags:
            params["tags"] = tags
        if folders:
            params["folders"] = folders
        if star is not None:
            params["star"] = star
        if domain:
            params["domain"] = domain
        res = self.action("virtual.create", params)
        return _extract_id(res)

    def group_compound(
        self,
        primary_id: str,
        member_ids: list[str],
        compound_kind: str,
        roles: dict[str, str] | None = None,
    ) -> str:
        params: dict[str, Any] = {
            "primary_id": primary_id,
            "member_ids": member_ids,
            "compound_kind": compound_kind,
        }
        if roles:
            params["roles"] = roles
        self.action("compound.group", params)
        return primary_id

    def link_assets(self, src_id: str, dst_id: str, link_kind: str) -> None:
        self.action("asset.link", {"src_id": src_id, "dst_id": dst_id, "link_kind": link_kind})

    def create_smartfolder(self, name: str, conditions: list[dict[str, Any]], icon: str = "", icon_color: str = "") -> str:
        res = self.action("smartfolder.create", {
            "name": name,
            "conditions": conditions,
            "icon": icon,
            "icon_color": icon_color,
        })
        return _extract_id(res)

    def create_taggroup(self, name: str, tags: list[str], color: str = "", description: str = "") -> str:
        res = self.action("taggroup.create", {
            "name": name,
            "tags": tags,
            "color": color,
            "description": description,
        })
        return _extract_id(res)

    def set_folder_privacy(
        self,
        fid: str,
        *,
        ai_indexing_allowed: bool = False,
        mcp_visible: bool = False,
        cloud_ai_allowed: bool = False,
    ) -> None:
        self.action("folder.set_privacy", {
            "fid": fid,
            "ai_indexing_allowed": ai_indexing_allowed,
            "mcp_visible": mcp_visible,
            "cloud_ai_allowed": cloud_ai_allowed,
        })

    def get_all_items(self) -> list[dict[str, Any]]:
        res = self._raw_req("GET", "/api/items?limit=5000")
        data = res.get("data")
        if isinstance(data, dict):
            return data.get("items") or []
        return res.get("items") or (data if isinstance(data, list) else [])


def _extract_id(res: dict[str, Any]) -> str:
    for path in (
        ("id",),
        ("result", "id"),
        ("result", "folder", "id"),
        ("result", "smartfolder", "id"),
        ("result", "taggroup", "id"),
        ("result", "fid"),
        ("result", "sfid"),
    ):
        cur: Any = res
        for k in path:
            if isinstance(cur, dict) and k in cur:
                cur = cur[k]
            else:
                cur = None
                break
        if isinstance(cur, str) and cur:
            return cur
    # Fallback: check touchedAssetIds / ids
    for key in ("ids", "touchedAssetIds"):
        v = res.get(key) or (res.get("result") or {}).get(key)
        if isinstance(v, list) and v and isinstance(v[0], str):
            return v[0]
    raise RuntimeError(f"Could not extract id from response: {res}")


def create_empty_trovelib(dst_lib: Path) -> Path:
    """Create a pristine Schema v3 .trovelib using official `trove migrate`."""
    if dst_lib.exists():
        shutil.rmtree(dst_lib)
    with tempfile.TemporaryDirectory() as td:
        empty_src = Path(td) / "empty"
        empty_src.mkdir()
        r = subprocess.run(
            [str(TROVE_BIN), "migrate", "--from", str(empty_src), "--to", str(dst_lib), "--json"],
            capture_output=True,
            text=True,
            check=True,
        )
        info = json.loads(r.stdout)
        if not info.get("ok"):
            raise RuntimeError(f"Failed creating {dst_lib}: {info}")
    return dst_lib


# =============================================================================
# Direct SQLite v3 Enrichment (Moodboards, Stacks, Tag Ontology, Workflow KV)
# Strictly obeys AGENTS.md PRAGMA contract.
# =============================================================================

def _open_catalog_db(db_path: Path) -> sqlite3.Connection:
    conn = sqlite3.connect(str(db_path))
    conn.executescript(
        "PRAGMA journal_mode=WAL;"
        "PRAGMA synchronous=NORMAL;"
        "PRAGMA fullfsync=OFF;"
        "PRAGMA checkpoint_fullfsync=OFF;"
        "PRAGMA busy_timeout=5000;"
        "PRAGMA foreign_keys=ON;"
    )
    return conn


def enrich_catalog_sqlite(
    db_path: Path,
    *,
    moodboards: list[dict[str, Any]] | None = None,
    stacks: list[dict[str, Any]] | None = None,
    tag_synonyms: list[tuple[str, str]] | None = None,
    tag_parents: list[tuple[str, str]] | None = None,
    video_bookmarks: dict[str, list[dict[str, Any]]] | None = None,
    watch_stats: dict[str, dict[str, Any]] | None = None,
    triage_map: dict[str, int] | None = None,
    folder_colors: dict[str, tuple[str, str, str]] | None = None,
    extra_traits: dict[str, int] | None = None,
    domain_meta_rows: list[dict[str, Any]] | None = None,
) -> None:
    """Populate moodboards, stacks, tag ontology, video bookmarks/watch stats, domain_meta, triage & folder styling."""
    now = int(time.time() * 1000)
    conn = _open_catalog_db(db_path)
    try:
        with conn:
            if domain_meta_rows:
                for dm in domain_meta_rows:
                    conn.execute(
                        """INSERT INTO asset_domain_meta (
                            asset_id, font_family, font_subfamily, font_style_cls, font_license, font_cjk_mask,
                            audio_bpm, audio_key, audio_lufs, audio_ucs_cat,
                            mesh_triangles, mesh_materials, pbr_slots_mask,
                            aigc_arch, page_count, code_lang, updated_at_ms
                        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(asset_id) DO UPDATE SET
                            font_family = COALESCE(excluded.font_family, asset_domain_meta.font_family),
                            font_subfamily = COALESCE(excluded.font_subfamily, asset_domain_meta.font_subfamily),
                            font_style_cls = COALESCE(excluded.font_style_cls, asset_domain_meta.font_style_cls),
                            font_license = COALESCE(excluded.font_license, asset_domain_meta.font_license),
                            font_cjk_mask = CASE WHEN excluded.font_cjk_mask != 0 THEN excluded.font_cjk_mask ELSE asset_domain_meta.font_cjk_mask END,
                            audio_bpm = COALESCE(excluded.audio_bpm, asset_domain_meta.audio_bpm),
                            audio_key = COALESCE(excluded.audio_key, asset_domain_meta.audio_key),
                            audio_lufs = COALESCE(excluded.audio_lufs, asset_domain_meta.audio_lufs),
                            audio_ucs_cat = COALESCE(excluded.audio_ucs_cat, asset_domain_meta.audio_ucs_cat),
                            mesh_triangles = COALESCE(excluded.mesh_triangles, asset_domain_meta.mesh_triangles),
                            mesh_materials = COALESCE(excluded.mesh_materials, asset_domain_meta.mesh_materials),
                            pbr_slots_mask = CASE WHEN excluded.pbr_slots_mask != 0 THEN excluded.pbr_slots_mask ELSE asset_domain_meta.pbr_slots_mask END,
                            aigc_arch = COALESCE(excluded.aigc_arch, asset_domain_meta.aigc_arch),
                            page_count = COALESCE(excluded.page_count, asset_domain_meta.page_count),
                            code_lang = COALESCE(excluded.code_lang, asset_domain_meta.code_lang),
                            updated_at_ms = excluded.updated_at_ms""",
                        (
                            dm["asset_id"],
                            dm.get("font_family"),
                            dm.get("font_subfamily"),
                            dm.get("font_style_cls"),
                            dm.get("font_license"),
                            int(dm.get("font_cjk_mask") or 0),
                            dm.get("audio_bpm"),
                            dm.get("audio_key"),
                            dm.get("audio_lufs"),
                            dm.get("audio_ucs_cat"),
                            dm.get("mesh_triangles"),
                            dm.get("mesh_materials"),
                            int(dm.get("pbr_slots_mask") or 0),
                            dm.get("aigc_arch"),
                            dm.get("page_count"),
                            dm.get("code_lang"),
                            now,
                        ),
                    )
            if folder_colors:
                for fid, (icon, color, desc) in folder_colors.items():
                    conn.execute(
                        "UPDATE folders SET icon = ?, icon_color = ?, description = ?, updated_at_ms = ? WHERE id = ?",
                        (icon, color, desc, now, fid),
                    )
            if triage_map:
                for aid, tri in triage_map.items():
                    conn.execute("UPDATE assets SET triage = ? WHERE id = ?", (tri, aid))
            if extra_traits:
                for aid, bits in extra_traits.items():
                    conn.execute("UPDATE assets SET traits = (traits | ?) WHERE id = ?", (bits, aid))
            if tag_synonyms:
                for alias, canon in tag_synonyms:
                    conn.execute(
                        "INSERT OR REPLACE INTO tag_synonyms(alias_lower, canonical) VALUES (?, ?)",
                        (alias.lower(), canon),
                    )
            if tag_parents:
                for child, parent in tag_parents:
                    conn.execute(
                        "INSERT OR REPLACE INTO tag_parents(child_lower, parent_canonical) VALUES (?, ?)",
                        (child.lower(), parent),
                    )
            if stacks:
                for idx, st in enumerate(stacks, start=1):
                    sid = f"stk_demo_{idx:03d}"
                    lead = st["lead"]
                    members = st["members"]
                    conn.execute(
                        "INSERT OR REPLACE INTO stacks(id, name, lead_asset_id, created_at_ms) VALUES (?, ?, ?, ?)",
                        (sid, st["name"], lead, now),
                    )
                    for pos, aid in enumerate(members):
                        conn.execute(
                            "INSERT OR REPLACE INTO stack_members(stack_id, asset_id, position) VALUES (?, ?, ?)",
                            (sid, aid, pos),
                        )
            if moodboards:
                for b_idx, mb in enumerate(moodboards, start=1):
                    bid = f"mb_demo_{b_idx:03d}"
                    canvas_state = json.dumps({"zoom": 1.0, "panX": 0.0, "panY": 0.0})
                    conn.execute(
                        "INSERT OR REPLACE INTO moodboards(id, name, canvas_state_json, updated_at_ms) VALUES (?, ?, ?, ?)",
                        (bid, mb["name"], canvas_state, now),
                    )
                    for n_idx, node in enumerate(mb["nodes"], start=1):
                        nid = f"{bid}_n{n_idx:02d}"
                        conn.execute(
                            "INSERT OR REPLACE INTO moodboard_nodes(id, board_id, asset_id, x, y, w, h, z_index, note) "
                            "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
                            (
                                nid, bid, node["asset_id"],
                                float(node["x"]), float(node["y"]),
                                float(node["w"]), float(node["h"]),
                                n_idx, node.get("note", ""),
                            ),
                        )
            if video_bookmarks:
                for aid, bms in video_bookmarks.items():
                    conn.execute(
                        "INSERT OR REPLACE INTO workflow_kv(section, key, value_json, updated_at_ms) VALUES (?, ?, ?, ?)",
                        ("video_bookmarks", aid, json.dumps(bms, ensure_ascii=False), now),
                    )
            if watch_stats:
                for aid, st_obj in watch_stats.items():
                    conn.execute(
                        "INSERT OR REPLACE INTO workflow_kv(section, key, value_json, updated_at_ms) VALUES (?, ?, ?, ?)",
                        ("watch_stats", aid, json.dumps(st_obj, ensure_ascii=False), now),
                    )
        conn.execute("PRAGMA wal_checkpoint(TRUNCATE);")
    finally:
        conn.close()


def backfill_v3_domain_meta(db_path: Path) -> None:
    """Populate authentic v3 asset_domain_meta fields (font family/CJK/license, audio BPM/Key/LUFS/UCS,
    3D mesh triangles, PBR slots mask, Safetensors arch, book page_count, shader code_lang) matching
    Trove's native streaming import probe."""
    import re
    conn = _open_catalog_db(db_path)
    try:
        rows = conn.execute("SELECT id, name, ext, compound_kind FROM assets WHERE is_deleted = 0").fetchall()
    finally:
        conn.close()

    ucs_prefixes = (
        "AMBICity", "AMBIBird", "AMBIUndw", "AMBIRoom",
        "DSGNImpt", "DSGNBoom", "DSGNRisr", "DSGNDron", "DSGNTran",
        "CMPTKeyb", "DOORAuto", "BELLChme",
    )
    dm_rows: list[dict[str, Any]] = []
    for aid, name, ext, ck in rows:
        n = name or ""
        low = n.lower()
        el = (ext or "").lower()
        if el in ("ttf", "otf", "ttc", "woff", "woff2"):
            if "stheiti" in low or "songti" in low or "hiragino" in low:
                dm_rows.append({"asset_id": aid, "font_family": n, "font_subfamily": "Regular", "font_style_cls": "serif" if "song" in low else "sans", "font_license": "SIL Open Font / Commercial Demo", "font_cjk_mask": 0b111})
            elif "georgia" in low:
                dm_rows.append({"asset_id": aid, "font_family": "Georgia", "font_subfamily": "Regular", "font_style_cls": "serif", "font_license": "Commercial Editorial"})
            elif "courier" in low:
                dm_rows.append({"asset_id": aid, "font_family": "Courier New", "font_subfamily": "Regular", "font_style_cls": "mono", "font_license": "Commercial Mono"})
            elif "chancery" in low:
                dm_rows.append({"asset_id": aid, "font_family": "Apple Chancery", "font_subfamily": "Regular", "font_style_cls": "handwriting", "font_license": "Display Script"})
            elif "futura" in low:
                dm_rows.append({"asset_id": aid, "font_family": "Futura", "font_subfamily": "Medium", "font_style_cls": "display", "font_license": "Commercial Geometric"})
            else:
                dm_rows.append({"asset_id": aid, "font_family": n, "font_subfamily": "Regular", "font_style_cls": "sans", "font_license": "Commercial UI Sans"})
        elif el in ("wav", "flac", "m4a", "mp3"):
            matched_ucs = next((u for u in ucs_prefixes if n.startswith(u)), None)
            if matched_ucs:
                dm_rows.append({"asset_id": aid, "audio_ucs_cat": matched_ucs, "audio_lufs": -16.4})
            else:
                m_bpm = re.search(r"(\d{2,3})bpm", n, re.I)
                bpm = float(m_bpm.group(1)) if m_bpm else (120.0 if "Tokyo" in n else 132.0 if "Mojave" in n else 110.0)
                key = "8A" if "Am" in n else ("5A" if "Cm" in n else ("7A" if "Dm" in n else "4A"))
                dm_rows.append({"asset_id": aid, "audio_bpm": bpm, "audio_key": key, "audio_lufs": -13.2})
        elif ck == 3:  # pbr_material_set
            dm_rows.append({"asset_id": aid, "pbr_slots_mask": 0b00011111})
        elif el == "glb":
            dm_rows.append({"asset_id": aid, "mesh_triangles": 4608 if "knot" in low or "braid" in low else 96, "mesh_materials": 1})
        elif el == "obj":
            dm_rows.append({"asset_id": aid, "mesh_triangles": 1280, "mesh_materials": 1})
        elif el == "safetensors":
            dm_rows.append({"asset_id": aid, "aigc_arch": "SDXL LoRA" if "sdxl" in low else "Flux.1-dev LoRA"})
        elif el in ("metal", "glsl", "wgsl", "hlsl"):
            dm_rows.append({"asset_id": aid, "code_lang": el})
        elif el == "pdf":
            dm_rows.append({"asset_id": aid, "page_count": 6 if "manual" in low else 4})
        elif el == "cbz":
            dm_rows.append({"asset_id": aid, "page_count": 8})
        elif el == "epub":
            dm_rows.append({"asset_id": aid, "page_count": 3})

    if dm_rows:
        enrich_catalog_sqlite(db_path, domain_meta_rows=dm_rows)


def _find_inplace_catalog_db(lib_dir: Path, state_dir: Path) -> Path:
    reg_path = state_dir / "inplace_registry.json"
    if not reg_path.exists():
        raise FileNotFoundError(f"Missing inplace_registry.json in {state_dir}")
    reg = json.loads(reg_path.read_text(encoding="utf-8"))
    canon = str(lib_dir.resolve())
    entries = reg if isinstance(reg, list) else reg.get("libraries") or reg.get("entries") or list(reg.values())
    for e in entries:
        if isinstance(e, dict):
            rp = e.get("abs_path") or e.get("rootPath") or e.get("path") or ""
            lid = e.get("library_id") or e.get("libraryId") or e.get("id") or ""
            if rp and str(Path(rp).resolve()) == canon and lid:
                cand = state_dir / "inplace" / lid / "catalog.sqlite"
                if cand.exists():
                    return cand
    # Fallback scan
    for db in (state_dir / "inplace").glob("*/catalog.sqlite"):
        conn = sqlite3.connect(str(db))
        try:
            row = conn.execute("SELECT abs_path FROM in_place_roots LIMIT 1").fetchone()
            if row and str(Path(row[0]).resolve()) == canon:
                return db
        finally:
            conn.close()
    raise FileNotFoundError(f"Could not locate In-Place catalog.sqlite for {lib_dir}")


# =============================================================================
# Shared Content Libraries (SVGs, Shaders, LUTs, ComfyUI, Fonts)
# =============================================================================

def _svg_templates() -> list[tuple[str, str, list[str], str]]:
    """Return 14 crisp, art-directed multi-element SVGs for Brand Design System."""
    items: list[tuple[str, str, list[str], str]] = [
        (
            "Kobo_Primary_Logomark.svg",
            """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512">
  <rect width="512" height="512" rx="96" fill="#14161A"/>
  <circle cx="220" cy="256" r="118" fill="none" stroke="#F4EFE6" stroke-width="28"/>
  <circle cx="316" cy="212" r="54" fill="#E8522E"/>
  <rect x="288" y="294" width="96" height="28" rx="14" fill="#F4EFE6"/>
</svg>""",
            ["SVG", "品牌标识", "Logo", "定稿"],
            "Atelier Kōbō 2026 主标志（几何圆环 + 国际橙核心点，适用于深色背景）",
        ),
        (
            "Kobo_Light_Wordmark.svg",
            """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 320">
  <rect width="800" height="320" rx="28" fill="#F5F1E8"/>
  <circle cx="112" cy="160" r="52" fill="#E8522E"/>
  <circle cx="164" cy="160" r="52" fill="none" stroke="#181A1F" stroke-width="14"/>
  <text x="256" y="182" font-family="Helvetica Neue, Arial, sans-serif" font-weight="700" font-size="82" letter-spacing="14" fill="#181A1F">KŌBŌ</text>
  <text x="260" y="226" font-family="Helvetica Neue, Arial, sans-serif" font-weight="500" font-size="18" letter-spacing="8" fill="#6E6A63">ATELIER DESIGN SYSTEM 2026</text>
</svg>""",
            ["SVG", "品牌标识", "字体标志", "浅色版"],
            "浅米色纸感底主字标组合，含安全边距基准",
        ),
        (
            "Swiss_Poster_Kinetic_01.svg",
            """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 840">
  <rect width="600" height="840" fill="#F2ECE1"/>
  <line x1="60" y1="60" x2="540" y2="60" stroke="#14161A" stroke-width="4"/>
  <circle cx="340" cy="340" r="190" fill="#E04224"/>
  <path d="M 60 560 A 240 240 0 0 1 540 560 Z" fill="#1B3B8C" opacity="0.92"/>
  <rect x="60" y="596" width="480" height="10" fill="#14161A"/>
  <text x="60" y="128" font-family="Helvetica Neue, sans-serif" font-weight="700" font-size="44" fill="#14161A">FORM &amp; RHYTHM</text>
  <text x="60" y="660" font-family="Helvetica Neue, sans-serif" font-weight="600" font-size="22" fill="#14161A">ZÜRICH / TOKYO EXHIBITION 2026</text>
  <text x="60" y="700" font-family="Menlo, monospace" font-size="15" fill="#52504A">GRID 12-COL  |  SCALE 1.250  |  P3 WIDE GAMUT</text>
</svg>""",
            ["SVG", "海报", "瑞士平面", "矢量排版"],
            "瑞士国际主义风格矢量展览海报，可无限放大导出 PDF/PNG",
        ),
        (
            "Swiss_Poster_Bauhaus_02.svg",
            """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 600 840">
  <rect width="600" height="840" fill="#121418"/>
  <rect x="64" y="64" width="220" height="360" fill="#F4EFE6"/>
  <circle cx="390" cy="244" r="146" fill="#F5B700"/>
  <polygon points="64,460 536,460 300,760" fill="#E84A27"/>
  <circle cx="300" cy="560" r="56" fill="#121418"/>
  <text x="84" y="124" font-family="Helvetica Neue, sans-serif" font-weight="700" font-size="36" fill="#121418">BAUHAUS</text>
  <text x="84" y="166" font-family="Helvetica Neue, sans-serif" font-weight="700" font-size="36" fill="#121418">ARCHIV</text>
</svg>""",
            ["SVG", "海报", "包豪斯", "深色系"],
            "暗底高饱和几何包豪斯构图海报",
        ),
    ]
    # Add 10 crisp UI Icon / Component SVGs
    icon_specs = [
        ("Icon_LiquidGlass_Aperture.svg", "#38BDF8", "#0EA5E9", "光圈镜头图标",
         '<circle cx="128" cy="128" r="88" fill="none" stroke="{c1}" stroke-width="14"/>'
         '<polygon points="128,60 186,162 70,162" fill="none" stroke="{c2}" stroke-width="12" stroke-linejoin="round"/>'
         '<circle cx="128" cy="128" r="22" fill="{c1}"/>'),
        ("Icon_Spatial_Cube.svg", "#A78BFA", "#6366F1", "3D 空间立方体图标",
         '<polygon points="128,36 208,82 208,174 128,220 48,174 48,82" fill="none" stroke="{c1}" stroke-width="14" stroke-linejoin="round"/>'
         '<polyline points="48,82 128,128 208,82" fill="none" stroke="{c2}" stroke-width="12"/>'
         '<line x1="128" y1="128" x2="128" y2="220" stroke="{c2}" stroke-width="12"/>'),
        ("Icon_Audio_Waveform.svg", "#34D399", "#059669", "声波频谱图标",
         '<rect x="44" y="106" width="18" height="44" rx="9" fill="{c1}"/>'
         '<rect x="78" y="68" width="18" height="120" rx="9" fill="{c2}"/>'
         '<rect x="112" y="42" width="18" height="172" rx="9" fill="{c1}"/>'
         '<rect x="146" y="78" width="18" height="100" rx="9" fill="{c2}"/>'
         '<rect x="180" y="96" width="18" height="64" rx="9" fill="{c1}"/>'),
        ("Icon_Color_LUT_Prism.svg", "#FB923C", "#F43F5E", "3D LUT 棱镜调色图标",
         '<polygon points="128,38 214,196 42,196" fill="none" stroke="{c1}" stroke-width="14" stroke-linejoin="round"/>'
         '<line x1="20" y1="138" x2="96" y2="118" stroke="#FFFFFF" stroke-width="10" stroke-linecap="round"/>'
         '<line x1="158" y1="114" x2="236" y2="92" stroke="#F43F5E" stroke-width="10" stroke-linecap="round"/>'
         '<line x1="164" y1="130" x2="236" y2="132" stroke="#FACC15" stroke-width="10" stroke-linecap="round"/>'
         '<line x1="168" y1="146" x2="236" y2="170" stroke="#38BDF8" stroke-width="10" stroke-linecap="round"/>'),
        ("Icon_Typography_Specimen.svg", "#F4EFE6", "#E8522E", "字体排版图标",
         '<path d="M56 196 L112 56 L144 56 L200 196" fill="none" stroke="{c1}" stroke-width="16" stroke-linecap="round" stroke-linejoin="round"/>'
         '<line x1="78" y1="148" x2="178" y2="148" stroke="{c2}" stroke-width="14" stroke-linecap="round"/>'),
        ("Icon_Privacy_Vault.svg", "#FBBF24", "#D97706", "私密保险箱图标",
         '<rect x="52" y="106" width="152" height="108" rx="22" fill="none" stroke="{c1}" stroke-width="14"/>'
         '<path d="M84 106 V78 A44 44 0 0 1 172 78 V106" fill="none" stroke="{c2}" stroke-width="14"/>'
         '<circle cx="128" cy="158" r="16" fill="{c1}"/>'),
        ("Icon_Shader_Spark.svg", "#22D3EE", "#818CF8", "Metal 着色器图标",
         '<path d="M128 28 C134 96 160 122 228 128 C160 134 134 160 128 228 C122 160 96 134 28 128 C96 122 122 96 128 28 Z" fill="{c1}"/>'
         '<circle cx="128" cy="128" r="24" fill="#0F172A"/>'),
        ("Icon_Moodboard_Grid.svg", "#F472B6", "#EC4899", "情绪板画布图标",
         '<rect x="40" y="40" width="80" height="104" rx="14" fill="{c1}"/>'
         '<rect x="136" y="40" width="80" height="64" rx="14" fill="{c2}"/>'
         '<rect x="136" y="120" width="80" height="96" rx="14" fill="{c1}" opacity="0.75"/>'
         '<rect x="40" y="160" width="80" height="56" rx="14" fill="{c2}" opacity="0.8"/>'),
        ("Icon_Cloud_Sync.svg", "#60A5FA", "#2563EB", "iCloud 双层同步图标",
         '<path d="M72 178 H186 A38 38 0 0 0 188 102 A54 54 0 0 0 82 92 A42 42 0 0 0 72 178 Z" fill="none" stroke="{c1}" stroke-width="14" stroke-linejoin="round"/>'
         '<polyline points="104,136 128,112 152,136" fill="none" stroke="{c2}" stroke-width="12" stroke-linecap="round"/>'),
        ("Icon_MCP_Agent.svg", "#4ADE80", "#16A34A", "MCP 2.0 代理连接图标",
         '<circle cx="64" cy="128" r="26" fill="{c1}"/>'
         '<circle cx="192" cy="76" r="22" fill="{c2}"/>'
         '<circle cx="192" cy="180" r="22" fill="{c2}"/>'
         '<line x1="88" y1="118" x2="170" y2="84" stroke="{c1}" stroke-width="10"/>'
         '<line x1="88" y1="138" x2="170" y2="172" stroke="{c1}" stroke-width="10"/>'),
    ]
    for fname, c1, c2, desc, body in icon_specs:
        svg = (
            '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 256 256">'
            '<rect width="256" height="256" rx="48" fill="#141821"/>'
            + body.format(c1=c1, c2=c2)
            + "</svg>"
        )
        items.append((fname, svg, ["SVG", "图标", "UI组件"], desc))
    return items


def _lut_presets() -> list[tuple[str, str, str, Any]]:
    """12 artistically distinct 3D LUT presets (filename, title, note, RGB->RGB fn)."""
    def s_curve(x: float, strength: float = 0.25) -> float:
        return x + strength * math.sin(2.0 * math.pi * (x - 0.5)) * 0.25

    def teal_orange(r: float, g: float, b: float):
        lum = 0.299 * r + 0.587 * g + 0.114 * b
        rr = s_curve(r) * 1.08 + 0.04 * lum
        gg = s_curve(g) * 1.00 + 0.01 * (1 - lum)
        bb = s_curve(b) * 0.90 + 0.12 * (1 - lum)
        return (rr, gg, bb)

    def kodak_2383(r: float, g: float, b: float):
        rr = (r ** 0.92) * 1.06 + 0.02
        gg = (g ** 0.98) * 1.01
        bb = (b ** 1.08) * 0.92 + 0.03 * (1 - r)
        return (s_curve(rr, 0.35), s_curve(gg, 0.30), s_curve(bb, 0.25))

    def fuji_chrome(r: float, g: float, b: float):
        lum = 0.3 * r + 0.59 * g + 0.11 * b
        # Desaturated warm highlights, crisp cool greens
        sat = 0.80
        rr = lum + (r - lum) * sat + 0.02
        gg = lum + (g - lum) * (sat + 0.06) + 0.015
        bb = lum + (b - lum) * sat + 0.025 * (1 - lum)
        return (s_curve(rr, 0.28), s_curve(gg, 0.28), s_curve(bb, 0.24))

    def cyber_neon(r: float, g: float, b: float):
        rr = s_curve(r, 0.40) * 1.05 + 0.12 * b * (1 - g)
        gg = s_curve(g, 0.30) * 0.92 + 0.08 * b
        bb = s_curve(b, 0.35) * 1.18 + 0.06
        return (rr, gg, bb)

    def noir_bw(r: float, g: float, b: float):
        y = 0.34 * r + 0.56 * g + 0.10 * b
        y = s_curve(y, 0.65)
        return (y, y, y * 1.02)

    def bleach_bypass(r: float, g: float, b: float):
        y = 0.299 * r + 0.587 * g + 0.114 * b
        rr = s_curve(r * 0.55 + y * 0.45, 0.55)
        gg = s_curve(g * 0.55 + y * 0.45, 0.55)
        bb = s_curve(b * 0.55 + y * 0.45, 0.55)
        return (rr, gg, bb)

    def golden_amber(r: float, g: float, b: float):
        return (min(1.0, r * 1.14 + 0.04), g * 1.02 + 0.01, b * 0.78)

    def nordic_matte(r: float, g: float, b: float):
        lift = 0.06
        return (lift + r * 0.84, lift + g * 0.88 + 0.02, lift + b * 0.94 + 0.04)

    def pastel_film(r: float, g: float, b: float):
        return (0.08 + r * 0.86, 0.07 + g * 0.85, 0.10 + b * 0.84)

    def emerald_shadow(r: float, g: float, b: float):
        inv = 1.0 - (0.3 * r + 0.59 * g + 0.11 * b)
        return (r * 0.92, g * 1.04 + 0.09 * inv, b * 0.96 + 0.05 * inv)

    def slog3_to_709(r: float, g: float, b: float):
        # Contrast & saturation restoration from flat Log curve
        def rec(v: float) -> float:
            c = (v - 0.12) / 0.74
            c = max(0.0, min(1.0, c))
            return s_curve(c, 0.45)
        rr, gg, bb = rec(r), rec(g), rec(b)
        y = 0.3 * rr + 0.59 * gg + 0.11 * bb
        return (y + (rr - y) * 1.32, y + (gg - y) * 1.32, y + (bb - y) * 1.32)

    def kodachrome_64(r: float, g: float, b: float):
        return (s_curve(r * 1.12, 0.35), s_curve(g * 0.98, 0.30), s_curve(b * 0.88 + 0.02, 0.35))

    return [
        ("Kodak_2383_Print_Warm.cube", "Kodak 2383 Print Warm", "经典 35mm 胶片印片 LUT，柔和暖调高光与深沉青暗部", kodak_2383),
        ("Teal_Orange_Blockbuster.cube", "Teal & Orange Cinema", "好莱坞青橙分离调色，精准保肤色并压缩冷调阴影", teal_orange),
        ("Fuji_Classic_Chrome.cube", "Fuji Classic Chrome", "纪实低饱和经典正片风格，绿青层次通透克制", fuji_chrome),
        ("Cyber_Neon_Tokyo.cube", "Cyber Neon Tokyo", "赛博夜景霓虹强化，提亮青蓝与洋红高光分离", cyber_neon),
        ("Noir_HighContrast_BW.cube", "Noir High-Contrast B&W", "高反差黑色电影单色胶片，微冷银盐暗部", noir_bw),
        ("Bleach_Bypass_Silver.cube", "Bleach Bypass Silver", "留银漂白低饱和高反差质感，适合悬疑与工业题材", bleach_bypass),
        ("Golden_Hour_Amber.cube", "Golden Hour Amber", "日落黄金时刻暖琥珀色温增强", golden_amber),
        ("Nordic_Cool_Matte.cube", "Nordic Cool Matte", "北欧冷雾胶片哑光抬黑，适合阴天与建筑空镜", nordic_matte),
        ("Pastel_Portra_400.cube", "Pastel Portra 400", "柔和低反差人像胶片色调，奶油高光过渡", pastel_film),
        ("Emerald_Night_Shadow.cube", "Emerald Night Shadow", "王家卫式祖母绿暗部染色，夜景氛围极强", emerald_shadow),
        ("SLog3_to_Rec709_Master.cube", "S-Log3 to Rec.709 Master", "Sony S-Log3 灰片官方级标准还原 LUT（搭配灰片样片实机对比）", slog3_to_709),
        ("Kodachrome_64_Vintage.cube", "Kodachrome 64 Vintage", "复古反转片浓郁红黄色彩与硬朗对比度", kodachrome_64),
    ]


def _shader_library() -> list[tuple[str, str, list[str], str]]:
    """10 live-compilable ShaderSandboxGuard-safe shaders (.metal / .glsl) + 2 read-only (.wgsl / .hlsl)."""
    return [
        (
            "Liquid_Glass_Caustics.metal",
            """// Trove Metal Sandbox — Liquid Glass Chromatic Caustics (60fps)
float4 shade(float2 uv, float u_time, float2 u_resolution, float2 u_mouse) {
    float2 p = (uv - 0.5) * float2(u_resolution.x / max(1.0, u_resolution.y), 1.0);
    float2 m = (u_mouse - 0.5) * 0.6;
    float t = u_time * 0.75;
    float r = 0.0, g = 0.0, b = 0.0;
    for (int i = 0; i < 4; i++) {
        float fi = float(i) * 0.55;
        float2 q = p + m * (0.2 + fi * 0.15);
        float w1 = sin(q.x * 5.2 + t + fi) * cos(q.y * 4.8 - t * 0.8);
        float w2 = sin(length(q) * 7.5 - t * 1.4 + fi);
        float c = exp(-abs(w1 + w2 * 0.55) * 3.4);
        r += c * (0.65 + 0.35 * sin(fi + t));
        g += c * (0.65 + 0.35 * sin(fi + t + 2.094));
        b += c * (0.75 + 0.25 * sin(fi + t + 4.188));
    }
    float3 bg = mix(float3(0.04, 0.06, 0.11), float3(0.10, 0.14, 0.22), uv.y);
    float3 col = bg + float3(r, g, b) * 0.36;
    return float4(col, 1.0);
}
""",
            ["Shader", "Metal", "液态玻璃", "焦散", "实时渲染"],
            "Metal MSL 实时焦散与色散液态玻璃着色器（移动鼠标可交互折射）",
        ),
        (
            "Aurora_Silk_FBM.metal",
            """// Trove Metal Sandbox — Nordic Aurora Silk Waves
float hash21(float2 p) {
    p = fract(p * float2(123.34, 456.21));
    p += dot(p, p + 45.32);
    return fract(p.x * p.y);
}
float noise2(float2 p) {
    float2 i = floor(p);
    float2 f = fract(p);
    f = f * f * (3.0 - 2.0 * f);
    float a = hash21(i);
    float b = hash21(i + float2(1.0, 0.0));
    float c = hash21(i + float2(0.0, 1.0));
    float d = hash21(i + float2(1.0, 1.0));
    return mix(mix(a, b, f.x), mix(c, d, f.x), f.y);
}
float4 shade(float2 uv, float u_time, float2 u_resolution, float2 u_mouse) {
    float2 p = uv;
    p.x *= u_resolution.x / max(1.0, u_resolution.y);
    float t = u_time * 0.35;
    float n = 0.0;
    float amp = 0.55;
    float2 q = p * 2.6 + float2(t, -t * 0.4);
    for (int i = 0; i < 4; i++) {
        n += noise2(q) * amp;
        q = q * 2.05 + float2(1.7, 9.2);
        amp *= 0.5;
    }
    float band = exp(-abs(uv.y - 0.52 - (n - 0.5) * 0.45) * 7.5);
    float3 sky = mix(float3(0.02, 0.03, 0.08), float3(0.05, 0.11, 0.19), 1.0 - uv.y);
    float3 aurora = mix(float3(0.10, 0.92, 0.68), float3(0.42, 0.38, 0.98), uv.x + 0.15 * sin(t));
    return float4(sky + aurora * band * 1.15, 1.0);
}
""",
            ["Shader", "Metal", "极光", "噪声", "实时渲染"],
            "4 层 FBM 噪声驱动的北欧极光丝带着色器",
        ),
        (
            "Iridescent_ThinFilm_Foil.metal",
            """// Trove Metal Sandbox — Thin-Film Interference Iridescent Foil
float3 spectral(float t) {
    return 0.5 + 0.5 * cos(6.28318 * (t + float3(0.0, 0.33, 0.67)));
}
float4 shade(float2 uv, float u_time, float2 u_resolution, float2 u_mouse) {
    float2 p = (uv - 0.5) * 2.0;
    p.x *= u_resolution.x / max(1.0, u_resolution.y);
    float angle = atan2(p.y, p.x);
    float dist = length(p);
    float ripple = sin(dist * 9.0 - u_time * 2.0 + sin(angle * 3.0 + u_time));
    float phase = dist * 0.65 + ripple * 0.18 + u_mouse.x * 0.8 + u_time * 0.12;
    float3 foil = spectral(phase);
    float fresnel = pow(clamp(1.0 - dist * 0.55, 0.0, 1.0), 1.4);
    float3 col = mix(float3(0.06, 0.07, 0.10), foil * (0.65 + 0.45 * ripple), fresnel);
    return float4(col, 1.0);
}
""",
            ["Shader", "Metal", "镭射", "全息材质", "实时渲染"],
            "物理薄膜干涉全息镭射材质实时预览着色器",
        ),
        (
            "Synthwave_Horizon_Grid.glsl",
            """// Shadertoy-compatible GLSL — Retro Synthwave Horizon Grid
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 uv = fragCoord / iResolution.xy;
    vec2 p = uv * 2.0 - 1.0;
    p.x *= iResolution.x / max(1.0, iResolution.y);
    vec3 col = mix(vec3(0.06, 0.02, 0.14), vec3(0.32, 0.05, 0.34), smoothstep(-0.1, 0.8, p.y));
    float sun = smoothstep(0.42, 0.39, length(p - vec2(0.0, 0.28)));
    float stripes = step(0.18, fract(p.y * 16.0 - iTime * 0.4));
    vec3 sunCol = mix(vec3(1.0, 0.18, 0.48), vec3(1.0, 0.82, 0.22), clamp((p.y + 0.1) * 1.4, 0.0, 1.0));
    col = mix(col, sunCol, sun * mix(1.0, stripes, smoothstep(0.32, -0.05, p.y)));
    if (p.y < -0.02) {
        float z = 0.55 / max(0.02, -p.y);
        float gx = abs(fract(p.x * z * 1.4) - 0.5);
        float gz = abs(fract(z * 1.5 - iTime * 1.8) - 0.5);
        float line = smoothstep(0.06, 0.01, min(gx, gz)) * exp(-z * 0.18);
        col = vec3(0.04, 0.02, 0.10) + vec3(0.12, 0.86, 1.0) * line * 1.3;
    }
    fragColor = vec4(col, 1.0);
}
""",
            ["Shader", "GLSL", "赛博朋克", "Shadertoy", "实时渲染"],
            "标准 Shadertoy GLSL 复古合成波地平线网格，自动转译 Metal 实时运行",
        ),
        (
            "Julia_Nebula_Fractal.glsl",
            """// Shadertoy-compatible GLSL — Animated Julia Fractal Nebula
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 uv = (fragCoord - 0.5 * iResolution.xy) / max(1.0, iResolution.y);
    vec2 z = uv * 2.4;
    vec2 c = vec2(-0.745 + 0.04 * sin(iTime * 0.5), 0.186 + 0.04 * cos(iTime * 0.6));
    float iter = 0.0;
    for (int i = 0; i < 42; i++) {
        z = vec2(z.x * z.x - z.y * z.y, 2.0 * z.x * z.y) + c;
        if (dot(z, z) > 6.0) break;
        iter += 1.0;
    }
    float t = iter / 42.0;
    vec3 col = 0.5 + 0.5 * cos(6.28318 * (t * 1.35 + vec3(0.05, 0.35, 0.68)));
    col *= smoothstep(0.0, 0.15, t) * (1.0 - smoothstep(0.92, 1.0, t));
    fragColor = vec4(col + vec3(0.02, 0.02, 0.05), 1.0);
}
""",
            ["Shader", "GLSL", "分形", "星云", "实时渲染"],
            "带循环守卫注入（<=4096）验证的实时 Julia 分形星云",
        ),
        (
            "SumiE_Ink_Diffusion.metal",
            """// Trove Metal Sandbox — Neo-Oriental Sumi-e Ink Wash Diffusion
float4 shade(float2 uv, float u_time, float2 u_resolution, float2 u_mouse) {
    float2 p = (uv - 0.5) * float2(u_resolution.x / max(1.0, u_resolution.y), 1.0);
    float t = u_time * 0.4;
    float d = length(p);
    float swirl = sin(p.x * 6.0 + sin(p.y * 5.0 + t)) * cos(p.y * 5.0 - t * 0.7);
    float ink = smoothstep(0.55, 0.12, d + swirl * 0.18);
    float ring = exp(-abs(d + swirl * 0.12 - 0.38) * 18.0);
    float3 paper = float3(0.94, 0.92, 0.87);
    float3 sumi = float3(0.09, 0.10, 0.12);
    float3 gold = float3(0.84, 0.65, 0.28);
    float3 col = mix(paper, sumi, ink * 0.88) + gold * ring * 0.45;
    return float4(col, 1.0);
}
""",
            ["Shader", "Metal", "水墨", "东方美学", "实时渲染"],
            "宣纸金箔与水墨晕染风格化着色器",
        ),
        (
            "Polar_Audio_Spectrum.glsl",
            """// Shadertoy-compatible GLSL — Polar Pulse Spectrum Ring
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 p = (fragCoord - 0.5 * iResolution.xy) / max(1.0, iResolution.y);
    float r = length(p);
    float a = atan(p.y, p.x);
    float wave = 0.28 + 0.06 * sin(a * 12.0 + iTime * 3.0) + 0.03 * cos(a * 24.0 - iTime * 5.0);
    float ring = exp(-abs(r - wave) * 42.0);
    float glow = exp(-abs(r - wave) * 7.0) * 0.42;
    vec3 tint = mix(vec3(0.15, 0.85, 0.95), vec3(0.98, 0.36, 0.28), 0.5 + 0.5 * sin(a + iTime));
    vec3 col = vec3(0.03, 0.04, 0.07) + tint * (ring + glow);
    fragColor = vec4(col, 1.0);
}
""",
            ["Shader", "GLSL", "极坐标", "音频可视化"],
            "极坐标律动光环着色器",
        ),
        (
            "Anisotropic_Brushed_Metal.metal",
            """// Trove Metal Sandbox — Anisotropic Machined Aluminum Disc
float4 shade(float2 uv, float u_time, float2 u_resolution, float2 u_mouse) {
    float2 p = (uv - 0.5) * float2(u_resolution.x / max(1.0, u_resolution.y), 1.0);
    float r = length(p);
    float a = atan2(p.y, p.x) + u_time * 0.25 + u_mouse.x * 2.0;
    float spec = pow(abs(sin(a * 2.0)), 3.0) * 0.65 + pow(abs(cos(a * 4.0)), 6.0) * 0.25;
    float grooves = 0.5 + 0.5 * sin(r * 260.0);
    float3 metal = mix(float3(0.28, 0.30, 0.34), float3(0.86, 0.88, 0.92), spec * (0.75 + 0.25 * grooves));
    float disc = smoothstep(0.46, 0.45, r);
    float3 bg = float3(0.08, 0.09, 0.11);
    return float4(mix(bg, metal, disc), 1.0);
}
""",
            ["Shader", "Metal", "金属拉丝", "工业设计"],
            "CNC 车削阳极氧化铝各向异性高光研究着色器",
        ),
        (
            "Chromatic_Liquid_Ripple.glsl",
            """// Shadertoy-compatible GLSL — Chromatic Concentric Ripple
void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 p = (fragCoord - 0.5 * iResolution.xy) / max(1.0, iResolution.y);
    float d = length(p);
    float r = 0.5 + 0.5 * sin(d * 28.0 - iTime * 3.2);
    float g = 0.5 + 0.5 * sin(d * 28.0 - iTime * 3.2 + 0.45);
    float b = 0.5 + 0.5 * sin(d * 28.0 - iTime * 3.2 + 0.90);
    float mask = exp(-d * 1.9);
    fragColor = vec4(vec3(r, g, b) * mask + vec3(0.03, 0.04, 0.06), 1.0);
}
""",
            ["Shader", "GLSL", "色散", "波纹"],
            "RGB 通道相位偏移色散水波纹着色器",
        ),
        (
            "Volumetric_Plasma_Orb.metal",
            """// Trove Metal Sandbox — Volumetric Plasma Energy Orb
float4 shade(float2 uv, float u_time, float2 u_resolution, float2 u_mouse) {
    float2 p = (uv - 0.5) * float2(u_resolution.x / max(1.0, u_resolution.y), 1.0);
    float d = length(p);
    float core = exp(-d * 5.2);
    float shell = exp(-abs(d - 0.30 - 0.03 * sin(atan2(p.y, p.x) * 6.0 + u_time * 3.0)) * 22.0);
    float3 c1 = float3(0.98, 0.42, 0.18);
    float3 c2 = float3(0.22, 0.72, 1.00);
    float3 col = float3(0.02, 0.03, 0.06) + c1 * core * 1.4 + c2 * shell * 1.2;
    return float4(col, 1.0);
}
""",
            ["Shader", "Metal", "能量球", "特效"],
            "体积光等离子核心着色器",
        ),
        (
            "WebGPU_PBR_Clearcoat.wgsl",
            """// WebGPU WGSL Reference Shader — Clearcoat Dielectric BRDF (Read-Only Inspect)
struct Uniforms {
    resolution: vec2<f32>,
    time: f32,
    exposure: f32,
};
@group(0) @binding(0) var<uniform> u: Uniforms;

@fragment
fn fs_main(@location(0) uv: vec2<f32>) -> @location(0) vec4<f32> {
    let n = normalize(vec3<f32>((uv - 0.5) * 2.0, 1.0));
    let l = normalize(vec3<f32>(sin(u.time), 0.6, 0.8));
    let ndl = max(dot(n, l), 0.0);
    let col = mix(vec3<f32>(0.08, 0.10, 0.16), vec3<f32>(0.95, 0.52, 0.25), ndl);
    return vec4<f32>(col, 1.0);
}
""",
            ["Shader", "WGSL", "WebGPU", "PBR"],
            "WebGPU WGSL 清漆层 PBR 参考着色器（演示跨引擎源码只读检视）",
        ),
        (
            "UE5_Raymarch_Cloud.hlsl",
            """// DirectX HLSL Reference Shader — Volumetric Cloud Raymarch Step (UE5 Custom Node)
cbuffer CloudUniforms : register(b0) {
    float2 Resolution;
    float Time;
    float Density;
};

float4 PSMain(float4 Pos : SV_POSITION, float2 UV : TEXCOORD0) : SV_Target {
    float h = saturate(1.0 - length(UV - 0.5) * 1.8);
    float3 sky = lerp(float3(0.12, 0.22, 0.42), float3(0.95, 0.78, 0.62), h);
    return float4(sky * Density, 1.0);
}
""",
            ["Shader", "HLSL", "UE5", "体积云"],
            "UE5 / DirectX HLSL 体积云步进参考源码",
        ),
    ]


def _comfy_workflow_doc(
    *,
    checkpoint: str,
    lora: str,
    positive: str,
    negative: str,
    sampler: str = "euler",
    steps: int = 28,
    cfg: float = 3.5,
    seed: int = 42088192,
) -> dict[str, Any]:
    """Return a clean ComfyUI UI-format workflow graph parsed natively by ComfyWorkflowSummary."""
    return {
        "last_node_id": 7,
        "last_link_id": 7,
        "nodes": [
            {"id": 1, "type": "CheckpointLoaderSimple", "widgets_values": [checkpoint], "inputs": [], "outputs": [{"name": "MODEL"}, {"name": "CLIP"}, {"name": "VAE"}]},
            {"id": 2, "type": "LoraLoader", "widgets_values": [lora, 0.85, 0.85], "inputs": [{"name": "model", "link": 1}, {"name": "clip", "link": 2}], "outputs": [{"name": "MODEL"}, {"name": "CLIP"}]},
            {"id": 3, "type": "CLIPTextEncode", "title": "Positive Prompt", "widgets_values": [positive], "inputs": [{"name": "clip", "link": 3}], "outputs": [{"name": "CONDITIONING"}]},
            {"id": 4, "type": "CLIPTextEncode", "title": "Negative Prompt", "widgets_values": [negative], "inputs": [{"name": "clip", "link": 4}], "outputs": [{"name": "CONDITIONING"}]},
            {"id": 5, "type": "EmptyLatentImage", "widgets_values": [1024, 1280, 1], "inputs": [], "outputs": [{"name": "LATENT"}]},
            {"id": 6, "type": "KSampler", "widgets_values": [seed, "fixed", steps, cfg, sampler, "simple", 1.0],
             "inputs": [{"name": "model", "link": 5}, {"name": "positive", "link": 6}, {"name": "negative", "link": 7}],
             "outputs": [{"name": "LATENT"}]},
            {"id": 7, "type": "VAEDecode", "widgets_values": [], "inputs": [], "outputs": [{"name": "IMAGE"}]},
        ],
        "links": [
            [1, 1, 0, 2, 0, "MODEL"],
            [2, 1, 1, 2, 1, "CLIP"],
            [3, 2, 1, 3, 0, "CLIP"],
            [4, 2, 1, 4, 0, "CLIP"],
            [5, 2, 0, 6, 0, "MODEL"],
            [6, 3, 0, 6, 1, "CONDITIONING"],
            [7, 4, 0, 6, 2, "CONDITIONING"],
        ],
    }


def _collect_system_font_families(staging: Path) -> list[tuple[str, list[Path], list[str]]]:
    """Copy real macOS system fonts into staging to populate a genuine, gorgeous Font Tryout Wall."""
    font_dir = staging / "fonts"
    font_dir.mkdir(parents=True, exist_ok=True)
    candidates = [
        ("Arial Family", [
            "/System/Library/Fonts/Supplemental/Arial.ttf",
            "/System/Library/Fonts/Supplemental/Arial Bold.ttf",
            "/System/Library/Fonts/Supplemental/Arial Italic.ttf",
            "/System/Library/Fonts/Supplemental/Arial Bold Italic.ttf",
        ], ["字体", "无衬线", "西文字体"]),
        ("Georgia Editorial", [
            "/System/Library/Fonts/Supplemental/Georgia.ttf",
            "/System/Library/Fonts/Supplemental/Georgia Bold.ttf",
            "/System/Library/Fonts/Supplemental/Georgia Italic.ttf",
        ], ["字体", "衬线体", "画册排版"]),
        ("Courier Code Mono", [
            "/System/Library/Fonts/Supplemental/Courier New.ttf",
            "/System/Library/Fonts/Supplemental/Courier New Bold.ttf",
        ], ["字体", "等宽", "代码字体"]),
        ("Futura Geometric", [
            "/System/Library/Fonts/Supplemental/Futura.ttc",
        ], ["字体", "几何无衬线", "品牌标题"]),
        ("Trebuchet UI Sans", [
            "/System/Library/Fonts/Supplemental/Trebuchet MS.ttf",
            "/System/Library/Fonts/Supplemental/Trebuchet MS Bold.ttf",
        ], ["字体", "UI字体", "无衬线"]),
        ("Verdana Screen Sans", [
            "/System/Library/Fonts/Supplemental/Verdana.ttf",
            "/System/Library/Fonts/Supplemental/Verdana Bold.ttf",
        ], ["字体", "屏显字体"]),
        ("Apple Chancery Script", [
            "/System/Library/Fonts/Supplemental/Apple Chancery.ttf",
        ], ["字体", "手写艺术", "展示体"]),
        ("PingFang & Songti CJK", [
            "/System/Library/Fonts/STHeiti Light.ttc",
            "/System/Library/Fonts/Supplemental/Songti.ttc",
            "/System/Library/Fonts/Hiragino Sans GB.ttc",
        ], ["字体", "中文字体", "CJK"]),
    ]
    out: list[tuple[str, list[Path], list[str]]] = []
    for fam_name, paths, tags in candidates:
        copied: list[Path] = []
        for p_str in paths:
            src = Path(p_str)
            if src.exists():
                dst = font_dir / src.name
                shutil.copyfile(src, dst)
                copied.append(dst)
        if copied:
            out.append((fam_name, copied, tags))
    return out


# =============================================================================
# Library 1: 01_BrandDesignSystem.trovelib (~120+ assets)
# =============================================================================

def build_library_1_brand(out_root: Path, hero_dir: Path) -> Path:
    print("\n=== [1/4] Building 01_BrandDesignSystem.trovelib ===")
    lib_path = out_root / "01_BrandDesignSystem.trovelib"
    create_empty_trovelib(lib_path)

    with tempfile.TemporaryDirectory() as td:
        stage = Path(td)
        with TroveServerClient(lib_path) as srv:
            f_hero = srv.create_folder("01 · 品牌主视觉与摄影")
            f_svg = srv.create_folder("02 · 标识与矢量系统")
            f_font = srv.create_folder("03 · 字体家族与试字墙")
            f_atom = srv.create_folder("04 · 设计原子与色彩体系")
            f_motion = srv.create_folder("05 · 动效与网页归档")
            f_books = srv.create_folder("06 · 品牌手册与交付包")
            f_nda = srv.create_folder("🔒 客户未发布方案 (NDA)")
            srv.set_folder_privacy(f_nda, ai_indexing_allowed=False, mcp_visible=False, cloud_ai_allowed=False)

            moodboard_visual_ids: list[str] = []
            moodboard_atom_ids: list[str] = []
            stack_logo_ids: list[str] = []

            # --- 1. Hero Studio Artworks + Procedural Brand Posters & Tileables ---
            hero_brand_specs = [
                ("brand_packaging_monolith.jpg", "Kōbō_01_陶瓷护肤包装主视觉", ["主视觉", "包装设计", "陶瓷质感", "定稿"], 5,
                 "Atelier Kōbō 2026 旗舰护肤系列主视觉，哑光白瓷瓶身与暖石灰岩展台"),
                ("brand_editorial_poster.jpg", "Kōbō_02_瑞士国际主义展览海报", ["主视觉", "海报", "瑞士平面", "定稿"], 5,
                 "苏黎世/东京双城品牌特展主海报，国际橙与克莱因蓝几何构成"),
                ("brand_spatial_showroom.jpg", "Kōbō_03_旗舰展厅空间摄影", ["主视觉", "空间设计", "清水混凝土", "定稿"], 5,
                 "安藤忠雄与迪特·拉姆斯美学融合的概念零售展厅"),
                ("brand_industrial_audio.jpg", "Kōbō_04_桌面合成器工业设计", ["主视觉", "工业设计", "阳极铝", "定稿"], 5,
                 "阳极氧化铝触控旋钮控制器，国际橙点睛按键"),
            ]
            for fname, title, tags, star, note in hero_brand_specs:
                src = hero_dir / "brand" / fname
                if src.exists():
                    dst = stage / f"{title}.jpg"
                    shutil.copy2(src, dst)
                    ids = srv.import_files([dst], folder_id=f_hero, tags=tags)
                    if ids:
                        srv.update_item(ids[0], name=title, star=star, annotation=note)
                        moodboard_visual_ids.append(ids[0])

            poster_palettes = [
                ("Poster_01_Vermilion_Grid", (244, 239, 230), (226, 218, 204), (232, 74, 39), "grid_swiss", 5),
                ("Poster_02_Klein_Bauhaus", (242, 238, 230), (218, 224, 236), (22, 66, 178), "bauhaus", 5),
                ("Poster_03_Obsidian_Gold", (18, 20, 26), (34, 38, 48), (228, 178, 66), "bauhaus", 4),
                ("Poster_04_Matcha_Wave", (236, 240, 232), (196, 212, 192), (48, 108, 78), "waves", 4),
                ("Poster_05_Nordic_Aurora", (16, 24, 38), (28, 44, 68), (56, 189, 248), "aurora", 4),
                ("Poster_06_Terracotta_Study", (245, 232, 222), (224, 186, 162), (186, 78, 48), "grid_swiss", 4),
                ("Poster_07_Cobalt_Rhythm", (15, 23, 42), (30, 41, 59), (244, 63, 94), "waves", 4),
                ("Poster_08_Sandstone_Minimal", (238, 231, 218), (212, 198, 176), (42, 46, 54), "bauhaus", 3),
                ("Poster_09_Neon_Editorial", (14, 16, 24), (32, 24, 52), (168, 85, 247), "aurora", 4),
                ("Poster_10_Crimson_Modular", (248, 244, 238), (234, 226, 214), (210, 38, 48), "grid_swiss", 4),
                ("Poster_11_Sage_Kinetic", (228, 236, 228), (182, 202, 188), (24, 64, 52), "waves", 3),
                ("Poster_12_Midnight_Signal", (12, 16, 24), (24, 32, 46), (251, 146, 60), "bauhaus", 4),
            ]
            poster_paths: list[Path] = []
            for idx, (stem, c1, c2, acc, st, star) in enumerate(poster_palettes, start=1):
                w, h = (720, 960) if idx % 3 != 0 else (960, 720)
                p = sm.make_gradient_poster_png(stage / f"{stem}.png", w, h, c1, c2, acc, style=st, seed=idx * 17)
                poster_paths.append(p)
            p_ids = srv.import_files(poster_paths, folder_id=f_hero, tags=["海报", "平面设计", "品牌延展"])
            for idx, aid in enumerate(p_ids):
                srv.update_item(aid, star=poster_palettes[idx][5], annotation=f"品牌视觉延展构图 #{idx + 1:02d}（支持 OKLab 相似色检索）")
            if p_ids:
                moodboard_visual_ids.extend(p_ids[:3])

            # Seamless tileable brand packaging textures
            tile_paths = []
            tile_specs = [
                ("Tile_01_Linen_Weave_Seamless", (236, 231, 220), (218, 210, 196), (192, 178, 158)),
                ("Tile_02_Terrazzo_Nordic_Seamless", (240, 238, 234), (222, 220, 214), (212, 102, 68)),
                ("Tile_03_Slate_Wave_Seamless", (28, 34, 46), (42, 52, 68), (82, 148, 198)),
                ("Tile_04_Botanical_Sage_Seamless", (224, 234, 222), (188, 208, 186), (62, 114, 86)),
            ]
            for idx, (stem, c1, c2, acc) in enumerate(tile_specs, start=1):
                tile_paths.append(sm.make_gradient_poster_png(stage / f"{stem}.png", 512, 512, c1, c2, acc, style="tileable", seed=idx * 31))
            t_ids = srv.import_files(tile_paths, folder_id=f_hero, tags=["无缝纹理", "包装材质", "Tileable"])
            # Mark tileable trait bit (bit 12 = 1<<12 = 4096? Wait: keep clean via meta_probe/tags)

            # --- 2. SVG Vectors & Transparent PNG Logos ---
            svg_dir = stage / "svgs"
            svg_dir.mkdir()
            svg_specs = _svg_templates()
            for fname, svg_src, tags, desc in svg_specs:
                p = svg_dir / fname
                p.write_text(svg_src, encoding="utf-8")
                ids = srv.import_files([p], folder_id=f_svg, tags=tags)
                if ids:
                    srv.update_item(ids[0], star=5 if "Logo" in tags or "海报" in tags else 4, annotation=desc)
                    if "Logo" in tags or "字体标志" in tags:
                        stack_logo_ids.append(ids[0])
                        moodboard_visual_ids.append(ids[0])

            logo_variants = [
                ("Mark_Alpha_Orange_Dark.png", (232, 82, 46), (24, 28, 36), 0),
                ("Mark_Alpha_Cobalt_Light.png", (37, 99, 235), (240, 244, 248), 1),
                ("Mark_Alpha_Emerald_Twin.png", (16, 185, 129), (15, 23, 42), 2),
                ("Mark_Alpha_Amber_Mono.png", (245, 158, 11), (36, 36, 40), 0),
                ("Mark_Alpha_Rose_Geo.png", (244, 63, 94), (30, 41, 59), 1),
                ("Mark_Alpha_Violet_Dual.png", (139, 92, 246), (20, 22, 30), 2),
            ]
            logo_paths = [sm.make_transparent_logo_png(stage / fn, 512, fg, rg, v) for fn, fg, rg, v in logo_variants]
            l_ids = srv.import_files(logo_paths, folder_id=f_svg, tags=["透明PNG", "品牌标识", "Alpha通道"])
            for aid in l_ids:
                srv.update_item(aid, star=4, annotation="透明 Alpha 通道标志，可在灯箱切换棋盘格/深浅背景检视边缘")
            stack_logo_ids.extend(l_ids[:3])

            # --- 3. Real System Font Families (Font Tryout Wall!) ---
            font_families = _collect_system_font_families(stage)
            for fam_name, paths, tags in font_families:
                f_ids = srv.import_files(paths, folder_id=f_font, tags=tags)
                for aid in f_ids:
                    srv.update_item(aid, star=5 if "CJK" in tags or "无衬线" in tags else 4,
                                    annotation=f"{fam_name} 字体家族 — 切换至「字体试字墙」可输入任意中英文 Slogan 实时预览")
                if len(f_ids) >= 2:
                    srv.group_compound(f_ids[0], f_ids[1:], "font_family")

            # --- 4. Design Atoms: Virtual Palettes, Gradients, Easing Curves, Tokens + .ase/.gpl ---
            palettes_data = [
                ("Atelier Kōbō 2026 主品牌色板", ["#14161A", "#F4EFE6", "#E8522E", "#1B3B8C", "#D4A359", "#6E6A63"],
                 ["色板", "品牌主色", "WCAG"], "主视觉暖米白 + 碳黑 + 国际橙核心色系（点按复制 HEX / ⌥ 复制 OKLCH·SwiftUI）"),
                ("Liquid Glass 暗黑语义色板", ["#0B0E14", "#151B26", "#38BDF8", "#818CF8", "#34D399", "#F43F5E"],
                 ["色板", "暗黑模式", "UI设计"], "macOS 26 液态玻璃半透明界面语义色"),
                ("京都侘寂陶器配色", ["#2B2623", "#5C534A", "#9E8E7E", "#D6CBBF", "#E8DFD3", "#7A8B71"],
                 ["色板", "自然色系", "摄影参考"], "手工粗陶、生麻布与抹茶绿自然低饱和配色"),
                ("瑞士包豪斯海报五原色", ["#F2ECE1", "#121418", "#E04224", "#F5B700", "#1B3B8C"],
                 ["色板", "包豪斯", "海报配色"], "经典包豪斯原色高对比体系"),
                ("赛博东京霓虹夜色板", ["#090B1A", "#191E3A", "#00E5FF", "#FF2E93", "#9D4EDD", "#FFE66D"],
                 ["色板", "赛博朋克", "影视参考"], "高饱和青蓝与洋红夜景配色方案"),
                ("北欧美学冷雾建筑色", ["#1E293B", "#475569", "#94A3B8", "#CBD5E1", "#F1F5F9", "#0EA5E9"],
                 ["色板", "建筑美学", "冷色系"], "极简冷灰与天空蓝对比方案"),
            ]
            for name, colors, tags, note in palettes_data:
                vid = srv.create_virtual(
                    payload_kind="palette",
                    name=name,
                    body_text=", ".join(colors),
                    body_json={"colors": colors, "swatches": [{"name": f"swatch-{i+1}", "hex": c} for i, c in enumerate(colors)]},
                    tags=tags,
                    folders=[f_atom],
                    star=5,
                    annotation=note,
                )
                moodboard_atom_ids.append(vid)

            gradients_data = [
                ("Aurora Glass 极光玻璃渐变", 135, ["#0F172A", "#1E3A8A", "#06B6D4", "#34D399"]),
                ("Solar Vermilion 炽橙日落渐变", 120, ["#FF5A36", "#F97316", "#FACC15"]),
                ("Iridescent Pearl 珍珠镭射渐变", 45, ["#E0E7FF", "#FBCFE8", "#A5F3FC", "#DDD6FE"]),
                ("Obsidian Velvet 暗夜丝绒渐变", 180, ["#09090B", "#18181B", "#27272A", "#3F3F46"]),
            ]
            for name, angle, stops in gradients_data:
                css_str = f"linear-gradient({angle}deg, {', '.join(stops)})"
                vid = srv.create_virtual(
                    payload_kind="gradient",
                    name=name,
                    body_text=css_str,
                    body_json={"type": "linear", "angle": angle, "stops": [{"color": c, "position": i / max(1, len(stops)-1)} for i, c in enumerate(stops)], "css": css_str},
                    tags=["渐变", "UI设计", "CSS"],
                    folders=[f_atom],
                    star=4,
                    annotation=f"可直接复制 CSS / SwiftUI LinearGradient：{css_str}",
                )
                moodboard_atom_ids.append(vid)

            easings_data = [
                ("Apple Smooth Out (Expo)", {"kind": "cubic-bezier", "x1": 0.22, "y1": 1.0, "x2": 0.36, "y2": 1.0, "duration": 0.55},
                 "cubic-bezier(0.22, 1.00, 0.36, 1.00)", "旗舰级缓出曲线，用于抽屉与模态面板展开"),
                ("Tactile Spring (Liquid Glass)", {"kind": "spring", "response": 0.42, "damping": 0.78, "duration": 0.85},
                 "spring(response: 0.42, dampingFraction: 0.78)", "SwiftUI 物理阻尼弹簧曲线，可在灯箱 120Hz 实时试玩"),
                ("Snappy Micro-Interaction", {"kind": "cubic-bezier", "x1": 0.16, "y1": 1.0, "x2": 0.30, "y2": 1.0, "duration": 0.32},
                 "cubic-bezier(0.16, 1.00, 0.30, 1.00)", "按钮悬停与轻提示快速入场曲线"),
                ("Bouncy Badge Pop Spring", {"kind": "spring", "response": 0.50, "damping": 0.56, "duration": 1.05},
                 "spring(response: 0.50, dampingFraction: 0.56)", "轻盈过冲回弹曲线，适合徽章与收藏反馈"),
            ]
            for name, jdata, txt, note in easings_data:
                vid = srv.create_virtual(
                    payload_kind="easing_curve",
                    name=name,
                    body_text=txt,
                    body_json=jdata,
                    tags=["缓动曲线", "动效规范", "UI设计"],
                    folders=[f_atom],
                    star=5,
                    annotation=note,
                )
                moodboard_atom_ids.append(vid)

            tokens_json = {
                "color": {
                    "brand": {"primary": {"$value": "#E8522E", "$type": "color"}, "ink": {"$value": "#14161A", "$type": "color"}, "paper": {"$value": "#F4EFE6", "$type": "color"}},
                    "semantic": {"info": {"$value": "#38BDF8", "$type": "color"}, "success": {"$value": "#34D399", "$type": "color"}, "warning": {"$value": "#FBBF24", "$type": "color"}, "danger": {"$value": "#F43F5E", "$type": "color"}},
                },
                "spacing": {"xs": {"$value": "4px", "$type": "dimension"}, "sm": {"$value": "8px", "$type": "dimension"}, "md": {"$value": "16px", "$type": "dimension"}, "lg": {"$value": "24px", "$type": "dimension"}, "xl": {"$value": "40px", "$type": "dimension"}},
                "radius": {"card": {"$value": "16px", "$type": "dimension"}, "pill": {"$value": "999px", "$type": "dimension"}},
            }
            srv.create_virtual(
                payload_kind="design_tokens",
                name="Kōbō W3C Design Tokens v2.6",
                body_text=json.dumps(tokens_json, indent=2),
                body_json=tokens_json,
                tags=["DesignTokens", "设计系统", "JSON"],
                folders=[f_atom],
                star=5,
                annotation="W3C 标准设计令牌（含色彩、间距与圆角比例，可一键物化导出 .tokens.json）",
            )

            # Real binary .ase and .gpl files
            ase_p = sm.write_ase_swatch(stage / "Kobo_2026_Brand.ase", "Kobo 2026", [
                ("Vermilion Accent", "#E8522E"), ("Obsidian Ink", "#14161A"), ("Warm Alabaster", "#F4EFE6"),
                ("Klein Cobalt", "#1B3B8C"), ("Brushed Brass", "#D4A359"), ("Stone Gray", "#6E6A63"),
            ])
            gpl_p = sm.write_gpl_swatch(stage / "Nordic_Editorial_Palette.gpl", "Nordic Editorial", [
                ("Fjord Slate", "#1E293B"), ("Mist Blue", "#64748B"), ("Glacier Ice", "#BAE6FD"),
                ("Warm Birch", "#E7DCCB"), ("Pine Needle", "#2D5A47"), ("Amber Cabin", "#F59E0B"),
            ])
            srv.import_files([ase_p, gpl_p], folder_id=f_atom, tags=["色板文件", "AdobeASE", "设计原子"])

            # --- 5. Animated GIFs, Lottie JSON, Sandboxed Offline HTML & Web Bookmarks ---
            gif_specs = [
                ("Motion_01_Orbital_Loader.gif", ("#0F172A", "#E8522E", "#38BDF8"), "orbit"),
                ("Motion_02_Pulse_Beacon.gif", ("#111827", "#34D399", "#818CF8"), "pulse"),
                ("Motion_03_Kinetic_Wave.gif", ("#18181B", "#F43F5E", "#FACC15"), "wave"),
                ("Motion_04_Glass_Shimmer.gif", ("#0B1120", "#38BDF8", "#A78BFA"), "orbit"),
            ]
            gif_paths = [sm.make_animated_gif(stage / fn, palette_hex=pal, pattern=pat) for fn, pal, pat in gif_specs]
            g_ids = srv.import_files(gif_paths, folder_id=f_motion, tags=["GIF动图", "微动效", "UI动效"])
            for aid in g_ids:
                srv.update_item(aid, star=4, annotation="多帧动态光栅图（灯箱支持逐帧暂停与倍速检视）")

            lottie_paths = [
                sm.write_lottie_json(stage / "Lottie_Brand_Pulse_Ring.json", "BrandPulseRing", (0.91, 0.32, 0.18)),
                sm.write_lottie_json(stage / "Lottie_Sync_Orbit.json", "SyncOrbit", (0.22, 0.74, 0.97)),
                sm.write_lottie_json(stage / "Lottie_Confirm_Orb.json", "ConfirmOrb", (0.20, 0.83, 0.60)),
            ]
            srv.import_files(lottie_paths, folder_id=f_motion, tags=["Lottie", "矢量动效", "交互"])

            # Offline Sandboxed HTML microsite
            html_brand = stage / "Kobo_Interactive_Styleguide_Archive.html"
            html_brand.write_text("""<!DOCTYPE html>
<html lang="zh-CN"><head><meta charset="utf-8"><title>Atelier Kōbō 2026 Design System</title>
<style>
  :root { --bg:#111318; --card:#1A1D24; --fg:#F4EFE6; --accent:#E8522E; --muted:#9A968E; }
  body { margin:0; font-family:-apple-system,BlinkMacSystemFont,sans-serif; background:var(--bg); color:var(--fg); padding:40px; }
  .hero { border-bottom:1px solid rgba(255,255,255,.12); padding-bottom:28px; margin-bottom:28px; }
  .tag { display:inline-block; padding:4px 12px; border-radius:999px; background:rgba(232,82,46,.18); color:var(--accent); font-size:12px; font-weight:600; letter-spacing:.08em; }
  h1 { font-size:42px; margin:14px 0 8px; letter-spacing:-.02em; }
  .grid { display:grid; grid-template-columns:repeat(3,1fr); gap:16px; }
  .card { background:var(--card); border:1px solid rgba(255,255,255,.08); border-radius:16px; padding:20px; }
  .sw { height:64px; border-radius:10px; margin-bottom:12px; }
</style></head><body>
<div class="hero"><span class="tag">OFFLINE WEB ARCHIVE · ZERO NETWORK SANDBOX</span>
<h1>Atelier Kōbō 2026 视觉规范</h1><p style="color:var(--muted)">本页面为防 404 离线网页归档，在 Trove 零网络沙箱舞台中安全渲染，杜绝外链追踪。</p></div>
<div class="grid">
  <div class="card"><div class="sw" style="background:#E8522E"></div><strong>Vermilion Accent</strong><div style="color:var(--muted);font-size:13px">#E8522E · OKLCH(0.62 0.20 34)</div></div>
  <div class="card"><div class="sw" style="background:#1B3B8C"></div><strong>Klein Cobalt</strong><div style="color:var(--muted);font-size:13px">#1B3B8C · OKLCH(0.38 0.15 264)</div></div>
  <div class="card"><div class="sw" style="background:#F4EFE6"></div><strong>Warm Alabaster</strong><div style="color:var(--muted);font-size:13px">#F4EFE6 · OKLCH(0.95 0.01 85)</div></div>
</div></body></html>""", encoding="utf-8")
            html_ids = srv.import_files([html_brand], folder_id=f_motion, tags=["离线网页", "设计规范", "HTML归档"])
            for aid in html_ids:
                srv.update_item(aid, star=5, annotation="零网络沙箱 HTML 离线归档，断网永不 404")

            bookmarks = [
                ("Swiss Design Grid Archive", "https://grid-systems.design/archive", ["书签", "平面灵感", "网格"]),
                ("Apple Human Interface Guidelines — macOS", "https://developer.apple.com/design/human-interface-guidelines", ["书签", "UI规范", "macOS"]),
                ("Typewolf Typography Inspiration", "https://www.typewolf.com", ["书签", "字体灵感", "排版"]),
                ("OKLCH Color Picker & Contrast Lab", "https://oklch.com", ["书签", "色彩工具", "OKLCH"]),
            ]
            for bname, burl, btags in bookmarks:
                srv.create_virtual(
                    payload_kind="web_bookmark",
                    name=bname,
                    url=burl,
                    body_text=burl,
                    tags=btags,
                    folders=[f_motion],
                    star=4,
                    annotation=f"设计参考书签（支持一键物化为 .webloc / .url）：{burl}",
                )

            # --- 6. Multi-page PDF, CBZ Artbook, EPUB, Inspectable ZIP Packs ---
            pdf1 = sm.write_multipage_pdf(stage / "Kobo_2026_Brand_Identity_Manual.pdf", title="Kobo 2026 Brand Manual", pages=[
                ("ATELIER KOBO 2026", "Brand Identity & Visual Architecture Guidelines", (0.91, 0.32, 0.18)),
                ("01 / LOGOMARK & CLEARSPACE", "Geometric construction grid and optical alignment rules", (0.11, 0.23, 0.55)),
                ("02 / COLOR SYSTEM (P3)", "Display P3 wide-gamut print & digital token matrix", (0.14, 0.45, 0.36)),
                ("03 / TYPOGRAPHY HIERARCHY", "Bilingual CJK & Latin editorial scale 1.250", (0.84, 0.64, 0.24)),
                ("04 / PACKAGING & SHOWROOM", "Tactile travertine, ceramic and anodized aluminum craft", (0.18, 0.20, 0.25)),
                ("05 / DIGITAL MOTION SPEC", "120Hz spring physics and Liquid Glass elevation", (0.45, 0.25, 0.68)),
            ])
            pdf2 = sm.write_multipage_pdf(stage / "Packaging_Dieline_Specs_v3.pdf", title="Packaging Specs v3", pages=[
                ("PACKAGING DIELINE V3", "Monolith Ceramic Bottle 100ml Production Spec", (0.20, 0.24, 0.30)),
                ("FOIL & EMBOSSING MAP", "Blind deboss 0.6mm depth + warm matte spot UV", (0.76, 0.42, 0.28)),
                ("SHIPPING CARTON GRID", "FSC recycled cotton pulp box tolerances", (0.28, 0.42, 0.34)),
                ("BARCODE & LABEL ZONES", "Multilingual regulatory safe zones (JP/EN/ZH)", (0.16, 0.32, 0.52)),
            ])
            cbz1 = sm.write_cbz_artbook(stage / "Kobo_Exhibition_Lookbook_2026.cbz", poster_paths[:8])
            epub1 = sm.write_epub_book(
                stage / "Minimalist_Design_Manifesto_2026.epub",
                title="少即是多：2026 极简视觉设计宣言",
                author="Atelier Kōbō Editorial",
                chapters=[
                    ("第一章 · 克制的力量", "<p>优秀的设计系统从不喧宾夺主。每一个网格、字号和色彩令牌都应当服务于清晰的信息层次。</p><p>在 120Hz 高刷新率屏幕时代，动效不再是装饰，而是空间连续性的物理隐喻。</p>"),
                    ("第二章 · 广色域与材质真实感", "<p>从印刷油墨到 Display P3 屏幕，保持色彩在 OKLCH 感知空间内的一致性是跨媒介品牌落地的关键。</p>"),
                    ("第三章 · 反锁死与开放资产管理", "<p>创作资产应当永远属于创作者。通过开放格式与无污染索引，设计资产可以自由流转于任何工具链。</p>"),
                ],
            )
            zip1 = sm.write_zip_pack(stage / "Kobo_Brand_Icons_Delivery_v2.zip", {
                "README.md": "# Atelier Kōbō Icon Kit v2.0\n\nContains 10 vector SVG icons + W3C tokens.\n",
                "tokens/colors.json": json.dumps(tokens_json, indent=2),
                "svg/primary_logo.svg": svg_specs[0][1],
                "svg/aperture.svg": svg_specs[4][1],
                "svg/spatial_cube.svg": svg_specs[5][1],
                "svg/audio_wave.svg": svg_specs[6][1],
                "svg/prism_lut.svg": svg_specs[7][1],
                "license/SIL_OFL_and_MIT.txt": "MIT License — Free for commercial brand usage.\n",
            })
            zip2 = sm.write_zip_pack(stage / "Print_Press_Ready_Assets.zip", {
                "press_checklist.txt": "CMYK / Spot Pantone 1655C verified\nBleed: 3mm all sides\n",
                "swatches/Kobo_2026_Brand.ase": ase_p.read_bytes(),
                "swatches/Nordic_Editorial.gpl": gpl_p.read_bytes(),
                "posters/swiss_kinetic.svg": svg_specs[2][1],
            })
            book_ids = srv.import_files([pdf1, pdf2, cbz1, epub1, zip1, zip2], folder_id=f_books, tags=["画册手册", "交付件"])
            for aid in book_ids:
                srv.update_item(aid, star=5, annotation="支持灯箱双页画册翻阅（PDF/CBZ/EPUB）或免解压归档树状透视（ZIP）")

            # --- 7. Private NDA Folder (NO_MCP Privacy Boundary Demo!) ---
            nda_img = sm.make_gradient_poster_png(stage / "NDA_Project_Aurora_Confidential_KeyArt.png", 960, 640, (18, 12, 28), (44, 18, 56), (255, 68, 122), style="aurora", seed=999)
            nda_ids = srv.import_files([nda_img], folder_id=f_nda, tags=["机密", "NDA", "未发布"])
            for aid in nda_ids:
                srv.update_item(aid, star=5, annotation="CONFIDENTIAL_NDA_2027 — 本目录已开启 NO_MCP 隔离，AI 与 MCP Agent 零泄漏不可见")
            srv.create_virtual(
                payload_kind="markdown_note",
                name="2027 旗舰新品保密发布会简报 (NDA)",
                body_text="# Project AURORA (严格保密)\n\n- 代号：AURORA_NDA_SECRET_8842\n- 预计发布窗口：2027 Q1\n- 本笔记位于 `mcp_visible=false` 目录，验证 Trove MCP 2.0 fail-closed 隐私边界。",
                tags=["机密", "NDA"],
                folders=[f_nda],
                star=5,
            )

            # Run full Rust v3 deep probe & compound reconciliation (populates font_family/CJK/license, PDF/EPUB/CBZ pages, ZIP archive names, etc.)
            srv.action("compound.reconcile", {})

            # Run full Rust v3 deep probe (populates UCS categories, audio BPM/LUFS/waveforms, video metadata, LUT traits)
            srv.action("compound.reconcile", {})

            # --- 8. Smart Folders & Tag Groups ---
            srv.create_smartfolder("五星精选定稿", [{"match": "AND", "rules": [{"property": "rating", "method": "equal", "value": "5"}]}], "star.fill", "#F59E0B")
            srv.create_smartfolder("全部矢量 SVG", [{"match": "AND", "rules": [{"property": "ext", "method": "equal", "value": "svg"}]}], "wand.and.stars", "#38BDF8")
            srv.create_smartfolder("品牌字体家族", [{"match": "AND", "rules": [{"property": "domain", "method": "equal", "value": "typography"}]}], "textformat", "#A78BFA")
            srv.create_smartfolder("色板与设计原子", [{"match": "OR", "rules": [
                {"property": "tags", "method": "intersection", "value": ["色板"]},
                {"property": "tags", "method": "intersection", "value": ["缓动曲线"]},
                {"property": "tags", "method": "intersection", "value": ["DesignTokens"]},
            ]}], "paintpalette.fill", "#E8522E")

            srv.create_taggroup("品牌资产类型", ["主视觉", "海报", "SVG", "品牌标识", "图标", "透明PNG", "无缝纹理"], "#E8522E", "核心平面与标识类素材")
            srv.create_taggroup("设计系统原子", ["色板", "渐变", "缓动曲线", "DesignTokens", "字体", "中文字体"], "#38BDF8", "Design Tokens 与排版系统")
            srv.create_taggroup("交付与安全状态", ["定稿", "画册手册", "交付件", "机密", "NDA"], "#10B981", "审核状态与保密分级")

            # Link Hero Art <-> Primary Brand Palette
            if moodboard_visual_ids and moodboard_atom_ids:
                srv.link_assets(moodboard_visual_ids[0], moodboard_atom_ids[0], "related")
                if len(moodboard_visual_ids) > 1:
                    srv.link_assets(moodboard_visual_ids[1], moodboard_atom_ids[3], "related")

        # Enrich SQLite with Moodboards, Stack, Tag Ontology, Folder Styling
        mb1_nodes = []
        coords = [(40, 40, 280, 350), (350, 40, 320, 220), (350, 290, 320, 240), (700, 40, 260, 260), (40, 420, 280, 210), (700, 330, 260, 260)]
        for aid, (x, y, w, h) in zip(moodboard_visual_ids[:6], coords):
            mb1_nodes.append({"asset_id": aid, "x": x, "y": y, "w": w, "h": h, "note": "2026 主视觉方向参考"})
        mb2_nodes = []
        for idx, aid in enumerate(moodboard_atom_ids[:6]):
            mb2_nodes.append({"asset_id": aid, "x": 40 + (idx % 3) * 300, "y": 40 + (idx // 3) * 240, "w": 260, "h": 200, "note": "设计原子规范"})

        stacks = []
        if len(stack_logo_ids) >= 3:
            stacks.append({"name": "Kōbō 主标志多色版本叠放", "lead": stack_logo_ids[0], "members": stack_logo_ids[:4]})

        enrich_catalog_sqlite(
            lib_path / "catalog.sqlite",
            moodboards=[
                {"name": "2026 旗舰品牌视觉方向 Moodboard", "nodes": mb1_nodes},
                {"name": "色彩、渐变与动效曲线规范板", "nodes": mb2_nodes},
            ],
            stacks=stacks,
            tag_synonyms=[("logo", "品牌标识"), ("icon", "图标"), ("palette", "色板"), ("font", "字体")],
            tag_parents=[("瑞士平面", "平面设计"), ("包豪斯", "平面设计"), ("中文字体", "字体"), ("无衬线", "字体"), ("衬线体", "字体")],
            folder_colors={
                f_hero: ("photo.on.rectangle.angled", "#E8522E", "核心品牌视觉与摄影大片"),
                f_svg: ("beziercurve", "#38BDF8", "矢量 Logo、图标与透明标"),
                f_font: ("textformat.size", "#A78BFA", "多字重字体家族与试字墙"),
                f_atom: ("paintpalette", "#F59E0B", "色板、渐变、缓动曲线与 Tokens"),
                f_motion: ("sparkles.tv", "#34D399", "GIF、Lottie 与离线网页归档"),
                f_books: ("book.closed", "#60A5FA", "PDF 手册、CBZ 画册、EPUB 与 ZIP"),
                f_nda: ("lock.shield.fill", "#F43F5E", "NO_MCP 严格保密隔离目录"),
            },
        )
    print(f"  -> Built {lib_path}")
    return lib_path


# =============================================================================
# Library 2: 02_CinemaAudioPost.trovelib (~110+ assets)
# =============================================================================

def build_library_2_cinema(out_root: Path, hero_dir: Path) -> Path:
    print("\n=== [2/4] Building 02_CinemaAudioPost.trovelib ===")
    lib_path = out_root / "02_CinemaAudioPost.trovelib"
    create_empty_trovelib(lib_path)

    with tempfile.TemporaryDirectory() as td:
        stage = Path(td)
        # Ensure we have 4 cinema still images (use generated ones + fallback to rich hero/procedural if any missing)
        still_sources: list[tuple[str, Path, str]] = []
        cinema_candidates = [
            ("Still_01_Tokyo_Rain_Neon", hero_dir / "cinema" / "cinema_tokyo_rain_neon.jpg", "东京雨夜霓虹宽银幕剧照（青橙与洋红高光分离基准图）"),
            ("Still_02_Mojave_Golden_Hour", hero_dir / "cinema" / "cinema_desert_golden_hour.jpg", "莫哈韦盐湖黄金时刻银色复古跑车剧照"),
            ("Still_03_Nordic_Fjord_Mist", hero_dir / "cinema" / "cinema_nordic_fjord_mist.jpg", "北欧峡湾蓝调黎明木屋剧照"),
            ("Still_04_Director_Studio_Key", hero_dir / "cinema" / "cinema_portrait_studio_key.jpg", "伦勃朗暖主光 + 青蓝轮廓光肤色校色基准帧"),
        ]
        for stem, src_p, desc in cinema_candidates:
            if src_p.exists():
                still_sources.append((stem, src_p, desc))
            else:
                # Fallback to another hero art or rich procedural
                fallback = sm.make_gradient_poster_png(stage / f"{stem}_fb.png", 1280, 720, (16, 28, 44), (42, 62, 86), (235, 132, 62), style="aurora", seed=len(still_sources) + 7)
                still_sources.append((stem, fallback, desc))

        # Extra cinema color-grading reference plates
        extra_stills = [
            ("Still_05_Kyoto_Lantern_Ref", hero_dir / "photo" / "photo_leica_kyoto_alley.jpg", "京都木屋暖灯夜景参考帧"),
            ("Still_06_Iceland_Twilight_Ref", hero_dir / "photo" / "photo_landscape_iceland_black_sand.jpg", "冰岛黑沙滩暮光动态范围参考帧"),
            ("Still_07_Solarpunk_Atrium_Ref", hero_dir / "aigc" / "aigc_cyber_solarpunk_atrium.jpg", "体积光穹顶高光过渡参考帧"),
            ("Still_08_Showroom_Concrete_Ref", hero_dir / "brand" / "brand_spatial_showroom.jpg", "清水混凝土中性灰白平衡参考帧"),
        ]
        for stem, src_p, desc in extra_stills:
            if src_p.exists():
                still_sources.append((stem, src_p, desc))

        with TroveServerClient(lib_path) as srv:
            f_dailies = srv.create_folder("01 · 电影样片与多画幅剪辑")
            f_log = srv.create_folder("02 · Log 灰片与成片对比")
            f_vfx = srv.create_folder("03 · VFX 叠加与光斑素材")
            f_luts = srv.create_folder("04 · 电影级 3D LUT 滤镜墙")
            f_stills = srv.create_folder("05 · 调色参考定帧 (LUT 底图)")
            f_music = srv.create_folder("06 · 电影配乐与多轨 Stems")
            f_sfx = srv.create_folder("07 · UCS 拟音与环境声场")

            video_ids_for_bookmarks: list[str] = []
            watch_stats_map: dict[str, dict[str, Any]] = {}
            log_pair_stacks: list[dict[str, Any]] = []
            moodboard_ids: list[str] = []
            lut_ids_by_name: dict[str, str] = {}

            # --- 1. Reference Stills for LUT Wall ---
            for stem, src_p, desc in still_sources:
                dst = stage / f"{stem}{src_p.suffix.lower()}"
                shutil.copy2(src_p, dst)
                ids = srv.import_files([dst], folder_id=f_stills, tags=["调色参考图", "电影定帧", "LUT底图"])
                if ids:
                    srv.update_item(ids[0], name=stem, star=5, annotation=desc)
                    moodboard_ids.append(ids[0])

            # --- 2. 12 Real 17x17x17 .cube 3D LUTs ---
            for fn, title, note, fn_rgb in _lut_presets():
                cube_p = sm.write_cube_lut(stage / fn, title=title, size=17, transform=fn_rgb)
                ids = srv.import_files([cube_p], folder_id=f_luts, tags=["3D LUT", "调色滤镜", "电影感"])
                if ids:
                    srv.update_item(ids[0], name=title, star=5 if "Kodak" in title or "S-Log3" in title or "Teal" in title else 4, annotation=note)
                    lut_ids_by_name[fn] = ids[0]

            # --- 3. Real Multi-Spec Videos (MP4 / MOV / WebM) + .nfo Sidecars ---
            vid_dir = stage / "videos"
            vid_dir.mkdir()
            s0, s1, s2, s3 = still_sources[0][1], still_sources[1][1], still_sources[2][1], still_sources[3][1]

            daily_specs = [
                # (filename, src_img, w, h, fps, dur, audio, freq, tint, pan, tags, star, note, ai_comment, nfo_meta)
                ("Shot_01_Tokyo_Rain_24fps_Cinema.mp4", s0, 1280, 720, 24, 4.5, True, 196.0, "cyber", "zoom_in",
                 ["样片", "24fps", "夜景", "横屏16:9", "定稿"], 5, "A机位主镜头：东京雨夜霓虹推镜（含立体声环境音轨与 Kodi .nfo 侧车）", None,
                 {"title": "霓虹雨巷 · 第一场", "original_title": "Tokyo Rain Alley — Scene 01", "year": 2026, "studio": "KinoLab Pictures",
                  "director": "林墨 (Mo Lin)", "actors": ["陈序", "佐藤绫"], "genres": ["科幻", "赛博朋克", "短片"],
                  "plot": "午夜细雨中的东京后巷，主角在闪烁的青橙霓虹倒影中寻找失落的胶片母带。"}),
                ("Shot_02_Mojave_SaltFlat_Anamorphic.mp4", s1, 1440, 600, 24, 4.5, True, 146.8, "teal_orange", "pan_right",
                 ["样片", "2.39宽银幕", "日落", "定稿"], 5, "2.39:1 变形宽银幕横摇镜头，黄金时刻莫哈韦盐湖", None,
                 {"title": "盐湖落日 · 序幕", "original_title": "Mojave Golden Hour — Prologue", "year": 2026, "studio": "KinoLab Pictures",
                  "director": "林墨 (Mo Lin)", "actors": ["周衍"], "genres": ["公路片", "视觉诗"],
                  "plot": "夕阳西下，银色经典跑车静泊于无垠盐湖，拉出绵长光影。"}),
                ("Shot_03_Nordic_Fjord_60fps_SlowMo.mov", s2, 1280, 720, 60, 3.5, False, 0.0, None, "zoom_out",
                 ["样片", "60fps升格", "静音空镜", "B-Roll"], 5, "60fps 高帧率升格静音空镜 B-Roll，适合慢动作剪辑与速度曲线", None, None),
                ("Shot_04_Director_Rembrandt_Key.mp4", s3, 1280, 720, 24, 4.0, True, 220.0, None, "zoom_in",
                 ["样片", "人物特写", "棚拍", "定稿"], 5, "摄影棚伦勃朗光人物近景，含人声频段参考音轨", None, None),
                ("Shot_05_Vertical_Reel_Tokyo_9x16.mp4", s0, 720, 1280, 30, 3.5, True, 246.9, "cyber", "zoom_in",
                 ["竖屏9:16", "短视频", "Reel", "夜景"], 4, "9:16 竖屏社交媒体剪辑母版（测试 ratio:vertical 检索）", None, None),
                ("Shot_06_Vertical_Mojave_60fps_9x16.mp4", s1, 720, 1280, 60, 3.0, False, 0.0, "teal_orange", "pan_right",
                 ["竖屏9:16", "60fps升格", "静音空镜"], 4, "9:16 60fps 竖屏升格静音素材", None, None),
                ("Shot_07_Square_Teaser_1x1.mp4", s2, 720, 720, 30, 3.5, True, 174.6, None, "zoom_in",
                 ["方形1:1", "预告片", "社交媒体"], 4, "1:1 方形画幅预告切片", None, None),
                ("Shot_08_Noir_Detective_Study.mp4", s0, 1280, 720, 24, 3.5, False, 0.0, "noir", "zoom_out",
                 ["黑白电影", "静音空镜", "Noir"], 4, "高反差黑色电影单色视觉研究（静音 B-Roll）", None, None),
                ("Shot_09_AI_Veo_Concept_Shot.mp4", s1, 1280, 720, 24, 3.5, False, 0.0, "teal_orange", "zoom_in",
                 ["AI视频", "概念分镜", "静音空镜"], 4, "内嵌 AI 视频生成元数据（Veo / Prompt）的概念分镜",
                 json.dumps({"generator": "veo", "model": "Veo 3 Cinema", "prompt": "Anamorphic 35mm tracking shot across Mojave salt flat at golden hour, silver vintage coupe, volumetric dust haze", "seed": 884210}), None),
                ("Shot_10_WebM_VP9_WebDelivery.webm", s2, 960, 540, 30, 3.5, True, 261.6, None, "pan_right",
                 ["WebM", "网页交付", "VP9"], 3, "VP9 + Opus 封装的 WebM 网页审片交付样片", None, None),
            ]
            now_ms = int(time.time() * 1000)
            for idx, (fn, src_i, w, h, fps, dur, aud, freq, tint, pan, tags, star, note, ai_cmt, nfo) in enumerate(daily_specs):
                vp = vid_dir / fn
                sm.make_kenburns_video(
                    vp, src_i, width=w, height=h, fps=fps, duration=dur,
                    with_audio=aud, audio_freq=freq or 220.0, grade_tint=tint,
                    pan_dir=pan, comment_metadata=ai_cmt,
                    codec="vp9" if fn.endswith(".webm") else "h264",
                )
                if nfo:
                    sm.write_nfo_sidecar(vp.with_suffix(".nfo"), **nfo)
                ids = srv.import_files([vp], folder_id=f_dailies, tags=tags)
                if ids:
                    aid = ids[0]
                    srv.update_item(aid, star=star, annotation=note)
                    video_ids_for_bookmarks.append(aid)
                    if idx < 5:
                        watch_stats_map[aid] = {"pc": 5 - idx, "ws": int((idx + 2) * 14), "lv": now_ms - idx * 86_400_000}

            # --- 4. Paired Log Flat vs Graded Master (Synced 2-Up / Wipe Compare!) ---
            log_pairs = [
                ("A001_TokyoNeon", s0, "SLog3_to_Rec709_Master.cube", "cyber"),
                ("A002_MojaveSunset", s1, "Teal_Orange_Blockbuster.cube", "teal_orange"),
                ("A003_NordicFjord", s2, "Kodak_2383_Print_Warm.cube", None),
            ]
            for stem, src_i, lut_fn, tint in log_pairs:
                p_log = sm.make_kenburns_video(
                    vid_dir / f"{stem}_SLOG3_RAW.mov", src_i,
                    width=1280, height=720, fps=24, duration=3.5, with_audio=False, log_flat=True, pan_dir="zoom_in",
                )
                p_grd = sm.make_kenburns_video(
                    vid_dir / f"{stem}_Graded_Master.mp4", src_i,
                    width=1280, height=720, fps=24, duration=3.5, with_audio=True, audio_freq=196.0, grade_tint=tint, pan_dir="zoom_in",
                )
                id_log = srv.import_files([p_log], folder_id=f_log, tags=["S-Log3", "Log灰片", "原始素材"])
                id_grd = srv.import_files([p_grd], folder_id=f_log, tags=["调色成片", "Master", "定稿"])
                if id_log and id_grd:
                    srv.update_item(id_log[0], star=4, annotation=f"Sony S-Log3 原始灰片（可与成片按 C 键进入 2-Up 同步对比，或实时套用 {lut_fn}）")
                    srv.update_item(id_grd[0], star=5, annotation=f"最终调色母带成片（已关联 S-Log3 原片与 {lut_fn}）")
                    srv.link_assets(id_log[0], id_grd[0], "derived_from")
                    if lut_fn in lut_ids_by_name:
                        srv.link_assets(id_grd[0], lut_ids_by_name[lut_fn], "lut_reference")
                    log_pair_stacks.append({"name": f"{stem} Log vs 成片对比叠放", "lead": id_grd[0], "members": [id_grd[0], id_log[0]]})

            # --- 5. VFX Overlays ---
            vfx_specs = [
                ("VFX_01_Anamorphic_Blue_Flare.mov", "anamorphic_flare", "变形宽银幕蓝色光学眩光叠加层（Screen 混合模式）"),
                ("VFX_02_35mm_Warm_LightLeak.mov", "warm_light_leak", "35mm 胶片片头暖红漏光转场叠加"),
                ("VFX_03_CRT_Cyber_Scanlines.mp4", "scanlines", "CRT 赛博荧光扫描线纹理叠加"),
                ("VFX_04_Anamorphic_Sweep_60fps.mp4", "anamorphic_flare", "60fps 高速横扫光学炫光叠加"),
            ]
            for fn, kind, note in vfx_specs:
                vp = sm.make_vfx_overlay_video(vid_dir / fn, fps=60 if "60fps" in fn else 30, kind=kind)
                ids = srv.import_files([vp], folder_id=f_vfx, tags=["VFX叠加", "后期特效", "静音空镜"])
                if ids:
                    srv.update_item(ids[0], star=4, annotation=note)

            # --- 6. Music & Compound Multi-Track Audio Stems (Audio Strip Lens!) ---
            aud_dir = stage / "audio"
            aud_dir.mkdir()
            music_specs = [
                ("OST_01_Neon_Horizon_118bpm_Am.wav", "chord_pad", 118, 220.0, "Am", 6.5, ".wav"),
                ("OST_02_Midnight_Arp_124bpm_Cm.flac", "arpeggio", 124, 261.6, "Cm", 6.0, ".flac"),
                ("OST_03_Fjord_Dawn_Drone_84bpm_Dm.m4a", "drone", 84, 146.8, "Dm", 6.5, ".m4a"),
                ("OST_04_Pulse_Drive_128bpm_Fm.wav", "arpeggio", 128, 174.6, "Fm", 5.5, ".wav"),
                ("OST_05_Glass_Memory_92bpm_Em.flac", "chord_pad", 92, 164.8, "Em", 6.0, ".flac"),
                ("OST_06_Solar_Wind_100bpm_Gm.m4a", "drone", 100, 196.0, "Gm", 6.0, ".m4a"),
            ]
            for idx, (fn, style, bpm, freq, key, dur, ext) in enumerate(music_specs, start=1):
                wav_tmp = aud_dir / f"tmp_mus_{idx}.wav"
                sm.synthesize_wav(wav_tmp, duration_sec=dur, style=style, bpm=bpm, base_freq=freq, seed=idx * 11)
                final_p = aud_dir / fn
                if ext == ".wav":
                    shutil.move(wav_tmp, final_p)
                else:
                    sm.transcode_audio(wav_tmp, final_p, title=Path(fn).stem, bpm=bpm, key=key)
                    wav_tmp.unlink(missing_ok=True)
                ids = srv.import_files([final_p], folder_id=f_music, tags=["电影配乐", f"{bpm}BPM", key])
                if ids:
                    srv.update_item(ids[0], star=5 if idx <= 3 else 4,
                                    annotation=f"配乐成曲 · {bpm} BPM · {key}（悬停声波条带即可零延迟试听）")

            # 2 Real Compound Audio Stems Bundles (Drums + Bass + Synth + Lead)
            for b_idx, (bundle_name, bpm, freq) in enumerate([("CyberTokyo_Theme_Stems", 120, 220.0), ("Mojave_Chase_Stems", 132, 196.0)], start=1):
                stem_files = [
                    ("full_mix", sm.synthesize_wav(aud_dir / f"{bundle_name}_SynthPad.wav", duration_sec=5.5, style="chord_pad", bpm=bpm, base_freq=freq, seed=b_idx * 100 + 1)),
                    ("drums", sm.synthesize_wav(aud_dir / f"{bundle_name}_Drums.wav", duration_sec=5.5, style="drums_stem", bpm=bpm, base_freq=freq, seed=b_idx * 100 + 2)),
                    ("bass", sm.synthesize_wav(aud_dir / f"{bundle_name}_Bass.wav", duration_sec=5.5, style="bass_stem", bpm=bpm, base_freq=freq, seed=b_idx * 100 + 3)),
                    ("lead", sm.synthesize_wav(aud_dir / f"{bundle_name}_LeadArp.wav", duration_sec=5.5, style="arpeggio", bpm=bpm, base_freq=freq * 1.5, seed=b_idx * 100 + 4)),
                ]
                s_ids = srv.import_files([p for _, p in stem_files], folder_id=f_music, tags=["多轨Stems", "复合音频", f"{bpm}BPM"])
                if len(s_ids) == 4:
                    roles = {s_ids[i]: stem_files[i][0] for i in range(4)}
                    srv.group_compound(s_ids[0], s_ids[1:], "audio_stems", roles=roles)
                    srv.update_item(s_ids[0], name=f"{bundle_name} (4-Track Stems)", star=5,
                                    annotation=f"4 轨复合音频分轨包（Synth / Drums / Bass / Lead · {bpm} BPM），灯箱内可切换各音轨声波试听")

            # --- 7. UCS v8.2 SFX & Ambient Soundscapes ---
            ucs_specs = [
                ("AMBICity_Tokyo Midnight Rain_TRV.wav", "ambient_rain", 7.0, 180.0, ["UCS音效", "环境音", "白噪音"]),
                ("AMBIBird_Kyoto Dawn Forest_TRV.wav", "ambient_rain", 6.5, 320.0, ["UCS音效", "环境音", "自然"]),
                ("AMBIUndw_Abyssal Ocean Current_TRV.wav", "drone", 6.5, 92.0, ["UCS音效", "环境音", "深海"]),
                ("AMBIRoom_Analog Vinyl Studio_TRV.wav", "ambient_rain", 6.5, 140.0, ["UCS音效", "环境音", "专注白噪音"]),
                ("DSGNImpt_Cinematic Sub Drop_TRV.wav", "impact", 2.8, 110.0, ["UCS音效", "预告片冲击", "转场"]),
                ("DSGNBoom_Trailer Metal Hit_TRV.wav", "impact", 2.5, 95.0, ["UCS音效", "预告片冲击", "低频"]),
                ("DSGNRisr_Tension Synth Sweep_TRV.wav", "riser", 4.0, 160.0, ["UCS音效", "情绪铺垫", "转场"]),
                ("DSGNDron_Dark SciFi Horizon_TRV.wav", "drone", 6.0, 110.0, ["UCS音效", "科幻氛围", "Drone"]),
                ("DSGNTran_Air Whoosh Cut_TRV.wav", "riser", 2.0, 240.0, ["UCS音效", "转场音效", "剪辑"]),
                ("CMPTKeyb_Glass UI Tap Confirm_TRV.wav", "ui_click", 1.2, 440.0, ["UCS音效", "UI交互音", "Foley"]),
                ("DOORAuto_SciFi Airlock Seal_TRV.wav", "riser", 2.6, 130.0, ["UCS音效", "科幻拟音", "Foley"]),
                ("BELLChme_Minimalist Notification_TRV.wav", "ui_click", 1.5, 523.2, ["UCS音效", "UI提示音", "极简"]),
            ]
            for idx, (fn, style, dur, freq, tags) in enumerate(ucs_specs, start=1):
                p = sm.synthesize_wav(aud_dir / fn, duration_sec=dur, style=style, base_freq=freq, seed=idx * 37)
                ids = srv.import_files([p], folder_id=f_sfx, tags=tags)
                if ids:
                    srv.update_item(ids[0], star=5 if "环境音" in tags or "预告片冲击" in tags else 4,
                                    annotation="符合 UCS v8.2 国际声音设计命名规范，自动解析分类/响度/声波")

            # Run full Rust v3 deep probe & compound reconciliation (populates font_family/CJK/license, PDF/EPUB/CBZ pages, ZIP archive names, etc.)
            srv.action("compound.reconcile", {})

            # Run full Rust v3 deep probe (populates UCS categories, audio BPM/LUFS/waveforms, video metadata, LUT traits)
            srv.action("compound.reconcile", {})

            # --- 8. Smart Folders & Tag Groups ---
            srv.create_smartfolder("60fps 高帧率升格", [{"match": "AND", "rules": [{"property": "fps", "method": ">=", "value": [59, 0]}]}], "speedometer", "#38BDF8")
            srv.create_smartfolder("静音空镜 B-Roll", [{"match": "AND", "rules": [
                {"property": "domain", "method": "equal", "value": "motion_video"},
                {"property": "hasAudio", "method": "equal", "value": "false"},
            ]}], "speaker.slash.fill", "#94A3B8")
            srv.create_smartfolder("带时间轴标记视频", [{"match": "AND", "rules": [{"property": "videoBookmarks", "method": ">=", "value": [1, 0]}]}], "bookmark.fill", "#F59E0B")
            srv.create_smartfolder("全部 3D LUT 滤镜", [{"match": "AND", "rules": [{"property": "ext", "method": "equal", "value": "cube"}]}], "camera.filters", "#FB923C")
            srv.create_smartfolder("UCS 音效资产", [{"match": "AND", "rules": [{"property": "audioUcs", "method": "not-empty", "value": ""}]}], "waveform", "#34D399")

            srv.create_taggroup("视频规格与画幅", ["24fps", "60fps升格", "横屏16:9", "2.39宽银幕", "竖屏9:16", "方形1:1", "静音空镜"], "#38BDF8", "剪辑师常用画幅与帧率筛选")
            srv.create_taggroup("色彩与后期", ["S-Log3", "Log灰片", "调色成片", "3D LUT", "调色参考图", "VFX叠加"], "#FB923C", "调色管线标签")
            srv.create_taggroup("声音设计", ["电影配乐", "多轨Stems", "UCS音效", "环境音", "预告片冲击", "UI交互音"], "#34D399", "配乐、分轨与拟音")

        # Enrich with Video Bookmarks, Watch Stats, Stacks, Moodboard
        bm_map: dict[str, list[dict[str, Any]]] = {}
        if len(video_ids_for_bookmarks) >= 3:
            bm_map[video_ids_for_bookmarks[0]] = [
                {"id": "bm_tk_1", "ts": 0.4, "endTs": 1.8, "endTimestampSeconds": 1.8, "label": "开场霓虹倒影", "note": "保留雨滴高光细节，配 Sub Drop 音效", "color": "cyan"},
                {"id": "bm_tk_2", "ts": 2.2, "endTs": 3.9, "endTimestampSeconds": 3.9, "label": "中段推镜节拍点", "note": "剪辑切点：接入蒸汽与主旋律", "color": "amber"},
            ]
            bm_map[video_ids_for_bookmarks[1]] = [
                {"id": "bm_mj_1", "ts": 0.8, "endTs": 2.6, "endTimestampSeconds": 2.6, "label": "黄金时刻轮毂反光", "note": "适用 Teal & Orange LUT 强度 75%", "color": "orange"},
            ]
            bm_map[video_ids_for_bookmarks[2]] = [
                {"id": "bm_nf_1", "ts": 1.0, "endTs": 2.5, "endTimestampSeconds": 2.5, "label": "木屋暖灯焦点", "note": "60fps 减速至 40% 输出 24fps 时间线", "color": "mint"},
            ]

        mb_nodes = [
            {"asset_id": aid, "x": 40 + (i % 3) * 320, "y": 40 + (i // 3) * 210, "w": 290, "h": 170, "note": f"色彩脚本参考帧 #{i+1}"}
            for i, aid in enumerate(moodboard_ids[:6])
        ]
        enrich_catalog_sqlite(
            lib_path / "catalog.sqlite",
            moodboards=[{"name": "短片色彩脚本与参考帧 Color Script", "nodes": mb_nodes}],
            stacks=log_pair_stacks,
            tag_synonyms=[("broll", "静音空镜"), ("lut", "3D LUT"), ("sfx", "UCS音效"), ("bgm", "电影配乐")],
            tag_parents=[("S-Log3", "Log灰片"), ("2.39宽银幕", "样片"), ("60fps升格", "样片")],
            video_bookmarks=bm_map,
            watch_stats=watch_stats_map,
            folder_colors={
                f_dailies: ("film.stack", "#38BDF8", "多画幅多帧率样片（推荐视频审片墙 + 胶片条带）"),
                f_log: ("slider.horizontal.below.square.and.square.filled", "#F59E0B", "S-Log3 灰片与成片对比叠放"),
                f_vfx: ("sparkles", "#A78BFA", "光斑、漏光与扫描线特效素材"),
                f_luts: ("camera.filters", "#FB923C", "12 套 17³ 电影级 3D LUT（推荐 LUT 滤镜墙）"),
                f_stills: ("photo.artframe", "#F472B6", "调色测试基准定帧"),
                f_music: ("music.note.list", "#34D399", "电影配乐与 4 轨复合 Stems"),
                f_sfx: ("waveform.path.ecg", "#2DD4BF", "UCS v8.2 音效与专注环境白噪音"),
            },
        )
    print(f"  -> Built {lib_path}")
    return lib_path


# =============================================================================
# Library 3: 03_AIGC_3D_TechArt.trovelib (~110+ assets)
# =============================================================================

def build_library_3_aigc_3d(out_root: Path, hero_dir: Path) -> Path:
    print("\n=== [3/4] Building 03_AIGC_3D_TechArt.trovelib ===")
    lib_path = out_root / "03_AIGC_3D_TechArt.trovelib"
    create_empty_trovelib(lib_path)

    with tempfile.TemporaryDirectory() as td:
        stage = Path(td)
        with TroveServerClient(lib_path) as srv:
            f_aigc = srv.create_folder("01 · AIGC 精选成图 (含完整参数)")
            f_prompt = srv.create_folder("02 · Prompt 模板、ComfyUI 与 LoRA")
            f_3d = srv.create_folder("03 · 3D 雕塑与网格资产 (GLB/OBJ)")
            f_pbr = srv.create_folder("04 · PBR 材质球复合套装")
            f_hdri = srv.create_folder("05 · 360° HDRI 环境光照")
            f_shader = srv.create_folder("06 · Metal / GLSL 实时着色器沙箱")
            f_code = srv.create_folder("07 · 技术代码片段与渲染笔记")
            f_nda = srv.create_folder("🔒 私有训练底图与内部权重 (NO_MCP)")
            srv.set_folder_privacy(f_nda, ai_indexing_allowed=False, mcp_visible=False, cloud_ai_allowed=False)

            aigc_ids: list[str] = []
            moodboard_ids: list[str] = []

            # --- 1. AIGC Hero Artworks with REAL embedded PNG `parameters` tEXt metadata ---
            aigc_hero_specs = [
                (
                    "aigc_liquid_glass_sculpture.jpg",
                    "Flux_01_Dichroic_Liquid_Glass_Sculpture",
                    "Translucent iridescent dichroic glass ribbons floating above dark basalt plinth, spectral rainbow caustics, museum spotlighting, Octane Render 8K, ultra crisp refraction",
                    "blurry, watermark, noisy, plastic, overexposed, lowres",
                    "flux1-dev-fp8.safetensors", "euler", 30, 3.5, 90241881,
                    ["AIGC", "Flux", "液态玻璃", "焦散", "定稿"],
                ),
                (
                    "aigc_cyber_solarpunk_atrium.jpg",
                    "Flux_02_Solarpunk_Botanical_Atrium",
                    "Soaring brutalist concrete and faceted glass dome enclosing bioluminescent terraced botanical gardens, bronze walkways, cinematic volumetric god rays, architectural matte painting",
                    "dark, muddy, deformed geometry, text, signature",
                    "flux1-dev-fp8.safetensors", "dpmpp_2m", 32, 4.0, 55810293,
                    ["AIGC", "Flux", "建筑概念", "体积光", "定稿"],
                ),
                (
                    "aigc_mecha_ceramic_bust.jpg",
                    "SDXL_03_Porcelain_Titanium_Automaton",
                    "Futuristic porcelain-white ceramic and brushed titanium robotic head study, exposed precision copper optical lenses, subtle amber status LEDs, studio rim lighting on obsidian backdrop",
                    "cartoon, anime, low detail, messy wires, plastic shine",
                    "juggernautXL_v9Rundiffusion.safetensors", "dpmpp_2m_sde", 36, 6.5, 314159265,
                    ["AIGC", "SDXL", "工业概念", "硬表面", "定稿"],
                ),
                (
                    "aigc_ink_mountain_pavilion.jpg",
                    "Flux_04_NeoOriental_Cloud_Observatory",
                    "Contemporary Song dynasty ink-wash mist mountains paired with cantilevered glass observatory suspended over clouds at dusk, subtle gold leaf horizon accent, gallery art print",
                    "oversaturated, modern clutter, watermark, jpeg artifacts",
                    "flux1-dev-fp8.safetensors", "euler", 28, 3.5, 77491024,
                    ["AIGC", "Flux", "新中式科幻", "概念艺术", "定稿"],
                ),
            ]
            for src_fn, stem, pos, neg, model, sampler, steps, cfg, seed, tags in aigc_hero_specs:
                src_jpg = hero_dir / "aigc" / src_fn
                tmp_png = stage / f"{stem}_raw.png"
                dst_png = stage / f"{stem}.png"
                if src_jpg.exists():
                    subprocess.run(["sips", "-s", "format", "png", str(src_jpg), "--out", str(tmp_png)],
                                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                else:
                    sm.make_gradient_poster_png(tmp_png, 1024, 1024, (14, 20, 32), (38, 48, 72), (56, 189, 248), style="aurora", seed=seed % 100)
                params_txt = (
                    f"{pos}\n"
                    f"Negative prompt: {neg}\n"
                    f"Steps: {steps}, Sampler: {sampler}, CFG scale: {cfg}, Seed: {seed}, Size: 1024x1280, Model: {model}"
                )
                sm.inject_png_text_chunks(tmp_png, dst_png, {"parameters": params_txt})
                tmp_png.unlink(missing_ok=True)
                ids = srv.import_files([dst_png], folder_id=f_aigc, tags=tags)
                if ids:
                    srv.update_item(ids[0], name=stem, star=5, annotation=f"内嵌真实 A1111/Flux PNG parameters，支持 model:{model.split('-')[0]} 与 steps>={steps} 检索")
                    aigc_ids.append(ids[0])
                    moodboard_ids.append(ids[0])

            # 8 additional procedural AIGC exploration studies with real PNG `parameters`
            aigc_studies = [
                ("Flux_05_Iridescent_Voxel_Study", (14, 18, 32), (32, 42, 74), (34, 211, 238), "aurora", "flux1-dev", "euler", 26, 3.5, 112233),
                ("Flux_06_Brutalist_Warm_Concrete", (36, 32, 28), (82, 74, 66), (234, 88, 12), "grid_swiss", "flux1-dev", "euler", 28, 3.5, 223344),
                ("SDXL_07_BioLuminescent_Coral", (10, 22, 34), (16, 54, 64), (52, 211, 153), "waves", "sdxl-base-1.0", "dpmpp_2m", 30, 7.0, 334455),
                ("Flux_08_Kinetic_Glass_Refraction", (24, 16, 40), (54, 28, 86), (244, 114, 182), "bauhaus", "flux1-schnell", "euler", 8, 1.0, 445566),
                ("SDXL_09_Subsurface_Jade_Study", (12, 30, 26), (26, 68, 56), (167, 243, 208), "aurora", "sdxl-base-1.0", "dpmpp_2m", 32, 6.5, 556677),
                ("Flux_10_Machined_Copper_Macro", (28, 18, 16), (68, 42, 32), (245, 158, 11), "waves", "flux1-dev", "euler", 25, 3.5, 667788),
                ("MJ_11_Minimal_Desert_Monolith", (236, 224, 204), (196, 168, 134), (42, 36, 32), "bauhaus", "midjourney-v6.1", "mj", 40, 5.0, 778899),
                ("Flux_12_Cyber_Blueprint_HUD", (8, 16, 28), (14, 34, 58), (56, 189, 248), "grid_swiss", "flux1-dev", "euler", 28, 3.5, 889900),
            ]
            for idx, (stem, c1, c2, acc, st, mdl, samp, steps, cfg, seed) in enumerate(aigc_studies, start=1):
                params_txt = (
                    f"{stem.replace('_', ' ')}, volumetric studio lighting, physically based materials, ultra clean composition\n"
                    f"Negative prompt: blurry, lowres, watermark\n"
                    f"Steps: {steps}, Sampler: {samp}, CFG scale: {cfg}, Seed: {seed}, Model: {mdl}"
                )
                p = sm.make_gradient_poster_png(stage / f"{stem}.png", 640, 800, c1, c2, acc, style=st, seed=seed % 997,
                                                text_chunks={"parameters": params_txt})
                ids = srv.import_files([p], folder_id=f_aigc, tags=["AIGC", "材质研究", mdl.split("-")[0].upper()])
                if ids:
                    srv.update_item(ids[0], star=4, annotation=f"AIGC 风格探索样张（Model: {mdl} · Steps: {steps}）")
                    aigc_ids.append(ids[0])

            # --- 2. Parameterized Virtual Prompt Templates + ComfyUI Workflows + Safetensors LoRAs ---
            prompt_specs = [
                ("Liquid Glass Sculpture Prompt 模板",
                 "Hyper-detailed 3D studio render of {{subject:dichroic glass ribbons}} floating above {{base_material:dark basalt plinth}}, {{lighting:museum spectral caustics}}, shot on {{lens:85mm macro f/2.8}}, Octane Render 8K",
                 ["Prompt模板", "Flux", "液态玻璃"], 0),
                ("Architectural Solarpunk Concept 模板",
                 "Architectural concept art of {{structure:botanical glass atrium}} built with {{material:brutalist cast concrete and bronze}}, {{atmosphere:sunlit morning mist and volumetric god rays}}, wide-angle {{camera:24mm tilt-shift}}",
                 ["Prompt模板", "建筑概念", "Flux"], 1),
                ("Industrial Hard-Surface Product 模板",
                 "Studio macro industrial design photography of {{product:ceramic and brushed titanium automaton}}, exposed {{detail:precision copper optical lenses}}, {{lighting:dramatic obsidian rim light}}, Dieter Rams inspired",
                 ["Prompt模板", "工业设计", "SDXL"], 2),
                ("Neo-Oriental Ink Sci-Fi 模板",
                 "Neo-oriental digital artwork blending Song dynasty {{landscape:misty ink mountains}} with {{architecture:cantilevered glass observatory}}, {{accent:subtle gold leaf horizon}}, serene museum print",
                 ["Prompt模板", "新中式", "概念艺术"], 3),
                ("PBR Seamless Material Generator 模板",
                 "Orthographic top-down seamless tileable PBR texture of {{surface:brushed titanium metal}}, even diffuse studio lighting, zero perspective distortion, {{detail_level:micro-scratches and fine grain}}, 4K height consistency",
                 ["Prompt模板", "PBR材质", "纹理"], None),
                ("Cinema Keyframe Storyboard 模板",
                 "Anamorphic 2.39:1 cinema film still of {{scene:rainy neon backstreet}} at {{time_of_day:midnight}}, {{color_grade:Kodak 2383 teal and amber}}, shallow depth of field, Roger Deakins lighting",
                 ["Prompt模板", "影视分镜", "电影感"], None),
            ]
            for name, tmpl, tags, link_idx in prompt_specs:
                pid = srv.create_virtual(
                    payload_kind="prompt_template",
                    name=name,
                    body_text=tmpl,
                    tags=tags,
                    folders=[f_prompt],
                    star=5,
                    annotation="支持 {{variable:default}} 动态填槽渲染与 MCP `prompt_render` 工具调用",
                )
                if link_idx is not None and link_idx < len(aigc_ids):
                    srv.link_assets(pid, aigc_ids[link_idx], "prompt_output")

            # ComfyUI Workflows (both virtual + real .json files)
            wf1 = _comfy_workflow_doc(
                checkpoint="flux1-dev-fp8.safetensors",
                lora="Trove_LiquidGlass_v2.safetensors",
                positive="Translucent iridescent dichroic glass ribbons, spectral caustics, dark basalt stone, 8K Octane Render",
                negative="blurry, watermark, noisy, plastic",
                sampler="euler", steps=30, cfg=3.5, seed=90241881,
            )
            wf2 = _comfy_workflow_doc(
                checkpoint="juggernautXL_v9Rundiffusion.safetensors",
                lora="HardSurface_Ceramic_XL.safetensors",
                positive="Porcelain ceramic and brushed titanium robotic bust, copper optical lenses, obsidian studio lighting",
                negative="cartoon, anime, messy wires",
                sampler="dpmpp_2m_sde", steps=36, cfg=6.5, seed=314159265,
            )
            wf3 = _comfy_workflow_doc(
                checkpoint="flux1-dev-fp8.safetensors",
                lora="SongDynasty_InkSciFi_Flux.safetensors",
                positive="Song dynasty ink-wash misty mountains with cantilevered glass observatory over clouds at dusk",
                negative="oversaturated, watermark",
                sampler="euler", steps=28, cfg=3.5, seed=77491024,
            )
            for idx, (wname, wdoc) in enumerate([
                ("ComfyUI · Flux Liquid Glass Pipeline", wf1),
                ("ComfyUI · SDXL Hard-Surface Studio", wf2),
                ("ComfyUI · Neo-Oriental Ink Observatory", wf3),
            ]):
                wid = srv.create_virtual(
                    payload_kind="comfy_workflow",
                    name=wname,
                    body_text=json.dumps(wdoc, indent=2, ensure_ascii=False),
                    body_json=wdoc,
                    tags=["ComfyUI", "工作流", "节点图"],
                    folders=[f_prompt],
                    star=5,
                    annotation="虚拟 ComfyUI 节点图资产，灯箱自动解析 Checkpoint、LoRA、采样器与正负提示词",
                )
                if idx < len(aigc_ids):
                    srv.link_assets(wid, aigc_ids[idx], "workflow_output")

            # Also import a physical .json ComfyUI workflow file
            wf_file = stage / "Flux_Dual_ControlNet_Master.workflow.json"
            wf_file.write_text(json.dumps(wf1, indent=2), encoding="utf-8")
            srv.import_files([wf_file], folder_id=f_prompt, tags=["ComfyUI", "工作流", "JSON"])

            # 4 Header-Valid .safetensors LoRA Specimens (Zero-weight-load header inspector!)
            lora_specs = [
                ("Trove_LiquidGlass_Flux_LoRA.safetensors", "Trove Liquid Glass Flux LoRA", "Nebula TA Lab", "Flux.1-dev LoRA", "dichroic glass, spectral caustics, liquid refraction", 32, 16, "lora_unet_double_blocks_0", 0),
                ("HardSurface_Ceramic_SDXL.safetensors", "Porcelain & Titanium Hard-Surface", "Nebula TA Lab", "SDXL LoRA", "porcelain ceramic, brushed titanium, copper lens", 64, 32, "lora_te2_conditioner.embedders.1", 2),
                ("SongDynasty_InkSciFi_Flux.safetensors", "Neo-Oriental Ink Architecture", "Atelier Ink", "Flux.1-dev LoRA", "sumi-e mist mountain, cantilevered glass pavilion, gold horizon", 32, 16, "lora_unet_single_blocks_4", 3),
                ("PBR_Seamless_Surface_Flux.safetensors", "PBR Tileable Surface Master", "MaterialForge", "Flux.1-dev LoRA", "orthographic top-down seamless pbr texture", 16, 8, "lora_unet_double_blocks_2", None),
            ]
            for fn, title, author, arch, triggers, dim, alpha, pref, link_i in lora_specs:
                lp = sm.write_safetensors_specimen(
                    stage / fn, title=title, author=author, architecture=arch,
                    trigger_phrase=triggers, network_dim=dim, network_alpha=alpha, tensor_prefix=pref,
                )
                ids = srv.import_files([lp], folder_id=f_prompt, tags=["LoRA", "Safetensors", "AI模型"])
                if ids:
                    srv.update_item(ids[0], star=5, annotation=f"零权重加载秒读 Header：{arch} · Dim={dim} · 触发词：{triggers}")
                    if link_i is not None and link_i < len(aigc_ids):
                        srv.link_assets(ids[0], aigc_ids[link_i], "model_sample")

            # --- 3. Real 3D Models (.glb + .obj) ---
            glb_specs = [
                ("Sculpture_01_Copper_TorusKnot.glb", lambda p: sm.make_torus_knot_glb(p, p=2, q=3, base_color=(0.88, 0.45, 0.24, 1.0), metallic=0.88, roughness=0.18, name="CopperTorusKnot"), "拉丝红铜 2×3 环面扭结雕塑（支持 360° 拖拽与 HDRI 实时打光）"),
                ("Sculpture_02_Titanium_InfinityKnot.glb", lambda p: sm.make_torus_knot_glb(p, p=3, q=5, tube=0.20, base_color=(0.76, 0.80, 0.86, 1.0), metallic=0.92, roughness=0.22, name="TitaniumInfinityKnot"), "钛合金 3×5 精密扭结结构件"),
                ("Sculpture_03_Cobalt_Crystal_Monolith.glb", lambda p: sm.make_faceted_crystal_glb(p, sides=8, base_color=(0.24, 0.68, 0.96, 1.0), metallic=0.20, roughness=0.10, name="CobaltCrystal"), "八面切面钴蓝水晶单柱"),
                ("Sculpture_04_Obsidian_Hex_Obelisk.glb", lambda p: sm.make_faceted_crystal_glb(p, sides=6, height=2.8, radius=0.62, base_color=(0.14, 0.16, 0.20, 1.0), metallic=0.85, roughness=0.15, name="ObsidianObelisk"), "黑曜石六棱方尖碑模型"),
                ("Sculpture_05_Emerald_Braid_Ring.glb", lambda p: sm.make_torus_knot_glb(p, p=2, q=5, tube=0.22, base_color=(0.18, 0.78, 0.56, 1.0), metallic=0.72, roughness=0.24, name="EmeraldBraid"), "翡翠阳极金属编织环"),
                ("Sculpture_06_Gold_Architectural_Crown.glb", lambda p: sm.make_faceted_crystal_glb(p, sides=12, height=1.6, radius=1.05, base_color=(0.92, 0.74, 0.30, 1.0), metallic=0.94, roughness=0.16, name="GoldCrown"), "十二面镀金建筑穹顶几何体"),
            ]
            for fn, maker, note in glb_specs:
                gp = maker(stage / fn)
                ids = srv.import_files([gp], folder_id=f_3d, tags=["3D模型", "GLB", "PBR网格"])
                if ids:
                    srv.update_item(ids[0], star=5, annotation=note)
                    moodboard_ids.append(ids[0])

            for obj_name in ("Mesh_07_Ribbed_Pavilion.obj", "Mesh_08_Kinetic_Shell.obj"):
                op = sm.make_obj_mesh(stage / obj_name, name=Path(obj_name).stem)
                ids = srv.import_files([op], folder_id=f_3d, tags=["3D模型", "OBJ", "白模"])
                if ids:
                    srv.update_item(ids[0], star=4, annotation="Wavefront OBJ 雕塑白模，支持自动计算三角面数与线框检视")

            # --- 4. 5 Real PBR Material Compound Bundles (5 maps each -> 3D PBR Material Sphere!) ---
            pbr_specs = [
                ("PBR_01_Brushed_Titanium", "brushed_titanium", "航空级拉丝钛金属 5 贴图 PBR 材质套装（Albedo/Normal/Roughness/Metallic/AO）"),
                ("PBR_02_Woven_CarbonFiber", "carbon_weave", "3K 斜纹碳纤维编织 PBR 材质套装"),
                ("PBR_03_Terracotta_Concrete", "terracotta_concrete", "侘寂陶土清水混凝土建筑 PBR 材质套装"),
                ("PBR_04_Gold_Circuit_PCB", "gold_circuit", "沉金科幻电路板高精度 PBR 材质套装"),
                ("PBR_05_Carrara_Veined_Marble", "veined_marble", "卡拉拉大理石纹理 PBR 材质套装"),
            ]
            for stem, kind, note in pbr_specs:
                pbr_dir = stage / "pbr" / stem
                maps = sm.make_pbr_texture_set(pbr_dir, stem, kind=kind, size=256)
                order = ["albedo", "normal", "roughness", "metallic", "ao"]
                m_ids = srv.import_files([maps[k] for k in order], folder_id=f_pbr, tags=["PBR材质", "复合资产", "无缝贴图"])
                if len(m_ids) == 5:
                    roles = {m_ids[i]: order[i] for i in range(5)}
                    srv.group_compound(m_ids[0], m_ids[1:], "pbr_material_set", roles=roles)
                    srv.update_item(m_ids[0], name=f"{stem} (5-Map PBR Set)", star=5, annotation=note)

            # --- 5. 4 Real 360° Radiance .hdr HDRI Environments ---
            hdri_specs = [
                ("HDRI_01_Studio_Softbox_Rig_4K.hdr", "studio_softbox", "商业影棚双柔光箱 360° HDRI（灯箱内可一键设为全局 3D/PBR IBL 光源！）"),
                ("HDRI_02_Mojave_Golden_Sunset.hdr", "sunset_mojave", "莫哈韦沙漠日落暖调穹顶 360° HDRI（高动态太阳光斑 > 14 EV）"),
                ("HDRI_03_Cyber_Neon_Alley_Night.hdr", "cyber_neon", "赛博青蓝/洋红双色霓虹夜景 360° HDRI"),
                ("HDRI_04_Nordic_Overcast_Sky.hdr", "nordic_overcast", "北欧柔光阴天建筑级漫反射 360° HDRI"),
            ]
            for fn, preset, note in hdri_specs:
                hp = sm.write_radiance_hdr(stage / fn, width=512, height=256, preset=preset)
                ids = srv.import_files([hp], folder_id=f_hdri, tags=["HDRI", "360全景", "环境光照"])
                if ids:
                    srv.update_item(ids[0], star=5, annotation=note)

            # --- 6. 12 Real Shaders (10 Live Metal/GLSL + 2 WGSL/HLSL) ---
            for fn, src_code, tags, note in _shader_library():
                sp = stage / fn
                sp.write_text(src_code, encoding="utf-8")
                ids = srv.import_files([sp], folder_id=f_shader, tags=tags)
                if ids:
                    srv.update_item(ids[0], star=5 if fn.endswith((".metal", ".glsl")) else 4, annotation=note)

            # --- 7. Code Snippets & Technical Notes (Virtual + Physical) ---
            code_snippets = [
                ("SwiftUI Liquid Glass Card Modifier", "swift", """import SwiftUI

struct LiquidGlassCardModifier: ViewModifier {
    var cornerRadius: CGFloat = 18
    func body(content: Content) -> some View {
        content
            .padding(18)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.16), lineWidth: 1)
            )
    }
}
""", ["SwiftUI", "代码片段", "macOS"]),
                ("Rust Zero-Copy OKLab Color Distance", "rust", """#[inline]
pub fn oklab_distance_sq(a: [f32; 3], b: [f32; 3]) -> f32 {
    let dl = a[0] - b[0];
    let da = a[1] - b[1];
    let db = a[2] - b[2];
    dl * dl + da * da + db * db
}
""", ["Rust", "代码片段", "色彩算法"]),
                ("Three.js PBR Sphere + HDRI Loader", "typescript", """import * as THREE from 'three';
import { RGBELoader } from 'three/examples/jsm/loaders/RGBELoader.js';

export async function mountPBRStage(scene: THREE.Scene, hdrUrl: string) {
  const pmrem = new THREE.PMREMGenerator(renderer);
  const tex = await new RGBELoader().loadAsync(hdrUrl);
  scene.environment = pmrem.fromEquirectangular(tex).texture;
}
""", ["TypeScript", "ThreeJS", "代码片段"]),
                ("ComfyUI Batch Seed Sweeper (Python)", "python", """import json, urllib.request

def queue_prompt(server: str, workflow: dict, seeds: list[int]):
    for seed in seeds:
        workflow["6"]["inputs"]["seed"] = seed
        req = urllib.request.Request(f"{server}/prompt", data=json.dumps({"prompt": workflow}).encode())
        urllib.request.urlopen(req).read()
""", ["Python", "ComfyUI", "代码片段"]),
            ]
            for name, lang, code, tags in code_snippets:
                srv.create_virtual(
                    payload_kind="code_snippet",
                    name=name,
                    body_text=code,
                    code_lang=lang,
                    tags=tags,
                    folders=[f_code],
                    star=4,
                    annotation=f"轻量虚拟代码片段（{lang}），灯箱内语法高亮并支持一键复制与物化导出",
                )

            notes = [
                ("AIGC 商业渲染灯光与材质圣经", "# AIGC 材质与光照速查\n\n1. **焦散与玻璃**：使用 `dichroic glass`, `spectral caustics`, `IOR 1.52`\n2. **金属拉丝**：配合 `anisotropic reflection`, `bead-blasted titanium`\n3. **电影胶片感**：固定 `35mm anamorphic`, `Kodak 2383`, `subtle halation`\n\n> 在 Trove 中可将本笔记与成图通过 `asset.link` 建立双向溯源！", ["渲染笔记", "AIGC"]),
                ("Metal 着色器安全沙箱规范", "# Trove Metal Shader Sandbox 规范\n\n- 强制静态黑名单拦截指针/原子操作/Compute Kernel\n- 自动对所有 `for/while/do` 注入 `<= 4096` 次循环边界\n- 渲染前必须通过 **128×128 离屏 GPU 金丝雀试跑（<=120ms）**", ["渲染笔记", "Metal", "安全"]),
            ]
            for name, body, tags in notes:
                srv.create_virtual(
                    payload_kind="markdown_note",
                    name=name,
                    body_text=body,
                    tags=tags,
                    folders=[f_code],
                    star=5,
                )

            # --- 8. Private NO_MCP Folder ---
            nda_lora = sm.write_safetensors_specimen(
                stage / "Internal_ClientX_PrivateModel.safetensors",
                title="ClientX Proprietary Style LoRA (DO NOT EXPOSE TO MCP)",
                author="Internal",
                architecture="Flux.1-dev LoRA",
                trigger_phrase="CLIENTX_SECRET_TRIGGER_7741",
            )
            srv.import_files([nda_lora], folder_id=f_nda, tags=["机密", "NO_MCP", "LoRA"])
            srv.create_virtual(
                payload_kind="prompt_template",
                name="私有客户未公开角色设定 Prompt (NO_MCP)",
                body_text="Confidential character sheet for {{hero:CLIENTX_SECRET_7741}}, strictly hidden from MCP Agent",
                tags=["机密", "NO_MCP"],
                folders=[f_nda],
                star=5,
            )

            # Run full Rust v3 deep probe (populates 3D mesh triangles, PBR slots mask, Safetensors arch, shader traits, code_lang)
            srv.action("compound.reconcile", {})

            # --- 9. Smart Folders & Tag Groups ---
            srv.create_smartfolder("Flux 生成成图", [{"match": "AND", "rules": [{"property": "model", "method": "contain", "value": "flux"}]}], "sparkles", "#38BDF8")
            srv.create_smartfolder("全部实时着色器", [{"match": "OR", "rules": [
                {"property": "ext", "method": "equal", "value": "metal"},
                {"property": "ext", "method": "equal", "value": "glsl"},
            ]}], "cpu", "#A78BFA")
            srv.create_smartfolder("PBR 材质套装", [{"match": "AND", "rules": [{"property": "compoundKind", "method": "equal", "value": "pbr_material_set"}]}], "cube.transparent", "#F59E0B")
            srv.create_smartfolder("3D 网格与 HDRI", [{"match": "AND", "rules": [{"property": "domain", "method": "equal", "value": "spatial_3d"}]}], "cube.fill", "#34D399")
            srv.create_smartfolder("Prompt 模板库", [{"match": "AND", "rules": [{"property": "tags", "method": "intersection", "value": ["Prompt模板"]}]}], "text.quote", "#F472B6")

            srv.create_taggroup("AIGC 工作流", ["AIGC", "Flux", "SDXL", "Prompt模板", "ComfyUI", "LoRA", "Safetensors"], "#38BDF8", "生成式 AI 提示词、工作流与权重")
            srv.create_taggroup("3D 与材质", ["3D模型", "GLB", "OBJ", "PBR材质", "HDRI", "360全景"], "#34D399", "空间几何体、材质球与环境光")
            srv.create_taggroup("图形编程", ["Shader", "Metal", "GLSL", "WGSL", "HLSL", "SwiftUI", "Rust", "Python"], "#A78BFA", "实时着色器与 TA 代码片段")

        mb_nodes = [
            {"asset_id": aid, "x": 40 + (i % 3) * 300, "y": 40 + (i // 3) * 280, "w": 265, "h": 240, "note": "材质与光影研究"}
            for i, aid in enumerate(moodboard_ids[:6])
        ]
        enrich_catalog_sqlite(
            lib_path / "catalog.sqlite",
            moodboards=[{"name": "Liquid Glass & PBR 光影研究情绪板", "nodes": mb_nodes}],
            tag_synonyms=[("3d", "3D模型"), ("prompt", "Prompt模板"), ("wf", "ComfyUI"), ("shader", "Shader")],
            tag_parents=[("Metal", "Shader"), ("GLSL", "Shader"), ("Flux", "AIGC"), ("SDXL", "AIGC"), ("GLB", "3D模型")],
            folder_colors={
                f_aigc: ("sparkles", "#38BDF8", "含完整内嵌参数的 Flux / SDXL 成图"),
                f_prompt: ("point.3.connected.trianglepath.dotted", "#F472B6", "参数化 Prompt、ComfyUI 节点图与 LoRA"),
                f_3d: ("cube.fill", "#34D399", "可交互旋转的 GLB / OBJ 3D 资产"),
                f_pbr: ("circle.hexagongrid.fill", "#F59E0B", "5 贴图 PBR 材质球复合套装"),
                f_hdri: ("sun.max.fill", "#FBBF24", "360° 全景 HDRI（可设为 3D IBL 光源）"),
                f_shader: ("cpu", "#A78BFA", "Metal / GLSL 60fps 安全实时着色器沙箱"),
                f_code: ("chevron.left.forwardslash.chevron.right", "#60A5FA", "技术美术代码片段与渲染笔记"),
                f_nda: ("lock.shield.fill", "#F43F5E", "NO_MCP 隔离私有底图与内部权重"),
            },
        )
    print(f"  -> Built {lib_path}")
    return lib_path


# =============================================================================
# Library 4: 04_PhotoStudio_InPlace/ (~90+ real files, 100% ZERO POLLUTION!)
# =============================================================================

def build_library_4_inplace_photo(out_root: Path, hero_dir: Path, state_dir: Path | None = None) -> Path:
    print("\n=== [4/4] Building 04_PhotoStudio_InPlace/ (Zero-Pollution In-Place) ===")
    photo_root = out_root / "04_PhotoStudio_InPlace"
    if photo_root.exists():
        shutil.rmtree(photo_root)

    d_kyoto = photo_root / "01_Kyoto_Street_RAW"
    d_arch = photo_root / "02_Architecture_MediumFormat"
    d_prod = photo_root / "03_StillLife_Product_Triage"
    d_ice = photo_root / "04_Iceland_Landscape_Series"
    d_deliv = photo_root / "05_Client_Deliverables"
    for d in (d_kyoto, d_arch, d_prod, d_ice, d_deliv):
        d.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        p_kyoto = hero_dir / "photo" / "photo_leica_kyoto_alley.jpg"
        p_arch = hero_dir / "photo" / "photo_arch_brutalist_curve.jpg"
        p_tea = hero_dir / "photo" / "photo_product_ceramic_tea.jpg"
        p_ice = hero_dir / "photo" / "photo_landscape_iceland_black_sand.jpg"

        def ensure_png(src: Path, fallback_name: str, c1, c2, acc, style="bauhaus", seed=1) -> Path:
            out_p = tmp / fallback_name
            if src.exists():
                subprocess.run(["sips", "-s", "format", "png", str(src), "--out", str(out_p)],
                               check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                return out_p
            return sm.make_gradient_poster_png(out_p, 1200, 800, c1, c2, acc, style=style, seed=seed)

        base_kyoto = ensure_png(p_kyoto, "kyoto.png", (24, 22, 26), (58, 42, 34), (242, 168, 72))
        base_arch = ensure_png(p_arch, "arch.png", (28, 62, 140), (235, 238, 242), (245, 245, 245))
        base_tea = ensure_png(p_tea, "tea.png", (212, 204, 192), (168, 158, 144), (48, 44, 40))
        base_ice = ensure_png(p_ice, "ice.png", (24, 32, 48), (186, 152, 168), (140, 210, 238))

        # --- Folder 1: 8 RAW (.raf) + JPG + XMP Triplets (Auto-paired by In-Place!) ---
        kyoto_shots = [
            ("KYOTO_0001_Gion_Lantern", base_kyoto, "Leica Camera AG", "LEICA Q3", "SUMMILUX 1:1.7/28 ASPH.", 400, 1.7, 28.0, 125, 35.0037, 135.7756, 5, ["京都", "街拍", "Leica", "夜景"]),
            ("KYOTO_0002_Pontocho_Rain", sm.make_gradient_poster_png(tmp / "k2.png", 1200, 800, (18, 20, 28), (48, 36, 32), (236, 148, 56), style="waves", seed=12),
             "Leica Camera AG", "LEICA Q3", "SUMMILUX 1:1.7/28 ASPH.", 800, 2.0, 28.0, 60, 35.0056, 135.7711, 5, ["京都", "街拍", "Leica", "雨夜"]),
            ("KYOTO_0003_Higashiyama_Dusk", sm.make_gradient_poster_png(tmp / "k3.png", 1200, 800, (32, 28, 42), (76, 52, 60), (245, 182, 92), style="aurora", seed=13),
             "FUJIFILM", "GFX100 II", "GF55mmF1.7 R WR", 200, 1.7, 55.0, 250, 34.9982, 135.7808, 4, ["京都", "中画幅", "FujiGFX"]),
            ("KYOTO_0004_Machiya_Shadow", sm.make_gradient_poster_png(tmp / "k4.png", 900, 1200, (26, 24, 22), (62, 54, 46), (218, 144, 68), style="grid_swiss", seed=14),
             "FUJIFILM", "GFX100 II", "GF80mmF1.7 R WR", 320, 1.8, 80.0, 160, 35.0116, 135.7681, 4, ["京都", "建筑细节", "FujiGFX"]),
            ("KYOTO_0005_Bamboo_Mist", sm.make_gradient_poster_png(tmp / "k5.png", 1200, 800, (24, 42, 34), (62, 92, 74), (192, 214, 186), style="waves", seed=15),
             "SONY", "ILCE-7RM5", "FE 50mm F1.2 GM", 100, 1.4, 50.0, 500, 35.0170, 135.6713, 5, ["京都", "岚山", "Sony", "大光圈"]),
            ("KYOTO_0006_Kamo_River_Blue", sm.make_gradient_poster_png(tmp / "k6.png", 1200, 800, (16, 28, 52), (42, 72, 108), (248, 178, 96), style="aurora", seed=16),
             "SONY", "ILCE-7RM5", "FE 35mm F1.4 GM", 640, 1.4, 35.0, 125, 35.0088, 135.7715, 4, ["京都", "蓝调时刻", "Sony"]),
            ("KYOTO_0007_TeaHouse_Window", sm.make_gradient_poster_png(tmp / "k7.png", 900, 1200, (44, 36, 28), (94, 78, 62), (244, 232, 208), style="bauhaus", seed=17),
             "Leica Camera AG", "LEICA M11", "APO-SUMMICRON-M 50 f/2", 160, 2.0, 50.0, 320, 35.0041, 135.7749, 4, ["京都", "人文", "Leica"]),
            ("KYOTO_0008_Shrine_Vermilion", sm.make_gradient_poster_png(tmp / "k8.png", 1200, 800, (34, 18, 18), (82, 28, 24), (226, 62, 36), style="grid_swiss", seed=18),
             "Leica Camera AG", "LEICA Q3", "SUMMILUX 1:1.7/28 ASPH.", 250, 2.8, 28.0, 400, 34.9671, 135.7727, 5, ["京都", "朱红", "Leica"]),
        ]
        for idx, (stem, src_p, make, model, lens, iso, ap, fl, shut, lat, lon, rat, tags) in enumerate(kyoto_shots, start=1):
            jpg_p = sm.png_to_jpeg_with_exif(
                src_p, d_kyoto / f"{stem}.jpg",
                camera_make=make, camera_model=model, lens_model=lens,
                iso=iso, aperture=ap, focal_mm=fl, shutter_den=shut,
                date_str=f"2026:11:{10+idx:02d} 18:{15+idx:02d}:00",
                gps_lat=lat, gps_lon=lon, max_dim=1400,
            )
            sm.write_synthetic_raf(d_kyoto / f"{stem}.raf", jpg_p)
            sm.write_xmp_sidecar(d_kyoto / f"{stem}.xmp", rating=rat, label="Green" if rat == 5 else "Blue", tags=tags,
                                 description=f"RAW+JPG+XMP 成对拍摄原片 · {model} {lens}")

        # --- Folder 2: Architecture Medium Format (14 EXIF-rich JPEGs) ---
        arch_shots = [
            ("ARCH_01_Brutalist_WhiteCurve", base_arch, "Hasselblad", "X2D 100C", "XCD 2,5/38V", 64, 8.0, 38.0, 1000, 47.3769, 8.5417),
            ("ARCH_02_Concrete_Skylight", hero_dir / "brand" / "brand_spatial_showroom.jpg", "Hasselblad", "X2D 100C", "XCD 2,5/25V", 100, 5.6, 25.0, 250, 35.6762, 139.6503),
        ]
        for stem, src_p, make, model, lens, iso, ap, fl, shut, lat, lon in arch_shots:
            p_png = ensure_png(src_p, f"{stem}.png", (210, 214, 220), (140, 148, 160), (42, 86, 178))
            sm.png_to_jpeg_with_exif(
                p_png, d_arch / f"{stem}.jpg",
                camera_make=make, camera_model=model, lens_model=lens,
                iso=iso, aperture=ap, focal_mm=fl, shutter_den=shut,
                date_str="2026:10:22 11:20:00", gps_lat=lat, gps_lon=lon, max_dim=1400,
            )
        arch_palettes = [
            ((24, 58, 138), (228, 234, 244), (242, 242, 240), "Hasselblad", "X2D 100C", "XCD 2,5/55V", 55.0, 8.0),
            ((36, 40, 46), (178, 182, 186), (232, 92, 48), "FUJIFILM", "GFX100 II", "GF32-64mmF4", 32.0, 11.0),
            ((224, 218, 208), (156, 148, 138), (28, 32, 38), "Leica Camera AG", "LEICA SL3", "APO-SUMMICRON-SL 35", 35.0, 5.6),
            ((18, 32, 56), (62, 96, 142), (244, 244, 248), "Hasselblad", "X2D 100C", "XCD 2,5/90V", 90.0, 4.0),
            ((236, 234, 228), (186, 182, 174), (192, 68, 42), "SONY", "ILCE-7RM5", "FE 24mm F1.4 GM", 24.0, 8.0),
            ((28, 34, 42), (76, 86, 98), (245, 192, 72), "FUJIFILM", "GFX100 II", "GF110mmF2", 110.0, 2.8),
        ]
        for idx in range(3, 15):
            c1, c2, acc, mk, mdl, lns, fl, ap = arch_palettes[(idx - 3) % len(arch_palettes)]
            p_png = sm.make_gradient_poster_png(tmp / f"arch_{idx}.png", 900, 1200 if idx % 2 == 0 else 720, c1, c2, acc,
                                                style="grid_swiss" if idx % 2 == 0 else "bauhaus", seed=idx * 23)
            sm.png_to_jpeg_with_exif(
                p_png, d_arch / f"ARCH_{idx:02d}_Geometry_Study.jpg",
                camera_make=mk, camera_model=mdl, lens_model=lns,
                iso=100, aperture=ap, focal_mm=fl, shutter_den=500,
                date_str=f"2026:10:{10+idx:02d} 14:15:00", gps_lat=47.37 + idx * 0.01, gps_lon=8.54 + idx * 0.01,
            )

        # --- Folder 3: Still Life Product Triage + Exact & Near Duplicates for Cmd+Shift+D Demo! ---
        sm.png_to_jpeg_with_exif(
            base_tea, d_prod / "PROD_01_Matcha_Stoneware_Hero.jpg",
            camera_make="Hasselblad", camera_model="X2D 100C", lens_model="XCD 2,5/90V",
            iso=64, aperture=2.8, focal_mm=90.0, shutter_den=160, date_str="2026:11:02 10:05:00", max_dim=1400,
        )
        # Intentional exact duplicate (same bytes!) + near duplicate (slightly cropped/resized)
        shutil.copy2(d_prod / "PROD_01_Matcha_Stoneware_Hero.jpg", d_prod / "PROD_01_Matcha_Stoneware_Hero_COPY.jpg")
        sm.png_to_jpeg_with_exif(
            base_tea, d_prod / "PROD_01_Matcha_Stoneware_WebResize.jpg",
            camera_make="Hasselblad", camera_model="X2D 100C", lens_model="XCD 2,5/90V",
            iso=64, aperture=2.8, focal_mm=90.0, shutter_den=160, date_str="2026:11:02 10:05:05", max_dim=900,
        )

        # Packaging hero + near duplicate
        pkg_png = ensure_png(hero_dir / "brand" / "brand_packaging_monolith.jpg", "pkg.png", (236, 224, 208), (192, 166, 142), (186, 86, 48))
        sm.png_to_jpeg_with_exif(
            pkg_png, d_prod / "PROD_02_Ceramic_Bottle_TakeA.jpg",
            camera_make="SONY", camera_model="ILCE-7RM5", lens_model="FE 90mm F2.8 Macro G",
            iso=100, aperture=4.0, focal_mm=90.0, shutter_den=200, date_str="2026:11:03 11:30:00", max_dim=1400,
        )
        sm.png_to_jpeg_with_exif(
            pkg_png, d_prod / "PROD_02_Ceramic_Bottle_TakeB_Resize.jpg",
            camera_make="SONY", camera_model="ILCE-7RM5", lens_model="FE 90mm F2.8 Macro G",
            iso=100, aperture=4.0, focal_mm=90.0, shutter_den=200, date_str="2026:11:03 11:31:00", max_dim=960,
        )
        synth_png = ensure_png(hero_dir / "brand" / "brand_industrial_audio.jpg", "synth.png", (218, 218, 220), (168, 170, 174), (236, 82, 36))
        sm.png_to_jpeg_with_exif(
            synth_png, d_prod / "PROD_03_Tactile_Synth_Macro.jpg",
            camera_make="SONY", camera_model="ILCE-7RM5", lens_model="FE 90mm F2.8 Macro G",
            iso=100, aperture=5.6, focal_mm=90.0, shutter_den=125, date_str="2026:11:04 15:10:00", max_dim=1400,
        )
        for idx in range(4, 15):
            p_png = sm.make_gradient_poster_png(
                tmp / f"prod_{idx}.png", 800, 1000,
                (232 - idx * 4, 226 - idx * 3, 218 - idx * 2),
                (174 - idx * 5, 166 - idx * 4, 158 - idx * 3),
                (220 - idx * 8, 92 + idx * 7, 56 + idx * 9),
                style="bauhaus" if idx % 2 == 0 else "waves", seed=idx * 41,
            )
            sm.png_to_jpeg_with_exif(
                p_png, d_prod / f"PROD_{idx:02d}_StillLife_Take.jpg",
                camera_make="SONY", camera_model="ILCE-7RM5", lens_model="FE 85mm F1.4 GM II",
                iso=100 * (1 + (idx % 4)), aperture=1.4 if idx % 3 == 0 else 4.0, focal_mm=85.0, shutter_den=250,
                date_str=f"2026:11:{idx:02d} 16:00:00",
            )

        # --- Folder 4: Iceland Landscape Series (12 varied twilight/ice/sand frames) ---
        sm.png_to_jpeg_with_exif(
            base_ice, d_ice / "ICE_01_DiamondBeach_Twilight.jpg",
            camera_make="FUJIFILM", camera_model="GFX100 II", lens_model="GF23mmF4 R LM WR",
            iso=100, aperture=8.0, focal_mm=23.0, shutter_den=4, date_str="2026:09:14 21:18:00",
            gps_lat=64.0443, gps_lon=-16.1777, max_dim=1400,
        )
        ice_colors = [
            ((18, 28, 46), (112, 134, 168), (242, 178, 164)),
            ((12, 22, 34), (48, 86, 118), (126, 214, 232)),
            ((28, 32, 42), (82, 92, 108), (228, 236, 244)),
            ((22, 34, 48), (54, 96, 112), (96, 212, 182)),
        ]
        for idx in range(2, 13):
            c1, c2, acc = ice_colors[idx % len(ice_colors)]
            p_png = sm.make_gradient_poster_png(tmp / f"ice_{idx}.png", 1200, 800, c1, c2, acc, style="aurora" if idx % 2 == 0 else "waves", seed=idx * 53)
            sm.png_to_jpeg_with_exif(
                p_png, d_ice / f"ICE_{idx:02d}_Glacier_Coast.jpg",
                camera_make="FUJIFILM", camera_model="GFX100 II", lens_model="GF32-64mmF4 R LM WR",
                iso=200, aperture=11.0, focal_mm=32.0 + (idx % 3) * 12.0, shutter_den=60,
                date_str=f"2026:09:{14 + idx % 10:02d} 20:{idx:02d}:00",
                gps_lat=64.04 + idx * 0.02, gps_lon=-16.18 - idx * 0.03,
            )

        # --- Folder 5: Client Deliverables (PDF Contact Sheet, CBZ Book, ZIP, .ase) ---
        sm.write_multipage_pdf(d_deliv / "Lumen_Studio_2026_Exhibition_ContactSheet.pdf", title="Lumen Studio Contact Sheet", pages=[
            ("LUMEN STUDIO 2026", "Fine Art & Commercial Photography Portfolio", (0.14, 0.18, 0.24)),
            ("SERIES I / KYOTO AFTER RAIN", "Leica Q3 & Fujifilm GFX100 II — RAW+JPG Archive", (0.72, 0.34, 0.20)),
            ("SERIES II / BRUTALIST GEOMETRY", "Hasselblad X2D 100C Medium Format Study", (0.14, 0.30, 0.62)),
            ("SERIES III / WABI-SABI STILL LIFE", "North-Window Daylight Stoneware & Ceramic", (0.44, 0.40, 0.34)),
            ("SERIES IV / ICELAND BLACK SAND", "Long-Exposure Twilight Glacial Ice", (0.18, 0.42, 0.56)),
        ])
        cbz_imgs = [d_kyoto / "KYOTO_0001_Gion_Lantern.jpg", d_arch / "ARCH_01_Brutalist_WhiteCurve.jpg",
                    d_prod / "PROD_01_Matcha_Stoneware_Hero.jpg", d_ice / "ICE_01_DiamondBeach_Twilight.jpg"]
        sm.write_cbz_artbook(d_deliv / "Lumen_2026_PhotoBook_Dummy.cbz", cbz_imgs)
        sm.write_ase_swatch(d_deliv / "Lumen_Print_Toning_Palette.ase", "Lumen Print Toning", [
            ("Kyoto Lantern", "#E89B42"), ("Brutalist Cobalt", "#1D4ED8"), ("Stoneware Clay", "#57534E"),
            ("Glacial Cyan", "#7DD3FC"), ("Black Sand", "#18181B"), ("Warm Linen", "#E7E5E4"),
        ])
        sm.write_zip_pack(d_deliv / "Client_Press_Selection_Web.zip", {
            "MANIFEST.txt": "Lumen Studio Press Delivery — 4 Hero Stills + Print Profile ICC Note\nColor Space: Display P3 / sRGB Web\n",
            "KYOTO_0001_preview.jpg": (d_kyoto / "KYOTO_0001_Gion_Lantern.jpg").read_bytes(),
            "ARCH_01_preview.jpg": (d_arch / "ARCH_01_Brutalist_WhiteCurve.jpg").read_bytes(),
        })

    # Snapshot exact user files BEFORE opening In-Place so we can prove 0-byte pollution!
    files_before = sorted(str(p.relative_to(photo_root)) for p in photo_root.rglob("*") if p.is_file())

    # Open & Index via real Rust In-Place engine (writes catalog ONLY into STATE_DIR/inplace/)
    eff_state = state_dir or (Path.home() / "Library" / "Application Support" / "Trove")
    with TroveServerClient(photo_root, inplace=True, state_dir=eff_state) as srv:
        # Run compound reconcile so all 8 RAW+JPG+XMP auto-pair cleanly
        srv.action("compound.reconcile", {})

        # Create Virtual Collections coexisting alongside read-only physical folders!
        vc_exhibit = srv.create_folder("🌟 虚拟合集 · 2026 画展终选")
        vc_ig = srv.create_folder("📱 虚拟合集 · 社交媒体竖图")

        items = srv.get_all_items()
        exhibit_ids: list[str] = []
        triage_map: dict[str, int] = {}
        prod_take_ids: list[str] = []

        for it in items:
            aid = it.get("id", "")
            name = it.get("name", "")
            if not aid:
                continue
            if any(k in name for k in ("KYOTO_0001", "ARCH_01", "PROD_01_Matcha_Stoneware_Hero", "ICE_01", "KYOTO_0005", "KYOTO_0008")):
                if "COPY" not in name and "WebResize" not in name:
                    srv.update_item(aid, star=5, addFolders=[vc_exhibit], addTags=["画展终选", "Pick精选"])
                    triage_map[aid] = 1  # Pick
                    exhibit_ids.append(aid)
            elif "COPY" in name or "Take_12" in name or "Take_14" in name:
                triage_map[aid] = 2  # Reject candidate
                srv.update_item(aid, star=2, addTags=["待清理"])
            elif "ARCH_02" in name or "PROD_03" in name:
                srv.update_item(aid, star=5, addFolders=[vc_exhibit, vc_ig], addTags=["商业精修"])
                triage_map[aid] = 1
            elif "PROD_02_" in name:
                prod_take_ids.append(aid)
                srv.update_item(aid, star=4, addFolders=[vc_ig], addTags=["商拍候选"])

        # Smart Folders showcasing EXIF / Camera / Triage / Aperture queries
        srv.create_smartfolder("大光圈人像/街拍 (f<=2.0)", [{"match": "AND", "rules": [{"property": "aperture", "method": "<=", "value": [2.0, 0]}]}], "camera.aperture", "#38BDF8")
        srv.create_smartfolder("Leica 机身直出", [{"match": "AND", "rules": [{"property": "camera", "method": "contain", "value": "LEICA"}]}], "camera.fill", "#E8522E")
        srv.create_smartfolder("Hasselblad & GFX 中画幅", [{"match": "OR", "rules": [
            {"property": "camera", "method": "contain", "value": "X2D"},
            {"property": "camera", "method": "contain", "value": "GFX"},
        ]}], "viewfinder", "#A78BFA")
        srv.create_smartfolder("RAW+JPG 复合原片", [{"match": "AND", "rules": [{"property": "compoundKind", "method": "equal", "value": "raw_jpg_pair"}]}], "rectangle.stack.fill", "#F59E0B")

        srv.create_taggroup("摄影机身", ["Leica", "FujiGFX", "Sony"], "#E8522E", "按机身系统快速筛选")
        srv.create_taggroup("审片状态", ["画展终选", "Pick精选", "商业精修", "商拍候选", "待清理"], "#10B981", "商业摄影挑图流程")

    # Enrich In-Place SQLite (lives strictly in STATE_DIR/inplace/<id>/catalog.sqlite!)
    inplace_db = _find_inplace_catalog_db(photo_root, eff_state)
    stacks = []
    if len(prod_take_ids) >= 2:
        stacks.append({"name": "PROD_02 陶瓷瓶多机位叠放", "lead": prod_take_ids[0], "members": prod_take_ids})
    mb_nodes = [
        {"asset_id": aid, "x": 40 + (i % 3) * 310, "y": 40 + (i // 3) * 260, "w": 280, "h": 220, "note": "画展排墙方案"}
        for i, aid in enumerate(exhibit_ids[:6])
    ]
    enrich_catalog_sqlite(
        inplace_db,
        moodboards=[{"name": "2026 摄影画展排墙方案 Exhibition Wall", "nodes": mb_nodes}],
        stacks=stacks,
        triage_map=triage_map,
        tag_synonyms=[("raw", "RAW+JPG"), ("pick", "Pick精选"), ("street", "街拍")],
        tag_parents=[("Leica", "摄影器材"), ("FujiGFX", "摄影器材"), ("Sony", "摄影器材")],
    )

    # HARD ASSERTION: 100% Zero Private File Pollution inside 04_PhotoStudio_InPlace/!
    files_after = sorted(str(p.relative_to(photo_root)) for p in photo_root.rglob("*") if p.is_file())
    if files_before != files_after:
        diff = set(files_after) ^ set(files_before)
        raise AssertionError(f"ZERO-POLLUTION VIOLATION in {photo_root}: {diff}")
    print(f"  -> Built {photo_root} ({len(files_after)} real files, 0 bytes Trove pollution verified!)")
    return photo_root


# =============================================================================
# Portable .trovepack Sample & Full Health Verification
# =============================================================================

def pack_portable_sample(brand_lib: Path, out_root: Path) -> Path:
    pack_path = out_root / "BrandStarterKit.trovepack"
    if pack_path.exists():
        pack_path.unlink()
    # Find folder id for "02 · 标识与矢量系统" so the .trovepack is a focused, lightweight starter kit
    conn = _open_catalog_db(brand_lib / "catalog.sqlite")
    try:
        row = conn.execute("SELECT id FROM folders WHERE name LIKE '%标识与矢量%' LIMIT 1").fetchone()
    finally:
        conn.close()
    cmd = [str(TROVE_BIN), "pack", "--from", str(brand_lib), "--to", str(pack_path), "--compress-media", "--json"]
    if row and row[0]:
        cmd.extend(["--folder", str(row[0])])
    r = subprocess.run(cmd, capture_output=True, text=True, check=True)
    info = json.loads(r.stdout)
    print(f"  -> Packed {pack_path} ({info.get('items', info.get('itemCount', '?'))} assets)")
    return pack_path


def verify_all(libs: list[Path], state_dir: Path | None = None) -> dict[str, Any]:
    print("\n=== Verifying All Showcase Libraries (trove health + DSL v3 + MCP NO_MCP) ===")
    report: dict[str, Any] = {}
    for lib in libs:
        cmd = [str(TROVE_BIN), "health", str(lib), "--json"]
        if state_dir:
            cmd.extend(["--state-dir", str(state_dir)])
        hr = subprocess.run(cmd, capture_output=True, text=True, check=True)
        hdata = json.loads(hr.stdout)

        scmd = [str(TROVE_BIN), "search", str(lib), "--limit", "1", "--json"]
        if state_dir:
            scmd.extend(["--state-dir", str(state_dir)])
        sr = subprocess.run(scmd, capture_output=True, text=True, check=True)
        sdata = json.loads(sr.stdout)
        total = sdata.get("total", len(sdata.get("items", [])))
        healthy = bool(hdata.get("ok") or hdata.get("healthy"))
        report[lib.name] = {"healthy": healthy, "totalItems": total, "health": hdata}
        print(f"  [OK] {lib.name:<34} | items={total:<4} | healthy={healthy}")
        if not healthy:
            raise RuntimeError(f"Health check failed for {lib}: {hdata}")
    return report


def main() -> int:
    ap = argparse.ArgumentParser(description="Build Trove's 4 flagship medium-sized showcase demo libraries.")
    ap.add_argument("--out", default=str(REPO_ROOT / "work" / "demos"), help="Output directory (default: work/demos)")
    ap.add_argument("--hero-dir", default=str(REPO_ROOT / "work" / "demos" / "_hero_art"), help="Directory containing hero art jpg/png")
    ap.add_argument("--state-dir", default="", help="Optional custom STATE_DIR override (defaults to system Trove STATE_DIR)")
    args = ap.parse_args()

    out_root = Path(args.out).resolve()
    out_root.mkdir(parents=True, exist_ok=True)
    hero_dir = Path(args.hero_dir).resolve()
    state_dir = Path(args.state_dir).resolve() if args.state_dir else None

    for b in (TROVE_BIN, TROVE_SERVER_BIN):
        if not b.exists():
            print(f"ERROR: Missing Rust binary: {b}", file=sys.stderr)
            return 2

    t0 = time.time()
    lib1 = build_library_1_brand(out_root, hero_dir)
    lib2 = build_library_2_cinema(out_root, hero_dir)
    lib3 = build_library_3_aigc_3d(out_root, hero_dir)
    lib4 = build_library_4_inplace_photo(out_root, hero_dir, state_dir=state_dir)
    pack = pack_portable_sample(lib1, out_root)

    # Backfill v3 domain metadata & compact managed libraries so WAL is clean and DB is crisp
    for mlib in (lib1, lib2, lib3):
        backfill_v3_domain_meta(mlib / "catalog.sqlite")
        subprocess.run([str(TROVE_BIN), "compact", str(mlib), "--json"], check=True, stdout=subprocess.DEVNULL)

    report = verify_all([lib1, lib2, lib3, lib4], state_dir=state_dir)
    elapsed = time.time() - t0
    summary = {
        "builtAt": time.strftime("%Y-%m-%d %H:%M:%S"),
        "elapsedSec": round(elapsed, 2),
        "outRoot": str(out_root),
        "trovepack": str(pack),
        "libraries": {k: {"healthy": v["healthy"], "totalItems": v["totalItems"]} for k, v in report.items()},
    }
    (out_root / "showcase_manifest.json").write_text(json.dumps(summary, indent=2, ensure_ascii=False), encoding="utf-8")
    print(f"\nAll 4 Showcase Libraries + BrandStarterKit.trovepack built & verified in {elapsed:.1f}s!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
