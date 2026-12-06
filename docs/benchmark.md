# Trove 性能基准测试与回归门禁

本文档为全仓性能基准数据的**唯一归口**：**实测基准数值**完整保留 **`v0.8.5`（代码快照 `086f9dd`，Apple M5 · macOS 27.2 · `lowpowermode = 0`）** 的真实压测基线（绝不伪造未实测数值），并同步记录 **`v0.9.5` 架构更新、静态规模与门禁统计及 500k 零开销热路径不变量**。所有改动严格遵守“**索引、查询、布局、渲染、IO 热路径性能只升不降**”红线。

---

## 1. v0.9.5 架构更新、静态规模实测与热路径零开销不变量

> 说明：以下为 **`v0.9.5` 代码实态统计**与**热路径架构不变量**；端到端运行时压测与发布包体数据可在目标机运行第 6 节命令复测更新。

### 1.1 代码规模与验证门禁实态（v0.8.5 基线 → v0.9.5 实态）

| 维度 | v0.8.5 基线（`086f9dd`） | v0.9.5 实态 | 变化说明 |
| --- | ---: | ---: | --- |
| **Swift 生产源码** | `144` 文件 | **`167` 文件**（`241,262` LOC · Views **`78`**） | 新增 Apple Photos、CoreSpotlight、NSServices、零 Sparkle 自更新、MKV VideoToolbox、HDR 分片金字塔、全模态比稿、VLM 副驾与工作台 UX；严格保持 **0** `AnyView` / **0** `@Observable` / **0** `.xcstrings` / **0** 静态 `readOnlyGuardMessage` / **0** 第三方依赖 |
| **Verify 探针与 E2E 矩阵** | `18` 文件 · `16` 套件 / `78` 项 | **`20` 文件**（`17,887` LOC）· **`17` 套件 / `87` 项** | 新增 `V095RegressionProbe.swift`（`v095` 套件 8 项）与 `p1` 后台抗退化探针，0 验证符号进生产包 |
| **Rust Workspace** | `11` Crates · `216` 单测 | **`11` Crates · `123` `.rs` 文件（`174,464` LOC）· `294` 单测** | 覆盖 APFS 版本链、CAS O(1) 查重/位腐、In-Place 冲突边界、复合聚合保活、`.trovepack` 隐私裁剪、C2PA JUMBF、82 条件/DSL v3、`VecIndex` `OP_DELETE`/3 新 mode、MCP 2.5 |
| **C-ABI 导出槽位** | `78 / 78` | **`78 / 78`（零新增槽位）** | 全部 v0.9.5 新能力收口于四大零槽位控制面（`workflow_{get,mutate}`、`#78 card_meta_slab` bits `7..=10`、`trove_vec_*`、`trove_action_run_json`） |
| **双语本地化键** | `3,226` 键（1:1） | **`6,461` `.lproj` 键 + `270` 扩展键（1:1）** | `tools/check_ssot.py --strict` 自动巡检双语键集合完全相等 |
| **MCP / 扩展 / CLI / Raycast** | MCP `19 RO / 59 RW` · 扩展 `14` 站 · CLI `10` 子命令 | **MCP 2.5 `23 RO / 68 RW`（`--toolset core` 11/15）· 扩展 v4 `21` 站（`33` JS）· 单包内置 `trove` CLI `14` 子命令 · Raycast `3` 命令** | 生产包采用 **`25.0 MiB` 软预算预警**（默认不阻断），`build_native_mac_app.sh` 拆分汇报主二进制 `TroveNative` 与单包内置伴生 `Contents/MacOS/trove` 体积 |

### 1.2 v0.9.5 500k 热路径与内存零开销不变量

