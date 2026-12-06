# Changelog

All notable changes to Trove are documented in this file.

## v0.9.0 — 2026-12-06

Initial open-source release of Trove for macOS 15+ Apple Silicon.

### Native Client & Canvas
- Built in Swift and Metal (~23 MiB app bundle, 12.6 MiB DMG) with zero third-party Swift dependencies and zero Python runtime.
- Display P3 Metal canvas with V4 `f64` camera-relative layout, paged ASTC L0/L1/HDR L2 texture pools, and sub-millisecond delta rebinding verified at 500,000+ assets at 120 Hz.
- Full English (default) and Simplified Chinese localization (5,556 1:1 aligned keys), independent multi-window support, and a PureRef-style floating reference board (`⌥⌘P`).

### Storage & iCloud Sync
- `.trovelib` managed libraries built on SQLite Schema v3 (`STRICT`) with WAL, transactional Undo and Redo, hot snapshots, health compaction, and automatic grouping for RAW + JPG + XMP, Live Photos, PBR material sets, and font families.
- Zero-pollution In-Place folder mode with optional Adobe `.xmp` sync, alias-first renaming, and Trash-only deletion via `FileManager.trashItem`.
- Direct read and write support for legacy Eagle `.library` packages with active process lock checks.
- Native Tier 1 and Tier 2 macOS iCloud Drive sync with `SF_DATALESS` anti-download-storm guards, `NSFileCoordinator` hot reload, and batch conflict merge.

### Multimodal Stages, Video Mode & Privacy
- Eight asset domains across 184 canonical extensions with 14 inspection stages, including live Metal and GLSL shaders, 3D/PBR/HDRI, 3D LUT filter wall, OKLCH design tokens, audio waveforms, fonts, books, and archives.
- Dedicated Video Mode with 5-frame filmstrip wall, 16-frame contact sheets, `.nfo` metadata, synchronized multi-video compare, and native FCPXML, EDL, GIF, and frame export.
- Touch ID Privacy Vault (`⌘⇧L`) and instant global privacy veil (`⌘⇧H`), enforcing fail-closed isolation across search, Quick Jump, deep links, vector duplicates, browser capture, and MCP.

### Local AI, MCP 2.0, CLI & Web Clipper
- On-device CoreML SigLIP 2 semantic search backed by a pure Rust `mmap` `VecIndex`, AuraFace clustering, Apple `SoundAnalysis` and `Speech`, and local Ollama, LM Studio, or `mlx-vlm` integration.
- Built-in `--mcp` and standalone `trove-mcp` unified MCP 2.0 server (19 read-only or 59 full tools, stdio and Streamable HTTP, strict `NO_MCP` isolation).
- Unified `trove` CLI (10 subcommands with `--json`), 72-route `trove-server` v2, and bundled Chromium MV3 extension (`TroveExtension.zip`, 14 site adapters).

### Distribution & Compatibility
- Standardized macOS `arm64` DMG (`Trove-0.9.0-arm64.dmg`), SHA-256 checksum, `appcast.json`, and Homebrew Cask (`tools/trove.rb`), licensed under MIT.
- Uses `PRAGMA busy_timeout` across all SQLite connections for clean macOS 15 system `libsqlite3` compatibility, with runtime Swift frontend flag probing in `tools/build_native_mac_app.sh`.
