# Trove 接口、契约与使用参考

本文档记录 Trove **`v0.9.0`** 跨栈**稳定外部契约、78 函数 C-ABI、57 Rust Actions、内嵌 9 端点与 HTTP v2 协议、统一 MCP 2.0（19 只读 / 59 全量工具 + 原地 `--mcp`）、查询 DSL v3 与 70 条件属性、原生 iCloud Drive 同步、`trove://` 深度链接、统一 `trove` CLI 与工具脚本参数及快捷键**。所有动态清单均以代码文件或运行期自省接口为唯一真源，由 `tools/check_ssot.py` 自动核验。

---

## 1. 代码单一事实源与运行期自省入口

| 契约类型 | 代码唯一真源 | 运行期 / CLI 自省方式 |
| --- | --- | --- |
| **版本号与 `SERVER_ID`** | `trove-rs/Cargo.toml`（主源）& `src/eagle_version.py` | `python3 -X utf8 tools/sync_version.py --check`（共 **7** 处目标同步） |
| **全仓 SSoT 与分级验证门禁** | `tools/check_ssot.py` & `tools/gate.sh` | `./tools/gate.sh fast\|swift\|rust\|release` / `python3 -X utf8 tools/check_ssot.py --strict --require-app` |
| **正交三维全资产分类（184 扩展名）** | `trove-rs/crates/trove-types/src/{taxonomy,lib}.rs` ↔ `Core/{AssetTaxonomy,LibraryModels}.swift` | `summary_json["extTable"]` / `workflow_get_json("taxonomy")` / `check_ssot.py` 全量 184==184 校验 |
| **C-ABI FFI（78 函数）** | `trove-rs/crates/trove-ffi/include/trove_ffi.h` | 字节级同步副本：`native/TroveMac/Sources/CTroveFFI/include/trove_ffi.h` |
| **内嵌 Loopback 采集与语义桥接（9 端点）** | `trove-rs/crates/trove-ingest/src/http_loopback.rs` | `GET http://127.0.0.1:8770/api/health` & `STATE_DIR/ingest-runtime.json` |
| **HTTP v2 路由（Rust 72 条）** | `trove-rs/crates/trove-server/src/main.rs` | `GET http://127.0.0.1:8770/api/capabilities` |
| **HTTP 路由（Legacy Python，维护冻结）** | `src/m1-viewer/api_routes.py` | `GET http://127.0.0.1:8770/api/capabilities` |
| **领域动作（Rust 57 / Legacy 26）** | `trove-rs/crates/trove-write/src/actions/catalog.rs` ↔ `src/eagle_action_registry.py` | `GET /api/actions`、MCP `actions` 工具、`python3 -X utf8 tools/action.py --list` |
| **条件构建器属性（70 项）** | `trove-rs/crates/trove-conditions/src/spec.rs` | `GET /api/conditions/fields`（含视频/观看足迹/域/特征/字体/音频/3D/AI/代码/页数/EXIF/本体） |
| **双语本地化（5,556 + 229 键 1:1）** | `native/TroveMac/Resources/{en,zh-Hans}.lproj/Localizable.strings` & `extension/_locales/{en,zh_CN}/messages.json` | `tools/check_ssot.py --strict` 自动校验键集合完全相等 |
| **Native AI 模型与外置运行时清单** | `native/TroveMac/Sources/TroveNative/AI/AIModelManager.swift` | 应用内 `⌘⌥A` 打开智能中心 |

---

## 2. C-ABI FFI 契约总览（`trove-ffi`，78 个 `extern "C"` 函数）

完整函数签名与内存所有权以 `trove-rs/crates/trove-ffi/include/trove_ffi.h` 为准；Swift 侧由 `native/TroveMac/Sources/TroveNative/Bridge/{TroveFFIHandles,TroveIngestBridge,TroveLayoutHandle}.swift` 封装。所有 C 入口均经 `ffi_util.rs` 的 `ffi_guard` / `ffi_guard_else` 捕获 Rust panic（严格维持 `panic = "unwind"`），失败时写入线程局部诊断（`trove_last_error_json`），所有返回 `char *` 必须调用 `trove_string_free` 释放。当前严格使用 **78/78** 槽位（0 余量）。

