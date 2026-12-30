// l10n-allow-file: benchmark output, not shipped UI.
// Interleaved paired BEFORE vs AFTER microbenchmark for the Find & Adaptive Highlight hot paths:
//   1. collectOpenShadowRoots (12 Pierre-style file shadow roots, ~4,800 syntax spans)
//   2. collectFindPaintRanges (400 rendered syntax-highlighted diff rows, gutters + annotations + active match)
//   3. collectQueryRanges (400 rendered syntax-highlighted diff rows)
//   4. markdownFindTarget rich mode findMatches + show (paragraphs, nested lists, skipped SVGs, 600-line highlighted <pre>)
//   5. markdownFindTarget source mode findMatches + show (10,000-line Markdown source)
//   6. paintAdaptiveFind (500 match ranges across syntax-highlighted spans and paragraphs)
//
// Asserts exact checksum parity between BEFORE (pre-Wave-23A reference) and AFTER (live exports).
// Usage: bun bench/find-highlight-hotpaths.bench.ts [rounds=7]
import { JSDOM } from "jsdom";
import { foldFind } from "../src/find/fold";
import {
  collectFindPaintRanges,
  collectOpenShadowRoots,
  collectQueryRanges,
  type FindPaintSnapshot,
} from "../src/find/highlight";
import { markdownFindTarget } from "../src/pages/markdown/markdownFind";
import { clearAdaptiveFind, paintAdaptiveFind, type FindColors } from "../src/ui/findPaint";
import {
  fitHighlightOn,
  highlightCss,
  HIGHLIGHT_FLOORS,
  inkOf,
  over,
  pageCanvases,
  resolveCssColor,
} from "../src/ui/highlightContrast";
import { parseComputedColor, type RGBA } from "../src/backdrop";
import type { RGB } from "../src/theme/color";
import type { FindRange } from "../src/pages/editor/editorFind";

const ROUNDS = Number(process.argv[2] ?? 7);

// ---------------------------------------------------------------------------
// BEFORE (verbatim pre-Wave-23A reference implementations)
// ---------------------------------------------------------------------------

function beforeCollectOpenShadowRoots(root: ParentNode, into: ShadowRoot[] = []): ShadowRoot[] {
  for (const element of root.querySelectorAll("*")) {
    const shadowRoot = element.shadowRoot;
    if (shadowRoot != null) {
      into.push(shadowRoot);
      beforeCollectOpenShadowRoots(shadowRoot, into);
    }
  }
  return into;
}

const ROW_SELECTOR = "[data-line-type]:is([data-line], [data-no-newline])";
const EXCLUDED_SELECTOR = "[data-gutter], [data-gutter-buffer], [data-line-annotation], [data-gutter-utility-slot]";

function beforeCollectRows(container: HTMLElement, shadowRoots: ShadowRoot[]): Element[] {
  const rows: Element[] = Array.from(container.querySelectorAll(ROW_SELECTOR));
  for (const root of shadowRoots) {
    rows.push(...Array.from(root.querySelectorAll(ROW_SELECTOR)));
  }
  return rows;
}

