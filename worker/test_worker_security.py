"""Security regression tests for P0-06 GPU Worker hardening."""

from __future__ import annotations

import base64
import hmac
import json
import os
import socket
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Dict, List, Sequence, Tuple
from unittest import mock

import pytest

from worker.backends import (
    InferenceBackend,
    build_vision_user_content,
    validate_and_normalize_keyframe,
)
from worker.config import WEAK_PLACEHOLDER_TOKENS, WorkerConfig
from worker.server import WorkerRuntime, make_http_server
from worker.video_keyframes import (
    extract_video_keyframes,
    resolve_allowed_media_path,
    resolve_keyframe_dir,
    validate_asset_id,
)

REPO_ROOT = Path(__file__).resolve().parent.parent
STRONG_TOKEN = "trove-sec-test-strong-random-token-9f8e7d6c5b4a"


class RecordingStubBackend(InferenceBackend):
    """Stub backend that records every VLM call so tests can assert blocked inputs never reach vLLM."""

    def __init__(self, config: WorkerConfig) -> None:
        super().__init__(config)
        self.vlm_user_contents: List[Any] = []

    def infer_vlm_json(
        self,
        system_prompt: str,
        user_content: Any,
        allow_cloud_fallback: bool = True,
        json_schema: Dict[str, Any] | None = None,
    ) -> Tuple[Dict[str, Any], str]:
        self.vlm_user_contents.append(user_content)
        return {"category": "Colar/18K", "confidence": 0.95}, "local_vlm"

    def embed_texts(
        self,
        texts: Sequence[str],
        allow_cloud_fallback: bool = True,
    ) -> Tuple[List[List[float]], str]:
        return [[1.0, 0.0] for _ in texts], "local_embed"


def _start_test_server(
    tmp_path: Path,
    *,
    auth_token: str = STRONG_TOKEN,
    allowed_media_roots: Tuple[Path, ...] = (),
    max_request_bytes: int = 32 * 1024 * 1024,
    allow_insecure_local_dev: bool = False,
) -> Tuple[Any, WorkerRuntime, RecordingStubBackend, int, threading.Thread]:
    cfg = WorkerConfig(
        host="127.0.0.1",
        port=0,
        auth_token=auth_token,
        allow_insecure_local_dev=allow_insecure_local_dev,
        data_dir=tmp_path / "worker_data",
        allowed_media_roots=allowed_media_roots,
        max_request_bytes=max_request_bytes,
    )
    backend = RecordingStubBackend(cfg)
    runtime = WorkerRuntime(cfg, backend=backend)
    srv = make_http_server(runtime)
    port = srv.server_address[1]
    thread = threading.Thread(target=srv.serve_forever, daemon=True)
    thread.start()
    return srv, runtime, backend, port, thread


def _stop_test_server(srv: Any, runtime: WorkerRuntime) -> None:
    srv.shutdown()
    srv.server_close()
    runtime.shutdown()


def _http_json(
    port: int,
    method: str,
    path: str,
    body: Dict[str, Any] | None = None,
    auth_header: str | None = f"Bearer {STRONG_TOKEN}",
) -> Tuple[int, Dict[str, Any]]:
    url = f"http://127.0.0.1:{port}{path}"
    headers: Dict[str, str] = {}
    if auth_header is not None:
        headers["Authorization"] = auth_header
    data = None
    if body is not None:
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as err:
        return err.code, json.loads(err.read().decode("utf-8"))


def _poll_job(port: int, job_id: str) -> Dict[str, Any]:
    for _ in range(60):
        status, payload = _http_json(port, "GET", f"/v1/jobs/{job_id}")
        assert status == 200
        if payload["status"] in ("completed", "partial_failed", "failed"):
            return payload
        time.sleep(0.05)
    raise AssertionError(f"Job {job_id} did not finish in time")


def _raw_http_post(port: int, path: str, raw_headers: List[str], body: bytes = b"") -> Tuple[int, bytes]:
    lines = [f"POST {path} HTTP/1.1", f"Host: 127.0.0.1:{port}"]
    lines.extend(raw_headers)
    request_bytes = ("\r\n".join(lines) + "\r\n\r\n").encode("ascii") + body
    with socket.create_connection(("127.0.0.1", port), timeout=5) as sock:
        sock.sendall(request_bytes)
        chunks: List[bytes] = []
        while True:
            chunk = sock.recv(4096)
            if not chunk:
                break
            chunks.append(chunk)
    raw_resp = b"".join(chunks)
    header_blob, _, resp_body = raw_resp.partition(b"\r\n\r\n")
    status_line = header_blob.split(b"\r\n", 1)[0].decode("ascii")
    status_code = int(status_line.split(" ")[1])
    return status_code, resp_body


