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
import { readGoldenLooks } from "../../dev-server/goldenLooks";
import { jsonDevSourceMap } from "../../dev-server/jsonDevSourceMap.mjs";
import { packedShikiData } from "../packed-shiki-data.mjs";
import { DEFAULT_DARK_THEME, DEFAULT_LIGHT_THEME, type GhosttyTheme } from "../../src/gallery/theme/ghostty";
import type { GalleryEntry } from "../../src/gallery/format";
import { captureGalleryCard, parseViewport, type CaptureStep } from "./capture-card";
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
  /** Pair two variants of the same entry: two independent single-card builds, one per side. */
  pairVariants?: [string, string];
  /** Pair Dark and Light: the same entry built once per scheme, each side its own document. */
  pairSchemes?: boolean;
  /** Custom labels for the two paired panes (`[left, right]`). */
  labels?: [string, string];
  /** Discovery mode: list all entries or match entries covering the given file paths. */
  list?: boolean;
  forFiles?: string[];
  locale: string;
  scheme: "auto" | "dark" | "light";
  darkTheme: string;
  lightTheme: string;
  width?: string;
  bare: boolean;
  out?: string;
  /** Snap screenshot (.png) and/or interaction video (.mp4) of the built card. */
  screenshot?: string;
  video?: string;
  viewport?: { width: number; height: number };
  fps?: number;
  steps?: CaptureStep[];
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
  screenshot?: string;
  video?: string;
  captureMs?: number;
  paired?: { kind: "variants" | "schemes"; labels: [string, string] };
  /**
   * A paired build's two sides, each an independent single-card build (its own document, chip
   * host, experiment overrides and color scheme): pass the paths to `render({ pair })`.
   */
  pair?: [PairedSide, PairedSide];
};

export type PairedSide = { label: string; sha256: string; bytes: number; path?: string };

export type DiscoveredGalleryEntry = {
  id: string;
  path: string;
  host: GalleryHostKind;
  title: string;
  covers: string[];
  variants: string[];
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
  let pairVariants: [string, string] | undefined;
  let pairSchemes = false;
  let labels: [string, string] | undefined;
  let list = false;
  const forFiles: string[] = [];
  let locale = "en";
  let scheme: "auto" | "dark" | "light" = "auto";
  let darkTheme = DEFAULT_DARK_THEME;
  let lightTheme = DEFAULT_LIGHT_THEME;
  let width: string | undefined;
  let bare = false;
  let out: string | undefined;
  let screenshot: string | undefined;
  let video: string | undefined;
  let viewport: { width: number; height: number } | undefined;
  let fps: number | undefined;
  let steps: CaptureStep[] | undefined;
  let json = false;
  let compress: "auto" | "always" | "never" = "auto";
  let maxBytes = DEFAULT_MAX_HTML_BYTES;

  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i]!;
    if (arg === "--variant") {
      variant = argv[++i];
      if (!variant) throw new Error("--variant requires a value");
    } else if (arg === "--pair-variants") {
      const raw = argv[++i] ?? "";
      const parts = raw
        .split(",")
        .map((part) => part.trim())
        .filter(Boolean);
      if (parts.length !== 2) throw new Error("--pair-variants requires two comma-separated variant names (a,b)");
      pairVariants = [parts[0]!, parts[1]!];
    } else if (arg === "--pair-schemes") {
      pairSchemes = true;
    } else if (arg === "--labels") {
      const raw = argv[++i] ?? "";
      const parts = raw
        .split(",")
        .map((part) => part.trim())
        .filter(Boolean);
      if (parts.length !== 2) throw new Error("--labels requires two comma-separated labels (left,right)");
      labels = [parts[0]!, parts[1]!];
    } else if (arg === "--list") {
      list = true;
    } else if (arg === "--for") {
      const raw = argv[++i] ?? "";
      if (!raw) throw new Error("--for requires a file path");
      for (const piece of raw
        .split(",")
        .map((p) => p.trim())
        .filter(Boolean))
        forFiles.push(piece);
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
    } else if (arg === "--out" || arg === "-o") {
      out = argv[++i];
      if (!out) throw new Error(`${arg} requires a file path`);
    } else if (arg === "--screenshot") {
      screenshot = argv[++i];
      if (!screenshot) throw new Error("--screenshot requires a .png output path");
    } else if (arg === "--video") {
      video = argv[++i];
      if (!video) throw new Error("--video requires a .mp4 output path");
    } else if (arg === "--viewport") {
      viewport = parseViewport(argv[++i] ?? "");
    } else if (arg === "--fps") {
      const parsed = Number(argv[++i]);
      if (!Number.isFinite(parsed) || parsed < 1 || parsed > 60) throw new Error("--fps must be between 1 and 60");
      fps = Math.round(parsed);
    } else if (arg === "--steps") {
      const raw = argv[++i] ?? "";
      let parsed: unknown;
      try {
        parsed = JSON.parse(raw);
      } catch (err) {
        throw new Error(`--steps must be valid JSON array: ${err instanceof Error ? err.message : String(err)}`);
      }
      if (!Array.isArray(parsed)) throw new Error("--steps must be a JSON array of capture steps");
      steps = parsed as CaptureStep[];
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

  if (pairVariants && pairSchemes) {
    throw new Error("Pass either --pair-variants or --pair-schemes, not both.");
  }
  const discovery = list || forFiles.length > 0;
  if (!discovery && !target) throw new Error(`Missing gallery entry id.\n${usage()}`);
  const slash = target.indexOf("/");
  const entry = slash >= 0 ? target.slice(0, slash) : target;
  const inlineVariant = slash >= 0 ? target.slice(slash + 1) : undefined;
  return {
    entry,
    variant: variant ?? inlineVariant,
    ...(pairVariants ? { pairVariants } : {}),
    ...(pairSchemes ? { pairSchemes } : {}),
    ...(labels ? { labels } : {}),
    ...(list ? { list } : {}),
    ...(forFiles.length > 0 ? { forFiles } : {}),
    locale,
    scheme,
    darkTheme,
    lightTheme,
    width,
    bare,
    out,
    ...(screenshot ? { screenshot } : {}),
    ...(video ? { video } : {}),
    ...(viewport ? { viewport } : {}),
    ...(fps ? { fps } : {}),
    ...(steps ? { steps } : {}),
    json,
    compress,
    maxBytes,
  };
}

