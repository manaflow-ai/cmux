/**
 * Static checks for the cross-surface UI review rules.
 *
 * The checker is deliberately conservative. It reports only copy and row contracts that can be
 * proved from source; geometry belongs to the shared grid-lines browser check. Existing debt is
 * recorded in ui-review-allowlist.jsonl and every entry names an owner. For the copy and row rules
 * the allowlist is a ratchet that warns and never fails (style ratchets are warnings): a finding not
 * present in it is reported as a warning, and entries for fixed findings are reported as stale.
 *
 * FAILING_RULES are the exception. `hand-set-role` (a menu, listbox, dialog or tab role written by
 * hand outside the owned component layer in src/ui/) fails on a new finding AND on a stale entry, so
 * its allowlist only shrinks: a migration PR that moves a surface onto ui/ runs
 * `bun scripts/check-ui-review.ts --shrink-allowlist`, which drops the entries it fixed and never adds
 * one. A broken checker (an exception while scanning) also exits nonzero.
 */
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, extname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import { isMainThread, parentPort, workerData } from "node:worker_threads";
import { changedWebviewsFileStates } from "./changed-files-scope.mjs";
import {
  isNumericLiteral,
  isStringLiteral,
  jsxTextGetText,
  jsxTextStart,
  lineNumberAt,
  logicalAncestorIndex,
  parseOxc,
  stringLikeText,
  unwrapChain,
  runOxcWorkers,
  walkOxcStack,
  type IndexedItem,
  type OxcNode,
  type ParsedOxcFile,
} from "./oxcAst";

export type Rule =
  | "narration"
  | "redundant-open"
  | "multi-space"
  | "repeated-leading-label"
  | "mixed-row-weight"
  | "hard-coded-agent-icon"
  | "hand-set-role";

/** Rules whose new findings and stale allowlist entries fail the check. */
export const FAILING_RULES: ReadonlySet<Rule> = new Set<Rule>(["hand-set-role"]);

export interface Finding {
  rule: Rule;
  file: string;
  line: number;
  fingerprint: string;
  message: string;
}

export interface AllowlistEntry {
  rule: Rule;
  file: string;
  fingerprint: string;
  owner: string;
  why: string;
}

const HERE = dirname(fileURLToPath(import.meta.url));
export const WEBVIEWS = join(HERE, "..");
export const SOURCE_ROOT = join(WEBVIEWS, "src");
export const ALLOWLIST = join(HERE, "ui-review-allowlist.jsonl");

const SOURCE_EXTENSIONS = new Set([".ts", ".tsx", ".css", ".xcstrings"]);
const EXCLUDED = /(?:\.test\.|\.gallery\.|\.experiment\.|(?:node_modules|generated))/;

/** Patterns are short, user-visible status narration. Add new patterns only with a concrete UI example. */
export const NARRATION_PATTERNS: readonly [RegExp, string][] = [
  [/\bread after this (?:turn|step)\b/i, "explains when a message will be read"],
  [/\b(?:started|created) sub-session\b/i, "narrates an internal sub-session event"],
  [/\bthe user sees it under your chat\b/i, "narrates where an internal result appears"],
  [/\bworks in parallel\b/i, "narrates implementation detail instead of state"],
];

const TYPE_LABELS = new Set([
  "agent",
  "account",
  "command",
  "file",
  "model",
  "project",
  "session",
  "subagent",
  "sub-agent",
  "task",
  "tool",
]);

const ROW_CLASS = /(?:^|[-_])(row|item|line|card|agent|session|subagent|tool)(?:$|[-_])/i;
const HARNESS_ICON = /^agent\./i;

// Sound raw-source pre-filters so files that cannot trigger a rule skip TypeScript AST parsing.
// Escapes that can decode to an ASCII character (0x00–0x7F) or join tokens across a line continuation fall through
// to the AST walk; non-ASCII UI escapes like \u2026 (…) or \u2014 (—) cannot synthesize ASCII keywords and stay skipped.
const ASCII_UNICODE_ESCAPE = /\\u(?:00[0-7][0-9a-fA-F]|\{0*[0-7]?[0-9a-fA-F]\})/;
const STRING_CHAR_ESCAPE = new RegExp(
  `${ASCII_UNICODE_ESCAPE.source}|\\\\(?:x[0-7][0-9a-fA-F]|0?[1-7][0-7]|1[0-7][0-7]|\\r?\\n)`,
);
const TRANSLATION_CALL_HINT = /\b(?:t|translate|i18n)\b/i;
const NARRATION_HINT = new RegExp(NARRATION_PATTERNS.map(([pattern]) => `(?:${pattern.source})`).join("|"), "i");
const REDUNDANT_OPEN_TAG_HINT = new RegExp(`<button\\b|${ASCII_UNICODE_ESCAPE.source}`, "i");
const REDUNDANT_OPEN_ACTIVATION_HINT = new RegExp(
  `\\b(?:onClick|onPointerDown|onMouseDown|onDoubleClick)\\b|${ASCII_UNICODE_ESCAPE.source}`,
);
const REDUNDANT_OPEN_LABEL_HINT = /\bopen\b/i;
const ESCAPED_SPACE_OR_NBSP = /\\(?:u(?:00(?:20|[aA]0)|\{0*(?:20|[aA]0)\})|x(?:20|[aA]0)|0?40|240|[ \u00a0])/;
const MULTI_SPACE_HINT = new RegExp(
  `\\S[ \\u00a0]{2,}\\S|(?:[ \\u00a0]|${ESCAPED_SPACE_OR_NBSP.source})(?:\\\\\\r?\\n)?${ESCAPED_SPACE_OR_NBSP.source}|${ESCAPED_SPACE_OR_NBSP.source}(?:\\\\\\r?\\n)?[ \\u00a0]|[ \\u00a0]\\\\\\r?\\n[ \\u00a0]`,
);
const MAP_CALL_HINT = new RegExp(
  `\\.\\s*(?:(?:\\/\\/[^\\n]*\\n|\\/\\*[\\s\\S]*?\\*\\/)\\s*)*map\\b|${ASCII_UNICODE_ESCAPE.source}`,
);
const TYPE_LABEL_ALTERNATION = [...TYPE_LABELS].map((label) => label.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")).join("|");
const TYPE_LABEL_HINT = new RegExp(`\\b(?:${TYPE_LABEL_ALTERNATION})\\b`, "i");
const QUOTED_TYPE_LABEL_HINT = new RegExp(`["'\`]\\s*(?:\\\\[ntr]\\s*)*(?:${TYPE_LABEL_ALTERNATION})\\b`, "i");
const ICON_TAG_HINT = new RegExp(`<Icon\\b|${ASCII_UNICODE_ESCAPE.source}`);
const AGENT_ICON_NAME_HINT = /agent\./i;
const ROLE_NAME_HINT = /\brole\b/;

interface TranslationHints {
  hasNarration: boolean;
  hasOpen: boolean;
  hasMultiSpace: boolean;
  hasTypeLabel: boolean;
}

const EMPTY_TRANSLATION_HINTS: TranslationHints = {
  hasNarration: false,
  hasOpen: false,
  hasMultiSpace: false,
  hasTypeLabel: false,
};

function computeTranslationHints(translations: Map<string, string>): TranslationHints {
  if (translations.size === 0) return EMPTY_TRANSLATION_HINTS;
  let hasNarration = false;
  let hasOpen = false;
  let hasMultiSpace = false;
  let hasTypeLabel = false;
  for (const value of translations.values()) {
    if (!hasNarration && NARRATION_HINT.test(value)) hasNarration = true;
    if (!hasMultiSpace && multiSpace(value)) hasMultiSpace = true;
    if (!hasOpen || !hasTypeLabel) {
      const normalized = normalizeCopy(value);
      if (!hasOpen && /^open(?:\s|…|$)/i.test(normalized)) hasOpen = true;
      if (!hasTypeLabel) {
        const first = /^(\p{L}[\p{L}-]*)\b/u.exec(normalized)?.[1]?.toLowerCase();
        if (first && TYPE_LABELS.has(first)) hasTypeLabel = true;
      }
    }
    if (hasNarration && hasOpen && hasMultiSpace && hasTypeLabel) break;
  }
  return { hasNarration, hasOpen, hasMultiSpace, hasTypeLabel };
}

function lineAt(text: string, offset: number): number {
  let line = 1;
  let index = -1;
  while ((index = text.indexOf("\n", index + 1)) !== -1 && index < offset) line++;
  return line;
}

function relativeFile(file: string): string {
  return relative(WEBVIEWS, file).replaceAll("\\", "/");
}

function sourceFiles(dir: string, out: string[] = []): string[] {
  for (const entry of readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      if (entry.name !== "node_modules" && entry.name !== "generated") sourceFiles(full, out);
      continue;
    }
    if (SOURCE_EXTENSIONS.has(full.slice(full.lastIndexOf("."))) && !EXCLUDED.test(full)) out.push(full);
  }
  return out;
}

