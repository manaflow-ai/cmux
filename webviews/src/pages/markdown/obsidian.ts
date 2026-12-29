// Obsidian's Markdown syntax in the editor, drawn the way Obsidian's Live Preview draws it
// (MARKDOWN-OBSIDIAN-PARITY, PARITY.md): the file's text never changes; decorations style the
// syntax and hide its markers while the caret is outside it.
//
// - `==highlight==`, `%%comment%%`, `#tag`
// - `[[note]]`, `[[note#heading|alias]]`, `![[image.png|300]]` (Cmd-click opens the note)
// - callouts: a quote whose first line is `[!type]` (`[!type]-` folded, `+` open), with a title
// - `$inline math$` and a `$$ … $$` paragraph, typeset by KaTeX (loaded on first use)
import type { Node as ProseNode } from "@milkdown/kit/prose/model";
import { Plugin, PluginKey, type EditorState } from "@milkdown/kit/prose/state";
import { Decoration, DecorationSet, type EditorView } from "@milkdown/kit/prose/view";
import { $prose } from "@milkdown/kit/utils";
import { isPointerSelecting, pointerChanged } from "./pointerSelect";
import { isHeadingIdSync } from "./commonmarkSync";
import { blocksAround, changedBlocks, decorateAll, mergeRanges, redecorate } from "./redecorate";

/** The callouts folded, the decorations, and the selection they reveal the syntax around. */
type ObsidianState = { folded: Set<number>; decorations: DecorationSet; revealed: { from: number; to: number } };

const key = new PluginKey<ObsidianState>("cmuxMarkdownObsidian");

/** The meta a fold toggle dispatches: the callout's position. */
const FOLD_META = "cmuxCalloutFold";

/** Callout types Obsidian knows, with its aliases (each draws as its canonical type). */
const CALLOUT_ALIASES: Record<string, string> = {
  summary: "abstract",
  tldr: "abstract",
  hint: "tip",
  important: "tip",
  check: "success",
  done: "success",
  help: "question",
  faq: "question",
  caution: "warning",
  attention: "warning",
  fail: "failure",
  missing: "failure",
  error: "danger",
  cite: "quote",
};

/** Image files an embed `![[…]]` draws as an image. */
const IMAGE_EMBED = /\.(png|jpe?g|gif|svg|webp|avif|bmp)$/i;
const FILE_EXT_RE = /\.[a-z0-9]+$/i;
const ANCHOR_STRIP_RE = /[^\p{L}\p{N}\s-]/gu;
const ANCHOR_WS_RE = /\s/g;
const IMAGE_SIZE_RE = /^\s*(\d+)(?:\s*x\s*(\d+))?\s*$/;
const CALLOUT_HEAD_RE = /^\[!([\w-]+)\]([+-]?)[ \t]*([^\n]*)/;
const BLOCK_MATH_RE = /^\$\$([\s\S]+?)\$\$$/;

/** The link a wikilink target opens: `note` is `note.md`, a heading is a GitHub-style anchor. */
export function wikilinkHref(target: string): string {
  const hash = target.indexOf("#");
  const path = (hash >= 0 ? target.slice(0, hash) : target).trim();
  const heading = hash >= 0 ? target.slice(hash + 1) : "";
  const file = path && !FILE_EXT_RE.test(path) ? `${path}.md` : path;
  const anchor = heading
    ? `#${heading.trim().toLowerCase().replace(ANCHOR_STRIP_RE, "").replace(ANCHOR_WS_RE, "-")}`
    : "";
  return `${encodeURI(file)}${anchor}`;
}

/** Widths from an Obsidian size suffix: `300` or `300x200`. */
export function imageSize(suffix: string | undefined): { width?: number; height?: number } {
  if (!suffix) return {};
  const match = IMAGE_SIZE_RE.exec(suffix);
  if (!match) return {};
  return { width: Number(match[1]), height: match[2] ? Number(match[2]) : undefined };
}

// KaTeX loads with the first equation drawn: a file without math never pays for it.
type KaTeX = typeof import("katex").default;
let katex: KaTeX | null = null;
let loading: Promise<void> | null = null;
const waiting = new Set<() => void>();
function loadKaTeX(ready: () => void): void {
  waiting.add(ready);
  loading ??= Promise.all([import("katex"), import("katex/dist/katex.min.css").catch(() => undefined)])
    .then(([module]) => {
      katex = module.default;
      for (const run of waiting) run();
      waiting.clear();
    })
    .catch(() => {
      loading = null;
    });
}

