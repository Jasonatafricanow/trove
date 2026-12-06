# Trove 系统架构与代码地图

Trove（当前版本 **`v0.9.0`**）以 **TroveMac Native（macOS 15+ Apple Silicon · Swift/Metal 154 生产文件 · 0 `AnyView` + Rust 11-Crate 119 文件 · 78 C-ABI）** 为主力架构，底层构建于 **正交三维全资产分类（8 大资产域 [`AssetDomain` 9 变体] × 4 载体形态 × 64 位能力特征，184 项扩展名真源）**、**原生三模存储（`.trovelib` SQLite Schema v3 托管包 + In-Place 原位无锁死索引 + Eagle `.library` 兼容，支持 P1–P7 复合资产与轻量虚拟载荷）**、**纯 Rust `mmap` 量化向量引擎（`VecIndex`）**、**独立视频模式与 14 路多模态检视舞台**、**原生双层 macOS iCloud Drive 同步**、**Touch ID 私密空间与 `⌘⇧H` 隐私遮罩**、**进程内原地 `--mcp` 统一 MCP 2.0 服务（19 只读 / 59 全量工具，零 `ureq` 依赖）** 与 **零 Python 9 端点采集/语义桥接/Watch/迁移/64 KiB 流式打包引擎** 之上；同时提供统一 `trove` CLI（10 子命令）、独立 Rust 服务（`trove-server` 72 路由 HTTP/SSE 与 `trove-mcp` MCP 2.0）及随应用内置打包的 Chromium MV3 采集扩展 v3（`extension/`，`TroveExtension.zip`，`shared.js` + 14 站声明式适配器 + 归档/色板/摘录 + 双语 `en`/`zh_CN`）。Legacy Python + Web + Electron（`src/`）保持在**维护冻结态**，全栈共同遵守库外 `STATE_DIR` 隔离与用户数据安全三条铁律。

---

## 1. TroveMac Native 全栈架构（v0.9.0）

```mermaid
flowchart TD
    subgraph SWIFT["native/TroveMac/Sources/TroveNative/ (Swift 154 文件 · 0 AnyView · 100% 纯 Apple 系统框架)"]
        APP["App/MainApp.swift (1 文件 · @main · 原地 --mcp · 多窗/菜单栏常驻/安全模式/快捷键/字体激活清理/Boss Key)"]
        VIEWS["Views/ (含 Stages/ · 14 路舞台 · 3区灯箱 · Liquid Glass 6标签设置 · 8 WorkspaceLens)"]
        CORE_S["Core/ (36 文件 · BoundedLRUCache O(1) · AssetTaxonomy/WorkspaceLens · VideoCollectorServices/OutboundExporter/ResumeStore/WaveformExtractor · AudioHoverPreviewController/WaveformStore/AmbientAudioEngine · PrivacyVaultController · AppLifecycleServices · iCloud服务与FilePresenter · AppState+LibrarySummarySnapshot)"]
        RENDER["Render/ (23 文件 · RenderColorSpace · MetalWallHostView 直传V4 f64 · P3 L0 ASTC v3+L1+HDR L2 · VideoFilmstripCache<=64MiB · VideoSkimCache · MetalMediaStageView · LutWallRenderer · FontLiveWallCache · SVGSanitizer · ZipEmbeddedDecoder)"]
        AI_S["AI/ (14 文件 · TroveBackgroundScheduler.runAdaptiveBatch 统一5队列 · AIModelManager Range续传+.runtime · SigLIP 2+多视角3D/PBR/HDRI池化+VecIndex · AudioIntelligence · AuraFace · SmartCulling · LocalVLMHub)"]
        BRIDGE["Bridge/ (3 文件 · TroveFFIHandles+FFIJSON+TrackedFFIPointer+#78 card_meta_slab · TroveIngestBridge · TroveLayoutHandle直读C字段)"]
        APP --> VIEWS
        VIEWS --> CORE_S
        VIEWS --> RENDER
        CORE_S --> BRIDGE
        CORE_S --> AI_S
        RENDER --> BRIDGE
        AI_S --> BRIDGE
    end

    BRIDGE -->|"进程内 78 函数 C-ABI (CTroveFFI / libtrove_ffi.a 20.68 MiB · 混合 z/s Fat LTO)"| FFI

    subgraph RUST["trove-rs/crates/ (Rust 11-crate Workspace · 119 文件 · 255 单测 · v0.9.0)"]
        FFI["trove-ffi (12 文件 · 78 C-ABI · ffi_util.rs · ffi_guard unwind · 薄layout胶水 · TGEM2 u32驻留BPE · 流式#78 card_meta_slab bit6 · VecIndex零槽位复用 · 原地MCP/语义桥接/Vault过滤)"]
        TINGEST["trove-ingest (7 文件 · 内嵌9端点Loopback+零分配HTML清洗+net_guard · Vault隔离 · 0600 runtime发现 · 单一FSEventStream/import_stable_watch_batch · 统一ImportProgressTracker · SSRF钉扎)"]
        TMIG["trove-migrate (9 文件 · zip_io.rs统一64KiB流式flate2+crc32fast · Eagle APFS clonefile迁移 · .eaglepack/.trovepack · dir/eagle反锁死导出 · 统一 trove 10子命令CLI)"]
        TSTORE["trove-store (11 文件 · SQLite Schema v3 · conflict_merge.rs批量冲突合并 · aux_db.rs SQLite phash/watch账本 · VACUUM INTO热备 · 统一FTS5重建 · 2-row DP忽略匹配 · WAL/Sync-Safe · In-Place零污染 · 真Undo/Redo)"]
        TCORE["trove-core (34 文件 · opt-level=s · 424B ItemRecord · layout.rs统一LayoutSink V3/V4 · meta_probe/ 14子模块 · imageio.rs · net_guard.rs · nfo_probe.rs · video.rs · zip_probe · DSL v3+O(1) count_only · group.rs 13维BucketAcc · VecIndex mmap RRF/near_duplicates)"]
        TWRITE["trove-write (21 文件 · 三模守卫 · 57 Actions · 统一with_locked_writable_store覆盖store/virtual/compound_ops · Export 2.0 ImageIO+VP8L WebP · SQLite事务与Legacy Journal)"]
        TCOND["trove-conditions (4 文件 · opt-level=s · 70项const fn PropDef · 扁平PredNode AST无双重虚派发 · uses_watch_stats门控)"]
        TTYPES["trove-types (2 文件 · opt-level=s · taxonomy.rs 9变体8域x4载体x64位Traits · KNOWN_EXT_TABLE 0..=183 · ext_to_mime · 可执行黑名单 · OKLab/cbrt Lab)"]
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
        SRV["trove-server (4 文件 · Axum 72路由 HTTP v2 · 64KiB FileRangeStream · 只读/dry-run无锁post_action · SSE /api/events · Token & --review-token)"] --> TCORE
        SRV --> TWRITE
        SRV --> TINGEST
        MCP["trove-mcp (13 文件 · 零ureq依赖 · 模块化schema/privacy/tools_read/tools_write/resources/cli · OnceLock派生查表 · 19 RO/59 RW · 12受限封堵 · NO_MCP零泄漏)"] --> TCORE
        MCP --> TWRITE
        MCP --> TSTORE
        BENCH["trove-bench (1 文件 · eagle / trovelib --realistic / inplace 20k-500k压测与RSS采集)"] --> TCORE
        BENCH --> TSTORE
        BENCH --> TWRITE
    end

    EXT["Chromium MV3 扩展 v3 (extension/ + 内置 TroveExtension.zip 94.64 KiB · shared.js + T.defineSiteAdapter 14站 + archive/palette/select)"] -->|"127.0.0.1:8770..=8779 零Python直连 + X-Trove-Token"| TINGEST

    TSTORE -->|"托管包权威SQLite v3 + 256分桶media"| TRV[".trovelib 托管包"]
    TSTORE -->|"100%零私有文件污染 · state_attachments库外存储"| INP["用户本地原位目录 (In-Place)"]
    TCORE -->|"兼容读写"| LIB["Eagle .library (Legacy 兼容)"]
    TSTORE -->|"inplace/catalog.sqlite · phash/*.sqlite · watch-state/ledger.sqlite"| STATE["STATE_DIR (库外派生目录)"]
    CORE_S -->|"thumbcache/{native,slow,waveforms,artboards} · video-resume · vault-folders · extension · runtimes · models · semantic · backups"| STATE
    TWRITE -->|"locks/*.lock · m2-journal/ · snapshots/"| STATE
    TINGEST -->|"collect-rules.json · ingest-runtime.json · tmp/"| STATE
    LEGACY["Legacy Python + Web + Electron (src/ · 维护冻结态)"] -.->|"共享 .library 与 STATE_DIR 约定"| LIB
```

