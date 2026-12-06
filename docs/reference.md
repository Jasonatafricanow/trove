# Trove 接口、契约与使用参考

本文档记录 Trove **`v0.9.5`** 跨栈**稳定外部契约、78/78 零槽位四大控制面、57 Rust Actions、内嵌 9 端点与 HTTP v2（76 路由）、统一 MCP 2.5（23 只读 / 68 全量工具、`--toolset`、双向 `roots`、接触表与多库热切）、查询 DSL v3 与 82 条件属性（含双语相对日期）、原生 iCloud Drive 同步、Apple Photos 零拷贝同步、`trove://` 8 路深度链接 + 4 条 `NSServices`、单包内置 14 子命令 `trove` CLI、Raycast 3 命令、零 Sparkle Appcast v2 与快捷键**。所有动态清单均以代码文件或运行期自省接口为唯一真源，由 `tools/check_ssot.py` 自动核验。

---

## 1. 代码单一事实源与运行期自省入口

| 契约类型 | 代码唯一真源 | 运行期 / CLI 自省方式 |
| --- | --- | --- |
| **版本号与 `SERVER_ID`** | `trove-rs/Cargo.toml`（主源）& `src/eagle_version.py` | `python3 -X utf8 tools/sync_version.py --check`（共 **7** 处目标同步） |
| **全仓 SSoT 与分级验证门禁** | `tools/check_ssot.py` & `tools/gate.sh` | `./tools/gate.sh fast\|swift\|rust\|release` / `python3 -X utf8 tools/check_ssot.py --strict --require-app` |
| **正交三维全资产分类（184 扩展名）** | `trove-rs/crates/trove-types/src/{taxonomy,lib}.rs` ↔ `Core/{AssetTaxonomy,LibraryModels}.swift` | `summary_json["extTable"]` / `workflow_get_json("taxonomy")` / `check_ssot.py` 184==184 校验 |
| **C-ABI FFI（78/78 函数）** | `trove-rs/crates/trove-ffi/include/trove_ffi.h` | 字节级同步副本：`native/TroveMac/Sources/CTroveFFI/include/trove_ffi.h` |
| **内嵌 Loopback 采集与语义桥接（9 端点）** | `trove-rs/crates/trove-ingest/src/http_loopback.rs` | `GET http://127.0.0.1:8770/api/health` & `STATE_DIR/ingest-runtime.json` |
| **HTTP v2 路由（Rust 76 条）** | `trove-rs/crates/trove-server/src/main.rs` | `GET http://127.0.0.1:8770/api/capabilities` |
| **HTTP 路由（Legacy Python，维护冻结）** | `src/m1-viewer/api_routes.py` | `GET http://127.0.0.1:8770/api/capabilities` |
| **领域动作（Rust 57 / Legacy 26）** | `trove-rs/crates/trove-write/src/actions/catalog.rs` ↔ `src/eagle_action_registry.py` | `GET /api/actions`、MCP `actions` 工具、`trove action --list` |
| **条件构建器属性（82 项）** | `trove-rs/crates/trove-conditions/src/spec.rs` | `GET /api/conditions/fields`（含画质/VLM/版本数/血缘/C2PA/视频/域/特征/字体/音频/3D/AI/代码/页数/EXIF/本体） |
| **双语本地化（6,487 + 270 键 1:1）** | `native/TroveMac/Resources/{en,zh-Hans}.lproj/Localizable.strings` & `extension/_locales/{en,zh_CN}/messages.json` | `tools/check_ssot.py --strict` 自动校验双语键集合完全相等 |
| **扩展 v4（21 站）& Raycast（3 命令）** | `extension/sites/*.js` & `integrations/raycast/package.json` | `tools/check_ssot.py --strict` 自动校验 21 站适配器、4 命令与 Raycast 3 命令轻依赖 |
| **Native AI 模型与外置运行时清单** | `native/TroveMac/Sources/TroveNative/AI/AIModelManager.swift` | 应用内 `⌘⌥A` 打开智能中心 |

---

## 2. C-ABI 78/78 零槽位契约与四大控制面（`trove-ffi`）

完整函数签名与内存所有权以 `trove-rs/crates/trove-ffi/include/trove_ffi.h` 为准；Swift 侧由 `native/TroveMac/Sources/TroveNative/Bridge/{TroveFFIHandles,TroveIngestBridge,TroveLayoutHandle}.swift` 封装。所有 C 入口均经 `ffi_util.rs` 的 `ffi_guard` 隔离 `panic = "unwind"` 并在失败时写线程局部 `trove_last_error_json`，返回 `char *` 须调用 `trove_string_free`。当前严格锁死 **78/78** 槽位（0 余量）：

