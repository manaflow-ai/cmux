import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { isMainThread, parentPort, workerData } from "node:worker_threads";
import {
  buildParentMap,
  createLineIndex,
  forEachOxcChild,
  getOxcParserVersion,
  getStaticMemberProperty,
  isStringLiteral,
  parseOxc,
  runInBoundedWorkers,
  type OxcNode,
  type Wave26WorkerData,
} from "./oxcAstWalk";

const MAP_HINT = /\.(?:\s*map\b|\s*\/[/*])|\\u/;
const DATA_LIST_HINT =
  /(?:reports|entries|items|rows|lines|sessions|chats|workspaces|messages|events|results|logins|passwords|passkeys|files|tasks|requests|threads|members|history|runs|notifications|turns|commits|records|conversations|channels|artifacts|bookmarks|logs|stashes|notes|comments|cookies|sites|downloads|agents|jobs|prs|issues)\b|\\/i;
import { changedWebviewsFiles, filterBaselineForFiles } from "./changed-files-scope.mjs";
import { cleanFiles } from "./clean-files.mjs";
import { shrinkVerdict } from "./ratchet-shrink.mjs";

/**
 * Visible-only ratchet: a list draws the rows near its viewport, never every row it holds. Leo, 2026-11-28: "we draw
 * the visible area, right? Like, that's what we're supposed to do. ... there are so many places where I'm pretty sure
 * we're just, like, drawing the whole list. And we need to be able to, like, guard against that stuff."
 *
 * A JSX `.map(` over a data list (a receiver named like `reports`, `entries`, `sessions`, `rows`, `messages`: see
 * DATA_LIST) mounts one element per entry, so its cost grows with the list however little of it is on screen. Draw it
 * through `ui/VirtualList` (or the transcript's virtualizer) instead. A map that is bounded stays and is not named:
 *  - its receiver is cut first (`rows.slice(0, LIMIT).map(`), or is a constant (`OPTIONS.map(`) or an array literal;
 *  - it sits in a VirtualList `renderRow` or a virtualizer's `getVirtualItems()` walk (`virtual`, `visible`, `window`
 *    and `shown` receivers are the drawn window, not the list);
 *  - its statement, or the comment line above it, says why in `// visible-only-ok: <why>` (a list that has a small
 *    bound by construction: a question's options, a card's three checks).
 *
 * Files from before the rule have a count in unbounded-list-maps-baseline.tsv. A file fails with more unmarked maps
 * than its row, and with fewer until the row is lowered (`--update-baseline`), so the count only moves down.
 * The per-surface runtime proof (a list mounted with thousands of entries draws a bounded number of rows) is in the
 * `*-visible-only.test.tsx` files; this check keeps a new whole-list map from landing between them.
 */

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const baselinePath = path.join(root, "scripts/unbounded-list-maps-baseline.tsv");
const MARKER = /visible-only-ok:\s*(?!\*\/)[^\s*]/;
/** A receiver's last name that means a collection of the app's data, which can grow without a bound. */
export const DATA_LIST =
  /^(?:all|open|pending|recent|filtered|sorted|visibleNot)?(?:reports|entries|items|rows|lines|sessions|chats|workspaces|messages|events|results|logins|passwords|passkeys|files|tasks|requests|threads|members|history|runs|notifications|turns|commits|records|conversations|channels|artifacts|bookmarks|logs|stashes|notes|comments|cookies|sites|downloads|agents|jobs|prs|issues)$/i;
/** A receiver named the drawn window of a virtualized list: what is on screen, not the list. */
const WINDOW = /^(?:virtual\w*|visible\w*|window\w*|shown\w*|drawn\w*|mounted\w*)$/i;

/** Calls whose result is as long as (or no longer than) their receiver. */
const KEEPS_LENGTH = ["filter", "sort", "toSorted", "toReversed", "reverse", "concat", "flat"];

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

function lastName(node: OxcNode): string | undefined {
  let at: OxcNode = node;
  while (
    at.type === "ParenthesizedExpression" ||
    at.type === "TSNonNullExpression" ||
    at.type === "TSAsExpression" ||
    at.type === "ChainExpression"
  ) {
    at = at.expression as OxcNode;
  }
  if (at.type === "Identifier") return at.name as string;
  // `sessions.filter(...)` and friends are still the sessions.
  if (at.type === "CallExpression") {
    const callee = unwrapChain(at.callee as OxcNode);
    const prop = getStaticMemberProperty(callee);
    if (prop && KEEPS_LENGTH.includes(prop)) return lastName(callee.object as OxcNode);
  }
  const prop = getStaticMemberProperty(at);
  if (prop) return prop;
  if (at.type === "MemberExpression" && at.computed && isStringLiteral(at.property as OxcNode)) {
    return (at.property as { value: string }).value;
  }
  return undefined;
}

/** True when the receiver is cut, constant or literal: its length has a bound the file can see. */
function bounded(node: OxcNode): boolean {
  let at: OxcNode = node;
  while (
    at.type === "ParenthesizedExpression" ||
    at.type === "TSNonNullExpression" ||
    at.type === "TSAsExpression" ||
    at.type === "ChainExpression"
  ) {
    at = at.expression as OxcNode;
  }
  if (at.type === "ArrayExpression") return true;
  if (at.type === "CallExpression") {
    const callee = unwrapChain(at.callee as OxcNode);
    const name = getStaticMemberProperty(callee);
    if (name) {
      if (name === "slice" || name === "getVirtualItems") return true;
      // `.filter(...)`, `.sort(...)` and friends keep the receiver's bound.
      if (KEEPS_LENGTH.includes(name)) return bounded(callee.object as OxcNode);
      return false;
    }
  }
  const name = lastName(at);
  return !!name && /^[A-Z][A-Z0-9_]+$/.test(name);
}

function mapsToJsx(call: OxcNode): boolean {
  const callback = (call.arguments as OxcNode[])[0];
  if (!callback || (callback.type !== "ArrowFunctionExpression" && callback.type !== "FunctionExpression")) {
    return false;
  }
  let found = false;
  const visit = (node: OxcNode) => {
    if (found) return;
    if (node.type === "JSXElement" || node.type === "JSXFragment") found = true;
    else if (node !== callback && isFunctionLike(node)) return;
    else forEachOxcChild(node, visit);
  };
  forEachOxcChild(callback, visit);
  return found;
}

/** Inside a VirtualList's renderRow, or any function passed as `renderRow`/`renderItem`. */
function inRenderRow(node: OxcNode, parents: Map<OxcNode, OxcNode>): boolean {
  for (let at = parents.get(node); at; at = parents.get(at)) {
    if (at.type === "JSXAttribute") {
      const attrName = at.name as OxcNode;
      if (attrName.type === "JSXIdentifier" && /^render(?:Row|Item)$/.test(attrName.name as string)) return true;
    }
    if (
      at.type === "Property" &&
      at.kind === "init" &&
      !at.method &&
      !at.shorthand &&
      !at.computed &&
      parents.get(at)?.type === "ObjectExpression"
    ) {
      const key = at.key as OxcNode;
      if (key.type === "Identifier" && /^render(?:Row|Item)$/.test(key.name as string)) return true;
    }
    if (at.type === "VariableDeclarator" || at.type === "FunctionDeclaration") {
      const id = at.id as OxcNode | null;
      if (id?.type === "Identifier" && /^(?:draw|render)(?:Row|Item|Line)?$/.test(id.name as string)) return true;
    }
  }
  return false;
}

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

/** Each unmarked JSX `.map(` over an unbounded data list in a .tsx source, as `file:line`. */
export function findUnboundedListMaps(file: string, text: string): string[] {
  if (!MAP_HINT.test(text) || !DATA_LIST_HINT.test(text)) return [];
  const parsed = parseOxc(file, text, "tsx");
  const rootNode = parsed.program as unknown as OxcNode;
  const lineIndex = createLineIndex(text);
  let parents: Map<OxcNode, OxcNode> | undefined;
  const getParents = () => (parents ??= buildParentMap(rootNode));
  let lines: string[] | undefined;
  const line = (position: number) => lineIndex.lineOf(position);
  const marked = (node: OxcNode) => {
    lines ??= text.split("\n");
    const callLine = line(node.start);
    for (let at = callLine; at >= Math.max(0, callLine - 3); at--) {
      const row = lines[at] ?? "";
      if (MARKER.test(row)) return true;
      if (at < callLine && !/^\s*(?:\/\/|\{?\/\*|\*)/.test(row)) break;
    }
    const statement = statementOf(node, getParents());
    const first = line(statement.start);
    const above = lines[first - 1] ?? "";
    if (/^\s*(?:\/\/|\{?\/\*)/.test(above) && MARKER.test(above)) return true;
    return false;
  };
  const hits: number[] = [];
  const visit = (node: OxcNode) => {
    if (node.type === "CallExpression") {
      const callee = unwrapChain(node.callee as OxcNode);
      if (getStaticMemberProperty(callee) === "map" && mapsToJsx(node)) {
        const receiver = callee.object as OxcNode;
        const name = lastName(receiver);
        if (
          name &&
          DATA_LIST.test(name) &&
          !WINDOW.test(name) &&
          !bounded(receiver) &&
          !inRenderRow(node, getParents()) &&
          !marked(node)
        ) {
          hits.push(line(node.start));
        }
      }
    }
    forEachOxcChild(node, visit);
  };
  visit(rootNode);
  const name = path.relative(root, file);
  return hits.sort((a, b) => a - b).map((at) => `${name}:${at + 1}`);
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
        if (!file || !/^\d+$/.test(count ?? "")) throw new Error(`unbounded-list-maps-baseline.tsv: bad row "${row}"`);
        return [file, Number(count)] as const;
      }),
  );
}

function writeBaseline(counts: Map<string, number>) {
  const rows = [...counts].filter(([, count]) => count > 0).sort(([a], [b]) => a.localeCompare(b));
  writeFileSync(
    baselinePath,
    "# Unbounded JSX list maps per file from before the rule (scripts/check-unbounded-list-maps.ts). Only moves down.\n" +
      rows.map(([file, count]) => `${file}\t${count}`).join("\n") +
      "\n",
  );
}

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
      grew.push(`  ${file}: ${now} whole-list maps, baseline ${before}\n    ${found.get(file)!.join("\n    ")}`);
    else if (now < before) shrank.push(`  ${file}: ${now} whole-list maps, baseline ${before}`);
  }
  return { grew, shrank };
}

