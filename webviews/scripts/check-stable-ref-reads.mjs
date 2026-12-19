import { existsSync, readFileSync, readdirSync } from "node:fs";
import { createRequire } from "node:module";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { Worker, isMainThread, parentPort, workerData } from "node:worker_threads";
import { cleanFiles } from "./clean-files.mjs";
import {
  computeCheckCacheSalt,
  createCheckDiskCache,
  resolveCompilerCheckCacheDir,
} from "./reactCompilerCheckCache.mjs";
import { REACT_COMPILER_TARGET } from "../reactCompiler.mjs";

/**
 * Stable-ref reads during render (cmux#65480, cmux#67649). The React Compiler memoizes a call made
 * during render on the values it reads. A call on a value that never changes (a `useState` value with
 * no setter, a `useMemo(..., [])`) is computed once and served from the cache on every later render.
 * If that value is a mutable store (composer/promptText.ts's `PromptText`), the call returns its first
 * answer forever:
 *
 *     const [promptText] = useState(() => new PromptText());
 *     ... value: promptText.getText(),   // cached on `promptText`: a send's clear never reaches the field
 *
 * A call with an argument that changes is recomputed when the argument changes, so a cache keyed by
 * its arguments (`ranking.read(sessions, ...)`) passes; the rule is about calls with no arguments, or
 * only literals, whose answer comes from state the compiler cannot see.
 *
 * jsdom tests run uncompiled code, so they pass on this; only the shipped (compiled) bundle breaks.
 *
 * This compiles each file as the build does (babel-plugin-react-compiler, `REACT_COMPILER_TARGET`) and
 * refuses such a call where the compiled code put it: inside a memo block (`if ($[n] !== ...)`) of a
 * component or hook, outside any nested function (a handler or an effect runs on its own, not from
 * the render cache). A call the compiler leaves outside a memo block runs on every render and passes;
 * so does a function the compiler skips (check-compiler-bails.mjs counts those). Read the store through a subscription that
 * renders (`usePromptFacts`, `useSyncExternalStore`) and use that snapshot instead. A call that is
 * truly pure (a formatter built once, then called with arguments) may stay with a reason on the line
 * or the line above: `// stable-ref-read: <why it cannot go stale>`.
 *
 * Scope: every source file under webviews/src. Under the fast gates (CMUX_WEB_LINT_CHANGED_FILES, as
 * check-compiler-bails.mjs reads it) only the change's own files: each file's findings depend on its
 * source, this script, reactCompiler.mjs and the compiler's version alone. A full run checks every
 * candidate file in parallel across worker threads; the feat-cmux-next push's web lint runs it.
 */

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const scope = path.join(root, "src");
const ALLOW = /stable-ref-read:\s*\S/;

// `stableBindings` only tracks bindings initialized from `useState` or `useMemo`. Any file whose
// source contains neither identifier is guaranteed to produce zero findings without invoking Babel.
export const STABLE_BINDING_HINT = /\b(?:useState|useMemo)\b/;

/**
 * Whether `source` can skip Babel compilation without changing `findStableRefReads` output.
 * @param {string} source
 */
export function shouldSkipStableRefCheck(source) {
  return !STABLE_BINDING_HINT.test(source);
}

/** @type {{ parseSync: Function, transformFromAstSync: Function, traverse: Function, pluginItem: unknown } | null} */
let babelRuntime = null;
function getBabelRuntime() {
  if (babelRuntime) return babelRuntime;
  const req = createRequire(import.meta.url);
  const babel = req("@babel/core");
  const compilerMod = req("babel-plugin-react-compiler");
  const compilerPlugin = compilerMod.default ?? compilerMod;
  const pluginItem = babel.createConfigItem([compilerPlugin, { target: REACT_COMPILER_TARGET }], { type: "plugin" });
  babelRuntime = {
    parseSync: babel.parseSync,
    transformFromAstSync: babel.transformFromAstSync,
    traverse: babel.traverse,
    pluginItem,
  };
  return babelRuntime;
}