function parseSource(file: string, text: string): ParsedOxcFile {
  return parseOxc(file, text, file.endsWith(".tsx") ? "tsx" : "ts");
}

function nodeStart(node: OxcNode, source: string): number {
  return node.type === "JSXText" ? jsxTextStart(node, source) : node.start;
}

function propertyName(node: OxcNode | undefined): string | undefined {
  if (!node || node.computed) return undefined;
  const key = node.key as OxcNode | undefined;
  if (!key) return undefined;
  if (key.type === "Identifier") return key.name as string;
  if (isStringLiteral(key)) return key.value as string;
  return undefined;
}

function jsxName(tagName: OxcNode, source: string): string {
  return tagName.type === "JSXIdentifier" ? (tagName.name as string) : source.slice(tagName.start, tagName.end);
}

function jsxAttribute(element: OxcNode, name: string): OxcNode | undefined {
  const opening = element.openingElement as OxcNode | undefined;
  const props = (opening?.attributes as OxcNode[] | undefined) ?? [];
  return props.find(
    (prop) =>
      prop.type === "JSXAttribute" &&
      (prop.name as OxcNode | undefined)?.type === "JSXIdentifier" &&
      (prop.name as OxcNode).name === name,
  );
}

function attributeText(element: OxcNode, name: string): string | undefined {
  const attr = jsxAttribute(element, name);
  const val = attr?.value as OxcNode | null | undefined;
  if (!val) return undefined;
  if (isStringLiteral(val)) return val.value as string;
  if (val.type === "JSXExpressionContainer") {
    const expression = val.expression as OxcNode | undefined;
    if (expression && expression.type !== "JSXEmptyExpression") {
      return stringLikeText(expression);
    }
  }
  return undefined;
}

/** Attributes whose value a person reads or hears; className, type, name and the like are not copy. */
const COPY_ATTRIBUTE = /^(?:title|placeholder|alt|label|aria-label|aria-description|aria-valuetext|aria-placeholder)$/i;

function isRenderedBranch(node: OxcNode, parent: OxcNode): boolean {
  if (parent.type === "ConditionalExpression") return node !== parent.test;
  if (parent.type !== "LogicalExpression") return false;
  const op = parent.operator as string;
  return op === "||" || op === "??" || (op === "&&" && node === parent.right);
}

function isUiLiteral(node: OxcNode, ancestors: readonly OxcNode[]): boolean {
  const pi = logicalAncestorIndex(ancestors);
  const parent = pi >= 0 ? ancestors[pi] : undefined;
  if (
    parent &&
    parent.type === "Property" &&
    parent.kind === "init" &&
    !parent.shorthand &&
    !parent.method &&
    parent.value === node
  ) {
    const name = propertyName(parent);
    return Boolean(name && /^(?:label|title|text|description|placeholder|ariaLabel|aria-label|alt)$/i.test(name));
  }
  // A literal reaches the screen only through ?:, && and ||/?? into a JSX child or a copy attribute; a comparison
  // operand (`message === "Read after this turn"`) or another call's argument never renders.
  let current: OxcNode = node;
  let idx = ancestors.length - 1;
  while (idx >= 0) {
    const p = ancestors[idx]!;
    if (p.type === "ParenthesizedExpression" || p.type === "ChainExpression" || isRenderedBranch(current, p)) {
      current = p;
      idx--;
      continue;
    }
    break;
  }
  const slot = idx >= 0 ? ancestors[idx] : undefined;
  const host = slot?.type === "JSXExpressionContainer" ? (idx > 0 ? ancestors[idx - 1] : undefined) : slot;
  if (host?.type === "JSXAttribute") {
    return (
      (host.name as OxcNode | undefined)?.type === "JSXIdentifier" &&
      COPY_ATTRIBUTE.test((host.name as OxcNode).name as string)
    );
  }
  return Boolean(
    slot?.type === "JSXExpressionContainer" && (host?.type === "JSXElement" || host?.type === "JSXFragment"),
  );
}

function normalizeCopy(value: string): string {
  return value.replace(/\s+/g, " ").trim();
}

function candidateCopy(
  node: OxcNode,
  ancestors: readonly OxcNode[],
  source: string,
  translations: Map<string, string>,
): string | undefined {
  if (node.type === "JSXText") return jsxTextGetText(node, source);
  const str = stringLikeText(node);
  if (str === undefined) return undefined;
  const pi = logicalAncestorIndex(ancestors);
  const call = pi >= 0 ? ancestors[pi] : undefined;
  if (call?.type === "CallExpression" && (call.arguments as OxcNode[])[0] === node) {
    const callee = unwrapChain(call.callee as OxcNode | undefined);
    if (callee?.type === "Identifier" && /^(?:t|translate|i18n)$/i.test(callee.name as string)) {
      return translations.get(str);
    }
  }
  if (isUiLiteral(node, ancestors)) return str;
  return undefined;
}

