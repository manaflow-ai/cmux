import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Worker } from "node:worker_threads";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";
import {
  computeCheckCacheSalt,
  createCheckDiskCache,
  resolveCompilerCheckCacheDir,
} from "./reactCompilerCheckCache.mjs";
import { compilerSkips } from "./reactCompilerSkips.mjs";
import { shrinkVerdict } from "./ratchet-shrink.mjs";

/**
 * React Compiler bail ratchet for the agent chat (src/agent-session/acpmux). The compiler skips a
 * whole component or hook for one construct it cannot compile (a `try` with no `catch`, `??=`, a ref
 * written or read during render, a closure that reads a value declared below it), and says nothing at
 * build time: the component ships uncompiled, and every render of it re-creates every child's props.
 * The composer was such a component until this check came in: each key rendered its queue and re-wrote the `name`
 * and `type` of its hidden inputs (React re-writes them on every commit), 13 attribute writes a
 * dictated word.
 *
 * Each source file is compiled as the build compiles it (babel-plugin-react-compiler, React
 * `REACT_COMPILER_TARGET`), and each component or hook the compiler skips counts once. Files with
 * skips from before the rule have a count in compiler-bails-baseline.tsv, the known bails. A file
 * fails with more skips than its row (a file with no row may have none), and with fewer until the row
 * is lowered (`--update-baseline`), so the count only moves down. `--update-baseline` refuses to
 * raise a row. A row whose file is gone passes and is dropped on the next `--update-baseline`.
 *
 * React Doctor's `react-hooks-js/*` rules report the same diagnostics site by site against its own
 * baseline (scripts/ci/react-doctor-baseline.json); this counts what they cost, a function left
 * uncompiled, and runs with the other checks on every change.
 */

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const scope = path.join(root, "src/agent-session/acpmux");
const baselinePath = path.join(root, "scripts/compiler-bails-baseline.tsv");
const HEADER =
  "# Functions the React Compiler skips, per file, from before the rule (scripts/check-compiler-bails.mjs). Only moves down.\n";

