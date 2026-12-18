// The webviews dev server: `bun run dev` (vite.config.ts) serves every surface from one port in a
// plain browser, with hot reload. Every plugin is `apply: "serve"`, so `vp build` never sees it.
//   /                 index of the surfaces
//   /diff/            diff viewer (`cmux diff`) against the real cmux-diff-sidecar
//   /markdown?file=   markdown editor (markdown-page.html, src/pages/markdown) on a repo file
//   /markdown/viewer?file=  classic viewer shell (Resources/markdown-viewer/shell.html)
//   /editor?file=     code editor (editor-page.html, src/pages/editor) on any home-folder file
//   /agent-pane/      agent pane (src/agent-session/acpmux/index.html);
//                     POST /__dev-host/read answers its git and file-search reads (agentGitHost.ts)
//   /history/ /apps/ /settings/ ...  React pages (src/pages/<page>/main.tsx); `?mock` uses the in-memory provider
//   /gallery/         components and pages in named fixture states (src/gallery, galleryHost.ts)
// scripts/agent-pane/dev-slot.sh runs one per slot next to a standalone acpmux daemon.
//
// `/diff/?pick` and `/markdown?pick` show the empty states (src/viewer-empty). Their recents live
// in a JSON file in CMUX_WEBVIEWS_DEV_STATE_DIR (the slot's folder under dev-slot.sh).
//
// Env: CMUX_WEBVIEWS_DEV_PORT (4200). Diff: CMUX_DIFF_SIDECAR (else newest in a built app),
// CMUX_DIFF_DEV_CMUX, CMUX_DIFF_DEV_REPO, CMUX_DIFF_DEV_BASE (HEAD~5). Markdown:
// CMUX_MARKDOWN_DEV_ROOT (writable), CMUX_MARKDOWN_DEV_READONLY_ROOTS (colon-separated),
// CMUX_MARKDOWN_DEV_FILE.
import { execFileSync, spawn } from "node:child_process";
import { createHmac, randomBytes } from "node:crypto";
import fs from "node:fs";
import type { ServerResponse } from "node:http";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import type { Plugin, ViteDevServer } from "vite-plus";
import {
  dependencyCacheName,
  isDependencyCacheRequest,
  isLoopbackHost,
  payloadFor,
  readBody,
  resolveResource,
  rpcRequestStatus,
} from "./diffHost";
import { AgentReadError, agentRead, slotFolder } from "./agentGitHost";
import { diffLanguagesDirectory, readDiffLanguagePack } from "./diffLanguages";
import { fastSaveWatch } from "./fastSaveWatch";
import {
  ListingRefused,
  allowedPath,
  defaultBranchBase,
  devRecents,
  devStateDirectory,
  gitTopLevel,
  listPickerDirectory,
  pickerLocations,
  sourceKind,
  sourceQuery,
  withBranch,
} from "./viewerEmptyHost";
import {
  EDITOR_MAX_BYTES,
  EditorRefused,
  editorFiles,
  editorPreferences,
  readEditorFile,
  readEditorLook,
  saveEditorFile,
} from "./editorHost";
import {
  PAGE_LIBS,
  SHELL_LIBS,
  SHELL_PLACEHOLDERS,
  fillShell,
  markdownAsset,
  markdownFiles,
  cmuxConfigFile,
  isMarkdownPath,
  readMarkdown,
  readMarkdownLook,
  saveMarkdown,
  splitStyles,
} from "./markdownHost";
import { galleryHost, galleryModules } from "./galleryHost";
import { perfLintOnSave } from "./perfLint";
import { refreshNow } from "./refreshNow";
import { deferDirRescan } from "./deferDirRescan";
import { tailwindOnNewClasses } from "./tailwindOnNewClasses";
import { hotSwapTiming } from "./hotSwapTiming";
import { devEntrySrc } from "./devEntrySrc";
import { liveRecoveryScript } from "./liveRecovery";
import { viteCacheDir } from "./viteCacheDir.mjs";

const webviewsRoot = path.resolve(fileURLToPath(new URL("..", import.meta.url)));
const repoRoot = path.join(webviewsRoot, "..");

export const DEV_SERVER_PORT = Number(process.env.CMUX_WEBVIEWS_DEV_PORT) || 4200;

/// All dev-server plugins, for vite.config.ts.
export function cmuxDevServer(): Plugin[] {
  return [
    fastSaveWatch(),
    devServerToken(),
    appHostServer(),
    devServerShell(),
    perfBudgetsDevEntry(),
    liveRecoveryDevEntry(),
    directStylesheets(),
    agentPaneHost(),
    pagesHost(),
    viewerEmptyHost(),
    diffHost(),
    diffWorkerEntry(),
    markdownHost(),
    editorHost(),
    galleryHost(),
    { ...galleryModules(), apply: "serve" },
    tailwindOnNewClasses(),
    refreshNow(),
    deferDirRescan(),
    perfLintOnSave(),
    hotSwapTiming(),
  ];
}

/// Injects the runtime perf budgets (src/devkit/perfBudgets.ts) as the first script of every served
/// HTML page, warning in the console under `cmux live`. `CMUX_PERF_BUDGETS=off` omits them (see
/// perfBudgets.dev.ts).
export function perfBudgetsDevEntry(): Plugin {
  const entry = path.join(webviewsRoot, "src/devkit/perfBudgets.dev.ts");
  let src = "/src/devkit/perfBudgets.dev.ts";
  return {
    name: "cmux-dev-perf-budgets",
    apply: "serve",
    configResolved(config) {
      src = devEntrySrc(config, entry);
    },
    transformIndexHtml() {
      if (process.env.CMUX_PERF_BUDGETS === "off") return [];
      return [{ tag: "script", attrs: { type: "module", src }, injectTo: "head-prepend" }];
    },
  };
}

/// cmux Live's guard on every served page (dev-server/liveRecovery.ts): inline first, so a page whose
/// modules stop loading shows a note and reloads instead of staying blank; then
/// src/devkit/liveNote.dev.ts shows a note while the HMR socket is down.
export function liveRecoveryDevEntry(): Plugin {
  const entry = path.join(webviewsRoot, "src/devkit/liveNote.dev.ts");
  let src = "/src/devkit/liveNote.dev.ts";
  return {
    name: "cmux-dev-live-recovery",
    apply: "serve",
    configResolved(config) {
      src = devEntrySrc(config, entry);
    },
    transformIndexHtml() {
      return [
        { tag: "script", children: liveRecoveryScript, injectTo: "head-prepend" },
        { tag: "script", attrs: { type: "module", src }, injectTo: "head" },
      ];
    },
  };
}

/// Requests a page's `<link rel="stylesheet">` with `?direct`. Vite serves a `.css` path as CSS only
/// when the request accepts `text/css`; the app fetches without that `Accept` (PageDevServer.request),
/// so Settings' styles.css came back as JavaScript and was refused.
export function directStylesheets(): Plugin {
  return {
    name: "cmux-dev-direct-stylesheets",
    apply: "serve",
    transformIndexHtml: {
      order: "post",
      handler: (html) => html.replace(/<link\b[^>]*>/gi, directStylesheetLink),
    },
  };
}

