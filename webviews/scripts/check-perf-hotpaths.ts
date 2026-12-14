import { existsSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import path from "node:path";
import ts from "typescript";
import { fileURLToPath } from "node:url";
import { shrinkVerdict } from "./ratchet-shrink.mjs";

/**
 * UI hot-path performance ratchet: guards against two recurring regressions in `webviews/src/`:
 *
 * 1. Non-passive capture listeners on scroll/wheel/pointermove:
 *    `addEventListener("scroll" | "wheel" | "pointermove", fn, true)` or `{ capture: true }` without
 *    `passive: true` forces the compositor to wait on the main thread before scrolling/compositing at
 *    120Hz. Pass `{ capture: true, passive: true }` instead.
 *
 * 2. `JSON.stringify(a) === JSON.stringify(b)` (or `!==` / `==` / `!=`) structural equality:
 *    Serializing both operands allocates two full strings on every comparison in render, store,
 *    markdown, and virtualizer paths. Compare typed fields or use a shallow equality helper instead.
 *
 * An intentional exception must state why with `// perf-hotpath-ok: <reason>` on the same line or
 * the line immediately above. Pre-existing legacy occurrences are frozen in
 * `webviews/scripts/perf-hotpaths-baseline.tsv`; counts may only move down (`--update-baseline`).
 */

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const baselinePath = path.join(root, "scripts/perf-hotpaths-baseline.tsv");
const PASSIVE_EVENTS = new Set(["scroll", "wheel", "pointermove"]);
const MARKER = /perf-hotpath-ok:\s*(?!\*\/)[^\s*]/;

export interface PerfFinding {
  line: number;
  rule: "capture-non-passive" | "json-stringify-eq";
  message: string;
}

function isExemptLine(lines: string[], lineOneBased: number): boolean {
  for (let i = Math.max(0, lineOneBased - 2); i <= Math.min(lines.length - 1, lineOneBased - 1); i++) {
    if (MARKER.test(lines[i]!)) return true;
  }
  return false;
}

function isJsonStringifyCall(node: ts.Expression): boolean {
  let at: ts.Expression = node;
  while (ts.isParenthesizedExpression(at) || ts.isAsExpression(at) || ts.isNonNullExpression(at)) {
    at = at.expression;
  }
  if (!ts.isCallExpression(at) || !ts.isPropertyAccessExpression(at.expression)) return false;
  return (
    ts.isIdentifier(at.expression.expression) &&
    at.expression.expression.text === "JSON" &&
    at.expression.name.text === "stringify"
  );
}

function isEqualityOperator(kind: ts.SyntaxKind): boolean {
  return (
    kind === ts.SyntaxKind.EqualsEqualsEqualsToken ||
    kind === ts.SyntaxKind.ExclamationEqualsEqualsToken ||
    kind === ts.SyntaxKind.EqualsEqualsToken ||
    kind === ts.SyntaxKind.ExclamationEqualsToken
  );
}

function checkCaptureListenerOptions(opt: ts.Expression): boolean {
  // Literal `true` as 3rd arg: capture=true, passive omitted (non-passive!)
  if (opt.kind === ts.SyntaxKind.TrueKeyword) return true;
  if (ts.isObjectLiteralExpression(opt)) {
    let captureTrue = false;
    let hasPassive = false;
    for (const prop of opt.properties) {
      if (!ts.isPropertyAssignment(prop)) continue;
      const key = ts.isIdentifier(prop.name)
        ? prop.name.text
        : ts.isStringLiteral(prop.name)
          ? prop.name.text
          : undefined;
      if (key === "capture" && prop.initializer.kind === ts.SyntaxKind.TrueKeyword) {
        captureTrue = true;
      } else if (key === "passive") {
        // Explicit `passive: true` or dynamic `passive: expr` or `passive: false` counts as explicitly considered
        // only when passive is `true` or an explicit expression (not omitted).
        if (prop.initializer.kind !== ts.SyntaxKind.FalseKeyword) {
          hasPassive = true;
        }
      }
    }
    if (captureTrue && !hasPassive) return true;
  }
  return false;
}

export function scanPerfHotpathsSource(file: string, text: string): PerfFinding[] {
  const maybeListener = text.includes("addEventListener");
  const maybeJson = text.includes("JSON.stringify");
  if (!maybeListener && !maybeJson) return [];

  const kind = file.endsWith(".tsx") ? ts.ScriptKind.TSX : ts.ScriptKind.TS;
  const sf = ts.createSourceFile(file, text, ts.ScriptTarget.Latest, true, kind);
  const lines = text.split("\n");
  const findings: PerfFinding[] = [];

  const visit = (node: ts.Node) => {
    if (
      maybeListener &&
      ts.isCallExpression(node) &&
      ts.isPropertyAccessExpression(node.expression) &&
      node.expression.name.text === "addEventListener" &&
      node.arguments.length >= 3
    ) {
      const evArg = node.arguments[0]!;
      const optArg = node.arguments[2]!;
      if (ts.isStringLiteral(evArg) && PASSIVE_EVENTS.has(evArg.text) && checkCaptureListenerOptions(optArg)) {
        const line = sf.getLineAndCharacterOfPosition(node.getStart(sf)).line + 1;
        if (!isExemptLine(lines, line)) {
          findings.push({
            line,
            rule: "capture-non-passive",
            message: `non-passive capture ${evArg.text} listener; use { capture: true, passive: true } to preserve 120Hz compositing`,
          });
        }
      }
    } else if (
      maybeJson &&
      ts.isBinaryExpression(node) &&
      isEqualityOperator(node.operatorToken.kind) &&
      isJsonStringifyCall(node.left) &&
      isJsonStringifyCall(node.right)
    ) {
      const line = sf.getLineAndCharacterOfPosition(node.getStart(sf)).line + 1;
      if (!isExemptLine(lines, line)) {
        findings.push({
          line,
          rule: "json-stringify-eq",
          message:
            "JSON.stringify(...) equality check in UI path; compare typed fields or use a shallow equality helper",
        });
      }
    }
    ts.forEachChild(node, visit);
  };

  visit(sf);
  return findings;
}

const SKIP_DIRS = new Set(["node_modules", "dist", "build", ".git"]);
const SKIP_FILE = /\.(?:test|spec|gallery|stories)\.[cm]?[jt]sx?$/;

function walkSrc(dir: string, out: string[] = []): string[] {
  for (const ent of readdirSync(dir, { withFileTypes: true })) {
    if (ent.isDirectory()) {
      if (!SKIP_DIRS.has(ent.name)) walkSrc(path.join(dir, ent.name), out);
    } else if (
      ent.isFile() &&
      /\.[cm]?tsx?$/.test(ent.name) &&
      !ent.name.endsWith(".d.ts") &&
      !SKIP_FILE.test(ent.name)
    ) {
      out.push(path.join(dir, ent.name));
    }
  }
  return out;
}

export function readBaseline(p = baselinePath): Map<string, number> {
  const out = new Map<string, number>();
  if (!existsSync(p)) return out;
  for (const raw of readFileSync(p, "utf8").split("\n")) {
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;
    const [file, countStr] = line.split("\t");
    if (file && countStr) out.set(file, Number(countStr));
  }
  return out;
}

export function formatBaseline(counts: Map<string, number>): string {
  const header =
    "# Legacy UI hot-path performance findings per file (scripts/check-perf-hotpaths.ts). Only moves down.\n";
  const rows = [...counts.entries()]
    .filter(([, n]) => n > 0)
    .sort(([a], [b]) => a.localeCompare(b))
    .map(([file, n]) => `${file}\t${n}\n`)
    .join("");
  return header + rows;
}

export function runCheck(opts: { updateBaseline?: boolean; initBaseline?: boolean } = {}): number {
  const srcRoot = path.join(root, "src");
  const files = walkSrc(srcRoot).sort();
  const baseline = readBaseline();
  const counts = new Map<string, number>();
  const findingsByFile = new Map<string, PerfFinding[]>();

  for (const full of files) {
    const rel = path.relative(root, full).split(path.sep).join("/");
    const text = readFileSync(full, "utf8");
    const hits = scanPerfHotpathsSource(rel, text);
    if (hits.length > 0) {
      counts.set(rel, hits.length);
      findingsByFile.set(rel, hits);
    }
  }

  if (opts.updateBaseline || opts.initBaseline) {
    if (!opts.initBaseline) {
      const raised: string[] = [];
      for (const [rel, n] of counts) {
        const prev = baseline.get(rel) ?? 0;
        if (n > prev) raised.push(`${rel}: ${prev} -> ${n}`);
      }
      if (raised.length > 0) {
        console.error("check:perf-hotpaths: refusing to raise baseline counts:");
        for (const r of raised) console.error(`  ${r}`);
        return 1;
      }
    }
    writeFileSync(baselinePath, formatBaseline(counts), "utf8");
    console.log(`check:perf-hotpaths: wrote ${path.relative(root, baselinePath)} (${counts.size} file(s))`);
    return 0;
  }

  const grown: string[] = [];
  const shrank: string[] = [];

  for (const [rel, hits] of findingsByFile) {
    const allowed = baseline.get(rel) ?? 0;
    if (hits.length > allowed) {
      grown.push(`${rel}: ${hits.length} hot-path finding(s), baseline ${allowed}`);
      for (const h of hits) grown.push(`  ${rel}:${h.line}: [${h.rule}] ${h.message}`);
    }
  }
  for (const [rel, allowed] of baseline) {
    if (!existsSync(path.join(root, rel))) continue;
    const actual = counts.get(rel) ?? 0;
    if (actual < allowed) {
      shrank.push(
        `baseline can shrink: ${rel}: ${actual} < ${allowed} (run bun scripts/check-perf-hotpaths.ts --update-baseline)`,
      );
    }
  }

  if (grown.length > 0) {
    console.error("check:perf-hotpaths failed:");
    for (const line of grown) console.error(line);
  }
  const shrinkFailed = shrinkVerdict("check:perf-hotpaths", shrank);
  if (shrank.length > 0) {
    for (const line of shrank) console.error(line);
  }
  if (grown.length > 0 || shrinkFailed) return 1;
  return 0;
}

if (import.meta.main) {
  const args = new Set(process.argv.slice(2));
  process.exit(runCheck({ updateBaseline: args.has("--update-baseline"), initBaseline: args.has("--init-baseline") }));
}
