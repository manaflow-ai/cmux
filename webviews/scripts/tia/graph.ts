/// <reference types="bun" />
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { readFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { Worker } from "node:worker_threads";
import type { TiaWorkerEntry, TiaWorkerResult } from "./extractWorker";

export type ImportKind = "value" | "type" | "asset" | "css" | "dynamic";

export interface ImportEdge {
  target: string;
  kind: ImportKind;
  specifier: string;
}

export type TestTier = "unit" | "jsdom" | "browser" | "dev-server" | "alone";

export interface FileRecord {
  relPath: string;
  hash: string;
  bytes: number;
  isTest: boolean;
  tier: TestTier;
  explicitTimeoutSec: number | null;
  untracked: boolean;
  edges: ImportEdge[];
  rawSpecifiers: string[];
}

export interface PathAlias {
  find: string;
  replacement: string;
  isPrefix: boolean;
}

export interface TiaGraph {
  webviewsRoot: string;
  repoRoot: string;
  files: Map<string, FileRecord>;
  reverseEdges: Map<string, Set<string>>;
  reverseValueEdges: Map<string, Set<string>>;
  reverseTypeEdges: Map<string, Set<string>>;
  tests: Set<string>;
  preloadClosure: Set<string>;
  alwaysRunTests: Set<string>;
  aliases: PathAlias[];
  buildMs: number;
  cacheHits: number;
  cacheMisses: number;
}

export type TiaMode = "focused" | "strict";

export interface ImpactedTest {
  testPath: string;
  distance: number;
  reasons: string[];
  tier: TestTier;
  bytes: number;
  estimatedMs: number;
}

export interface TiaResult {
  mode: TiaMode;
  fullSuite: boolean;
  fallbackReason: string;
  changedFiles: string[];
  totalTests: number;
  impacted: ImpactedTest[];
  ambientAddedCount: number;
  timingMs: {
    graphMs: number;
    queryMs: number;
    totalMs: number;
  };
  cache: {
    hits: number;
    misses: number;
  };
}

export interface BuildGraphOptions {
  webviewsRoot: string;
  repoRoot?: string;
  cachePath?: string | null;
  useCache?: boolean;
  useFastSnapshot?: boolean;
  aliases?: PathAlias[];
  useGitIndex?: boolean;
}

const CODE_EXTENSIONS = [".ts", ".tsx", ".mts", ".js", ".jsx", ".mjs"] as const;
const ALL_GRAPH_EXTENSIONS = new Set<string>([...CODE_EXTENSIONS, ".css", ".json", ".html"]);
const WEB_TEST_RE = /\.(test|spec)\.(ts|tsx|js|jsx|mjs)$|_(test|spec)\.(ts|tsx)$/;

const GLOBAL_FALLBACK_WEBVIEWS_RE =
  /^(?:package\.json|bun\.lock|bunfig\.toml|tsconfig[^/]*\.json|reactCompiler\.mjs|vite\.config[^/]*\.(?:ts|mjs|js)|postcss\.config[^/]*\.(?:ts|mjs|js)|test\/preload[^/]*|test\/setup[^/]*|scripts\/webviews-tia\.ts|scripts\/tia\/.*)$/;

const GLOBAL_FALLBACK_REPO_RE =
  /^(?:scripts\/ci\/(?:run-webviews-tests\.sh|webviews-tests-new-reds\.sh|webviews_test_[^/]*\.py)|config\/vite-plus\/.*)$/;

const CACHE_VERSION = 2;

const JS_COMMENT_RE = /\/\*[\s\S]*?\*\/|(?<![:"'`\\])\/\/[^\n]*/g;
const TYPE_IMPORT_RE =
  /\b(?:import|export)\s+type\s+(?:[^;=\n{}]*|\{[^};]*\})\s+from\s*["']([^"'\n]+)["']|\b(?:import|export)\s*\{[^};]*\btype\s+[^};]*\}\s*from\s*["']([^"'\n]+)["']/g;
const STATIC_IMPORT_RE =
  /(?:^|[\s;])(?:import|export)\s+(?:type\s+)?(?:[\s\S]*?\s+from\s+)?["']([^"'\n]+)["']|\b(?:import|require)\s*\(\s*["']([^"'\n]+)["']\s*\)/g;
