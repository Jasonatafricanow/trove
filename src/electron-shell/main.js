/**
 * Trove 的 Electron 桌面外壳
 *
 * 设计：**不把数据访问层搬进 Electron**，而是拉起本地 Python 服务，
 * 窗口只加载 http://127.0.0.1:<port>/。一套数据层（eagle_library.py）同时服务
 * 命令行、浏览器和桌面窗口三种入口，避免维护两份读取逻辑。
 *
 * 用法：
 *   pnpm install
 *   pnpm start -- "/path/to/xxx.library"
 *   （或设 EAGLE_M1_LIBRARY 环境变量；EAGLE_M1_PYTHON 指定 python 解释器）
 */

const { app, BrowserWindow, ipcMain, shell, dialog, Menu } = require("electron");
const { spawn, spawnSync } = require("child_process");
const path = require("path");
const http = require("http");
const net = require("net");
const fs = require("fs");
const os = require("os");

/* 在任何 app.getPath("userData") 之前统一应用名与用户状态目录，确保 Electron 外壳与
   独立运行的 server.py（~/Library/Application Support/Trove）共用同一份状态与缓存。 */
app.setName("Trove");
if (process.platform === "darwin" || process.platform === "win32") {
  app.setPath("userData", path.join(app.getPath("appData"), "Trove"));
} else {
  const xdg = process.env.XDG_STATE_HOME || path.join(os.homedir(), ".local", "state");
  app.setPath("userData", path.join(xdg, "trove"));
}

const SERVER = path.join(__dirname, "..", "m1-viewer", "server.py");
const PORT = Number(process.env.EAGLE_M1_PORT || 8770);
const PORT_SPAN = 10;
const LOG_DIR = app.isPackaged ? path.join(app.getPath("userData"), "logs")
                               : path.join(__dirname, "logs");
const LOG_FILE = path.join(LOG_DIR, "server.log");
const ARG_START = app.isPackaged ? 1 : 2;

/* 打包后 .app/Contents/Resources 只读且受签名保护，library.txt 必须落在 userData；
   开发态继续读写 electron-shell/library.txt。 */
const USER_LIBRARY_FILE = app.isPackaged
  ? path.join(app.getPath("userData"), "library.txt")
  : path.join(__dirname, "library.txt");
const BUNDLED_LIBRARY_FILE = path.join(__dirname, "library.txt");

function expandHome(p) {
  const s = String(p || "").trim();
  if (!s) return "";
  if (s === "~") return os.homedir();
  if (s.startsWith("~/") || s.startsWith("~\\")) return path.join(os.homedir(), s.slice(2));
  return s;
}

function realpathSafe(p) {
  const full = path.resolve(expandHome(p));
  try {
    return fs.realpathSync(full);
  } catch (_) {
    return full;
  }
}

/* 解释器候选（与 src/electron-shell/mac/run.sh 保持同一顺序）。
   Finder / LaunchAgent 进程 PATH 极简，macOS 优先探测 python.org Framework / Homebrew 绝对路径；
   未装 Xcode Command Line Tools 时跳过 /usr/bin/python3，避免触发系统 CLT 安装弹窗。 */
function buildPythonCandidates() {
  if (process.platform === "darwin") {
    const out = [
      "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
      "/Library/Frameworks/Python.framework/Versions/3.14/bin/python3",
      "/Library/Frameworks/Python.framework/Versions/3.13/bin/python3",
      "/Library/Frameworks/Python.framework/Versions/3.12/bin/python3",
      "/Library/Frameworks/Python.framework/Versions/3.11/bin/python3",
      "/Library/Frameworks/Python.framework/Versions/3.10/bin/python3",
      "/opt/homebrew/bin/python3",
      "/opt/homebrew/bin/python3.14",
      "/opt/homebrew/bin/python3.13",
      "/opt/homebrew/bin/python3.12",
      "/opt/homebrew/bin/python3.11",
      "/opt/homebrew/bin/python3.10",
      "/usr/local/bin/python3",
      "/usr/local/bin/python3.14",
      "/usr/local/bin/python3.13",
      "/usr/local/bin/python3.12",
      "/usr/local/bin/python3.11",
      "/usr/local/bin/python3.10",
    ];
    if (fs.existsSync("/Library/Developer/CommandLineTools")) {
      out.push("/usr/bin/python3");
    }
    out.push("python3");
    return out;
  }
  return process.platform === "win32" ? ["python", "py"] : ["python3", "python"];
}
const PYTHON_CANDIDATES = buildPythonCandidates();

