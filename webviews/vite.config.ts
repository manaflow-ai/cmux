import { artifactRuntimeVite } from "./scripts/agent-pane/artifactRuntimePlugin.mjs";
import { reactWithCompiler } from "./reactCompiler.mjs";
import tailwindcss from "@tailwindcss/vite";
import { defineConfig, type Plugin } from "vite-plus";
import { cmuxCheckConfig } from "../config/vite-plus/check";
import { fileURLToPath } from "node:url";
import { cmuxDevServer, DEV_SERVER_PORT } from "./dev-server/plugins";
import { viteCacheDir } from "./dev-server/viteCacheDir.mjs";
import { jsonDevSourceMap } from "./dev-server/jsonDevSourceMap.mjs";
import { bundleMetafile } from "./scripts/bundle-metafile.mjs";
import { packedShikiData, UNPACK_MODULE } from "./scripts/packed-shiki-data.mjs";

const outDir = process.env.CMUX_WEBVIEWS_OUT_DIR ?? "../Resources/markdown-viewer/webviews-app";
// The code editor's copy of Pierre's extension map (pages/editor/pierre-filetypes.d.ts). The query
// makes it a module of its own, so the diff viewer's `diff-vendor` chunk does not change.
const PIERRE_FILETYPES_QUERY = "?cmux-editor";
const pierreFiletypes =
  fileURLToPath(new URL("./node_modules/@pierre/diffs/dist/utils/getFiletypeFromFileName.js", import.meta.url)) +
  PIERRE_FILETYPES_QUERY;
const monacoVimSource = fileURLToPath(new URL("./node_modules/monaco-vim/src/index.ts", import.meta.url));
const vimShiftCommand = fileURLToPath(new URL("./src/pages/editor/vimShiftCommand.ts", import.meta.url));

/** Specifier filter pushed into Rolldown so non-matching imports never cross into JS. */
const EDITOR_OWN_COPIES_SPECIFIER = /(?:^|\/)(?:pageStreams|desktop|detect|pack)(?:\.(?:ts|js|css))?$/;