### 1.1 原生三模存储、Schema v3、批量冲突合并与流式打包（`trove-store`、`trove-write`、`trove-migrate`）

Trove 原生支持三类库模式（`LibraryMode::{ManagedV1, InPlace, EagleLegacy}`）与四类资产载体（`Atomic` / `Compound` / `Virtual` / `Reference`）：

1. **Managed `.trovelib` 托管包（SQLite Schema v3，`PRAGMA user_version = 3; STRICT`）**：
   ```text
   MyAssets.trovelib/
   ├── manifest.json                     # format_version=3, library_id("trv_<uuidv7>"), mode="managed", name, created_at_ms
   ├── catalog.sqlite                    # STRICT Schema v3: assets(+8分类列) + 6新表(members/suppressions/payloads/domain_meta/text_content/links) + audio_waveforms + workflow_kv + 真Undo/Redo
   ├── media/<shard2>/<id>__<stem>.<ext> # 256 均匀分桶 (00..ff)，复合伴生成员按 <parent>__m<ord>__<stem> 落桶
   ├── attachments/                      # 自定义封面 / 无原文件附件 / iCloud 软租约 (sync-leases/)
   └── .stignore                         # Syncthing 忽略规则 (*.sqlite-shm, *.tmp)
   ```
   - **零损 Schema `v1/v2 → v3` 升级**：升级前强制执行 `VACUUM INTO` 向库外 `STATE_DIR/backups/` 写热备份并校验非空，单事务幂等扩充 `assets` 8 列与 6 张 `STRICT` 新表；冲突只读态放行 `1..=3` 且严格零写入。
   - **批量冲突化解与统一 FTS5 重建（`conflict_merge.rs` + `schema.rs`）**：将云同步冲突合并独立至 `trove-store/src/conflict_merge.rs`，以单次 `assets` 查询、`prepare_cached`、`ON CONFLICT DO UPDATE` 与表驱动子表合并彻底消除 N+1 动态 SQL，并统一所有 5 处 FTS5 重建为单一 `FTS5_V3_INSERT_SELECT_SQL` + `rebuild_fts_in_tx()`；`read.rs::load_asset_deltas_by_ids` 在大批量路径直接从主 `assets` SELECT 读取 `v3_ext` 并按 `chunks(500)` 批读 `domain_meta`/`payloads`，消除 3×N 热点查询。
   - **统一事务、锁守卫与库外辅助 SQLite**：`tx.rs` 通过 `Store::run_tx` / `run_undo_tx` 统一 40 处事务与冲突守卫；`trove-write` 通过 `with_locked_writable_store` 在 `store_ops`、`virtual_ops` 与 `compound_ops` 全写路径强制 `ensure_writable_for_lib` + 排他 `flock`；`workflow_kv` 承载零 `undo_log` 污染的 `watch_stats`/`vault_folders`/`video_bookmarks`；`trove-store/src/aux_db.rs` 提供库外 SQLite LRU 账本 `PhashCacheDb`（`STATE_DIR/phash/<library_id>.sqlite`）与 `WatchLedgerDb`（`STATE_DIR/watch-state/ledger.sqlite`）。
   - **连接 PRAGMA 契约**：WAL 连接强设 `journal_mode=WAL; synchronous=NORMAL; fullfsync=OFF; checkpoint_fullfsync=OFF; busy_timeout=5000; foreign_keys=ON;`（Sync-Safe 用 `journal_mode=DELETE`）；切库与退出前执行 `wal_checkpoint(TRUNCATE)`。
