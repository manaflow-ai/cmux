import crypto from "node:crypto";
import { mkdirSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
// Base UI decides once, when its module first loads, whether to run layout effects: it checks for
// a global `document` (@base-ui/utils/useIsoLayoutEffect). Test files install jsdom in beforeAll,
// after their imports have loaded Base UI, and bun shares one module cache across files, so the
// first file to import src/ui would turn Base UI's layout effects off for every file after it
// (popovers and dialogs that never open). Load that one module here with a stand-in document.
import { resolveBaseUiDependency } from "./support/baseUiDependency";

// Every hook this preload registers (beforeAll, afterEach, afterAll) is registered only under `bun test`
// (which sets NODE_ENV=test). scripts/cloud-ergonomics.ts, cmuxterm-hq's cloud-ergonomics-linux probe,
// runs this preload as a plain script, where a hook throws "Cannot use afterEach() outside of the test
// runner" and the probe writes no report (cmux#61310, then again after the perf budget gate's afterEach).
// test/preload-outside-bun-test.test.ts runs this file as a plain script and fails on any such hook.
const underBunTest = process.env.NODE_ENV === "test";
const webviewsRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const scope = globalThis as Record<string, unknown>;

// Under scripts/ci/run-webviews-tests.sh, every test file runs in its own `bun test` process against the
// same immutable checkout, with a fresh per-run `CMUX_VITE_TRANSFORM_CACHE` (`<mktemp>/vite-transforms`)
// deleted when the runner exits. Process #1 runs all build-output generators in full and records the
// generated outputs' `(mtimeMs, size)` in a per-run sentinel; later processes in that same run verify
// every recorded output is still intact on disk (<1 ms) instead of re-statting/hashing 9,000+ catalog
// files in every single process. Standalone `bun test` invocations always run the full checks.
const PRELOAD_TRACKED_OUTPUTS = [
  "src/githubRefs.wasm.ts",
  "src/agent-session/acpmux/generated/strings.json",
  "src/pages/diff/generated/strings.json",
  "src/pages/settings/generated/strings.json",
  "src/pages/home-channels/generated/strings.json",
  "src/ui/featureTips/tips.generated.json",
  "src/ui/designTokens.generated.ts",
  "src/protocol/generated/types.ts",
  "src/agent-session/acpmux/protocol/generated/types.ts",
] as const;

function perRunSentinelPath(): string | null {
  const timeout = process.env.CMUX_WEB_TEST_TIMEOUT_MS;
  const cacheDir = process.env.CMUX_VITE_TRANSFORM_CACHE;
  if (!timeout || !cacheDir || path.basename(cacheDir) !== "vite-transforms") return null;
  return path.join(cacheDir, ".cmux-preload-generated.json");
}

function statTrackedOutputs(): Array<{ rel: string; mtimeMs: number; size: number }> | null {
  const out: Array<{ rel: string; mtimeMs: number; size: number }> = [];
  for (const rel of PRELOAD_TRACKED_OUTPUTS) {
    try {
      const st = statSync(path.join(webviewsRoot, rel));
      if (!st.isFile()) return null;
      out.push({ rel, mtimeMs: st.mtimeMs, size: st.size });
    } catch {
      return null;
    }
  }
  return out;
}

function sentinelIsCurrent(sentinelFile: string): boolean {
  try {
    const parsed = JSON.parse(readFileSync(sentinelFile, "utf8")) as {
      root?: string;
      outputs?: Array<{ rel: string; mtimeMs: number; size: number }>;
    };
    if (parsed.root !== webviewsRoot || !Array.isArray(parsed.outputs) || parsed.outputs.length === 0) return false;
    for (const expected of parsed.outputs) {
      const st = statSync(path.join(webviewsRoot, expected.rel));
      if (!st.isFile() || st.mtimeMs !== expected.mtimeMs || st.size !== expected.size) return false;
    }
    return true;
  } catch {
    return false;
  }
}

function writePerRunSentinel(sentinelFile: string): void {
  const outputs = statTrackedOutputs();
  if (!outputs) return;
  try {
    mkdirSync(path.dirname(sentinelFile), { recursive: true });
    const temp = `${sentinelFile}.${process.pid}.${crypto.randomUUID()}`;
    writeFileSync(temp, JSON.stringify({ root: webviewsRoot, outputs }));
    renameSync(temp, sentinelFile);
  } catch {
    // Sentinel writes are best-effort; a failure simply re-runs the checks next time.
  }
}

const sentinelFile = perRunSentinelPath();
const generatorsPrepared = sentinelFile !== null && sentinelIsCurrent(sentinelFile);

// githubRefsStore.ts imports its wasm from src/githubRefs.wasm.ts, build output ignored by git (RFD 0048):
// checked in-process when current (~0.5 ms), spawning the build script only when stale or missing.
if (!generatorsPrepared) {
  const { isGithubRefsWasmCurrent } = await import("../scripts/gen-github-refs-wasm.mjs");
  if (!isGithubRefsWasmCurrent()) {
    const { spawnSync } = await import("node:child_process");
    const script = new URL("../scripts/gen-github-refs-wasm.mjs", import.meta.url).pathname;
    const built = spawnSync(process.execPath, [script], { stdio: "inherit" });
    if (built.status !== 0) throw new Error("gen-github-refs-wasm failed: the GitHub reference store has no wasm");
  }
}

// Base UI layout-effect init (must load before any file imports src/ui).
{
  const hadDocument = "document" in scope;
  if (!hadDocument) scope.document = {};
  await import(resolveBaseUiDependency("@base-ui/utils/useIsoLayoutEffect", import.meta.path));
  if (!hadDocument) delete scope.document;
}
export {};

// The pages' strings tables, feature tips, design scale, and protocol types are build outputs:
// rewrite any whose inputs changed since they were written, so a test never reads stale tables.
if (!generatorsPrepared) {
  const { writeStrings } = await import("../scripts/pages/gen-strings.mjs");
  writeStrings({ ifStale: true, bestEffort: true, log: () => {} });
  // The agent pane table is consumed on demand below. Check it by content, not time, so a
  // restored ignored output cache cannot leave tests rendering localization keys.
  writeStrings({ only: ["agentPane"], ifUnchanged: true, bestEffort: true, log: () => {} });
  // The feature tips table is build output too (gen-feature-tips.mjs): made from this tree's highlights.
  const { writeFeatureTips } = await import("../scripts/pages/gen-feature-tips.mjs");
  writeFeatureTips({ log: () => {} });
  // The design scale's Tailwind theme and token list (gen-design-scale.mjs) are build output as well.
  const { writeDesignScale } = await import("../scripts/pages/gen-design-scale.mjs");
  writeDesignScale({ log: () => {} });
  // So are the pane and acpmux protocol types (pane-protocol-codegen.ts, acpmux-protocol-codegen.ts),
  // made from the committed IR; each file is written only when its content changed.
  const { writePaneProtocol } = await import("../scripts/pane-protocol-codegen");
  writePaneProtocol({ log: () => {} });
  const { writeAcpmuxProtocol } = await import("../scripts/acpmux-protocol-codegen");
  writeAcpmuxProtocol({ log: () => {} });
  if (sentinelFile) writePerRunSentinel(sentinelFile);
}

// React reads its commit hook once, when react-dom loads: install the row render counter
// (support/commitRenders.ts) first, so a jsdom test can count which rows a change rendered.
{
  const { installRowRenderCounter } = await import("./support/commitRenders");
  installRowRenderCounter();
}

// React's scheduler keeps its queue private, and react-dom copies its entry points when it first
// loads: count the tasks it queues from here on, before anything loads react-dom, so a teardown can
// wait for them (support/domTeardown.ts: a scheduler task that runs after a file deletes its DOM
// globals fails the file with "window is not defined" between tests).
{
  const { trackReactScheduler } = await import("./support/domTeardown");
  trackReactScheduler();
}

// react-dom picks the animationend event name once, when it first loads: without
// window.AnimationEvent it listens for the prefixed webkitAnimationEnd for the rest of the run,
// and onAnimationEnd handlers never fire (the agent pane's Search chats sheet exit). WebKit has
// AnimationEvent, so load react-dom and @floating-ui/react-dom here with a lightweight stand-in
// window/document that exposes AnimationEvent without paying ~335 ms to load jsdom in non-jsdom tests.
{
  class StandInNode {}
  class StandInElement extends StandInNode {}
  class StandInHTMLElement extends StandInElement {}
  class StandInEvent {}
  const standInStyle = { animation: "", transition: "" };
  const standInDocument = {
    nodeType: 9,
    oninput: null,
    createElement: () => ({ style: standInStyle, setAttribute: () => {} }),
    documentElement: { style: standInStyle },
  };
  const standInWindow: Record<string, unknown> = {
    document: standInDocument,
    navigator: { userAgent: "" },
    Node: StandInNode,
    Element: StandInElement,
    HTMLElement: StandInHTMLElement,
    Event: StandInEvent,
    CompositionEvent: StandInEvent,
    AnimationEvent: StandInEvent,
    TransitionEvent: StandInEvent,
    addEventListener: (_type: unknown, _listener: unknown, options?: unknown) => {
      if (options && typeof options === "object") void (options as { passive?: unknown }).passive;
    },
    removeEventListener: () => {},
  };
  standInWindow.window = standInWindow;
  standInWindow.self = standInWindow;
  const keys = ["window", "document", "navigator", "HTMLElement"] as const;
  const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, {
    window: standInWindow,
    document: standInDocument,
    navigator: standInWindow.navigator,
    HTMLElement: StandInHTMLElement,
  });
  await import("react-dom");
  await import("react-dom/client");
  // Floating UI's React bindings (under every Base UI tooltip, menu and popover) make the same
  // once-only check as Base UI above: loaded with no global `document`, their layout effects are a
  // no-op, so a popup never positions and its positioner keeps Base UI's `opacity: 0` for the rest
  // of the run. session-info-subagent-card-stays failed so behind session-info-motion in one
  // `bun test` process, and passed alone. Loaded here, after react-dom, which it imports: the copy
  // Base UI itself resolves (a dependency of @base-ui/react, not of this package).
  await import(resolveBaseUiDependency("@floating-ui/react-dom", import.meta.path));
  for (const [key, had, value] of saved)
    if (had) scope[key] = value;
    else delete scope[key];

  // Floating UI (under Base UI's menus and popovers) tests `value instanceof Element` against the
  // global before it asks the node's own window, so a file that installs only `window` and
  // `document` fails with "Element is not defined". Any global Element constructor is enough: the
  // check returns false for a jsdom element and falls through to the node's own window.
  if (!("Element" in scope)) {
    scope.Element = StandInElement;
  }
}

