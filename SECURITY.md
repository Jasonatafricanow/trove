# Security Policy / 安全策略

## Supported Versions / 支持版本

| Version | Supported |
| --- | --- |
| `0.9.x` | :white_check_mark: |
| `< 0.9.0` | :x: |

## Reporting a Vulnerability / 报告安全漏洞

If you discover a security vulnerability in Trove (such as path traversal, zip-slip / symlink escape, Privacy Vault isolation bypass, loopback HTTP/MCP authorization bypass, or unsafe disk deletion), please **do not open a public GitHub issue**.

Instead, please report it privately using **GitHub Security Advisories**:

- https://github.com/RAINAZE/trove/security/advisories/new

Please include:
1. Affected component (`TroveMac`, `trove-rs`, `trove-mcp`, `trove-server`, or `extension`).
2. Steps to reproduce or a minimal proof of concept.
3. Expected vs. actual impact.

We aim to acknowledge reports within 72 hours and coordinate a fix before public disclosure.

## Trove Security Architecture Highlights / 安全边界说明

- **Loopback-Only Local Services**: Embedded capture HTTP (`127.0.0.1:8770..=8779`), `trove-server`, and `trove-mcp --http` bind exclusively to `127.0.0.1` by default, enforce strict `Host` allowlists and `Origin`/`Sec-Fetch-Site` checks, emit zero CORS headers, and support constant-time `X-Trove-Token` / read-only `--review-token` authentication.
- **Privacy Vault & `NO_MCP` Isolation**: Locked private folders fail closed across Quick Jump (`Cmd+K`), `trove://` deep links, similarity/duplicate search, browser extension capture endpoints, and MCP tools.
- **Data Integrity & Path Confinement**: All library writes enforce canonicalized (`realpath` + NFC/NFD) boundary checks, fail-closed `.trovepack`/`.eaglepack` archive validation, and fail-closed `FileManager.default.trashItem` for In-Place deletion (never falling back to `unlink`).
