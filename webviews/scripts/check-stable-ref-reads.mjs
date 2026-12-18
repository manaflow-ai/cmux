import { existsSync, readFileSync, readdirSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { transformSync, traverse } from "@babel/core";
import { cleanFiles } from "./clean-files.mjs";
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
 * source, this script, reactCompiler.mjs and the compiler's version alone. A full run compiles every
 * file (about 2 min); the feat-cmux-next push's web lint runs it.
 */

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const scope = path.join(root, "src");
const ALLOW = /stable-ref-read:\s*\S/;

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
  const compiled = transformSync(source, {
    filename: file,
    babelrc: false,
    configFile: false,
    ast: true,
    code: false,
    parserOpts: { plugins: ["typescript", "jsx"] },
    plugins: [["babel-plugin-react-compiler", { target: REACT_COMPILER_TARGET }]],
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

/** The files (relative to webviews/) every file's findings depend on: a change to one checks every file. */
const GLOBAL_INPUTS = [
  "scripts/check-stable-ref-reads.mjs",
  "scripts/clean-files.mjs",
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

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  /** @type {string[]} */
  const found = [];
  const named = process.argv.slice(2).filter((arg) => !arg.startsWith("-"));
  const only = named.length ? named : changedSources(process.env.CMUX_WEB_LINT_CHANGED_FILES);
  // Frozen install pins Babel and the compiler. Babel reads no project config.
  // Explicit lists and the separate comparison checkout always run directly.
  const receipt = process.env.CMUX_STABLE_REF_RECEIPT;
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
          process.env.CMUX_WEB_RULE_SHADOW !== "false",
        )
      : null;
  /** @param {string} directory */
  function scan(directory) {
    for (const entry of readdirSync(directory, { withFileTypes: true })) {
      const file = path.join(directory, entry.name);
      if (entry.isDirectory()) scan(file);
      else if (isSource(entry.name)) {
        const source = readFileSync(file, "utf8");
        const check = () => findStableRefReads(file, source);
        found.push(...(cache ? cache.run(path.relative(root, file), source, check) : check()));
      }
    }
  }
  if (only) {
    for (const file of only) {
      const full = path.resolve(named.length ? process.cwd() : root, file);
      if (existsSync(full)) found.push(...findStableRefReads(full, readFileSync(full, "utf8")));
    }
    console.log(`check-stable-ref-reads: ${only.length} file(s) checked (the change's own)`);
  } else {
    scan(scope);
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