1. **`ItemRecord` 内存结构冻结（`424 B <= 440 B`）**：新增画质、VLM 富化、版本计数、关联计数与 C2PA 均存于稀疏 RAM 旁表，不膨胀 500k 主数组常驻内存。
2. **`#78 trove_items_card_meta_slab` bits `7..=10` 零 SQLite I/O**：`quality`（bit 7）、`aiEnrichment`（bit 8，摘要截断 `<= 120` 字符）、`revLinks`（bit 9）、`c2pa`（bit 10）全部由 Rust 内存投影直接流式序列化，500k 120Hz 滚动帧 **0 次 SQLite 查询**，无扩展元数据的普通位图卡片严格返回 **0 字节切片**。
3. **关键帧与人脸特征迁出 Swift 堆**：视频关键帧与人脸向量全面迁移至分区纯 Rust `mmap VecIndex`（`STATE_DIR/semantic/<libKey>/keyframes/` 与 `facecache/<libKey>/vec/`），支持 `OP_DELETE` 墓碑删除与 `compact()` 回收，释放 Swift 进程堆内存；`get_vectors_batch` 自动按 `<= 2048` UID 分批。
4. **O(1) CAS SHA-256 查重与零磁盘水合**：托管库入库双哈希落库后，`dup.find(mode="exact")` 在纯 CAS 桶内执行 **0 次磁盘重哈希**（`hashed == 0`），并支持云端 `.icloud` 占位条目零下载精确匹配；In-Place 冲突探查仅限 `STATE_DIR/inplace/<id>/`（零遍历用户目录树）。
5. **APFS CoW 版本链与有界解析预算**：`revisions.rs` 采用 APFS `clonefile(2)` 写时复制（未改写前额外占盘 `0 B`）；纯 Rust C2PA JUMBF 解析硬上限 `2 MiB`（递归深度 `<= 16`/`24`），纯 Swift `MatroskaWebMDecoder` 扫描硬上限 `48 MiB` / `48` Clusters，杜绝畸形大文件 OOM 或主线程阻塞。
6. **热路径核心编译不变量不变**：`trove-types`/`trove-conditions`/`trove-core` 保持 `opt-level = "s"` 与 `#[inline(never)]` 防 LTO 退化；`sort == "__count_only__"` 零分配快路径、V4 `f64` 相机相对布局、`rebindDelta` O(Δ)、L0 Display P3 ASTC 8×8（`<= 512 MiB`）与懒编译 HDR L2 均完整维持。

---

## 2. 历史实测测试平台与构建产物基线（`v0.8.5` @ `086f9dd`）

- **实测主机环境（`v0.8.5` @ `086f9dd`）**：`Apple M5`（`arm64`，10 核，16 GiB RAM）· `macOS 27.2`（Build `26B123`）· `pmset lowpowermode = 0`
- **实测工具链（`v0.8.5` @ `086f9dd`）**：`Rust 1.100.1` · `Swift 6.4` · `Python 3.14.4` · `Node.js v24.15.0`
- **门禁与基准工具**：`./tools/gate.sh`、`tools/check_ssot.py --strict --require-app`、`TroveVerify --scale-500k-stress`、`trove-bench`、`tools/bench_rust.py`

### 历史构建产物与纯净度实测（`v0.8.5` @ `086f9dd` 全量 `--release`）

