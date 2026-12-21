import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { isMainThread, parentPort, workerData } from "node:worker_threads";
import {
  isNumericLiteral,
  lineIndexAt,
  logicalAncestorIndex,
  parseOxc,
  unwrapChain,
  walkOxc,
  runOxcWorkers,
  walkOxcStack,
  type IndexedItem,
  type OxcNode,
} from "./oxcAst";
import { changedWebviewsFiles, filterBaselineForFiles } from "./changed-files-scope.mjs";
import { shrinkVerdict } from "./ratchet-shrink.mjs";

/**
 * Fixed-wait ratchet: a test waits for a condition (an event, a DOM state, a painted frame), never a
 * fixed number of milliseconds. A fixed wait passes on an idle machine and fails on a loaded CI
 * runner that wakes it late, or passes while hiding the bug it waits out (#23323: a 200 ms wait
 * woke after the card's 250 ms delay). Where the timing is itself the behavior under test, use fake
 * timers or measure against the timer, not the wall clock.
 *
 * A fixed wait is `page.waitForTimeout(…)`, `Bun.sleep(…)`, or a `setTimeout` that resolves a
 * `new Promise` after a delay other than 0 (0 only yields to the next macrotask). Each one counts,
 * and so does each use of a local helper built on one (a call, or the helper passed as a value),
 * inside other helpers too, so a new wait anywhere raises the count. One that must stay says why in
 * a `// fixed-wait: <reason>` comment within its statement or in the comment lines just above it.
 *
 * Files from before the rule have a count in fixed-waits-baseline.tsv. A file fails with more
 * unmarked waits than its row, and with fewer until the row is lowered (`--update-baseline`), so
 * the count only moves down. `--update-baseline` refuses to raise a row. A row whose file is gone
 * passes (a deleted test hides no wait; a renamed one is counted under its new name) and is dropped
 * on the next `--update-baseline`.
 */

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const baselinePath = path.join(root, "scripts/fixed-waits-baseline.tsv");
const MARKER = /\/\/\s*fixed-wait:\s*\S/;

function isZero(node: OxcNode | undefined): boolean {
  return isNumericLiteral(node) && node!.value === 0;
}

function paramIdentifier(param: OxcNode | undefined): OxcNode | undefined {
  if (!param) return undefined;
  if (param.type === "Identifier") return param;
  if (param.type === "AssignmentPattern" && (param.left as OxcNode | undefined)?.type === "Identifier") {
    return param.left as OxcNode;
  }
  return undefined;
}

/** The enclosing function's resolver: the first parameter of a `new Promise(executor)` executor. */
function promiseResolver(ancestors: readonly OxcNode[]): string | undefined {
  for (let i = ancestors.length - 1; i >= 0; i--) {
    const at = ancestors[i]!;
    if (at.type !== "ArrowFunctionExpression" && at.type !== "FunctionExpression") continue;
    const owner = i > 0 ? ancestors[i - 1] : undefined;
    const first = paramIdentifier((at.params as OxcNode[] | undefined)?.[0]);
    if (
      owner &&
      owner.type === "NewExpression" &&
      (owner.callee as OxcNode | undefined)?.type === "Identifier" &&
      (owner.callee as OxcNode).name === "Promise" &&
      first
    ) {
      return first.name as string;
    }
    return undefined;
  }
  return undefined;
}

const TIMER_HOSTS = new Set(["window", "globalThis", "self"]);

/** Whether `node` calls `name` anywhere inside it. */
function calls(rootNode: OxcNode, name: string): boolean {
  let found = false;
  walkOxc(rootNode, (node) => {
    if (found) return false;
    if (node.type === "CallExpression") {
      const callee = unwrapChain(node.callee as OxcNode | undefined);
      if (callee?.type === "Identifier" && callee.name === name) {
        found = true;
        return false;
      }
    }
  });
  return found;
}