2. **In-Place 原位无锁死文件夹模式（`trove-store/src/inplace.rs`）**：
   - 100% 零目录污染（索引与 `state_attachments/` 均存于库外 `STATE_DIR/inplace/<library_id>/`），支持多根表 `in_place_roots`、预编译 2-row DP `CompiledIgnoreGlobs`（ASCII `< 256 B` 零堆分配）、物理目录只读投影 + 虚拟合集共存、三级移动/改名追踪（L1 `(fs_dev, fs_ino)` → L2 8KB 前缀摘要 → L3 缺失/离线只读预览）与批量事务级 `.xmp` Sidecar 双向同步（`xmp.sync`）。
3. **统一 64 KiB 流式 ZIP 引擎与开放迁移（`trove-migrate/src/zip_io.rs` & `trove` CLI）**：
   - `zip_io.rs` 以 `flate2` + `crc32fast` 统一 `.eaglepack` 与 `.trovepack` 读写，恒定 64 KiB 内存流式解压、统一 ZIP64 `checked_add` 边界与 fail-closed 路径穿越 + Unix/Darwin（`ver_made_by>>8 ∈ {3, 19}`）symlink 拦截（同时允许合法 macOS 冒号文件名）；
   - 支持 Eagle `.library` → `.trovelib` APFS `clonefile(2)` 零占盘迁移（`trovepack --merge` 亦走 `CloneFile` CoW）与 `trove export --format dir|eagle` 反锁死导出（虚拟载荷委托 `trove_write::virtual_ops::materialize_payload_to_dir` 1:1 还原开放文件）。

### 1.2 500k 渲染、V4 布局、视频模式、三区灯箱与 Liquid Glass 界面

1. **V4 `f64` 布局核心与 120Hz 零转换渲染**：
   - 纯 Rust 500k 布局与空间查询核心位于 **`trove-core/src/layout.rs`**（编译于 `opt-level = "s"`，热入口标 `#[inline(never)]` 防止 Fat LTO 内联回 `opt-level = "z"` 的 `trove-ffi` 胶水层），以零成本单态化 `#[inline(always)] trait LayoutSink` 统一 V3（52 B `f32`）与 V4（72 B `f64`）全部 7 种布局模式（含 `mode=7` 视频 5 帧胶片条带与 `lens_flags`）；
   - Swift `TroveLayoutHandle` 直接读取 C 字段 `domain_repr` / `grammar_compound` / `traits_lo8`（零 `withUnsafeBytes` 拷贝），`MetalWallHostView+Rendering` 直传 `TroveCardRectV4` 消除 V4→V3→V4 双转换、以 `emitShapedQuads` 消除 14 处重复文字排版、复用 `MTLRenderPassDescriptor` 并以统一 O(1) 双向链表 **`Core/BoundedLRUCache.swift`** 取代 7 处手写缓存（根除主线程排序卡顿与波形峰值泄漏）；
   - `trove_lib_delta_since_rev` 驱动 `MediaDecodePipeline.rebindDelta` 实现 **`0.005 ms`** O(Δ) 重绑；`trove_items_captions_slab`（**`0.002 ms`**）与流式零中间字符串 **`#78 trove_items_card_meta_slab`**（**`0.047 ms`**，含 bit 6 `videoSummary`）单次视口批取富卡片摘要。
2. **全链路 Display P3（`Render/RenderColorSpace.swift`）、分页 GPU 治理与懒编译 HDR/EDR**：
   - 12 个解码/渲染文件共享 `RenderColorSpace.displayP3` + `makeP3BGRAContext`；L0 128px Display P3 ASTC 8×8 v3（`<= 512 MiB`）+ L1 256px 数组池 + L2 惰性分段 `MTLHeap`（最高 `256 MiB`），支持 10-bit/HDR Gain Map 与 `contentHeadroom > 1.01` 解码至 `.rgba16Float` Extended Linear Display P3，切换前强制 `drainInFlightFrames()`；`MetalWallShaders.swift` 保持 `CardInstance` 128 B 与 `kMetalWallShaderSource` 锚点，并通过 MSL `inline` 辅助函数去重片元着色的 SDF/合成前导。
3. **独立视频模式（Video Mode）与音频悬停试听**：
   - **视频审片透镜（`WorkspaceLens.videoWall` + `VideoLensTopBarView`）**：网格与 `mode=7` 5 帧胶片条带切换；`VideoFilmstripCache`（`<= 64 MiB` P3 `MTLTexture` LRU）驱动墙面快览；`VideoContactPeekSheet` 提供 16 帧接触表（墙面与列表右键直达）；
   - **深度探测与 `.nfo` 侧车**：`trove-core/src/meta_probe/isobmff.rs` 与 `video.rs` 共享统一 ISOBMFF 引擎，完整解析 MP4/MOV/MKV/WebM/AVI 的 `stts` CFR/VFR FPS、编解码、位深、码率、真实 `has_audio`、Alpha/`VFX_OVERLAY`、`tmcd`、`tkhd` 旋转、ISO-6709 GPS、Log、C2PA 与 AI Video Prompt；`trove-core/src/nfo_probe.rs`（只读、禁 `<!DOCTYPE`/`<!ENTITY>` 防 XXE、`<= 256 KiB`、`movie.nfo <= 2` 视频护栏）解析 Kodi/Jellyfin/Emby/Plex `.nfo` 并接入 FTS5/DSL；
   - **专业视频舞台、同步对比与原生导出**：`MotionVideoStageView`（复用 `LUT3DAsset` 1D/3D LUT）+ `VideoStageTimelineView` + `VideoStageDrawersView` 集成 EDR HDR、波形（`VideoWaveformExtractor` 统一 `AVAssetReader`+`vDSP`）、标记、转写与 2k LRU 断点续播（`VideoResumeStore`）；`SyncedVideoCompareController` 支持 2-Up / 卷帘 / 洋葱皮 / 4-Up 同步对比；`VideoOutboundExporter` 纯原生导出无损裁剪/GIF/接触表/FCPXML/EDL/CSV/截帧；`AudioHoverPreviewController` 提供墙面零卡顿音频悬停试听。