/** CSS code filter for @tailwindcss/vite:generate:build: any Tailwind v4 directive, @import, or theme(). */
const TAILWIND_CSS_CODE_FILTER =
  /@(?:import|tailwind|apply|theme|utility|variant|custom-variant|plugin|config|reference|source)\b|\btheme\(/;

function tailwindWithBuildFilter(options?: Parameters<typeof tailwindcss>[0]) {
  return tailwindcss(options).map((plugin) => {
    if (plugin.name !== "@tailwindcss/vite:generate:build") return plugin;
    const transform = plugin.transform;
    if (!transform || typeof transform !== "object" || !transform.filter) return plugin;
    return {
      ...plugin,
      transform: {
        ...transform,
        filter: {
          ...transform.filter,
          code: TAILWIND_CSS_CODE_FILTER,
        },
      },
    };
  });
}

export default defineConfig({
  cacheDir: viteCacheDir,
  // `vp check` reads `lint` and `fmt` from here; `vite build` ignores them.
  // ts-rs emits src/diff/generated; scripts/generate-diff-sidecar-types.sh --check
  // owns it. Stylesheets are inlined verbatim into the shipped agent pane, so
  // reformatting them would change the bundle for no behavior change.
  // The handoff schema is a published wire fixture; schema.test.ts verifies its exact bytes.
  ...cmuxCheckConfig({
    effectCleanupPlugin: fileURLToPath(new URL("./scripts/lint/effect-cleanup.mjs", import.meta.url)),
    perfPlugin: fileURLToPath(new URL("./scripts/lint/perf-footguns.mjs", import.meta.url)),
    a11yPlugin: fileURLToPath(new URL("./scripts/lint/aria-props.mjs", import.meta.url)),
    fmtIgnorePatterns: [
      "src/diff/generated/**",
      // A markdown test document: its exact syntax (*** rules, odd spacing) is what it tests.
      "src/gallery/fixtures/markdown-showcase.md",
      // Build output of scripts/pane-protocol-codegen.ts.
      "src/protocol/generated/**",
      // Build output of scripts/acpmux-protocol-codegen.ts.
      "src/agent-session/acpmux/protocol/generated/**",
      // Byte-identical copy of the Rust lane's emitted IR.
      "src/protocol/ir/**",
      "**/*.css",
      "src/agent-session/acpmux/handoff/schema/acpmux-schema.json",
      "src/agent-session/acpmux/icons/cmuxIcons.json",
      "src/agent-session/acpmux/icons/cmuxIconsCustom.json",
      // scripts/icons/build_pack.py --check owns the native/web catalog bytes.
      "src/agent-session/acpmux/icons/iconCatalog.json",
      // Gallery-only output of scripts/icons/build_pack.py.
      "src/agent-session/acpmux/icons/nekoCandidate.json",
      "src/agent-session/acpmux/icons/nekoRounds.json",
      // scripts/agent-icons/generate.py --check owns these bytes.
      "src/agent-session/shared/agentBrands.generated.ts",
      // Build output of scripts/pages/gen-design-scale.mjs.
      "src/ui/designTokens.generated.ts",
      // scripts/icon-picker/gen-emoji-data.mjs --check owns these bytes.
      "src/icon-picker/generated/**",
      // cmux-tui/bindings/codegen/page_router.py --check owns these bytes.
      "src/pages/shared/generated/**",
      // Gitignored output of scripts/gen-component-manifest.ts.
      "src/ui/components.generated.json",
      "src/ui/llms.txt",
      "src/ui/docs/**",
    ],
  }),
  define: {
    "process.env.NODE_ENV": JSON.stringify("production"),
  },
  resolve: {
    alias: [
      { find: "cmux:pierre-filetypes", replacement: pierreFiletypes },
      // The code editor's vim mode (src/pages/editor/vimMode.ts): monaco-vim from its TypeScript
      // source, on the page's Monaco 0.57. Its published dist inlines Monaco 0.33 internals, and its
      // imports name Monaco's pre-0.50 `esm/vs/...` paths.
      { find: /^monaco-vim$/, replacement: monacoVimSource },
      { find: /^monaco-editor\/esm\/vs\/editor\/editor\.api$/, replacement: "monaco-editor/editor/editor.api.js" },
      { find: /^monaco-editor\/esm\/vs\/editor\/common\/commands\/shiftCommand$/, replacement: vimShiftCommand },
    ],
  },
  // `bun run dev`: every surface on one port (dev-server/plugins.ts). Build ignores it.
  server: { host: "127.0.0.1", port: DEV_SERVER_PORT, strictPort: true },
  plugins: [
    bundleMetafile(process.env.CMUX_WEBVIEWS_METAFILE),
    artifactRuntimeVite({ metafile: process.env.CMUX_ARTIFACT_RUNTIME_METAFILE }),
    // Serve-only dev hosts (diff sidecar, markdown shell, agent pane pages); never in the build.
    ...cmuxDevServer(),
    // React Compiler: Babel by default, Oxc with CMUX_REACT_COMPILER=oxc (reactCompiler.mjs).
    ...reactWithCompiler(),
    // JSON imports without vite-plus's fallback source map, about 6x their size (dev-server/jsonDevSourceMap.mjs).
    jsonDevSourceMap(),
    // CMUX_GALLERY_STAGE_CSS=dev: the gallery scans' build keeps the dev server's CSS (vite.config.gallery.ts).
    // Filter @tailwindcss/vite:generate:build in Rust so plain CSS files without Tailwind directives
    // or @import rules (e.g. 102 Monaco stylesheets, KaTeX, plain component CSS) skip JS entirely.
    ...tailwindWithBuildFilter(process.env.CMUX_GALLERY_STAGE_CSS === "dev" ? { optimize: false } : undefined),
    // Shiki's grammars and themes and Monaco's UI strings stored deflated, inflated on import
    // (CMUX-570, app size).
    packedShikiData(),
    {
      // Vite writes root-absolute script URLs into `diff-page.html` and `markdown-page.html`; make
      // them relative to the page so the entry and its chunks resolve under any base
      // (cmux-page://cmux.diff/ and cmux.markdown/ serve the webviews-app directory as their root).
      name: "cmux-diff-page-relative-entry",
      apply: "build",
      transformIndexHtml: {
        order: "post",
        handler: (html: string) => html.replace(/(src|href)="\/(chunks|assets)\//g, '$1="./$2/'),
      },
    },
    {
      // The code editor's own copies of the few small modules it shares with the diff and markdown
      // pages outside the `pickerModel` chunk (page streams, the desktop layer, the language
      // detector and pack): an
      // import from src/pages/editor/ gets the module under a query, a module of its own, so those
      // pages' chunks stay byte for byte as they were (test/editor-csp.test.ts checks the first
      // loads). The cost is a few kilobytes inside the editor's chunks.
      name: "cmux-editor-own-copies",
      apply: "build",
      enforce: "pre",
      resolveId: {
        // Only specifiers that can resolve to EDITOR_OWN_COPIES cross the Rust->JS boundary.
        filter: {
          id: EDITOR_OWN_COPIES_SPECIFIER,
        },
        async handler(source, importer, options) {
          // An editor module, or one of the editor's copies (desktop.ts importing desktop.css).
          const fromEditor = importer?.includes("/src/pages/editor/") || importer?.endsWith(PIERRE_FILETYPES_QUERY);
          if (!importer || !fromEditor || source.includes("?")) return null;
          const resolved = await this.resolve(source, importer, { ...options, skipSelf: true });
          if (!resolved || !EDITOR_OWN_COPIES.test(resolved.id)) return null;
          return { ...resolved, id: `${resolved.id}${PIERRE_FILETYPES_QUERY}` };
        },
      },
    } satisfies Plugin,
    {
      // KaTeX's @font-face rules list woff2, woff and ttf; WebKit and Chromium read woff2, so the
      // fallbacks are dropped and never emitted (about 0.8 MB of the app; the agent pane's
      // katexStylePlugin.mjs does the same). A KaTeX whose rules no longer match fails the build.
      name: "cmux-katex-woff2-only",
      apply: "build",
      // Before Vite's CSS plugin turns the url()s into asset references.
      enforce: "pre",
      transform: {
        filter: {
          id: /\/katex\/dist\/katex\.min\.css$/,
        },
        handler(code, id) {
          if (!id.endsWith("/katex/dist/katex.min.css")) return null;
          let fonts = 0;
          const out = code.replace(
            /src:url\((fonts\/[^)]+\.woff2)\) format\("woff2"\)(?:,url\([^)]+\) format\("[^"]+"\))+/g,
            (_, file) => {
              fonts += 1;
              return `src:url(${file}) format("woff2")`;
            },
          );
          if (!fonts || /\.(woff|ttf)\)/.test(out))
            throw new Error("cmux-katex-woff2-only: KaTeX's @font-face rules changed; update the pattern");
          return { code: out, map: null };
        },
      },
    },
    {
      // `@pierre/diffs` declares `sideEffects: false`, which is right for the
      // main-thread exports but tree-shakes the worker entry (a self-registering
      // `onmessage` script with no exports) down to an empty chunk.
      name: "cmux-diff-worker-side-effects",
      transform: {
        filter: {
          id: /\/@pierre\/diffs\/dist\/worker\/worker\.js$/,
        },
        handler(code, id) {
          if (id.endsWith("/@pierre/diffs/dist/worker/worker.js")) {
            return { code, map: null, moduleSideEffects: true };
          }
          return null;
        },
      },
    },
  ],
  build: {
    emptyOutDir: true,
    outDir,
    // The macOS app supplies its own host HTML (the CLI builds the diff viewer
    // page; build-webviews-app.sh writes agent-session.html) and loads
    // `main.mjs` as the module entry, so there is no Vite HTML entry. We drive
    // the build from a single JS entry via `rolldownOptions.input` instead of
    // library mode. Dropping `build.lib` + `inlineDynamicImports` lets Rolldown
    // split each surface (diff viewer vs agent session) and shared vendor code
    // into separate chunks that load on demand via relative `import()`. Both
    // serving paths already handle sibling chunks: the diff viewer custom
    // scheme registers every emitted `.js`/`.mjs`, and the agent-session file
    // load grants read access to the whole output directory.
    modulePreload: false,
    rolldownOptions: {
      // `diff-page.html` is the shared page host's diff entry (cmux-page://cmux.diff/): an HTML input
      // whose module entry is chunks/diff-page.mjs, sharing every chunk, the worker and the WASM.
      // `markdown-page.html` is the markdown editor's entry (cmux-page://cmux.markdown/), the same way.
      // `editor-page.html` is the code editor's (cmux-page://cmux.editor/); Monaco loads lazily from
      // it, and `editor-worker` is Monaco's editor worker, emitted as chunks/editor-worker.mjs.
      input: {
        main: "src/main.tsx",
        "diff-worker": "src/diff-worker.ts",
        "diff-page": "diff-page.html",
        "markdown-page": "markdown-page.html",
        "editor-page": "editor-page.html",
        "editor-worker": "src/pages/editor/editor.worker.ts",
      },
      output: {
        format: "es",
        // `main.mjs` is the page entry the host HTML loads; the worker entry
        // sits under `chunks/` so `diffSurface.mjs` can spawn it as a sibling.
        entryFileNames: (chunk: { name: string }) => (chunk.name === "main" ? "main.mjs" : "chunks/[name].mjs"),
        // Stable (un-hashed) chunk names. The diff viewer copies these into its
        // long-lived `/tmp/cmux-diff-viewer-$uid/assets/cmux-webviews-app`
        // cache and overwrites in place via a size+mtime check; content hashes
        // would instead orphan a new ~10MB diff-vendor copy there on every
        // rebuild since nothing prunes that dir. The bundle is served via the
        // diff viewer custom scheme (fresh per-token registration) and a
        // versioned app-bundle file load, so content-hash cache-busting buys
        // nothing here. The chunk set is small and explicitly named, so stable
        // names do not collide.
        chunkFileNames: "chunks/[name].mjs",
        assetFileNames: "assets/[name][extname]",
        // The diff surface statically imports `@pierre/diffs` (renderer,
        // worker pool manager, shiki core), which lands in one `diff-vendor`
        // chunk. Everything shiki resolves on demand (TextMate grammars,
        // bundled themes, the Oniguruma WASM blob, Pierre's own themes) stays
        // a dynamic import so each becomes its own stably named lazy chunk
        // that the diff viewer custom scheme registers per token and the page
        // fetches only for the languages present in the diff. Collapsing them
        // into `diff-vendor` evaluates every grammar on open (~10MB). The
        // eager set is budgeted by `scripts/check-webviews-diff-budget.mjs`.
        // The highlight worker (`src/diff-worker.ts`, emitted as
        // `chunks/diff-worker.mjs`) is a second entry of this same graph, so
        // shiki core lives once in `shiki-core` (imported by both threads)
        // and the WASM chunk is one file shared by the page and every worker.
        // Grammars are resolved on the main thread and posted to the workers.
        codeSplitting: {
          groups: [
            {
              name: "createBaseUIEventDetails",
              test: (id: string) => id.includes("/@base-ui/react/internals/createBaseUIEventDetails"),
              priority: 6,
            },
            // Lazy chunks take only their own module. Rolldown groups capture
            // dependencies by default, which would fold a grammar that another
            // grammar embeds into whichever language chunk claims it first.
            { name: lazyChunkName, debugName: "lazy", priority: 10, includeDependenciesRecursively: false },
            // Shared vendor chunks keep Rollup's manualChunks behavior: their
            // otherwise unassigned dependencies (hast utilities under shiki,
            // for example) land in the same chunk. One group per chunk, in
            // this order: `shiki-core` first so `diff-vendor` cannot capture
            // shiki (which the worker needs without the renderer), and
            // `vendor` before `diff-vendor` so React stays in `vendor` and the
            // agent session does not load the diff renderer at startup.
            // `markdown-vendor` (Milkdown, ProseMirror, remark) is shared by the agent pane's
            // composer and the markdown editor page.
            // The viewer pages' shared modules, in two fixed chunks so the code editor importing a new
            // combination of them does not split the chunks the diff and markdown pages load:
            // `pageShared` (appearance, page client, i18n, terminal syntax theme, the host ops, `cx`) is on
            // every page's first load; `pickerModel` (the empty states, the path picker model and
            // their ~60 KB string table) loads only where a page imports it. The markdown page
            // imports its empty state lazily, so this chunk stays out of its first load.
            { name: "pageShared", test: (id: string) => VIEWER_SHARED.test(id), priority: 0 },
            { name: "pickerModel", test: (id: string) => VIEWER_EMPTY.test(id), priority: 0 },
            // Tiny text utilities that both shiki's hast serializer and the markdown page's
            // mdast serializer use. Inside `shiki-core` they made the markdown page load all of
            // shiki eagerly (~220 KB); the page loads shiki only once a code block needs colors.
            {
              name: "text-utils",
              test: (id: string) => /\/node_modules\/(ccount|zwitch)\//.test(id),
              priority: 5,
              includeDependenciesRecursively: false,
            },
            ...["shiki-core", "vendor", "diff-vendor", "markdown-vendor"].map((name, index) => ({
              name,
              test: (id: string) => sharedChunkName(id) === name,
              priority: 4 - index,
              // Only what both use: the editor page's own Milkdown modules stay in its chunk, so
              // the agent pane does not load them.
              ...(name === "markdown-vendor" ? { minShareCount: 2 } : {}),
            })),
          ],
        },
      },
    },
  },
});

