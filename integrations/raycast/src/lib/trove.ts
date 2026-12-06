import { execFile } from "node:child_process";
import * as fs from "node:fs";
import * as http from "node:http";
import * as os from "node:os";
import * as path from "node:path";
import { promisify } from "node:util";

const execFileAsync = promisify(execFile);

export interface TrovePreferences {
  troveCliPath?: string;
  libraryPath?: string;
  stateDir?: string;
  defaultViewMode?: "grid" | "list";
}

export interface RuntimeDiscovery {
  pid?: number;
  host: string;
  port: number;
  libraryPath?: string;
  authRequired?: boolean;
  token?: string;
}

export interface LoopbackHealth {
  ok: boolean;
  engine?: string;
  version?: string;
  host: string;
  port: number;
  authenticated?: boolean;
  libraryName?: string;
  library?: {
    name?: string;
    path?: string;
    libraryKind?: string;
    aliveCount?: number;
    write?: {
      enabled?: boolean;
      canWrite?: boolean;
      blockedByEagle?: boolean;
    };
  } | null;
}

export interface TroveFolder {
  id: string;
  name: string;
  parentId?: string | null;
  path?: string;
}

export interface TroveAssetItem {
  id: string;
  name: string;
  ext: string;
  size?: number;
  width?: number;
  height?: number;
  star?: number;
  triage?: number;
  tags: string[];
  folders: string[];
  url?: string;
  annotation?: string;
  btime?: number;
  mtime?: number;
  isDeleted?: boolean;
  path?: string | null;
  score?: number;
}

export interface SearchResultBundle {
  items: TroveAssetItem[];
  total: number;
  mode: "keyword" | "semantic_ane" | "lexical_fallback";
  filteredVaultCount: number;
  vaultProtected: boolean;
  cliPath: string;
  fallbackReason?: string;
}

export type CaptureMode = "selection" | "window" | "screen" | "clipboard";

const LOOPBACK_HOSTS = new Set(["127.0.0.1", "localhost", "::1", "[::1]"]);
const MAX_LOOPBACK_RESPONSE_BYTES = 8 * 1024 * 1024;
const PRIVACY_NO_MCP_BIT = 1 << 1; // matches Rust `PRIVACY_NO_MCP = 2`

export const IMAGE_PREVIEW_EXTENSIONS = new Set([
  "png",
  "jpg",
  "jpeg",
  "webp",
  "gif",
  "heic",
  "heif",
  "avif",
  "tif",
  "tiff",
  "bmp",
  "ico",
  "svg",
]);

export function expandHome(raw?: string): string {
  const trimmed = (raw ?? "").trim();
  if (!trimmed) return "";
  if (trimmed === "~") return os.homedir();
  if (trimmed.startsWith("~/")) return path.join(os.homedir(), trimmed.slice(2));
  return trimmed;
}

export function resolveStateDir(prefs?: TrovePreferences): string {
  const fromPref = expandHome(prefs?.stateDir);
  if (fromPref) return fromPref;
  const fromEnv = expandHome(process.env.TROVE_STATE_DIR);
  if (fromEnv) return fromEnv;
  return path.join(os.homedir(), "Library", "Application Support", "Trove");
}