4. **零 `AnyView` 三区灯箱（14 路舞台）与 Liquid Glass 设置**：
   - `Views/` 全面清零 `AnyView`（**115 → 0**），`LightboxOverlayView` 采用 `Top HUD（锁定 40pt） | Pure Media Stage | Unified Bottom Dock` 三区 VStack 零遮挡布局路由 **14** 个 `InspectionStageKind`，辅以 `Views/Stages/StageSharedPrimitives.swift`（含防溢出 `BinaryCursor`）、`DesignAtomParsers.swift`、`BookSpreadEngines.swift`、`Spatial3DMetalRenderers.swift` 与 `Views/InspectorDomainSections.swift`；
   - `TroveSettingsView` 采用 `NavigationSplitView` 6 分区侧栏（`general` / `browsing` / `intelligence` / `ingest` / `mcp` / `sync`）+ 实时搜索过滤，支持 Space / Enter / 双击独立预览动作配置（`AssetOpenAction`）；`AppState` 通过 `LibrarySummarySnapshot` 将 `applySummaryDict` 35 次 `@Published` 脉冲合并为 1 次，且全仓严守纯 CLT `ObservableObject`（0 `@Observable`）。

### 1.3 全模态端侧 AI、纯 Rust `VecIndex` 与统一热控调度

1. **纯 Rust `mmap` 量化向量引擎（`trove-core/src/vec_index.rs`）与 `u32` 驻留分词器（`trove-ffi/src/tokenizer.rs`）**：
   - `VecIndex` 采用 1-bit 二值 Hamming 分块有界 top-k 粗排 + `mmap` INT8 余弦精排、`crc32fast::hash` WAL 校验与 256 KiB `BufWriter` 压缩；零槽位复用 `trove_vec_search_scoped_rrf` 支持 `get_vector` 与 `near_duplicates`（`<= 65,536` 精确全对 + `> 65k` 24 表 LSH + 并查集，`allowed_uids` 零泄漏）；
   - `GemmaTokenizer` 使用 `u32` 驻留符号表（`HashMap<(u32, u32), (u32, u32)>` + `Vec<u32>` 原地合并，`TGEM2` 有界二进制缓存）消除 O(L²) 字符串分配。
2. **统一后台热控批量调度与离线模型治理**：
   - `TroveBackgroundScheduler.runAdaptiveBatch` 统一驱动全部 5 个 AI 队列（`VisionIntelligence` ×2、`FaceRecognitionEngine`、`SmartCullingEngine`、`SemanticSearchEngine`），实时响应 `thermalState`、低电量、Safe Mode 与 120Hz 交互并动态让路；
   - `AIModelManager` 支持代理优先快速失败、HTTP Range 断点续传、SHA-256 校验与外置运行时（`STATE_DIR/runtimes/`）；`AudioIntelligence` 强制端侧 `SoundAnalysis`/`Speech`；`LocalVLMHub` 对接本地 Ollama / LM Studio / `mlx-vlm`（严格 loopback 防重定向）。

### 1.4 进程内 9 端点采集、扩展 v3、模块化 MCP 2.0 与 HTTP v2

- **跨 Crate 统一网络安全守卫（`trove-core/src/net_guard.rs`）**：纯 std 零新增依赖统一 `ct_eq`、loopback `Host` 白名单、`OriginPolicy`（`LOOPBACK_WITH_EXTENSIONS` / `MCP_STRICT` / `SERVER_STRICT`）与 `percent_decode`，供 `trove-ingest`、`trove-mcp` 与 `trove-server` 共用。
- **内嵌 9 端点 Loopback 服务（`trove-ingest/src/http_loopback.rs`）**：运行在 `libtrove_ffi.a` 进程内（`127.0.0.1:8770..=8779`，多窗口单端口协调），暴露 `GET /api/{health,library,folders,tags}` 与 `POST /api/{collect,collect/check,collect/upload,collect/asset,ai/semantic-search}`，写入 `0o600` `ingest-runtime.json`；固定 8 线程 + `SlotGuard`（collect=2 / semantic=4）、零 CORS、`find_ascii_ci` O(N) 零分配 HTML 清洗、`Cow<[u8]>` Base64 解码、IP 钉扎防 SSRF、全接口 Private Vault 锁定态零泄漏过滤、`annotation` 透传以及 4 / 6 / 24 MiB（16 MiB 原始）分级请求体上限；`watch.rs` 统一 `SettlingState` 与 `import_stable_watch_batch`（`trove-ffi` 与 `trove-server` 共用）。
- **Chromium MV3 扩展 v3（`extension/` + `TroveExtension.zip` `94.64 KiB`）**：由 `shared.js` + `util.js`（`T.defineSiteAdapter` 声明式工厂 & `T.startRectOverlay`）驱动 **14** 个精简站点适配器（`sites/*.js`），`background.js` 统一 `dispatchWithOfflineFallback` 与 `BoundedStorageQueue`，内置打包随 `TroveNative.app` 自动解压至 `STATE_DIR/extension/`。
- **模块化统一 MCP 2.0（`trove-mcp/src/{lib,schema,privacy,tools_read,tools_write,resources,cli}.rs`）**：保持零 `ureq` / 零 `trove-ingest` 依赖、`OnceLock` 缓存派生写工具查表、**19 只读 / 59 全量工具**、**15 项**受限动作封堵、3 资源 + 5 模板 + 3 Prompts、stdio + 纯标准库 Streamable HTTP（含 8 KiB 请求行上限、5s 超时与 8 并发上限）、`PRAGMA data_version` 增量同步及全表面 fail-closed `NO_MCP` 零泄漏隔离。
- **独立 `trove-server` v2（72 路由）**：Axum 0.8 + Tokio HTTP/SSE 引擎（36 GET + 36 POST），64 KiB 恒定内存异步 `FileRangeStream` 流式响应 `/file/{id}`（支持 `200`/`206`/`416`/`HEAD`），`post_action` 在 `dry || !needs_write` 下免持 `write_mutex`，强制 `host_allowed_for(None) == false` 并支持 `--token` 与只读 `--review-token`。

### 1.5 原生 macOS iCloud Drive 双层同步（Tier 1 零描述文件 + Tier 2 可选签名）

