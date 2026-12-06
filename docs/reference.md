# Trove 接口、契约与使用参考

本文档整理 Trove `v0.9.0` 的对外接口与使用参考，涵盖 C-ABI、本地 HTTP 协议、57 项领域动作、MCP 2.0、iCloud 同步控制面、`trove://` 深链接、查询 DSL v3、命令行工具与快捷键。动态清单以代码真源或运行期自省接口为准，由 `tools/check_ssot.py` 自动核对。

---

## 1. 单一事实源与自省入口

| 契约 | 代码真源 | 自省或核验方式 |
| --- | --- | --- |
| **版本号与 `SERVER_ID`** | `trove-rs/Cargo.toml`、`src/eagle_version.py` | `python3 -X utf8 tools/sync_version.py --check`（同步 7 处目标） |
| **全仓 SSoT 与门禁** | `tools/check_ssot.py`、`tools/gate.sh` | `./tools/gate.sh fast\|swift\|rust\|release` |
| **资产分类（184 扩展名）** | `trove-types/src/{taxonomy,lib}.rs` ↔ `Core/{AssetTaxonomy,LibraryModels}.swift` | `summary_json["extTable"]` / `workflow_get_json("taxonomy")` |
| **C-ABI（78 函数）** | `trove-rs/crates/trove-ffi/include/trove_ffi.h` | 构建时自动同步至 `Sources/CTroveFFI/include/trove_ffi.h` |
| **内嵌采集服务（9 端点）** | `trove-rs/crates/trove-ingest/src/http_loopback.rs` | `GET http://127.0.0.1:8770/api/health`、`STATE_DIR/ingest-runtime.json` |
| **HTTP v2 路由（72 条）** | `trove-rs/crates/trove-server/src/main.rs` | `GET http://127.0.0.1:8770/api/capabilities` |
| **领域动作（57 条）** | `trove-rs/crates/trove-write/src/actions/catalog.rs` | `GET /api/actions`、MCP `actions` 工具 |
| **条件属性（70 项）** | `trove-rs/crates/trove-conditions/src/spec.rs` | `GET /api/conditions/fields` |
| **双语本地化** | `native/TroveMac/Resources/{en,zh-Hans}.lproj/`（5,556 键）与 `extension/_locales/`（229 键） | `python3 -X utf8 tools/check_ssot.py --strict` |
| **端侧 AI 模型清单** | `native/TroveMac/Sources/TroveNative/AI/AIModelManager.swift` | 应用内按 `⌘⌥A` 打开智能中心 |

---

## 2. C-ABI 契约总览（78 个 `extern "C"` 函数）

完整函数签名见 `trove-rs/crates/trove-ffi/include/trove_ffi.h`，Swift 封装位于 `native/TroveMac/Sources/TroveNative/Bridge/`。所有入口通过 `ffi_guard` 捕获 Rust panic，出错时写入线程局部 `trove_last_error_json`。返回的 `char *` 字符串均须调用 `trove_string_free` 释放。