/** Modules the code editor bundles its own copy of (plugin `cmux-editor-own-copies`). */
const EDITOR_OWN_COPIES =
  /\/webviews\/src\/(pages\/shared\/(pageStreams\.ts|desktop\.ts|desktop\.css)|diff-languages\/(detect|pack)\.ts)$/;

/** The modules of the viewer pages' shared `pageShared` chunk (diff, markdown and editor pages). */
const VIEWER_SHARED =
  /\/webviews\/src\/(appearance\.ts|syntax-colors\.ts|pierre-options\.ts|pages\/shared\/(pageClient|i18n)\.ts|viewer-empty\/ops\.ts|ui\/cx\.ts)$/;

/** The viewer empty states' modules: the `pickerModel` chunk, lazy on the markdown page. */
const VIEWER_EMPTY =
  /\/webviews\/src\/viewer-empty\/(drop\.ts|icons\.tsx|strings\.ts|time\.ts|EmptyState\.tsx|pickerModel\.ts|generated\/strings\.json)$/;

function lazyChunkName(id: string): string | null {
  const diffLocale = id.match(/\/pages\/diff\/generated\/locales\/([^/]+)\.json$/);
  if (diffLocale && diffLocale[1] !== "en") return `diff-labels-${diffLocale[1]}`;
  const shikiLanguage = id.match(/\/@shikijs\/langs\/dist\/([^/]+)\.mjs$/);
  if (shikiLanguage) {
    return `shiki-lang-${shikiLanguage[1]}`;
  }
  const shikiTheme = id.match(/\/@shikijs\/themes\/dist\/([^/]+)\.mjs$/);
  if (shikiTheme) {
    return `shiki-theme-${shikiTheme[1]}`;
  }
  // What the packed grammars, themes and Monaco UI strings inflate with (packed-shiki-data.mjs):
  // one lazy chunk, loaded with the first of them, never on a page's first load.
  if (id === UNPACK_MODULE || id.includes("/node_modules/fflate/")) {
    return "shiki-unpack";
  }
  if (id.includes("/shiki/dist/wasm.mjs") || id.includes("/@shikijs/engine-oniguruma/dist/wasm-inlined.mjs")) {
    return "shiki-wasm";
  }
  // The code editor's lazy pieces: Monaco's language configurations and UI strings, one chunk each.
  const monacoLanguage = id.match(/\/monaco-editor\/esm\/vs\/languages\/definitions\/([^/]+)\/[^/]+\.js$/);
  if (monacoLanguage) {
    return `monaco-lang-${monacoLanguage[1]}`;
  }
  const monacoMessages = id.match(/\/monaco-editor\/esm\/vs\/nls\/lang\/([^/]+)\.js$/);
  if (monacoMessages) {
    return `monaco-nls-${monacoMessages[1]}`;
  }
  const pierreTheme = id.match(/\/@pierre\/theme\/dist\/(pierre-[^/]+)\.mjs$/);
  if (pierreTheme) {
    return `pierre-theme-${pierreTheme[1]}`;
  }
  // Vite's dynamic-import preload helper is the one module the slim
  // entry statically imports. Pin it to the always-shared `vendor`
  // chunk so Rollup never co-locates it with a surface vendor chunk,
  // which would make the entry statically pull that chunk (e.g. the
  // agent session eagerly loading the 10MB diff vendor bundle).
  if (id.includes("vite/preload-helper")) {
    return "preload-helper";
  }
  return null;
}

