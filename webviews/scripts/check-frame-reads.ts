import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  isStringLiteral,
  lineIndexAt,
  logicalAncestorIndex,
  parseOxc,
  unwrapChain,
  walkOxcStack,
  type OxcNode,
  type ParsedOxcFile,
} from "./oxcAst";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

/** Reads of layout or of what a frame shows: in a frame callback they see the frame before its
 *  ResizeObservers and paint. */
const LAYOUT_READS = new Set([
  "getBoundingClientRect",
  "getClientRects",
  "getComputedStyle",
  "elementFromPoint",
  "scrollTop",
  "scrollLeft",
  "scrollHeight",
  "scrollWidth",
  "offsetTop",
  "offsetLeft",
  "offsetHeight",
  "offsetWidth",
  "clientHeight",
  "clientWidth",
  "innerText",
]);

function isFrameCall(node: OxcNode): boolean {
  if (node.type !== "CallExpression") return false;
  const callee = unwrapChain(node.callee as OxcNode | undefined);
  if (!callee) return false;
  if (callee.type === "Identifier" && callee.name === "requestAnimationFrame") return true;
  if (
    callee.type === "MemberExpression" &&
    !callee.computed &&
    (callee.property as OxcNode | undefined)?.type === "Identifier" &&
    (callee.property as OxcNode).name === "requestAnimationFrame"
  ) {
    return true;
  }
  return false;
}

function isFunction(node: OxcNode | undefined): boolean {
  return Boolean(
    node &&
    (node.type === "ArrowFunctionExpression" ||
      node.type === "FunctionExpression" ||
      node.type === "FunctionDeclaration"),
  );
}

/** The name a function is bound to: `function tick() {}`, `const tick = () => {}`. */
function boundName(fn: OxcNode, parent: OxcNode | undefined): string | undefined {
  if (fn.type === "FunctionDeclaration") return (fn.id as OxcNode | null)?.name as string | undefined;
  if (parent?.type === "VariableDeclarator" && (parent.id as OxcNode | undefined)?.type === "Identifier") {
    return (parent.id as OxcNode).name as string;
  }
  if (fn.type === "FunctionExpression") return (fn.id as OxcNode | null)?.name as string | undefined;
  return undefined;
}

/** A layout read directly in `fn`'s body (nested functions are their own callbacks), from position
 *  `after` on; writes such as `scroller.scrollTop = 0` are not reads. */
function readsLayout(fn: OxcNode, after = -1): boolean {
  let found = false;
  walkOxcStack(fn, (node, ancestors) => {
    if (found || (node !== fn && isFunction(node))) return false;
    let name: string | undefined;
    if (
      node.type === "MemberExpression" &&
      !node.computed &&
      (node.property as OxcNode | undefined)?.type === "Identifier"
    ) {
      name = (node.property as OxcNode).name as string;
    } else if (node.type === "Identifier") {
      const pi = logicalAncestorIndex(ancestors);
      const parent = pi >= 0 ? ancestors[pi] : undefined;
      if (parent?.type === "CallExpression" && unwrapChain(parent.callee as OxcNode | undefined) === node) {
        name = node.name as string;
      }
    }
    if (name && LAYOUT_READS.has(name)) {
      const pi = logicalAncestorIndex(ancestors);
      const parent = pi >= 0 ? ancestors[pi] : undefined;
      const written =
        parent?.type === "AssignmentExpression" && unwrapChain(parent.left as OxcNode | undefined) === node;
      if (!written && node.start >= after) found = true;
    }
  });
  return found;
}

const ASCII_UNICODE_ESCAPE = /\\u(?:00[0-7][0-9a-fA-F]|\{0*[0-7]?[0-9a-fA-F]\})/;

/**
 * Browser tests may not read layout inside a requestAnimationFrame callback or after awaiting one
 * (a frame callback runs before ResizeObservers and paint; the frame's promise resolves in its
 * microtask, still before paint). Use window.cmuxAfterPaint / window.cmuxPaintFrame from
 * test/support/paintedFrames.ts, or say why in a `// raf-read: <reason>` comment.
 */
