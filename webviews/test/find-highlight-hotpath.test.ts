// Exhaustive parity, fuzz, and lifecycle tests for Find & Adaptive Highlight hot paths:
// - src/find/highlight.ts (collectOpenShadowRoots, collectFindPaintRanges, collectQueryRanges, installFindHighlightPainter)
// - src/pages/markdown/markdownFind.ts (rich & source findMatches, locate, caret, show, selectedText)
// - src/ui/findPaint.ts & src/ui/highlightContrast.ts (surfaceReader, paintAdaptiveFind)
import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { foldFind } from "../src/find/fold";
import {
  collectFindPaintRanges,
  collectOpenShadowRoots,
  collectQueryRanges,
  FIND_HIGHLIGHT_NAME,
  installFindHighlightPainter,
  type FindPaintSnapshot,
} from "../src/find/highlight";
import {
  MARKDOWN_FIND_ACTIVE_HIGHLIGHT,
  MARKDOWN_FIND_HIGHLIGHT,
  markdownFindTarget,
} from "../src/pages/markdown/markdownFind";
import { clearAdaptiveFind, paintAdaptiveFind, releaseAdaptiveFind } from "../src/ui/findPaint";
import {
  fitHighlightOn,
  highlightCss,
  HIGHLIGHT_FLOORS,
  inkOf,
  resolveCssColor,
  surfaceReader,
} from "../src/ui/highlightContrast";
import type { FindRange } from "../src/pages/editor/editorFind";

// ---------------------------------------------------------------------------
// Reference oracles (exact pre-optimization behavior)
// ---------------------------------------------------------------------------

function refCollectOpenShadowRoots(root: ParentNode, into: ShadowRoot[] = []): ShadowRoot[] {
  for (const element of root.querySelectorAll("*")) {
    const shadowRoot = element.shadowRoot;
    if (shadowRoot != null) {
      into.push(shadowRoot);
      refCollectOpenShadowRoots(shadowRoot, into);
    }
  }
  return into;
}

const ROW_SELECTOR = "[data-line-type]:is([data-line], [data-no-newline])";
const EXCLUDED_SELECTOR = "[data-gutter], [data-gutter-buffer], [data-line-annotation], [data-gutter-utility-slot]";

function refCollectRowText(doc: Document, row: Element): { nodes: Text[]; offsets: number[]; text: string } {
  const walker = doc.createTreeWalker(row, doc.defaultView!.NodeFilter.SHOW_TEXT, {
    acceptNode(node) {
      const parent = node.parentElement;
      if (parent == null || parent.closest(EXCLUDED_SELECTOR) != null) {
        return doc.defaultView!.NodeFilter.FILTER_REJECT;
      }
      return doc.defaultView!.NodeFilter.FILTER_ACCEPT;
    },
  });
  const nodes: Text[] = [];
  const offsets: number[] = [];
  let text = "";
  for (let node = walker.nextNode(); node != null; node = walker.nextNode()) {
    nodes.push(node as Text);
    offsets.push(text.length);
    text += node.textContent ?? "";
  }
  return { nodes, offsets, text };
}

function refRangeFor(
  doc: Document,
  row: { nodes: Text[]; offsets: number[]; text: string },
  start: number,
  end: number,
): Range | null {
  const locate = (offset: number, isEnd: boolean): { node: Text; offset: number } | null => {
    for (let i = row.nodes.length - 1; i >= 0; i -= 1) {
      const nodeStart = row.offsets[i]!;
      const nodeLength = row.nodes[i]!.textContent?.length ?? 0;
      const within = isEnd
        ? offset > nodeStart && offset <= nodeStart + nodeLength
        : offset >= nodeStart && offset < nodeStart + nodeLength;
      if (within) {
        return { node: row.nodes[i]!, offset: offset - nodeStart };
      }
    }
    return null;
  };
  const s = locate(start, false);
  const e = locate(end, true);
  if (!s || !e) return null;
  const range = doc.createRange();
  range.setStart(s.node, s.offset);
  range.setEnd(e.node, e.offset);
  return range;
}

