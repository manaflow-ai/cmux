// Milkdown (ProseMirror with remark) configured for files, without UI chrome. Loads and serializes
// through the source map (sourceMap.ts), so unedited blocks are written back byte for byte.
// MarkdownPage.tsx owns saving.
import {
  Editor,
  editorViewCtx,
  editorViewOptionsCtx,
  remarkCtx,
  remarkStringifyOptionsCtx,
  rootCtx,
  schemaCtx,
  serializerCtx,
} from "@milkdown/kit/core";
import { clipboard } from "@milkdown/kit/plugin/clipboard";
import { history } from "@milkdown/kit/plugin/history";
import { headingIdGenerator, imageSchema, linkSchema } from "@milkdown/kit/preset/commonmark";
import { gfm } from "@milkdown/kit/preset/gfm";
import type { Mark, Node as ProseNode, Schema } from "@milkdown/kit/prose/model";
import { Plugin, PluginKey, TextSelection, type EditorState, type Transaction } from "@milkdown/kit/prose/state";
import { Decoration, DecorationSet, type EditorView, type NodeViewConstructor } from "@milkdown/kit/prose/view";
import { ParserState, type SerializerState } from "@milkdown/kit/transformer";
import { $nodeSchema, $prose } from "@milkdown/kit/utils";
import "../../markdown-task-checkbox.css";
import { createElement } from "react";
import { renderToStaticMarkup } from "react-dom/server";
import { TaskCheckbox } from "../../ui/TaskCheckbox";
import { isPageHidden, onPageVisibilityChange } from "../../ui/visibleInterval";
import {
  autolinkPlugin,
  brokenLinkPlugin,
  caretAt,
  followCursorPlugin,
  linkBubblePlugin,
  pasteLinkPlugin,
  refreshLinks,
  type AutolinkSpelling,
  type LinkBubbleSlot,
  type LinkHost,
} from "./linkEditing";
import { frontmatterRows, frontmatterTable } from "./frontmatter";
import {
  findHeading,
  headingPosition,
  headingStructureVersion,
  headingTargets,
  stepHeadings,
  type HeadingTarget,
} from "./links";
import { sameOutlineHeadings } from "./outline";
import { githubReferences } from "../../githubReferences";
import { LinkOverlays } from "./overlays";
import {
  DEFINITION_LINE,
  RAW_NODE,
  parseSourceMap,
  rawNode,
  reparseTail,
  serializeWithSourceMap,
  sourceMapNodes,
  type MdastRoot,
  type RawKind,
  type RemarkLike,
  type SourceBlock,
  type SourceMap,
} from "./sourceMap";
import { SLICE_META, changedBlocks, decorateAll, redecorate } from "./redecorate";
import { quoteLines } from "./selectionQuote";
import {
  commentDecorations,
  commentMarkersKey,
  commentMarkersPlugin,
  topIndexForLine,
  type ViewerComment,
} from "./comments";
import { NearCodeBlocks } from "./nearCode";
import { NearRunBlocks, runControls, type RunButtonHost } from "./runButtons";
import { isRunnableLanguage, runbookSteps, runnableCommand, type RunbookBlock, type RunbookStep } from "./runbook";
import {
  adjustHeadingCounts,
  boundedCommonmark,
  containsHeading,
  isHeadingIdSync,
  stampHeadingIds,
} from "./commonmarkSync";
import { imageSize, obsidianSyntaxPlugin } from "./obsidian";
import { paddingSelectPlugin } from "./paddingSelect";
import { isPointerSelecting, pointerChanged, pointerSelectPlugin } from "./pointerSelect";
import {
  ResizableTableView,
  tableClipboard,
  tableDragOutPlugin,
  tableTextSelectPlugin,
  tableKeyDown,
  tableViewAt,
  type TableWidths,
} from "./tables";

/** What the editor needs from its page. */
export interface MarkdownEditorHost {
  /** Opens a link the user activated (Cmd-click, or click when read only). */
  openLink(href: string): void;
  /** The URL an image source loads from (relative sources go through the host). */
  imageURL(src: string): string;
  /** Approves all guarded web images in the document; called only by its visible button. */
  loadRemoteImages?(): Promise<void>;
  /** Refreshes blocked image views when document approval changes. */
  observeRemoteImages?(refresh: () => void): () => void;
  /** Code token decorations; `null` while the grammar loads (then `refresh`). */
  highlight?(code: string, language: string, refresh: () => void): CodeToken[] | null;
  /** Renders a diagram block (mermaid, vega-lite, vega) into `target`. */
  renderDiagram?(language: string, source: string, target: HTMLElement): void;
  /** A label for a raw block kind, diagram error and similar page strings. */
  label(key: EditorLabel): string;
  /** Sanitized HTML for an HTML block's preview. */
  htmlPreview?(html: string): DocumentFragment | null;
  /** The workspace's GitHub `owner/repo`, for bare issue references. */
  githubRepository?: string;
  /** Link checks, bubble strings, path completion and copying. */
  links?: LinkHost;
  /**
   * Column widths the user dragged, per file. A view setting, not written to the file: the host
   * keeps them in its extended attribute (MARKDOWN-TABLE-WIDTHS-DESIGN.md).
   */
  tableWidths?: TableWidths;
  /** Delete on a comment card: the host forgets `id` and resends the list. */
  deleteComment?(id: string): void;
  /** The Run button of shell code blocks (runButtons.ts); none without it. */
  run?: RunButtonHost;
  /** Opens a rendered diagram SVG in a zoom/pan lightbox; none without it. */
  diagramZoom?: { label: string; open(language: string, svg: SVGSVGElement): void };
}

export type EditorLabel =
  | "frontmatter"
  | "html"
  | "definition"
  | "source"
  | "plainText"
  | "document"
  | "remoteImageBlocked"
  | "remoteImageLoad"
  | "comment"
  | "deleteComment";

/** One colored token of a code block, by offset into its text. */
export interface CodeToken {
  from: number;
  to: number;
  style: string;
}

export interface MarkdownEditorOptions {
  root: HTMLElement;
  host: MarkdownEditorHost;
  readOnly?: boolean;
  /** Called for each user document change (not loads or normalization). */
  onUserEdit?(): void;
  /** Where the link bubble's state goes (rendered by LinkOverlayHost). */
  overlays?: LinkOverlays;
  /** After each load: whether a runnable shell block exists (toolbar's Run all). */
  onRunnable?(runnable: boolean): void;
  /** The headings for the outline rail, once a frame when changed. */
  onOutline?(headings: readonly HeadingTarget[]): void;
  /** Heading positions shifted without changing the outline's headings (slug, text, level). */
  onOutlinePositions?(): void;
}

/** The languages a diagram node view renders. */
export const DIAGRAM_LANGUAGES = new Set(["mermaid", "vega-lite", "vegalite", "vega"]);

const LOAD_META = "cmuxMarkdownLoad";

/**
 * Longer texts open in slices (`MarkdownEditor.loadInSlices`): this much first, then SLICE_CHARS
 * per task. bench/markdown-viewer-stress.bench.ts: a 1 MB file in one task took 9.6 s to show
 * anything; 50 MB never did.
 */
const FIRST_SLICE_CHARS = 16 * 1024;
/** Most blocks the first slice shows: more than a screen. */
const FIRST_SLICE_BLOCKS = 48;
const SLICE_CHARS = 64 * 1024;
/** Fewest parsed blocks a slice load inserts at once (`loadInSlices`). */
const MIN_SLICE_BLOCKS = 256;
/** The most it puts in at once: a few hundred ms of DOM. */
const MAX_SLICE_BLOCKS = 4_096;

/** Where a slice of `text` meant to end near `at` ends: after the line break at or past it. */
function sliceEnd(text: string, at: number): number {
  if (at >= text.length) return text.length;
  const lineEnd = text.indexOf("\n", at);
  // A line far longer than a slice (5 MB) is cut inside; reparseTail parses it again.
  return lineEnd < 0 || lineEnd - at > SLICE_CHARS ? at : lineEnd + 1;
}

/** How many characters `a` and `b` share from the start. */
function commonPrefixLength(a: string, b: string): number {
  const length = Math.min(a.length, b.length);
  // Chunked: native slice equality is faster than a character loop.
  const CHUNK = 4096;
  let at = 0;
  while (at + CHUNK <= length && a.slice(at, at + CHUNK) === b.slice(at, at + CHUNK)) at += CHUNK;
  while (at < length && a.charCodeAt(at) === b.charCodeAt(at)) at++;
  return at;
}

/** Raw block: text kept verbatim (front matter, definitions, HTML blocks). */
const rawSchema = $nodeSchema(RAW_NODE, () => ({
  content: "text*",
  group: "block",
  marks: "",
  code: true,
  defining: true,
  attrs: { kind: { default: "source" } },
  parseDOM: [
    {
      tag: "pre[data-cmux-raw]",
      preserveWhitespace: "full" as const,
      getAttrs: (dom: HTMLElement) => ({ kind: dom.dataset.cmuxRaw ?? "source" }),
    },
  ],
  toDOM: (node: ProseNode) => ["pre", { "data-cmux-raw": node.attrs.kind }, ["code", 0]],
  parseMarkdown: {
    match: (node: { type: string }) => node.type === "cmuxRaw",
    runner: () => {},
  },
  toMarkdown: {
    match: (node: ProseNode) => node.type.name === RAW_NODE,
    runner: (state: SerializerState, node: ProseNode) => {
      const text = node.textContent;
      state.addNode("html", undefined, node.attrs.kind === "frontmatter" ? `---\n${text}\n---` : text);
    },
  },
}));