/** @param {any} node */
function unwrapExpr(node) {
  let cur = node;
  while (
    cur &&
    (cur.type === "TSAsExpression" ||
      cur.type === "TSSatisfiesExpression" ||
      cur.type === "TSTypeAssertion" ||
      cur.type === "TSNonNullExpression" ||
      cur.type === "ParenthesizedExpression")
  ) {
    cur = cur.expression;
  }
  return cur;
}

const FUNCTION_NODE_TYPES = new Set([
  "FunctionDeclaration",
  "FunctionExpression",
  "ArrowFunctionExpression",
  "ObjectMethod",
  "ClassMethod",
  "ClassPrivateMethod",
]);
const SKIP_AST_KEYS = new Set(["loc", "start", "end", "tokens", "comments", "extra"]);

/**
 * Whether a binding pattern (`Identifier`, `ArrayPattern`, `ObjectPattern`, `RestElement`,
 * `AssignmentPattern`, or `TSParameterProperty`) binds `name`.
 * @param {any} pattern
 * @param {string} name
 * @returns {boolean}
 */
function patternBindsName(pattern, name) {
  const stack = [pattern];
  while (stack.length > 0) {
    const node = stack.pop();
    if (!node || typeof node !== "object") continue;
    if (node.type === "Identifier") {
      if (node.name === name) return true;
    } else if (node.type === "ArrayPattern") {
      for (const el of node.elements) if (el) stack.push(el);
    } else if (node.type === "ObjectPattern") {
      for (const prop of node.properties) {
        if (prop?.type === "RestElement") stack.push(prop.argument);
        else if (prop?.type === "ObjectProperty") stack.push(prop.value);
      }
    } else if (node.type === "RestElement") {
      stack.push(node.argument);
    } else if (node.type === "AssignmentPattern") {
      stack.push(node.left);
    } else if (node.type === "TSParameterProperty") {
      stack.push(node.parameter);
    }
  }
  return false;
}

/**
 * Whether `fnNode` contains any value-position `Identifier` reference to `name` other than `declId`
 * itself (ignoring non-computed member properties, non-computed object keys, binding positions,
 * shadowed nested function/catch parameters, and TS type nodes).
 * @param {any} fnNode
 * @param {string} name
 * @param {any} declId
 * @returns {boolean}
 */
function hasIdentifierReferenceInFunction(fnNode, name, declId) {
  /** @type {Array<{ node: any, parent: any, parentKey: string }>} */
  const stack = [{ node: fnNode?.body ?? fnNode, parent: fnNode, parentKey: "body" }];
  while (stack.length > 0) {
    const { node, parent, parentKey } = stack.pop();
    if (!node || typeof node !== "object") continue;
    const type = node.type;
    if (
      typeof type === "string" &&
      type.startsWith("TS") &&
      !type.endsWith("Expression") &&
      type !== "TSTypeAssertion"
    ) {
      continue;
    }
    if (node !== fnNode && FUNCTION_NODE_TYPES.has(type)) {
      if (node.id?.type === "Identifier" && node.id.name === name) continue;
      if (Array.isArray(node.params) && node.params.some((param) => patternBindsName(param, name))) continue;
    }
    if (type === "CatchClause" && node.param && patternBindsName(node.param, name)) {
      continue;
    }
    if (type === "Identifier") {
      if (node === declId || node.name !== name) continue;
      if (
        (parent?.type === "MemberExpression" || parent?.type === "OptionalMemberExpression") &&
        parentKey === "property" &&
        !parent.computed
      ) {
        continue;
      }
      if (parent?.type === "ObjectProperty" && parentKey === "key" && !parent.computed && !parent.shorthand) {
        continue;
      }
      if (parent?.type === "ObjectMethod" && parentKey === "key" && !parent.computed) {
        continue;
      }
      if (
        (parent?.type === "ClassMethod" || parent?.type === "ClassProperty") &&
        parentKey === "key" &&
        !parent.computed
      ) {
        continue;
      }
      if (
        parent?.type === "LabeledStatement" ||
        parent?.type === "BreakStatement" ||
        parent?.type === "ContinueStatement" ||
        parent?.type === "CatchClause" ||
        parent?.type === "ArrayPattern" ||
        parent?.type === "RestElement" ||
        (parent?.type === "VariableDeclarator" && parentKey === "id") ||
        (parent?.type === "AssignmentPattern" && parentKey === "left") ||
        (FUNCTION_NODE_TYPES.has(parent?.type) && (parentKey === "id" || parentKey === "params"))
      ) {
        continue;
      }
      return true;
    }
    for (const key of Object.keys(node)) {
      if (
        SKIP_AST_KEYS.has(key) ||
        key === "typeAnnotation" ||
        key === "returnType" ||
        key === "typeParameters" ||
        (type === "VariableDeclarator" && key === "id")
      ) {
        continue;
      }
      const child = node[key];
      if (!child || typeof child !== "object") continue;
      if (Array.isArray(child)) {
        for (let i = child.length - 1; i >= 0; i -= 1) {
          if (child[i] && typeof child[i] === "object") stack.push({ node: child[i], parent: node, parentKey: key });
        }
      } else if (typeof child.type === "string") {
        stack.push({ node: child, parent: node, parentKey: key });
      }
    }
  }
  return false;
}