| 分组 | 数量 | 核心符号与说明 |
| --- | :---: | --- |
| **库生命周期与覆盖层** | 12 | `trove_lib_{open,free,rev,cache_hit,item_count,is_writable,reload,summary_json,last_self_write_ms}`、`trove_lib_set_ocr_json`、`trove_lib_replace_people_json`、`trove_lib_oklab_similar_json` |
| **`.trovelib` 与异步迁移** | 9 | `trove_lib_{create_managed,probe,history_state}_json`、`trove_redo_json`、`trove_lib_checkpoint`、`trove_migrate_eagle_start`、`trove_migrate_{poll_json,cancel,free}` |
| **原位与工作流控制面** | 4 | `trove_lib_open_inplace`、`trove_lib_reconcile_paths_json`、`trove_lib_workflow_{get,mutate}_json` |
| **内嵌采集、监视与导入** | 15 | `trove_ingest_runtime_{create,free}`、`trove_ingest_bind_library`、`trove_ingest_http_{start,stop,set_token}`、`trove_ingest_{status,collect}_json`、`trove_ingest_set_semantic_bridge`、`trove_watch_{configure_json,scan_now}`、`trove_import_{start_json,cancel,status_json,job_free}` |
| **原地 MCP 2.0** | 1 | `trove_mcp_run_stdio`（在 `NSApplication` 初始化前直接进入 stdio 或 `--http` 服务） |
| **Gemma BPE 分词** | 3 | `trove_gemma_tok_{load,encode,free}`（支持 `TGEM2` 缓存与 `u32` 驻留符号表） |
| **查询与分面** | 7 | `trove_query_run_v2`（`sort == "__count_only__"` 走零分配快路径）、`free`、`total`、`total_bytes`、`item_idx`、`pos_for_item`、`trove_query_facets_json` |
| **V3/V4 批量布局** | 5 | `trove_lib_set_view_meta_json`、`trove_layout_compute_v3`、`trove_layout_compute_rungs_v3`、`trove_layout_free`、`trove_layout_compute_v4`（`TroveCardRectV4` 72 B `f64` 坐标，支持 `mode=7` 胶片条带） |
| **增量、视口批取与诊断** | 13 | `trove_lib_all_item_ids_blob`、`trove_id_blob_free`、`trove_item_{media_info,caption_utf8,thumb_path,original_path,id,brief_json,detail_json}`、`trove_lib_delta_since_rev`、`trove_items_captions_slab`、`trove_items_card_meta_slab`（#78）、`trove_last_error_json` |
| **量化向量引擎** | 4 | `trove_vec_{open,free,upsert_batch,search_scoped_rrf}`（复用 `mode="get_vector"` 与 `mode="near_duplicates"`） |
| **写事务与系统集成** | 5 | `trove_item_update_json`、`trove_undo_json`、`trove_action_run_json`（直通 57 项动作与 `dry_run`）、`trove_reveal_item`、`trove_string_free` |

---

## 3. 本地 HTTP 协议

### 3.1 内嵌 9 端点采集服务（`TroveNative.app` · `trove-ingest`）

应用启动后自动在进程内监听 `127.0.0.1:8770`，端口冲突时顺延至 `8771..=8779`，并写出权限为 `0o600` 的 `STATE_DIR/ingest-runtime.json` 供浏览器扩展与 MCP 语义桥接发现。

- **安全与限流**：固定 8 线程工作池，采集接口限并发 2、语义检索限并发 4（超限返回 `429`）；强制 `Host` 白名单（缺 `Host` 直拒）、零 CORS、`OriginPolicy::LOOPBACK_WITH_EXTENSIONS`（放行浏览器扩展，拦截普通网页跨站请求返回 `403`），支持可选 `X-Trove-Token`。
- **请求体上限**：常规接口上限 `4 MiB`；`POST /api/collect/asset` 上限 `6 MiB`；`POST /api/collect/upload` HTTP 请求体上限 `24 MiB`（对应解码后媒体或清洗后网页归档上限 `16 MiB`）。
- **私密空间隔离**：私密空间锁定时，`/api/library`、`/api/folders`、`/api/tags` 与 `/api/collect/check` 一律过滤锁定目录与素材。

除以下 9 个白名单端点外，其余路径统一返回 `404`：