// The agent pane reads its strings from window.__cmuxPaneStrings, which the shipped pane loads from
// locales/<code>.js before its module runs (acpmux/i18n.ts). Tests get a lazy Proxy stored as a plain
// data property (~42 ms saved on every test file that never reads pane strings) so tests that save,
// delete, and restore `globalThis.__cmuxPaneStrings` preserve the exact property descriptor for
// leakDetector.ts.
if (!("__cmuxPaneStrings" in scope)) {
  const paneStringsPath = path.join(webviewsRoot, "src/agent-session/acpmux/generated/strings.json");
  const backing: Record<string, unknown> = {};
  let loaded = false;
  const ensureLoaded = (): Record<string, unknown> => {
    if (!loaded) {
      loaded = true;
      Object.assign(backing, JSON.parse(readFileSync(paneStringsPath, "utf8")) as Record<string, unknown>);
    }
    return backing;
  };
  scope.__cmuxPaneStrings = new Proxy(backing, {
    get(_target, prop, receiver) {
      return Reflect.get(ensureLoaded(), prop, receiver);
    },
    set(_target, prop, value, receiver) {
      return Reflect.set(ensureLoaded(), prop, value, receiver);
    },
    has(_target, prop) {
      return Reflect.has(ensureLoaded(), prop);
    },
    ownKeys() {
      return Reflect.ownKeys(ensureLoaded());
    },
    getOwnPropertyDescriptor(_target, prop) {
      return Reflect.getOwnPropertyDescriptor(ensureLoaded(), prop);
    },
    deleteProperty(_target, prop) {
      return Reflect.deleteProperty(ensureLoaded(), prop);
    },
    defineProperty(_target, prop, descriptor) {
      return Reflect.defineProperty(ensureLoaded(), prop, descriptor);
    },
  });
}

