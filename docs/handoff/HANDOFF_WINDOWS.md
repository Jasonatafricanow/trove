# Trove 阶段一（P0）完工与 Windows 主力机交接手册

> 生成日期：2026-12-11  
> 本地仓库路径（本台 Mac）：`/Users/jason/Developer/trove`  
> 开发分支：`feat/phase1-p0-foundation`（基于 `RAINAZE/trove` `v0.9.5` / `48ae83d`）

---

## 1. 本台 Mac 已完成并验证的工作（阶段一 P0 全部闭环）

| 对应需求文档任务 | 改动文件 | 落地内容 |
| --- | --- | --- |
| **#1 修复人脸头像居中拉伸 / 边缘拉丝 Bug** | `native/TroveMac/Sources/TroveNative/AI/FaceDetectionAligner.swift`<br>`native/TroveMac/Sources/TroveNative/Views/PersonFacesDetailSheet.swift` | 1. 新增纯函数 `FaceDetectionAligner.computePortraitCropRect(...)`，以人脸中心为基准扩展 1:1 正方形裁切框，并将边长 `side` 严格钳制在 `min(imageWidth, imageHeight)`、原点 `(sx0, sy0)` 钳制在图像合法边界内；<br>2. `cropPortrait160JPEG` 改用 `kvImageBackgroundColorFill`（消除边缘人脸因 `kvImageEdgeExtend` 造成的边缘像素拉丝变形），同时保留 `warpUmeyama112` 的 ArcFace 112×112 识别向量一致性；<br>3. `PersonAvatarView` 明确使用 `.scaledToFill()` + `.frame(width:height:alignment:.center)` + `.clipped()`，确保旧缓存头像亦零拉伸。 |
| **#2 锁定本地索引与缓存目录规范** | `trove-rs/crates/trove-store/src/volume_guard.rs`<br>`trove-rs/crates/trove-store/src/lib.rs`<br>`native/TroveMac/Sources/TroveNative/Core/TrovePaths.swift` | 1. Rust 侧新增跨平台（macOS `statfs`/`MNT_LOCAL`、Linux `statfs` magic、Windows UNC）的 `classify_volume_locality`、`is_network_volume` 与 `ensure_local_state_dir`，强制拒绝将 `STATE_DIR` / SQLite / 向量索引放至 SMB/NFS/WebDAV 网络卷或云同步目录；<br>2. Swift 侧 `TrovePaths.stateRoot()` 同步加入 `unsafeStateDirReason(for:)` 守卫：一旦 `TROVE_STATE_DIR` 指向网络卷或 iCloud/CloudStorage 同步目录，立即拒绝并安全回退到本机 `~/Library/Application Support/Trove`。 |
| **#3 定义统一资产源抽象层（Storage Provider）** | `trove-rs/crates/trove-store/src/storage_provider.rs`<br>`trove-rs/crates/trove-store/src/lib.rs` | 1. 抽离跨平台 `StorageProvider` Trait（枚举分页 `list_entries`、元数据 `stat_entry`、字节范围流读 `read_range`、8KiB 前缀指纹 `quick_fingerprint`、流式 `sha256_hex`、增量对账 `diff_since`）及 `StorageProviderRegistry`；<br>2. 落地 `LocalFsProvider`（含路径越界与符号链接逃逸防线）与 `ICloudDriveProvider`（严格遵守 Download-Storm Gate，识别 `.icloud`/`SF_DATALESS` 占位符且不触发下载风暴）。 |
| **阶段二–五跨端协议契约定稿** | `docs/handoff/PROTOCOL_CONTRACTS.md` | 锁定 `SmbNasProvider`/`WebDavProvider`/`GoogleDriveProvider`、客户端 ↔ 外置独显算力机异步 HTTP/JSON 推理协议、SQLite 动态元数据 Schema 引擎 DDL，以及受控词表（Taxonomy + 样图锚点）产品自动分类与人工纠偏闭环契约。 |

---

## 2. 推送到你的 GitHub Fork（一键交接给 Windows 主力机）

### 步骤 A：在 GitHub 网页上 Fork `RAINAZE/trove`
打开 <https://github.com/RAINAZE/trove> 点击右上角 **Fork** 到你的账号（假设你的 GitHub 用户名为 `<YOUR_USER>`）。

### 步骤 B：在本台 Mac 上把当前分支推到你的 Fork
```bash
cd /Users/jason/Developer/trove
git remote add fork https://github.com/<YOUR_USER>/trove.git
git push -u fork feat/phase1-p0-foundation
```
> 推送后，GitHub 仓库的 **Actions → Trove CI** 会自动在云端 `macos-15` Runner 上跑一遍编译与测试；也可以在 **Actions** 页点击 **Run workflow** 手动触发。