| 端点 | 认证 | 说明 |
| --- | :---: | --- |
| `GET /api/health` | 公开（按 Token 脱敏） | 返回引擎版本、端口、9 项能力清单、认证状态与当前库摘要 |
| `GET /api/library` | 需 Token（如启用） | 返回当前绑定库摘要；未打开库时返回 `503 no_library` |
| `GET /api/folders` | 需 Token（如启用） | 返回 `{flat, tree}` 文件夹结构供扩展选择目标目录 |
| `GET /api/tags` | 需 Token（如启用） | 返回全库标签计数表供扩展自动补全 |
| `POST /api/collect` | 需 Token（如启用） | 批量采集 URL（单批上限 200 项，6 路并发 IP 钉扎防 SSRF，支持 14 站原图规则与注释透传） |
| `POST /api/collect/check` | 需 Token（如启用） | 批量预查重，返回 URL 或哈希是否已在库中 |
| `POST /api/collect/upload` | 需 Token（如启用） | 上传截图或二进制媒体（拒收普通 `text/html`），或以 `kind="web_archive"` 提交清洗后的离线网页归档 |
| `POST /api/collect/asset` | 需 Token（如启用） | 写入轻量虚拟资产：`bookmark`（书签）、`snippet`（文本、代码或 Prompt）与 `palette`（1–32 色色板） |
| `POST /api/ai/semantic-search` | 需 Token（如启用） | 本地 MCP 语义桥接：调用 Swift ANE SigLIP 2 检索并在 Rust 侧二次执行 `NO_MCP` 过滤 |

### 3.2 独立 `trove-server` v2（72 路由）

- 在 `trove-rs/crates/trove-server/src/main.rs` 注册 72 条路由（36 GET + 36 POST），支持 `.trovelib`、原位目录（`--inplace`）与 `.library`。
- `/file/{id}` 使用 64 KiB 异步流式 Range 传输，完整支持 `200`/`206`/`416`/`HEAD`，大视频和 RAW 不整文件读入内存。
- `POST /api/action` 在 `dry_run` 或只读动作下不持有 `write_mutex`；提供 `GET /api/events` SSE 实时事件流，支持 `--token` 与只读 `--review-token`。

---

## 4. 领域动作、MCP 2.0、iCloud 同步与深链接

### 4.1 领域动作注册表（Rust 57 条）

定义位于 `trove-rs/crates/trove-write/src/actions/catalog.rs`：

- **组织与标签（18）**：`folder.{create,rename,delete,move,sort,set_order_by,set_privacy,list}`、`smartfolder.{create,update,delete}`、`tag.{set,rename,merge,delete,list}`、`taggroup.{create,update,delete}`
- **编辑、导入与重命名（6）**：`item.{update,batch_update}`、`import.{files,tree}`、`rename.{item,batch}`（支持 `{name}/{date}/{camera}/{w}/{h}/{folder}/{seq}/{ext}` 模板，原位模式默认不改磁盘文件名）
- **虚拟资产、复合包与归档（12）**：`virtual.{create,update,materialize}`、`compound.{group,dissolve,set_primary,edit_members,reconcile}`、`asset.{set_traits,link}`、`archive.{list,extract_entry}`
- **回收站与撤销重做（7）**：`trash.{move,restore,remove_catalog,empty,list}`、`undo`、`redo`
- **筛选、查重与导出（4）**：`condition.filter`、`dup.{find,merge}`、`export.transform`（支持原始格式及 JPEG/PNG/WebP/HEIC 转码、尺寸缩放、色彩配置保留或转换、元数据擦除与自定义命名模板）
- **维护、快照、XMP 与冲突化解（10）**：`missing.relink`、`snapshot.{create,list,restore}`、`library.{health_check,compact}`、`xmp.sync`、`conflict.{inspect,resolve}`

### 4.2 统一 MCP 2.0 与 `NO_MCP` 隔离

- **入口与传输**：`TroveNative.app/Contents/MacOS/TroveNative --mcp` 在初始化 GUI 前直接启动 MCP 服务，与独立 `trove-mcp` 共用引擎。自动协商 `2025-03-26`、`2025-06-18` 与 `2024-11-05` 协议，默认 stdio，可通过 `--http 127.0.0.1:<port> [--token SECRET]` 启用 Streamable HTTP。
- **工具清单**：
  - **只读工具（19）**：`library_info`、`stats`、`library_health_check`、`search_items`、`item_get`、`item_thumbnail`、`ocr_search`、`workflow_query`、`semantic_search`、`color_similar`、`people_list`、`list_folders`、`list_tags`、`duplicates`、`actions`、`prompt_render`、`text_search`、`compound_members`、`archive_inspect`。
  - **写扩展（开启 `--allow-write` 后增至 59，全部默认 `dry_run=true`）**：`item_update`、37 个非受限动作派生工具、`moodboard_create` 与 `stack_create`。