| 功能分组 | 数量 | 核心导出符号与 v0.9.5 零槽位数据契约 |
| --- | :---: | --- |
| **库生命周期、覆盖层与写竞态时间戳** | 12 | `trove_lib_open` / `free` / `rev` / `cache_hit` / `item_count` / `is_writable` / `reload` / `summary_json` / `last_self_write_ms`、`set_ocr_json`、`replace_people_json`、`oklab_similar_json` |
| **`.trovelib` 生命周期、真 Redo 与异步迁移** | 9 | `create_managed_json`、`probe_json`、`trove_redo_json`、`history_state_json`、`checkpoint`、`trove_migrate_eagle_start`、`trove_migrate_{poll_json,cancel,free}` |
| **In-Place 原位与零槽位工作流控制面** | 4 | `trove_lib_open_inplace`、`reconcile_paths_json`、**`trove_lib_workflow_{get,mutate}_json`**（承载 iCloud `sync_*`、Apple Photos 同步、`watch_stats`/`vault_folders`/`video_bookmarks`、**`asset_quality.batch_upsert`**、**`asset_ai_enrichment.batch_upsert`**、**`asset_text.{replace,<id>}`**、**`video_keyframes.{replace,<id>}`**、**`aigc_links.reconcile`**、**`c2pa:<id>`**、**APFS `revision.{create,restore,delete}` & `revisions:<id>`**、**`kv:workspace_presets` & `workflow_kv.{set,delete}`**、`pack.import`、`layout_v4_sections`、`taxonomy`/`font_families`/`archive_entries:<id>`） |
| **内嵌采集、Watch 与流式导入** | 15 | `trove_ingest_runtime_{create,free}`、`bind_library`、`http_{start,stop,set_token}`、`{status,collect}_json`、`set_semantic_bridge`、`trove_watch_{configure_json,scan_now}`、`trove_import_{start_json,cancel,status_json,job_free}` |
| **原地 MCP 2.5 服务** | 1 | `trove_mcp_run_stdio`（支持 stdio + `--toolset` + `--allow-root` + `--http`，由 `TroveNative.app --mcp` 与 `TroveVerify --mcp` 早截获调用） |
| **Gemma BPE 分词器** | 3 | `trove_gemma_tok_{load,encode,free}`（`TGEM2` `u32` 驻留符号表） |
| **查询与分面统计** | 7 | `trove_query_run_v2`（`sort == "__count_only__"` 零分配快路径 + 82 条件属性 + DSL v3 双语相对日期）/ `free` / `total` / `total_bytes` / `item_idx` / `pos_for_item`、`facets_json` |
| **视图元与 V3/V4 批量布局** | 5 | `set_view_meta_json`、`compute_v3`、`compute_rungs_v3`、`layout_free`、`trove_layout_compute_v4`（72 B `f64` Y + 分类位段 + `mode=7` 胶片条带 + `lens_flags`） |
| **批量 ID、增量 Delta、视口标题、#78 稀疏 Slab 与诊断** | 13 | `all_item_ids_blob` / `id_blob_free`、`trove_item_{media_info,caption_utf8,thumb_path,original_path,id,brief_json,detail_json}`、`delta_since_rev`、`captions_slab`、**`trove_items_card_meta_slab`**（#78：bits `0..=6` 异构卡片 + **bits `7..=10` 稀疏 RAM**：bit 7 `qual` / bit 8 `ai` / bit 9 `rev,lnk` / bit 10 `c2pa`，纯位图卡 0 字节切片）、`trove_last_error_json` |
| **纯 Rust `mmap` 量化向量引擎** | 4 | `trove_vec_open`、`trove_vec_free`、**`trove_vec_upsert_batch`**（`vectors=NULL` 执行 `OP_DELETE` 墓碑删除，`count=0` 执行 `compact()`）、**`trove_vec_search_scoped_rrf`**（零槽位支持 `rrf` / `get_vector` / **`get_vectors_batch`** / **`recipe_search`** / **`cluster_uids`** / `near_duplicates`，严格 `allowedUids` 隐私隔离） |
| **写事务、撤销与 57 Actions** | 5 | `trove_item_update_json`、`trove_undo_json`、`trove_action_run_json`（直通 **57** Rust Actions + `dry_run`）、`trove_reveal_item`、`trove_string_free` |

