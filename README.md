<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/icons/icon-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="assets/icons/icon.png" />
  <img src="assets/icons/icon.png" alt="Trove App Icon" width="96" height="96" />
</picture>

# Trove

**Built for Apple Silicon. Made for every file you create.**

Native macOS digital asset management written in Swift, Metal, and Rust.  
No Electron. No Python runtime. Fast past 500,000 assets at 120 Hz.

**English** · [简体中文](README.zh-CN.md)

[![Release](https://img.shields.io/github/v/release/RAINAZE/trove?include_prereleases&style=flat-square&color=10B981)](https://github.com/RAINAZE/trove/releases/latest)
[![macOS 15+ Apple Silicon](https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-111827?style=flat-square&logo=apple)](https://github.com/RAINAZE/trove/releases/latest)
[![Bundle Size](https://img.shields.io/badge/App%20Size-~23%20MiB%20Native-1F2937?style=flat-square)](#fast-by-construction)
[![License: MIT](https://img.shields.io/badge/License-MIT-2563EB?style=flat-square)](LICENSE)

[**Download v0.9.0 DMG**](https://github.com/RAINAZE/trove/releases/latest) · [Release Notes](https://github.com/RAINAZE/trove/releases/tag/v0.9.0) · [60 fps Showcase Reel](https://github.com/RAINAZE/trove/releases/download/v0.9.0/Trove-0.9.0-Showcase-60fps.mp4)

<br />

<img src="docs/media/hero-showcase.jpg" alt="Trove Cinema Video Lightbox on macOS" width="100%" />

</div>

---

## In Motion

Live Metal and GLSL shaders, cinema video playback with audio waveforms, and 5-map PBR material inspection — all running natively on Apple Silicon.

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
      <strong>Live Metal & GLSL Shaders.</strong> Run <code>.metal</code> and <code>.glsl</code> shaders directly inside the lightbox at 60 fps with exposure and source controls.
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-lut.jpg" alt="3D LUT GPU Filter Wall" width="100%" />
      <br />
      <strong>3D LUT GPU Filter Wall.</strong> Preview <code>.cube</code> grades live on GPU, adjust intensity on the fly, and link LUTs back to reference shots.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-3d-pbr.jpg" alt="3D PBR Material Sphere Inspector" width="100%" />
      <br />
      <strong>3D, PBR & HDRI Stage.</strong> Inspect meshes, 5-map PBR sets, and HDRI environments without launching a separate 3D suite.
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-design-tokens.jpg" alt="Design Tokens, OKLCH Palettes, and WCAG Contrast Matrix" width="100%" />
      <br />
      <strong>Design Tokens & OKLCH Palettes.</strong> Inspect swatches, copy CSS or SwiftUI code in one click, check WCAG contrast, or pin a floating reference board with <code>⌥⌘P</code>.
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
      <strong>Cinema Video Mode.</strong> Scrub filmstrip walls, inspect 16-frame contact sheets and <code>.nfo</code> metadata, compare shots in sync, and export FCPXML or EDL.
    </td>
  </tr>
</table>

---

## Why Trove

### Fast by construction.

Trove ships as a ~23 MiB native binary linking only Apple system frameworks and system `libsqlite3`. Its Display P3 Metal canvas and paged ASTC texture pools keep scrolling, zooming, and filtering responsive across 500,000+ images, videos, fonts, and 3D assets.

### Your files stay yours.

Choose the storage model that fits each project without locking yourself in:

- **`.trovelib` Managed Library** — Built on SQLite Schema v3 with transactional Undo and Redo, hot snapshots, and health compaction. Automatically groups RAW + JPG + XMP, Live Photos, PBR sets, and font families.
- **In-Place Folders** — Mount any folder on disk without writing a single private file inside it. Deleting removes catalog entries by default; moving files to Trash uses `FileManager.trashItem` only and never falls back to permanent unlink.
- **Eagle `.library` Compatibility** — Read and write existing Eagle libraries directly, with automatic lock detection when Eagle is open on the same library.

Move a `.trovelib` into iCloud Drive for native Mac-to-Mac sync. On-demand hydration and `SF_DATALESS` guards fetch only what you open, avoiding full-library download storms, with built-in conflict merge.

### Private by default.

- **Privacy Vault** — Protect private folders with Touch ID or your Mac password. Locked on launch, auto-locked on sleep or background switch, and hidden across search, Quick Jump, deep links, duplicate detection, browser capture, and MCP. Press `⌘⇧H` to veil every window at once.
- **On-Device Intelligence** — Built-in CoreML SigLIP 2 semantic search, face clustering, and audio analysis, alongside local Ollama, LM Studio, or `mlx-vlm` integration. Everything stays on your Mac.

### Built to fit your workflow.

- **Unified MCP 2.0** — Run `Trove.app --mcp` or standalone `trove-mcp` over stdio or Streamable HTTP. Exposes 19 read-only tools by default and 59 full tools on opt-in for Claude Desktop, Cursor, Claude Code, and Raycast.
- **CLI & Local HTTP** — `trove` CLI covers 10 subcommands with `--json` output; `trove-server` provides a local loopback HTTP v2 API bound strictly to `127.0.0.1`.
- **Browser Clipper** — Bundled Chromium Manifest V3 extension unpacks right from Settings, supporting original-image capture across 14 design sites, offline web archives, color palettes, and text snippets. See [extension/README.md](extension/README.md).

---

## Install

### Download DMG

1. Download `Trove-0.9.0-arm64.dmg` from [Releases](https://github.com/RAINAZE/trove/releases/latest) for macOS 15 or later on Apple Silicon.
2. Open the DMG and drag `Trove.app` into **Applications**.
3. Community builds are ad-hoc signed and not yet Apple-notarized. If Gatekeeper blocks the first launch, run once in Terminal:

```bash
xattr -dr com.apple.quarantine /Applications/Trove.app
```

### Build from Source

Only Xcode Command Line Tools and Rust are required. Full Xcode is not needed:

```bash
git clone https://github.com/RAINAZE/trove.git
cd trove
./tools/build_native_mac_app.sh
open dist/TroveNative.app
```

---

## Common Commands

| Task | Command |
| --- | --- |
| Build native desktop app | `./tools/build_native_mac_app.sh` |
| Static lint & SSoT check | `./tools/gate.sh fast` |
| Targeted Swift or Rust gate | `./tools/gate.sh swift` / `./tools/gate.sh rust` |
| Full release verification | `./tools/gate.sh release` |
| Build `trove` CLI & servers | `(cd trove-rs && cargo build --release --workspace)` |
| Package community DMG | `./tools/release_mac_dmg.sh --adhoc --release-base-url https://github.com/RAINAZE/trove/releases` |

---

## Repository Layout

| Path | Description |
| --- | --- |
| `native/TroveMac/Sources/TroveNative/` | macOS native client in Swift and Metal, zero third-party dependencies |
| `native/TroveMac/Resources/` | English and Simplified Chinese `.lproj` strings, 1:1 key parity |
| `native/TroveMac/Sources/CTroveFFI/` | Rust C-ABI bridge headers, synced automatically during builds |
| `native/TroveMac/Verify/` | Verification, E2E, and 500k stress probes excluded from release builds |
| `trove-rs/crates/` | 11-crate Rust workspace covering storage, query, ingest, CLI, MCP, HTTP, and FFI |
| `extension/` | Chromium Manifest V3 web clipper in plain ES and CSS |
| `tools/` | Build, DMG packaging, version sync, and tiered gate scripts |
| `docs/` | Architecture, reference, benchmark docs, and showcase media |
| `src/` | Legacy Python / Web / Electron prototype, frozen for security fixes only |

---

## Documentation & Community

- [Architecture & Code Map](docs/architecture.md) · [API, CLI, MCP & Shortcuts Reference](docs/reference.md) · [500k Benchmarks](docs/benchmark.md)
- [Engineering Guidelines](AGENTS.md) · [Changelog](CHANGELOG.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Code of Conduct](CODE_OF_CONDUCT.md)

Released under the [MIT License](LICENSE).