- **客户端一键配置**：应用设置支持为 Claude Desktop、Cursor、Claude Code、Antigravity 与 Raycast 安全合并配置，写入前保留 `.bak` 备份。
- **Resources 与 Prompts**：暴露 3 个静态资源（`trove://library/summary`、`trove://moodboards`、`trove://prompts`）、5 个条目 URI 模板（`thumb`、`workflow_json`、`payload`、`members`、`transcript`）及 3 个内置 Prompts（`curate_review`、`aigc_audit`、`organize_inbox`）。
- **隐私边界**：
  1. 标记 `mcp_visible=0` 的目录（向下继承）或带 `NO_MCP` 标记的资产，在所有工具、缩略图、语义检索、色板相似、人物统计与资源读取中一律隐藏。
  2. 封堵 12 个受限管理动作：`folder.set_privacy`、`snapshot.{create,list,restore}`、`trash.remove_catalog`、`library.compact`、`conflict.{inspect,resolve}`、`xmp.sync`、`virtual.materialize`、`archive.extract_entry`、`compound.reconcile`。
  3. 执行 `undo`/`redo` 前检查栈顶日志，涉及隐藏资产或隐私变更时直接拒绝。

### 4.3 iCloud Drive 同步控制面

- **`trove_lib_workflow_mutate_json`**：承载同步状态控制（`sync.{suspend_store,resume_store,reopen_if_replaced,set_device_info}`）与不污染撤销栈的工作流写入（`watch_stats.*`、`vault_folders.set`、`video_bookmarks.*`、`font.set_activated`）。
- **`trove_lib_workflow_get_json`**：读取 `sync_status`、`sync_dataless_stats`、`watch_stats`、`vault_folders`、`video_bookmarks`、`taxonomy`、`font_families` 与 `archive_entries:<id>`。
- **安全边界**：多机软租约写入云端 `.trovelib` 内的 `attachments/sync-leases/`，90 秒过期自愈；释放本地副本时严禁驱逐未上传文件、数据库核心文件与租约；原位模式不允许直接挂载 `~/Library/Mobile Documents` 根目录。

### 4.4 `trove://` 深链接与文件关联

- **深链接路由**（锁定私密目录与资产一律拦截）：
  - `trove://item/<id>` 或 `trove://item?id=<id>`：定位素材并打开灯箱
  - `trove://scope/<all|inbox|unfiled|untagged|missing|cloudonly|trash|pick|reject|stacks|people|moodboards>` 与 `trove://scope/{folder,tag,smart,person}/<arg>`：切换视图范围
  - `trove://open?path=<encodedPath>`：打开 `.trovelib`、`.library` 或已注册原位目录
  - `trove://settings[/<general|browsing|intelligence|ingest|mcp|sync>]`：打开指定设置页
- **Finder 文件关联**：`.trovelib`、`.library`、`.trovepack` 与 `.eaglepack`。

---

## 5. 查询 DSL v3 与 70 项条件属性

- **语法与排序**：支持显式 `OR`、分组括号 `(...)`、否定分组 `-(...)` 与前缀 `-`/`!=` 否定；支持常规排序、随机排序与视频观看足迹排序。纯单索引计数请求经 `sort == "__count_only__"` 走零分配快路径。
- **标签展开**：`tag:` 查询自动展开 `tag_synonyms` 同义词与 `tag_parents` 层级关系。
- **字段前缀**：
  - **基础、摄影与 AI**：`tag:`、`ext:`、`type:`、`folder:`、`person:`、`name:`、`url:`、`annotation:`、`triage:`、`color:`、`camera:`、`lens:`、`taken:`、`iso`、`aperture`、`shutter`、`focal`/`focalLength`、`duration`、`prompt:`、`model:`、`generator:`、`lora:`、`seed:`、`sampler:`、`steps`、`cfg`、`star`、`w`/`h`/`px`/`size`、`btime`/`mtime`/`createTime`/`timestamp`。
  - **全资产扩展**：`domain:`、`rep:`/`representation:`、`subtype:`、`trait:`/`has:`、`compound:`、`members`、`font:`、`license:`、`cjk:`、`fontstyle:`、`bpm`、`key:`、`lufs`、`ucs:`、`tris`、`pbr:`、`arch:`、`lang:`、`pages`、`site:`。
  - **视频与观看足迹**：`fps`、`codec:`、`bitrate`、`hasaudio:`/`silent`/`mute`、`log:`、`res:`、`ratio:`、`watched`/`unwatched`、`playcount`、`lastviewed`、`bookmarks`。
