import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { availableParallelism } from "node:os";
import { relative } from "node:path";
import { isMainThread, parentPort, Worker, workerData } from "node:worker_threads";
// oxc-parser is transitively hoisted via vite-plus in webviews/node_modules (same as scripts/check-duplicate-bindings.mjs).
import { parseSync, visitorKeys } from "oxc-parser";
import type { Comment, ParseResult } from "oxc-parser";

export type { Comment, ParseResult };

export interface OxcNode {
  type: string;
  start: number;
  end: number;
  [key: string]: unknown;
}

export type OxcLang = "js" | "jsx" | "ts" | "tsx";

export interface LineIndex {
  /** 0-based line number for a UTF-16 code-unit offset (matches ts.SourceFile.getLineAndCharacterOfPosition). */
  lineOf(offset: number): number;
  /** 1-based line number for a UTF-16 code-unit offset. */
  lineOf1(offset: number): number;
  /** UTF-16 code-unit offset where 0-based `line` starts. */
  lineStart(line: number): number;
}

export interface Wave26WorkerData<TItem = unknown, TPayload = unknown> {
  __wave26Worker: string;
  items: TItem[];
  payload?: TPayload;
}

const require = createRequire(import.meta.url);
let cachedOxcVersion: string | undefined;

export function getOxcParserVersion(): string {
  if (!cachedOxcVersion) {
    const pkg = require("oxc-parser/package.json") as { version?: string };
    cachedOxcVersion = pkg.version ?? "unknown";
  }
  return cachedOxcVersion;
}

export function parseOxc(file: string, text: string, lang?: OxcLang): ParseResult {
  const resolvedLang: OxcLang =
    lang ??
    (file.endsWith(".tsx")
      ? "tsx"
      : file.endsWith(".jsx")
        ? "jsx"
        : file.endsWith(".js") || file.endsWith(".mjs") || file.endsWith(".cjs")
          ? "js"
          : "ts");
  return parseSync(file, text, { lang: resolvedLang, preserveParens: true });
}

/** Build a line-start offset index matching TypeScript computeLineStarts (\n, \r\n, \r, \u2028, \u2029). */
export function createLineIndex(text: string): LineIndex {
  const starts: number[] = [0];
  const len = text.length;
  for (let i = 0; i < len; i++) {
    const ch = text.charCodeAt(i);
    if (ch === 10) {
      starts.push(i + 1);
    } else if (ch === 13) {
      if (i + 1 < len && text.charCodeAt(i + 1) === 10) i++;
      starts.push(i + 1);
    } else if (ch === 0x2028 || ch === 0x2029) {
      starts.push(i + 1);
    }
  }
  const lineOf = (offset: number): number => {
    if (offset <= 0) return 0;
    let lo = 0;
    let hi = starts.length - 1;
    while (lo < hi) {
      const mid = (lo + hi + 1) >>> 1;
      if (starts[mid]! <= offset) lo = mid;
      else hi = mid - 1;
    }
    return lo;
  };
  return {
    lineOf,
    lineOf1: (offset: number) => lineOf(offset) + 1,
    lineStart: (line: number) => starts[line] ?? len,
  };
}

/** Visit every direct AST child of an OXC ESTree node in exact source-key order. */
export function forEachOxcChild(node: OxcNode, visit: (child: OxcNode) => void): void {
  const keys = visitorKeys[node.type];
  if (!keys) return;
  for (let i = 0; i < keys.length; i++) {
    const value = node[keys[i]!];
    if (!value || typeof value !== "object") continue;
    if (Array.isArray(value)) {
      for (let j = 0; j < value.length; j++) {
        const item = value[j];
        if (item && typeof item === "object" && typeof (item as OxcNode).type === "string") {
          visit(item as OxcNode);
        }
      }
    } else if (typeof (value as OxcNode).type === "string") {
      visit(value as OxcNode);
    }
  }
}

