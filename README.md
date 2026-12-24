<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/icons/icon-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="assets/icons/icon.png" />
  <img src="assets/icons/icon.png" alt="Trove App Icon" width="96" height="96" />
</picture>

# Trove

**Built for Apple Silicon & Intel Macs. Made for every file you create.**

Native macOS digital asset management written in Swift, Metal, and Rust.  
No Electron. No Python runtime. Fast past 500,000 assets at 120 Hz.

**English** · [简体中文](README.zh-CN.md) · [llms.txt](llms.txt)

[![Release](https://img.shields.io/github/v/release/RAINAZE/trove?include_prereleases&style=flat-square&color=10B981)](https://github.com/RAINAZE/trove/releases/latest)
[![macOS 15+ Apple Silicon](https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-111827?style=flat-square&logo=apple)](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-arm64.dmg)
[![macOS 13+ Intel x86_64](https://img.shields.io/badge/macOS-13%2B%20Intel%20x86__64-374151?style=flat-square&logo=apple)](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-x86_64.dmg)
[![Bundle Size](https://img.shields.io/badge/App%20Size-~32%20MiB%20arm64%20%C2%B7%20~41%20MiB%20x86__64-1F2937?style=flat-square)](#fast-by-construction)
[![License: MIT](https://img.shields.io/badge/License-MIT-2563EB?style=flat-square)](LICENSE)

[**Download Apple Silicon (v0.9.5)**](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-arm64.dmg) · [**Download Intel x86_64 (v0.9.5)**](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-x86_64.dmg) · [Release Notes](https://github.com/RAINAZE/trove/releases/tag/v0.9.5) · [60 fps Showcase Reel](https://github.com/RAINAZE/trove/releases/download/v0.9.0/Trove-0.9.0-Showcase-60fps.mp4)

<br />

<img src="docs/media/hero-showcase.jpg" alt="Trove Cinema Video Lightbox on macOS" width="100%" />

</div>

> [!NOTE]
> **Fork Enhancements (`Jasonatafricanow/trove`, +18 commits vs. `RAINAZE/trove`)** — Upstream PRs: [`RAINAZE/trove#1`](https://github.com/RAINAZE/trove/pull/1) (CI/XMP/SDK fixes) & [`RAINAZE/trove#2`](https://github.com/RAINAZE/trove/pull/2) (remote cold storage & GPU taxonomy).
> - **Remote Cold-Source Storage (`StorageProvider`)**: Added SMB NAS, WebDAV (`PROPFIND` + HTTP Range), and Google Drive (OAuth PKCE + Drive v3 `changes.list` incremental sync + Byte-Range) providers with a local-only `STATE_DIR` volume guard (`statfs`/`MNT_LOCAL`) and bounded local LRU streaming cache.
> - **External GPU Taxonomy & Tagging Workbench**: Added remote GPU inference client protocol, dynamic SQLite metadata schema engine, standalone Docker GPU worker (video keyframes, closed-set taxonomy, correction loop), Colab L4 24h-safe SQLite Drive hot-backup + vLLM `guided_json`, and native macOS Settings & Taxonomy Workbench UI.
> - **Media & Toolchain Fixes**: Strict 1:1 in-bounds face portrait cropping (`kvImageBackgroundColorFill`), disguised/fake-extension animated WebP/GIF/APNG/AVIF detection across Rust `meta_probe` & Swift 64-byte magic-header sniffing, same-tick XMP sidecar reconcile fix, Xcode 16.4 / macOS 15.5 SDK & Swift 6.1 BC7 type-checker fixes, and fork arm64 DMG workflow. See full details in [`CHANGELOG.md`](CHANGELOG.md).

---

## In Motion

Live Metal and GLSL shaders, cinema video with MKV/WebM hardware decode, and 5-map PBR material inspection. All running natively on Apple Silicon and Intel Macs.

<div align="center">
  <img src="docs/media/demo-live.gif" alt="Trove live motion showcase: Metal shaders, GLSL shaders, cinema video, and 3D PBR material sphere" width="100%" />
</div>

---

## A Closer Look

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-shader.jpg" alt="Live Metal and GLSL Shader Sandbox" width="100%" />
      <br />
      <strong>Live Metal &amp; GLSL Shaders.</strong> Run <code>.metal</code> and <code>.glsl</code> shaders directly inside the lightbox at 60 fps with exposure and source controls.
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-lut.jpg" alt="3D LUT GPU Filter Wall" width="100%" />
      <br />
      <strong>3D LUT GPU Filter Wall &amp; Dual Compare.</strong> Preview <code>.cube</code> grades live on GPU, compare two LUTs side by side, and link grades back to reference shots.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-3d-pbr.jpg" alt="3D PBR Material Sphere Inspector" width="100%" />
      <br />
      <strong>3D, PBR &amp; HDRI Stage.</strong> Inspect rigged GLB meshes with skeletal skinning and morph targets, 5-map PBR sets, and HDRI lighting without launching a separate 3D suite.
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-design-tokens.jpg" alt="Design Tokens, OKLCH Palettes, and WCAG Contrast Matrix" width="100%" />
      <br />
      <strong>Design Tokens &amp; OKLCH Palettes.</strong> Inspect swatches, copy CSS or SwiftUI code in one click, check WCAG contrast, or pin a floating reference board with <code>⌥⌘P</code>.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-inplace.jpg" alt="Zero-Pollution In-Place RAW + JPG Library" width="100%" />
      <br />
      <strong>Zero-Pollution In-Place Folders.</strong> Index local directories as they are with automatic RAW + JPG pairing, zero hidden dotfiles, and Trash-only deletion.
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-video.jpg" alt="Cinema Video Mode and NFO Metadata" width="100%" />
      <br />
      <strong>Cinema Video &amp; HDR Stage.</strong> Scrub filmstrip walls, decode <code>.mkv</code> and <code>.webm</code> via VideoToolbox, inspect 16-bit HDR tiled pyramids, pin spatial video hotspots, and export FCPXML or EDL.
    </td>
  </tr>
</table>

---

## Why Trove

### Fast by construction.

Trove ships as a self-contained native app linking only Apple system frameworks and system `libsqlite3` — `~32 MiB` on Apple Silicon and `~41 MiB` on Intel x86_64, bundled `trove` CLI included. On Apple Silicon, its Display P3 Metal canvas runs paged **ASTC 8×8 L0** texture pools. On Intel and AMD Macs, it switches automatically to a **pure-Swift BC7 Mode 6 L0 (`TLB4`)** Metal engine with `.managed` GPU sync and Tier-1 instanced walls.

Scrolling, zooming, and filtering stay responsive at 120 Hz past 500,000 assets. V4 `f64` layout, 16-bit HDR tiled pyramids, MKV/WebM VideoToolbox decoding, and 4-modality side-by-side compare — dual LUT, audio A-B with Camelot harmonic matching, dual font pairing, and synchronized dual 3D orbit — all run directly on GPU.

### Your files stay yours.

Choose the storage model that fits each project without locking yourself in:

- **`.trovelib` Managed Library** — Built on SQLite Schema v3 with transactional Undo and Redo, **APFS copy-on-write version chains** (auto-snapshotting external edits), **O(1) CAS SHA-256** deduplication and bit-rot checks, **pure-Rust C2PA Content Credentials** parsing, and automatic grouping for RAW + JPG + XMP, Live Photos, PBR sets, and font families.
- **In-Place Folders** — Mount any folder on disk without writing a single private file inside it. Sync-conflict scanning stays strictly inside external `STATE_DIR`, renaming changes catalog aliases by default, and deleting uses `FileManager.trashItem` only without ever falling back to `unlink`.
- **Apple Photos Zero-Copy Sync** — Sync incrementally via `PHPersistentChangeToken` and virtual `apple-photos://` paths without duplicating originals on disk or triggering iCloud download storms.
- **Eagle `.library` Compatibility** — Read and write existing Eagle libraries directly, with automatic lock detection when Eagle is open on the same library.

Move a `.trovelib` into iCloud Drive for native Mac-to-Mac sync with `SF_DATALESS` guards and conflict merge, or deliver 16-bit HDR, 10-bit HEIC, AVIF, and animated HEICS/APNG through Export 2.0.

### Private by default.

- **Privacy Vault & CoreSpotlight** — Protect private folders with Touch ID or your Mac password (`⌘⇧L`). Locked content stays invisible across search, Quick Jump, deep links, duplicate detection, browser capture, CoreSpotlight, and MCP. Press `⌘⇧H` to veil every window at once.
- **On-Device Intelligence & VLM Copilot** — SigLIP 2 semantic search, video keyframes, and AuraFace embeddings live in a pure-Rust partitioned `mmap` `VecIndex`, powering multi-asset **Visual Recipe Radar** (`w₁·A + w₂·B − w₃·C`) and **4 deterministic local VLM copilots** (natural-language filtering across 82 attributes, alias-safe semantic batch rename, moodboard art-direction briefs, and long-media summaries) via local Ollama, LM Studio, or `mlx-vlm` on `127.0.0.1`.

### Built to fit your workflow.

- **Unified MCP 2.5** — Run `Trove.app --mcp` or standalone `trove-mcp` over stdio or Streamable HTTP (`Mcp-Session-Id`). Exposes **23 read-only** and **68 full tools** with `--toolset core|curate|full` token budgets, bidirectional `roots/list` + `--allow-root` delivery, 4×4 contact sheets, multi-library switching, and strict `NO_MCP` isolation.
- **Bundled CLI, Raycast, `NSServices` & Local HTTP** — Single-bundle `trove` CLI ships **14 subcommands** with `--json` output alongside an official **Raycast extension** ([integrations/raycast](integrations/raycast/)), **4 macOS `NSServices`**, 8 `trove://` deep links, zero-Sparkle signed Appcast v2 updates, and a 76-route `trove-server` bound strictly to `127.0.0.1`.
- **Browser Clipper v4** — Bundled Chromium Manifest V3 extension unpacks directly from Settings, supporting **21 design and media site adapters**, full-page scroll capture, MSE video frame capture, Reader Clean Markdown, and high-fidelity offline web archives. See [extension/README.md](extension/README.md).

---

## Install

### Platform & System Support

| Platform | macOS Requirement | Release Package | Update Channel | Metal L0 & GPU Path | Local AI & Speech |
| --- | --- | --- | --- | --- | --- |
| **Apple Silicon (`arm64`)** | macOS 15.0+ (Sequoia and later) | [`Trove-0.9.5-arm64.dmg`](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-arm64.dmg) | `appcast.json` | ASTC 8×8 L0 (`TL04`), unified `.shared` textures, Tier-2 bindless canvas | CoreML ANE, Apple on-device Speech, Ollama / LM Studio / `mlx-vlm` |
| **Intel (`x86_64`, 2017–2020 Macs)** | macOS 13.0+ (Ventura and later) | [`Trove-0.9.5-x86_64.dmg`](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-x86_64.dmg) | `appcast-x86_64.json` | Pure-Swift BC7 Mode 6 L0 (`TLB4`), `.managed` GPU sync, Tier-1 instanced wall | CoreML `.all` (AMD dGPU / CPU), Ollama / LM Studio *(Apple Speech & `mlx-vlm` require Apple Silicon)* |

### Download DMG

1. Download the DMG for your Mac from [Releases (`v0.9.5`)](https://github.com/RAINAZE/trove/releases/tag/v0.9.5): `Trove-0.9.5-arm64.dmg` (Apple Silicon, macOS 15+) or `Trove-0.9.5-x86_64.dmg` (Intel x86_64, macOS 13+).
2. Open the DMG and drag `Trove.app` into **Applications**.
3. Community builds are ad-hoc signed and not yet Apple-notarized. If Gatekeeper blocks the first launch, run once in Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/Trove.app
```

### Homebrew Cask

The release Cask (`tools/trove.rb`, also attached to each GitHub Release) automatically selects the right build via `on_arm` / `on_intel` and links the bundled `trove` CLI into your `PATH`:

```bash
curl -fsSLO https://github.com/RAINAZE/trove/releases/download/v0.9.5/trove.rb
brew install --cask ./trove.rb
```

### Build from Source

Only Xcode Command Line Tools and Rust are required. Full Xcode is not needed:

```bash
git clone https://github.com/RAINAZE/trove.git
cd trove

# Apple Silicon (macOS 15+, outputs dist/TroveNative.app)
./tools/build_native_mac_app.sh
open dist/TroveNative.app

# Legacy Intel x86_64 (macOS 13+, outputs dist/x86_64/TroveNative.app)
rustup target add x86_64-apple-darwin
./tools/build_native_mac_app.sh --legacy-intel
open dist/x86_64/TroveNative.app
```

---

## Common Commands

| Task | Command |
| --- | --- |
| Build Apple Silicon app (`arm64`, macOS 15+) | `./tools/build_native_mac_app.sh` |
| Build Legacy Intel app (`x86_64`, macOS 13+) | `./tools/build_native_mac_app.sh --legacy-intel` |
| Static lint & SSoT check | `./tools/gate.sh fast` |
| Targeted Swift, Rust, or Intel gate | `./tools/gate.sh swift` / `./tools/gate.sh rust` / `./tools/gate.sh intel` |
| Full release verification | `./tools/gate.sh release` |
| Build `trove` CLI & servers | `(cd trove-rs && cargo build --release --workspace)` |
| Package community DMG (`arm64` / `x86_64`) | `./tools/release_mac_dmg.sh --adhoc --release-base-url https://github.com/RAINAZE/trove/releases` |

---

## Repository Layout

| Path | Description |
| --- | --- |
| `native/TroveMac/Sources/TroveNative/` | macOS native client in Swift and Metal (`arm64` macOS 15+ & `x86_64` macOS 13+), zero third-party dependencies |
| `native/TroveMac/Resources/` | English and Simplified Chinese `.lproj` strings, 1:1 key parity |
| `native/TroveMac/Sources/CTroveFFI/` | Rust C-ABI bridge headers, synced automatically during builds |
| `native/TroveMac/Verify/` | Verification, E2E, and 500k stress probes excluded from release builds |
| `trove-rs/crates/` | 11-crate Rust workspace covering storage, query, ingest, CLI, MCP, HTTP, and FFI |
| `extension/` | Chromium Manifest V3 web clipper v4 in plain ES and CSS (21 site adapters) |
| `integrations/raycast/` | Official 3-command Raycast extension backed by bundled `trove` CLI & `trove://` |
| `tools/` | Build, dual-arch DMG packaging, Homebrew Cask, version sync, and tiered gate scripts |
| `docs/` | Architecture, reference, benchmark docs, and showcase media |
| `src/` | Legacy Python / Web / Electron prototype, frozen for security fixes only |

---

## Documentation & Community

- [Architecture & Code Map](docs/architecture.md) · [API, CLI, MCP & Shortcuts Reference](docs/reference.md) · [500k Benchmarks](docs/benchmark.md)
- [Engineering Guidelines](AGENTS.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Code of Conduct](CODE_OF_CONDUCT.md)

Released under the [MIT License](LICENSE).
