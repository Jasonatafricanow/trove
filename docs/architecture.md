# Trove 系统架构与代码地图

Trove（当前迭代 **`v0.9.5`**）以 **TroveMac Native（旗舰主线 macOS 15+ Apple Silicon `arm64`，另提供独立 `x86_64` macOS 13.0+ Legacy Intel 发行通道 · Swift/Metal 169 生产文件 · 0 `AnyView` + Rust 11-Crate 123 文件 · 78/78 零槽位 C-ABI）** 为主力架构，底层构建于 **正交三维全资产分类（8 大资产域 [`AssetDomain` 9 变体] × 4 载体形态 × 64 位能力特征，184 项扩展名真源）**、**原生三模存储（`.trovelib` SQLite Schema v3 托管包 + In-Place 原位无锁死索引 + Eagle `.library` 兼容 + Apple Photos 零拷贝增量同步，支持 P1–P7 复合聚合、CAS O(1) SHA-256 查重/位腐检测与 APFS CoW 版本链）**、**纯 Rust `mmap` 量化向量引擎（`VecIndex`，支持 `OP_DELETE` 与 6 种零槽位检索/配方/聚簇模式）**、**四条确定性 VLM 副驾与视觉配方雷达**、**全模态同台比稿、HDR 分片金字塔、MKV/WebM VideoToolbox 硬件解码与 14 路多模态检视舞台**、**原生双层 macOS iCloud Drive 同步**、**Touch ID 私密空间、`⌘⇧H` 隐私遮罩与 CoreSpotlight 零泄漏集成**、**零 Sparkle Appcast v2 自更新引擎（`arm64` `appcast.json` + Intel `appcast-x86_64.json`）**、**单包内置 14 子命令 `trove` CLI + 4 条 `NSServices` + Raycast 3 命令官方扩展** 以及 **原地 `--mcp` 统一 MCP 2.5 服务（23 只读 / 68 全量工具、`--toolset` 分级、双向 `roots`、接触表与多库热切）** 与 **Chromium MV3 采集扩展 v4（`extension/`，33 JS 文件，21 站声明式适配 + 滚屏长截图 + MSE 视频截帧 + Reader Markdown + 高保真归档）** 之上。Legacy Python + Web + Electron（`src/`）保持在**维护冻结态**，全栈共同遵守库外 `STATE_DIR` 隔离与用户数据安全三条铁律。

---

## 1. TroveMac Native 全栈架构（v0.9.5）

```mermaid
flowchart TD
    subgraph SWIFT["native/TroveMac/Sources/TroveNative/ (Swift 167 文件 · 0 AnyView · 100% 纯 Apple 系统框架)"]
        APP["App/MainApp.swift (1 文件 · @main · 原地 --mcp · 多窗/菜单栏/安全模式/NSServices/Spotlight/Boss Key/字体清理)"]
        VIEWS["Views/ (78 文件: 顶层 56 + Stages/ 22 · 14 路舞台 · 全模态同台比稿 · DSL 2.0 引导卡 · 场景预设 · VLM 副驾面板 · 视觉雷达 · Drop-Shelf · 快捷键指南 · 首次引导)"]
        CORE_S["Core/ (42 文件 · CoreSpotlightIndexer · SystemServicesProvider · ExternalEditWatcher · TroveUpdateChecker 零 Sparkle 自更新 · TroveDiagnostics ZIP · PrivacyVaultController · iCloud 服务 · Video/Audio/Font/Taxonomy/Workspace)"]
        PHOTOS_S["Photos/ (3 文件 · ApplePhotosBridge · ApplePhotosSyncCoordinator PHPersistentChangeToken 增量同步 · ApplePhotosURI 零拷贝虚拟路径)"]
        RENDER["Render/ (24 文件 · MetalWallHostView V4 f64 · P3 L0 ASTC v3+L1+HDR L2 · HDR 分片金字塔 · MatroskaWebMDecoder EBML+VideoToolbox · GlbModelLoader 蒙皮/变形 · LutWallRenderer · VideoFilmstrip/Skim)"]
        AI_S["AI/ (16 文件 · VLMCopilotEngine 四条确定性副驾 · MediaTranscriptionManager · SigLIP 2+多视角 3D/PBR/HDRI+关键帧/人脸迁移 mmap VecIndex · AudioIntelligence · AuraFace · SmartCulling · LocalVLMHub · 热控批调度)"]
        BRIDGE["Bridge/ (3 文件 · TroveFFIHandles+FFIJSON+#78 card_meta_slab bits 0..=10+Revisions/AI/C2PA/Presets · TroveIngestBridge · TroveLayoutHandle)"]
        APP --> VIEWS
        VIEWS --> CORE_S
        VIEWS --> PHOTOS_S
        VIEWS --> RENDER
        CORE_S --> BRIDGE
        PHOTOS_S --> BRIDGE
        CORE_S --> AI_S
        RENDER --> BRIDGE
        AI_S --> BRIDGE
    end

    BRIDGE -->|"进程内 78/78 零槽位 C-ABI (CTroveFFI / libtrove_ffi.a · 混合 z/s Fat LTO)"| FFI

    subgraph RUST["trove-rs/crates/ (Rust 11-crate Workspace · 123 文件 · 294 单测 · v0.9.5)"]
        FFI["trove-ffi (12 文件 · 78 C-ABI · 四大零槽位控制面: workflow/slab bits 7..=10/VecIndex/57 Actions · TGEM2 u32 BPE · 原地 MCP 2.5/语义桥接/Vault 过滤)"]
        TINGEST["trove-ingest (7 文件 · 内嵌 9 端点 Loopback + 按库隔离 Watch 规则 + BLOB 预查重 + 184 扩展/站点 SSoT + Vault 隔离 + 0600 发现 + SSRF 钉扎)"]
        TMIG["trove-migrate (9 文件 · 64KiB 流式 zip_io · APFS clonefile 迁移 · .trovepack 子集隐私裁剪 0 vault_folders 泄漏 · 单包内置 trove 14 子命令 CLI)"]
        TSTORE["trove-store (13 文件 · SQLite Schema v3 · revisions.rs APFS CoW 版本链 · In-Place 冲突边界隔离 · compound_reconcile 保活 stacks.lead_asset_id 与 5 子表 · CAS SHA-256 & 位腐检测 · conflict_merge · aux_db)"]
        TCORE["trove-core (35 文件 · opt-level=s · 424B ItemRecord · layout.rs V3/V4 · meta_probe/c2pa.rs 纯 Rust JUMBF/CBOR/COSE · query.rs DSL v3+双语相对日期+82 条件 · dup.rs O(1) CAS · vec_index.rs OP_DELETE+3 新 mode)"]
        TWRITE["trove-write (21 文件 · 三模守卫 · 57 Actions 含 compound.reconcile · Export 2.0 16-bit HDR/heic10/avif/heics 动图保真 · 统一 with_locked_writable_store)"]
        TCOND["trove-conditions (4 文件 · opt-level=s · 82 项 const fn PropDef · 扁平 PredNode AST · uses_watch_stats 门控)"]
        TTYPES["trove-types (2 文件 · opt-level=s · taxonomy.rs 9 变体 8 域 x 4 载体 x 64b Traits · KNOWN_EXT_TABLE 0..=183 · 可执行黑名单 · OKLab)"]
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
        SRV["trove-server (4 文件 · Axum 76 路由 HTTP v2 · 64KiB FileRangeStream · SSE /api/events · Token & --review-token)"] --> TCORE
        SRV --> TWRITE
        SRV --> TINGEST
        MCP["trove-mcp (15 文件 · MCP 2.5 · 零 ureq · 23 RO/68 RW · --toolset core/curate/full · roots.rs 双向白名单 · contact_sheet.rs 4x4 拼板 · list/switch_library · 15 受限封堵 · NO_MCP 零泄漏)"] --> TCORE
        MCP --> TWRITE
        MCP --> TSTORE
        BENCH["trove-bench (1 文件 · eagle / trovelib --realistic / inplace 20k-500k 压测与 RSS 采集)"] --> TCORE
        BENCH --> TSTORE
        BENCH --> TWRITE
    end

    EXT["Chromium MV3 扩展 v4 (extension/ · 33 JS · 21 站适配 · 滚屏长截图 · MSE 截帧 · Reader MD · 高保真归档 · 内置 TroveExtension.zip)"] -->|"127.0.0.1:8770..=8779 零 Python + X-Trove-Token"| TINGEST
    RAY["Raycast 官方扩展 (integrations/raycast/ · 3 命令 · 零重依赖 · Private Vault 零泄漏)"] -->|"内置 trove CLI + 127.0.0.1 + trove://"| TINGEST

    TSTORE -->|"托管包权威 SQLite v3 + 256 分桶 media + APFS revisions"| TRV[".trovelib 托管包"]
    TSTORE -->|"100% 零私有文件污染 · 冲突仅扫 STATE_DIR"| INP["用户本地原位目录 (In-Place)"]
    PHOTOS_S -->|"PHPersistentChangeToken 零拷贝虚拟索引"| AP["Apple Photos 图库"]
    TCORE -->|"兼容读写"| LIB["Eagle .library (Legacy 兼容)"]
    TSTORE -->|"inplace/ · phash/ · watch-state/"| STATE["STATE_DIR (库外派生目录)"]
    CORE_S -->|"thumbcache/ · spotlight/ · semantic/ · facecache/ · vault-folders/ · extension/ · models/ · backups/"| STATE
    TWRITE -->|"locks/*.lock · m2-journal/ · snapshots/"| STATE
    TINGEST -->|"watch-rules/<lib>.json · collect-rules.json · ingest-runtime.json"| STATE
    LEGACY["Legacy Python + Web + Electron (src/ · 维护冻结态)"] -.->|"共享 .library 与 STATE_DIR 约定"| LIB
```