/** The delay argument of a fixed wait, `null` for one with no argument, undefined when it is not one. */
function fixedDelay(call: OxcNode, ancestors: readonly OxcNode[]): OxcNode | null | undefined {
  const callee = unwrapChain(call.callee as OxcNode | undefined);
  if (!callee) return undefined;
  const args = call.arguments as OxcNode[];
  let timer = callee.type === "Identifier" && callee.name === "setTimeout";
  if (
    callee.type === "MemberExpression" &&
    !callee.computed &&
    (callee.property as OxcNode | undefined)?.type === "Identifier"
  ) {
    const obj = callee.object as OxcNode | undefined;
    const host = obj?.type === "Identifier" ? (obj.name as string) : "";
    const prop = (callee.property as OxcNode).name as string;
    if (prop === "waitForTimeout") return args[0] ?? null;
    if (host === "Bun" && (prop === "sleep" || prop === "sleepSync")) return args[0] ?? null;
    timer = TIMER_HOSTS.has(host) && prop === "setTimeout";
  }
  if (!timer) return undefined;
  const [callback, delay] = args;
  if (!callback || !delay || isZero(delay)) return undefined;
  const resolver = promiseResolver(ancestors);
  if (!resolver) return undefined;
  const resolves =
    (callback.type === "Identifier" && callback.name === resolver) ||
    ((callback.type === "ArrowFunctionExpression" || callback.type === "FunctionExpression") &&
      calls(callback.body as OxcNode, resolver));
  return resolves ? delay : undefined;
}

/** A named function in the file: a declaration, or a function assigned to a const. */
type Named = { name: string; node: OxcNode };

function isMethodOrAccessorFunction(fn: OxcNode, parent: OxcNode | undefined): boolean {
  if (!parent || fn.type !== "FunctionExpression") return false;
  if (parent.type === "MethodDefinition" && parent.value === fn) return true;
  if (
    parent.type === "Property" &&
    parent.value === fn &&
    (parent.method || parent.kind === "get" || parent.kind === "set")
  ) {
    return true;
  }
  return false;
}

/** The innermost named function around `node`, if any (a test's anonymous callback is not one). */
function enclosingNamed(ancestors: readonly OxcNode[]): Named | undefined {
  for (let i = ancestors.length - 1; i >= 0; i--) {
    const at = ancestors[i]!;
    if (
      at.type !== "FunctionDeclaration" &&
      at.type !== "FunctionExpression" &&
      at.type !== "ArrowFunctionExpression"
    ) {
      continue;
    }
    if (at.type === "FunctionDeclaration" && (at.id as OxcNode | null)?.type === "Identifier") {
      return { name: (at.id as OxcNode).name as string, node: at };
    }
    const directParent = i > 0 ? ancestors[i - 1] : undefined;
    if (isMethodOrAccessorFunction(at, directParent)) return undefined;
    let hi = i - 1;
    while (hi >= 0 && ancestors[hi]!.type === "ParenthesizedExpression") hi--;
    const holder = hi >= 0 ? ancestors[hi] : undefined;
    if (holder?.type === "VariableDeclarator" && (holder.id as OxcNode | undefined)?.type === "Identifier") {
      return { name: (holder.id as OxcNode).name as string, node: at };
    }
    if (at.type === "ArrowFunctionExpression" || at.type === "FunctionExpression") continue;
    return undefined;
  }
  return undefined;
}

function isInBindingPosition(node: OxcNode, ancestors: readonly OxcNode[]): boolean {
  let cur: OxcNode = node;
  for (let i = ancestors.length - 1; i >= 0; i--) {
    const parent = ancestors[i]!;
    if (
      (parent.type === "AssignmentPattern" && parent.left === cur) ||
      (parent.type === "RestElement" && parent.argument === cur) ||
      (parent.type === "ArrayPattern" && (parent.elements as unknown[]).includes(cur)) ||
      (parent.type === "Property" && parent.value === cur && ancestors[i - 1]?.type === "ObjectPattern") ||
      (parent.type === "ObjectPattern" && (parent.properties as unknown[]).includes(cur)) ||
      (parent.type === "TSParameterProperty" && parent.parameter === cur)
    ) {
      cur = parent;
      continue;
    }
    if (
      (parent.type === "FunctionDeclaration" ||
        parent.type === "FunctionExpression" ||
        parent.type === "ArrowFunctionExpression" ||
        parent.type === "TSFunctionType" ||
        parent.type === "TSMethodSignature" ||
        parent.type === "TSCallSignatureDeclaration" ||
        parent.type === "TSConstructSignatureDeclaration") &&
      Array.isArray(parent.params) &&
      (parent.params as unknown[]).includes(cur)
    ) {
      return true;
    }
    if (parent.type === "VariableDeclarator" && parent.id === cur) return true;
    if (parent.type === "CatchClause" && parent.param === cur) return true;
    return false;
  }
  return false;
}