1. **双层能力边界（`ICloudEntitlements` / `ICloudKVSBridge`）**：Tier 1（默认空 `tools/entitlements.plist`，零 AMFI `SIGKILL`）原生支持 `iCloud Drive/Trove` 自动创建、自动 `Sync-Safe`（`DELETE`）、`NSFileCoordinator` / `NSFilePresenter`、按需水合与 fail-closed 副本释放、Local ↔ iCloud 三步原子迁移、90s 多 Mac 软租约、`NSFileVersion` + 云冲突统一化解与便携偏好导入导出；Tier 2 仅在显式提供 `TROVE_CODESIGN_IDENTITY` + `TROVE_PROVISIONING_PROFILE`（由 `build_native_mac_app.sh --apply-icloud-profile` 统一注入 `tools/entitlements.icloud.plist`）时解锁 `NSUbiquitousKeyValueStore` 与 CloudKit。
2. **零槽位 FFI 协同（严守 `78/78` C-ABI）**：复用 `trove_lib_workflow_{get,mutate}_json` 的 `sync_status`、`sync_dataless_stats` 与 `sync.{suspend_store,resume_store,reopen_if_replaced,set_device_info}`；`<1 µs` `lstat` `SF_DATALESS` 6 道门控贯穿全管线防下载风暴；`ReadOnlyReason` 6 类动态只读原因统一走 `appState.readOnlyReasonMessage`。
3. **`STATE_DIR` 智能 Time Machine 排除**：启动期自动为可再生缓存子目录（`thumbcache`/`models`/`libindex`/`semantic`/`facecache`/`vision`/`tmp`/`logs`）设 `isExcludedFromBackup = true`，保留 `backups/`、`inplace/`、`v7_meta/`、`vault-folders/`、`video-resume/` 等用户珍贵状态。

### 1.6 私密空间、隐私遮罩与应用生命周期（`PrivacyVaultController` & `AppLifecycleServices`）

- **Touch ID / 密码私密空间与 Boss Key**：`.trovelib` / `In-Place` 存 SQLite `workflow_kv`（`vault_folders`），`EagleLegacy` 严格存库外 `STATE_DIR/vault-folders/<library_key>.json`（`.library` 零污染）；开库默认锁定，支持休眠/锁屏/空闲自动重锁与 `⌘⇧L` 手动上锁；锁定态跨 QuickJump、`trove://`、灯箱/对比/查重/列表、`VecIndex` `allowedUids` 与 Loopback HTTP 全链路 fail-closed 隔离；`⌘⇧H` 全局隐私遮罩同步覆盖主窗、独立舞台与悬浮情绪板并静音暂停播放。
- **应用生命周期（`AppLifecycleServices.swift`）**：集成 macOS 15+ `SMAppService.mainApp` 登录启动、`appcast.json` 应用内更新检查、`trove://` 深度链接路由与 `.trovelib`/`.library`/`.trovepack`/`.eaglepack` Finder 双击接管。

---

## 2. C-ABI 78 函数分层契约（`trove-ffi`）

`trove-rs/crates/trove-ffi/include/trove_ffi.h` 保持向后兼容，精确导出 **78** 个 `extern "C"` 函数（严格命中 `67..=78` 预算上限，当前剩余 0 槽位；全部经 `ffi_util.rs` 的 `ffi_guard` / `ffi_guard_else` 在 `panic="unwind"` 下隔离 panic 并写入线程局部 `trove_last_error_json`）：

| 分层 | 函数数 | 所属文件 | 核心职责 |
| --- | :---: | --- | --- |
| **基础核心（M0）** | 39 | `lib.rs`, `query_ffi.rs`, `layout.rs`（薄胶水→`trove-core/src/layout.rs`）, `write_ffi.rs`, `ai_ffi.rs` | 库生命周期、OCR/人物覆盖层、OKLab 相似色、`u32` 驻留 Gemma BPE 分词、V2 查询（含 `sort="__count_only__"` O(1)/零分配快路径）/分面、V3 批量与阶梯布局（52 B 镜像分类位段）、整库 ID Blob、条目详情、写事务/Undo/57 Action 与 Finder 定位 |
| **内嵌采集与流式导入（M1）** | +15 | `ingest_ffi.rs`, `lib.rs` | `TroveIngestRuntime` 创建/绑库/HTTP 启停/Token/状态/直链采集（统一 `build_folder_tree_json(..., filter_vault)`）、`trove_watch_{configure_json,scan_now}`、`TroveImportJob` 流式导入/取消/轮询与 `trove_lib_last_self_write_ms` |
| **`.trovelib` 生命周期与迁移（M2）** | +9 | `store_ffi.rs` | `trove_lib_{create_managed,probe,history_state}_json`、`trove_redo_json`、`trove_lib_checkpoint` 与异步轮询句柄 `trove_migrate_eagle_start`、`trove_migrate_{poll_json,cancel,free}` |
| **In-Place 原位与工作流入库（M3）** | +4 | `store_ffi.rs` | `trove_lib_open_inplace`、`trove_lib_reconcile_paths_json`、`trove_lib_workflow_{get,mutate}_json`（承载 iCloud 零槽位同步、`watch_stats`/`vault_folders`/`video_bookmarks`、`taxonomy`/`font_families`/`font.set_activated` 与 `archive_entries:*`） |
| **500k V4 布局 / Delta / 诊断 / 向量** | +8 | `layout.rs`, `lib.rs`, `vec_ffi.rs` | `trove_layout_compute_v4`（`TroveCardRectV4` 72 B `f64` Y + 分类位段 + `mode=7` 胶片条带 + `lens_flags`）、`trove_lib_delta_since_rev`、`trove_items_captions_slab`、`trove_last_error_json`、`trove_vec_{open,free,upsert_batch,search_scoped_rrf}`（零槽位复用 `get_vector` & `near_duplicates`） |
| **原地 MCP & 本地语义桥接** | +2 | `mcp_ffi.rs` | `trove_mcp_run_stdio`（原地零 GUI MCP 2.0 入口）、`trove_ingest_set_semantic_bridge`（注册/排空注销 `TroveSemanticBridgeCallback`） |
| **全资产混合卡片视口批量 Slab（#78）** | +1 | `lib.rs` | **`trove_items_card_meta_slab`**（单次视口流式批取复合包/文本/色板/音频/字体/归档及 bit 6 `videoSummary`，纯位图卡 0 字节切片，`P50 = 0.047 ms`） |
| **总计** | **78** | `include/trove_ffi.h` | 构建期由 `tools/build_native_mac_app.sh` 自动同步至 `Sources/CTroveFFI/include/` |

---

## 3. AI 可导航代码地图（Codebase Map）

### 3.1 TroveMac Native Swift 层（`native/TroveMac/`，生产 **144** 文件 / `179,296` LOC；Verify **18** 文件 / `14,854` LOC）

