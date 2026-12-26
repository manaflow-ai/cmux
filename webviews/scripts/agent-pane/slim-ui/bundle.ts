/// <reference types="bun" />
// Fast cached esbuild bundler + static HTTP server for `acpmux-preview` (`bun run slim-ui`).
// Reuses the existing `scripts/agent-pane/` plugins (`artifactRuntimePlugin`, `tailwindPlugin`,
// `jsonParsePlugin`, `katexStylePlugin`) so there is zero redundant build logic, while skipping
// the slow Babel React Compiler pass (~51s -> ~1.8s cold, ~20ms cached warm hit).
import { build, type Plugin } from "esbuild";
import fs from "node:fs";
import path from "node:path";
import { artifactRuntimePlugin } from "../artifactRuntimePlugin.mjs";
import { tailwindPlugin } from "../tailwindCompile.mjs";
import { jsonParsePlugin } from "../jsonParsePlugin.mjs";
import { katexStylePlugin } from "../katexStylePlugin.mjs";

type BundleManifest = {
  version: number;
  entry: string;
  inputs: Record<string, { mtimeMs: number; size: number }>;
};

const MANIFEST_VERSION = 1;
const PRODUCTION_ENV = JSON.stringify({ DEV: false, PROD: true, MODE: "production", SSR: false });

const viteGlobPlugin: Plugin = {
  name: "slim-ui-vite-glob",
  setup(b) {
    // Expand Vite's eager `import.meta.glob(".../*.json", { eager: true })` in acpmux-preview/fixtures.ts
    // so esbuild bundles work both in chrome-free slim mode and interactive preview mode.
    b.onLoad({ filter: /acpmux-preview[/\\]fixtures\.ts$/ }, (args) => {
      const source = fs.readFileSync(args.path, "utf8");
      const dir = path.dirname(args.path);
      const replaced = source.replace(
        /import\.meta\.glob(?:<[^>]+>)?\(\s*"([^"]+\*\.json)"\s*,\s*\{\s*eager:\s*true\s*\}\s*\)/g,
        (_match, pattern: string) => {
          const globDir = path.resolve(dir, path.dirname(pattern));
          const entries: Record<string, { default: unknown }> = {};
          if (fs.existsSync(globDir)) {
            for (const name of fs.readdirSync(globDir).sort()) {
              if (!name.endsWith(".json")) continue;
              const key = `${path.dirname(pattern)}/${name}`;
              entries[key] = { default: JSON.parse(fs.readFileSync(path.join(globDir, name), "utf8")) };
            }
          }
          return JSON.stringify(entries);
        },
      );
      return { contents: replaced, loader: "ts" };
    });
  },
};

const viteRawPlugin: Plugin = {
  name: "slim-ui-vite-raw",
  setup(b) {
    b.onResolve({ filter: /\?raw$/ }, (args) => ({
      path: path.resolve(args.resolveDir, args.path.slice(0, -4)),
      namespace: "slim-ui-vite-raw",
    }));
    b.onLoad({ filter: /.*/, namespace: "slim-ui-vite-raw" }, (args) => ({
      contents: fs.readFileSync(args.path, "utf8"),
      loader: "text",
    }));
  },
};

function isCacheFresh(cacheDir: string, webviewsRoot: string, entryRel: string): boolean {
  const manifestPath = path.join(cacheDir, "manifest.json");
  const indexPath = path.join(cacheDir, "index.html");
  const mainJs = path.join(cacheDir, "main.js");
  if (!fs.existsSync(manifestPath) || !fs.existsSync(indexPath) || !fs.existsSync(mainJs)) {
    return false;
  }
  try {
    const manifest = JSON.parse(fs.readFileSync(manifestPath, "utf8")) as BundleManifest;
    if (manifest.version !== MANIFEST_VERSION || manifest.entry !== entryRel) return false;
    const entries = Object.entries(manifest.inputs);
    if (entries.length === 0) return false;
    for (const [relPath, expected] of entries) {
      const fullPath = path.resolve(webviewsRoot, relPath);
      const stat = fs.statSync(fullPath);
      if (Math.trunc(stat.mtimeMs) !== Math.trunc(expected.mtimeMs) || stat.size !== expected.size) {
        return false;
      }
    }
    return true;
  } catch {
    return false;
  }
}

export type SlimBundleResult = {
  outDir: string;
  cacheHit: boolean;
  buildMs: number;
};

/**
 * Ensures the slim `acpmux-preview` bundle exists and is up to date.
 * Reuses the cached bundle when every `metafile.inputs` file matches its `mtimeMs` + `size`.
 */
