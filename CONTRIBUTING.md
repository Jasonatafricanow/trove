# 参与贡献 / Contributing

欢迎参与 Trove 的开发与改进。无论是修复一处细节、补充站点采集适配，还是优化 50 万级画布的帧率，都欢迎提交 Pull Request。

---

## 活跃目录

| 目录 | 范围 |
| --- | --- |
| `native/TroveMac/` | macOS 15+ Apple Silicon 原生客户端，Swift + Metal，纯命令行工具可编译 |
| `trove-rs/` | Rust 11-crate 引擎、CLI、HTTP 服务、MCP 服务与 C-ABI 桥接层 |
| `extension/` | Chromium Manifest V3 浏览器采集扩展，原生 ES/CSS，无需打包器 |
| `tools/` | 构建、发行、契约校验与分级门禁脚本 |
| `src/` | 早期 Python / Web / Electron 版本，**已进入维护冻结态**，仅接受安全与回归修复 |

---

## 本地环境

- macOS 15 及以上，Apple Silicon 架构
- Xcode Command Line Tools，执行 `xcode-select --install` 即可，无需完整 Xcode
- Rust stable 工具链
- Python 3.10 及以上，仅用标准库
- Node.js 20 及以上，用于检查扩展语法

---

## 构建与校验

提交变更前，按改动范围运行对应门禁：

```bash
# 1. 静态语法、扩展与 SSoT 契约校验（约 1 秒，每次提交必跑）
./tools/gate.sh fast

# 2. 修改 Swift 客户端后运行
./tools/gate.sh swift

# 3. 修改 Rust 引擎或 FFI 后运行
./tools/gate.sh rust

# 4. 单独构建生产版桌面应用
./tools/build_native_mac_app.sh

# 5. 跨栈或发版前全量校验
./tools/gate.sh release
```

> 在未安装完整 Xcode 的机器上，请勿运行 `swift build`，统一使用 `./tools/build_native_mac_app.sh`。

---

## 不可触碰的几条底线

动笔前建议通读 [AGENTS.md](AGENTS.md)。以下是评审时重点核对的原则：

1. **保持零第三方 Swift 依赖**：`TroveNative.app` 只链接 Apple 系统框架、系统 `/usr/lib/*` 与 `libtrove_ffi.a`，不引入 Python 运行时。
2. **兼容纯命令行工具构建**：Swift 源码不使用 `@Observable` 宏，改用 `ObservableObject`、`@Published` 或 `@ViewState`。本地化不使用 `.xcstrings`，新增文案须在 `en.lproj` 与 `zh-Hans.lproj` 保持 1:1 键对齐。
3. **测试与生产严格分离**：验证与压测代码统一放在 `native/TroveMac/Verify/`，生产包内验证符号必须为 0。
4. **C-ABI 单一事实源**：接口声明统一维护在 `trove-rs/crates/trove-ffi/include/`，构建脚本会自动同步到 Swift 侧，无需手动复制。
5. **守住用户数据安全**：
   - 发现云同步冲突时立即切为只读保护，绝不静默覆盖。
   - 原位目录删除文件只调用 `FileManager.default.trashItem`，不支持废纸篓时报错中止，绝不回退为 `removeItem` 或 `unlink`。
   - 缓存、索引、锁与模型文件统一落在库外 `STATE_DIR`，不在原位目录或 `.library` 中写入私有文件。

---

## 提交 Pull Request

1. Fork 本仓库，从 `main` 切出独立分支。
2. 保持单次变更主题单一；涉及界面文案或公开行为时，同步更新中英文 `.lproj` 与相关文档。
3. 运行 `./tools/gate.sh fast` 以及对应的 `swift` / `rust` 门禁。
4. 按 PR 模板写明改动背景与本地验证结果，提交审核。

---

## Contributing in English

- **Prerequisites**: macOS 15+ on Apple Silicon, Xcode Command Line Tools via `xcode-select --install`, Rust stable, Python 3.10+, and Node.js 20+.
- **Build & Test**: Run `./tools/gate.sh fast` for every PR, plus `./tools/gate.sh swift` or `./tools/gate.sh rust` based on touched code. Build the app with `./tools/build_native_mac_app.sh` instead of `swift build`.
- **Core Rules**: Keep `TroveNative.app` free of third-party Swift dependencies, `@Observable` macros, `.xcstrings`, and test symbols. Keep `en.lproj` and `zh-Hans.lproj` keys 1:1 aligned, and never weaken user-data guards documented in [AGENTS.md](AGENTS.md).