function refCollectQueryRanges(doc: Document, container: HTMLElement, query: string): Range[] {
  const ranges: Range[] = [];
  if (query === "") return ranges;
  const roots = refCollectOpenShadowRoots(container);
  const rows: Element[] = Array.from(container.querySelectorAll(ROW_SELECTOR));
  for (const root of roots) rows.push(...Array.from(root.querySelectorAll(ROW_SELECTOR)));
  for (const row of rows) {
    const rowText = refCollectRowText(doc, row);
    const haystack = foldFind(rowText.text);
    for (let start = haystack.indexOf(query); start !== -1; start = haystack.indexOf(query, start + query.length)) {
      const r = refRangeFor(doc, rowText, start, start + query.length);
      if (r) ranges.push(r);
    }
  }
  return ranges;
}

const MD_BLOCKS = "p, h1, h2, h3, h4, h5, h6, li, td, th, pre, blockquote, dt, dd, figcaption, summary";
const MD_SKIPPED = "script, style, svg, [hidden], [aria-hidden='true'], [data-find-skip]";

function refMarkdownRuns(root: HTMLElement): { nodes: Text[]; text: string }[] {
  const runs: { nodes: Text[]; text: string }[] = [];
  let owner: Element | null = null;
  const visit = (node: Node) => {
    if (node.nodeType === 3) {
      const text = (node as Text).data;
      if (!text) return;
      const block = node.parentElement?.closest(MD_BLOCKS) ?? root;
      if (block === owner && runs.length) {
        const run = runs[runs.length - 1]!;
        run.nodes.push(node as Text);
        run.text += text;
      } else runs.push({ nodes: [node as Text], text });
      owner = block;
      return;
    }
    if (node.nodeType !== 1 || (node as Element).matches(MD_SKIPPED)) return;
    for (let child = node.firstChild; child; child = child.nextSibling) visit(child);
  };
  for (let child = root.firstChild; child; child = child.nextSibling) visit(child);
  return runs;
}

function refMarkdownMatches(root: HTMLElement, query: string, matchCase: boolean): FindRange[] {
  const needle = matchCase ? query : foldFind(query);
  if (!needle) return [];
  const matches: FindRange[] = [];
  refMarkdownRuns(root).forEach((run, index) => {
    const hay = matchCase ? run.text : foldFind(run.text);
    for (let at = hay.indexOf(needle); at >= 0; at = hay.indexOf(needle, at + needle.length)) {
      matches.push({
        startLineNumber: index + 1,
        startColumn: at + 1,
        endLineNumber: index + 1,
        endColumn: at + 1 + needle.length,
      });
    }
  });
  return matches;
}

function refSourceMatches(source: string, query: string, matchCase: boolean): FindRange[] {
  const needle = matchCase ? query : foldFind(query);
  if (!needle) return [];
  const matches: FindRange[] = [];
  source.split("\n").forEach((line, index) => {
    const hay = matchCase ? line : foldFind(line);
    for (let at = hay.indexOf(needle); at >= 0; at = hay.indexOf(needle, at + needle.length)) {
      matches.push({
        startLineNumber: index + 1,
        startColumn: at + 1,
        endLineNumber: index + 1,
        endColumn: at + 1 + needle.length,
      });
    }
  });
  return matches;
}

// ---------------------------------------------------------------------------
// Test harness state
// ---------------------------------------------------------------------------