function pythonOk(cmd) {
  if ((cmd.includes("/") || cmd.includes("\\")) && !fs.existsSync(cmd)) return false;
  try {
    const r = spawnSync(cmd, ["-c", "import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)"],
                        { timeout: 4000, stdio: "ignore" });
    return r.status === 0;
  } catch (_) { return false; }
}

function resolvePython() {
  const pinned = process.env.EAGLE_M1_PYTHON;
  if (pinned) {
    if (pythonOk(pinned)) return { cmd: pinned, pinned: true };
    return { cmd: pinned, pinned: true, tried: [pinned], unverified: true };
  }
  for (const cmd of PYTHON_CANDIDATES) {
    if (pythonOk(cmd)) return { cmd };
  }
  return { cmd: PYTHON_CANDIDATES[0] || "python3", tried: PYTHON_CANDIDATES.slice(), unverified: true };
}

const LAUNCH_HINT = process.platform === "darwin"
  ? 'src/electron-shell/mac/run.sh "/Users/you/Pictures/xxx.library"'
  : 'run.cmd "D:\\path\\xxx.library"';

function log(...args) {
  const line = `[${new Date().toISOString()}] ${args.join(" ")}`;
  try {
    fs.mkdirSync(LOG_DIR, { recursive: true });
    fs.appendFileSync(LOG_FILE, line + "\n");
  } catch (_) { /* 日志写不了也不能影响启动 */ }
  console.log(line);
}

function looksLikeLibrary(p) {
  try {
    const full = realpathSafe(p);
    if (!fs.statSync(full).isDirectory()) return false;
    if (full.toLowerCase() === realpathSafe(__dirname).toLowerCase()) return false;
    return fs.existsSync(path.join(full, "metadata.json"));
  } catch (_) { return false; }
}

function readLibraryFile(filePath) {
  try {
    if (!fs.existsSync(filePath)) return "";
    const line = fs.readFileSync(filePath, "utf8").split(/\r?\n/).map((s) => s.trim()).filter(Boolean)[0];
    return line ? expandHome(line) : "";
  } catch (err) {
    log(`读 ${filePath} 失败：${err && err.message}`);
    return "";
  }
}

function saveLibraryFile(lib) {
  try {
    fs.mkdirSync(path.dirname(USER_LIBRARY_FILE), { recursive: true });
    fs.writeFileSync(USER_LIBRARY_FILE, String(lib).trim() + "\n", "utf8");
  } catch (err) {
    log(`写 ${USER_LIBRARY_FILE} 失败：${err && err.message}`);
  }
}

let pendingOpenFile = "";

function extractLibraryFromArgv(argv, startIndex) {
  const args = (argv || []).slice(startIndex).filter((a) => a && !a.startsWith("-"));
  const positional = args.find((a) => expandHome(a).toLowerCase().endsWith(".library") && fs.existsSync(expandHome(a)))
    || args.find((a) => looksLikeLibrary(a));
  if (positional) return { lib: realpathSafe(positional) };
  if (args.length) return { lib: "", badArgs: args };
  return { lib: "" };
}

function libraryPath() {
  if (pendingOpenFile && looksLikeLibrary(pendingOpenFile)) {
    return { lib: realpathSafe(pendingOpenFile) };
  }
  const parsed = extractLibraryFromArgv(process.argv, ARG_START);
  if (parsed.lib || parsed.badArgs) return parsed;
  if (process.env.EAGLE_M1_LIBRARY) return { lib: realpathSafe(process.env.EAGLE_M1_LIBRARY) };
  const fromUser = readLibraryFile(USER_LIBRARY_FILE);
  if (fromUser) return { lib: realpathSafe(fromUser) };
  if (app.isPackaged) {
    const fromBundle = readLibraryFile(BUNDLED_LIBRARY_FILE);
    if (fromBundle) return { lib: realpathSafe(fromBundle) };
  }
  return { lib: "" };
}

