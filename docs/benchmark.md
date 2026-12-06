# Trove 性能基准测试与回归门禁

本文档为全仓性能基准数据的**唯一归口**（当前版本 **`v0.8.5`**，基于全仓六大块重构完成后的实测数据，对应代码快照 `086f9dd`），覆盖 **500k 原生规模压力探针（`TroveVerify --scale-500k-stress`）**、**`.trovelib` 托管库（20k / `--realistic` / 100k / 500k）**、**In-Place 原位增量对账**、**Stage 2 全仓重构前后对比**、**包体与产物统计** 及 **自动化回归门禁命令**。所有改动严格遵守“**索引、查询、布局、渲染、IO 热路径性能只升不降**”红线。

---

## 1. 测试平台、构建产物与纯净度统计（v0.8.5 重构后实测）

- **主机环境**：`Apple M5`（`arm64`，10 核，16 GiB RAM）· `macOS 27.2`（Build `26B123`）· `pmset lowpowermode = 0`
- **工具链**：`Rust 1.100.1` · `Swift 6.4` · `Python 3.14.4` · `Node.js v24.15.0`
- **门禁与基准工具**：
  - `./tools/gate.sh`（统一分级门禁：`fast` 亚秒级静态+SSoT / `swift` / `rust` / `release`，零 Legacy 依赖）
  - `tools/check_ssot.py --strict --require-app`（全仓契约、包体与符号红线门禁，全量 184==184 扩展表校验，默认 `readOnlyGuardMessage == 0`、`25.0 MiB` 软预算预警）
  - `TroveVerify --scale-500k-stress`（真实 500,000 条 Schema v3 `.trovelib` 全链路压测）
  - `trove-bench`（原生 `.trovelib` 20k / `--realistic` / 100k / 500k、In-Place 5k 增量对账与 Eagle `.library` 微基准 + RSS）
  - `tools/bench_rust.py`（驱动 `trove-bench`、`trove-server`、`trove-mcp` 与 `TroveVerify --scale-500k-stress` 对比）

### 构建产物与纯净度统计（`086f9dd` 全量 `--release` 实测）

| 产物 | 精确体积 | 说明 |
| --- | --- | --- |
| **`dist/TroveNative.app`**（v0.8.5 纯生产） | **`21.19 MiB`**（`du -sk` `21,700 KiB`，主二进制 **`20.04 MiB`** [`21,012,080 B`]，内置 `TroveExtension.zip` **`94.64 KiB`** [`96,915 B`]；软预算预警线 `<= 25.0 MiB`，默认无硬阻断，可经 `--max-app-mib` / `TROVE_MAX_APP_KB` 显式设限） | 混合 Cargo Release Profile（默认 `opt-level="z"` + Fat LTO + `codegen-units=1` + `strip="symbols"` + `panic="unwind"`，热路径 `trove-types`/`trove-conditions`/`trove-core` 为 `opt-level="s"`，`libtrove_ffi.a` **`20.68 MiB`** [`21,685,152 B`]）+ Swift `-Osize` machine-outliner + 无损 zlib-9 `.icns`；完整内置 Schema v3 / 184 扩展名 8 域分类 / 15 路舞台 / 视频模式 / 三区灯箱 / Liquid Glass 设置 / 私密空间 & Boss Key / iCloud 双层同步 / 78 C-ABI / 57 Actions / 原地 `--mcp`（19 RO / 59 RW）/ 9 端点采集 / 双语 `.lproj`（**3,226** 键 1:1）；`cargo test` **216/216（0 警告）**、`TroveVerify --e2e-suite` **78/78（16 套件，`15.22 s`）**、Day-0 Live UI **11/11（`0` 闲置 `objectWillChange`）**、500k 压测与 `codesign --verify --deep --strict` 全绿，**0** `@Observable`，**0** `.xcstrings`，**0** `readOnlyGuardMessage`，**0** `AnyView`，**0** 验证符号，**0** 非系统动态库 |
| `native/TroveMac/.build/release/TroveVerify` | **`75.85 MiB`**（`79,536,104 B`，`-O`） | 独立验证/E2E/500k 压测可执行文件（仅 `-DTROVE_VERIFY` 构建，不进生产包） |
| Rust Release CLI / 服务二进制 | `trove` **`3.84 MiB`** / `trove-mcp` **`5.28 MiB`** / `trove-server` **`6.18 MiB`** / `trove-migrate` **`2.67 MiB`** | `trove-rs/target/release/` 独立静态产物（零 Python 依赖） |
| `dist/Trove.app`（Legacy Electron，维护冻结） | `~235 MB` | 含 Electron + Chromium 运行时与 Python 脚本 |

