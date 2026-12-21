// Every keyboard-shortcut hint in the web UI is drawn by one component: <KeyHint> (ui/KeyHint.tsx)
// in React, keyHintElement (ui/keyHintModel.ts) in DOM code. Leo 2026-11-22, on a tooltip's "^⌘M"
// plate: "go pick the best and centralize our stuff."
//
// This refuses ad-hoc key-hint markup anywhere else under src/:
//   a. a JSX <kbd> element;
//   b. createElement("kbd"), or a call with two or more arguments one of which is the literal "kbd"
//      (a local `make(doc, "kbd", ...)` helper); "kbd" inside an array (a sanitizer's allowed tags)
//      is fine;
//   c. a class string (className, class, `x.className =`, classList calls, cx/clsx/cn arguments) with
//      a keycap / kbd / keyhint / key-hint class other than the component's own;
//   d. a modifier glyph (⌘ ⌥ ⌃ ⇧) in JSX text, in a string that is a JSX child, or in a string
//      assigned to textContent / innerText (a shortcut drawn as raw text).
// And in stylesheets (not ui/keyHint.css, not the Markdown and GitHub pages, which style user
// content's <kbd>): a selector with such a class or a bare `kbd` type selector.
//
// A comment `key-hint-allow: <reason>` on the finding's line or the line above keeps one finding;
// the reason is required. test/check-key-hints.test.ts runs it; `bun scripts/check-key-hints.ts`
// runs it alone.
import { readdirSync, readFileSync } from "node:fs";
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { isMainThread, parentPort, workerData } from "node:worker_threads";
import {
  createLineIndex,
  forEachOxcChild,
  getStaticMemberProperty,
  getStaticPropertyKeyName,
  getStringLikeText,
  isStringLiteral,
  parseOxc,
  runInBoundedWorkers,
  type OxcNode,
  type Wave26WorkerData,
} from "./oxcAstWalk";

const SRC = join(dirname(fileURLToPath(import.meta.url)), "../src");

/** The component's own files: the only places that may draw a key hint by hand. */
export const KEY_HINT_HOME = new Set(["ui/KeyHint.tsx", "ui/keyHintModel.ts"]);
const KEY_HINT_CSS = "ui/keyHint.css";
/** The component's own classes. */
const OWN_CLASSES = new Set(["ui-key-hint", "ui-key-hint-key", "ui-key-hint-then"]);
const HINT_CLASS = /(keycap|kbd|keyhint|key-hint)/i;
const MODIFIER = /[⌘⌥⌃⇧]/;
const CLASS_HELPERS = new Set(["cx", "clsx", "cn", "classNames", "classnames"]);
const ADVICE = "draw it with ui/KeyHint (or say key-hint-allow: <reason>)";

export type KeyHintFinding = { file: string; line: number; what: string };

/** True when `line` carries `key-hint-allow:` with a non-empty reason. */
function allows(line: string | undefined): boolean {
  const at = line?.indexOf("key-hint-allow:") ?? -1;
  if (at < 0) return false;
  const reason = line!
    .slice(at + "key-hint-allow:".length)
    .replace(/\*\/.*$/, "")
    .trim();
  return reason.length > 0;
}

function allowed(lines: string[], line: number): boolean {
  return allows(lines[line - 1]) || allows(lines[line - 2]);
}

function badClassTokens(text: string): string[] {
  return text.split(/\s+/).filter((token) => token && HINT_CLASS.test(token) && !OWN_CLASSES.has(token));
}

function unwrapChain(node: OxcNode): OxcNode {
  let at = node;
  while (at.type === "ChainExpression") at = at.expression as OxcNode;
  return at;
}

function quasiText(quasi: OxcNode): string {
  const val = quasi.value as { cooked?: string | null; raw?: string } | undefined;
  return val?.cooked ?? val?.raw ?? "";
}

