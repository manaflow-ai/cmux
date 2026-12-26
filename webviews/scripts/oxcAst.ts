// Shared native AST parsing and bounded worker-pool helpers for webviews PR-gating checks.
// oxc-parser comes hoisted from webviews/bun.lock (matching scripts/check-duplicate-bindings.mjs;
// pinning it directly would move @oxc-project/types under rolldown, so it is read where the lockfile puts it).
import os from "node:os";
import { Worker } from "node:worker_threads";
import { parseSync, visitorKeys, type ParseResult, type Program } from "oxc-parser";

export type OxcLang = "js" | "jsx" | "ts" | "tsx";

/** Minimal structural shape shared by every ESTree/Oxc AST node. */
export interface OxcNode {
  type: string;
  start: number;
  end: number;
  [key: string]: unknown;
}

export interface ParsedOxcFile {
  program: Program;
  source: string;
  /** Lazily built sorted offsets of every line start in `source`. */
  lineStarts?: number[];
}

/** Infer Oxc `lang` from a filename extension, matching `ts.createSourceFile` defaults. */
export function inferOxcLang(filename: string): OxcLang {
  if (/\.tsx$/i.test(filename)) return "tsx";
  if (/\.jsx$/i.test(filename)) return "jsx";
  if (/\.[cm]?js$/i.test(filename)) return "js";
  return "ts";
}

/** Parse TypeScript/JavaScript/JSX with Oxc's native parser without immediately deserializing `program`. */
export function parseOxcRaw(filename: string, source: string, lang: OxcLang = inferOxcLang(filename)): ParseResult {
  return parseSync(filename, source, { lang, preserveParens: true });
}

/** Parse TypeScript/JavaScript/JSX with Oxc's native parser, keeping parentheses to match TS AST shapes. */
export function parseOxc(filename: string, source: string, lang: OxcLang = inferOxcLang(filename)): ParsedOxcFile {
  const { program } = parseSync(filename, source, { lang, preserveParens: true });
  return { program, source };
}

function getLineStarts(file: ParsedOxcFile): number[] {
  if (file.lineStarts) return file.lineStarts;
  const starts = [0];
  const { source } = file;
  for (let i = 0; i < source.length; i++) {
    const ch = source.charCodeAt(i);
    if (ch === 10) {
      starts.push(i + 1);
    } else if (ch === 13) {
      if (source.charCodeAt(i + 1) === 10) i++;
      starts.push(i + 1);
    }
  }
  file.lineStarts = starts;
  return starts;
}

/** 0-based line index for `offset`, matching `ts.SourceFile.getLineAndCharacterOfPosition(offset).line`. */
export function lineIndexAt(file: ParsedOxcFile, offset: number): number {
  const starts = getLineStarts(file);
  let lo = 0;
  let hi = starts.length - 1;
  while (lo <= hi) {
    const mid = (lo + hi) >> 1;
    if (starts[mid]! <= offset) lo = mid + 1;
    else hi = mid - 1;
  }
  return Math.max(0, hi);
}

/** 1-based line number for `offset`. */
export function lineNumberAt(file: ParsedOxcFile, offset: number): number {
  return lineIndexAt(file, offset) + 1;
}

/** Walk an Oxc AST depth-first using `oxc-parser`'s `visitorKeys`. Returning `false` skips a node's children. */
export function walkOxc(root: OxcNode, visit: (node: OxcNode) => boolean | void): void {
  const step = (node: OxcNode): void => {
    if (visit(node) === false) return;
    const keys = visitorKeys[node.type];
    if (!keys) return;
    for (let i = 0; i < keys.length; i++) {
      const child = node[keys[i]!];
      if (!child || typeof child !== "object") continue;
      if (Array.isArray(child)) {
        for (let j = 0; j < child.length; j++) {
          const item = child[j] as OxcNode | null | undefined;
          if (item && typeof item === "object" && typeof item.type === "string") {
            step(item);
          }
        }
      } else if (typeof (child as OxcNode).type === "string") {
        step(child as OxcNode);
      }
    }
  };
  step(root);
}

