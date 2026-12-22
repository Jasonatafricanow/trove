"""Phase 3 Tasks #8 & #9 — Local VLM / Multilingual Embedding / Rerank Backends & Cloud Fallback."""

from __future__ import annotations

import base64
import binascii
import json
import math
import re
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

from .config import WorkerConfig
from .taxonomy import cosine_similarity


class BackendError(RuntimeError):
    pass


def _http_post_json(
    url: str,
    payload: Dict[str, Any],
    api_key: str = "",
    timeout: float = 60.0,
) -> Dict[str, Any]:
    data = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    headers = {"Content-Type": "application/json"}
    if api_key:
        headers["Authorization"] = f"Bearer {api_key}"
    req = urllib.request.Request(url, data=data, headers=headers, method="POST")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            return json.loads(raw)
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError) as exc:
        raise BackendError(f"HTTP POST {url} failed: {exc}") from exc


def _extract_json_block(text: str) -> Dict[str, Any]:
    s = text.strip()
    if s.startswith("```"):
        lines = [ln for ln in s.splitlines() if not ln.strip().startswith("```")]
        s = "\n".join(lines).strip()
    start = s.find("{")
    end = s.rfind("}")
    if start != -1 and end != -1 and end > start:
        s = s[start : end + 1]
    parsed = json.loads(s)
    if not isinstance(parsed, dict):
        raise BackendError("VLM response JSON is not an object")
    return parsed


_DATA_IMAGE_URI_RE = re.compile(
    r"\Adata:image/(?:jpeg|jpg|png|webp|gif);base64,([A-Za-z0-9+/=\r\n]+)\Z",
    re.IGNORECASE,
)
_RAW_BASE64_RE = re.compile(r"\A[A-Za-z0-9+/=\r\n]+\Z")
_URL_SCHEME_RE = re.compile(r"\A[A-Za-z][A-Za-z0-9+.-]*://")
_KEYFRAME_EXT_TO_MIME: Dict[str, str] = {
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".png": "image/png",
    ".webp": "image/webp",
    ".gif": "image/gif",
}


def validate_and_normalize_keyframe(
    raw: Any,
    allowed_keyframes_dir: Optional[Path] = None,
) -> str:
    """Validate a keyframe entry and convert it into a safe `data:image/...;base64,...` URI.

    Blocks SSRF via `http://` / `https://` / other URL schemes and restricts any local
    file reference strictly to existing image files inside `allowed_keyframes_dir`.
    """
    if not isinstance(raw, str):
        raise ValueError("Keyframe entry must be a string")
    s = raw.strip()
    if not s:
        raise ValueError("Keyframe entry must not be empty")

    lower = s.lower()
    if lower.startswith(("http://", "https://", "file:")) or _URL_SCHEME_RE.match(s):
        raise ValueError("Remote or file URLs are not permitted in keyframes")

    if lower.startswith("data:"):
        m = _DATA_IMAGE_URI_RE.fullmatch(s)
        if not m:
            raise ValueError(
                "Only data:image/(jpeg|jpg|png|webp|gif);base64,... URIs are permitted"
            )
        b64_payload = re.sub(r"\s+", "", m.group(1))
        if not b64_payload:
            raise ValueError("Empty base64 payload in data URI")
        try:
            base64.b64decode(b64_payload, validate=True)
        except (binascii.Error, ValueError) as exc:
            raise ValueError("Invalid base64 payload in data URI") from exc
        prefix = s.split(",", 1)[0]
        return f"{prefix},{b64_payload}"

    # Reject any existing host file outside `allowed_keyframes_dir`; allow validated local keyframes inside it.
    if "\x00" not in s:
        try:
            cand = Path(s).resolve()
            if cand.exists():
                if allowed_keyframes_dir is not None:
                    kf_root = Path(allowed_keyframes_dir).resolve()
                    if cand.is_relative_to(kf_root) and cand != kf_root and cand.is_file():
                        mime = _KEYFRAME_EXT_TO_MIME.get(cand.suffix.lower())
                        if not mime:
                            raise ValueError(
                                f"Unsupported local keyframe image format: {cand.suffix}"
                            )
                        encoded = base64.b64encode(cand.read_bytes()).decode("ascii")
                        return f"data:{mime};base64,{encoded}"
                raise ValueError(
                    "Local keyframe file must reside inside allowed keyframes directory"
                )
        except OSError:
            # Long base64 strings may exceed OS path length limits; fall through to base64 validation.
            pass

    if not _RAW_BASE64_RE.fullmatch(s):
        raise ValueError(
            "Invalid keyframe: expected base64 image, data:image/...;base64,... URI, or validated local keyframe path"
        )
    compact = re.sub(r"\s+", "", s)
    if not compact:
        raise ValueError("Keyframe base64 payload must not be empty")
    try:
        base64.b64decode(compact, validate=True)
    except (binascii.Error, ValueError) as exc:
        raise ValueError("Invalid base64 keyframe payload") from exc
    return f"data:image/jpeg;base64,{compact}"