function typeset(tex: string, display: boolean): HTMLElement {
  const element = document.createElement(display ? "div" : "span");
  element.className = `md-math ${display ? "md-math-block" : "md-math-inline"}`;
  element.contentEditable = "false";
  try {
    element.innerHTML = katex!.renderToString(tex, {
      displayMode: display,
      output: "htmlAndMathml",
      throwOnError: true,
      strict: "ignore",
      trust: false,
      maxSize: 50,
      maxExpand: 500,
    });
  } catch {
    element.classList.add("md-math-error");
    element.textContent = tex;
  }
  return element;
}

interface Piece {
  /** Text of the textblock with non-text inline nodes and inline code as U+FFFC. */
  text: string;
  /** The document position of `text[0]`. */
  start: number;
}

function hasCodeMark(node: ProseNode): boolean {
  const marks = node.marks;
  for (let i = 0; i < marks.length; i += 1) {
    if (marks[i]!.type.spec.code) return true;
  }
  return false;
}

/** A textblock's text, index for index with document positions. */
function blockText(node: ProseNode, pos: number): Piece {
  let text = "";
  node.forEach((child) => {
    if (child.isText && !hasCodeMark(child)) text += child.text;
    // A line break (a hardbreak node, also for a soft break in the file) is a newline.
    else if (child.type.name === "hardbreak" || child.type.name === "hard_break") text += "\n";
    else text += "￼".repeat(child.nodeSize);
  });
  return { text, start: pos + 1 };
}

const PATTERNS = {
  highlight: /==(?=[^\s=])([^=\n]*?[^\s=])==/g,
  comment: /%%[\s\S]*?%%/g,
  tag: /(^|[\s(])(#[\p{L}\p{N}_\-/]*[\p{L}_\-/][\p{L}\p{N}_\-/]*)/gu,
  wikilink: /(!?)\[\[([^\]|\n￼]+?)(?:\|([^\]\n￼]*))?\]\]/g,
  math: /(?<![\\$\w])\$(?=[^\s$])([^$\n￼]*?[^\s$\\])\$(?![\w$])/g,
};

/**
 * Whether the selection reveals the syntax over [from, to]: a caret inside it or at an edge, or a
 * selection that lies inside it. A selection that only crosses it (a drag over a paragraph, Cmd-A)
 * reveals nothing, so the text it selects does not move (MARKDOWN-SELECTION).
 */
function touches(state: EditorState, from: number, to: number): boolean {
  const { from: a, to: b } = state.selection;
  return a >= from && b <= to;
}