function collectTranslations(file: string, text: string): Array<{ value: string; offset: number }> {
  if (!file.endsWith(".xcstrings")) return [];
  const values: Array<{ value: string; offset: number }> = [];
  const valuePattern = /^\s*"value"\s*:\s*("(?:\\.|[^"\\])*")/gm;
  for (const match of text.matchAll(valuePattern)) {
    try {
      const value = JSON.parse(match[1]!) as unknown;
      if (typeof value === "string") values.push({ value, offset: match.index ?? 0 });
    } catch {
      // The catalog check owns malformed JSON; this lint skips the malformed value.
    }
  }
  return values;
}

function translationMap(file: string, text: string): Map<string, string> {
  const map = new Map<string, string>();
  if (!file.endsWith(".xcstrings")) return map;
  try {
    const catalog = JSON.parse(text) as {
      strings?: Record<string, { localizations?: Record<string, { stringUnit?: { value?: string } }> }>;
    };
    for (const [key, value] of Object.entries(catalog.strings ?? {})) {
      const english = value.localizations?.en?.stringUnit?.value;
      if (typeof english === "string") map.set(key, english);
    }
  } catch {
    // The localization checker reports malformed catalogs separately.
  }
  return map;
}

function finding(
  rule: Rule,
  file: string,
  source: string,
  offset: number,
  fingerprint: string,
  message: string,
  ast?: ParsedOxcFile,
): Finding {
  return {
    rule,
    file: relativeFile(file),
    line: ast ? lineNumberAt(ast, offset) : lineAt(source, offset),
    fingerprint,
    message,
  };
}

function mayHaveNarration(
  source: string,
  hints: TranslationHints,
  hasEscape: boolean,
  hasTranslationCall: boolean,
): boolean {
  return NARRATION_HINT.test(source) || (hints.hasNarration && hasTranslationCall) || hasEscape;
}

function checkNarrationCopy(
  file: string,
  source: string,
  ast: ParsedOxcFile,
  node: OxcNode,
  copy: string | undefined,
  findings: Finding[],
): void {
  if (!copy) return;
  const match = NARRATION_PATTERNS.find(([pattern]) => pattern.test(copy));
  if (match) {
    findings.push(
      finding("narration", file, source, nodeStart(node, source), normalizeCopy(copy), `narration: ${match[1]}`, ast),
    );
  }
}

export function findNarration(file: string, source: string, translations = new Map<string, string>()): Finding[] {
  const findings: Finding[] = [];
  if (file.endsWith(".xcstrings")) {
    for (const { value, offset } of collectTranslations(file, source)) {
      const match = NARRATION_PATTERNS.find(([pattern]) => pattern.test(value));
      if (match)
        findings.push(finding("narration", file, source, offset, normalizeCopy(value), `narration: ${match[1]}`));
    }
    return findings;
  }
  const hints = computeTranslationHints(translations);
  if (
    !mayHaveNarration(
      source,
      hints,
      STRING_CHAR_ESCAPE.test(source),
      hints.hasNarration && TRANSLATION_CALL_HINT.test(source),
    )
  ) {
    return findings;
  }
  const ast = parseSource(file, source);
  walkOxcStack(ast.program as unknown as OxcNode, (node, ancestors) => {
    checkNarrationCopy(file, source, ast, node, candidateCopy(node, ancestors, source, translations), findings);
  });
  return findings;
}

function translatedCall(rawNode: OxcNode, translations: Map<string, string>): string | undefined {
  const node = unwrapChain(rawNode);
  if (!node || node.type !== "CallExpression") return undefined;
  const callee = unwrapChain(node.callee as OxcNode | undefined);
  if (!callee || callee.type !== "Identifier") return undefined;
  if (!/^(?:t|translate|i18n)$/i.test(callee.name as string)) return undefined;
  const key = stringLikeText((node.arguments as OxcNode[])[0]);
  return key !== undefined ? translations.get(key) : undefined;
}

/** Rendered copy in order; null marks content the source cannot prove (`{item.name}`, a component's output). */
type CopyChunk = string | null;

/**
 * The copy an expression child renders. Only values JSX would print count: literals, t() calls, nested JSX and
 * the branches of ?:, && and ||/??. A comparison operand (`kind === "agent"`) or another call's argument is not copy.
 */
function renderedCopy(rawNode: OxcNode, source: string, translations: Map<string, string>, chunks: CopyChunk[]): void {
  const node = unwrapChain(rawNode);
  if (!node) return;
  if (node.type === "ParenthesizedExpression") {
    renderedCopy(node.expression as OxcNode, source, translations, chunks);
  } else {
    const str = stringLikeText(node);
    if (str !== undefined) {
      chunks.push(str);
    } else if (isNumericLiteral(node)) {
      chunks.push(String(node.value));
    } else if (node.type === "TemplateLiteral") {
      const quasis = node.quasis as Array<{ value?: { cooked?: string | null; raw?: string } }>;
      chunks.push(quasis[0]?.value?.cooked ?? quasis[0]?.value?.raw ?? "", null);
    } else if (node.type === "ConditionalExpression") {
      renderedCopy(node.consequent as OxcNode, source, translations, chunks);
      renderedCopy(node.alternate as OxcNode, source, translations, chunks);
    } else if (node.type === "LogicalExpression") {
      const op = node.operator as string;
      if (op === "&&") renderedCopy(node.right as OxcNode, source, translations, chunks);
      else if (op === "||" || op === "??") {
        renderedCopy(node.left as OxcNode, source, translations, chunks);
        renderedCopy(node.right as OxcNode, source, translations, chunks);
      } else chunks.push(null);
    } else if (node.type === "BinaryExpression") {
      chunks.push(null);
    } else if (node.type === "JSXElement" || node.type === "JSXFragment") {
      jsxChildrenCopy(node, source, translations, chunks);
    } else if (
      (node.type === "Literal" && (node.value === null || node.value === true || node.value === false)) ||
      (node.type === "Identifier" && node.name === "undefined")
    ) {
      // Renders nothing.
    } else {
      chunks.push(translatedCall(node, translations) ?? null);
    }
  }
}

function jsxChildrenCopy(node: OxcNode, source: string, translations: Map<string, string>, chunks: CopyChunk[]): void {
  if (node.type === "JSXElement") {
    const opening = node.openingElement as OxcNode;
    if (opening.selfClosing) {
      // An intrinsic like <img /> renders no copy; a component's output is unknown here.
      if (/^[A-Z]/.test(jsxName(opening.name as OxcNode, source))) chunks.push(null);
      return;
    }
  }
  for (const child of (node.children as OxcNode[] | undefined) ?? []) {
    if (child.type === "JSXText") chunks.push(jsxTextGetText(child, source));
    else if (child.type === "JSXExpressionContainer") {
      const expr = child.expression as OxcNode | undefined;
      if (expr && expr.type !== "JSXEmptyExpression") renderedCopy(expr, source, translations, chunks);
    } else if (child.type === "JSXElement" || child.type === "JSXFragment") {
      jsxChildrenCopy(child, source, translations, chunks);
    }
  }
}

