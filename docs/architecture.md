# Trove 系统架构与代码地图

Trove `v0.9.0` 以 macOS 15+ Apple Silicon 原生客户端（Swift 与 Metal，154 个生产源码文件）和 Rust 11-crate 引擎（119 个 `.rs` 文件，78 个 C-ABI 导出）为核心。桌面客户端零第三方 Swift 依赖，不依赖 Python 运行时。

底层由几块独立模块协作完成：正交三维资产分类（8 个资产域、4 种载体形态、64 位能力位、184 项扩展名真源）、三模存储（`.trovelib` 托管库、原位文件夹与 Eagle `.library` 兼容）、Rust `mmap` 向量引擎（`VecIndex`）、14 种检视舞台、原生 iCloud Drive 同步、触控 ID 私密空间，以及进程内 MCP 2.0 与 9 端点本地采集服务。

项目同时提供 `trove` CLI、`trove-server` 本地 HTTP v2 服务、`trove-mcp` 独立服务，以及随应用打包的 Chromium MV3 浏览器扩展。早期 Python / Web / Electron 版本位于 `src/`，已冻结，仅维护安全修复。

---

## 1. 整体架构

```mermaid
flowchart TD
    subgraph SWIFT["native/TroveMac/Sources/TroveNative/ (Swift 154 文件 · 纯 Apple 系统框架)"]
        APP["App/MainApp.swift (@main · 原地 --mcp · 多窗口 · 菜单栏 · 快捷键 · 隐私遮罩)"]
        VIEWS["Views/ (含 Stages/ · 14 种检视舞台 · 三区灯箱 · 6 分区设置 · 8 种视图透镜)"]
        CORE_S["Core/ (36 文件 · BoundedLRUCache · 资产分类 · 视频与音频服务 · 私密空间 · iCloud 同步)"]
        RENDER["Render/ (23 文件 · Display P3 · Metal 画布 V4 f64 · L0/L1/HDR L2 · 胶片条带缓存 · LUT 与字体墙)"]
        AI_S["AI/ (14 文件 · 热控批量调度 · 模型管理 · SigLIP 2 与 VecIndex · 音频智能 · 人脸聚类 · 本地 VLM)"]
        BRIDGE["Bridge/ (3 文件 · TroveFFIHandles · TroveIngestBridge · TroveLayoutHandle)"]
        APP --> VIEWS
        VIEWS --> CORE_S
        VIEWS --> RENDER
        CORE_S --> BRIDGE
        CORE_S --> AI_S
        RENDER --> BRIDGE
        AI_S --> BRIDGE
    end

    BRIDGE -->|"进程内 78 函数 C-ABI (CTroveFFI / libtrove_ffi.a)"| FFI

    subgraph RUST["trove-rs/crates/ (Rust 11-crate Workspace · 119 文件 · 255 单测)"]
        FFI["trove-ffi (12 文件 · 78 C-ABI · ffi_guard · Gemma BPE · #78 视口元数据批取 · 原地 MCP)"]
        TINGEST["trove-ingest (7 文件 · 9 端点本地采集 · HTML 清洗 · SSRF 防护 · Watch 监视)"]
        TMIG["trove-migrate (9 文件 · 64 KiB 流式 ZIP · APFS clonefile 迁移 · 开放导出 · trove CLI)"]
        TSTORE["trove-store (11 文件 · SQLite Schema v3 · 批量冲突合并 · 辅助账本 · 原位索引 · 真撤销重做)"]
        TCORE["trove-core (34 文件 · opt-level=s · V3/V4 布局 · 14 路元数据探测 · DSL v3 · VecIndex)"]
        TWRITE["trove-write (21 文件 · 三模写守卫 · 57 Actions · Export 2.0 · 事务与日志)"]
        TCOND["trove-conditions (4 文件 · opt-level=s · 70 项条件属性 · 扁平 PredNode AST)"]
        TTYPES["trove-types (2 文件 · opt-level=s · 资产分类真源 · 184 扩展名表 · OKLab)"]
        FFI --> TINGEST
        FFI --> TMIG
        FFI --> TSTORE
        FFI --> TCORE
        FFI --> TWRITE
        FFI --> MCP
        TINGEST --> TWRITE
        TINGEST --> TSTORE
        TINGEST --> TCORE
        TMIG --> TSTORE
        TMIG --> TCORE
        TMIG --> TWRITE
        TCORE --> TSTORE
        TCORE --> TCOND
        TCORE --> TTYPES
        TWRITE --> TSTORE
        TWRITE --> TCORE
        TWRITE --> TCOND
        SRV["trove-server (4 文件 · Axum 72 路由 HTTP v2 · 64 KiB 流式 Range · SSE)"] --> TCORE
        SRV --> TWRITE
        SRV --> TINGEST
        MCP["trove-mcp (13 文件 · 19 只读 / 59 全量工具 · 严格 NO_MCP 隔离)"] --> TCORE
        MCP --> TWRITE
        MCP --> TSTORE
        BENCH["trove-bench (1 文件 · 20k–500k 存储与查询微基准)"] --> TCORE
        BENCH --> TSTORE
        BENCH --> TWRITE
    end

    EXT["Chromium MV3 扩展 (extension/ · 内置 TroveExtension.zip · 14 个站点适配器)"] -->|"127.0.0.1:8770..=8779 + X-Trove-Token"| TINGEST

    TSTORE -->|"SQLite Schema v3 + 256 分桶媒体"| TRV[".trovelib 托管库"]
    TSTORE -->|"零私有文件写入 · 库外附件存储"| INP["本地原位目录 (In-Place)"]
    TCORE -->|"兼容读写"| LIB["Eagle .library"]
    TSTORE -->|"inplace/catalog.sqlite · phash/ · watch-state/"| STATE["STATE_DIR (库外状态目录)"]
    CORE_S -->|"thumbcache/ · video-resume/ · vault-folders/ · models/ · semantic/ · backups/"| STATE
    TWRITE -->|"locks/ · m2-journal/ · snapshots/"| STATE
    TINGEST -->|"collect-rules.json · ingest-runtime.json · tmp/"| STATE
    LEGACY["Legacy Python + Web + Electron (src/ · 已冻结)"] -.->|"共享 .library 与 STATE_DIR 约定"| LIB
```