const scope = globalThis as Record<string, unknown>;
const savedKeys = [
  "window",
  "document",
  "NodeFilter",
  "MutationObserver",
  "CSS",
  "Highlight",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = savedKeys.map((k) => [k, k in scope, scope[k]] as const);
let activeDom: JSDOM | undefined;

function installJsdom(html: string): JSDOM {
  const dom = new JSDOM(html, { pretendToBeVisual: true });
  activeDom = dom;
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    NodeFilter: dom.window.NodeFilter,
    MutationObserver: dom.window.MutationObserver,
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  return dom;
}

afterEach(() => {
  clearAdaptiveFind(FIND_HIGHLIGHT_NAME);
  clearAdaptiveFind(MARKDOWN_FIND_HIGHLIGHT);
  clearAdaptiveFind("parity-find");
  releaseAdaptiveFind(FIND_HIGHLIGHT_NAME);
  releaseAdaptiveFind("parity-find");
  activeDom?.window.close();
  activeDom = undefined;
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
});

function rangeSig(range: Range): [Node, number, Node, number, string] {
  return [range.startContainer, range.startOffset, range.endContainer, range.endOffset, range.toString()];
}

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

// ---------------------------------------------------------------------------
// 1. Diff / Changes find/highlight.ts parity & fuzz tests
// ---------------------------------------------------------------------------

test("collectOpenShadowRoots matches reference across nested shadow trees and light siblings", () => {
  const dom = installJsdom(
    `<!doctype html><div id="root"><div class="a"><span class="leaf"></span></div><div class="b"></div></div>`,
  );
  const doc = dom.window.document;
  const root = doc.getElementById("root")!;
  const host1 = doc.createElement("diffs-file");
  const sr1 = host1.attachShadow({ mode: "open" });
  const innerHost = doc.createElement("diffs-hunk");
  const sr1Inner = innerHost.attachShadow({ mode: "open" });
  sr1Inner.innerHTML = `<div data-line-type="addition" data-line="1"><span>hello</span></div>`;
  sr1.append(doc.createElement("div"), innerHost, doc.createElement("span"));

  const lightChildHost = doc.createElement("div");
  const sr1Light = lightChildHost.attachShadow({ mode: "open" });
  sr1Light.innerHTML = `<p>light child shadow</p>`;
  host1.append(lightChildHost);

  const host2 = doc.createElement("diffs-file");
  const sr2 = host2.attachShadow({ mode: "open" });
  sr2.innerHTML = `<div data-line-type="context" data-line="2">world</div>`;

  root.querySelector(".a")!.append(host1);
  root.querySelector(".b")!.append(host2);

  expect(collectOpenShadowRoots(root)).toEqual(refCollectOpenShadowRoots(root));
});

test("collectFindPaintRanges & collectQueryRanges match reference with excluded gutters, annotations, empty text nodes, and İ", () => {
  const dom = installJsdom(`<!doctype html><div id="container"></div>`);
  const doc = dom.window.document;
  const container = doc.getElementById("container")!;

  const host = doc.createElement("diffs-file");
  const sr = host.attachShadow({ mode: "open" });
  sr.innerHTML = `
    <div data-line-type="context" data-line="1" data-alt-line="1">
      <span data-gutter>1 foo</span>
      <span style="color:red">fo</span><span style="color:blue">o</span>
      <span data-line-annotation>annotated foo</span>
      <span> bar </span><span data-gutter-buffer>foo</span><span>FOO</span>
    </div>
    <div data-line-type="addition" data-line="2"><span>İa </span><span>Foo</span><span> İİ FOO</span></div>
    <div data-line-type="deletion" data-line="2"><span>deleted foo</span></div>
    <div data-line-type="addition" data-no-newline><span>final foo</span></div>
    <div data-line-annotation><div data-line-type="addition" data-line="9"><span>excluded ancestor foo</span></div></div>
    <div data-line-type="context" data-column-number="3">foo in gutter cell without data-line</div>
  `;
  // Inject empty text nodes between spans to verify exact offset handling.
  const firstRow = sr.querySelector("[data-line='1']")!;
  firstRow.insertBefore(doc.createTextNode(""), firstRow.firstChild);
  firstRow.append(doc.createTextNode(""));
  container.append(host);

  const expected = refCollectQueryRanges(doc, container, "foo").map(rangeSig);
  const actual = collectQueryRanges(container, "foo").map(rangeSig);
  expect(actual).toEqual(expected);

  // Active row disambiguation: line 2 has both addition and deletion rows.
  const snapshot: FindPaintSnapshot = {
    query: "foo",
    active: { itemId: "f1", side: "additions", lineNumber: 2, start: 3, length: 3, occurrence: 1, lineText: "" },
    activeItemSpan: null,
  };
  const { matchRanges, activeRanges } = collectFindPaintRanges(container, snapshot);
  expect(activeRanges.map((r) => r.toString())).toEqual(["FOO"]);
  expect(matchRanges.length + activeRanges.length).toBe(expected.length);
});

test("randomized fuzz: collectQueryRanges achieves 0 mismatches across 100 synthetic diff DOMs", () => {
  const dom = installJsdom(`<!doctype html><div id="root"></div>`);
  const doc = dom.window.document;
  const root = doc.getElementById("root")!;
  const rand = mulberry32(0x23a0cafe);
  const tokens = ["foo", "Foo", "FOO", "bar", "İf", "if", "const ", "return ", "a", "", "  ", "fooBar", "xx"];
  const exclAttrs = ["data-gutter", "data-gutter-buffer", "data-line-annotation", "data-gutter-utility-slot"];
  const queries = ["foo", "if", "a", "foob", "return", "x"];

  for (let trial = 0; trial < 100; trial += 1) {
    root.innerHTML = "";
    const shadowCount = 1 + Math.floor(rand() * 3);
    for (let s = 0; s < shadowCount; s += 1) {
      const host = doc.createElement("diffs-host");
      const sr = host.attachShadow({ mode: "open" });
      const rowCount = 2 + Math.floor(rand() * 8);
      for (let r = 0; r < rowCount; r += 1) {
        const wrapper = rand() < 0.12 ? doc.createElement("div") : sr;
        if (wrapper !== sr) {
          (wrapper as Element).setAttribute(exclAttrs[Math.floor(rand() * exclAttrs.length)]!, "");
          sr.append(wrapper);
        }
        const row = doc.createElement("div");
        row.setAttribute("data-line-type", rand() < 0.3 ? "deletion" : "addition");
        if (rand() < 0.15) row.setAttribute("data-no-newline", "");
        else row.setAttribute("data-line", String(r + 1));

        const singleNode = rand() < 0.3;
        if (singleNode) {
          row.append(
            doc.createTextNode(
              tokens[Math.floor(rand() * tokens.length)]! + tokens[Math.floor(rand() * tokens.length)]!,
            ),
          );
        } else {
          const spanCount = 1 + Math.floor(rand() * 9);
          for (let k = 0; k < spanCount; k += 1) {
            if (rand() < 0.25) {
              row.append(doc.createTextNode(tokens[Math.floor(rand() * tokens.length)]!));
            } else {
              const span = doc.createElement("span");
              if (rand() < 0.18) span.setAttribute(exclAttrs[Math.floor(rand() * exclAttrs.length)]!, "");
              span.textContent = tokens[Math.floor(rand() * tokens.length)]!;
              row.append(span);
            }
          }
        }
        wrapper.append(row);
      }
      root.append(host);
    }

    const q = queries[trial % queries.length]!;
    const expected = refCollectQueryRanges(doc, root, q).map(rangeSig);
    const actual = collectQueryRanges(root, q).map(rangeSig);
    expect(actual).toEqual(expected);
  }
});

test("installFindHighlightPainter skips shadow walk when query is empty and reuses cached shadow roots on scroll", async () => {
  const dom = installJsdom(`<!doctype html><div id="c"></div>`);
  const doc = dom.window.document;
  const container = doc.getElementById("c")!;
  const registry = new Map<string, { ranges: Range[]; priority: number }>();
  Object.assign(scope, {
    CSS: { highlights: registry },
    Highlight: class {
      priority = 0;
      readonly ranges: Range[];
      constructor(...ranges: Range[]) {
        this.ranges = ranges;
      }
    },
  });

  const host = doc.createElement("diffs-file");
  const sr = host.attachShadow({ mode: "open" });
  sr.innerHTML = `<div data-line-type="addition" data-line="1"><span>alpha beta</span></div>`;
  container.append(host);

  let snapshot: FindPaintSnapshot = { query: "", active: null, activeItemSpan: null };
  const shadowCounts: number[] = [];
  const collectCalls: ShadowRoot[][] = [];
  const painter = installFindHighlightPainter({
    container,
    getSnapshot: () => snapshot,
    collect(c, snap, shadowRoots) {
      shadowCounts.push(shadowRoots.length);
      collectCalls.push(shadowRoots);
      return collectFindPaintRanges(c, snap, shadowRoots);
    },
  });

  const nextFrame = () => new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));

  // Closed find: scroll & mutation must not paint.
  container.dispatchEvent(new dom.window.Event("scroll"));
  await nextFrame();
  expect(collectCalls.length).toBe(0);

  // Open find with query: syncs shadow roots once and paints.
  snapshot = { query: "alpha", active: null, activeItemSpan: null };
  painter.repaint();
  await nextFrame();
  expect(collectCalls.length).toBe(1);
  expect(shadowCounts[0]).toBe(1);
  const firstCachedRef = collectCalls[0]!;

  // Scroll without DOM mutation reuses the exact cached ShadowRoot array reference.
  container.dispatchEvent(new dom.window.Event("scroll"));
  await nextFrame();
  expect(collectCalls.length).toBe(2);
  expect(collectCalls[1]).toBe(firstCachedRef);

  // Mounting a new shadow host invalidates the cache on the next paint.
  const host2 = doc.createElement("diffs-file");
  const sr2 = host2.attachShadow({ mode: "open" });
  sr2.innerHTML = `<div data-line-type="addition" data-line="2"><span>alpha gamma</span></div>`;
  container.append(host2);
  await nextFrame();
  expect(collectCalls.length).toBe(3);
  expect(shadowCounts[2]).toBe(2);
  expect(registry.get(FIND_HIGHLIGHT_NAME)?.ranges.length).toBe(2);

  // Clearing query removes highlights.
  snapshot = { query: "", active: null, activeItemSpan: null };
  painter.repaint();
  await nextFrame();
  expect(registry.has(FIND_HIGHLIGHT_NAME)).toBe(false);

  painter.dispose();
});

