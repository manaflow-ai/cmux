// Find in the markdown page (Cmd-F; user, 2026-10-31: "cmd f doesnt work in markdown"). The state
// is the code editor's (editorFind.ts `EditorFind`, behind the shared find pill); this file is the
// search over what the page shows. Rich text: the rendered document's text, one run per block (a
// paragraph, heading, list item, table cell, code block), so a match may span bold, links and code
// colors inside it; matches are painted with CSS custom highlights, never by rewriting the editor's
// DOM. Source: the text area's lines; the active match is its selection.
import { foldFind } from "../../find/fold";
import type { FindRange, FindTarget } from "../editor/editorFind";
import { clearAdaptiveFind, paintAdaptiveFind, type FindColors } from "../../ui/findPaint";
import { isPageHidden } from "../../ui/visibleInterval";

/** The highlight names styles.css paints. */
export const MARKDOWN_FIND_HIGHLIGHT = "cmux-md-find";
export const MARKDOWN_FIND_ACTIVE_HIGHLIGHT = "cmux-md-find-active";
/** The page's find colors (styles.css's fallback rules), fit to each match's surface (ui/findPaint.ts). */
const MARKDOWN_FIND_COLORS: FindColors = {
  match: "light-dark(rgba(255, 199, 0, 0.42), rgba(255, 199, 0, 0.34))",
  current: "light-dark(#ff9632, #e8821e)",
  currentInk: "#1a1208",
};

/** Elements whose text is one run. A match never crosses from one into the next. */
const BLOCKS = "p, h1, h2, h3, h4, h5, h6, li, td, th, pre, blockquote, dt, dd, figcaption, summary";
const BLOCK_TAGS = new Set([
  "p",
  "h1",
  "h2",
  "h3",
  "h4",
  "h5",
  "h6",
  "li",
  "td",
  "th",
  "pre",
  "blockquote",
  "dt",
  "dd",
  "figcaption",
  "summary",
]);
/** Text the reader does not see as the document's: hidden parts, drawn diagrams, widget chrome. */
const SKIPPED_TAGS = new Set(["script", "style", "svg"]);

function isSkippedElement(el: Element): boolean {
  if (SKIPPED_TAGS.has(el.localName)) return true;
  if (!el.hasAttributes()) return false;
  return el.hasAttribute("hidden") || el.getAttribute("aria-hidden") === "true" || el.hasAttribute("data-find-skip");
}

export interface MarkdownFindView {
  mode(): "rich" | "source";
  /** The rendered document (`.md-doc`), null before the editor mounts. */
  doc(): HTMLElement | null;
  /** The source text area, null in rich mode. */
  source(): HTMLTextAreaElement | null;
  /** The scroll box both sit in (`.md-scroll`). */
  scroller(): HTMLElement | null;
}

/** One searchable run: consecutive text nodes of one block, their cumulative offsets, and joined text. */
interface Run {
  nodes: Text[];
  offsets: number[];
  text: string;
}

function collectRuns(root: HTMLElement): Run[] {
  const runs: Run[] = [];
  // The block that holds the last text node: text joins its run only while the block is the same,
  // so a nested block (a list in a list item) and the text after it each start a new run.
  let owner: Element | null = null;
  // Resolve the nearest block at or above `root` once, then propagate currentBlock top-down
  // without calling `closest(BLOCKS)` per text node or `matches(SKIPPED)` per element.
  const rootBlock = root.closest(BLOCKS) ?? root;
  const visit = (parent: Node, currentBlock: Element) => {
    for (let child = parent.firstChild; child !== null; child = child.nextSibling) {
      const type = child.nodeType;
      if (type === 3) {
        const text = (child as Text).data;
        if (!text) continue;
        if (currentBlock === owner && runs.length > 0) {
          const run = runs[runs.length - 1]!;
          run.nodes.push(child as Text);
          run.offsets.push(run.text.length);
          run.text += text;
        } else {
          runs.push({ nodes: [child as Text], offsets: [0], text });
          owner = currentBlock;
        }
      } else if (type === 1) {
        const el = child as Element;
        if (isSkippedElement(el)) continue;
        const nextBlock = BLOCK_TAGS.has(el.localName) ? el : currentBlock;
        visit(el, nextBlock);
      }
    }
  };
  visit(root, rootBlock);
  return runs;
}