---

### 1.1 三模存储、Schema v3 与流式打包

Trove 支持三种库形态（`ManagedV1`、`InPlace`、`EagleLegacy`）以及四种资产载体（`Atomic`、`Compound`、`Virtual`、`Reference`）。

1. **`.trovelib` 托管库（SQLite Schema v3，`STRICT`）**
   ```text
   MyAssets.trovelib/
   ├── manifest.json                     # format_version=3, library_id("trv_<uuidv7>"), mode="managed"
   ├── catalog.sqlite                    # STRICT Schema v3：主表 + 6 张扩展表 + 波形 + workflow_kv + 撤销重做
   ├── media/<shard2>/<id>__<stem>.<ext> # 256 均匀分桶 (00..ff)，复合伴生成员按 <parent>__m<ord>__<stem> 落桶
   ├── attachments/                      # 自定义封面、无原文件附件与 iCloud 软租约 (sync-leases/)
   └── .stignore                         # Syncthing 忽略规则 (*.sqlite-shm, *.tmp)
   ```
   - **安全升级**：从 Schema `v1/v2` 升级至 `v3` 前，先用 `VACUUM INTO` 向库外 `STATE_DIR/backups/` 写出热备并校验非空，再在单事务内幂等补齐新列与新表。处于同步冲突只读态时，严格不写盘。
   - **批量冲突合并与索引重建**：`conflict_merge.rs` 负责云同步冲突化解，通过单次查询、`prepare_cached` 与 `ON CONFLICT DO UPDATE` 合并主表和子表，避免逐条拼接 SQL。所有 FTS5 重建统一收口至 `schema.rs` 的 `rebuild_fts_in_tx()`；`read.rs` 按 `chunks(500)` 批读扩展元数据，减少大批量刷新时的查询开销。
   - **锁守卫与辅助账本**：`tx.rs` 通过 `Store::run_tx` 与 `run_undo_tx` 统一 40 处写事务；`trove-write` 通过 `with_locked_writable_store` 在写操作前强制校验权限并持有排他 `flock`。感知哈希缓存（`PhashCacheDb`）与监视目录去重账本（`WatchLedgerDb`）由 `aux_db.rs` 存放在库外 SQLite 中。
   - **连接参数**：WAL 模式固定设置 `journal_mode=WAL; synchronous=NORMAL; fullfsync=OFF; checkpoint_fullfsync=OFF; busy_timeout=5000; foreign_keys=ON;`（Sync-Safe 模式使用 `journal_mode=DELETE`）。切库与退出前执行 `wal_checkpoint(TRUNCATE)`。