function usage(): string {
  return [
    "Usage: bun run gallery:card <entry>[/<variant>] [options]",
    "       bun run gallery:card --list [--json]",
    "       bun run gallery:card --for <file> [--for <file2> ...] [--json]",
    "  --variant <name>            initial variant (or pass <entry>/<variant>)",
    "  --pair-variants <a,b>       build variants a and b as two independent cards (--out X.html writes X.left/right.html for render({pair}))",
    "  --pair-schemes              build the entry once in Dark and once in Light, as two independent cards",
    "  --labels <left,right>       labels for paired panes (default: variant names or Dark,Light)",
    "  --scheme <auto|dark|light>  initial appearance (default: auto, follows chat pane)",
    "  --dark-theme <name>         Ghostty dark theme name",
    "  --light-theme <name>        Ghostty light theme name",
    "  --width <px|narrow|normal|wide|full>  optional stage width constraint",
    "  --bare                      omit the interactive variant/theme preview bar",
    "  --out, -o <file.html>       write self-contained HTML to a file (pass to cmux.render({ path }))",
    "  --screenshot <file.png>     snap a PNG of the rendered card via cmux-browser-host",
    "  --video <file.mp4>          snap an H.264 MP4 walkthrough of the rendered card via cmux-browser-host",
    "  --viewport <WxH>            capture viewport size (default: 720x420, or 1120x440 when paired)",
    "  --fps <N>                   video framerate 1..60 (default: 10)",
    "  --steps <json>              JSON array of capture steps [{click?, fill?, select?, waitMs?}]",
    "  --list                      list available web gallery entries",
    "  --for <file>                find gallery entries covering the given source file(s)",
    "  --json                      print JSON metadata to stdout",
    "  --compress                  always gzip+DecompressionStream the JS payload",
    "  --no-compress               never gzip-wrap the JS payload",
    "  --max-bytes <N>             size cap in UTF-8 bytes (default: 1048576)",
  ].join("\n");
}