function copyChunks(node: OxcNode, source: string, translations: Map<string, string>): CopyChunk[] {
  const chunks: CopyChunk[] = [];
  renderedCopy(node, source, translations, chunks);
  return chunks;
}

/** The copy a node renders: its JSX children's text, never its attributes (type, className, name). */
function visibleText(node: OxcNode, source: string, translations: Map<string, string>): string {
  return normalizeCopy(
    copyChunks(node, source, translations)
      .filter((chunk) => chunk !== null)
      .join(" "),
  );
}

/** The copy a node certainly starts with, or undefined when unknown content may come first. */
function leadingText(node: OxcNode, source: string, translations: Map<string, string>): string | undefined {
  const first = copyChunks(node, source, translations).find((chunk) => chunk === null || chunk.trim());
  return first === null || first === undefined ? undefined : normalizeCopy(first);
}

const ACTIVATION = ["onClick", "onPointerDown", "onMouseDown", "onDoubleClick"];

/** Pointer activation handlers as source text. Focusability (tabIndex, onKeyDown) alone opens nothing. */
function activationHandlers(element: OxcNode, source: string): string[] {
  return ACTIVATION.flatMap((name) => {
    const initializer = jsxAttribute(element, name)?.value as OxcNode | null | undefined;
    return initializer ? [source.slice(initializer.start, initializer.end)] : [];
  });
}

/**
 * A row that performs the button's action: the button has no activation of its own (its click falls through to
 * the row) or the same handler as the row. A row that only stops propagation does not duplicate the button.
 */
function sameActionRow(button: OxcNode, ancestors: readonly OxcNode[], source: string): OxcNode | undefined {
  const own = activationHandlers(button, source);
  for (let i = ancestors.length - 1; i >= 0; i--) {
    const ancestor = ancestors[i]!;
    if (ancestor.type !== "JSXElement") continue;
    const row = activationHandlers(ancestor, source);
    if (row.length > 0 && (own.length === 0 || own.some((handler) => row.includes(handler)))) return ancestor;
  }
  return undefined;
}

function mayHaveRedundantOpen(
  file: string,
  source: string,
  hints: TranslationHints,
  hasEscape: boolean,
  hasTranslationCall: boolean,
): boolean {
  return (
    file.endsWith(".tsx") &&
    REDUNDANT_OPEN_TAG_HINT.test(source) &&
    REDUNDANT_OPEN_ACTIVATION_HINT.test(source) &&
    (REDUNDANT_OPEN_LABEL_HINT.test(source) || (hints.hasOpen && hasTranslationCall) || hasEscape)
  );
}

function checkRedundantOpenNode(
  file: string,
  source: string,
  ast: ParsedOxcFile,
  node: OxcNode,
  ancestors: readonly OxcNode[],
  translations: Map<string, string>,
  findings: Finding[],
): void {
  if (node.type !== "JSXElement") return;
  const opening = node.openingElement as OxcNode;
  if (jsxName(opening.name as OxcNode, source).toLowerCase() !== "button") return;
  const label = visibleText(node, source, translations) || attributeText(node, "aria-label") || "";
  if (!/^open(?:\s|…|$)/i.test(label)) return;
  if (sameActionRow(node, ancestors, source)) {
    findings.push(
      finding(
        "redundant-open",
        file,
        source,
        node.start,
        normalizeCopy(label),
        `redundant Open button inside a clickable row (${normalizeCopy(label)})`,
        ast,
      ),
    );
  }
}

export function findRedundantOpenButtons(
  file: string,
  source: string,
  translations = new Map<string, string>(),
): Finding[] {
  const hints = computeTranslationHints(translations);
  if (
    !mayHaveRedundantOpen(
      file,
      source,
      hints,
      STRING_CHAR_ESCAPE.test(source),
      hints.hasOpen && TRANSLATION_CALL_HINT.test(source),
    )
  ) {
    return [];
  }
  const ast = parseSource(file, source);
  const findings: Finding[] = [];
  walkOxcStack(ast.program as unknown as OxcNode, (node, ancestors) => {
    checkRedundantOpenNode(file, source, ast, node, ancestors, translations, findings);
  });
  return findings;
}

function multiSpace(value: string): boolean {
  return /\S {2,}\S/.test(value.replace(/\u00a0/g, " "));
}

function mayHaveMultiSpace(source: string, hints: TranslationHints, hasTranslationCall: boolean): boolean {
  return MULTI_SPACE_HINT.test(source) || (hints.hasMultiSpace && hasTranslationCall);
}

function checkMultiSpaceCopy(
  file: string,
  source: string,
  ast: ParsedOxcFile,
  node: OxcNode,
  copy: string | undefined,
  findings: Finding[],
): void {
  if (copy && multiSpace(copy)) {
    findings.push(
      finding(
        "multi-space",
        file,
        source,
        nodeStart(node, source),
        normalizeCopy(copy),
        "multiple spaces in inline UI copy",
        ast,
      ),
    );
  }
}

export function findMultiSpace(file: string, source: string, translations = new Map<string, string>()): Finding[] {
  const findings: Finding[] = [];
  if (file.endsWith(".xcstrings")) {
    for (const { value, offset } of collectTranslations(file, source)) {
      if (multiSpace(value))
        findings.push(
          finding("multi-space", file, source, offset, normalizeCopy(value), "multiple spaces in inline UI copy"),
        );
    }
    return findings;
  }
  const hints = computeTranslationHints(translations);
  if (!mayHaveMultiSpace(source, hints, hints.hasMultiSpace && TRANSLATION_CALL_HINT.test(source))) {
    return findings;
  }
  const ast = parseSource(file, source);
  walkOxcStack(ast.program as unknown as OxcNode, (node, ancestors) => {
    checkMultiSpaceCopy(file, source, ast, node, candidateCopy(node, ancestors, source, translations), findings);
  });
  return findings;
}

function mapCallback(node: OxcNode): OxcNode | undefined {
  const callee = unwrapChain(node.callee as OxcNode | undefined);
  if (
    !callee ||
    callee.type !== "MemberExpression" ||
    callee.computed ||
    (callee.property as OxcNode | undefined)?.type !== "Identifier" ||
    (callee.property as OxcNode).name !== "map"
  ) {
    return undefined;
  }
  const callback = (node.arguments as OxcNode[])[0];
  if (!callback || (callback.type !== "ArrowFunctionExpression" && callback.type !== "FunctionExpression")) {
    return undefined;
  }
  const body = callback.body as OxcNode;
  if (body.type !== "BlockStatement") return body;
  for (const statement of (body.body as OxcNode[] | undefined) ?? []) {
    if (statement.type === "ReturnStatement" && statement.argument) return statement.argument as OxcNode;
  }
  return undefined;
}