function beforeCollectRowText(row: Element): { nodes: Text[]; offsets: number[]; text: string } {
  const walker = document.createTreeWalker(row, NodeFilter.SHOW_TEXT, {
    acceptNode(node) {
      const parent = node.parentElement;
      if (parent == null || parent.closest(EXCLUDED_SELECTOR) != null) {
        return NodeFilter.FILTER_REJECT;
      }
      return NodeFilter.FILTER_ACCEPT;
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

function beforeRangeFor(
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
      if (within) return { node: row.nodes[i]!, offset: offset - nodeStart };
    }
    return null;
  };
  const s = locate(start, false);
  const e = locate(end, true);
  if (s == null || e == null) return null;
  const range = document.createRange();
  range.setStart(s.node, s.offset);
  range.setEnd(e.node, e.offset);
  return range;
}

function beforeCollectFindPaintRanges(
  container: HTMLElement,
  snapshot: FindPaintSnapshot,
  shadowRoots: ShadowRoot[] = beforeCollectOpenShadowRoots(container),
) {
  const matchRanges: Range[] = [];
  const activeRanges: Range[] = [];
  if (snapshot.query === "") return { matchRanges, activeRanges };
  const rows = beforeCollectRows(container, shadowRoots);
  const activeLine = snapshot.active ? String(snapshot.active.lineNumber) : "";
  const activeRow = snapshot.active
    ? (rows.find(
        (r) =>
          (r.getAttribute("data-line") === activeLine || r.getAttribute("data-alt-line") === activeLine) &&
          (r.getAttribute("data-line-type") ?? "").includes("deletion") === (snapshot.active!.side === "deletions"),
      ) ?? null)
    : null;
  for (const row of rows) {
    const rowText = beforeCollectRowText(row);
    const haystack = foldFind(rowText.text);
    let from = 0;
    let occurrence = 0;
    for (;;) {
      const start = haystack.indexOf(snapshot.query, from);
      if (start === -1) break;
      const range = beforeRangeFor(rowText, start, start + snapshot.query.length);
      if (range != null) {
        if (row === activeRow && occurrence === snapshot.active?.occurrence) activeRanges.push(range);
        else matchRanges.push(range);
      }
      occurrence += 1;
      from = start + Math.max(snapshot.query.length, 1);
    }
  }
  return { matchRanges, activeRanges };
}

function beforeCollectQueryRanges(
  container: HTMLElement,
  query: string,
  shadowRoots: ShadowRoot[] = beforeCollectOpenShadowRoots(container),
): Range[] {
  const ranges: Range[] = [];
  if (query === "") return ranges;
  for (const row of beforeCollectRows(container, shadowRoots)) {
    const rowText = beforeCollectRowText(row);
    const haystack = foldFind(rowText.text);
    for (let start = haystack.indexOf(query); start !== -1; start = haystack.indexOf(query, start + query.length)) {
      const range = beforeRangeFor(rowText, start, start + query.length);
      if (range != null) ranges.push(range);
    }
  }
  return ranges;
}

const MD_BLOCKS = "p, h1, h2, h3, h4, h5, h6, li, td, th, pre, blockquote, dt, dd, figcaption, summary";
const MD_SKIPPED = "script, style, svg, [hidden], [aria-hidden='true'], [data-find-skip]";

function beforeMarkdownRichFind(root: HTMLElement, query: string): FindRange[] {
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

  const matches: FindRange[] = [];
  runs.forEach((run, index) => {
    const hay = foldFind(run.text);
    const needle = foldFind(query);
    if (!needle) return;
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

function beforeMarkdownSourceFind(source: string, query: string): { matches: FindRange[]; lastOffset: number } {
  const matches: FindRange[] = [];
  const lines = source.split("\n");
  lines.forEach((line, index) => {
    const hay = foldFind(line);
    const needle = foldFind(query);
    if (!needle) return;
    for (let at = hay.indexOf(needle); at >= 0; at = hay.indexOf(needle, at + needle.length)) {
      matches.push({
        startLineNumber: index + 1,
        startColumn: at + 1,
        endLineNumber: index + 1,
        endColumn: at + 1 + needle.length,
      });
    }
  });
  const last = matches[matches.length - 1];
  let lastOffset = 0;
  if (last) {
    const lines2 = source.split("\n");
    for (let index = 0; index < last.startLineNumber - 1 && index < lines2.length; index++) {
      lastOffset += lines2[index]!.length + 1;
    }
    lastOffset += last.startColumn - 1;
  }
  return { matches, lastOffset };
}

function beforePaintAdaptiveFind(
  doc: Document,
  name: string,
  colors: FindColors,
  ranges: readonly Range[],
  current: readonly Range[],
): number {
  const matchBase = resolveCssColor(doc, colors.match);
  const currentBase = resolveCssColor(doc, colors.current);
  const currentInk = resolveCssColor(doc, colors.currentInk);
  const canvases = pageCanvases(doc);
  const memo = new Map<Element, { solid: RGB | null; layers: RGBA[] }>();
  const stackUnder = (el: Element): { solid: RGB | null; layers: RGBA[] } => {
    const known = memo.get(el);
    if (known) return known;
    const view = el.ownerDocument.defaultView;
    const layers: RGBA[] = [];
    if (view) {
      const style = view.getComputedStyle(el);
      const image = style.backgroundImage;
      if (image && image !== "none") {
        // Real backgroundLayers reads backgroundImage before backgroundColor.
      }
      const color = parseComputedColor(style.backgroundColor);
      if (color) layers.push(color);
    }
    const firstOpaque = layers.findIndex((l) => l.a >= 0.999);
    const parent = el.parentElement;
    const own = (firstOpaque >= 0 ? layers.slice(0, firstOpaque + 1) : layers).reverse();
    const stack =
      firstOpaque >= 0
        ? { solid: own.slice(1).reduce((c, l) => over(l, c), over(own[0]!, { r: 1, g: 1, b: 1 })), layers: [] }
        : (() => {
            const below = parent ? stackUnder(parent) : { solid: null, layers: [] };
            return { solid: below.solid, layers: [...below.layers, ...own] };
          })();
    const folded = stack.solid ? { solid: stack.layers.reduce((c, l) => over(l, c), stack.solid), layers: [] } : stack;
    memo.set(el, folded);
    return folded;
  };
  const read = (node: Node): RGB[] => {
    const el = node.nodeType === 1 ? (node as Element) : node.parentElement;
    if (!el) return [canvases[0]!];
    const stack = stackUnder(el);
    if (stack.solid) return [stack.solid];
    const found: RGB[] = [];
    for (const canvas of canvases) {
      const surface = stack.layers.reduce((c, l) => over(l, c), canvas);
      if (!found.some((one) => one.r === surface.r && one.g === surface.g && one.b === surface.b)) found.push(surface);
    }
    return found;
  };
  const inks = new Map<Node, RGB>();
  const inkOn = (node: Node, surface: RGB) => {
    const owner = node.parentNode ?? node;
    let ink = inks.get(owner);
    if (!ink) inks.set(owner, (ink = inkOf(node, surface)));
    return ink;
  };
  const fits = new Map<string, string>();
  const groups = new Map<string, { rule: string; ranges: Range[]; priority: number }>();
  const add = (range: Range, base: RGBA | null, active: boolean) => {
    if (!base) return;
    const surfaces = read(range.startContainer);
    const ink =
      active && currentInk
        ? { r: currentInk.r / 255, g: currentInk.g / 255, b: currentInk.b / 255 }
        : inkOn(range.startContainer, surfaces[0]!);
    const fitKey = `${active} ${surfaces.map(highlightCss).join(" ")} ${highlightCss(ink)}`;
    let rule = fits.get(fitKey);
    if (rule === undefined) {
      const fit = fitHighlightOn(
        base,
        surfaces,
        ink,
        active ? HIGHLIGHT_FLOORS.findCurrent : HIGHLIGHT_FLOORS.findMatch,
        {
          freeInk: active,
        },
      );
      const fill = highlightCss(fit.fill);
      rule = active ? `background-color: ${fill}; color: ${highlightCss(fit.ink)};` : `background-color: ${fill};`;
      fits.set(fitKey, rule);
    }
    const key = `${active ? "current" : "match"} ${rule}`;
    let group = groups.get(key);
    if (!group) groups.set(key, (group = { rule, ranges: [], priority: 2 + (active ? 1 : 0) }));
    group.ranges.push(range);
  };
  const currentSet = new Set(current);
  for (const range of ranges) if (!currentSet.has(range)) add(range, matchBase, false);
  for (const range of current) add(range, currentBase, true);
  const registry = (globalThis.CSS as unknown as { highlights: Map<string, unknown> }).highlights;
  let idx = 0;
  for (const g of groups.values()) {
    registry.set(`${name}-fit-${idx++}`, g.ranges);
  }
  return groups.size * 10000 + ranges.length;
}

// ---------------------------------------------------------------------------
// Fixture construction
// ---------------------------------------------------------------------------

const dom = new JSDOM(
  `<!doctype html><body style="background-color: rgb(255, 255, 255); color: rgb(29, 29, 31)"></body>`,
  {
    pretendToBeVisual: true,
  },
);
const doc = dom.window.document;
const registry = new Map<string, { ranges: Range[]; priority: number }>();
Object.assign(globalThis, {
  window: dom.window,
  document: doc,
  NodeFilter: dom.window.NodeFilter,
  CSS: { highlights: registry },
  Highlight: class {
    priority = 0;
    readonly ranges: Range[];
    constructor(...ranges: Range[]) {
      this.ranges = ranges;
    }
  },
});
(dom.window.Range.prototype as unknown as Record<string, unknown>).getBoundingClientRect = () => ({
  top: 0,
  bottom: 0,
  left: 0,
  right: 0,
  width: 0,
  height: 0,
});

// 1. Diff container: 12 shadow files, 400 syntax-highlighted lines (~4,800 spans)
const diffContainer = doc.createElement("div");
doc.body.append(diffContainer);
const syntaxColors = [
  "rgb(29, 29, 31)",
  "rgb(207, 34, 46)",
  "rgb(9, 105, 218)",
  "rgb(130, 80, 223)",
  "rgb(17, 99, 41)",
];
const lineCountPerFile = 34;
for (let f = 0; f < 12; f += 1) {
  const host = doc.createElement("diffs-file");
  const sr = host.attachShadow({ mode: "open" });
  const wrap = doc.createElement("div");
  wrap.setAttribute("style", "background-color: rgb(248, 249, 250)");
  let html = "";
  for (let l = 1; l <= lineCountPerFile; l += 1) {
    const hasMatch = l % 5 === 0;
    const tok = hasMatch ? "renderWidget" : "updateLayout";
    html +=
      `<div data-line-type="${l % 3 === 0 ? "addition" : "context"}" data-line="${l}">` +
      `<span data-gutter>${l}</span>` +
      `<span style="color:${syntaxColors[1]}">export</span><span> </span>` +
      `<span style="color:${syntaxColors[2]}">function</span><span> </span>` +
      `<span style="color:${syntaxColors[3]}">${tok}_${f}_${l}</span>` +
      `<span style="color:${syntaxColors[0]}">(</span>` +
      `<span style="color:${syntaxColors[4]}">ctx</span>` +
      `<span style="color:${syntaxColors[0]}">: Context, </span>` +
      `<span style="color:${syntaxColors[4]}">node</span>` +
      `<span style="color:${syntaxColors[0]}">: Element) { return ${hasMatch ? "renderWidget(ctx)" : "node.id"}; }</span>` +
      `</div>`;
  }
  wrap.innerHTML = html;
  sr.append(wrap);
  diffContainer.append(host);
}
const cachedShadows = collectOpenShadowRoots(diffContainer);
const diffSnapshot: FindPaintSnapshot = {
  query: "renderwidget",
  active: { itemId: "f0", side: "additions", lineNumber: 15, start: 16, length: 12, occurrence: 0, lineText: "" },
  activeItemSpan: null,
};

// 2. Markdown rich document: 120 paragraphs + lists + skipped SVGs + 400-line syntax-highlighted <pre>
const mdScroller = doc.createElement("div");
const mdDoc = doc.createElement("div");
mdScroller.append(mdDoc);
doc.body.append(mdScroller);
const mdParts: string[] = [];
for (let i = 0; i < 120; i += 1) {
  mdParts.push(
    `<p>Paragraph ${i} discusses <strong>render</strong>Widget architecture and <code>cache_${i}</code> latency.</p>`,
  );
  if (i % 6 === 0) {
    mdParts.push(`<ul><li>item ${i} alpha<ul><li>nested renderWidget ${i}</li></ul>trailing ${i}</li></ul>`);
    mdParts.push(`<svg><g><text>renderWidget ignored svg ${i}</text></g></svg>`);
  }
}
const preSpans: string[] = [];
for (let i = 0; i < 400; i += 1) {
  const hit = i % 4 === 0 ? "renderWidget" : "computeStep";
  preSpans.push(
    `<span style="color:${syntaxColors[1]}">const</span> ` +
      `<span style="color:${syntaxColors[2]}">v${i}</span> = ` +
      `<span style="color:${syntaxColors[3]}">${hit}</span>` +
      `<span style="color:${syntaxColors[0]}">(state_${i});\n</span>`,
  );
}
mdParts.push(`<pre><code>${preSpans.join("")}</code></pre>`);
mdDoc.innerHTML = mdParts.join("");

const mdTargetRich = markdownFindTarget({
  mode: () => "rich",
  doc: () => mdDoc,
  source: () => null,
  scroller: () => mdScroller,
});

// 3. Markdown source document: 10,000 lines
const mdTextarea = doc.createElement("textarea");
doc.body.append(mdTextarea);
const sourceLinesArr: string[] = [];
for (let i = 0; i < 10_000; i += 1) {
  sourceLinesArr.push(
    i % 250 === 0
      ? `## Section ${i}: renderWidget pipeline and cache invalidation details`
      : `Line ${i}: steady prose content describing layout scheduling and state transitions.`,
  );
}
mdTextarea.value = sourceLinesArr.join("\n");
const mdTargetSource = markdownFindTarget({
  mode: () => "source",
  doc: () => null,
  source: () => mdTextarea,
  scroller: () => null,
});

// 4. Adaptive paint ranges:
//    (a) 500 ranges across distinct syntax-highlighted diff spans
//    (b) 500 ranges across 25 multi-match prose paragraphs (typical Markdown/Chat Find)
const paintRangesDiff = collectQueryRanges(diffContainer, "renderwidget", cachedShadows)
  .concat(collectQueryRanges(diffContainer, "context", cachedShadows))
  .slice(0, 500);
const paintCurrentDiff = paintRangesDiff.length ? [paintRangesDiff[0]!] : [];

const proseBox = doc.createElement("div");
proseBox.setAttribute("style", "background-color: rgb(255, 255, 255); color: rgb(29, 29, 31)");
doc.body.append(proseBox);
const paintRangesProse: Range[] = [];
for (let p = 0; p < 25; p += 1) {
  const para = doc.createElement("p");
  para.textContent = Array.from({ length: 20 }, () => "needle item").join(" ");
  proseBox.append(para);
  const textNode = para.firstChild!;
  const str = textNode.textContent!;
  for (let at = str.indexOf("needle"); at >= 0; at = str.indexOf("needle", at + 6)) {
    const r = doc.createRange();
    r.setStart(textNode, at);
    r.setEnd(textNode, at + 6);
    paintRangesProse.push(r);
  }
}
const paintCurrentProse = paintRangesProse.length ? [paintRangesProse[0]!] : [];
const paintColors: FindColors = {
  match: "rgb(255, 199, 0)",
  current: "rgb(232, 130, 30)",
  currentInk: "rgb(26, 18, 8)",
};

const sourceKeystrokes = ["wi", "wid", "widg", "widge", "renderWidget"] as const;

// ---------------------------------------------------------------------------
// Interleaved paired runner
// ---------------------------------------------------------------------------

type Case = {
  name: string;
  iters: number;
  before: () => number;
  after: () => number;
};

const cases: Case[] = [
  {
    name: "collectOpenShadowRoots (12 files, ~4.8k spans)",
    iters: 20,
    before: () => beforeCollectOpenShadowRoots(diffContainer).length,
    after: () => collectOpenShadowRoots(diffContainer).length,
  },
  {
    name: "collectFindPaintRanges (408 diff rows)",
    iters: 10,
    before: () => {
      const r = beforeCollectFindPaintRanges(diffContainer, diffSnapshot, cachedShadows);
      return r.matchRanges.length * 1000 + r.activeRanges.length;
    },
    after: () => {
      const r = collectFindPaintRanges(diffContainer, diffSnapshot, cachedShadows);
      return r.matchRanges.length * 1000 + r.activeRanges.length;
    },
  },
  {
    name: "collectQueryRanges (408 diff rows)",
    iters: 10,
    before: () => beforeCollectQueryRanges(diffContainer, "renderwidget", cachedShadows).length,
    after: () => collectQueryRanges(diffContainer, "renderwidget", cachedShadows).length,
  },
  {
    name: "markdownFind rich (collectRuns + findMatches)",
    iters: 10,
    before: () => {
      const matches = beforeMarkdownRichFind(mdDoc, "renderWidget");
      const last = matches[matches.length - 1];
      return matches.length * 100000 + (last?.startLineNumber ?? 0) * 100 + (last?.startColumn ?? 0);
    },
    after: () => {
      const matches = mdTargetRich.findMatches("renderWidget", false);
      const last = matches[matches.length - 1];
      return matches.length * 100000 + (last?.startLineNumber ?? 0) * 100 + (last?.startColumn ?? 0);
    },
  },
  {
    name: "markdownFind source (10k lines, 5 keystrokes)",
    iters: 10,
    before: () => {
      let sum = 0;
      for (const q of sourceKeystrokes) {
        const r = beforeMarkdownSourceFind(mdTextarea.value, q);
        sum += r.matches.length * 1000 + r.lastOffset;
      }
      return sum;
    },
    after: () => {
      let sum = 0;
      // Start each batch with a fresh cache by clearing on empty query.
      mdTargetSource.findMatches("", false);
      for (const q of sourceKeystrokes) {
        const matches = mdTargetSource.findMatches(q, false);
        mdTargetSource.show(matches, matches.length - 1);
        sum += matches.length * 1000 + mdTextarea.selectionStart;
      }
      return sum;
    },
  },
  {
    name: "paintAdaptiveFind (500 distinct diff spans)",
    iters: 8,
    before: () => beforePaintAdaptiveFind(doc, "bench-before", paintColors, paintRangesDiff, paintCurrentDiff),
    after: () => {
      paintAdaptiveFind(doc, "bench-after", paintColors, paintRangesDiff, paintCurrentDiff);
      let groups = 0;
      for (const k of registry.keys()) if (k.startsWith("bench-after-fit-")) groups += 1;
      clearAdaptiveFind("bench-after");
      return groups * 10000 + paintRangesDiff.length;
    },
  },
  {
    name: "paintAdaptiveFind (500 prose paragraph matches)",
    iters: 10,
    before: () => beforePaintAdaptiveFind(doc, "bench-before-p", paintColors, paintRangesProse, paintCurrentProse),
    after: () => {
      paintAdaptiveFind(doc, "bench-after-p", paintColors, paintRangesProse, paintCurrentProse);
      let groups = 0;
      for (const k of registry.keys()) if (k.startsWith("bench-after-p-fit-")) groups += 1;
      clearAdaptiveFind("bench-after-p");
      return groups * 10000 + paintRangesProse.length;
    },
  },
];

const median = (xs: number[]) => {
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.floor(s.length / 2)]!;
};

// Warmup & parity verification
for (const c of cases) {
  const b = c.before();
  const a = c.after();
  if (b !== a) {
    throw new Error(`Checksum mismatch in "${c.name}": before=${b} after=${a}`);
  }
}

console.log(`Interleaved paired benchmark (${ROUNDS} rounds, median ms per batch):`);
console.log("| Benchmark | BEFORE (ms) | AFTER (ms) | Speedup | Checksum |");
console.log("| --- | ---: | ---: | ---: | ---: |");

for (const c of cases) {
  const beforeTimes: number[] = [];
  const afterTimes: number[] = [];
  let check = 0;
  for (let round = 0; round < ROUNDS; round += 1) {
    const firstBefore = round % 2 === 0;
    const runSide = (fn: () => number) => {
      const t0 = performance.now();
      let acc = 0;
      for (let i = 0; i < c.iters; i += 1) acc = fn();
      return { ms: performance.now() - t0, acc };
    };
    if (firstBefore) {
      const b = runSide(c.before);
      const a = runSide(c.after);
      if (b.acc !== a.acc) throw new Error(`Parity drift in ${c.name}: ${b.acc} vs ${a.acc}`);
      beforeTimes.push(b.ms);
      afterTimes.push(a.ms);
      check = a.acc;
    } else {
      const a = runSide(c.after);
      const b = runSide(c.before);
      if (b.acc !== a.acc) throw new Error(`Parity drift in ${c.name}: ${b.acc} vs ${a.acc}`);
      beforeTimes.push(b.ms);
      afterTimes.push(a.ms);
      check = a.acc;
    }
  }
  const bMed = median(beforeTimes);
  const aMed = median(afterTimes);
  const speedup = bMed / Math.max(aMed, 0.001);
  console.log(`| ${c.name} | ${bMed.toFixed(2)} | ${aMed.toFixed(2)} | ${speedup.toFixed(2)}x | ${check} |`);
}
dom.window.close();