---

## 3. HTTP 协议约定：内嵌 9 端点采集服务 vs `trove-server` v2（76 路由）

### 3.1 内嵌 Loopback 采集与语义桥接端点（`TroveNative.app` · `trove-ingest`，零 Python）

`TroveNative.app` 启动时自动在进程内拉起 Rust loopback 服务（首选 `127.0.0.1:8770`，冲突自动顺延 `8771..=8779`，多窗口单端口协调），原子写入 `0o600` `STATE_DIR/ingest-runtime.json`，供 **Chromium MV3 扩展 v4（21 站）**、**Raycast 扩展**、**`trove` CLI** 与 **MCP 2.5 语义桥接** 直连：

- **防饥饿与安全边界（复用 `trove_core::net_guard`）**：固定 **8 线程工作池** + `SlotGuard`（`collect* max=2`、`semantic-search max=4`，超限 `429`）；零 CORS、`Host` 白名单（缺 `Host` 直拒）、可选常量时间 `X-Trove-Token`、`OriginPolicy::LOOPBACK_WITH_EXTENSIONS`（阻断普通跨站网页 `403`）；分级请求体上限（常规 `<= 4 MiB`、`/api/collect/asset <= 6 MiB`、`/api/collect/upload <= 24 MiB` HTTP / `<= 16 MiB` 解码载荷）；锁定态 Private Vault 全接口零泄漏过滤。
- **精确 9 端点白名单**：

| 端点 | 认证 | 说明与契约 |
| --- | :---: | --- |
| `GET /api/health` | 公开（按 Token 脱敏） | 返回 `{ok, engine, version, host, port, capabilities(9项), tokenRequired, authenticated, libraryName, library}` |
| `GET /api/library` | 需 Token（若开启） | 返回当前绑定库摘要（过滤锁定私密空间计数）；未开库返回 `503 no_library` |
| `GET /api/folders` | 需 Token（若开启） | 返回 `{flat, tree}`（过滤锁定私密目录） |
| `GET /api/tags` | 需 Token（若开启） | 返回全库标签计数表（过滤锁定私密素材） |
| `POST /api/collect` | 需 Token（若开启） | URL 批量采集（单批 `<= 200` 项，6 路并发 IP 钉扎防 SSRF，21 站原图规则、URL 去重与 `annotation` 透传） |
| `POST /api/collect/check` | 需 Token（若开启） | 扩展预查重接口（锁定私密素材零泄漏） |
| `POST /api/collect/upload` | 需 Token（若开启） | 二进制媒体/滚屏长图/MSE 截帧/Blob 入库（常规通道严拒 `text/html`），或显式 `kind="web_archive"` 高保真防 404 离线网页归档（O(N) 清洗 + `SANDBOX_ACTIVE`） |
| `POST /api/collect/asset` | 需 Token（若开启） | 轻量虚拟资产采集：`bookmark`、`snippet`（含 Reader Clean Markdown / 代码 / `{{var}}` Prompt 入 FTS5）、`palette`（1..=32 色 + OKLab + `cssVariables`） |
| `POST /api/ai/semantic-search` | 需 Token（若开启） | 本地 MCP/CLI/Raycast 语义桥接：脱离 `Library` 锁调用 Swift ANE SigLIP 2，返回后在 Rust 侧执行二次 `mcp_context=true` 零泄漏过滤 |

### 3.2 独立 `trove-server` v2（76 路由）

- 在 `trove-rs/crates/trove-server/src/main.rs` 注册 **76 条**路由（40 GET / 39 POST handler），支持 `.trovelib` / In-Place（`--inplace`）/ `.library`，全写路径 O(K) 增量同步；
- `/file/{id}` 64 KiB 恒定内存异步 `FileRangeStream` 流式传输（`200`/`206`/`416`/`HEAD`）；`POST /api/action` 在 `dry_run || !needs_write` 下免持写锁；提供 SSE `GET /api/events`、全接口 Vault/`NO_MCP` 零泄漏隔离、`--token` 与只读 `--review-token`。

---

## 4. 统一领域动作（57 条）、MCP 2.5、零槽位控制面、系统服务与自更新

### 4.1 领域动作注册表（Rust **57** 条 · `trove-write/src/actions/catalog.rs`）