# ---------------------------------------------------------------------------
# 1. Default loopback bind & fail-closed startup token checks
# ---------------------------------------------------------------------------


def test_default_host_is_loopback_and_media_roots_empty(monkeypatch: pytest.MonkeyPatch) -> None:
    cfg = WorkerConfig()
    assert cfg.host == "127.0.0.1"
    assert cfg.allowed_media_roots == ()
    assert cfg.allow_insecure_local_dev is False

    monkeypatch.delenv("TROVE_WORKER_HOST", raising=False)
    monkeypatch.delenv("TROVE_ALLOWED_MEDIA_ROOTS", raising=False)
    env_cfg = WorkerConfig.from_env()
    assert env_cfg.host == "127.0.0.1"
    assert env_cfg.allowed_media_roots == ()


@pytest.mark.parametrize(
    "bad_token",
    [
        "",
        "   ",
        "change-me-lan-token",
        "change-me-in-colab-secrets",
        "changeme",
        "placeholder",
        "CHANGE-ME-LAN-TOKEN",
        "  PlaceHolder  ",
    ],
)
def test_startup_fails_closed_for_empty_or_placeholder_token(tmp_path: Path, bad_token: str) -> None:
    cfg = WorkerConfig(host="127.0.0.1", port=0, auth_token=bad_token, data_dir=tmp_path)
    with pytest.raises(ValueError):
        cfg.validate_security()
    with pytest.raises(ValueError):
        WorkerRuntime(cfg, backend=RecordingStubBackend(cfg))


@pytest.mark.parametrize("non_loopback", ["0.0.0.0", "::", "192.168.1.50", "", "worker.lan"])
def test_allow_insecure_local_dev_rejected_on_non_loopback(tmp_path: Path, non_loopback: str) -> None:
    cfg = WorkerConfig(
        host=non_loopback,
        port=0,
        auth_token="",
        allow_insecure_local_dev=True,
        data_dir=tmp_path,
    )
    with pytest.raises(ValueError):
        cfg.validate_security()
    with pytest.raises(ValueError):
        WorkerRuntime(cfg, backend=RecordingStubBackend(cfg))


def test_allow_insecure_local_dev_still_rejects_weak_placeholder_even_on_loopback() -> None:
    for placeholder in WEAK_PLACEHOLDER_TOKENS:
        cfg = WorkerConfig(
            host="127.0.0.1",
            auth_token=placeholder,
            allow_insecure_local_dev=True,
        )
        with pytest.raises(ValueError):
            cfg.validate_security()


def test_allow_insecure_local_dev_permitted_only_on_loopback_with_empty_token(tmp_path: Path) -> None:
    for host in ("127.0.0.1", "localhost", "::1"):
        cfg = WorkerConfig(
            host=host,
            port=0,
            auth_token="",
            allow_insecure_local_dev=True,
            data_dir=tmp_path / host.replace(":", "_"),
        )
        cfg.validate_security()


def test_from_env_parses_allowed_media_roots(monkeypatch: pytest.MonkeyPatch, tmp_path: Path) -> None:
    r1 = tmp_path / "media_a"
    r2 = tmp_path / "media_b"
    monkeypatch.setenv("TROVE_ALLOWED_MEDIA_ROOTS", f"{r1}{os.pathsep}{r2}")
    cfg = WorkerConfig.from_env()
    assert cfg.allowed_media_roots == (r1, r2)


# ---------------------------------------------------------------------------
# 2. Constant-time Bearer token verification
# ---------------------------------------------------------------------------


def test_bearer_auth_uses_hmac_compare_digest_and_rejects_invalid_headers(tmp_path: Path) -> None:
    srv, runtime, _, port, _ = _start_test_server(tmp_path)
    try:
        with mock.patch("worker.server.hmac.compare_digest", wraps=hmac.compare_digest) as spy:
            st, _ = _http_json(port, "GET", "/v1/health", auth_header=None)
            assert st == 401

            st, _ = _http_json(port, "GET", "/v1/health", auth_header=f"Basic {STRONG_TOKEN}")
            assert st == 401

            st, _ = _http_json(port, "GET", "/v1/health", auth_header="Bearer wrong-token")
            assert st == 401
            assert spy.call_count >= 1

            st, health = _http_json(port, "GET", "/v1/health", auth_header=f"Bearer {STRONG_TOKEN}")
            assert st == 200
            assert health["ok"] is True
            assert spy.call_count >= 2

        # Defense in depth: mutating auth_token to empty without allow_insecure_local_dev still fails closed
        runtime.config.auth_token = ""
        st, _ = _http_json(port, "GET", "/v1/health", auth_header=None)
        assert st == 401
    finally:
        _stop_test_server(srv, runtime)