type ReferenceData = { data?: { cmuxReference?: unknown; cmuxAutolink?: AutolinkSpelling } };

/** The mdast node for a bare-URL autolink (`literalAutolinkHandler` writes it verbatim). */
const LITERAL_AUTOLINK = "cmuxLiteralAutolink";

/**
 * Text as remark writes it, except Obsidian `[[wikilink]]`/`![[embed]]` stays as typed: remark
 * escaped every `[`, turning `[[note]]` into `\[\[note]]` on edit.
 */
const WIKILINK_UNESCAPE_RE = /\\\[\\\[([^\]\n]*?)\]\]/g;
const EDITOR_WS_RUN_RE = /\s+/g;
const EDITOR_WS_CHAR_RE = /\s/;
const EDITOR_EOL_RE = /\r?\n/g;

function textHandler(
  node: { value?: unknown },
  _parent: unknown,
  state: { safe(value: string, info: unknown): string },
  info: unknown,
): string {
  return state.safe(String(node.value ?? ""), info).replace(WIKILINK_UNESCAPE_RE, "[[$1]]");
}

/** Writes a bare-URL autolink as text; the default `link` handler would write `<url>`. */
function literalAutolinkHandler(node: { value?: unknown }): string {
  return String(node.value ?? "");
}

/**
 * Links keep their spelling through edits: reference `[text][ref]`, bare URL (GFM autolink),
 * `<url>`, else inline.
 */
const referenceLinkSchema = linkSchema.extendSchema((previous) => (ctx) => {
  const base = previous(ctx);
  return {
    ...base,
    attrs: { ...base.attrs, reference: { default: null }, autolink: { default: null } },
    // Reference and spelling are markdown-only; the anchor gets base attributes.
    toDOM: (mark: Mark) => base.toDOM!(mark.type.create({ href: mark.attrs.href, title: mark.attrs.title }), true),
    parseMarkdown: {
      match: base.parseMarkdown.match,
      runner: (state, node, markType) => {
        state.openMark(markType, {
          href: node.url as string,
          title: (node.title as string | null) ?? null,
          reference: (node as ReferenceData).data?.cmuxReference ?? null,
          autolink: (node as ReferenceData).data?.cmuxAutolink ?? null,
        });
        state.next(node.children);
        state.closeMark(markType);
      },
    },
    toMarkdown: {
      match: base.toMarkdown.match,
      runner: (state, mark, node) => {
        const reference = mark.attrs.reference as Record<string, string> | null;
        const href = String(mark.attrs.href ?? "");
        const text = node.textContent;
        // Stays bare while its text is the URL (GFM adds `http://` to `www.`).
        if (mark.attrs.autolink === "literal" && !mark.attrs.title && (text === href || `http://${text}` === href)) {
          state.withMark(mark, LITERAL_AUTOLINK, undefined, { value: text });
          return;
        }
        if (!reference) return base.toMarkdown.runner(state, mark, node);
        // `[text]` and `[text][]` use the text as label: once it changes, write `[text][label]` to
        // keep the definition.
        const same = (a: string, b: string) =>
          a.trim().toLowerCase().replace(EDITOR_WS_RUN_RE, " ") ===
          b.trim().toLowerCase().replace(EDITOR_WS_RUN_RE, " ");
        const referenceType =
          reference.referenceType !== "full" && !same(node.textContent, reference.label)
            ? "full"
            : reference.referenceType;
        state.withMark(mark, "linkReference", undefined, { ...reference, referenceType });
      },
    },
  };
});

/** Images keep a reference (`![alt][ref]`) the same way. */
const referenceImageSchema = imageSchema.extendSchema((previous) => (ctx) => {
  const base = previous(ctx);
  return {
    ...base,
    attrs: { ...base.attrs, reference: { default: null } },
    parseMarkdown: {
      match: base.parseMarkdown.match,
      runner: (state, node, type) => {
        state.addNode(type, {
          src: node.url as string,
          alt: node.alt as string,
          title: node.title as string,
          reference: (node as ReferenceData).data?.cmuxReference ?? null,
        });
      },
    },
    toMarkdown: {
      match: base.toMarkdown.match,
      runner: (state, node) => {
        const reference = node.attrs.reference as Record<string, string> | null;
        if (reference) state.addNode("imageReference", undefined, undefined, { ...reference, alt: node.attrs.alt });
        else base.toMarkdown.runner(state, node);
      },
    },
  };
});

export class MarkdownEditor {
  private editor: Editor | null = null;
  private view: EditorView | null = null;
  private schema: Schema | null = null;
  private remark: RemarkLike | null = null;
  private serializeDoc: ((doc: ProseNode) => string) | null = null;
  private headingId: ((node: ProseNode) => string) | null = null;
  private baseline: SourceMap = { text: "", blocks: [] };
  private baselineDoc: ProseNode | null = null;
  private baselineHasDefinition = false;
  private baselineRunnable: boolean | null = null;
  private lastSnapshot: { doc: ProseNode; map: SourceMap } | null = null;
  /** The file's viewer comments, redrawn after each load. */
  private comments: ViewerComment[] = [];
  private readOnly: boolean;
  private eol = "\n";

  /** Link overlay state; the page renders it with LinkOverlayHost. */
  readonly overlays: LinkOverlays;

  constructor(private readonly options: MarkdownEditorOptions) {
    this.readOnly = options.readOnly ?? false;
    this.overlays = options.overlays ?? new LinkOverlays();
  }

  async create(): Promise<void> {
    const { root, host } = this.options;
    const editor = Editor.make()
      .config((ctx) => {
        ctx.set(rootCtx, root);
        // User-edited blocks are written in the most common markdown spelling.
        ctx.update(remarkStringifyOptionsCtx, (options) => ({
          ...options,
          bullet: "-" as const,
          emphasis: "_" as const,
          strong: "*" as const,
          fence: "`" as const,
          rule: "-" as const,
          listItemIndent: "one" as const,
          incrementListMarker: true,
          handlers: { ...options.handlers, [LITERAL_AUTOLINK]: literalAutolinkHandler, text: textHandler },
        }));
        ctx.update(editorViewOptionsCtx, (options) => ({
          ...options,
          editable: () => !this.readOnly,
          // The editable region's accessible name and kind (multi-line text field).
          attributes: {
            class: "md-prose",
            spellcheck: "true",
            "aria-label": host.label("document"),
            "aria-multiline": "true",
            role: "textbox",
          },
          nodeViews: nodeViews(host),
          // Cmd-click follows a link or footnote (DOM click below); ProseMirror must not also select the node.
          handleClick: (_view, _pos, event) =>
            event.metaKey &&
            !!(event.target as Element | null)?.closest?.(
              'a[href], sup[data-type="footnote_reference"], .md-wikilink[data-href]',
            ),
          // Obsidian's table keys (tables.ts): before every plugin's keymap.
          handleKeyDown: (view, event) => tableKeyDown(view, event, this.schema),
          handleDOMEvents: {
            click: (_view, event) => this.handleClick(event),
            auxclick: (_view, event) => this.handleClick(event),
            // A cell selection copies as a Markdown table (and HTML for spreadsheets).
            copy: (view, event) => tableClipboard(view, event, (cell) => this.inlineMarkdown(cell), true),
            cut: (view, event) => tableClipboard(view, event, (cell) => this.inlineMarkdown(cell), this.readOnly),
          },
        }));
      })
      // Before gfm's table editing: its Shift-click handler would end the event first.
      .use(tableTextSelectPlugin)
      .use(boundedCommonmark)
      .use(gfm)
      .use(referenceLinkSchema)
      .use(referenceImageSchema)
      .use(history)
      // Before Milkdown's clipboard, so a pasted URL becomes a link.
      .use(pasteLinkPlugin(() => this.readOnly))
      .use(autolinkPlugin(() => this.readOnly))
      .use(clipboard)
      .use(rawSchema)
      .use(pointerSelectPlugin)
      .use(paddingSelectPlugin)
      .use(tableDragOutPlugin)
      .use(activeBlockPlugin)
      .use(taskCheckboxPlugin())
      .use(githubReferencePlugin(() => host.githubRepository))
      .use(obsidianSyntaxPlugin(host))
      .use(userEditPlugin(() => this.options.onUserEdit?.()))
      .use(loadingGuardPlugin(() => this.slicing !== null))
      .use(codeHighlightPlugin(host))
      .use(commentMarkersPlugin())
      .use(docChangePlugin((doc, previous) => this.outlineChanged(doc, previous)));
    if (host.links)
      editor
        .use(brokenLinkPlugin(host.links))
        .use(followCursorPlugin())
        .use(
          linkBubblePlugin(
            {
              host: host.links,
              overlays: this.overlays,
              readOnly: () => this.readOnly,
              openLink: (href) => host.openLink(href),
            },
            this.bubble,
          ),
        );
    await editor.create();
    this.editor = editor;
    editor.action((ctx) => {
      this.view = ctx.get(editorViewCtx);
      this.schema = ctx.get(schemaCtx);
      this.remark = ctx.get(remarkCtx) as unknown as RemarkLike;
      this.serializeDoc = ctx.get(serializerCtx);
      this.headingId = ctx.get(headingIdGenerator.key);
    });
  }