function mayHaveRepeatedLeading(
  file: string,
  source: string,
  hints: TranslationHints,
  hasEscape: boolean,
  hasTranslationCall: boolean,
): boolean {
  const labelHint = file.endsWith(".tsx") ? TYPE_LABEL_HINT : QUOTED_TYPE_LABEL_HINT;
  return (
    MAP_CALL_HINT.test(source) && (labelHint.test(source) || (hints.hasTypeLabel && hasTranslationCall) || hasEscape)
  );
}

function checkRepeatedLeadingNode(
  file: string,
  source: string,
  ast: ParsedOxcFile,
  node: OxcNode,
  translations: Map<string, string>,
  findings: Finding[],
): void {
  if (node.type !== "CallExpression") return;
  const row = mapCallback(node);
  if (!row) return;
  const text = leadingText(row, source, translations) ?? "";
  const first = /^(\p{L}[\p{L}-]*)\b/u.exec(text)?.[1]?.toLowerCase();
  if (first && TYPE_LABELS.has(first)) {
    findings.push(
      finding(
        "repeated-leading-label",
        file,
        source,
        node.start,
        first,
        `mapped rows repeat the type label “${first}”; use the row icon after the list header names the type`,
        ast,
      ),
    );
  }
}

export function findRepeatedLeadingLabels(
  file: string,
  source: string,
  translations = new Map<string, string>(),
): Finding[] {
  const hints = computeTranslationHints(translations);
  if (
    !mayHaveRepeatedLeading(
      file,
      source,
      hints,
      STRING_CHAR_ESCAPE.test(source),
      hints.hasTypeLabel && TRANSLATION_CALL_HINT.test(source),
    )
  ) {
    return [];
  }
  const ast = parseSource(file, source);
  const findings: Finding[] = [];
  walkOxcStack(ast.program as unknown as OxcNode, (node) => {
    checkRepeatedLeadingNode(file, source, ast, node, translations, findings);
  });
  return findings;
}

function className(element: OxcNode): string {
  return attributeText(element, "className") ?? "";
}

function insideAgentMark(ancestors: readonly OxcNode[], source: string): boolean {
  for (let i = ancestors.length - 1; i >= 0; i--) {
    const ancestor = ancestors[i]!;
    if (ancestor.type !== "JSXElement") continue;
    const opening = ancestor.openingElement as OxcNode;
    if (jsxName(opening.name as OxcNode, source) === "AgentMark") return true;
  }
  return false;
}

function mayHaveHardCodedAgentIcon(file: string, source: string, hasEscape: boolean): boolean {
  return file.endsWith(".tsx") && ICON_TAG_HINT.test(source) && (AGENT_ICON_NAME_HINT.test(source) || hasEscape);
}

function checkHardCodedAgentIconNode(
  file: string,
  source: string,
  ast: ParsedOxcFile,
  node: OxcNode,
  ancestors: readonly OxcNode[],
  findings: Finding[],
): void {
  if (node.type !== "JSXElement") return;
  const opening = node.openingElement as OxcNode;
  if (
    jsxName(opening.name as OxcNode, source) !== "Icon" ||
    !HARNESS_ICON.test(attributeText(node, "name") ?? "") ||
    insideAgentMark(ancestors, source)
  ) {
    return;
  }
  let row: OxcNode | undefined;
  for (let i = ancestors.length - 1; i >= 0; i--) {
    const ancestor = ancestors[i]!;
    if (ancestor.type === "JSXElement" && ROW_CLASS.test(className(ancestor))) {
      row = ancestor;
      break;
    }
  }
  if (row) {
    const icon = attributeText(node, "name") ?? "agent";
    findings.push(
      finding(
        "hard-coded-agent-icon",
        file,
        source,
        node.start,
        `${className(row)}|${icon}`,
        `agent/session row uses ${icon}; render the harness icon component with a stable item colour`,
        ast,
      ),
    );
  }
}

export function findHardCodedAgentIcons(file: string, source: string): Finding[] {
  if (!mayHaveHardCodedAgentIcon(file, source, STRING_CHAR_ESCAPE.test(source))) return [];
  const ast = parseSource(file, source);
  const findings: Finding[] = [];
  walkOxcStack(ast.program as unknown as OxcNode, (node, ancestors) => {
    checkHardCodedAgentIconNode(file, source, ast, node, ancestors, findings);
  });
  return findings;
}

/**
 * Popup and composite-widget roles the owned component layer (src/ui/, on Base UI) provides. Writing
 * one by hand means re-implementing its keyboard, focus and dismissal contract outside ui/.
 */
export const OWNED_ROLES: ReadonlySet<string> = new Set([
  "menu",
  "menuitem",
  "menuitemradio",
  "menuitemcheckbox",
  "listbox",
  "option",
  "dialog",
  "tablist",
  "tab",
]);

/** Files that may set those roles: the component layer itself, tests and gallery scaffolding. */
export function roleExempt(file: string): boolean {
  const rel = relativeFile(file);
  return (
    rel.startsWith("src/ui/") ||
    /(?:^|\/)(?:test|tests|__tests__|gallery)\//.test(rel) ||
    /\.(?:test|gallery|experiment)\.tsx?$/.test(rel)
  );
}

/** Every string a role value can evaluate to: literals and the branches of ?:, && and ||/??. */
function roleLiterals(rawNode: OxcNode, out: string[] = []): string[] {
  const node = unwrapChain(rawNode);
  if (!node) return out;
  if (
    node.type === "ParenthesizedExpression" ||
    node.type === "TSAsExpression" ||
    node.type === "TSSatisfiesExpression"
  ) {
    roleLiterals(node.expression as OxcNode, out);
  } else {
    const str = stringLikeText(node);
    if (str !== undefined) out.push(str);
    else if (node.type === "ConditionalExpression") {
      roleLiterals(node.consequent as OxcNode, out);
      roleLiterals(node.alternate as OxcNode, out);
    } else if (node.type === "LogicalExpression") {
      const op = node.operator as string;
      if (op === "&&") roleLiterals(node.right as OxcNode, out);
      else if (op === "||" || op === "??") {
        roleLiterals(node.left as OxcNode, out);
        roleLiterals(node.right as OxcNode, out);
      }
    }
  }
  return out;
}

/** The nearest named function, method, class or variable around a node: a fingerprint that survives line moves. */
function enclosingName(ancestors: readonly OxcNode[]): string {
  for (let i = ancestors.length - 1; i >= 0; i--) {
    const ancestor = ancestors[i]!;
    if (ancestor.type === "FunctionDeclaration" || ancestor.type === "ClassDeclaration") {
      const id = ancestor.id as OxcNode | null | undefined;
      if (id?.type === "Identifier") return id.name as string;
    } else if (ancestor.type === "VariableDeclarator") {
      const id = ancestor.id as OxcNode | undefined;
      if (id?.type === "Identifier") return id.name as string;
    } else if (ancestor.type === "MethodDefinition") {
      const name = propertyName(ancestor);
      if (name) return name;
    } else if (ancestor.type === "Property" && ancestor.kind === "init" && !ancestor.shorthand) {
      const name = propertyName(ancestor);
      if (!name) continue;
      // A `role:` property names itself; look past it for the owner.
      if (!ancestor.method && name === "role") continue;
      return name;
    }
  }
  return "<module>";
}

