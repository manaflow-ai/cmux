// 1:1 in-chat interactive gallery card bundler (`bun run gallery:card <entry>[/<variant>]`).
// Bundles a single `*.gallery.ts(x)` entry, its single host, real WebTheme.bootstrapScript,
// scoped dark/light Ghostty themes, real stylesheets and scrollers into one self-contained
// offline HTML document suitable for cmux's RenderCard (`cmux-agent://render/frame`,
// `connect-src 'none'`, <= 1 MiB).
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { gzipSync } from "node:zlib";
import react from "@vitejs/plugin-react";
import tailwindcss from "@tailwindcss/vite";
import { build, type Plugin } from "vite-plus";
import base from "../../vite.config";
import {
  agentPaneCSS,
  readChromeMetrics,
  readEntryIndex,
  readRevision,
  readSharedFixtures,
  readShippedThemes,
  readWebThemeBootstrap,
} from "../../dev-server/galleryHost";
import { lookFromSetup, readGoldenLooks, schemeFromThemeFile } from "../../dev-server/goldenLooks";
import { lookDisplay, lookTheme, type GoldenLook } from "../../src/gallery/golden/look";
import { parseThemeSpec, themeFor } from "../../src/pages/settings/themeSpec";
import { WIDTHS } from "../../src/gallery/env";
import { NO_PLAYWRIGHT_ON_MACS, playwrightRefusedHere, useSystemChrome } from "../../test/support/systemChrome";
import { jsonDevSourceMap } from "../../dev-server/jsonDevSourceMap.mjs";
import { artifactRuntimeVite } from "../agent-pane/artifactRuntimePlugin.mjs";
import { packedShikiData } from "../packed-shiki-data.mjs";
import { DEFAULT_DARK_THEME, DEFAULT_LIGHT_THEME, type GhosttyTheme } from "../../src/gallery/theme/ghostty";
import type { GalleryEntry } from "../../src/gallery/format";
import { loadEntrySources } from "./entries";

export const DEFAULT_MAX_HTML_BYTES = 1 << 20; // 1 MiB, matching render_tool.rs MAX_HTML_BYTES
export const AUTO_COMPRESS_THRESHOLD_BYTES = 512 * 1024;

const WEB_HOSTS = [
  "component",
  "agent-pane",
  "changelog-page",
  "settings-page",
  "passwords-page",
  "markdown-page",
  "diff-page",
  "apps-page",
  "cloud-page",
  "editor-page",
  "history-page",
  "keybindings-page",
  "icon-picker-page",
] as const;

export type GalleryHostKind = GalleryEntry["host"];

export type RenderCardOptions = {
  entry: string;
  variant?: string;
  locale: string;
  scheme: "auto" | "dark" | "light";
  darkTheme: string;
  lightTheme: string;
  width?: string;
  bare: boolean;
  snapshot: boolean;
  setup?: string;
  out?: string;
  json: boolean;
  compress: "auto" | "always" | "never";
  maxBytes: number;
};

export type CardSourceState = {
  /** The checkout's HEAD observed at the beginning of the build, or null if unavailable. */
  head: string | null;
  /** Git-visible tracked and untracked changes; ignored/generated inputs are not covered. */
  worktreeAtStart: "clean" | "dirty" | "unknown";
};

export type RenderCardResult = {
  entry: string;
  variant: string;
  title: string;
  host: GalleryHostKind;
  html: string;
  /** Digest of the exact UTF-8 HTML artifact, after optional compression. */
  sha256: string;
  source: CardSourceState & { entryPath: string; entrySha256: string };
  /** The requested presentation and the actual theme names selected by the bundler. */
  presentation: {
    requestedLocale: string;
    requestedScheme: RenderCardOptions["scheme"];
    darkTheme: string;
    lightTheme: string;
    width: string | null;
    bare: boolean;
  };
  bytes: number;
  rawBytes: number;
  compressed: boolean;
  buildMs: number;
  out?: string;
};

const webviewsRoot = path.resolve(fileURLToPath(new URL("../..", import.meta.url)));
const CARD_ENTRY_ID = "\0cmux-gallery-card/entry.tsx";
const PANE_CSS_PATH = path.join(webviewsRoot, "src/gallery/agent-pane.card.virtual.css");