| 目录 / 目标 | 文件数 / LOC | 职责与核心文件 |
| --- | :---: | --- |
| `Sources/TroveNative/App/` | 1 / `1,041` | `MainApp.swift`：`#if !TROVE_VERIFY @main TroveNativeEntryPoint`（早截获 `--mcp`）与 `TroveAppDelegate`（多窗口、菜单栏常驻、安全模式、快捷键、独立舞台 Boss Key、字体激活清理） |
| `Sources/TroveNative/Bridge/` | 3 / `3,232` | `TroveFFIHandles.swift`（统一 `FFIJSON` 编解码、双键访问器、`FFIJSON.mapIdBlob`、`#78 itemsCardMetaSlab`、`VecIndex` 零槽位模式）；`TroveIngestBridge.swift`（泛型 `TrackedFFIPointer` 排空守卫）；`TroveLayoutHandle.swift`（V4 72 B / V3 52 B 直接 C 字段读取） |
| `Sources/TroveNative/Core/` | 36 / `36,008` | **`BoundedLRUCache.swift`**（O(1) 双向链表统一 7 处缓存）、`AssetTaxonomy.swift`（9 变体 8 域 × 4 载体 × 64 位 Traits + 184 扩展名真源）、`WorkspaceLens.swift`（8 透镜含 `videoWall`）、`VideoCollectorServices.swift`、`VideoOutboundExporter.swift`、`VideoResumeStore.swift`、`VideoWaveformExtractor.swift`、`AudioHoverPreviewController.swift`、`AudioWaveformStore.swift`、`AmbientAudioEngine.swift`、`PrivacyVaultController.swift`、`AppLifecycleServices.swift`、`FontActivationService.swift`、`ICloud{PlatformService,FilePresenter,Entitlements,KVSBridge}.swift`、`IngestManager.swift`（含 `TroveExtension.zip` 解压）、`LibraryModels.swift`（`MediaKind.model3d=8`、`SettingsTab` 6 标签）、`AppState*.swift`（`LibrarySummarySnapshot` 单脉冲更新 + 统一串行写管线覆盖虚拟/复合写）等 |
| `Sources/TroveNative/AI/` | 14 / `15,089` | `TroveBackgroundScheduler.swift`（`runAdaptiveBatch` 统一 5 处热控 AI 队列）、`BackgroundAIQueue.swift`、`AIModelManager.swift`（Range 续传 + `.runtime` 外置）、`AICoreMLSupport.swift`（3D/PBR/HDRI 多视角池化）、`SemanticCoreMLRuntime.swift`、`SemanticSearchEngine.swift`、`AudioIntelligence.swift`、`Face*`、`VisionIntelligence.swift`、`FeaturePrintBinaryStore.swift`、`SmartCullingEngine.swift`、`LocalVLMHub.swift` |
| `Sources/TroveNative/Render/` | 23 / `27,985` | **`RenderColorSpace.swift`**（统一 Display P3 / BGRA 上下文）、`VideoFilmstripCache.swift`（`mode=7` `<=64 MiB` LRU）、`VideoSkimCache.swift`、`SVGSanitizer.swift`、`ZipEmbeddedDecoder.swift`、`FontLiveWallCache.swift`、`LutWallRenderer.swift`（1D/3D LUT）、`MetalWallHostView*.swift`（直传 V4、单次 `emitShapedQuads`、复用 `MTLRenderPassDescriptor`）、`MetalWallRenderer.swift`、`MetalWallShaders.swift`（`CardInstance` 128 B + `kMetalWallShaderSource` + MSL `inline` 辅助）、`MetalMediaStageView.swift`、`GlbModelLoader.swift`、`WallZoomMath.swift`、`WallGpuTextAtlas.swift`、`AtlasTileRasterizer.swift`、`L0AstcAtlasStore.swift`、`L1PageArrayPool.swift`、`MediaImageDecoder.swift`、`MediaDecodePipeline*.swift` |
| `Sources/TroveNative/Views/`（顶层） | 46 / `67,306` | **0 `AnyView`** + 聚焦 `Equatable` 叶子视图：3 区 `LightboxOverlayView`、Liquid Glass `TroveSettingsView`、**`InspectorDomainSections.swift`**（拆分自 `InspectorView`）、`VideoLensTopBarView`、`VideoContactPeekSheet`、`SyncedVideoCompareController`、`AudioWaveformStripHostView`、`AmbientAudioDockView`、`FontLensTopBarView`、`LUTLensTopBarView`、`ICloud*`、`SyncConflictResolveSheet`、`MoodboardCanvasView`、`FloatingMoodboardWindow`、`MCPSettingsSection`、`QuickJumpOverlay`、`CompareSurveyView`、`SidebarView`、`ContentView`、`FilterGlassBarView` 等 |
| `Sources/TroveNative/Views/Stages/` | 21 | 路由 **14** `InspectionStageKind`：**`StageSharedPrimitives.swift`**（统一舞台玻璃/徽章/QuickLook/键盘监听/Metal 宿主与防溢出 `BinaryCursor`）、**`DesignAtomParsers.swift`**、**`BookSpreadEngines.swift`**、**`Spatial3DMetalRenderers.swift`**、`InspectionStageRegistry`、`SVGOutboundExporter`、`DesignArtboardStripView`、`FontFamilyStageView`、`AudioStudioStageView`、`MotionVideoStageView`、`VideoStageDrawersView`、`VideoStageTimelineView`、`SandboxedWebStageView`、`Spatial3DMaterialStageView`、`LUTGradeStageView`、`MetalShaderSandboxView`、`DesignAtomStageView`、`TypographicPromptStageView`、`CodeSandboxStageView`、`BookSpreadStageView`、`ArchiveBrowserStageView` |
| `Resources/` | 2 `.lproj` | `en.lproj/Localizable.strings`（**5,556** 键）与 `zh-Hans.lproj/Localizable.strings`（**5,556** 键，1:1 对齐），构建时经 `plutil -convert binary1` 打包 |
| `Sources/CTroveFFI/` | 3 | `include/trove_ffi.h`（78 函数）、`include/module.modulemap`、`shim.c` |
| `Verify/`（**仅 `-DTROVE_VERIFY`**） | 18+ | 统一 `E2EProbeUtil.runCase` 探针框架 + Range 增强 `VerifyLoopbackHTTPServer`，覆盖 16 套件 78 项 E2E、500k 压测、Day-0 UI 与 `--mcp`（0 符号进生产包） |