/**
 * Hand-set popup and composite roles in TSX outside src/ui/: a JSX `role="menu"` (or a conditional
 * that can produce one) and a `role: "option"` property in a props object built for a spread.
 * Fingerprint: `<role>|<tag or props>|<enclosing name>`.
 */
const OWNED_ROLE_HINT = new RegExp(`\\b(?:${[...OWNED_ROLES].join("|")})\\b`);

function mayHaveHandSetRole(file: string, source: string, hasEscape: boolean): boolean {
  return (
    file.endsWith(".tsx") &&
    !roleExempt(file) &&
    (ROLE_NAME_HINT.test(source) || hasEscape) &&
    (OWNED_ROLE_HINT.test(source) || hasEscape)
  );
}

function checkHandSetRoleNode(
  file: string,
  source: string,
  ast: ParsedOxcFile,
  node: OxcNode,
  ancestors: readonly OxcNode[],
  findings: Finding[],
): void {
  let value: OxcNode | undefined;
  let host: string | undefined;
  if (
    node.type === "JSXAttribute" &&
    (node.name as OxcNode | undefined)?.type === "JSXIdentifier" &&
    (node.name as OxcNode).name === "role" &&
    node.value
  ) {
    const rawVal = node.value as OxcNode;
    const candidate = rawVal.type === "JSXExpressionContainer" ? (rawVal.expression as OxcNode | undefined) : rawVal;
    if (candidate && candidate.type !== "JSXEmptyExpression") {
      value = candidate;
      const opening = ancestors[ancestors.length - 1];
      if (opening?.type === "JSXOpeningElement") {
        host = jsxName(opening.name as OxcNode, source);
      }
    }
  } else if (
    node.type === "Property" &&
    node.kind === "init" &&
    !node.shorthand &&
    !node.method &&
    propertyName(node) === "role"
  ) {
    value = node.value as OxcNode;
    host = "props";
  }
  if (!value || !host) return;
  for (const role of new Set(roleLiterals(value))) {
    if (!OWNED_ROLES.has(role)) continue;
    findings.push(
      finding(
        "hand-set-role",
        file,
        source,
        node.start,
        `${role}|${host}|${enclosingName(ancestors)}`,
        `hand-set role="${role}" outside src/ui/; use the ui/ component (Menu, Select, Listbox, Combobox, Dialog, Tabs) that owns its keyboard and focus contract`,
        ast,
      ),
    );
  }
}

export function findHandSetRoles(file: string, source: string): Finding[] {
  if (!mayHaveHandSetRole(file, source, STRING_CHAR_ESCAPE.test(source))) return [];
  const ast = parseSource(file, source);
  const findings: Finding[] = [];
  walkOxcStack(ast.program as unknown as OxcNode, (node, ancestors) => {
    checkHandSetRoleNode(file, source, ast, node, ancestors, findings);
  });
  return findings;
}

function cssRowGroups(file: string, source: string): Finding[] {
  const groups = new Map<string, Array<{ weight: string; offset: number }>>();
  const block = /([^{}]+)\{([^{}]*)\}/g;
  for (const match of source.matchAll(block)) {
    const body = match[2] ?? "";
    const weight = /(?:^|;)\s*font-weight\s*:\s*([^;}]*)/i.exec(body)?.[1]?.trim();
    if (!weight || /^(?:inherit|normal)$/i.test(weight)) continue;
    const classes = [...(match[1] ?? "").matchAll(/\.([A-Za-z_][\w-]*)/g)].map((item) => item[1]!);
    const candidates = classes
      .map((name) => (name.includes("__") ? name.split("__", 1)[0]! : ROW_CLASS.test(name) ? name : undefined))
      .filter((name): name is string => Boolean(name));
    for (const group of new Set(candidates)) {
      const list = groups.get(group) ?? [];
      list.push({ weight, offset: (match.index ?? 0) + match[0].indexOf("font-weight") });
      groups.set(group, list);
    }
  }
  const findings: Finding[] = [];
  for (const [group, entries] of groups) {
    const weights = [...new Set(entries.map((entry) => entry.weight))];
    if (weights.length < 2) continue;
    findings.push(
      finding(
        "mixed-row-weight",
        file,
        source,
        Math.min(...entries.map((entry) => entry.offset)),
        `${group}|${weights.sort().join(",")}`,
        `row kind ${group} declares mixed font weights (${weights.join(", ")})`,
      ),
    );
  }
  return findings;
}

export function findMixedRowWeights(file: string, source: string): Finding[] {
  return file.endsWith(".css") ? cssRowGroups(file, source) : [];
}

function scanFileWithHints(
  file: string,
  source: string,
  translations: Map<string, string>,
  hints: TranslationHints,
): Finding[] {
  if (file.endsWith(".css")) return findMixedRowWeights(file, source);
  if (file.endsWith(".xcstrings")) {
    const narration: Finding[] = [];
    const spaces: Finding[] = [];
    for (const { value, offset } of collectTranslations(file, source)) {
      const match = NARRATION_PATTERNS.find(([pattern]) => pattern.test(value));
      if (match) {
        narration.push(finding("narration", file, source, offset, normalizeCopy(value), `narration: ${match[1]}`));
      }
      if (multiSpace(value)) {
        spaces.push(
          finding("multi-space", file, source, offset, normalizeCopy(value), "multiple spaces in inline UI copy"),
        );
      }
    }
    return [...narration, ...spaces];
  }
  const hasEscape = STRING_CHAR_ESCAPE.test(source);
  const hasTranslationCall =
    (hints.hasNarration || hints.hasOpen || hints.hasMultiSpace || hints.hasTypeLabel) &&
    TRANSLATION_CALL_HINT.test(source);
  const runNarration = mayHaveNarration(source, hints, hasEscape, hasTranslationCall);
  const runRedundantOpen = mayHaveRedundantOpen(file, source, hints, hasEscape, hasTranslationCall);
  const runMultiSpace = mayHaveMultiSpace(source, hints, hasTranslationCall);
  const runRepeatedLeading = mayHaveRepeatedLeading(file, source, hints, hasEscape, hasTranslationCall);
  const runHardCodedAgentIcons = mayHaveHardCodedAgentIcon(file, source, hasEscape);
  const runHandSetRoles = mayHaveHandSetRole(file, source, hasEscape);
  if (
    !runNarration &&
    !runRedundantOpen &&
    !runMultiSpace &&
    !runRepeatedLeading &&
    !runHardCodedAgentIcons &&
    !runHandSetRoles
  ) {
    return [];
  }
  const ast = parseSource(file, source);
  const narration: Finding[] = [];
  const redundantOpen: Finding[] = [];
  const spaces: Finding[] = [];
  const repeatedLeading: Finding[] = [];
  const hardCodedAgentIcons: Finding[] = [];
  const handSetRoles: Finding[] = [];
  const needCopy = runNarration || runMultiSpace;
  walkOxcStack(ast.program as unknown as OxcNode, (node, ancestors) => {
    if (needCopy) {
      const copy = candidateCopy(node, ancestors, source, translations);
      if (runNarration) checkNarrationCopy(file, source, ast, node, copy, narration);
      if (runMultiSpace) checkMultiSpaceCopy(file, source, ast, node, copy, spaces);
    }
    if (runRedundantOpen) checkRedundantOpenNode(file, source, ast, node, ancestors, translations, redundantOpen);
    if (runRepeatedLeading) checkRepeatedLeadingNode(file, source, ast, node, translations, repeatedLeading);
    if (runHardCodedAgentIcons) checkHardCodedAgentIconNode(file, source, ast, node, ancestors, hardCodedAgentIcons);
    if (runHandSetRoles) checkHandSetRoleNode(file, source, ast, node, ancestors, handSetRoles);
  });
  return [...narration, ...redundantOpen, ...spaces, ...repeatedLeading, ...hardCodedAgentIcons, ...handSetRoles];
}