### 1.1 原生三模存储、APFS 版本链、CAS 查重与 Apple Photos 零拷贝同步

Trove 原生支持三类库模式（`LibraryMode::{ManagedV1, InPlace, EagleLegacy}`）、**Apple Photos 零拷贝增量挂载（`Photos/`）** 与四类资产载体（`Atomic` / `Compound` / `Virtual` / `Reference`）：

1. **Managed `.trovelib` 托管包（SQLite Schema v3，`PRAGMA user_version = 3; STRICT`）**：
   ```text
   MyAssets.trovelib/
   ├── manifest.json                     # format_version=3, library_id("trv_<uuidv7>"), mode="managed", name, created_at_ms
   ├── catalog.sqlite                    # STRICT Schema v3: assets(+8 分类列 + CAS SHA-256) + 扩展表(members/suppressions/payloads/domain_meta/text_content/links/quality/ai_enrichment/video_keyframes/audio_waveforms/workflow_kv) + 真 Undo/Redo
   ├── media/<shard2>/<id>__<stem>.<ext> # 256 均匀分桶 (00..ff)，复合伴生成员与 APFS CoW 版本链落桶管理
   ├── attachments/                      # 自定义封面 / 无原文件附件 / iCloud 软租约 (sync-leases/)
   └── .stignore                         # Syncthing 忽略规则 (*.sqlite-shm, *.tmp)
   ```
   - **APFS CoW 一等版本链（`trove-store/src/revisions.rs` + `Core/ExternalEditWatcher.swift`）**：托管包支持通过 `revision.{create,restore,delete}` 与 `revisions:<id>` 对任意资产创建 APFS `clonefile(2)` 零占盘历史快照（支持 `manual` / `external_edit` / `pre_restore` 来源），恢复时自动留存 `pre_restore` 备份并实时同步 `#78 card_meta_slab` bit 9（`rev`）；配合 `ExternalEditWatcher` 监听 Photoshop/Figma/外部编辑器保存事件自动落快照；**In-Place 原位库强制 fail-closed 拒写**，绝不向用户目录写入私有副本。
   - **CAS O(1) SHA-256 查重与位腐体检（`trove-core/src/dup.rs`、`trove-store/src/lib.rs`）**：入库自动计算 `content_prefix_sha1`（20 B BLOB）与 `content_sha256`（32 B BLOB）；`dup.find(mode="exact")` 对已建 CAS 哈希条目走 O(1) 零盘面重哈希精确匹配（含云端 `.icloud` 占位条目零水合匹配），`library.health_check(verify_sha256=true)` / `trove health --verify-sha256` 校验静默位腐。
   - **复合聚合安全保活与托管库事后 `compound.reconcile`**：聚合从属成员进入 `asset_members` 前先迁移 `stacks.lead_asset_id`（避免外键 `ON DELETE CASCADE` 误删叠放组，并在主资产已属他组时提升剩余成员避免 `UNIQUE` 冲突）并完整迁移 5 张 v2/v3 子表（`asset_quality`、`asset_ai_enrichment`、`audio_waveforms`、`video_keyframes`、`asset_text_content`）；托管包支持事后运行 `compound.reconcile`（支持 `dry_run` 与按目录限定，拆散后严格遵守 `bundle_suppressions`）。
   - **`.trovepack` 子集隐私裁剪（`trove-migrate/src/trovepack.rs`）**：流式 64 KiB 导出单目录或条目子集时，按可见闭包裁剪 `folders`/`tags`/`tag_groups`/`people`/`stacks`/`moodboards`，清空 `undo_log`/`smart_folders` 与被裁剪条目的 FTS5 词元，并对 `workflow_kv` 执行严格白名单（**0 `vault_folders` / `shelf` / `collected_source_urls` 泄漏**，仅保留已导出条目的 `video_bookmarks`/`watch_stats`）。
