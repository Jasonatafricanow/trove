<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/icons/icon-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="assets/icons/icon.png" />
  <img src="assets/icons/icon.png" alt="Trove 应用图标" width="96" height="96" />
</picture>

# Trove

**为 Apple 芯片与 Intel Mac 原生打造，承载你创作的每一份资产。**

没有 Electron，也没有 Python 运行时。由 Swift、Metal 与 Rust 原生构建，在 50 万级素材规模下依然保持 120 Hz 的画布响应与毫秒级检索。

[English](README.md) · **简体中文** · [llms.txt](llms.txt)

[![Release](https://img.shields.io/github/v/release/RAINAZE/trove?include_prereleases&style=flat-square&color=10B981)](https://github.com/RAINAZE/trove/releases/latest)
[![macOS 15+ Apple Silicon](https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-111827?style=flat-square&logo=apple)](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-arm64.dmg)
[![macOS 13+ Intel x86_64](https://img.shields.io/badge/macOS-13%2B%20Intel%20x86__64-374151?style=flat-square&logo=apple)](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-x86_64.dmg)
[![应用体积](https://img.shields.io/badge/应用体积-~32%20MiB%20arm64%20%C2%B7%20~41%20MiB%20x86__64-1F2937?style=flat-square)](#轻盈上阵快得干脆)
[![License: MIT](https://img.shields.io/badge/License-MIT-2563EB?style=flat-square)](LICENSE)

[**下载 Apple 芯片版 (v0.9.5)**](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-arm64.dmg) · [**下载 Intel x86_64 版 (v0.9.5)**](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-x86_64.dmg) · [发版说明](https://github.com/RAINAZE/trove/releases/tag/v0.9.5) · [60 fps 演示片](https://github.com/RAINAZE/trove/releases/download/v0.9.0/Trove-0.9.0-Showcase-60fps.mp4)

<br />

<img src="docs/media/hero-showcase.jpg" alt="Trove 电影级视频灯箱界面" width="100%" />

</div>

> [!NOTE]
> **本 Fork 增强说明（`Jasonatafricanow/trove`，较上游 `RAINAZE/trove` 领先 18 个提交）** — 已向上游提交 PR：[`RAINAZE/trove#1`](https://github.com/RAINAZE/trove/pull/1)（CI/XMP/SDK 修复）与 [`RAINAZE/trove#2`](https://github.com/RAINAZE/trove/pull/2)（远程冷源存储与 GPU 分类工作台）。
> - **统一远程冷源存储（`StorageProvider`）**：新增 SMB NAS、WebDAV（`PROPFIND` + HTTP Range）与 Google Drive（OAuth PKCE + Drive v3 `changes.list` 增量同步 + Byte-Range 流式读取），配套跨平台本地盘 `STATE_DIR` 安全护栏（拒绝在 SMB/iCloud 挂载盘落库）与有界本地 LRU 缓存。
> - **外置 GPU 分类打标工作台**：新增远端 GPU 推理协议、动态 SQLite 元数据 Schema 引擎、独立 Docker GPU Worker（视频关键帧、闭集分类与纠错闭环）、Colab L4 24 小时断连安全 SQLite Drive 热备 + vLLM `guided_json`，以及原生 macOS 设置与分类工作台 UI。
> - **媒体与工具链修复**：1:1 严格边界内人像裁切防边缘拉伸、跨 Rust `meta_probe` 与 Swift 64 字节魔数嗅探的伪装后缀动图 WebP/GIF/APNG/AVIF 全链路兼容、同秒 XMP sidecar 对账修复、Xcode 16.4 / macOS 15.5 SDK 与 Swift 6.1 BC7 编译超时修复。详见 [`CHANGELOG.md`](CHANGELOG.md)。

---

## 实时运行效果

Metal 与 GLSL 实时着色器、MKV/WebM 硬件解码视频审片，以及五贴图 PBR 材质球检视。全部在 Apple 芯片与 Intel Mac 上原生运行。

<div align="center">
  <img src="docs/media/demo-live.gif" alt="Trove 实时动态演示：Metal 与 GLSL 着色器、电影视频审片与 3D PBR 材质球" width="100%" />
</div>

---

## 界面一览

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-shader.jpg" alt="Metal 与 GLSL 实时着色器沙箱" width="100%" />
      <br />
      <strong>Metal 与 GLSL 实时着色器。</strong>直接在灯箱内以 60 fps 运行 <code>.metal</code> 与 <code>.glsl</code> 着色器，随手调节曝光与查看源码。
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-lut.jpg" alt="3D LUT GPU 实时滤镜墙" width="100%" />
      <br />
      <strong>3D LUT 实时滤镜墙与双 LUT 比稿。</strong>在 GPU 上即时预览 <code>.cube</code> 调色滤镜，同屏实时比对两套 LUT，并与参考镜头双向关联。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-3d-pbr.jpg" alt="3D 与五贴图 PBR 材质球检视" width="100%" />
      <br />
      <strong>3D、PBR 与 HDRI 舞台。</strong>无需打开重型三维软件，直接查看 GLB 骨骼蒙皮与变形目标、切换五贴图 PBR 通道与 HDRI 环境光。
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-design-tokens.jpg" alt="设计令牌、OKLCH 色板与 WCAG 对比度矩阵" width="100%" />
      <br />
      <strong>设计令牌与 OKLCH 色板。</strong>一键复制 CSS 或 SwiftUI 色值、即时校验 WCAG 对比度，也可按 <code>⌥⌘P</code> 唤出无边框置顶参考板。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-inplace.jpg" alt="原位文件夹零污染与 RAW+JPG 配对" width="100%" />
      <br />
      <strong>原位文件夹零污染。</strong>直接挂载本地目录，自动配对 RAW 与 JPG，不写入任何隐藏私有文件，删除严格走系统废纸篓。
    </td>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-video.jpg" alt="电影级视频模式与 NFO 影片档案" width="100%" />
      <br />
      <strong>独立视频与 HDR 舞台。</strong>支持胶片条带墙扫片、<code>.mkv</code>/<code>.webm</code> VideoToolbox 硬件解码、16-bit HDR 分片金字塔、画面热点批注与 FCPXML/EDL 导出。
    </td>
  </tr>
</table>

---

## 为什么做 Trove

### 轻盈上阵，快得干脆。

整个应用只链接 Apple 系统框架与系统 `libsqlite3`，不夹带浏览器内核。Apple Silicon 单包约 `32 MiB`，Intel x86_64 约 `41 MiB`，均已内置 `trove` 命令行工具。Display P3 Metal 画布在 Apple 芯片上采用分页 **ASTC 8×8 L0** 纹理池；在 Intel 与 AMD GPU 上自动切换为**纯 Swift BC7 Mode 6 L0（`TLB4`）**引擎、`.managed` 显存同步与 Tier-1 实例化瀑布流。

在 50 万级图片、视频、字体与 3D 资产之间滚动、缩放或筛选，画面始终维持 120 Hz 跟手响应。V4 `f64` 布局、16-bit HDR 分片金字塔、MKV/WebM 硬件解码与全模态同台比稿——涵盖双 LUT、音频 A-B 与 Camelot 和声、双字体排印、双 3D 同步轨道——全都由原生管线直出。

### 你的文件，始终归你。

Trove 提供多种库形态，彼此不设围墙：

- **`.trovelib` 托管库**：基于 SQLite Schema v3 构建，支持事务级撤销与重做、**APFS 写时复制版本链**（外部编辑保存自动留存快照）、**O(1) CAS SHA-256** 精确查重与静默位腐体检、**纯 Rust C2PA 内容凭证**校验，并自动归组 RAW + JPG + XMP、Live Photo、PBR 贴图集与字体家族。
- **原位文件夹**：直接挂载本地目录，不在素材目录里写入任何私有文件；同步冲突扫描严格限定在库外 `STATE_DIR`，重命名默认仅改别名，删除移至废纸篓只调用系统 `FileManager.trashItem`，绝不降级硬删。
- **Apple Photos 零拷贝增量同步**：通过 `PHPersistentChangeToken` 与 `apple-photos://` 虚拟路径增量同步照片库，不复制原图占盘，不触发 iCloud 下载风暴。
- **Eagle `.library` 兼容**：直接读写既有素材库。写入前自动检测 Eagle 进程占用，避开并发冲突。

把 `.trovelib` 放进 iCloud Drive 即可跨 Mac 同步，借助按需水合与 `SF_DATALESS` 门控避免整库拉取，并内置冲突合并工具；Export 2.0 支持 16-bit HDR、10-bit HEIC、AVIF 与动态 HEICS/APNG 保真导出。

### 本地运行，边界清晰。

- **私密空间与 CoreSpotlight**：用触控 ID 或系统密码锁住私密文件夹（`⌘⇧L`），按 `⌘⇧H` 可瞬间遮罩全部窗口。锁定内容对搜索、快捷跳转、深链接、查重、CoreSpotlight 索引与 MCP 接口完全不可见。
- **端侧智能与本地 VLM 副驾**：SigLIP 2 语义检索、视频关键帧与 AuraFace 人脸特征统一存于纯 Rust 分区 `mmap` `VecIndex`，驱动多素材**视觉配方雷达**（`w₁·A + w₂·B − w₃·C`）与**四条确定性本地 VLM 副驾**（82 属性自然语言筛选、原位安全语义批量重命名、情绪板视觉指导卡、长媒体一键摘要），仅连接本机 `127.0.0.1` 的 Ollama、LM Studio 或 `mlx-vlm`。

### 融入你的开发与采集流。

- **统一 MCP 2.5**：`Trove.app` 原地支持 `--mcp`，同时提供独立的 `trove-mcp` 服务，支持 stdio 与 Streamable HTTP（`Mcp-Session-Id`）。提供 **23 项只读 / 68 项全量工具**、`--toolset core|curate|full` 上下文分级、双向 `roots/list` + `--allow-root` 受控交付、4×4 拼板选图、多库热切与严格 `NO_MCP` 隔离。
- **内置 CLI、Raycast、`NSServices` 与本地服务**：单包内置 **14 个子命令** 的 `trove` CLI（全支持 `--json`），配套官方 **Raycast 扩展**（[integrations/raycast](integrations/raycast/)，3 条命令）、**4 条 macOS 系统服务**、8 路 `trove://` 深链接、零 Sparkle 签名 Appcast v2 自更新，以及仅监听 `127.0.0.1` 的 76 路由 `trove-server`。
- **浏览器采集扩展 v4**：内置 Chromium Manifest V3 扩展包，可在应用设置中一键解压。支持 **21 个设计与媒体站点** 原图还原、滚屏全页长截图、MSE 视频截帧、Reader 纯净 Markdown 摘录与高保真离线网页归档，详见 [extension/README.md](extension/README.md)。

---

## 安装

### 平台与系统支持

| 硬件平台 | 系统要求 | 发行安装包 | 自更新通道 | Metal L0 与 GPU 路径 | 本地 AI 与语音转写 |
| --- | --- | --- | --- | --- | --- |
| **Apple Silicon（`arm64`）** | macOS 15.0 及以上（Sequoia+） | [`Trove-0.9.5-arm64.dmg`](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-arm64.dmg) | `appcast.json` | ASTC 8×8 L0（`TL04`）、统一内存 `.shared` 纹理、Tier-2 Bindless 画布 | CoreML 神经网络引擎、Apple 端侧语音转写、Ollama / LM Studio / `mlx-vlm` |
| **Intel（`x86_64`，2017–2020 款 Mac）** | macOS 13.0 及以上（Ventura+） | [`Trove-0.9.5-x86_64.dmg`](https://github.com/RAINAZE/trove/releases/download/v0.9.5/Trove-0.9.5-x86_64.dmg) | `appcast-x86_64.json` | 纯 Swift BC7 Mode 6 L0（`TLB4`）、`.managed` 显存同步、Tier-1 实例化瀑布流 | CoreML `.all`（AMD 独显 / CPU）、Ollama / LM Studio *（Apple 端侧语音与 `mlx-vlm` 需 Apple 芯片）* |

### 下载 DMG

1. 前往 [Releases（`v0.9.5`）](https://github.com/RAINAZE/trove/releases/tag/v0.9.5) 下载对应机型的镜像：Apple Silicon（macOS 15+）选 `Trove-0.9.5-arm64.dmg`，Intel Mac（macOS 13+）选 `Trove-0.9.5-x86_64.dmg`。
2. 打开 DMG 后，将 `Trove.app` 拖入「应用程序」。
3. 开源社区版目前使用本地自签名，尚未接入 Apple 公证。如首次打开时系统提示无法验证开发者，在终端执行一次以下命令：

```bash
xattr -dr com.apple.quarantine /Applications/Trove.app
```

### Homebrew Cask

仓库内的 `tools/trove.rb`（同步附于每个 GitHub Release）通过 `on_arm` / `on_intel` 自动匹配架构，并将内置 `trove` CLI 自动链接至 `PATH`：

```bash
curl -fsSLO https://github.com/RAINAZE/trove/releases/download/v0.9.5/trove.rb
brew install --cask ./trove.rb
```

### 从源码构建

只需安装 Xcode Command Line Tools 与 Rust 工具链，无需完整 Xcode：

```bash
git clone https://github.com/RAINAZE/trove.git
cd trove

# Apple Silicon（macOS 15+，产出 dist/TroveNative.app）
./tools/build_native_mac_app.sh
open dist/TroveNative.app

# Legacy Intel x86_64（macOS 13+，产出 dist/x86_64/TroveNative.app）
rustup target add x86_64-apple-darwin
./tools/build_native_mac_app.sh --legacy-intel
open dist/x86_64/TroveNative.app
```

---

## 常用命令

| 用途 | 命令 |
| --- | --- |
| 构建 Apple Silicon 应用（`arm64`，macOS 15+） | `./tools/build_native_mac_app.sh` |
| 构建 Legacy Intel 应用（`x86_64`，macOS 13+） | `./tools/build_native_mac_app.sh --legacy-intel` |
| 日常静态与契约校验 | `./tools/gate.sh fast` |
| 按改动面运行验证门禁 | `./tools/gate.sh swift` / `./tools/gate.sh rust` / `./tools/gate.sh intel` |
| 全量发版门禁 | `./tools/gate.sh release` |
| 构建 `trove` CLI 与服务端 | `(cd trove-rs && cargo build --release --workspace)` |
| 打包社区版 DMG | `./tools/release_mac_dmg.sh --adhoc --release-base-url https://github.com/RAINAZE/trove/releases` |

---

## 仓库结构

| 路径 | 说明 |
| --- | --- |
| `native/TroveMac/Sources/TroveNative/` | macOS 原生客户端源码（`arm64` macOS 15+ 与 `x86_64` macOS 13+），Swift + Metal，零第三方依赖 |
| `native/TroveMac/Resources/` | 英文与简体中文 `.lproj` 本地化资源，双语键 1:1 对齐 |
| `native/TroveMac/Sources/CTroveFFI/` | Rust C-ABI 桥接头文件，构建时自动同步 |
| `native/TroveMac/Verify/` | 独立验证、E2E 与 500k 压测探针，不编入生产包 |
| `trove-rs/crates/` | Rust 11-crate 工作区，涵盖存储、索引、查询、写入、CLI、MCP、HTTP 与 FFI |
| `extension/` | Chromium Manifest V3 浏览器采集扩展 v4，原生 ES/CSS，支持 21 站适配 |
| `integrations/raycast/` | 官方 Raycast 扩展（3 条命令，基于内置 `trove` CLI 与 `trove://`） |
| `tools/` | 构建、双架构发版、Homebrew Cask、版本同步与分级门禁脚本 |
| `docs/` | 架构、接口参考、基准测试文档与演示素材 |
| `src/` | 早期 Python / Web / Electron 版本，已冻结，仅维护安全修复 |

---

## 延伸阅读与社区

- [架构与代码地图](docs/architecture.md) · [接口、CLI、MCP 与快捷键参考](docs/reference.md) · [500k 基准测试](docs/benchmark.md)
- [开发规范](AGENTS.md) · [更新日志](CHANGELOG.md) · [参与贡献](CONTRIBUTING.zh-CN.md) · [安全策略](SECURITY.md) · [行为准则](CODE_OF_CONDUCT.md)

本项目基于 [MIT License](LICENSE) 开源。