  /** A table cell's content as one-line Markdown (for copying cells as a table). */
  private inlineMarkdown(cell: ProseNode): string {
    if (!this.schema || !this.serializeDoc) return cell.textContent;
    const blocks: ProseNode[] = [];
    cell.forEach((child) => blocks.push(child));
    return this.serializeDoc(this.schema.topNodeType.create(null, blocks)).trim();
  }

  private handleClick(event: MouseEvent): boolean {
    const target = event.target as Element | null;
    if (event.type === "click" && this.toggleTask(target, event)) return true;
    if (event.type === "click" && this.followFootnote(target, event)) return true;
    // A [[wikilink]] opens like a link: Cmd-click, or click when read only.
    const wikilink = target?.closest?.(".md-wikilink[data-href]");
    if (wikilink && event.type === "click" && (event.metaKey || this.readOnly)) {
      event.preventDefault();
      this.options.host.openLink(wikilink.getAttribute("data-href") ?? "");
      return true;
    }
    const anchor = target?.closest?.("a[href]");
    if (!anchor) return false;
    // A link never navigates the page; it opens on Cmd-click, or click when read only.
    event.preventDefault();
    if (event.type === "click" && (event.metaKey || this.readOnly)) {
      this.options.host.openLink(anchor.getAttribute("href") ?? "");
      return true;
    }
    return false;
  }

  /**
   * Footnotes jump both ways: following a reference (Cmd-click, or click when read only) goes to
   * its definition; clicking a definition's label returns to the first reference.
   */
  private followFootnote(target: Element | null, event: MouseEvent): boolean {
    const root = this.view?.dom;
    if (!root || !target) return false;
    const reference = target.closest?.('sup[data-type="footnote_reference"]');
    if (reference && (event.metaKey || this.readOnly)) {
      const label = reference.getAttribute("data-label") ?? "";
      const definition = [...root.querySelectorAll('[data-type="footnote_definition"]')].find(
        (element) => element.getAttribute("data-label") === label,
      );
      if (!definition) return false;
      event.preventDefault();
      this.scrollTo(definition);
      return true;
    }
    const term = target.closest?.('[data-type="footnote_definition"] > dt');
    if (term) {
      const label = term.parentElement?.getAttribute("data-label") ?? "";
      const first = [...root.querySelectorAll('sup[data-type="footnote_reference"]')].find(
        (element) => element.getAttribute("data-label") === label,
      );
      if (!first) return false;
      event.preventDefault();
      this.scrollTo(first);
      const view = this.view!;
      caretAt(view, view.posAtDOM(first, 0) + 1);
      return true;
    }
    return false;
  }

  private scrollTo(element: Element): void {
    const reduce = globalThis.matchMedia?.("(prefers-reduced-motion: reduce)").matches === true;
    element.scrollIntoView({ behavior: reduce ? "auto" : "smooth", block: "start" });
  }

  /** Scrolls to the heading a `#anchor` names (GitHub slugs, `-1` for repeats). */
  scrollToAnchor(anchor: string): boolean {
    const view = this.view;
    if (!view) return false;
    const heading = findHeading(view.state.doc, anchor);
    const dom = heading ? view.nodeDOM(heading.pos) : null;
    if (!(dom instanceof Element)) return false;
    this.scrollTo(dom);
    return true;
  }

  private outlineDoc: ProseNode | null = null;
  private outlineFrame = 0;
  private stopOutlineVisibility: (() => void) | null = null;
  private outline: readonly HeadingTarget[] = [];
  private outlineReady = false;
  private outlineVersion = -1;

  private outlineOwnerDoc(): Document | undefined {
    return (
      this.view?.dom.ownerDocument ??
      this.options.root.ownerDocument ??
      (typeof document === "undefined" ? undefined : document)
    );
  }

