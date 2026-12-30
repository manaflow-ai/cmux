// One switch for the React Compiler implementation every webviews build uses:
// vite.config.ts, the agent pane and preview dev configs, the Settings page config, and
// scripts/agent-pane/bundle.mjs (the shipped agent pane and pages).
//
//   CMUX_REACT_COMPILER=babel  babel-plugin-react-compiler (default; the committed bundles)
//   CMUX_REACT_COMPILER=oxc    Oxc's native port (oxc-transform-react), experimental upstream
//   CMUX_REACT_COMPILER=off    dev-only: native Oxc JSX + React Fast Refresh without React Compiler
//
// Both target React 19 (react/compiler-runtime).
import crypto from "node:crypto";
import fs from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Worker } from "node:worker_threads";
import babel from "@rolldown/plugin-babel";
import react, { reactCompilerPreset } from "@vitejs/plugin-react";
import { viteCacheDir } from "./dev-server/viteCacheDir.mjs";

export const REACT_COMPILER_TARGET = "19";

// In React Compiler's default `infer` compilation mode (babel-plugin-react-compiler getReactFunctionType),
// a function can only be compiled if it has an explicit opt-in directive (`use memo` / `use forget`),
// contains JSX (every valid JSX element/fragment contains `/>` or `</`), or calls a hook (`use[A-Z0-9]`).
// `@vitejs/plugin-react`'s default `/\b[A-Z]/` matches almost every pure `.ts` file (any uppercase type,
// constant, or global). Pushing this filter into Rolldown skips non-matching modules in Rust before
// crossing the Rust->JS boundary.
export const REACT_COMPILER_CODE_FILTER = /<\s*\/|\/>|\buse[A-Z0-9]|['"]use (?:memo|forget)/;
const NON_JSX_CODE_FILTER = /\buse[A-Z0-9]|['"]use (?:memo|forget)/;
const JSX_FILE_RE = /\.[jt]sx(?:$|\?)/;

const escapeRegExp = (text) => text.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

/**
 * Vite's optimized dependencies in the per-file cache scripts/ci/run-webviews-tests.sh sets
 * (CMUX_VITE_CACHE_DIR, /tmp/.../vite/N): outside node_modules, where the default cache
 * (node_modules/.vite) is. Vite resolves a relative cacheDir from the config's root, webviews/.
 */
export function viteCacheExclude(cacheDir = viteCacheDir) {
  if (!cacheDir) return [];
  const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), cacheDir);
  return [new RegExp(`^${escapeRegExp(root)}[/\\\\]`)];
}

/** @returns {"babel" | "oxc" | "off"} */
export function reactCompilerMode(value = process.env.CMUX_REACT_COMPILER) {
  if (value === undefined || value === "" || value === "babel") return "babel";
  if (value === "oxc" || value === "off") return value;
  throw new Error(`CMUX_REACT_COMPILER must be "babel", "oxc", or "off", got ${JSON.stringify(value)}`);
}

function reactCompilerPresetTight(options) {
  const preset = reactCompilerPreset(options);
  return {
    ...preset,
    rolldown: {
      ...preset.rolldown,
      filter: {
        ...preset.rolldown.filter,
        code: REACT_COMPILER_CODE_FILTER,
      },
    },
  };
}

/** `@vitejs/plugin-react` with the React Compiler from `reactCompilerMode()`. */
export function reactWithCompiler(mode = reactCompilerMode()) {
  if (mode === "off") return [react()];
  if (mode === "oxc") return [react({ compiler: { target: REACT_COMPILER_TARGET } })];
  return [
    react(),
    withFastBabel(
      babel({
        // Same files the Babel pass saw under @vitejs/plugin-react 5: first-party JS/TS only,
        // not node_modules, Vite's optimized dependencies wherever its cache is, or virtual modules
        // such as Vite's `\0vite/preload-helper.js`.
        include: [/\.[tj]sx?(?:$|\?)/],
        // oxlint-disable-next-line no-control-regex -- Rollup marks virtual module ids with a leading NUL.
        exclude: [/[/\\]node_modules[/\\]/, ...viteCacheExclude(), /^\0/],
        presets: [reactCompilerPresetTight({ target: REACT_COMPILER_TARGET })],
      }),
    ),
  ];
}