- **核心与组织管理（18）**：`folder.{create,rename,delete,move,sort,set_order_by,set_privacy,list}`、`smartfolder.{create,update,delete}`、`tag.{set,rename,merge,delete,list}`、`taggroup.{create,update,delete}`
- **条目编辑与导入（6）**：`item.{update,batch_update}`、`import.{files,tree}`（同步计算 CAS SHA-256 与 `.nfo` 侧车）、`rename.{item,batch}`（In-Place 默认 `rename_disk=false`）
- **虚拟资产、复合包、关联与归档透视（12）**：`virtual.{create,update,materialize}`、`compound.{group,dissolve,set_primary,edit_members,reconcile}`（托管库事后聚合保活 `stacks.lead_asset_id` 与 5 张子表 + `bundle_suppressions` 豁免）、`asset.{set_traits,link}`、`archive.{list,extract_entry}`
- **回收站与真撤销/重做（7）**：`trash.{move,restore,remove_catalog,empty,list}`、`undo`、`redo`
- **查询、查重与 Export 2.0（4）**：`condition.filter`、`dup.{find,merge}`（`exact` 走 **O(1) CAS SHA-256** 零重哈希 + `similar` 64-bit dHash Multi-Probe LSH，云端占位安全回报）、`export.transform`（`original | jpeg | png(APNG) | webp | heic | heic10 | avif | heics`、16-bit HDR & 动图保真、`max_size`、`quality`、`preserve_folders`、`strip_metadata`、`color_profile: preserve|srgb|p3`、`filename_template`、`NO_MCP` 过滤与云端预检）
- **维护、快照、XMP 与冲突化解（10）**：`missing.relink`、`snapshot.{create,list,restore}`、`library.{health_check,compact}`（`health_check` 支持 **`verify_sha256: true`** 静默位腐体检）、`xmp.sync`、`conflict.{inspect,resolve}`（In-Place 严格只扫 `STATE_DIR/inplace/<id>/` 绝不动用户原盘，四策略 `merge_latest|keep_primary|keep_conflict|keep_both`）

### 4.2 统一 MCP 2.5 服务（`TroveNative.app --mcp` & `trove-mcp`）与 `NO_MCP` 零泄漏隔离

- **原地入口与双传输**：`TroveNative.app/Contents/MacOS/TroveNative --mcp` 在 `NSApplication` 初始化前直接调用 `trove_mcp_run_stdio`（零 GUI），与独立 `trove-mcp` / `trove mcp` 共用单一引擎（零 `ureq`）；协议协商 `2025-03-26` / `2025-06-18` / `2024-11-05`，stdio 支持双向 `roots/list` 与 `notifications/roots/list_changed`，`--http 127.0.0.1:<port> [--token SECRET]` 支持 Streamable HTTP 与 `Mcp-Session-Id` 会话隔离（`OriginPolicy::MCP_STRICT`）。
- **`--toolset core|curate|full` 分级与 23 RO / 68 RW 工具矩阵**：
  - **`core`**（**11 RO / 15 RW**）：聚焦日常高频检索、多库切换、看图与受控交付，极致节省 LLM Context Token；
  - **`curate`**（**22 RO / 40 RW**）：增补 OCR/正文/色板/人物/查重/审片/情绪板/叠放/视频书签/标签/回收站与撤销重做；
  - **`full`**（默认，**23 RO / 68 RW**）：
    - **只读与发现工具（23）**：**`list_libraries`**、**`switch_library`**、`library_info`、`stats`、`library_health_check`、`search_items`、`item_get`、`item_thumbnail`、**`item_contact_sheet`**（1..=16 条 4×4 `#1..#N` 拼板，单次看图挑图提速 10×）、**`item_reveal_in_gui`**、`ocr_search`、`workflow_query`、`semantic_search`、`color_similar`（别名 `color_search`）、`people_list`（别名 `list_people`）、`list_folders`、`list_tags`、`duplicates`、`prompt_render`、`text_search`、`compound_members`、`archive_inspect`、`actions`；
    - **写扩展（+45，全部默认 `dry_run=true`）**：`item_update` + 34 个非受限派生 Action（`OnceLock` 缓存）+ 7 个原生工作流工具（`moodboard_{create,update}`、`stack_{create,update,dissolve}`、`video_bookmarks_{get,mutate}`）+ **3 个受控宿主交付/回流工具**（`export_to_root`、`import_from_root`、`collect_url`，强制 `roots/list` 或 `--allow-root` 白名单、`realpath` + `path_is_inside` 防 symlink 逃逸与可执行黑名单）。