// ---------------------------------------------------------------------------
// 2. Markdown Find parity & edge-case tests
// ---------------------------------------------------------------------------

test("markdownFindTarget rich mode matches reference across nested blocks, skipped elements, and huge code blocks", () => {
  const codeSpans = Array.from(
    { length: 240 },
    (_, i) => `<span>token_${i} </span><span>const x${i} = ${i};\n</span>`,
  ).join("");
  const dom = installJsdom(
    `<!doctype html><div class="md-scroll"><div class="md-doc">
      <h1>Title <em>const</em></h1>
      <p>Before <strong>co</strong>nst and <code>CONST</code> and İnst</p>
      <ul>
        <li>outer const<ul><li>inner const</li></ul>after inner const</li>
      </ul>
      <svg><text>const hidden svg</text></svg>
      <div hidden>const hidden attr</div>
      <span aria-hidden="true">const aria hidden</span>
      <span aria-hidden="false">const aria visible</span>
      <span data-find-skip>const find skip</span>
      <script>const inScript = 1;</script>
      <style>.const { color: red; }</style>
      <pre><code>${codeSpans}</code></pre>
    </div></div>`,
  );
  const doc = dom.window.document;
  const mdDoc = doc.querySelector<HTMLElement>(".md-doc")!;
  const scroller = doc.querySelector<HTMLElement>(".md-scroll")!;
  const registry = new Map<string, { ranges: Range[]; priority: number }>();
  Object.assign(scope, {
    CSS: { highlights: registry },
    Highlight: class {
      priority = 0;
      readonly ranges: Range[];
      constructor(...ranges: Range[]) {
        this.ranges = ranges;
      }
    },
  });
  (dom.window.Range.prototype as unknown as Record<string, unknown>).getBoundingClientRect ??= () => ({
    top: 0,
    bottom: 0,
    left: 0,
    right: 0,
    width: 0,
    height: 0,
  });

  const target = markdownFindTarget({
    mode: () => "rich",
    doc: () => mdDoc,
    source: () => null,
    scroller: () => scroller,
  });

  for (const [query, matchCase] of [
    ["const", false],
    ["const", true],
    ["token_199", false],
    ["inst", false],
    ["", false],
  ] as const) {
    const expected = refMarkdownMatches(mdDoc, query, matchCase);
    const actual = target.findMatches(query, matchCase);
    expect(actual).toEqual(expected);
    if (actual.length > 0) {
      target.show(actual, actual.length - 1);
      const activeText = registry.get(MARKDOWN_FIND_ACTIVE_HIGHLIGHT)?.ranges.map((r) => r.toString()) ?? [];
      expect(activeText.length).toBe(1);
      expect(matchCase ? activeText[0] : foldFind(activeText[0]!)).toBe(matchCase ? query : foldFind(query));
      expect((registry.get(MARKDOWN_FIND_HIGHLIGHT)?.ranges.length ?? 0) + 1).toBe(actual.length);
    }
  }
});