function decorate(
  state: EditorState,
  folded: Set<number>,
  host: ObsidianHost,
  view: () => EditorView | null,
  rangeFrom = 0,
  rangeTo = state.doc.content.size,
  scope: ProseNode = state.doc,
): Decoration[] {
  const decorations: Decoration[] = [];
  const hide = (from: number, to: number) =>
    decorations.push(Decoration.inline(from, to, { class: "md-syntax-hidden" }));
  const syntax = (from: number, to: number) => decorations.push(Decoration.inline(from, to, { class: "md-syntax" }));

  scope.nodesBetween(rangeFrom, rangeTo, (node, pos, parent) => {
    if (node.type.spec.code) return false;

    // Callouts: a quote whose first paragraph starts with `[!type]`.
    if (node.type.name === "blockquote") {
      const first = node.firstChild;
      const firstText = first?.isTextblock ? blockText(first, pos + 1).text : "";
      const match = CALLOUT_HEAD_RE.exec(firstText);
      if (match && first) {
        const written = match[1]!.toLowerCase();
        const type = CALLOUT_ALIASES[written] ?? written;
        const isFolded = folded.has(pos) ? match[2] !== "-" : match[2] === "-";
        decorations.push(
          Decoration.node(pos, pos + node.nodeSize, {
            class: `md-callout${isFolded ? " md-callout-folded" : ""}${match[2] ? " md-callout-foldable" : ""}`,
            "data-callout": type,
          }),
        );
        const titleStart = pos + 1;
        decorations.push(Decoration.node(titleStart, titleStart + first.nodeSize, { class: "md-callout-title" }));
        const markerFrom = titleStart + 1;
        const markerTo = markerFrom + match[0].length - match[3]!.length;
        if (!touches(state, titleStart, titleStart + first.nodeSize)) hide(markerFrom, markerTo);
        else syntax(markerFrom, markerTo);
        decorations.push(
          Decoration.widget(
            markerFrom,
            () => {
              const icon = document.createElement("span");
              icon.className = "md-callout-icon";
              icon.contentEditable = "false";
              icon.setAttribute("aria-hidden", "true");
              return icon;
            },
            { side: -1, key: `icon-${type}`, ignoreSelection: true },
          ),
        );
        // The quote's first line is the title; the rest of that paragraph is body, as in Obsidian.
        const lineEnd = firstText.indexOf("\n");
        if (lineEnd >= 0)
          decorations.push(
            Decoration.inline(markerFrom + lineEnd, titleStart + first.nodeSize - 1, { class: "md-callout-body" }),
          );
        if (!match[3]!.trim())
          decorations.push(
            Decoration.widget(
              markerTo,
              () => {
                const title = document.createElement("span");
                title.className = "md-callout-default-title";
                title.contentEditable = "false";
                title.textContent = written.charAt(0).toUpperCase() + written.slice(1);
                return title;
              },
              { side: 1, key: `title-${written}` },
            ),
          );
        if (match[2])
          decorations.push(
            Decoration.widget(
              lineEnd >= 0 ? markerFrom + lineEnd : titleStart + first.nodeSize - 1,
              () => {
                const fold = document.createElement("button");
                fold.type = "button";
                fold.className = "md-callout-fold";
                fold.contentEditable = "false";
                // ui-allow: the fold button sits inside the editable text, where Tab belongs to the editor; a click folds it.
                fold.tabIndex = -1;
                fold.setAttribute("aria-expanded", String(!isFolded));
                fold.addEventListener("mousedown", (event) => {
                  event.preventDefault();
                  const editor = view();
                  editor?.dispatch(editor.state.tr.setMeta(FOLD_META, pos));
                });
                return fold;
              },
              { side: 1, key: `fold-${isFolded}`, ignoreSelection: true },
            ),
          );
      }
      return true;
    }

    if (!node.isTextblock) return true;
    const { text, start } = blockText(node, pos);

    // A `$$ … $$` paragraph is display math.
    const block = node.type.name === "paragraph" && text.includes("$$") ? BLOCK_MATH_RE.exec(text.trim()) : null;
    if (block && parent?.type.name !== "table_cell") {
      if (!touches(state, pos, pos + node.nodeSize)) {
        decorations.push(Decoration.node(pos, pos + node.nodeSize, { class: "md-math-source-hidden" }));
        const tex = block[1]!.trim();
        if (katex) decorations.push(Decoration.widget(pos, () => typeset(tex, true), { side: -1, key: `mb:${tex}` }));
        else loadKaTeX(() => refresh(view()));
      }
      return false;
    }

    if (text.includes("%%")) {
      for (const match of text.matchAll(PATTERNS.comment)) {
        const from = start + match.index!;
        decorations.push(Decoration.inline(from, from + match[0].length, { class: "md-comment" }));
      }
    }

    if (text.includes("==")) {
      for (const match of text.matchAll(PATTERNS.highlight)) {
        const from = start + match.index!;
        const to = from + match[0].length;
        decorations.push(Decoration.inline(from + 2, to - 2, { class: "md-highlight" }));
        if (touches(state, from, to)) {
          syntax(from, from + 2);
          syntax(to - 2, to);
        } else {
          hide(from, from + 2);
          hide(to - 2, to);
        }
      }
    }

    if (text.includes("#")) {
      for (const match of text.matchAll(PATTERNS.tag)) {
        const from = start + match.index! + match[1]!.length;
        decorations.push(Decoration.inline(from, from + match[2]!.length, { class: "md-tag" }));
      }
    }

    if (text.includes("[["))
      for (const match of text.matchAll(PATTERNS.wikilink)) {
        const from = start + match.index!;
        const to = from + match[0].length;
        const embed = match[1] === "!";
        const target = match[2]!.trim();
        const alias = match[3];
        const open = from + match[1]!.length + 2;
        const labelFrom = alias !== undefined ? open + match[2]!.length + 1 : open;
        const labelTo = to - 2;
        const revealed = touches(state, from, to);
        if (embed && IMAGE_EMBED.test(target) && !revealed) {
          const size = imageSize(alias);
          hide(from, to);
          decorations.push(
            Decoration.widget(
              from,
              () => {
                const image = document.createElement("img");
                image.className = "md-embed-image";
                image.src = host.imageURL(target);
                image.alt = target;
                if (size.width) image.width = size.width;
                if (size.height) image.height = size.height;
                return image;
              },
              { side: -1, key: `embed:${target}:${alias ?? ""}` },
            ),
          );
          continue;
        }
        decorations.push(
          Decoration.inline(revealed ? open : labelFrom, revealed ? labelTo : labelTo, {
            class: `md-wikilink${embed ? " md-embed" : ""}`,
            "data-href": wikilinkHref(target),
          }),
        );
        if (revealed) {
          syntax(from, open);
          syntax(labelTo, to);
        } else {
          hide(from, labelFrom);
          hide(labelTo, to);
        }
      }

    if (text.includes("$"))
      for (const match of text.matchAll(PATTERNS.math)) {
        const from = start + match.index!;
        const to = from + match[0].length;
        if (touches(state, from, to)) continue;
        const tex = match[1]!;
        if (!katex) {
          loadKaTeX(() => refresh(view()));
          continue;
        }
        hide(from, to);
        decorations.push(Decoration.widget(from, () => typeset(tex, false), { side: -1, key: `mi:${tex}` }));
      }
    return false;
  });
  return decorations;
}