// In React Compiler's default `infer` compilation mode, a non-JSX `.ts`/`.js` file can only be
// compiled or emit skip diagnostics if it defines/calls a hook, calls React element/wrapper
// factories, or contains a compiler directive.
const NON_JSX_REACT_FILTER =
  /\buse[A-Z0-9]|\buse\s*\(|\b(?:createElement|jsxs?|memo|forwardRef)\b|['"]use (?:no )?(?:memo|forget)/;

/**
 * Whether `file` cannot produce React Compiler bails and can skip Babel without changing results.
 * @param {string} file
 * @param {string} source
 */
export function shouldSkipBailCheck(file, source) {
  return !/\.[jt]sx$/.test(file) && !NON_JSX_REACT_FILTER.test(source);
}

/** @type {{ run: (file: string, source: string) => import("./reactCompilerSkips.mjs").CompilerEvent[] } | null} */
let inProcessRunner = null;
function getInProcessRunner() {
  if (inProcessRunner) return inProcessRunner;
  const req = createRequire(import.meta.url);
  const babel = req("@babel/core");
  const compilerMod = req("babel-plugin-react-compiler");
  const compilerPlugin = compilerMod.default ?? compilerMod;
  /** @type {import("./reactCompilerSkips.mjs").CompilerEvent[] | null} */
  let activeEvents = null;
  const pluginItem = babel.createConfigItem(
    [
      compilerPlugin,
      {
        target: REACT_COMPILER_TARGET,
        logger: {
          logEvent(_filename, event) {
            if (activeEvents) activeEvents.push(event);
          },
        },
      },
    ],
    { type: "plugin" },
  );
  inProcessRunner = {
    run(file, source) {
      /** @type {import("./reactCompilerSkips.mjs").CompilerEvent[]} */
      const events = [];
      const previous = activeEvents;
      activeEvents = events;
      try {
        babel.transformSync(source, {
          filename: file,
          babelrc: false,
          configFile: false,
          code: false,
          parserOpts: { plugins: ["typescript", "jsx"] },
          plugins: [pluginItem],
        });
      } finally {
        activeEvents = previous;
      }
      return events;
    },
  };
  return inProcessRunner;
}

/**
 * Format `events` collected from the compiler logger into `file:line reason` strings.
 * @param {string} file
 * @param {import("./reactCompilerSkips.mjs").CompilerEvent[]} events
 * @returns {string[]}
 */
function formatSkips(file, events) {
  return compilerSkips(events).map((skip) => `${path.relative(root, file)}:${skip.line} ${skip.reason.slice(0, 120)}`);
}

/**
 * Each skipped function in `source` as `file:line reason`, one per function (reactCompilerSkips.mjs: a
 * compile error, a pipeline error or a `"use no memo"` opt-out).
 * @param {string} file
 * @param {string} source
 * @returns {string[]}
 */
export function findBails(file, source) {
  if (shouldSkipBailCheck(file, source)) return [];
  return formatSkips(file, getInProcessRunner().run(file, source));
}

const WORKER_SCRIPT = String.raw`"use strict";
const { parentPort, workerData } = require("node:worker_threads");
const babel = require(workerData.babelPath);
const compilerMod = require(workerData.compilerPath);
const compilerPlugin = compilerMod.default ?? compilerMod;
const SKIP_KINDS = new Set(["CompileError", "CompileSkip", "PipelineError"]);
const copyLoc = (loc) =>
  loc && typeof loc === "object"
    ? {
        start: loc.start ? { line: loc.start.line } : null,
        end: loc.end ? { line: loc.end.line } : null,
      }
    : null;
const serializeEvent = (event) => {
  if (event.kind === "CompileSuccess") {
    return event.fnLoc ? { kind: "CompileSuccess", fnLoc: copyLoc(event.fnLoc), fnName: event.fnName ?? null } : null;
  }
  if (!SKIP_KINDS.has(event.kind)) return null;
  const detail = event.detail && typeof event.detail === "object" ? event.detail : null;
  const options = detail && detail.options && typeof detail.options === "object" ? detail.options : null;
  const firstDetailLoc = Array.isArray(detail?.details) ? copyLoc(detail.details[0]?.loc) : null;
  const firstOptDetailLoc = Array.isArray(options?.details) ? copyLoc(options.details[0]?.loc) : null;
  return {
    kind: event.kind,
    fnLoc: copyLoc(event.fnLoc),
    fnName: event.fnName ?? null,
    reason: event.reason != null ? String(event.reason) : undefined,
    loc: copyLoc(event.loc),
    data: event.data != null ? String(event.data) : undefined,
    detail: detail
      ? {
          reason: detail.reason != null ? String(detail.reason) : undefined,
          loc: copyLoc(detail.loc),
          details: firstDetailLoc ? [{ loc: firstDetailLoc }] : undefined,
          options: options
            ? {
                reason: options.reason != null ? String(options.reason) : undefined,
                loc: copyLoc(options.loc),
                details: firstOptDetailLoc ? [{ loc: firstOptDetailLoc }] : undefined,
              }
            : undefined,
        }
      : undefined,
  };
};
let activeEvents = null;
const pluginItem = babel.createConfigItem(
  [
    compilerPlugin,
    {
      target: workerData.target,
      logger: {
        logEvent(_filename, event) {
          if (!activeEvents) return;
          const kept = serializeEvent(event);
          if (kept) activeEvents.push(kept);
        },
      },
    },
  ],
  { type: "plugin" },
);
parentPort.on("message", ({ seq, file, source }) => {
  const events = [];
  activeEvents = events;
  try {
    babel.transformSync(source, {
      filename: file,
      babelrc: false,
      configFile: false,
      code: false,
      parserOpts: { plugins: ["typescript", "jsx"] },
      plugins: [pluginItem],
    });
    parentPort.postMessage({ seq, events });
  } catch (err) {
    parentPort.postMessage({
      seq,
      error: { message: err?.message ?? String(err), stack: err?.stack, isBabelError: true },
    });
  } finally {
    activeEvents = null;
  }
});
`;

/** @param {number | undefined} workersOption */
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
  return Math.max(1, Math.min(parallelism, 8));
}

const CACHE_NAMESPACE = "check-compiler-bails-v1";
const CACHE_SALT_INPUTS = [
  "scripts/check-compiler-bails.mjs",
  "scripts/reactCompilerSkips.mjs",
  "scripts/reactCompilerCheckCache.mjs",
  "reactCompiler.mjs",
  "package.json",
  "bun.lock",
];
/** @type {string | null | undefined} */
let cachedSalt;
function getCacheSalt() {
  if (cachedSalt === undefined) {
    cachedSalt = computeCheckCacheSalt(CACHE_NAMESPACE, root, CACHE_SALT_INPUTS, [REACT_COMPILER_TARGET]);
  }
  return cachedSalt;
}

/**
 * Runs `findBails` over a batch of `{ file, source }` items, fast-skipping non-JSX files without
 * React signals, reusing content-addressed cached findings when `cacheDir` is provided, and using
 * a worker-thread pool when the uncached candidate count warrants parallelism.
 * @param {Array<{ file: string, source: string }>} items
 * @param {{ workers?: number, createWorker?: () => any, cacheDir?: string | null }} [options]
 * @returns {Promise<string[][]>}
 */
export async function findBailsBatch(items, { workers, createWorker, cacheDir = null } = {}) {
  /** @type {string[][]} */
  const results = Array.from({ length: items.length }, () => []);
  const diskCache = cacheDir
    ? createCheckDiskCache({ cacheDir, namespace: CACHE_NAMESPACE, salt: getCacheSalt() })
    : null;
  /** @type {Array<{ index: number, rel: string, file: string, source: string }>} */
  const candidates = [];
  for (let index = 0; index < items.length; index += 1) {
    const { file, source } = items[index];
    if (shouldSkipBailCheck(file, source)) continue;
    const rel = path.relative(root, file).split(path.sep).join("/");
    if (diskCache) {
      const hit = diskCache.read(rel, source);
      if (hit !== null) {
        results[index] = hit;
        continue;
      }
    }
    candidates.push({ index, rel, file, source });
  }
  if (!candidates.length) return results;

  const maxWorkers = Math.min(resolveWorkerCount(workers), candidates.length);
  if (maxWorkers <= 1 || candidates.length <= 4) {
    for (const item of candidates) {
      const findings = findBails(item.file, item.source);
      results[item.index] = findings;
      diskCache?.write(item.rel, item.source, findings);
    }
    return results;
  }

  const req = createRequire(import.meta.url);
  let babelPath;
  let compilerPath;
  try {
    babelPath = req.resolve("@babel/core");
    compilerPath = req.resolve("babel-plugin-react-compiler");
  } catch {
    for (const item of candidates) {
      const findings = findBails(item.file, item.source);
      results[item.index] = findings;
      diskCache?.write(item.rel, item.source, findings);
    }
    return results;
  }

  const spawnWorker =
    createWorker ??
    (() =>
      new Worker(WORKER_SCRIPT, {
        eval: true,
        workerData: { babelPath, compilerPath, target: REACT_COMPILER_TARGET },
      }));

  let next = 0;
  /** @type {Set<number>} */
  const completed = new Set();
  /** @type {Array<{ terminate: () => Promise<number> }>} */
  const spawned = [];
  try {
    await Promise.all(
      Array.from({ length: maxWorkers }, () => {
        const worker = spawnWorker();
        spawned.push(worker);
        return new Promise((resolve, reject) => {
          /** @type {{ index: number, file: string, source: string } | null} */
          let current = null;
          let settled = false;
          let seq = 0;
          const finish = () => {
            if (settled) return;
            settled = true;
            current = null;
            resolve(undefined);
          };
          const dispatchNext = () => {
            if (settled) return;
            if (next >= candidates.length) {
              finish();
              return;
            }
            current = candidates[next];
            next += 1;
            worker.postMessage({ seq: ++seq, file: current.file, source: current.source });
          };
          worker.on("message", (msg) => {
            if (!current || settled) return;
            if (msg.error) {
              settled = true;
              current = null;
              const err = new Error(msg.error.message);
              if (msg.error.stack) err.stack = msg.error.stack;
              reject(err);
              return;
            }
            const findings = formatSkips(current.file, msg.events);
            results[current.index] = findings;
            diskCache?.write(current.rel, current.source, findings);
            completed.add(current.index);
            dispatchNext();
          });
          worker.on("error", () => {
            // Let the worker exit the pool; its in-flight item (if any) and all unscheduled
            // candidates are drained in-process below so no file is ever silently skipped.
            finish();
          });
          worker.on("exit", (code) => {
            if (!settled && current) {
              settled = true;
              current = null;
              reject(new Error(`check-compiler-bails worker exited with code ${code}`));
            }
          });
          dispatchNext();
        });
      }),
    );
  } finally {
    await Promise.all(spawned.map((worker) => worker.terminate().catch(() => {})));
  }

  for (const item of candidates) {
    if (!completed.has(item.index)) {
      const findings = findBails(item.file, item.source);
      results[item.index] = findings;
      diskCache?.write(item.rel, item.source, findings);
    }
  }
  return results;
}

/** @returns {Map<string, number>} */
function readBaseline() {
  if (!existsSync(baselinePath)) return new Map();
  return new Map(
    readFileSync(baselinePath, "utf8")
      .split("\n")
      .filter((line) => line && !line.startsWith("#"))
      .map((line) => {
        const [file, count] = line.split("\t");
        if (!file || !/^\d+$/.test(count ?? "")) throw new Error(`compiler-bails-baseline.tsv: bad row "${line}"`);
        return /** @type {[string, number]} */ ([file, Number(count)]);
      }),
  );
}

/** @param {Map<string, number>} counts */
function writeBaseline(counts) {
  const rows = [...counts].filter(([, count]) => count > 0).sort(([a], [b]) => a.localeCompare(b));
  writeFileSync(baselinePath, HEADER + rows.map(([file, count]) => `${file}\t${count}`).join("\n") + "\n");
}

/**
 * Files above their baseline row (with their skips) and below it; a row whose file is gone is neither.
 * @param {Map<string, string[]>} found
 * @param {Map<string, number>} baseline
 * @param {(file: string) => boolean} exists
 */
export function compareToBaseline(found, baseline, exists) {
  /** @type {string[]} */
  const grew = [];
  /** @type {string[]} */
  const shrank = [];
  for (const file of [...new Set([...found.keys(), ...baseline.keys()])].sort()) {
    const now = found.get(file)?.length ?? 0;
    const before = baseline.get(file) ?? 0;
    if (!found.has(file) && !exists(file)) continue;
    if (now > before)
      grew.push(`  ${file}: ${now} skipped, baseline ${before}\n    ${(found.get(file) ?? []).join("\n    ")}`);
    else if (now < before) shrank.push(`  ${file}: ${now} skipped, baseline ${before}`);
  }
  return { grew, shrank };
}

/** @param {string} name */
function isSource(name) {
  return (
    /\.[jt]sx?$/.test(name) && !name.endsWith(".d.ts") && !/[._](?:test|spec|gallery|fixture)\.[jt]sx?$/.test(name)
  );
}

/** The files (relative to webviews/) every file's count depends on: a change to one checks every file. */
const GLOBAL_INPUTS = [
  "scripts/check-compiler-bails.mjs",
  "scripts/reactCompilerSkips.mjs",
  "scripts/reactCompilerCheckCache.mjs",
  "scripts/compiler-bails-baseline.tsv",
  "reactCompiler.mjs",
  "package.json",
  "bun.lock",
];

/**
 * The scope's files (relative to webviews/) a change touches, read from LIST (one repo-relative path per line,
 * written by scripts/web_lint_prepush.py --new-only for the fast gates), or null to check every file. Each file's
 * count depends only on its own source, this script, reactCompiler.mjs, the compiler's version and its baseline row,
 * so a change to one of GLOBAL_INPUTS checks every file; a test, a gallery or any other file changes no count. The
 * other files' counts are the base's; the full run on every feat-cmux-next push holds them. (A first cut checked
 * every file for any change outside src/, and most web pull requests touch test/: still 62-66 s, job 136976630509.)
 * @param {string | undefined} list
 * @returns {string[] | null}
 */
export function changedSources(list) {
  if (!list || !existsSync(list)) return null;
  const changed = readFileSync(list, "utf8").split("\n").filter(Boolean);
  const inside = changed.filter((file) => file.startsWith("webviews/")).map((file) => file.slice("webviews/".length));
  if (inside.some((file) => GLOBAL_INPUTS.includes(file))) return null;
  const prefix = `${path.relative(root, scope)}/`;
  return inside.filter((file) => file.startsWith(prefix));
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  /** @type {Array<{ rel: string, file: string, source: string }>} */
  const files = [];
  /** @param {string} directory */
  function collect(directory) {
    for (const entry of readdirSync(directory, { withFileTypes: true })) {
      const file = path.join(directory, entry.name);
      if (entry.isDirectory()) collect(file);
      else if (isSource(entry.name)) {
        files.push({ rel: path.relative(root, file), file, source: readFileSync(file, "utf8") });
      }
    }
  }
  const updating = process.argv.includes("--update-baseline");
  const only = updating ? null : changedSources(process.env.CMUX_WEB_LINT_CHANGED_FILES);
  if (only) {
    for (const rel of only) {
      const full = path.join(root, rel);
      if (existsSync(full) && isSource(path.basename(rel))) {
        files.push({ rel, file: full, source: readFileSync(full, "utf8") });
      }
    }
  } else collect(scope);

  /** @type {Map<string, string[]>} */
  const found = new Map();
  const batch = await findBailsBatch(files, { cacheDir: resolveCompilerCheckCacheDir() });
  for (let index = 0; index < files.length; index += 1) {
    if (batch[index].length) found.set(files[index].rel, batch[index]);
  }
  const counts = new Map([...found].map(([file, bails]) => [file, bails.length]));
  const baseline = only ? new Map([...readBaseline()].filter(([file]) => only.includes(file))) : readBaseline();
  const { grew, shrank } = compareToBaseline(found, baseline, (file) => existsSync(path.join(root, file)));
  if (only) console.log(`check-compiler-bails: ${only.length} changed file(s) checked (the change's own)`);
  if (updating) {
    if (grew.length && existsSync(baselinePath)) {
      console.error("check-compiler-bails: refusing to raise the baseline; make the function compile instead:");
      console.error(grew.join("\n"));
      process.exit(1);
    }
    writeBaseline(counts);
    console.log(`check-compiler-bails: baseline written (${counts.size} files)`);
    process.exit(0);
  }
  if (grew.length) {
    console.error(
      "check-compiler-bails: the React Compiler skips a component or hook it compiled before (or one in a file with no skips). Make it compile: move a `try` into a plain function, write a ref in an effect or a handler, declare a value above the closure that reads it:",
    );
    console.error(grew.join("\n"));
  }
  if (shrank.length) {
    console.error(
      "check-compiler-bails: fewer skipped functions than the baseline; lower it (bun run check:compiler-bails --update-baseline):",
    );
    console.error(shrank.join("\n"));
  }
  if (grew.length || shrinkVerdict("check-compiler-bails", shrank)) process.exitCode = 1;
  else console.log(`Compiler bails checked (${[...counts.values()].reduce((a, b) => a + b, 0)} on the baseline).`);
}