# ---------------------------------------------------------------------------
# 3. asset_id strict validation & keyframe directory confinement
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "bad_id",
    [
        "",
        ".",
        "..",
        "../escape",
        "../../etc/passwd",
        "foo/bar",
        r"foo\bar",
        "/etc/passwd",
        r"C:\Windows\System32",
        "asset id with spaces",
        "asset_newline\n",
        "asset\x00null",
        "a" * 129,
        12345,
        None,
    ],
)
def test_asset_id_rejects_traversal_and_invalid_chars(tmp_path: Path, bad_id: Any) -> None:
    with pytest.raises(ValueError):
        validate_asset_id(bad_id)
    with pytest.raises(ValueError):
        resolve_keyframe_dir(tmp_path, bad_id)  # type: ignore[arg-type]


def test_asset_id_allows_valid_ids_confined_to_keyframes_root(tmp_path: Path) -> None:
    kf_root = (tmp_path / "keyframes").resolve()
    valid = resolve_keyframe_dir(tmp_path, "Asset_01-XYZ")
    assert valid.is_relative_to(kf_root)
    assert valid == kf_root / "Asset_01-XYZ"


def test_http_job_rejects_path_traversal_and_abs_asset_id(tmp_path: Path) -> None:
    media_root = tmp_path / "allowed_media"
    media_root.mkdir()
    sample_vid = media_root / "clip.mp4"
    sample_vid.write_bytes(b"not-a-real-mp4")

    srv, runtime, _, port, _ = _start_test_server(tmp_path, allowed_media_roots=(media_root,))
    try:
        with mock.patch("worker.server.extract_video_keyframes") as mock_extract:
            st, job = _http_json(
                port,
                "POST",
                "/v1/jobs",
                {
                    "jobType": "video_keyframe_tag",
                    "libraryId": "lib1",
                    "items": [
                        {
                            "assetId": "../../escaped_dir",
                            "sourceRef": {"kind": "local_path", "uri": str(sample_vid)},
                        },
                        {
                            "assetId": "/abs/escape",
                            "sourceRef": {"kind": "local_path", "uri": str(sample_vid)},
                        },
                    ],
                },
            )
            assert st == 202
            final = _poll_job(port, job["jobId"])
            assert final["status"] == "failed"
            assert all(not r["ok"] for r in final["results"])
            assert all("asset_id" in (r["error"] or "") for r in final["results"])
            mock_extract.assert_not_called()
            assert not (tmp_path / "escaped_dir").exists()
    finally:
        _stop_test_server(srv, runtime)


# ---------------------------------------------------------------------------
# 4. sourceRef.uri local file read confinement
# ---------------------------------------------------------------------------


def test_media_path_confinement_fail_closed_and_root_enforcement(tmp_path: Path) -> None:
    allowed = tmp_path / "media_root"
    sibling = tmp_path / "media_root_evil"
    outside = tmp_path / "secret.mp4"
    allowed.mkdir()
    sibling.mkdir()
    inside_file = allowed / "nested" / "clip.mp4"
    inside_file.parent.mkdir()
    inside_file.write_bytes(b"video")
    sibling_file = sibling / "leak.mp4"
    sibling_file.write_bytes(b"secret")
    outside.write_bytes(b"secret")

    # Empty allowed_media_roots fails closed even for valid existing file
    with pytest.raises(PermissionError):
        resolve_allowed_media_path(str(inside_file), ())
    with pytest.raises(PermissionError):
        extract_video_keyframes(inside_file, tmp_path / "kf_out", allowed_media_roots=())

    # Allowed file inside configured root succeeds
    resolved = resolve_allowed_media_path(str(inside_file), (allowed,))
    assert resolved == inside_file.resolve()

    # Outside, traversal, sibling prefix confusion, and URL schemes all fail closed
    for bad_uri in (
        str(outside),
        str(allowed / ".." / "secret.mp4"),
        str(sibling_file),
        "http://169.254.169.254/latest/meta-data/",
        "https://evil.example/video.mp4",
        "file:///etc/passwd",
        "concat:/etc/passwd",
    ):
        with pytest.raises(PermissionError):
            resolve_allowed_media_path(bad_uri, (allowed,))

    # Symlink escape check (best effort on Windows where symlink creation may require privilege)
    link_path = allowed / "escape_link.mp4"
    try:
        link_path.symlink_to(outside)
    except OSError:
        link_path = None
    if link_path is not None:
        with pytest.raises(PermissionError):
            resolve_allowed_media_path(str(link_path), (allowed,))


