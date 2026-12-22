"""Configuration for the standalone Trove LAN GPU Inference Worker."""

from __future__ import annotations

import ipaddress
import os
from dataclasses import dataclass
from pathlib import Path
from typing import Optional

WEAK_PLACEHOLDER_TOKENS: frozenset[str] = frozenset(
    {
        "change-me-lan-token",
        "change-me-in-colab-secrets",
        "changeme",
        "placeholder",
    }
)

DEFAULT_MAX_REQUEST_BYTES: int = 32 * 1024 * 1024


def is_loopback_host(host: str) -> bool:
    """Return True only when `host` explicitly refers to a loopback address."""
    h = host.strip().lower()
    if not h:
        return False
    if h == "localhost":
        return True
    if h.startswith("[") and h.endswith("]"):
        h = h[1:-1]
    try:
        return ipaddress.ip_address(h).is_loopback
    except ValueError:
        return False


def _parse_media_roots(raw: str) -> tuple[Path, ...]:
    if not raw.strip():
        return ()
    return tuple(Path(part.strip()) for part in raw.split(os.pathsep) if part.strip())


@dataclass
class WorkerConfig:
    host: str = "127.0.0.1"
    port: int = 8790
    auth_token: str = ""
    allow_insecure_local_dev: bool = False
    data_dir: Path = Path("./worker_data")
    allowed_media_roots: tuple[Path, ...] = ()
    max_request_bytes: int = DEFAULT_MAX_REQUEST_BYTES

    # Local GPU inference endpoints (OpenAI-compatible Ollama / vLLM / LM Studio / TEI)
    local_vlm_url: str = "http://127.0.0.1:11434/v1"
    local_vlm_model: str = "qwen2.5vl:7b"
    local_embed_url: str = "http://127.0.0.1:11434/v1"
    local_embed_model: str = "bge-m3"
    local_rerank_url: str = ""
    local_rerank_model: str = "bge-reranker-v2-m3"

    # Optional Cloud API fallback (OpenAI / Gemini / DashScope compatible)
    cloud_api_url: str = ""
    cloud_api_key: str = ""
    cloud_vlm_model: str = "gpt-4o-mini"

    # Pipeline controls
    max_video_keyframes: int = 8
    taxonomy_confidence_threshold: float = 0.80
    max_retries: int = 2
    request_timeout_sec: float = 60.0

    # Colab 24h-recycle safe persistence (optional Google Drive FUSE backup target)
    drive_backup_dir: Optional[Path] = None
    backup_interval_sec: int = 180

    def validate_security(self) -> None:
        """Fail closed unless a strong non-placeholder auth token is configured."""
        if self.max_request_bytes <= 0:
            raise ValueError("max_request_bytes must be a positive integer")

        token = self.auth_token.strip()
        if self.allow_insecure_local_dev and not is_loopback_host(self.host):
            raise ValueError(
                f"Refusing to start with allow_insecure_local_dev=True on non-loopback host {self.host!r}"
            )
        if token.lower() in WEAK_PLACEHOLDER_TOKENS:
            raise ValueError(
                "Refusing to start worker with weak placeholder TROVE_WORKER_TOKEN"
            )
        if not token:
            if self.allow_insecure_local_dev and is_loopback_host(self.host):
                return
            raise ValueError(
                "Refusing to start worker with empty TROVE_WORKER_TOKEN; configure a strong random secret"
            )

    @classmethod
    def from_env(cls) -> "WorkerConfig":
        raw_backup = os.environ.get("TROVE_DRIVE_BACKUP_DIR", "").strip()
        raw_roots = os.environ.get("TROVE_ALLOWED_MEDIA_ROOTS", "")
        return cls(
            host=os.environ.get("TROVE_WORKER_HOST", "127.0.0.1"),
            port=int(os.environ.get("TROVE_WORKER_PORT", "8790")),
            auth_token=os.environ.get("TROVE_WORKER_TOKEN", ""),
            data_dir=Path(os.environ.get("TROVE_WORKER_DATA_DIR", "./worker_data")),
            allowed_media_roots=_parse_media_roots(raw_roots),
            max_request_bytes=int(
                os.environ.get("TROVE_MAX_REQUEST_BYTES", str(DEFAULT_MAX_REQUEST_BYTES))
            ),
            local_vlm_url=os.environ.get("TROVE_LOCAL_VLM_URL", "http://127.0.0.1:11434/v1"),
            local_vlm_model=os.environ.get("TROVE_LOCAL_VLM_MODEL", "qwen3-vl:8b"),
            local_embed_url=os.environ.get("TROVE_LOCAL_EMBED_URL", "http://127.0.0.1:11434/v1"),
            local_embed_model=os.environ.get("TROVE_LOCAL_EMBED_MODEL", "qwen3-vl-embedding:2b"),
            local_rerank_url=os.environ.get("TROVE_LOCAL_RERANK_URL", ""),
            local_rerank_model=os.environ.get("TROVE_LOCAL_RERANK_MODEL", "bge-reranker-v2-m3"),
            cloud_api_url=os.environ.get("TROVE_CLOUD_API_URL", ""),
            cloud_api_key=os.environ.get("TROVE_CLOUD_API_KEY", ""),
            cloud_vlm_model=os.environ.get("TROVE_CLOUD_VLM_MODEL", "gpt-4o-mini"),
            max_video_keyframes=int(os.environ.get("TROVE_MAX_VIDEO_KEYFRAMES", "8")),
            taxonomy_confidence_threshold=float(
                os.environ.get("TROVE_TAXONOMY_THRESHOLD", "0.80")
            ),
            drive_backup_dir=Path(raw_backup) if raw_backup else None,
            backup_interval_sec=int(os.environ.get("TROVE_BACKUP_INTERVAL_SEC", "180")),
        )