### 步骤 C：在 Windows 主力机上接手开发
```powershell
git clone -b feat/phase1-p0-foundation https://github.com/<YOUR_USER>/trove.git
cd trove
```

---

## 3. Windows 主力机后续推荐开发顺序

1. **阶段三 #7–#8（推荐最先在 Windows 独显机上做）**：
   - 按 `docs/handoff/PROTOCOL_CONTRACTS.md` 第 2 节新建独立目录（如 `worker/`），用 Python (FastAPI + Docker) 或 Rust 实现局域网算力 Worker，提供 `/v1/health`、`/v1/jobs`、`/v1/search/semantic`，接入本地 VLM + 多语言 Embedding + Rerank 及云端 API 降级。
2. **阶段二 #4–#6（纯 Rust，Windows 上可写代码与跑核心单测）**：
   - 在 `trove-rs/crates/trove-store/src/` 下按 `StorageProvider` Trait 实现 `SmbNasProvider`、`WebDavProvider` 和 `GoogleDriveProvider`，并在客户端注册到 `StorageProviderRegistry`。
   - 推送分支后交由 GitHub Actions `macos-15` 验证 macOS 编译与完整门禁。
3. **阶段四 #10–#11 & 阶段五 #12–#14**：
   - 在 `trove-store` 落地 `metadata_schemas` / `asset_schema_values`（Schema v4 迁移 + 加权公式求值）；
   - 在 Worker 侧落地视频关键帧抽帧与受控词表（Taxonomy + 基准样图）产品分类管线（可直接拿你 `Mac媒体资产.trovelib` 里的珠宝类目作测试集！）。
4. **Swift UI 侧增量改动（客户端设置页 / Schema 渲染 / 人工纠偏按钮）**：
   - 在 Windows 改完 `native/TroveMac/` 推到 Fork，由 GitHub Actions `macos-15` 自动验证编译与 E2E；需要真机肉眼验收时再回本台 Mac `git pull && ./tools/build_native_mac_app.sh` 即可。

---

## 4. 本次交接验证结果

- **Rust 全仓单元测试（11 Crates）**：**301 / 301 通过（0 失败）**，包含新增的 `volume_guard`（3 项）与 `storage_provider`（3 项）单测，以及 `cargo build --release` 全仓编过。
- **本机真机 SMB 卷与人脸裁切验证**：
  - `TrovePaths.unsafeStateDirReason` 实测对 `/Volumes/MediaShare` 准确识别为 `network volume (smbfs)` 并拒绝、对 iCloud Drive 拒绝、对本机 `/tmp` 放行；
  - `FaceDetectionAligner.computePortraitCropRect` 对顶部边缘、窄竖图近景、超宽屏角落、左下边缘 4 类极端长宽比实测全部满足 `1:1` 严格界内裁切（零越界、零边缘拉丝）。
- **SSoT 与工程红线校验**：`python3 -X utf8 tools/check_ssot.py --strict --skip-app` 全部 **PASS**（C-ABI `78/78`、本地化 `6488/6488`、`@Observable=0`、`.xcstrings=0`）。
- **关于 Swift 全包编译说明**：我们修改的 3 个 Swift 文件零编译报错；但本台 Mac 当前 Command Line Tools 为 **macOS 14.4 SDK / Swift 5.10**，缺少上游 `v0.9.5` 所需的 macOS 15 SDK 符号（如 `CalculateImageAestheticsScoresRequest`、`PHAssetMediaSubtype.spatialMedia`），因此将本分支推送到你的 Fork 后，直接由仓库自带的 **GitHub Actions (`macos-15` Runner)** 完成最终 `.app` 构建与 E2E 门禁验收即可（或在本机升级 Xcode CLT 至 macOS 15+ SDK 后运行 `./tools/build_native_mac_app.sh`）。

---

## 5. 工程红线速记（来自 `AGENTS.md`）

- **C-ABI 预算**：`trove-ffi` 导出函数总数须保持 `<= 78`（当前 `78/78`，如需扩展优先复用 JSON Action/Workflow 控制面，勿轻易新增顶层 `extern "C"` 函数）。
- **Swift 纯 CLT 兼容**：严禁使用 `@Observable` 宏与 `.xcstrings`；新增本地化文案须同步写入 `en.lproj` 和 `zh-Hans.lproj` 保持 1:1 键对齐。
- **数据安全底线**：SQLite / 向量索引 / 缩略图严禁放上 SMB/NAS 或云同步目录；In-Place 模式下严禁降级 `removeItem`/`unlink`。