/** Populate child -> parent links for an OXC AST subtree. */
export function buildParentMap(root: OxcNode): Map<OxcNode, OxcNode> {
  const parents = new Map<OxcNode, OxcNode>();
  const visit = (node: OxcNode) => {
    forEachOxcChild(node, (child) => {
      parents.set(child, node);
      visit(child);
    });
  };
  visit(root);
  return parents;
}

export function isStringLiteral(node: OxcNode): boolean {
  return node.type === "Literal" && typeof node.value === "string";
}

/** Text of a StringLiteral or a NoSubstitutionTemplateLiteral, else undefined. */
export function getStringLikeText(node: OxcNode): string | undefined {
  if (node.type === "Literal" && typeof node.value === "string") return node.value;
  if (node.type === "TemplateLiteral") {
    const exprs = node.expressions as OxcNode[];
    if (exprs.length === 0) {
      const quasi = (node.quasis as OxcNode[])[0];
      const val = quasi?.value as { cooked?: string | null; raw?: string } | undefined;
      return val?.cooked ?? val?.raw ?? "";
    }
  }
  return undefined;
}

/** Property name of a non-computed MemberExpression (`a.b` or `a?.b`), else undefined. */
export function getStaticMemberProperty(node: OxcNode): string | undefined {
  if (node.type !== "MemberExpression" || node.computed) return undefined;
  const prop = node.property as OxcNode | undefined;
  return prop?.type === "Identifier" ? (prop.name as string) : undefined;
}

/** Identifier or string literal key name of a non-computed object Property, else undefined. */
export function getStaticPropertyKeyName(prop: OxcNode): string | undefined {
  if (prop.type !== "Property" || prop.computed) return undefined;
  const key = prop.key as OxcNode | undefined;
  if (!key) return undefined;
  if (key.type === "Identifier") return key.name as string;
  if (key.type === "Literal" && typeof key.value === "string") return key.value;
  return undefined;
}

/** Resolve bounded worker count; `CMUX_WEB_AST_WORKERS=0` or `1` forces strictly serial execution. */
export function resolveWorkerCount(itemCount: number, minItemsPerWorker = 48, maxWorkers = 8): number {
  if (itemCount < minItemsPerWorker * 2) return 1;
  const envRaw = process.env.CMUX_WEB_AST_WORKERS;
  let cap = Math.min(availableParallelism(), maxWorkers);
  if (envRaw !== undefined) {
    const trimmed = envRaw.trim();
    if (/^\d+$/.test(trimmed)) {
      const parsed = Number.parseInt(trimmed, 10);
      if (parsed <= 1) return 1;
      cap = Math.min(parsed, maxWorkers);
    }
  }
  return Math.max(1, Math.min(cap, Math.ceil(itemCount / minItemsPerWorker)));
}

/**
 * Partition `items` into contiguous order-preserving chunks and run `workerScriptPath` in bounded
 * worker threads (falling back to `serialFn` when workerCount === 1).
 */
export async function runInBoundedWorkers<TItem, TChunkResult, TPayload = undefined>(
  workerKind: string,
  workerScriptPath: string,
  items: TItem[],
  serialFn: (chunk: TItem[], payload: TPayload) => TChunkResult,
  options: { payload?: TPayload; minItemsPerWorker?: number; maxWorkers?: number } = {},
): Promise<TChunkResult[]> {
  const payload = options.payload as TPayload;
  const workerCount = resolveWorkerCount(items.length, options.minItemsPerWorker ?? 48, options.maxWorkers ?? 8);
  if (workerCount <= 1 || !isMainThread) {
    return [serialFn(items, payload)];
  }
  const chunkSize = Math.ceil(items.length / workerCount);
  const chunks: TItem[][] = [];
  for (let i = 0; i < items.length; i += chunkSize) {
    chunks.push(items.slice(i, i + chunkSize));
  }
  const workers: Worker[] = [];
  try {
    return await Promise.all(
      chunks.map(
        (chunk) =>
          new Promise<TChunkResult>((resolve, reject) => {
            const worker = new Worker(workerScriptPath, {
              workerData: { __wave26Worker: workerKind, items: chunk, payload } satisfies Wave26WorkerData<
                TItem,
                TPayload
              >,
            });
            workers.push(worker);
            let settled = false;
            worker.once("message", (result: TChunkResult) => {
              if (!settled) {
                settled = true;
                resolve(result);
              }
            });
            worker.once("error", (err) => {
              if (!settled) {
                settled = true;
                reject(err);
              }
            });
            worker.once("exit", (code) => {
              if (!settled) {
                settled = true;
                reject(new Error(`oxc worker ${workerScriptPath} exited before posting a result (code ${code})`));
              }
            });
          }),
      ),
    );
  } finally {
    await Promise.allSettled(workers.map((w) => w.terminate()));
  }
}