### 3.2 Rust Workspace（`trove-rs/crates/`，**11** Crates · **119** `.rs` 文件 · **255** 单测）

> Release 编译策略（`trove-rs/Cargo.toml`）：全仓默认 `opt-level = "z"`, `lto = "fat"`, `codegen-units = 1`, `strip = "symbols"`, `panic = "unwind"`；热路径 Crate（**`trove-types`、`trove-conditions`、`trove-core`**）覆盖为 **`opt-level = "s"`**，并在 `trove-core/src/{layout,query}.rs` 热入口维持 `#[inline(never)]` 防 LTO 退化。

| Crate | 文件 / LOC / 测试 | 核心模块与职责 |
| --- | :---: | --- |
| **`trove-types`** (`opt-level="s"`) | 2 / `2,148` / 9 | `lib.rs`, `taxonomy.rs`：9 变体 8 域 × 4 载体 × 64 位 Traits、`KNOWN_EXT_TABLE`（**184** 项 `0..=183`，`0..=97` 冻结）、`ext_to_mime`、可执行黑名单、OKLab LUT 与 `cbrt()` Lab |
| **`trove-conditions`** (`opt-level="s"`) | 4 / `2,710` / 7 | `lib.rs`, `spec.rs`, `validate.rs`, `eval.rs`：**70** 项 `const fn PropDef` 属性、扁平 `enum PredNode` AST（零双重虚派发）、预编译 `AspectTarget`、零分配匹配与 `uses_watch_stats()` 门控 |
| **`trove-core`** (`opt-level="s"`) | 34 / `36,128` / 55 | `record.rs`（`424 B` 冻结）、`layout.rs`（统一 `LayoutSink` V3/V4 + `mode=7` + `#[inline(never)]`）、**`meta_probe/{mod,io,exif_tiff,isobmff,image,ai,design,font,audio,spatial_3d,doc_text,creative_tools,v3,tests}.rs`**（14 子模块，基于 `flate2` 解压与共享 ISOBMFF，保留 `meta_probe_p34.rs` 兼容导出）、**`imageio.rs`**（统一安全 ImageIO FFI 与 BMP 解码）、**`net_guard.rs`**（纯 std 统一 loopback 安全守卫）、`nfo_probe.rs`（XXE 免疫 `.nfo`）、`video.rs`、`zip_probe.rs`、`query.rs`（DSL v3 + O(1) `count_only` + FTS5/OCR/短词兜底）、`group.rs`（13 维 `BucketAcc`）、`vec_index.rs`（`crc32fast` + 256 KiB `BufWriter` + 分块有界 top-k）、`library.rs`、`asset.rs`、`phash.rs`、`dup.rs`、`overlays.rs`、`cache.rs`、`platform.rs`、`test_support.rs` |
| **`trove-store`** | 11 / `29,739` / 34 | `lib.rs`, `schema.rs`（统一 `rebuild_fts_in_tx`）, **`conflict_merge.rs`**（批量冲突化解）, **`aux_db.rs`**（SQLite LRU `PhashCacheDb` & `WatchLedgerDb`）, `read.rs`（批量 `chunks(500)` delta 无 3×N）, `tx.rs`（`run_tx`/`run_undo_tx` + `workflow_kv` CRUD）, `undo.rs`, `inplace.rs`（2-row DP `CompiledIgnoreGlobs`）, `xmp.rs`, `compound.rs`, `compound_reconcile.rs` |
| **`trove-write`** | 21 / `18,163` / 16 | `store_ops.rs`, `virtual_ops.rs`, `compound_ops.rs`（统一 `with_locked_writable_store` 全路径 `flock` + 写守卫）, `archive_ops.rs`, `export.rs`（统一 `resolve_visible_record`/`cloud_evicted_entry`/`format_export_filename` 覆盖 `preflight`/`preview`/`execute` + ImageIO/VP8L WebP + 文件夹继承 `NO_MCP`）, `guard.rs`, `atomic.rs`, `journal.rs`, `files.rs`, `actions/{mod,catalog,preview,dispatch}.rs`（**57** 项字面 `ActionDef`）等 |
| **`trove-migrate`** | 9 / `11,773` / 20 | **`zip_io.rs`**（统一 `flate2`+`crc32fast` 64 KiB 流式引擎 + fail-closed 路径/symlink 拦截）, `eaglepack.rs`, `trovepack.rs`（`--merge` APFS `CloneFile`）, `convert.rs`（委托 `virtual_ops::materialize_payload_to_dir`）, `clone_fs.rs`, `state_migrate.rs`, `lib.rs`, `main.rs`, `bin/trove.rs`（统一 `trove` 10 子命令 CLI） |
| **`trove-ingest`** | 7 / `10,289` / 28 | `http_loopback.rs`（9 端点 + `find_ascii_ci` 零分配清洗 + `Cow` Base64 + `net_guard`）, `watch.rs`（统一 `SettlingState` & `import_stable_watch_batch`）, `batch_import.rs`（统一 `ImportProgressTracker`）, `collect.rs`, `ssrf.rs`, `rules.rs`, `lib.rs` |
| **`trove-ffi`** | 12 / `12,927` / 29 | **`ffi_util.rs`**（统一 `ffi_guard`/`pack_id_blob`/`reconcile_inplace_two_phase`）, `tokenizer.rs`（`TGEM2` `u32` 驻留 BPE）, `lib.rs`（流式 `#78 card_meta_slab` bit 6）, `ingest_ffi.rs`（统一 `build_folder_tree_json(..., filter_vault)`）, `store_ffi.rs`, `query_ffi.rs`, `layout.rs`（薄胶水）, `write_ffi.rs`, `ai_ffi.rs`, `vec_ffi.rs`, `mcp_ffi.rs`, `tests.rs`, `include/*`（`libtrove_ffi.a` **`20.68 MiB`**） |
| **`trove-server`** | 4 / `4,207` / 3 | `main.rs`（**72** 路由）, `handlers.rs`（64 KiB `FileRangeStream` + 无锁 RO/dry-run `post_action`）, `state.rs`（复用 `net_guard`）, `mime.rs`（复用 `ext_to_mime`） |
| **`trove-mcp`** | 13 / `9,483` / 15 | **`lib.rs`, `schema.rs`, `privacy.rs`, `tools_read.rs`, `tools_write.rs`, `resources.rs`, `cli.rs`**, `http_transport.rs`, `semantic.rs`, `semantic_client.rs`, `thumb.rs`, `main.rs`, `tests.rs`（零 `ureq` 依赖、`OnceLock` 派生查表、**19 RO / 59 RW**、12 受限封堵、严格 `NO_MCP`） |
| **`trove-bench`** | 1 / `1,086` / 0 | `main.rs`：基准驱动（`--format eagle|trovelib|inplace`、`--realistic`、20k–500k 与 RSS 采集） |

