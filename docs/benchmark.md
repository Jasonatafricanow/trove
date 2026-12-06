# Trove 性能基准与回归门禁

本文档记录 Trove 的基准测试数据与回归验证命令，涵盖 50 万规模压力测试（`TroveVerify --scale-500k-stress`）、`.trovelib` 与原位目录存储微基准（`trove-bench`）、重构前后对比、构建产物体积与日常门禁入口。所有热路径改动须保证索引、查询、布局、渲染与 IO 性能不回退。

---

## 1. 测试平台与构建产物

### 基准环境

- **主机**：Apple M5（`arm64`，10 核，16 GiB RAM），macOS 27.2（Build `26B123`），`pmset lowpowermode = 0`
- **工具链**：Rust 1.100.1、Swift 6.4、Python 3.14.4、Node.js v24.15.0
- **测试工具**：`./tools/gate.sh`、`tools/check_ssot.py`、`TroveVerify --scale-500k-stress`、`trove-bench` 与 `tools/bench_rust.py`

### 产物体积与纯净度（v0.9.0 Release）

| 产物 | 体积 | 说明 |
| --- | --- | --- |
| **`dist/TroveNative.app`** | `~23.2 MiB`（`Trove-0.9.0-arm64.dmg` 压缩后 `12.59 MiB`；软预算上限 `25.0 MiB`） | 纯 Apple 系统框架加 `libtrove_ffi.a`，0 第三方 Swift 依赖，0 Python 运行时，0 验证符号，0 `@Observable`，0 `.xcstrings`，0 `AnyView`，双语键 5,556 项 1:1 对齐，Rust 255 单测全过 |
| **`TroveVerify`**（`-O`） | `~75.9 MiB` | 独立验证、E2E 与 500k 压测可执行文件，仅在 `-DTROVE_VERIFY` 下构建，不进入生产包 |
| **Rust CLI 与服务端** | `trove` `3.84 MiB` · `trove-mcp` `5.28 MiB` · `trove-server` `6.18 MiB` · `trove-migrate` `2.67 MiB` | `trove-rs/target/release/` 独立二进制，无 Python 依赖 |
| **Legacy Electron（已冻结）** | `~235 MB` | 包含 Electron、Chromium 运行时与 Python 脚本，仅作体积参照 |

---

## 2. 500k 原生压力测试（`TroveVerify --scale-500k-stress`）

在真实 500,000 条 Schema v3 `.trovelib` 混排库上的实测结果（Apple M5 · macOS 27.2 · `lowpowermode = 0`）：

| 维度 | 指标 | 实测值 | 基线说明 |
| --- | --- | ---: | --- |
| **建库与冷载** | 资产数 / 建库耗时 / 冷载耗时 | `500,000` / `2,129.67 ms` / **`1,707.93 ms`** | 50 万行 SQLite Schema v3 冷启动 |
| **查询与计数** | 全量查询 / `count_only`（10k 命中） | **`8.95 ms`** / **`0.011 ms`** | 智能文件夹零分配计数快路径 |
| **V4 `f64` 布局** | 布局计算 / 总画布高度 | **`45.70 ms`** / `27,484,914.33 pt` | 突破 Float32 `16.77M pt` 坐标精度悬崖 |
| **深底精度与查询** | Float32 误差 vs V4 误差 / 深底视口查询 | `0.9671 pt` → **`0.00002 pt`** / **`0.075 ms`** | 精度提升约 48,000 倍，深底命中亚毫秒 |
| **增量重绑** | `rebind_delta` P50 / P95（`bind_500k = 39.64 ms`） | **`0.005 ms`** / **`0.006 ms`** | 远低于 `< 1.0 ms` 目标 |
| **视口批取 Slab** | `captions_slab` P50 / `#78 card_meta_slab` P50 | **`0.002 ms`** / **`0.047 ms`** | 16 项视口单次跨 FFI 批取，目标 `< 0.5 ms` |
| **Rust `VecIndex`** | 50k × 768 维范围混合 RRF P50 / P99（建库 `722.22 ms`） | **`1.616 ms`** / **`1.841 ms`** | 1-bit `4.8 MB` + `mmap` INT8 `38.4 MB`，0 范围泄漏 |
| **分页 GPU 显存** | L0 ASTC / L1 / L2 / 总显存 | `10.63` / `84.0` / `64.0` / **`158.63 MiB`** | L0 硬上限 `512 MiB`，进程内存 `863.52 MiB` |
| **120 Hz 离屏渲染** | 60 帧（含 `27.48M pt` 深底 29 卡）P50 / P99 | **`1.351 ms`** / **`3.073 ms`** | 远低于 120 Hz `8.33 ms` 帧预算 |
| **分类 ABI 校验** | `taxonomy_v4` | `v3 = 52 B` / `v4 = 72 B` / `model3d = 8` | 与 `check_ssot.py` 完全一致 |

---

## 3. 存储与对账微基准（`trove-bench`）

### 3.1 `.trovelib` 20k 与原位 5k 实测（`ItemRecord = 424 B`）