// With getAnimations present (installed lazily on jsdom Element below), Base UI popups would wait for
// animation frames before closing; jsdom has no animations, so keep Base UI's own test switch on and
// popups close at once, as they did before the shim.
(scope as { BASE_UI_ANIMATIONS_DISABLED?: boolean }).BASE_UI_ANIMATIONS_DISABLED = true;

// Lazy module hooks via Bun.plugin onLoad:
// 1. jsdom (~335 ms to load): patch Window.createWindow (global performance.now() for rAF) and
//    Element.install (getAnimations shim) the exact moment jsdom/lib/api.js is first loaded, before
//    api.js caches Window.createWindow. Tests that never import jsdom pay 0 ms.
// 2. playwright (~180 ms to load): patch chromium/firefox/webkit (useSystemChrome, refusePlaywrightOnMacs,
//    perfBudgetGate instrumentation, sharedServers browser launches) the exact moment
//    playwright-core/index.js is first loaded. Perf-budget afterEach/afterAll hooks and shared Vite
//    mocking still install eagerly without importing playwright.
{
  const { createRequire } = await import("node:module");
  const vm = await import("node:vm");
  const { refusePlaywrightOnMacs, useSystemChrome } = await import("./support/systemChrome");
  const { attachPerfBudgetGate, registerPerfBudgetHooks } = await import("./support/perfBudgetGate");
  const { installSharedBrowserLaunches, installSharedViteServer } = await import("./support/sharedServers");

  if (underBunTest) {
    registerPerfBudgetHooks();
    await installSharedViteServer();
  }

  const req = createRequire(import.meta.url);
  let jsdomPatched = false;
  let playwrightPatched = false;

  // A browser stamps each animation frame on the clock `performance.now()` reads. jsdom's
  // `requestAnimationFrame` (pretendToBeVisual) stamps it from the jsdom window's creation instead, so
  // a page that compares a frame's time with the global `performance.now()` (scrollMotion.ts's
  // runScroll) read seconds of negative elapsed time and its glide stalled: under 8 parallel runs
  // transcript-jump-momentum failed 10 of 48.
  // WebKit's Element.getAnimations is missing in jsdom. Base UI ScrollArea (ui/ScrollArea.tsx) asks the
  // viewport for its running animations.
  function ensureJsdomPatched(jsdomRoot: string): void {
    if (jsdomPatched) return;
    jsdomPatched = true;
    const windowModule = req(path.join(jsdomRoot, "lib/jsdom/browser/Window.js")) as {
      createWindow: (options: unknown) => Record<string, unknown>;
    };
    const createWindow = windowModule.createWindow;
    windowModule.createWindow = (options) => {
      const window = createWindow(options);
      const frame = window.requestAnimationFrame as ((callback: unknown) => number) | undefined;
      if (typeof frame === "function")
        window.requestAnimationFrame = function requestAnimationFrame(callback: unknown) {
          // A non-function keeps jsdom's own TypeError.
          if (typeof callback !== "function") return frame.call(this, callback);
          return frame.call(this, function (this: unknown) {
            return (callback as (time: number) => unknown).call(this, globalThis.performance.now());
          });
        };
      return window;
    };

    const elementModule = req(path.join(jsdomRoot, "lib/generated/idl/Element.js")) as {
      install: (globalObject: Record<string, { prototype: Record<string, unknown> }>, names: unknown) => void;
    };
    const install = elementModule.install;
    elementModule.install = (globalObject, names) => {
      install(globalObject, names);
      globalObject.Element.prototype.getAnimations ??= () => [];
    };
  }

  // Chromium launches run the system Google Chrome, not Playwright's bundled Chromium, which lacks
  // recent security fixes and runs unsandboxed (support/systemChrome.ts says why). On a Mac outside
  // GitHub Actions no Playwright engine launches at all.
  function patchPlaywright(pw: Record<string, unknown>): void {
    if (playwrightPatched) return;
    playwrightPatched = true;
    const chromium = pw.chromium as Parameters<typeof useSystemChrome>[0] &
      Parameters<typeof installSharedBrowserLaunches>[0];
    const firefox = pw.firefox as object;
    const webkit = pw.webkit as object;
    useSystemChrome(chromium);
    refusePlaywrightOnMacs([chromium, webkit, firefox]);
    if (underBunTest) {
      attachPerfBudgetGate([chromium, webkit, firefox]);
      installSharedBrowserLaunches(chromium);
    }
  }

  Bun.plugin({
    name: "cmux-preload-lazy-shims",
    setup(build) {
      build.onLoad({ filter: /[/\\]node_modules[/\\]jsdom[/\\]lib[/\\]api\.js$/ }, ({ path: filePath }) => {
        ensureJsdomPatched(path.resolve(path.dirname(filePath), ".."));
        const mod = { exports: {} as Record<string, unknown> };
        const localReq = createRequire(filePath);
        const wrapper = vm.runInThisContext(
          `(function(exports, require, module, __filename, __dirname) {
${readFileSync(filePath, "utf8")}
})`,
          { filename: filePath },
        ) as (
          exports: Record<string, unknown>,
          require: NodeRequire,
          module: { exports: Record<string, unknown> },
          filename: string,
          dirname: string,
        ) => void;
        wrapper(mod.exports, localReq, mod, filePath, path.dirname(filePath));
        return { exports: { ...mod.exports, default: mod.exports }, loader: "object" };
      });

      build.onLoad({ filter: /[/\\]node_modules[/\\]playwright-core[/\\]index\.js$/ }, ({ path: filePath }) => {
        const coreDir = path.dirname(filePath);
        req(path.join(coreDir, "lib/bootstrap.js"));
        const pw = (
          req(path.join(coreDir, "lib/coreBundle.js")) as { inprocess: { playwright: Record<string, unknown> } }
        ).inprocess.playwright;
        patchPlaywright(pw);
        return {
          exports: {
            ...pw,
            chromium: pw.chromium,
            firefox: pw.firefox,
            webkit: pw.webkit,
            selectors: pw.selectors,
            devices: pw.devices,
            errors: pw.errors,
            request: pw.request,
            _electron: pw._electron,
            _android: pw._android,
            default: pw,
          },
          loader: "object",
        };
      });
    },
  });
}

// The chunks a page fetches once it is idle after its first frame (src/lazyChunk.ts: the facts hover
// card) are in place before a file's first test, as they are on a page by the time anyone points at
// a card: a render draws them at once, with no update outside act. Before the first test, not here: a
// chunk's modules (Base UI) read `navigator` once when they load, so they load after the file has
// installed its window, as they did when they were the file's own imports. A file that imports none
// of them fetches nothing.
// Outside `bun test` (scripts/cloud-ergonomics.ts, cmuxterm-hq's cloud-ergonomics-linux probe, runs this
// preload as a plain script) there is no first test, beforeAll throws, and the script draws no lazy chunk.
if (underBunTest) {
  const { beforeAll } = await import("bun:test");
  const { loadLazyChunks } = await import("../src/lazyChunk");
  beforeAll(() => loadLazyChunks());
}

// Cross-file leaks: a test file that leaves module state, a timer, a listener or a global behind
// for the next file fails, naming what it left (support/leakDetector.ts says how).
{
  const { installLeakDetector } = await import("./support/leakDetector");
  installLeakDetector();
}
