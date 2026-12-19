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
import { dirname, join, relative } from "node:path";
import { fileURLToPath } from "node:url";
import * as ts from "typescript";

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

function sourceKind(file: string): ts.ScriptKind {
  return file.endsWith(".tsx") ? ts.ScriptKind.TSX : ts.ScriptKind.TS;
}

function parseSource(file: string, text: string): ts.SourceFile {
  return ts.createSourceFile(file, text, ts.ScriptTarget.Latest, true, sourceKind(file));
}

function propertyName(node: ts.PropertyName | undefined): string | undefined {
  if (!node) return undefined;
  if (ts.isIdentifier(node) || ts.isStringLiteral(node)) return node.text;
  return undefined;
}

function jsxName(node: ts.JsxTagNameExpression): string {
  return ts.isIdentifier(node) ? node.text : node.getText();
}

function openingElement(element: ts.JsxElement | ts.JsxSelfClosingElement): ts.JsxOpeningLikeElement {
  return ts.isJsxElement(element) ? element.openingElement : element;
}

function jsxAttribute(element: ts.JsxElement | ts.JsxSelfClosingElement, name: string): ts.JsxAttribute | undefined {
  const props = openingElement(element).attributes.properties;
  return props.find(
    (prop): prop is ts.JsxAttribute => ts.isJsxAttribute(prop) && ts.isIdentifier(prop.name) && prop.name.text === name,
  );
}

function attributeText(element: ts.JsxElement | ts.JsxSelfClosingElement, name: string): string | undefined {
  const attr = jsxAttribute(element, name);
  if (!attr?.initializer) return undefined;
  if (ts.isStringLiteral(attr.initializer)) return attr.initializer.text;
  if (ts.isJsxExpression(attr.initializer) && attr.initializer.expression) {
    const expression = attr.initializer.expression;
    if (ts.isStringLiteral(expression) || ts.isNoSubstitutionTemplateLiteral(expression)) return expression.text;
  }
  return undefined;
}

function ancestors(node: ts.Node): ts.Node[] {
  const result: ts.Node[] = [];
  for (let parent = node.parent; parent; parent = parent.parent) result.push(parent);
  return result;
}

/** Attributes whose value a person reads or hears; className, type, name and the like are not copy. */
const COPY_ATTRIBUTE = /^(?:title|placeholder|alt|label|aria-label|aria-description|aria-valuetext|aria-placeholder)$/i;

function isUiLiteral(node: ts.StringLiteral | ts.NoSubstitutionTemplateLiteral): boolean {
  const parent = node.parent;
  if (ts.isPropertyAssignment(parent)) {
    const name = propertyName(parent.name);
    return Boolean(name && /^(?:label|title|text|description|placeholder|ariaLabel|aria-label|alt)$/i.test(name));
  }
  // A literal reaches the screen only through ?:, && and ||/?? into a JSX child or a copy attribute; a comparison
  // operand (`message === "Read after this turn"`) or another call's argument never renders.
  let current: ts.Node = node;
  while (ts.isParenthesizedExpression(current.parent) || isRenderedBranch(current)) current = current.parent;
  const slot = current.parent;
  const host = ts.isJsxExpression(slot) ? slot.parent : slot;
  if (ts.isJsxAttribute(host)) return ts.isIdentifier(host.name) && COPY_ATTRIBUTE.test(host.name.text);
  return ts.isJsxExpression(slot) && (ts.isJsxElement(host) || ts.isJsxFragment(host));
}

function isRenderedBranch(node: ts.Node): boolean {
  const parent = node.parent;
  if (ts.isConditionalExpression(parent)) return node !== parent.condition;
  if (!ts.isBinaryExpression(parent)) return false;
  const operator = parent.operatorToken.kind;
  return (
    operator === ts.SyntaxKind.BarBarToken ||
    operator === ts.SyntaxKind.QuestionQuestionToken ||
    (operator === ts.SyntaxKind.AmpersandAmpersandToken && node === parent.right)
  );
}

function normalizeCopy(value: string): string {
  return value.replace(/\s+/g, " ").trim();
}