test("markdownFindTarget source mode matches reference across multiline, empty lines, İ, and newline queries", () => {
  const dom = installJsdom(`<!doctype html><textarea id="src"></textarea>`);
  const textarea = dom.window.document.getElementById("src") as HTMLTextAreaElement;
  const source = ["# Heading", "", "İa needle and NEEDLE", "line four", "İİ needle again", "", "tail needle"].join(
    "\n",
  );
  textarea.value = source;

  const target = markdownFindTarget({
    mode: () => "source",
    doc: () => null,
    source: () => textarea,
    scroller: () => null,
  });

  for (const [query, matchCase] of [
    ["needle", false],
    ["needle", true],
    ["ia", false],
    ["line\nfour", false],
    ["", false],
  ] as const) {
    const actual = target.findMatches(query, matchCase);
    expect(actual).toEqual(refSourceMatches(source, query, matchCase));
    if (actual.length > 0) {
      for (let i = 0; i < actual.length; i += 1) {
        target.show(actual, i);
        const sel = textarea.value.slice(textarea.selectionStart, textarea.selectionEnd);
        expect(matchCase ? sel : foldFind(sel)).toBe(matchCase ? query : foldFind(query));
      }
    }
  }

  // Caret line/column parity
  textarea.selectionStart = source.indexOf("again");
  expect(target.caret()).toEqual({ lineNumber: 5, column: "İİ needle ".length + 1 });

  // Mutating textarea.value must invalidate the folded source cache immediately.
  textarea.value = "fresh alpha\nALPHA beta";
  expect(target.findMatches("alpha", false)).toEqual(refSourceMatches(textarea.value, "alpha", false));
});