const SKIP_DIRS = new Set([
  "node_modules",
  "generated",
  "fixtures",
  "gallery",
  "prototype",
  "prototypes",
  "experiments",
  "devkit",
  "__tests__",
]);

const GLOBAL_INPUTS = [
  "webviews/scripts/check-unbounded-list-maps.ts",
  "webviews/scripts/unbounded-list-maps-baseline.tsv",
  "webviews/scripts/oxcAstWalk.ts",
  "webviews/scripts/clean-files.mjs",
  "webviews/scripts/ratchet-shrink.mjs",
  "webviews/package.json",
  "webviews/bun.lock",
];

function isProductTsxName(name: string): boolean {
  return (
    name.endsWith(".tsx") &&
    !/[._](?:test|spec|gallery|stories|experiment|designs?|demo)\.tsx$/i.test(name) &&
    !/Designs?\.tsx$/.test(name)
  );
}

/** Under `CMUX_WEB_LINT_CHANGED_FILES`, return only changed product `.tsx` files, or null for a full scan. */
export function changedUnboundedListMapFiles(listPath: string | undefined): string[] | null {
  const changed = changedWebviewsFiles(listPath, GLOBAL_INPUTS);
  if (changed === null) return null;
  return changed
    .filter((rel) => {
      if (!rel.startsWith("src/")) return false;
      const parts = rel.split("/");
      if (parts.slice(1, -1).some((dir) => SKIP_DIRS.has(dir))) return false;
      return isProductTsxName(parts.at(-1) ?? "");
    })
    .map((rel) => path.join(root, rel));
}