| 产物（`v0.8.5` @ `086f9dd` 实测） | 精确体积 | 说明 |
| --- | --- | --- |
| **`dist/TroveNative.app`**（v0.8.5，未内置伴生 `trove` CLI 前基线） | **`21.19 MiB`**（`du -sk` `21,700 KiB`，主二进制 **`20.04 MiB`** [`21,012,080 B`]，内置 `TroveExtension.zip` **`94.64 KiB`** [`96,915 B`]） | 混合 Cargo Release Profile（默认 `opt-level="z"` + Fat LTO + `codegen-units=1` + `strip="symbols"` + `panic="unwind"`，热路径为 `opt-level="s"`，`libtrove_ffi.a` **`20.68 MiB`** [`21,685,152 B`]）+ Swift `-Osize` machine-outliner + 无损 zlib-9 `.icns`；**0** `@Observable`、**0** `.xcstrings`、**0** `readOnlyGuardMessage`、**0** `AnyView`、**0** 验证符号、**0** 非系统动态库 |
| `native/TroveMac/.build/release/TroveVerify` | **`75.85 MiB`**（`79,536,104 B`，`-O`） | 独立验证/E2E/500k 压测可执行文件（仅 `-DTROVE_VERIFY` 构建，不进生产包） |
| Rust Release CLI / 服务二进制 | `trove` **`3.84 MiB`** / `trove-mcp` **`5.28 MiB`** / `trove-server` **`6.18 MiB`** / `trove-migrate` **`2.67 MiB`** | `trove-rs/target/release/` 独立静态产物（零 Python 依赖；`v0.9.5` 起 `trove` 同时单包内置于 `TroveNative.app/Contents/MacOS/trove`） |
| `dist/Trove.app`（Legacy Electron，维护冻结） | `~235 MB` | 含 Electron + Chromium 运行时与 Python 脚本 |

---

## 3. 500k 原生全链路压测历史基线（`v0.8.5` @ `086f9dd` · `TroveVerify --scale-500k-stress`）

> 实测环境：Apple M5 · macOS 27.2 · `lowpowermode = 0`，真实 500,000 条 Schema v3 `.trovelib` 混排托管库（`v0.8.5` @ `086f9dd`，`passed = true`）：

| 维度 | 实测指标 | 实测值（`086f9dd`） | 验收红线 / 说明 |
| --- | --- | ---: | --- |
| **规模与建库** | 资产总量 / `seed_ms` / `open_500k_ms` | **`500,000`** / `2,129.67 ms` / **`1,707.93 ms`** | 真实 SQLite Schema v3 500k 行冷载 |
| **全量查询与零分配计数** | `query_all_500k_ms` / `count_only_ms`（`hero=10,000`） | **`8.95 ms`** / **`0.011 ms`** | 智能文件夹 O(1)/零分配快路径 |
| **V4 `f64` 布局** | `v4_layout.compute_ms` / `total_h` | **`45.70 ms`** / **`27,484,914.33 pt`** | `trove-core/src/layout.rs`（`opt-level="s"` + `LayoutSink`）突破 Float32 `16.77M` 悬崖 |
| **大坐标精度与深底查询** | Float32 误差 vs V4 相机相对误差 / `deep_spatial_query_ms` | `0.9671 pt` → **`0.00002 pt`** / **`0.075 ms`** | 精度提升 **~48,000×**，在 `y = 27,484,014.33 pt` 亚毫秒视口命中 |
| **O(Δ) 增量重绑** | `rebind_delta` P50 / P95（`bind_500k_ms = 39.64 ms`，`non_reset_count = 10`） | **`0.005 ms`** / **`0.006 ms`** | 远优于 `< 1.0 ms` 红线 |
| **视口批量 Slab** | `captions_slab` P50 (P99) / **`#78 card_meta_slab`** P50 (P99) | **`0.002 ms`** (`0.003 ms`) / **`0.047 ms`** (`0.112 ms`) | 16 项视口零逐卡跨 FFI 往返（红线 `< 0.5 ms`） |
| **纯 Rust `VecIndex`** | 50k × 768 维 Scope-Aware Hybrid RRF（5k scope，build `722.22 ms`）P50 / P99 | **`1.616 ms`** / **`1.841 ms`** | 1-bit `4.8 MB` + mmap INT8 `38.4 MB`，`scope_leaks = 0`，`planted_top1_hit = true` |
| **分页 GPU 治理** | L0 ASTC 8×8 v3 P3 / L1 / L2 / 总 GPU 显存 | `10.63` / `84.0` / `64.0` / **`158.63 MiB`** | L0 硬上限 `<= 512 MiB`（Display P3），`budget_ok = true`，进程 `phys_footprint = 863.52 MiB` |
| **120Hz 离屏渲染** | 60 帧（含 `27.48M pt` 深底 29 张卡）P50 / P99 | **`1.351 ms`** / **`3.073 ms`** | 远低于 120Hz `8.33 ms` 帧预算（`within_120hz_budget_p50 = true`） |
| **分类 ABI 校验** | `taxonomy_v4` (`ok = true`) | `v3 = 52 B` / `v4 = 72 B` / `model3d_raw = 8` | `valid_domains = 16`，与 `check_ssot.py` 100% 一致 |