| 场景 | 关键实测指标 | 结论 |
| --- | --- | --- |
| **20k `.trovelib`**（FTS5 关闭） | 冷载 `17.985 ms` · 内存 `46.14 MiB` · 文本查 `0.076 ms` · 筛选 `0.334 ms` · 批写 500 条 `10.270 ms` · 单条写/撤/重做 `0.399 / 0.129 / 0.110 ms` · 查重 `67.300 ms` | 冷载远低于 `45 ms` 门槛，单条写撤重做均亚毫秒，零冷重载 |
| **20k `.trovelib --realistic`**（含 EXIF、AI Prompt、OCR 与 FTS5） | 冷载 `26.948 ms` · 内存 `26.09 MiB`（峰值 `55.13`）· AI 查 `0.353 ms` · OCR 查 `7.555 ms` · 批写 500 条 `83.909 ms` · 单条写/撤/重做 `0.425 / 0.181 / 0.153 ms` | 真实富文本与 FTS5 场景冷载不到 `27 ms` |
| **5k 原位目录对账**（20 子目录） | 首扫 `200.188 ms` · 冷载 `11.771 ms` · 内存 `28.53 MiB` · 空对账 `19.987 ms` · 50 变更 `11.708 ms` · 50 重命名 `11.687 ms` | 跨移动和重命名 100% 保留 ID，目录零私有文件写入 |

### 3.2 20k / 100k / 500k 规模基线与迁移对照

| 指标 | 20k Eagle（参照） | 20k `.trovelib` 目标 | 100k `.trovelib`（实测 / 目标） | 500k `.trovelib`（实测 / 目标） |
| --- | ---: | ---: | ---: | ---: |
| **冷启动** | `438.46 ms` | `<= 45 ms`（实测 `17.99 ms`） | `53.32 ms`（`<= 180 ms`） | `257.43 ms`（`<= 850 ms`） |
| **批写 500 条** | `~450+ ms` | `<= 12 ms` | `5.79 ms`（`<= 12 ms`） | `5.50 ms`（`<= 20 ms`） |
| **常驻 / 峰值内存** | `64.72 MB` | `<= 55 MiB` | `49.03 / 91.06 MB`（`<= 130 MB`） | `250.03 / 462.66 MB`（`<= 480 MB`） |

- **APFS 迁移（20,000 项 Eagle `.library` → `.trovelib`）**：核心耗时 `1.372 s`（总耗时 `1.706 s`），原文件额外占盘 `0 B`（`clonefile` 写时复制）。
- **对比旧版 Python（5k / 20k Eagle 库）**：冷启提速 `4.14×` / `3.25×`，查询提速 `11–21.5×`，20k 缩略图吞吐提速 `11.69×`，常驻内存降低 `3.14×` / `1.58×`。

---

## 4. Stage 2 重构前后对比（`3a9e956` → `086f9dd`）

| 维度 | 重构前 | 重构后 | 变化 |
| --- | ---: | ---: | --- |
| **代码净增减（217 文件）** | 基线 | `+60,701 / -74,802` | 净减少 `14,101` 行（清除死视图与手写压缩实现） |
| **SwiftUI `AnyView`** | `115` 处 | `0` 处 | 全部替换为具体视图与 `Equatable` 叶子节点 |
| **500k `open_500k_ms`** | `1,758.68 ms` | `1,707.93 ms` | `-2.9%` |
| **500k `count_only_ms`** | `0.083 ms` | `0.011 ms` | 提速 `7.5×` |
| **500k `v4_layout.compute_ms`** | `70.81 ms` | `45.70 ms` | 提速 `1.55×` |
| **500k `deep_spatial_query_ms`** | `0.258 ms` | `0.075 ms` | 提速 `3.44×` |
| **50k `VecIndex` RRF P50** | `1.70 ms` | `1.616 ms` | `-4.9%` |
| **`libtrove_ffi.a` 体积** | `21.20 MiB` | `20.68 MiB` | `-532 KiB` |
| **`./tools/gate.sh fast` 耗时** | `~2–4 s` | `~0.26 s` | 提速 `8–15×` |

---

## 5. 复现与门禁命令

```bash
# 分级门禁
./tools/gate.sh fast                                              # 静态语法与 SSoT 校验（< 1s）
./tools/gate.sh swift [--suite core|fast|assets|all] [--with-app] # Swift 客户端快速验证与核心 E2E
./tools/gate.sh rust  [--suite core|all] [--with-app]             # Rust 全仓单测 + FFI + E2E
./tools/gate.sh release --with-day0 --with-500k                   # 发版全量验证

# 存储微基准
./trove-rs/target/release/trove-bench --format trovelib --items 20000
./trove-rs/target/release/trove-bench --format trovelib --realistic --items 20000
./trove-rs/target/release/trove-bench --format inplace --items 5000

# 500k 原生压力测试（需 -O 构建 TroveVerify）
./tools/build_native_mac_app.sh --skip-rust --verify-only
./native/TroveMac/.build/release/TroveVerify --scale-500k-stress --out /tmp/trove_scale_500k.json
```