function ping(port) {
  return new Promise((resolve) => {
    const req = http.get({ host: "127.0.0.1", port, path: "/api/stats", timeout: 1500 }, (res) => {
      let body = "";
      res.setEncoding("utf8");
      res.on("data", (c) => { body += c; });
      res.on("end", () => {
        if (res.statusCode !== 200) return resolve({ ok: false, data: null, refused: false });
        try { resolve({ ok: true, data: JSON.parse(body), refused: false }); }
        catch (_) { resolve({ ok: false, data: null, refused: false }); }
      });
    });
    req.on("error", (err) => resolve({ ok: false, data: null, refused: err && err.code === "ECONNREFUSED" }));
    req.on("timeout", () => { req.destroy(); resolve({ ok: false, data: null, refused: false }); });
  });
}

function portInUse(port, timeout = 400) {
  return new Promise((resolve) => {
    const sock = net.connect({ host: "127.0.0.1", port });
    let settled = false;
    const done = (v) => { if (!settled) { settled = true; sock.destroy(); resolve(v); } };
    sock.setTimeout(timeout);
    sock.on("connect", () => done(true));
    sock.on("timeout", () => done(false));
    sock.on("error", () => done(false));
  });
}

function samePath(a, b) {
  if (!a || !b) return false;
  const ra = realpathSafe(a).normalize("NFC");
  const rb = realpathSafe(b).normalize("NFC");
  if (ra === rb) return true;
  try {
    const sa = fs.statSync(ra);
    const sb = fs.statSync(rb);
    if (sa.dev === sb.dev && sa.ino === sb.ino) return true;
    return false;
  } catch (_) {
    if (process.platform === "win32") return ra.toLowerCase() === rb.toLowerCase();
    return false;
  }
}