- **条件构建器**：`trove-conditions/src/spec.rs` 定义全部 70 项属性，由扁平 `PredNode` AST 求值，不涉及观看统计的规则自动跳过查表。
- **全文检索与短词兜底**：50k 以上大库启用 FTS5，覆盖 `ocr_text`、`body_text`、`domain_text`、实时书签与 `.nfo` 文本。小于 3 字符的词元（如 1–2 字中文）走 Rust 内存子串加 SQL 兜底，避免漏检。

---

## 6. CLI 速查

```text
# 1. 统一 trove CLI（10 个子命令，均支持 --json）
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

# 2. 原生客户端、原地 --mcp 与打包发行
open dist/TroveNative.app --args "<path.trovelib | path.library | folder>"
./dist/TroveNative.app/Contents/MacOS/TroveNative --mcp --lib <LIB> [--allow-write] [--state-dir DIR] [--gui-url URL]
./tools/build_native_mac_app.sh [--with-verify | --verify-only | --repack-icons] [--fast-verify] [--skip-rust] [--skip-sign] [--icon-variant f1|f3] [OUT_DIR]
./tools/build_native_mac_app.sh --apply-icloud-profile <APP> <PROFILE>
./tools/release_mac_dmg.sh [--dry-run | --adhoc] [--skip-build] [--update-cask] [--app PATH] [--out DIR] [--release-base-url URL]

# 3. TroveVerify 独立验证工具
TroveVerify --mcp --lib <LIB> [--allow-write] [--state-dir DIR] [--gui-url URL]
TroveVerify --e2e-suite [--suite all|core|fast|assets|<name>] [--out PATH]
TroveVerify --scale-500k-stress [--items 500000] [--out PATH]
TroveVerify --live-ui-test --day0 [OUT_DIR] | <lib> [OUT_DIR]

# 4. 独立服务端
./trove-rs/target/release/trove-server <LIB> [--inplace] [--port 8770] [--state-dir DIR] [--token SECRET] [--review-token SECRET] [--read-only] [--no-open]
./trove-rs/target/release/trove-mcp --lib <LIB> [--inplace] [--state-dir DIR] [--allow-write] [--gui-url URL] [--http 127.0.0.1:8775] [--token SECRET]

# 5. 分级门禁与 SSoT 校验
./tools/gate.sh <fast|swift|rust|release> [--suite SPEC] [--with-app] [--full-opt] [--out PATH] [--with-day0] [--with-500k]
python3 -X utf8 tools/sync_version.py [--check] [--source auto|cargo|python]
python3 -X utf8 tools/check_ssot.py [--strict] [--skip-app | --require-app] [--max-readonly-guard 0] [--max-app-mib MIB] [--json]
```

---

## 7. 快捷键

### 7.1 TroveMac Native

真源：`App/MainApp.swift`、`Views/ContentView.swift` 与 `Render/MetalWallHostView+Interaction.swift`。