function normalizeCoverPath(raw: string): string {
  return raw
    .trim()
    .replace(/\\/g, "/")
    .replace(/#.*$/, "")
    .replace(/^.*\/webviews\/src\//, "")
    .replace(/^webviews\/src\//, "")
    .replace(/^src\//, "")
    .replace(/^\.\//, "");
}

function parseEntryMetaFromSource(id: string, relPath: string, source: string): DiscoveredGalleryEntry {
  const host = detectGalleryHost(source) ?? "component";
  const exportedAt = source.indexOf("export default");
  const tail = exportedAt >= 0 ? source.slice(exportedAt) : source;
  const title = /\btitle\s*:\s*"([^"]+)"/.exec(tail)?.[1] ?? id;
  const coversMatch = /\bcovers\s*:\s*\[([^\]]*)\]/s.exec(tail)?.[1] ?? "";
  const covers = Array.from(coversMatch.matchAll(/["']([^"']+)["']/g), (m) => m[1]!);
  const variantsBlock = /\bvariants\s*:\s*\{([\s\S]*)\}/.exec(tail)?.[1] ?? "";
  const variants = Array.from(
    variantsBlock.matchAll(/^\s{4}(?:"([a-z0-9-]+)"|([a-z0-9-]+))\s*:/gm),
    (m) => m[1] ?? m[2]!,
  );
  return { id, path: relPath, host, title, covers, variants };
}

/** Lists web gallery entries from the index, optionally filtered to those covering `forFiles`. */
export function discoverGalleryEntries(forFiles?: readonly string[]): DiscoveredGalleryEntry[] {
  const index = readEntryIndex();
  const wanted = (forFiles ?? []).map(normalizeCoverPath).filter(Boolean);
  const entries: DiscoveredGalleryEntry[] = [];
  for (const [id, relPath] of Object.entries(index)) {
    const absPath = path.join(webviewsRoot, relPath);
    if (!fs.existsSync(absPath)) continue;
    const source = fs.readFileSync(absPath, "utf8");
    const meta = parseEntryMetaFromSource(id, relPath, source);
    if (meta.host === "native") continue;
    if (wanted.length === 0) {
      entries.push(meta);
      continue;
    }
    const normalizedCovers = meta.covers.map(normalizeCoverPath);
    const normalizedRel = normalizeCoverPath(relPath);
    const matched = wanted.some((file) => {
      if (file === normalizedRel) return true;
      return normalizedCovers.some(
        (cover) => cover === file || file.endsWith(`/${cover}`) || cover.endsWith(`/${file}`),
      );
    });
    if (matched) entries.push(meta);
  }
  return entries.sort((a, b) => a.id.localeCompare(b.id));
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

function selectThemes(darkName: string, lightName: string): { dark: GhosttyTheme; light: GhosttyTheme } {
  const shipped = readShippedThemes();
  const byName = new Map(shipped.map((theme) => [theme.name, theme]));
  const dark = byName.get(darkName) ?? byName.get(DEFAULT_DARK_THEME);
  const light = byName.get(lightName) ?? byName.get(DEFAULT_LIGHT_THEME);
  if (!dark) throw new Error(`No shipped Ghostty dark theme named ${JSON.stringify(darkName)}`);
  if (!light) throw new Error(`No shipped Ghostty light theme named ${JSON.stringify(lightName)}`);
  return { dark, light };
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
  const mountHostExpr = spec ? `(variant, context) => ${spec.exportName}(variant as never, context)` : "undefined";
  const paneStringsExpr = input.needsPaneCss ? "installPaneStrings" : "undefined";
  const bootConfig = {
    initialVariant: input.options.variant,
    initialScheme: input.options.scheme,
    darkThemeName: input.options.darkTheme,
    lightThemeName: input.options.lightTheme,
    width: input.options.width,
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

/** Builds one real gallery entry into a self-contained offline interactive HTML card. */
export async function buildGalleryCard(options: RenderCardOptions): Promise<RenderCardResult> {
  if (options.pairVariants || options.pairSchemes) return buildPairedGalleryCard(options);
  const started = performance.now();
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
  const { dark, light } = selectThemes(options.darkTheme, options.lightTheme);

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
        options,
      }),
      react(),
      jsonDevSourceMap(),
      tailwindcss(),
      packedShikiData(),
    ],
    build: {
      write: false,
      minify: true,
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

  const assembled = assembleCardHtml({
    title: cardTitle,
    css: cssParts.join("\n"),
    js,
    compress: options.compress,
    maxBytes: options.maxBytes,
  });

  if (options.out) {
    fs.mkdirSync(path.dirname(path.resolve(options.out)), { recursive: true });
    fs.writeFileSync(options.out, assembled.html, "utf8");
  }

  let captured: { screenshot?: string; video?: string; captureMs?: number } | undefined;
  if (options.screenshot || options.video) {
    captured = await captureGalleryCard({
      html: assembled.html,
      screenshot: options.screenshot,
      video: options.video,
      viewport: options.viewport ?? { width: 720, height: 420 },
      fps: options.fps,
      steps: options.steps,
    });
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
    ...(captured?.screenshot ? { screenshot: captured.screenshot } : {}),
    ...(captured?.video ? { video: captured.video } : {}),
    ...(captured?.captureMs !== undefined ? { captureMs: captured.captureMs } : {}),
  };
}

/** `card.html` -> `card.<side>.html`: where a paired build writes each side. */
export function pairedSidePath(out: string, side: "left" | "right"): string {
  const ext = path.extname(out);
  return `${ext ? out.slice(0, -ext.length) : out}.${side}${ext || ".html"}`;
}

/**
 * A review/capture page showing two built cards side by side, each in its own sandboxed frame.
 * Only the trusted capture layer and a person's browser load it; a chat card gets the two side
 * files through `render({ pair })`, whose renderer gives each its own frame.
 */
export function composePairReviewHtml(title: string, labels: [string, string], sides: [string, string]): string {
  const pane = (label: string, html: string) =>
    `<section><div class="label">${escapeHtmlText(label)}</div><iframe sandbox="allow-scripts" srcdoc="${html
      .replace(/&/g, "&amp;")
      .replace(/"/g, "&quot;")}"></iframe></section>`;
  return [
    `<!doctype html><html data-gallery-card-ready="1"><head><meta charset="utf-8"><title>${escapeHtmlText(title)}</title>`,
    "<style>body{margin:0;font:12px -apple-system,system-ui,sans-serif;background:Canvas;color:CanvasText}",
    "main{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:12px;padding:12px}",
    "@media (max-width:560px){main{grid-template-columns:minmax(0,1fr)}}",
    ".label{font-weight:600;opacity:.7;padding:0 0 6px}iframe{display:block;width:100%;height:380px;border:0}</style>",
    `</head><body><main id="root">${pane(labels[0], sides[0])}${pane(labels[1], sides[1])}</main></body></html>`,
  ].join("");
}

/**
 * A pair is two single-card builds, never two React roots in one document (HQ#57760): each
 * side keeps its own chip host, experiment overrides, `matchMedia` and color-scheme rules, so
 * each side is byte-for-byte the card a single build of it makes, in either order.
 */
async function buildPairedGalleryCard(options: RenderCardOptions): Promise<RenderCardResult> {
  const started = performance.now();
  const kind = options.pairVariants ? ("variants" as const) : ("schemes" as const);
  const labels: [string, string] = options.labels ?? options.pairVariants ?? ["Dark", "Light"];
  const {
    pairVariants: _pairVariants,
    labels: _labels,
    out: _out,
    screenshot: _screenshot,
    video: _video,
    ...single
  } = options;
  const sideOptions = ([0, 1] as const).map((index): RenderCardOptions => ({
    ...single,
    pairSchemes: false,
    ...(options.pairVariants
      ? { variant: options.pairVariants[index] }
      : { scheme: index === 0 ? ("dark" as const) : ("light" as const) }),
  }));
  const left = await buildGalleryCard(sideOptions[0]!);
  const right = await buildGalleryCard(sideOptions[1]!);
  const baseTitle = options.pairVariants ? left.title.slice(0, -` — ${options.pairVariants[0]}`.length) : left.title;
  const title = `${baseTitle} — ${labels[0]} vs ${labels[1]}`;
  const html = composePairReviewHtml(title, labels, [left.html, right.html]);
  const paths = options.out
    ? ([pairedSidePath(options.out, "left"), pairedSidePath(options.out, "right")] as const)
    : undefined;
  if (paths) {
    fs.mkdirSync(path.dirname(path.resolve(paths[0])), { recursive: true });
    fs.writeFileSync(paths[0], left.html, "utf8");
    fs.writeFileSync(paths[1], right.html, "utf8");
  }
  let captured: { screenshot?: string; video?: string; captureMs?: number } | undefined;
  if (options.screenshot || options.video) {
    captured = await captureGalleryCard({
      html,
      screenshot: options.screenshot,
      video: options.video,
      viewport: options.viewport ?? { width: 1120, height: 440 },
      fps: options.fps,
      steps: options.steps,
    });
  }
  const side = (result: RenderCardResult, index: 0 | 1): PairedSide => ({
    label: labels[index],
    sha256: result.sha256,
    bytes: result.bytes,
    ...(paths ? { path: path.resolve(paths[index]) } : {}),
  });
  const { out: _leftOut, ...leftSummary } = left;
  return {
    ...leftSummary,
    variant: options.pairVariants ? `${options.pairVariants[0]},${options.pairVariants[1]}` : left.variant,
    title,
    html,
    sha256: sha256(html),
    presentation: { ...left.presentation, requestedScheme: options.scheme },
    bytes: left.bytes + right.bytes,
    rawBytes: left.rawBytes + right.rawBytes,
    compressed: left.compressed || right.compressed,
    buildMs: Math.round(performance.now() - started),
    ...(captured?.screenshot ? { screenshot: captured.screenshot } : {}),
    ...(captured?.video ? { video: captured.video } : {}),
    ...(captured?.captureMs !== undefined ? { captureMs: captured.captureMs } : {}),
    paired: { kind, labels },
    pair: [side(left, 0), side(right, 1)],
  };
}

if (import.meta.main) {
  try {
    const options = parseRenderCardArgs(process.argv.slice(2));
    if (options.list || options.forFiles?.length) {
      const found = discoverGalleryEntries(options.forFiles);
      if (options.json) {
        process.stdout.write(`${JSON.stringify(found, null, 2)}\n`);
      } else if (found.length === 0) {
        process.stdout.write("No matching web gallery entries found.\n");
      } else {
        for (const item of found) {
          const vars = item.variants.length ? ` [${item.variants.join(", ")}]` : "";
          process.stdout.write(`${item.id} (${item.host})${vars} — ${item.title}\n`);
        }
      }
      process.exit(0);
    }
    const result = await buildGalleryCard(options);
    if (options.json) {
      const { html: _html, ...summary } = result;
      process.stdout.write(`${JSON.stringify(summary, null, 2)}\n`);
    } else if (!options.out && !options.screenshot && !options.video) {
      process.stdout.write(result.html);
    } else {
      const parts: string[] = [];
      if (result.out) parts.push(`card=${result.out}`);
      if (result.pair?.[0].path && result.pair[1].path)
        parts.push(
          `pair=${result.pair[0].path},${result.pair[1].path} (render({ pair: [{ path, label }, { path, label }] }))`,
        );
      if (result.screenshot) parts.push(`screenshot=${result.screenshot}`);
      if (result.video) parts.push(`video=${result.video}`);
      process.stderr.write(
        `gallery:card ${result.entry}${result.variant !== "(default)" ? `/${result.variant}` : ""} -> ${parts.join(" ")} (${(result.bytes / 1024).toFixed(1)} KiB${result.compressed ? `, gzipped from ${(result.rawBytes / 1024).toFixed(1)} KiB` : ""}, build ${result.buildMs} ms${result.captureMs !== undefined ? `, capture ${result.captureMs} ms` : ""})\n`,
      );
    }
  } catch (error) {
    process.stderr.write(`${error instanceof Error ? error.message : String(error)}\n`);
    process.exit(1);
  }
}
