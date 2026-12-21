import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { isMainThread, parentPort, workerData } from "node:worker_threads";
import {
  buildParentMap,
  createLineIndex,
  forEachOxcChild,
  getStaticMemberProperty,
  parseOxc,
  runInBoundedWorkers,
  type OxcNode,
  type Wave26WorkerData,
} from "./oxcAstWalk";

const STRONG_LIST_HINT = /\b(?:sessions|allSessions|sessionList|asks|workspaces|panes|allRows|allItems)\b|\\u/;
const SNAPSHOT_LIST_HINT = /\b(?:rows|items)\b/;
const SNAPSHOT_OR_STORE_HINT = /\b(?:snapshot|paneSnapshot|appSnapshot|useSyncExternalStore|useContext)\b/;
const ROW_COMPONENT_HINT = /(?:Row|Item|Card|Cell)\b|\.(?:\s*map\b|\s*\/[/*])|\\u/;
import { changedWebviewsFiles, filterBaselineForFiles } from "./changed-files-scope.mjs";
import { shrinkVerdict } from "./ratchet-shrink.mjs";

/**
 * Whole-list row ratchet: a row reads its own entry, never the whole list. A row component that takes
 * `sessions` as a prop, reads `snapshot.sessions`, binds a list from a hook (`useSyncExternalStore`,
 * `useContext`, `useSessions()`), or runs `.find(` or `.filter(` over one re-runs on every change to
 * any entry and does O(N) work for its own one, so one session's change costs more as sessions grow
 * (webviews/bench/update-one.bench.ts: 8 ms to 20 ms per change from 100 to 3,000 sessions). Read the
 * row's entry by id from a keyed store (`useSyncExternalStore(store.subscribe(id), () => store.get(id))`),
 * or pass the entry itself as the prop.
 *
 * A row component is a function component in a .tsx file under src/ whose name ends in Row, Item, Card
 * or Cell, or one the same file renders inside a `.map(` callback (prototypes, galleries and tests are
 * skipped). A whole list is a name in WHOLE_LISTS (`sessions`, `asks`, `workspaces`, `panes`) read as a
 * prop, a property (`x.sessions`), a hook's binding (`const sessions = useSessions()`) or the receiver of
 * `.find(`, `.filter(`, `.findIndex(`, `.some(` or `.every(`; or `rows` or `items` read off a snapshot
 * (`snapshot.rows`) or bound from `useSyncExternalStore` or `useContext`. A plain `group.rows` or
 * `block.items` is a group's own children and is not one. A read that must stay says why in a
 * `// whole-list-ok: <why>` comment in its statement or on a comment line just above it; a marker on
 * the line above the component covers all of it.
 *
 * Files from before the rule have a count in whole-list-rows-baseline.tsv. A file fails with more
 * unmarked reads than its row, and with fewer until the row is lowered (`--update-baseline`), so the
 * count only moves down. `--update-baseline` refuses to raise a row.
 */

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const baselinePath = path.join(root, "scripts/whole-list-rows-baseline.tsv");
const MARKER = /\/\/\s*whole-list-ok:\s*\S/;
const ROW_NAME = /^[A-Z]\w*(?:Row|Item|Card|Cell)$/;
/** Names that always mean a whole collection of the app's sessions, asks, workspaces or panes. */
export const WHOLE_LISTS = new Set([
  "sessions",
  "allSessions",
  "sessionList",
  "asks",
  "workspaces",
  "panes",
  "allRows",
  "allItems",
]);
/**
 * Names that are a whole list only when read off the app's snapshot (`snapshot.rows`) or bound from a store
 * subscription (`useSyncExternalStore`, `useContext`): elsewhere `rows` and `items` are usually a group's own
 * children (`group.rows`, `block.items`), which a group row may read.
 */
export const SNAPSHOT_LISTS = new Set(["rows", "items"]);
const SNAPSHOTS = new Set(["snapshot", "paneSnapshot", "appSnapshot"]);
const STORE_HOOKS = new Set(["useSyncExternalStore", "useContext"]);
const SCANS = new Set(["find", "filter", "findIndex", "findLast", "some", "every"]);

function unwrapChain(node: OxcNode): OxcNode {
  let at = node;
  while (at.type === "ChainExpression") at = at.expression as OxcNode;
  return at;
}

function isFunctionLike(node: OxcNode): boolean {
  return (
    node.type === "FunctionDeclaration" || node.type === "FunctionExpression" || node.type === "ArrowFunctionExpression"
  );
}

/** The name a function component is declared under, if `node` is one. */
function componentName(node: OxcNode, parents: Map<OxcNode, OxcNode>): string | undefined {
  if (node.type === "FunctionDeclaration") return (node.id as { name: string } | null)?.name;
  if (node.type !== "ArrowFunctionExpression" && node.type !== "FunctionExpression") return undefined;
  if (node.type === "FunctionExpression" && node.id) return (node.id as { name: string }).name;
  // `const XRow = (…) => …`, `const XRow = memo(function (…) …)`, `forwardRef(…)`.
  let holder = parents.get(node);
  while (
    holder &&
    (holder.type === "ParenthesizedExpression" ||
      holder.type === "CallExpression" ||
      holder.type === "TSAsExpression" ||
      holder.type === "ChainExpression")
  ) {
    holder = parents.get(holder);
  }
  return holder && holder.type === "VariableDeclarator" && (holder.id as OxcNode).type === "Identifier"
    ? (holder.id as { name: string }).name
    : undefined;
}

/** Component names the file renders as a JSX tag inside a `.map(` callback. */
function mappedComponents(rootNode: OxcNode): Set<string> {
  const found = new Set<string>();
  const visit = (node: OxcNode, inMap: boolean) => {
    if (inMap && node.type === "JSXOpeningElement") {
      const tag = node.name as OxcNode;
      if (tag.type === "JSXIdentifier" && /^[A-Z]/.test(tag.name as string)) found.add(tag.name as string);
    }
    if (node.type === "CallExpression" && getStaticMemberProperty(unwrapChain(node.callee as OxcNode)) === "map") {
      const args = node.arguments as OxcNode[];
      forEachOxcChild(node, (child) => visit(child, inMap || args.includes(child)));
      return;
    }
    forEachOxcChild(node, (child) => visit(child, inMap));
  };
  visit(rootNode, false);
  return found;
}

/** The whole-list name an expression reads directly: `sessions`, `snapshot.sessions`, `props.rows`. */
function listName(node: OxcNode): string | undefined {
  let at = node;
  while (at.type === "TSNonNullExpression" || at.type === "ParenthesizedExpression" || at.type === "ChainExpression") {
    at = at.expression as OxcNode;
  }
  if (at.type === "Identifier") return WHOLE_LISTS.has(at.name as string) ? (at.name as string) : undefined;
  const prop = getStaticMemberProperty(at);
  if (prop && isListRead(at)) return prop;
  return undefined;
}

/** Whether a property read is a whole list: `x.sessions`, or `snapshot.rows`. */
function isListRead(node: OxcNode): boolean {
  const name = getStaticMemberProperty(node);
  if (!name) return false;
  if (WHOLE_LISTS.has(name)) return true;
  let receiver = node.object as OxcNode;
  while (
    receiver.type === "TSNonNullExpression" ||
    receiver.type === "ParenthesizedExpression" ||
    receiver.type === "ChainExpression"
  ) {
    receiver = receiver.expression as OxcNode;
  }
  const host = receiver.type === "Identifier" ? (receiver.name as string) : (getStaticMemberProperty(receiver) ?? "");
  return SNAPSHOT_LISTS.has(name) && SNAPSHOTS.has(host);
}

/** Whole-list names a binding pattern introduces (`{ sessions }`, `{ rows: list }`, `sessions`). */
function boundLists(pattern: OxcNode, lists: (name: string) => boolean): OxcNode[] {
  if (pattern.type === "AssignmentPattern") return boundLists(pattern.left as OxcNode, lists);
  if (pattern.type === "RestElement") return boundLists(pattern.argument as OxcNode, lists);
  if (pattern.type === "Identifier") return lists(pattern.name as string) ? [pattern] : [];
  const out: OxcNode[] = [];
  if (pattern.type === "ObjectPattern") {
    for (const element of pattern.properties as OxcNode[]) {
      if (element.type === "RestElement") {
        out.push(...boundLists(element.argument as OxcNode, lists));
      } else if (element.type === "Property") {
        const keyNode = element.key as OxcNode;
        const key =
          !element.shorthand && !element.computed && keyNode.type === "Identifier"
            ? (keyNode.name as string)
            : undefined;
        if (key && lists(key)) out.push(element);
        else out.push(...boundLists(element.value as OxcNode, lists));
      }
    }
  } else if (pattern.type === "ArrayPattern") {
    for (const element of pattern.elements as (OxcNode | null)[]) {
      if (element) out.push(...boundLists(element, lists));
    }
  }
  return out;
}

const strong = (name: string) => WHOLE_LISTS.has(name);
const strongOrSnapshot = (name: string) => WHOLE_LISTS.has(name) || SNAPSHOT_LISTS.has(name);

/** The hook a call names (`useX(…)`, `React.useX(…)`), if it is one. */
function hookName(node: OxcNode): string | undefined {
  let at = node;
  while (
    at.type === "TSNonNullExpression" ||
    at.type === "ParenthesizedExpression" ||
    at.type === "TSAsExpression" ||
    at.type === "ChainExpression"
  ) {
    at = at.expression as OxcNode;
  }
  if (at.type !== "CallExpression") return undefined;
  const callee = unwrapChain(at.callee as OxcNode);
  const name = callee.type === "Identifier" ? (callee.name as string) : (getStaticMemberProperty(callee) ?? "");
  return /^use[A-Z]/.test(name) ? name : undefined;
}

function nonChainParent(
  node: OxcNode,
  parents: Map<OxcNode, OxcNode>,
): { child: OxcNode; parent: OxcNode | undefined } {
  let child = node;
  let parent = parents.get(child);
  while (parent && parent.type === "ChainExpression") {
    child = parent;
    parent = parents.get(child);
  }
  return { child, parent };
}

/** A method call's callee (`x.sessions()`), or a list a scan call already counts (`x.sessions.find(…)`). */
function isCalleeOrScanned(node: OxcNode, parents: Map<OxcNode, OxcNode>): boolean {
  const { child: c1, parent } = nonChainParent(node, parents);
  if (!parent) return false;
  if (parent.type === "CallExpression" && parent.callee === c1) return true;
  if (parent.type === "MemberExpression" && !parent.computed && parent.object === c1) {
    const prop = getStaticMemberProperty(parent);
    if (prop && SCANS.has(prop)) {
      const { child: c2, parent: grandParent } = nonChainParent(parent, parents);
      return !!grandParent && grandParent.type === "CallExpression" && grandParent.callee === c2;
    }
  }
  return false;
}

/** The statement a node sits in: its lines are where a marker may go. */
function statementOf(node: OxcNode, parents: Map<OxcNode, OxcNode>): OxcNode {
  let at = node;
  while (true) {
    const parent = parents.get(at);
    if (
      !parent ||
      parent.type === "BlockStatement" ||
      parent.type === "Program" ||
      (parent.type === "SwitchCase" && parent.test !== null)
    ) {
      break;
    }
    at = parent;
  }
  return at;
}

/** Each unmarked whole-list read in a row component of a .tsx source, as `file:line`. */
export function findWholeListRows(file: string, text: string): string[] {
  if (
    !ROW_COMPONENT_HINT.test(text) ||
    (!STRONG_LIST_HINT.test(text) && !(SNAPSHOT_LIST_HINT.test(text) && SNAPSHOT_OR_STORE_HINT.test(text)))
  ) {
    return [];
  }
  const parsed = parseOxc(file, text, "tsx");
  const rootNode = parsed.program as unknown as OxcNode;
  const parents = buildParentMap(rootNode);
  const lineIndex = createLineIndex(text);
  let lines: string[] | undefined;
  const line = (position: number) => lineIndex.lineOf(position);
  // A marker on the comment line above the node's statement, or on a line from that statement's start to
  // `end` (the node's last line; a component's own header line, so a marker in its body covers one read).
  const markedAt = (node: OxcNode, end = node.end) => {
    lines ??= text.split("\n");
    const statement = statementOf(node, parents);
    const first = line(statement.start);
    const above = lines[first - 1] ?? "";
    if (/^\s*(?:\/\/|\{?\/\*)/.test(above) && MARKER.test(above)) return true;
    for (let at = first; at <= line(end); at++) if (MARKER.test(lines[at] ?? "")) return true;
    return false;
  };
  const mapped = mappedComponents(rootNode);
  // Nodes, not lines: two reads on one line are two reads, so a new one cannot hide beside an old one.
  const hits = new Set<OxcNode>();

  const checkComponent = (fn: OxcNode) => {
    if (markedAt(fn, fn.start)) return;
    const hit = (node: OxcNode) => {
      if (!markedAt(node)) hits.add(node);
    };
    // Props: `({ sessions })`, `({ snapshot: { sessions } })`.
    const props = (fn.params as OxcNode[])[0];
    if (props) for (const node of boundLists(props, strong)) hit(node);
    const visit = (node: OxcNode) => {
      // A nested component is checked on its own.
      if (node !== fn && isFunctionLike(node) && componentName(node, parents) && isRowComponent(node)) return;
      const hook = node.type === "VariableDeclarator" && node.init ? hookName(node.init as OxcNode) : undefined;
      if (hook && node.type === "VariableDeclarator") {
        for (const bound of boundLists(node.id as OxcNode, STORE_HOOKS.has(hook) ? strongOrSnapshot : strong)) {
          hit(bound);
        }
      } else if (node.type === "CallExpression") {
        const callee = unwrapChain(node.callee as OxcNode);
        const prop = getStaticMemberProperty(callee);
        if (prop && SCANS.has(prop) && listName(callee.object as OxcNode)) hit(node);
      } else if (
        node.type === "MemberExpression" &&
        !node.computed &&
        isListRead(node) &&
        !isCalleeOrScanned(node, parents)
      ) {
        hit(node);
      }
      forEachOxcChild(node, visit);
    };
    if (fn.body) forEachOxcChild(fn.body as OxcNode, visit);
  };
  const isRowComponent = (node: OxcNode) => {
    const name = componentName(node, parents);
    return !!name && /^[A-Z]/.test(name) && (ROW_NAME.test(name) || mapped.has(name));
  };
  const walk = (node: OxcNode) => {
    if (isFunctionLike(node) && isRowComponent(node)) checkComponent(node);
    forEachOxcChild(node, walk);
  };
  walk(rootNode);
  const name = path.relative(root, file);
  return [...hits]
    .map((node) => line(node.start))
    .sort((a, b) => a - b)
    .map((at) => `${name}:${at + 1}`);
}

export function readBaseline(
  text: string = existsSync(baselinePath) ? readFileSync(baselinePath, "utf8") : "",
): Map<string, number> {
  return new Map(
    text
      .split("\n")
      .filter((row: string) => row && !row.startsWith("#"))
      .map((row: string) => {
        const [file, count] = row.split("\t");
        if (!file || !/^\d+$/.test(count ?? "")) throw new Error(`whole-list-rows-baseline.tsv: bad row "${row}"`);
        return [file, Number(count)] as const;
      }),
  );
}

function writeBaseline(counts: Map<string, number>) {
  const rows = [...counts].filter(([, count]) => count > 0).sort(([a], [b]) => a.localeCompare(b));
  writeFileSync(
    baselinePath,
    "# Whole-list reads per file in row components from before the rule (scripts/check-whole-list-rows.ts). Only moves down.\n" +
      rows.map(([file, count]) => `${file}\t${count}`).join("\n") +
      "\n",
  );
}

/** Files above their baseline row (with their reads) and below it; a row whose file is gone is neither. */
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
      grew.push(
        `  ${file}: ${now} whole-list reads in rows, baseline ${before}\n    ${found.get(file)!.join("\n    ")}`,
      );
    else if (now < before) shrank.push(`  ${file}: ${now} whole-list reads in rows, baseline ${before}`);
  }
  return { grew, shrank };
}

const SKIP_DIRS = new Set(["node_modules", "generated", "fixtures", "gallery", "prototype", "prototypes", "__tests__"]);
const GLOBAL_INPUTS = [
  "webviews/scripts/check-whole-list-rows.ts",
  "webviews/scripts/whole-list-rows-baseline.tsv",
  "webviews/scripts/oxcAstWalk.ts",
  "webviews/scripts/ratchet-shrink.mjs",
  "webviews/package.json",
  "webviews/bun.lock",
];

function isWholeListRowFileName(name: string): boolean {
  return name.endsWith(".tsx") && !/[._](?:test|spec|gallery|stories)\.tsx$/.test(name);
}

/** Under `CMUX_WEB_LINT_CHANGED_FILES`, return only changed product `.tsx` files under `src/`, or null for a full scan. */
export function changedWholeListRowFiles(listPath: string | undefined): string[] | null {
  const changed = changedWebviewsFiles(listPath, GLOBAL_INPUTS);
  if (changed === null) return null;
  return changed
    .filter((rel) => {
      if (!rel.startsWith("src/")) return false;
      const parts = rel.split("/");
      if (parts.slice(1, -1).some((dir) => SKIP_DIRS.has(dir))) return false;
      return isWholeListRowFileName(parts.at(-1) ?? "");
    })
    .map((rel) => path.join(root, rel));
}

function collectSourceFiles(directory: string, out: string[] = []): string[] {
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    const file = path.join(directory, entry.name);
    if (entry.isDirectory()) {
      if (!SKIP_DIRS.has(entry.name)) collectSourceFiles(file, out);
    } else if (isWholeListRowFileName(entry.name)) {
      out.push(file);
    }
  }
  return out;
}