| 功能分组 | 数量 | 核心导出符号与数据契约 |
| --- | :---: | --- |
| **库生命周期、覆盖层与写竞态时间戳** | 12 | `trove_lib_open` / `free` / `rev` / `cache_hit` / `item_count` / `is_writable` / `reload` / `summary_json` / `last_self_write_ms`、`trove_lib_set_ocr_json`、`trove_lib_replace_people_json`、`trove_lib_oklab_similar_json` |
| **`.trovelib` 生命周期、真 Redo 与异步迁移** | 9 | `trove_lib_create_managed_json`、`trove_lib_probe_json`、`trove_redo_json`、`trove_lib_history_state_json`、`trove_lib_checkpoint`、`trove_migrate_eagle_start`、`trove_migrate_{poll_json,cancel,free}` |
| **In-Place 原位、SQLite 工作流与零槽位控制面** | 4 | `trove_lib_open_inplace`、`trove_lib_reconcile_paths_json`、`trove_lib_workflow_{get,mutate}_json`（复用 `sync_status`/`sync_dataless_stats`/`sync.*`、`watch_stats`/`vault_folders`/`video_bookmarks`、`taxonomy`/`font_families`/`font.set_activated`/`archive_entries:*`、`layout_v4_sections`/`pack.import`） |
| **内嵌采集、Watch 与流式导入** | 15 | `trove_ingest_runtime_{create,free}`、`trove_ingest_bind_library`、`trove_ingest_http_{start,stop,set_token}`、`trove_ingest_{status,collect}_json`、`trove_ingest_set_semantic_bridge`、`trove_watch_{configure_json,scan_now}`、`trove_import_{start_json,cancel,status_json,job_free}` |
| **原地 MCP 2.0 服务** | 1 | `trove_mcp_run_stdio`（支持 stdio 与 `--http`，由 `TroveNative.app --mcp` 与 `TroveVerify --mcp` 在 `NSApplication` 初始化前直接调用） |
| **Gemma BPE 分词器** | 3 | `trove_gemma_tok_load`（`TGEM2` 二进制缓存与 `u32` 驻留符号表）、`trove_gemma_tok_encode`、`trove_gemma_tok_free` |
| **查询与分面统计** | 7 | `trove_query_run_v2`（`sort == "__count_only__"` 走 O(1)/零分配快路径）/ `free` / `total` / `total_bytes` / `item_idx` / `pos_for_item`、`trove_query_facets_json` |
| **视图元与 V3/V4 批量布局** | 5 | `trove_lib_set_view_meta_json`、`trove_layout_compute_v3`、`trove_layout_compute_rungs_v3`、`trove_layout_free`、`trove_layout_compute_v4`（计算核心位于 `trove-core/src/layout.rs` `opt-level="s"`；`TroveCardRectV4` 72 B：`double y`、`uint64_t item_uid`、`ext_code`、`domain_repr`、`grammar_compound`、`media_flags=traits_lo32`；支持 `TroveLayoutParamsV3.mode = 7` 胶片条带与 `lens_flags`） |
| **批量 ID、增量 Delta、视口标题、混合卡片 Slab 与错误诊断** | 13 | `trove_lib_all_item_ids_blob` / `trove_id_blob_free`、`trove_item_{media_info,caption_utf8,thumb_path,original_path,id,brief_json,detail_json}`、`trove_lib_delta_since_rev`、`trove_items_captions_slab`、**`trove_items_card_meta_slab`**（#78：流式 JSON 写入、含 bit 6 `videoSummary`，纯位图卡 0 字节切片）、`trove_last_error_json` |
| **纯 Rust `mmap` 量化向量引擎** | 4 | `trove_vec_open`、`trove_vec_free`、`trove_vec_upsert_batch`、**`trove_vec_search_scoped_rrf`**（1-bit Hamming + mmap INT8 余弦 + Scope-Aware Hybrid RRF；**零槽位复用** `mode="get_vector"` 单条目向量读取与 `mode="near_duplicates"` 视觉近重复聚类 [严格按 `allowedUids` 隔离私密空间]） |
| **写事务、撤销与系统集成** | 5 | `trove_item_update_json`、`trove_undo_json`、`trove_action_run_json`（直通 **57** Rust Action + `dry_run`）、`trove_reveal_item`、`trove_string_free` |

---

## 3. HTTP 协议约定：内嵌 9 端点采集服务 vs `trove-server` v2（72 路由）

### 3.1 内嵌 Loopback 采集与语义桥接端点（`TroveNative.app` · `trove-ingest`，零 Python）