/** Whether an identifier is the name a declaration introduces, not a use of it. */
function isDeclarationName(node: OxcNode, ancestors: readonly OxcNode[]): boolean {
  const parent = ancestors[ancestors.length - 1];
  if (!parent) return false;
  if (parent.type === "ExportSpecifier") return true;
  if (parent.type === "VariableDeclarator" && parent.id === node) return true;
  if ((parent.type === "FunctionDeclaration" || parent.type === "FunctionExpression") && parent.id === node)
    return true;
  if (
    (parent.type === "MethodDefinition" ||
      parent.type === "TSMethodSignature" ||
      parent.type === "PropertyDefinition" ||
      parent.type === "TSPropertySignature") &&
    !parent.computed &&
    parent.key === node
  ) {
    return true;
  }
  if (parent.type === "ImportSpecifier" && parent.local === node) return true;
  if (
    (parent.type === "ImportDefaultSpecifier" || parent.type === "ImportNamespaceSpecifier") &&
    parent.local === node
  ) {
    return true;
  }
  if (isInBindingPosition(node, ancestors)) return true;
  return false;
}

/** The statement a node sits in: its lines are where a marker may go. */
function statementOf(node: OxcNode, ancestors: readonly OxcNode[]): OxcNode {
  let at = node;
  for (let i = ancestors.length - 1; i >= 0; i--) {
    const parent = ancestors[i]!;
    if (parent.type === "BlockStatement" || parent.type === "Program" || parent.type === "SwitchCase") break;
    at = parent;
  }
  return at;
}

const ASCII_UNICODE_ESCAPE = /\\u(?:00[0-7][0-9a-fA-F]|\{0*[0-7]?[0-9a-fA-F]\})/;

function mayHaveFixedWait(text: string): boolean {
  if (ASCII_UNICODE_ESCAPE.test(text)) return true;
  if (/\bwaitForTimeout\b/.test(text)) return true;
  if (/\bBun\b/.test(text) && /\bsleep(?:Sync)?\b/.test(text)) return true;
  if (/\bsetTimeout\b/.test(text) && /\bPromise\b/.test(text)) return true;
  return false;
}