function candidateCopy(node: ts.Node, translations: Map<string, string>): string | undefined {
  if (ts.isJsxText(node)) return node.getText();
  if (!(ts.isStringLiteral(node) || ts.isNoSubstitutionTemplateLiteral(node))) return undefined;
  const call = node.parent;
  if (
    ts.isCallExpression(call) &&
    call.arguments[0] === node &&
    ts.isIdentifier(call.expression) &&
    /^(?:t|translate|i18n)$/i.test(call.expression.text)
  ) {
    return translations.get(node.text);
  }
  if (isUiLiteral(node)) return node.text;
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
): Finding {
  return { rule, file: relativeFile(file), line: lineAt(source, offset), fingerprint, message };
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
  ast: ts.SourceFile,
  node: ts.Node,
  copy: string | undefined,
  findings: Finding[],
): void {
  if (!copy) return;
  const match = NARRATION_PATTERNS.find(([pattern]) => pattern.test(copy));
  if (match) {
    findings.push(
      finding("narration", file, source, node.getStart(ast), normalizeCopy(copy), `narration: ${match[1]}`),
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
  const visit = (node: ts.Node) => {
    checkNarrationCopy(file, source, ast, node, candidateCopy(node, translations), findings);
    ts.forEachChild(node, visit);
  };
  visit(ast);
  return findings;
}

function translatedCall(node: ts.Expression, translations: Map<string, string>): string | undefined {
  if (!ts.isCallExpression(node) || !ts.isIdentifier(node.expression)) return undefined;
  if (!/^(?:t|translate|i18n)$/i.test(node.expression.text)) return undefined;
  const key = node.arguments[0];
  return key && (ts.isStringLiteral(key) || ts.isNoSubstitutionTemplateLiteral(key))
    ? translations.get(key.text)
    : undefined;
}

/** Rendered copy in order; null marks content the source cannot prove (`{item.name}`, a component's output). */
type CopyChunk = string | null;

/**
 * The copy an expression child renders. Only values JSX would print count: literals, t() calls, nested JSX and
 * the branches of ?:, && and ||/??. A comparison operand (`kind === "agent"`) or another call's argument is not copy.
 */
function renderedCopy(node: ts.Expression, translations: Map<string, string>, chunks: CopyChunk[]): void {
  if (ts.isParenthesizedExpression(node)) renderedCopy(node.expression, translations, chunks);
  else if (ts.isStringLiteral(node) || ts.isNoSubstitutionTemplateLiteral(node) || ts.isNumericLiteral(node))
    chunks.push(node.text);
  else if (ts.isTemplateExpression(node)) chunks.push(node.head.text, null);
  else if (ts.isConditionalExpression(node)) {
    renderedCopy(node.whenTrue, translations, chunks);
    renderedCopy(node.whenFalse, translations, chunks);
  } else if (ts.isBinaryExpression(node)) {
    const operator = node.operatorToken.kind;
    if (operator === ts.SyntaxKind.AmpersandAmpersandToken) renderedCopy(node.right, translations, chunks);
    else if (operator === ts.SyntaxKind.BarBarToken || operator === ts.SyntaxKind.QuestionQuestionToken) {
      renderedCopy(node.left, translations, chunks);
      renderedCopy(node.right, translations, chunks);
    } else chunks.push(null);
  } else if (ts.isJsxElement(node) || ts.isJsxSelfClosingElement(node) || ts.isJsxFragment(node)) {
    jsxChildrenCopy(node, translations, chunks);
  } else if (
    node.kind === ts.SyntaxKind.NullKeyword ||
    node.kind === ts.SyntaxKind.TrueKeyword ||
    node.kind === ts.SyntaxKind.FalseKeyword ||
    (ts.isIdentifier(node) && node.text === "undefined")
  ) {
    // Renders nothing.
  } else chunks.push(translatedCall(node, translations) ?? null);
}

function jsxChildrenCopy(
  node: ts.JsxElement | ts.JsxSelfClosingElement | ts.JsxFragment,
  translations: Map<string, string>,
  chunks: CopyChunk[],
): void {
  if (ts.isJsxSelfClosingElement(node)) {
    // An intrinsic like <img /> renders no copy; a component's output is unknown here.
    if (/^[A-Z]/.test(jsxName(node.tagName))) chunks.push(null);
    return;
  }
  for (const child of node.children) {
    if (ts.isJsxText(child)) chunks.push(child.getText());
    else if (ts.isJsxExpression(child) && child.expression) renderedCopy(child.expression, translations, chunks);
    else if (ts.isJsxElement(child) || ts.isJsxSelfClosingElement(child) || ts.isJsxFragment(child))
      jsxChildrenCopy(child, translations, chunks);
  }
}

function copyChunks(node: ts.Node, translations: Map<string, string>): CopyChunk[] {
  const chunks: CopyChunk[] = [];
  if (ts.isExpression(node)) renderedCopy(node, translations, chunks);
  return chunks;
}

/** The copy a node renders: its JSX children's text, never its attributes (type, className, name). */
function visibleText(node: ts.Node, translations: Map<string, string>): string {
  return normalizeCopy(
    copyChunks(node, translations)
      .filter((chunk) => chunk !== null)
      .join(" "),
  );
}

/** The copy a node certainly starts with, or undefined when unknown content may come first. */
function leadingText(node: ts.Node, translations: Map<string, string>): string | undefined {
  const first = copyChunks(node, translations).find((chunk) => chunk === null || chunk.trim());
  return first === null || first === undefined ? undefined : normalizeCopy(first);
}

const ACTIVATION = ["onClick", "onPointerDown", "onMouseDown", "onDoubleClick"];

/** Pointer activation handlers as source text. Focusability (tabIndex, onKeyDown) alone opens nothing. */
function activationHandlers(element: ts.JsxElement | ts.JsxSelfClosingElement): string[] {
  return ACTIVATION.flatMap((name) => {
    const initializer = jsxAttribute(element, name)?.initializer;
    return initializer ? [initializer.getText()] : [];
  });
}

/**
 * A row that performs the button's action: the button has no activation of its own (its click falls through to
 * the row) or the same handler as the row. A row that only stops propagation does not duplicate the button.
 */
function sameActionRow(
  button: ts.JsxElement | ts.JsxSelfClosingElement,
): ts.JsxElement | ts.JsxSelfClosingElement | undefined {
  const own = activationHandlers(button);
  return ancestors(button).find((ancestor): ancestor is ts.JsxElement | ts.JsxSelfClosingElement => {
    if (!ts.isJsxElement(ancestor) && !ts.isJsxSelfClosingElement(ancestor)) return false;
    const row = activationHandlers(ancestor);
    return row.length > 0 && (own.length === 0 || own.some((handler) => row.includes(handler)));
  });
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
  ast: ts.SourceFile,
  node: ts.Node,
  translations: Map<string, string>,
  findings: Finding[],
): void {
  if (!ts.isJsxElement(node) && !ts.isJsxSelfClosingElement(node)) return;
  if (jsxName(openingElement(node).tagName).toLowerCase() !== "button") return;
  const label = visibleText(node, translations) || attributeText(node, "aria-label") || "";
  if (!/^open(?:\s|…|$)/i.test(label)) return;
  if (sameActionRow(node)) {
    findings.push(
      finding(
        "redundant-open",
        file,
        source,
        node.getStart(ast),
        normalizeCopy(label),
        `redundant Open button inside a clickable row (${normalizeCopy(label)})`,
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
  const visit = (node: ts.Node) => {
    checkRedundantOpenNode(file, source, ast, node, translations, findings);
    ts.forEachChild(node, visit);
  };
  visit(ast);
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
  ast: ts.SourceFile,
  node: ts.Node,
  copy: string | undefined,
  findings: Finding[],
): void {
  if (copy && multiSpace(copy)) {
    findings.push(
      finding(
        "multi-space",
        file,
        source,
        node.getStart(ast),
        normalizeCopy(copy),
        "multiple spaces in inline UI copy",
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
  const visit = (node: ts.Node) => {
    checkMultiSpaceCopy(file, source, ast, node, candidateCopy(node, translations), findings);
    ts.forEachChild(node, visit);
  };
  visit(ast);
  return findings;
}

function mapCallback(node: ts.CallExpression): ts.Node | undefined {
  if (!ts.isPropertyAccessExpression(node.expression) || node.expression.name.text !== "map") return undefined;
  const callback = node.arguments[0];
  if (!callback || (!ts.isArrowFunction(callback) && !ts.isFunctionExpression(callback))) return undefined;
  if (!ts.isBlock(callback.body)) return callback.body;
  for (const statement of callback.body.statements) {
    if (ts.isReturnStatement(statement) && statement.expression) return statement.expression;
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
  ast: ts.SourceFile,
  node: ts.Node,
  translations: Map<string, string>,
  findings: Finding[],
): void {
  if (!ts.isCallExpression(node)) return;
  const row = mapCallback(node);
  if (!row) return;
  const text = leadingText(row, translations) ?? "";
  const first = /^(\p{L}[\p{L}-]*)\b/u.exec(text)?.[1]?.toLowerCase();
  if (first && TYPE_LABELS.has(first)) {
    findings.push(
      finding(
        "repeated-leading-label",
        file,
        source,
        node.getStart(ast),
        first,
        `mapped rows repeat the type label “${first}”; use the row icon after the list header names the type`,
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
  const visit = (node: ts.Node) => {
    checkRepeatedLeadingNode(file, source, ast, node, translations, findings);
    ts.forEachChild(node, visit);
  };
  visit(ast);
  return findings;
}

function className(element: ts.JsxElement | ts.JsxSelfClosingElement): string {
  return attributeText(element, "className") ?? "";
}

function insideAgentMark(node: ts.Node): boolean {
  return ancestors(node).some((ancestor) => {
    if (!ts.isJsxElement(ancestor) && !ts.isJsxSelfClosingElement(ancestor)) return false;
    return jsxName(openingElement(ancestor).tagName) === "AgentMark";
  });
}

function mayHaveHardCodedAgentIcon(file: string, source: string, hasEscape: boolean): boolean {
  return file.endsWith(".tsx") && ICON_TAG_HINT.test(source) && (AGENT_ICON_NAME_HINT.test(source) || hasEscape);
}

function checkHardCodedAgentIconNode(
  file: string,
  source: string,
  ast: ts.SourceFile,
  node: ts.Node,
  findings: Finding[],
): void {
  if (!ts.isJsxElement(node) && !ts.isJsxSelfClosingElement(node)) return;
  if (
    jsxName(openingElement(node).tagName) !== "Icon" ||
    !HARNESS_ICON.test(attributeText(node, "name") ?? "") ||
    insideAgentMark(node)
  ) {
    return;
  }
  const row = ancestors(node).find(
    (ancestor): ancestor is ts.JsxElement | ts.JsxSelfClosingElement =>
      (ts.isJsxElement(ancestor) || ts.isJsxSelfClosingElement(ancestor)) && ROW_CLASS.test(className(ancestor)),
  );
  if (row) {
    const icon = attributeText(node, "name") ?? "agent";
    findings.push(
      finding(
        "hard-coded-agent-icon",
        file,
        source,
        node.getStart(ast),
        `${className(row)}|${icon}`,
        `agent/session row uses ${icon}; render the harness icon component with a stable item colour`,
      ),
    );
  }
}

export function findHardCodedAgentIcons(file: string, source: string): Finding[] {
  if (!mayHaveHardCodedAgentIcon(file, source, STRING_CHAR_ESCAPE.test(source))) return [];
  const ast = parseSource(file, source);
  const findings: Finding[] = [];
  const visit = (node: ts.Node) => {
    checkHardCodedAgentIconNode(file, source, ast, node, findings);
    ts.forEachChild(node, visit);
  };
  visit(ast);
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
function roleLiterals(node: ts.Expression, out: string[] = []): string[] {
  if (ts.isParenthesizedExpression(node) || ts.isAsExpression(node) || ts.isSatisfiesExpression(node))
    roleLiterals(node.expression, out);
  else if (ts.isStringLiteral(node) || ts.isNoSubstitutionTemplateLiteral(node)) out.push(node.text);
  else if (ts.isConditionalExpression(node)) {
    roleLiterals(node.whenTrue, out);
    roleLiterals(node.whenFalse, out);
  } else if (ts.isBinaryExpression(node)) {
    const operator = node.operatorToken.kind;
    if (operator === ts.SyntaxKind.AmpersandAmpersandToken) roleLiterals(node.right, out);
    else if (operator === ts.SyntaxKind.BarBarToken || operator === ts.SyntaxKind.QuestionQuestionToken) {
      roleLiterals(node.left, out);
      roleLiterals(node.right, out);
    }
  }
  return out;
}

/** The nearest named function, method, class or variable around a node: a fingerprint that survives line moves. */
function enclosingName(node: ts.Node): string {
  for (const ancestor of ancestors(node)) {
    if (
      (ts.isFunctionDeclaration(ancestor) ||
        ts.isClassDeclaration(ancestor) ||
        ts.isMethodDeclaration(ancestor) ||
        ts.isVariableDeclaration(ancestor) ||
        ts.isPropertyAssignment(ancestor)) &&
      ancestor.name &&
      (ts.isIdentifier(ancestor.name) || ts.isStringLiteral(ancestor.name))
    ) {
      // A `role:` property names itself; look past it for the owner.
      if (ts.isPropertyAssignment(ancestor) && propertyName(ancestor.name) === "role") continue;
      return ancestor.name.text;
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
  ast: ts.SourceFile,
  node: ts.Node,
  findings: Finding[],
): void {
  let value: ts.Expression | undefined;
  let host: string | undefined;
  if (ts.isJsxAttribute(node) && ts.isIdentifier(node.name) && node.name.text === "role" && node.initializer) {
    const candidate = ts.isJsxExpression(node.initializer) ? node.initializer.expression : node.initializer;
    if (candidate && ts.isExpression(candidate)) {
      value = candidate;
      host = jsxName(node.parent.parent.tagName);
    }
  } else if (ts.isPropertyAssignment(node) && propertyName(node.name) === "role") {
    value = node.initializer;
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
        node.getStart(ast),
        `${role}|${host}|${enclosingName(node)}`,
        `hand-set role="${role}" outside src/ui/; use the ui/ component (Menu, Select, Listbox, Combobox, Dialog, Tabs) that owns its keyboard and focus contract`,
      ),
    );
  }
}

export function findHandSetRoles(file: string, source: string): Finding[] {
  if (!mayHaveHandSetRole(file, source, STRING_CHAR_ESCAPE.test(source))) return [];
  const ast = parseSource(file, source);
  const findings: Finding[] = [];
  const visit = (node: ts.Node) => {
    checkHandSetRoleNode(file, source, ast, node, findings);
    ts.forEachChild(node, visit);
  };
  visit(ast);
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
  const visit = (node: ts.Node) => {
    if (needCopy) {
      const copy = candidateCopy(node, translations);
      if (runNarration) checkNarrationCopy(file, source, ast, node, copy, narration);
      if (runMultiSpace) checkMultiSpaceCopy(file, source, ast, node, copy, spaces);
    }
    if (runRedundantOpen) checkRedundantOpenNode(file, source, ast, node, translations, redundantOpen);
    if (runRepeatedLeading) checkRepeatedLeadingNode(file, source, ast, node, translations, repeatedLeading);
    if (runHardCodedAgentIcons) checkHardCodedAgentIconNode(file, source, ast, node, hardCodedAgentIcons);
    if (runHandSetRoles) checkHandSetRoleNode(file, source, ast, node, handSetRoles);
    ts.forEachChild(node, visit);
  };
  visit(ast);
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

function main(): void {
  const allowlist = loadAllowlist();
  const result = scanTree(SOURCE_ROOT, allowlist);
  if (process.argv.includes("--shrink-allowlist")) {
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
  console.log(
    `ui-review: scanned ${result.findings.length} finding(s); ${result.newFindings.length} new; ${result.staleAllowlist.length} stale baseline`,
  );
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

if (import.meta.main) main();