`TroveNative.app` 启动时自动在进程内拉起 Rust loopback 服务（首选 `127.0.0.1:8770`，冲突自动顺延 `8771..=8779`，多窗口由 `WorkspaceWindowManager` 统一单端口协调），并原子写入 `0o600` `STATE_DIR/ingest-runtime.json`，供 Chromium MV3 扩展 v3 与 MCP 语义桥接直连：

- **防饥饿与安全边界（复用 `trove_core::net_guard`）**：
  - 固定 **8 线程工作池** + 独立并发信号量 `SlotGuard`（`POST /api/collect*` `max = 2`、`POST /api/ai/semantic-search` `max = 4`，超限 `429`）；
  - `Connection: close`、零 CORS 头、`Host` 白名单（缺 `Host` 直拒）、拒绝 `Transfer-Encoding`（`400`）、`header <= 16 KiB`（`431`）、可选常量时间 `X-Trove-Token`（`401`）；
  - `OriginPolicy::LOOPBACK_WITH_EXTENSIONS`：`chrome-extension://` / `moz-extension://` / `safari-web-extension://` 来源优先放行，同时严格阻断普通网页跨站请求（`403`）；
  - **分级请求体上限**：常规端点 **`<= 4 MiB`**；`POST /api/collect/asset` **`<= 6 MiB`**（支持 4 MiB Retina 预览 Base64）；`POST /api/collect/upload` **`<= 24 MiB` HTTP 请求体**（对应 **`<= 16 MiB`** 解码后原始媒体或清洗后 `web_archive`）；
  - **Private Vault 零泄漏过滤**：私密空间锁定态下，`/api/library`、`/api/folders`、`/api/tags` 与 `/api/collect/check` 全部 fail-closed 过滤私密目录与私密素材。
- **精确 9 端点白名单**（不暴露 `/api/stats`、`/api/shutdown`、`/file/*`，统一返回 `404`）：

| 端点 | 认证 | 说明与契约 |
| --- | :---: | --- |
| `GET /api/health` | 公开（按 Token 脱敏） | 返回 `{ok, engine, version, host, port, capabilities(9项: tags, collect_check, collect_upload, collect_asset, semantic_search, collect_bookmark, collect_snippet, collect_palette, collect_archive), tokenRequired, authenticated, libraryName, library}` |
| `GET /api/library` | 需 Token（若开启） | 返回当前绑定库摘要（过滤锁定私密空间计数）；未打开库时返回 `503 no_library` |
| `GET /api/folders` | 需 Token（若开启） | 返回 `{flat, tree}`（过滤锁定私密目录）供扩展拖放与采集目标选择 |
| `GET /api/tags` | 需 Token（若开启） | 返回全库标签计数表（过滤锁定私密空间素材）供扩展 v3 标签自动补全 |
| `POST /api/collect` | 需 Token（若开启） | URL 批量采集（单批 `<= 200` 项，6 路并发 IP 钉扎防 SSRF，14 站原图规则、URL 去重与 `annotation` 透传） |
| `POST /api/collect/check` | 需 Token（若开启） | 扩展预查重接口，批量校验 URL/哈希是否已在库内并返回重复角标状态（锁定私密素材不泄露） |
| `POST /api/collect/upload` | 需 Token（若开启） | 二进制媒体截图/Blob 入库（常规通道严拒 `text/html`，透传 `annotation`），或显式 `kind="web_archive"` 经 O(N) 零分配清洗后的防 404 离线网页归档（HTTP `<= 24 MiB` / 原始 `<= 16 MiB`，置 `SANDBOX_ACTIVE`） |
| `POST /api/collect/asset` | 需 Token（若开启） | 轻量虚拟资产采集（HTTP `<= 6 MiB`）：`bookmark`（In-Place 封面落 `state_attachments/` 零污染）、`snippet`（文案/代码/Prompt 自动识别 `{{var}}` 入 FTS5）、`palette`（1..=32 色 + OKLab + `cssVariables`） |
| `POST /api/ai/semantic-search` | 需 Token（若开启） | 本地 MCP 语义桥接：脱离 `Library` 锁调用 Swift `TroveSemanticBridgeCallback` 执行 ANE SigLIP 2 检索，返回后在 Rust 侧执行二次 `mcp_context=true` 零泄漏过滤 |

### 3.2 独立 `trove-server` v2（72 路由）安全、流式传输与实时扩展