def test_http_video_keyframe_tag_rejects_local_uri_when_roots_empty_but_accepts_base64(tmp_path: Path) -> None:
    secret_file = tmp_path / "private_video.mp4"
    secret_file.write_bytes(b"secret")
    srv, runtime, backend, port, _ = _start_test_server(tmp_path, allowed_media_roots=())
    try:
        st, job = _http_json(
            port,
            "POST",
            "/v1/jobs",
            {
                "jobType": "video_keyframe_tag",
                "libraryId": "lib1",
                "items": [
                    {
                        "assetId": "VID_LOCAL_BLOCKED",
                        "sourceRef": {"kind": "local_path", "uri": str(secret_file)},
                    },
                    {
                        "assetId": "VID_B64_OK",
                        "sourceRef": {
                            "kind": "keyframe_base64",
                            "uri": "clip.mp4",
                            "keyframes": [base64.b64encode(b"\xff\xd8\xff\xe0test").decode("ascii")],
                        },
                    },
                ],
            },
        )
        assert st == 202
        final = _poll_job(port, job["jobId"])
        assert final["status"] == "partial_failed"
        by_id = {r["assetId"]: r for r in final["results"]}
        assert by_id["VID_LOCAL_BLOCKED"]["ok"] is False
        assert "TROVE_ALLOWED_MEDIA_ROOTS" in (by_id["VID_LOCAL_BLOCKED"]["error"] or "")
        assert by_id["VID_B64_OK"]["ok"] is True
        assert len(backend.vlm_user_contents) == 1
    finally:
        _stop_test_server(srv, runtime)


# ---------------------------------------------------------------------------
# 5. SSRF rejection in worker/backends.py
# ---------------------------------------------------------------------------


@pytest.mark.parametrize(
    "bad_kf",
    [
        "http://169.254.169.254/latest/meta-data/",
        "https://internal.service.local/admin",
        "HTTP://127.0.0.1:8000/v1/models",
        "HTTPS://evil.example/image.jpg",
        "file:///etc/passwd",
        "ftp://internal/secret.jpg",
        "gopher://127.0.0.1:6379/_INFO",
        "data:text/html;base64,PHNjcmlwdD4=",
        "data:image/svg+xml;base64,PHN2Zz4=",
        "data:image/jpeg,http://169.254.169.254/",
        "../outside.jpg",
    ],
)
def test_build_vision_user_content_blocks_ssrf_and_unsafe_uris(tmp_path: Path, bad_kf: str) -> None:
    kf_root = tmp_path / "keyframes"
    kf_root.mkdir()
    with pytest.raises(ValueError):
        build_vision_user_content("Analyze", images_base64=[bad_kf], allowed_keyframes_dir=kf_root)


def test_build_vision_user_content_allows_data_uri_raw_b64_and_confined_local_keyframe(
    tmp_path: Path,
) -> None:
    kf_root = tmp_path / "keyframes"
    asset_dir = kf_root / "asset_01"
    asset_dir.mkdir(parents=True)
    local_kf = asset_dir / "kf_0001.jpg"
    local_kf.write_bytes(b"\xff\xd8\xff\xe0jpegbytes")

    outside_img = tmp_path / "outside.jpg"
    outside_img.write_bytes(b"\xff\xd8\xff\xe0secret")

    # Outside local file must be rejected
    with pytest.raises(ValueError):
        validate_and_normalize_keyframe(str(outside_img), allowed_keyframes_dir=kf_root)

    # Valid data URI, raw base64 (including JPEG '/9j/' prefix), and confined local file all pass
    jpeg_b64 = base64.b64encode(b"\xff\xd8\xff\xe0hello").decode("ascii")
    assert jpeg_b64.startswith("/9j/")
    data_uri = f"data:image/png;base64,{base64.b64encode(b'pngdata').decode('ascii')}"

    parts = build_vision_user_content(
        "Classify",
        images_base64=[data_uri, jpeg_b64, str(local_kf)],
        allowed_keyframes_dir=kf_root,
    )
    assert isinstance(parts, list)
    assert len(parts) == 4
    assert parts[1]["image_url"]["url"] == data_uri
    assert parts[2]["image_url"]["url"] == f"data:image/jpeg;base64,{jpeg_b64}"
    expected_local = base64.b64encode(b"\xff\xd8\xff\xe0jpegbytes").decode("ascii")
    assert parts[3]["image_url"]["url"] == f"data:image/jpeg;base64,{expected_local}"