export async function ensureSlimPreviewBundle(options: {
  webviewsRoot: string;
  cacheDir?: string;
  noCache?: boolean;
}): Promise<SlimBundleResult> {
  const started = performance.now();
  const webviewsRoot = path.resolve(options.webviewsRoot);
  const outDir = path.resolve(options.cacheDir ?? path.join(webviewsRoot, "node_modules/.cache/slim-ui-bundle"));
  const entryRel = "src/agent-session/acpmux-preview/main.tsx";
  const entryAbs = path.join(webviewsRoot, entryRel);

  if (!options.noCache && isCacheFresh(outDir, webviewsRoot, entryRel)) {
    return {
      outDir,
      cacheHit: true,
      buildMs: Math.round(performance.now() - started),
    };
  }

  fs.mkdirSync(outDir, { recursive: true });
  const result = await build({
    entryPoints: [entryAbs],
    absWorkingDir: webviewsRoot,
    bundle: true,
    format: "esm",
    platform: "browser",
    target: "es2022",
    outdir: outDir,
    splitting: true,
    entryNames: "main",
    chunkNames: "chunks/[name]-[hash]",
    metafile: true,
    minify: false,
    legalComments: "none",
    logLevel: "error",
    loader: {
      ".png": "dataurl",
      ".woff2": "dataurl",
      ".woff": "dataurl",
      ".ttf": "dataurl",
      ".svg": "dataurl",
    },
    define: {
      "process.env.NODE_ENV": '"production"',
      "import.meta.env": PRODUCTION_ENV,
    },
    plugins: [
      viteGlobPlugin,
      viteRawPlugin,
      artifactRuntimePlugin(),
      tailwindPlugin,
      jsonParsePlugin,
      katexStylePlugin({ split: true }),
    ],
  });

  const hasCss = fs.existsSync(path.join(outDir, "main.css"));
  const html = `<!doctype html>
<html lang="en">
  <head>
    <meta charset="UTF-8" />
    <meta name="viewport" content="width=device-width, initial-scale=1.0" />
    <title>cmux Slim UI Preview</title>
    ${hasCss ? '<link rel="stylesheet" href="./main.css" />' : ""}
  </head>
  <body>
    <div id="root"></div>
    <script type="module" src="./main.js"></script>
  </body>
</html>
`;
  fs.writeFileSync(path.join(outDir, "index.html"), html, "utf8");

  const inputs: BundleManifest["inputs"] = {};
  for (const inputPath of Object.keys(result.metafile?.inputs ?? {})) {
    let normalized = inputPath;
    if (normalized.startsWith("slim-ui-vite-raw:")) {
      normalized = path.relative(webviewsRoot, normalized.slice("slim-ui-vite-raw:".length));
    } else if (normalized.includes(":")) {
      continue;
    }
    const full = path.resolve(webviewsRoot, normalized);
    try {
      const stat = fs.statSync(full);
      inputs[normalized] = { mtimeMs: Math.trunc(stat.mtimeMs), size: stat.size };
    } catch {
      // Ignore transient/virtual inputs.
    }
  }
  const manifest: BundleManifest = { version: MANIFEST_VERSION, entry: entryRel, inputs };
  fs.writeFileSync(path.join(outDir, "manifest.json"), JSON.stringify(manifest), "utf8");

  return {
    outDir,
    cacheHit: false,
    buildMs: Math.round(performance.now() - started),
  };
}

const MIME_TYPES: Record<string, string> = {
  ".html": "text/html; charset=utf-8",
  ".js": "text/javascript; charset=utf-8",
  ".mjs": "text/javascript; charset=utf-8",
  ".css": "text/css; charset=utf-8",
  ".json": "application/json; charset=utf-8",
  ".svg": "image/svg+xml",
  ".png": "image/png",
  ".woff2": "font/woff2",
  ".woff": "font/woff",
  ".ttf": "font/ttf",
  ".wasm": "application/wasm",
};

/** Serves a built slim-ui preview directory on `127.0.0.1:0` in milliseconds. */
export function serveSlimPreviewBundle(distDir: string): { url: string; port: number; stop(): void } {
  const root = path.resolve(distDir);
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch(request) {
      const url = new URL(request.url);
      let reqPath = decodeURIComponent(url.pathname);
      if (reqPath === "/" || reqPath === "") reqPath = "/index.html";
      const target = path.resolve(root, `.${reqPath}`);
      if (!target.startsWith(root + path.sep) && target !== root) {
        return new Response("Forbidden", { status: 403 });
      }
      if (!fs.existsSync(target) || fs.statSync(target).isDirectory()) {
        return new Response("Not Found", { status: 404 });
      }
      const ext = path.extname(target).toLowerCase();
      return new Response(Bun.file(target), {
        headers: {
          "content-type": MIME_TYPES[ext] ?? "application/octet-stream",
          "cache-control": "no-store",
        },
      });
    },
  });

  const port = server.port ?? 0;
  return {
    port,
    url: `http://127.0.0.1:${port}/`,
    stop() {
      void server.stop(true);
    },
  };
}