/** The literal text pieces (strings, template parts, object keys) anywhere inside a class expression. */
function classPieces(node: OxcNode): { node: OxcNode; text: string }[] {
  const pieces: { node: OxcNode; text: string }[] = [];
  const visit = (n: OxcNode, parentType?: string) => {
    const str = getStringLikeText(n);
    if (str !== undefined) {
      pieces.push({ node: n, text: str });
      return;
    }
    if (n.type === "TemplateLiteral") {
      const quasis = n.quasis as OxcNode[];
      const exprs = n.expressions as OxcNode[];
      pieces.push({ node: n, text: quasiText(quasis[0]!) });
      for (let i = 0; i < exprs.length; i++) {
        visit(exprs[i]!, n.type);
        pieces.push({ node: quasis[i + 1]!, text: quasiText(quasis[i + 1]!) });
      }
      return;
    }
    if (n.type === "Property" && parentType === "ObjectExpression" && n.kind === "init" && !n.method && !n.computed) {
      const key = n.key as OxcNode;
      if (key.type === "Identifier") pieces.push({ node: key, text: key.name as string });
      else if (isStringLiteral(key)) pieces.push({ node: key, text: key.value as string });
    }
    forEachOxcChild(n, (child) => visit(child, n.type));
  };
  visit(node);
  return pieces;
}

/** The string-ish expressions a JSX child or a text assignment resolves to (through ?:, &&, ||, ??, +). */
function textValues(node: OxcNode): OxcNode[] {
  if (node.type === "ParenthesizedExpression") return textValues(node.expression as OxcNode);
  if (node.type === "ConditionalExpression") {
    return [...textValues(node.consequent as OxcNode), ...textValues(node.alternate as OxcNode)];
  }
  if (node.type === "LogicalExpression" || (node.type === "BinaryExpression" && node.operator === "+")) {
    return [...textValues(node.left as OxcNode), ...textValues(node.right as OxcNode)];
  }
  if (isStringLiteral(node) || node.type === "TemplateLiteral") return [node];
  return [];
}

function literalText(node: OxcNode): string {
  if (isStringLiteral(node)) return node.value as string;
  if (node.type === "TemplateLiteral") return (node.quasis as OxcNode[]).map(quasiText).join("");
  return "";
}

function calleeName(expr: OxcNode): string | undefined {
  const unwrapped = unwrapChain(expr);
  if (unwrapped.type === "Identifier") return unwrapped.name as string;
  return getStaticMemberProperty(unwrapped);
}

/** Ad-hoc key-hint markup in one .ts/.tsx file (`file` is its path under src/). */
const KEY_HINT_ESCAPE_HINT =
  /\\(?:u(?:00(?:2d|4[1-9a-f]|5[0-9a]|6[1-9a-f]|7[0-9a])|2318|2325|2303|21e7|\{0*(?:2d|4[1-9a-f]|5[0-9a]|6[1-9a-f]|7[0-9a]|2318|2325|2303|21e7)\})|x(?:2d|4[1-9a-f]|5[0-9a]|6[1-9a-f]|7[0-9a])|0?55|1[0-7][0-7]|\r?\n)|&#/i;
const KEY_HINT_DOM_TEXT_HINT = /\b(?:textContent|innerText)\b/;