- **Resources / Prompts / Completion**：3 静态资源（`trove://library/summary`、`trove://moodboards`、`trove://prompts`）+ **7 URI 模板**（`trove://item/{id}/{thumb,workflow_json,payload,members,transcript,text,bookmarks}`）+ 3 Prompts（`curate_review`、`aigc_audit`、`organize_inbox`）+ `completion/complete`。
- **`NO_MCP` fail-closed 零泄漏铁律**：文件夹 `mcp_visible=0` / `vault_folders`（向下继承、多归属 fail-closed）或资产 `NO_MCP` 位在全工具（含 `item_contact_sheet`、`export_to_root`、`list_libraries`、`switch_library`、`item_reveal_in_gui`）与 Resources 零存在性侧信道；严格封堵 **15 项**受限管理/写盘动作（`folder.set_privacy`、`import.{files,tree}`、`export.transform`、`snapshot.{create,list,restore}`、`trash.remove_catalog`、`library.compact`、`conflict.{inspect,resolve}`、`xmp.sync`、`virtual.materialize`、`archive.extract_entry`、`compound.reconcile`）；`undo`/`redo` 前强制核验栈顶隐私边界。
- **一键客户端配置**：设置「MCP 服务」一键安全合并 Claude Desktop / Cursor / Claude Code / Antigravity / Raycast 配置（含 `--toolset` 选项与 `.bak` 备份）。

### 4.3 `trove://` 8 路深度链接、4 条 `NSServices`、CoreSpotlight 与 Appcast v2 自更新

- **`trove://` 深度链接路由（8 路，锁定态 Private Vault 均 fail-closed 拦截）**：
  - `trove://item/<id>` 或 `trove://item?id=<id>`：定位选中素材并打开灯箱；
  - `trove://search?q=<query>[&semantic=1]`：聚焦搜索框并执行关键字/DSL v3 或本地 ANE 语义检索；
  - `trove://collect?url=<http(s)>&folder=<fid>&tags=<t1,t2>`：经安全校验采集远程 URL 入库；
  - `trove://clip?text=<encoded>&kind=<note|code|prompt|palette>&folder=<fid>`：保存轻量虚拟文本/Prompt/色板资产；
  - `trove://capture?mode=<selection|window|screen|clipboard>`：唤起系统截屏或剪贴板快速入库；
  - `trove://scope/<all|inbox|unfiled|untagged|missing|cloudonly|trash|pick|reject|stacks|people|moodboards>` 及 `trove://scope/{folder,tag,smart,person}/<arg>`：切换侧栏范围；
  - `trove://open?path=<encodedPath>`：校验并打开 `.trovelib`、`.library` 或已注册原位目录；
  - `trove://settings[/<general|browsing|intelligence|ingest|mcp|sync>]`：聚焦设置窗口并定位标签页。
- **macOS 系统服务（`Info.plist` `NSServices` 4 条，由 `SystemServicesProvider` 实现）**：
  - `collectToTrove`（通用采集至 Trove）、`collectFilesToTrove`（采集所选文件）、`collectURLToTrove`（采集网址）、`clipTextToTrove`（摘录选中文本/代码/Prompt）。
- **CoreSpotlight 增量索引（`CoreSpotlightIndexer`）**：唯一标识符格式 `trove://item/<id>?lib=<encodedLibKey>`，域标识符 `com.trove.native.library.<key>`；对 Private Vault 目录及全部后代与已删除条目强制返回 `false`，`isNoAI` 资产不写入 VLM 标题/风格/标签，指纹状态存 `STATE_DIR/spotlight/`。
- **零 Sparkle Appcast v2 自更新契约（`TroveUpdateChecker`）**：
  - 双架构独立清单：`arm64`（macOS 15.0+ 主线）使用 `appcast.json`，`x86_64`（macOS 13.0+ Legacy Intel）使用 `appcast-x86_64.json`；
  - 规范化签名载荷（无尾部换行）：`trove-appcast-v2\n<version>\n<download_url>\n<sha256_lowercase>\n<min_macos>`；
  - 支持算法 `v2-sha256-pem-base64` / `v2-rsa-sha256` / `v2-ecdsa-sha256`，经 `Security.framework` `SecKeyVerifySignature` 验签；对 v1 降级（`schemaVersion < 2` 或旧 `sha256-pem-base64`）、URL/版本/SHA-256/minOS 篡改、缺失签名与换行符注入全部 fail-closed 拒收；下载后校验 SHA-256 与 `codesign --verify --deep --strict` + Team ID 再执行原子替换。