- 在 `trove-rs/crates/trove-server/src/main.rs` 注册 **72 条**路由（36 GET + 36 POST），支持 `.trovelib` / In-Place（`--inplace`）/ `.library`，全写路径透传 `Option<&Library>` O(K) 增量同步；
- `/file/{id}` 采用异步 64 KiB 恒定内存 `FileRangeStream` 流式传输（完整支持 `200`/`206`/`416`/`HEAD` 与精确 `Content-Length`，大视频/RAW 零整文件缓冲）；
- `POST /api/action` 在 `dry_run == true` 或只读动作下免持 `write_mutex`（消除读操作写锁竞争）；
- 提供 **SSE 实时事件流**（`GET /api/events`）；安全边界复用 `trove_core::net_guard`，强制 `host_allowed_for(None) == false`、支持 `--token SECRET` 全接口鉴权与 **`--review-token SECRET`**（严格只读审片令牌）。

---

## 4. 统一领域动作（57 条）、MCP 2.0、工作流 KV、iCloud 与深度链接

### 4.1 领域动作注册表（Rust **57** 条 · `trove-write/src/actions/catalog.rs`）

- **核心与组织管理（18）**：`folder.{create,rename,delete,move,sort,set_order_by,set_privacy,list}`、`smartfolder.{create,update,delete}`、`tag.{set,rename,merge,delete,list}`、`taggroup.{create,update,delete}`
- **条目编辑与导入（6）**：`item.{update,batch_update}`、`import.{files,tree}`（同步探测 `.nfo` 侧车）、`rename.{item,batch}`（`rename.batch` 支持 `{name}/{date}/{camera}/{w}/{h}/{folder}/{seq}/{ext}` 模板；In-Place 默认 `rename_disk=false`）
- **虚拟资产、复合包、关联与归档透视（12）**：`virtual.{create,update,materialize}`、`compound.{group,dissolve,set_primary,edit_members,reconcile}`（均经 `with_locked_writable_store` 强制 `flock` + 写守卫）、`asset.{set_traits,link}`、`archive.{list,extract_entry}`（防 zip-slip/symlink/解压炸弹，禁写原位目录）
- **回收站与真撤销/重做（7）**：`trash.{move,restore,remove_catalog,empty,list}`、`undo`、`redo`
- **查询、查重与 Export 2.0（4）**：`condition.filter`、`dup.{find,merge}`（`exact` + Multi-Probe LSH 64-bit dHash `similar`，跳过 `SF_DATALESS` 并回报 `skipped_cloud_evicted`）、`export.transform`（`original`/`jpeg`/`png`/`webp`/`heic`、`max_size`、`quality`、`preserve_folders`、`strip_metadata`、`color_profile: preserve(默认)|srgb|p3`、`keep_original_format_on_resize`、`filename_template`；强制目录继承 `is_rec_mcp_hidden` 隐私过滤；纯 Rust VP8L WebP 编码；支持虚拟资产物化、复合伴生成员导出及 `datalessItems`/`datalessBytes` 预检）
- **维护、快照、XMP 与冲突化解（10）**：`missing.relink`、`snapshot.{create,list,restore}`、`library.{health_check,compact}`、`xmp.sync`（`import|export|both`）、`conflict.{inspect,resolve}`（支持 `extraConflictPaths` 传入 `NSFileVersion` 副本、In-Place 同扫 `canon_root` 与 `STATE_DIR/inplace/`、四策略 `merge_latest|keep_primary|keep_conflict|keep_both`，归档至 `STATE_DIR/backups/conflict-archive/` 并校验 `PRAGMA integrity_check`）

### 4.2 统一 MCP 2.0 服务（`TroveNative.app --mcp` & `trove-mcp`）与 `NO_MCP` 隐私隔离

- **原地入口与双传输**：`TroveNative.app/Contents/MacOS/TroveNative --mcp` 在 `NSApplication` 初始化前直接调用 `trove_mcp_run_stdio`（零 GUI、零额外包体），与独立 `trove-mcp` / `trove mcp` 共用单一引擎（零 `ureq` 依赖）；自动协商 `2025-03-26` / `2025-06-18` / `2024-11-05`，默认 stdio 换行分隔，支持 `--http 127.0.0.1:<port> [--token SECRET]` Streamable HTTP（`OriginPolicy::MCP_STRICT`）。
- **工具集（19 只读 / 开启 `--allow-write` 共 59 工具）**：
  - **只读与分析（19）**：`library_info`、`stats`、`library_health_check`、`search_items`、`item_get`（含 `payload`/`members`/`domainMeta`/`links` 与 ComfyUI `workflowJson`）、`item_thumbnail`、`ocr_search`、`workflow_query`、`semantic_search`、`color_similar`（别名 `color_search`）、`people_list`（别名 `list_people`）、`list_folders`、`list_tags`、`duplicates`、`actions`、`prompt_render`、`text_search`、`compound_members`、`archive_inspect`；
  - **写扩展（+40，全部默认 `dry_run=true`）**：`item_update` + 37 个非受限写 Action 派生工具（`OnceLock` 缓存）+ `moodboard_create` + `stack_create`（总计 **59** 工具）。