const HEAVY_FILE_BYTES = 64 * 1024;
const BUN_GC_FILE_INTERVAL = 32;
const BUN_GC_BYTE_INTERVAL = 768 * 1024;

// Self-contained CJS worker script (kept inline so tests copying only reactCompiler.mjs stay standalone).
// Loads @babel/core and babel-plugin-react-compiler once per worker and compiles files in parallel across
// CPU cores across both production builds and dev-server transforms instead of serializing on the main thread.
// Periodic Bun.gc(true) and mid-pipeline/post-file shrink on heavy files keep per-worker JavaScriptCore
// heaps bounded on high-RAM hosts (no-op under Node).
const WORKER_SCRIPT = String.raw`"use strict";
const { parentPort, workerData } = require("node:worker_threads");
const babel = require(workerData.babelPath);
const compilerMod = require(workerData.compilerPath);
const compilerPlugin = compilerMod.default ?? compilerMod;
const bunGc = typeof globalThis.Bun?.gc === "function" ? () => globalThis.Bun.gc(true) : null;
const bunShrink = typeof globalThis.Bun?.shrink === "function" ? () => globalThis.Bun.shrink() : null;
let filesSinceGc = 0;
let bytesSinceGc = 0;
let activeHeavy = false;
const pluginItem = babel.createConfigItem(
  [
    compilerPlugin,
    {
      target: workerData.target,
      logger: {
        logEvent() {},
        debugLogIRs(event) {
          if (
            bunGc &&
            activeHeavy &&
            (event.name === "InferMutationAliasingEffects" || event.name === "InferReactivePlaces")
          ) {
            bunGc();
            if (bunShrink) bunShrink();
          }
        },
      },
    },
  ],
  { type: "plugin" },
);
const parserPluginsFor = (id) => {
  if (/\.tsx(?:$|\?)/.test(id)) return ["typescript", "jsx"];
  if (/\.ts(?:$|\?)/.test(id)) return ["typescript"];
  if (/\.jsx(?:$|\?)/.test(id)) return ["jsx"];
  return [];
};
parentPort.on("message", ({ seq, code, id, sourceMaps, heavy }) => {
  activeHeavy = Boolean(heavy);
  try {
    const result = babel.transformSync(code, {
      filename: id,
      babelrc: false,
      configFile: false,
      sourceMaps,
      inputSourceMap: false,
      parserOpts: {
        sourceType: "module",
        allowAwaitOutsideFunction: true,
        plugins: parserPluginsFor(id),
      },
      plugins: [pluginItem],
    });
    parentPort.postMessage({
      seq,
      result: result ? { code: result.code ?? undefined, map: result.map ?? null } : null,
    });
  } catch (err) {
    parentPort.postMessage({
      seq,
      error: {
        message: err?.message ?? String(err),
        loc: err?.loc,
        pos: err?.pos,
        code: err?.code,
        reasonCode: err?.reasonCode,
      },
    });
  } finally {
    const wasHeavy = activeHeavy;
    activeHeavy = false;
    if (bunGc) {
      if (wasHeavy) {
        filesSinceGc = 0;
        bytesSinceGc = 0;
        bunGc();
        if (bunShrink) bunShrink();
      } else {
        filesSinceGc += 1;
        bytesSinceGc += code.length;
        if (filesSinceGc >= ${BUN_GC_FILE_INTERVAL} || bytesSinceGc >= ${BUN_GC_BYTE_INTERVAL}) {
          filesSinceGc = 0;
          bytesSinceGc = 0;
          bunGc();
        }
      }
    }
  }
});
`;

const DEFAULT_BABEL_WORKER_IDLE_MS = 20_000;

function makePoolClosedError() {
  return Object.assign(new Error("Babel worker pool closed"), { poolClosed: true });
}

/**
 * Cap worker count by detected CPU parallelism, `CMUX_CI_CPU_BUDGET` (cgroup/CI shard budget), and 6.
 * @param {Record<string, string | undefined>} [env]
 * @param {number} [parallelism]
 */