2. **In-Place 原位无锁死模式与冲突扫描边界（`trove-store/src/inplace.rs`）**：
   - 100% 零目录污染（索引与 `state_attachments/` 均存于库外 `STATE_DIR/inplace/<library_id>/`）；
   - **严格冲突扫描边界**：In-Place 探查与冲突化解（`probe_library` / `conflict.{inspect,resolve}`）**仅扫描库外 `STATE_DIR/inplace/<id>/`**，用户原位目录中的 `*conflicted copy*` / `*sync-conflict*` 正常文档绝不误锁只读，化解冲突绝不移动、修改或删除用户原盘文件。
3. **Apple Photos 零拷贝增量同步（`Sources/TroveNative/Photos/`）**：
   - `ApplePhotosBridge`、`ApplePhotosSyncCoordinator` 与 `ApplePhotosURI` 通过 `PHPersistentChangeToken` 实现增量同步，仅向库外 SQLite 目录写入元数据与 `apple-photos://` 零拷贝虚拟路径（绝不复制原图占盘，绝不触发 iCloud Photos 下载风暴，并在 CoreSpotlight/导出/查重链路统一门控）。
4. **Export 2.0 16-bit HDR & 动图保真（`trove-write/src/export.rs` & `trove-core/src/imageio.rs`）**：
   - 支持 `original | jpeg | png (含 APNG) | webp | heic | heic10 (10-bit HDR HEIC) | avif | heics (动图 HEICS)`，通过 macOS ImageIO 保留 16-bit/10-bit HDR 通道与多帧动图时序，保留 `preserve`（默认）/`srgb`/`p3` 色域与 `NO_MCP`/云端占位预检。

### 1.2 500k 渲染、HDR 分片金字塔、MKV VideoToolbox、全模态比稿与工作台 UX

1. **V4 `f64` 布局核心与 `#78 card_meta_slab` 稀疏 RAM 扩展（bits `0..=10`）**：
   - 纯 Rust 500k 布局核心位于 `trove-core/src/layout.rs`（`opt-level="s"` + `#[inline(never)]`），单态化 `LayoutSink` 统一 V3（52 B）与 V4（72 B `f64`）；`#78 trove_items_card_meta_slab` 在 bits `0..=6` 基础上扩展 **v0.9.5 稀疏 RAM bits `7..=10`**（`quality`、`aiEnrichment`、`revLinks`、`c2pa`），单次视口批量直读内存、零 SQLite I/O，纯位图卡保持 0 字节切片。
2. **HDR 分片金字塔、纯 Swift MKV/WebM VideoToolbox 与 GLB 骨骼蒙皮/变形**：
   - `Render/MetalMediaStageView.swift` 支持超大图 16-bit HDR 分片金字塔按视口逐级流式解码与 EDR 呈现；
   - `Render/MatroskaWebMDecoder.swift` 纯 Swift 零依赖实现 EBML 解复用 + `VideoToolbox` 硬件解码 H.264/HEVC/AV1/VP9 关键帧（48 MiB 扫描预算 + 严格边界校验），为 `.mkv`/`.webm` 带来原生墙面缩略图与舞台预览；
   - `Render/GlbModelLoader.swift` 与 `Views/Stages/Spatial3DMaterialStageView.swift` 支持 glTF/GLB 骨骼蒙皮（Skinning）与变形目标（Morph Targets）渲染；`MotionVideoStageView` / `VideoStageTimelineView` 扩展视频空间锚点热点评论。
3. **全模态同台比稿（`Views/Stages/CompareModalityStagesView.swift` & `CompareSurveyView.swift`）**：
   - 在双图/多视频同步对比基础上新增 **4 路专业模态比稿**：**双 LUT 同屏实时比对**（`DualLUTCompareStageView`）、**音频 A-B 盲听对比 + Camelot 和声匹配条**（`AudioABCompareStageView` / `CamelotHarmonicMatcher`）、**双字体排印配对台**（`DualFontPairingStageView`）与 **双 3D 模型同步轨道对比**（`Dual3DModelCompareStageView`），全选择器内置 `StageVaultFilter` 纵深防私密空间泄漏。
4. **v0.9.5 工作台效率与交互升级**：
   - **DSL 2.0 语法引导卡（`DSLAssistPopoverView`）** 与 **82 属性 / 双语相对日期搜索**；
   - **工作区场景预设（`WorkspacePresetsView`）** 持久化于 `workflow_kv` (`kv:workspace_presets`)；
   - **行动优先 `⌘K` 指令板（`QuickJumpOverlay`）**、单键 `M`（归档）/`T`（打标）、语境感知 **`⌘/` 快捷键指南（`ShortcutCheatSheetOverlay`）**、**Drop-Shelf 拖放暂存架（`ShelfTrayView`）**、独立双屏/解耦舞台与悬浮情绪板（`StagePresentationContext` / `FloatingMoodboardWindow` / `MoodboardCanvasView`）、首次引导（`FirstRunOnboardingSheet`）与一键诊断包导出（`TroveDiagnostics`）。

### 1.3 纯 Rust C2PA JUMBF、端侧 AI SQLite 闭环、四条 VLM 副驾与分区 `VecIndex`