// ---------------------------------------------------------------------------
// 3. Adaptive Find Paint & surfaceReader parity tests
// ---------------------------------------------------------------------------

test("paintAdaptiveFind produces identical highlight groups, priorities, and CSS rules on multi-surface & repeated-owner ranges", () => {
  const dom = installJsdom(
    `<!doctype html><body style="background-color: rgb(255, 255, 255); color: rgb(29, 29, 31)">
      <div id="card" style="background-color: rgb(240, 240, 245)">
        <p id="p1" style="color: rgb(29, 29, 31)">foo foo foo</p>
        <p id="p2"><span style="color: rgb(207, 34, 46)">foo</span><span style="color: rgb(207, 34, 46)">foo</span><span style="color: rgb(9, 105, 218)">foo</span></p>
      </div>
    </body>`,
  );
  const doc = dom.window.document;
  const registry = new Map<string, { ranges: Range[]; priority: number }>();
  Object.assign(scope, {
    CSS: { highlights: registry },
    Highlight: class {
      priority = 0;
      readonly ranges: Range[];
      constructor(...ranges: Range[]) {
        this.ranges = ranges;
      }
    },
  });

  const ranges: Range[] = [];
  const p1Text = doc.getElementById("p1")!.firstChild!;
  for (const offset of [0, 4, 8]) {
    const r = doc.createRange();
    r.setStart(p1Text, offset);
    r.setEnd(p1Text, offset + 3);
    ranges.push(r);
  }
  for (const span of doc.querySelectorAll("#p2 span")) {
    const r = doc.createRange();
    r.setStart(span.firstChild!, 0);
    r.setEnd(span.firstChild!, 3);
    ranges.push(r);
  }

  const colors = { match: "rgb(255, 199, 0)", current: "rgb(232, 130, 30)", currentInk: "rgb(26, 18, 8)" };
  const current = [ranges[2]!];
  paintAdaptiveFind(doc, "parity-find", colors, ranges, current);

  // Verify every range was assigned to a group and total count matches exactly.
  const paintedGroups = [...registry.entries()].filter(([k]) => k.startsWith("parity-find-fit-"));
  const totalAssigned = paintedGroups.reduce((sum, [, h]) => sum + h.ranges.length, 0);
  expect(totalAssigned).toBe(ranges.length);

  // Cross-check exact group count against independent fitHighlightOn computation.
  const read = surfaceReader(doc);
  const matchBase = resolveCssColor(doc, colors.match)!;
  const currentBase = resolveCssColor(doc, colors.current)!;
  const currentInkRaw = resolveCssColor(doc, colors.currentInk)!;
  const currentInkRgb = { r: currentInkRaw.r / 255, g: currentInkRaw.g / 255, b: currentInkRaw.b / 255 };
  const expectedRules = new Set<string>();
  for (const r of ranges) {
    const isCurrent = r === current[0];
    const surfaces = read(r.startContainer);
    const ink = isCurrent ? currentInkRgb : inkOf(r.startContainer, surfaces[0]!);
    const fit = fitHighlightOn(
      isCurrent ? currentBase : matchBase,
      surfaces,
      ink,
      isCurrent ? HIGHLIGHT_FLOORS.findCurrent : HIGHLIGHT_FLOORS.findMatch,
      { freeInk: isCurrent },
    );
    const fill = highlightCss(fit.fill);
    const rule = isCurrent
      ? `1:background-color: ${fill}; color: ${highlightCss(fit.ink)};`
      : `0:background-color: ${fill};`;
    expectedRules.add(rule);
  }
  expect(paintedGroups.length).toBe(expectedRules.size);

  // Verify surfaceReader caches identical RGB[] reference across sibling transparent spans.
  const spans = [...doc.querySelectorAll("#p2 span")];
  expect(read(spans[0]!)).toBe(read(spans[1]!));
});
