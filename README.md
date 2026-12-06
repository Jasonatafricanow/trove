# Trove

[![Release](https://img.shields.io/github/v/release/RAINAZE/trove?include_prereleases&style=flat-square)](https://github.com/RAINAZE/trove/releases)
[![CI](https://img.shields.io/github/actions/workflow/status/RAINAZE/trove/ci.yml?branch=main&style=flat-square&label=CI)](https://github.com/RAINAZE/trove/actions)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg?style=flat-square)](LICENSE)
[![Platform](https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-black?style=flat-square&logo=apple)](https://github.com/RAINAZE/trove/releases/latest)
[![Stack](https://img.shields.io/badge/Swift%20%2B%20Metal%20%2B%20Rust-0%20Electron-orange?style=flat-square)](#核心特性v090)

> **Native macOS 15+ Apple Silicon Digital Asset Manager (DAM) & Full-Stack Engine.**  
> Zero Electron, zero Python runtime (~21 MiB app bundle), built with **Swift + Metal** (zero third-party dependencies) and an **11-crate Rust engine**. Engineered for **500,000+ assets** at 120Hz with tri-mode storage (`.trovelib` / zero-pollution In-Place / Eagle `.library`), native iCloud Drive sync, 14 multimodal inspector stages, Touch ID Privacy Vault, on-device CoreML AI, unified MCP 2.0, CLI, HTTP v2, and a Chromium MV3 web clipper.

**Trove `v0.9.0`** 是面向创作者、摄影师、设计师、剪辑师与 AI 工程师的 **macOS 15+ Apple Silicon 原生数字资产管理（DAM）与应用套件**（版本号以 [`trove-rs/Cargo.toml`](trove-rs/Cargo.toml) 为唯一主源，经 [`tools/sync_version.py`](tools/sync_version.py) 同步全仓 7 处目标）。

Trove 彻底摆脱 Electron / Chromium 与 Python 运行时依赖，构建于 **Swift + Metal 原生客户端（154 生产源码文件 · 0 第三方依赖 · 0 `AnyView`）+ Rust 11-Crate 全栈引擎（119 文件 · 78 C-ABI · 混合 `opt-level="z"/"s"` Fat LTO）** 之上：覆盖 **8 大资产域（`AssetDomain` 9 变体）× 4 载体形态 × 64 位能力特征（184 项扩展名真源）**、**14 路多模态检视舞台与 8 种工作区透镜**、**原生双层 iCloud Drive 同步**、**独立视频模式** 与 **Touch ID 私密空间 + `⌘⇧H` 隐私遮罩**，在 **500,000+ 素材规模** 下保持 120Hz 丝滑画布、毫秒级增量同步与亚毫秒查询。

---

## 下载与安装 / Download & Install

### 1. 直接下载 DMG（推荐）
- 前往 [**GitHub Releases**](https://github.com/RAINAZE/trove/releases/latest) 下载 `Trove-0.9.0-arm64.dmg`（仅支持 macOS 15+ Apple Silicon）。
- 打开 DMG，将 `Trove.app` 拖入 `Applications` 文件夹即可。
- **首次打开提示（社区自签名版）**：当前开源版本采用 ad-hoc 签名（暂未接入 Apple Developer ID 公证）。如 macOS Gatekeeper 提示「无法验证开发者」或「已损坏」，在终端执行以下命令清除隔离属性后即可正常打开：
  ```bash
  xattr -dr com.apple.quarantine /Applications/Trove.app
  ```

### 2. 从源码构建（无需完整 Xcode）
```bash
git clone https://github.com/RAINAZE/trove.git
cd trove
./tools/build_native_mac_app.sh
open dist/TroveNative.app
```

---

## 核心特性（v0.9.0）

- **100% 原生零 Python · 极致轻量与完整生命周期**：
  - `dist/TroveNative.app`（显示名 `Trove`，DMG/Cask 交付为 `Trove.app`）实测 **`21.19 MiB`**（`du -sk` `21,700 KiB`，主二进制 `20.04 MiB`，内置压缩扩展 `TroveExtension.zip` **`94.64 KiB`**；采用 **`25.0 MiB` 软预算预警线**，默认不阻断构建），仅链接 Apple 系统框架与 `/usr/lib/*`（直链系统 `libsqlite3`），编译期启用混合 Cargo `z`/`s` Fat LTO、Swift `-Osize` machine-outliner 与无损 zlib-9 `.icns` 重压。
  - 原生支持独立多窗口并行、PureRef 风格无边框置顶悬浮参考板（`⌥⌘P`）、双语本地化（`en.lproj` / `zh-Hans.lproj` 各 **5,556** 键 1:1 对齐，非中文环境默认英语）、`SMAppService` 登录启动、基于 `appcast.json` 的应用内更新检查（支持 `SecKeyVerifySignature` 签名校验）、`trove://` 深度链接、`.trovepack` / `.eaglepack` 应用内双击导入/合并以及 Hardened Runtime 公开发行流水线（DMG + Apple 公证 + `appcast.json` + Homebrew Cask）。
- **三模存储（Schema v3）+ 原生双层 iCloud Drive 同步 + 反锁死开放生态**：
  - **`.trovelib` 原生托管包（SQLite Schema v3，`STRICT`）**：WAL + 256 分桶 `media/<shard2>/` + 8 列全资产分类 + 6 张 `STRICT` 扩展表（复合包成员 / 拆散豁免 / 轻量虚拟载荷 / 域元数据 / 正文全文 / 双向关联）+ `audio_waveforms` + `workflow_kv` + `VACUUM INTO` 强制热备升级 + 真事务级 Undo/Redo + P1–P7 零正则复合资产聚合（RAW+JPG+XMP / Live Photo / 图像序列 / PBR / 字体家族 / 3D 依赖包 / 多轨 Stem）+ 虚拟载荷开放文件 1:1 物化 + 体检紧缩（`library.{health_check,compact}`）+ 热快照（`snapshot.{create,list,restore}`）+ `aux_db.rs` 库外 SQLite LRU 账本。
  - **原生双层 macOS iCloud Drive 同步（Tier 1 零描述文件 + Tier 2 可选签名）**：零新增 C-ABI 槽位（复用 `workflow_{get,mutate}`），支持自动 `Sync-Safe`（`DELETE` 模式）、`NSFileCoordinator` / `NSFilePresenter` ↔ `Store::suspend/resume` 协同热重载、`<1 µs` `lstat` `SF_DATALESS` 6 道防下载风暴门控、按需水合与 fail-closed 空间释放、Local ↔ iCloud 原子引导迁移、多 Mac 90s 软租约及 `conflict_merge.rs` 批量四策略冲突化解（`conflict.{inspect,resolve}`）。
  - **In-Place 原位挂载 & Eagle 兼容 / 64 KiB 流式 `.trovepack`**：100% 零拷贝、零目录私有文件污染地索引任意本地目录（索引存于库外 `STATE_DIR/inplace/<library_id>/`），基于 `(fs_dev, fs_ino)` + 8KB 前缀摘要跨移动/改名保留全部标注，支持 Adobe `.xmp` 读写互通（`xmp.sync`）与原位安全删除红线；兼容读写 Eagle `.library`、APFS `clonefile(2)` 零占盘迁移、`zip_io.rs` 统一 64 KiB 恒定内存流式 `.eaglepack` / `.trovepack` 打包校验与 `dir` / `eagle` 反锁死导出。
- **全资产多模态工作台、独立视频模式、三区灯箱与 Liquid Glass 设置**：
  - **正交全资产分类与 8 透镜 / 14 检视舞台**：覆盖 Visual 2D / Motion & Video / Audio & Sound / Spatial 3D / Creative & AI / Typography / Text & Code / Web & Archive 8 大资产域（`AssetDomain` 9 变体，**184** 项扩展名真源），在单一 500k Metal 引擎上提供自适应、混排墙、列表、**视频审片墙**、声波条带、字体试字墙、LUT 滤镜墙与文字排版网格 8 种 `WorkspaceLens`，以及覆盖 2D Pro/RAW/SVG、动图、视频/序列、音频/Stem、Lottie/Rive/HTML 零网沙箱、字体家族、PDF/EPUB/CBZ、3D/PBR/HDRI/3DGS、1D/3D LUT、Metal Shader 沙箱、Prompt、代码、设计原子（色板/笔刷/Safetensors/ComfyUI）与归档/书签的 **14 路 `InspectionStageKind` 舞台**。
  - **独立视频模式（Video Mode）与音频悬停试听**：支持 `mode=7` 5 帧 Metal 胶片条带墙（`VideoFilmstripCache <= 64 MiB`）、16 帧接触表快览（`VideoContactPeekSheet`）、MP4/MOV/MKV/WebM/AVI 深度探测（CFR/VFR FPS、编解码、位深、码率、真实 `hasAudio`、Alpha/VFX、Timecode、Log、GPS、C2PA、AI Video Prompt）+ XXE 免疫 `.nfo` 侧车探测（`nfo_probe.rs`）、观看足迹与断点续播（`VideoResumeStore`）、同步 2-Up / 卷帘 / 洋葱皮 / 4-Up 多视频对比（`SyncedVideoCompareController`）、全原生导出（无损裁剪 / GIF / 接触表 / FCPXML / EDL / CSV / 截帧）以及墙面零卡顿音频悬停试听（`AudioHoverPreviewController`）。
  - **三区结构化灯箱与 Liquid Glass 设置**：灯箱采用 `Top HUD（锁定 40pt） | Pure Media Stage | Unified Bottom Dock` 三区 VStack 零遮挡布局，配合 6 分区侧栏 Liquid Glass 统一设置窗口（支持实时搜索与 Space / Enter / 双击独立预览动作配置）。
- **500k 级 Metal 120Hz 渲染、全链路 Display P3 与 HDR/EDR**：
  - V4 `f64` 布局计算核心位于 `trove-core/src/layout.rs`（`opt-level="s"` + `#[inline(never)]` 防 LTO 退化，统一 V3/V4 泛型 `LayoutSink`），配合相机相对坐标、直传 `TroveCardRectV4` 零转换渲染、O(1) 泛型 `BoundedLRUCache`、O(Δ) `rebindDelta`、`captions_slab`、`#78 card_meta_slab`（含 bit 6 视频摘要）与 `sort="__count_only__"` O(1)/零分配快路径；L0 128px Display P3 ASTC 8×8 v3（`<= 512 MiB`）+ L1 Display P3 数组池 + L2 惰性分段 `MTLHeap` 与懒编译 16-bit HDR/EDR 管线。
- **Touch ID 私密空间、端侧 AI、统一 MCP 2.0、CLI 与扩展 v3**：
  - **私密空间与老板键（`PrivacyVaultController`）**：支持 Touch ID / 系统密码保护私密文件夹（开库默认锁定、休眠/切后台自动重锁、`⌘⇧L` 一键上锁）与全窗口（含独立舞台与悬浮情绪板）`⌘⇧H` 隐私遮罩；锁定态对 `Cmd+K` 快速跳转、`trove://` 深度链接、灯箱/对比/查重/列表、`VecIndex` 近重复扫描及浏览器扩展 Loopback HTTP 全链路 fail-closed 零泄漏隔离。
  - **端侧 CoreML + 纯 Rust `mmap` `VecIndex`**：SigLIP 2（`u32` 驻留 BPE `GemmaTokenizer` `TGEM2`）+ 多视角 3D/PBR/HDRI 池化接入纯 Rust 1-bit Hamming + `mmap` INT8 向量引擎（含 `get_vector` / `near_duplicates` 零槽位模式与 Scope-Aware Hybrid RRF）、AuraFace 聚类、Apple `SoundAnalysis` + 端侧 `Speech` 音频智能、本地 VLM Hub（Ollama / LM Studio / `mlx-vlm`）与统一热控批量执行器（`TroveBackgroundScheduler.runAdaptiveBatch`）。
  - **原地 `--mcp` 统一 MCP 2.0、统一 `trove` CLI、HTTP v2 与扩展 v3**：`TroveNative.app --mcp` / `trove-mcp` 提供 **19 只读 / 59 全量工具**（15 项受限管理动作严格封堵、零 `ureq` 依赖）、3 资源 + 5 模板 + 3 Prompts、stdio + Streamable HTTP 双传输、5 大客户端一键安全合并配置与严格 `NO_MCP` 零泄漏隔离；统一 `trove` CLI 提供 10 大子命令（全支持 `--json`）；内嵌 Rust **9 端点** Loopback 服务（`127.0.0.1:8770..=8779`）与独立 **72 路由** `trove-server` v2（64 KiB 恒定内存流式 Range 传输）；内置打包的 Chromium MV3 扩展 v3（`TroveExtension.zip`，解压至 `STATE_DIR/extension/`，支持英/中双语 `en` 默认 locale）基于 `shared.js` + `T.defineSiteAdapter` 驱动 **14 站**原图适配、离线网页归档、页面提色板、文本/代码/Prompt 摘录、Canvas 应用豁免与单站点开关。

---

## 快速开始

| 形态 | 构建 / 启动方式 | 说明 |
| --- | --- | --- |
| **TroveMac Native（主力旗舰）** | `./tools/build_native_mac_app.sh` → `open dist/TroveNative.app --args "/path/to/My.trovelib"` | macOS 15+ Apple Silicon 原生应用（**`21.19 MiB`**），零 Python，内置 `TroveExtension.zip`（`94.64 KiB`）、原地 `--mcp`、9 端点采集服务、Tier 1/2 iCloud 同步、视频模式与私密空间 |
| **分级验证门禁（日常 / 发版）** | `./tools/gate.sh fast` / `swift` / `rust` / `release [--with-day0] [--with-500k]` | 统一入口：`fast` 亚秒级静态与 SSoT 红线、按改动面快速闭环或全量发版校验（零 Legacy 冻结栈依赖） |
| **统一 `trove` CLI** | `(cd trove-rs && cargo build --release --workspace)` → `./trove-rs/target/release/trove --help` | 10 大子命令（`search`/`import`/`export`/`migrate`/`pack`/`unpack`/`health`/`compact`/`mcp`/`serve`），全支持 `--json` |
| **统一 MCP 2.0 服务** | `./dist/TroveNative.app/Contents/MacOS/TroveNative --mcp --lib "/path/to/My.trovelib" [--allow-write]` 或 `trove-mcp [--http 127.0.0.1:8775]` | 面向 Claude Desktop / Cursor / Claude Code / Antigravity / Raycast 的 stdio & Streamable HTTP 服务（**19 RO / 59 RW** 工具 + 实时语义桥接 + 多模态缩略图 + 严格 `NO_MCP` 隔离） |
| **Rust HTTP v2 服务** | `./trove-rs/target/release/trove-server "/path/to/My.trovelib" [--inplace] [--port 8770] [--token SECRET] [--review-token SECRET]` | 高吞吐本地 HTTP + SSE（`/api/events`）引擎（**72 路由**，64 KiB 流式 Range 与只读审片令牌 `--review-token`） |
| **公开发行 DMG / Cask** | `./tools/release_mac_dmg.sh [--dry-run]` | Developer ID + Hardened Runtime 签名（可选 Tier 2 iCloud Profile）、`notarytool` 公证、`Trove.app` DMG 打包、SHA-256 与 `appcast.json`；Homebrew Cask 模板见 [`tools/trove.rb`](tools/trove.rb) |
| **Chromium MV3 扩展 v3** | 应用内「设置 → 浏览器采集」一键解压 `TroveExtension.zip` 至 `STATE_DIR/extension/`，或直接加载仓库 `extension/` | 14 站原图还原、离线网页归档、页面色板、选中文本摘录、区域/可见截图、离线重试队列与单站点豁免，零 Python 直连 `TroveNative.app`（见 [`extension/README.md`](extension/README.md)） |
| **Legacy Python + Web / Electron（维护冻结）** | `./start-viewer.sh --lib "/path/to/xxx.library"` 或 `./tools/build_mac_app.sh` | 维护冻结态，仅修安全/回归缺陷；新特性全部面向 `trove-rs/` + `native/TroveMac/` 交付 |

### 库路径解析优先级
- **TroveMac Native**：命令行位置参数 / Finder 双击（`.trovelib` / `.library` / `.trovepack` / `.eaglepack`） / `trove://open?path=...` → `EAGLE_REAL_LIB` → `STATE_DIR/library.txt`（默认 `~/Library/Application Support/Trove/library.txt`，支持 `TROVE_STATE_DIR` 覆盖）→ 无库时自动进入 Day-0 三合一欢迎向导。

---

## v0.9.0 实测性能与质量基线（Apple M5 · macOS 27.2 · `lowpowermode=0`）

> 完整实测表、重构前后对比与复现命令见 **[基准测试报告 (`docs/benchmark.md`)](docs/benchmark.md)**。

- **500,000 条原生规模压测（`TroveVerify --scale-500k-stress`，`passed=true`）**：
  - 500k `.trovelib` 冷载 **`1,707.93 ms`**、全量查询 **`8.95 ms`**、纯单索引零分配计数 `count_only_ms` **`0.011 ms`**；
  - V4 `f64` 布局计算 **`45.70 ms`**（总高 `27,484,914.33 pt`，突破 Float32 `16.77M` 悬崖，相机相对误差 **`0.00002 pt`** vs Float32 `0.9671 pt`）、深底空间视口查询 **`0.075 ms`**；
  - 增量 `rebindDelta` P50 **`0.005 ms`**（P95 `0.006 ms`）；视口批量 `captions_slab` P50 **`0.002 ms`**、`#78 card_meta_slab` P50 **`0.047 ms`**；
  - 纯 Rust `mmap` `VecIndex`（50k × 768 维，`4.8 MB` 1-bit + `38.4 MB` INT8）Scope-Aware Hybrid RRF P50 **`1.616 ms`**（P99 `1.841 ms`，`scope_leaks=0`，`planted_top1_hit=true`）；
  - 分页 GPU 治理总显存 **`158.63 MiB`**（L0 `10.63` / L1 `84` / L2 `64 MiB`，`budget_ok=true`），120Hz 离屏 60 帧 P50 **`1.351 ms`** / P99 **`3.073 ms`**（远低于 `8.33 ms` 帧预算）。
- **原生 `.trovelib` 20k 与 In-Place 5k（`trove-bench`，`ItemRecord = 424 B`）**：
  - 20k `.trovelib` 冷启 **`17.985 ms`**（`--realistic` 含 EXIF/AI/OCR/FTS5 **`26.948 ms`**）、`query_text` **`0.076 ms`**、`batch_1` / `undo_1` / `redo_1` = **`0.399 / 0.129 / 0.110 ms`**；
  - 5k In-Place 冷启 **`11.771 ms`**、50 文件混合增量对账 **`11.708 ms`**、`l1_ids_preserved=true`、`zero_root_pollution=true`。
- **全量质量与纯净度门禁（`./tools/gate.sh release --with-day0 --with-500k`）**：
  - Rust Workspace **`255/255`** 单测全绿（**0 编译警告**）、`TroveVerify --e2e-suite --suite all` **`78/78`** PASS（**16** 套件）、Day-0 实屏 UI **11/11** 截图通过（**`0` 闲置 `objectWillChange`**）、25 扩展 JS 语法全绿；
  - `tools/check_ssot.py --strict --require-app` 全绿：**78/78 C-ABI**、**57 Actions**、**184==184** 扩展名真源 1:1 对齐、**5,556** 中英 `.lproj` 键 + **229** 扩展双语键 1:1 对齐、**0** `@Observable`、**0** `.xcstrings`、**0** 静态 `readOnlyGuardMessage`、**0** `AnyView`、**0** 验证符号泄漏、**0** 非系统动态库、`dist/TroveNative.app` 满足 `<= 25.0 MiB` 软预算。

---

## 数据安全三条底线

1. **写前守卫、锁与冲突保护**：`EagleLegacy` 经 Eagle `41595` API + macOS `libproc` vnode 精确防撞；`.trovelib` 与 `In-Place` 全写路径（含 `virtual_ops`/`compound_ops`）统一走跨进程排他 `flock` + SQLite WAL/Sync-Safe + 升级前强制库外 `VACUUM INTO` 热备；云同步冲突或活跃多机软租约立即进入只读保护态（动态 `appState.readOnlyReasonMessage`），可通过 `conflict.{inspect,resolve}` 安全化解。
2. **路径边界与 In-Place 删改红线**：库内写入强制 `realpath` + NFC/NFD 越界校验；`.eaglepack` / `.trovepack` 与归档解压对 zip-slip 及 Unix/Darwin symlink 逃逸 fail-closed 拒收；原位模式 `⌘⌫` 默认仅索引隐藏（不动磁盘、可还原/`⌘Z`），次级确认仅调系统废纸篓且绝不降级 `unlink`；默认 `rename_disk=false`，物理目录树只读。
3. **库外派生零污染（`STATE_DIR`）**：L0/L1 缓存、AI 模型与 `VecIndex`、SQLite 感知哈希与 Watch 账本、跨进程锁、热备、快照、断点续播、隐私目录映射与扩展解压目录均存库外 `STATE_DIR`（可再生缓存自动设 Time Machine 排除），In-Place 用户目录与 `.library` 维持 100% 零私有文件污染。

---

## 仓库目录总览

| 路径 | 规模与职责 |
| --- | --- |
| `native/TroveMac/Sources/TroveNative/` | macOS 原生客户端生产源码（**154** 个 Swift 文件：`App/`、`Bridge/`、`Core/`、`AI/`、`Photos/`、`Render/`、`Views/` 含 `Views/Stages/`） |
| `native/TroveMac/Resources/` | 纯 CLT 兼容双语 `.lproj` 本地化资源（`en.lproj` / `zh-Hans.lproj`，各 **5,556** 键 1:1 对齐） |
| `native/TroveMac/Sources/CTroveFFI/` | Rust **78** 函数 C-ABI 桥接头文件（构建时自动从 `trove-ffi/include/` 同步） |
| `native/TroveMac/Verify/` | 独立验证、16 套件 78 项 E2E、500k 压测与 Day-0 UI 源码（仅 `-DTROVE_VERIFY` 编译 `TroveVerify`，0 符号进生产包） |
| `trove-rs/crates/` | Rust **11-crate** Workspace（**119** `.rs` 文件 / **255** 单测）：`trove-types`、`trove-conditions`、`trove-core`、`trove-store`、`trove-write`、`trove-migrate`（含 `trove` CLI）、`trove-ingest`、`trove-ffi`、`trove-server`、`trove-mcp`、`trove-bench` |
| `extension/` | Chromium Manifest V3 网页采集扩展 v3（原生 ES/CSS 零构建，**25** 个 JS 文件含 `shared.js` 与 **14** 站声明式适配器，打包为 `TroveExtension.zip` `94.64 KiB`，见 [`extension/README.md`](extension/README.md)） |
| `tools/` | 分级门禁与构建发行脚本（**15** 个 `.py`/`.sh` / `4,199` LOC + `trove.rb` + 2 entitlements）：`gate.sh`、`check_ssot.py`、`build_native_mac_app.sh`、`release_mac_dmg.sh`、`sync_version.py`、`make_app_icon.py`、`bench_rust.py`、`entitlements{.icloud,}.plist`、`trove.rb`（及维护冻结的 Legacy 辅助脚本） |
| `assets/icons/` | 原生应用解耦图标源（`icon.png` / `icon-dark.png`） |
| `src/` | Legacy Python + Web + Electron 兼容实现（**维护冻结态**） |
| `docs/` | 架构、接口参考与基准测试技术文档 |

---

## 文档导航

- **[系统架构与代码地图 (`docs/architecture.md`)](docs/architecture.md)**：v0.9.0 全栈架构图、模块化代码地图、Schema v3 / 184 扩展名分类 / V4 布局 / 视频模式 / 三区灯箱 / iCloud 双层同步 / 私密空间与 `STATE_DIR` 布局。
- **[接口、契约与使用参考 (`docs/reference.md`)](docs/reference.md)**：代码 SSoT 与自省入口、78 函数 C-ABI、57 Rust Actions、内嵌 9 端点 / `trove-server` 72 路由、统一 MCP 2.0（19 RO / 59 RW）、查询 DSL v3 与 70 条件属性、`trove://` 深度链接、`trove` CLI、`tools/` 参数与快捷键速查。
- **[基准测试与回归门禁 (`docs/benchmark.md`)](docs/benchmark.md)**：v0.9.0 500k 压测、`.trovelib` 20k / `--realistic`、In-Place 5k 实测数据、Stage 2 重构前后对比与 `tools/gate.sh` 复现命令。
- **[开发规则与 SSoT 索引 (`AGENTS.md`)](AGENTS.md)**：不可违背的工程红线、数据安全三条铁律、SSoT 入口与验证门禁。
- **[浏览器采集扩展 v3 (`extension/README.md`)](extension/README.md)**：Chromium MV3 扩展 v3 一键安装、`shared.js` + 14 站声明式架构、离线网页归档、页面提色板、文本摘录与安全边界说明。

## 开源社区与许可 / Community & License

- **更新日志**：[CHANGELOG.md](CHANGELOG.md)
- **参与贡献**：[CONTRIBUTING.md](CONTRIBUTING.md)
- **安全策略**：[SECURITY.md](SECURITY.md)
- **行为准则**：[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)
- **开源协议**：本项目基于 **MIT License** 开源，详见 [LICENSE](LICENSE)。