export function keyHintFindings(file: string, text: string): KeyHintFinding[] {
  if (KEY_HINT_HOME.has(file)) return [];
  const isTsx = file.endsWith(".tsx");
  if (
    !HINT_CLASS.test(text) &&
    !KEY_HINT_ESCAPE_HINT.test(text) &&
    !(MODIFIER.test(text) && (isTsx || KEY_HINT_DOM_TEXT_HINT.test(text)))
  ) {
    return [];
  }
  const parsed = parseOxc(file, text, isTsx ? "tsx" : "ts");
  const lineIndex = createLineIndex(text);
  let lines: string[] | undefined;
  const findings: KeyHintFinding[] = [];
  const seen = new Set<string>();
  const reportAt = (offset: number, what: string) => {
    lines ??= text.split("\n");
    const line = lineIndex.lineOf1(offset);
    const key = `${line}:${what}`;
    if (seen.has(key) || allowed(lines, line)) return;
    seen.add(key);
    findings.push({ file, line, what });
  };
  const report = (node: OxcNode, what: string) => reportAt(node.start, what);
  const checkClasses = (node: OxcNode) => {
    for (const piece of classPieces(node))
      for (const token of badClassTokens(piece.text)) report(piece.node, `class "${token}"`);
  };
  const checkText = (node: OxcNode, where: string) => {
    for (const value of textValues(node))
      if (MODIFIER.test(literalText(value)))
        report(value, `shortcut text ${JSON.stringify(literalText(value))} ${where}`);
  };

  const visit = (node: OxcNode, inJsxContainer = false, parentType?: string) => {
    // a. <kbd>
    if (node.type === "JSXOpeningElement") {
      const tag = node.name as OxcNode;
      if (tag.type === "JSXIdentifier" && tag.name === "kbd") report(node, "<kbd> element");
    }

    if (node.type === "CallExpression") {
      const callee = unwrapChain(node.callee as OxcNode);
      const name = calleeName(callee);
      const args = node.arguments as OxcNode[];
      // b. createElement("kbd"), make(doc, "kbd", ...)
      const kbdArg = args.some((arg) => getStringLikeText(arg)?.toLowerCase() === "kbd");
      if (kbdArg && (name === "createElement" || args.length >= 2)) report(node, `${name ?? "call"}("kbd")`);
      // c. classList.add("x-keycap"), cx("x-keycap", ...), setAttribute("class", ...)
      const target =
        callee.type === "MemberExpression" && !callee.computed ? unwrapChain(callee.object as OxcNode) : undefined;
      if (
        name &&
        ["add", "toggle", "remove", "replace"].includes(name) &&
        target &&
        getStaticMemberProperty(target) === "classList"
      )
        for (const arg of args) checkClasses(arg);
      else if (name && CLASS_HELPERS.has(name)) for (const arg of args) checkClasses(arg);
      else if (name === "setAttribute" && args.length >= 2 && getStringLikeText(args[0]!) === "class")
        checkClasses(args[1]!);
    }

    // c. className="..." / class="..." / className={...}
    if (node.type === "JSXAttribute" && node.value) {
      const attrName = node.name as OxcNode;
      if (attrName.type === "JSXIdentifier" && ["className", "class"].includes(attrName.name as string))
        checkClasses(node.value as OxcNode);
    }
    // c. { className: "..." } (props objects, DOM builders)
    if (
      node.type === "Property" &&
      parentType === "ObjectExpression" &&
      node.kind === "init" &&
      !node.method &&
      !node.shorthand &&
      !node.computed
    ) {
      const propName = getStaticPropertyKeyName(node);
      if (propName && ["className", "class"].includes(propName)) checkClasses(node.value as OxcNode);
    }

    if (node.type === "AssignmentExpression" && node.operator === "=") {
      const prop = getStaticMemberProperty(unwrapChain(node.left as OxcNode));
      // c. el.className = "..."
      if (prop === "className") checkClasses(node.right as OxcNode);
      // d. el.textContent = "⌘K"
      if (prop === "textContent" || prop === "innerText") checkText(node.right as OxcNode, `assigned to ${prop}`);
    }

    // d. <span>⌘K</span>
    if (node.type === "JSXText" && MODIFIER.test(node.value as string)) {
      const raw = (node.raw as string | undefined) ?? text.slice(node.start, node.end);
      const start = node.start + (raw.length - raw.trimStart().length);
      reportAt(start, `shortcut text ${JSON.stringify((node.value as string).trim())} in JSX`);
    }
    // d. <span>{"⌃⌘M"}</span>
    if (
      node.type === "JSXExpressionContainer" &&
      inJsxContainer &&
      (node.expression as OxcNode).type !== "JSXEmptyExpression"
    )
      checkText(node.expression as OxcNode, "as a JSX child");

    const childInJsx = node.type === "JSXElement" || node.type === "JSXFragment";
    forEachOxcChild(node, (child) => visit(child, childInJsx, node.type));
  };
  visit(parsed.program as unknown as OxcNode, false);
  return findings;
}