2. **原位文件夹（`trove-store/src/inplace.rs`）**
   - 索引与附件全部落在库外 `STATE_DIR/inplace/<library_id>/`，不在用户素材目录写入私有文件。
   - 支持多根目录挂载（`in_place_roots`）、预编译忽略规则（`CompiledIgnoreGlobs`）、物理目录树与虚拟合集并存，以及三级文件追踪：先比对 `(fs_dev, fs_ino)`，再比对 8 KB 文件头摘要，离线或缺失时切换为只读预览。开启后可通过 `xmp.sync` 与同行 Adobe `.xmp` 双向同步。

3. **流式 ZIP 与开放迁移（`trove-migrate`）**
   - `zip_io.rs` 基于 `flate2` 与 `crc32fast` 统一处理 `.eaglepack` 和 `.trovepack`，以 64 KiB 恒定内存流式解压，并拦截路径穿越与符号链接逃逸。
   - 从 Eagle `.library` 迁移至 `.trovelib` 时优先使用 APFS `clonefile(2)` 零额外占盘；导出为普通目录或 Eagle 库时，虚拟资产会由 `materialize_payload_to_dir` 还原为常规开放文件。

---

### 1.2 500k 渲染、V4 布局、视频模式与检视舞台

1. **V4 `f64` 布局与 120 Hz 渲染**
   - 布局与空间查询核心位于 `trove-core/src/layout.rs`，以 `opt-level = "s"` 编译并在热入口标注 `#[inline(never)]`，防止 Fat LTO 退化。泛型 `LayoutSink` 统一输出 V3（52 B `f32`）与 V4（72 B `f64`）七种布局模式，突破 Float32 在 16.77M pt 处的坐标精度上限。
   - Swift 侧 `TroveLayoutHandle` 直接读取 C 结构体字段，`MetalWallHostView+Rendering` 直传 `TroveCardRectV4` 减少转换与拷贝，并以 `Core/BoundedLRUCache.swift` 统一 7 处缓存。
   - 增量刷新经 `trove_lib_delta_since_rev` 驱动 `rebindDelta`（约 `0.005 ms`）；视口文本与富卡片摘要由 `trove_items_captions_slab` 与 `#78 trove_items_card_meta_slab` 批量读取。

2. **Display P3 色彩管线与分页显存管理**
   - 12 个解码与渲染模块共用 `RenderColorSpace.displayP3`。纹理池分为三级：L0 128 px Display P3 ASTC 8×8（上限 `512 MiB`）、L1 256 px 数组池，以及 L2 惰性分段 `MTLHeap`（上限 `256 MiB`）。
   - 支持 10-bit 与 HDR Gain Map 解码至 `.rgba16Float` Extended Linear Display P3，切换管线前先等待在途帧排空。