const HELPER_TO_HOST: ReadonlyArray<readonly [RegExp, GalleryHostKind]> = [
  [/\bcomponentEntry\s*(?:<[^>]*>)?\s*\(/, "component"],
  [/\bagentPaneEntry\s*\(/, "agent-pane"],
  [/\bchangelogPageEntry\s*\(/, "changelog-page"],
  [/\bsettingsPageEntry\s*\(/, "settings-page"],
  [/\bpasswordsPageEntry\s*\(/, "passwords-page"],
  [/\bmarkdownPageEntry\s*\(/, "markdown-page"],
  [/\bdiffPageEntry\s*\(/, "diff-page"],
  [/\bappsPageEntry\s*\(/, "apps-page"],
  [/\bcloudPageEntry\s*\(/, "cloud-page"],
  [/\beditorPageEntry\s*\(/, "editor-page"],
  [/\bhistoryPageEntry\s*\(/, "history-page"],
  [/\bkeybindingsPageEntry\s*\(/, "keybindings-page"],
  [/\biconPickerPageEntry\s*\(/, "icon-picker-page"],
  [/\bnativeEntry\s*\(/, "native"],
];

/** Infers the gallery host kind from a `*.gallery.ts(x)` file's source so only that host is bundled. */
export function detectGalleryHost(source: string): GalleryHostKind | undefined {
  for (const [pattern, host] of HELPER_TO_HOST) {
    if (pattern.test(source)) return host;
  }
  const explicit = /\bhost\s*:\s*"([a-z-]+)"/.exec(source)?.[1];
  if (explicit === "native") return "native";
  if (explicit && (WEB_HOSTS as readonly string[]).includes(explicit)) return explicit as GalleryHostKind;
  return undefined;
}

export function parseRenderCardArgs(argv: readonly string[]): RenderCardOptions {
  let target = "";
  let variant: string | undefined;
  let locale = "en";
  let scheme: "auto" | "dark" | "light" = "auto";
  let darkTheme = DEFAULT_DARK_THEME;
  let lightTheme = DEFAULT_LIGHT_THEME;
  let width: string | undefined;
  let bare = false;
  let snapshot = false;
  let setup: string | undefined;
  let out: string | undefined;
  let json = false;
  let compress: "auto" | "always" | "never" = "auto";
  let maxBytes = DEFAULT_MAX_HTML_BYTES;

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]!;
    if (arg === "--variant") {
      variant = argv[++i];
      if (!variant) throw new Error("--variant requires a value");
    } else if (arg === "--locale") {
      locale = argv[++i] ?? "";
      if (!locale) throw new Error("--locale requires a locale code");
    } else if (arg === "--scheme") {
      const value = argv[++i];
      if (value !== "auto" && value !== "dark" && value !== "light") {
        throw new Error(`--scheme must be auto, dark, or light (got ${JSON.stringify(value)})`);
      }
      scheme = value;
    } else if (arg === "--theme") {
      const value = argv[++i];
      if (!value) throw new Error("--theme requires a theme name");
      darkTheme = value;
      lightTheme = value;
    } else if (arg === "--dark-theme") {
      darkTheme = argv[++i] ?? "";
      if (!darkTheme) throw new Error("--dark-theme requires a theme name");
    } else if (arg === "--light-theme") {
      lightTheme = argv[++i] ?? "";
      if (!lightTheme) throw new Error("--light-theme requires a theme name");
    } else if (arg === "--width") {
      width = argv[++i];
      if (!width) throw new Error("--width requires a value");
    } else if (arg === "--bare") {
      bare = true;
    } else if (arg === "--snapshot") {
      snapshot = true;
    } else if (arg === "--setup") {
      setup = argv[++i];
      if (!setup || setup.startsWith("-")) throw new Error("--setup requires a setup directory");
    } else if (arg === "--out" || arg === "-o") {
      out = argv[++i];
      if (!out) throw new Error(`${arg} requires a file path`);
    } else if (arg === "--json") {
      json = true;
    } else if (arg === "--compress") {
      compress = "always";
    } else if (arg === "--no-compress") {
      compress = "never";
    } else if (arg === "--max-bytes") {
      const parsed = Number(argv[++i]);
      if (!Number.isInteger(parsed) || parsed <= 0) throw new Error("--max-bytes must be a positive integer");
      maxBytes = parsed;
    } else if (arg === "--help" || arg === "-h") {
      throw new Error(usage());
    } else if (arg.startsWith("-")) {
      throw new Error(`Unknown option: ${arg}\n${usage()}`);
    } else if (!target) {
      target = arg;
    } else {
      throw new Error(`Unexpected argument: ${arg}\n${usage()}`);
    }
  }

  if (!target) throw new Error(`Missing gallery entry id.\n${usage()}`);
  if (setup && !snapshot) throw new Error("--setup requires --snapshot so settings stay out of the shared card");
  const slash = target.indexOf("/");
  const entry = slash >= 0 ? target.slice(0, slash) : target;
  const inlineVariant = slash >= 0 ? target.slice(slash + 1) : undefined;
  return {
    entry,
    variant: variant ?? inlineVariant,
    locale,
    scheme,
    darkTheme,
    lightTheme,
    width,
    bare: bare || snapshot,
    snapshot,
    setup,
    out,
    json,
    compress,
    maxBytes,
  };
}

function usage(): string {
  return [
    "Usage: bun run gallery:card <entry>[/<variant>] [options]",
    "  --variant <name>      initial variant (or pass <entry>/<variant>)",
    "  --scheme <auto|dark|light>  initial appearance (default: auto, follows chat pane)",
    "  --dark-theme <name>   Ghostty dark theme name",
    "  --light-theme <name>  Ghostty light theme name",
    "  --width <px|narrow|normal|wide|full>  optional stage width constraint",
    "  --bare                omit the interactive variant/theme preview bar",
    "  --snapshot            embed a still of the mounted surface instead of its scripts (Playwright Chromium)",
    "  --setup <dir>         apply an exported cmux setup to an agent-pane snapshot only",
    "  --out, -o <file.html> write self-contained HTML to a file",
    "  --json                print JSON metadata to stdout",
    "  --compress            always gzip+DecompressionStream the JS payload",
    "  --no-compress         never gzip-wrap the JS payload",
    "  --max-bytes <N>       size cap in UTF-8 bytes (default: 1048576)",
  ].join("\n");
}

function escapeHtmlText(text: string): string {
  return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}

function escapeInlineScript(js: string): string {
  return js.replace(/<\/(script)/gi, "<\\/$1").replace(/<!--/g, "<\\!--");
}

function escapeInlineStyle(css: string): string {
  return css.replace(/<\/(style)/gi, "<\\/$1");
}

/**
 * Assembles one self-contained offline HTML document from a compiled CSS string and IIFE JS bundle.
 * When compression triggers (raw HTML > AUTO_COMPRESS_THRESHOLD_BYTES or compress === "always"),
 * wraps the JS payload with a tiny native `DecompressionStream("gzip")` bootstrap that injects a
 * classic `<script>` element (works under `script-src 'unsafe-inline'` without `'unsafe-eval'`).
 */
export function assembleCardHtml(input: {
  title: string;
  css: string;
  js: string;
  compress: "auto" | "always" | "never";
  maxBytes?: number;
}): { html: string; bytes: number; rawBytes: number; compressed: boolean } {
  const maxBytes = input.maxBytes ?? DEFAULT_MAX_HTML_BYTES;
  const safeTitle = escapeHtmlText(input.title);
  const safeStyle = input.css ? `<style>${escapeInlineStyle(input.css)}</style>` : "";
  const buildDoc = (styleTag: string, scriptBody: string) =>
    [
      "<!doctype html>",
      '<html lang="en" data-cmux-card-shell="1">',
      `<head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>${safeTitle}</title>${styleTag}</head>`,
      `<body><div id="cmux-card-app"></div><script>${scriptBody}</script></body>`,
      "</html>",
    ].join("");

  const rawHtml = buildDoc(safeStyle, escapeInlineScript(input.js));
  const rawBytes = Buffer.byteLength(rawHtml, "utf8");
  const wantCompress =
    input.compress === "always" || (input.compress === "auto" && rawBytes > AUTO_COMPRESS_THRESHOLD_BYTES);

  let html = rawHtml;
  let compressed = false;
  if (wantCompress) {
    const payload = JSON.stringify({ css: input.css, js: input.js });
    const gzBase64 = gzipSync(Buffer.from(payload, "utf8"), { level: 9 }).toString("base64");
    const loader = [
      "(async()=>{",
      `const b=atob(${JSON.stringify(gzBase64)});`,
      "const u=new Uint8Array(b.length);for(let i=0;i<b.length;i++)u[i]=b.charCodeAt(i);",
      'const s=new Blob([u]).stream().pipeThrough(new DecompressionStream("gzip"));',
      "const d=JSON.parse(await new Response(s).text());",
      'if(d.css){const st=document.createElement("style");st.textContent=d.css;document.head.appendChild(st);}',
      'const el=document.createElement("script");el.textContent=d.js;document.body.appendChild(el);',
      "})().catch((e)=>{document.body.textContent=String(e&&e.stack||e);});",
    ].join("");
    const compressedHtml = buildDoc("", loader);
    if (input.compress === "always" || Buffer.byteLength(compressedHtml, "utf8") < rawBytes) {
      html = compressedHtml;
      compressed = true;
    }
  }

  const bytes = Buffer.byteLength(html, "utf8");
  if (bytes > maxBytes) {
    throw new Error(
      `Gallery card HTML (${bytes} B${compressed ? `, raw ${rawBytes} B` : ""}) exceeds --max-bytes ${maxBytes}.`,
    );
  }
  return { html, bytes, rawBytes, compressed };
}

export function hostImportSpec(
  host: Exclude<GalleryHostKind, "native">,
): { modulePath: string; exportName: string } | null {
  switch (host) {
    case "component":
      return null; // Handled directly by runtime.tsx with reusable React root for instant variant switches.
    case "agent-pane":
      return { modulePath: "src/gallery/frame/agentPane", exportName: "mountAgentPane" };
    case "settings-page":
      return { modulePath: "src/gallery/frame/settingsPasswords", exportName: "mountSettingsPage" };
    case "passwords-page":
      return { modulePath: "src/gallery/frame/settingsPasswords", exportName: "mountPasswordsPage" };
    case "history-page":
      return { modulePath: "src/gallery/frame/historyKeybindings", exportName: "mountHistoryPage" };
    case "keybindings-page":
      return { modulePath: "src/gallery/frame/historyKeybindings", exportName: "mountKeybindingsPage" };
    case "icon-picker-page":
      return { modulePath: "src/gallery/frame/iconPicker", exportName: "mountIconPickerPage" };
    case "markdown-page":
      return { modulePath: "src/gallery/frame/pages", exportName: "mountMarkdownPage" };
    case "diff-page":
      return { modulePath: "src/gallery/frame/pages", exportName: "mountDiffPage" };
    case "apps-page":
      return { modulePath: "src/gallery/frame/pages", exportName: "mountAppsPage" };
    case "cloud-page":
      return { modulePath: "src/gallery/frame/pages", exportName: "mountCloudPage" };
    case "editor-page":
      return { modulePath: "src/gallery/frame/pages", exportName: "mountEditorPage" };
    case "changelog-page":
      return { modulePath: "src/gallery/frame/pages", exportName: "mountChangelogPage" };
  }
}

export function snapshotLook(look: GoldenLook): GoldenLook {
  const direct = schemeFromThemeFile(look.settings, look.source);
  const appTheme = look.settings["appearance.appTheme"];
  const appSpec = appTheme === "followTerminal" ? null : parseThemeSpec(appTheme);
  const schemes = { ...look.schemes };
  for (const side of ["dark", "light"] as const) {
    const file = schemes[side];
    const spec = appSpec ?? parseThemeSpec(file.theme ?? direct.theme);
    const accent = file.accent ?? direct.accent;
    schemes[side] = {
      ...file,
      ...(spec && { theme: themeFor(spec, side, "") }),
      ...(accent && { accent }),
      surfaces: { ...direct.surfaces, ...file.surfaces },
    };
  }
  const result = { ...look, schemes, settings: lookDisplay(look) };
  delete result.setupDir;
  return result;
}

function selectThemes(
  darkName: string,
  lightName: string,
  look?: GoldenLook,
): { dark: GhosttyTheme; light: GhosttyTheme } {
  const shipped = readShippedThemes();
  const byName = new Map(shipped.map((theme) => [theme.name, theme]));
  const dark = byName.get(darkName) ?? byName.get(DEFAULT_DARK_THEME);
  const light = byName.get(lightName) ?? byName.get(DEFAULT_LIGHT_THEME);
  if (!dark) throw new Error(`No shipped Ghostty dark theme named ${JSON.stringify(darkName)}`);
  if (!light) throw new Error(`No shipped Ghostty light theme named ${JSON.stringify(lightName)}`);
  if (!look) return { dark, light };
  return {
    dark: lookTheme(look.schemes.dark, dark, (name) => byName.get(name)),
    light: lookTheme(look.schemes.light, light, (name) => byName.get(name)),
  };
}

async function resolveEntryFile(entryId: string): Promise<{ relPath: string; absPath: string; host: GalleryHostKind }> {
  const index = readEntryIndex();
  const rel = index[entryId];
  if (rel) {
    const absPath = path.join(webviewsRoot, rel);
    const source = fs.readFileSync(absPath, "utf8");
    const host = detectGalleryHost(source);
    if (host) return { relPath: rel, absPath, host };
  }
  const loaded = await loadEntrySources({ wanted: [entryId], skipBroken: true });
  const match = loaded.find((item) => item.entry.id === entryId);
  if (!match) throw new Error(`No gallery entry named ${JSON.stringify(entryId)}.`);
  return { relPath: match.path, absPath: path.join(webviewsRoot, match.path), host: match.entry.host };
}

export function resolveHostModulePath(host: Exclude<GalleryHostKind, "native">): string | null {
  const spec = hostImportSpec(host);
  return spec ? path.resolve(webviewsRoot, spec.modulePath.replace(/^(?:\.\.\/)+/, "")) : null;
}

function generateVirtualEntry(input: {
  look?: GoldenLook;
  entryAbsPath: string;
  host: Exclude<GalleryHostKind, "native">;
  needsPaneCss: boolean;
  options: RenderCardOptions;
}): string {
  const runtimePath = path.join(webviewsRoot, "src/gallery/card/runtime.tsx");
  const paneStringsPath = path.join(webviewsRoot, "src/gallery/frame/paneStrings.ts");
  const spec = hostImportSpec(input.host);
  const hostModulePath = resolveHostModulePath(input.host);
  const hostImport =
    spec && hostModulePath ? `import { ${spec.exportName} } from ${JSON.stringify(hostModulePath)};` : "";
  const paneStringsImport = input.needsPaneCss
    ? `import { installPaneStrings } from ${JSON.stringify(paneStringsPath)};`
    : "";
  const state = input.look ? `{ ...variant, look: ${JSON.stringify(input.look)} }` : "variant";
  const mountHostExpr = spec ? `(variant, context) => ${spec.exportName}(${state} as never, context)` : "undefined";
  const paneStringsExpr = input.needsPaneCss ? "installPaneStrings" : "undefined";
  const bootConfig = {
    initialVariant: input.options.variant,
    initialScheme: input.options.scheme,
    darkThemeName: input.options.darkTheme,
    lightThemeName: input.options.lightTheme,
    width: input.options.width,
    accents: input.look && { dark: input.look.schemes.dark.accent, light: input.look.schemes.light.accent },
    bare: input.options.bare,
  };
  return [
    `import entry from ${JSON.stringify(input.entryAbsPath)};`,
    `import { bootGalleryCard } from ${JSON.stringify(runtimePath)};`,
    hostImport,
    paneStringsImport,
    `void bootGalleryCard(entry, ${JSON.stringify(bootConfig)}, ${mountHostExpr}, ${paneStringsExpr});`,
  ]
    .filter(Boolean)
    .join("\n");
}

function galleryCardPlugin(input: {
  look?: GoldenLook;
  entryId: string;
  entryRelPath: string;
  entryAbsPath: string;
  host: Exclude<GalleryHostKind, "native">;
  needsPaneCss: boolean;
  darkTheme: GhosttyTheme;
  lightTheme: GhosttyTheme;
  options: RenderCardOptions;
}): Plugin {
  const scopedThemes =
    input.darkTheme.name === input.lightTheme.name ? [input.darkTheme] : [input.darkTheme, input.lightTheme];
  const virtualData: Record<string, () => unknown> = {
    "virtual:cmux-gallery/themes": () => scopedThemes,
    "virtual:cmux-gallery/web-theme": () => readWebThemeBootstrap(),
    "virtual:cmux-gallery/metrics": () => readChromeMetrics(),
    "virtual:cmux-gallery/revision": () => readRevision(),
    "virtual:cmux-gallery/entry-index": () => ({ [input.entryId]: input.entryRelPath }),
    "virtual:cmux-gallery/fixtures": () => readSharedFixtures(),
    "virtual:cmux-gallery/looks": () => readGoldenLooks(),
    // Gallery cards stay self-contained under RenderCard's 1 MiB cap without embedding the JSX artifact runtime.
    "virtual:cmux-artifact-runtime": () => "",
  };
  return {
    name: "cmux-gallery-card",
    enforce: "pre",
    resolveId(source) {
      if (source === CARD_ENTRY_ID) return CARD_ENTRY_ID;
      if (Object.hasOwn(virtualData, source)) return `\0${source}`;
      if (source === "virtual:cmux-gallery/agent-pane.css") return PANE_CSS_PATH;
      return null;
    },
    load(id) {
      if (id === CARD_ENTRY_ID) {
        return generateVirtualEntry({
          look: input.look,
          entryAbsPath: input.entryAbsPath,
          host: input.host,
          needsPaneCss: input.needsPaneCss,
          options: input.options,
        });
      }
      if (id.startsWith("\0") && Object.hasOwn(virtualData, id.slice(1))) {
        return `export default ${JSON.stringify(virtualData[id.slice(1)]!())};`;
      }
      if (id.split("?")[0] === PANE_CSS_PATH) {
        return input.needsPaneCss ? agentPaneCSS() : "/* unused for non-pane gallery card */";
      }
      // Keep only the active locale (and en fallback) from 21-language generated string tables
      // so single-entry cards stay well within RenderCard's 1 MiB budget.
      if (id.split("?")[0]?.endsWith("/generated/strings.json")) {
        const raw = JSON.parse(fs.readFileSync(id.split("?")[0]!, "utf8")) as Record<string, unknown>;
        const kept: Record<string, unknown> = {};
        if (Object.hasOwn(raw, "en")) kept.en = raw.en;
        if (input.options.locale !== "en" && Object.hasOwn(raw, input.options.locale)) {
          kept[input.options.locale] = raw[input.options.locale];
        }
        return JSON.stringify(kept);
      }
      return null;
    },
  };
}

/** Ensures `scripts/pages/gen-strings.mjs` has generated the i18n tables in a fresh worktree. */
function ensureGeneratedStrings(): void {
  const sentinel = path.join(webviewsRoot, "src/agent-session/acpmux/generated/strings.json");
  if (fs.existsSync(sentinel)) return;
  execFileSync(process.execPath, [path.join(webviewsRoot, "scripts/pages/gen-strings.mjs")], {
    cwd: webviewsRoot,
    stdio: ["ignore", "ignore", "inherit"],
  });
}

/** Read Git's observable checkout state without including file names or branch names in the receipt. */
export function readCardSourceState(root: string): CardSourceState {
  const head = readRevision(root).sha;
  if (!/^[a-f0-9]{40,64}$/.test(head)) return { head: null, worktreeAtStart: "unknown" };
  try {
    const changes = execFileSync("git", ["-C", root, "status", "--porcelain=v1", "--untracked-files=normal"], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "ignore"],
    });
    return { head, worktreeAtStart: changes.trim() ? "dirty" : "clean" };
  } catch {
    return { head, worktreeAtStart: "unknown" };
  }
}

function sha256(text: string): string {
  return createHash("sha256").update(text, "utf8").digest("hex");
}

async function snapshotCard(source: string, title: string, options: RenderCardOptions) {
  const preset = options.width;
  const width =
    preset === "narrow" || preset === "normal" || preset === "wide"
      ? WIDTHS[preset]
      : !preset || preset === "full"
        ? 680
        : Number(preset);
  if (!Number.isInteger(width) || width < 1 || width > 4096)
    throw new Error("Snapshot width must be 1–4096 pixels or a gallery width preset");
  const { chromium } = await import("playwright");
  useSystemChrome(chromium);
  const browser = await chromium.launch();
  try {
    const page = await browser.newPage({
      offline: true,
      viewport: { width, height: 800 },
      locale: options.locale,
      deviceScaleFactor: 2,
      colorScheme: options.scheme === "light" ? "light" : "dark",
    });
    await page.route("**/*", (route) =>
      route.request().url() === "https://gallery.invalid/"
        ? route.fulfill({ contentType: "text/html", body: source })
        : route.abort(),
    );
    await page.goto("https://gallery.invalid/");
    const ready = await page
      .locator("html[data-gallery-card-ready]")
      .getAttribute("data-gallery-card-ready", { timeout: 15_000 });
    if (ready !== "1") throw new Error(await page.locator("[data-cmux-card-error]").innerText({ timeout: 2000 }));
    await page.evaluate(async () => {
      await document.fonts.ready;
      await new Promise((resolve) => requestAnimationFrame(() => requestAnimationFrame(resolve)));
    });
    const image = await page.locator("#root").screenshot({ animations: "disabled" });
    const label = escapeHtmlText(title);
    const html = `<!doctype html><meta charset="utf-8"><title>${label}</title><style>body{margin:0}img{display:block;max-width:100%;height:auto}</style><img width="${image.readUInt32BE(16) / 2}" height="${image.readUInt32BE(20) / 2}" alt="${label}" src="data:image/png;base64,${image.toString("base64")}">`;
    const bytes = Buffer.byteLength(html);
    if (bytes > options.maxBytes)
      throw new Error(`Gallery snapshot (${bytes} B) exceeds --max-bytes ${options.maxBytes}.`);
    return { html, bytes, rawBytes: bytes, compressed: false };
  } finally {
    await browser.close();
  }
}

/** Builds one real gallery entry into a self-contained offline HTML card. */
export async function buildGalleryCard(options: RenderCardOptions): Promise<RenderCardResult> {
  const started = performance.now();
  if (options.snapshot && playwrightRefusedHere()) throw new Error(NO_PLAYWRIGHT_ON_MACS);
  const checkout = readCardSourceState(webviewsRoot);
  ensureGeneratedStrings();
  const resolved = await resolveEntryFile(options.entry);
  if (resolved.host === "native") {
    throw new Error(
      `${options.entry} is a native Swift view entry (host: "native"); use Prototypes/UiLayerHost (RFD 0285) for Swift views.`,
    );
  }
  const sourceText = fs.readFileSync(resolved.absPath, "utf8");
  const needsPaneCss = resolved.host === "agent-pane" || /\bpane\s*:\s*true\b/.test(sourceText);
  if (options.setup && (!options.snapshot || resolved.host !== "agent-pane")) {
    throw new Error("--setup is only supported for agent-pane snapshots");
  }
  const look = options.setup ? snapshotLook(lookFromSetup(path.resolve(options.setup))) : undefined;
  const { dark, light } = selectThemes(options.darkTheme, options.lightTheme, look);

  const exportedAt = sourceText.indexOf("export default");
  const titleMatch =
    (exportedAt >= 0 ? /\btitle\s*:\s*"([^"]+)"/.exec(sourceText.slice(exportedAt)) : null) ??
    /\btitle\s*:\s*"([^"]+)"/.exec(sourceText);
  const baseTitle = titleMatch?.[1] ?? options.entry;
  const cardTitle = options.variant ? `${baseTitle} — ${options.variant}` : baseTitle;

  const output = await build({
    configFile: false,
    root: webviewsRoot,
    base: "./",
    logLevel: "error",
    oxc: { jsx: { development: false } },
    define: {
      ...base.define,
      "process.env.NODE_ENV": JSON.stringify("production"),
    },
    resolve: base.resolve,
    plugins: [
      galleryCardPlugin({
        entryId: options.entry,
        entryRelPath: resolved.relPath,
        entryAbsPath: resolved.absPath,
        host: resolved.host,
        needsPaneCss,
        darkTheme: dark,
        lightTheme: light,
        look,
        options: { ...options, darkTheme: dark.name, lightTheme: light.name },
      }),
      artifactRuntimeVite(),
      react(),
      jsonDevSourceMap(),
      tailwindcss(),
      packedShikiData(),
    ],
    build: {
      write: false,
      minify: !options.snapshot,
      sourcemap: false,
      cssCodeSplit: false,
      assetsInlineLimit: 100_000_000,
      rolldownOptions: {
        input: CARD_ENTRY_ID,
        output: {
          format: "iife",
          name: "CmuxGalleryCard",
        },
      },
    },
  });

  const outputs = Array.isArray(output) ? output : [output];
  let js = "";
  const cssParts: string[] = [];
  for (const item of outputs) {
    if (!("output" in item)) continue;
    for (const chunk of item.output) {
      if (chunk.type === "chunk" && chunk.isEntry) js = chunk.code;
      else if (chunk.type === "asset" && chunk.fileName.endsWith(".css")) {
        cssParts.push(typeof chunk.source === "string" ? chunk.source : Buffer.from(chunk.source).toString("utf8"));
      }
    }
  }
  if (!js) throw new Error(`Vite build for ${options.entry} produced no entry script.`);

  const document = assembleCardHtml({
    title: cardTitle,
    css: cssParts.join("\n"),
    js,
    compress: options.snapshot ? "never" : options.compress,
    maxBytes: options.snapshot ? Infinity : options.maxBytes,
  });
  const assembled = options.snapshot ? await snapshotCard(document.html, cardTitle, options) : document;

  if (options.out) {
    fs.mkdirSync(path.dirname(path.resolve(options.out)), { recursive: true });
    fs.writeFileSync(options.out, assembled.html, "utf8");
  }

  return {
    entry: options.entry,
    variant: options.variant ?? "(default)",
    title: cardTitle,
    host: resolved.host,
    html: assembled.html,
    sha256: sha256(assembled.html),
    source: { ...checkout, entryPath: resolved.relPath, entrySha256: sha256(sourceText) },
    presentation: {
      requestedLocale: options.locale,
      requestedScheme: options.scheme,
      darkTheme: dark.name,
      lightTheme: light.name,
      width: options.width ?? null,
      bare: options.bare,
    },
    bytes: assembled.bytes,
    rawBytes: assembled.rawBytes,
    compressed: assembled.compressed,
    buildMs: Math.round(performance.now() - started),
    ...(options.out ? { out: path.resolve(options.out) } : {}),
  };
}

if (import.meta.main) {
  try {
    const options = parseRenderCardArgs(process.argv.slice(2));
    const result = await buildGalleryCard(options);
    if (options.json) {
      const { html: _html, ...summary } = result;
      process.stdout.write(`${JSON.stringify(summary, null, 2)}\n`);
    } else if (!options.out) {
      process.stdout.write(result.html);
    } else {
      process.stderr.write(
        `gallery:card built ${result.entry}${options.variant ? `/${options.variant}` : ""} -> ${result.out} (${(result.bytes / 1024).toFixed(1)} KiB${result.compressed ? `, gzipped from ${(result.rawBytes / 1024).toFixed(1)} KiB` : ""}, ${result.buildMs} ms)\n`,
      );
    }
  } catch (error) {
    process.stderr.write(`${error instanceof Error ? error.message : String(error)}\n`);
    process.exit(1);
  }
}