/**
 * Fast, sound AST pre-check before invoking `babel-plugin-react-compiler`.
 * `stableBindings()` collects `const [v] = useState(...)` (with no setter) and
 * `const v = useMemo(..., [])` (empty dependency array) from the compiled AST. Because React
 * Compiler can lower `let`/`var` bindings to `const`, unwrap TypeScript assertions, and strip
 * unused destructured `useState` setters (including rest patterns), we match all variable kinds,
 * unwrap TS wrappers, and verify setter references per enclosing function AST.
 * @param {any} ast
 * @returns {boolean}
 */
export function hasStableBindingCandidate(ast) {
  const rootNode = ast?.program ?? ast;
  /** @type {Array<{ node: any, fn: any }>} */
  const stack = [{ node: rootNode, fn: rootNode }];
  while (stack.length > 0) {
    const { node, fn } = stack.pop();
    if (!node || typeof node !== "object") continue;
    const enclosingFn = FUNCTION_NODE_TYPES.has(node.type) ? node : fn;
    if (node.type === "VariableDeclaration" && Array.isArray(node.declarations)) {
      for (const decl of node.declarations) {
        if (!decl || decl.type !== "VariableDeclarator") continue;
        const init = unwrapExpr(decl.init);
        const hook = hookName(init);
        const id = decl.id;
        if (hook === "useState" && id?.type === "ArrayPattern") {
          const [value, setter] = id.elements;
          if (value?.type === "Identifier") {
            if (!setter || setter.type !== "Identifier") return true;
            if (!hasIdentifierReferenceInFunction(enclosingFn, setter.name, setter)) return true;
          }
        } else if (hook === "useMemo" && id?.type === "Identifier") {
          const deps = unwrapExpr(init.arguments?.[1]);
          if (deps?.type === "ArrayExpression" && deps.elements.length === 0) return true;
        }
      }
    }
    for (const key of Object.keys(node)) {
      if (SKIP_AST_KEYS.has(key)) continue;
      const child = node[key];
      if (!child || typeof child !== "object") continue;
      if (Array.isArray(child)) {
        for (let i = child.length - 1; i >= 0; i -= 1) {
          if (child[i] && typeof child[i] === "object") stack.push({ node: child[i], fn: enclosingFn });
        }
      } else if (typeof child.type === "string") {
        stack.push({ node: child, fn: enclosingFn });
      }
    }
  }
  return false;
}

/** @param {string} name */
const isComponentOrHook = (name) => /^[A-Z]/.test(name) || /^use[A-Z0-9]/.test(name);

/** The name of the component or hook `fn` is, or null. @param {any} fnPath */
function renderFunctionName(fnPath) {
  const node = fnPath.node;
  if (node.type === "FunctionDeclaration") return node.id?.name ?? null;
  let parent = fnPath.parentPath;
  // forwardRef(...) / memo(...) wrappers
  while (parent?.node.type === "CallExpression") parent = parent.parentPath;
  if (parent?.node.type === "VariableDeclarator" && parent.node.id.type === "Identifier") return parent.node.id.name;
  if (node.type === "FunctionExpression" && node.id) return node.id.name;
  return null;
}