/**
 * Walk an Oxc AST depth-first while maintaining a single reusable ancestor stack (`ancestors[ancestors.length - 1]`
 * is the immediate parent of `node`). Zero Map/object allocation per node. Returning `false` skips children.
 */
export function walkOxcStack(
  root: OxcNode,
  visit: (node: OxcNode, ancestors: readonly OxcNode[]) => boolean | void,
): void {
  const ancestors: OxcNode[] = [];
  const step = (node: OxcNode): void => {
    if (visit(node, ancestors) === false) return;
    const keys = visitorKeys[node.type];
    if (!keys) return;
    ancestors.push(node);
    for (let i = 0; i < keys.length; i++) {
      const child = node[keys[i]!];
      if (!child || typeof child !== "object") continue;
      if (Array.isArray(child)) {
        for (let j = 0; j < child.length; j++) {
          const item = child[j] as OxcNode | null | undefined;
          if (item && typeof item === "object" && typeof item.type === "string") {
            step(item);
          }
        }
      } else if (typeof (child as OxcNode).type === "string") {
        step(child as OxcNode);
      }
    }
    ancestors.pop();
  };
  step(root);
}

/** Unwrap a transparent ESTree `ChainExpression` around an optional call/member expression. */
export function unwrapChain(node: OxcNode | null | undefined): OxcNode | undefined {
  let cur = node ?? undefined;
  while (cur && cur.type === "ChainExpression") cur = cur.expression as OxcNode | undefined;
  return cur;
}

/** Index of the nearest ancestor in `ancestors[0..fromIndex]` that is not a transparent `ChainExpression`. */
export function logicalAncestorIndex(ancestors: readonly OxcNode[], fromIndex = ancestors.length - 1): number {
  let i = fromIndex;
  while (i >= 0 && ancestors[i]!.type === "ChainExpression") i--;
  return i;
}

export function isStringLiteral(node: OxcNode | null | undefined): boolean {
  return Boolean(node && node.type === "Literal" && typeof node.value === "string");
}

export function isNumericLiteral(node: OxcNode | null | undefined): boolean {
  return Boolean(node && node.type === "Literal" && typeof node.value === "number");
}

/** Decoded text of a string literal or no-substitution template literal, or undefined for other nodes. */
export function stringLikeText(node: OxcNode | null | undefined): string | undefined {
  if (!node) return undefined;
  if (node.type === "Literal" && typeof node.value === "string") return node.value;
  if (node.type === "TemplateLiteral" && Array.isArray(node.expressions) && node.expressions.length === 0) {
    const quasi = (node.quasis as Array<{ value?: { cooked?: string | null; raw?: string } }> | undefined)?.[0];
    return quasi?.value?.cooked ?? quasi?.value?.raw ?? "";
  }
  return undefined;
}

/** Exact offset in `source` matching `ts.JsxText.getStart()` (leading whitespace skipped). */
export function jsxTextStart(node: OxcNode, source: string): number {
  let i = node.start;
  while (i < node.end) {
    const ch = source.charCodeAt(i);
    if (ch === 32 || ch === 9 || ch === 10 || ch === 13 || ch === 0xfeff) i++;
    else break;
  }
  return i;
}

/** Exact source text matching `ts.JsxText.getText()` (leading whitespace skipped). */
export function jsxTextGetText(node: OxcNode, source: string): string {
  return source.slice(jsxTextStart(node, source), node.end);
}

const MAX_DEFAULT_WORKERS = 6;

/**
 * Determine bounded worker count for parallel Oxc AST checks.
 * Honors `CMUX_AST_CHECK_WORKERS` (explicit override, e.g. `1` for serial mode) and
 * `CMUX_CI_CPU_BUDGET` (CI shard CPU budget), capped at `MAX_DEFAULT_WORKERS` to match
 * `reactCompiler.mjs` and avoid oversubscribing bounded runners.
 */