---

## 4. 原生三模存储与对账历史基线（`v0.8.5` @ `086f9dd` · `trove-bench`，`ItemRecord = 424 B`）

### 4.1 `.trovelib` 20k / `--realistic` 与 In-Place 5k 实测（`v0.8.5` @ `086f9dd` · `lowpowermode = 0`）

| 场景（命令） | 关键实测指标（`086f9dd` · `lowpowermode = 0`） | 说明 |
| --- | --- | --- |
| **20k `.trovelib`**（`trove-bench --format trovelib --items 20000`，FTS5 关） | `cold_load = 17.985 ms` · `rss = 46.141 MiB`（峰值 `51.547`）· `query_default = 0.000 ms` · `query_text = 0.076 ms` · `query_filter = 0.334 ms` · `batch_500 = 10.270 ms`（`cold_reloads = 0`）· `undo_500 / redo_500 = 13.410 / 12.570 ms` · `batch_1 = 0.399 ms` · `undo_1 / redo_1 = 0.129 / 0.110 ms` · `group_counts = 1.583 ms` · `group_date = 0.902 ms` · `dup_scan = 67.300 ms` | 冷启 `17.99 <= 45 ms`，单条写/撤销/重做全亚毫秒，零冷重载 |
| **20k `.trovelib --realistic`**（含 EXIF/AI Prompt/OCR/FTS5） | `cold_load = 26.948 ms` · `rss = 26.094 MiB`（峰值 `55.126`）· `query_text = 0.126 ms` · `query_filter = 0.331 ms` · `query_realistic_ai = 0.353 ms` · `query_realistic_ocr = 7.555 ms` · `batch_500 = 83.909 ms` · `undo_500 / redo_500 = 56.288 / 38.706 ms` · `batch_1 = 0.425 ms` · `undo_1 / redo_1 = 0.181 / 0.153 ms` · `group_counts = 1.452 ms` · `group_date = 0.936 ms` · `dup_scan = 66.308 ms` | 真实富文本/EXIF/AI/OCR + FTS5 场景冷载 `26.95 ms`，AI/OCR 检索亚毫秒至个位数毫秒 |
| **5k In-Place 原位对账**（`trove-bench --format inplace --items 5000`，20 目录） | `initial_full_scan = 200.188 ms` · `cold_load = 11.771 ms` · `rss = 28.532 MiB`（`ru_maxrss 36.531`）· `reconcile_noop = 19.987 ms` · `reconcile_50 = 11.708 ms` · `reconcile_50_rename_only = 11.687 ms` · `l1_ids_preserved = true` · `zero_root_pollution = true` | 跨移动/改名 L1 `(dev, ino)` 100% 保 ID，用户目录 **0 私有文件污染** |

### 4.2 `.trovelib` 20k / 100k / 500k 规模参考与 Eagle APFS 迁移基线（Apple M5 历史实测）

| 指标 | 20k Eagle（参考） | 20k `.trovelib` 红线 | 100k `.trovelib`（P-core / 红线） | 500k `.trovelib`（P-core / 红线） |
| --- | ---: | ---: | ---: | ---: |
| **冷启（无 `.rcache`）** | `438.456 ms` | `<= 45 ms`（`086f9dd` 实测 `17.99 ms`） | `53.316 ms`（`<= 180 ms`） | `257.425 ms`（`<= 850 ms`） |
| **批写 500 条（`cold_reloads=0`）** | `~450+ ms` | `<= 8–12 ms` | `5.794 ms`（`<= 12 ms`） | `5.499 ms`（`<= 20 ms`） |
| **常驻 / 峰值 RSS（`phys_footprint`）** | `64.72 MB` | `<= 35–55 MiB` | `49.03 / 91.06 MB`（`<= 130 MB`） | `250.03 / 462.66 MB`（`<= 480 MB`） |

