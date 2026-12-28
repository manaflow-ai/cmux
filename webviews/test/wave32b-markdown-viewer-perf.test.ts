// Wave 32B regression tests for Markdown viewer hot paths:
// - O(1)/O(log M) DecorationSet.forChild indexing and tail-append redecorate identity reuse (redecorate.ts)
// - O(1) backward topBlockAt / blocksAround and chunk-scoped nodesBetween traversal (redecorate.ts)
// - Pre-stamped Milkdown heading ids during load/loadInSlices so headingIdPlugin dispatches 0 secondary steps
// - O(1) MarkdownEditor.snapshot() baselineDoc cache, incremental definition-line check, and incremental onRunnable
// - Deferred intermediate-slice outline updates and memoized OutlineRail
import { afterAll, afterEach, beforeAll, describe, expect, setDefaultTimeout, test } from "bun:test";
import { Decoration, DecorationSet } from "@milkdown/kit/prose/view";
import type { Node as ProseNode } from "@milkdown/kit/prose/model";
import { JSDOM } from "jsdom";
import type { MarkdownEditor as Editor } from "../src/pages/markdown/editor";
import { blocksAround, changedBlocks, decorateAll, redecorate, topBlockAt } from "../src/pages/markdown/redecorate";
import { isHeadingIdSync } from "../src/pages/markdown/commonmarkSync";
import { OutlineRail } from "../src/pages/markdown/OutlineRail";

setDefaultTimeout(60_000);

let dom: JSDOM;
let MarkdownEditor: typeof Editor;
const savedGlobals: Array<[string, boolean, unknown]> = [];

beforeAll(async () => {
  dom = new JSDOM("<!doctype html><body></body>", { pretendToBeVisual: true });
  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "navigator",
    "HTMLElement",
    "Node",
    "Element",
    "getComputedStyle",
    "MutationObserver",
    "DOMParser",
    "Text",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "KeyboardEvent",
    "MouseEvent",
    "Event",
  ] as const;
  for (const key of keys) {
    savedGlobals.push([key, key in scope, scope[key]]);
    scope[key] = (dom.window as unknown as Record<string, unknown>)[key];
  }
  savedGlobals.push(["ResizeObserver", "ResizeObserver" in scope, scope.ResizeObserver]);
  scope.ResizeObserver = class {
    observe() {}
    unobserve() {}
    disconnect() {}
  };
  const box = () => ({ left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0, x: 0, y: 0, toJSON: () => ({}) });
  const rects = () => Object.assign([box()], { item: () => box() });
  for (const prototype of [dom.window.Range.prototype, dom.window.Element.prototype] as unknown as Array<
    Record<string, unknown>
  >) {
    prototype.getClientRects = rects;
    prototype.getBoundingClientRect = box;
  }
  (dom.window.document as unknown as { elementFromPoint: () => null }).elementFromPoint = () => null;
  ({ MarkdownEditor } = await import("../src/pages/markdown/editor"));
});

