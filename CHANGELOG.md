# Changelog

All notable changes to **Trove** will be documented in this file.

## [v0.9.0] — Initial Open-Source Release (2026-12-06)

First public open-source release of **Trove** — a native macOS 15+ Apple Silicon digital asset management (DAM) application and Rust full-stack engine.

### Highlights / 核心亮点

- **100% Native Apple Silicon Client (~21 MiB, Zero Electron / Zero Python)**
  - Built with Swift + Metal (`154` production Swift files, zero third-party dependencies, pure CLT `swiftc` compatible) backed by an 11-crate Rust engine (`78` C-ABI functions, `57` write actions).
  - 120Hz Display P3 Metal canvas with V4 `f64` camera-relative layout, paged ASTC L0/L1/HDR L2 mipmaps, and `O(Δ)` sub-millisecond delta rebinding verified at **500,000+ assets**.
  - Full bilingual localization (`en` default + `zh-Hans`, `5,556` 1:1 aligned keys), independent multi-window support, and PureRef-style floating reference board (`⌥⌘P`).
- **Tri-Mode Storage (Schema v3) & Native Dual-Tier iCloud Drive Sync**
  - `.trovelib` managed library (SQLite Schema v3 `STRICT`, WAL, 256-bucket media storage, transactional Undo/Redo, hot snapshots, health check & compaction, P1–P7 composite asset grouping).
  - Zero-pollution **In-Place** folder mode (optional sidecar `.xmp`, fail-closed `FileManager.default.trashItem` deletion, alias-first rename).
  - Read/write compatible with legacy **Eagle `.library`** packages (with active Eagle process conflict guard).
  - Native Tier 1 / Tier 2 macOS iCloud Drive sync with `SF_DATALESS` anti-download-storm guards, `NSFileCoordinator`/`NSFilePresenter` hot reload, and batch conflict merge.
- **14 Multimodal Inspector Stages, Dedicated Video Mode & Touch ID Privacy Vault**
  - Covers 8 asset domains (`184` canonical extensions) including RAW/HDR images, video, audio waveforms, fonts, 3D/PBR/HDRI, documents/PDF, web archives, and prompts/code.
  - Touch ID / password-protected Privacy Vault (`⌘⇧L`) and instant global privacy veil (`⌘⇧H`), fail-closed across search, Quick Jump, deep links, vector index, browser capture, and MCP.
- **On-Device AI, Unified MCP 2.0, CLI & Chromium MV3 Extension v3**
  - On-device CoreML SigLIP 2 semantic search + pure Rust `mmap` INT8/1-bit `VecIndex`, AuraFace clustering, Apple `SoundAnalysis` / `Speech`, and local VLM Hub (Ollama / LM Studio / `mlx-vlm`).
  - Built-in `--mcp` / `trove-mcp` unified MCP 2.0 server (`19` read-only / `59` full tools, stdio + Streamable HTTP, strict `NO_MCP` isolation).
  - Unified `trove` CLI (`10` subcommands with `--json`), 72-route `trove-server` v2, and bundled Chromium MV3 extension v3 (`TroveExtension.zip`, `14` site adapters).
- **Distribution & Open-Source Tooling**
  - Standardized macOS `arm64` DMG (`Trove-0.9.0-arm64.dmg`), SHA-256 checksum, `appcast.json`, and Homebrew Cask (`tools/trove.rb`).
  - MIT License, GitHub Actions CI, and tiered verification gates (`./tools/gate.sh`).