/** Each unmarked fixed wait in a test source, as `file:line`. */
export function findFixedWaits(file: string, text: string): string[] {
  if (!mayHaveFixedWait(text)) return [];
  const source = parseOxc(file, text, file.endsWith("x") ? "tsx" : "ts");
  let lines: string[] | undefined;
  const line = (position: number) => lineIndexAt(source, position);
  const marked = (node: OxcNode, ancestors: readonly OxcNode[]) => {
    lines ??= text.split("\n");
    const statement = statementOf(node, ancestors);
    const first = line(statement.start);
    // The comment block just above may wrap: its marker can open any of its lines.
    for (let at = first - 1; at >= 0 && /^\s*\/\//.test(lines[at] ?? ""); at--)
      if (MARKER.test(lines[at]!)) return true;
    for (let at = first; at <= line(node.end); at++) if (MARKER.test(lines[at] ?? "")) return true;
    return false;
  };

  // A wait inside a named function also makes it a helper: each use of it waits (and so on outward).
  // A helper whose delay parameter defaults to 0 waits only when a call passes a delay other than 0,
  // so its own timer is not counted.
  const helpers = new Map<string, { zeroDefaultAt: number | undefined }>();
  const waits: OxcNode[] = [];
  const place = (site: OxcNode, delay: OxcNode | null, ancestors: readonly OxcNode[]) => {
    const named = enclosingNamed(ancestors);
    const params = (named?.node.params as OxcNode[] | undefined) ?? [];
    const index =
      named && delay && delay.type === "Identifier"
        ? params.findIndex((parameter) => paramIdentifier(parameter)?.name === delay.name)
        : -1;
    const paramAt = index >= 0 ? params[index] : undefined;
    const zeroDefault = Boolean(paramAt && paramAt.type === "AssignmentPattern" && isZero(paramAt.right as OxcNode));
    if (!zeroDefault) waits.push(site);
    if (named && !helpers.has(named.name)) helpers.set(named.name, { zeroDefaultAt: zeroDefault ? index : undefined });
  };
  walkOxcStack(source.program as unknown as OxcNode, (node, ancestors) => {
    if (node.type === "CallExpression") {
      const delay = fixedDelay(node, ancestors);
      if (delay !== undefined && !marked(node, ancestors)) place(node, delay, ancestors);
    }
  });
  if (helpers.size === 0 && waits.length === 0) return [];
  const counted = new Set<OxcNode>(waits);
  if (helpers.size > 0) {
    // A use of a helper: a call, or the helper passed or returned as a value (`act(settle)`,
    // `return { open }`), which something then calls with no arguments.
    const waitingUse = (node: OxcNode, ancestors: readonly OxcNode[]): string | undefined => {
      if (node.type !== "Identifier") return undefined;
      const name = node.name as string;
      const helper = helpers.get(name);
      const parent = ancestors[ancestors.length - 1];
      if (!helper || !parent || isDeclarationName(node, ancestors)) return undefined;
      if (parent.type === "MemberExpression" && !parent.computed && parent.property === node) return undefined;
      if (parent.type === "Property" && !parent.computed && parent.key === node) return undefined;
      if (parent.type === "TSTypeQuery") return undefined;
      const zeroAt = helper.zeroDefaultAt;
      if (zeroAt === undefined) return name;
      const ci = logicalAncestorIndex(ancestors);
      const callParent = ci >= 0 ? ancestors[ci] : undefined;
      const call =
        callParent?.type === "CallExpression" && unwrapChain(callParent.callee as OxcNode | undefined) === node
          ? callParent
          : undefined;
      const argument = (call?.arguments as OxcNode[] | undefined)?.[zeroAt];
      return argument !== undefined && !isZero(argument) ? name : undefined;
    };
    for (let known = -1; known !== helpers.size;) {
      known = helpers.size;
      walkOxcStack(source.program as unknown as OxcNode, (node, ancestors) => {
        const used = waitingUse(node, ancestors);
        const named = used ? enclosingNamed(ancestors) : undefined;
        if (named && named.name !== used && !helpers.has(named.name) && !marked(node, ancestors)) {
          place(node, null, ancestors);
        }
      });
    }
    // Every unmarked wait counts, and every unmarked use of a helper outside its own body.
    walkOxcStack(source.program as unknown as OxcNode, (node, ancestors) => {
      const used = waitingUse(node, ancestors);
      if (used && enclosingNamed(ancestors)?.name !== used && !marked(node, ancestors)) counted.add(node);
    });
  }
  const name = path.relative(root, file);
  return [...counted]
    .map((node) => line(node.start))
    .sort((a, b) => a - b)
    .map((at) => `${name}:${at + 1}`);
}

function readBaseline(): Map<string, number> {
  if (!existsSync(baselinePath)) return new Map();
  return new Map(
    readFileSync(baselinePath, "utf8")
      .split("\n")
      .filter((line) => line && !line.startsWith("#"))
      .map((line) => {
        const [file, count] = line.split("\t");
        if (!file || !/^\d+$/.test(count ?? "")) throw new Error(`fixed-waits-baseline.tsv: bad row "${line}"`);
        return [file, Number(count)] as const;
      }),
  );
}

function writeBaseline(counts: Map<string, number>) {
  const rows = [...counts].filter(([, count]) => count > 0).sort(([a], [b]) => a.localeCompare(b));
  writeFileSync(
    baselinePath,
    "# Fixed waits per test file from before the rule (scripts/check-fixed-waits.ts). Only moves down.\n" +
      rows.map(([file, count]) => `${file}\t${count}`).join("\n") +
      "\n",
  );
}

/** Files above their baseline row (with their waits) and below it; a row whose file is gone is neither. */
export function compareToBaseline(
  found: Map<string, string[]>,
  baseline: Map<string, number>,
  exists: (file: string) => boolean,
): { grew: string[]; shrank: string[] } {
  const grew: string[] = [];
  const shrank: string[] = [];
  for (const file of [...new Set([...found.keys(), ...baseline.keys()])].sort()) {
    const now = found.get(file)?.length ?? 0;
    const before = baseline.get(file) ?? 0;
    if (!found.has(file) && !exists(file)) continue;
    if (now > before)
      grew.push(`  ${file}: ${now} fixed waits, baseline ${before}\n    ${found.get(file)!.join("\n    ")}`);
    else if (now < before) shrank.push(`  ${file}: ${now} fixed waits, baseline ${before}`);
  }
  return { grew, shrank };
}

const WORKER_TAG = "check-fixed-waits";
const GLOBAL_INPUTS = [
  "webviews/scripts/check-fixed-waits.ts",
  "webviews/scripts/fixed-waits-baseline.tsv",
  "webviews/scripts/oxcAst.ts",
  "webviews/scripts/ratchet-shrink.mjs",
  "webviews/package.json",
  "webviews/bun.lock",
];

function isFixedWaitTarget(relFromWebviews: string): boolean {
  const parts = relFromWebviews.split("/");
  if (parts.includes("node_modules") || parts.includes("fixtures")) return false;
  const name = parts.at(-1) ?? "";
  if (parts[0] === "test") return /\.[cm]?[jt]sx?$/.test(name);
  if (parts[0] === "src") return /[._](?:test|spec)\.[cm]?[jt]sx?$/.test(name);
  return false;
}

/** Under `CMUX_WEB_LINT_CHANGED_FILES`, return only changed target files, or null for a full scan. */
export function changedFixedWaitFiles(listPath: string | undefined): string[] | null {
  const changed = changedWebviewsFiles(listPath, GLOBAL_INPUTS);
  if (changed === null) return null;
  return changed.filter(isFixedWaitTarget).map((rel) => path.join(root, rel));
}

function scanFixedWaitsBatch(batch: readonly IndexedItem<string>[]): Array<[string, string[]]> {
  const out: Array<[string, string[]]> = [];
  for (const { item: file } of batch) {
    const waits = findFixedWaits(file, readFileSync(file, "utf8"));
    if (waits.length) out.push([path.relative(root, file), waits]);
  }
  return out;
}

if (
  !isMainThread &&
  parentPort &&
  workerData &&
  typeof workerData === "object" &&
  (workerData as { __oxcWorker?: string }).__oxcWorker === WORKER_TAG
) {
  const { items } = workerData as { items: IndexedItem<string>[] };
  parentPort.postMessage(scanFixedWaitsBatch(items));
} else if (import.meta.main) {
  const updateBaseline = process.argv.includes("--update-baseline");
  const scopedFiles = updateBaseline ? null : changedFixedWaitFiles(process.env.CMUX_WEB_LINT_CHANGED_FILES);
  const files: string[] = [];
  if (scopedFiles !== null) {
    files.push(...scopedFiles);
  } else {
    // Every source under test/ (tests, harnesses, support and latency helpers; fixtures are data),
    // and the tests beside src/ code.
    function collect(directory: string, all: boolean) {
      for (const entry of readdirSync(directory, { withFileTypes: true })) {
        const file = path.join(directory, entry.name);
        if (entry.isDirectory()) {
          if (entry.name !== "node_modules" && entry.name !== "fixtures") collect(file, all);
        } else if (all ? /\.[cm]?[jt]sx?$/.test(entry.name) : /[._](?:test|spec)\.[cm]?[jt]sx?$/.test(entry.name)) {
          files.push(file);
        }
      }
    }
    collect(path.join(root, "test"), true);
    collect(path.join(root, "src"), false);
  }
  const entries =
    files.length === 0
      ? []
      : await runOxcWorkers({
          scriptUrl: import.meta.url,
          tag: WORKER_TAG,
          items: files,
          runInline: scanFixedWaitsBatch,
          merge: (parts) => parts.flat(),
        });
  const found = new Map<string, string[]>(entries);
  const counts = new Map([...found].map(([file, waits]) => [file, waits.length]));
  const fullBaseline = readBaseline();
  const baseline =
    scopedFiles !== null
      ? filterBaselineForFiles(
          fullBaseline,
          new Set(scopedFiles.map((file) => path.relative(root, file).replaceAll("\\", "/"))),
        )
      : fullBaseline;
  const { grew, shrank } = compareToBaseline(found, baseline, (file) => existsSync(path.join(root, file)));
  if (updateBaseline) {
    if (grew.length && existsSync(baselinePath)) {
      console.error("check-fixed-waits: refusing to raise the baseline; wait for a condition instead:");
      console.error(grew.join("\n"));
      process.exit(1);
    }
    writeBaseline(counts);
    console.log(`check-fixed-waits: baseline written (${counts.size} files)`);
    process.exit(0);
  }
  if (grew.length) {
    console.error(
      'check-fixed-waits: a test waits a fixed time. Wait for the condition instead (an event, a DOM state, a painted frame), use fake timers when the timing is the behavior, or say why it must stay in a "// fixed-wait: <reason>" comment:',
    );
    console.error(grew.join("\n"));
  }
  if (shrank.length) {
    console.error(
      "check-fixed-waits: fewer fixed waits than the baseline; lower it (bun run check:fixed-waits --update-baseline):",
    );
    console.error(shrank.join("\n"));
  }
  if (grew.length || shrinkVerdict("check-fixed-waits", shrank)) process.exitCode = 1;
  else if (scopedFiles !== null) {
    console.log(
      `Fixed waits checked (scoped: ${scopedFiles.length} file(s), ${[...counts.values()].reduce((a, b) => a + b, 0)} on the baseline).`,
    );
  } else console.log(`Fixed waits checked (${[...counts.values()].reduce((a, b) => a + b, 0)} on the baseline).`);
}
