# Contributing to Trove / 参与贡献

Thank you for your interest in contributing to **Trove**!  
感谢你关注并参与 **Trove** 开源项目！

## Scope / 活跃开发目录

- `native/TroveMac/` — macOS 15+ Apple Silicon native client (Swift + Metal, zero third-party dependencies, pure Command Line Tools `swiftc` compatible)
- `trove-rs/` — Rust 11-crate core engine, CLI (`trove`), HTTP v2 (`trove-server`), MCP 2.0 (`trove-mcp`), and C-ABI FFI (`trove-ffi`)
- `extension/` — Chromium Manifest V3 web clipper (vanilla ES/CSS, zero build step)
- `tools/` — Build, release, SSoT checks, and tiered verification gates (`gate.sh`)
- `src/` — Legacy Python/Web/Electron viewer (**maintenance-frozen**: security/regression fixes only; do not add new features here)

## Prerequisites / 本地开发环境

- **macOS 15+ (Apple Silicon / `arm64`)**
- **Xcode Command Line Tools** (`xcode-select --install` — full Xcode is **not** required)
- **Rust stable toolchain** (`rustup` / `cargo`)
- **Python 3.10+** (standard library only, used by `tools/` build & check scripts)
- **Node.js 20+** (for `extension/` syntax checks)

## Building & Verification Gates / 构建与验证门禁

Always run the appropriate gate before opening a Pull Request:

```bash
# 1. Fast static lint, extension syntax & SSoT check (~1s, required for every PR)
./tools/gate.sh fast

# 2. Swift client changes (builds TroveVerify + core E2E suite)
./tools/gate.sh swift

# 3. Rust engine / FFI changes (runs Rust workspace tests + core E2E suite)
./tools/gate.sh rust

# 4. Build standalone native app (dist/TroveNative.app)
./tools/build_native_mac_app.sh

# 5. Full release verification gate
./tools/gate.sh release
```

> **Note:** On machines without full Xcode, do **not** run `swift build`; always use `./tools/build_native_mac_app.sh` (which invokes `swiftc` directly).

## Key Engineering Guidelines / 核心工程红线

Please read [`AGENTS.md`](AGENTS.md) before making substantial changes. In summary:

1. **Zero third-party Swift dependencies & zero Python runtime** in `TroveNative.app`.
2. **Pure CLT Swift compatibility**: do not use `@Observable` macros (use `ObservableObject` + `@Published` / `@ViewState`) or `.xcstrings` (keep `en.lproj` and `zh-Hans.lproj` `Localizable.strings` 1:1 aligned).
3. **Production/test isolation**: keep all test/verification probes inside `native/TroveMac/Verify/` (`-DTROVE_VERIFY` only; 0 verify symbols in `TroveNative.app`).
4. **C-ABI Single Source of Truth**: edit `trove-rs/crates/trove-ffi/include/{trove_ffi.h,module.modulemap}` (within the 78-function budget) and let `build_native_mac_app.sh` sync `CTroveFFI`.
5. **User data safety**:
   - Never silently overwrite cloud sync conflicts (`hasSyncConflict=true` -> read-only protection).
   - Never fall back to `unlink`/`removeItem` on In-Place disk deletion (`FileManager.default.trashItem` only, fail-closed).
   - Keep all caches, indexes, locks, and models in external `STATE_DIR` (zero private file pollution inside In-Place or `.library` directories).

## Pull Request Process / 提交 PR 流程

1. Fork the repository and create a feature or fix branch from `main`.
2. Keep changes focused and update tests / documentation / bilingual `Localizable.strings` keys as needed.
3. Run `./tools/gate.sh fast` (plus `swift` or `rust` gate depending on what you changed).
4. Open a Pull Request using the PR template and describe how you verified your changes.