export function scanFile(file: string, source: string, translations: Map<string, string>): Finding[] {
  return scanFileWithHints(file, source, translations, computeTranslationHints(translations));
}

export function loadAllowlist(file = ALLOWLIST): AllowlistEntry[] {
  if (!existsSync(file)) return [];
  return readFileSync(file, "utf8")
    .split("\n")
    .filter((line) => line.trim())
    .map((line) => JSON.parse(line) as AllowlistEntry);
}

function allowlistKey(entry: Pick<AllowlistEntry, "rule" | "file" | "fingerprint">): string {
  return `${entry.rule}\0${entry.file}\0${entry.fingerprint}`;
}

export interface ScanResult {
  findings: Finding[];
  newFindings: Finding[];
  staleAllowlist: AllowlistEntry[];
}

export function scanTree(root = SOURCE_ROOT, allowlist = loadAllowlist()): ScanResult {
  const files = sourceFiles(root);
  const translations = new Map<string, string>();
  const xcstringsCache = new Map<string, string>();
  for (const file of files) {
    if (!file.endsWith(".xcstrings")) continue;
    const text = readFileSync(file, "utf8");
    xcstringsCache.set(file, text);
    for (const [key, value] of translationMap(file, text)) translations.set(key, value);
  }
  const hints = computeTranslationHints(translations);
  const findings = files.flatMap((file) => {
    const source = xcstringsCache.get(file) ?? readFileSync(file, "utf8");
    return scanFileWithHints(file, source, translations, hints);
  });
  return classifyFindings(findings, allowlist);
}

/** Each allowlist entry excuses one finding: a second finding with the same rule, file and
 * fingerprint is new, and an entry no finding used is stale. */
export function classifyFindings(findings: Finding[], allowlist: AllowlistEntry[]): ScanResult {
  const remaining = new Map<string, number>();
  for (const entry of allowlist) remaining.set(allowlistKey(entry), (remaining.get(allowlistKey(entry)) ?? 0) + 1);
  const newFindings = findings.filter((item) => {
    const key = allowlistKey(item);
    const left = remaining.get(key) ?? 0;
    if (left === 0) return true;
    remaining.set(key, left - 1);
    return false;
  });
  const staleAllowlist = allowlist.filter((entry) => {
    const key = allowlistKey(entry);
    const left = remaining.get(key) ?? 0;
    if (left === 0) return false;
    remaining.set(key, left - 1);
    return true;
  });
  return { findings, newFindings, staleAllowlist };
}

/** Exit code for a scan: 1 when a FAILING_RULES finding is new or one of its allowlist entries is stale. */
export function failureCount(result: ScanResult): number {
  return (
    result.newFindings.filter((item) => FAILING_RULES.has(item.rule)).length +
    result.staleAllowlist.filter((entry) => FAILING_RULES.has(entry.rule)).length
  );
}

/** The allowlist with every stale entry removed. It never adds an entry, so it only shrinks. */
export function shrinkAllowlist(allowlist: AllowlistEntry[], stale: AllowlistEntry[]): AllowlistEntry[] {
  const drop = new Map<string, number>();
  for (const entry of stale) drop.set(allowlistKey(entry), (drop.get(allowlistKey(entry)) ?? 0) + 1);
  return allowlist.filter((entry) => {
    const key = allowlistKey(entry);
    const left = drop.get(key) ?? 0;
    if (left === 0) return true;
    drop.set(key, left - 1);
    return false;
  });
}

const WORKER_TAG = "check-ui-review";
const GLOBAL_INPUTS = [
  "webviews/scripts/check-ui-review.ts",
  "webviews/scripts/ui-review-allowlist.jsonl",
  "webviews/scripts/oxcAst.ts",
  "webviews/package.json",
  "webviews/bun.lock",
];

export interface UiReviewScope {
  existingFiles: string[];
  allowlistFiles: Set<string>;
}

function isUiReviewTarget(relFromWebviews: string): boolean {
  if (!relFromWebviews.startsWith("src/")) return false;
  if (EXCLUDED.test(relFromWebviews)) return false;
  return SOURCE_EXTENSIONS.has(extname(relFromWebviews));
}

/**
 * Under `CMUX_WEB_LINT_CHANGED_FILES`, return the changed `src/` targets to scan and the set of
 * `webviews/`-relative paths whose allowlist entries must be checked, or `null` for a full scan.
 *
 * Falls back to a full scan if any global input changed, if any `.xcstrings` file under `webviews/src/`
 * changed (translations affect copy rules across untouched `.ts`/`.tsx` callers), or if any changed
 * path under `webviews/` is a non-regular file or unreadable.
 */
export function changedUiReviewScope(listPath: string | undefined): UiReviewScope | null {
  const states = changedWebviewsFileStates(listPath, GLOBAL_INPUTS);
  if (states === null) return null;
  if (states.repoPaths.some((rel) => rel.startsWith("webviews/src/") && rel.endsWith(".xcstrings"))) {
    return null;
  }
  const existingRel = states.existing.filter(isUiReviewTarget);
  const missingRel = states.missing.filter(isUiReviewTarget);
  return {
    existingFiles: existingRel.map((rel) => join(WEBVIEWS, rel)),
    allowlistFiles: new Set([...existingRel, ...missingRel]),
  };
}

function xcstringsFiles(dir: string, out: string[] = []): string[] {
  for (const entry of readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) {
      if (entry.name !== "node_modules" && entry.name !== "generated") xcstringsFiles(full, out);
      continue;
    }
    if (entry.name.endsWith(".xcstrings") && !EXCLUDED.test(full)) out.push(full);
  }
  return out;
}

