/**
 * 唯一目的：把绝对路径还给渲染进程。
 *
 * Electron 32 起 `File.path` 被移除了（安全考虑），拖拽进来的文件在页面里
 * 拿不到磁盘路径，而我们的导入接口要的正是路径。官方替代是主进程侧的
 * `webUtils.getPathForFile(file)`，它必须在 preload 里经 contextBridge 暴露。
 *
 * 只暴露这两个函数，不给渲染进程任何 Node 能力。
 */
const { contextBridge, ipcRenderer, webUtils } = require("electron");

contextBridge.exposeInMainWorld("eagleShell", {
  isElectron: true,
  getPathForFile: (file) => {
    try { return webUtils.getPathForFile(file) || ""; } catch (_) { return ""; }
  },
  /* 窗口置顶（Eagle 3.3.17）：渲染进程只发一个布尔值，窗口对象由主进程从 webContents
     反查 —— 渲染进程拿不到也不需要窗口句柄。resolve 值是置顶后的实际状态。 */
  setAlwaysOnTop: (on) => ipcRenderer.invoke("trove:alwaysOnTop", !!on),
});
