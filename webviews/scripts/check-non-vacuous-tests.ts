#!/usr/bin/env bun
/**
 * Fast static anti-vacuity test linter & changed-hunk mutation probe for TypeScript/JS tests.
 *
 * Catches four high-signal classes of vacuous tests in <1s without building or executing tests:
 *   1. zero-assertions              test()/it() body has no expect/assert/FSM/helper assertion
 *   2. tautological-assertion       literal or self-identical assertion (expect(true).toBe(true), expect(x).toBe(x))
 *   3. conditional-only-assertions  all assertions are inside conditional/loop branches with 0 unconditional assertions
 *   4. swallowed-exception-assertion try { ... expect(...) } catch {} without rethrow or failure assertion
 *
 * Plus an optional fast `--mutate` probe that mutates pure boolean/comparison operators on changed
 * hunks (or a targeted source file), runs the targeted `bun test` file, and flags surviving mutants.
 *
 * Usage:
 *   bun webviews/scripts/check-non-vacuous-tests.ts [paths...]
 *   bun webviews/scripts/check-non-vacuous-tests.ts --diff origin/feat-cmux-next [--head HEAD] [--strict]
 *   bun webviews/scripts/check-non-vacuous-tests.ts --baseline FILE [--strict]
 *   bun webviews/scripts/check-non-vacuous-tests.ts --write-baseline FILE [paths...]
 *   bun webviews/scripts/check-non-vacuous-tests.ts --mutate --source FILE --test TEST_FILE [--lines 10-40] [--max-mutants 12]
 *   bun webviews/scripts/check-non-vacuous-tests.ts --json ...
 */

import { readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { basename, dirname, join, relative, resolve } from "node:path";
import { spawnSync } from "node:child_process";

export type VacuityRule =
  | "zero-assertions"
  | "tautological-assertion"
  | "conditional-only-assertions"
  | "swallowed-exception-assertion";

export type VacuityFinding = {
  readonly path: string;
  readonly line: number;
  readonly rule: VacuityRule;
  readonly testName: string;
  readonly detail: string;
};

export type ScanSummary = {
  readonly filesScanned: number;
  readonly testsScanned: number;
  readonly totalFindings: number;
  readonly byRule: Readonly<Record<VacuityRule, number>>;
  readonly elapsedMs: number;
};

export type ScanReport = {
  readonly summary: ScanSummary;
  readonly findings: readonly VacuityFinding[];
};

export type MutantCandidate = {
  readonly line: number;
  readonly offset: number;
  readonly length: number;
  readonly operator: string;
  readonly replacement: string;
  readonly snippet: string;
};

export type MutationResult = {
  readonly sourcePath: string;
  readonly testPath: string;
  readonly baselinePassed: boolean;
  readonly totalMutants: number;
  readonly killed: number;
  readonly survived: number;
  readonly timedOut: number;
  readonly mutationScore: number;
  readonly elapsedMs: number;
  readonly survivors: readonly MutantCandidate[];
};

type TestBlock = {
  readonly name: string;
  readonly line: number;
  readonly headerLine: number;
  readonly bodyStart: number;
  readonly bodyEnd: number;
  readonly body: string;
  readonly maskedBody: string;
  readonly isExpressionBody: boolean;
};

const SKIP_DIRS = new Set([
  "node_modules",
  ".git",
  "dist",
  "build",
  "target",
  ".build",
  "vendor",
  "__snapshots__",
  ".cache",
]);

const TEST_FILE_RE = /\.(?:test|spec)\.[cm]?[jt]sx?$/;

const HELPER_ASSERT_RE =
  /\b(?:assert|check|expect|verify|ensure|require|fail|validate|prove)[A-Z_]\w*\s*\(|\b(?:assertFSM|exploreFSM)\s*\(/;

const NOT_HELPER_RE = /\b(?:checkout|checkbox|checked|expected|unchecked)\w*\s*\(/;

const INLINE_ALLOW_RE = /\/\/\s*non-vacuous-ok(?:\s*:|\b)/;

/**
 * Replaces comments and string/template contents with spaces (preserving `\n` and total length),
 * so structural parsing never mistakes text inside comments or literals for syntax.
 */
export function maskCommentsAndStrings(source: string): string {
  const out = Array.from<string>({ length: source.length });
  let i = 0;
  const n = source.length;
  // Track template `${ ... }` interpolation brace depths.
  const templateBraceStack: number[] = [];

  const blank = (from: number, to: number) => {
    for (let k = from; k < to; k += 1) {
      out[k] = source[k] === "\n" ? "\n" : " ";
    }
  };

  while (i < n) {
    const ch = source[i]!;
    const next = i + 1 < n ? source[i + 1] : "";

    // Line comment
    if (ch === "/" && next === "/") {
      const start = i;
      i += 2;
      while (i < n && source[i] !== "\n") i += 1;
      blank(start, i);
      continue;
    }

    // Block comment
    if (ch === "/" && next === "*") {
      const start = i;
      i += 2;
      while (i < n && !(source[i] === "*" && source[i + 1] === "/")) i += 1;
      if (i < n) i += 2;
      blank(start, i);
      continue;
    }

    // Single or double quoted string
    if (ch === "'" || ch === '"') {
      const quote = ch;
      out[i] = quote;
      const start = i + 1;
      i += 1;
      while (i < n) {
        if (source[i] === "\\") {
          i += 2;
          continue;
        }
        if (source[i] === quote || source[i] === "\n") break;
        i += 1;
      }
      blank(start, Math.min(i, n));
      if (i < n && source[i] === quote) {
        out[i] = quote;
        i += 1;
      }
      continue;
    }

    // Template literal start
    if (ch === "`") {
      out[i] = "`";
      i += 1;
      i = scanTemplatePart(source, out, i, templateBraceStack);
      continue;
    }

    // Handle braces inside template `${...}` interpolation
    if (templateBraceStack.length > 0) {
      if (ch === "{") {
        templateBraceStack[templateBraceStack.length - 1] += 1;
        out[i] = ch;
        i += 1;
        continue;
      }
      if (ch === "}") {
        const top = templateBraceStack[templateBraceStack.length - 1]!;
        if (top === 0) {
          templateBraceStack.pop();
          out[i] = "}";
          i += 1;
          i = scanTemplatePart(source, out, i, templateBraceStack);
          continue;
        }
        templateBraceStack[templateBraceStack.length - 1] = top - 1;
        out[i] = ch;
        i += 1;
        continue;
      }
    }

    // Heuristic regex literal: `/` after expression-starting punctuator or keyword.
    if (ch === "/" && next !== "/" && next !== "*" && looksLikeRegexStart(source, out, i)) {
      out[i] = "/";
      const start = i + 1;
      i += 1;
      let inClass = false;
      while (i < n && source[i] !== "\n") {
        const c = source[i]!;
        if (c === "\\") {
          i += 2;
          continue;
        }
        if (c === "[") inClass = true;
        else if (c === "]") inClass = false;
        else if (c === "/" && !inClass) break;
        i += 1;
      }
      blank(start, Math.min(i, n));
      if (i < n && source[i] === "/") {
        out[i] = "/";
        i += 1;
        while (i < n && /[a-z]/i.test(source[i]!)) {
          out[i] = source[i]!;
          i += 1;
        }
      }
      continue;
    }

    out[i] = ch;
    i += 1;
  }

  return out.join("");
}

function scanTemplatePart(source: string, out: string[], startIndex: number, templateBraceStack: number[]): number {
  let i = startIndex;
  const n = source.length;
  while (i < n) {
    const ch = source[i]!;
    if (ch === "\\") {
      out[i] = " ";
      if (i + 1 < n) out[i + 1] = source[i + 1] === "\n" ? "\n" : " ";
      i += 2;
      continue;
    }
    if (ch === "`") {
      out[i] = "`";
      return i + 1;
    }
    if (ch === "$" && source[i + 1] === "{") {
      out[i] = "$";
      out[i + 1] = "{";
      templateBraceStack.push(0);
      return i + 2;
    }
    out[i] = ch === "\n" ? "\n" : " ";
    i += 1;
  }
  return i;
}

function looksLikeRegexStart(source: string, out: string[], slashIdx: number): boolean {
  let j = slashIdx - 1;
  while (j >= 0 && /\s/.test(out[j] ?? source[j]!)) j -= 1;
  if (j < 0) return true;
  const prev = out[j] ?? source[j]!;
  if ("([{:;,=!?&|+-*~^%<>".includes(prev)) return true;
  if (/[A-Za-z0-9_$]/.test(prev)) {
    let k = j;
    while (k >= 0 && /[A-Za-z0-9_$]/.test(out[k] ?? source[k]!)) k -= 1;
    const word = source.slice(k + 1, j + 1);
    return (
      word === "return" ||
      word === "case" ||
      word === "throw" ||
      word === "in" ||
      word === "of" ||
      word === "typeof" ||
      word === "void" ||
      word === "delete" ||
      word === "new" ||
      word === "await" ||
      word === "yield"
    );
  }
  return false;
}

function lineNumberAt(source: string, offset: number): number {
  let line = 1;
  for (let i = 0; i < offset && i < source.length; i += 1) {
    if (source[i] === "\n") line += 1;
  }
  return line;
}

function findMatchingDelim(masked: string, openIdx: number, openCh: string, closeCh: string): number {
  let depth = 0;
  for (let i = openIdx; i < masked.length; i += 1) {
    const ch = masked[i]!;
    if (ch === openCh) depth += 1;
    else if (ch === closeCh) {
      depth -= 1;
      if (depth === 0) return i;
    }
  }
  return -1;
}

function splitTopLevelArgs(masked: string, start: number, end: number): Array<[number, number]> {
  const args: Array<[number, number]> = [];
  let paren = 0;
  let brace = 0;
  let bracket = 0;
  let segStart = start;

  for (let i = start; i < end; i += 1) {
    const ch = masked[i]!;
    if (ch === "(") paren += 1;
    else if (ch === ")") paren -= 1;
    else if (ch === "{") brace += 1;
    else if (ch === "}") brace -= 1;
    else if (ch === "[") bracket += 1;
    else if (ch === "]") bracket -= 1;
    else if (ch === "," && paren === 0 && brace === 0 && bracket === 0) {
      args.push([segStart, i]);
      segStart = i + 1;
    }
  }
  if (segStart < end) {
    args.push([segStart, end]);
  }
  return args;
}

function unquoteName(raw: string): string {
  const trimmed = raw.trim();
  if (
    (trimmed.startsWith('"') && trimmed.endsWith('"')) ||
    (trimmed.startsWith("'") && trimmed.endsWith("'")) ||
    (trimmed.startsWith("`") && trimmed.endsWith("`"))
  ) {
    return trimmed.slice(1, -1);
  }
  return trimmed.slice(0, 80);
}

/**
 * Extracts all `test(...)` and `it(...)` blocks (including `.only`, `.concurrent`, `.serial`, `.each`).
 * Intentionally skips `.skip` and `.todo` calls.
 */
function findSkippedDescribeSpans(masked: string): Span[] {
  const spans: Span[] = [];
  const re = /\bdescribe\.skip\s*\(/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(masked)) !== null) {
    const open = masked.indexOf("(", m.index);
    const close = findMatchingDelim(masked, open, "(", ")");
    if (close >= 0) spans.push({ start: open, end: close + 1 });
  }
  return spans;
}

export function extractTestBlocks(source: string, masked: string): TestBlock[] {
  const blocks: TestBlock[] = [];
  const skippedSpans = findSkippedDescribeSpans(masked);
  const callRe = /\b(test|it)(?:\.(only|concurrent|serial|each))?\s*\(/g;

  let match: RegExpExecArray | null;
  while ((match = callRe.exec(masked)) !== null) {
    const matchStart = match.index;
    if (skippedSpans.some((sp) => matchStart >= sp.start && matchStart < sp.end)) continue;

    // Reject member calls like `re.test(...)`, `foo.it(...)`
    let prevIdx = matchStart - 1;
    while (prevIdx >= 0 && /\s/.test(masked[prevIdx]!)) prevIdx -= 1;
    if (prevIdx >= 0 && masked[prevIdx] === ".") continue;

    // Reject declaration keywords (`function test(`, `const test =`)
    if (prevIdx >= 0 && /[A-Za-z0-9_$]/.test(masked[prevIdx]!)) continue;

    const modifier = match[2];
    let openParen = masked.indexOf("(", matchStart + match[1]!.length);
    if (openParen < 0) continue;

    if (modifier === "each") {
      // Skip `test.each(...)` table argument to reach the next `("name", fn)` call.
      const tableClose = findMatchingDelim(masked, openParen, "(", ")");
      if (tableClose < 0) continue;
      let nextIdx = tableClose + 1;
      while (nextIdx < masked.length && /\s/.test(masked[nextIdx]!)) nextIdx += 1;
      if (masked[nextIdx] !== "(") continue;
      openParen = nextIdx;
    }

    const closeParen = findMatchingDelim(masked, openParen, "(", ")");
    if (closeParen < 0) continue;

    const args = splitTopLevelArgs(masked, openParen + 1, closeParen);
    if (args.length < 2) continue;

    const [nameStart, nameEnd] = args[0]!;
    const name = unquoteName(source.slice(nameStart, nameEnd));

    // Callback is normally arg 1, or arg 2 when options object is arg 1 (`test("x", { timeout }, fn)`).
    let cbSpan = args[1]!;
    const arg1Masked = masked.slice(cbSpan[0], cbSpan[1]).trim();
    if (arg1Masked.startsWith("{") && args.length >= 3) {
      cbSpan = args[2]!;
    }

    const cbMasked = masked.slice(cbSpan[0], cbSpan[1]);
    const extracted = extractFunctionBody(cbMasked, cbSpan[0]);
    if (!extracted) continue;

    const headerLine = lineNumberAt(source, matchStart);
    const bodyLine = lineNumberAt(source, extracted.bodyStart);
    blocks.push({
      name: name || `<anonymous@${headerLine}>`,
      line: bodyLine,
      headerLine,
      bodyStart: extracted.bodyStart,
      bodyEnd: extracted.bodyEnd,
      body: source.slice(extracted.bodyStart, extracted.bodyEnd),
      maskedBody: masked.slice(extracted.bodyStart, extracted.bodyEnd),
      isExpressionBody: extracted.isExpressionBody,
    });
  }

  return blocks;
}

function extractFunctionBody(
  cbMasked: string,
  baseOffset: number,
): { bodyStart: number; bodyEnd: number; isExpressionBody: boolean } | null {
  const trimmedStart = cbMasked.search(/\S/);
  if (trimmedStart < 0) return null;
  let i = trimmedStart;

  if (cbMasked.startsWith("async", i) && /\s/.test(cbMasked[i + 5] ?? "")) {
    i += 5;
    while (i < cbMasked.length && /\s/.test(cbMasked[i]!)) i += 1;
  }

  if (cbMasked.startsWith("function", i) && !/[A-Za-z0-9_$]/.test(cbMasked[i + 8] ?? "")) {
    const brace = cbMasked.indexOf("{", i);
    if (brace < 0) return null;
    const end = findMatchingDelim(cbMasked, brace, "{", "}");
    if (end < 0) return null;
    return {
      bodyStart: baseOffset + brace + 1,
      bodyEnd: baseOffset + end,
      isExpressionBody: false,
    };
  }

  // Arrow function: skip parameter list (either `(params)` or single identifier)
  if (cbMasked[i] === "(") {
    const close = findMatchingDelim(cbMasked, i, "(", ")");
    if (close < 0) return null;
    i = close + 1;
  } else if (/[A-Za-z_$]/.test(cbMasked[i] ?? "")) {
    while (i < cbMasked.length && /[A-Za-z0-9_$]/.test(cbMasked[i]!)) i += 1;
  } else {
    return null;
  }

  // Optional return type annotation before `=>`
  const arrowIdx = findTopLevelArrow(cbMasked, i);
  if (arrowIdx < 0) return null;

  let bodyIdx = arrowIdx + 2;
  while (bodyIdx < cbMasked.length && /\s/.test(cbMasked[bodyIdx]!)) bodyIdx += 1;
  if (bodyIdx >= cbMasked.length) return null;

  if (cbMasked[bodyIdx] === "{") {
    const end = findMatchingDelim(cbMasked, bodyIdx, "{", "}");
    if (end < 0) return null;
    return {
      bodyStart: baseOffset + bodyIdx + 1,
      bodyEnd: baseOffset + end,
      isExpressionBody: false,
    };
  }

  return {
    bodyStart: baseOffset + bodyIdx,
    bodyEnd: baseOffset + cbMasked.trimEnd().length,
    isExpressionBody: true,
  };
}

function findTopLevelArrow(masked: string, from: number): number {
  let paren = 0;
  let brace = 0;
  let bracket = 0;
  for (let i = from; i < masked.length - 1; i += 1) {
    const ch = masked[i]!;
    if (ch === "(") paren += 1;
    else if (ch === ")") paren -= 1;
    else if (ch === "{") brace += 1;
    else if (ch === "}") brace -= 1;
    else if (ch === "[") bracket += 1;
    else if (ch === "]") bracket -= 1;
    else if (ch === "=" && masked[i + 1] === ">" && paren === 0 && brace === 0 && bracket === 0) {
      return i;
    }
  }
  return -1;
}

/**
 * Finds local helper functions declared in the same file whose bodies contain assertions.
 */
function findLocalAssertingHelpers(masked: string): Set<string> {
  const helpers = new Set<string>();
  const fnRe = /\b(?:async\s+)?function\s+([A-Za-z_$]\w*)\s*(?:<[^>]*>)?\s*\(/g;
  let m: RegExpExecArray | null;
  while ((m = fnRe.exec(masked)) !== null) {
    const name = m[1]!;
    const openParen = masked.indexOf("(", m.index);
    const closeParen = findMatchingDelim(masked, openParen, "(", ")");
    if (closeParen < 0) continue;
    const brace = masked.indexOf("{", closeParen);
    if (brace < 0) continue;
    const end = findMatchingDelim(masked, brace, "{", "}");
    if (end < 0) continue;
    const body = masked.slice(brace + 1, end);
    if (containsCoreAssertion(body)) helpers.add(name);
  }

  const arrowRe =
    /\b(?:const|let|var)\s+([A-Za-z_$]\w*)\s*(?::[^=\n]+)?=\s*(?:async\s+)?(?:<[^>\n]*>\s*)?(?:\([^)]*\)|[A-Za-z_$]\w*)\s*(?::[^=\n]+)?=>\s*/g;
  while ((m = arrowRe.exec(masked)) !== null) {
    const name = m[1]!;
    const afterArrow = m.index + m[0].length;
    let body: string;
    if (masked[afterArrow] === "{") {
      const end = findMatchingDelim(masked, afterArrow, "{", "}");
      if (end < 0) continue;
      body = masked.slice(afterArrow + 1, end);
    } else {
      const span = readStatementSpan(masked, afterArrow);
      if (!span) continue;
      body = masked.slice(span.start, span.end);
    }
    if (containsCoreAssertion(body)) helpers.add(name);
  }

  // 1-hop transitive propagation: helper calling another local asserting helper
  let changed = true;
  while (changed) {
    changed = false;
    fnRe.lastIndex = 0;
    while ((m = fnRe.exec(masked)) !== null) {
      const name = m[1]!;
      if (helpers.has(name)) continue;
      const openParen = masked.indexOf("(", m.index);
      const closeParen = findMatchingDelim(masked, openParen, "(", ")");
      if (closeParen < 0) continue;
      const brace = masked.indexOf("{", closeParen);
      if (brace < 0) continue;
      const end = findMatchingDelim(masked, brace, "{", "}");
      if (end < 0) continue;
      if (callsLocalHelper(masked.slice(brace + 1, end), helpers)) {
        helpers.add(name);
        changed = true;
      }
    }
  }

  return helpers;
}

function containsCoreAssertion(maskedBody: string): boolean {
  if (/\bexpect\s*(?:<[^>\n]*>\s*)?(?:\(|\.(?:unreachable|assertions|hasAssertions)\s*\()/.test(maskedBody))
    return true;
  if (/\bassert\s*(?:<[^>\n]*>\s*)?(?:\(|\.[A-Za-z_$]\w*\s*\()/.test(maskedBody)) return true;
  if (HELPER_ASSERT_RE.test(maskedBody) && !isOnlyNonHelperMatch(maskedBody)) return true;
  return false;
}

function isOnlyNonHelperMatch(maskedBody: string): boolean {
  const stripped = maskedBody.replace(NOT_HELPER_RE, " ");
  return !HELPER_ASSERT_RE.test(stripped);
}

function callsLocalHelper(maskedBody: string, localHelpers: ReadonlySet<string>): boolean {
  if (localHelpers.size === 0) return false;
  const callRe = /\b([A-Za-z_$]\w*)\s*\(/g;
  let m: RegExpExecArray | null;
  while ((m = callRe.exec(maskedBody)) !== null) {
    if (localHelpers.has(m[1]!)) return true;
  }
  return false;
}

function hasInlineAllow(source: string, lineNumber: number): boolean {
  const lines = source.split("\n");
  const idx = lineNumber - 1;
  if (idx >= 0 && idx < lines.length && INLINE_ALLOW_RE.test(lines[idx]!)) return true;
  if (idx - 1 >= 0 && idx - 1 < lines.length && INLINE_ALLOW_RE.test(lines[idx - 1]!)) return true;
  return false;
}

// ============================================================================
// Rule 2: Tautological assertion detection
// ============================================================================
const SELF_EQUAL_MATCHERS = new Set(["toBe", "toEqual", "toStrictEqual"]);

function normalizePureExpr(expr: string): string | null {
  const collapsed = expr.replace(/\s+/g, "");
  if (!collapsed) return null;
  // Exclude calls, increments, assignments, and NaN (expect(NaN).toBe(NaN) tests NaN identity).
  if (collapsed.includes("(") || collapsed.includes("++") || collapsed.includes("--")) return null;
  if (collapsed === "NaN" || collapsed === "Number.NaN") return null;
  return collapsed;
}

function findTautologicalAssertions(
  source: string,
  masked: string,
  block: TestBlock,
): Array<{ line: number; detail: string }> {
  const hits: Array<{ line: number; detail: string }> = [];

  // 1) expect(LHS).matcher(RHS)
  const expectRe = /\bexpect\s*\(/g;
  let m: RegExpExecArray | null;
  while ((m = expectRe.exec(block.maskedBody)) !== null) {
    const absOpen = block.bodyStart + m.index + m[0].length - 1;
    const absClose = findMatchingDelim(masked, absOpen, "(", ")");
    if (absClose < 0 || absClose > block.bodyEnd) continue;

    const lhsRaw = source.slice(absOpen + 1, absClose).trim();
    let after = absClose + 1;
    while (after < block.bodyEnd && /\s/.test(masked[after]!)) after += 1;
    if (masked[after] !== ".") continue;

    const chainTail = masked.slice(after, Math.min(block.bodyEnd, after + 80));
    // Skip negated assertions like `.not.toBe(...)`
    if (/^\.\s*not\b/.test(chainTail)) continue;

    const matcherMatch = /^\.\s*([A-Za-z_$]\w*)\s*\(/.exec(chainTail);
    if (!matcherMatch) continue;

    const matcher = matcherMatch[1]!;
    const matcherOpen = after + matcherMatch[0].length - 1;
    const matcherClose = findMatchingDelim(masked, matcherOpen, "(", ")");
    if (matcherClose < 0 || matcherClose > block.bodyEnd) continue;
    const rhsRaw = source.slice(matcherOpen + 1, matcherClose).trim();

    const line = lineNumberAt(source, block.bodyStart + m.index);
    if (hasInlineAllow(source, line)) continue;

    if (
      (lhsRaw === "true" && matcher === "toBeTruthy") ||
      (lhsRaw === "false" && matcher === "toBeFalsy") ||
      (lhsRaw === "null" && matcher === "toBeNull") ||
      (lhsRaw === "undefined" && matcher === "toBeUndefined") ||
      ((lhsRaw === "true" || lhsRaw === "false" || lhsRaw === "null" || lhsRaw === "undefined") &&
        matcher === "toBeDefined" &&
        lhsRaw !== "undefined")
    ) {
      hits.push({ line, detail: `Tautological literal assertion: expect(${lhsRaw}).${matcher}()` });
      continue;
    }

    if (SELF_EQUAL_MATCHERS.has(matcher)) {
      const lhsNorm = normalizePureExpr(lhsRaw);
      const rhsNorm = normalizePureExpr(rhsRaw);
      if (lhsNorm && rhsNorm && lhsNorm === rhsNorm) {
        hits.push({
          line,
          detail: `Tautological self-equality assertion: expect(${lhsRaw}).${matcher}(${rhsRaw})`,
        });
      }
    }
  }

  // 2) assert(true) / assert.ok(true) / assert.strictEqual(x, x)
  const assertRe = /\bassert(?:\.(ok|equal|strictEqual|deepEqual|deepStrictEqual))?\s*\(/g;
  while ((m = assertRe.exec(block.maskedBody)) !== null) {
    const absOpen = block.bodyStart + m.index + m[0].length - 1;
    const absClose = findMatchingDelim(masked, absOpen, "(", ")");
    if (absClose < 0 || absClose > block.bodyEnd) continue;
    const args = splitTopLevelArgs(masked, absOpen + 1, absClose);
    const method = m[1];
    const line = lineNumberAt(source, block.bodyStart + m.index);
    if (hasInlineAllow(source, line)) continue;

    if (!method || method === "ok") {
      if (args.length >= 1) {
        const first = source.slice(args[0]![0], args[0]![1]).trim();
        if (first === "true") {
          hits.push({
            line,
            detail: `Tautological assertion: assert${method ? `.${method}` : ""}(true)`,
          });
        }
      }
    } else if (args.length >= 2) {
      const aRaw = source.slice(args[0]![0], args[0]![1]).trim();
      const bRaw = source.slice(args[1]![0], args[1]![1]).trim();
      const aNorm = normalizePureExpr(aRaw);
      const bNorm = normalizePureExpr(bRaw);
      if (aNorm && bNorm && aNorm === bNorm) {
        hits.push({
          line,
          detail: `Tautological self-equality assertion: assert.${method}(${aRaw}, ${bRaw})`,
        });
      }
    }
  }

  return hits;
}

// ============================================================================
// Rule 3: Conditional-only assertions
// ============================================================================

type Span = { readonly start: number; readonly end: number };

/**
 * Finds spans of conditional/loop bodies (`if`, `else if`, `else`, `switch`, `for`, `while`, `do`)
 * inside `maskedBody`. Statically non-empty `for (... of [a, b])` loops are excluded because they
 * are guaranteed to execute at least once.
 */
const ANY_ASSERT_RE = /\b(?:expect|assert)\s*(?:<[^>\n]*>\s*)?(?:\(|\.[A-Za-z_$]\w*\s*\()/;

function findConditionalSpans(maskedBody: string): Span[] {
  const spans: Span[] = [];
  const kwRe = /\b(if|while|switch)\s*\(/g;
  let m: RegExpExecArray | null;

  while ((m = kwRe.exec(maskedBody)) !== null) {
    const kw = m[1]!;
    const openParen = m.index + m[0].length - 1;
    const closeParen = findMatchingDelim(maskedBody, openParen, "(", ")");
    if (closeParen < 0) continue;

    const bodySpan = readStatementSpan(maskedBody, closeParen + 1);
    if (!bodySpan) continue;

    if (kw === "if") {
      // Check if an `else` branch exists and BOTH branches assert (total coverage -> not vacuous).
      let cursor = bodySpan.end;
      while (cursor < maskedBody.length && /\s/.test(maskedBody[cursor]!)) cursor += 1;
      if (maskedBody.startsWith("else", cursor) && !/[A-Za-z0-9_$]/.test(maskedBody[cursor + 4] ?? "")) {
        let afterElse = cursor + 4;
        while (afterElse < maskedBody.length && /\s/.test(maskedBody[afterElse]!)) afterElse += 1;
        // Skip `else if (...)` chains conservatively; handle direct `else { ... }` total pairs.
        if (!maskedBody.startsWith("if", afterElse)) {
          const elseSpan = readStatementSpan(maskedBody, afterElse);
          if (elseSpan) {
            const thenAsserts = ANY_ASSERT_RE.test(maskedBody.slice(bodySpan.start, bodySpan.end));
            const elseAsserts = ANY_ASSERT_RE.test(maskedBody.slice(elseSpan.start, elseSpan.end));
            if (thenAsserts && elseAsserts) {
              continue;
            }
            spans.push(bodySpan, elseSpan);
            continue;
          }
        }
      }
    }

    spans.push(bodySpan);
  }

  return spans;
}

function readStatementSpan(masked: string, from: number): Span | null {
  let i = from;
  while (i < masked.length && /\s/.test(masked[i]!)) i += 1;
  if (i >= masked.length) return null;

  if (masked[i] === "{") {
    const close = findMatchingDelim(masked, i, "{", "}");
    if (close < 0) return null;
    return { start: i, end: close + 1 };
  }

  // Single-statement body terminated by `;` or newline at depth 0
  let paren = 0;
  let brace = 0;
  let bracket = 0;
  for (let j = i; j < masked.length; j += 1) {
    const ch = masked[j]!;
    if (ch === "(") paren += 1;
    else if (ch === ")") paren -= 1;
    else if (ch === "{") brace += 1;
    else if (ch === "}") {
      if (brace === 0) return { start: i, end: j };
      brace -= 1;
    } else if (ch === "[") bracket += 1;
    else if (ch === "]") bracket -= 1;
    else if (ch === ";" && paren === 0 && brace === 0 && bracket === 0) {
      return { start: i, end: j + 1 };
    }
  }
  return { start: i, end: masked.length };
}

function isShortCircuitGuarded(maskedBody: string, offset: number): boolean {
  // Check same statement text before `offset` for `&&` or `?` at matching paren depth.
  let i = offset - 1;
  let paren = 0;
  while (i >= 0) {
    const ch = maskedBody[i]!;
    if (ch === ")") paren += 1;
    else if (ch === "(") {
      if (paren === 0) break;
      paren -= 1;
    } else if (paren === 0) {
      if (ch === ";" || ch === "{" || ch === "}" || ch === "\n") break;
      if (ch === "&" && maskedBody[i - 1] === "&") return true;
      if (ch === "?" && maskedBody[i + 1] !== "." && maskedBody[i + 1] !== "?") return true;
    }
    i -= 1;
  }
  return false;
}

function hasOnlyConditionalAssertions(block: TestBlock): boolean {
  // Explicit assertion-count guards prove the test checks that assertions ran.
  if (/\bexpect\.(?:assertions|hasAssertions)\s*\(/.test(block.maskedBody)) return false;

  const assertOffsets: number[] = [];
  const assertRe = /\b(?:expect|assert)\s*(?:<[^>\n]*>\s*)?(?:\(|\.[A-Za-z_$]\w*\s*\()/g;
  let m: RegExpExecArray | null;
  while ((m = assertRe.exec(block.maskedBody)) !== null) {
    assertOffsets.push(m.index);
  }
  if (assertOffsets.length === 0) return false;

  const condSpans = findConditionalSpans(block.maskedBody);
  let unconditionalCount = 0;
  for (const offset of assertOffsets) {
    const inCondSpan = condSpans.some((span) => offset >= span.start && offset < span.end);
    if (!inCondSpan && !isShortCircuitGuarded(block.maskedBody, offset)) {
      unconditionalCount += 1;
    }
  }

  return unconditionalCount === 0;
}

// ============================================================================
// Rule 4: Swallowed-exception assertions (`try { expect(...) } catch {}`)
// ============================================================================
function findSwallowedExceptionAssertions(source: string, block: TestBlock): Array<{ line: number; detail: string }> {
  const hits: Array<{ line: number; detail: string }> = [];
  const tryRe = /\btry\s*\{/g;
  let m: RegExpExecArray | null;

  while ((m = tryRe.exec(block.maskedBody)) !== null) {
    const tryOpen = m.index + m[0].length - 1;
    const tryClose = findMatchingDelim(block.maskedBody, tryOpen, "{", "}");
    if (tryClose < 0) continue;

    const tryBody = block.maskedBody.slice(tryOpen + 1, tryClose);
    if (!/\b(?:expect|assert)\s*(?:<[^>\n]*>\s*)?(?:\(|\.[A-Za-z_$]\w*\s*\()/.test(tryBody)) continue;

    let after = tryClose + 1;
    while (after < block.maskedBody.length && /\s/.test(block.maskedBody[after]!)) after += 1;
    if (!block.maskedBody.startsWith("catch", after)) continue;
    after += 5;
    while (after < block.maskedBody.length && /\s/.test(block.maskedBody[after]!)) after += 1;
    if (block.maskedBody[after] === "(") {
      const catchParamClose = findMatchingDelim(block.maskedBody, after, "(", ")");
      if (catchParamClose < 0) continue;
      after = catchParamClose + 1;
      while (after < block.maskedBody.length && /\s/.test(block.maskedBody[after]!)) after += 1;
    }
    if (block.maskedBody[after] !== "{") continue;
    const catchClose = findMatchingDelim(block.maskedBody, after, "{", "}");
    if (catchClose < 0) continue;

    const catchBody = block.maskedBody.slice(after + 1, catchClose);
    const rethrowsOrFails =
      /\bthrow\b/.test(catchBody) ||
      /\bexpect\s*(?:\(|\.(?:unreachable|fail)\s*\()/.test(catchBody) ||
      /\bassert\s*(?:\(|\.[A-Za-z_$]\w*\s*\()/.test(catchBody) ||
      /\bfail\s*\(/.test(catchBody);

    if (!rethrowsOrFails) {
      const line = lineNumberAt(source, block.bodyStart + m.index);
      if (hasInlineAllow(source, line)) continue;
      hits.push({
        line,
        detail:
          "Assertions inside try{} are paired with a catch{} block that neither rethrows nor asserts/fails — AssertionError is silently swallowed.",
      });
    }
  }

  return hits;
}

// ============================================================================
// File & directory scanning
// ============================================================================
export function lintTestSource(
  source: string,
  filePath: string,
): {
  testsScanned: number;
  findings: VacuityFinding[];
} {
  const masked = maskCommentsAndStrings(source);
  const blocks = extractTestBlocks(source, masked);
  const localHelpers = findLocalAssertingHelpers(masked);
  const findings: VacuityFinding[] = [];

  for (const block of blocks) {
    if (hasInlineAllow(source, block.headerLine)) continue;

    const hasCore = containsCoreAssertion(block.maskedBody);
    const hasLocalHelper = callsLocalHelper(block.maskedBody, localHelpers);
    const hasThrow = /\bthrow\b/.test(block.maskedBody);

    if (!hasCore && !hasLocalHelper && !hasThrow) {
      findings.push({
        path: filePath,
        line: block.headerLine,
        rule: "zero-assertions",
        testName: block.name,
        detail: `Test "${block.name}" has 0 assertions (no expect/assert/FSM check, asserting helper, or throw).`,
      });
      continue;
    }

    for (const hit of findTautologicalAssertions(source, masked, block)) {
      findings.push({
        path: filePath,
        line: hit.line,
        rule: "tautological-assertion",
        testName: block.name,
        detail: hit.detail,
      });
    }

    if (hasCore && !hasLocalHelper && hasOnlyConditionalAssertions(block)) {
      findings.push({
        path: filePath,
        line: block.headerLine,
        rule: "conditional-only-assertions",
        testName: block.name,
        detail: `Test "${block.name}" only asserts inside conditional/loop branch(es) with 0 unconditional assertions (passes vacuously if branch is skipped).`,
      });
    }

    for (const hit of findSwallowedExceptionAssertions(source, block)) {
      findings.push({
        path: filePath,
        line: hit.line,
        rule: "swallowed-exception-assertion",
        testName: block.name,
        detail: hit.detail,
      });
    }
  }

  return { testsScanned: blocks.length, findings };
}

export function collectTestFiles(targets: readonly string[], cwd: string): string[] {
  const files: string[] = [];

  const walk = (absPath: string) => {
    let st;
    try {
      st = statSync(absPath);
    } catch {
      return;
    }
    if (st.isFile()) {
      if (TEST_FILE_RE.test(absPath)) files.push(absPath);
      return;
    }
    if (!st.isDirectory()) return;
    const entries = readdirSync(absPath, { withFileTypes: true });
    for (const entry of entries) {
      if (entry.isDirectory()) {
        if (SKIP_DIRS.has(entry.name)) continue;
        walk(join(absPath, entry.name));
      } else if (entry.isFile() && TEST_FILE_RE.test(entry.name)) {
        files.push(join(absPath, entry.name));
      }
    }
  };

  for (const target of targets) {
    walk(resolve(cwd, target));
  }
  files.sort();
  return files;
}

export function scanFiles(files: readonly string[], cwd: string): ScanReport {
  const started = performance.now();
  const findings: VacuityFinding[] = [];
  let testsScanned = 0;

  for (const absPath of files) {
    let content: string;
    try {
      content = readFileSync(absPath, "utf8");
    } catch {
      continue;
    }
    const rel = relative(cwd, absPath).replace(/\\/g, "/");
    const res = lintTestSource(content, rel);
    testsScanned += res.testsScanned;
    findings.push(...res.findings);
  }

  const byRule: Record<VacuityRule, number> = {
    "zero-assertions": 0,
    "tautological-assertion": 0,
    "conditional-only-assertions": 0,
    "swallowed-exception-assertion": 0,
  };
  for (const f of findings) byRule[f.rule] += 1;

  return {
    summary: {
      filesScanned: files.length,
      testsScanned,
      totalFindings: findings.length,
      byRule,
      elapsedMs: Number((performance.now() - started).toFixed(2)),
    },
    findings,
  };
}

export function findingSignature(f: VacuityFinding): string {
  return `${f.path}\t${f.rule}\t${f.testName}`;
}

export function loadBaseline(filePath: string): Set<string> {
  const raw = readFileSync(filePath, "utf8");
  const set = new Set<string>();
  for (const line of raw.split("\n")) {
    const trimmed = line.trim();
    if (!trimmed || trimmed.startsWith("#")) continue;
    set.add(trimmed);
  }
  return set;
}

export function writeBaseline(filePath: string, findings: readonly VacuityFinding[]): void {
  const unique = Array.from(new Set(findings.map(findingSignature))).sort();
  const header = "# path\trule\ttestName\n";
  writeFileSync(filePath, header + (unique.length ? `${unique.join("\n")}\n` : ""), "utf8");
}

// ============================================================================
// Fast Changed-Hunk Mutation Probe (`--mutate`)
// ============================================================================
const MUTATION_OPS: ReadonlyArray<{ readonly pattern: string; readonly replacement: string }> = [
  { pattern: "===", replacement: "!==" },
  { pattern: "!==", replacement: "===" },
  { pattern: ">=", replacement: "<" },
  { pattern: "<=", replacement: ">" },
  { pattern: "&&", replacement: "||" },
  { pattern: "||", replacement: "&&" },
];

export function collectMutantCandidates(
  source: string,
  allowedLines?: ReadonlySet<number>,
  maxMutants = 12,
): MutantCandidate[] {
  const masked = maskCommentsAndStrings(source);
  const lines = source.split("\n");
  const candidates: MutantCandidate[] = [];

  // Precompute line start offsets
  const lineStarts: number[] = [0];
  for (let i = 0; i < source.length; i += 1) {
    if (source[i] === "\n") lineStarts.push(i + 1);
  }

  const pushIfAllowed = (offset: number, length: number, operator: string, replacement: string) => {
    if (candidates.length >= maxMutants) return;
    const line = lineNumberAt(source, offset);
    if (allowedLines && !allowedLines.has(line)) return;
    const snippet = (lines[line - 1] ?? "").trim();
    // Skip import/export type lines and type aliases
    if (/^\s*(?:import|export\s+type|type\s+\w+\s*=|interface\s+)/.test(snippet)) return;
    candidates.push({ line, offset, length, operator, replacement, snippet });
  };

  for (let i = 0; i < masked.length && candidates.length < maxMutants; i += 1) {
    let matched = false;
    for (const op of MUTATION_OPS) {
      if (masked.startsWith(op.pattern, i)) {
        // Avoid mutating `===` when part of nothing longer, or `||` in type unions (single `|` not in table).
        pushIfAllowed(i, op.pattern.length, op.pattern, op.replacement);
        i += op.pattern.length - 1;
        matched = true;
        break;
      }
    }
    if (matched) continue;

    // `return true` <-> `return false`
    if (masked.startsWith("return true", i) && !/[A-Za-z0-9_$]/.test(masked[i + 11] ?? "")) {
      const prev = i > 0 ? masked[i - 1]! : " ";
      if (!/[A-Za-z0-9_$]/.test(prev)) {
        pushIfAllowed(i + 7, 4, "true", "false");
        i += 10;
        continue;
      }
    }
    if (masked.startsWith("return false", i) && !/[A-Za-z0-9_$]/.test(masked[i + 12] ?? "")) {
      const prev = i > 0 ? masked[i - 1]! : " ";
      if (!/[A-Za-z0-9_$]/.test(prev)) {
        pushIfAllowed(i + 7, 5, "false", "true");
        i += 11;
      }
    }
  }

  return candidates;
}

export function runMutationProbe(opts: {
  sourcePath: string;
  testPath: string;
  cwd: string;
  allowedLines?: ReadonlySet<number>;
  maxMutants?: number;
  timeoutMs?: number;
}): MutationResult {
  const started = performance.now();
  const absSource = resolve(opts.cwd, opts.sourcePath);
  const absTest = resolve(opts.cwd, opts.testPath);
  const original = readFileSync(absSource, "utf8");
  const timeoutMs = opts.timeoutMs ?? 15_000;
  const maxMutants = opts.maxMutants ?? 12;

  const testCwd = absTest.includes("/webviews/")
    ? absTest.slice(0, absTest.indexOf("/webviews/") + "/webviews".length)
    : dirname(absTest);

  const runBunTest = () =>
    spawnSync("bun", ["test", absTest], {
      cwd: testCwd,
      stdio: "pipe",
      timeout: timeoutMs,
      encoding: "utf8",
    });

  // Verify unmodified test passes first so we never misclassify pre-existing failures as killed mutants.
  const baseline = runBunTest();
  if (baseline.status !== 0) {
    return {
      sourcePath: opts.sourcePath,
      testPath: opts.testPath,
      baselinePassed: false,
      totalMutants: 0,
      killed: 0,
      survived: 0,
      timedOut: 0,
      mutationScore: 0,
      elapsedMs: Number((performance.now() - started).toFixed(2)),
      survivors: [],
    };
  }

  const candidates = collectMutantCandidates(original, opts.allowedLines, maxMutants);
  let killed = 0;
  let timedOut = 0;
  const survivors: MutantCandidate[] = [];

  const restore = () => {
    try {
      if (readFileSync(absSource, "utf8") !== original) {
        writeFileSync(absSource, original, "utf8");
      }
    } catch {
      writeFileSync(absSource, original, "utf8");
    }
  };

  process.on("SIGINT", restore);
  process.on("SIGTERM", restore);

  try {
    for (const mutant of candidates) {
      const mutated =
        original.slice(0, mutant.offset) + mutant.replacement + original.slice(mutant.offset + mutant.length);
      writeFileSync(absSource, mutated, "utf8");
      const run = runBunTest();
      if (run.signal === "SIGTERM" || run.error?.message.includes("ETIMEDOUT")) {
        timedOut += 1;
        killed += 1;
      } else if (run.status !== 0) {
        killed += 1;
      } else {
        survivors.push(mutant);
      }
    }
  } finally {
    restore();
    process.off("SIGINT", restore);
    process.off("SIGTERM", restore);
  }

  const totalMutants = candidates.length;
  const mutationScore = totalMutants === 0 ? 1 : Number((killed / totalMutants).toFixed(4));

  return {
    sourcePath: opts.sourcePath,
    testPath: opts.testPath,
    baselinePassed: true,
    totalMutants,
    killed,
    survived: survivors.length,
    timedOut,
    mutationScore,
    elapsedMs: Number((performance.now() - started).toFixed(2)),
    survivors,
  };
}

// ============================================================================
// Git diff helpers
// ============================================================================
function changedTestFilesFromGit(base: string, head: string, cwd: string): string[] {
  const res = spawnSync("git", ["diff", "--name-only", "--diff-filter=AM", `${base}...${head}`], {
    cwd,
    encoding: "utf8",
  });
  if (res.status !== 0) {
    throw new Error(`git diff failed: ${res.stderr}`);
  }
  return res.stdout
    .split("\n")
    .map((s: string) => s.trim())
    .filter((p: string) => p.length > 0 && TEST_FILE_RE.test(p))
    .map((p: string) => resolve(cwd, p));
}

function parseLineRanges(spec: string): Set<number> {
  const lines = new Set<number>();
  for (const part of spec.split(",")) {
    const trimmed = part.trim();
    if (!trimmed) continue;
    const range = /^(\d+)-(\d+)$/.exec(trimmed);
    if (range) {
      const a = Number(range[1]);
      const b = Number(range[2]);
      for (let k = a; k <= b; k += 1) lines.add(k);
    } else if (/^\d+$/.test(trimmed)) {
      lines.add(Number(trimmed));
    }
  }
  return lines;
}

function changedLinesForFileFromGit(base: string, head: string, filePath: string, cwd: string): Set<number> {
  const res = spawnSync("git", ["diff", "-U0", `${base}...${head}`, "--", filePath], {
    cwd,
    encoding: "utf8",
  });
  const lines = new Set<number>();
  if (res.status !== 0) return lines;
  for (const line of res.stdout.split("\n")) {
    const m = /^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/.exec(line);
    if (!m) continue;
    const start = Number(m[1]);
    const count = m[2] === undefined ? 1 : Number(m[2]);
    for (let k = 0; k < count; k += 1) lines.add(start + k);
  }
  return lines;
}

// ============================================================================
// CLI entry point
// ============================================================================
function main(): number {
  const args = process.argv.slice(2);
  const cwd = process.cwd();

  let diffBase: string | undefined;
  let diffHead = "HEAD";
  let baselinePath: string | undefined;
  let writeBaselinePath: string | undefined;
  let jsonOut = false;
  let strict = false;
  let mutateMode = false;
  let mutateSource: string | undefined;
  let mutateTest: string | undefined;
  let mutateLinesSpec: string | undefined;
  let maxMutants = 12;
  let timeoutMs = 15_000;
  const targets: string[] = [];

  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i]!;
    if (arg === "--diff") diffBase = args[++i];
    else if (arg === "--head") diffHead = args[++i] ?? "HEAD";
    else if (arg === "--baseline") baselinePath = args[++i];
    else if (arg === "--write-baseline") writeBaselinePath = args[++i];
    else if (arg === "--json") jsonOut = true;
    else if (arg === "--strict") strict = true;
    else if (arg === "--mutate") mutateMode = true;
    else if (arg === "--source") mutateSource = args[++i];
    else if (arg === "--test") mutateTest = args[++i];
    else if (arg === "--lines") mutateLinesSpec = args[++i];
    else if (arg === "--max-mutants") maxMutants = Number(args[++i] ?? "12");
    else if (arg === "--timeout-ms") timeoutMs = Number(args[++i] ?? "15000");
    else if (arg === "--help" || arg === "-h") {
      console.log(
        "Usage: bun webviews/scripts/check-non-vacuous-tests.ts [--diff BASE [--head HEAD]] [--baseline FILE] [--write-baseline FILE] [--strict] [--json] [--mutate --source FILE --test TEST_FILE [--lines A-B]] [paths...]",
      );
      return 0;
    } else if (!arg.startsWith("-")) {
      targets.push(arg);
    }
  }

  if (mutateMode) {
    if (!mutateSource || !mutateTest) {
      console.error("--mutate requires --source <file> and --test <testFile>");
      return 2;
    }
    const allowedLines = mutateLinesSpec
      ? parseLineRanges(mutateLinesSpec)
      : diffBase
        ? changedLinesForFileFromGit(diffBase, diffHead, mutateSource, cwd)
        : undefined;
    const result = runMutationProbe({
      sourcePath: mutateSource,
      testPath: mutateTest,
      cwd,
      allowedLines: allowedLines && allowedLines.size > 0 ? allowedLines : undefined,
      maxMutants,
      timeoutMs,
    });
    if (jsonOut) {
      console.log(JSON.stringify(result, null, 2));
    } else {
      console.log(
        `mutation probe (${basename(result.sourcePath)} -> ${basename(result.testPath)}): ${result.killed}/${result.totalMutants} killed (${(result.mutationScore * 100).toFixed(1)}%), ${result.survived} survived in ${result.elapsedMs}ms`,
      );
      for (const s of result.survivors) {
        console.log(`  SURVIVED ${result.sourcePath}:${s.line}: ${s.operator} -> ${s.replacement} | ${s.snippet}`);
      }
    }
    if (!result.baselinePassed) return 2;
    return strict && result.survived > 0 ? 1 : 0;
  }

  const files = diffBase
    ? changedTestFilesFromGit(diffBase, diffHead, cwd)
    : collectTestFiles(targets.length > 0 ? targets : ["webviews/test", "webviews/src"], cwd);

  const report = scanFiles(files, cwd);

  if (writeBaselinePath) {
    writeBaseline(resolve(cwd, writeBaselinePath), report.findings);
  }

  let activeFindings = report.findings;
  let suppressedCount = 0;
  if (baselinePath) {
    const baseline = loadBaseline(resolve(cwd, baselinePath));
    activeFindings = report.findings.filter((f) => {
      if (baseline.has(findingSignature(f))) {
        suppressedCount += 1;
        return false;
      }
      return true;
    });
  }

  if (jsonOut) {
    console.log(
      JSON.stringify(
        {
          summary: {
            ...report.summary,
            suppressedByBaseline: suppressedCount,
            activeFindings: activeFindings.length,
          },
          findings: activeFindings,
        },
        null,
        2,
      ),
    );
  } else {
    console.log(
      `non-vacuous-tests: scanned ${report.summary.filesScanned} file(s), ${report.summary.testsScanned} test(s) in ${report.summary.elapsedMs}ms -> ${activeFindings.length} finding(s)` +
        (suppressedCount > 0 ? ` (${suppressedCount} baselined)` : ""),
    );
    for (const f of activeFindings) {
      console.log(`  ${f.path}:${f.line} [${f.rule}] (${f.testName}) ${f.detail}`);
    }
  }

  return (strict || Boolean(diffBase)) && activeFindings.length > 0 ? 1 : 0;
}

if (import.meta.main) {
  process.exit(main());
}