1. **纯 Rust 轻量 C2PA Content Credentials 解析（`trove-core/src/meta_probe/c2pa.rs`）**：
   - 零外部加密/CBOR crate，纯 std 实现 ISO 19566-5 JUMBF + RFC 8949 CBOR + RFC 8152 `COSE_Sign1` + ASN.1 DER X.509 链连续性检验（2 MiB 载荷与递归深度硬上限），提取 `issuer`、`digitalSourceType`（`camera`/`ai_generated`/`edited`/`unknown`）、`claimGenerator`、`actions`、`signedAt`、`verifiedChain`，直接接入 `#78` bit 10、82 条件属性与 `c2pa:` / `has:c2pa` DSL。
2. **AI SQLite 落库闭环与关键帧/人脸迁移至分区 `mmap VecIndex`**：
   - `batchUpsertAssetQuality`、`batchUpsertAIEnrichment`、`replaceAssetTextChunks`（支持时间码转写/字幕/文档页并无损合并 `soundTags`）、`video_keyframes.replace` 与 `aigc_links.reconcile`（AIGC 提示词/模型/LoRA 血缘自动对账）将全部端侧推理结果持久化至 SQLite 并即时投影至 `#78` bits `7..=9`；
   - 视频关键帧（`STATE_DIR/semantic/<libKey>/keyframes/`，`keyframeUid`）与人脸特征（`STATE_DIR/facecache/<libKey>/vec/`，`faceUid`）全面迁移至纯 Rust 分区 `mmap VecIndex`（自动迁移旧 `.bin` 并释放 Swift 堆内存）；
   - `VecIndex` 新增 `OP_DELETE` 墓碑删除与 `compact()` 回收，并在单一 `trove_vec_search_scoped_rrf` C-ABI 上零槽位扩展 **`get_vectors_batch`**、**`recipe_search`**（正负权重配方检索 `w₁·A + w₂·B - w₃·C` 与情绪板质心反查）和 **`cluster_uids`**（贪心确定性语义聚簇）。
3. **四条确定性本地 VLM 副驾与视觉配方雷达（`AI/VLMCopilotEngine.swift`、`VLMWorkflowSheets.swift`、`VisualRadarControlView.swift`）**：
   - 严格限定 `127.0.0.1`/`localhost`/`::1` 本地模型（Ollama / LM Studio / `mlx-vlm`），提供 **4 条确定性结构化工作流**：① **自然语言筛选**（转译并严格校验 82 属性规则 + 零分配 live count 预览）、② **语义批量重命名**（对比表确认，In-Place 强制 `renameDisk: false` 仅改 alias 且可 `⌘Z` 撤销）、③ **情绪板视觉指导卡（Art Direction Brief）**（汇总色板/字体/材质可存为虚拟资产）、④ **长媒体一键摘要**（视频关键帧拼图 / PDF 目录 / 时间码转写落库）；
   - `VisualRadarControlView` 驱动多素材正负权重视觉配方检索（输入与输出双重过滤锁定私密空间）。

### 1.4 采集扩展 v4、MCP 2.5、单包 `trove` CLI、Raycast 与系统级集成

- **Chromium MV3 扩展 v4（`extension/`，33 JS 文件，21 站适配器，270 双语键）**：在 v3 基础上新增 **7 站适配器**（共 **21 站**：新增 Cosmos / Are.na / 站酷 / YouTube / Vimeo / Sketchfab / Poly Haven）、**滚屏全页长截图（`capture.js`）**、**MSE `<video>` 高清截帧 + 时间戳书签（`util.js`）**、**Reader Clean Markdown 纯净摘录（`reader.js`）** 以及 **高保真离线网页归档（`archive.js`：内联关键 CSS 背景图与安全魔数校验 `@font-face`，12 MiB 硬预算）**；同时 `trove-ingest` 实现按库隔离 Watch 规则（`STATE_DIR/watch-rules/`）、修复 BLOB 预查重并统一 184 扩展名真源。
- **统一 MCP 2.5 策展到交付闭环（`trove-mcp`，15 文件，23 RO / 68 RW 工具）**：
  - 保持零 `ureq` 依赖与 `OnceLock` 派生查表，提供 **`--toolset core|curate|full`** Token 预算分级（`core` 11/15、`curate` 22/40、`full` 23/68）、双向 **`roots/list` + `--allow-root`** 宿主白名单受控交付（`export_to_root`/`import_from_root`/`collect_url`）、**`list_libraries`/`switch_library`** 多库安全热切换、**`item_contact_sheet`**（1..=16 条 4×4 `#1..#N` 拼板）、**`item_reveal_in_gui`**、完整工作流写工具（`moodboard_{create,update}`、`stack_{create,update,dissolve}`、`video_bookmarks_{get,mutate}`）、3 静态资源 + 7 URI 模板 + 3 Prompts + `completion/complete` + Streamable HTTP `Mcp-Session-Id`，严格封堵 **15 项**受限管理动作并全表面 `NO_MCP` 零存在性泄漏。
- **单包内置 `trove` CLI、Raycast 官方扩展、4 条 `NSServices`、CoreSpotlight 与零 Sparkle 自更新**：
  - `TroveNative.app/Contents/MacOS/trove` 随应用单包内置（由内向外独立代码签名，Homebrew Cask 自动链接至 PATH），提供 **14 大子命令**（全支持 `--json` 与自动库发现）；
  - `integrations/raycast/` 提供 3 命令轻量官方扩展（`search-assets` / `collect-url` / `quick-capture`，零重依赖、零 shell 注入、fail-closed 私密空间过滤）；
  - `Core/SystemServicesProvider.swift` + `Info.plist` 注册 **4 条 macOS `NSServices`**（`collectToTrove` / `collectFilesToTrove` / `collectURLToTrove` / `clipTextToTrove`）并与 8 路 `trove://` 深度链接共用安全管线；
  - `Core/CoreSpotlightIndexer.swift` 提供增量 Spotlight 索引，状态严守库外 `STATE_DIR/spotlight/`，**绝不索引任何 Private Vault 文件夹及后代资产**（无论解锁状态，变动即时清除，绝不触发 iCloud/Apple Photos 下载）；
  - `Core/AppLifecycleServices.swift`（`TroveUpdateChecker`）以纯 `URLSession` + `Security` + `CryptoKit` 实现 **零 Sparkle 自更新引擎**：Appcast v2 规范化载荷验签（防 v1 降级与 URL/版本/minOS/SHA-256 篡改，`arm64` 走 `appcast.json`、独立 Intel 通道走 `appcast-x86_64.json`）→ 流式下载 + SHA-256 → DMG/ZIP 挂载 → `codesign --verify --deep --strict` + Team ID 校验 → 安全原子替换重启；配套 `.github/workflows/release.yml` 双架构发版 CI、双架构 Homebrew Cask（`on_arm >= :sequoia` / `on_intel >= :ventura`）与精美 DMG 视觉布局。