function collectSourceFiles(directory: string, out: string[] = []): string[] {
  for (const entry of readdirSync(directory, { withFileTypes: true })) {
    const file = path.join(directory, entry.name);
    if (entry.isDirectory()) {
      if (!SKIP_DIRS.has(entry.name)) collectSourceFiles(file, out);
    } else if (isProductTsxName(entry.name)) {
      out.push(file);
    }
  }
  return out;
}

function scanSlice(files: string[]): [string, string[]][] {
  const out: [string, string[]][] = [];
  for (const file of files) {
    const maps = findUnboundedListMaps(file, readFileSync(file, "utf8"));
    if (maps.length) out.push([path.relative(root, file), maps]);
  }
  return out;
}

/** Every .tsx under src/ that is product code (not a test, gallery, prototype, experiment or generated file). */
export function scanSources(
  directory = path.join(root, "src"),
  cache?: ReturnType<typeof cleanFiles>,
): Map<string, string[]> {
  const found = new Map<string, string[]>();
  for (const file of collectSourceFiles(directory)) {
    const source = readFileSync(file, "utf8");
    const check = () => findUnboundedListMaps(file, source);
    const maps = cache ? cache.run(path.relative(root, file), source, check) : check();
    if (maps.length) found.set(path.relative(root, file), maps);
  }
  return found;
}