  private deferOutlineUntilVisible(ownerDoc: Document | undefined): void {
    if (this.stopOutlineVisibility || !ownerDoc) return;
    this.stopOutlineVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) return;
      const stop = this.stopOutlineVisibility;
      this.stopOutlineVisibility = null;
      stop?.();
      if (!this.outlineDoc || !this.view) return;
      this.scheduleOutlineFlush();
    }, ownerDoc);
  }

  private clearOutlineVisibility(): void {
    if (!this.stopOutlineVisibility) return;
    this.stopOutlineVisibility();
    this.stopOutlineVisibility = null;
  }

  private scheduleOutlineFlush(): void {
    const ownerDoc = this.outlineOwnerDoc();
    if (isPageHidden(ownerDoc)) {
      if (this.outlineFrame) {
        cancelAnimationFrame(this.outlineFrame);
        this.outlineFrame = 0;
      }
      this.deferOutlineUntilVisible(ownerDoc);
      return;
    }
    this.clearOutlineVisibility();
    if (this.outlineFrame) return;
    this.outlineFrame = requestAnimationFrame(() => {
      this.outlineFrame = 0;
      const liveDoc = this.outlineOwnerDoc();
      if (isPageHidden(liveDoc)) {
        this.deferOutlineUntilVisible(liveDoc);
        return;
      }
      const doc = this.outlineDoc;
      if (!doc) return;
      const version = headingStructureVersion(doc);
      if (this.outlineReady && version === this.outlineVersion) {
        this.options.onOutlinePositions?.();
        return;
      }
      this.outlineVersion = version;
      const next = headingTargets(doc);
      const same = this.outlineReady && sameOutlineHeadings(next, this.outline);
      this.outlineReady = true;
      if (!same) {
        this.outline = next;
        this.options.onOutline?.(next);
      } else {
        this.options.onOutlinePositions?.();
      }
    });
  }

  /** On a changed document, sends headings to `onOutline` next frame only if visible headings differ. */
  private outlineChanged(doc: ProseNode, previous: ProseNode | null): void {
    if (!this.options.onOutline && !this.options.onOutlinePositions) return;
    // Keep the heading BlockIndex stepped incrementally even when brokenLinkPlugin is not installed.
    if (previous && !this.options.host.links) stepHeadings(previous, doc);
    // While a long file loads in slices, keep the first screen's outline steady and publish the
    // complete outline once slicing finishes instead of churning OutlineRail DOM + layout per slice.
    if (this.slicing) return;
    this.outlineDoc = doc;
    this.scheduleOutlineFlush();
  }

  /** The element a heading draws as (`onOutline`'s `pos`). */
  headingElement(pos: number): HTMLElement | null {
    const dom = this.view?.nodeDOM(pos);
    return dom instanceof HTMLElement ? dom : null;
  }

  /** The element the `index`-th heading draws as, using its live position in the current document. */
  headingElementAt(index: number): HTMLElement | null {
    const doc = this.view?.state.doc;
    if (!doc) return null;
    const pos = headingPosition(doc, index);
    return pos === undefined ? null : this.headingElement(pos);
  }

  /** Re-checks broken-link marks (the host answered). */
  refreshLinks(): void {
    if (this.view && this.options.host.links) refreshLinks(this.view);
  }

  private readonly bubble: LinkBubbleSlot = { current: null };

  /** Opens the link bubble's edit form on the selection or link at the caret (`link` command, Cmd-K). */
  openLinkPopover(): void {
    if (!this.view || !this.options.host.links || this.readOnly) return;
    this.bubble.current?.editAtSelection();
  }

  /** Forgets all tables' column widths in the file (`resetTableWidths` command). */
  resetTableWidths(): void {
    this.options.host.tableWidths?.clear();
  }

  /**
   * Forgets column widths of the table around `target` (right-click Reset Column Widths); false
   * when `target` is in no table.
   */
  resetTableWidthsAt(target: Element | null): boolean {
    const view = tableViewAt(target);
    view?.resetWidths();
    return !!view;
  }

  /** Index among the document's tables of the table around `target`, or null. */
  tableIndexAt(target: Element | null): number | null {
    const wrapper = target?.closest?.(".tableWrapper");
    if (!wrapper || !this.view?.dom.contains(wrapper)) return null;
    const index = [...this.view.dom.querySelectorAll(".tableWrapper")].indexOf(wrapper);
    return index >= 0 ? index : null;
  }

  /** Clicking a task item's box (left of its text) toggles it. */
  private toggleTask(target: Element | null, event: MouseEvent): boolean {
    const item = target?.closest?.('li[data-item-type="task"]');
    const checkbox = target?.closest?.(".cmux-markdown-checkbox");
    const view = this.view;
    if (!item || !view || this.readOnly || (!checkbox && event.clientX >= item.getBoundingClientRect().left))
      return false;
    const inside = view.posAtDOM(item, 0);
    const $pos = view.state.doc.resolve(inside);
    for (let depth = $pos.depth; depth > 0; depth--) {
      const node = $pos.node(depth);
      if (node.type.name !== "list_item" || node.attrs.checked == null) continue;
      view.dispatch(
        view.state.tr.setNodeMarkup($pos.before(depth), undefined, { ...node.attrs, checked: !node.attrs.checked }),
      );
      event.preventDefault();
      return true;
    }
    return false;
  }

  /**
   * Replaces the document with `text` as the save baseline. Not undoable. A text sharing a start
   * with the baseline (file appended on disk) reparses only from the first changed block. A long
   * text shows its first screen at once, the rest in slices per task (`loadInSlices`); edits are
   * refused until the last slice.
   */
  load(text: string): void {
    const { schema, remark } = this.required();
    this.cancelSlices();
    this.eol = /\r\n/.test(text.slice(0, text.indexOf("\n") + 1)) ? "\r\n" : "\n";
    const build = (root: MdastRoot) => buildNodes(schema, root);
    const raw = (kind: RawKind, value: string) => rawNode(schema, kind, value);
    const previous = this.baseline;
    if (previous.blocks.length && !this.baselineHasDefinition) {
      // Only from where the texts differ; earlier blocks are the editor's own nodes.
      const same = commonPrefixLength(previous.text, text);
      if (same === text.length && same === previous.text.length) return this.show(previous, false);
      const lineStart = same > 0 ? text.lastIndexOf("\n", same - 1) + 1 : 0;
      if (!DEFINITION_LINE.test(text.slice(lineStart))) {
        if (text.length - same <= SLICE_CHARS) {
          const { kept, tail } = reparseTail(previous.blocks, text, same, remark, build, raw);
          return this.show({ text, blocks: [...previous.blocks.slice(0, kept), ...tail] }, false);
        }
        // More than a slice changed: the rest comes in slices after the kept blocks, if the document
        // still holds the baseline's nodes (no edits since last load or save).
        if (this.holdsBaseline()) return this.loadInSlices(text, { blocks: previous.blocks, same });
      }
    }
    if (text.length > FIRST_SLICE_CHARS) return this.loadInSlices(text);
    this.show(parseSourceMap(text, remark, build, raw));
  }

  /** The document's top-level nodes are the baseline's, in order. */
  private holdsBaseline(): boolean {
    const doc = this.required().view.state.doc;
    let index = 0;
    for (const block of this.baseline.blocks)
      for (const node of block.nodes) if (index >= doc.childCount || doc.child(index++) !== node) return false;
    return index === doc.childCount;
  }

  /** A slice load in progress: its text and how to stop it (another load, destroy). */
  private slicing: { text: string; cancel: () => void; settle: () => void } | null = null;

  /** Loads remaining slices now, for readers of the whole document (Run all). */
  settle(): void {
    this.slicing?.settle();
  }

  private cancelSlices(): void {
    const slicing = this.slicing;
    if (!slicing) return;
    this.slicing = null;
    slicing.cancel();
  }

  /**
   * Loads a long `text` a slice per task: FIRST_SLICE_CHARS first, then about SLICE_CHARS each,
   * each reparsed from the previous slice's last block (`reparseTail`) and appended. User edits
   * are refused until the last slice; a save meanwhile keeps the file as is (`snapshot` answers
   * `text`). A text with definitions is parsed whole again at the end, since a definition resolves
   * links in earlier slices.
   */
  private loadInSlices(text: string, prior?: { blocks: readonly SourceBlock[]; same: number }): void {
    const { view, schema, remark } = this.required();
    const build = (root: MdastRoot) => buildNodes(schema, root);
    const raw = (kind: RawKind, value: string) => rawNode(schema, kind, value);
    let cut: number;
    let placeholder = false;
    const blocks: SourceBlock[] = [];
    const getHeadingId = this.headingId;
    const headingCounts = new Map<string, number>();
    const stampBlockRange = (fromIndex: number, toIndex: number) => {
      if (!getHeadingId) return;
      for (let i = fromIndex; i < toIndex; i++) {
        const block = blocks[i]!;
        let changed = false;
        let nextNodes: ProseNode[] | null = null;
        for (let j = 0; j < block.nodes.length; j++) {
          const node = block.nodes[j]!;
          const stamped = stampHeadingIds(node, getHeadingId, headingCounts);
          if (stamped !== node && !changed) {
            changed = true;
            nextNodes = block.nodes.slice(0, j);
          }
          if (changed) nextNodes!.push(stamped);
        }
        if (changed) blocks[i] = { ...block, nodes: nextNodes! };
      }
    };
    // How many of `blocks` the document shows.
    let showing: number;
    if (prior) {
      // The document already shows the blocks before the change (`holdsBaseline`).
      cut = prior.same;
      blocks.push(...prior.blocks);
      showing = blocks.length;
      if (getHeadingId) {
        for (const block of blocks) {
          for (const node of block.nodes) adjustHeadingCounts(node, getHeadingId, headingCounts, 1);
        }
      }
    } else {
      cut = sliceEnd(text, FIRST_SLICE_CHARS);
      const first = parseSourceMap(text.slice(0, cut), remark, build, raw);
      blocks.push(...first.blocks);
      // A screen's worth: 16 KB of small tables is hundreds of table views.
      showing = Math.min(blocks.length, FIRST_SLICE_BLOCKS);
      stampBlockRange(0, showing);
      // The first slice replaces the whole document; ProseMirror needs one block, so an empty
      // slice shows an empty paragraph that the next replaces.
      const nodes: (typeof blocks)[number]["nodes"][number][] = [];
      for (let i = 0; i < showing; i += 1) {
        const blockNodes = blocks[i]!.nodes;
        for (let j = 0; j < blockNodes.length; j += 1) nodes.push(blockNodes[j]!);
      }
      placeholder = nodes.length === 0;
      const replaceAll = view.state.tr.replaceWith(
        0,
        view.state.doc.content.size,
        placeholder ? [schema.nodes.paragraph.create()] : nodes,
      );
      view.dispatch(replaceAll.setMeta(LOAD_META, true).setMeta("addToHistory", false));
    }
    // The blocks shown, in order, and the first reparsed since.
    let shown = blocks.slice(0, showing);
    let dirty = shown.length;
    // Replaces the shown blocks from `dirty` on with the blocks from `dirty` on.
    const dispatch = (last: boolean) => {
      const view = this.view!;
      const doc = view.state.doc;
      let dropped = 0;
      for (let index = dirty; index < shown.length; index++) {
        const droppedNodes = shown[index]!.nodes;
        dropped += droppedNodes.length;
        if (getHeadingId) {
          for (const node of droppedNodes) adjustHeadingCounts(node, getHeadingId, headingCounts, -1);
        }
      }
      if (placeholder) dropped = doc.childCount;
      let from = doc.content.size;
      for (let index = 0; index < dropped; index++) from -= doc.child(doc.childCount - 1 - index).nodeSize;
      stampBlockRange(dirty, blocks.length);
      const added: (typeof blocks)[number]["nodes"][number][] = [];
      for (let i = dirty; i < blocks.length; i += 1) {
        const blockNodes = blocks[i]!.nodes;
        for (let j = 0; j < blockNodes.length; j += 1) added.push(blockNodes[j]!);
      }
      placeholder = from === 0 && added.length === 0;
      const tr = view.state.tr.replaceWith(
        from,
        doc.content.size,
        placeholder ? [schema.nodes.paragraph.create()] : added,
      );
      tr.setMeta(LOAD_META, true).setMeta("addToHistory", false);
      // The last slice draws decorations once for the whole document (redecorate.ts).
      tr.setMeta(SLICE_META, last ? "last" : "part");
      view.dispatch(tr);
      shown = [...blocks];
      dirty = shown.length;
    };
    // A reload shows its first slice at once.
    let eager = !!prior;
    let step = SLICE_CHARS;
    let timer: ReturnType<typeof setTimeout> | null = null;
    const next = () => {
      timer = null;
      if (this.slicing !== slicing || !this.view) return;
      const same = cut;
      cut = sliceEnd(text, Math.min(text.length, cut + step));
      const { kept, tail } = reparseTail(blocks, text.slice(0, cut), same, remark, build, raw);
      // A reparsed block is redrawn: one long block (100,000-line fence, 5 MB line) makes the next
      // slice at least twice its size, so parsing is O(log n).
      const lastBlock = tail[tail.length - 1];
      step = Math.max(SLICE_CHARS, lastBlock ? 2 * (lastBlock.end - lastBlock.start) : 0);
      blocks.length = kept;
      blocks.push(...tail);
      dirty = Math.min(dirty, kept);
      const done = cut >= text.length;
      // ProseMirror's view walks every top-level node per change, so slices go in once they equal the
      // shown block count, capped at MAX_SLICE_BLOCKS (DOM per change): few changes when short,
      // bounded tasks when long.
      const batch = Math.min(MAX_SLICE_BLOCKS, Math.max(MIN_SLICE_BLOCKS, shown.length));
      if (done || eager || blocks.length - dirty >= batch) {
        dispatch(done);
        eager = false;
      }
      if (!done) {
        timer = setTimeout(next, 0);
        return;
      }
      this.slicing = null;
      const parse = (whole: string) => parseSourceMap(whole, remark, build, raw);
      // A definition resolves links in earlier slices: such a text is parsed whole again.
      const hasDefinition = DEFINITION_LINE.test(text);
      this.show(hasDefinition ? parse(text) : { text, blocks }, hasDefinition);
      this.outlineChanged(this.view.state.doc, null);
    };
    const cancel = () => {
      if (timer !== null) clearTimeout(timer);
      timer = null;
    };
    const slicing = {
      text,
      cancel,
      // The rest now, in this task.
      settle: () => {
        while (this.slicing === slicing && this.view) {
          cancel();
          next();
        }
      },
    };
    this.slicing = slicing;
    // Held until the last slice: no blocks, so nothing is written from them.
    this.baseline = { text, blocks: [] };
    this.baselineDoc = null;
    this.baselineHasDefinition = false;
    this.baselineRunnable = null;
    this.lastSnapshot = null;
    // A reload's first slice now, so the change shows this task; an open's next slice next task.
    if (prior) next();
    else timer = setTimeout(next, 0);
  }

  /** Puts `map` into the document (only differing blocks) as the baseline. */
  private show(map: SourceMap, hasDefinition?: boolean): void {
    const { view, schema } = this.required();
    const text = map.text;
    const nodes = sourceMapNodes(map);
    const wasBaseline = this.baselineDoc === view.state.doc && this.baselineRunnable !== null;
    // Only differing blocks are replaced (reload from disk): the selection maps through and stays
    // on its words, unchanged blocks keep their DOM.
    const prevDoc = view.state.doc;
    const beforeCount = prevDoc.childCount;
    const after = nodes.length ? nodes : [schema.nodes.paragraph.create()];
    let head = 0;
    let from = 0;
    while (head < beforeCount && head < after.length) {
      const held = prevDoc.child(head);
      if (held !== after[head] && !sameBlock(held, after[head]!)) break;
      from += held.nodeSize;
      head++;
    }
    let tail = 0;
    let tailSize = 0;
    while (tail < beforeCount - head && tail < after.length - head) {
      const held = prevDoc.child(beforeCount - 1 - tail);
      const loaded = after[after.length - 1 - tail]!;
      if (held !== loaded && !sameBlock(held, loaded)) break;
      tailSize += held.nodeSize;
      tail++;
    }
    const changed = head < beforeCount - tail || head < after.length - tail;
    if (changed) {
      const to = prevDoc.content.size - tailSize;
      let replacement = after.slice(head, after.length - tail);
      const getHeadingId = this.headingId;
      if (getHeadingId && replacement.some(containsHeading)) {
        const counts = new Map<string, number>();
        for (let index = 0; index < head; index++) adjustHeadingCounts(prevDoc.child(index), getHeadingId, counts, 1);
        replacement = replacement.map((node) => stampHeadingIds(node, getHeadingId, counts));
      }
      const tr = view.state.tr.replaceWith(from, to, replacement);
      tr.setMeta(LOAD_META, true).setMeta("addToHistory", false);
      view.dispatch(tr);
    }
    // The baseline is the document as the editor holds it after its own normalization.
    const currentDoc = view.state.doc;
    const currentCount = currentDoc.childCount;
    let index = 0;
    let syncedBlocks: SourceBlock[] | null = null;
    let validBaseline = true;
    for (let blockIndex = 0; blockIndex < map.blocks.length; blockIndex++) {
      const block = map.blocks[blockIndex]!;
      let blockChanged = false;
      let nextNodes: ProseNode[] | null = null;
      for (let nodeIndex = 0; nodeIndex < block.nodes.length; nodeIndex++) {
        if (index >= currentCount) {
          validBaseline = false;
          break;
        }
        const held = currentDoc.child(index++);
        if (held !== block.nodes[nodeIndex]) {
          if (!blockChanged) {
            blockChanged = true;
            nextNodes = block.nodes.slice(0, nodeIndex);
          }
        }
        if (blockChanged) nextNodes!.push(held);
      }
      if (!validBaseline) break;
      if (blockChanged) {
        if (!syncedBlocks) syncedBlocks = map.blocks.slice(0, blockIndex);
        syncedBlocks.push({ ...block, nodes: nextNodes! });
      } else if (syncedBlocks) {
        syncedBlocks.push(block);
      }
    }
    this.baseline =
      validBaseline && index === currentCount ? (syncedBlocks ? { text, blocks: syncedBlocks } : map) : map;
    this.baselineDoc = currentDoc;
    this.baselineHasDefinition = hasDefinition ?? DEFINITION_LINE.test(text);
    this.lastSnapshot = null;
    // Lines moved with the new text: markers go where their lines now are.
    if (this.comments.length) this.setComments(this.comments);
    if (this.options.onRunnable) {
      let runnable: boolean;
      if (wasBaseline && !changed) {
        runnable = this.baselineRunnable!;
      } else if (wasBaseline) {
        let addedRunnable = false;
        for (let i = head; i < after.length - tail && !addedRunnable; i++) {
          if (blockHasRunnable(after[i]!)) addedRunnable = true;
        }
        if (addedRunnable) {
          runnable = true;
        } else if (!this.baselineRunnable) {
          runnable = false;
        } else {
          let removedRunnable = false;
          for (let i = head; i < beforeCount - tail && !removedRunnable; i++) {
            if (blockHasRunnable(prevDoc.child(i))) removedRunnable = true;
          }
          runnable = removedRunnable ? docHasRunnable(currentDoc) : true;
        }
      } else {
        runnable = docHasRunnable(currentDoc);
      }
      this.baselineRunnable = runnable;
      this.options.onRunnable(runnable);
    } else {
      this.baselineRunnable = null;
    }
  }

  /** The current document's markdown and source map (next baseline after a save). */
  snapshot(): SourceMap {
    // Before the last slice the file is unchanged (read only page): it is the text.
    if (this.slicing) return { text: this.slicing.text, blocks: [] };
    const { view, schema } = this.required();
    const doc = view.state.doc;
    if (this.baselineDoc === doc) return this.baseline;
    if (this.lastSnapshot?.doc === doc) return this.lastSnapshot.map;
    const serialize = this.serializeDoc!;
    const map = serializeWithSourceMap(this.baseline, this.topNodes(), (nodes) => {
      const text = serialize(schema.topNodeType.create(null, [...nodes]));
      return this.eol === "\n" ? text : text.replace(EDITOR_EOL_RE, this.eol);
    });
    this.lastSnapshot = { doc, map };
    return map;
  }

  /** Makes `map` (a snapshot that was saved) the baseline. */
  commit(map: SourceMap): void {
    if (this.slicing) return;
    this.baseline = map;
    this.baselineDoc = this.lastSnapshot?.map === map ? this.lastSnapshot.doc : null;
    this.baselineHasDefinition = DEFINITION_LINE.test(map.text);
  }

  /**
   * The selection's text and its source lines (viewer-comments-DESIGN.md), null if none. Lines
   * count in the current document, i.e. the file after the next save.
   */
  selectionQuote(): { text: string; startLine?: number; endLine?: number } | null {
    this.settle();
    const view = this.view;
    if (!view || !this.serializeDoc) return null;
    const { from, to, empty } = view.state.selection;
    if (empty) return null;
    const doc = view.state.doc;
    const text = doc.textBetween(from, to, "\n", "\n");
    if (!text.trim()) return null;
    const lines = quoteLines(
      this.snapshot(),
      doc.resolve(from).index(0),
      doc.resolve(Math.max(from, to - 1)).index(0),
      text,
    );
    return lines ? { text, ...lines } : { text };
  }

  /** Shows `comments` as margin markers (viewer-comments-DESIGN.md "Comments in the viewer"). */
  setComments(comments: readonly ViewerComment[]): void {
    this.comments = [...comments];
    const view = this.view;
    if (!view || !this.serializeDoc) return;
    const map = this.comments.length ? this.snapshot() : null;
    const host = { label: this.options.host.label, deleteComment: this.options.host.deleteComment };
    const set = commentDecorations(
      view.state.doc,
      this.comments,
      (line) => (map ? topIndexForLine(map, line) : null),
      host,
    );
    view.dispatch(view.state.tr.setMeta(commentMarkersKey, set).setMeta("addToHistory", false));
  }

  /**
   * Runnable steps for Run all (runbook.ts): shell code blocks as the viewer holds them, including
   * in lists and quotes, each with its heading, paragraph above and fence source line. These also
   * show a Run button; fences in HTML comments are raw text, not steps. One walk, on click.
   */
  runbookSteps(): RunbookStep[] {
    this.settle();
    const view = this.view;
    if (!view || !this.serializeDoc) return [];
    const map = this.snapshot();
    // Each top-level node's start offset in the current text.
    const starts: number[] = [];
    for (const block of map.blocks) for (const _ of block.nodes) starts.push(block.start);
    // Offsets only grow (blocks are in document order), so lines are counted once.
    let counted = 0;
    let lines = 1;
    const lineAt = (offset: number) => {
      for (let at = map.text.indexOf("\n", counted); at >= 0 && at < offset; at = map.text.indexOf("\n", at + 1))
        lines++;
      counted = Math.max(counted, offset);
      return lines;
    };
    // Where the next block's fence search starts: its top-level node's start, then past the last block.
    let from = 0;
    // A fence's opening line after any container prefix (`> `, `- `, `1. `, indentation).
    const FENCE = /^(?:[ \t]*(?:>|[-*+]|\d{1,9}[.)])(?=[ \t]|$))*[ \t]*(`{3,}|~{3,})[ \t]*([^\n]*)$/gm;
    // The opening fence of a block from `from`: language matches and, with code, the next line ends
    // with the code's first line. Null if the source shows none (then the search start).
    const fenceAt = (language: string, text: string): number | null => {
      const firstNl = text.indexOf("\n");
      const first = firstNl < 0 ? text : text.slice(0, firstNl);
      const langWs = language.search(EDITOR_WS_CHAR_RE);
      const targetLang = langWs < 0 ? language : language.slice(0, langWs);
      FENCE.lastIndex = from;
      for (let match = FENCE.exec(map.text); match; match = FENCE.exec(map.text)) {
        const trimmedInfo = match[2]!.trim();
        const infoWs = trimmedInfo.search(EDITOR_WS_CHAR_RE);
        const info = infoWs < 0 ? trimmedInfo : trimmedInfo.slice(0, infoWs);
        const end = match.index + match[0].length;
        const close = map.text.indexOf("\n", end + 1);
        const rawNext = map.text.slice(end + 1, close < 0 ? undefined : close);
        const next =
          rawNext.length > 0 && rawNext.charCodeAt(rawNext.length - 1) === 13 ? rawNext.slice(0, -1) : rawNext;
        if (info === targetLang && (!first || next.endsWith(first))) {
          // The code is at least this long in source (container prefixes only add).
          from = end + text.length;
          return match.index;
        }
      }
      return null;
    };
    const blocks: RunbookBlock[] = [];
    let section = "";
    let lead = "";
    // Visits a node in document order; true descends into children.
    const visit = (node: ProseNode): boolean => {
      if (node.type.name === "heading") {
        section = node.textContent;
        lead = "";
      } else if (node.type.name === "paragraph") lead = node.textContent;
      else if (node.type.name === "code_block") {
        const text = node.textContent;
        const language = String(node.attrs.language ?? "");
        const at = fenceAt(language, text);
        blocks.push({ section, lead, language, text, line: lineAt(at ?? from) });
        lead = "";
      } else return true;
      return false;
    };
    view.state.doc.forEach((top, _offset, index) => {
      from = Math.max(from, starts[index] ?? 0);
      if (visit(top)) top.descendants(visit);
    });
    return runbookSteps(blocks);
  }

  /** The baseline text: the file at the last load or save. */
  baselineText(): string {
    return this.baseline.text;
  }

  /** Recomputes code colors (the code theme changed). */
  refreshHighlight(): void {
    const view = this.view;
    if (view) view.dispatch(view.state.tr.setMeta(highlightKey, "refresh").setMeta("addToHistory", false));
  }

  setReadOnly(readOnly: boolean): void {
    this.readOnly = readOnly;
    this.view?.setProps({ editable: () => !readOnly });
  }

  focus(): void {
    this.view?.focus();
  }

  /** The editor view, for tests and the page's find. */
  editorView(): EditorView | null {
    return this.view;
  }

  async destroy(): Promise<void> {
    this.cancelSlices();
    this.clearOutlineVisibility();
    if (this.outlineFrame) cancelAnimationFrame(this.outlineFrame);
    this.outlineFrame = 0;
    this.outlineDoc = null;
    this.outlineReady = false;
    this.outlineVersion = -1;
    await this.editor?.destroy();
    this.editor = null;
    this.view = null;
  }

  private topNodes(): ProseNode[] {
    const nodes: ProseNode[] = [];
    this.required().view.state.doc.forEach((node) => nodes.push(node));
    return nodes;
  }

  private required(): { view: EditorView; schema: Schema; remark: RemarkLike } {
    if (!this.view || !this.schema || !this.remark) throw new Error("markdown editor is not created");
    return { view: this.view, schema: this.schema, remark: this.remark };
  }
}

/**
 * Whether a loaded block is the held one: equal, or a heading differing only in the `id` derived
 * after load (a fresh parse has none).
 */
function blockHasRunnable(block: ProseNode): boolean {
  let runnable = false;
  if (block.type.name === "code_block") {
    return (
      isRunnableLanguage(String(block.attrs.language ?? "")) &&
      !!runnableCommand(String(block.attrs.language), block.textContent)
    );
  }
  if (block.isTextblock) return false;
  block.descendants((node) => {
    if (runnable) return false;
    // A paragraph or heading holds no code block; skip its text.
    if (node.type.name !== "code_block") return !node.isTextblock;
    runnable =
      isRunnableLanguage(String(node.attrs.language ?? "")) &&
      !!runnableCommand(String(node.attrs.language), node.textContent);
    return false;
  });
  return runnable;
}

function docHasRunnable(doc: ProseNode): boolean {
  let runnable = false;
  doc.descendants((node) => {
    if (runnable) return false;
    // A paragraph or heading holds no code block; skip its text.
    if (node.type.name !== "code_block") return !node.isTextblock;
    runnable =
      isRunnableLanguage(String(node.attrs.language ?? "")) &&
      !!runnableCommand(String(node.attrs.language), node.textContent);
    return false;
  });
  return runnable;
}

function sameBlock(held: ProseNode, loaded: ProseNode): boolean {
  if (held.eq(loaded)) return true;
  if (held.type !== loaded.type || held.type.name !== "heading" || !held.content.eq(loaded.content)) return false;
  return held.attrs.level === loaded.attrs.level && (!loaded.attrs.id || loaded.attrs.id === held.attrs.id);
}

/** ProseMirror nodes for a transformed mdast root, via Milkdown's parser state. */
function buildNodes(schema: Schema, root: MdastRoot): ProseNode[] {
  const State = ParserState as unknown as new (schema: Schema) => {
    next(node: unknown): unknown;
    toDoc(): ProseNode;
  };
  const state = new State(schema);
  state.next(root);
  const doc = state.toDoc();
  const nodes: ProseNode[] = [];
  doc.forEach((node) => nodes.push(node));
  return nodes;
}

const activeKey = new PluginKey<DecorationSet>("cmuxMarkdownActive");

const taskCheckboxKey = new PluginKey<DecorationSet>("cmuxMarkdownTaskCheckbox");

const githubReferenceKey = new PluginKey<DecorationSet>("cmuxMarkdownGithubReferences");

/** Renders GitHub issue references without changing source or marks. */
function githubReferencePlugin(repository: () => string | undefined) {
  return $prose(
    () =>
      new Plugin<DecorationSet>({
        key: githubReferenceKey,
        state: {
          init: (_config, state) =>
            decorateAll(state.doc, (from, to, scope) => githubReferenceDecorations(scope, from, to, repository())),
          apply: (tr, previous) =>
            tr.docChanged && !isHeadingIdSync(tr)
              ? redecorate(previous, tr, changedBlocks(tr), (from, to, scope) =>
                  githubReferenceDecorations(scope, from, to, repository()),
                )
              : previous,
        },
        props: { decorations: (state) => githubReferenceKey.getState(state) },
      }),
  );
}

function githubReferenceDecorations(doc: ProseNode, from: number, to: number, repository?: string): Decoration[] {
  const decorations: Decoration[] = [];
  doc.nodesBetween(from, to, (node, pos, parent) => {
    if (parent?.type.spec.code) return false;
    if (!node.isText) return true;
    if (node.marks.some((mark) => mark.type.name === "link" || mark.type.spec.code)) return false;
    for (const reference of githubReferences(node.text!, repository)) {
      decorations.push(
        Decoration.inline(pos + reference.start, pos + reference.end, {
          nodeName: "a",
          href: reference.href,
          title: reference.href,
          class: "md-github-reference",
        }),
      );
    }
    return false;
  });
  return decorations;
}

/** Draws the agent reply renderer's custom task checkbox, as a widget (not a pseudo-element)
 * so task state reaches assistive technology. */
function taskCheckboxPlugin() {
  let checkedTemplate: HTMLElement | null = null;
  let openTemplate: HTMLElement | null = null;
  const checkbox = (checked: boolean): HTMLElement => {
    let source = checked ? checkedTemplate : openTemplate;
    if (!source) {
      const template = document.createElement("template");
      template.innerHTML = renderToStaticMarkup(createElement(TaskCheckbox, { checked }));
      const element = template.content.firstElementChild;
      if (!(element instanceof HTMLElement)) throw new Error("task checkbox primitive did not render an element");
      element.contentEditable = "false";
      source = element;
      if (checked) checkedTemplate = source;
      else openTemplate = source;
    }
    return source.cloneNode(true) as HTMLElement;
  };

  const decorations = (doc: ProseNode, from: number, to: number): Decoration[] => {
    const result: Decoration[] = [];
    doc.nodesBetween(from, to, (node, pos) => {
      if (node.type.name === "list_item" && node.attrs.checked != null) {
        result.push(
          Decoration.widget(pos + 2, () => checkbox(Boolean(node.attrs.checked)), {
            side: -1,
            key: node.attrs.checked ? "md-task-checked" : "md-task-open",
          }),
        );
      }
      // A paragraph or heading holds no list item.
      return !node.isTextblock;
    });
    return result;
  };

  return $prose(
    () =>
      new Plugin<DecorationSet>({
        key: taskCheckboxKey,
        state: {
          init: (_config, state) => decorateAll(state.doc, (from, to, scope) => decorations(scope, from, to)),
          apply: (tr, previous) =>
            tr.docChanged && !isHeadingIdSync(tr)
              ? redecorate(previous, tr, changedBlocks(tr), (from, to, scope) => decorations(scope, from, to))
              : previous,
        },
        props: {
          decorations: (state) => taskCheckboxKey.getState(state),
        },
      }),
  );
}

/** The top-level block holding the selection head, as an `md-active` decoration. */
function activeBlock(state: EditorState): DecorationSet {
  const { $head, from } = state.selection;
  // A node selection of a top-level block is at depth 0, before the block.
  const start = $head.depth >= 1 ? $head.before(1) : from;
  const node = state.doc.nodeAt(start);
  if (!node) return DecorationSet.empty;
  return DecorationSet.create(state.doc, [Decoration.node(start, start + node.nodeSize, { class: "md-active" })]);
}

/**
 * Marks the top-level block holding the selection `md-active` (diagrams and HTML show source).
 * While the button is down it stays on its prior block (pointerSelect.ts): a diagram's source
 * opening under a drag moved the text below.
 */
const activeBlockPlugin = $prose(
  () =>
    new Plugin<DecorationSet>({
      key: activeKey,
      state: {
        init: (_config, state) => activeBlock(state),
        apply: (tr, previous, _old, state) =>
          isPointerSelecting(state) && !pointerChanged(tr) ? previous.map(tr.mapping, state.doc) : activeBlock(state),
      },
      props: {
        decorations: (state) => activeKey.getState(state),
      },
    }),
);

/**
 * A user document change; not a load, appended fix, or change outside undo history (the editor's
 * normalization, e.g. heading id sync after load, dispatches those).
 */
function isUserEdit(tr: Transaction): boolean {
  return (
    tr.docChanged &&
    !tr.getMeta(LOAD_META) &&
    !tr.getMeta("appendedTransaction") &&
    tr.getMeta("addToHistory") !== false
  );
}

/** Calls `changed` with the document at view creation and after each change. */
function docChangePlugin(changed: (doc: ProseNode, previous: ProseNode | null) => void) {
  return $prose(
    () =>
      new Plugin({
        view(view) {
          changed(view.state.doc, null);
          return {
            update(next, previous) {
              if (next.state.doc !== previous.doc) changed(next.state.doc, previous.doc);
            },
          };
        },
      }),
  );
}

/** Reports user document changes (`isUserEdit`). */
function userEditPlugin(onUserEdit: () => void) {
  return $prose(
    () =>
      new Plugin({
        appendTransaction(transactions: readonly Transaction[]) {
          if (transactions.some(isUserEdit)) onUserEdit();
          return null;
        },
      }),
  );
}

/**
 * Refuses user edits while a long file loads in slices (`loadInSlices`); the next slice would
 * lose them. The view stays editable: a non-editable view reads the DOM selection on every
 * change, and Chrome lays out the whole document (bench/markdown-viewer-stress.bench.ts: a
 * third of a 10 MB file's first screen).
 */
function loadingGuardPlugin(loading: () => boolean) {
  return $prose(() => new Plugin({ filterTransaction: (tr) => !(loading() && isUserEdit(tr)) }));
}

/** Code colors, and positions of code blocks near the viewport (null: all). */
type HighlightState = { decorations: DecorationSet; near: readonly number[] | null };
type HighlightMeta = "refresh" | { near: number[] };

const highlightKey = new PluginKey<HighlightState>("cmuxMarkdownHighlight");

/** Near-viewport watcher (nearCode.ts), made by the first code block. */
const nearWatchers = new WeakMap<EditorView, NearCodeBlocks>();
function nearCodeBlocks(view: EditorView): NearCodeBlocks | null {
  if (!NearCodeBlocks.supported) return null;
  let watcher = nearWatchers.get(view);
  if (!watcher) {
    watcher = new NearCodeBlocks(view.dom, (near) => {
      if (!view.isDestroyed)
        view.dispatch(
          view.state.tr.setMeta(highlightKey, { near } satisfies HighlightMeta).setMeta("addToHistory", false),
        );
    });
    nearWatchers.set(view, watcher);
  }
  return watcher;
}

/** Run button watcher (runButtons.ts), made by the first shell block. */
const runWatchers = new WeakMap<EditorView, NearRunBlocks>();
function nearRunBlocks(view: EditorView): NearRunBlocks {
  let watcher = runWatchers.get(view);
  if (!watcher) {
    watcher = new NearRunBlocks(view.dom);
    runWatchers.set(view, watcher);
  }
  return watcher;
}

/** Whether the block at `pos` is colored (near the viewport, or all are). */
function codeBlockNear(state: EditorState, pos: number | undefined): boolean {
  const near = highlightKey.getState(state)?.near;
  return near === null || near === undefined || (pos !== undefined && near.includes(pos));
}

/**
 * Colors code blocks with the host's highlighter (shiki) only near the viewport (nearCode.ts),
 * so long files load just the grammars the reader sees. Near positions map through edits.
 */
function codeHighlightPlugin(host: MarkdownEditorHost) {
  return $prose(() => {
    const decorate = (
      doc: ProseNode,
      near: readonly number[] | null,
      refresh: () => void,
      from = 0,
      to = doc.content.size,
    ): Decoration[] => {
      if (!host.highlight) return [];
      if (near?.length === 0) return [];
      const nearSet = near && new Set(near);
      const decorations: Decoration[] = [];
      doc.nodesBetween(from, to, (node, pos) => {
        // A paragraph or heading holds no code block: skip its text.
        if (node.type.name !== "code_block") return !node.isTextblock;
        const language = String(node.attrs.language ?? "").toLowerCase();
        if (!language || DIAGRAM_LANGUAGES.has(language) || (nearSet && !nearSet.has(pos))) return false;
        // Marks the block near, so a block replaced by an equal node (reload) stops matching its
        // decorations and gets re-watched by its view update.
        if (nearSet) decorations.push(Decoration.node(pos, pos + node.nodeSize, { "data-near": "" }));
        const tokens = host.highlight!(node.textContent, language, refresh);
        for (const token of tokens ?? []) {
          decorations.push(Decoration.inline(pos + 1 + token.from, pos + 1 + token.to, { style: token.style }));
        }
        return false;
      });
      return decorations;
    };
    let view: EditorView | null = null;
    const refresh = () => {
      if (view) view.dispatch(view.state.tr.setMeta(highlightKey, "refresh").setMeta("addToHistory", false));
    };
    return new Plugin<HighlightState>({
      key: highlightKey,
      state: {
        init: (_config, state) => {
          const near = NearCodeBlocks.supported ? [] : null;
          return {
            near,
            decorations: decorateAll(state.doc, (from, to, scope) => decorate(scope, near, refresh, from, to)),
          };
        },
        apply: (tr, previous, _old, state) => {
          const meta = tr.getMeta(highlightKey) as HighlightMeta | undefined;
          let near = previous.near;
          if (near && tr.docChanged && !isHeadingIdSync(tr)) {
            const remapped: number[] = [];
            for (let i = 0; i < near.length; i += 1) {
              const mapped = tr.mapping.mapResult(near[i]!, 1);
              if (!mapped.deleted) remapped.push(mapped.pos);
            }
            near = remapped;
          }
          if (near && typeof meta === "object") {
            const merged = new Set<number>(near);
            for (let i = 0; i < meta.near.length; i += 1) merged.add(meta.near[i]!);
            near = [...merged];
          }
          if (meta)
            return {
              near,
              decorations: decorateAll(state.doc, (from, to, scope) => decorate(scope, near, refresh, from, to)),
            };
          if (!tr.docChanged || isHeadingIdSync(tr)) return { near, decorations: previous.decorations };
          const decorations = redecorate(previous.decorations, tr, changedBlocks(tr), (from, to, scope) =>
            decorate(scope, near, refresh, from, to),
          );
          return { near, decorations };
        },
      },
      view(editorView) {
        view = editorView;
        return {
          destroy: () => {
            nearWatchers.get(editorView)?.disconnect();
            nearWatchers.delete(editorView);
            runWatchers.get(editorView)?.disconnect();
            runWatchers.delete(editorView);
            view = null;
          },
        };
      },
      props: {
        decorations: (state) => highlightKey.getState(state)?.decorations,
      },
    });
  });
}

/** Node views: code blocks, raw blocks and images. */
function nodeViews(host: MarkdownEditorHost): Record<string, NodeViewConstructor> {
  return {
    code_block: (node, view, getPos) => new CodeBlockView(node, view, getPos, host),
    [RAW_NODE]: (node, view, getPos) => new RawBlockView(node, view, getPos, host),
    // Tables sit in prosemirror-tables' `.tableWrapper` (styles.css, MARKDOWN-TABLE-SCROLL) with
    // resize handles (tables.ts). gfm leaves out columnResizing, which writes widths into the
    // document, so the editor names its own view.
    table: (node, view, getPos) => new ResizableTableView(node, view, getPos, host.tableWidths, 100),
    image: (node) => {
      const dom = document.createElement("span");
      dom.className = "md-image-node";
      dom.contentEditable = "false";
      let current = node;
      const apply = (next: ProseNode) => {
        current = next;
        const source = String(next.attrs.src ?? "");
        const resolved = host.imageURL(source);
        // Obsidian's size suffix: `![alt|300](src)` or `|300x200`.
        const alt = String(next.attrs.alt ?? "");
        const sized = /^(.*?)\|\s*(\d+(?:\s*x\s*\d+)?)\s*$/.exec(alt);
        const size = imageSize(sized?.[2]);
        const plainAlt = sized ? sized[1]!.trim() : alt;
        if (!resolved && /^https?:\/\//i.test(source.trim())) {
          dom.replaceChildren(markdownRemoteImagePlaceholder(host, source, plainAlt));
          return;
        }
        const img = document.createElement("img");
        if (resolved) img.src = resolved;
        img.alt = plainAlt;
        if (size.width) img.setAttribute("width", String(size.width));
        if (size.height) img.setAttribute("height", String(size.height));
        if (next.attrs.title) img.title = String(next.attrs.title);
        dom.replaceChildren(img);
      };
      apply(node);
      const stop = host.observeRemoteImages?.(() => apply(current));
      return {
        dom,
        update: (next) => {
          if (next.type !== node.type) return false;
          apply(next);
          return true;
        },
        stopEvent: (event) => event.target instanceof Element && !!event.target.closest("button"),
        ignoreMutation: () => true,
        destroy: () => stop?.(),
      };
    },
  };
}

/** Visible control replacing a remote image; clicking approves the whole document. */
export function markdownRemoteImagePlaceholder(host: MarkdownEditorHost, source: string, alt: string): HTMLElement {
  const placeholder = document.createElement("span");
  placeholder.className = "md-remote-image-placeholder";
  placeholder.title = source;
  const label = document.createElement("span");
  label.textContent = alt || host.label("remoteImageBlocked");
  const button = document.createElement("button");
  button.type = "button";
  button.className = "md-button";
  button.textContent = host.label("remoteImageLoad");
  button.addEventListener("mousedown", (event) => event.preventDefault());
  button.addEventListener("click", (event) => {
    event.preventDefault();
    event.stopPropagation();
    button.disabled = true;
    void host.loadRemoteImages?.().catch((error: unknown) => {
      button.disabled = false;
      console.warn("cmux markdown remote images", error);
    });
  });
  placeholder.append(label, button);
  return placeholder;
}

/** Puts the caret at the start of a node's text, so clicking a preview edits its source. */
function selectInside(view: EditorView, getPos: () => number | undefined): void {
  const pos = getPos();
  if (pos === undefined) return;
  view.dispatch(view.state.tr.setSelection(TextSelection.near(view.state.doc.resolve(pos + 1))));
  view.focus();
}

class CodeBlockView {
  readonly dom: HTMLElement;
  readonly contentDOM: HTMLElement;
  private readonly label: HTMLElement;
  private readonly preview: HTMLElement;
  private language = "";
  private source = "";
  private renderTimer: ReturnType<typeof setTimeout> | null = null;
  /** Run controls of a shell block, once near the viewport. */
  private run: HTMLElement | null = null;
  private runWatched = false;

  constructor(
    private node: ProseNode,
    private readonly view: EditorView,
    private readonly getPos: () => number | undefined,
    private readonly host: MarkdownEditorHost,
  ) {
    this.dom = document.createElement("div");
    this.dom.className = "md-code";
    this.label = document.createElement("span");
    this.label.className = "md-code-language";
    this.label.contentEditable = "false";
    this.preview = document.createElement("div");
    this.preview.className = "md-diagram";
    this.preview.contentEditable = "false";
    this.preview.addEventListener("mousedown", (event) => {
      event.preventDefault();
      selectInside(this.view, this.getPos);
    });
    let zoomButton: HTMLButtonElement | null = null;
    if (this.host.diagramZoom) {
      zoomButton = document.createElement("button");
      zoomButton.type = "button";
      zoomButton.className = "md-diagram-zoom";
      zoomButton.contentEditable = "false";
      zoomButton.setAttribute("aria-label", this.host.diagramZoom.label);
      zoomButton.title = this.host.diagramZoom.label;
      zoomButton.innerHTML =
        '<svg viewBox="0 0 16 16" width="14" height="14" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="M9.5 2.5h4v4M13.5 2.5L9 7M6.5 13.5h-4v-4M2.5 13.5L7 9"/></svg>';
      zoomButton.addEventListener("mousedown", (event) => {
        event.preventDefault();
        event.stopPropagation();
      });
      zoomButton.addEventListener("click", (event) => {
        event.preventDefault();
        event.stopPropagation();
        const svg = this.preview.querySelector("svg");
        if (svg) this.host.diagramZoom?.open(this.language || "diagram", svg);
      });
    }
    const pre = document.createElement("pre");
    this.contentDOM = document.createElement("code");
    pre.append(this.contentDOM);
    this.dom.append(this.label, ...(zoomButton ? [zoomButton] : []), this.preview, pre);
    this.apply(node);
    // Colored once near the viewport (codeHighlightPlugin).
    nearCodeBlocks(view)?.watch(this.dom, getPos);
  }

  private apply(node: ProseNode): void {
    const language = String(node.attrs.language ?? "");
    const diagram = DIAGRAM_LANGUAGES.has(language.toLowerCase());
    this.dom.classList.toggle("md-code-diagram", diagram);
    this.label.textContent = language || this.host.label("plainText");
    this.dom.dataset.language = language;
    this.applyRun(language);
    if (!diagram) {
      this.preview.replaceChildren();
      this.language = language;
      this.source = node.textContent;
      return;
    }
    if (language === this.language && node.textContent === this.source) return;
    const first = this.language !== language || !this.source;
    this.language = language;
    this.source = node.textContent;
    if (this.renderTimer) clearTimeout(this.renderTimer);
    // Re-render a diagram once typing pauses.
    const render = () => this.host.renderDiagram?.(this.language.toLowerCase(), this.source, this.preview);
    if (first) render();
    else this.renderTimer = setTimeout(render, 300);
  }

  /** A shell block gets Run controls when first near the viewport; other languages none. */
  private applyRun(language: string): void {
    const runnable = !!this.host.run && isRunnableLanguage(language);
    if (runnable && !this.run && !this.runWatched) {
      this.runWatched = true;
      nearRunBlocks(this.view).watch(this.dom, () => {
        const host = this.host.run;
        const language = () => String(this.node.attrs.language ?? "");
        if (!host || this.run || !isRunnableLanguage(language())) return;
        this.run = runControls(host, () => ({ language: language(), text: this.node.textContent }));
        this.dom.prepend(this.run);
      });
    } else if (!runnable) {
      if (this.runWatched) runWatchers.get(this.view)?.forget(this.dom);
      this.runWatched = false;
      this.run?.remove();
      this.run = null;
    }
  }

  update(node: ProseNode): boolean {
    if (node.type !== this.node.type) return false;
    this.node = node;
    this.apply(node);
    // A block replaced in place (reload) lost its near position: watch it again.
    if (!codeBlockNear(this.view.state, this.getPos())) nearCodeBlocks(this.view)?.watch(this.dom, this.getPos);
    return true;
  }

  stopEvent(event: Event): boolean {
    const target = event.target as Node;
    return this.preview.contains(target) || this.label.contains(target) || !!this.run?.contains(target);
  }

  ignoreMutation(mutation: MutationRecord | { type: string; target: Node }): boolean {
    return !this.contentDOM.contains(mutation.target) || mutation.type === "attributes";
  }

  destroy(): void {
    if (this.renderTimer) clearTimeout(this.renderTimer);
    nearWatchers.get(this.view)?.forget(this.dom);
    runWatchers.get(this.view)?.forget(this.dom);
  }
}

class RawBlockView {
  readonly dom: HTMLElement;
  readonly contentDOM: HTMLElement;
  private readonly header: HTMLButtonElement;
  private readonly preview: HTMLElement;
  private html = "";
  private readonly stopRemoteImages: (() => void) | undefined;

  constructor(
    private node: ProseNode,
    private readonly view: EditorView,
    private readonly getPos: () => number | undefined,
    private readonly host: MarkdownEditorHost,
  ) {
    const kind = String(node.attrs.kind) as RawKind;
    this.dom = document.createElement("div");
    this.dom.className = `md-raw md-raw-${kind}`;
    this.header = document.createElement("button");
    this.header.type = "button";
    this.header.className = "md-raw-label";
    this.header.contentEditable = "false";
    this.header.textContent = host.label(kind);
    this.header.addEventListener("mousedown", (event) => event.preventDefault());
    this.header.addEventListener("click", () => {
      // Front matter is folded by default, as in the classic viewer.
      if (kind === "frontmatter") this.dom.classList.toggle("md-open");
      else selectInside(this.view, this.getPos);
    });
    this.preview = document.createElement("div");
    this.preview.className = "md-raw-preview";
    this.preview.contentEditable = "false";
    this.preview.addEventListener("mousedown", (event) => {
      if ((event.target as Element).closest?.("a[href], summary, button")) return;
      event.preventDefault();
      selectInside(this.view, this.getPos);
    });
    // A link in a preview never navigates the page; a click opens it through the host.
    this.preview.addEventListener("click", (event) => {
      const anchor = (event.target as Element).closest?.("a[href]");
      if (!anchor) return;
      event.preventDefault();
      host.openLink(anchor.getAttribute("href") ?? "");
    });
    const pre = document.createElement("pre");
    this.contentDOM = document.createElement("code");
    pre.append(this.contentDOM);
    this.dom.append(this.header, this.preview, pre);
    this.renderPreview(node);
    this.stopRemoteImages = host.observeRemoteImages?.(() => {
      this.html = "";
      this.renderPreview(this.node);
    });
  }

  private renderPreview(node: ProseNode): void {
    if (node.attrs.kind === "frontmatter") return this.renderFrontmatter(node);
    if (node.attrs.kind !== "html") return;
    const html = node.textContent;
    if (html === this.html) return;
    this.html = html;
    const fragment = this.host.htmlPreview?.(html);
    this.preview.replaceChildren(...(fragment ? [fragment] : []));
    this.dom.classList.toggle("md-raw-has-preview", !!fragment && this.preview.childNodes.length > 0);
  }

  /** Front matter as a key and value table over its folded source (frontmatter.ts); view only. */
  private renderFrontmatter(node: ProseNode): void {
    const text = node.textContent;
    if (text === this.html) return;
    this.html = text;
    const rows = frontmatterRows(text);
    const table = rows && frontmatterTable(rows);
    this.preview.replaceChildren(...(table ? [table] : []));
    this.dom.classList.toggle("md-raw-has-preview", !!table);
  }

  update(node: ProseNode): boolean {
    if (node.type !== this.node.type || node.attrs.kind !== this.node.attrs.kind) return false;
    this.node = node;
    this.renderPreview(node);
    return true;
  }

  stopEvent(event: Event): boolean {
    return this.header.contains(event.target as Node) || this.preview.contains(event.target as Node);
  }

  ignoreMutation(mutation: MutationRecord | { type: string; target: Node }): boolean {
    return !this.contentDOM.contains(mutation.target) || mutation.type === "attributes";
  }

  destroy(): void {
    this.stopRemoteImages?.();
  }
}