export interface GalleryVariant {
  name: string;
  props: string | null;
  note: string | null;
}

export interface GalleryEntry {
  id: string;
  title: string;
  file: string;
  experimental: boolean;
  variants: GalleryVariant[];
  covers: string[];
}

const oneLine = (s: string) => s.replace(/\s+/g, " ").trim();

const objectField = (o: OxcNode, key: string): OxcNode | undefined => {
  for (const p of o.properties as OxcNode[]) {
    if (
      p.type === "Property" &&
      p.kind === "init" &&
      !p.method &&
      !p.shorthand &&
      getStaticPropertyKeyName(p) === key
    ) {
      return p.value as OxcNode;
    }
  }
  return undefined;
};

/** Extract `componentEntry({...})` records from one `.gallery.tsx` file using oxc-parser. */
export function parseGalleryFileEntries(file: string, text: string, srcRoot: string): GalleryEntry[] {
  if (!text.includes("componentEntry")) return [];
  const parsed = parseOxc(file, text, "tsx");
  const out: GalleryEntry[] = [];
  const relFile = relative(srcRoot, file).split("\\").join("/");
  const str = (e?: OxcNode | null) => (e ? (getStringLikeText(e) ?? "") : "");
  const readEntry = (o: OxcNode): GalleryEntry => {
    const covers = objectField(o, "covers");
    const variants = objectField(o, "variants");
    const vs: GalleryVariant[] = [];
    if (variants && variants.type === "ObjectExpression") {
      for (const p of variants.properties as OxcNode[]) {
        if (p.type !== "Property" || p.kind !== "init" || p.method || p.shorthand) continue;
        const name = getStaticPropertyKeyName(p);
        const init = p.value as OxcNode;
        if (!name || init.type !== "ObjectExpression") continue;
        const props = objectField(init, "props");
        const note = objectField(init, "note");
        vs.push({
          name,
          props: props && props.type === "ObjectExpression" ? oneLine(text.slice(props.start, props.end)) : null,
          note: str(note) || null,
        });
      }
    }
    vs.sort((a, b) => a.name.localeCompare(b.name));
    const experimental = objectField(o, "experimental");
    return {
      id: str(objectField(o, "id")),
      title: str(objectField(o, "title")),
      file: relFile,
      experimental: experimental?.type === "Literal" && experimental.value === true,
      variants: vs,
      covers:
        covers && covers.type === "ArrayExpression"
          ? (covers.elements as (OxcNode | null)[]).map((e) => str(e)).filter(Boolean)
          : [],
    };
  };
  const visit = (node: OxcNode) => {
    if (node.type === "CallExpression") {
      const callee = node.callee as OxcNode;
      if (callee.type === "Identifier" && callee.name === "componentEntry") {
        const arg = (node.arguments as OxcNode[])[0];
        if (arg && arg.type === "ObjectExpression") out.push(readEntry(arg));
      }
    }
    forEachOxcChild(node, visit);
  };
  visit(parsed.program as unknown as OxcNode);
  return out;
}

if (!isMainThread && (workerData as Wave26WorkerData<string, string> | null)?.__wave26Worker === "gallery") {
  const { items, payload: srcRoot } = workerData as Wave26WorkerData<string, string>;
  const out: GalleryEntry[] = [];
  for (const file of items) {
    out.push(...parseGalleryFileEntries(file, readFileSync(file, "utf8"), srcRoot!));
  }
  parentPort!.postMessage(out);
}