- **一键客户端配置（5 客户端）**：设置「MCP 服务」与「智能中心」共享 `MCPSettingsController` / `MCPConfigManager`（含 DMG/AppTranslocation 路径守卫与实时入口探测），一键安全合并 Claude Desktop / Cursor / Claude Code / Antigravity / Raycast 配置（写入前留 `.bak` 备份）。
- **Resources & Prompts**：3 静态资源（`trove://library/summary`、`trove://moodboards`、`trove://prompts`）+ 5 URI 模板（`trove://item/{id}/{thumb,workflow_json,payload,members,transcript}`）+ 3 Prompts（`curate_review`、`aigc_audit`、`organize_inbox`）。
- **`NO_MCP` fail-closed 隐私零泄漏铁律**：
  1. 文件夹 `mcp_visible=0`（向下继承，多归属 fail-closed）或单资产 `NO_MCP` 位在所有工具、缩略图、语义检索、色板相似、人物统计、Resources 与 `item_get` 零泄漏且零存在性侧信道，`asset_links` 双向隐匿；
  2. 严格封堵 **12** 个受限管理/写盘动作（`is_mcp_restricted_action`）：`folder.set_privacy`、`snapshot.{create,list,restore}`、`trash.remove_catalog`、`library.compact`、`conflict.{inspect,resolve}`、`xmp.sync`、`virtual.materialize`、`archive.extract_entry`、`compound.reconcile`；
  3. `undo`/`redo` 前强制检查栈顶 `undo_log`（含全部 v3 原语），涉及隐藏资产/目录或隐私变更立即 fail-closed 拒执行。

### 4.3 原生 iCloud Drive 同步与 `workflow_kv` 零槽位控制面（严守 `78/78` C-ABI）

- **`trove_lib_workflow_mutate_json`**：
  - 只读豁免云同步操作（仍经 `ffi_guard` + 写锁串行化）：`sync.suspend_store`、`sync.resume_store`、`sync.reopen_if_replaced`、`sync.set_device_info`；
  - 零 `undo_log` 污染工作流状态操作：`watch_stats.{record,update,reset,delete}`、`vault_folders.set`、`video_bookmarks.*`、`font.set_activated`。
- **`trove_lib_workflow_get_json`**：`sync_status`、`sync_dataless_stats`（纯 `<1 µs` `lstat` 扫描）、`watch_stats`、`vault_folders`、`video_bookmarks`、`taxonomy`、`font_families`、`archive_entries:<id>`。
- **`trove_lib_summary_json` & `trove_lib_probe_json` 云同步附加字段**：`cloudProvider`、`isCatalogDataless`、`storeSuspended`、`dataVersion`、`lastWriterDevice`、`lastWriterHost`、`lastWriterTsMs`。
- **多机软租约与释放红线**：仅在云端 `.trovelib` 写 `attachments/sync-leases/<device_id>.json`（事件驱动，90s 过期自愈，`.trovepack` 跳过）；`evictLocalCopy` 硬禁释放未上传文件及 `catalog.sqlite*`/`manifest.json`/租约；In-Place 拒绝直接挂载 `~/Library/Mobile Documents` 根目录。
- **Tier 2 可选签名**：默认空 `tools/entitlements.plist`（Tier 1 100% 原生可用）；传入 `TROVE_CODESIGN_IDENTITY` + `TROVE_PROVISIONING_PROFILE` 时由 `build_native_mac_app.sh --apply-icloud-profile` 统一嵌入描述文件并应用 `tools/entitlements.icloud.plist` 解锁 `NSUbiquitousKeyValueStore` 与 CloudKit。

### 4.4 `trove://` URL Scheme 与 Finder 文档类型契约（`Info.plist` & `AppLifecycleServices.swift`）