3. **独立视频模式与音频试听**
   - 视频审片透镜提供网格与 5 帧胶片条带（`mode=7`，`VideoFilmstripCache <= 64 MiB`）切换，并支持 16 帧接触表快览。
   - `meta_probe/isobmff.rs` 与 `video.rs` 解析 MP4、MOV、MKV、WebM、AVI 的帧率、编码、位深、码率、音轨、Alpha、Timecode、旋转、GPS、Log 与 C2PA；`nfo_probe.rs` 只读解析 Kodi/Jellyfin/Emby/Plex `.nfo` 侧车（禁用 `DOCTYPE`/`ENTITY`，单文件上限 256 KiB）并接入检索。
   - `MotionVideoStageView` 集成 1D/3D LUT、EDR HDR、音频波形、标记、转写与断点续播；`SyncedVideoCompareController` 支持双屏、卷帘、洋葱皮与四分屏同步对比；`VideoOutboundExporter` 原生导出裁剪片段、GIF、接触表、FCPXML、EDL、CSV 与截帧；`AudioHoverPreviewController` 支持墙面悬停试听。

4. **三区灯箱与原生界面**
   - `Views/` 不使用 `AnyView`。`LightboxOverlayView` 采用顶部 HUD（40 pt）、中央纯媒体舞台、底部操作栏三段结构，不遮挡画面，路由 14 种 `InspectionStageKind`。
   - 设置窗口采用 `NavigationSplitView` 六分区侧栏并支持实时搜索。`AppState` 通过 `LibrarySummarySnapshot` 将摘要刷新合并为单次状态脉冲，全仓遵守纯 CLT `ObservableObject` 规范。

---

### 1.3 端侧 AI、向量检索与热控调度

1. **纯 Rust 向量引擎与分词器**
   - `trove-core/src/vec_index.rs` 采用 1-bit 二值 Hamming 分块粗排加 `mmap` INT8 余弦精排，WAL 使用 `crc32fast` 校验。`trove_vec_search_scoped_rrf` 复用于读取单条向量与视觉近重复聚类，按 `allowed_uids` 严格隔离锁定内容。
   - `trove-ffi/src/tokenizer.rs` 中的 `GemmaTokenizer` 使用 `u32` 驻留符号表和 `TGEM2` 二进制缓存，减少分词阶段的字符串分配。

2. **统一后台调度与本地模型**
   - `TroveBackgroundScheduler.runAdaptiveBatch` 统一调度 5 个后台 AI 队列，根据设备温控状态、低电量模式、安全模式和当前 120 Hz 交互自动让路。
   - `AIModelManager` 支持断点续传、SHA-256 校验与外置运行时管理；`AudioIntelligence` 使用端侧 `SoundAnalysis` 与 `Speech`；`LocalVLMHub` 仅连接本机回环的 Ollama、LM Studio 或 `mlx-vlm`。

---

### 1.4 采集服务、浏览器扩展、MCP 2.0 与 HTTP v2

- **公共网络安全模块（`trove-core/src/net_guard.rs`）**：提供常量时间字符串比对、回环 `Host` 白名单、三档 `OriginPolicy` 与 URL 解码，由 `trove-ingest`、`trove-mcp` 与 `trove-server` 共享。
- **内嵌 9 端点采集服务（`trove-ingest`）**：运行在应用进程内，监听 `127.0.0.1:8770..=8779`，写出权限为 `0o600` 的 `ingest-runtime.json`。固定 8 线程配合并发限流，零 CORS，HTML 清洗与 Base64 解码尽量零分配，带 IP 钉扎防 SSRF 与私密空间过滤。
- **浏览器扩展（`extension/`）**：基于 `shared.js` 和 `T.defineSiteAdapter` 驱动 14 个站点适配器，离线重试由 `BoundedStorageQueue` 管理，打包为 `TroveExtension.zip` 随应用分发。
- **MCP 2.0（`trove-mcp`）**：零 `ureq` 依赖，提供 19 项只读工具与 59 项完整工具，封堵 12 个受限管理动作，支持 stdio 与 Streamable HTTP，并执行严格 `NO_MCP` 隔离。
- **独立 HTTP 服务（`trove-server`）**：基于 Axum 0.8 与 Tokio，注册 72 条路由，`/file/{id}` 使用 64 KiB 异步流式 Range 传输，只读和 `dry_run` 动作不争抢写锁，支持 `--token` 与只读 `--review-token`。