export function resolveMaxBabelWorkers(env = process.env, parallelism) {
  const detected =
    parallelism ?? (typeof os.availableParallelism === "function" ? os.availableParallelism() : os.cpus().length);
  const rawBudget = env?.CMUX_CI_CPU_BUDGET;
  const budget =
    typeof rawBudget === "string" && /^[1-9]\d*$/.test(rawBudget.trim()) ? Number.parseInt(rawBudget.trim(), 10) : null;
  const effective = budget === null ? detected : Math.min(detected, budget);
  return Math.max(1, Math.min(effective, 6));
}

/**
 * @param {string} target
 * @param {{ idleTimeoutMs?: number; maxWorkers?: number; onWorkerExit?: (code: number) => void }} [options]
 */
export function createBabelWorkerPool(target, options = {}) {
  const req = createRequire(import.meta.url);
  let babelPath;
  let compilerPath;
  try {
    babelPath = req.resolve("@babel/core");
    compilerPath = req.resolve("babel-plugin-react-compiler");
  } catch {
    return null;
  }
  const maxWorkers = options.maxWorkers ?? resolveMaxBabelWorkers();
  if (maxWorkers <= 1) return null;
  const idleTimeoutMs = options.idleTimeoutMs ?? DEFAULT_BABEL_WORKER_IDLE_MS;
  const onWorkerExit = options.onWorkerExit;

  /** @type {Array<{ worker: Worker, busy: boolean, heavy: boolean, task: null | { resolve: Function, reject: Function }, idleTimer: ReturnType<typeof setTimeout> | null }>} */
  const slots = [];
  /** @type {Array<{ code: string, id: string, sourceMaps: boolean, heavy: boolean, resolve: Function, reject: Function }>} */
  const normalQueue = [];
  /** @type {Array<{ code: string, id: string, sourceMaps: boolean, heavy: boolean, resolve: Function, reject: Function }>} */
  const heavyQueue = [];
  let heavyBusy = false;
  let seq = 0;
  let closed = false;

  const takeNext = () => {
    if (!heavyBusy && heavyQueue.length > 0) return heavyQueue.shift();
    if (normalQueue.length > 0) return normalQueue.shift();
    return null;
  };

  const hasRunnable = () => (!heavyBusy && heavyQueue.length > 0) || normalQueue.length > 0;

  const clearIdleTimer = (slot) => {
    if (slot.idleTimer !== null) {
      clearTimeout(slot.idleTimer);
      slot.idleTimer = null;
    }
  };

  const scheduleIdleTimer = (slot) => {
    clearIdleTimer(slot);
    if (closed || slot.busy || idleTimeoutMs <= 0) return;
    const timer = setTimeout(() => {
      slot.idleTimer = null;
      if (closed || slot.busy) return;
      const index = slots.indexOf(slot);
      if (index !== -1) slots.splice(index, 1);
      slot.worker.terminate().catch(() => {});
    }, idleTimeoutMs);
    timer.unref?.();
    slot.idleTimer = timer;
  };

  const dispatch = (slot) => {
    clearIdleTimer(slot);
    if (closed) {
      slot.busy = false;
      slot.heavy = false;
      slot.task = null;
      slot.worker.unref();
      return;
    }
    const next = takeNext();
    if (!next) {
      slot.busy = false;
      slot.heavy = false;
      slot.task = null;
      slot.worker.unref();
      scheduleIdleTimer(slot);
      return;
    }
    slot.busy = true;
    slot.heavy = next.heavy;
    if (next.heavy) heavyBusy = true;
    slot.task = { resolve: next.resolve, reject: next.reject };
    slot.worker.ref();
    slot.worker.postMessage({
      seq: ++seq,
      code: next.code,
      id: next.id,
      sourceMaps: next.sourceMaps,
      heavy: next.heavy,
    });
  };

  const spawnSlot = () => {
    const worker = new Worker(WORKER_SCRIPT, {
      eval: true,
      workerData: { babelPath, compilerPath, target },
    });
    const slot = { worker, busy: false, heavy: false, task: null, idleTimer: null };
    worker.on("message", (msg) => {
      const task = slot.task;
      if (slot.heavy) heavyBusy = false;
      slot.task = null;
      slot.heavy = false;
      if (task) {
        if (msg.error) task.reject(msg.error);
        else task.resolve(msg.result);
      }
      if (!closed) {
        dispatch(slot);
        drain();
      }
    });
    worker.on("error", (err) => {
      clearIdleTimer(slot);
      const task = slot.task;
      if (slot.heavy) heavyBusy = false;
      slot.task = null;
      slot.busy = false;
      slot.heavy = false;
      const index = slots.indexOf(slot);
      if (index !== -1) slots.splice(index, 1);
      if (task) task.reject(err);
      if (!closed) drain();
    });
    worker.on("exit", (code) => {
      clearIdleTimer(slot);
      const task = slot.task;
      if (slot.heavy) heavyBusy = false;
      slot.task = null;
      slot.busy = false;
      slot.heavy = false;
      const index = slots.indexOf(slot);
      if (index !== -1) slots.splice(index, 1);
      if (task) {
        task.reject(closed ? makePoolClosedError() : new Error(`Babel worker exited unexpectedly (${code})`));
      }
      onWorkerExit?.(code);
      if (!closed) drain();
    });
    worker.unref();
    slots.push(slot);
    return slot;
  };

  const drain = () => {
    if (closed) return;
    while (hasRunnable()) {
      const idle = slots.find((slot) => !slot.busy);
      if (idle) {
        dispatch(idle);
      } else if (slots.length < maxWorkers) {
        dispatch(spawnSlot());
      } else {
        break;
      }
    }
  };

  return {
    transform(code, id, sourceMaps) {
      if (closed) return Promise.reject(makePoolClosedError());
      return new Promise((resolve, reject) => {
        const heavy = code.length >= HEAVY_FILE_BYTES;
        (heavy ? heavyQueue : normalQueue).push({ code, id, sourceMaps, heavy, resolve, reject });
        drain();
      });
    },
    activeWorkers() {
      return slots.length;
    },
    close() {
      if (closed) return;
      closed = true;
      heavyBusy = false;
      const err = makePoolClosedError();
      for (const entry of normalQueue.splice(0)) {
        entry.reject(err);
      }
      for (const entry of heavyQueue.splice(0)) {
        entry.reject(err);
      }
      for (const slot of slots.splice(0)) {
        clearIdleTimer(slot);
        const task = slot.task;
        slot.task = null;
        slot.busy = false;
        slot.heavy = false;
        if (task) task.reject(err);
        slot.worker.terminate().catch(() => {});
      }
    },
  };
}