- **跨架构兼容层（`arm64` macOS 15+ 主线 + `x86_64` macOS 13+ Legacy Intel 通道）**：
  - `Core/MacOSCompatHelpers.swift` 提供 macOS 13–15 SwiftUI/AppKit/AVFoundation 零 `AnyView` 兼容封装与 IEEE-754 `TroveFloat16`；
  - `Render/TroveMetalCapabilities.swift` 统一探测非 Apple GPU（支持 `TROVE_GPU_SIMULATE_NON_APPLE=1` 仿真回归）、切换 `.managed` 纹理上传/回读同步、MSL 2.4 非 bindless 路径与 **BC7 Mode 6 L0 图集回退**（独立磁盘魔数 `TLB4`/`TIB4`、后缀 `64v4_bc7_p3`，与 Apple Silicon ASTC `TL04`/`TI04` 零冲突隔离）；
  - 构建与验证入口：`./tools/build_native_mac_app.sh --legacy-intel`（或 `--arch`/`--min-os`）产出 `dist/x86_64/TroveNative.app`，`./tools/gate.sh intel [--simulate-non-apple]` 执行 Rosetta 2 + 非 Apple GPU 回归闭环。

---

## 2. C-ABI 78/78 零槽位四大控制面（`trove-ffi`）

`trove-rs/crates/trove-ffi/include/trove_ffi.h` 保持完全向后兼容，精确锁定 **78/78** 个 `extern "C"` 函数（`67..=78` 预算满额，**v0.9.5 零新增槽位**，全部经 `ffi_guard` 隔离 `panic="unwind"` 并写入线程局部 `trove_last_error_json`）。`v0.9.5` 全部新能力收口于 **四大零槽位控制面**：

| 零槽位控制面 | 复用 C-ABI 符号 | v0.9.5 承载能力 |
| --- | --- | --- |
| **1. 工作流控制面** | `trove_lib_workflow_{get,mutate}_json` | iCloud 同步（`sync_status`/`sync_dataless_stats`/`sync.*`）、Apple Photos 增量同步、`watch_stats`/`vault_folders`/`video_bookmarks`、批量画质/VLM/时间码文本（`asset_quality.batch_upsert`/`asset_ai_enrichment.batch_upsert`/`asset_text.replace`/`asset_text:<id>`）、关键帧（`video_keyframes.{replace,<id>}`）、AIGC 血缘（`aigc_links.reconcile`）、C2PA 详情（`c2pa:<id>`）、**APFS 版本链**（`revision.{create,restore,delete}`/`revisions:<id>`）、工作区预设（`kv:workspace_presets`/`workflow_kv.{set,delete}`）、`pack.import`、`layout_v4_sections`、`taxonomy`/`font_families`/`archive_entries:<id>` |
| **2. 视口混合卡片 Slab（#78）** | `trove_items_card_meta_slab` | bits `0..=6` 异构卡片摘要（复合/文本/色板/音频/字体/归档/视频）+ **v0.9.5 稀疏 RAM bits `7..=10`**（`0x080` `quality`、`0x100` `aiEnrichment`、`0x200` `revLinks`、`0x400` `c2pa`；纯位图卡 0 字节切片，500k 视口 0 SQLite I/O） |
| **3. 纯 Rust 向量引擎** | `trove_vec_{upsert_batch,search_scoped_rrf}` | `OP_DELETE`（`vectors=NULL` 墓碑删除）与 `compact()`（`count=0`）；6 种零槽位查询模式：`rrf` / `get_vector` / **`get_vectors_batch`** / **`recipe_search`** / **`cluster_uids`** / `near_duplicates` |
| **4. 统一领域动作** | `trove_action_run_json` | 57 项 Rust Actions（含 `compound.reconcile`、`conflict.{inspect,resolve}`、`dup.find` O(1) CAS SHA-256、`library.health_check` `--verify-sha256`、Export 2.0 16-bit HDR & 动图、`dry_run` 预览与真 Undo/Redo） |

<details>
<summary>78 个 C-ABI 函数完整分层分布（点击展开）</summary>

| 分层 | 函数数 | 所属文件 | 核心职责 |
| --- | :---: | --- | --- |
| **基础核心（M0）** | 39 | `lib.rs`, `query_ffi.rs`, `layout.rs`, `write_ffi.rs`, `ai_ffi.rs` | 库生命周期、OCR/人物覆盖层、OKLab、Gemma `u32` BPE 分词、V2 查询（`__count_only__`）/分面、V3 布局、ID Blob、条目详情、写事务/Undo/57 Action、Finder 定位 |
| **内嵌采集与流式导入（M1）** | +15 | `ingest_ffi.rs`, `lib.rs` | `TroveIngestRuntime`、9 端点 HTTP 启停/Token/采集、`trove_watch_*`、`TroveImportJob` 流式导入、`trove_lib_last_self_write_ms` |
| **`.trovelib` 生命周期与迁移（M2）** | +9 | `store_ffi.rs` | `create_managed`/`probe`/`history_state`/`redo`/`checkpoint` 与 `TroveMigrateJob` 异步迁移 |
| **In-Place 与工作流控制面（M3）** | +4 | `store_ffi.rs` | `trove_lib_open_inplace`、`reconcile_paths_json`、`workflow_{get,mutate}_json` |
| **500k V4 布局 / Delta / 诊断 / 向量** | +8 | `layout.rs`, `lib.rs`, `vec_ffi.rs` | `trove_layout_compute_v4`（72 B `f64`）、`delta_since_rev`、`captions_slab`、`last_error_json`、`trove_vec_{open,free,upsert_batch,search_scoped_rrf}` |
| **原地 MCP & 本地语义桥接** | +2 | `mcp_ffi.rs` | `trove_mcp_run_stdio`（MCP 2.5 原地入口）、`trove_ingest_set_semantic_bridge` |
| **视口混合卡片 Slab（#78）** | +1 | `lib.rs` | `trove_items_card_meta_slab`（bits `0..=10`） |
| **总计** | **78** | `include/trove_ffi.h` | 构建期由 `tools/build_native_mac_app.sh` 字节级同步至 `Sources/CTroveFFI/include/` |