---

### 1.5 原生 iCloud Drive 同步与私密空间

1. **双层 iCloud 同步**：Tier 1 无需额外描述文件即可使用，支持在 `iCloud Drive/Trove` 自动建库、切换 Sync-Safe、`NSFileCoordinator`/`NSFilePresenter` 协同热重载、按需水合、本地副本安全释放、Local 与 iCloud 迁移、90 秒多机软租约以及冲突合并。Tier 2 在提供开发者证书与描述文件后启用 `NSUbiquitousKeyValueStore` 与 CloudKit。
2. **防下载风暴与备份排除**：同步状态复用 `trove_lib_workflow_{get,mutate}_json`，不占用额外 C-ABI 槽位；`< 1 µs` 的 `lstat` `SF_DATALESS` 检查贯穿全管线，避免意外触发整库下载。启动时自动将可重建缓存目录标记为排除 Time Machine 备份，保留数据库、快照与用户状态。
3. **私密空间与全局遮罩**：`.trovelib` 与原位库的私密目录列表存在 SQLite `workflow_kv`；`EagleLegacy` 存在库外 `STATE_DIR/vault-folders/`，不向 `.library` 写文件。开库默认上锁，休眠、锁屏、空闲或按 `⌘⇧L` 立即重锁；锁定内容在搜索、快捷跳转、深链接、向量查重与采集接口中一律过滤。按 `⌘⇧H` 可瞬间遮罩全部窗口并静音暂停播放。

---

## 2. C-ABI 78 函数分层（`trove-ffi`）

`trove-rs/crates/trove-ffi/include/trove_ffi.h` 保持向后兼容，共导出 **78** 个 `extern "C"` 函数。所有入口经 `ffi_guard` 隔离 Rust panic，失败时写入线程局部 `trove_last_error_json`。

| 分层 | 函数数 | 所属文件 | 主要职责 |
| --- | :---: | --- | --- |
| **基础核心（M0）** | 39 | `lib.rs`, `query_ffi.rs`, `layout.rs`, `write_ffi.rs`, `ai_ffi.rs` | 库生命周期、OCR 与人物覆盖层、OKLab 相似色、Gemma BPE 分词、V2 查询与分面、V3 布局、写事务、撤销与 57 Actions |
| **采集与流式导入（M1）** | +15 | `ingest_ffi.rs`, `lib.rs` | `TroveIngestRuntime` 启停、Token 管理、URL 采集、监视目录配置、流式导入任务与自写时间戳 |
| **`.trovelib` 与迁移（M2）** | +9 | `store_ffi.rs` | 建库、探测、历史状态、重做、WAL checkpoint 与异步 Eagle 迁移轮询句柄 |
| **原位与工作流控制面（M3）** | +4 | `store_ffi.rs` | 打开原位目录、路径对账、以及复用 `workflow_{get,mutate}` 的同步、私密目录、观看统计与归档条目接口 |
| **500k V4 布局、增量与向量** | +8 | `layout.rs`, `lib.rs`, `vec_ffi.rs` | `trove_layout_compute_v4`、`trove_lib_delta_since_rev`、`trove_items_captions_slab`、错误诊断与 `VecIndex` |
| **原地 MCP 与语义桥接** | +2 | `mcp_ffi.rs` | `trove_mcp_run_stdio` 与 `trove_ingest_set_semantic_bridge` |
| **混合卡片视口批取（#78）** | +1 | `lib.rs` | `trove_items_card_meta_slab`，单次批取当前视口的富卡片摘要（含视频摘要位） |
| **总计** | **78** | `include/trove_ffi.h` | 构建时由 `tools/build_native_mac_app.sh` 自动同步至 `Sources/CTroveFFI/include/` |

