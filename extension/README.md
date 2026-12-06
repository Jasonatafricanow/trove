# Trove 采集 v3（Chromium MV3 浏览器扩展 · v0.8.5）

将网页上的图片、视频、Canvas/SVG、区域与整页截图、**防 404 离线网页归档**、**页面色板**、**选中文本/代码/Prompt 摘录**与书签直接收入本机 Trove 资源库。内置 **14 个主流创作站点高画质原图适配**、Canvas 创作应用自动豁免、单站点禁用开关、注释透传、库标签自动补全、预查重角标与离线重试队列。基于 Chromium Manifest V3，全原生 ES/CSS、零构建器、零第三方依赖，并随 `TroveNative.app` 内置打包为 `TroveExtension.zip`（**`94.64 KiB`**）。

---

## 前置要求

1. **推荐（零 Python）**：直接打开 **`TroveNative.app`**——内置 Rust 本地回环采集服务（**9 端点**）默认监听 `http://127.0.0.1:8770`（冲突自动顺延 `8771..=8779`，多窗口单端口协调），采集入库后画布即时增量刷新。
2. **兼容模式**：完整兼容独立 **`trove-server`**（Rust）及 Legacy Python HTTP 服务；扩展探活时自动扫描 **`8770..=8779`** 全量端口并优先连接 `Trove Native`，弹窗自动显示引擎徽标、版本号及能力降级提示。

---

## 在 macOS 浏览器中安装

### 方式 A：应用内一键解压安装（推荐）
1. 在 `TroveNative.app` 打开 **设置 → 浏览器采集**，点击一键准备/在 Finder 显示内置扩展（应用自动将包内 `Contents/Resources/TroveExtension.zip` 解压至 `STATE_DIR/extension/`，默认 `~/Library/Application Support/Trove/extension/`）。
2. 在 Chrome（`chrome://extensions`）、Arc（`arc://extensions`）、Edge（`edge://extensions`）或 Brave 中开启右上角 **开发者模式**。
3. 点击 **加载已解压的扩展程序**，选择已解压的 `extension/` 目录即可。

### 方式 B：从源码仓库直接加载（开发调试）
1. 打开 `chrome://extensions` 并开启 **开发者模式**。
2. 点击 **加载已解压的扩展程序**，选择本仓库的 `extension/` 目录。

> 修改扩展代码后，在扩展管理页点击 **刷新（↻）** 即可生效；运行 `./tools/gate.sh fast` 会以单进程 Node 校验全部 25 个 `.js` 语法。

---

## 模块架构与核心功能

扩展共 31 个文件（**25** 个 `.js`、`5,386` LOC + `manifest.json`、`popup.html`、`README.md`、3 图标），采用零重复共享底座：

- **共享底座与后台**：`shared.js`（由内容脚本与 `popup.html` 共用主机禁用名单、Canvas 应用豁免正则、标签解析与自动补全）、`util.js`（提供声明式站点适配器工厂 **`T.defineSiteAdapter(spec)`** 与通用矩形框选遮罩 **`T.startRectOverlay(opts)`**）、`background.js`（Service Worker，以统一 **`dispatchWithOfflineFallback`** 调度 URL/上传/虚拟资产三路采集，并以泛型 **`BoundedStorageQueue`** 管理离线与失败重试队列）；
- **9 个核心内容脚本**：`shared.js`、`util.js`、`drag.js`、`batch.js`、`select.js`、`capture.js`、`archive.js`、`palette.js`、`content.js`；
- **14 个薄声明式站点适配器（`sites/*.js`）**：全部基于 `T.defineSiteAdapter` 实现按站精准注入与热重连。

| 功能 | 操作方式与端点 |
| --- | --- |
| **指针拖拽入库（含 Canvas 豁免与单站开关）** | 在任意网站按住图片、视频、Canvas、SVG 或瀑布流卡片拖动 `> 8px` → 拖入浮层文件夹松手；自动豁免 Figma/Excalidraw 等交互式 `<canvas>` 应用，并可在弹窗一键切换当前站点启用/禁用（重新启用后自动重连全部 14 站适配器） |
| **区域选框截图（`capture.js`）** | 快捷键 **`Alt+Shift+A`** / 右键「区域截图入库…」 / 弹窗按钮（经 `T.startRectOverlay` 框选，自动隐藏选框、支持 Retina JPEG 体积回退并经 `POST /api/collect/upload` 入库） |
| **可见区域截图** | 右键「可见区域截图入库」 / 弹窗按钮（可在 `chrome://extensions/shortcuts` 自定义快捷键） |
| **防 404 离线网页归档（`archive.js`）** | 弹窗「离线归档」按钮或右键菜单——内联页面样式与资源生成单文件 HTML，经 `POST /api/collect/upload`（`kind="web_archive"`）由服务端 O(N) 零分配清洗危险脚本并置 `SANDBOX_ACTIVE` 安全入库 |
| **页面色板提取（`palette.js`）** | 弹窗「提取色板」按钮——提取页面主色（1..=32 色 + OKLab + `cssVariables`）经 `POST /api/collect/asset` 存为轻量虚拟色板资产 |
| **选中文本 / 代码 / Prompt 摘录** | 网页选中文本后右键采集——经 `POST /api/collect/asset`（`kind="snippet"`）存为轻量虚拟资产，自动识别 `{{var}}` 模板变量并接入 FTS5 全文检索 |
| **收藏当前页书签** | 快捷键 **`Alt+Shift+D`** / 右键「收藏当前页书签」 / 弹窗按钮（经 `POST /api/collect/asset` 保存预览图、网址、摘要与注释，In-Place 封面落 `state_attachments/` 零目录污染） |
| **整页 / 矩形框选批量采集（`batch.js` + `select.js`）** | 快捷键 **`Alt+Shift+B`** 或右键「框选批量下载…」→ 缩略图网格勾选 + 预查重（`POST /api/collect/check`）金色角标 + 一键取消已入库 |
| **注释透传与标签自动补全** | 弹窗、拖拽浮层与批量窗口共享标签补全（`GET /api/tags`）并支持 `annotation` 注释透传 |
| **Canvas / SVG / 登录态图兜底** | `data:`、`blob:`、Canvas、内联 SVG 及服务端拉取 401/403 的登录态图片自动转走页面态 Blob 提取并直传 `POST /api/collect/upload` |
| **离线重试队列（`BoundedStorageQueue`）** | 本机 Trove 未启动时自动缓存至 `chrome.storage.local`，徽标显示待同步数，恢复连接后自动补发（可在弹窗手动补发或清空） |