- **`trove://` 深度链接路由**（锁定态私密空间文件夹与资产均 fail-closed 拦截提示）：
  - `trove://item/<id>` 或 `trove://item?id=<id>`：跨活跃/多窗口定位选中素材并打开灯箱；
  - `trove://scope/<all|inbox|unfiled|untagged|missing|cloudonly|trash|pick|reject|stacks|people|moodboards>` 及带参路由 `trove://scope/{folder,tag,smart,person}/<arg>`：切换侧栏范围；
  - `trove://open?path=<encodedPath>`：校验并打开 `.trovelib`、`.library` 或已注册原位目录；
  - `trove://settings[/<general|browsing|intelligence|ingest|mcp|sync>]`：聚焦设置窗口并定位至指定标签页。
- **Finder 文档类型（`CFBundleDocumentTypes`）**：`.trovelib`（Owner / `com.trove.library`）、`.library`（Alternate / `com.trove.eagle-library`）、`.trovepack`（Owner / `com.trove.pack`）、`.eaglepack`（Alternate / `com.trove.eagle-pack`）。

---

## 5. 查询 DSL v3 与 70 项条件属性契约

- **布尔组合、括号与排序**（`trove-core/src/query.rs`）：支持显式 `OR`、分组括号 `(...)`、否定分组 `-(...)` 与前缀 `-` / `!=` 否定；支持常规排序、随机排序与视频观看足迹排序，且 `sort == "__count_only__"` 对纯单索引查询走 O(1) 零分配快路径（实测 `0.011 ms`）。
- **标签本体展开**：`tag:` 查询与条件求值自动按 `tag_synonyms` 与 `tag_parents` 展开同义词与父子层级标签。
- **字段前缀**：
  - **基础 / 摄影 / AI**：`tag:`、`ext:`、`type:`、`folder:`、`person:`、`name:`、`url:`、`annotation:`、`triage:`、`color:`、`camera:`、`lens:`、`taken:`、`iso`、`aperture`、`shutter`、`focal`/`focalLength`、`duration`、`prompt:`、`model:`、`generator:`、`lora:`、`seed:`、`sampler:`、`steps`、`cfg`、`star`、`w`/`h`/`px`/`size`、`btime`/`mtime`/`createTime`/`timestamp`；
  - **全资产 v3**：`domain:`、`rep:`/`representation:`、`subtype:`、`trait:`/`has:`（含 `has:markers`/`log`/`audio`/`transcript`）、`compound:`、`members`、`font:`、`license:`、`cjk:`、`fontstyle:`、`bpm`、`key:`、`lufs`、`ucs:`、`tris`、`pbr:`、`arch:`、`lang:`、`pages`、`site:`；
  - **视频与观看足迹扩展**：`fps`、`codec:`、`bitrate`、`hasaudio:`/`silent`/`mute`、`log:`、`res:`、`ratio:`、`watched`/`unwatched`、`playcount`、`lastviewed`、`bookmarks`。
- **条件构建器属性（`trove-conditions/src/spec.rs` `PROPERTY_ORDER` 共 70 项）**：完整涵盖上述所有基础、摄影、AI、全资产与 10 项视频/观看足迹属性（`fps`、`videoCodec`、`aspectRatio`、`resolutionTier`、`videoBitrate`、`hasAudio`、`logProfile`、`videoBookmarks`、`playCount`、`lastViewedDays`）；求值由扁平 `PredNode` AST 驱动并通过 `uses_watch_stats()` 避免无关查询查表。
- **FTS5 v3 + OCR + 冷文本/书签/`.nfo` 短词兜底**：大库 `fts_assets` 索引 `ocr_text`、`body_text`、`domain_text` 并联动实时书签与 `.nfo` 文本；持久化 OCR 永不短路 FTS5；`< 50k` 库不自动建 FTS5；`< 3` 字符词元（如 1–2 字中文）强制走 Rust 内存子串 + `asset_text_content` SQL 兜底，0 漏检。

---

## 6. CLI 参考速查

