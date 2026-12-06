# Trove for Raycast

Official lightweight Raycast extension for **Trove** (macOS 15+ Apple Silicon native visual asset manager).

Built with `@raycast/api` and Node.js built-ins only (zero heavy third-party runtime dependencies). Connects directly to your bundled `trove` CLI, the local `127.0.0.1` Trove loopback endpoint, and `trove://` deep links.

## Commands

| Command | Description |
| --- | --- |
| **Search Assets** (`search-assets`) | Instant visual grid / list search via keyword, DSL v3 (`tag:`, `ext:`, `star>=4`, `vlm:`, `c2pa:`, `aesthetic>=`), or local Apple Neural Engine (ANE) semantic search. Shows local thumbnails with one-click Reveal in Trove (`trove://item/<id>`), Copy File, Reveal in Finder, Copy Path, and Copy Deep Link. |
| **Collect URL or Text** (`collect-url`) | Auto-reads clipboard on open: collects remote `http(s)://` media URLs, saves lightweight web bookmarks (with offline catalog fallback via `trove collect --bookmark`), or clips selected text / AI Prompts / code snippets via `trove://clip`. Supports choosing a target folder from live non-vault folders. |
| **Quick Capture & Actions** (`quick-capture`) | One-keystroke launcher for Trove screenshot capture (`selection` / `window` / `screen`), clipboard paste (`trove://capture?mode=clipboard`), quick clipboard URL collect, instant GUI keyword/semantic search (`trove://search`), library scopes, and Settings / MCP configuration. |

## Local Security & Private Vault Isolation

- **Loopback-only (`127.0.0.1`)**: Reads `~/Library/Application Support/Trove/ingest-runtime.json` (or `TROVE_STATE_DIR`), enforces a strict `127.0.0.1` / `localhost` / `::1` host allowlist, sends explicit `Host` + `X-Trove-Token` headers with zero remote telemetry, and validates all collected URLs to `http://` or `https://`.
- **Fail-closed Private Vault Isolation**:
  - When Trove GUI is running, folder lists (`GET /api/folders`) and ANE semantic search (`POST /api/ai/semantic-search`) exclude Private Vault folders and `NO_MCP` assets at the engine boundary.
  - When querying via `trove search --json` (online or offline), the extension additionally cross-checks visible folders from loopback, read-only SQLite `workflow_kv` (`vault_folders`) / `folders.mcp_visible` / `assets.ai_privacy` (for `.trovelib` and In-Place catalogs), and `STATE_DIR/vault-folders/*.json` (for Eagle `.library`), expanding all descendant folders and filtering fail-closed so Private Vault assets are never surfaced in Raycast.
- **Zero Shell Injection**: Every CLI invocation and deep-link launch uses `execFile` with explicit argument arrays (never shell string interpolation).

## Development & Installation

1. Install Trove (which bundles `trove` CLI at `/Applications/Trove.app/Contents/MacOS/trove`, or symlinked to `~/.local/bin/trove` / `/opt/homebrew/bin/trove`).
2. Import this folder in Raycast via **Import Extension**, or run locally:

```bash
cd integrations/raycast
npm install
npm run dev
```

## Extension Preferences

- **Trove CLI Path**: Optional manual override; auto-discovers `/Applications/Trove.app/Contents/MacOS/trove`, `/Applications/TroveNative.app/Contents/MacOS/trove`, `~/Applications/...`, `~/.local/bin/trove`, `/opt/homebrew/bin/trove`, `/usr/local/bin/trove`, and `PATH`.
- **Library Path**: Optional override for `--lib <PATH>`; defaults to Trove's active / recent library auto-discovery.
- **State Directory**: Optional override for `TROVE_STATE_DIR` (default `~/Library/Application Support/Trove`).
- **Search Layout**: Choose between **Visual Thumbnail Grid** (default) and **Compact List**.