- **Finder 文档类型（`CFBundleDocumentTypes`）**：`.trovelib`、`.library`、`.trovepack`、`.eaglepack`。

---

## 5. 查询 DSL v3、双语相对日期与 82 项条件属性契约

- **布尔组合、括号与排序（`trove-core/src/query.rs`）**：支持显式 `OR`、分组括号 `(...)`、否定分组 `-(...)` 与前缀 `-` / `!=` 否定；`sort == "__count_only__"` 走 O(1)/零分配快路径；支持标签本体同义词与父子层级自动展开。
- **双语相对日期解析（`btime:` / `mtime:` / `taken:` / `createTime:`）**：原生支持 `今天` / `今日` / `today`、`昨天` / `昨日` / `yesterday`、`最近一周` / `最近一月`、`最近N天` / `近N天` / `过去N天|周|个月|年` 及英文 `last7d` 等相对区间。
- **字段前缀（完整 v3）**：
  - **基础 / 摄影 / AI**：`tag:`、`ext:`、`type:`、`folder:`、`person:`、`name:`、`url:`、`annotation:`、`comments:`、`triage:`、`color:`、`camera:`、`lens:`、`taken:`、`iso`、`aperture`、`shutter`、`focal`/`focalLength`、`duration`、`prompt:`、`model:`、`generator:`、`lora:`、`seed:`、`sampler:`、`steps`、`cfg`、`star`、`w`/`h`/`px`/`size`、`btime`/`mtime`/`createTime`/`timestamp`；
  - **全资产与视频**：`domain:`、`rep:`/`representation:`、`subtype:`、`trait:`/`has:`（含 `has:markers`/`log`/`audio`/`transcript`/`revisions`/`c2pa`）、`compound:`、`members`、`font:`、`license:`、`cjk:`、`fontstyle:`、`bpm`、`key:`、`lufs`、`ucs:`、`tris`、`pbr:`、`arch:`、`lang:`、`pages`、`site:`、`fps`、`codec:`、`bitrate`、`hasaudio:`/`silent`/`mute`、`log:`、`res:`、`ratio:`、`watched`/`unwatched`、`playcount`、`lastviewed`、`bookmarks`；
  - **v0.9.5 画质 / VLM / 版本 / 血缘 / C2PA**：`aesthetic`（支持区间如 `aesthetic:0.8..0.95`）、`sharp`/`sharpness`、`blur`、`is:utility`/`is:eyes_closed`、`vlm:`/`caption:`、`style:`、`lighting:`、`mood:`、`revs`/`revisions`、`link:`、`c2pa:`（支持 `camera`/`ai_generated`/`edited`/`none` 或签发方子串）。
- **条件构建器属性（`trove-conditions/src/spec.rs` `PROPERTY_ORDER` 共 82 项）**：在原有 70 项（含 `comments`）基础上新增 **12 项** v0.9.5 稀疏投影属性（`aestheticScore`、`sharpScore`、`blurScore`、`eyesClosed`、`isUtility`、`vlmCaption`、`vlmStyle`、`vlmLighting`、`vlmMood`、`linkKind`、`revisionCount`、`c2paSource` — 与 `VLMCopilotEngine.all82PropertyCatalog` 82==82 对齐）。
- **FTS5 v3 + OCR + 冷文本/书签/`.nfo` 短词兜底**：大库 `fts_assets` 索引 `ocr_text`、`body_text`（含时间码转写与虚拟正文）、`ai_text`（含 VLM 富化）、`domain_text` 并联动 `.nfo`；`< 3` 字符词元强制走 Rust 子串 + `asset_text_content` SQL 兜底，0 漏检。

---

## 6. CLI、Raycast、构建与验证参考速查

