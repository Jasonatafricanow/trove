## Summary / 变更摘要

<!-- Describe what this PR changes and why. -->

## Area / 涉及模块

- [ ] `native/TroveMac/` (Swift / Metal)
- [ ] `trove-rs/` (Rust core / CLI / MCP / HTTP / FFI)
- [ ] `extension/` (Chromium MV3 extension)
- [ ] `integrations/raycast/` (Raycast extension)
- [ ] `tools/` / CI / Docs

## Verification / 验证检查

- [ ] Ran `./tools/gate.sh fast` (static lint + SSoT + bilingual `.lproj` alignment)
- [ ] Ran `./tools/gate.sh swift`, `./tools/gate.sh rust`, and/or `./tools/gate.sh intel` as applicable
- [ ] Preserved user data safety invariants (no In-Place `unlink` fallback, no sync-conflict overwrite, zero private file pollution)
- [ ] Updated docs / localization keys if user-facing behavior changed
