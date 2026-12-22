"""Phase 5 Task #12 — Intelligent Video Keyframe Extraction & Deduplication.

Uses ffmpeg scene-change detection when available, deduplicates near-identical frames via
64-bit difference hash (dHash) Hamming distance, and enforces a strict `max_frames` cap so
long videos stay within bounded VLM token/latency budgets.
"""

from __future__ import annotations

import re
import shutil
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Any, List, Sequence

ASSET_ID_RE = re.compile(r"\A[A-Za-z0-9_-]{1,128}\Z")


def validate_asset_id(asset_id: Any) -> str:
    """Validate `asset_id` against `^[A-Za-z0-9_-]{1,128}$` to prevent path traversal."""
    if not isinstance(asset_id, str) or not ASSET_ID_RE.fullmatch(asset_id):
        raise ValueError("Invalid asset_id: must match ^[A-Za-z0-9_-]{1,128}$")
    return asset_id


def resolve_keyframe_dir(data_dir: Path, asset_id: str) -> Path:
    """Validate `asset_id` and confine its keyframe output directory inside `data_dir / 'keyframes'`."""
    valid_id = validate_asset_id(asset_id)
    keyframes_root = (Path(data_dir) / "keyframes").resolve()
    kf_dir = (keyframes_root / valid_id).resolve()
    if not kf_dir.is_relative_to(keyframes_root) or kf_dir == keyframes_root:
        raise ValueError("Keyframe directory escapes allowed keyframes root")
    return kf_dir


def resolve_allowed_media_path(
    raw_uri: Any,
    allowed_media_roots: Sequence[Path],
) -> Path:
    """Resolve a local media path and verify it lies inside an explicitly configured media root."""
    if not isinstance(raw_uri, str):
        raise ValueError("Media URI must be a string")
    cleaned = raw_uri.strip()
    if not cleaned or "\x00" in cleaned:
        raise ValueError("Media URI is empty or contains invalid characters")
    lower = cleaned.lower()
    if "://" in cleaned or lower.startswith("file:"):
        raise PermissionError(
            "Remote or scheme-prefixed media URIs are not permitted for local file access"
        )
    if not allowed_media_roots:
        raise PermissionError(
            "Local media file access is disabled; configure TROVE_ALLOWED_MEDIA_ROOTS or provide keyframe_base64"
        )
    resolved_roots = [Path(root).resolve() for root in allowed_media_roots]
    candidate = Path(cleaned).resolve()
    if not any(candidate.is_relative_to(root) for root in resolved_roots):
        raise PermissionError("Media path is outside configured allowed_media_roots")
    return candidate


@dataclass(frozen=True)
class KeyframeCandidate:
    timestamp_sec: float
    frame_path: str
    dhash64: int


def hamming_distance_64(a: int, b: int) -> int:
    return bin(a ^ b).count("1")


def compute_bytes_dhash64(raw_bytes: bytes) -> int:
    """Fast deterministic 64-bit gradient fingerprint over raw pixel/file bytes when PIL is absent."""
    if len(raw_bytes) < 65:
        padded = raw_bytes + bytes(65 - len(raw_bytes))
    else:
        step = max(1, len(raw_bytes) // 65)
        padded = bytes(raw_bytes[i * step] for i in range(65))
    bits = 0
    for i in range(64):
        if padded[i] < padded[i + 1]:
            bits |= 1 << i
    return bits


def deduplicate_and_cap_keyframes(
    candidates: Sequence[KeyframeCandidate],
    max_frames: int = 8,
    min_hamming_distance: int = 6,
) -> List[KeyframeCandidate]:
    """Remove near-duplicate frames and evenly subsample down to `max_frames`."""
    if max_frames <= 0 or not candidates:
        return []

    ordered = sorted(candidates, key=lambda c: c.timestamp_sec)
    unique: List[KeyframeCandidate] = []
    for cand in ordered:
        if any(hamming_distance_64(cand.dhash64, prev.dhash64) < min_hamming_distance for prev in unique):
            continue
        unique.append(cand)

    if len(unique) <= max_frames:
        return unique

    # Uniform stratified selection preserving first & last representative scenes.
    if max_frames == 1:
        return [unique[len(unique) // 2]]

    selected: List[KeyframeCandidate] = []
    span = len(unique) - 1
    for i in range(max_frames):
        idx = round(i * span / (max_frames - 1))
        selected.append(unique[idx])
    return selected


def extract_video_keyframes(
    video_path: Path,
    out_dir: Path,
    max_frames: int = 8,
    scene_threshold: float = 0.30,
    allowed_media_roots: Sequence[Path] = (),
) -> List[KeyframeCandidate]:
    """Extract scene-change keyframes via ffmpeg, deduplicate, and cap to `max_frames`."""
    resolved_video = resolve_allowed_media_path(str(video_path), allowed_media_roots)
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg or not resolved_video.is_file():
        return []

    out_dir.mkdir(parents=True, exist_ok=True)
    pattern = str(out_dir / "kf_%04d.jpg")
    cmd = [
        ffmpeg,
        "-nostdin",
        "-hide_banner",
        "-loglevel",
        "error",
        "-protocol_whitelist",
        "file",
        "-i",
        str(resolved_video),
        "-vf",
        f"select='gt(scene,{scene_threshold})',scale='min(768,iw)':-2",
        "-vsync",
        "vfr",
        "-frames:v",
        str(max_frames * 3),
        "-q:v",
        "3",
        pattern,
    ]
    subprocess.run(cmd, check=False, timeout=120)

    files = sorted(out_dir.glob("kf_*.jpg"))
    # Fallback to uniform 1-fps sampling if scene-change yielded nothing (static/slow video)
    if not files:
        fallback_cmd = [
            ffmpeg,
            "-nostdin",
            "-hide_banner",
            "-loglevel",
            "error",
            "-protocol_whitelist",
            "file",
            "-i",
            str(resolved_video),
            "-vf",
            "fps=0.25,scale='min(768,iw)':-2",
            "-frames:v",
            str(max_frames * 2),
            "-q:v",
            "3",
            pattern,
        ]
        subprocess.run(fallback_cmd, check=False, timeout=120)
        files = sorted(out_dir.glob("kf_*.jpg"))

    candidates: List[KeyframeCandidate] = []
    for idx, fp in enumerate(files):
        raw = fp.read_bytes()
        candidates.append(
            KeyframeCandidate(
                timestamp_sec=float(idx),
                frame_path=str(fp),
                dhash64=compute_bytes_dhash64(raw),
            )
        )
    return deduplicate_and_cap_keyframes(candidates, max_frames=max_frames)