export function checkFrameReadsSource(file: string, text: string, sharedAst?: ParsedOxcFile): string[] {
  if (!/from ["']playwright["']/.test(text)) return [];
  if (!text.includes("requestAnimationFrame") && !ASCII_UNICODE_ESCAPE.test(text)) return [];
  const source = sharedAst ?? parseOxc(file, text);
  const importsPlaywright = (source.program.body as unknown as OxcNode[]).some(
    (stmt) =>
      stmt.type === "ImportDeclaration" &&
      isStringLiteral(stmt.source as OxcNode | undefined) &&
      (stmt.source as OxcNode).value === "playwright",
  );
  if (!importsPlaywright) return [];
  const name = path.relative(root, file);
  let lines: string[] | undefined;
  const excused = (node: OxcNode) => {
    lines ??= text.split("\n");
    const line = lineIndexAt(source, node.start);
    return lines.slice(Math.max(0, line - 2), line + 1).some((each) => /\/\/ raf-read: \S/.test(each));
  };
  const errors: string[] = [];
  const flag = (node: OxcNode, what: string) => {
    if (excused(node)) return;
    const line = lineIndexAt(source, node.start) + 1;
    errors.push(
      `${name}:${line}: ${what}; read after the frame paints with window.cmuxAfterPaint or window.cmuxPaintFrame (installPaintedFrames from ./support/paintedFrames), or say why in a "// raf-read: <reason>" comment`,
    );
  };
  const firstParamName = (fn: OxcNode): string | undefined => {
    const first = (fn.params as OxcNode[] | undefined)?.[0];
    if (!first) return undefined;
    const target = first.type === "AssignmentPattern" ? (first.left as OxcNode) : first;
    return target.type === "Identifier" ? (target.name as string) : text.slice(target.start, target.end);
  };
  walkOxcStack(source.program as unknown as OxcNode, (node, ancestors) => {
    if (!isFrameCall(node)) return;
    const args = node.arguments as OxcNode[];
    const callback = args[0];
    if (callback && callback.type === "Identifier") {
      const cbName = callback.name as string;
      // A sampler: the call sits inside the function it schedules.
      for (let i = ancestors.length - 1; i >= 0; i--) {
        const up = ancestors[i]!;
        if (isFunction(up) && boundName(up, ancestors[i - 1]) === cbName) {
          flag(node, `samples every frame in a requestAnimationFrame callback (${cbName})`);
          break;
        }
      }
      // A frame awaiter: `const frame = () => new Promise((resolve) => requestAnimationFrame(resolve))`,
      // or the same wait over two frames, `requestAnimationFrame(() => requestAnimationFrame(resolve))`.
      let execIdx = ancestors.length - 1;
      while (execIdx >= 0 && !(isFunction(ancestors[execIdx]) && firstParamName(ancestors[execIdx]!) === cbName)) {
        execIdx--;
      }
      const executor = execIdx >= 0 ? ancestors[execIdx] : undefined;
      const promiseIdx = execIdx - 1;
      const promise = promiseIdx >= 0 ? ancestors[promiseIdx] : undefined;
      if (
        executor &&
        isFunction(executor) &&
        firstParamName(executor) === cbName &&
        promise &&
        promise.type === "NewExpression" &&
        text.slice((promise.callee as OxcNode).start, (promise.callee as OxcNode).end) === "Promise"
      ) {
        let ownerIdx = promiseIdx - 1;
        while (ownerIdx >= 0 && !isFunction(ancestors[ownerIdx])) ownerIdx--;
        const owner = ownerIdx >= 0 ? ancestors[ownerIdx] : undefined;
        const ownerName = owner ? boundName(owner, ancestors[ownerIdx - 1]) : undefined;
        const promiseParent = promiseIdx > 0 ? ancestors[promiseIdx - 1] : undefined;
        if (owner && ownerName) {
          flag(node, `awaits a frame in ${ownerName}(), so its caller reads before the frame paints`);
        } else if (owner && promiseParent?.type === "AwaitExpression" && readsLayout(owner, promiseParent.end)) {
          // `await new Promise(...)` then a read: the read runs in a microtask of the frame's callbacks.
          // A read before the wait is of the frame before.
          flag(node, "awaits a frame and then reads layout before the frame paints");
        }
      }
    } else if (callback && isFunction(callback) && readsLayout(callback)) {
      flag(node, "reads layout in a requestAnimationFrame callback");
    }
  });
  return errors;
}