```text
# 1. 统一 `trove` CLI（trove-rs/target/release/trove，10 大子命令，全支持 --json）
trove --version
trove search  <LIB> [--q QUERY] [--folder ID] [--tag TAG] [--ext EXT] [--sort btime_desc] [--limit N] [--json]
trove import  <LIB> <PATH...> [--folder ID] [--tags T1,T2] [--move] [--json]
trove export  <LIB> --out <DIR> [--format original|jpeg|png|webp|heic|dir|eagle]
              [--ids ID,... | --folder ID | --tag TAG | --q QUERY | --all]
              [--max-size PX] [--quality 1..100] [--preserve-folders] [--strip-metadata]
              [--color-profile preserve|srgb|p3] [--template FMT] [--no-xmp] [--mode clonefile|hardlink|copy] [--dry-run] [--json]
trove migrate --from <Old.library | InPlaceDir | Pack.eaglepack> --to <New.trovelib>
              [--mode clonefile|hardlink|copy] [--state-dir DIR] [--no-ai-cache] [--verify-sha256] [--dry-run] [--json]
trove pack    --from <Lib.trovelib> --to <Out.trovepack> [--ids ID,... | --folder ID | --tag TAG] [--include-deleted] [--json]
trove unpack  --from <In.trovepack> [--to <Out.trovelib> [--merge] | --inspect] [--json]
trove health  <LIB> [--state-dir DIR] [--json]
trove compact <LIB> [--state-dir DIR] [--json]
trove mcp     [...转发至同目录 trove-mcp]
trove serve   [...转发至同目录 trove-server]

# 2. TroveMac Native 生产应用、原地 --mcp 与公开发行脚本
open dist/TroveNative.app --args "<path.trovelib | path.library | folder>"
./dist/TroveNative.app/Contents/MacOS/TroveNative --mcp --lib <LIB> [--allow-write] [--state-dir DIR] [--gui-url URL]
./tools/build_native_mac_app.sh [--with-verify | --verify-only | --repack-icons] [--fast-verify] [--skip-rust] [--skip-sign] [--icon-variant f1|f3] [OUT_DIR]
./tools/build_native_mac_app.sh --apply-icloud-profile <APP> <PROFILE>
#   可选体积硬上限: TROVE_MAX_APP_KB=25600（默认 0 仅 25.0 MiB 预警）
#   可选 Tier 2 iCloud 签名: TROVE_CODESIGN_IDENTITY=... TROVE_PROVISIONING_PROFILE=/path/to/profile.provisionprofile
./tools/release_mac_dmg.sh [--dry-run] [--skip-build] [--app PATH] [--out DIR] [--version VER]

# 3. TroveVerify 独立验证/E2E/500k 压测工具（支持 --help）
TroveVerify --mcp --lib <LIB> [--allow-write] [--state-dir DIR] [--gui-url URL]
TroveVerify --e2e-suite [--suite all|core|fast|assets|storage|import|clipboard|ingest|watch|p01|actions|media|v08|p1|icloud|v09_base|p1_visual_font|p2_motion_audio|p3_spatial_tools|p4_text_web_archive] [--out PATH]
TroveVerify --scale-500k-stress [--items 500000] [--out PATH]
TroveVerify --live-ui-test --day0 [OUT_DIR] | <lib> [OUT_DIR]

# 4. 独立 Rust HTTP v2 与 MCP 2.0 服务
./trove-rs/target/release/trove-server <LIB> [--inplace] [--port 8770] [--state-dir DIR] [--token SECRET] [--review-token SECRET] [--read-only] [--no-open]
./trove-rs/target/release/trove-mcp --lib <LIB> [--inplace] [--state-dir DIR] [--allow-write] [--gui-url URL] [--http 127.0.0.1:8775] [--token SECRET]

# 5. 分级门禁、SSoT 与版本同步工具
./tools/gate.sh <fast|swift|rust|release> [--suite SPEC] [--with-app] [--full-opt] [--out PATH] [--with-day0] [--with-500k]
python3 -X utf8 tools/sync_version.py [--check] [--source auto|cargo|python]
python3 -X utf8 tools/check_ssot.py [--strict] [--skip-app | --require-app] [--max-readonly-guard 0] [--max-app-mib MIB] [--json]
```

---

## 7. 快捷键参考

### 7.1 TroveMac Native（真源：`App/MainApp.swift`、`Views/ContentView.swift` & `Render/MetalWallHostView+Interaction.swift`）