- **Eagle `.library` → `.trovelib` APFS 迁移（20,000 项，`trove-migrate --mode clonefile`）**：核心迁移 **`1.372 s`**（总 Wall Time **`1.706 s`** `<= 5 s`），原文件额外磁盘占用 **`0 B`**（APFS CoW），终态 WAL **`0 B`**。
- **Rust vs Legacy Python 历史对比（5k / 20k Eagle `.library`）**：冷启提速 **4.14× / 3.25×**、查询筛选提速 **11–21.5×**、20k 缩略图吞吐提速 **11.69×**（`13,205 /s` vs `1,129 /s`）、常驻内存节省 **3.14× / 1.58×**。

---

## 5. Stage 2 全仓重构历史对比（`v0.8.5`：`3a9e956` → `086f9dd`）

| 维度 | 重构前基线（`3a9e956`） | 重构后实测（`086f9dd`） | 净改善 |
| --- | ---: | ---: | --- |
| **全仓代码净增减（217 文件）** | 基线 | `+60,701 / -74,802` | **`-14,101` 净 LOC**（含清除 1,451 LOC 死视图、344 LOC 手写 zlib、340 LOC 手写 DEFLATE） |
| **SwiftUI `AnyView` 残留** | `115` 处（8 文件） | **`0` 处** | **100% 清零**（延续至 v0.9.5） |
| **500k `open_500k_ms`** | `1,758.68 ms` | **`1,707.93 ms`** | **-2.9%** 更快冷载 |
| **500k `count_only_ms`** | `0.083 ms` | **`0.011 ms`** | **7.5× 提速** |
| **500k `v4_layout.compute_ms`** | `70.81 ms` | **`45.70 ms`** | **1.55× 提速**（统一泛型 `LayoutSink` + `opt-level="s"`） |
| **500k `deep_spatial_query_ms`** | `0.258 ms` | **`0.075 ms`** | **3.44× 提速** |
| **50k `VecIndex` Hybrid RRF P50** | `1.70 ms` | **`1.616 ms`** | **-4.9%** 更低延迟（`scope_leaks = 0`） |
| **`./tools/gate.sh fast` 耗时** | `~2–4 s` | **`~0.26 s`**（单进程 Node + 单次 `nm`） | **~8–15× 提速** |

---

## 6. v0.9.5 回归门禁与复现命令

```bash
# 1. 日常分级门禁（已移出冻结态 Legacy，零重复项）
./tools/gate.sh fast                                                   # <1s：tools/ + 33 扩展 JS 语法 + 全仓 SSoT 红线
./tools/gate.sh swift [--suite core|fast|assets|v095|all] [--with-app] # 跳过 Rust，快速 Verify + E2E（v095 8 项 / core 30 项 / all 87 项）
./tools/gate.sh rust  [--suite core|v095|all] [--with-app]             # Rust 294 单测 + 编译 trove-ffi(+trove CLI) + Verify + E2E
./tools/gate.sh release --with-day0 --with-500k                        # 发版全量：Rust release + 生产 App(含内置 trove CLI) + 87/87 E2E + DMG dry-run + Day-0 + 500k

# 2. 原生三模存储与对账热路径基准
./trove-rs/target/release/trove-bench --format trovelib --items 20000
./trove-rs/target/release/trove-bench --format trovelib --realistic --items 20000
./trove-rs/target/release/trove-bench --format inplace --items 5000

# 3. 500k 原生规模压力探针（需 -O 构建 TroveVerify）
./tools/build_native_mac_app.sh --skip-rust --verify-only
./native/TroveMac/.build/release/TroveVerify --scale-500k-stress --out /tmp/trove_scale_500k.json
```