function scanSlice(files: string[]): [string, string[]][] {
  const out: [string, string[]][] = [];
  for (const file of files) {
    const reads = findWholeListRows(file, readFileSync(file, "utf8"));
    if (reads.length) out.push([path.relative(root, file), reads]);
  }
  return out;
}

/** Every .tsx under src/ that is product code (not a test, gallery fixture or generated file). */
export function scanSources(directory = path.join(root, "src")): Map<string, string[]> {
  return new Map(scanSlice(collectSourceFiles(directory)));
}

export async function scanSourcesAsync(
  directory = path.join(root, "src"),
  scopedFiles?: readonly string[] | null,
): Promise<Map<string, string[]>> {
  const files = scopedFiles ?? collectSourceFiles(directory);
  if (files.length === 0) return new Map();
  const chunks = await runInBoundedWorkers("whole-list-rows", fileURLToPath(import.meta.url), [...files], (slice) =>
    scanSlice(slice),
  );
  const found = new Map<string, string[]>();
  for (const chunk of chunks) {
    for (const [k, v] of chunk) found.set(k, v);
  }
  return found;
}

if (!isMainThread && (workerData as Wave26WorkerData<string> | null)?.__wave26Worker === "whole-list-rows") {
  const { items } = workerData as Wave26WorkerData<string>;
  parentPort!.postMessage(scanSlice(items));
} else if (isMainThread && import.meta.main) {
  const updateBaseline = process.argv.includes("--update-baseline");
  const scopedFiles = updateBaseline ? null : changedWholeListRowFiles(process.env.CMUX_WEB_LINT_CHANGED_FILES);
  const found = await scanSourcesAsync(path.join(root, "src"), scopedFiles);
  const counts = new Map([...found].map(([file, reads]) => [file, reads.length]));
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
      console.error("check-whole-list-rows: refusing to raise the baseline; read the row's own entry instead:");
      console.error(grew.join("\n"));
      process.exit(1);
    }
    writeBaseline(counts);
    console.log(`check-whole-list-rows: baseline written (${counts.size} files)`);
    process.exit(0);
  }
  if (grew.length) {
    console.error(
      'check-whole-list-rows: a row component reads a whole list, so one entry\'s change costs O(N) and re-runs every row. Pass the row its own entry, or read it by id from a keyed store (useSyncExternalStore(store.subscribe(id), () => store.get(id))); a read that must stay says why in a "// whole-list-ok: <why>" comment:',
    );
    console.error(grew.join("\n"));
  }
  if (shrank.length) {
    console.error(
      "check-whole-list-rows: fewer whole-list reads than the baseline; lower it (bun scripts/check-whole-list-rows.ts --update-baseline):",
    );
    console.error(shrank.join("\n"));
  }
  const total = [...counts.values()].reduce((a, b) => a + b, 0);
  if (grew.length || shrinkVerdict("check-whole-list-rows", shrank)) process.exitCode = 1;
  else if (scopedFiles !== null)
    console.log(`Whole-list row reads checked (scoped: ${scopedFiles.length} file(s), ${total} on the baseline).`);
  else console.log(`Whole-list row reads checked (${total} on the baseline).`);
}