/** Where offset `at` of a run's text lies; an end on a node boundary stays in the node before it. */
function locate(run: Run, at: number, end: boolean): [Text, number] {
  const nodes = run.nodes;
  const count = nodes.length;
  if (count === 1) {
    const node = nodes[0]!;
    return [node, Math.min(at, node.data.length)];
  }
  const offsets = run.offsets;
  let lo = 0;
  let hi = count - 1;
  if (end) {
    while (lo < hi) {
      const mid = (lo + hi + 1) >>> 1;
      if (offsets[mid]! < at) lo = mid;
      else hi = mid - 1;
    }
  } else {
    while (lo < hi) {
      const mid = (lo + hi + 1) >>> 1;
      if (offsets[mid]! <= at) lo = mid;
      else hi = mid - 1;
    }
  }
  const node = nodes[lo]!;
  return [node, Math.min(Math.max(0, at - offsets[lo]!), node.data.length)];
}

function rangeOf(run: Run, match: FindRange): Range {
  const range = run.nodes[0]!.ownerDocument.createRange();
  const [startNode, startOffset] = locate(run, match.startColumn - 1, false);
  const [endNode, endOffset] = locate(run, match.endColumn - 1, true);
  range.setStart(startNode, startOffset);
  range.setEnd(endNode, endOffset);
  return range;
}

function occurrences(text: string, needle: string, matchCase: boolean, line: number, into: FindRange[]) {
  const needleLen = needle.length;
  if (text.length < needleLen) return;
  const hay = matchCase ? text : foldFind(text);
  for (let at = hay.indexOf(needle); at >= 0; at = hay.indexOf(needle, at + needleLen)) {
    into.push({ startLineNumber: line, startColumn: at + 1, endLineNumber: line, endColumn: at + 1 + needleLen });
  }
}

/** Scans raw source text without allocating a per-line `.split("\n")` array. */
function findSourceMatches(source: string, hay: string, needle: string, into: FindRange[]): void {
  const needleLen = needle.length;
  if (needleLen === 0 || source.length < needleLen || needle.includes("\n")) return;
  let line = 1;
  let lineStart = 0;
  let nlPos = source.indexOf("\n");
  for (let at = hay.indexOf(needle); at >= 0; at = hay.indexOf(needle, at + needleLen)) {
    while (nlPos !== -1 && nlPos < at) {
      line += 1;
      lineStart = nlPos + 1;
      nlPos = source.indexOf("\n", lineStart);
    }
    const col = at - lineStart + 1;
    into.push({ startLineNumber: line, startColumn: col, endLineNumber: line, endColumn: col + needleLen });
  }
}

type HighlightRegistry = { set(name: string, value: unknown): void; delete(name: string): void };
type HighlightConstructor = new (...ranges: Range[]) => { priority: number };

function highlights(): { registry: HighlightRegistry; Highlight: HighlightConstructor } | null {
  const registry = (globalThis.CSS as unknown as { highlights?: HighlightRegistry } | undefined)?.highlights;
  const Highlight = (globalThis as unknown as { Highlight?: HighlightConstructor }).Highlight;
  return registry && Highlight ? { registry, Highlight } : null;
}

/** Room the find pill takes over the top of the scroll box, kept clear when a match scrolls in. */
const PILL_CLEARANCE = 56;