function isExecutableFile(candidate: string): boolean {
  try {
    const st = fs.statSync(candidate);
    if (!st.isFile()) return false;
    fs.accessSync(candidate, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

/**
 * Auto-discovers the bundled or symlinked `trove` CLI without relying on shell PATH alone.
 */
export function resolveTroveCli(prefs?: TrovePreferences): string | null {
  const candidates: string[] = [];
  const custom = expandHome(prefs?.troveCliPath);
  if (custom) candidates.push(custom);

  const home = os.homedir();
  candidates.push(
    "/Applications/Trove.app/Contents/MacOS/trove",
    "/Applications/TroveNative.app/Contents/MacOS/trove",
    path.join(home, "Applications", "Trove.app", "Contents", "MacOS", "trove"),
    path.join(home, "Applications", "TroveNative.app", "Contents", "MacOS", "trove"),
    path.join(home, ".local", "bin", "trove"),
    "/opt/homebrew/bin/trove",
    "/usr/local/bin/trove",
  );

  const envPath = process.env.PATH ?? "";
  for (const dir of envPath.split(path.delimiter)) {
    const clean = dir.trim();
    if (clean) candidates.push(path.join(clean, "trove"));
  }

  const seen = new Set<string>();
  for (const cand of candidates) {
    if (!cand || seen.has(cand)) continue;
    seen.add(cand);
    if (isExecutableFile(cand)) return cand;
  }
  return null;
}

/**
 * Validates that a remote URL is strictly `http://` or `https://` with a non-empty hostname.
 */
export function validateHttpUrl(raw: string): string | null {
  const trimmed = raw.trim();
  if (!trimmed || /[\r\n]/.test(trimmed)) return null;
  try {
    const parsed = new URL(trimmed);
    const scheme = parsed.protocol.toLowerCase();
    if ((scheme !== "http:" && scheme !== "https:") || !parsed.hostname) {
      return null;
    }
    return parsed.toString();
  } catch {
    return null;
  }
}

export function readRuntimeDiscovery(stateDir: string): RuntimeDiscovery | null {
  const discPath = path.join(stateDir, "ingest-runtime.json");
  try {
    const raw = fs.readFileSync(discPath, "utf8");
    const parsed = JSON.parse(raw) as Partial<RuntimeDiscovery>;
    const rawHost = (parsed.host ?? "127.0.0.1").trim().toLowerCase();
    // Enforce strict local loopback allowlist (never dial remote hosts from discovery file).
    if (!LOOPBACK_HOSTS.has(rawHost)) return null;
    const port = typeof parsed.port === "number" ? Math.trunc(parsed.port) : 0;
    if (port < 1 || port > 65535) return null;
    const connectHost = rawHost === "localhost" ? "127.0.0.1" : rawHost === "[::1]" ? "::1" : rawHost;
    return {
      pid: typeof parsed.pid === "number" ? parsed.pid : undefined,
      host: connectHost,
      port,
      libraryPath: typeof parsed.libraryPath === "string" ? parsed.libraryPath : undefined,
      authRequired: Boolean(parsed.authRequired),
      token: typeof parsed.token === "string" && parsed.token.trim() ? parsed.token.trim() : undefined,
    };
  } catch {
    return null;
  }
}

export async function loopbackRequest<T = Record<string, unknown>>(
  stateDir: string,
  method: "GET" | "POST",
  apiPath: string,
  body?: unknown,
  timeoutMs = 4000,
): Promise<{ status: number; ok: boolean; data?: T; message?: string; endpoint?: string }> {
  const disc = readRuntimeDiscovery(stateDir);
  if (!disc) {
    return { status: 0, ok: false, message: "Trove GUI loopback endpoint unavailable (ingest-runtime.json not found)" };
  }

  const hostHeader = disc.host === "::1" ? `[::1]:${disc.port}` : `${disc.host}:${disc.port}`;
  const payload = body !== undefined ? Buffer.from(JSON.stringify(body), "utf8") : null;
  const headers: Record<string, string | number> = {
    Host: hostHeader,
    Accept: "application/json",
    Connection: "close",
  };
  if (disc.token) {
    const cleanTok = disc.token.replace(/[\r\n]/g, "");
    if (cleanTok) headers["X-Trove-Token"] = cleanTok;
  }
  if (payload) {
    headers["Content-Type"] = "application/json";
    headers["Content-Length"] = payload.byteLength;
  }

  return new Promise((resolve) => {
    const req = http.request(
      {
        hostname: disc.host,
        port: disc.port,
        path: apiPath,
        method,
        headers,
        timeout: timeoutMs,
      },
      (res) => {
        const chunks: Buffer[] = [];
        let totalLen = 0;
        let overflow = false;

        res.on("data", (chunk: Buffer) => {
          totalLen += chunk.byteLength;
          if (totalLen > MAX_LOOPBACK_RESPONSE_BYTES) {
            overflow = true;
            req.destroy();
            return;
          }
          chunks.push(chunk);
        });

        res.on("end", () => {
          if (overflow) {
            resolve({ status: 502, ok: false, message: "Loopback response exceeded 8 MiB safety limit" });
            return;
          }
          const code = res.statusCode ?? 500;
          const rawStr = Buffer.concat(chunks).toString("utf8");
          try {
            const parsed = JSON.parse(rawStr) as { status?: string; data?: T; message?: string; error?: string };
            const isOk = code >= 200 && code < 300 && parsed.status !== "error";
            resolve({
              status: code,
              ok: isOk,
              data: parsed.data !== undefined ? parsed.data : (parsed as unknown as T),
              message: parsed.message ?? parsed.error,
              endpoint: `http://${hostHeader}${apiPath}`,
            });
          } catch {
            resolve({
              status: code,
              ok: false,
              message: `Invalid JSON from Trove loopback HTTP ${code}`,
              endpoint: `http://${hostHeader}${apiPath}`,
            });
          }
        });
      },
    );

    req.on("timeout", () => {
      req.destroy();
      resolve({ status: 0, ok: false, message: "Trove loopback request timed out" });
    });

    req.on("error", (err) => {
      resolve({ status: 0, ok: false, message: `Trove loopback unreachable: ${err.message}` });
    });

    if (payload) req.write(payload);
    req.end();
  });
}

export async function fetchLoopbackHealth(stateDir: string): Promise<LoopbackHealth | null> {
  const res = await loopbackRequest<LoopbackHealth>(stateDir, "GET", "/api/health", undefined, 2000);
  if (!res.ok || !res.data || !res.data.ok) return null;
  return res.data;
}

export async function fetchVisibleFolders(stateDir: string): Promise<TroveFolder[] | null> {
  const res = await loopbackRequest<{ flat?: Array<{ id?: string; name?: string; parentId?: string | null; path?: string }> }>(
    stateDir,
    "GET",
    "/api/folders",
    undefined,
    2500,
  );
  if (!res.ok || !res.data || !Array.isArray(res.data.flat)) return null;
  return res.data.flat
    .filter((f): f is { id: string; name: string; parentId?: string | null; path?: string } => typeof f.id === "string" && typeof f.name === "string")
    .map((f) => ({
      id: f.id,
      name: f.name,
      parentId: f.parentId ?? null,
      path: f.path,
    }));
}

function canonicalPathSafe(p: string): string {
  try {
    return fs.realpathSync(p);
  } catch {
    return path.resolve(p);
  }
}

/**
 * Resolves active library path matching `trove` CLI discovery order.
 */
export function resolveActiveLibraryPath(prefs?: TrovePreferences): string | null {
  const prefLib = expandHome(prefs?.libraryPath);
  if (prefLib && fs.existsSync(prefLib)) return prefLib;

  const envLib = expandHome(process.env.TROVE_LIBRARY);
  if (envLib && fs.existsSync(envLib)) return envLib;

  const stateDir = resolveStateDir(prefs);
  const disc = readRuntimeDiscovery(stateDir);
  if (disc?.libraryPath && fs.existsSync(disc.libraryPath)) return disc.libraryPath;

  try {
    const libTxt = fs.readFileSync(path.join(stateDir, "library.txt"), "utf8");
    const first = libTxt
      .split(/\r?\n/)
      .map((s) => s.trim())
      .find(Boolean);
    if (first && fs.existsSync(first)) return first;
  } catch {
    // ignore missing library.txt
  }

  try {
    const recentRaw = JSON.parse(fs.readFileSync(path.join(stateDir, "recent-libraries.json"), "utf8")) as unknown;
    if (Array.isArray(recentRaw)) {
      for (const ent of recentRaw) {
        if (ent && typeof ent === "object") {
          const rec = ent as Record<string, unknown>;
          const p = (typeof rec.path === "string" ? rec.path : typeof rec.libraryPath === "string" ? rec.libraryPath : "").trim();
          if (p && fs.existsSync(p)) return p;
        }
      }
    }
  } catch {
    // ignore missing recent-libraries.json
  }

  try {
    const regRaw = JSON.parse(fs.readFileSync(path.join(stateDir, "inplace_registry.json"), "utf8")) as {
      roots?: Array<{ abs_path?: string; updated_at_ms?: number }>;
    };
    if (Array.isArray(regRaw.roots) && regRaw.roots.length > 0) {
      const sorted = [...regRaw.roots].sort((a, b) => (b.updated_at_ms ?? 0) - (a.updated_at_ms ?? 0));
      for (const ent of sorted) {
        const p = (ent.abs_path ?? "").trim();
        if (p && fs.existsSync(p)) return p;
      }
    }
  } catch {
    // ignore missing inplace_registry.json
  }

  return null;
}

function locateCatalogSqlite(libPath: string, stateDir: string): string | null {
  const managedDb = path.join(libPath, "catalog.sqlite");
  if (fs.existsSync(managedDb)) return managedDb;

  const normLib = canonicalPathSafe(libPath);
  try {
    const regRaw = JSON.parse(fs.readFileSync(path.join(stateDir, "inplace_registry.json"), "utf8")) as {
      roots?: Array<{ library_id?: string; abs_path?: string; norm_path?: string }>;
    };
    for (const ent of regRaw.roots ?? []) {
      const candAbs = ent.abs_path ? canonicalPathSafe(ent.abs_path) : "";
      if (ent.library_id && (candAbs === normLib || ent.norm_path === normLib)) {
        const dbPath = path.join(stateDir, "inplace", ent.library_id, "catalog.sqlite");
        if (fs.existsSync(dbPath)) return dbPath;
      }
    }
  } catch {
    // ignore unreadable registry
  }
  return null;
}

function expandFolderDescendants(roots: Iterable<string>, childrenByParent: Map<string, string[]>): Set<string> {
  const out = new Set<string>();
  const stack: string[] = [];
  for (const r of roots) {
    if (r && !out.has(r)) {
      out.add(r);
      stack.push(r);
    }
  }
  while (stack.length > 0) {
    const cur = stack.pop()!;
    for (const child of childrenByParent.get(cur) ?? []) {
      if (child && !out.has(child)) {
        out.add(child);
        stack.push(child);
      }
    }
  }
  return out;
}

async function runSqliteReadOnlyJson<T>(dbPath: string, sql: string): Promise<T[]> {
  const { stdout } = await execFileAsync("/usr/bin/sqlite3", ["-readonly", "-json", dbPath, sql], {
    timeout: 4000,
    maxBuffer: 4 * 1024 * 1024,
  });
  const trimmed = stdout.trim();
  if (!trimmed) return [];
  const parsed = JSON.parse(trimmed) as unknown;
  return Array.isArray(parsed) ? (parsed as T[]) : [];
}

interface VaultIsolationFilter {
  excludedFolderIds: Set<string>;
  excludedAssetIds: Set<string>;
  visibleFolderIds: Set<string> | null;
  failClosedAllFoldered: boolean;
  eagleLibraryPath: string | null;
}

/**
 * Defense-in-depth Private Vault & `NO_MCP` isolation across all 3 Trove library modes
 * (`.trovelib`, In-Place, and Eagle `.library`), both when GUI loopback is running and offline.
 */
async function loadPrivateVaultFilter(
  stateDir: string,
  libPath: string | null,
  onlineHealth: LoopbackHealth | null,
): Promise<VaultIsolationFilter> {
  const excludedFolderIds = new Set<string>();
  const excludedAssetIds = new Set<string>();
  let visibleFolderIds: Set<string> | null = null;
  let failClosedAllFoldered = false;

  // 1) Online loopback `GET /api/folders` (already strips Private Vault & descendants in Rust)
  if (onlineHealth?.library?.path && libPath) {
    if (canonicalPathSafe(onlineHealth.library.path) === canonicalPathSafe(libPath)) {
      const vis = await fetchVisibleFolders(stateDir);
      if (vis) {
        visibleFolderIds = new Set(vis.map((f) => f.id));
      }
    }
  } else if (onlineHealth && !libPath) {
    const vis = await fetchVisibleFolders(stateDir);
    if (vis) {
      visibleFolderIds = new Set(vis.map((f) => f.id));
    }
  }

  // 2) SQLite catalog check for `.trovelib` and In-Place (offline & defense-in-depth)
  if (libPath) {
    const catalogDb = locateCatalogSqlite(libPath, stateDir);
    if (catalogDb) {
      try {
        const [kvRows, folderRows, privateAssets] = await Promise.all([
          runSqliteReadOnlyJson<{ value_json?: string }>(
            catalogDb,
            "SELECT value_json FROM workflow_kv WHERE section = 'vault_folders';",
          ),
          runSqliteReadOnlyJson<{ id?: string; parent_id?: string | null; mcp_visible?: number; password_hash?: string }>(
            catalogDb,
            "SELECT id, parent_id, mcp_visible, password_hash FROM folders;",
          ),
          runSqliteReadOnlyJson<{ id?: string }>(
            catalogDb,
            `SELECT id FROM assets WHERE (ai_privacy & ${PRIVACY_NO_MCP_BIT}) != 0;`,
          ),
        ]);

        const hiddenRoots = new Set<string>();
        for (const row of kvRows) {
          if (!row.value_json) continue;
          try {
            const parsed = JSON.parse(row.value_json) as unknown;
            if (Array.isArray(parsed)) {
              for (const fid of parsed) {
                if (typeof fid === "string" && fid.trim()) hiddenRoots.add(fid.trim());
              }
            } else if (parsed && typeof parsed === "object" && Array.isArray((parsed as { folderIds?: unknown }).folderIds)) {
              for (const fid of (parsed as { folderIds: unknown[] }).folderIds) {
                if (typeof fid === "string" && fid.trim()) hiddenRoots.add(fid.trim());
              }
            }
          } catch {
            failClosedAllFoldered = true;
          }
        }

        const childrenByParent = new Map<string, string[]>();
        for (const f of folderRows) {
          if (!f.id) continue;
          if (f.mcp_visible === 0 || (typeof f.password_hash === "string" && f.password_hash.trim() !== "")) {
            hiddenRoots.add(f.id);
          }
          if (f.parent_id) {
            const arr = childrenByParent.get(f.parent_id) ?? [];
            arr.push(f.id);
            childrenByParent.set(f.parent_id, arr);
          }
        }

        for (const fid of expandFolderDescendants(hiddenRoots, childrenByParent)) {
          excludedFolderIds.add(fid);
        }
        for (const a of privateAssets) {
          if (a.id) excludedAssetIds.add(a.id);
        }
        if (excludedFolderIds.size > 0) {
          const afRows = await runSqliteReadOnlyJson<{ asset_id?: string; folder_id?: string }>(
            catalogDb,
            "SELECT asset_id, folder_id FROM asset_folders;",
          );
          for (const row of afRows) {
            if (row.asset_id && row.folder_id && excludedFolderIds.has(row.folder_id)) {
              excludedAssetIds.add(row.asset_id);
            }
          }
        }
      } catch {
        // Fail-closed: if catalog.sqlite exists but read-only privacy check fails and loopback didn't verify folders, hide foldered assets.
        if (!visibleFolderIds) {
          failClosedAllFoldered = true;
        }
      }
    } else if (fs.existsSync(path.join(libPath, "metadata.json"))) {
      // 3) EagleLegacy `.library`: check out-of-library `<STATE_DIR>/vault-folders/*.json` + `metadata.json` folder tree
      const vaultDir = path.join(stateDir, "vault-folders");
      const hiddenRoots = new Set<string>();
      if (fs.existsSync(vaultDir)) {
        try {
          for (const entry of fs.readdirSync(vaultDir)) {
            if (!entry.endsWith(".json")) continue;
            try {
              const list = JSON.parse(fs.readFileSync(path.join(vaultDir, entry), "utf8")) as unknown;
              if (Array.isArray(list)) {
                for (const fid of list) {
                  if (typeof fid === "string" && fid.trim()) hiddenRoots.add(fid.trim());
                }
              } else {
                failClosedAllFoldered = true;
              }
            } catch {
              failClosedAllFoldered = true;
            }
          }
        } catch {
          failClosedAllFoldered = true;
        }
      }

      try {
        const meta = JSON.parse(fs.readFileSync(path.join(libPath, "metadata.json"), "utf8")) as {
          folders?: Array<Record<string, unknown>>;
        };
        const childrenByParent = new Map<string, string[]>();
        const walk = (nodes: unknown, parentId: string | null) => {
          if (!Array.isArray(nodes)) return;
          for (const raw of nodes) {
            if (!raw || typeof raw !== "object") continue;
            const node = raw as Record<string, unknown>;
            const id = typeof node.id === "string" ? node.id : "";
            if (!id) continue;
            if (typeof node.password === "string" && node.password.trim() !== "") {
              hiddenRoots.add(id);
            }
            if (parentId) {
              const arr = childrenByParent.get(parentId) ?? [];
              arr.push(id);
              childrenByParent.set(parentId, arr);
            }
            walk(node.children, id);
          }
        };
        walk(meta.folders, null);
        for (const fid of expandFolderDescendants(hiddenRoots, childrenByParent)) {
          excludedFolderIds.add(fid);
        }
      } catch {
        // metadata.json unreadable -> keep root exclusions
        for (const fid of hiddenRoots) excludedFolderIds.add(fid);
      }
    }
  }

  return {
    excludedFolderIds,
    excludedAssetIds,
    visibleFolderIds,
    failClosedAllFoldered,
    eagleLibraryPath: libPath && !locateCatalogSqlite(libPath, stateDir) && fs.existsSync(path.join(libPath, "metadata.json")) ? libPath : null,
  };
}

function readEagleItemFolders(eagleLibraryPath: string, itemId: string): string[] | null {
  if (!/^[A-Za-z0-9_-]{1,128}$/.test(itemId)) return null;
  const metaPath = path.join(eagleLibraryPath, "images", `${itemId}.info`, "metadata.json");
  try {
    const parsed = JSON.parse(fs.readFileSync(metaPath, "utf8")) as { folders?: unknown };
    return Array.isArray(parsed.folders) ? parsed.folders.map(String) : [];
  } catch {
    return null;
  }
}

function applyVaultFilter(
  items: TroveAssetItem[],
  filter: VaultIsolationFilter,
): { items: TroveAssetItem[]; filteredCount: number } {
  const kept: TroveAssetItem[] = [];
  let filteredCount = 0;

  for (const item of items) {
    if (filter.excludedAssetIds.has(item.id)) {
      filteredCount += 1;
      continue;
    }
    let folders = Array.isArray(item.folders) ? item.folders : [];
    // On offline EagleLegacy semantic lexical_fallback, `trove semantic` omits `folders`;
    // inspect per-item metadata.json lazily only when vault exclusions exist.
    if (
      folders.length === 0 &&
      filter.eagleLibraryPath &&
      (filter.excludedFolderIds.size > 0 || filter.failClosedAllFoldered || filter.visibleFolderIds !== null)
    ) {
      const diskFolders = readEagleItemFolders(filter.eagleLibraryPath, item.id);
      if (diskFolders === null && filter.failClosedAllFoldered) {
        filteredCount += 1;
        continue;
      }
      if (diskFolders) folders = diskFolders;
    }
    if (filter.failClosedAllFoldered && folders.length > 0) {
      filteredCount += 1;
      continue;
    }
    if (folders.some((fid) => filter.excludedFolderIds.has(fid))) {
      filteredCount += 1;
      continue;
    }
    if (filter.visibleFolderIds && folders.some((fid) => !filter.visibleFolderIds!.has(fid))) {
      filteredCount += 1;
      continue;
    }
    kept.push(item);
  }

  return { items: kept, filteredCount };
}

function normalizeCliAsset(raw: Record<string, unknown>): TroveAssetItem {
  return {
    id: String(raw.id ?? ""),
    name: String(raw.name ?? raw.id ?? "Untitled"),
    ext: String(raw.ext ?? "").toLowerCase(),
    size: typeof raw.size === "number" ? raw.size : undefined,
    width: typeof raw.width === "number" ? raw.width : undefined,
    height: typeof raw.height === "number" ? raw.height : undefined,
    star: typeof raw.star === "number" ? raw.star : undefined,
    triage: typeof raw.triage === "number" ? raw.triage : undefined,
    tags: Array.isArray(raw.tags) ? raw.tags.map(String) : [],
    folders: Array.isArray(raw.folders) ? raw.folders.map(String) : [],
    url: typeof raw.url === "string" && raw.url.trim() ? raw.url.trim() : undefined,
    annotation: typeof raw.annotation === "string" && raw.annotation.trim() ? raw.annotation.trim() : undefined,
    btime: typeof raw.btime === "number" ? raw.btime : undefined,
    mtime: typeof raw.mtime === "number" ? raw.mtime : undefined,
    isDeleted: Boolean(raw.isDeleted),
    path: typeof raw.path === "string" && raw.path.trim() ? raw.path : null,
    score: typeof raw.score === "number" ? raw.score : undefined,
  };
}

export async function searchTroveAssets(opts: {
  query: string;
  mode: "keyword" | "semantic";
  limit?: number;
  prefs?: TrovePreferences;
}): Promise<SearchResultBundle> {
  const cliPath = resolveTroveCli(opts.prefs);
  if (!cliPath) {
    throw new Error(
      "Could not locate `trove` CLI. Install Trove.app or install CLI from Trove Settings -> MCP & Automation, or set Trove CLI Path in extension preferences.",
    );
  }

  const stateDir = resolveStateDir(opts.prefs);
  const libPath = resolveActiveLibraryPath(opts.prefs);
  const limit = Math.max(1, Math.min(opts.limit ?? 60, 200));
  const trimmedQ = opts.query.trim();

  const args: string[] = [];
  const runSemantic = opts.mode === "semantic" && trimmedQ.length > 0;
  if (runSemantic) {
    args.push("semantic", trimmedQ, "--limit", String(limit), "--state-dir", stateDir, "--json");
  } else {
    args.push("search", "--limit", String(limit), "--sort", "btime_desc", "--state-dir", stateDir, "--json");
    if (trimmedQ) args.push("--q", trimmedQ);
  }
  const explicitLib = expandHome(opts.prefs?.libraryPath);
  if (explicitLib) {
    args.push("--lib", explicitLib);
  }

  const [health, cliRes] = await Promise.all([
    fetchLoopbackHealth(stateDir),
    execFileAsync(cliPath, args, {
      timeout: 15000,
      maxBuffer: 8 * 1024 * 1024,
      env: { ...process.env, TROVE_STATE_DIR: stateDir },
    }),
  ]);

  const parsed = JSON.parse(cliRes.stdout) as {
    ok?: boolean;
    error?: string;
    mode?: string;
    fallbackReason?: string;
    total?: number;
    items?: Array<Record<string, unknown>>;
  };
  if (parsed.ok === false) {
    throw new Error(parsed.error || "trove CLI returned an error");
  }

  const rawItems = Array.isArray(parsed.items) ? parsed.items.map(normalizeCliAsset).filter((it) => it.id) : [];
  const vaultFilter = await loadPrivateVaultFilter(stateDir, libPath, health);
  const { items, filteredCount } = applyVaultFilter(rawItems, vaultFilter);

  const resolvedMode: SearchResultBundle["mode"] =
    parsed.mode === "semantic_ane"
      ? "semantic_ane"
      : parsed.mode === "lexical_fallback"
        ? "lexical_fallback"
        : "keyword";

  return {
    items,
    total: Math.max(items.length, (parsed.total ?? rawItems.length) - filteredCount),
    mode: resolvedMode,
    filteredVaultCount: filteredCount,
    vaultProtected:
      vaultFilter.excludedFolderIds.size > 0 ||
      vaultFilter.excludedAssetIds.size > 0 ||
      vaultFilter.visibleFolderIds !== null ||
      vaultFilter.failClosedAllFoldered,
    cliPath,
    fallbackReason: typeof parsed.fallbackReason === "string" ? parsed.fallbackReason : undefined,
  };
}

export async function collectUrlViaTrove(opts: {
  url: string;
  bookmark?: boolean;
  title?: string;
  folderId?: string;
  tags?: string[];
  note?: string;
  prefs?: TrovePreferences;
}): Promise<{ mode: "loopback" | "cli" | "deeplink"; message: string }> {
  const validUrl = validateHttpUrl(opts.url);
  if (!validUrl) {
    throw new Error("Only valid http:// or https:// URLs can be collected.");
  }

  const stateDir = resolveStateDir(opts.prefs);
  const cleanTags = (opts.tags ?? []).map((t) => t.trim()).filter(Boolean);
  const cleanTitle = opts.title?.trim() || undefined;
  const cleanFolder = opts.folderId?.trim() || undefined;
  const cleanNote = opts.note?.trim() || undefined;

  // 1) Prefer running TroveNative.app local loopback endpoint (127.0.0.1)
  if (opts.bookmark) {
    const res = await loopbackRequest<{ id?: string }>(
      stateDir,
      "POST",
      "/api/collect/asset",
      {
        kind: "web_bookmark",
        title: cleanTitle ?? validUrl,
        url: validUrl,
        annotation: cleanNote,
        folderId: cleanFolder,
        tags: cleanTags,
      },
      10000,
    );
    if (res.ok) {
      return { mode: "loopback", message: "Saved web bookmark via Trove loopback" };
    }
  } else {
    const res = await loopbackRequest<{ imported?: number; ids?: string[] }>(
      stateDir,
      "POST",
      "/api/collect",
      {
        items: [
          {
            url: validUrl,
            title: cleanTitle,
            tags: cleanTags,
            annotation: cleanNote,
          },
        ],
        folderId: cleanFolder,
        tags: cleanTags,
      },
      15000,
    );
    if (res.ok) {
      const count = res.data?.imported ?? res.data?.ids?.length ?? 1;
      return { mode: "loopback", message: `Collected ${count} asset(s) via Trove loopback` };
    }
  }

  // 2) Fallback to `trove collect` CLI (supports offline `--bookmark` write directly to catalog)
  const cliPath = resolveTroveCli(opts.prefs);
  if (cliPath && opts.bookmark) {
    const args = ["collect", validUrl, "--bookmark", "--state-dir", stateDir, "--json"];
    if (cleanTitle) args.push("--name", cleanTitle);
    if (cleanFolder) args.push("--folder", cleanFolder);
    if (cleanTags.length > 0) args.push("--tags", cleanTags.join(","));
    if (cleanNote) args.push("--note", cleanNote);
    const explicitLib = expandHome(opts.prefs?.libraryPath);
    if (explicitLib) args.push("--lib", explicitLib);

    const { stdout } = await execFileAsync(cliPath, args, {
      timeout: 12000,
      env: { ...process.env, TROVE_STATE_DIR: stateDir },
    });
    const parsed = JSON.parse(stdout) as { ok?: boolean; error?: string };
    if (parsed.ok) {
      return { mode: "cli", message: "Saved offline web bookmark via trove CLI" };
    }
    throw new Error(parsed.error || "trove collect --bookmark failed");
  }

  // 3) Fallback to `trove://collect` deep link (launches Trove if not running)
  await openTroveDeepLink(buildCollectDeepLink(validUrl, cleanTags, cleanFolder));
  return { mode: "deeplink", message: "Sent URL to Trove via trove://collect" };
}

export async function clipTextViaTrove(opts: {
  text: string;
  title?: string;
  tags?: string[];
  folderId?: string;
  sourceUrl?: string;
}): Promise<void> {
  const trimmed = opts.text.trim();
  if (!trimmed) {
    throw new Error("Clip text cannot be empty.");
  }
  if (Buffer.byteLength(trimmed, "utf8") > 262_144) {
    throw new Error("Clip text exceeds Trove's 256 KB limit.");
  }
  const url = buildClipDeepLink({
    text: trimmed,
    title: opts.title?.trim() || undefined,
    tags: (opts.tags ?? []).map((t) => t.trim()).filter(Boolean),
    folderId: opts.folderId?.trim() || undefined,
    sourceUrl: opts.sourceUrl ? validateHttpUrl(opts.sourceUrl) ?? undefined : undefined,
  });
  await openTroveDeepLink(url);
}

// MARK: - `trove://` Deep-Link Builders (aligned with TroveURLSchemeRouter)

export function buildItemDeepLink(itemId: string): string {
  return `trove://item/${encodeURIComponent(itemId)}`;
}

export function buildSearchDeepLink(query: string, mode?: "text" | "semantic"): string {
  const params = new URLSearchParams();
  if (query.trim()) params.set("q", query.trim());
  if (mode) params.set("mode", mode);
  const qs = params.toString();
  return qs ? `trove://search?${qs}` : "trove://search";
}

export function buildCollectDeepLink(url: string, tags?: string[], folderId?: string): string {
  const params = new URLSearchParams();
  params.set("url", url);
  if (tags && tags.length > 0) params.set("tags", tags.join(","));
  if (folderId) params.set("folder", folderId);
  return `trove://collect?${params.toString()}`;
}

export function buildClipDeepLink(opts: {
  text: string;
  title?: string;
  tags?: string[];
  folderId?: string;
  sourceUrl?: string;
}): string {
  const params = new URLSearchParams();
  params.set("text", opts.text);
  if (opts.title) params.set("title", opts.title);
  if (opts.tags && opts.tags.length > 0) params.set("tags", opts.tags.join(","));
  if (opts.folderId) params.set("folder", opts.folderId);
  if (opts.sourceUrl) params.set("url", opts.sourceUrl);
  return `trove://clip?${params.toString()}`;
}

export function buildCaptureDeepLink(mode: CaptureMode, folderId?: string): string {
  const params = new URLSearchParams();
  params.set("mode", mode);
  if (folderId) params.set("folder", folderId);
  return `trove://capture?${params.toString()}`;
}

export function buildScopeDeepLink(scope: string): string {
  return `trove://scope/${encodeURIComponent(scope)}`;
}

export function buildSettingsDeepLink(tab?: string): string {
  return tab ? `trove://settings/${encodeURIComponent(tab)}` : "trove://settings";
}

export async function openTroveDeepLink(deepLink: string): Promise<void> {
  if (!deepLink.startsWith("trove://")) {
    throw new Error(`Refusing non-trove deep link: ${deepLink}`);
  }
  await execFileAsync("/usr/bin/open", [deepLink], { timeout: 5000 });
}

export function hasLocalImageThumbnail(item: TroveAssetItem): item is TroveAssetItem & { path: string } {
  if (!item.path) return false;
  if (!IMAGE_PREVIEW_EXTENSIONS.has(item.ext.toLowerCase())) return false;
  try {
    return fs.existsSync(item.path);
  } catch {
    return false;
  }
}

export function formatBytes(bytes?: number): string {
  if (typeof bytes !== "number" || !Number.isFinite(bytes) || bytes <= 0) return "";
  if (bytes < 1024) return `${bytes} B`;
  if (bytes < 1024 * 1024) return `${(bytes / 1024).toFixed(1)} KB`;
  if (bytes < 1024 * 1024 * 1024) return `${(bytes / (1024 * 1024)).toFixed(1)} MB`;
  return `${(bytes / (1024 * 1024 * 1024)).toFixed(2)} GB`;
}

export function formatAssetSubtitle(item: TroveAssetItem): string {
  const parts: string[] = [];
  if (item.ext) parts.push(item.ext.toUpperCase());
  if (item.width && item.height) parts.push(`${Math.round(item.width)}×${Math.round(item.height)}`);
  if (item.star && item.star > 0) parts.push("★".repeat(Math.min(5, item.star)));
  if (typeof item.score === "number" && item.score > 0) parts.push(`${Math.round(item.score * 100)}%`);
  const sz = formatBytes(item.size);
  if (sz && parts.length < 3) parts.push(sz);
  return parts.join(" · ");
}