afterAll(() => {
  const scope = globalThis as Record<string, unknown>;
  for (const [key, had, value] of savedGlobals) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

const editors: Editor[] = [];
afterEach(async () => {
  for (const editor of editors.splice(0)) await editor.destroy();
  document.body.innerHTML = "";
});

async function createEditor(options?: {
  onRunnable?: (runnable: boolean) => void;
  onOutline?: (headings: readonly { slug: string; text: string; level: number; pos: number }[]) => void;
}): Promise<Editor> {
  const root = document.createElement("div");
  document.body.append(root);
  const next = new MarkdownEditor({
    root,
    host: {
      openLink: () => {},
      imageURL: (src) => src,
      label: (key) => key,
      githubRepository: "owner/repo",
      links: {
        resolved: () => ({ exists: true }),
        requestLinks: () => {},
        linkLabel: (key) => key,
      },
    },
    onRunnable: options?.onRunnable,
    onOutline: options?.onOutline,
  });
  editors.push(next);
  await next.create();
  return next;
}

describe("wave 32b markdown viewer optimizations", () => {
  test("topBlockAt and blocksAround match doc.resolve at every position including boundaries", async () => {
    const editor = await createEditor();
    const text = Array.from({ length: 40 }, (_, i) => `## Heading ${i}\n\nParagraph ${i} body text.\n`).join("\n");
    editor.load(text);
    editor.settle();
    const doc = editor.editorView()!.state.doc;

    for (let pos = 0; pos <= doc.content.size; pos++) {
      const resolved = doc.resolve(pos);
      const expectedFrom = resolved.depth ? resolved.before(1) : resolved.pos;
      const expectedTo = resolved.depth ? resolved.after(1) : resolved.pos;
      expect(blocksAround(doc, pos, pos)).toEqual({ from: expectedFrom, to: expectedTo });
      if (pos < doc.content.size) {
        const block = topBlockAt(doc, pos)!;
        expect(block).not.toBeNull();
        expect(block.start).toBeLessThanOrEqual(pos);
        expect(pos).toBeLessThan(block.end);
        expect(block.index).toBe(resolved.index(0));
      }
    }
    expect(blocksAround(doc, 2, doc.content.size - 2)).toEqual({ from: 0, to: doc.content.size });
  });

  test("decorateAll indexes forChild to match DecorationSet.prototype.forChild in sequential and random orders", async () => {
    const editor = await createEditor();
    // 100 sections => > 30 decorated list blocks so indexForChild activates (threshold > 8 children).
    const text = Array.from({ length: 100 }, (_, i) => `## Section ${i}\n\nParagraph ${i}\n\n- [ ] task ${i}\n\n`).join(
      "",
    );
    editor.load(text);
    editor.settle();
    const doc = editor.editorView()!.state.doc;

    let scopeVisits = 0;
    const set = decorateAll(doc, (from, to, scope) => {
      const out: Decoration[] = [];
      scope.nodesBetween(from, to, (node, pos) => {
        scopeVisits += 1;
        if (node.type.name === "list_item" && node.attrs.checked != null) {
          out.push(Decoration.widget(pos + 2, () => document.createElement("span"), { side: -1 }));
        }
        return !node.isTextblock;
      });
      return out;
    });

    // Chunk-scoped traversal visits each top-level block once rather than rescanning from child 0 per chunk.
    expect(scopeVisits).toBeLessThan(doc.childCount * 3);
    expect(Object.hasOwn(set, "forChild")).toBe(true);

    const blocks: Array<{ offset: number; node: ProseNode }> = [];
    doc.forEach((node, offset) => blocks.push({ offset, node }));

    // Sequential ascending pass (monotonic cursor fast path).
    for (const { offset, node } of blocks) {
      const actual = set.forChild(offset, node);
      const expected = DecorationSet.prototype.forChild.call(set, offset, node);
      expect((actual as unknown as { eq(other: unknown): boolean }).eq(expected)).toBe(true);
    }

    // Reverse pass (binary search fallback).
    for (let i = blocks.length - 1; i >= 0; i--) {
      const { offset, node } = blocks[i]!;
      const actual = set.forChild(offset, node);
      const expected = DecorationSet.prototype.forChild.call(set, offset, node);
      expect((actual as unknown as { eq(other: unknown): boolean }).eq(expected)).toBe(true);
    }

    // Tail-only append with no new decorations reuses the exact DecorationSet instance (zero map/copy).
    const view = editor.editorView()!;
    const tr = view.state.tr.insert(
      doc.content.size,
      view.state.schema.nodes.paragraph!.create(null, view.state.schema.text("plain tail paragraph")),
    );
    const updated = redecorate(set, tr, changedBlocks(tr), (from, to, scope) => {
      const out: Decoration[] = [];
      scope.nodesBetween(from, to, (node, pos) => {
        if (node.type.name === "list_item" && node.attrs.checked != null) {
          out.push(Decoration.widget(pos + 2, () => document.createElement("span"), { side: -1 }));
        }
        return !node.isTextblock;
      });
      return out;
    });
    expect(updated).toBe(set);
  });

  test("load and multi-slice load pre-stamp heading ids with zero secondary headingIdPlugin dispatches", async () => {
    const editor = await createEditor();
    const view = editor.editorView()!;
    let headingIdSyncDispatches = 0;
    const origDispatch = view.dispatch.bind(view);
    view.dispatch = (tr) => {
      if (isHeadingIdSync(tr)) headingIdSyncDispatches += 1;
      origDispatch(tr);
    };

    // > 16 KB so loadInSlices runs multiple slices, with repeated headings and nested blockquote headings.
    const sections = Array.from(
      { length: 120 },
      (_, i) =>
        `## Repeated ${i % 5}\n\nParagraph ${i} with **bold** and [link](https://example.com/${i}).\n\n` +
        `> ### Nested ${i % 3}\n\n- item ${i}\n\n`,
    ).join("");
    editor.load(sections);
    editor.settle();

    expect(headingIdSyncDispatches).toBe(0);

    // Verify every heading has the exact Milkdown id sequence (first gets base, repeats get base-#n).
    const seen = new Map<string, number>();
    const ids: string[] = [];
    view.state.doc.descendants((node) => {
      if (node.type.name === "heading") {
        const text = node.textContent;
        const base = text.toLowerCase().replace(/\s+/g, "-");
        const count = (seen.get(base) ?? 0) + 1;
        seen.set(base, count);
        const expected = count === 1 ? base : `${base}-#${count}`;
        expect(node.attrs.id).toBe(expected);
        ids.push(String(node.attrs.id));
      }
      return !node.isTextblock;
    });
    expect(ids.length).toBe(240);
  });

  test("snapshot() caches unedited baseline by doc identity, and load() catches appended reference definitions", async () => {
    const editor = await createEditor();
    const initial = "# Title\n\nSee [example][ref] later.\n\nParagraph 2.\n";
    editor.load(initial);
    editor.settle();

    const firstSnap = editor.snapshot();
    const secondSnap = editor.snapshot();
    expect(secondSnap).toBe(firstSnap);
    expect(firstSnap.text).toBe(initial);

    // Appending a reference definition must invalidate the incremental fast path and resolve `[example][ref]`.
    const withDef = `${initial}\n[ref]: https://example.com/resolved\n`;
    editor.load(withDef);
    editor.settle();

    const doc = editor.editorView()!.state.doc;
    let foundHref = "" as string;
    doc.descendants((node) => {
      for (const mark of node.marks) {
        if (mark.type.name === "link") foundHref = String(mark.attrs.href ?? "");
      }
      return true;
    });
    expect(foundHref).toBe("https://example.com/resolved");
    expect(editor.snapshot().text).toBe(withDef);
  });

  test("incremental onRunnable tracks shell blocks across append and removal reloads", async () => {
    const states: boolean[] = [];
    const editor = await createEditor({ onRunnable: (runnable) => states.push(runnable) });

    const base = "# Doc\n\n```ts\nconst x = 1;\n```\n\nParagraph.\n";
    editor.load(base);
    expect(states.at(-1)).toBe(false);

    // Append plain prose: stays false without full-doc scan.
    const withProse = `${base}\nMore prose.\n`;
    editor.load(withProse);
    expect(states.at(-1)).toBe(false);

    // Append runnable shell block: flips to true.
    const withShell = `${withProse}\n\`\`\`sh\necho hello\n\`\`\`\n`;
    editor.load(withShell);
    expect(states.at(-1)).toBe(true);

    // Append more prose after shell block: stays true.
    const withMoreProse = `${withShell}\nTail prose.\n`;
    editor.load(withMoreProse);
    expect(states.at(-1)).toBe(true);

    // Remove shell block: flips back to false.
    editor.load(withProse);
    expect(states.at(-1)).toBe(false);
  });

  test("OutlineRail is memoized so unrelated parent re-renders skip re-rendering outline rows", () => {
    expect((OutlineRail as unknown as { $$typeof?: symbol }).$$typeof).toBe(Symbol.for("react.memo"));
  });
});