export async function scanSourcesAsync(
  directory = path.join(root, "src"),
  cache?: ReturnType<typeof cleanFiles>,
  scopedFiles?: readonly string[] | null,
): Promise<Map<string, string[]>> {
  const files = scopedFiles ?? collectSourceFiles(directory);
  if (files.length === 0) return new Map();
  if (cache) {
    const found = new Map<string, string[]>();
    for (const file of files) {
      const source = readFileSync(file, "utf8");
      const maps = cache.run(path.relative(root, file), source, () => findUnboundedListMaps(file, source));
      if (maps.length) found.set(path.relative(root, file), maps);
    }
    return found;
  }
  const chunks = await runInBoundedWorkers("unbounded-list-maps", fileURLToPath(import.meta.url), [...files], (slice) =>
    scanSlice(slice),
  );
  const found = new Map<string, string[]>();
  for (const chunk of chunks) {
    for (const [k, v] of chunk) found.set(k, v);
  }
  return found;
}

if (!isMainThread && (workerData as Wave26WorkerData<string> | null)?.__wave26Worker === "unbounded-list-maps") {
  const { items } = workerData as Wave26WorkerData<string>;
  parentPort!.postMessage(scanSlice(items));
} else if (isMainThread && import.meta.main) {
  const listMode = process.argv.includes("--list");
  const updateBaseline = process.argv.includes("--update-baseline");
  const scopedFiles =
    listMode || updateBaseline ? null : changedUnboundedListMapFiles(process.env.CMUX_WEB_LINT_CHANGED_FILES);
  // createSourceFile parses one TSX buffer without resolving imports. Share clean
  // parses with the comparison checkout, but always apply each tree's own ratchet.
  const receipt = process.env.CMUX_LIST_MAPS_RECEIPT;
  const cache = receipt
    ? cleanFiles(
        receipt,
        [
          process.version,
          process.versions.bun ?? "",
          process.platform,
          process.arch,
          getOxcParserVersion(),
          readFileSync(fileURLToPath(import.meta.url), "utf8"),
          ...["scripts/oxcAstWalk.ts", "scripts/clean-files.mjs", "package.json", "bun.lock"].map((file) =>
            readFileSync(path.join(root, file), "utf8"),
          ),
        ],
        process.env.CMUX_WEB_RULE_SHADOW !== "false",
      )
    : undefined;
  const found = await scanSourcesAsync(path.join(root, "src"), cache, scopedFiles);
  cache?.finish();
  const counts = new Map([...found].map(([file, maps]) => [file, maps.length]));
  const fullBaseline = readBaseline();
  const baseline =
    scopedFiles !== null
      ? filterBaselineForFiles(
          fullBaseline,
          new Set(scopedFiles.map((file) => path.relative(root, file).replaceAll("\\", "/"))),
        )
      : fullBaseline;
  const { grew, shrank } = compareToBaseline(found, baseline, (file) => existsSync(path.join(root, file)));
  if (listMode) {
    for (const maps of found.values()) console.log(maps.join("\n"));
    process.exit(0);
  }
  if (updateBaseline) {
    if (grew.length && existsSync(baselinePath)) {
      console.error("check-unbounded-list-maps: refusing to raise the baseline; draw the list through VirtualList:");
      console.error(grew.join("\n"));
      process.exit(1);
    }
    writeBaseline(counts);
    console.log(`check-unbounded-list-maps: baseline written (${counts.size} files)`);
    process.exit(0);
  }
  if (grew.length) {
    console.error(
      'check-unbounded-list-maps: a JSX .map( draws every entry of a data list, so the list costs O(N) however little is on screen. Draw it through ui/VirtualList (only the rows near the viewport mount); a list with a small bound by construction says why in a "// visible-only-ok: <why>" comment:',
    );
    console.error(grew.join("\n"));
  }
  if (shrank.length) {
    console.error(
      "check-unbounded-list-maps: fewer whole-list maps than the baseline; lower it (bun scripts/check-unbounded-list-maps.ts --update-baseline):",
    );
    console.error(shrank.join("\n"));
  }
  if (grew.length || shrinkVerdict("check-unbounded-list-maps", shrank)) process.exitCode = 1;
  else if (scopedFiles !== null) {
    console.log(
      `Unbounded list maps checked (scoped: ${scopedFiles.length} file(s), ${[...counts.values()].reduce((a, b) => a + b, 0)} on the baseline).`,
    );
  } else
    console.log(`Unbounded list maps checked (${[...counts.values()].reduce((a, b) => a + b, 0)} on the baseline).`);
}
