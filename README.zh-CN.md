<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/icons/icon-dark.png" />
  <source media="(prefers-color-scheme: light)" srcset="assets/icons/icon.png" />
  <img src="assets/icons/icon.png" alt="Trove 应用图标" width="96" height="96" />
</picture>

# Trove

**专为 Apple Silicon 而生的原生素材库。**

没有 Electron，也没有 Python 运行时。由 Swift、Metal 与 Rust 原生构建，在 50 万级素材规模下依然保持 120 Hz 的画布响应与毫秒级检索。

[English](README.md) · **简体中文**

[![Release](https://img.shields.io/github/v/release/RAINAZE/trove?include_prereleases&style=flat-square&color=10B981)](https://github.com/RAINAZE/trove/releases/latest)
[![macOS 15+ Apple Silicon](https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-111827?style=flat-square&logo=apple)](https://github.com/RAINAZE/trove/releases/latest)
[![Bundle Size](https://img.shields.io/badge/应用体积-~23%20MiB%20原生-1F2937?style=flat-square)](#轻盈上阵快得干脆)
[![License: MIT](https://img.shields.io/badge/License-MIT-2563EB?style=flat-square)](LICENSE)

[**下载 v0.9.0 DMG**](https://github.com/RAINAZE/trove/releases/latest) · [发版说明](https://github.com/RAINAZE/trove/releases/tag/v0.9.0) · [60 fps 演示片](https://github.com/RAINAZE/trove/releases/download/v0.9.0/Trove-0.9.0-Showcase-60fps.mp4)

<br />

<img src="docs/media/hero-showcase.jpg" alt="Trove 电影级视频灯箱界面" width="100%" />

</div>

---

## 实时运行效果

Metal 与 GLSL 实时着色器、带声波条带的电影级视频审片、以及五贴图 PBR 材质球检视——全部在 Apple Silicon 上原生流畅运行。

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
      <strong>3D LUT 实时滤镜墙。</strong>在 GPU 上即时预览 <code>.cube</code> 调色滤镜，自由拖动强度，并与参考镜头双向关联。
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/media/showcase-3d-pbr.jpg" alt="3D 与五贴图 PBR 材质球检视" width="100%" />
      <br />
      <strong>3D、PBR 与 HDRI 舞台。</strong>无需打开重型三维软件，直接旋转模型、切换五贴图 PBR 通道与预览 HDRI 环境光。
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
      <strong>独立视频模式。</strong>支持胶片条带墙扫片、16 帧接触表、<code>.nfo</code> 影片档案、多视频同步对比，以及 FCPXML 与 EDL 导出。
    </td>
  </tr>
</table>

---

## 为什么做 Trove

### 轻盈上阵，快得干脆。

整个应用包约 23 MiB，只链接 Apple 系统框架与系统 `libsqlite3`，不夹带浏览器内核。Metal 画布配合 Display P3 色彩管线与分段纹理池，在 50 万张图片、视频与字体之间滚动、缩放或筛选，画面始终跟手。

### 你的文件，始终归你。

Trove 提供三种库形态，彼此不设围墙：

- **`.trovelib` 托管库**：基于 SQLite Schema v3 构建，支持事务级撤销与重做、热快照与库体检。RAW + JPG + XMP、Live Photo、PBR 贴图集与字体家族等关联文件也会自动归组。
- **原位文件夹**：直接挂载本地目录，不在素材目录里写入任何私有文件。删除默认只移出索引；移至废纸篓也只调用系统 `FileManager.trashItem`，绝不静默硬删。
- **Eagle `.library` 兼容**：直接读写既有素材库。写入前会自动检测 Eagle 进程占用，避开并发冲突。

需要跨设备时，把 `.trovelib` 放进 iCloud Drive 即可同步。借助按需水合与 `SF_DATALESS` 门控，系统只拉取你正在查看的文件，避免整库下载拖慢磁盘，也内置了冲突合并工具。

### 本地运行，边界清晰。

- **私密空间**：用触控 ID 或系统密码锁住私密文件夹。开库默认上锁，切后台或休眠自动重锁；按 `⌘⇧H` 可瞬间遮罩全部窗口。锁定内容对搜索、快捷跳转、深链接、向量查重与 MCP 接口完全不可见。
- **端侧智能**：内置 CoreML SigLIP 2 语义检索、人脸聚类与音频分析，并可接入本地 Ollama、LM Studio 或 `mlx-vlm`。所有索引与推理都在本机完成，不上传云端。

### 融入你的开发与采集流。

- **MCP 2.0**：`Trove.app` 原地支持 `--mcp`，同时提供独立的 `trove-mcp` 服务。默认只读暴露 19 项工具，按需开启完整 59 项工具，支持 stdio 与 Streamable HTTP，可直接接入 Claude Desktop、Cursor、Claude Code 与 Raycast。
- **命令行与本地服务**：`trove` CLI 提供 10 个子命令并全面支持 `--json`；本地 HTTP v2 服务 `trove-server` 默认仅监听 `127.0.0.1`。
- **浏览器采集扩展**：内置 Chromium Manifest V3 扩展包，可在应用设置中一键解压。支持 14 个常用设计站点原图还原、离线网页归档、色板提取与文本摘录，详见 [extension/README.md](extension/README.md)。

---

## 安装

### 下载 DMG

前往 [Releases](https://github.com/RAINAZE/trove/releases/latest) 下载 `Trove-0.9.0-arm64.dmg`。支持 macOS 15 及以上 Apple Silicon 机型，打开后将 `Trove.app` 拖入「应用程序」即可。

开源社区版目前使用本地自签名，尚未接入 Apple 公证。如首次打开时系统提示无法验证开发者，在终端执行一次以下命令：

```bash
xattr -dr com.apple.quarantine /Applications/Trove.app
```

### 从源码构建

只需安装 Xcode Command Line Tools 与 Rust 工具链，无需完整 Xcode：

```bash
git clone https://github.com/RAINAZE/trove.git
cd trove
./tools/build_native_mac_app.sh
open dist/TroveNative.app
```

---

## 常用命令

| 用途 | 命令 |
| --- | --- |
| 构建桌面应用 | `./tools/build_native_mac_app.sh` |
| 日常静态与契约校验 | `./tools/gate.sh fast` |
| 按改动面运行验证门禁 | `./tools/gate.sh swift` / `./tools/gate.sh rust` |
| 全量发版门禁 | `./tools/gate.sh release` |
| 构建 `trove` CLI 与服务端 | `(cd trove-rs && cargo build --release --workspace)` |
| 打包社区版 DMG | `./tools/release_mac_dmg.sh --adhoc --release-base-url https://github.com/RAINAZE/trove/releases` |

---

## 仓库结构

| 路径 | 说明 |
| --- | --- |
| `native/TroveMac/Sources/TroveNative/` | macOS 原生客户端源码，Swift + Metal，零第三方依赖 |
| `native/TroveMac/Resources/` | 英文与简体中文 `.lproj` 本地化资源，双语键 1:1 对齐 |
| `native/TroveMac/Sources/CTroveFFI/` | Rust C-ABI 桥接头文件，构建时自动同步 |
| `native/TroveMac/Verify/` | 独立验证、E2E 与 500k 压测探针，不编入生产包 |
| `trove-rs/crates/` | Rust 11-crate 工作区，涵盖存储、索引、查询、写入、CLI、MCP、HTTP 与 FFI |
| `extension/` | Chromium Manifest V3 浏览器采集扩展，原生 ES/CSS，零构建 |
| `tools/` | 构建、发版、版本同步与分级门禁脚本 |
| `docs/` | 架构、接口参考、基准测试文档与演示素材 |
| `src/` | 早期 Python / Web / Electron 版本，已冻结，仅维护安全修复 |

---

## 延伸阅读与社区

- [架构与代码地图](docs/architecture.md) · [接口、CLI、MCP 与快捷键参考](docs/reference.md) · [500k 基准测试](docs/benchmark.md)
- [开发规范](AGENTS.md) · [更新日志](CHANGELOG.md) · [参与贡献](CONTRIBUTING.zh-CN.md) · [安全策略](SECURITY.md) · [行为准则](CODE_OF_CONDUCT.md)

本项目基于 [MIT License](LICENSE) 开源。