| 分类 | 快捷键 | 动作 |
| --- | --- | --- |
| **库与窗口** | `⌘N` / `⇧⌘N` / `⌥⌘N` / `⌘O` / `⇧⌘O` / `⌥⌘O` / `⌘⇧I` / `⌘⇧R` / `⇧⌘E` | 新建 `.trovelib`、新建窗口、新建文件夹、打开库、新窗打开、挂载原位目录、导入、刷新对账、导出 |
| **导航与检索** | `⌘[` / `⌘]` / `⌘F` / `⌘K` / `⌘⇧F` / `⌘⇧S` / `⌥⇧⌘R` | 后退、前进、搜索框、快捷跳转、筛选栏、语义检索、重新随机排序 |
| **隐私与安全** | `⌘⇧H` / `⌘⇧L` | 全局隐私遮罩（同步静音暂停媒体）、立即锁定私密空间 |
| **撤销与重做** | `⌘Z` / `⇧⌘Z` | 撤销、重做（输入焦点在文本框时自动让位给系统文本撤销） |
| **剪贴板** | `⌘C` / `⌘V` / `⌥⇧⌘V` / `⌘⌥C` | 复制多表示供设计软件粘贴、粘贴入库、粘贴为副本、复制路径 |
| **布局与缩放** | `⌘1`–`⌘4` / `⌘=` / `⌘-` / `⌘0` / 方向键 / `PageUp·Down` / `Home·End` | 瀑布流·网格·等高·列表切换、缩放与复位、选区导航 |
| **面板与整理** | `⌘J` / `⌘⌥I` / `B` / `⌘⌥A` / `⌘⇧T` / `⌘⇧B` / `⌘⇧D` / `⌘⇧A` / `⌘⇧M` / `⌥⌘P` | 视图选项、检查器、暂存架、智能中心、标签管理、批量重命名、查重、手动规则、情绪板、悬浮参考板 |
| **审片与灯箱** | `Space` / `Enter` / `⌥Space`·`⌘Y` / `0`–`5` / `P` / `X` / `U` / `⌘G` / `⌘⇧G` / `C` / `N` / `J`·`K`·`L` / `I`·`O` / `⌘⇧C` | 灯箱预览（可在设置中分别自定义 Space/Enter/双击）、QuickLook、评分、精选/淘汰/清除、叠放拆散、对比、暗房审视、视频变速与 A-B 循环、复制当前帧 |
| **素材操作** | `⌘A` / `⌘⌫` / `⌘⌥R` / `Esc` | 全选、删除（原位模式弹确认：默认隐藏索引，次级移废纸篓）、Finder 显示、退出浮层 |

### 7.2 Legacy Web UI（已冻结）

真源：`src/m1-viewer/assets/keys.js`。

| 命令 ID | 说明 | macOS | Windows / Linux |
| --- | --- | --- | --- |
| `nav.back` / `nav.fwd` | 后退 / 前进 | `⌥←` / `⌥→` | `Alt+←` / `Alt+→` |
| `view.all` .. `missing` | 切换视图 | `⌘1`–`5` / `7` / `8` | `Ctrl+1` .. `8` |
| `tag.manage` / `people.open` | 标签管理 / 人物页 | `⌘6` / `⌘⇧P` | `Ctrl+6` / `Ctrl+Shift+P` |
| `layout.grid` .. `list` | 切换 4 种布局 | `⌥1`–`4` | `Alt+1`–`4` |
| `panel.sidebar` / `panel.inspector` | 折叠侧栏 / 检查器 | `⌘⌥1` / `⌘⌥2` | `Ctrl+Alt+1` / `Ctrl+Alt+2` |
| `search.focus` / `search.quick` | 搜索框 / 快速浮层 | `⌘F` / `⌘J` | `Ctrl+F` / `Ctrl+J` |
| `zoom.in` / `out` / `reset` | 放大 / 缩小 / 复位 | `⌘=` / `⌘-` / `⌘0` | `Ctrl+=` / `Ctrl+-` / `Ctrl+0` |
| `viewer.*`（大图内） | 翻页 / 1:1 / 旋转 / 幻灯 / 回收 | `←/→`、`0`/`1`、`R`、`F5`、`⌫/Del` | 同左（`Delete`） |