/** @param {any} call */
function hookName(call) {
  if (call?.type !== "CallExpression") return null;
  const callee = call.callee;
  if (callee.type === "Identifier") return callee.name;
  if (callee.type === "MemberExpression" && callee.property.type === "Identifier") return callee.property.name;
  return null;
}

/**
 * The bindings in `body`'s own scope that never change after the first render.
 * @param {any} fnPath
 * @returns {Map<any, string>} binding → how it is made
 */
function stableBindings(fnPath) {
  /** @type {Map<any, string>} */
  const stable = new Map();
  for (const [name, binding] of Object.entries(fnPath.scope.bindings)) {
    const declarator = binding.path;
    if (declarator.node.type !== "VariableDeclarator" || binding.kind !== "const") continue;
    const init = declarator.node.init;
    const hook = hookName(init);
    const id = declarator.node.id;
    if (hook === "useState" && id.type === "ArrayPattern") {
      const [value, setter] = id.elements;
      if (value?.type === "Identifier" && value.name === name && !setter)
        stable.set(binding, "useState with no setter");
    } else if (hook === "useMemo" && id.type === "Identifier") {
      const deps = init.arguments[1];
      if (deps?.type === "ArrayExpression" && deps.elements.length === 0) stable.set(binding, "useMemo(..., [])");
    }
  }
  return stable;
}

/** @param {string} source @param {number} line */
function allowed(source, line) {
  const lines = source.split("\n");
  return ALLOW.test(lines[line - 1] ?? "") || ALLOW.test(lines[line - 2] ?? "");
}

/**
 * Each call on a stable value made during render in `source`, as `file:line name.method() (how it is made)`.
 * @param {string} file
 * @param {string} source
 * @returns {string[]}
 */
export function findStableRefReads(file, source) {
  if (shouldSkipStableRefCheck(source)) return [];
  const { parseSync, transformFromAstSync, traverse, pluginItem } = getBabelRuntime();
  const parsed = parseSync(source, {
    filename: file,
    babelrc: false,
    configFile: false,
    parserOpts: { plugins: ["typescript", "jsx"] },
  });
  if (!parsed || !hasStableBindingCandidate(parsed)) return [];
  const compiled = transformFromAstSync(parsed, source, {
    filename: file,
    babelrc: false,
    configFile: false,
    ast: true,
    code: false,
    cloneInputAst: false,
    plugins: [pluginItem],
  });
  const ast = compiled?.ast;
  if (!ast) return [];
  /** @type {string[]} */
  const found = [];
  const seen = new Set();
  const rel = path.relative(root, file);
  traverse(ast, {
    Function(fnPath) {
      const name = renderFunctionName(fnPath);
      if (!name || !isComponentOrHook(name)) return;
      const stable = stableBindings(fnPath);
      if (!stable.size) return;
      fnPath.traverse({
        // A nested function is a handler, an effect or a callback: it reads the value when it runs.
        Function(inner) {
          inner.skip();
        },
        IfStatement(ifPath) {
          if (!isMemoTest(ifPath.node.test)) return;
          ifPath.get("consequent").traverse({
            Function(inner) {
              inner.skip();
            },
            CallExpression(callPath) {
              const callee = callPath.node.callee;
              const object =
                callee.type === "MemberExpression" || callee.type === "OptionalMemberExpression" ? callee.object : null;
              if (object?.type !== "Identifier") return;
              const binding = callPath.scope.getBinding(object.name);
              const how = binding && stable.get(binding);
              if (!how) return;
              // A call with an argument that changes is recomputed when it changes (a cache keyed by
              // its arguments, like ChiefRanking.read(sessions, ...)); only one with none, or only
              // literals, reads hidden state the compiler cannot see change.
              if (!callPath.node.arguments.every(isLiteralArgument)) return;
              const method = callee.property.type === "Identifier" ? callee.property.name : "[…]";
              const line = sourceLine(source, callPath.node.loc?.start.line, `${object.name}.${method}(`);
              if (allowed(source, line)) return;
              const entry = `${rel}:${line} ${object.name}.${method}() cached by the compiler (${object.name}: ${how})`;
              if (seen.has(entry)) return;
              seen.add(entry);
              found.push(entry);
            },
          });
        },
      });
    },
  });
  return found;
}