</details>

---

## 3. AI 可导航代码地图（Codebase Map）

### 3.1 TroveMac Native Swift 层（`native/TroveMac/`，生产 **167** 文件 / `241,262` LOC；Verify **20** 文件 / `17,887` LOC）

| 目录 / 目标 | 文件数 / LOC | 职责与核心文件 |
| --- | :---: | --- |
| `Sources/TroveNative/App/` | 1 / `1,496` | `MainApp.swift`：`#if !TROVE_VERIFY @main`（早截获 `--mcp`）与 `TroveAppDelegate`（多窗、菜单栏、`NSServices` 注册、CoreSpotlight 回调、外部编辑监听、Boss Key、快捷键、字体清理） |
| `Sources/TroveNative/Bridge/` | 3 / `4,173` | `TroveFFIHandles.swift`（`FFIJSON`、`#78` bits `0..=10` `WallCardExtendedMeta`、`BoundedWallCardExtendedMetaCache`、APFS Revisions/Batch AI/C2PA/Presets 强类型封装、`VecIndex` `removeBatch`/`getVectorsBatch`/`recipeSearch`/`clusterUids`）；`TroveIngestBridge.swift`；`TroveLayoutHandle.swift` |
| `Sources/TroveNative/Core/` | 42 / `52,879` | `CoreSpotlightIndexer.swift`、`SystemServicesProvider.swift`、`ExternalEditWatcher.swift`、`AppLifecycleServices.swift`（零 Sparkle `TroveUpdateChecker` Appcast v2 + 8 路 `trove://` + CLI 安装器）、`TroveDiagnostics.swift`（ZIP 诊断包）、`AppState+ApplePhotos.swift`、`AppState+Workflows.swift`、`PrivacyVaultController.swift`、`ICloud*`、`AssetTaxonomy.swift`（184 扩展名真源）、`WorkspaceLens.swift`（8 透镜）、`BoundedLRUCache.swift`、`Video*`、`Audio*`、`FontActivationService.swift`、`IngestManager.swift`、`TrovePaths.swift` 等 |
| `Sources/TroveNative/Photos/` | 3 / `2,603` | `ApplePhotosBridge.swift`、`ApplePhotosSyncCoordinator.swift`（`PHPersistentChangeToken` 零拷贝增量同步）、`ApplePhotosURI.swift` |
| `Sources/TroveNative/AI/` | 16 / `21,444` | `VLMCopilotEngine.swift`（4 条确定性本地 VLM 副驾 + 82 属性校验）、`MediaTranscriptionManager.swift`、`SemanticSearchEngine.swift`（关键帧/配方/多视角 3D/PBR/HDRI + `mmap VecIndex`）、`FaceRecognitionEngine.swift`（人脸迁移至分区 `mmap VecIndex`）、`SmartCullingEngine.swift`、`AudioIntelligence.swift`、`VisionIntelligence.swift`、`LocalVLMHub.swift`、`AIModelManager.swift`、`TroveBackgroundScheduler.swift` 等 |
| `Sources/TroveNative/Render/` | 24 / `32,724` | `MatroskaWebMDecoder.swift`（纯 Swift EBML + `VideoToolbox` H.264/HEVC/AV1/VP9）、`MetalMediaStageView.swift`（16-bit HDR 分片金字塔 + EDR）、`GlbModelLoader.swift`（骨骼蒙皮 + Morph Targets）、`LutWallRenderer.swift`、`RenderColorSpace.swift`、`MetalWallHostView*.swift`、`MetalWallRenderer.swift`、`MetalWallShaders.swift`、`L0AstcAtlasStore.swift`、`L1PageArrayPool.swift`、`MediaDecodePipeline*.swift`、`VideoFilmstripCache.swift`、`VideoSkimCache.swift`、`FontLiveWallCache.swift`、`SVGSanitizer.swift`、`ZipEmbeddedDecoder.swift` 等 |
| `Sources/TroveNative/Views/`（顶层） | 56 / `88,341` | **0 `AnyView`**：`DSLAssistPopoverView.swift`、`WorkspacePresetsView.swift`、`ShortcutCheatSheetOverlay.swift`、`VLMWorkflowSheets.swift`、`VisualRadarControlView.swift`、`FirstRunOnboardingSheet.swift`、`ApplePhotosImportSheet.swift`、`InspectorDomainSections.swift`、`InspectorScopeOverview.swift`、`StagePresentationContext.swift`、`QuickJumpOverlay.swift`、`ShelfTrayView.swift`、`FloatingMoodboardWindow.swift`、`MoodboardCanvasView.swift`、`LightboxOverlayView.swift`、`CompareSurveyView.swift`、`TroveSettingsView.swift`、`MCPSettingsSection.swift`、`ContentView.swift`、`SidebarView.swift` 等 |
| `Sources/TroveNative/Views/Stages/` | 22 / `37,602` | 路由 **14** `InspectionStageKind` + **`CompareModalityStagesView.swift`**（双 LUT / 音频 A-B + Camelot 和声 / 双字体配对 / 双 3D 对比 + `StageVaultFilter`）、`MotionVideoStageView.swift` & `VideoStageTimelineView.swift`（视频空间锚点热点）、`Spatial3DMaterialStageView.swift`、`LUTGradeStageView.swift`、`AudioStudioStageView.swift`、`FontFamilyStageView.swift`、`StageSharedPrimitives.swift` 等 |
| `Resources/` | 2 `.lproj` | `en.lproj/Localizable.strings`（**6,487** 键）与 `zh-Hans.lproj/Localizable.strings`（**6,487** 键，1:1 对齐），构建时转 `binary1` |
| `Sources/CTroveFFI/` | 3 | `include/trove_ffi.h`（78/78 函数）、`include/module.modulemap`、`shim.c` |
| `Verify/`（**仅 `-DTROVE_VERIFY`**） | 20 / `17,887` | 统一 `E2EProbeUtil.runCase` + `VerifyLoopbackHTTPServer`，覆盖 **17 套件 87 项 E2E**（含 `V095RegressionProbe.swift` 8 项）、500k 压测、Day-0 UI 与 `--mcp`（0 符号进生产包） |

