# Trove 浏览器采集扩展（Chromium MV3 · v0.9.0）

将网页中的图片、视频、Canvas、SVG、区域截图、离线网页归档、页面色板、选中文本与书签直接收入本地 Trove 素材库。扩展采用原生 ES 与 CSS 编写，零构建依赖，随 `Trove.app` 内置打包为 `TroveExtension.zip`。

---

## 前置要求

直接打开 `Trove.app` 即可。应用内置本地回环采集服务，默认监听 `http://127.0.0.1:8770`，端口冲突时顺延至 `8771..=8779`，采集完成后画布即时刷新。扩展同时兼容独立的 `trove-server` 服务，连接时会自动扫描 `8770..=8779` 并优先连向原生应用。

---

## 安装方式

### 方式一：从应用内一键解压（推荐）

1. 打开 `Trove.app`，进入 **设置 → 浏览器采集**，点击准备内置扩展并在 Finder 中显示。应用会自动将 `TroveExtension.zip` 解压至 `~/Library/Application Support/Trove/extension/`。
2. 在 Chrome（`chrome://extensions`）、Arc、Edge 或 Brave 中开启右上角 **开发者模式**。
3. 点击 **加载已解压的扩展程序**，选择解压后的 `extension/` 目录即可。

### 方式二：从源码目录加载（开发调试）

在浏览器扩展管理页开启 **开发者模式**，直接加载仓库根目录下的 `extension/` 文件夹。修改脚本后点击刷新即可生效；提交前运行 `./tools/gate.sh fast` 会校验全部 JS 文件的语法。

---

## 模块结构与功能

扩展由共享脚本、9 个内容脚本与 14 个站点适配器组成：

- `shared.js` 与 `util.js`：统一管理单站点开关、Canvas 应用豁免、标签解析、站点适配器工厂 `T.defineSiteAdapter` 与通用框选遮罩 `T.startRectOverlay`。
- `background.js`：通过 `dispatchWithOfflineFallback` 调度 URL、上传与虚拟资产三路采集，并用 `BoundedStorageQueue` 管理离线重试队列。
- 内容脚本：`drag.js`、`batch.js`、`select.js`、`capture.js`、`archive.js`、`palette.js`、`content.js`。

| 功能 | 操作方式 |
| --- | --- |
| **拖拽采集** | 按住图片、视频、Canvas 或 SVG 拖动超过 8 px 后松手入库。自动豁免 Figma、Excalidraw 等交互式画布，支持在弹窗按站点随时开关。 |
| **区域与可见截图** | 按 `Alt+Shift+A`、右键菜单或弹窗按钮框选截图，支持 Retina 分辨率与体积回退，经 `POST /api/collect/upload` 入库。 |
| **离线网页归档** | 点击弹窗「离线归档」或右键菜单，内联样式与资源生成单文件 HTML，服务端清洗脚本后沙箱入库，避免原链接失效。 |
| **页面色板提取** | 提取当前页面 1–32 个主色与 CSS 变量，经 `POST /api/collect/asset` 存为轻量虚拟色板。 |
| **文本与 Prompt 摘录** | 选中文本后右键采集，自动识别 `{{var}}` 模板变量并接入全文检索。 |
| **网页书签** | 按 `Alt+Shift+D` 或右键收藏当前页，保存预览图、网址、摘要与注释；原位模式封面落库外，不污染素材目录。 |
| **批量与框选采集** | 按 `Alt+Shift+B` 或右键「框选批量下载」，在缩略图网格中勾选素材，带预查重角标，可一键取消已入库项。 |
| **防盗链与离线兜底** | 遇到 `data:`、`blob:`、内联 SVG 或需登录态图片时自动转页面端提取上传；本地 Trove 未启动时暂存离线队列，恢复后自动补发。 |

---

## 内置 14 个站点原图适配（`extension/sites/`）

| 站点 | 适配器 | 原图还原策略 |
| --- | --- | --- |
| **小红书** | [sites/xiaohongshu.js](sites/xiaohongshu.js) | 卡片识别、标题作者命名与服务端无水印原图规则 |
| **Pinterest** | [sites/pinterest.js](sites/pinterest.js) | Pin 与画板卡片识别，还原 `originals` 原图 |
| **X / Twitter** | [sites/twitter.js](sites/twitter.js) | `pbs.twimg.com/media` 升格 `name=orig`，附带 `@handle` 与推文直链 |
| **Pixiv** | [sites/pixiv.js](sites/pixiv.js) | 详情原图链接、去除裁切路径，附带 `Referer` 与防盗链兜底 |
| **ArtStation** | [sites/artstation.js](sites/artstation.js) | 将缩略尺寸路径升格为 `/large/`，保留已有 `/4k/` |
| **Dribbble** | [sites/dribbble.js](sites/dribbble.js) | 去除 `?resize` 与压缩参数，提取原始分辨率设计稿 |
| **Behance** | [sites/behance.js](sites/behance.js) | `project_modules` 缩略路径还原至 `/fs/` 原画 |
| **花瓣** | [sites/huaban.js](sites/huaban.js) | 剥离 `_fw240`、`_fw480`、`_fw658`、`_sq236` 缩放后缀 |
| **微博** | [sites/weibo.js](sites/weibo.js) | `sinaimg.cn` 缩略路径升格为 `/large/`，支持防盗链兜底 |
| **Bilibili** | [sites/bilibili.js](sites/bilibili.js) | 剥离 `hdslb.com` 末尾 `@...w_...h.webp` 缩放参数 |
| **Instagram** | [sites/instagram.js](sites/instagram.js) | 穿透透明遮罩层提取最大 `srcset`，支持登录态兜底 |
| **Midjourney** | [sites/midjourney.js](sites/midjourney.js) | 还原无损 `.png` 原图并自动提取 Prompt 文本 |
| **Civitai** | [sites/civitai.js](sites/civitai.js) | 替换为 `/original=true/` 保留完整生成参数元数据 |
| **Unsplash** | [sites/unsplash.js](sites/unsplash.js) | 去除裁切约束，拉取 `q=100` 全分辨率原片 |

如需自定义规则，可在 `<STATE_DIR>/collect-rules.json` 中配置热加载覆盖。

---

## 安全与体积边界

- **本地回环**：仅监听 `127.0.0.1`（`8770..=8779`），支持常量时间 `X-Trove-Token` 配对码、零 CORS 与扩展来源校验，普通网页跨站请求直接返回 `403`。
- **私密空间过滤**：私密空间锁定时，库摘要、目录、标签与查重接口均不返回锁定内容。
- **体积与格式校验**：常规请求上限 `4 MiB`，虚拟资产上限 `6 MiB`。上传接口 HTTP 请求体上限 `24 MiB`，对应原始媒体或清洗后归档上限 `16 MiB`。服务端校验文件魔数，并拦截可执行文件。