/** Key-hint selectors in one stylesheet (`file` is its path under src/). */
export function cssKeyHintFindings(file: string, text: string): KeyHintFinding[] {
  if (file === KEY_HINT_CSS) return [];
  if (!HINT_CLASS.test(text)) return [];
  const lines = text.split("\n");
  let cursor = 0;
  let cursorLine = 1;
  const lineOf = (index: number) => {
    if (index < cursor) {
      cursor = 0;
      cursorLine = 1;
    }
    while (cursor < index) {
      const nl = text.indexOf("\n", cursor);
      if (nl === -1 || nl >= index) break;
      cursorLine++;
      cursor = nl + 1;
    }
    cursor = index;
    return cursorLine;
  };
  // Comments and strings go to spaces so offsets (and lines) stay; the allow comment is read raw.
  const plain = text
    .replace(/\/\*[\s\S]*?\*\//g, (comment) => comment.replace(/[^\n]/g, " "))
    .replace(/"[^"\n]*"|'[^'\n]*'/g, (str) => str.replace(/[^\n]/g, " "));
  const findings: KeyHintFinding[] = [];
  const seen = new Set<string>();
  const prelude = /([^{};]+)\{/g;
  for (let match = prelude.exec(plain); match; match = prelude.exec(plain)) {
    const selector = match[1]!;
    if (selector.trim().startsWith("@")) continue;
    const hits: { index: number; what: string }[] = [];
    for (const cls of selector.matchAll(/\.(-?[_a-zA-Z][\w-]*)/g))
      if (HINT_CLASS.test(cls[1]!) && !OWN_CLASSES.has(cls[1]!))
        hits.push({ index: cls.index!, what: `selector class .${cls[1]}` });
    for (const type of selector.matchAll(/(^|[\s>+~,(])kbd(?![\w-])/gi))
      hits.push({ index: type.index! + type[1]!.length, what: "kbd type selector" });
    for (const hit of hits.sort((a, b) => a.index - b.index)) {
      const line = lineOf(match.index + hit.index);
      if (seen.has(`${line}:${hit.what}`) || allowed(lines, line)) continue;
      seen.add(`${line}:${hit.what}`);
      findings.push({ file, line, what: hit.what });
    }
  }
  return findings;
}

/** Stylesheets that style user content's <kbd> (rendered Markdown, GitHub HTML) keep their own. */
function userContentCss(file: string): boolean {
  return (
    file.startsWith("pages/markdown/") ||
    file.startsWith("pages/github/") ||
    /markdown/i.test(file) ||
    file.includes("githubHTML")
  );
}

function walk(dir: string): string[] {
  return readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    if (entry.name === "node_modules") return [];
    const path = join(dir, entry.name);
    return entry.isDirectory() ? walk(path) : [path];
  });
}

type KeyHintTarget = { path: string; file: string; kind: "ts" | "css" };

function collectKeyHintTargets(srcDir: string): KeyHintTarget[] {
  const targets: KeyHintTarget[] = [];
  for (const path of walk(srcDir)) {
    const file = relative(srcDir, path).replaceAll("\\", "/");
    const name = file.slice(file.lastIndexOf("/") + 1);
    if (/\.test\./.test(name) || name.endsWith(".d.ts")) continue;
    if (/\.tsx?$/.test(name)) {
      if (!KEY_HINT_HOME.has(file)) targets.push({ path, file, kind: "ts" });
    } else if (name.endsWith(".css") && !userContentCss(file) && file !== KEY_HINT_CSS) {
      targets.push({ path, file, kind: "css" });
    }
  }
  return targets;
}

function scanKeyHintSlice(targets: KeyHintTarget[]): KeyHintFinding[] {
  const findings: KeyHintFinding[] = [];
  for (const { path, file, kind } of targets) {
    const text = readFileSync(path, "utf8");
    findings.push(...(kind === "ts" ? keyHintFindings(file, text) : cssKeyHintFindings(file, text)));
  }
  return findings;
}

/** Every finding under src/. */
export function findAllKeyHints(srcDir: string = SRC): KeyHintFinding[] {
  return scanKeyHintSlice(collectKeyHintTargets(srcDir));
}

export async function findAllKeyHintsAsync(srcDir: string = SRC): Promise<KeyHintFinding[]> {
  const targets = collectKeyHintTargets(srcDir);
  const chunks = await runInBoundedWorkers(
    "key-hints",
    fileURLToPath(import.meta.url),
    targets,
    (slice) => scanKeyHintSlice(slice),
    {
      minItemsPerWorker: 128,
    },
  );
  return chunks.flat();
}

if (!isMainThread && (workerData as Wave26WorkerData<KeyHintTarget> | null)?.__wave26Worker === "key-hints") {
  const { items } = workerData as Wave26WorkerData<KeyHintTarget>;
  parentPort!.postMessage(scanKeyHintSlice(items));
} else if (isMainThread && import.meta.main) {
  const found = await findAllKeyHintsAsync();
  for (const f of found) console.error(`key hints: ${f.file}:${f.line}: ${f.what} — ${ADVICE}`);
  if (found.length) process.exitCode = 1;
  else console.log("Key hints checked: every shortcut is drawn by ui/KeyHint.");
}