def build_vision_user_content(
    text: str,
    images_base64: Sequence[str] = (),
    allowed_keyframes_dir: Optional[Path] = None,
) -> Any:
    """Build OpenAI Vision multimodal content payload from text + validated base64/local keyframes."""
    if not images_base64:
        return text
    parts: List[Dict[str, Any]] = [{"type": "text", "text": text}]
    for raw in images_base64:
        if isinstance(raw, str) and not raw.strip():
            continue
        url = validate_and_normalize_keyframe(raw, allowed_keyframes_dir=allowed_keyframes_dir)
        parts.append({"type": "image_url", "image_url": {"url": url}})
    return parts


class InferenceBackend:
    """OpenAI-compatible local GPU inference backend with optional Cloud API fallback."""

    def __init__(self, config: WorkerConfig) -> None:
        self.config = config

    def _call_chat_json(
        self,
        base_url: str,
        model: str,
        api_key: str,
        system_prompt: str,
        user_content: Any,
        json_schema: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        url = f"{base_url.rstrip('/')}/chat/completions"
        body: Dict[str, Any] = {
            "model": model,
            "temperature": 0.0,
            "response_format": {"type": "json_object"},
            "messages": [
                {"role": "system", "content": system_prompt},
                {"role": "user", "content": user_content},
            ],
        }
        if json_schema:
            # vLLM native guided_json constraint eliminates open-vocab drift and malformed JSON.
            body["guided_json"] = json_schema
        resp = _http_post_json(url, body, api_key=api_key, timeout=self.config.request_timeout_sec)
        choices = resp.get("choices") or []
        if not choices:
            raise BackendError("chat/completions returned empty choices")
        content = choices[0].get("message", {}).get("content", "")
        return _extract_json_block(content)

    def infer_vlm_json(
        self,
        system_prompt: str,
        user_content: Any,
        allow_cloud_fallback: bool = True,
        json_schema: Optional[Dict[str, Any]] = None,
    ) -> Tuple[Dict[str, Any], str]:
        """Run VLM structured JSON inference on local GPU first, falling back to Cloud API."""
        last_err: Optional[Exception] = None
        if self.config.local_vlm_url:
            try:
                out = self._call_chat_json(
                    self.config.local_vlm_url,
                    self.config.local_vlm_model,
                    "",
                    system_prompt,
                    user_content,
                    json_schema=json_schema,
                )
                return out, "local_vlm"
            except Exception as exc:
                last_err = exc

        if allow_cloud_fallback and self.config.cloud_api_url:
            out = self._call_chat_json(
                self.config.cloud_api_url,
                self.config.cloud_vlm_model,
                self.config.cloud_api_key,
                system_prompt,
                user_content,
                json_schema=None,
            )
            return out, "cloud_fallback"

        raise BackendError(f"No VLM backend available (last error: {last_err})")

    def embed_texts(
        self,
        texts: Sequence[str],
        allow_cloud_fallback: bool = True,
    ) -> Tuple[List[List[float]], str]:
        if not texts:
            return [], "noop"
        last_err: Optional[Exception] = None
        if self.config.local_embed_url:
            try:
                url = f"{self.config.local_embed_url.rstrip('/')}/embeddings"
                resp = _http_post_json(
                    url,
                    {"model": self.config.local_embed_model, "input": list(texts)},
                    timeout=self.config.request_timeout_sec,
                )
                vecs = [item["embedding"] for item in resp.get("data", [])]
                if len(vecs) == len(texts):
                    return vecs, "local_embed"
            except Exception as exc:
                last_err = exc

        if allow_cloud_fallback and self.config.cloud_api_url:
            url = f"{self.config.cloud_api_url.rstrip('/')}/embeddings"
            resp = _http_post_json(
                url,
                {"model": self.config.local_embed_model, "input": list(texts)},
                api_key=self.config.cloud_api_key,
                timeout=self.config.request_timeout_sec,
            )
            vecs = [item["embedding"] for item in resp.get("data", [])]
            if len(vecs) == len(texts):
                return vecs, "cloud_fallback"

        raise BackendError(f"Embedding backend failed: {last_err}")

    def rerank(
        self,
        query: str,
        documents: Sequence[str],
    ) -> Optional[List[float]]:
        """Call external multilingual cross-encoder reranker (BGE-Reranker-v2-M3 / Cohere / Jina)."""
        if not self.config.local_rerank_url or not documents:
            return None
        try:
            url = f"{self.config.local_rerank_url.rstrip('/')}/rerank"
            resp = _http_post_json(
                url,
                {
                    "model": self.config.local_rerank_model,
                    "query": query,
                    "documents": list(documents),
                },
                timeout=self.config.request_timeout_sec,
            )
            results = resp.get("results") or []
            scores = [0.0] * len(documents)
            for item in results:
                idx = int(item.get("index", -1))
                if 0 <= idx < len(scores):
                    scores[idx] = float(item.get("relevance_score", 0.0))
            return scores
        except Exception:
            return None


def two_stage_semantic_rank(
    query: str,
    query_vec: Sequence[float],
    candidates: Sequence[Dict[str, Any]],
    recall_top_k: int = 50,
    rerank_top_n: int = 10,
    reranker_scores: Optional[Sequence[float]] = None,
) -> List[Dict[str, Any]]:
    """Stage 1: dense cosine recall -> Stage 2: cross-encoder rerank (or lexical boost fallback)."""
    scored: List[Tuple[float, Dict[str, Any]]] = []
    for cand in candidates:
        vec = cand.get("embedding") or []
        sim = cosine_similarity(query_vec, vec)
        scored.append((sim, cand))
    scored.sort(key=lambda pair: pair[0], reverse=True)
    recalled = scored[: max(1, recall_top_k)]

    hits: List[Dict[str, Any]] = []
    q_terms = [t for t in query.lower().split() if t]
    for idx, (recall_score, cand) in enumerate(recalled):
        if reranker_scores is not None and idx < len(reranker_scores):
            rerank_score = float(reranker_scores[idx])
        else:
            # Lightweight CJK/token overlap bonus when dedicated cross-encoder is offline
            caption = str(cand.get("text", "")).lower()
            if query.strip() and query.strip().lower() in caption:
                lexical = 1.0
            elif q_terms:
                lexical = sum(1 for t in q_terms if t in caption) / len(q_terms)
            else:
                lexical = 0.0
            rerank_score = 0.70 * recall_score + 0.30 * lexical
        final_score = 0.35 * recall_score + 0.65 * rerank_score
        hits.append(
            {
                "assetId": cand["assetId"],
                "recallScore": round(float(recall_score), 4),
                "rerankScore": round(float(rerank_score), 4),
                "finalScore": round(float(final_score), 4),
            }
        )
    hits.sort(key=lambda h: h["finalScore"], reverse=True)
    return hits[: max(1, rerank_top_n)]