export function directStylesheetLink(tag: string): string {
  if (!/\brel=["']?stylesheet\b/i.test(tag)) return tag;
  return tag.replace(/(\bhref=["'])([^"'?#]+\.css)(["'])/i, "$1$2?direct$3");
}

/// How this server proves to a cmux app it is the user's (PageDevServer.token in CmuxNextPages):
/// `web-dev.json` (0600, written by scripts/cmux-next/web-overlay.sh) holds a `token`. The app sends
/// a random nonce per request and loads only answers whose proof header is HMAC-SHA256(token, nonce),
/// so the token never crosses the wire and a process squatting a stopped server's port serves nothing.
/// CMUX_WEB_DEV_TOKEN wins over the file (tunnelled servers). Read per request, so a late token counts.
export const DEV_NONCE_HEADER = "x-cmux-dev-nonce";
export const DEV_PROOF_HEADER = "X-Cmux-Dev-Proof";

export function devServerProof(token: string, nonce: string): string {
  return createHmac("sha256", token).update(nonce).digest("hex");
}

export function devServerTokenFrom(
  env: NodeJS.ProcessEnv,
  read: (file: string) => string | undefined,
): string | undefined {
  const fromEnv = env.CMUX_WEB_DEV_TOKEN?.trim();
  if (fromEnv) return fromEnv;
  const config = env.CMUX_NEXT_CONFIG_FILE ?? path.join(os.homedir(), ".config", "cmux-next", "cmux-next.json");
  const raw = read(path.join(path.dirname(config), "web-dev.json"));
  if (!raw) return undefined;
  try {
    const token = (JSON.parse(raw) as { token?: unknown }).token;
    return typeof token === "string" && token.length > 0 ? token : undefined;
  } catch {
    return undefined;
  }
}

function devServerToken(): Plugin {
  const read = (file: string) => {
    try {
      return fs.readFileSync(file, "utf8");
    } catch {
      return undefined;
    }
  };
  return {
    name: "cmux-dev-server-token",
    apply: "serve",
    // Runs before every other middleware: the agent pane host is `enforce: "pre"` too, and without this
    // its /agent-pane/ answer left before the proof.
    enforce: "pre",
    configureServer(server) {
      server.middlewares.use((request, response, next) => {
        const nonce = request.headers[DEV_NONCE_HEADER];
        if (typeof nonce === "string" && nonce.length > 0 && nonce.length <= 128) {
          const token = devServerTokenFrom(process.env, read);
          if (token) response.setHeader(DEV_PROOF_HEADER, devServerProof(token, nonce));
        }
        next();
      });
      // After Vite's middleware: its SPA fallback answered a missing file with the root index.html (diff
      // viewer) and a 200. cmux falls back to the overlay or bundled copy only on a 4xx, so a bundled
      // chunk, stylesheet or JSON became HTML and the page went blank. cmux (nonce sent) gets a 404; a
      // browser keeps the fallback (the guest page's routes).
      return () => {
        server.middlewares.use((request, response, next) => {
          const asked = new URL(request.originalUrl ?? "/", "http://localhost").pathname;
          const fellBack = request.url === "/index.html" && asked !== "/" && asked !== "/index.html";
          if (fellBack && request.headers[DEV_NONCE_HEADER]) return send(response, 404, "text/plain", "");
          next();
        });
      };
    },
  };
}

/// worker-pool.ts spawns `./diff-worker.mjs` beside itself, which the build emits; in dev that sibling
/// is the TypeScript entry. Needed by every dev server that draws a diff, the live gallery
/// (vite.config.gallery-dev.ts) too. Plugin middleware runs before Vite strips the base, so the path
/// carries it.
export function diffWorkerEntry(): Plugin {
  return {
    name: "cmux-dev-diff-worker",
    apply: "serve",
    configureServer(server) {
      const worker = `${server.config.base}src/diff-worker.mjs`;
      server.middlewares.use((request, _response, next) => {
        const url = new URL(request.url ?? "/", "http://localhost");
        if (url.pathname === worker) request.url = `${server.config.base}src/diff-worker.ts${url.search}`;
        next();
      });
    },
  };
}

/// Lets a running cmux-next load its pages and agent pane from this server (`web-dev.json`,
/// WebDevOverride.swift): each page keeps its `cmux-page://` or `cmux-agent://pane` origin while the
/// app fetches files here, so the Vite client needs the HMR socket address, and Settings imports its
/// schema from schemas/settings above webviews/. Only fixed-port servers (`bun run dev`, dev-slot.sh,
/// fastloop, `bun run dev:pages`) set these; a test server on port 0 keeps Vite's defaults.
function appHostServer(): Plugin {
  return {
    name: "cmux-dev-app-host",
    apply: "serve",
    config(config) {
      const port = config.server?.port;
      if (typeof port !== "number" || port === 0) return;
      // A proxy in front of this server (scripts/ci/projection_check.py) names its own port, so the
      // socket goes through it: the page's CSP allows only the server the app fetches from.
      const clientPort = Number(process.env.CMUX_WEBVIEWS_HMR_CLIENT_PORT) || port;
      return {
        server: {
          // Vite 8 builds the client's socket address from `server.ws` (`server.hmr.host` and `clientPort`
          // are deprecated). `vp dev` passes an empty `ws`, so config values win key by key.
          ws:
            config.server?.ws === false
              ? false
              : { protocol: "ws", host: "127.0.0.1", clientPort, ...config.server?.ws },
          fs: config.server?.fs?.allow
            ? undefined
            : {
                allow: [webviewsRoot, path.join(webviewsRoot, "..", "schemas/settings")],
              },
        },
      };
    },
  };
}

let recentsStore: ReturnType<typeof devRecents> | undefined;

/// This server's recent repositories and markdown files (one file in its state folder).
function viewerRecents(port: number) {
  recentsStore ??= devRecents(devStateDirectory(port));
  return recentsStore;
}

/// Folders the fallback picker may list and the empty states may open: the user's home.
const viewerRoots = () => [fs.realpathSync(os.homedir())];

function send(response: ServerResponse, status: number, type: string, body: string): void {
  response.statusCode = status;
  response.setHeader("Content-Type", type);
  response.setHeader("Cache-Control", "no-store");
  response.end(body);
}

function redirect(response: ServerResponse, location: string): void {
  response.statusCode = 302;
  response.setHeader("Location", location);
  response.end();
}

function errorText(error: unknown): string {
  return error instanceof Error ? (error.stack ?? error.message) : String(error);
}

const indexPage = `<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>cmux webviews (dev)</title>
<script>
  // A cmux-next pointed at this server's root (CMUX_NEXT_AGENT_PANE_DEV_URL) wants the pane.
  if (window.webkit?.messageHandlers?.agentSession) location.replace("/agent-pane/" + location.search + location.hash);
</script>
<style>body{font:14px -apple-system,system-ui,sans-serif;margin:32px;line-height:1.6}code{font-size:12px}</style>
</head><body>
<h1>cmux webviews (dev)</h1>
<ul>
<li><a href="/diff/">/diff/</a>: diff viewer, <code>?source=branch&amp;base=HEAD~5</code>, <code>?source=unstaged|staged</code>, <code>&amp;layout=unified</code></li>
<li><a href="/diff/?pick">/diff/?pick</a>: the diff viewer's empty state (recent repositories, folder picker, drop)</li>
<li><a href="/markdown">/markdown</a>: markdown editor, <code>?file=&lt;path&gt;</code>; <a href="/markdown?pick">/markdown?pick</a>: its empty state; <a href="/markdown/viewer">/markdown/viewer</a>: the classic viewer shell</li>
<li><a href="/editor">/editor</a>: code editor (Monaco), <code>?file=&lt;absolute path&gt;</code>; <a href="/editor?pick">/editor?pick</a>: its empty state</li>
<li><a href="/history/?mock">/history/?mock</a>: History page against the in-page mock provider</li>
<li><a href="/stash/?mock">/stash/?mock</a>: Stashed Tabs page against the in-page mock provider</li>
<li><a href="/apps/?mock">/apps/?mock</a>: App Store page against the in-page mock provider (<code>#/discover?layout=list|split</code>, <code>#/installed</code>)</li>
<li><a href="/cloud/?mock">/cloud/?mock</a>: Cloud page against the in-page mock provider (<code>&amp;layout=cards</code> for the cards layout)</li>
<li><a href="/keybindings/?mock">/keybindings/?mock</a>: Keyboard Shortcuts page against the in-page mock provider</li>
<li><a href="/debug-settings/?mock">/debug-settings/?mock</a>: Debug Settings page against the in-page mock tunables</li>
<li><a href="/gallery/">/gallery/</a>: every component and page in named fixture states, with locale, theme, font, scale and width controls</li>
<li><a href="/agent-pane/?mock">/agent-pane/?mock</a>: agent pane against the in-page mock daemon (<code>dev-slot.sh</code> prints a real-daemon URL)</li>
</ul>
</body></html>`;

// The gallery's registry globs every *.gallery file, so scanning these keeps a stage (and browser
// tests like text-field-focus) from waiting on a late re-optimize (cx-c332z). The gallery's own
// server (vite.config.gallery-dev.ts) scans them too.
// Monaco stays unbundled: pages/editor/view.ts imports its API by relative path, and a pre-bundled
// copy would be a second Monaco.
export const galleryOptimizeDeps = {
  entries: ["src/gallery/index.html", "src/gallery/frame.html", "src/gallery/mock-app.html"],
  exclude: ["monaco-editor"],
};

const devEntries = [
  "src/diff/dev.ts",
  "src/diff-worker.ts",
  "src/agent-session/acpmux/dev.tsx",
  "src/markdown-viewer/devHost.ts",
  "src/pages/markdown/devBridge.ts",
  "src/pages/markdown/main.tsx",
  "src/pages/editor/devBridge.ts",
  "src/pages/editor/main.tsx",
  "src/pages/editor/view.ts",
  // React pages (pagesHost), which the app opens first after `cmux live start`.
  "src/pages/*/main.tsx",
  ...galleryOptimizeDeps.entries,
];

/// Imports the first scan cannot follow, served as they are: vite.config.ts's `cmux:pierre-filetypes`
/// alias (a node_modules file with a query, which `include` refuses; the file imports nothing).
export const devExcludes = ["cmux:pierre-filetypes"];

/// The index page, dev React and the dependency cache.
function devServerShell(): Plugin {
  return {
    name: "cmux-dev-server",
    apply: "serve",
    config(config) {
      // vite.config.ts pins NODE_ENV to production for the bundle; dev keeps React's development build,
      // which Fast Refresh needs.
      if (config.define) delete config.define["process.env.NODE_ENV"];
      return {
        // One dependency cache per server. Sharing one with another server on the same node_modules
        // (vite.config.acpmux-pane.mjs, another slot) re-optimizes under it and open pages fail to load
        // modules mid-load. The test runner names its own (CMUX_VITE_CACHE_DIR), a copy of a warm one.
        // Long-lived local workbenches can too; they need the revalidation below.
        cacheDir: viteCacheDir ?? `node_modules/${dependencyCacheName(config.server?.port ?? DEV_SERVER_PORT)}`,
        // Every surface's entry, so the first scan finds all dependencies instead of triggering an
        // optimizer reload.
        // Without `devExcludes` the first page to import the editor's Pierre map re-optimized mid-load
        // and Vite reloaded every open page, chats included, onto a server still cold.
        optimizeDeps: { entries: devEntries, exclude: [...galleryOptimizeDeps.exclude, ...devExcludes] },
        // A path this server lacks is a 404, never the index page: the app asks for a page's bundled file
        // names (`assets/x-hash.js`) and uses its own copy only on a miss, so an HTML 200 ran as a script
        // and blanked the page. Only servers rooted at webviews/; single-page apps (guest page, Chief web)
        // keep client routes.
        ...(config.root === undefined || path.resolve(config.root) === webviewsRoot ? { appType: "mpa" as const } : {}),
      };
    },
    configureServer(server) {
      revalidateDependencyCache(server);
      server.middlewares.use((request, response, next) => {
        const pathname = new URL(request.url ?? "/", "http://localhost").pathname;
        if (pathname === "/" || pathname === "/index.html") return send(response, 200, "text/html", indexPage);
        next();
      });
    },
  };
}

// Long-lived WebViews must revalidate optimized dependency graphs after Vite rebuilds them.
function revalidateDependencyCache(server: ViteDevServer): void {
  server.middlewares.use((request, response, next) => {
    const pathname = new URL(request.url ?? "/", "http://localhost").pathname;
    if (isDependencyCacheRequest(pathname, server.config.cacheDir, server.config.root)) {
      const setHeader = response.setHeader.bind(response);
      response.setHeader = (name, value) =>
        setHeader(name, name.toLowerCase() === "cache-control" ? "no-cache" : value);
    }
    next();
  });
}

/// /agent-pane/<page>.html serves src/agent-session/acpmux/<page>.html (index.html for the
/// directory), a second HTML entry. The page runs the fragment handshake (devHost.ts) in Swift's
/// place. Mirrors vite.config.acpmux-pane.mjs, which still serves the pane alone at its root.
export function agentPaneHost(): Plugin {
  const paneDir = path.join(webviewsRoot, "src/agent-session/acpmux");
  const paneURL = "/src/agent-session/acpmux";
  const sharedStyles = path.join(webviewsRoot, "src/agent-session/shared/styles.css");
  // The bundle drops the shared stylesheet's Tailwind @import. The pane imports it as a `.pcss` id,
  // which Tailwind's plugin skips and Vite serves as CSS with hot reload.
  const paneStyles = `${sharedStyles}.agent-pane.pcss`;
  return {
    name: "cmux-dev-agent-pane",
    apply: "serve",
    enforce: "pre",
    resolveId(source, importer) {
      // Hot updates re-request the module with `?t=`, which the id keeps.
      const [bare, query] = source.split("?", 2);
      if (bare === paneStyles || bare === `/${path.relative(webviewsRoot, paneStyles)}`) {
        return query ? `${paneStyles}?${query}` : paneStyles;
      }
      if (!importer?.startsWith(`${paneDir}/`) || !source.endsWith("shared/styles.css")) return null;
      return path.resolve(path.dirname(importer.split("?")[0]), source) === sharedStyles ? paneStyles : null;
    },
    load(id) {
      return id.split("?")[0] === paneStyles ? fs.readFileSync(sharedStyles, "utf8") : null;
    },
    transform(code, id) {
      if (id.split("?")[0] !== paneStyles) return null;
      return { code: code.replace(/^@import .*$/gm, ""), map: null };
    },
    handleHotUpdate({ file, server, modules }) {
      // The `.pcss` module has no file; saving the real stylesheet updates it.
      const paneModule = file === sharedStyles ? server.moduleGraph.getModuleById(paneStyles) : undefined;
      return paneModule ? [...modules, paneModule] : undefined;
    },
    configureServer(server) {
      if (server.config.root === paneDir) revalidateDependencyCache(server);
      // The pane's reads (dev-host/host.ts): git.status, git.diff, git.checkpoint.diff and file.search,
      // read only, confined to the slot's folder (agentGitHost.ts).
      server.middlewares.use(async (request, response, next) => {
        if (request.url !== "/__dev-host/read") return next();
        const refused = rpcRequestStatus(request, server.config.server.port ?? DEV_SERVER_PORT);
        if (refused) return send(response, refused, "text/plain", "");
        let reply: unknown;
        try {
          const { method, params } = JSON.parse((await readBody(request)).toString("utf8")) as {
            method?: unknown;
            params?: Record<string, unknown>;
          };
          reply = { ok: true, value: await agentRead(String(method ?? ""), params ?? {}, slotFolder()) };
        } catch (error) {
          const failure = error instanceof AgentReadError ? error : undefined;
          const message = error instanceof Error ? error.message : String(error);
          reply = {
            ok: false,
            error: {
              code: failure?.code ?? "operation.failed",
              message,
              userMessage: message,
              ...(failure?.details ? { details: failure.details } : {}),
              origin: "session_host",
            },
          };
        }
        send(response, 200, "application/json", JSON.stringify(reply));
      });
      server.middlewares.use(async (request, response, next) => {
        const url = new URL(request.url ?? "/", "http://localhost");
        if (url.pathname === "/agent-pane") return redirect(response, `/agent-pane/${url.search}`);
        const page = url.pathname.match(/^\/agent-pane\/([A-Za-z0-9-]*\.html)?$/);
        if (!page) return next();
        const name = page[1] ?? "index.html";
        let html: string;
        try {
          html = fs.readFileSync(path.join(paneDir, name), "utf8");
        } catch {
          return send(response, 404, "text/plain", "no such agent pane page");
        }
        try {
          // Relative script sources resolve against the pane directory, not /agent-pane/.
          html = html.replace(/(\bsrc=")\.\//g, `$1${paneURL}/`);
          html = await server.transformIndexHtml(`${paneURL}/${name}`, html, request.originalUrl);
          send(response, 200, "text/html; charset=utf-8", html);
        } catch (error) {
          next(error);
        }
      });
    },
  };
}

/// /<page>/ serves the React page in src/pages/<page>/ (plans/cmux-next/react-pages.md): every folder
/// with a main.tsx, so no list here (PageDevServerTests keeps the app's list equal). A viewer with its
/// own <page>-page.html (diff, editor, markdown) keeps its routes. Uses the page's index.html, else
/// the shell build-pages-web.sh uses. The page boots the app bridge, or the mock provider with `?mock`.
function isDevPage(page: string): boolean {
  return (
    fs.existsSync(path.join(webviewsRoot, "src/pages", page, "main.tsx")) &&
    !fs.existsSync(path.join(webviewsRoot, `${page}-page.html`))
  );
}

function devPageHTML(page: string): string {
  const own = path.join(webviewsRoot, "src/pages", page, "index.html");
  if (fs.existsSync(own)) return fs.readFileSync(own, "utf8");
  return `<!doctype html>
<html lang="en" data-cmux-page="${page}">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
  </head>
  <body>
    <main id="root"></main>
    <script type="module" src="./main.tsx"></script>
  </body>
</html>
`;
}

function pagesHost(): Plugin {
  return {
    name: "cmux-dev-pages",
    apply: "serve",
    configureServer(server) {
      server.middlewares.use(async (request, response, next) => {
        const url = new URL(request.url ?? "/", "http://localhost");
        const match = url.pathname.match(/^\/([a-z-]+)\/?$/);
        const page = match?.[1];
        if (!page || !isDevPage(page)) return next();
        if (!url.pathname.endsWith("/")) return redirect(response, `/${page}/${url.search}`);
        const pageURL = `/src/pages/${page}`;
        try {
          let html = devPageHTML(page);
          html = html.replace(/(\b(?:src|href)=")\.\//g, `$1${pageURL}/`);
          html = await server.transformIndexHtml(`${pageURL}/index.html`, html, request.originalUrl);
          send(response, 200, "text/html; charset=utf-8", html);
        } catch (error) {
          next(error);
        }
      });
    },
  };
}

function subdirs(parent: string, pattern: RegExp, suffix: string): string[] {
  try {
    return fs
      .readdirSync(parent)
      .filter((entry) => pattern.test(entry))
      .map((entry) => path.join(parent, entry, suffix));
  } catch {
    return [];
  }
}

/// The newest `name` in a built app (/tmp/panedev-*-app/*.app or a tagged DerivedData build).
function newestAppBinary(name: string): string | undefined {
  const appDirs = [
    ...subdirs("/tmp", /^panedev-.*-app$/, ""),
    ...subdirs(path.join(os.homedir(), "Library/Developer/Xcode/DerivedData"), /^cmux-/, "Build/Products/Debug"),
  ];
  let best: { path: string; mtime: number } | undefined;
  for (const dir of appDirs) {
    for (const bin of subdirs(dir, /\.app$/, "Contents/Resources/bin")) {
      const candidate = path.join(bin, name);
      try {
        const mtime = fs.statSync(candidate).mtimeMs;
        if (!best || mtime > best.mtime) best = { path: candidate, mtime };
      } catch {}
    }
  }
  return best?.path;
}

/// POST /__cmux-viewer/op: dev host of the empty states. `cmux.picker.list` lists one folder (home
/// only), `cmux.picker.locations` its Locations; `cmux.diff.recents` and `cmux.markdown.recents`
/// answer the recents file. Open ops live with their page hosts.
function viewerEmptyHost(): Plugin {
  return {
    name: "cmux-dev-viewer-empty",
    apply: "serve",
    configureServer(server) {
      const port = () => server.config.server.port ?? DEV_SERVER_PORT;
      server.middlewares.use(async (request, response, next) => {
        const url = new URL(request.url ?? "/", "http://localhost");
        if (url.pathname !== "/__cmux-viewer/op") return next();
        const refused = rpcRequestStatus(request, port());
        if (refused) return send(response, refused, "text/plain", "");
        const reply = (status: number, body: unknown) =>
          send(response, status, "application/json", JSON.stringify(body));
        try {
          const { op, params = {} } = JSON.parse((await readBody(request)).toString("utf8")) as {
            op?: string;
            params?: Record<string, unknown>;
          };
          const home = fs.realpathSync(os.homedir());
          if (op === "cmux.picker.list") {
            const listing = listPickerDirectory(typeof params.path === "string" ? params.path : null, {
              roots: viewerRoots(),
              home,
              mode: params.mode === "file" || params.mode === "anyFile" ? params.mode : "folder",
              hidden: params.hidden === true,
            });
            return reply(200, listing);
          }
          if (op === "cmux.picker.locations") {
            // The workspace is this checkout; `CMUX_DEV_PICKER_PINNED` (":"-separated, `~/` allowed) stands in
            // for the `picker.pinned` setting.
            const workspace = gitTopLevel(process.cwd());
            const pinned = (process.env.CMUX_DEV_PICKER_PINNED ?? "").split(":").filter(Boolean);
            return reply(200, pickerLocations({ home, workspace: workspace ? [workspace] : [], pinned }));
          }
          if (op === "cmux.diff.recents") {
            return reply(200, { home, items: viewerRecents(port()).list("diff").map(withBranch) });
          }
          if (op === "cmux.markdown.recents") {
            return reply(200, { home, items: viewerRecents(port()).list("markdown") });
          }
          if (op === "cmux.editor.recents") {
            return reply(200, { home, items: viewerRecents(port()).list("editor") });
          }
          return reply(404, { code: "cmux.protocol.unknown_op", message: String(op) });
        } catch (error) {
          if (error instanceof ListingRefused)
            return reply(403, { code: "cmux.picker.refused", message: error.message });
          server.config.logger.error(`cmux viewer dev: ${errorText(error)}`);
          return reply(500, { code: "cmux.page.failed", message: String(error) });
        }
      });
    },
  };
}

type SidecarHost = {
  sidecar: string;
  cmux: string;
  root: string;
  token: string;
  protocolVersion: number;
  capabilities: string[];
};

/// The diff viewer: /diff/ is index.html with src/diff/dev.ts as entry. The server plays two app
/// roles: the `cmuxDiff` WebKit handler (POST /__cmux-diff/rpc pipes a DiffRequest into
/// `cmux-diff-sidecar rpc`) and the `cmux-diff-viewer://` scheme (manifest-listed patches under
/// /__cmux-diff/resource/<token>/<path>). Like the CLI, it writes `.branch-session-dev.json`
/// authorizing one repo for a fresh token.
function diffHost(): Plugin {
  const diffSurface = path.join(webviewsRoot, "src/surfaces/diffSurface.tsx");
  const repo = fs.realpathSync(process.env.CMUX_DIFF_DEV_REPO || repoRoot);
  const defaultBase = process.env.CMUX_DIFF_DEV_BASE || "HEAD~5";
  const inlineStylesStub = "\0cmux-diff-dev-inline-styles";
  let host: SidecarHost | undefined;
  let cleanup = () => {};
  // Repos the dev token authorizes: this one, plus each the empty state opened.
  const allowedRepos = new Set([repo]);
  const writeSession = (active: { root: string; token: string }) =>
    fs.writeFileSync(
      path.join(active.root, ".branch-session-dev.json"),
      JSON.stringify({ token: active.token, groupID: "dev", allowedRepoRoots: [...allowedRepos] }),
      { mode: 0o600 },
    );
  const allowRepo = (top: string) => {
    if (allowedRepos.has(top)) return;
    allowedRepos.add(top);
    if (host) writeSession(host);
  };
  /// The repo of a `?repo=` request: a git top level inside the home folder.
  const requestedRepo = (value: string | null): string | undefined => {
    if (!value) return repo;
    const top = gitTopLevel(value);
    if (!top || !allowedPath(top, viewerRoots())) return undefined;
    allowRepo(top);
    return top;
  };

  // Started on the first diff request so other surfaces run without a sidecar.
  function sidecarHost(): SidecarHost {
    if (host) return host;
    const sidecar = process.env.CMUX_DIFF_SIDECAR || newestAppBinary("cmux-diff-sidecar");
    if (!sidecar) throw new Error("no cmux-diff-sidecar: set CMUX_DIFF_SIDECAR or build a tagged app");
    // Only branch-picker requests (branchList, unset base) shell out to cmux; git does the rest.
    const cmux = process.env.CMUX_DIFF_DEV_CMUX || path.join(path.dirname(sidecar), "cmux");
    const handshake = JSON.parse(execFileSync(sidecar, ["handshake"], { encoding: "utf8" }));
    const root = fs.mkdtempSync(path.join(os.tmpdir(), "cmux-diff-dev-"));
    fs.chmodSync(root, 0o700);
    cleanup = () => fs.rmSync(root, { recursive: true, force: true });
    process.once("exit", cleanup);
    const token = randomBytes(24).toString("hex");
    writeSession({ root, token });
    // The sidecar appends to the token's manifest but refuses to create one; the CLI seeds it with the
    // viewer page, so seed a placeholder page entry.
    const page = path.join(root, "viewer.html");
    fs.writeFileSync(page, "<!doctype html>\n", { mode: 0o600 });
    fs.writeFileSync(
      path.join(root, `.manifest-${token}.json`),
      JSON.stringify({
        token,
        files: [{ request_path: "/viewer.html", file_path: page, mime_type: "text/html", remote_url: null }],
      }),
      { mode: 0o600 },
    );
    const capabilities: unknown = handshake.result.value.capabilities;
    host = {
      sidecar,
      cmux,
      root,
      token,
      protocolVersion: handshake.result.value.protocolVersion,
      capabilities: Array.isArray(capabilities) ? capabilities.filter((item) => typeof item === "string") : [],
    };
    return host;
  }

  function runSidecar(active: SidecarHost, body: Buffer): Promise<string> {
    return new Promise((resolve, reject) => {
      const child = spawn(active.sidecar, ["rpc", "--root", active.root, "--cmux", active.cmux], {
        stdio: ["pipe", "pipe", "pipe"],
      });
      const out: Buffer[] = [];
      const err: Buffer[] = [];
      child.stdout.on("data", (chunk: Buffer) => out.push(chunk));
      child.stderr.on("data", (chunk: Buffer) => err.push(chunk));
      child.on("error", reject);
      child.on("close", (code) => {
        if (code === 0) resolve(Buffer.concat(out).toString("utf8"));
        else reject(new Error(`cmux-diff-sidecar exited ${code}: ${Buffer.concat(err).toString("utf8")}`));
      });
      child.stdin.end(body);
    });
  }

  async function diffPage(server: ViteDevServer): Promise<string> {
    const html = fs
      .readFileSync(path.join(webviewsRoot, "index.html"), "utf8")
      .replace('src="/src/main.tsx"', 'src="/src/diff/dev.ts"');
    return server.transformIndexHtml("/index.html", html);
  }

  return {
    name: "cmux-dev-diff",
    apply: "serve",
    enforce: "pre",
    resolveId(source, importer) {
      // The shipped surface installs styles.css from a `?inline` string; dev.ts imports it as a stylesheet
      // to hot-update, so the inline copy is empty.
      if (source === "../styles.css?inline" && importer?.split("?")[0] === diffSurface) return inlineStylesStub;
      return null;
    },
    load(id) {
      return id === inlineStylesStub ? 'export default "";' : null;
    },
    configureServer(server) {
      const port = () => server.config.server.port ?? DEV_SERVER_PORT;
      server.httpServer?.on("close", () => cleanup());
      // The languages folder hot-applies like the app's watcher. Uses fs.watch because Vite's watcher
      // misses this folder outside the project. A folder created after startup applies on next page load.
      const languagesDirectory = diffLanguagesDirectory();
      try {
        const watcher = fs.watch(languagesDirectory, { recursive: true }, () => {
          const data = readDiffLanguagePack(languagesDirectory);
          server.ws.send({ type: "custom", event: "cmux-diff-languages", data });
        });
        server.httpServer?.on("close", () => watcher.close());
      } catch {
        // No languages folder.
      }
      server.middlewares.use(async (request, response, next) => {
        const url = new URL(request.url ?? "/", "http://localhost");
        if (url.pathname === "/diff" || url.pathname === "/diff/") {
          try {
            return send(response, 200, "text/html; charset=utf-8", await diffPage(server));
          } catch (error) {
            return next(error);
          }
        }
        if (!url.pathname.startsWith("/__cmux-diff/")) return next();
        if (!isLoopbackHost(request.headers.host, port())) return send(response, 403, "text/plain", "");
        try {
          if (url.pathname === "/__cmux-diff/config") {
            const target = requestedRepo(url.searchParams.get("repo"));
            if (!target) return send(response, 403, "text/plain", "not a git repository in the home folder");
            const base = target === repo ? defaultBase : defaultBranchBase(target);
            const config = payloadFor(sidecarHost(), target, base, url.searchParams);
            (config.payload as Record<string, unknown>).languages = readDiffLanguagePack(diffLanguagesDirectory());
            viewerRecents(port()).record("diff", { path: target, source: sourceKind(config.payload.sessionSource) });
            return send(response, 200, "application/json", JSON.stringify(config));
          }
          if (url.pathname === "/__cmux-diff/open") {
            // The empty state's `cmux.diff.open {path, source}`: that repository's config.
            const refused = rpcRequestStatus(request, port());
            if (refused) return send(response, refused, "text/plain", "");
            const { params = {} } = JSON.parse((await readBody(request)).toString("utf8")) as {
              params?: { path?: unknown; source?: unknown };
            };
            const top = typeof params.path === "string" ? gitTopLevel(params.path) : undefined;
            const pageError = (status: number, code: string) =>
              send(response, status, "application/json", JSON.stringify({ code, message: String(params.path) }));
            if (!top) return pageError(400, "cmux.diff.not_a_repo");
            if (!allowedPath(top, viewerRoots())) return pageError(403, "cmux.diff.refused");
            allowRepo(top);
            const query = sourceQuery(params.source, top, () => (top === repo ? defaultBase : defaultBranchBase(top)));
            const config = payloadFor(sidecarHost(), top, query.get("base") ?? defaultBase, query);
            (config.payload as Record<string, unknown>).languages = readDiffLanguagePack(diffLanguagesDirectory());
            viewerRecents(port()).record("diff", { path: top, source: sourceKind(config.payload.sessionSource) });
            return send(response, 200, "application/json", JSON.stringify({ ...config, devQuery: query.toString() }));
          }
          if (url.pathname === "/__cmux-diff/rpc") {
            const refused = rpcRequestStatus(request, port());
            if (refused) return send(response, refused, "text/plain", "");
            const reply = await runSidecar(sidecarHost(), await readBody(request));
            // The sidecar names patches by the app scheme; point them at this server.
            const body = reply.replaceAll("cmux-diff-viewer://", "/__cmux-diff/resource/");
            return send(response, 200, "application/json", body);
          }
          if (url.pathname.startsWith("/__cmux-diff/resource/") && host) {
            // Like the app's cmux-diff-viewer:// handler: only manifest-listed files inside the root.
            const resource = resolveResource(host.root, url.pathname.slice("/__cmux-diff/resource/".length));
            if (!resource) return send(response, 404, "text/plain", "");
            response.setHeader("Content-Type", resource.contentType);
            response.setHeader("Cache-Control", "no-store");
            return void fs.createReadStream(resource.file).pipe(response);
          }
          return send(response, 404, "text/plain", "");
        } catch (error) {
          server.config.logger.error(`cmux diff dev: ${errorText(error)}`);
          return send(response, 500, "text/plain", error instanceof Error ? error.message : String(error));
        }
      });
    },
  };
}

/// The markdown editor and classic viewer. /markdown serves markdown-page.html (src/pages/markdown)
/// with src/pages/markdown/devBridge.ts first, a stand-in for the app's cmuxPage bridge: calls arrive
/// as POST /__cmux-markdown/op and this server implements the host ops (host.ts) on files below the
/// root, refusing saves on a hash conflict; images come from /__cmux-markdown/asset/<file>/<path>,
/// diagram libraries from /__cmux-markdown/page-lib/. /markdown/viewer fills shell.html's
/// {{placeholders}} from the assets MarkdownViewerAssets.shellHTML uses and adds
/// src/markdown-viewer/devHost.ts, playing the Swift host (render calls, `cmuxLib` handler). Shell
/// <style> or stylesheet edits replace in place; markdown saves re-render; script edits reload.
function markdownHost(): Plugin {
  const assetsDir = fs.realpathSync(path.join(webviewsRoot, "../Resources/markdown-viewer"));
  const shellPath = path.join(assetsDir, "shell.html");
  const files = markdownFiles(
    process.env.CMUX_MARKDOWN_DEV_ROOT || repoRoot,
    process.env.CMUX_MARKDOWN_DEV_FILE || path.join(webviewsRoot, "src/agent-session/acpmux/README.md"),
    // The empty state may open any markdown file in the home folder; outside the root it is read only.
    [...(process.env.CMUX_MARKDOWN_DEV_READONLY_ROOTS ?? "").split(":").filter(Boolean), os.homedir()],
  );
  const watchedAssets = new Set([
    shellPath,
    ...Object.values(SHELL_PLACEHOLDERS).map((name) => path.join(assetsDir, name)),
  ]);
  const watchedFiles = new Set<string>();
  const readAsset = (name: string) => fs.readFileSync(path.join(assetsDir, name), "utf8");
  const shellHTML = () => fillShell(readAsset("shell.html"), readAsset);
  let last = { styles: [] as string[], skeleton: "" };
  const watch = (server: ViteDevServer, file: string) => {
    if (watchedFiles.has(file)) return;
    watchedFiles.add(file);
    server.watcher.add(file);
  };

  const markdownPage = async (server: ViteDevServer, originalUrl: string | undefined) => {
    const html = fs
      .readFileSync(path.join(webviewsRoot, "markdown-page.html"), "utf8")
      .replace('src="./src/', 'src="/src/')
      .replace("<body>", '<body>\n    <script type="module" src="/src/pages/markdown/devBridge.ts"></script>');
    return server.transformIndexHtml("/markdown-page.html", html, originalUrl);
  };

  type OpReply = { status: number; body: unknown };
  const runOp = (server: ViteDevServer, file: string, op: string, params: Record<string, unknown>): OpReply => {
    const pageError = (status: number, code: string, message: string, details?: unknown) => ({
      status,
      body: { code, message, details },
    });
    if (op === "cmux.markdown.config" || op === "cmux.markdown.read") {
      const content = readMarkdown(file);
      if (!content)
        return op === "cmux.markdown.read"
          ? { status: 200, body: { deleted: true } }
          : pageError(404, "cmux.markdown.not_found", file);
      watch(server, file);
      if (op === "cmux.markdown.read") return { status: 200, body: { text: content.text, hash: content.hash } };
      viewerRecents(server.config.server.port ?? DEV_SERVER_PORT).record("markdown", { path: file });
      return {
        status: 200,
        body: {
          path: file,
          text: content.text,
          hash: content.hash,
          readOnly: !files.writable(file) || !content.utf8,
          assetBase: `/__cmux-markdown/asset/${encodeURIComponent(file)}/`,
          libBase: "/__cmux-markdown/page-lib/",
          ...readMarkdownLook(cmuxConfigFile()),
        },
      };
    }
    if (op === "cmux.markdown.save") {
      if (params.path !== file || typeof params.text !== "string")
        return pageError(400, "cmux.protocol.invalid_params", "save");
      const baseHash = typeof params.baseHash === "string" ? params.baseHash : null;
      const outcome = saveMarkdown(file, params.text, baseHash, files.writable(file));
      if (outcome.ok) return { status: 200, body: { hash: outcome.hash } };
      return pageError(409, outcome.code, outcome.code, "details" in outcome ? outcome.details : undefined);
    }
    if (op === "cmux.markdown.resolveLinks") {
      const paths = Array.isArray(params.paths)
        ? params.paths.filter((entry): entry is string => typeof entry === "string")
        : [];
      return {
        status: 200,
        body: { links: Object.fromEntries(paths.slice(0, 500).map((entry) => [entry, files.target(file, entry)])) },
      };
    }
    if (op === "cmux.markdown.listFiles") {
      return {
        status: 200,
        body: { entries: files.list(file, typeof params.prefix === "string" ? params.prefix : "") },
      };
    }
    if (op === "cmux.markdown.openLink") {
      // Dev stand-in for the app: http(s) and mailto: open in the browser; markdown opens in the page
      // (cmux.markdown.open); other files have no dev viewer.
      const href = typeof params.href === "string" ? params.href : "";
      if (params.kind === "external" || params.kind === "mail") return { status: 200, body: { url: href } };
      return { status: 200, body: {} };
    }
    return pageError(404, "cmux.protocol.unknown_op", op);
  };

  return {
    name: "cmux-dev-markdown",
    apply: "serve",
    configureServer(server) {
      const port = () => server.config.server.port ?? DEV_SERVER_PORT;
      server.watcher.add([...watchedAssets]);
      server.watcher.on("unlink", (file) => {
        if (watchedFiles.has(file)) server.ws.send({ type: "custom", event: "cmux-markdown:content", data: { file } });
      });
      last = splitStyles(shellHTML());
      // Follows cmux.json's `markdown` section and markdown/theme.css live, like the app: fs.watch on the
      // config folder, since Vite's watcher skips files outside the root.
      const configFile = cmuxConfigFile();
      const sendLook = () =>
        server.ws.send({ type: "custom", event: "cmux-markdown:look", data: readMarkdownLook(configFile) });
      for (const [folder, names] of [
        [path.dirname(configFile), [path.basename(configFile)]],
        [path.join(path.dirname(configFile), "markdown"), ["theme.css"]],
      ] as const) {
        try {
          const watcher = fs.watch(folder, (_event, name) => {
            if (!name || (names as readonly string[]).includes(String(name))) sendLook();
          });
          server.httpServer?.on("close", () => watcher.close());
        } catch {
          // No such folder: a look file created later applies on the next page load.
        }
      }
      server.middlewares.use(async (request, response, next) => {
        const url = new URL(request.url ?? "/", "http://localhost");
        if ((url.pathname === "/markdown" || url.pathname === "/markdown/") && url.searchParams.has("pick")) {
          // Empty state: the page with no file; the dev bridge answers `cmux.markdown.config`.
          try {
            return send(response, 200, "text/html; charset=utf-8", await markdownPage(server, request.originalUrl));
          } catch (error) {
            return next(error);
          }
        }
        if (url.pathname === "/markdown" || url.pathname === "/markdown/") {
          const file = files.file(url.searchParams.get("file") ?? "");
          if (!file) return send(response, 404, "text/plain", `not a markdown file under ${files.root}`);
          if (!url.searchParams.has("file") || url.pathname.endsWith("/")) {
            return redirect(response, `/markdown?file=${encodeURIComponent(file)}`);
          }
          try {
            return send(response, 200, "text/html; charset=utf-8", await markdownPage(server, request.originalUrl));
          } catch (error) {
            return next(error);
          }
        }
        if (url.pathname === "/markdown/viewer") {
          const file = files.file(url.searchParams.get("file") ?? "");
          if (!file) return send(response, 404, "text/plain", `not a markdown file under ${files.root}`);
          if (!url.searchParams.has("file"))
            return redirect(response, `/markdown/viewer?file=${encodeURIComponent(file)}`);
          const html = shellHTML().replace(
            "</body>",
            '<script type="module" src="/@vite/client"></script>\n<script type="module" src="/src/markdown-viewer/devHost.ts"></script>\n</body>',
          );
          return send(response, 200, "text/html; charset=utf-8", html);
        }
        if (url.pathname === "/__cmux-markdown/op") {
          const refused = rpcRequestStatus(request, port());
          if (refused) return send(response, refused, "text/plain", "");
          try {
            const body = JSON.parse((await readBody(request)).toString("utf8")) as {
              file?: string;
              op?: string;
              params?: Record<string, unknown>;
            };
            if (body.op === "cmux.markdown.open") {
              // The empty state's `cmux.markdown.open {path}`: the config of that file.
              const requested = typeof body.params?.path === "string" ? body.params.path : "";
              const opened = files.file(requested);
              if (!opened) {
                const code = isMarkdownPath(requested) ? "cmux.markdown.not_found" : "cmux.markdown.not_markdown";
                return send(response, 404, "application/json", JSON.stringify({ code, message: requested }));
              }
              const reply = runOp(server, opened, "cmux.markdown.config", {});
              return send(response, reply.status, "application/json", JSON.stringify(reply.body));
            }
            const file = files.file(body.file ?? "");
            if (!file)
              return send(response, 404, "application/json", JSON.stringify({ code: "cmux.markdown.not_found" }));
            const reply = runOp(server, file, String(body.op), body.params ?? {});
            return send(response, reply.status, "application/json", JSON.stringify(reply.body));
          } catch (error) {
            server.config.logger.error(`cmux markdown dev: ${errorText(error)}`);
            return send(
              response,
              500,
              "application/json",
              JSON.stringify({ code: "cmux.page.failed", message: String(error) }),
            );
          }
        }
        const asset = url.pathname.match(/^\/__cmux-markdown\/asset\/([^/]+)\/(.*)$/);
        if (asset) {
          const file = files.file(decodeURIComponent(asset[1]));
          const requested = asset[2] ? decodeURIComponent(asset[2]) : (url.searchParams.get("path") ?? "");
          const resolved = file && requested ? markdownAsset(file, requested) : undefined;
          if (!resolved) return send(response, 404, "text/plain", "");
          response.setHeader("Content-Type", resolved.contentType);
          response.setHeader("Cache-Control", "no-store");
          return void fs.createReadStream(resolved.file).pipe(response);
        }
        const pageLib = url.pathname.match(/^\/__cmux-markdown\/page-lib\/([a-z-]+)\.js$/)?.[1];
        if (pageLib) {
          if (!Object.hasOwn(PAGE_LIBS, pageLib)) return send(response, 404, "text/plain", "unknown lib");
          return send(response, 200, "text/javascript", PAGE_LIBS[pageLib].map(readAsset).join("\n;"));
        }
        if (url.pathname === "/__cmux-markdown/content") {
          const file = files.file(url.searchParams.get("file") ?? "");
          if (!file) return send(response, 404, "text/plain", "not found");
          watch(server, file);
          return send(response, 200, "text/markdown; charset=utf-8", fs.readFileSync(file, "utf8"));
        }
        if (url.pathname === "/__cmux-markdown/resolve") {
          const resolved = files.link(url.searchParams.get("from") ?? "", url.searchParams.get("path"));
          return send(response, 200, "application/json", JSON.stringify({ exists: !!resolved, path: resolved ?? "" }));
        }
        const lib = url.pathname.match(/^\/__cmux-markdown\/lib\/([a-z-]+)\.js$/)?.[1];
        if (lib) {
          if (!Object.hasOwn(SHELL_LIBS, lib)) return send(response, 404, "text/plain", "unknown lib");
          return send(response, 200, "text/javascript", SHELL_LIBS[lib].map(readAsset).join("\n;"));
        }
        next();
      });
    },
    handleHotUpdate({ file, server }) {
      if (watchedFiles.has(file)) {
        server.ws.send({ type: "custom", event: "cmux-markdown:content", data: { file } });
        return [];
      }
      if (!watchedAssets.has(file)) return;
      const next = splitStyles(shellHTML());
      if (next.skeleton === last.skeleton) {
        server.ws.send({ type: "custom", event: "cmux-markdown:styles", data: next.styles });
      } else {
        server.ws.send({ type: "full-reload" });
      }
      last = next;
      return [];
    },
  };
}

/// The code editor. /editor serves editor-page.html (src/pages/editor) with
/// src/pages/editor/devBridge.ts, a stand-in for the app's cmuxPage bridge. Its calls arrive as
/// POST /__cmux-editor/op, where this server implements the host ops (pages/editor/host.ts) on home
/// folder files, writable only under CMUX_EDITOR_DEV_ROOTS (colon-separated, default the repo above
/// webviews/). Preferences live in `editor-preferences.json` in the state folder; the look follows
/// cmux.json's `editor` section, `<config dir>/editor/theme.css` and the diff languages folder live.
function editorHost(): Plugin {
  const workspaceRoots = (process.env.CMUX_EDITOR_DEV_ROOTS ?? repoRoot).split(":").filter(Boolean);
  // CMUX_EDITOR_DEV_READONLY_ROOTS: extra read-only folders (tests use a temp folder).
  const readOnlyRoots = (process.env.CMUX_EDITOR_DEV_READONLY_ROOTS ?? "").split(":").filter(Boolean);
  const files = editorFiles({ workspaceRoots, readableRoots: [os.homedir(), ...readOnlyRoots] });
  const watched = new Set<string>();
  const page = async (server: ViteDevServer, originalUrl: string | undefined) => {
    const html = fs
      .readFileSync(path.join(webviewsRoot, "editor-page.html"), "utf8")
      .replace('src="./src/', 'src="/src/')
      .replace("<body>", '<body>\n    <script type="module" src="/src/pages/editor/devBridge.ts"></script>');
    return server.transformIndexHtml("/editor-page.html", html, originalUrl);
  };
  return {
    name: "cmux-dev-editor",
    apply: "serve",
    configureServer(server) {
      const port = () => server.config.server.port ?? DEV_SERVER_PORT;
      const preferences = () => editorPreferences(path.join(devStateDirectory(port()), "editor-preferences.json"));
      const configFile = cmuxConfigFile();
      const look = () => ({
        ...readEditorLook(configFile, preferences().read()),
        languages: readDiffLanguagePack(diffLanguagesDirectory()),
      });
      const sendLook = () => server.ws.send({ type: "custom", event: "cmux-editor:look", data: look() });
      for (const [folder, recursive] of [
        [path.dirname(configFile), false],
        [path.join(path.dirname(configFile), "editor"), false],
        [diffLanguagesDirectory(), true],
      ] as const) {
        try {
          const watcher = fs.watch(folder, { recursive }, () => sendLook());
          server.httpServer?.on("close", () => watcher.close());
        } catch {
          // No such folder: a look file created later applies on the next page load.
        }
      }
      // Stat poll (fs.watchFile), not Vite's watcher: that misses files outside the project and drops
      // events when FSEvents streams run out.
      const watch = (file: string) => {
        if (watched.has(file)) return;
        watched.add(file);
        fs.watchFile(file, { interval: 250 }, (current, previous) => {
          if (current.mtimeMs === previous.mtimeMs && current.size === previous.size && current.ino === previous.ino)
            return;
          server.ws.send({ type: "custom", event: "cmux-editor:content", data: { file } });
        });
      };
      server.httpServer?.on("close", () => {
        for (const file of watched) fs.unwatchFile(file);
      });
      const config = (file: string) => {
        const content = readEditorFile(file, files.inWorkspace(file));
        if (!content) throw new EditorRefused("cmux.editor.not_found", file);
        watch(file);
        viewerRecents(port()).record("editor", { path: file });
        return {
          path: file,
          text: content.text,
          hash: content.hash,
          size: content.size,
          readOnly: content.readOnlyReason !== null,
          ...(content.readOnlyReason ? { readOnlyReason: content.readOnlyReason } : {}),
          ...look(),
        };
      };
      server.middlewares.use(async (request, response, next) => {
        const url = new URL(request.url ?? "/", "http://localhost");
        // view.ts spawns `./editor-worker.mjs`, which the build emits; in dev it maps to the source.
        if (url.pathname === "/src/pages/editor/editor-worker.mjs") {
          request.url = `/src/pages/editor/editor.worker.ts${url.search}`;
          return next();
        }
        if (url.pathname === "/editor" || url.pathname === "/editor/") {
          try {
            return send(response, 200, "text/html; charset=utf-8", await page(server, request.originalUrl));
          } catch (error) {
            return next(error);
          }
        }
        if (url.pathname !== "/__cmux-editor/op") return next();
        const refused = rpcRequestStatus(request, port());
        if (refused) return send(response, refused, "text/plain", "");
        const reply = (status: number, body: unknown) =>
          send(response, status, "application/json", JSON.stringify(body));
        try {
          // A save carries the whole file (JSON escapes can double it); the app's bridge has no limit.
          const raw = await readBody(request, EDITOR_MAX_BYTES * 2 + 1024 * 1024);
          const body = JSON.parse(raw.toString("utf8")) as {
            file?: string;
            op?: string;
            params?: Record<string, unknown>;
          };
          const params = body.params ?? {};
          const op = String(body.op);
          if (op === "cmux.editor.config") {
            if (!body.file) return reply(200, { pick: true, ...look() });
            return reply(200, config(files.resolve(body.file)));
          }
          if (op === "cmux.editor.open") {
            return reply(200, config(files.resolve(typeof params.path === "string" ? params.path : "")));
          }
          if (op === "cmux.editor.read") {
            let file: string;
            try {
              file = files.resolve(body.file ?? "");
            } catch {
              return reply(200, { deleted: true });
            }
            const content = readEditorFile(file, files.inWorkspace(file));
            return reply(200, content ? { text: content.text, hash: content.hash } : { deleted: true });
          }
          if (op === "cmux.editor.save") {
            const target = typeof params.path === "string" ? params.path : "";
            if (target !== body.file || typeof params.text !== "string")
              return reply(400, { code: "cmux.protocol.invalid_params", message: "save" });
            const file = files.resolve(target);
            const baseHash = typeof params.baseHash === "string" ? params.baseHash : null;
            const outcome = saveEditorFile(file, params.text, baseHash, files.inWorkspace(file));
            if (outcome.ok) return reply(200, { hash: outcome.hash });
            return reply(409, {
              code: outcome.code,
              message: outcome.code,
              details: "details" in outcome ? outcome.details : undefined,
            });
          }
          if (op === "cmux.editor.setPreference") {
            const key = typeof params.key === "string" ? params.key : "";
            if (!preferences().set(key, params.value))
              return reply(400, { code: "cmux.protocol.invalid_params", message: key });
            sendLook();
            return reply(200, {});
          }
          if (op === "cmux.editor.openLink") {
            const href = typeof params.href === "string" ? params.href : "";
            return reply(200, /^(https?:|mailto:|tel:)/i.test(href) ? { url: href } : {});
          }
          return reply(404, { code: "cmux.protocol.unknown_op", message: op });
        } catch (error) {
          if (error instanceof EditorRefused) return reply(404, { code: error.code, message: error.message });
          server.config.logger.error(`cmux editor dev: ${errorText(error)}`);
          return reply(500, { code: "cmux.page.failed", message: String(error) });
        }
      });
    },
  };
}