const TEMPLATE_IMPORT_RE = /\bimport\s*\(\s*`([^`$\n]+)`\s*\)/g;
const COMPUTED_IMPORT_RE =
  /\bimport\s*\(\s*(?!["'`])(?=[\w$({[/])|\bimport\s*\(\s*`[^`]*\$\{|\brequire\s*\(\s*(?!["'])(?=[\w$({[/`])/;
const UNTRACKED_IMPORT_RE =
  /(?:\bfrom\s+|\bimport\s*\(?\s*|\brequire\s*\(\s*)["'](?:(?:node:)?fs(?:\/promises)?|vite|playwright|(?:node:)?child_process)["']|\bBun\.Glob\b|\bnew\s+Glob\b|\bimport\.meta\.glob\b|\bglobSync\b|\bBun\.file\s*\(|\bBun\.spawn\b/;
const UNTRACKED_OUTSIDE_SRC_RE =
  /\breadFile|\breaddir|\bcreateServer\s*\(|\brequireBrowserLane|\bspawnSync|\bexecSync|\bexecFile/;
const CSS_IMPORT_RE = /@import\s+(?:url\(\s*)?["']([^"'\n)]+)["']\s*\)?|@import\s+url\(\s*([^)"'\s]+)\s*\)/g;
const HTML_REF_RE = /<(?:script\b[^>]*\bsrc|link\b[^>]*\bhref)\s*=\s*["']([^"'\n]+)["']/gi;

const BROWSER_MARK_RE = /from\s+["']playwright["']|import\(\s*["']playwright["']\s*\)|requireBrowserLane\s*\(/;
const DEV_SERVER_MARK_RE = /vite\.config\.(?:acpmux-pane\.mjs|gallery-dev\.ts)|"dev",|configFile:\s*path\.join\(/;
const JSDOM_MARK_RE = /\b(?:jsdom|happy-dom|createRoot|renderToStaticMarkup|document\.createElement|window\.)\b/;
const ALONE_MARK_RE = /^\/\/\s*cmux-web-test-alone\s*$/m;
const TIMEOUT_MARK_RE = /^\/\/\s*cmux-web-test-timeout:\s*([1-9]\d*)\s*$/m;

const transpilers = {
  ts: new Bun.Transpiler({ loader: "ts" }),
  tsx: new Bun.Transpiler({ loader: "tsx" }),
  js: new Bun.Transpiler({ loader: "js" }),
  jsx: new Bun.Transpiler({ loader: "jsx" }),
};

function toPosix(p: string): string {
  return p.split(path.sep).join("/");
}

export function isWebviewsTestFile(relPath: string): boolean {
  return WEB_TEST_RE.test(relPath);
}

function stripJsonComments(text: string): string {
  let out = "";
  let inString = false;
  let escaped = false;
  for (let i = 0; i < text.length; i++) {
    const ch = text[i]!;
    const next = text[i + 1];
    if (inString) {
      out += ch;
      if (escaped) {
        escaped = false;
      } else if (ch === "\\") {
        escaped = true;
      } else if (ch === '"') {
        inString = false;
      }
      continue;
    }
    if (ch === '"') {
      inString = true;
      out += ch;
      continue;
    }
    if (ch === "/" && next === "/") {
      while (i < text.length && text[i] !== "\n") i++;
      out += "\n";
      continue;
    }
    if (ch === "/" && next === "*") {
      i += 2;
      while (i < text.length && !(text[i] === "*" && text[i + 1] === "/")) i++;
      i++;
      continue;
    }
    out += ch;
  }
  return out.replace(/,\s*([}\]])/g, "$1");
}

export function loadPathAliases(webviewsRoot: string): PathAlias[] {
  const aliases: PathAlias[] = [];
  const tsconfigPath = path.join(webviewsRoot, "tsconfig.json");
  if (existsSync(tsconfigPath)) {
    try {
      const parsed = JSON.parse(stripJsonComments(readFileSync(tsconfigPath, "utf8"))) as {
        compilerOptions?: { baseUrl?: string; paths?: Record<string, string[]> };
      };
      const baseUrl = parsed.compilerOptions?.baseUrl ?? ".";
      const pathsMap = parsed.compilerOptions?.paths ?? {};
      for (const [pattern, targets] of Object.entries(pathsMap)) {
        const first = targets?.[0];
        if (!first) continue;
        if (pattern.endsWith("/*") && first.endsWith("/*")) {
          const prefix = pattern.slice(0, -1);
          const repl = toPosix(path.posix.normalize(path.posix.join(baseUrl, first.slice(0, -1))));
          aliases.push({
            find: prefix,
            replacement: repl.endsWith("/") ? repl : `${repl}/`,
            isPrefix: true,
          });
        } else {
          const repl = toPosix(path.posix.normalize(path.posix.join(baseUrl, first)));
          aliases.push({ find: pattern, replacement: repl, isPrefix: false });
        }
      }
    } catch {
      // Ignore malformed tsconfig; fall back to relative resolution.
    }
  }

  const viteConfigPath = path.join(webviewsRoot, "vite.config.ts");
  if (existsSync(viteConfigPath)) {
    try {
      const text = readFileSync(viteConfigPath, "utf8");
      const constUrls = new Map<string, string>();
      for (const m of text.matchAll(
        /const\s+([A-Za-z_$][\w$]*)\s*=\s*fileURLToPath\(\s*new\s+URL\(\s*["'](\.[^"']+)["']\s*,\s*import\.meta\.url\s*\)\s*\)/g,
      )) {
        const name = m[1]!;
        const rel = m[2]!.replace(/^\.\//, "");
        constUrls.set(name, rel);
      }
      for (const m of text.matchAll(
        /\{\s*find:\s*(?:["']([^"']+)["']|\/\^([^/$]+)\$\/)\s*,\s*replacement:\s*(?:["']([^"']+)["']|([A-Za-z_$][\w$]*))\s*\}/g,
      )) {
        const find = (m[1] ?? m[2] ?? "").replace(/\\\//g, "/").replace(/\\\./g, ".");
        const rawRepl = m[3] ?? (m[4] ? constUrls.get(m[4]) : undefined);
        if (!find || !rawRepl) continue;
        if (!rawRepl.startsWith("node_modules/")) {
          aliases.push({
            find,
            replacement: rawRepl.replace(/^\.\//, ""),
            isPrefix: false,
          });
        }
      }
    } catch {
      // Ignore vite.config.ts parse errors.
    }
  }
  return aliases;
}

export function resolveModulePath(
  sourceRelPath: string,
  specifier: string,
  knownFiles: Set<string>,
  aliases: PathAlias[],
): string | null {
  const cleanSpec = specifier.split("?")[0]?.split("#")[0] ?? "";
  if (!cleanSpec) return null;

  let candidateBase: string | null = null;
  if (cleanSpec.startsWith("./") || cleanSpec.startsWith("../")) {
    const dir = path.posix.dirname(sourceRelPath);
    candidateBase = path.posix.normalize(path.posix.join(dir, cleanSpec));
  } else if (cleanSpec.startsWith("/")) {
    candidateBase = cleanSpec.replace(/^\/+/, "");
  } else {
    for (const alias of aliases) {
      if (alias.isPrefix && cleanSpec.startsWith(alias.find)) {
        candidateBase = path.posix.normalize(alias.replacement + cleanSpec.slice(alias.find.length));
        break;
      }
      if (!alias.isPrefix && cleanSpec === alias.find) {
        candidateBase = path.posix.normalize(alias.replacement);
        break;
      }
    }
  }

  if (!candidateBase || candidateBase.startsWith("..")) return null;

  if (knownFiles.has(candidateBase)) return candidateBase;

  // TypeScript ESM convention: import "./foo.js" resolves to "./foo.ts" or "./foo.tsx".
  const jsExtMatch = candidateBase.match(/\.(js|jsx|mjs)$/);
  if (jsExtMatch) {
    const stem = candidateBase.slice(0, -jsExtMatch[0].length);
    for (const ext of [".ts", ".tsx", ".mts"]) {
      const candidate = stem + ext;
      if (knownFiles.has(candidate)) return candidate;
    }
  }

  for (const ext of [".ts", ".tsx", ".mts", ".js", ".jsx", ".mjs", ".json", ".css"]) {
    const candidate = candidateBase + ext;
    if (knownFiles.has(candidate)) return candidate;
  }

  for (const ext of CODE_EXTENSIONS) {
    const candidate = `${candidateBase}/index${ext}`;
    if (knownFiles.has(candidate)) return candidate;
  }

  return null;
}

function stripComments(code: string): string {
  return code.replace(JS_COMMENT_RE, (m) => (m.includes("\n") ? "\n" : " "));
}

function classifyTestTier(relPath: string, text: string): { tier: TestTier; explicitTimeoutSec: number | null } {
  const head = text.slice(0, 1200);
  const timeoutMatch = head.match(TIMEOUT_MARK_RE);
  const explicitTimeoutSec = timeoutMatch ? Number.parseInt(timeoutMatch[1]!, 10) : null;
  if (ALONE_MARK_RE.test(head)) return { tier: "alone", explicitTimeoutSec };
  if (DEV_SERVER_MARK_RE.test(text)) return { tier: "dev-server", explicitTimeoutSec };
  if (BROWSER_MARK_RE.test(text)) return { tier: "browser", explicitTimeoutSec };
  if (relPath.endsWith(".tsx") || JSDOM_MARK_RE.test(text)) return { tier: "jsdom", explicitTimeoutSec };
  return { tier: "unit", explicitTimeoutSec };
}

function getLoader(relPath: string): "ts" | "tsx" | "js" | "jsx" {
  if (relPath.endsWith(".tsx")) return "tsx";
  if (relPath.endsWith(".jsx")) return "jsx";
  if (relPath.endsWith(".js") || relPath.endsWith(".mjs")) return "js";
  return "ts";
}

export function extractRawDependencies(
  relPath: string,
  text: string,
): {
  specifiers: Array<{ specifier: string; kind: ImportKind }>;
  untracked: boolean;
  tier: TestTier;
  explicitTimeoutSec: number | null;
} {
  const isTest = isWebviewsTestFile(relPath);
  const { tier, explicitTimeoutSec } = isTest
    ? classifyTestTier(relPath, text)
    : { tier: "unit" as TestTier, explicitTimeoutSec: null };

  if (relPath.endsWith(".json")) {
    return { specifiers: [], untracked: false, tier, explicitTimeoutSec };
  }

  if (relPath.endsWith(".css")) {
    const cleanCss = text.replace(/\/\*[\s\S]*?\*\//g, "");
    const specs: Array<{ specifier: string; kind: ImportKind }> = [];
    for (const m of cleanCss.matchAll(CSS_IMPORT_RE)) {
      const spec = (m[1] ?? m[2] ?? "").trim();
      if (spec && !/^(?:https?:|data:|\/\/)/.test(spec)) {
        specs.push({ specifier: spec, kind: "css" });
      }
    }
    return { specifiers: specs, untracked: false, tier, explicitTimeoutSec };
  }

  if (relPath.endsWith(".html")) {
    const specs: Array<{ specifier: string; kind: ImportKind }> = [];
    for (const m of text.matchAll(HTML_REF_RE)) {
      const spec = m[1]?.trim() ?? "";
      if (spec && !/^(?:https?:|data:|\/\/|#)/.test(spec)) {
        specs.push({ specifier: spec, kind: spec.endsWith(".css") ? "css" : "value" });
      }
    }
    return { specifiers: specs, untracked: false, tier, explicitTimeoutSec };
  }

  const seen = new Map<string, ImportKind>();
  const addSpec = (specifier: string, kind: ImportKind) => {
    const existing = seen.get(specifier);
    // Value/dynamic/asset/css edges take precedence over type-only edges if both exist.
    if (!existing || (existing === "type" && kind !== "type")) {
      seen.set(specifier, kind);
    }
  };

  let scanSucceeded = false;
  try {
    const scanned = transpilers[getLoader(relPath)].scanImports(text);
    scanSucceeded = true;
    for (const item of scanned) {
      const spec = item.path;
      const isAsset = spec.includes("?") || /\.(css|json|md|svg|png|jpg|jpeg|webp|woff2?|txt|wasm)$/i.test(spec);
      const kind: ImportKind = isAsset
        ? spec.endsWith(".css")
          ? "css"
          : "asset"
        : item.kind === "dynamic-import"
          ? "dynamic"
          : "value";
      addSpec(spec, kind);
    }
  } catch {
    scanSucceeded = false;
  }

  const stripped = text.includes("//") || text.includes("/*") ? stripComments(text) : text;

  if (!scanSucceeded) {
    for (const m of stripped.matchAll(STATIC_IMPORT_RE)) {
      const spec = m[1] ?? m[2];
      if (spec) {
        const isAsset = spec.includes("?") || /\.(css|json|md|svg|png|jpg|jpeg|webp|woff2?|txt|wasm)$/i.test(spec);
        addSpec(spec, isAsset ? "asset" : "value");
      }
    }
  }

  // Bun.Transpiler strips type-only imports; capture them so type-only edits still invalidate dependents.
  if (stripped.includes("type")) {
    for (const m of stripped.matchAll(TYPE_IMPORT_RE)) {
      const spec = m[1] ?? m[2];
      if (spec) addSpec(spec, "type");
    }
  }

  // Static template-literal dynamic imports: import(`./foo.ts`)
  if (stripped.includes("`")) {
    for (const m of stripped.matchAll(TEMPLATE_IMPORT_RE)) {
      const spec = m[1];
      if (spec) addSpec(spec, "dynamic");
    }
  }

  const untracked =
    UNTRACKED_IMPORT_RE.test(stripped) ||
    COMPUTED_IMPORT_RE.test(stripped) ||
    ((!relPath.startsWith("src/") || isTest) && UNTRACKED_OUTSIDE_SRC_RE.test(stripped));

  return {
    specifiers: [...seen.entries()].map(([specifier, kind]) => ({ specifier, kind })),
    untracked,
    tier,
    explicitTimeoutSec,
  };
}

interface CachePayload {
  version: number;
  entries: Record<
    string,
    {
      hash: string;
      bytes: number;
      tier: TestTier;
      explicitTimeoutSec: number | null;
      untracked: boolean;
      rawDeps: Array<{ specifier: string; kind: ImportKind }>;
    }
  >;
}

function defaultCachePath(webviewsRoot: string): string {
  const key = createHash("sha256").update(path.resolve(webviewsRoot)).digest("hex").slice(0, 16);
  return path.join(os.tmpdir(), `cmux-webviews-tia-v${CACHE_VERSION}-${key}.json`);
}

function discoverFilesWithHashes(
  webviewsRoot: string,
  repoRoot: string,
  useGitIndex: boolean,
): { parseable: Map<string, string>; allKnown: Set<string> } {
  const parseable = new Map<string, string>();
  const allKnown = new Set<string>();
  const webviewsRel = toPosix(path.relative(repoRoot, webviewsRoot));
  const prefix = webviewsRel && webviewsRel !== "." ? `${webviewsRel}/` : "";

  if (useGitIndex && existsSync(path.join(repoRoot, ".git"))) {
    const ls = Bun.spawnSync(["git", "-C", repoRoot, "ls-files", "-s", "-z", "--", webviewsRel || "."], {
      stdout: "pipe",
      stderr: "pipe",
    });
    if (ls.exitCode === 0) {
      const dirty = new Set<string>();
      const untrackedFiles: string[] = [];
      const deletedFiles = new Set<string>();
      const st = Bun.spawnSync(["git", "-C", repoRoot, "status", "--porcelain", "-z", "--", webviewsRel || "."], {
        stdout: "pipe",
        stderr: "pipe",
      });
      if (st.exitCode === 0) {
        const items = st.stdout.toString("utf8").split("\0");
        for (let i = 0; i < items.length; i++) {
          const item = items[i];
          if (!item || item.length < 4) continue;
          const code = item.slice(0, 2);
          const repoRel = item.slice(3);
          const rel = prefix && repoRel.startsWith(prefix) ? repoRel.slice(prefix.length) : repoRel;
          if (code === "??") {
            untrackedFiles.push(rel);
          } else if (code[0] === "D" || code[1] === "D") {
            deletedFiles.add(rel);
          } else {
            dirty.add(rel);
          }
          if (code[0] === "R" || code[0] === "C") i++;
        }
      }

      const raw = ls.stdout.toString("utf8");
      let start = 0;
      while (start < raw.length) {
        const nul = raw.indexOf("\0", start);
        const end = nul === -1 ? raw.length : nul;
        const entry = raw.slice(start, end);
        start = end + 1;
        const tab = entry.indexOf("\t");
        if (tab < 0) continue;
        const repoRel = entry.slice(tab + 1);
        const rel = prefix && repoRel.startsWith(prefix) ? repoRel.slice(prefix.length) : repoRel;
        if (rel.includes("/node_modules/") || rel.startsWith("node_modules/") || rel.startsWith("dist/")) continue;
        if (deletedFiles.has(rel)) continue;
        allKnown.add(rel);
        const ext = path.posix.extname(rel);
        if (!ALL_GRAPH_EXTENSIONS.has(ext) && !WEB_TEST_RE.test(rel)) continue;

        if (dirty.has(rel)) {
          try {
            const s = statSync(path.join(webviewsRoot, rel));
            parseable.set(rel, `dirty:${s.mtimeMs}:${s.size}`);
          } catch {
            // File disappeared on disk.
          }
        } else {
          // Format: "<mode> <sha1> <stage>"
          const sp1 = entry.indexOf(" ");
          const sp2 = entry.indexOf(" ", sp1 + 1);
          const sha = sp1 > 0 && sp2 > sp1 ? entry.slice(sp1 + 1, sp2) : "";
          parseable.set(rel, sha);
        }
      }

      for (const rel of untrackedFiles) {
        if (rel.includes("/node_modules/") || rel.startsWith("node_modules/") || rel.startsWith("dist/")) continue;
        allKnown.add(rel);
        const ext = path.posix.extname(rel);
        if (!ALL_GRAPH_EXTENSIONS.has(ext) && !WEB_TEST_RE.test(rel)) continue;
        try {
          const s = statSync(path.join(webviewsRoot, rel));
          if (s.isFile()) parseable.set(rel, `untracked:${s.mtimeMs}:${s.size}`);
        } catch {
          // Ignore unreadable untracked entries.
        }
      }

      return { parseable, allKnown };
    }
  }

  const glob = new Bun.Glob("**/*");
  for (const matched of glob.scanSync({ cwd: webviewsRoot, onlyFiles: true })) {
    const rel = toPosix(matched);
    if (rel.includes("/node_modules/") || rel.startsWith("node_modules/") || rel.startsWith("dist/")) continue;
    allKnown.add(rel);
    const ext = path.posix.extname(rel);
    if (!ALL_GRAPH_EXTENSIONS.has(ext) && !WEB_TEST_RE.test(rel)) continue;
    try {
      const s = statSync(path.join(webviewsRoot, rel));
      parseable.set(rel, `fs:${s.mtimeMs}:${s.size}`);
    } catch {
      // Ignore transient files.
    }
  }
  return { parseable, allKnown };
}

interface FastSnapshotPayload {
  version: number;
  fastKey: string;
  paths: string[];
  bytes: number[];
  tiers: TestTier[];
  timeouts: Array<number | null>;
  untracked: number[];
  tests: number[];
  preload: number[];
  alwaysRun: number[];
  revAll: number[][];
  revVal: number[][];
  revType: number[][];
}

function resolveGitIndexPath(repoRoot: string): string | null {
  const dotGit = path.join(repoRoot, ".git");
  if (!existsSync(dotGit)) return null;
  try {
    const s = statSync(dotGit);
    if (s.isDirectory()) return path.join(dotGit, "index");
    const ptr = readFileSync(dotGit, "utf8").trim();
    const m = ptr.match(/^gitdir:\s*(.+)$/);
    if (!m) return null;
    const gitDir = path.resolve(repoRoot, m[1]!.trim());
    return path.join(gitDir, "index");
  } catch {
    return null;
  }
}

function computeFastGitKey(webviewsRoot: string, repoRoot: string, aliases: PathAlias[]): string | null {
  const indexPath = resolveGitIndexPath(repoRoot);
  if (!indexPath || !existsSync(indexPath)) return null;
  let indexSig = "";
  try {
    const s = statSync(indexPath);
    indexSig = `${s.mtimeMs}:${s.size}`;
  } catch {
    return null;
  }
  const webviewsRel = toPosix(path.relative(repoRoot, webviewsRoot));
  const st = Bun.spawnSync(["git", "-C", repoRoot, "status", "--porcelain", "-z", "--", webviewsRel || "."], {
    stdout: "pipe",
    stderr: "pipe",
  });
  if (st.exitCode !== 0) return null;
  const dirtyParts: string[] = [indexSig, JSON.stringify(aliases)];
  const items = st.stdout.toString("utf8").split("\0");
  const prefix = webviewsRel && webviewsRel !== "." ? `${webviewsRel}/` : "";
  for (let i = 0; i < items.length; i++) {
    const item = items[i];
    if (!item || item.length < 4) continue;
    const code = item.slice(0, 2);
    const repoRel = item.slice(3);
    const rel = prefix && repoRel.startsWith(prefix) ? repoRel.slice(prefix.length) : repoRel;
    if (code[0] === "D" || code[1] === "D") {
      dirtyParts.push(`D:${rel}`);
    } else {
      try {
        const fsStat = statSync(path.join(webviewsRoot, rel));
        dirtyParts.push(`${code}:${rel}:${fsStat.mtimeMs}:${fsStat.size}`);
      } catch {
        dirtyParts.push(`${code}:${rel}:missing`);
      }
    }
    if (code[0] === "R" || code[0] === "C") i++;
  }
  return createHash("sha256").update(dirtyParts.join("\n")).digest("hex").slice(0, 24);
}

function fastSnapshotPath(cachePath: string): string {
  return cachePath.replace(/\.json$/, "") + ".fast.json";
}

function tryLoadFastSnapshot(
  snapPath: string,
  expectedKey: string,
  webviewsRoot: string,
  repoRoot: string,
  aliases: PathAlias[],
  t0: number,
): TiaGraph | null {
  if (!existsSync(snapPath)) return null;
  try {
    const snap = JSON.parse(readFileSync(snapPath, "utf8")) as FastSnapshotPayload;
    if (snap.version !== CACHE_VERSION || snap.fastKey !== expectedKey) return null;

    const files = new Map<string, FileRecord>();
    const reverseEdges = new Map<string, Set<string>>();
    const reverseValueEdges = new Map<string, Set<string>>();
    const reverseTypeEdges = new Map<string, Set<string>>();
    const tests = new Set<string>();
    const preloadClosure = new Set<string>();
    const alwaysRunTests = new Set<string>();
    const testSet = new Set<number>(snap.tests);
    const untrackedSet = new Set<number>(snap.untracked);

    const n = snap.paths.length;
    for (let i = 0; i < n; i++) {
      const relPath = snap.paths[i]!;
      const isTest = testSet.has(i);
      if (isTest) tests.add(relPath);
      files.set(relPath, {
        relPath,
        hash: "",
        bytes: snap.bytes[i] ?? 0,
        isTest,
        tier: snap.tiers[i] ?? "unit",
        explicitTimeoutSec: snap.timeouts[i] ?? null,
        untracked: untrackedSet.has(i),
        edges: [],
        rawSpecifiers: [],
      });
    }

    for (let i = 0; i < n; i++) {
      const target = snap.paths[i]!;
      const rAll = snap.revAll[i];
      if (rAll && rAll.length > 0) {
        const s = new Set<string>();
        for (const idx of rAll) s.add(snap.paths[idx]!);
        reverseEdges.set(target, s);
      }
      const rVal = snap.revVal[i];
      if (rVal && rVal.length > 0) {
        const s = new Set<string>();
        for (const idx of rVal) s.add(snap.paths[idx]!);
        reverseValueEdges.set(target, s);
      }
      const rType = snap.revType[i];
      if (rType && rType.length > 0) {
        const s = new Set<string>();
        for (const idx of rType) s.add(snap.paths[idx]!);
        reverseTypeEdges.set(target, s);
      }
    }

    for (const idx of snap.preload) preloadClosure.add(snap.paths[idx]!);
    for (const idx of snap.alwaysRun) alwaysRunTests.add(snap.paths[idx]!);

    return {
      webviewsRoot,
      repoRoot,
      files,
      reverseEdges,
      reverseValueEdges,
      reverseTypeEdges,
      tests,
      preloadClosure,
      alwaysRunTests,
      aliases,
      buildMs: +(performance.now() - t0).toFixed(2),
      cacheHits: n,
      cacheMisses: 0,
    };
  } catch {
    return null;
  }
}

function saveFastSnapshot(snapPath: string, fastKey: string, graph: TiaGraph): void {
  try {
    const paths = [...graph.files.keys()];
    const idOf = new Map<string, number>();
    for (let i = 0; i < paths.length; i++) idOf.set(paths[i]!, i);
    const bytes: number[] = [];
    const tiers: TestTier[] = [];
    const timeouts: Array<number | null> = [];
    const untracked: number[] = [];
    const tests: number[] = [];
    const revAll: number[][] = [];
    const revVal: number[][] = [];
    const revType: number[][] = [];

    for (let i = 0; i < paths.length; i++) {
      const p = paths[i]!;
      const rec = graph.files.get(p)!;
      bytes.push(rec.bytes);
      tiers.push(rec.tier);
      timeouts.push(rec.explicitTimeoutSec);
      if (rec.untracked) untracked.push(i);
      if (rec.isTest) tests.push(i);

      const toIds = (set: Set<string> | undefined): number[] => {
        if (!set || set.size === 0) return [];
        const out: number[] = [];
        for (const item of set) {
          const id = idOf.get(item);
          if (id !== undefined) out.push(id);
        }
        return out;
      };
      revAll.push(toIds(graph.reverseEdges.get(p)));
      revVal.push(toIds(graph.reverseValueEdges.get(p)));
      revType.push(toIds(graph.reverseTypeEdges.get(p)));
    }

    const preload = [...graph.preloadClosure].map((p) => idOf.get(p)).filter((x): x is number => x !== undefined);
    const alwaysRun = [...graph.alwaysRunTests].map((p) => idOf.get(p)).filter((x): x is number => x !== undefined);

    const payload: FastSnapshotPayload = {
      version: CACHE_VERSION,
      fastKey,
      paths,
      bytes,
      tiers,
      timeouts,
      untracked,
      tests,
      preload,
      alwaysRun,
      revAll,
      revVal,
      revType,
    };
    mkdirSync(path.dirname(snapPath), { recursive: true });
    writeFileSync(snapPath, JSON.stringify(payload), "utf8");
  } catch {
    // Non-fatal snapshot write error.
  }
}

export function resolveTiaWorkerCount(
  missCount: number,
  env: Record<string, string | undefined> = process.env,
): number {
  const MIN_ITEMS_PER_WORKER = 128;
  if (missCount < MIN_ITEMS_PER_WORKER * 2) return 1;
  const host = Math.max(
    1,
    typeof os.availableParallelism === "function" ? os.availableParallelism() : os.cpus().length,
  );
  const rawBudget = env.CMUX_CI_CPU_BUDGET?.trim();
  const cpuBudget =
    rawBudget && /^[1-9]\d*$/.test(rawBudget) ? Math.max(1, Math.min(host, Number.parseInt(rawBudget, 10))) : host;
  const maxCap = Math.max(1, Math.min(cpuBudget, 8));
  const rawOverride = env.CMUX_TIA_WORKERS?.trim();
  let requested = maxCap;
  if (rawOverride && /^\d+$/.test(rawOverride)) {
    const parsed = Number.parseInt(rawOverride, 10);
    if (parsed <= 1) return 1;
    requested = Math.min(parsed, maxCap);
  }
  return Math.max(1, Math.min(requested, Math.floor(missCount / MIN_ITEMS_PER_WORKER)));
}

export async function extractMissesInWorkers(
  webviewsRoot: string,
  misses: ReadonlyArray<{ relPath: string; hash: string }>,
  workerCount: number,
  workerUrl: URL | string = new URL("./extractWorker.ts", import.meta.url),
): Promise<Array<TiaWorkerResult | null>> {
  if (misses.length === 0) return [];
  const normalized = Number.isFinite(workerCount) ? Math.floor(workerCount) : 1;
  const actualWorkers = Math.min(Math.max(1, normalized), misses.length);
  const buckets: TiaWorkerEntry[][] = Array.from({ length: actualWorkers }, () => []);
  for (let i = 0; i < misses.length; i += 1) {
    buckets[i % actualWorkers]!.push({ index: i, relPath: misses[i]!.relPath });
  }
  const workers: Worker[] = [];
  try {
    const chunks = await Promise.all(
      buckets.map(
        (bucket) =>
          new Promise<Array<TiaWorkerResult | null>>((resolve, reject) => {
            const worker = new Worker(workerUrl, { workerData: { webviewsRoot, entries: bucket } });
            workers.push(worker);
            let settled = false;
            worker.on("message", (payload: Array<TiaWorkerResult | null>) => {
              if (settled) return;
              settled = true;
              resolve(payload);
            });
            worker.on("error", (err) => {
              if (settled) return;
              settled = true;
              reject(err);
            });
            worker.on("exit", (code) => {
              if (settled) return;
              settled = true;
              reject(new Error(`TIA extract worker exited with code ${code} before posting a result`));
            });
          }),
      ),
    );
    const out: Array<TiaWorkerResult | null> = Array.from({ length: misses.length }, () => null);
    for (const chunk of chunks) {
      for (const item of chunk) {
        if (item !== null) out[item.index] = item;
      }
    }
    return out;
  } finally {
    await Promise.allSettled(workers.map((worker) => worker.terminate()));
  }
}

export async function buildTiaGraph(options: BuildGraphOptions): Promise<TiaGraph> {
  const t0 = performance.now();
  const webviewsRoot = path.resolve(options.webviewsRoot);
  const repoRoot = path.resolve(options.repoRoot ?? path.dirname(webviewsRoot));
  const useCache = options.useCache !== false;
  const cachePath = options.cachePath === null ? null : (options.cachePath ?? defaultCachePath(webviewsRoot));
  const aliases = [...loadPathAliases(webviewsRoot), ...(options.aliases ?? [])];

  const fastKey =
    useCache && options.useFastSnapshot !== false && cachePath && options.useGitIndex !== false
      ? computeFastGitKey(webviewsRoot, repoRoot, aliases)
      : null;
  if (fastKey && cachePath) {
    const snap = tryLoadFastSnapshot(fastSnapshotPath(cachePath), fastKey, webviewsRoot, repoRoot, aliases, t0);
    if (snap) return snap;
  }

  const { parseable: discovered, allKnown: knownFiles } = discoverFilesWithHashes(
    webviewsRoot,
    repoRoot,
    options.useGitIndex !== false,
  );

  let cachedEntries: CachePayload["entries"] = {};
  if (useCache && cachePath && existsSync(cachePath)) {
    try {
      const parsed = JSON.parse(readFileSync(cachePath, "utf8")) as CachePayload;
      if (parsed.version === CACHE_VERSION && parsed.entries) {
        cachedEntries = parsed.entries;
      }
    } catch {
      cachedEntries = {};
    }
  }

  let cacheHits = 0;
  let cacheMisses = 0;
  const misses: Array<{ relPath: string; hash: string }> = [];
  const nextCacheEntries: CachePayload["entries"] = {};

  for (const [relPath, hash] of discovered) {
    const hit = cachedEntries[relPath];
    if (hit && hit.hash === hash && hash.length > 0) {
      cacheHits++;
      nextCacheEntries[relPath] = hit;
    } else {
      cacheMisses++;
      misses.push({ relPath, hash });
    }
  }

  const workerCount = resolveTiaWorkerCount(misses.length);
  if (workerCount > 1) {
    const extracted = await extractMissesInWorkers(webviewsRoot, misses, workerCount);
    for (let i = 0; i < misses.length; i += 1) {
      const item = extracted[i];
      if (!item) continue;
      const miss = misses[i]!;
      nextCacheEntries[miss.relPath] = {
        hash: miss.hash,
        bytes: item.bytes,
        tier: item.tier,
        explicitTimeoutSec: item.explicitTimeoutSec,
        untracked: item.untracked,
        rawDeps: item.rawDeps,
      };
    }
  } else {
    const BATCH_SIZE = 128;
    for (let i = 0; i < misses.length; i += BATCH_SIZE) {
      const batch = misses.slice(i, i + BATCH_SIZE);
      const contents = await Promise.all(
        batch.map(async (item) => {
          try {
            const text = await readFile(path.join(webviewsRoot, item.relPath), "utf8");
            return { ...item, text };
          } catch {
            return { ...item, text: null as string | null };
          }
        }),
      );
      for (const item of contents) {
        if (item.text === null) continue;
        const extracted = extractRawDependencies(item.relPath, item.text);
        nextCacheEntries[item.relPath] = {
          hash: item.hash,
          bytes: Buffer.byteLength(item.text, "utf8"),
          tier: extracted.tier,
          explicitTimeoutSec: extracted.explicitTimeoutSec,
          untracked: extracted.untracked,
          rawDeps: extracted.specifiers,
        };
      }
    }
  }

  if (useCache && cachePath && cacheMisses > 0) {
    try {
      mkdirSync(path.dirname(cachePath), { recursive: true });
      writeFileSync(cachePath, JSON.stringify({ version: CACHE_VERSION, entries: nextCacheEntries }), "utf8");
    } catch {
      // Cache write failure is non-fatal.
    }
  }

  const files = new Map<string, FileRecord>();
  const reverseEdges = new Map<string, Set<string>>();
  const reverseValueEdges = new Map<string, Set<string>>();
  const reverseTypeEdges = new Map<string, Set<string>>();
  const tests = new Set<string>();

  for (const [relPath, entry] of Object.entries(nextCacheEntries)) {
    const isTest = isWebviewsTestFile(relPath);
    if (isTest) tests.add(relPath);

    const edges: ImportEdge[] = [];
    const rawSpecifiers: string[] = [];
    for (const dep of entry.rawDeps) {
      rawSpecifiers.push(dep.specifier);
      const target = resolveModulePath(relPath, dep.specifier, knownFiles, aliases);
      if (!target || target === relPath) continue;
      edges.push({ target, kind: dep.kind, specifier: dep.specifier });

      let revAll = reverseEdges.get(target);
      if (!revAll) {
        revAll = new Set<string>();
        reverseEdges.set(target, revAll);
      }
      revAll.add(relPath);

      if (dep.kind === "type") {
        let revType = reverseTypeEdges.get(target);
        if (!revType) {
          revType = new Set<string>();
          reverseTypeEdges.set(target, revType);
        }
        revType.add(relPath);
      } else {
        let revVal = reverseValueEdges.get(target);
        if (!revVal) {
          revVal = new Set<string>();
          reverseValueEdges.set(target, revVal);
        }
        revVal.add(relPath);
      }
    }

    files.set(relPath, {
      relPath,
      hash: entry.hash,
      bytes: entry.bytes,
      isTest,
      tier: entry.tier,
      explicitTimeoutSec: entry.explicitTimeoutSec,
      untracked: entry.untracked,
      edges,
      rawSpecifiers,
    });
  }

  // Forward closure of test/preload.ts (loaded before every test via bunfig.toml).
  const preloadClosure = new Set<string>();
  const preloadRoot = "test/preload.ts";
  if (files.has(preloadRoot)) {
    const queue = [preloadRoot];
    preloadClosure.add(preloadRoot);
    while (queue.length > 0) {
      const cur = queue.pop()!;
      const rec = files.get(cur);
      if (!rec) continue;
      for (const edge of rec.edges) {
        if (!preloadClosure.has(edge.target)) {
          preloadClosure.add(edge.target);
          queue.push(edge.target);
        }
      }
    }
  }

  // Compute strict ambient always-run tests: any test whose transitive forward closure touches an untracked file.
  const alwaysRunTests = new Set<string>();
  const untrackedSources = new Set<string>();
  for (const [relPath, rec] of files) {
    if (rec.untracked) untrackedSources.add(relPath);
  }
  if (untrackedSources.size > 0) {
    const visited = new Set<string>(untrackedSources);
    const queue = [...untrackedSources];
    while (queue.length > 0) {
      const cur = queue.pop()!;
      if (tests.has(cur)) alwaysRunTests.add(cur);
      const parents = reverseEdges.get(cur);
      if (!parents) continue;
      for (const p of parents) {
        if (!visited.has(p)) {
          visited.add(p);
          queue.push(p);
        }
      }
    }
  }

  const built: TiaGraph = {
    webviewsRoot,
    repoRoot,
    files,
    reverseEdges,
    reverseValueEdges,
    reverseTypeEdges,
    tests,
    preloadClosure,
    alwaysRunTests,
    aliases,
    buildMs: +(performance.now() - t0).toFixed(2),
    cacheHits,
    cacheMisses,
  };
  if (fastKey && cachePath) {
    saveFastSnapshot(fastSnapshotPath(cachePath), fastKey, built);
  }
  return built;
}

function normalizeChangedPath(
  filePath: string,
  webviewsPrefix: string,
): { repoRel: string; webviewsRel: string | null } {
  const cleaned = toPosix(filePath).replace(/^\.\//, "");
  if (webviewsPrefix && cleaned.startsWith(webviewsPrefix)) {
    return { repoRel: cleaned, webviewsRel: cleaned.slice(webviewsPrefix.length) };
  }
  if (!webviewsPrefix) {
    return { repoRel: cleaned, webviewsRel: cleaned };
  }
  return { repoRel: cleaned, webviewsRel: null };
}

function escapeRegExp(s: string): string {
  return s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
}

function findDeletedSourceImporters(graph: TiaGraph, deletedWebviewsRel: string): Set<string> | null {
  const parsed = path.posix.parse(deletedWebviewsRel);
  const stem = parsed.name === "index" ? path.posix.basename(parsed.dir) : parsed.name;
  if (stem.length < 4) return null;
  const matchRe = new RegExp(`(?:^|/)${escapeRegExp(stem)}(?:\\.[\\w.]+)?(?:\\?[^"'\\n]*)?$`);
  const importers = new Set<string>();
  for (const [relPath, rec] of graph.files) {
    for (const spec of rec.rawSpecifiers) {
      if (matchRe.test(spec)) {
        importers.add(relPath);
        break;
      }
    }
  }
  return importers;
}

export interface SelectImpactedOptions {
  mode?: TiaMode;
  durations?: Map<string, number>;
  /** Optional early-cutoff map: webviews-relative path -> "skip" | "interface-only" | "full" */
  cutoffHints?: Map<string, "skip" | "interface-only" | "full">;
}

export function selectImpactedTests(
  graph: TiaGraph,
  changedFiles: string[],
  options: SelectImpactedOptions = {},
): Omit<TiaResult, "timingMs" | "cache"> {
  const mode: TiaMode = options.mode ?? "focused";
  const webviewsRelFromRepo = toPosix(path.relative(graph.repoRoot, graph.webviewsRoot));
  const webviewsPrefix = webviewsRelFromRepo && webviewsRelFromRepo !== "." ? `${webviewsRelFromRepo}/` : "";

  const normalized = changedFiles.map((f) => normalizeChangedPath(f, webviewsPrefix));

  // 1. Check global config / runner fallback triggers.
  for (const item of normalized) {
    if (GLOBAL_FALLBACK_REPO_RE.test(item.repoRel)) {
      return {
        mode,
        fullSuite: true,
        fallbackReason: `${item.repoRel} is a global test runner or toolchain config`,
        changedFiles,
        totalTests: graph.tests.size,
        impacted: buildAllTestsList(graph, `${item.repoRel} (full-suite fallback)`),
        ambientAddedCount: 0,
      };
    }
    if (item.webviewsRel) {
      if (GLOBAL_FALLBACK_WEBVIEWS_RE.test(item.webviewsRel) || graph.preloadClosure.has(item.webviewsRel)) {
        return {
          mode,
          fullSuite: true,
          fallbackReason: `${item.repoRel} affects all webviews tests (config/preload input)`,
          changedFiles,
          totalTests: graph.tests.size,
          impacted: buildAllTestsList(graph, `${item.repoRel} (full-suite fallback)`),
          ambientAddedCount: 0,
        };
      }
    }
  }

  // 2. Reverse-BFS transitive closure from every changed file.
  const distances = new Map<string, number>();
  const reasons = new Map<string, Set<string>>();

  const recordTest = (testPath: string, dist: number, reason: string) => {
    const prev = distances.get(testPath);
    if (prev === undefined || dist < prev) {
      distances.set(testPath, dist);
    }
    let set = reasons.get(testPath);
    if (!set) {
      set = new Set<string>();
      reasons.set(testPath, set);
    }
    set.add(reason);
  };

  const propagateFrom = (startNode: string, startDist: number, originLabel: string, valueOnlyFirstHop: boolean) => {
    const seen = new Map<string, number>([[startNode, startDist]]);
    const queue: Array<{ node: string; dist: number; firstHop: boolean }> = [
      { node: startNode, dist: startDist, firstHop: true },
    ];
    let head = 0;
    while (head < queue.length) {
      const { node, dist, firstHop } = queue[head++]!;
      if (graph.tests.has(node)) {
        recordTest(node, dist, originLabel);
      }
      const parents = firstHop && valueOnlyFirstHop ? graph.reverseValueEdges.get(node) : graph.reverseEdges.get(node);
      if (!parents) continue;
      for (const parent of parents) {
        const nextDist = dist + 1;
        const prevDist = seen.get(parent);
        if (prevDist === undefined || nextDist < prevDist) {
          seen.set(parent, nextDist);
          queue.push({ node: parent, dist: nextDist, firstHop: false });
        }
      }
    }
  };

  for (const item of normalized) {
    if (item.webviewsRel) {
      const rel = item.webviewsRel;
      const hint = options.cutoffHints?.get(rel);
      if (hint === "skip") {
        continue;
      }

      if (isWebviewsTestFile(rel)) {
        if (graph.tests.has(rel)) {
          recordTest(rel, 0, `${rel} (changed test)`);
        }
        // Deleted test file cannot run; nothing to add.
        continue;
      }

      const existsInGraph = graph.files.has(rel);
      if (!existsInGraph) {
        const ext = path.posix.extname(rel);
        const onDisk = existsSync(path.join(graph.webviewsRoot, rel));
        if (!onDisk && CODE_EXTENSIONS.includes(ext as (typeof CODE_EXTENSIONS)[number])) {
          const deletedImporters = findDeletedSourceImporters(graph, rel);
          if (deletedImporters === null) {
            return {
              mode,
              fullSuite: true,
              fallbackReason: `${item.repoRel} was deleted with a short/ambiguous module name`,
              changedFiles,
              totalTests: graph.tests.size,
              impacted: buildAllTestsList(graph, `${item.repoRel} (deleted source fallback)`),
              ambientAddedCount: 0,
            };
          }
          for (const imp of deletedImporters) {
            propagateFrom(imp, 1, `${rel} (deleted source -> ${imp})`, false);
          }
          continue;
        }
        // Non-code asset inside webviews/ (e.g. .md, .png, .svg) that may be imported with ?raw/?url or referenced directly.
        if (graph.reverseEdges.has(rel)) {
          propagateFrom(rel, 0, rel, false);
        }
        continue;
      }

      // If interfaceHash is unchanged ("interface-only" hint), skip type-only importers on the first hop!
      propagateFrom(rel, 0, rel, hint === "interface-only");
    } else if (!item.repoRel.endsWith(".md")) {
      // File outside webviews/ (e.g. schemas/, Resources/): check if any webviews code file references its path.
      const baseName = path.posix.basename(item.repoRel);
      const keys = baseName.length >= 10 ? [item.repoRel, baseName] : [item.repoRel];
      for (const [relPath, rec] of graph.files) {
        if (!CODE_EXTENSIONS.includes(path.posix.extname(relPath) as (typeof CODE_EXTENSIONS)[number])) continue;
        // Fast check against raw specifiers first.
        if (rec.rawSpecifiers.some((s) => keys.some((k) => s.includes(k)))) {
          propagateFrom(relPath, 1, `${item.repoRel} (referenced by ${relPath})`, false);
        }
      }
    }
  }

  let ambientAddedCount = 0;
  if (mode === "strict" && normalized.some((n) => n.webviewsRel !== null)) {
    for (const testPath of graph.alwaysRunTests) {
      if (!distances.has(testPath)) {
        ambientAddedCount++;
        recordTest(testPath, 999, "ambient-fs/browser/vite-read (strict mode)");
      }
    }
  }

  const impacted: ImpactedTest[] = [];
  for (const [testPath, distance] of distances) {
    const rec = graph.files.get(testPath);
    if (!rec) continue;
    impacted.push({
      testPath,
      distance,
      reasons: [...(reasons.get(testPath) ?? [])].sort(),
      tier: rec.tier,
      bytes: rec.bytes,
      estimatedMs: 0,
    });
  }

  return {
    mode,
    fullSuite: false,
    fallbackReason: "",
    changedFiles,
    totalTests: graph.tests.size,
    impacted,
    ambientAddedCount,
  };
}

function buildAllTestsList(graph: TiaGraph, reason: string): ImpactedTest[] {
  const out: ImpactedTest[] = [];
  for (const testPath of graph.tests) {
    const rec = graph.files.get(testPath);
    if (!rec) continue;
    out.push({
      testPath,
      distance: 1,
      reasons: [reason],
      tier: rec.tier,
      bytes: rec.bytes,
      estimatedMs: 0,
    });
  }
  return out;
}