---

## 3. 代码地图

### 3.1 macOS 原生客户端（`native/TroveMac/`，生产 154 文件，Verify 19 文件）

| 目录 | 说明与核心文件 |
| --- | --- |
| `Sources/TroveNative/App/` | `MainApp.swift`：应用入口（提前截获 `--mcp`）、多窗口、菜单栏、安全模式、快捷键与全局遮罩 |
| `Sources/TroveNative/Bridge/` | `TroveFFIHandles.swift`、`TroveIngestBridge.swift`、`TroveLayoutHandle.swift` |
| `Sources/TroveNative/Core/` | 资产分类与视图透镜、`BoundedLRUCache`、视频与音频服务、私密空间、应用生命周期、字体激活、iCloud 同步服务、`IngestManager` 与 `AppState` |
| `Sources/TroveNative/AI/` | 后台热控调度、模型下载管理、CoreML SigLIP 2、音频智能、人脸聚类、智能选片与本地 VLM 接入 |
| `Sources/TroveNative/Render/` | Display P3 上下文、Metal 墙面与媒体舞台、胶片条带缓存、LUT 与字体墙渲染、SVG 清洗、GLB 加载与各级纹理池 |
| `Sources/TroveNative/Views/` | 三区灯箱、六分区设置、领域检查器、视频审片栏与对比控制器、音频波形条、同步冲突化解、情绪板、悬浮参考板、快捷跳转与筛选栏 |
| `Sources/TroveNative/Views/Stages/` | 路由 14 种检视舞台及共享原语、设计原子解析、双页画册引擎与 3D Metal 渲染器 |
| `Resources/` | `en.lproj` 与 `zh-Hans.lproj` 本地化文件（各 5,556 键，1:1 对齐） |
| `Sources/CTroveFFI/` | 自动同步的 `trove_ffi.h`、`module.modulemap` 与 `shim.c` |
| `Verify/` | 仅在 `-DTROVE_VERIFY` 下编入 `TroveVerify`，包含 16 套件 78 项 E2E、500k 压测、Day-0 UI 巡检与演示录制器 |

### 3.2 Rust 工作区（`trove-rs/crates/`，11 Crates，119 文件，255 单测）

Release 编译默认使用 `opt-level = "z"`、`lto = "fat"`、`codegen-units = 1`、`strip = "symbols"`、`panic = "unwind"`。热路径 Crate（`trove-types`、`trove-conditions`、`trove-core`）使用 `opt-level = "s"` 兼顾体积与性能。

| Crate | 核心职责 |
| --- | --- |
| **`trove-types`** | 8 域 × 4 载体 × 64 位特征分类真源、`KNOWN_EXT_TABLE`（184 项）、MIME 映射、可执行黑名单与 OKLab |
| **`trove-conditions`** | 70 项条件属性定义、扁平 `PredNode` AST 与零分配求值 |
| **`trove-core`** | 424 B `ItemRecord`、V3/V4 布局、14 路元数据探测、ImageIO 封装、`net_guard`、`.nfo` 与 ZIP 探测、DSL v3、分组统计与 `VecIndex` |
| **`trove-store`** | SQLite Schema v3、批量冲突合并、库外辅助账本、事务与撤销重做、原位索引、XMP 与复合资产归组 |
| **`trove-write`** | 三模写守卫、57 项领域动作、Export 2.0（含纯 Rust VP8L WebP）、虚拟与复合操作、归档读取 |
| **`trove-migrate`** | 64 KiB 流式 ZIP 引擎、`.eaglepack`/`.trovepack` 打包解包、APFS `clonefile` 迁移与 `trove` CLI |
| **`trove-ingest`** | 内嵌 9 端点回环采集服务、目录监视批导入、SSRF 防护与站点采集规则 |
| **`trove-ffi`** | 78 函数 C-ABI 导出、`ffi_guard`、Gemma BPE 分词器、`#78` 视口元数据批取与原地 MCP 入口 |
| **`trove-server`** | Axum 72 路由 HTTP v2 服务、64 KiB 流式 Range 响应、SSE 事件流与只读审片令牌 |
| **`trove-mcp`** | 模块化 MCP 2.0 引擎（19 只读 / 59 完整工具）、stdio 与 Streamable HTTP 传输、`NO_MCP` 隔离 |
| **`trove-bench`** | `.trovelib`、原位与 Eagle `.library` 的 20k–500k 性能与内存基准驱动 |