```text
# 1. 统一 `trove` CLI（单包内置于 TroveNative.app/Contents/MacOS/trove，14 子命令，全支持 --json & 自动库发现）
trove --version
trove search   [<LIB>] [--q QUERY] [--folder ID] [--tag TAG] [--ext EXT] [--sort btime_desc] [--limit N] [--json]
trove semantic [<LIB>] <QUERY> [--negative NEG] [--limit N] [--json]
trove collect  [<LIB>] <URL...> [--bookmark] [--title T] [--folder ID] [--tags T1,T2] [--json]
trove action   [<LIB>] --list | <ACTION_NAME> [--params JSON] [--apply] [--json]
trove open     [<LIB>] [--item ID | --folder ID | --search Q] [--reveal]
trove import   [<LIB>] <PATH...> [--folder ID] [--tags T1,T2] [--move] [--json]
trove export   [<LIB>] --out <DIR> [--format original|jpeg|png|webp|heic|heic10|avif|heics|dir|eagle]
               [--ids ID,... | --folder ID | --tag TAG | --q QUERY | --all]
               [--max-size PX] [--quality 1..100] [--preserve-folders] [--strip-metadata]
               [--color-profile preserve|srgb|p3] [--template FMT] [--no-xmp] [--mode clonefile|hardlink|copy] [--dry-run] [--json]
trove migrate  --from <Old.library | InPlaceDir | Pack.eaglepack> --to <New.trovelib>
               [--mode clonefile|hardlink|copy] [--state-dir DIR] [--no-ai-cache] [--verify-sha256] [--dry-run] [--json]
trove pack     --from <Lib.trovelib> --to <Out.trovepack> [--ids ID,... | --folder ID | --tag TAG] [--include-deleted] [--json]
trove unpack   --from <In.trovepack> [--to <Out.trovelib> [--merge] | --inspect] [--json]
trove health   [<LIB>] [--verify-sha256] [--state-dir DIR] [--json]
trove compact  [<LIB>] [--state-dir DIR] [--json]
trove mcp      [...转发至 trove-mcp]
trove serve    [...转发至 trove-server]

# 2. TroveMac Native 生产应用、原地 MCP 2.5 与公开发行脚本
open dist/TroveNative.app --args "<path.trovelib | path.library | folder>"
./dist/TroveNative.app/Contents/MacOS/TroveNative --mcp [--lib <LIB>] [--toolset core|curate|full] [--allow-write] [--allow-root <DIR>] [--state-dir DIR] [--gui-url URL]
./tools/build_native_mac_app.sh [--with-verify | --verify-only | --repack-icons] [--fast-verify] [--skip-rust] [--skip-sign] [--arch arm64|x86_64] [--min-os VER] [--legacy-intel] [--icon-variant f1|f3] [OUT_DIR]
./tools/build_native_mac_app.sh --legacy-intel [--with-verify]  # 独立 x86_64 macOS 13.0+ 构建 -> dist/x86_64/TroveNative.app
./tools/build_native_mac_app.sh --apply-icloud-profile <APP> <PROFILE>
#   可选严格检查单包 CLI: TROVE_REQUIRE_BUNDLED_CLI=1
#   可选体积硬上限: TROVE_MAX_APP_KB=25600（默认 0 仅 25.0 MiB 软预警）
#   非 Apple GPU 仿真（测试 BC7 Mode 6 L0 `TLB4`/`TIB4` 与 .managed 纹理回读路径）: TROVE_GPU_SIMULATE_NON_APPLE=1
./tools/release_mac_dmg.sh [--dry-run] [--skip-build] [--dmg-style auto|styled|headless] [--arch arm64|x86_64] [--app PATH] [--out DIR] [--version VER] [--arm64-sha256 SHA] [--x86_64-sha256 SHA] [--stamp-cask-only]

# 3. TroveVerify 独立验证/E2E/500k 压测工具（17 套件 / 87 项 E2E）
TroveVerify --mcp [--lib <LIB>] [--toolset core|curate|full] [--allow-write] [--allow-root <DIR>] [--state-dir DIR] [--gui-url URL]
TroveVerify --e2e-suite [--suite all|core|fast|assets|v095|storage|import|clipboard|ingest|watch|p01|actions|media|v08|p1|icloud|v09_base|p1_visual_font|p2_motion_audio|p3_spatial_tools|p4_text_web_archive] [--out PATH]
TroveVerify --scale-500k-stress [--items 500000] [--out PATH]
TroveVerify --live-ui-test --day0 [OUT_DIR] | <lib> [OUT_DIR]

# 4. 独立 Rust HTTP v2 与 MCP 2.5 服务
./trove-rs/target/release/trove-server <LIB> [--inplace] [--port 8770] [--state-dir DIR] [--token SECRET] [--review-token SECRET] [--read-only] [--no-open]
./trove-rs/target/release/trove-mcp [--lib <LIB>] [--inplace] [--toolset core|curate|full] [--allow-write] [--allow-root <DIR>] [--state-dir DIR] [--gui-url URL] [--http 127.0.0.1:8775] [--token SECRET]

# 5. 分级门禁、SSoT 与版本同步工具
./tools/gate.sh <fast|swift|rust|intel|release> [--suite SPEC] [--with-app] [--full-opt] [--out PATH] [--with-day0] [--with-500k] [--simulate-non-apple]
python3 -X utf8 tools/sync_version.py [--check] [--source auto|cargo|python]
python3 -X utf8 tools/check_ssot.py [--strict] [--skip-app | --require-app] [--app PATH] [--max-readonly-guard 0] [--max-app-mib MIB] [--json]
```