/** @param {any} node */
function isLiteralArgument(node) {
  return (
    node.type === "StringLiteral" ||
    node.type === "NumericLiteral" ||
    node.type === "BooleanLiteral" ||
    node.type === "NullLiteral" ||
    (node.type === "TemplateLiteral" && node.expressions.length === 0) ||
    (node.type === "Identifier" && node.name === "undefined")
  );
}

/** A compiled memo block's test reads the compiler's cache, `$[n]`. @param {any} test */
function isMemoTest(test) {
  let reads = false;
  /** @param {any} node */
  const visit = (node) => {
    if (!node || typeof node !== "object" || reads) return;
    if (node.type === "MemberExpression" && node.object.type === "Identifier" && node.object.name === "$") reads = true;
    for (const key of ["left", "right", "argument", "object", "test", "expressions"]) {
      const child = node[key];
      if (Array.isArray(child)) child.forEach(visit);
      else visit(child);
    }
  };
  visit(test);
  return reads;
}

/**
 * The source line a compiled call came from: its own loc when the compiler kept it and the line
 * holds the call, else the first source line with the call's text.
 * @param {string} source @param {number | undefined} line @param {string} text
 */
function sourceLine(source, line, text) {
  const lines = source.split("\n");
  if (line && lines[line - 1]?.includes(text)) return line;
  const at = lines.findIndex((row) => row.includes(text));
  return at >= 0 ? at + 1 : (line ?? 0);
}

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

if (!isMainThread && workerData?.stableRefWorker && parentPort) {
  parentPort.on("message", ({ seq, file, source }) => {
    try {
      const findings = findStableRefReads(file, source);
      parentPort.postMessage({ seq, findings });
    } catch (err) {
      parentPort.postMessage({
        seq,
        error: { message: err?.message ?? String(err), stack: err?.stack },
      });
    }
  });
}

const CACHE_NAMESPACE = "check-stable-ref-reads-v1";
/** @type {string | null | undefined} */
let cachedSalt;
function getCacheSalt() {
  if (cachedSalt === undefined) {
    cachedSalt = computeCheckCacheSalt(CACHE_NAMESPACE, root, GLOBAL_INPUTS, [REACT_COMPILER_TARGET]);
  }
  return cachedSalt;
}

/**
 * Runs `findStableRefReads` over a batch of `{ file, source }` items, fast-skipping files without
 * `useState`/`useMemo`, reusing content-addressed cached findings when `cacheDir` is provided, and
 * using worker threads when enough uncached candidates warrant parallelism.
 * @param {Array<{ file: string, source: string }>} items
 * @param {{ workers?: number, createWorker?: () => any, cacheDir?: string | null }} [options]
 * @returns {Promise<string[][]>}
 */
export async function findStableRefReadsBatch(items, { workers, createWorker, cacheDir = null } = {}) {
  /** @type {string[][]} */
  const results = Array.from({ length: items.length }, () => []);
  const diskCache = cacheDir
    ? createCheckDiskCache({ cacheDir, namespace: CACHE_NAMESPACE, salt: getCacheSalt() })
    : null;
  /** @type {Array<{ index: number, rel: string, file: string, source: string }>} */
  const candidates = [];
  for (let index = 0; index < items.length; index += 1) {
    const { file, source } = items[index];
    if (shouldSkipStableRefCheck(source)) continue;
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
      const findings = findStableRefReads(item.file, item.source);
      results[item.index] = findings;
      diskCache?.write(item.rel, item.source, findings);
    }
    return results;
  }

  const workerFile = fileURLToPath(import.meta.url);
  const spawnWorker = createWorker ?? (() => new Worker(workerFile, { workerData: { stableRefWorker: true } }));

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
            results[current.index] = msg.findings;
            diskCache?.write(current.rel, current.source, msg.findings);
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
              reject(new Error(`check-stable-ref-reads worker exited with code ${code}`));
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
      const findings = findStableRefReads(item.file, item.source);
      results[item.index] = findings;
      diskCache?.write(item.rel, item.source, findings);
    }
  }
  return results;
}