---

## 4. `Verify/` 探针入口（仅 `-DTROVE_VERIFY`）

| 入口 | 实现文件 | 验证范围 |
| --- | --- | --- |
| `--mcp` | `main.swift` | 提前截获参数并调用 `trove_mcp_run_stdio`，与生产应用共用 MCP 引擎 |
| `--e2e-suite --suite all\|core\|fast\|assets\|<name>` | `VerifyHooks.swift` + 14 个探针文件 | 覆盖 16 个套件、78 项端到端用例，涵盖三模存储、剪贴板、采集监视、57 Actions、媒体舞台、iCloud 同步与全资产分类 |
| `--scale-500k-stress [--items 500000]` | `Scale500kStressProbe.swift` | 50 万条 `.trovelib` 压力验证：V4 布局精度、零分配计数、增量重绑、视口批取、50k 向量检索、GPU 显存与 120 Hz 离屏帧时 |
| `--live-ui-test --day0` / `<lib>` | `LiveUITest.swift` | Day-0 欢迎引导或常规主窗 11 项实屏截图巡检、工具栏稳定性与闲置状态变更检查 |

---

## 5. 库外 `STATE_DIR` 目录布局

默认位于 `~/Library/Application Support/Trove/`，可通过环境变量 `TROVE_STATE_DIR` 覆盖。

| 子目录或文件 | 产生方 | 用途与备份策略 |
| --- | --- | --- |
| `inplace/<library_id>/`、`inplace_registry.json` | `trove-store` | 原位模式 SQLite 索引、库外附件与重连注册表（保留 Time Machine 备份） |
| `backups/`、`backups/conflict-archive/` | `trove-store` | Schema 升级热备与云冲突归档（保留备份） |
| `snapshots/<library_id>/` | `trove-write` | 用户热快照与恢复前自动回退备份（保留备份） |
| `locks/<library_id>.lock` | Native / `trove-write` | 跨进程排他 `flock` 写锁 |
| `phash/`、`watch-state/ledger.sqlite` | `trove-store` | 感知哈希 LRU 缓存与监视目录去重账本 |
| `thumbcache/{native,slow,waveforms,artboards}/` | Native (`Render` / `Core`) | L0 ASTC 图集、慢路径缩略图 LRU、声波峰值与画板缩略图（排除备份） |
| `models/`、`runtimes/`、`semantic/`、`facecache/`、`vision/` | Native (`AI`) / `trove-core` | CoreML 模型、外置运行时、向量索引、人脸聚类与视觉特征（排除备份） |
| `video-resume/`、`vault-folders/`、`moodboard_excerpts/`、`shelf-state/`、`sidebar-state/`、`video-bookmarks/` | Native (`Core` / `Views`) | 断点续播、`EagleLegacy` 私密目录映射与工作区状态（保留备份） |
| `extension/` | Native (`IngestManager`) | 从 `TroveExtension.zip` 解压出的浏览器扩展目录 |
| `watch-rules.json`、`ingest-*.{json,txt}`、`collect-rules.json`、`tmp/`、`logs/` | `trove-ingest` / Native | 监视规则、采集服务发现、原图规则与日志（`tmp/`、`logs/` 排除备份） |
| `m2-journal/`、`libindex/`、`v7_meta/`、`ocr/`、`library*.{json,txt}` | Native / Rust / Legacy | Legacy 撤销日志、缓存索引（`libindex/` 排除备份）与近期库历史 |