### 3.2 Rust Workspace（`trove-rs/crates/`，**11** Crates · **123** `.rs` 文件 / `174,464` LOC · **294** 单测）

> Release 编译策略（`trove-rs/Cargo.toml`）：全仓默认 `opt-level = "z"`, `lto = "fat"`, `codegen-units = 1`, `strip = "symbols"`, `panic = "unwind"`；热路径 Crate（**`trove-types`、`trove-conditions`、`trove-core`**）覆盖为 **`opt-level = "s"`**，热入口维持 `#[inline(never)]` 防 LTO 退化。

| Crate | 文件 / LOC / 单测 | 核心模块与职责 |
| --- | :---: | --- |
| **`trove-types`** (`opt-level="s"`) | 2 / `2,148` / 9 | `lib.rs`, `taxonomy.rs`：9 变体 8 域 × 4 载体 × 64b Traits、`KNOWN_EXT_TABLE`（**184** 项 `0..=183`）、`ext_to_mime`、可执行黑名单、OKLab |
| **`trove-conditions`** (`opt-level="s"`) | 4 / `3,181` / 8 | `lib.rs`, `spec.rs`, `validate.rs`, `eval.rs`：**82** 项 `const fn PropDef` 属性（含原有 70 项 + 12 项 v0.9.5 画质/VLM/版本数/血缘/C2PA）、扁平 `PredNode` AST、`uses_watch_stats()` 门控 |
| **`trove-core`** (`opt-level="s"`) | 35 / `41,798` / 71 | `record.rs`（`424 B` 冻结）、`layout.rs`（V3/V4 + `mode=7`）、**`meta_probe/c2pa.rs`**（纯 Rust JUMBF/CBOR/COSE C2PA 解析）+ 14 个探测子模块、`query.rs`（DSL v3 + 双语相对日期 + 82 条件稀疏投影 + O(1) `count_only` + FTS5/短词兜底）、`dup.rs`（O(1) CAS SHA-256 查重）、`vec_index.rs`（`OP_DELETE` + `get_vectors_batch`/`recipe_search`/`cluster_uids`/`near_duplicates`）、`imageio.rs`、`net_guard.rs`、`nfo_probe.rs`、`group.rs` 等 |
| **`trove-store`** | 13 / `39,730` / 51 | `lib.rs`（In-Place 冲突边界 + bit-rot `verify_sha256`）、**`revisions.rs`**（APFS CoW 版本链，In-Place 拒写）、`compound_reconcile.rs`（保活 `stacks.lead_asset_id` 与 5 张 v2/v3 子表）、`tx.rs`（批量画质/VLM/时间码文本/AIGC 血缘/Apple Photos/workflow_kv）、`conflict_merge.rs`、`aux_db.rs`、`schema.rs`、`read.rs`、`undo.rs`、`inplace.rs`、`xmp.rs`、`compound.rs` |
| **`trove-write`** | 21 / `20,276` / 22 | `store_ops.rs`（入库双哈希 CAS）、`compound_ops.rs`（托管库事后 `compound.reconcile`）、`virtual_ops.rs`、`archive_ops.rs`、`export.rs`（Export 2.0 16-bit HDR / `heic10` / `avif` / `heics` 动图）、`actions/{mod,catalog,preview,dispatch}.rs`（**57** Actions）、`guard.rs`、`atomic.rs`、`journal.rs`、`files.rs` 等 |
| **`trove-migrate`** | 9 / `15,713` / 29 | `zip_io.rs`（64 KiB 流式 ZIP/ZIP64）、`trovepack.rs`（子集隐私裁剪 0 `vault_folders` 泄漏 + `--merge` APFS `CloneFile`）、`eaglepack.rs`、`convert.rs`、`clone_fs.rs`、`state_migrate.rs`、**`bin/trove.rs`**（单包内置 14 子命令 `trove` CLI） |
| **`trove-ingest`** | 7 / `12,250` / 37 | `http_loopback.rs`（9 端点 + Vault 过滤 + `net_guard`）、`batch_import.rs`（BLOB 预查重修复）、`watch.rs`（按库隔离 Watch 规则）、`rules.rs`（站点原图 SSoT）、`collect.rs`、`ssrf.rs` |
| **`trove-ffi`** | 12 / `15,073` / 35 | `ffi_util.rs`、`lib.rs`（`#78` bits `0..=10`）、`store_ffi.rs`（Revisions/Batch AI/AIGC/C2PA/Presets/Photos/Sync）、`vec_ffi.rs`（`OP_DELETE` + 3 新 mode）、`ingest_ffi.rs`、`query_ffi.rs`、`layout.rs`、`write_ffi.rs`、`ai_ffi.rs`、`mcp_ffi.rs`、`tokenizer.rs`、`tests.rs` |
| **`trove-server`** | 4 / `5,937` / 6 | `main.rs`（**76** 路由 HTTP v2）、`handlers.rs`（64 KiB `FileRangeStream` + Vault/NO_MCP 隔离 + 无锁 RO/dry-run）、`state.rs`、`mime.rs` |
| **`trove-mcp`** | 15 / `17,272` / 26 | `lib.rs`、`schema.rs`（**23 RO / 68 RW** + `--toolset`）、**`roots.rs`**（双向 `roots/list` + `--allow-root`）、**`contact_sheet.rs`**（4×4 `#1..#N` 拼板）、`privacy.rs`（15 受限封堵 + `NO_MCP` 零预言机）、`tools_read.rs`、`tools_write.rs`、`resources.rs`（3 静态 + 7 模板 + 3 Prompts + `completion/complete`）、`http_transport.rs`（`Mcp-Session-Id`）、`cli.rs`、`semantic*.rs`、`thumb.rs` |
| **`trove-bench`** | 1 / `1,086` / 0 | `main.rs`：`--format eagle|trovelib|inplace`、`--realistic`、20k–500k 与 RSS 采集 |

---

## 4. `Verify/` 端到端与 500k 探针矩阵（仅 `-DTROVE_VERIFY`，**20** 文件 / `17,887` LOC）