async function waitReady(port, lib, timeoutMs = 30000) {
  const t0 = Date.now();
  while (Date.now() - t0 < timeoutMs) {
    const pr = await ping(port);
    if (pr.ok && pr.data) {
      const got = (pr.data.data && pr.data.data.path) || "";
      if (!got) return true;
      if (samePath(got, lib)) return true;
      log("端口 " + port + " 上的服务打开的是另一个库：" + got + "（期望 " + lib + "），继续等待");
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  return false;
}

async function pickPort(preferred, lib, span = PORT_SPAN) {
  for (let p = preferred; p < preferred + span; p++) {
    const pr = await ping(p);
    if (!pr.ok) {
      if (!pr.refused && await portInUse(p)) {
        log("端口 " + p + " 被其它程序占用，换下一个");
        continue;
      }
      return { port: p, reuse: false, path: "" };
    }
    const got = (pr.data && pr.data.data && pr.data.data.path) || "";
    if (!got || samePath(got, lib)) return { port: p, reuse: true, path: got };
  }
  return null;
}

function postJson(port, apiPath, payload, timeoutMs = 2500) {
  return new Promise((resolve) => {
    const body = Buffer.from(JSON.stringify(payload || {}), "utf8");
    const req = http.request({
      host: "127.0.0.1", port, path: apiPath, method: "POST", timeout: timeoutMs,
      headers: { "Content-Type": "application/json", "Content-Length": body.length },
    }, (res) => {
      let data = "";
      res.setEncoding("utf8");
      res.on("data", (c) => { data += c; });
      res.on("end", () => resolve({ status: res.statusCode, body: data }));
    });
    req.on("error", () => resolve(null));
    req.on("timeout", () => { req.destroy(); resolve(null); });
    req.write(body);
    req.end();
  });
}

/* macOS 应用菜单：编辑框里的 ⌘A/⌘Z 由渲染进程按焦点分发，避免菜单加速键抢走网格视图快捷键；
   同时保留标准剪切/复制/粘贴与视图刷新/开发者工具/全屏快捷键。 */
function installMacMenu() {
  if (process.platform !== "darwin") return;
  Menu.setApplicationMenu(Menu.buildFromTemplate([
    { role: "appMenu" },
    {
      label: "编辑",
      submenu: [{ role: "cut" }, { role: "copy" }, { role: "paste" }],
    },
    {
      label: "显示",
      submenu: [
        { role: "reload" },
        { role: "forceReload" },
        { role: "toggleDevTools" },
        { type: "separator" },
        { role: "resetZoom" },
        { role: "zoomIn" },
        { role: "zoomOut" },
        { type: "separator" },
        { role: "togglefullscreen" },
      ],
    },
    { role: "windowMenu" },
  ]));
}

let child = null;
let activePort = null;
let activeLib = "";
let mainWin = null;
let serverReady = false;

function createWindow(port, lib) {
  const win = new BrowserWindow({
    width: 1440, height: 920, minWidth: 1200, minHeight: 600,
    backgroundColor: "#f6f8fc", autoHideMenuBar: true, show: false,
    title: `Trove · ${path.basename(lib)}`,
    webPreferences: {
      contextIsolation: true, nodeIntegration: false, spellcheck: false,
      preload: path.join(__dirname, "preload.js"),
    },
  });
  win.on("closed", () => {
    if (mainWin === win) mainWin = null;
  });
  win.webContents.setWindowOpenHandler(({ url }) => {
    try {
      const proto = new URL(url).protocol;
      if (proto === "http:" || proto === "https:") {
        shell.openExternal(url).catch((err) => log(`openExternal 失败：${err && err.message}`));
      } else {
        log(`拒绝打开非 http(s) 链接：${url}`);
      }
    } catch (_) { log(`拒绝打开非法 URL：${url}`); }
    return { action: "deny" };
  });
  const isAppUrl = (url) => url === "about:blank" || url === `http://127.0.0.1:${port}`
    || url.startsWith(`http://127.0.0.1:${port}/`);
  win.webContents.on("will-navigate", (e, url) => {
    if (isAppUrl(url)) return;
    e.preventDefault();
    log(`拦下主窗口导航：${url}`);
    try {
      const proto = new URL(url).protocol;
      if (proto === "http:" || proto === "https:") shell.openExternal(url).catch(() => {});
    } catch (_) { /* 非法 URL：拦下即可 */ }
  });
  win.webContents.on("will-redirect", (e, url) => {
    if (isAppUrl(url)) return;
    e.preventDefault();
    log(`拦下主窗口跳转：${url}`);
  });
  mainWin = win;
  return win;
}

async function switchOrFocusLibrary(nextLib) {
  if (!mainWin && serverReady && activePort) {
    const w = createWindow(activePort, nextLib || activeLib);
    w.once("ready-to-show", () => w.show());
    w.loadURL(`http://127.0.0.1:${activePort}/`);
  }
  if (mainWin) {
    if (mainWin.isMinimized()) mainWin.restore();
    mainWin.show();
    mainWin.focus();
  }
  if (nextLib && serverReady && activePort && !samePath(nextLib, activeLib) && looksLikeLibrary(nextLib)) {
    const r = await postJson(activePort, "/api/library/switch", { path: nextLib }, 15000);
    if (r && r.status === 200) {
      activeLib = nextLib;
      saveLibraryFile(nextLib);
      if (mainWin) {
        mainWin.setTitle(`Trove · ${path.basename(nextLib)}`);
        mainWin.loadURL(`http://127.0.0.1:${activePort}/`);
      }
    }
  }
}

const gotSingleLock = app.requestSingleInstanceLock();
if (!gotSingleLock) {
  app.quit();
} else {
  app.on("second-instance", (_e, argv) => {
    const parsed = extractLibraryFromArgv(argv, app.isPackaged ? 1 : 2);
    switchOrFocusLibrary(parsed.lib || "").catch(() => {});
  });
}

app.on("open-file", (e, filePath) => {
  e.preventDefault();
  if (!looksLikeLibrary(filePath)) return;
  const resolved = realpathSafe(filePath);
  if (!app.isReady() || !serverReady) {
    pendingOpenFile = resolved;
    return;
  }
  switchOrFocusLibrary(resolved).catch(() => {});
});

async function promptLibraryPick() {
  const res = await dialog.showOpenDialog({
    title: "选择 Eagle 素材库 (.library)",
    message: "请选择一个包含 metadata.json 的 .library 目录",
    properties: ["openDirectory"],
  });
  if (res.canceled || !res.filePaths || !res.filePaths.length) return "";
  const chosen = realpathSafe(res.filePaths[0]);
  if (!looksLikeLibrary(chosen)) {
    dialog.showErrorBox("所选目录不是 Eagle 库",
      `目录里没有 metadata.json 或 images/：\n${chosen}`);
    return "";
  }
  saveLibraryFile(chosen);
  return chosen;
}

let ipcWired = false;
function wireIpcOnce() {
  if (ipcWired) return;
  ipcWired = true;
  ipcMain.handle("trove:alwaysOnTop", (e, on) => {
    const w = BrowserWindow.fromWebContents(e.sender);
    if (!w) return false;
    w.setAlwaysOnTop(!!on);
    return w.isAlwaysOnTop();
  });
}

async function main() {
  if (!gotSingleLock) return;
  installMacMenu();
  wireIpcOnce();

  let picked = libraryPath();
  let lib = picked.lib;
  if (!lib && !picked.badArgs) {
    lib = await promptLibraryPick();
    if (!lib) {
      app.quit();
      return;
    }
  }
  if (!lib) {
    dialog.showErrorBox("缺少库路径",
      "没有拿到库路径。三种给法（任选其一）：\n" +
      "  1. " + LAUNCH_HINT + "\n" +
      "  2. 设置环境变量 EAGLE_M1_LIBRARY\n" +
      "  3. 在 " + USER_LIBRARY_FILE + " 里写一行库路径");
    app.quit();
    return;
  }
  if (picked.badArgs) {
    dialog.showErrorBox("库路径不可用",
      "这些参数不是 Eagle 库（不存在，或目录里没有 metadata.json）：\n" +
      picked.badArgs.map((a) => "  " + a).join("\n") +
      "\n\n请给出 .library 目录，或用 EAGLE_M1_LIBRARY 环境变量，或在 " +
      USER_LIBRARY_FILE + " 里写一行库路径。");
    app.quit();
    return;
  }
  let libIsDir = false;
  try { libIsDir = fs.statSync(lib).isDirectory(); } catch (_) { /* 下面按不存在处理 */ }
  if (!libIsDir) {
    dialog.showErrorBox("库不存在", `路径：${lib}\n请检查 library.txt 或快捷方式参数。`);
    app.quit();
    return;
  }

  const py = resolvePython();
  const pickedPort = await pickPort(PORT, lib);
  if (!pickedPort) {
    dialog.showErrorBox("端口被占用",
      `端口 ${PORT}~${PORT + PORT_SPAN - 1} 上都已有别的库的服务在跑，没有可用端口。\n` +
      "请先结束那些进程，或用 EAGLE_M1_PORT 换一个端口段后重试。");
    app.quit();
    return;
  }
  const port = pickedPort.port;
  const reuse = pickedPort.reuse;
  activePort = port;
  activeLib = lib;

  log(`shell: python=${py.cmd}${py.pinned ? " (EAGLE_M1_PYTHON)" : ""}` +
      `${py.unverified ? " (候选都验不过，继续尝试： " + py.tried.join("、") + ")" : ""}` +
      ` server=${SERVER} port=${port} library=${lib}`);
  if (reuse) {
    log(`端口 ${port} 已有服务（库：${pickedPort.path || "未回报"}），直接复用，不再启动 python`);
  } else if (port !== PORT) {
    log(`端口 ${PORT} 被别的库占用，改用端口 ${port}`);
  }

  let exitCode = null;
  let spawnError = null;
  let childGone = Promise.resolve(true);
  if (!reuse) {
    let logFd = "ignore";
    try {
      fs.mkdirSync(LOG_DIR, { recursive: true });
      logFd = fs.openSync(LOG_FILE, "a");
    } catch (_) { /* 退化为不接输出 */ }

    const childArgs = ["-X", "utf8", SERVER, lib, "--port", String(port), "--no-open"];
    if (app.isPackaged) childArgs.push("--state-dir", app.getPath("userData"));
    childArgs.push("--library-file", USER_LIBRARY_FILE);
    child = spawn(py.cmd, childArgs, { stdio: ["ignore", logFd, logFd] });
    if (typeof logFd === "number") {
      try { fs.closeSync(logFd); } catch (_) { /* 已关闭 */ }
    }
    childGone = new Promise((resolve) => {
      child.once("exit", (code) => { exitCode = code; resolve(true); });
      child.once("error", (err) => { spawnError = err; resolve(true); });
    });
    child.on("exit", (code) => {
      log(`server exited code=${code}`);
      if (serverReady && !app.isQuitting) {
        dialog.showErrorBox("本地服务已停止",
          `python 服务意外退出（code=${code}）。\n日志：${LOG_FILE}`);
        app.isQuitting = true;
        app.quit();
      }
    });
  }

  const win = createWindow(port, lib);
  win.loadURL("about:blank").catch(() => {});

  const started = reuse
    ? await waitReady(port, lib)
    : await Promise.race([waitReady(port, lib), childGone.then(() => false)]);
  if (!started) {
    log(`server not ready（reuse=${reuse} exit=${exitCode} error=${spawnError && spawnError.message}）`);
    if (spawnError) {
      dialog.showErrorBox("无法启动本地服务",
        `python 启动失败：${spawnError.message}\n\n解释器：${py.cmd}\n脚本：${SERVER}\n` +
        (py.unverified ? `候选解释器都不可用：${py.tried.join("、")}\n` : "") +
        "可用 EAGLE_M1_PYTHON 指定 python 路径。");
    } else {
      dialog.showErrorBox("服务启动失败",
        `本地服务在 ${port} 端口没起来（子进程退出码 ${exitCode}）。\n日志：${LOG_FILE}\n` +
        `请确认解释器可用（当前：${py.cmd}` +
        (py.unverified ? `，候选：${py.tried.join("、")}` : "") +
        `；可用 EAGLE_M1_PYTHON 指定），且 ${SERVER} 存在。`);
    }
    app.isQuitting = true;
    app.quit();
    return;
  }
  serverReady = true;

  win.once("ready-to-show", () => win.show());
  win.loadURL(`http://127.0.0.1:${port}/`);
}

app.whenReady().then(main);

app.on("activate", () => {
  if (!mainWin && serverReady && activePort && activeLib) {
    const win = createWindow(activePort, activeLib);
    win.once("ready-to-show", () => win.show());
    win.loadURL(`http://127.0.0.1:${activePort}/`);
  } else if (mainWin) {
    mainWin.show();
    mainWin.focus();
  }
});

app.on("window-all-closed", () => {
  if (process.platform !== "darwin") {
    app.isQuitting = true;
    app.quit();
  }
});

let quitting = false;
app.on("before-quit", (e) => {
  app.isQuitting = true;
  if (quitting) return;
  quitting = true;
  if (!child || child.exitCode !== null) return;
  e.preventDefault();
  let done = false;
  const finish = () => {
    if (done) return;
    done = true;
    app.quit();
  };
  child.once("exit", finish);
  const portToStop = activePort;
  (async () => {
    if (portToStop) {
      await postJson(portToStop, "/api/shutdown", {}, 2000);
      await new Promise((r) => setTimeout(r, 1200));
    }
    if (child && child.exitCode === null) {
      try { child.kill("SIGTERM"); } catch (_) {}
      await new Promise((r) => setTimeout(r, 1500));
    }
    if (child && child.exitCode === null) {
      try { child.kill("SIGKILL"); } catch (_) {}
      await new Promise((r) => setTimeout(r, 300));
    }
    finish();
  })().catch(finish);
});

process.on("exit", () => {
  if (child && child.exitCode === null) {
    try { child.kill("SIGKILL"); } catch (_) {}
  }
});
