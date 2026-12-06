# Security Policy

## Supported Versions

| Version | Supported |
| --- | --- |
| `0.9.x` | Yes |
| `< 0.9.0` | No |

## Reporting a Vulnerability

If you find a security issue in Trove — including path traversal, archive zip-slip or symlink escape, Privacy Vault isolation bypass, loopback HTTP or MCP authorization bypass, or unsafe file deletion — do not open a public issue.

Report it privately through GitHub Security Advisories:

- https://github.com/RAINAZE/trove/security/advisories/new

Include the affected component — `TroveMac`, `trove-rs`, `trove-mcp`, `trove-server`, or `extension` — along with minimal reproduction steps and expected versus actual impact. Maintainers acknowledge reports within 72 hours and coordinate a fix before public disclosure.

## Security Boundaries

- **Loopback-only services.** Embedded capture HTTP (`127.0.0.1:8770..=8779`), `trove-server`, and `trove-mcp --http` bind to `127.0.0.1` by default. They enforce strict `Host` allowlists, check `Origin` and `Sec-Fetch-Site`, emit no CORS headers, and support constant-time `X-Trove-Token` and read-only `--review-token` authentication.
- **Privacy Vault and `NO_MCP` isolation.** Locked private folders and `NO_MCP` items fail closed across search, Quick Jump, `trove://` links, similarity and duplicate scans, browser capture endpoints, and MCP tools.
- **Path confinement and safe deletion.** Library writes validate canonicalized paths (`realpath` with NFC/NFD normalization), reject archive escapes fail-closed, and delete In-Place files only through `FileManager.default.trashItem` — never falling back to `unlink`.