| 入口 / 套件 | 实现文件 | 核心验证内容 |
| --- | --- | --- |
| `--mcp`（原地 MCP 2.5 stdio） | `main.swift` | 早期截获 `--mcp` 调用 `trove_mcp_run_stdio`，与 `TroveNative.app --mcp` 共用引擎 |
| `--e2e-suite --suite all\|core\|fast\|assets\|<name>`（**87 项 / 17 套件**） | `VerifyHooks.swift` 驱动 **15** 个探针文件：`storage` 10、`import` 2、`clipboard` 3、`ingest` 1、`watch` 1、`p01` 5、`actions` 5、`media` 7、`v08` 8、`p1` 6、`icloud` 10、`v09_base` 5、`p1_visual_font` 3、`p2_motion_audio` 4、`p3_spatial_tools` 5、`p4_text_web_archive` 4、**`v095` 8**（`V095RegressionProbe.swift`） | 覆盖三模存储、导入剪贴板、采集监视、57 Actions、多模态媒体、iCloud 双层同步、Phase 0–4 全资产及 **`v095` 全链路回归**（In-Place 冲突边界、复合聚合保活 `stacks.lead_asset_id`/子表与托管库 `compound.reconcile`、`.trovepack` 子集隐私裁剪、CAS SHA-256 查重 + APFS 版本链 + `#78` bits `7..=10`、批量 AI/画质/文本 + 82 属性/DSL v3/双语相对日期 + AIGC 血缘 + `VecIndex` `OP_DELETE` & 3 新 mode、MCP 2.5 全特性与 `NO_MCP`、Appcast v2 规范化验签、CoreSpotlight Private Vault 零泄漏）；分组别名：**`all`**（87）、**`core`**（30：`storage,actions,v09_base,icloud`）、**`fast`**（21）、**`assets`**（21） |
| `--scale-500k-stress [--items 500000] [--out PATH]` | `Scale500kStressProbe.swift` | 真实 500,000 条 Schema v3 `.trovelib` 混排全链路压测：V4 `f64` 精度、`count_only_ms`、O(Δ) `rebindDelta`、`captions_slab`、`#78 card_meta_slab`、50k × 768 维 `VecIndex` RRF、分页 GPU 显存治理与 120Hz 离屏渲染 |
| `--live-ui-test --day0` / `<lib>` | `LiveUITest.swift` | 无库 Day-0 向导或加载态窗口实屏 11 项截图巡检、工具栏 0 抖动与 0 闲置 `objectWillChange` 校验 |

---

## 5. 数据安全底线与库外 `STATE_DIR` 完整布局

| 子目录 / 文件（默认 `~/Library/Application Support/Trove/`，支持 `TROVE_STATE_DIR` 覆盖） | 产生方 | 用途与备份策略 |
| --- | --- | --- |
| `inplace/<library_id>/catalog.sqlite`、`inplace/<library_id>/state_attachments/`、`inplace_registry.json` | Rust (`trove-store`) | In-Place 原位模式权威 SQLite 目录、冲突扫描唯一边界、库外附件与重连注册表（零污染用户目录；保留 Time Machine） |
| `backups/` & `backups/conflict-archive/` | Rust (`trove-store`) | Schema 升级前强制 `VACUUM INTO` 热备与云同步冲突化解归档（保留备份） |
| `snapshots/<library_id>/` | Rust (`trove-write`) | 按需热快照及恢复前自动回退热备（保留备份） |
| `locks/<library_id>.lock` | Native / Rust (`trove-write`) | 库级跨进程排他 `flock` 写锁 |
| `phash/<library_id>.sqlite` & `watch-state/ledger.sqlite` | Rust (`trove-store/src/aux_db.rs`) | SQLite 有界 LRU 64-bit dHash 感知哈希缓存与 Watch 文件夹去重账本 |
| `thumbcache/{native,slow,waveforms,artboards}/` | Native (`Render/` / `Core/`) | 分页 L0 `mmap` 图集（Apple Silicon ASTC 8×8 `TL04`/`TI04`；Intel/AMD GPU 自动回退 BC7 Mode 6 `TLB4`/`TIB4`）、慢路径缩略图 LRU（512 MiB 上限）、声波峰值与画板缩略图（自动排除 Time Machine） |
| `models/<packId>/`、`runtimes/`、`semantic/<libKey>/{,keyframes/}`、`facecache/<libKey>/vec/`、`vision/<libKey>/` | Native (`AI/`) / Rust (`trove-core`) | CoreML 模型、外置多媒体运行时、主图/关键帧/人脸三路分区纯 Rust `mmap VecIndex` 与二进制 FeaturePrint（自动排除 Time Machine） |
| `spotlight/<libraryKey>.json` | Native (`CoreSpotlightIndexer`) | CoreSpotlight 增量 FNV-1a 内容指纹状态（Private Vault 零记录；自动排除 Time Machine） |
| `video-resume/positions.json`、`vault-folders/<library_key>.json`、`moodboard_excerpts/`、`shelf-state/`、`sidebar-state/`、`video-bookmarks/` | Native (`Core/` / `Views/`) | 视频 2k LRU 续播、`EagleLegacy` 专用私密文件夹库外映射（0 字节入 `.library`）、情绪板摘页与工作区持久状态（保留备份） |
| `extension/` | Native (`IngestManager`) | 从 `TroveNative.app/Contents/Resources/TroveExtension.zip` 自动解压的 Chromium MV3 扩展 v4 安装目录 |
| `watch-rules/`、`watch-rules.json`、`ingest-config.json`、`ingest-token.txt`、`ingest-runtime.json`（`0o600`）、`collect-rules.json`、`tmp/conflict-stage/`、`logs/` | Rust (`trove-ingest`) / Native | 按库隔离 Watch 规则、9 端点采集与语义桥接发现、21 站原图规则、`NSFileVersion` 暂存与诊断日志（`tmp/`、`logs/` 自动排除 Time Machine） |
| `m2-journal/`、`libindex/`、`v7_meta/`、`ocr/`、`library_registry.json`、`library.txt`、`recent-libraries.json` | Native / Rust / Legacy | Legacy 撤销日志、`.rcache` 缓存（`libindex/` 自动排除 Time Machine）、Eagle 兼容状态与库历史 |