---

## 2. 500k 原生全链路压测实测（`TroveVerify --scale-500k-stress`）

> 实测环境：Apple M5 · macOS 27.2 · `lowpowermode = 0`，真实 500,000 条 Schema v3 `.trovelib` 混排托管库（`086f9dd`，`passed = true`）：

| 维度 | 实测指标 | 实测值 | 验收红线 / 说明 |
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

## 3. 原生三模存储与对账实测（`trove-bench`，`ItemRecord = 424 B`）

### 3.1 v0.8.5 重构后 `.trovelib` 20k / `--realistic` 与 In-Place 5k 实测（`lowpowermode = 0`）

| 场景（命令） | 关键实测指标（`086f9dd` · `lowpowermode = 0`） | 说明 |
| --- | --- | --- |
| **20k `.trovelib`**（`trove-bench --format trovelib --items 20000`，FTS5 关） | `cold_load = 17.985 ms` · `rss = 46.141 MiB`（峰值 `51.547`）· `query_default = 0.000 ms` · `query_text = 0.076 ms` · `query_filter = 0.334 ms` · `batch_500 = 10.270 ms`（`cold_reloads = 0`）· `undo_500 / redo_500 = 13.410 / 12.570 ms` · `batch_1 = 0.399 ms` · `undo_1 / redo_1 = 0.129 / 0.110 ms` · `group_counts = 1.583 ms` · `group_date = 0.902 ms` · `dup_scan = 67.300 ms` | 冷启 `17.99 <= 45 ms`，单条写/撤销/重做全亚毫秒，零冷重载 |
| **20k `.trovelib --realistic`**（含 EXIF/AI Prompt/OCR/FTS5） | `cold_load = 26.948 ms` · `rss = 26.094 MiB`（峰值 `55.126`）· `query_text = 0.126 ms` · `query_filter = 0.331 ms` · `query_realistic_ai = 0.353 ms` · `query_realistic_ocr = 7.555 ms` · `batch_500 = 83.909 ms` · `undo_500 / redo_500 = 56.288 / 38.706 ms` · `batch_1 = 0.425 ms` · `undo_1 / redo_1 = 0.181 / 0.153 ms` · `group_counts = 1.452 ms` · `group_date = 0.936 ms` · `dup_scan = 66.308 ms` | 真实富文本/EXIF/AI/OCR + FTS5 场景冷载 `26.95 ms`，AI/OCR 检索亚毫秒至个位数毫秒 |
| **5k In-Place 原位对账**（`trove-bench --format inplace --items 5000`，20 目录） | `initial_full_scan = 200.188 ms` · `cold_load = 11.771 ms` · `rss = 28.532 MiB`（`ru_maxrss 36.531`）· `reconcile_noop = 19.987 ms` · `reconcile_50 = 11.708 ms` · `reconcile_50_rename_only = 11.687 ms` · `l1_ids_preserved = true` · `zero_root_pollution = true` | 跨移动/改名 L1 `(dev, ino)` 100% 保 ID，用户目录 **0 私有文件污染** |

### 3.2 `.trovelib` 20k / 100k / 500k 规模参考与 Eagle APFS 迁移基线（Apple M5）

| 指标 | 20k Eagle（参考） | 20k `.trovelib` 红线 | 100k `.trovelib`（P-core / 红线） | 500k `.trovelib`（P-core / 红线） |
| --- | ---: | ---: | ---: | ---: |
| **冷启（无 `.rcache`）** | `438.456 ms` | `<= 45 ms`（实测 `17.99 ms`） | `53.316 ms`（`<= 180 ms`） | `257.425 ms`（`<= 850 ms`） |
| **批写 500 条（`cold_reloads=0`）** | `~450+ ms` | `<= 8–12 ms` | `5.794 ms`（`<= 12 ms`） | `5.499 ms`（`<= 20 ms`） |
| **常驻 / 峰值 RSS（`phys_footprint`）** | `64.72 MB` | `<= 35–55 MiB` | `49.03 / 91.06 MB`（`<= 130 MB`） | `250.03 / 462.66 MB`（`<= 480 MB`） |