---

## 内置 14 创作站点高画质适配（`extension/sites/`）

| 站点 | 适配器 | 高画质提取策略 |
| --- | --- | --- |
| **小红书 / RedNote** | [sites/xiaohongshu.js](sites/xiaohongshu.js) | 卡片识别 + `标题_作者` + 服务端无水印原图规则 |
| **Pinterest** | [sites/pinterest.js](sites/pinterest.js) | Pin/Board 卡片识别 + 服务端 `originals` 还原 |
| **X / Twitter** | [sites/twitter.js](sites/twitter.js) | `pbs.twimg.com/media` 自动升格 `name=orig` + `@handle` 标题与推文直链 |
| **Pixiv** | [sites/pixiv.js](sites/pixiv.js) | 详情原图链接 / 去除裁切路径 + `Referer` 与防盗链 Blob 兜底 |
| **ArtStation** | [sites/artstation.js](sites/artstation.js) | `smaller_square/small/medium` → `/large/`（保留已有 `/4k/`） |
| **Dribbble** | [sites/dribbble.js](sites/dribbble.js) | 去除 `?resize`/`compress` 参数获取原分辨率设计稿 |
| **Behance** | [sites/behance.js](sites/behance.js) | `project_modules/{disp,max_1200,1400}` → `/fs/` 原画 |
| **花瓣 Huaban** | [sites/huaban.js](sites/huaban.js) | 剥离 `_fw240/_fw480/_fw658/_sq236` 缩略后缀还原原图 |
| **微博 Weibo** | [sites/weibo.js](sites/weibo.js) | `sinaimg.cn/{orj360,mw690,bmiddle}` → `/large/` + 防盗链兜底 |
| **B站 Bilibili** | [sites/bilibili.js](sites/bilibili.js) | 剥离 `hdslb.com` 末尾 `@...w_...h.webp` 缩放后缀 |
| **Instagram** | [sites/instagram.js](sites/instagram.js) | 穿透透明遮罩层提取最大 `srcset` + 登录态 Blob 兜底 |
| **Midjourney** | [sites/midjourney.js](sites/midjourney.js) | `0_x_384_N.webp` → `0_x.png` 无损原图 + 自动抓取 Prompt 文本 |
| **Civitai** | [sites/civitai.js](sites/civitai.js) | `width=...` → `/original=true/` 保留完整 AI 生成参数元数据 |
| **Unsplash** | [sites/unsplash.js](sites/unsplash.js) | 移除宽/高裁切约束提取 `q=100` 全分辨率原片 |

自定义站点规则可通过 `<STATE_DIR>/collect-rules.json` 热加载覆盖。

---

## 端口、体积限制与安全边界

- **本地回环与鉴权**：严格绑定 `127.0.0.1`（自动发现 **`8770..=8779`**），支持可选常量时间 `X-Trove-Token` 配对码认证、零 CORS 策略与 `chrome-extension://` 扩展来源校验（普通网页跨站请求严格返回 `403`）。
- **Private Vault 隐私零泄漏**：当 Trove 私密空间处于锁定态时，`/api/library`、`/api/folders`、`/api/tags` 与 `/api/collect/check` 全部 fail-closed 过滤私密目录与私密素材。
- **分级请求体上限与魔数校验**：常规接口 **`<= 4 MiB`**；`POST /api/collect/asset` **`<= 6 MiB`**（支持 4 MiB Retina 预览）；`POST /api/collect/upload` **`<= 24 MiB` HTTP 请求体**（对应 **`<= 16 MiB`** 解码后原始媒体或清洗后 `web_archive` HTML），并强制魔数与可执行文件黑名单校验。