function scanUiReviewBatch(
  batch: readonly IndexedItem<string>[],
  translations: Map<string, string>,
  hints: TranslationHints,
): Array<[number, Finding[]]> {
  const out: Array<[number, Finding[]]> = [];
  for (const { index, item: file } of batch) {
    const findings = scanFileWithHints(file, readFileSync(file, "utf8"), translations, hints);
    if (findings.length) out.push([index, findings]);
  }
  return out;
}

export async function scanTreeAsync(root = SOURCE_ROOT, allowlist = loadAllowlist()): Promise<ScanResult> {
  const files = sourceFiles(root);
  const translations = new Map<string, string>();
  const xcstringsFindings = new Map<number, Finding[]>();
  const nonXcstrings: IndexedItem<string>[] = [];
  for (let i = 0; i < files.length; i++) {
    const file = files[i]!;
    if (!file.endsWith(".xcstrings")) {
      nonXcstrings.push({ index: i, item: file });
      continue;
    }
    const text = readFileSync(file, "utf8");
    for (const [key, value] of translationMap(file, text)) translations.set(key, value);
    // Collect xcstrings findings after full map is loaded? xcstrings scanFileWithHints does not use translations.
    const f = scanFileWithHints(file, text, translations, {
      hasNarration: false,
      hasOpen: false,
      hasMultiSpace: false,
      hasTypeLabel: false,
    });
    if (f.length) xcstringsFindings.set(i, f);
  }
  const hints = computeTranslationHints(translations);
  const workerEntries = await runOxcWorkers({
    scriptUrl: import.meta.url,
    tag: WORKER_TAG,
    items: nonXcstrings.map((entry) => entry.item),
    extra: { translationsEntries: [...translations.entries()], hints },
    runInline: (batch) => scanUiReviewBatch(batch, translations, hints),
    merge: (parts) => parts.flat(),
  });
  // Map worker indices (relative to nonXcstrings) back to original `files` order.
  const allIndexed: Array<[number, Finding[]]> = [...xcstringsFindings.entries()];
  for (const [subIndex, findings] of workerEntries) {
    allIndexed.push([nonXcstrings[subIndex]!.index, findings]);
  }
  allIndexed.sort((a, b) => a[0] - b[0]);
  const findings = allIndexed.flatMap(([, items]) => items);
  return classifyFindings(findings, allowlist);
}

export async function scanScopedAsync(
  scope: UiReviewScope,
  allowlist = loadAllowlist(),
  root = SOURCE_ROOT,
): Promise<ScanResult> {
  // Always keep allowlist rows whose target file is gone on disk (even if the caller omitted
  // deleted paths via `--diff-filter=ACMRT`), so deleting a file with a failing allowlist row
  // still fails cleanly without scanning untouched files.
  const scopedAllowlist = allowlist.filter(
    (entry) => scope.allowlistFiles.has(entry.file) || !existsSync(join(WEBVIEWS, entry.file)),
  );
  if (scope.existingFiles.length === 0) {
    return classifyFindings([], scopedAllowlist);
  }
  const translations = new Map<string, string>();
  if (scope.existingFiles.some((file) => file.endsWith(".ts") || file.endsWith(".tsx"))) {
    for (const file of xcstringsFiles(root)) {
      const text = readFileSync(file, "utf8");
      for (const [key, value] of translationMap(file, text)) translations.set(key, value);
    }
  }
  const hints = computeTranslationHints(translations);
  const workerEntries = await runOxcWorkers({
    scriptUrl: import.meta.url,
    tag: WORKER_TAG,
    items: scope.existingFiles,
    extra: { translationsEntries: [...translations.entries()], hints },
    runInline: (batch) => scanUiReviewBatch(batch, translations, hints),
    merge: (parts) => parts.flat(),
  });
  workerEntries.sort((a, b) => a[0] - b[0]);
  const findings = workerEntries.flatMap(([, items]) => items);
  return classifyFindings(findings, scopedAllowlist);
}

async function main(): Promise<void> {
  const allowlist = loadAllowlist();
  const shrinkMode = process.argv.includes("--shrink-allowlist");
  const scoped = shrinkMode ? null : changedUiReviewScope(process.env.CMUX_WEB_LINT_CHANGED_FILES);
  const result =
    scoped !== null
      ? await scanScopedAsync(scoped, allowlist, SOURCE_ROOT)
      : await scanTreeAsync(SOURCE_ROOT, allowlist);
  if (shrinkMode) {
    const kept = shrinkAllowlist(allowlist, result.staleAllowlist);
    writeFileSync(ALLOWLIST, kept.map((entry) => JSON.stringify(entry)).join("\n") + (kept.length ? "\n" : ""));
    console.log(
      `ui-review: allowlist ${allowlist.length} -> ${kept.length} entries (removed ${result.staleAllowlist.length} stale)`,
    );
    return;
  }
  for (const item of result.newFindings) {
    const level = FAILING_RULES.has(item.rule) ? "error" : "warning";
    console.warn(
      `::${level} file=webviews/${item.file},line=${item.line},title=UI review ${item.rule}::${item.message}`,
    );
  }
  for (const item of result.staleAllowlist) {
    const level = FAILING_RULES.has(item.rule) ? "error" : "warning";
    console.warn(
      `::${level} file=webviews/${item.file},title=stale UI review allowlist entry::${item.rule}: ${item.fingerprint}; run bun scripts/check-ui-review.ts --shrink-allowlist`,
    );
  }
  const counts = new Map<Rule, number>();
  for (const item of result.findings) counts.set(item.rule, (counts.get(item.rule) ?? 0) + 1);
  if (scoped !== null) {
    console.log(
      `ui-review: scanned ${result.findings.length} finding(s) (scoped: ${scoped.existingFiles.length} file(s)); ${result.newFindings.length} new; ${result.staleAllowlist.length} stale baseline`,
    );
  } else {
    console.log(
      `ui-review: scanned ${result.findings.length} finding(s); ${result.newFindings.length} new; ${result.staleAllowlist.length} stale baseline`,
    );
  }
  for (const [rule, count] of counts) console.log(`  ${rule}: ${count}`);
  // Copy and row rules warn and never fail. FAILING_RULES fail on a new finding or a stale entry;
  // an exception from scanTree() is a broken checker and fails too.
  const failures = failureCount(result);
  if (failures) {
    console.error(
      `ui-review: ${failures} failing finding(s) in ${[...FAILING_RULES].join(", ")}. Use the src/ui/ component, or drop fixed entries with --shrink-allowlist.`,
    );
    process.exitCode = 1;
  }
}

if (
  !isMainThread &&
  parentPort &&
  workerData &&
  typeof workerData === "object" &&
  (workerData as { __oxcWorker?: string }).__oxcWorker === WORKER_TAG
) {
  const { items, translationsEntries, hints } = workerData as {
    items: IndexedItem<string>[];
    translationsEntries: Array<[string, string]>;
    hints: TranslationHints;
  };
  const translations = new Map<string, string>(translationsEntries);
  parentPort.postMessage(scanUiReviewBatch(items, translations, hints));
} else if (import.meta.main) {
  await main();
}
