# Trove 开发规则

> 本文件仅保留仓库**不可违背的工程红线、数据安全底线、SSoT 入口与验证门禁**。
> 架构与代码地图见 [docs/architecture.md](docs/architecture.md)，外部契约/CLI/快捷键见 [docs/reference.md](docs/reference.md)，性能基线见 [docs/benchmark.md](docs/benchmark.md)。

## 1. 栈定位与工程红线

- **主路径 vs 冻结态**：活跃交付 `native/TroveMac/`（旗舰主线 **macOS 15+ Apple Silicon `arm64`**，并提供独立 `x86_64` macOS 13.0+ Legacy Intel 通道：`--legacy-intel` → `dist/x86_64/TroveNative.app`、`appcast-x86_64.json`）、`trove-rs/`（Rust 全栈引擎/CLI/MCP/HTTP）与 `extension/`（MV3 扩展）；`src/`（Legacy Python/Web/Electron）维护冻结，仅修安全/回归缺陷，**严禁合入新特性**。
- **依赖与系统直链**：
  - **Swift**：100% 零第三方依赖，仅链 `/System/Library/Frameworks/*`、`/usr/lib/*`（`-lsqlite3 -liconv -lcompression`）与 `libtrove_ffi.a`；`TroveNative.app` **100% 零 Python 运行时依赖**。
  - **Rust**：macOS 默认直链系统 `/usr/lib/libsqlite3`；所有 SQLite 连接必须显式设置 `journal_mode=WAL; synchronous=NORMAL; fullfsync=OFF; checkpoint_fullfsync=OFF; busy_timeout=5000; foreign_keys=ON;`（Sync-Safe 模式用 `journal_mode=DELETE`）。
  - **Legacy / 工具 / 扩展**：`src/` 与 `tools/*.py` 仅用 Python ≥ 3.10 标准库；`extension/` 与 Legacy Web 仅用原生 ES/CSS（无构建器/框架）。
- **生产/验证隔离与纯 CLT 兼容**：
  - `native/TroveMac/Sources/TroveNative/` 严禁混入测试/压测代码；探针统一放 `native/TroveMac/Verify/`（仅 `-DTROVE_VERIFY` 编入 `TroveVerify`），生产二进制必须含 `0` 验证符号。
  - **Swift 禁用项**：严禁 `@Observable` 宏（用 `@ViewState`、`ObservableObject` + `@Published`）与 `.xcstrings`（用 `.lproj/Localizable.strings`），确保无 Xcode 的纯 CLT `swiftc` 可编译。
  - 只读提示统一走动态 `appState.readOnlyReasonMessage`（静态 `readOnlyGuardMessage` 调用严格为 `0`）。
- **C-ABI 契约**：唯一真源 `trove-rs/crates/trove-ffi/include/{trove_ffi.h,module.modulemap}`（预算 `<= 78` 个 `extern "C"` 函数，由 `tools/build_native_mac_app.sh` 同步至 `CTroveFFI`）；所有导出必须经 `ffi_guard` 隔离 panic、串行化写操作并在失败时写线程局部 `trove_last_error_json`。
- **包体与 500k 热路径红线**：`dist/TroveNative.app`（及独立 Intel 通道 `dist/x86_64/TroveNative.app`）采用软体积预算（`> 25.0 MiB` 仅预警提示、默认不阻断，仍保持零第三方依赖与 `0` 验证符号）；热路径性能只升不降，严禁破坏不变量——V4 `f64` 相机相对布局、O(Δ) `<1 ms` `rebindDelta`、`captions_slab`、`#78 card_meta_slab`、`sort == "__count_only__"` 零分配快路径、大库 FTS5 `ocr_text` 不短路且 `<3` 字符走 Rust 子串兜底、Display P3 分页 L0 ASTC（`<= 512 MiB`；非 Apple GPU 自动回退 BC7 Mode 6 `TLB4`/`TIB4`）/ L1 / 懒编译 HDR L2。
- **本地服务安全**：内嵌采集、`trove-server`、`trove-mcp --http` 默认仅绑 `127.0.0.1`；强制 `Host` 白名单（缺 `Host` 直拒）、`Origin`/`Sec-Fetch-Site` 校验、零 CORS 头，支持常量时间 `X-Trove-Token` / 只读 `--review-token`。

## 2. 保护用户数据三条铁律

1. **写前守卫、锁与冲突保护**：
   - **`EagleLegacy`（`.library`）**：写前经 `ensure_writable` 校验库结构并探测 Eagle `41595` API 与 macOS `libproc` vnode 句柄，确认 Eagle 打开同一库即拒写。
   - **`.trovelib` / `In-Place`**：跳过 Eagle 探测，走 `STATE_DIR/locks/<library_id>.lock` 排他 `flock` + SQLite WAL/Sync-Safe；Schema 升级前强制库外 `VACUUM INTO` 热备；命中云同步冲突副本（`*sync-conflict*`、`*conflicted copy*`、`*.sqlite-conflict*`）立即只读保护（`hasSyncConflict=true`、`isWritable=false`），绝不静默覆盖；原位目录离线/只读时自动只读预览。