export function resolveOxcCheckWorkers(
  env: Record<string, string | undefined> = process.env,
  parallelism?: number,
): number {
  const rawExplicit = env.CMUX_AST_CHECK_WORKERS?.trim();
  if (rawExplicit && /^[1-9]\d*$/.test(rawExplicit)) {
    return Number.parseInt(rawExplicit, 10);
  }
  const detected =
    parallelism ?? (typeof os.availableParallelism === "function" ? os.availableParallelism() : os.cpus().length);
  const rawBudget = env.CMUX_CI_CPU_BUDGET?.trim();
  const budget = rawBudget && /^[1-9]\d*$/.test(rawBudget) ? Number.parseInt(rawBudget, 10) : null;
  const effective = budget === null ? detected : Math.min(detected, budget);
  return Math.max(1, Math.min(effective, MAX_DEFAULT_WORKERS));
}

export interface IndexedItem<TItem> {
  index: number;
  item: TItem;
}

export interface RunOxcWorkersOptions<TItem, TResult, TExtra extends Record<string, unknown>> {
  scriptUrl: string;
  tag: string;
  items: readonly TItem[];
  extra?: TExtra;
  /** Minimum item count before spawning workers (avoids thread startup overhead on small sets). */
  minItems?: number;
  /** Target items per worker so small batches spawn fewer threads. */
  itemsPerWorker?: number;
  maxWorkers?: number;
  /** Inline fallback used when `workers <= 1` or `items.length < minItems`. */
  runInline: (items: readonly IndexedItem<TItem>[]) => TResult;
  /** Merge per-worker results. */
  merge: (parts: TResult[]) => TResult;
}

/**
 * Distribute `items` round-robin (with original index) across bounded worker threads running
 * `scriptUrl`, balancing large directories across workers and terminating all workers cleanly
 * on completion or error.
 */
export async function runOxcWorkers<TItem, TResult, TExtra extends Record<string, unknown> = Record<string, never>>(
  options: RunOxcWorkersOptions<TItem, TResult, TExtra>,
): Promise<TResult> {
  const { items, minItems = 120, itemsPerWorker = 60, runInline, merge } = options;
  const indexed: IndexedItem<TItem>[] = items.map((item, index) => ({ index, item }));
  const maxWorkers = options.maxWorkers ?? resolveOxcCheckWorkers();
  if (maxWorkers <= 1 || items.length < minItems) {
    return runInline(indexed);
  }
  const workerCount = Math.min(maxWorkers, Math.max(1, Math.ceil(items.length / itemsPerWorker)));
  if (workerCount <= 1) {
    return runInline(indexed);
  }
  const chunks: IndexedItem<TItem>[][] = Array.from({ length: workerCount }, () => []);
  for (let i = 0; i < indexed.length; i++) {
    chunks[i % workerCount]!.push(indexed[i]!);
  }
  const url = new URL(options.scriptUrl);
  const active: Worker[] = [];
  const cleanup = () => {
    for (const worker of active) {
      worker.terminate().catch(() => {});
    }
    active.length = 0;
  };
  try {
    const parts = await Promise.all(
      chunks.map(
        (chunk) =>
          new Promise<TResult>((resolve, reject) => {
            const worker = new Worker(url, {
              workerData: { ...options.extra, __oxcWorker: options.tag, items: chunk },
            });
            active.push(worker);
            let settled = false;
            const finish = (fn: () => void) => {
              if (settled) return;
              settled = true;
              worker.terminate().catch(() => {});
              fn();
            };
            worker.once("message", (value: TResult) => finish(() => resolve(value)));
            worker.once("error", (err) => finish(() => reject(err)));
            worker.once("exit", (code) => {
              if (!settled) {
                finish(() =>
                  reject(new Error(`${options.tag} worker exited with code ${code} without posting a result`)),
                );
              }
            });
          }),
      ),
    );
    return merge(parts);
  } catch (err) {
    cleanup();
    throw err;
  }
}