/**
 * Wraps `@rolldown/plugin-babel` with:
 * 1. A non-JSX `.ts`/`.js` fast skip (Babel does not enable JSX parsing on `.ts`/`.js`, so files
 *    without hook calls or `use memo` directives cannot be compiled by React Compiler).
 * 2. Persistent content-addressed disk caching when `CMUX_VITE_TRANSFORM_CACHE` is set.
 * 3. Parallel worker-thread execution (for both `build` and `serve` / dev-server warming, with
 *    `sourceMaps: false` when `build.sourcemap` is off), lazy worker spawn (0 workers when cache hits),
 *    and clean shutdown on `buildEnd`, `closeBundle`, and dev `server.close()`.
 * @template T
 * @param {T} pending the plugin, or the promise of it
 * @param {string} [dir]
 * @returns {T}
 */
function withFastBabel(pending, dir = process.env.CMUX_VITE_TRANSFORM_CACHE) {
  // `@rolldown/plugin-babel` returns its plugin as a promise, which Vite awaits.
  return /** @type {T} */ (Promise.resolve(pending).then((plugin) => enhanceBabelPlugin(plugin, dir)));
}

function enhanceBabelPlugin(plugin, dir) {
  const webviews = path.dirname(fileURLToPath(import.meta.url));
  let lock = "";
  if (dir) {
    try {
      lock = crypto
        .createHash("sha256")
        .update(fs.readFileSync(path.join(webviews, "bun.lock")))
        .digest("hex");
    } catch {}
  }
  const salt = JSON.stringify([REACT_COMPILER_TARGET, lock]);

  let isBuild = false;
  let wantSourceMap = true;
  let disposed = false;
  /** @type {ReturnType<typeof createBabelWorkerPool>} */
  let pool = null;

  const origConfigResolved = plugin.configResolved;
  plugin.configResolved = function (config) {
    isBuild = config.command === "build";
    wantSourceMap = isBuild ? Boolean(config.build?.sourcemap) : true;
    disposed = false;
    return origConfigResolved?.call(this, config);
  };

  const origBuildStart = plugin.buildStart;
  plugin.buildStart = function (...args) {
    disposed = false;
    return origBuildStart?.apply(this, args);
  };

  const closePool = () => {
    disposed = true;
    pool?.close();
    pool = null;
  };

  const origConfigureServer = plugin.configureServer;
  plugin.configureServer = function (server) {
    server.httpServer?.once("close", closePool);
    const origClose = server.close.bind(server);
    server.close = async () => {
      closePool();
      try {
        return await origClose();
      } finally {
        closePool();
      }
    };
    return origConfigureServer?.call(this, server);
  };

  const origBuildEnd = plugin.buildEnd;
  plugin.buildEnd = function (...args) {
    closePool();
    return origBuildEnd?.apply(this, args);
  };

  const origCloseBundle = plugin.closeBundle;
  plugin.closeBundle = function (...args) {
    closePool();
    return origCloseBundle?.apply(this, args);
  };

  const origHandler = plugin.transform.handler;
  plugin.transform.handler = async function (code, id, opts) {
    // Non-JSX files (.ts/.js) cannot contain JSX syntax; skip Babel if no hook or opt-in directive appears.
    if (!JSX_FILE_RE.test(id) && !NON_JSX_CODE_FILTER.test(code)) {
      return null;
    }

    let cacheFile = null;
    if (dir) {
      // Keep the existing key shape when sourcemaps are enabled so existing CI dev-server caches stay valid;
      // tag map-free production build entries separately so they never serve a sourcemap-expecting caller.
      const keyParts = wantSourceMap
        ? [salt, this.environment?.name, opts?.moduleType, path.relative(webviews, id)]
        : ["nomap", salt, this.environment?.name, opts?.moduleType, path.relative(webviews, id)];
      const key = crypto
        .createHash("sha256")
        // The id relative to webviews/: a cache restored from another run (ci-web.yml keeps one across runs)
        // was written in another checkout path, and runners' work directories differ.
        .update(JSON.stringify(keyParts))
        .update("\0")
        .update(code)
        .digest("hex");
      cacheFile = path.join(dir, key.slice(0, 2), `${key}.json`);
      try {
        const hit = JSON.parse(fs.readFileSync(cacheFile, "utf8"));
        // A hit is still in use: CI keeps the cache across runs and drops entries no run has read lately.
        try {
          const now = new Date();
          fs.utimesSync(cacheFile, now, now);
        } catch {}
        return hit;
      } catch {}
    }

    if (disposed) {
      throw makePoolClosedError();
    }

    let result;
    pool ??= createBabelWorkerPool(REACT_COMPILER_TARGET);
    if (pool) {
      try {
        result = await pool.transform(code, id, wantSourceMap);
      } catch (err) {
        if (disposed || (err && typeof err === "object" && "poolClosed" in err && err.poolClosed)) {
          throw err;
        }
        if (err && typeof err === "object" && "message" in err && ("loc" in err || "code" in err)) {
          this.error({
            message: `[BabelError] ${String(err.message)}`,
            loc: err.loc,
            pos: err.pos,
            cause: err,
            pluginCode: `${String(err.code)}:${String(err.reasonCode)}`,
          });
        }
        // Fall back to in-process transform if worker startup failed unexpectedly.
        result = await origHandler.call(this, code, id, opts);
      }
    } else {
      result = await origHandler.call(this, code, id, opts);
    }

    if (result && cacheFile) {
      // Written whole and renamed into place: files beside this one may read the same key at once.
      try {
        fs.mkdirSync(path.dirname(cacheFile), { recursive: true });
        const temporary = `${cacheFile}.${process.pid}.${crypto.randomUUID()}`;
        fs.writeFileSync(temporary, JSON.stringify(result));
        fs.renameSync(temporary, cacheFile);
      } catch {}
    }
    return result;
  };
  return plugin;
}