- **Eagle `.library` → `.trovelib` APFS 迁移（20,000 项，`trove-migrate --mode clonefile`）**：核心迁移 **`1.372 s`**（总 Wall Time **`1.706 s`** `<= 5 s`），原文件额外磁盘占用 **`0 B`**（APFS CoW），终态 WAL **`0 B`**。
- **Rust vs Legacy Python 历史对比（5k / 20k Eagle `.library`）**：冷启提速 **4.14× / 3.25×**、查询筛选提速 **11–21.5×**、20k 缩略图吞吐提速 **11.69×**（`13,205 /s` vs `1,129 /s`）、常驻内存节省 **3.14× / 1.58×**。

---

## 4. Stage 2 全仓重构前后对比（`3a9e956` → `086f9dd`）

| 维度 | 重构前基线（`3a9e956`） | 重构后实测（`086f9dd`） | 净改善 |
| --- | ---: | ---: | --- |
| **全仓代码净增减（217 文件）** | 基线 | `+60,701 / -74,802` | **`-14,101` 净 LOC**（含清除 1,451 LOC 死视图、344 LOC 手写 zlib、340 LOC 手写 DEFLATE） |
| **Rust 单测 / 编译警告** | `211/211` | **`216/216` / `0 警告`** | `+5` 回归单测（`net_guard`/`imageio`/提示词等），全 11 Crate 0 警告 |
| **SwiftUI `AnyView` 残留** | `115` 处（8 文件） | **`0` 处** | **100% 清零**，配合 `Equatable` 叶子视图与 `LibrarySummarySnapshot` 单脉冲更新 |
| **500k `open_500k_ms`** | `1,758.68 ms` | **`1,707.93 ms`** | **-2.9%** 更快冷载 |
| **500k `count_only_ms`** | `0.083 ms`（`5a10e4e` 后 `0.024 ms`） | **`0.011 ms`** | 较初始基线 **7.5× 提速**（较 `5a10e4e` 再提速 **2.2×**） |
| **500k `v4_layout.compute_ms`** | `70.81 ms` | **`45.70 ms`** | **1.55× 提速**（统一泛型 `LayoutSink` + `opt-level="s"`） |
| **500k `deep_spatial_query_ms`** | `0.258 ms` | **`0.075 ms`** | **3.44× 提速** |
| **50k `VecIndex` Hybrid RRF P50** | `1.70 ms` | **`1.616 ms`** | **-4.9%** 更低延迟（`scope_leaks = 0`） |
| **`dist/TroveNative.app` 体积** | `21.22 MiB`（`21,728 KiB`） | **`21.19 MiB`**（`21,700 KiB`） | **`-28 KiB`**（远低于 `25.0 MiB` 软预算） |
| **`libtrove_ffi.a` 静态库体积** | `21.20 MiB`（`22,229,960 B`） | **`20.68 MiB`**（`21,685,152 B`） | **`-532 KiB`（-2.45%）** |
| **`TroveExtension.zip` 内置扩展** | `104.11 KiB`（`106,608 B`） | **`94.64 KiB`**（`96,915 B`） | **`-9.47 KiB`（-9.1%）** |
| **`TroveVerify` (`-O`) 体积** | `76.28 MiB`（`79,986,520 B`） | **`75.85 MiB`**（`79,536,104 B`） | **`-440 KiB`** |
| **`./tools/gate.sh fast` 耗时** | `~2–4 s` | **`~0.26 s`**（单进程 Node + 单次 `nm`） | **~8–15× 提速** |

---

## 5. 回归门禁与复现命令

```bash
# 1. 日常分级门禁（已移出冻结态 Legacy，零重复项）
./tools/gate.sh fast                                              # <1s：tools/ + extension/ 语法 + 全仓 SSoT 红线
./tools/gate.sh swift [--suite core|fast|assets|all] [--with-app] # ~1min：跳过 Rust，快速 Verify + 核心 30 项 E2E
./tools/gate.sh rust  [--suite core|all] [--with-app]             # Rust 216/216 单测 + 仅编 trove-ffi + Verify + E2E
./tools/gate.sh release --with-day0 --with-500k                   # 发版全量：Rust release + 生产 App + 78/78 E2E + DMG dry-run + Day-0 + 500k

# 2. 原生三模存储与对账热路径基准
./trove-rs/target/release/trove-bench --format trovelib --items 20000
./trove-rs/target/release/trove-bench --format trovelib --realistic --items 20000
./trove-rs/target/release/trove-bench --format inplace --items 5000

# 3. 500k 原生规模压力探针（需 -O 构建 TroveVerify）
./tools/build_native_mac_app.sh --skip-rust --verify-only
./native/TroveMac/.build/release/TroveVerify --scale-500k-stress --out /tmp/trove_scale_500k.json
```