/** The files (relative to webviews/) every file's findings depend on: a change to one checks every file. */
const GLOBAL_INPUTS = [
  "scripts/check-stable-ref-reads.mjs",
  "scripts/clean-files.mjs",
  "scripts/reactCompilerCheckCache.mjs",
  "reactCompiler.mjs",
  "package.json",
  "bun.lock",
];

/**
 * The src/ files (relative to webviews/) a change touches, read from LIST (one repo-relative path per
 * line), or null to check every file.
 * @param {string | undefined} list
 * @returns {string[] | null}
 */
export function changedSources(list) {
  if (!list || !existsSync(list)) return null;
  const inside = readFileSync(list, "utf8")
    .split("\n")
    .filter((file) => file.startsWith("webviews/"))
    .map((file) => file.slice("webviews/".length));
  if (inside.some((file) => GLOBAL_INPUTS.includes(file))) return null;
  return inside.filter((file) => file.startsWith("src/") && isSource(path.basename(file)));
}

/** @param {string} name */
function isSource(name) {
  return /\.[jt]sx?$/.test(name) && !name.endsWith(".d.ts") && !/[._](?:test|spec)\.[jt]sx?$/.test(name);
}

if (isMainThread && process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  /** @type {string[]} */
  const found = [];
  const named = process.argv.slice(2).filter((arg) => !arg.startsWith("-"));
  const only = named.length ? named : changedSources(process.env.CMUX_WEB_LINT_CHANGED_FILES);
  // Frozen install pins Babel and the compiler. Babel reads no project config.
  // Explicit lists and the separate comparison checkout always run directly.
  const receipt = process.env.CMUX_STABLE_REF_RECEIPT;
  const shadow = process.env.CMUX_WEB_RULE_SHADOW !== "false";
  const cache =
    !only && receipt && root === path.join(process.env.GITHUB_WORKSPACE ?? "", "webviews")
      ? cleanFiles(
          receipt,
          [
            process.version,
            process.platform,
            process.arch,
            process.env.NODE_ENV ?? "",
            process.env.BABEL_ENV ?? "",
            process.env.NODE_OPTIONS ?? "",
            REACT_COMPILER_TARGET,
            ...GLOBAL_INPUTS.map((file) => readFileSync(path.join(root, file), "utf8")),
          ],
          shadow,
        )
      : null;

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

  if (only) {
    for (const file of only) {
      const full = path.resolve(named.length ? process.cwd() : root, file);
      if (existsSync(full))
        files.push({ rel: path.relative(root, full), file: full, source: readFileSync(full, "utf8") });
    }
    const batch = await findStableRefReadsBatch(files, { cacheDir: resolveCompilerCheckCacheDir() });
    for (const findings of batch) found.push(...findings);
    console.log(`check-stable-ref-reads: ${only.length} file(s) checked (the change's own)`);
  } else {
    collect(scope);
    if (!cache || shadow) {
      const batch = await findStableRefReadsBatch(files, {
        cacheDir: cache && shadow ? null : resolveCompilerCheckCacheDir(),
      });
      for (let index = 0; index < files.length; index += 1) {
        const item = files[index];
        const findings = cache ? cache.run(item.rel, item.source, () => batch[index]) : batch[index];
        found.push(...findings);
      }
    } else {
      for (const item of files) {
        found.push(...cache.run(item.rel, item.source, () => findStableRefReads(item.file, item.source)));
      }
    }
    cache?.finish();
  }
  if (found.length) {
    console.error(
      "check-stable-ref-reads: a call on a value that never changes, made during render. The React Compiler caches its first answer and never calls it again (cmux#65480: the composer kept its text after a send). Read the value through a subscription that renders (usePromptFacts, useSyncExternalStore), or, if the call is pure, say why on the line: `// stable-ref-read: <why>`.",
    );
    console.error(found.map((line) => `  ${line}`).join("\n"));
    process.exitCode = 1;
  } else console.log("Stable-ref reads checked (none during render).");
}
