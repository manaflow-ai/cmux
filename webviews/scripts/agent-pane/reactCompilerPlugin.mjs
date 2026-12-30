// The esbuild plugin that runs the React Compiler over first-party sources, shared by
// bundle.mjs (the shipped agent pane and pages) and tests that run the compiled output.
//
// babel: babel-plugin-react-compiler; TypeScript and JSX are only parsed there, so esbuild
// still strips the types. Non-JSX `.ts` files without hooks, React element factories, or
// compiler directives skip Babel directly, and cache misses compile in parallel across a
// lazy `node:worker_threads` pool (matching webviews/reactCompiler.mjs for Vite).
// oxc: oxc-transform-react, which strips the types and keeps JSX; a fatal result fails the
// build. Components the compiler skips or bails out on go to `onDiagnostic`, and each
// compiled function (Babel) or file (Oxc) to `onCompiled`.
import crypto from "node:crypto";
import fs from "node:fs";
import { readFile } from "node:fs/promises";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { Worker } from "node:worker_threads";
import { REACT_COMPILER_TARGET } from "../../reactCompiler.mjs";

// In React Compiler's default `infer` compilation mode, a `.ts` file (which cannot contain JSX
// syntax) can only be compiled or emit compiler diagnostics if it defines/calls a hook (`useX`
// or `use(...)`), calls React element/wrapper factories, or contains a compiler directive.
export const NON_JSX_REACT_FILTER =
  /\buse[A-Z0-9]|\buse\s*\(|\b(?:createElement|jsxs?|memo|forwardRef)\b|['"]use (?:no )?(?:memo|forget)/;

/** Whether a file can skip the Babel React Compiler pass without changing output or diagnostics. */
export function shouldSkipBabelTransform(file, source) {
  return !file.endsWith(".tsx") && !NON_JSX_REACT_FILTER.test(source);
}

function lineOf(source, offset) {
  let line = 1;
  for (let index = 0; index < offset && index < source.length; index++) if (source.charCodeAt(index) === 10) line++;
  return line;
}

// Self-contained CJS worker script: loads @babel/core and babel-plugin-react-compiler once per
// worker and compiles files in parallel across CPU cores instead of serializing Babel on the
// single JS event loop while esbuild dispatches concurrent onLoad callbacks.
//
// Babel + babel-plugin-react-compiler allocate tens of megabytes of short-lived AST/HIR objects
// per file (and multi-gigabyte dataflow maps on very large components). Under Bun's JavaScriptCore,
// each worker thread has an independent JSC VM whose default GC threshold scales with total host
// RAM, allowing 4 workers compiling ~1,500+ files to retain 8-12+ GiB of dead garbage when live
// heap is ~40-60 MiB/worker. We:
//   1. Serialize "heavy" files (>= 64 KiB) one at a time across the worker pool so multiple huge
//      components never stack InferMutationAliasingEffects peaks concurrently, while remaining
//      workers stay busy on normal files.
//   2. Run periodic Bun.gc(true) on normal files and mid-pipeline + post-file Bun.gc(true) +
//      Bun.shrink() on heavy files (no-op under Node).
const HEAVY_FILE_BYTES = 64 * 1024;
const BUN_GC_FILE_INTERVAL = 32;
const BUN_GC_BYTE_INTERVAL = 768 * 1024;
const BUN_MAIN_GC_FILE_INTERVAL = 64;
const BUN_MAIN_GC_BYTE_INTERVAL = 4 * 1024 * 1024;

function reclaimBunHeap(shrink = false) {
  if (typeof globalThis.Bun?.gc === "function") {
    globalThis.Bun.gc(true);
    if (shrink && typeof globalThis.Bun?.shrink === "function") globalThis.Bun.shrink();
  }
}

const WORKER_SCRIPT = String.raw`"use strict";
const { parentPort, workerData } = require("node:worker_threads");
const babel = require(workerData.babelPath);
const compilerMod = require(workerData.compilerPath);
const compilerPlugin = compilerMod.default ?? compilerMod;
const bunGc = typeof globalThis.Bun?.gc === "function" ? () => globalThis.Bun.gc(true) : null;
const bunShrink = typeof globalThis.Bun?.shrink === "function" ? () => globalThis.Bun.shrink() : null;
let filesSinceGc = 0;
let bytesSinceGc = 0;
let active = null;
const pluginItem = babel.createConfigItem(
  [
    compilerPlugin,
    {
      target: workerData.target,
      logger: {
        logEvent(_filename, event) {
          if (!active) return;
          if (event.kind === "CompileSuccess") {
            active.compiled.push(active.relative + ":" + (event.fnName ?? "anonymous"));
          }
          if (
            event.kind === "CompileError" ||
            event.kind === "CompileSkip" ||
            event.kind === "PipelineError"
          ) {
            const detail = event.detail ?? {};
            active.diagnostics.push({
              file: active.relative,
              kind: event.kind,
              function: event.fnName ?? null,
              line: event.fnLoc?.start?.line ?? detail.loc?.start?.line ?? null,
              reason: String(detail.reason ?? detail.options?.reason ?? event.reason ?? event.data ?? "unknown"),
            });
          }
        },
        debugLogIRs(event) {
          if (
            bunGc &&
            active?.heavy &&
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
parentPort.on("message", ({ seq, file, relative, source, heavy }) => {
  const state = { relative, heavy: Boolean(heavy), compiled: [], diagnostics: [] };
  active = state;
  try {
    const result = babel.transformSync(source, {
      filename: file,
      babelrc: false,
      configFile: false,
      sourceMaps: false,
      compact: false,
      retainLines: false,
      parserOpts: { plugins: ["jsx", "typescript"] },
      plugins: [pluginItem],
    });
    parentPort.postMessage({
      seq,
      code: result?.code ?? source,
      compiled: state.compiled,
      diagnostics: state.diagnostics,
    });
  } catch (err) {
    parentPort.postMessage({
      seq,
      error: {
        isBabelError: true,
        message: err?.message ?? String(err),
        stack: err?.stack,
        code: err?.code,
        reasonCode: err?.reasonCode,
        loc: err?.loc,
        pos: err?.pos,
      },
    });
  } finally {
    active = null;
    if (bunGc) {
      if (state.heavy) {
        filesSinceGc = 0;
        bytesSinceGc = 0;
        bunGc();
        if (bunShrink) bunShrink();
      } else {
        filesSinceGc += 1;
        bytesSinceGc += source.length;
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

function resolveWorkerCount(workersOption) {
  if (typeof workersOption === "number" && Number.isFinite(workersOption)) {
    return Math.max(1, Math.floor(workersOption));
  }
  const envRaw = process.env.CMUX_REACT_COMPILER_WORKERS;
  if (envRaw !== undefined && envRaw !== "") {
    const parsed = Number.parseInt(envRaw, 10);
    if (Number.isFinite(parsed) && parsed >= 1) return parsed;
  }
  const parallelism = typeof os.availableParallelism === "function" ? os.availableParallelism() : os.cpus().length;
  return Math.max(1, Math.min(parallelism, 4));
}

function createBabelWorkerPool(target, maxWorkers) {
  if (maxWorkers <= 1) return null;
  const req = createRequire(import.meta.url);
  let babelPath;
  let compilerPath;
  try {
    babelPath = req.resolve("@babel/core");
    compilerPath = req.resolve("babel-plugin-react-compiler");
  } catch {
    return null;
  }

  /** @type {Array<{ worker: Worker, busy: boolean, heavy: boolean, task: null | { resolve: Function, reject: Function } }>} */
  const slots = [];
  /** @type {Array<{ file: string, relative: string, source: string, heavy: boolean, resolve: Function, reject: Function }>} */
  const normalQueue = [];
  /** @type {Array<{ file: string, relative: string, source: string, heavy: boolean, resolve: Function, reject: Function }>} */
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

  const dispatch = (slot) => {
    const next = takeNext();
    if (!next) {
      slot.busy = false;
      slot.heavy = false;
      slot.task = null;
      slot.worker.unref();
      return;
    }
    slot.busy = true;
    slot.heavy = next.heavy;
    if (next.heavy) heavyBusy = true;
    slot.task = { resolve: next.resolve, reject: next.reject };
    slot.worker.ref();
    slot.worker.postMessage({
      seq: ++seq,
      file: next.file,
      relative: next.relative,
      source: next.source,
      heavy: next.heavy,
    });
  };

  const failSlot = (slot, err) => {
    const task = slot.task;
    if (slot.heavy) heavyBusy = false;
    slot.task = null;
    slot.busy = false;
    slot.heavy = false;
    const index = slots.indexOf(slot);
    if (index !== -1) slots.splice(index, 1);
    if (task) task.reject(err);
    if (!closed) drain();
  };

  const spawnSlot = () => {
    const worker = new Worker(WORKER_SCRIPT, {
      eval: true,
      workerData: { babelPath, compilerPath, target },
    });
    const slot = { worker, busy: false, heavy: false, task: null };
    worker.on("message", (msg) => {
      const task = slot.task;
      if (slot.heavy) heavyBusy = false;
      slot.task = null;
      slot.heavy = false;
      if (task) {
        if (msg.error) {
          const err = new Error(msg.error.message);
          if (msg.error.stack) err.stack = msg.error.stack;
          if (msg.error.code !== undefined) err.code = msg.error.code;
          if (msg.error.reasonCode !== undefined) err.reasonCode = msg.error.reasonCode;
          if (msg.error.loc !== undefined) err.loc = msg.error.loc;
          if (msg.error.pos !== undefined) err.pos = msg.error.pos;
          err.isBabelError = Boolean(msg.error.isBabelError);
          task.reject(err);
        } else {
          task.resolve(msg);
        }
      }
      if (!closed) {
        dispatch(slot);
        drain();
      }
    });
    worker.on("error", (err) => failSlot(slot, err));
    worker.on("exit", (code) => {
      if (!closed && slot.task) {
        failSlot(slot, new Error(`react compiler worker exited with code ${code}`));
      }
    });
    worker.unref();
    slots.push(slot);
    return slot;
  };

  const drain = () => {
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
    transform(file, relative, source) {
      return new Promise((resolve, reject) => {
        const heavy = source.length >= HEAVY_FILE_BYTES;
        (heavy ? heavyQueue : normalQueue).push({ file, relative, source, heavy, resolve, reject });
        drain();
      });
    },
    close() {
      closed = true;
      heavyBusy = false;
      normalQueue.length = 0;
      heavyQueue.length = 0;
      for (const slot of slots.splice(0)) {
        slot.worker.terminate().catch(() => {});
      }
    },
  };
}

let inProcessBabel = null;
function getInProcessBabel() {
  if (inProcessBabel) return inProcessBabel;
  const req = createRequire(import.meta.url);
  const babel = req("@babel/core");
  const compilerMod = req("babel-plugin-react-compiler");
  const compilerPlugin = compilerMod.default ?? compilerMod;
  let active = null;
  const pluginItem = babel.createConfigItem(
    [
      compilerPlugin,
      {
        target: REACT_COMPILER_TARGET,
        logger: {
          logEvent(_filename, event) {
            if (!active) return;
            if (event.kind === "CompileSuccess") {
              active.onCompiled(`${active.relative}:${event.fnName ?? "anonymous"}`);
            }
            if (event.kind === "CompileError" || event.kind === "CompileSkip" || event.kind === "PipelineError") {
              const detail = event.detail ?? {};
              active.onDiagnostic({
                file: active.relative,
                kind: event.kind,
                function: event.fnName ?? null,
                line: event.fnLoc?.start?.line ?? detail.loc?.start?.line ?? null,
                reason: String(detail.reason ?? detail.options?.reason ?? event.reason ?? event.data ?? "unknown"),
              });
            }
          },
          debugLogIRs(event) {
            if (
              active?.heavy &&
              (event.name === "InferMutationAliasingEffects" || event.name === "InferReactivePlaces")
            ) {
              reclaimBunHeap(true);
            }
          },
        },
      },
    ],
    { type: "plugin" },
  );
  let inProcessFilesSinceGc = 0;
  let inProcessBytesSinceGc = 0;
  inProcessBabel = {
    transform(file, relative, source, onCompiled, onDiagnostic) {
      const previous = active;
      const heavy = source.length >= HEAVY_FILE_BYTES;
      active = { relative, heavy, onCompiled, onDiagnostic };
      try {
        const result = babel.transformSync(source, {
          filename: file,
          babelrc: false,
          configFile: false,
          sourceMaps: false,
          compact: false,
          retainLines: false,
          parserOpts: { plugins: ["jsx", "typescript"] },
          plugins: [pluginItem],
        });
        return { contents: result?.code ?? source, loader: file.endsWith(".tsx") ? "tsx" : "ts" };
      } finally {
        active = previous;
        if (heavy) {
          inProcessFilesSinceGc = 0;
          inProcessBytesSinceGc = 0;
          reclaimBunHeap(true);
        } else {
          inProcessFilesSinceGc += 1;
          inProcessBytesSinceGc += source.length;
          if (inProcessFilesSinceGc >= BUN_GC_FILE_INTERVAL || inProcessBytesSinceGc >= BUN_GC_BYTE_INTERVAL) {
            inProcessFilesSinceGc = 0;
            inProcessBytesSinceGc = 0;
            reclaimBunHeap(false);
          }
        }
      }
    },
  };
  return inProcessBabel;
}

function compileWithBabelInProcess(file, relative, source, onCompiled, onDiagnostic) {
  return getInProcessBabel().transform(file, relative, source, onCompiled, onDiagnostic);
}

let oxcTransformSync = null;
function getOxcTransformSync() {
  if (!oxcTransformSync) {
    const req = createRequire(import.meta.url);
    oxcTransformSync = req("oxc-transform-react").transformSync;
  }
  return oxcTransformSync;
}

// Oxc reports diagnostics per finding, not per function, and has no success event.
function compileWithOxc(file, relative, source, onCompiled, onDiagnostic) {
  const result = getOxcTransformSync()(file, source, {
    lang: file.endsWith(".tsx") ? "tsx" : "ts",
    sourceType: "module",
    jsx: "preserve",
    reactCompiler: { target: REACT_COMPILER_TARGET },
  });
  for (const error of result.errors) {
    onDiagnostic({
      file: relative,
      kind: error.severity,
      function: null,
      line: error.labels[0] ? lineOf(source, error.labels[0].start) : null,
      reason: error.message,
    });
  }
  if (result.fatal) {
    const detail = result.errors.map((error) => error.codeframe ?? error.message).join("\n\n");
    throw new Error(`React Compiler (oxc) failed on ${relative}:\n${detail || "unknown error"}`);
  }
  onCompiled(relative);
  return { contents: result.code, loader: "jsx" };
}

/**
 * @param {{ mode: "babel" | "oxc", srcRoot: string, onCompiled?: (id: string) => void,
 *   onDiagnostic?: (diagnostic: object) => void, cacheDir?: string, workers?: number }} options
 */
export function reactCompilerPlugin({
  mode,
  srcRoot,
  onCompiled = () => {},
  onDiagnostic = () => {},
  cacheDir = process.env.CMUX_VITE_TRANSFORM_CACHE,
  workers,
}) {
  if (mode !== "babel" && mode !== "oxc") {
    throw new Error(`reactCompilerPlugin requires CMUX_REACT_COMPILER="babel" or "oxc", got ${JSON.stringify(mode)}`);
  }
  const maxWorkers = resolveWorkerCount(workers);
  /** @type {ReturnType<typeof createBabelWorkerPool>} */
  let pool = null;
  let poolAttempted = false;
  const closePool = () => {
    if (pool) {
      pool.close();
      pool = null;
    }
    poolAttempted = false;
  };
  const compileWithBabel = async (file, relative, source, recordCompiled, recordDiagnostic) => {
    if (!poolAttempted) {
      poolAttempted = true;
      pool = createBabelWorkerPool(REACT_COMPILER_TARGET, maxWorkers);
    }
    if (pool) {
      try {
        const out = await pool.transform(file, relative, source);
        for (const id of out.compiled) recordCompiled(id);
        for (const diagnostic of out.diagnostics) recordDiagnostic(diagnostic);
        return { contents: out.code, loader: file.endsWith(".tsx") ? "tsx" : "ts" };
      } catch (err) {
        if (err && typeof err === "object" && "isBabelError" in err && err.isBabelError) throw err;
        // Fall back to in-process transform if worker startup or IPC failed unexpectedly.
      }
    }
    return compileWithBabelInProcess(file, relative, source, recordCompiled, recordDiagnostic);
  };
  const uncached = mode === "oxc" ? compileWithOxc : compileWithBabel;
  const compile = cacheDir ? cachedCompile(uncached, mode, srcRoot, cacheDir) : uncached;
  let mainFilesSinceGc = 0;
  let mainBytesSinceGc = 0;
  return {
    name: "react-compiler",
    setup(context) {
      context.onLoad({ filter: /\.(tsx|ts)$/ }, async (args) => {
        if (!args.path.startsWith(srcRoot + path.sep) || args.path.endsWith(".d.ts")) return undefined;
        const source = await readFile(args.path, "utf8");
        if (mode === "babel" && shouldSkipBabelTransform(args.path, source)) {
          return { contents: source, loader: "ts" };
        }
        const out = await compile(args.path, path.relative(srcRoot, args.path), source, onCompiled, onDiagnostic);
        mainFilesSinceGc += 1;
        mainBytesSinceGc += source.length + (out?.contents?.length ?? 0);
        if (mainFilesSinceGc >= BUN_MAIN_GC_FILE_INTERVAL || mainBytesSinceGc >= BUN_MAIN_GC_BYTE_INTERVAL) {
          mainFilesSinceGc = 0;
          mainBytesSinceGc = 0;
          reclaimBunHeap(false);
        }
        return out;
      });
      if (typeof context.onEnd === "function") {
        context.onEnd(() => {
          closePool();
          reclaimBunHeap(true);
        });
      }
    },
  };
}

/**
 * The compiler's output kept on disk in CMUX_VITE_TRANSFORM_CACHE when that is set, as reactCompiler.mjs
 * keeps Vite's. The Babel pass is most of an agent pane bundle: build-agent-pane-web.sh took 60 s in
 * cmux-tui-build-package.yml's x86_64 thin leg (job 140256154463, 1,515 functions compiled), and the
 * sources change little between runs. The key is the mode, the target, the lockfile, the file (relative
 * to src/, so a cache written in another checkout path hits) and its exact source, so a hit is the output
 * the pass would make. Its compiled functions and diagnostics replay with it, so the bundle's report is
 * the same. Entries live under bundle/, beside Vite's. Unset, nothing changes.
 */
function cachedCompile(compile, mode, srcRoot, cacheDir) {
  let lock = "";
  try {
    lock = crypto
      .createHash("sha256")
      .update(fs.readFileSync(path.join(srcRoot, "..", "bun.lock")))
      .digest("hex");
  } catch {}
  const salt = JSON.stringify(["bundle-v1", mode, REACT_COMPILER_TARGET, lock]);
  return async (file, relative, source, onCompiled, onDiagnostic) => {
    const key = crypto.createHash("sha256").update(`${salt}\0${relative}\0`).update(source).digest("hex");
    const entry = path.join(cacheDir, "bundle", key.slice(0, 2), `${key}.json`);
    try {
      const hit = JSON.parse(fs.readFileSync(entry, "utf8"));
      for (const id of hit.compiled) onCompiled(id);
      for (const diagnostic of hit.diagnostics) onDiagnostic(diagnostic);
      // A hit is still in use: CI keeps the cache across runs and drops entries no run has read lately.
      try {
        const now = new Date();
        fs.utimesSync(entry, now, now);
      } catch {}
      return hit.result;
    } catch {}
    const compiled = [];
    const diagnostics = [];
    const result = await compile(
      file,
      relative,
      source,
      (id) => {
        compiled.push(id);
        onCompiled(id);
      },
      (diagnostic) => {
        diagnostics.push(diagnostic);
        onDiagnostic(diagnostic);
      },
    );
    // Written whole and renamed into place: another bundle may read the same key at once.
    try {
      fs.mkdirSync(path.dirname(entry), { recursive: true });
      const temporary = `${entry}.${process.pid}.${crypto.randomUUID()}`;
      fs.writeFileSync(temporary, JSON.stringify({ result, compiled, diagnostics }));
      fs.renameSync(temporary, entry);
    } catch {}
    return result;
  };
}