function sharedChunkName(id: string): string | null {
  // The highlight worker entry stays in its own entry chunk; routing it
  // into `diff-vendor` would make the worker evaluate the main-thread
  // renderer (and React) on start.
  if (id.endsWith("/@pierre/diffs/dist/worker/worker.js")) {
    return null;
  }
  if (!id.includes("node_modules")) {
    return null;
  }
  // The code editor's own modules stay in its lazy chunks: its copy of Pierre's extension map and
  // the Shiki-to-Monaco adapter, which the diff viewer never loads.
  if (id.endsWith(PIERRE_FILETYPES_QUERY) || id.includes("/@shikijs/monaco/") || id.includes("/monaco-editor/")) {
    return null;
  }
  if (
    id.includes("/shiki/") ||
    id.includes("/@shikijs/") ||
    id.includes("/oniguruma-parser/") ||
    id.includes("/oniguruma-to-es/") ||
    id.includes("/node_modules/diff/")
  ) {
    return "shiki-core";
  }
  if (id.includes("/@pierre/")) {
    return "diff-vendor";
  }
  if (
    /\/node_modules\/(@milkdown|prosemirror-[a-z-]+|remark[a-z-]*|micromark[a-z-]*|mdast-util-[a-z-]+|unified|unist-util-[a-z-]+|orderedmap|rope-sequence|w3c-keyname)\//.test(
      id,
    )
  ) {
    return "markdown-vendor";
  }
  // The accessibility wrapper's libraries (src/ui: Base UI, its Floating UI, TanStack Virtual). Only
  // the pages that use src/ui load this chunk; it must not join the eager `vendor` chunk.
  if (
    /\/node_modules\/(@base-ui|@floating-ui|@tanstack\/(react-)?virtual-core|@tanstack\/react-virtual|reselect|use-sync-external-store)\//.test(
      id,
    )
  ) {
    return "ui-vendor";
  }
  // react-dom's server renderer (~190 KB) renders the markdown editor's read-only task checkbox to
  // static markup. Only the markdown page imports it, so it stays out of the eager `vendor` chunk
  // that the diff and code editor pages load too.
  if (/\/react-dom\/(server|cjs\/react-dom-server)/.test(id)) {
    return null;
  }
  // Framework code both surfaces share. Pinning it to a stable `vendor`
  // chunk name keeps the shared chunk from being renamed (and rehashed)
  // whenever an unrelated shared module changes.
  if (
    id.includes("/react/") ||
    id.includes("/react-dom/") ||
    id.includes("/react-compiler-runtime/") ||
    id.includes("/scheduler/") ||
    id.includes("/@tanstack/")
  ) {
    return "vendor";
  }
  return null;
}