2. **路径边界与 In-Place 删改红线**：
   - 库内写操作必须过规范化（`realpath` + macOS NFC/NFD）路径越界检查（`in_lib` / `path_is_inside`）；`.eaglepack` / `.trovepack` 对 zip-slip 与 symlink 逃逸 fail-closed 拒收。
   - **In-Place 删改铁律**：`⌘⌫` 必须弹窗确认——默认仅索引隐藏（`is_deleted=1`，不动磁盘、重扫保留、可还原/`⌘Z` 撤销）；次级确认仅调 `FileManager.default.trashItem`，卷不支持废纸篓即报错中止，**严禁降级 `removeItem`/`unlink`**；重命名默认仅改 alias（`rename_disk=false`）；物理目录树只读（禁 `folder.{delete,rename,move}`、`trash.empty` 及虚映射）。
3. **库外派生（`STATE_DIR`）与零污染**：
   - **`.trovelib`**：包内仅许 `manifest.json`、`catalog.sqlite`、`media/<shard2>/`、`attachments/`、`.stignore`；一切缓存/索引/模型/向量/锁/热备/快照/日志放库外 `STATE_DIR`（默认 `~/Library/Application Support/Trove/`，Swift 经 `TrovePaths` 读取，支持 `TROVE_STATE_DIR` 覆盖），按不可变 `library_id` 绑定。
   - **`In-Place` 与 `.library`**：**100% 零私有文件污染**（仅用户在原位库显式开启 `xmp_mode="readwrite"` 时读写同行 Adobe `.xmp`）。

## 3. 单一事实源（SSoT）

严禁手抄平行副本，由 `tools/check_ssot.py` 自动巡检：

| 关注点 | 唯一事实源 | 同步 / 校验 |
| --- | --- | --- |
| **版本号** | `trove-rs/Cargo.toml` | `python3 -X utf8 tools/sync_version.py [--check]`（同步 7 处目标） |
| **C-ABI 契约** | `trove-rs/crates/trove-ffi/include/{trove_ffi.h,module.modulemap}` | `tools/build_native_mac_app.sh` 同步至 `CTroveFFI` |
| **类型 / 条件 / 动作** | `trove-types/src/lib.rs`、`trove-types/src/taxonomy.rs` ↔ `Core/AssetTaxonomy.swift`、`trove-conditions/src/spec.rs`、`trove-write/src/actions/catalog.rs` | `check_ssot.py` & `/api/{capabilities,actions,conditions/fields}` |
| **双语本地化** | `native/TroveMac/Resources/{en,zh-Hans}.lproj/Localizable.strings` | `check_ssot.py` 校验双语键 1:1 对齐 |

## 4. 构建与验证门禁

统一走分级门禁脚本 `tools/gate.sh`（**已彻底移出冻结态 `src/`、`bench_trove.py`、`build_mac_app.sh`**，且 `check_ssot.py --strict` 默认强制 `readOnlyGuardMessage == 0`、版本同步与 `.lproj` 1:1 对齐，无需重复执行 `sync_version.py` 或 `codesign --verify`）：

```bash
# 1. 日常秒级静态门禁（任何改动必跑，~1s）
./tools/gate.sh fast

# 2. 按改动面分级门禁（默认 --suite core 30 项 + --fast-verify，约 1 分钟闭环）
./tools/gate.sh swift [--suite core|fast|assets|all|<name>] [--with-app] [--with-day0]
./tools/gate.sh rust  [--suite core|fast|assets|all|<name>] [--with-app]
./tools/gate.sh intel [--suite core|fast|assets|all|<name>] [--with-app] [--simulate-non-apple]

# 3. 发版 / 跨栈合入全量门禁（全仓 Rust release + 生产 App + -O TroveVerify + 87/87 E2E + DMG dry-run）
./tools/gate.sh release [--with-day0] [--with-500k]
```

> 改动存储、索引、查询、写入、FFI、布局或渲染热路径时，另跑 `trove-bench` 与 `TroveVerify --scale-500k-stress`（命令见 [docs/benchmark.md](docs/benchmark.md)；其余 `TroveVerify` 选项见 `TroveVerify --help` 或 [docs/reference.md](docs/reference.md)）。

## 5. 环境与工具注意事项

- **禁止全仓根 glob**：排除 `work/`、`dist/`、`trove-rs/target/`、`native/TroveMac/.build/`、`src/electron-shell/node_modules/`；搜索限定在 `native/TroveMac/{Sources,Verify}/`、`trove-rs/crates/`、`src/`、`tools/`、`docs/`、`extension/`。
- **CLT Swift 构建**：无完整 Xcode 主机勿跑 `swift build`（易缺 `BuildServerProtocol.framework`），统一用 `./tools/build_native_mac_app.sh`（直调 `swiftc`，无 `xcrun metal` 自动回退）。
- **Node**：JS 检查与执行用系统 `node`，勿用 Electron 二进制。
- **只读归档**：严禁修改 `docs/ref/` 与 `docs/反编译报告/`。