---

## 7. 快捷键参考

### 7.1 TroveMac Native（真源：`App/MainApp.swift`、`Views/ContentView.swift`、`Views/ShortcutCheatSheetOverlay.swift` & `Render/MetalWallHostView+Interaction.swift`）

| 分类 | 快捷键 | 动作 |
| --- | --- | --- |
| **库与窗口** | `⌘N` / `⇧⌘N` / `⌥⌘N` / `⌘O` / `⇧⌘O` / `⌥⌘O` / `⌘⇧I` / `⌘⇧R` / `⇧⌘E` | 新建 `.trovelib` / 新建独立窗口 / 新建文件夹或虚拟合集 / 打开资源库 / 在新窗口打开资源库 / 挂载原位目录 / 导入文件或文件夹 / 刷新或原位对账 / Export 2.0 导出 |
| **导航、指令与检索** | `⌘[` / `⌘]` / `⌘F` / **`⌘K`** / `⌘⇧F` / `⌘⇧S` / `⌥⇧⌘R` / **`⌘/`** | 后退 / 前进（还原搜索与筛选） / 聚焦混合搜索并展开 **DSL 2.0 语法引导卡** / **行动优先指令板（归档/打标/情绪板/场景预设）** / 筛选栏 / SigLIP 2 语义检索 / 重新随机排序 / **语境快捷键指南** |
| **快速整理（单键）** | **`M`** / **`T`** / `B` / `0`–`5` / `P` / `X` / `U` | **快捷归档选中素材至文件夹（`⌥⏎` 移动）** / **快捷批量增删标签** / 切换 Drop-Shelf 暂存架 / 评分 / Pick·Reject·清除 |
| **隐私与安全** | **`⌘⇧H`** / **`⌘⇧L`** | **老板键隐私遮罩（全局主窗+独立舞台+悬浮板，同时静音暂停播放）** / **立即锁定私密空间（Private Vault）** |
| **撤销与重做** | `⌘Z` / `⇧⌘Z` | 撤销 / 真重做（含情绪板/悬浮板独立撤销栈；文本框聚焦自动放行系统撤销） |
| **双向剪贴板** | `⌘C` / `⌘V` / `⌥⇧⌘V` / `⌘⌥C` | 复制多表示供设计软件直贴 / 4 级粘贴入库 / 粘贴为副本 / 复制文件路径 |
| **布局与缩放** | `⌘1`–`⌘4` / `⌘=` / `⌘-` / `⌘0` / 方向键 / `PageUp·Down` / `Home·End` | 瀑布流·网格·等高·列表（同步 `WorkspaceLens`） / 缩放与重置列宽 / 选中导航（`⇧` 扩选） |
| **面板、工作流与 AI** | `⌘J` / `⌘⌥I` / `⌘⌥A` / `⌘⇧T` / `⌘⇧B` / `⌘⇧D` / `⌘⇧A` / `⌘⇧M` / `⌥⌘P` | 视图选项（HDR·EDR 指示灯与悬停实播）/ 检查器 / 智能中心（含 4 条 VLM 副驾与视觉配方雷达）/ 标签管理 / 批量重命名 / 查重与相似 / 手动规则集 / 情绪板 / 悬浮置顶参考板（支持 `G` 黑白明度 / `H` 镜像） |
| **审图与多模态灯箱舞台** | `Space` / `Enter` / `⌥Space`·`⌘Y` / `⌘G` / `⌘⇧G` / `C` / `N` / `J`·`K`·`L` / `,`·`.` / `I`·`O` / `⌘⇧C` | 内置 14 路灯箱舞台 / 系统 QuickLook / 叠放与拆散 / **全模态同台比稿**（2-Up/卷帘/洋葱皮/多视频/双 LUT/音频 A-B+Camelot/双字体/双 3D）/ 暗房联系表审片 / 视频变速与逐帧微调 / A-B 循环 / 复制当前帧 |
| **素材操作** | `⌘A` / `⌘⌫` / `⌘⌥R` / `Esc` | 全选 / 删除（In-Place 弹安全确认：默认仅索引隐藏，次级移废纸篓绝不降级 `unlink`）/ Finder 显示 / 退出浮层或清空选区 |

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