---

## 4. `Verify/` 端到端与 500k 探针矩阵（仅 `-DTROVE_VERIFY`，**18** 文件 / `14,854` LOC）

| 入口 / 套件 | 实现文件 | 核心验证内容 |
| --- | --- | --- |
| `--mcp`（原地 MCP 2.0 stdio） | `main.swift` | 早期截获 `--mcp` 调用 `trove_mcp_run_stdio`，与 `TroveNative.app --mcp` 共用实现 |
| `--e2e-suite --suite all\|core\|fast\|assets\|<name>`（**78 项 / 16 套件**） | `VerifyHooks.swift`（统一 `E2EProbeUtil.runCase` + 支持 Range 的 `VerifyLoopbackHTTPServer`）驱动 14 个探针文件：`storage` 10、`import` 2、`clipboard` 3、`ingest` 1、`watch` 1、`p01` 5、`actions` 5、`media` 7（音频波形直测 `AudioWaveformStore`）、`v08` 8、`p1` 5、`icloud` 10、`v09_base` 5、`p1_visual_font` 3、`p2_motion_audio` 4、`p3_spatial_tools` 5、`p4_text_web_archive` 4 | 全覆盖三模存储、导入剪贴板、采集监视、57 Actions、多模态媒体、iCloud 双层同步与 Phase 0–4 全资产；分组别名：**`all`**（78）、**`core`**（30：`storage,actions,v09_base,icloud`）、**`fast`**（21：`v09_base,p1_visual_font,p2_motion_audio,p4_text_web_archive,actions`）、**`assets`**（21：`v09_base..p4_text_web_archive`） |
| `--scale-500k-stress [--items 500000] [--out PATH]` | `Scale500kStressProbe.swift` | 真实 500,000 条 Schema v3 `.trovelib` 混排全链路压测：V4 `f64` 坐标精度、`count_only_ms`、O(Δ) `rebindDelta`、`captions_slab`、`#78 card_meta_slab`、50k × 768 维 `VecIndex` RRF、分页 GPU 内存治理与 120Hz 离屏渲染 |
| `--live-ui-test --day0` / `<lib>` | `LiveUITest.swift` | 无库 Day-0 欢迎页/向导或加载态窗口实屏 11 项截图巡检、工具栏 0 抖动与设置/同步/菜单栏 0 闲置 `objectWillChange` 校验 |

---

## 5. 数据安全底线与库外 `STATE_DIR` 完整布局

| 子目录 / 文件（默认 `~/Library/Application Support/Trove/`，支持 `TROVE_STATE_DIR` 覆盖） | 产生方 | 用途与备份策略 |
| --- | --- | --- |
| `inplace/<library_id>/catalog.sqlite`、`inplace/<library_id>/state_attachments/`、`inplace_registry.json` | Rust (`trove-store`) | In-Place 原位模式权威 SQLite 目录、库外附件与重连注册表（零污染用户目录；保留 Time Machine 备份） |
| `backups/` & `backups/conflict-archive/` | Rust (`trove-store`) | Schema 升级前强制 `VACUUM INTO` 热备份与云同步冲突化解归档（保留备份） |
| `snapshots/<library_id>/` | Rust (`trove-write`) | 用户按需热快照及恢复前自动回退热备（保留备份） |
| `locks/<library_id>.lock` | Native / Rust (`trove-write`) | 库级跨进程排他 `flock` 写锁 |
| `phash/<library_id>.sqlite` & `watch-state/ledger.sqlite` | Rust (`trove-store/src/aux_db.rs`) | SQLite 有界 LRU 64-bit dHash 感知哈希缓存与 Watch 文件夹去重账本 |
| `thumbcache/{native,slow,waveforms,artboards}/` | Native (`Render/` / `Core/`) | 分页 L0 `mmap` ASTC 8×8 图集、慢路径缩略图 LRU（512 MiB 上限）、声波峰值与画板缩略图（自动排除 Time Machine） |
| `models/<packId>/`、`runtimes/`、`semantic/<libKey>/`（`VecIndex`）、`facecache/<libKey>/`、`vision/<libKey>/` | Native (`AI/`) / Rust (`trove-core`) | CoreML 模型、外置多媒体运行时、纯 Rust `mmap` 量化向量索引、人脸聚类与二进制 FeaturePrint（自动排除 Time Machine） |
| `video-resume/positions.json`、`vault-folders/<library_key>.json`、`moodboard_excerpts/`、`shelf-state/`、`sidebar-state/`、`video-bookmarks/` | Native (`Core/` / `Views/`) | 视频 2k LRU 续播进度、`EagleLegacy` 专用私密文件夹库外映射（0 字节入 `.library`）、情绪板摘页与工作区持久状态（保留备份） |
| `extension/` | Native (`IngestManager`) | 从 `TroveNative.app/Contents/Resources/TroveExtension.zip`（`94.64 KiB`）自动解压的 Chromium MV3 扩展 v3 安装目录 |
| `watch-rules.json`、`ingest-config.json`、`ingest-token.txt`、`ingest-runtime.json`（`0o600`）、`collect-rules.json`、`tmp/conflict-stage/`、`logs/` | Rust (`trove-ingest`) / Native | 监视规则、内嵌 9 端点采集与语义桥接发现、原图规则、`NSFileVersion` 暂存与诊断日志（`tmp/`、`logs/` 自动排除 Time Machine） |
| `m2-journal/`、`libindex/`、`v7_meta/`、`ocr/`、`library_registry.json`、`library.txt`、`recent-libraries.json` | Native / Rust / Legacy | Legacy 撤销日志与隔离区、`.rcache` 缓存（`libindex/` 自动排除 Time Machine）、Eagle 兼容状态与库历史 |