| 分类 | 快捷键 | 动作 |
| --- | --- | --- |
| **库与窗口** | `⌘N` / `⇧⌘N` / `⌥⌘N` / `⌘O` / `⇧⌘O` / `⌥⌘O` / `⌘⇧I` / `⌘⇧R` / `⇧⌘E` | 新建 `.trovelib` / 新建独立窗口 / 新建文件夹或虚拟合集 / 打开资源库 / 在新窗口打开资源库 / 挂载原位目录 / 导入文件或文件夹 / 刷新或原位对账 / Export 2.0 导出 |
| **导航与检索** | `⌘[` / `⌘]` / `⌘F` / `⌘K` / `⌘⇧F` / `⌘⇧S` / `⌥⇧⌘R` | 后退 / 前进 / 聚焦搜索框 / 快速跳转 / 筛选栏 / AI 语义检索 / 重新随机排序 |
| **隐私与安全** | **`⌘⇧H`** / **`⌘⇧L`** | **老板键隐私遮罩（全局主窗+独立舞台+悬浮板，同时静音暂停视频/序列）** / **立即锁定私密空间（Private Vault）** |
| **撤销与重做** | `⌘Z` / `⇧⌘Z` | 撤销 / 真重做（文本框聚焦时自动放行原生文本撤销/重做） |
| **双向剪贴板** | `⌘C` / `⌘V` / `⌥⇧⌘V` / `⌘⌥C` | 复制多表示供设计软件直贴 / 4 级粘贴入库 / 粘贴为副本 / 复制文件路径 |
| **布局与缩放** | `⌘1`–`⌘4` / `⌘=` / `⌘-` / `⌘0` / 方向键 / `PageUp·Down` / `Home·End` | 瀑布流·网格·等高·列表（同步 `WorkspaceLens`） / 缩放与重置列宽 / 选中导航（`⇧` 扩选） |
| **面板、整理与 AI** | `⌘J` / `⌘⌥I` / `B` / `⌘⌥A` / `⌘⇧T` / `⌘⇧B` / `⌘⇧D` / `⌘⇧A` / `⌘⇧M` / `⌥⌘P` | 视图选项（含 HDR·EDR 指示灯与悬停实播）/ 检查器 / 暂存架 / 智能中心 / **标签管理…** / **批量重命名…** / **查找重复与相似素材…** / 手动规则集 / 情绪板 / 悬浮置顶参考板（穿透锁定态首次按自动解锁） |
| **审图与灯箱舞台** | `Space` / `Enter` / `⌥Space`·`⌘Y` / `0`–`5` / `P` / `X` / `U` / `⌘G` / `⌘⇧G` / `C` / `N` / `J`·`K`·`L` / `I`·`O` / `⌘⇧C` | Trove 内置灯箱（Space/Enter/双击可在设置「浏览与画布 → 预览与打开方式」独立配置）/ 系统 QuickLook / 评分 / Pick·Reject·清除 / 叠放与拆散 / 双图对比（含分屏卷帘·洋葱皮·多视频对比）/ 暗房集中审视 / 视频变速与 A-B 循环 / **视频复制当前帧** |
| **素材操作** | `⌘A` / `⌘⌫` / `⌘⌥R` / `Esc` | 全选 / 删除（In-Place 弹安全确认：默认仅索引隐藏，次级移废纸篓）/ Finder 显示 / 退出浮层或清空选区 |

### 7.2 Legacy Web UI（维护冻结态，真源：`src/m1-viewer/assets/keys.js`）

| 命令 ID | 说明 | macOS 显示 | Windows / Linux |
| --- | --- | --- | --- |
| `nav.back` / `nav.fwd` | 后退 / 前进 | `⌥←` / `⌥→` | `Alt+←` / `Alt+→` |
| `view.all` .. `missing` | 切换视图（全部/未分类/无标签/最近/随机/回收站/缺失） | `⌘1` / `2` / `3` / `4` / `5` / `7` / `8` | `Ctrl+1` .. `8` |
| `tag.manage` / `people.open` | 标签管理 / 人物页 | `⌘6` / `⌘⇧P` | `Ctrl+6` / `Ctrl+Shift+P` |
| `layout.grid` / `justified` / `masonry` / `list` | 切换 4 种布局 | `⌥1` / `2` / `3` / `4` | `Alt+1` / `2` / `3` / `4` |
| `panel.sidebar` / `panel.inspector` | 折叠侧栏 / 检查器 | `⌘⌥1` / `⌘⌥2` | `Ctrl+Alt+1` / `Ctrl+Alt+2` |
| `search.focus` / `search.quick` | 聚焦搜索 / 快速浮层 | `⌘F` / `⌘J` | `Ctrl+F` / `Ctrl+J` |
| `zoom.in` / `zoom.out` / `zoom.reset` | 放大 / 缩小 / 复位 | `⌘=` / `⌘-` / `⌘0` | `Ctrl+=` / `Ctrl+-` / `Ctrl+0` |
| `viewer.*`（大图内） | 翻页 / 1:1 / 旋转 / 幻灯 / 回收 | `←/→`、`0`/`1`、`R`、`F5`、`⌫/Del` | 同左（`Delete`） |