def test_http_job_blocks_ssrf_url_in_keyframes_before_vlm(tmp_path: Path) -> None:
    srv, runtime, backend, port, _ = _start_test_server(tmp_path)
    try:
        st, job = _http_json(
            port,
            "POST",
            "/v1/jobs",
            {
                "jobType": "taxonomy_classify",
                "libraryId": "lib1",
                "schema": {"schemaId": "s1", "taxonomy": ["Colar/18K"]},
                "items": [
                    {
                        "assetId": "SSRF_ITEM",
                        "sourceRef": {
                            "kind": "keyframe_base64",
                            "uri": "test.jpg",
                            "keyframes": ["http://169.254.169.254/latest/meta-data/"],
                        },
                    }
                ],
            },
        )
        assert st == 202
        final = _poll_job(port, job["jobId"])
        assert final["status"] == "failed"
        assert final["results"][0]["ok"] is False
        assert "not permitted" in (final["results"][0]["error"] or "")
        assert backend.vlm_user_contents == []
    finally:
        _stop_test_server(srv, runtime)


# ---------------------------------------------------------------------------
# 6. HTTP 413 Content-Length DoS protection
# ---------------------------------------------------------------------------


def test_http_rejects_oversized_negative_and_invalid_content_length_with_413(tmp_path: Path) -> None:
    srv, runtime, _, port, _ = _start_test_server(tmp_path, max_request_bytes=128)
    try:
        auth = f"Authorization: Bearer {STRONG_TOKEN}"

        # Oversized Content-Length -> immediate 413 without needing to upload gigabytes
        code, resp = _raw_http_post(
            port,
            "/v1/jobs",
            [auth, "Content-Type: application/json", "Content-Length: 999999999"],
        )
        assert code == 413
        assert "exceeds limit" in json.loads(resp.decode("utf-8"))["error"]

        # Negative Content-Length -> 413
        code, _ = _raw_http_post(
            port,
            "/v1/jobs",
            [auth, "Content-Type: application/json", "Content-Length: -10"],
        )
        assert code == 413

        # Non-numeric Content-Length -> 413
        code, _ = _raw_http_post(
            port,
            "/v1/jobs",
            [auth, "Content-Type: application/json", "Content-Length: abc"],
        )
        assert code == 413

        # Duplicate Content-Length -> 413
        code, _ = _raw_http_post(
            port,
            "/v1/jobs",
            [auth, "Content-Type: application/json", "Content-Length: 2", "Content-Length: 2"],
            b"{}",
        )
        assert code == 413

        # Transfer-Encoding: chunked -> 413
        code, _ = _raw_http_post(
            port,
            "/v1/jobs",
            [auth, "Content-Type: application/json", "Transfer-Encoding: chunked"],
            b"2\r\n{}\r\n0\r\n\r\n",
        )
        assert code == 413

        # Valid request within 128-byte cap succeeds
        st, created = _http_json(port, "POST", "/v1/jobs", {"jobType": "embed_batch", "items": []})
        assert st == 202
        assert "jobId" in created
    finally:
        _stop_test_server(srv, runtime)


# ---------------------------------------------------------------------------
# 7. Deployment manifests & Colab notebook hardening checks
# ---------------------------------------------------------------------------


def test_deployment_files_hardened() -> None:
    compose = (REPO_ROOT / "worker" / "docker-compose.yml").read_text(encoding="utf-8")
    assert "change-me-lan-token" not in compose
    assert "${TROVE_WORKER_TOKEN:?" in compose
    assert "127.0.0.1:" in compose

    dockerfile = (REPO_ROOT / "worker" / "Dockerfile").read_text(encoding="utf-8")
    assert "USER trove" in dockerfile

    nb_raw = (REPO_ROOT / "worker" / "colab_l4_worker.ipynb").read_text(encoding="utf-8")
    nb = json.loads(nb_raw)
    all_src = "\n".join("".join(c.get("source", [])) for c in nb["cells"])
    assert "releases/latest/download" not in all_src
    assert "sha256sum -c" in all_src
    assert '"--token"' not in all_src
    assert 'cf_env["TUNNEL_TOKEN"]' in all_src
    assert "WEAK_PLACEHOLDER_TOKENS" in all_src
    assert "raise RuntimeError" in all_src