function refresh(view: EditorView | null): void {
  if (view && !view.isDestroyed) view.dispatch(view.state.tr.setMeta(key, "refresh").setMeta("addToHistory", false));
}

/** What the plugin needs from the page. */
export interface ObsidianHost {
  imageURL(src: string): string;
}

/** The Obsidian syntax decorations (and callout fold state). */
export function obsidianSyntaxPlugin(host: ObsidianHost) {
  return $prose(() => {
    let current: EditorView | null = null;
    const view = () => current;
    return new Plugin<ObsidianState>({
      key,
      state: {
        init: (_config, state) => {
          const folded = new Set<number>();
          return {
            folded,
            decorations: decorateAll(state.doc, (from, to, scope) =>
              decorate(state, folded, host, view, from, to, scope),
            ),
            revealed: { from: state.selection.from, to: state.selection.to },
          };
        },
        apply(tr, previous, old, state) {
          const toggle = tr.getMeta(FOLD_META) as number | undefined;
          const selFrom = state.selection.from;
          const selTo = state.selection.to;
          const sameRevealed = previous.revealed.from === selFrom && previous.revealed.to === selTo;
          if (isHeadingIdSync(tr) && toggle === undefined && !tr.getMeta(key) && !pointerChanged(tr) && sameRevealed) {
            return previous;
          }
          let folded = previous.folded;
          if (tr.docChanged && folded.size > 0) {
            const mapped = new Set<number>();
            for (const pos of folded) mapped.add(tr.mapping.map(pos));
            folded = mapped;
          }
          if (toggle !== undefined) {
            folded = new Set(folded);
            if (folded.has(toggle)) folded.delete(toggle);
            else folded.add(toggle);
          }
          // While the button is down, a selection change reveals nothing new (pointerSelect.ts).
          const selectionOnly = !tr.selectionSet || isPointerSelecting(state);
          if (
            !tr.docChanged &&
            selectionOnly &&
            toggle === undefined &&
            !tr.getMeta(key) &&
            !pointerChanged(tr) &&
            old.doc === state.doc
          )
            return previous;
          const revealed = sameRevealed ? previous.revealed : { from: selFrom, to: selTo };
          if (tr.getMeta(key) || old.doc !== tr.before)
            return {
              folded,
              revealed,
              decorations: decorateAll(state.doc, (from, to, scope) =>
                decorate(state, folded, host, view, from, to, scope),
              ),
            };
          // A change redraws the blocks it touched, the blocks around the selection the last
          // decorations revealed and around the one they reveal now, and a callout folded or opened.
          const doc = state.doc;
          const ranges = [
            ...changedBlocks(tr),
            blocksAround(doc, tr.mapping.map(previous.revealed.from, -1), tr.mapping.map(previous.revealed.to, 1)),
            blocksAround(doc, selFrom, selTo),
          ];
          if (toggle !== undefined) ranges.push(blocksAround(doc, toggle, toggle + 1));
          const decorations = redecorate(previous.decorations, tr, mergeRanges(ranges), (from, to, scope) =>
            decorate(state, folded, host, view, from, to, scope),
          );
          return { folded, revealed, decorations };
        },
      },
      view(editorView) {
        current = editorView;
        return { destroy: () => void (current = null) };
      },
      props: {
        decorations: (state) => key.getState(state)?.decorations,
      },
    });
  });
}