/** Scrolls `match` into `scroller`'s view when it is not already in it, a third from the top. */
function reveal(scroller: HTMLElement, match: Range) {
  if (isPageHidden(scroller.ownerDocument)) return;
  const rect = match.getBoundingClientRect();
  const box = scroller.getBoundingClientRect();
  if (rect.top < box.top + PILL_CLEARANCE || rect.bottom > box.bottom - 16) {
    scroller.scrollTop += rect.top - box.top - Math.max(PILL_CLEARANCE, scroller.clientHeight / 3);
  }
  // A wide table or code block scrolls sideways in its own box (styles.css): bring the match in.
  for (
    let element = match.startContainer.parentElement;
    element && element !== scroller;
    element = element.parentElement
  ) {
    if (element.scrollWidth <= element.clientWidth) continue;
    const outer = element.getBoundingClientRect();
    if (rect.left < outer.left || rect.right > outer.right)
      element.scrollLeft += rect.left - outer.left - outer.width / 3;
    break;
  }
}

/** The find target over the markdown page `view` (both modes). */
export function markdownFindTarget(view: MarkdownFindView): FindTarget {
  /** The runs the last search read, so `show` maps its matches onto the same nodes. */
  let runs: Run[] = [];
  /** Where the shown active match starts: a longer query searches on from it (as the code editor's
   * selection does), not from the top of the screen it was scrolled to. */
  let shown: { lineNumber: number; column: number } | null = null;
  /** 1-slot immutable folded source cache so consecutive keystrokes in source mode skip re-folding. */
  let cachedSourceRaw: string | null = null;
  let cachedSourceFolded = "";

  const clearSourceCache = () => {
    cachedSourceRaw = null;
    cachedSourceFolded = "";
  };

  /** The 0-based offset in the source text of 1-based `line`, `column`. */
  const sourceOffset = (line: number, column: number) => {
    const text = view.source()?.value ?? "";
    let offset = 0;
    for (let current = 1; current < line; current += 1) {
      const nl = text.indexOf("\n", offset);
      if (nl === -1) {
        offset = text.length + 1;
        break;
      }
      offset = nl + 1;
    }
    return offset + column - 1;
  };

  const clear = () => {
    const api = highlights();
    api?.registry.delete(MARKDOWN_FIND_HIGHLIGHT);
    api?.registry.delete(MARKDOWN_FIND_ACTIVE_HIGHLIGHT);
    clearAdaptiveFind(MARKDOWN_FIND_HIGHLIGHT);
  };

  return {
    findMatches(query, matchCase) {
      const matches: FindRange[] = [];
      const needle = matchCase ? query : foldFind(query);
      if (!needle) {
        runs = [];
        clearSourceCache();
        return matches;
      }
      if (view.mode() === "source") {
        runs = [];
        const source = view.source()?.value ?? "";
        let hay: string;
        if (matchCase) {
          hay = source;
        } else {
          if (cachedSourceRaw !== source) {
            cachedSourceRaw = source;
            cachedSourceFolded = foldFind(source);
          }
          hay = cachedSourceFolded;
        }
        findSourceMatches(source, hay, needle, matches);
        return matches;
      }
      clearSourceCache();
      const doc = view.doc();
      runs = doc ? collectRuns(doc) : [];
      for (let i = 0; i < runs.length; i += 1) {
        occurrences(runs[i]!.text, needle, matchCase, i + 1, matches);
      }
      return matches;
    },

    caret() {
      if (view.mode() === "source") {
        const source = view.source();
        const text = source?.value ?? "";
        const at = source?.selectionStart ?? 0;
        let lineNumber = 1;
        let lineStart = 0;
        for (let nl = text.indexOf("\n"); nl !== -1 && nl < at; nl = text.indexOf("\n", lineStart)) {
          lineNumber += 1;
          lineStart = nl + 1;
        }
        return { lineNumber, column: at - lineStart + 1 };
      }
      if (shown) return shown;
      const doc = view.doc();
      if (!doc) return { lineNumber: 1, column: 1 };
      const selection = doc.ownerDocument.getSelection();
      const anchor = selection?.rangeCount ? selection.getRangeAt(0) : null;
      let docRuns: Run[] | null = null;
      if (anchor && doc.contains(anchor.startContainer)) {
        docRuns = collectRuns(doc);
        for (let index = 0; index < docRuns.length; index += 1) {
          const run = docRuns[index]!;
          for (let j = 0; j < run.nodes.length; j += 1) {
            if (run.nodes[j] === anchor.startContainer) {
              return { lineNumber: index + 1, column: run.offsets[j]! + anchor.startOffset + 1 };
            }
          }
        }
      }
      // No caret in the document: the search starts at the first block on screen, as a browser's does.
      const scroller = view.scroller();
      if (scroller && !isPageHidden(scroller.ownerDocument)) {
        const top = scroller.getBoundingClientRect().top;
        docRuns ??= collectRuns(doc);
        for (let index = 0; index < docRuns.length; index += 1) {
          const parent = docRuns[index]!.nodes[0]!.parentElement;
          if (parent && parent.getBoundingClientRect().bottom > top) return { lineNumber: index + 1, column: 1 };
        }
      }
      return { lineNumber: 1, column: 1 };
    },

    selectedText() {
      if (view.mode() === "source") {
        const source = view.source();
        if (!source) return "";
        const selected = source.value.slice(source.selectionStart, source.selectionEnd);
        const nl = selected.indexOf("\n");
        return nl === -1 ? selected : selected.slice(0, nl);
      }
      const doc = view.doc();
      const selection = doc?.ownerDocument.getSelection();
      if (!doc || !selection?.rangeCount || !doc.contains(selection.anchorNode)) return "";
      const selected = selection.toString();
      const nl = selected.indexOf("\n");
      return (nl === -1 ? selected : selected.slice(0, nl)).trim();
    },

    show(matches, active) {
      const match = matches[active];
      shown = match ? { lineNumber: match.startLineNumber, column: match.startColumn } : null;
      if (view.mode() === "source") {
        clear();
        const source = view.source();
        if (!source || !match) return;
        const start = sourceOffset(match.startLineNumber, match.startColumn);
        source.setSelectionRange(start, start + (match.endColumn - match.startColumn));
        // The text area scrolls itself to its selection only while focused: put the line in view.
        if (!isPageHidden(source.ownerDocument)) {
          const lineHeight =
            parseFloat(source.ownerDocument.defaultView?.getComputedStyle(source).lineHeight ?? "") || 20;
          const top = (match.startLineNumber - 1) * lineHeight;
          if (
            top < source.scrollTop + PILL_CLEARANCE ||
            top > source.scrollTop + source.clientHeight - lineHeight * 2
          ) {
            source.scrollTop = Math.max(0, top - source.clientHeight / 3);
          }
        }
        return;
      }
      const api = highlights();
      if (!matches.length) return clear();
      const allRanges: Range[] = [];
      const otherRanges: Range[] = [];
      let current: Range | null = null;
      for (let i = 0; i < matches.length; i += 1) {
        const item = matches[i]!;
        const run = runs[item.startLineNumber - 1];
        if (!run) continue;
        const range = rangeOf(run, item);
        allRanges.push(range);
        if (i === active) {
          current = range;
        } else {
          otherRanges.push(range);
        }
      }
      if (api) {
        api.registry.set(MARKDOWN_FIND_HIGHLIGHT, new api.Highlight(...otherRanges));
        if (current) {
          const highlight = new api.Highlight(current);
          highlight.priority = 1;
          api.registry.set(MARKDOWN_FIND_ACTIVE_HIGHLIGHT, highlight);
        } else api.registry.delete(MARKDOWN_FIND_ACTIVE_HIGHLIGHT);
      }
      const scroller = view.scroller();
      // HIGHLIGHT-CONTRAST: each match fit to the surface it sits on (a code block, a table, a quote).
      paintAdaptiveFind(
        scroller?.ownerDocument ?? document,
        MARKDOWN_FIND_HIGHLIGHT,
        MARKDOWN_FIND_COLORS,
        allRanges,
        current ? [current] : [],
      );
      if (current && scroller) reveal(scroller, current);
    },

    focus() {
      if (view.mode() === "source") return view.source()?.focus({ preventScroll: true });
      view.doc()?.querySelector<HTMLElement>("[contenteditable]")?.focus({ preventScroll: true });
    },
  };
}
