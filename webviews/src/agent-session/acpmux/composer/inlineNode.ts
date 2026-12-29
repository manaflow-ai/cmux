import { isPageHidden } from "../../../ui/visibleInterval";
// An attachment placed in the prompt's text (Leo, 2026-10-25: "the actual input, as a default, I
// don't think it's gonna be worse to put the things inline, like how iMessage on Mac does it"): one
// ProseMirror atom per attachment, tied to it by id, never by position. The draft writes it as the
// id between two marks (attachments.ts inlineToken), so reading a draft back, a value set from
// outside and undo restore the same attachment; a paste in the same prompt gets a copy (a new id
// naming its source, attachments.ts inlineCopyId). The composer draws the chip into the node's
// element (composer/inlineAttachments.tsx) via `InlineViews`.
import { closeHistory, isHistoryTransaction } from "@milkdown/kit/prose/history";
import { Fragment, type Node as ProseNode, Slice } from "@milkdown/kit/prose/model";
import {
  type EditorState,
  NodeSelection,
  Plugin,
  Selection,
  TextSelection,
  type Transaction,
} from "@milkdown/kit/prose/state";
import { Decoration, DecorationSet, type EditorView, type NodeView } from "@milkdown/kit/prose/view";
import { $node, $prose } from "@milkdown/kit/utils";
import {
  escapeTextMarks,
  INLINE_ATTACHMENT_MARK,
  inlineCopyId,
  inlineToken,
  inlineTokenSpans,
  unescapeTextMarks,
} from "../attachments";
import { intl } from "../../../ui/intl";

export const INLINE_NODE = "inline_attachment";

/// Set on an edit that removes placed nodes on purpose: an attachment's own × or its chip
/// (`removeInline`), or a value set from outside (MarkdownField setDocument). Any other edit that
/// removes a hidden node has it put back (`keepHidden`).
export const INLINE_REMOVE = "inlineRemove";

/// Where the composer draws each placed attachment: its node's element, by id.
export type InlineViews = {
  add(id: string, dom: HTMLElement): void;
  remove(id: string, dom: HTMLElement): void;
  /// Whether the nodes are hidden: in Settings' strip view (not the default) the strip alone shows the
  /// attachments, so keys skip nodes (`hiddenDelete`) and no text edit removes one (`keepHidden`).
  hidden?(): boolean;
};

/// Whether `id` is one of the composer's attachments, which text tokens are read against
/// (attachments.ts inlineTokenSpans): a person's U+FFFC before a word stays their text. Every id
/// counts as known where the composer does not say.
export type InlineKnown = (id: string) => boolean;

export const inlineAttachmentNode = $node(INLINE_NODE, () => ({
  group: "inline",
  inline: true,
  atom: true,
  selectable: true,
  // ProseMirror moves this atom with its text; an internal drag carries no external files.
  draggable: true,
  attrs: { id: { default: "" } },
  parseDOM: [{ tag: "span[data-inline-attachment]", getAttrs: (dom) => ({ id: dom.dataset.inlineAttachment ?? "" }) }],
  toDOM: (node) => ["span", { "data-inline-attachment": node.attrs.id as string }],
  // Read from the text's tokens after parsing (`placeTokensIn`): markdown has no syntax for it.
  parseMarkdown: { match: () => false, runner: () => {} },
  toMarkdown: {
    match: (node) => node.type.name === INLINE_NODE,
    runner: (state, node) => {
      state.addNode("html", undefined, inlineToken(node.attrs.id as string));
    },
  },
}));

const idOf = (node: ProseNode) => node.attrs.id as string;

/// Whether `content` holds a node that `test` says yes to.
function holds(content: Fragment, test: (node: ProseNode) => boolean): boolean {
  let found = false;
  content.descendants((node) => {
    if (found) return false;
    found = test(node);
    return !found;
  });
  return found;
}

/// Whether a paste carries a placed attachment's own node (a copy of the prompt's text). A U+FFFC
/// in other copied text (a page's bold run) pastes as text.
export const sliceHoldsInline = (slice: Slice) => holds(slice.content, (node) => node.type.name === INLINE_NODE);

/// The ids of the attachments placed in `doc`, own nodes only (never token-shaped text), in order,
/// each once. Documents are immutable, so ids are cached per doc (the box's edit and render,
/// composer/inlineAttachments.tsx, would each walk it); each caller gets its own copy.
export const inlineIds = (doc: ProseNode) => {
  let ids = inlineIdsOf.get(doc);
  if (!ids) {
    const out: string[] = [];
    let seen: Set<string> | undefined;
    doc.descendants((node) => {
      if (node.type.name === INLINE_NODE) {
        const id = idOf(node);
        if (out.length === 0) {
          out.push(id);
        } else if (out.length === 1) {
          if (out[0] !== id) out.push(id);
        } else {
          if (!seen) seen = new Set(out);
          if (!seen.has(id)) {
            seen.add(id);
            out.push(id);
          }
        }
      }
      return node.isTextblock ? node.type.spec.code !== true : true;
    });
    ids = out;
    inlineIdsOf.set(doc, ids);
  }
  return ids.slice();
};
const inlineIdsOf = new WeakMap<ProseNode, readonly string[]>();

/// Each placed attachment's node in `doc`, in order.
function inlineNodes(doc: ProseNode): { id: string; pos: number }[] {
  const found: { id: string; pos: number }[] = [];
  doc.descendants((node, pos) => {
    if (node.type.name === INLINE_NODE) found.push({ id: idOf(node), pos });
    return node.isTextblock ? node.type.spec.code !== true : true;
  });
  return found;
}

/// `tr` with each token in its document's text turned into its node, read against `known`. A token
/// of an unknown id is a node too, drawing nothing (the prompt sends nothing, attachments.ts
/// placeInline). Only values set from the composer's side (draft, outside value, MarkdownField.tsx
/// setDocument) are read so: typed or pasted token text stays text, and undo/redo bring back nodes.
export function placeTokensIn(tr: Transaction, known: InlineKnown): Transaction {
  const type = tr.doc.type.schema.nodes[INLINE_NODE];
  if (!type) return tr;
  const tokens: { from: number; to: number; id: string }[] = [];
  tr.doc.descendants((node, pos, parent) => {
    if (!node.isText || !node.text!.includes(INLINE_ATTACHMENT_MARK) || parent?.type.spec.code) return;
    for (const span of inlineTokenSpans(node.text!, known))
      tokens.push({ from: pos + span.from, to: pos + span.to, id: span.id });
  });
  for (const token of tokens.reverse()) tr.replaceWith(token.from, token.to, type.create({ id: token.id }));
  // The person's own U+FFFC, which the draft writes escaped (`withTextMarksEscaped`), is theirs again.
  const escaped: { from: number; node: ProseNode }[] = [];
  tr.doc.descendants((node, pos) => {
    if (!node.isText) return;
    const text = unescapeTextMarks(node.text!);
    if (text !== node.text) escaped.push({ from: pos, node });
  });
  for (const { from, node } of escaped.reverse())
    tr.replaceWith(from, from + node.nodeSize, node.type.schema.text(unescapeTextMarks(node.text!), node.marks));
  return tr;
}

/// `doc` as the draft writes it: the person's own U+FFFC in token-shaped text runs is escaped
/// (attachments.ts escapeTextMarks), so only nodes write tokens. `doc` itself if nothing needs it.
export function withTextMarksEscaped(doc: ProseNode): ProseNode {
  const runs: { from: number; to: number; node: ProseNode }[] = [];
  doc.descendants((node, pos) => {
    if (!node.isText || !node.text!.includes(INLINE_ATTACHMENT_MARK)) return;
    const text = escapeTextMarks(node.text!);
    if (text !== node.text)
      runs.push({ from: pos, to: pos + node.nodeSize, node: node.type.schema.text(text, node.marks) });
  });
  let escaped = doc;
  for (const { from, to, node } of runs.reverse())
    escaped = escaped.replace(from, to, new Slice(Fragment.from(node), 0, 0));
  return escaped;
}

/// After an edit that brings in placed nodes (outside value, paste of the prompt's own copy, undo):
/// a second node of an id already in the prompt gets a copy's id; the original keeps its own.
/// Steps go on `tr`, which may already hold the `keepHidden` restore.
function normalize(transactions: readonly Transaction[], previous: EditorState, tr: Transaction) {
  const brought = transactions.some((each) =>
    each.steps.some((step) => {
      const slice = (step as { slice?: Slice }).slice;
      return slice ? sliceHoldsInline(slice) : false;
    }),
  );
  if (!brought) return;
  // Where each id held before the edit is now: that node keeps it.
  const kept = new Map<string, number>();
  const mapped = (pos: number) => {
    let at = pos;
    for (const each of transactions) at = each.mapping.map(at);
    return tr.mapping.map(at);
  };
  for (const { id, pos } of inlineNodes(previous.doc)) if (!kept.has(id)) kept.set(id, mapped(pos));
  const nodes = inlineNodes(tr.doc);
  const owner = new Map<string, number>();
  for (const { id, pos } of nodes) if (kept.get(id) === pos) owner.set(id, pos);
  for (const { id, pos } of nodes) {
    // An id new to the prompt, or whose original went: its first node keeps it.
    if (!owner.has(id)) owner.set(id, pos);
    if (owner.get(id) !== pos) tr.setNodeMarkup(pos, undefined, { id: inlineCopyId(id) });
  }
}

/// A chip's face: the button covering its picture, sheet or page, opening it on click
/// (attachmentIntake.tsx AttachmentChip, VideoAttachmentTile, inlineAttachments.tsx). A press that
/// moves is the chip's drag (Leo, 2026-11-02: "I can't drag to reorder these inline attachments very
/// easily anymore"); a press that stays is its click.
const CHIP_FACE =
  ".acpmux-attachment-open, .acpmux-attachment-pasted-open, .acpmux-attachment-document-open, .acpmux-text-card__open";

/// A chip's content opened in place under its face (ContentChip.tsx).
const OPENED_CONTENT = ".acpmux-paste-chip__panel";

/// A drag's events belong to the editor wherever they land on a chip, buttons included, so a chip
/// dragged over another's thumbnail or × still drops into the text.
const DRAG_EVENTS = new Set(["dragstart", "drag", "dragend", "dragenter", "dragover", "dragleave", "drop"]);

/// The button `target` is in, inside chip element `dom`; none for the chip itself.
const buttonIn = (target: EventTarget | null, dom: HTMLElement) =>
  target instanceof Element && target !== dom ? target.closest("button") : null;

/// Whether `target` is a chip's small control (×, Retry): every button but its face.
const onControl = (target: EventTarget | null, dom: HTMLElement) => {
  const button = buttonIn(target, dom);
  return Boolean(button && !button.matches(CHIP_FACE));
};

/// A placed attachment dropped on another goes before or after it, by which half the pointer is
/// over (text direction). WebKit reads no caret over a draggable chip, so ProseMirror put every
/// drop before it and a chip never moved onto its right neighbour. False for other drops, which
/// ProseMirror places.
export function dropOnChip(view: EditorView, event: DragEvent, moved: boolean): boolean {
  if (isPageHidden(view.dom.ownerDocument)) return false;
  // ProseMirror keeps the dragged node's selection on `dragging` (its Dragging class); its types omit it.
  const dragging = (view.dragging as { node?: NodeSelection } | null)?.node;
  if (!moved || !(dragging instanceof NodeSelection) || dragging.node.type.name !== INLINE_NODE) return false;
  const under = view.dom.ownerDocument.elementFromPoint(event.clientX, event.clientY);
  const chip = under?.closest<HTMLElement>("[data-inline-attachment]");
  if (!chip || !view.dom.contains(chip)) return false;
  const target = inlineNodes(view.state.doc).find(({ pos }) => view.nodeDOM(pos) === chip);
  if (!target || target.pos === dragging.from) return false;
  const box = chip.getBoundingClientRect();
  const rtl = view.dom.ownerDocument.defaultView?.getComputedStyle(chip).direction === "rtl";
  const after = event.clientX > box.left + box.width / 2 !== rtl;
  const tr = view.state.tr.delete(dragging.from, dragging.to);
  const at = tr.mapping.map(after ? target.pos + 1 : target.pos);
  tr.insert(at, dragging.node);
  tr.setSelection(NodeSelection.create(tr.doc, at));
  event.preventDefault();
  view.focus();
  view.dispatch(tr.setMeta("uiEvent", "drop"));
  return true;
}

function nodeView(node: ProseNode, view: EditorView, views: InlineViews): NodeView {
  const id = idOf(node);
  const dom = view.dom.ownerDocument.createElement("span");
  dom.className = "acpmux-md-inline";
  dom.contentEditable = "false";
  dom.dataset.inlineAttachment = id;
  // A moving press on × or Retry never drags the chip: it is the control's (the node is draggable, so
  // the browser would drag from anywhere inside). The drag's target is the chip, so the press records
  // where it began. Both events: WebKit sends no pointerdown right after a drag, only mousedown.
  let pressOnControl = false;
  const press = (event: Event) => {
    pressOnControl = onControl(event.target, dom);
  };
  dom.addEventListener("pointerdown", press, true);
  dom.addEventListener("mousedown", press, true);
  dom.addEventListener("dragstart", (event) => {
    if (pressOnControl || onControl(event.target, dom)) {
      event.preventDefault();
      event.stopPropagation();
    }
    pressOnControl = false;
  });
  views.add(id, dom);
  return {
    dom,
    // Another id is another attachment: its own element.
    update: (next) => next.type === node.type && idOf(next) === id,
    // The chip drawn inside is the composer's.
    ignoreMutation: () => true,
    // Its buttons (×, Retry, open) are the chip's. A press on its face is the editor's, so the chip drags
    // from anywhere; its click stays the face's (`handleClickOn`). Elsewhere a press selects the node.
    stopEvent: (event) => {
      if (DRAG_EVENTS.has(event.type)) return false;
      // A chip's opened content (ContentChip.tsx panel) is the chip's own: its keys scroll the report and
      // never reach the editor (Enter sends, arrows move the caret), and a press selects text, not the
      // node. The chip's handler still folds it on Escape.
      if (event.target instanceof Element && event.target !== dom && event.target.closest(OPENED_CONTENT)) return true;
      const button = buttonIn(event.target, dom);
      if (!button) return false;
      return !(event.type === "mousedown" && button.matches(CHIP_FACE));
    },
    destroy: () => views.remove(id, dom),
  };
}

/// A piece of a copied selection (composer/composerCopy.ts): a text run, as the field copies text
/// (breaks as newlines), or a placed attachment, by id.
export type SelectionPart = { text: string } | { id: string };

/// Stands in for each placed attachment while selection text is read: a private-use character
/// never in the field's own copied text (`selectionParts`).
const PART_MARK = "\uE000";

/// The selection of `state` as ordered text runs and placed attachments. Text reads as the field's
/// own copy does (MarkdownField `copiedText`).
export function selectionParts(state: EditorState): SelectionPart[] {
  const { from, to } = state.selection;
  const ids: string[] = [];
  state.doc.nodesBetween(from, to, (node) => {
    if (node.type.name === INLINE_NODE) ids.push(idOf(node));
  });
  const text = state.doc.textBetween(from, to, "\n", (leaf) =>
    leaf.type.name === INLINE_NODE ? PART_MARK : (leaf.type.spec.leafText?.(leaf) ?? ""),
  );
  const parts: SelectionPart[] = [];
  text.split(PART_MARK).forEach((run, index) => {
    const id = index > 0 ? ids[index - 1] : undefined;
    if (id !== undefined) parts.push({ id });
    if (run) parts.push({ text: run });
  });
  return parts;
}

/// Whether the selection of `state` holds the whole draft: Select All, or a drag start to end.
export function wholeSelected(state: EditorState): boolean {
  const { selection, doc } = state;
  if (selection.empty) return false;
  return selection.from <= Selection.atStart(doc).from && selection.to >= Selection.atEnd(doc).to;
}

/// Placed attachments inside a selection wear its tint, as text does: a chip is not text, so the
/// browser's highlight skips it (Leo, 2026-11-01: "select all in composer
/// which also selects all the attachments").
function selectedDecorations(state: EditorState): DecorationSet | null {
  const { selection, doc } = state;
  if (selection.empty) return null;
  const marks: Decoration[] = [];
  doc.nodesBetween(selection.from, selection.to, (node, pos) => {
    if (node.type.name === INLINE_NODE)
      marks.push(Decoration.node(pos, pos + node.nodeSize, { class: "acpmux-md-inline-selected" }));
  });
  return marks.length ? DecorationSet.create(doc, marks) : null;
}

/// Which way a key moves the caret one character: -1 back, 1 forward, 0 otherwise. Left/Right follow
/// the text direction at the caret, as ProseMirror's arrows do; the Mac's Ctrl-B/Ctrl-F are always
/// back/forward.
function horizontalStep(view: EditorView, event: KeyboardEvent): -1 | 0 | 1 {
  if (event.isComposing || event.metaKey || event.altKey || event.shiftKey) return 0;
  if (event.ctrlKey) {
    if (!/Mac|iPhone|iPad/.test(view.dom.ownerDocument.defaultView?.navigator.platform ?? "")) return 0;
    return event.code === "KeyB" ? -1 : event.code === "KeyF" ? 1 : 0;
  }
  if (event.key !== "ArrowLeft" && event.key !== "ArrowRight") return 0;
  const { node } = view.domAtPos(view.state.selection.head);
  const at = node.nodeType === 1 ? (node as Element) : node.parentElement;
  const rtl = at ? view.dom.ownerDocument.defaultView?.getComputedStyle(at).direction === "rtl" : false;
  return (event.key === "ArrowLeft") !== rtl ? -1 : 1;
}

export function inlinePlugin(views: InlineViews) {
  return $prose(
    () =>
      new Plugin({
        props: {
          decorations: selectedDecorations,
          // A copy or drag never carries a hidden node: the strip's attachment is not in the selected text, so
          // a paste brings no second picture.
          transformCopied: (slice) => (views.hidden?.() ? withoutInline(slice) : slice),
          nodeViews: { [INLINE_NODE]: (node, view) => nodeView(node, view, views) },
          // A click on a chip's face opens it (its own handler) and leaves the selection; the press is the
          // editor's only so the chip can be dragged.
          handleDrop: (view, event, _slice, moved) => dropOnChip(view, event, moved),
          handleClickOn: (_view, _pos, node, _nodePos, event) =>
            node.type.name === INLINE_NODE &&
            event.target instanceof Element &&
            Boolean(event.target.closest("button")),
          handleKeyDown: (view, event) => {
            // Left and Right step over a placed attachment as one character, never selecting it (Leo,
            // 2026-11-01: "i dont want left arrow to be selecting them??? just jump over them
            // treat them like it's one character"), as do Ctrl-B and Ctrl-F. ProseMirror's Shift+arrow already
            // extends over it as a unit.
            const step = horizontalStep(view, event);
            if (step !== 0) {
              const { selection } = view.state;
              if (!selection.empty || !(selection instanceof TextSelection)) return false;
              const { $head } = selection;
              const adjacent = $head.textOffset ? null : step < 0 ? $head.nodeBefore : $head.nodeAfter;
              if (adjacent?.type.name !== INLINE_NODE) return false;
              const to = $head.pos + step * adjacent.nodeSize;
              view.dispatch(view.state.tr.setSelection(TextSelection.create(view.state.doc, to)).scrollIntoView());
              return true;
            }
            if (event.isComposing || event.keyCode === 229) return false;
            if (views.hidden?.() && hiddenDelete(view, event)) return true;
            if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return false;
            const { selection } = view.state;
            if (!selection.empty || !(selection instanceof TextSelection)) return false;
            const backward = event.key === "Backspace";
            if (!backward && event.key !== "Delete") return false;
            const adjacent = backward ? selection.$from.nodeBefore : selection.$from.nodeAfter;
            if (adjacent?.type.name !== INLINE_NODE) return false;
            const from = selection.from - (backward ? 1 : 0);
            view.dispatch(
              closeHistory(view.state.tr)
                .delete(from, from + 1)
                .scrollIntoView(),
            );
            return true;
          },
        },
        // One edit for both: ProseMirror never hands a plugin its own appended edit again.
        appendTransaction: (transactions, previous, state) => {
          const tr = state.tr;
          if (views.hidden?.()) keepHidden(transactions, previous, tr);
          normalize(transactions, previous, tr);
          return tr.docChanged ? tr : null;
        },
      }),
  );
}

/// The edge of the run of placed nodes next to `pos`, going back (`backward`) or forward in its text
/// block: `pos` itself when none is adjacent. One resolve, then the block's children.
function pastNodes(doc: ProseNode, pos: number, backward: boolean): number {
  const $pos = doc.resolve(pos);
  if ($pos.textOffset) return pos;
  const { parent } = $pos;
  let at = pos;
  for (let index = backward ? $pos.index() - 1 : $pos.index(); index >= 0 && index < parent.childCount;) {
    const child = parent.child(index);
    if (child.type.name !== INLINE_NODE) break;
    at += backward ? -child.nodeSize : child.nodeSize;
    index += backward ? -1 : 1;
  }
  return at;
}

/// The length of the last (`backward`) or first user-visible character of `text`: an emoji, flag or
/// accented letter is one. A long text is read only near the end the key reaches.
const MAC_PLATFORM_RE = /Mac|iPhone|iPad/;

function charLength(whole: string, backward: boolean): number {
  const text = whole.length <= 4096 ? whole : backward ? whole.slice(-4096) : whole.slice(0, 4096);
  const segments = intl.Segmenter(undefined, { granularity: "grapheme" }).segment(text);
  if (!backward) {
    for (const part of segments) return part.segment.length;
    return 1;
  }
  let lastLen = 1;
  for (const part of segments) lastLen = part.segment.length;
  return lastLen;
}

/// Which way a key deletes: Backspace and Ctrl-H back, Delete and Ctrl-D forward; plus whether Option
/// or Command makes it a word or line delete.
function deleteKey(view: EditorView, event: KeyboardEvent): { backward: boolean; wide: boolean } | undefined {
  if (event.key === "Backspace" || event.key === "Delete")
    return { backward: event.key === "Backspace", wide: event.altKey || event.metaKey || event.ctrlKey };
  if (!event.ctrlKey || event.altKey || event.metaKey) return undefined;
  if (!MAC_PLATFORM_RE.test(view.dom.ownerDocument.defaultView?.navigator.platform ?? "")) return undefined;
  return event.code === "KeyH"
    ? { backward: true, wide: false }
    : event.code === "KeyD"
      ? { backward: false, wide: false }
      : undefined;
}

/// Backspace and Delete while nodes are hidden (Settings' strip view, the default): the keys pass
/// over the nodes as if absent, and only the strip's × removes an attachment. Previously the first
/// Backspace after a paste (caret right after its hidden node) removed the picture and left the
/// letter. True: the key is handled here (maybe as nothing); false: the editor's.
export function hiddenDelete(view: EditorView, event: KeyboardEvent): boolean {
  const key = deleteKey(view, event);
  if (!key) return false;
  const { backward, wide } = key;
  const { state } = view;
  const { selection, doc } = state;
  if (!(selection instanceof TextSelection)) return false;
  // A selection across hidden nodes, Select All too: its text goes, the nodes stay in place. The strip
  // is not in the text's selection (ComposerBox).
  if (!selection.empty) return deleteKeeping(view, selection.from, selection.to);
  const pos = selection.from;
  // A word or line delete (Option, Command) is the browser's own and would take a hidden node in range,
  // so where its range holds one, the text goes here and the nodes stay.
  const reach = wide ? nativeReach(view, backward, event) : undefined;
  if (reach !== undefined && reach !== pos) return deleteKeeping(view, Math.min(pos, reach), Math.max(pos, reach));
  const edge = pastNodes(doc, pos, backward);
  if (edge === pos) return false;
  const $edge = doc.resolve(edge);
  const beyond = backward ? $edge.nodeBefore : $edge.nodeAfter;
  // Where the browser cannot say how far a word or line delete goes, it starts beyond the nodes.
  if (beyond && wide) {
    view.dispatch(state.tr.setSelection(TextSelection.create(doc, edge)));
    return false;
  }
  if (beyond) {
    const size = beyond.isText ? charLength(beyond.text ?? "", backward) : beyond.nodeSize;
    view.dispatch(
      (backward ? state.tr.delete(edge - size, edge) : state.tr.delete(edge, edge + size)).scrollIntoView(),
    );
    return true;
  }
  // Nothing beyond the nodes in this line. At the prompt's very start, Backspace takes nothing: strip
  // attachments go only by their × (ComposerBox takes none back either).
  if (backward && edge === Selection.atStart(doc).from) return true;
  // At the very end, Delete has nothing to take.
  if (!backward && edge === Selection.atEnd(doc).to) return true;
  // Join with the adjacent line only from a plain top-level paragraph: elsewhere (quote, list) the
  // key's own lift or join reads the caret where it was, so nothing happens here.
  if ($edge.depth !== 1 || $edge.parent.type.name !== "paragraph") return true;
  view.dispatch(state.tr.setSelection(TextSelection.create(doc, edge)));
  return false;
}

/// Deletes `from`..`to` except placed nodes, which go back where the range was. False (the editor's
/// key): no node in range, or one reaching code, where no attachment can stand.
function deleteKeeping(view: EditorView, from: number, to: number): boolean {
  const { state } = view;
  const kept: ProseNode[] = [];
  let code = false;
  state.doc.nodesBetween(from, to, (node) => {
    if (node.type.name === INLINE_NODE) kept.push(node);
    if (node.isTextblock && node.type.spec.code) code = true;
    return !code;
  });
  if (!kept.length || code) return false;
  const tr = state.tr.setSelection(TextSelection.create(state.doc, from, to)).deleteSelection();
  const near = Selection.near(tr.doc.resolve(tr.selection.from));
  const lands = near.$from.parent;
  if (!(near instanceof TextSelection) || !lands.inlineContent || lands.type.spec.code) return false;
  tr.insert(near.from, Fragment.from(kept));
  view.dispatch(tr.setSelection(TextSelection.create(tr.doc, near.from)).scrollIntoView());
  return true;
}

/// Where the browser's own word (Option, Ctrl) or line (Command) delete from the caret would end, as
/// a document position: the DOM selection is extended, read and restored. Undefined without
/// `Selection.modify`.
function nativeReach(view: EditorView, backward: boolean, event: KeyboardEvent): number | undefined {
  const selection = view.dom.ownerDocument.getSelection();
  if (!selection?.anchorNode || !selection.focusNode || typeof selection.modify !== "function") return undefined;
  const { anchorNode, anchorOffset, focusNode, focusOffset } = selection;
  let reach: number | undefined;
  try {
    selection.modify("extend", backward ? "backward" : "forward", event.metaKey ? "lineboundary" : "word");
    if (selection.focusNode && view.dom.contains(selection.focusNode))
      reach = view.posAtDOM(selection.focusNode, selection.focusOffset);
  } catch {
    reach = undefined;
  } finally {
    selection.setBaseAndExtent(anchorNode, anchorOffset, focusNode, focusOffset);
  }
  return reach;
}

/// Places attachments `ids` at the selection, the caret after them; false where they cannot go (a
/// code block) or the editor has no such node.
///
/// `replace`: the person's own paste or drop, which takes the selection's place as a paste of text
/// does, a selection across lines or the whole prompt (Select All) included. Their placeholder then
/// goes where the selection was, never into the strip above the text to jump into the text once read
/// (Leo, 2026-11-07: "you expect it to be right at my caret ... It tries to place it above"). Without
/// it (an attachment placed later, once read or once the field can take it) nothing typed is ever
/// replaced: the attachments go in at the selection's end.
///
/// `at` "start": an attachment with no caret of its own to go to (its placeholder lost its node to a
/// value from outside, or its caret was in a code block) goes at the start of the prompt's first
/// line that can hold it, where its tile would have shown above the text, and the person's selection
/// stays where it is: one place for every attachment, never the strip above the text (Leo,
/// 2026-11-09: "we have inline stuff, so why is this not inline?"), and never in the middle of what
/// was typed meanwhile. A prompt that is all code gets a new first line for it.
///
/// `at` "restore": the same place, as no undo step of its own: a node the attachment already had and
/// lost to a value from outside, put back so what replaces it next (Keep as .txt) is undone into it.
export type InlinePlace = "caret" | "start" | "restore";
export function insertInline(
  view: EditorView,
  ids: readonly string[],
  replace = false,
  at: InlinePlace = "caret",
): boolean {
  const type = view.state.schema.nodes[INLINE_NODE];
  if (!type || ids.length === 0) return false;
  if (at !== "caret") return insertInlineAtStart(view, ids, at === "start");
  const tr = view.state.tr;
  const { selection } = tr;
  if (!replace) {
    if (!selection.empty) {
      const $end = tr.doc.resolve(selection.to);
      tr.setSelection(
        $end.parent.inlineContent ? TextSelection.create(tr.doc, selection.to) : Selection.near($end, -1),
      );
    }
  } else if (
    !selection.empty &&
    (selection.$from.parent !== selection.$to.parent || !selection.$from.parent.inlineContent)
  ) {
    // Not into a code block it would end in: the attachment could not go there.
    const lands = selection.$from.parent.inlineContent ? selection.$from.parent : selection.$to.parent;
    if (lands.type.spec.code) return false;
    tr.deleteSelection();
  }
  const { $from, $to, from, to } = tr.selection;
  if (!$from.parent.inlineContent || $from.parent.type.spec.code || $from.parent !== $to.parent) return false;
  const nodes = Fragment.from(ids.map((id) => type.create({ id })));
  if (!$from.parent.canReplace($from.index(), $to.index(), nodes)) return false;
  const placedAt = tr.steps.length;
  tr.replaceWith(from, to, nodes);
  tr.setSelection(TextSelection.near(tr.doc.resolve(tr.mapping.slice(placedAt).map(to))));
  view.dispatch(tr.scrollIntoView());
  return true;
}

function insertInlineAtStart(view: EditorView, ids: readonly string[], recorded: boolean): boolean {
  const type = view.state.schema.nodes[INLINE_NODE]!;
  const tr = view.state.tr;
  if (!insertAtStart(tr, Fragment.from(ids.map((id) => type.create({ id }))))) return false;
  if (!recorded) tr.setMeta("addToHistory", false);
  view.dispatch(tr);
  return true;
}

/// Puts `nodes` at the start of the first line of `tr`'s document that can hold them, or a new first
/// line when none can (all-code prompt); false where even that cannot go.
function insertAtStart(tr: Transaction, nodes: Fragment): boolean {
  const { doc } = tr;
  let lands: number | undefined;
  doc.descendants((node, pos) => {
    if (lands !== undefined) return false;
    if (!node.isTextblock) return true;
    if (node.inlineContent && !node.type.spec.code && node.canReplace(0, 0, nodes)) lands = pos + 1;
    return false;
  });
  if (lands !== undefined) {
    tr.insert(lands, nodes);
    return true;
  }
  const line = doc.type.schema.nodes.paragraph?.createAndFill(null, nodes);
  if (!line || !doc.canReplace(0, 0, Fragment.from(line))) return false;
  tr.insert(0, line);
  return true;
}

/// Whether `nodes` can stand at `pos`: in a line of text, never in code.
function holdsAt(doc: ProseNode, pos: number, nodes: Fragment): boolean {
  const $pos = doc.resolve(pos);
  const { parent } = $pos;
  return parent.inlineContent && !parent.type.spec.code && parent.canReplace($pos.index(), $pos.index(), nodes);
}

/// `slice` without placed attachments' nodes.
function withoutInline(slice: Slice): Slice {
  if (!sliceHoldsInline(slice)) return slice;
  const strip = (content: Fragment): Fragment => {
    const kept: ProseNode[] = [];
    content.forEach((node) => {
      if (node.type.name === INLINE_NODE) return;
      kept.push(node.isLeaf ? node : node.copy(strip(node.content)));
    });
    return Fragment.from(kept);
  };
  return new Slice(strip(slice.content), slice.openStart, slice.openEnd);
}

/// Whether an edit's steps deleted a range holding a placed attachment's node. Reads each step's
/// range, so typing never walks the document.
function removesInline(transactions: readonly Transaction[]): boolean {
  return transactions.some((tr) =>
    tr.steps.some((step, index) => {
      const { from, to } = step as { from?: number; to?: number };
      if (from === undefined || to === undefined || to <= from) return false;
      let found = false;
      tr.docs[index]!.nodesBetween(from, to, (node) => {
        if (found) return false;
        found = node.type.name === INLINE_NODE;
        return !found;
      });
      return found;
    }),
  );
}

/// Where `nodes` go back near `pos`: there if a line of text can hold them, else the nearest such
/// place before, then after (edit ended in a code block or between blocks), keeping order.
/// undefined if none.
function placeNear(doc: ProseNode, pos: number, nodes: Fragment): number | undefined {
  if (holdsAt(doc, pos, nodes)) return pos;
  const $pos = doc.resolve(pos);
  for (const bias of [-1, 1] as const) {
    const near = Selection.findFrom($pos, bias, true);
    if (near && holdsAt(doc, near.from, nodes)) return near.from;
  }
  return undefined;
}

/// While nodes are hidden (Settings' strip view, the default): an edit that took placed
/// attachments' nodes out puts each back on `tr` where the edit was, in order. The strip alone shows
/// attachments, so Select All + Backspace, typing over a selection, a cut or a paste used to remove
/// the picture from the strip (Lucas, 2026-11-27: "it keeps disappearing"); now only the
/// attachment's own × does (`INLINE_REMOVE`). External sets (a sent prompt's clear, a draft read
/// back) and undo/redo pass through. During IME composition nodes go at the line start, never inside
/// the composed text. A node with nowhere to stand (all-code prompt) stays out, its attachment too.
function keepHidden(transactions: readonly Transaction[], previous: EditorState, tr: Transaction) {
  if (!removesInline(transactions)) return;
  if (transactions.some((each) => each.getMeta(INLINE_REMOVE) || isHistoryTransaction(each))) return;
  const now = new Set<string>();
  tr.doc.descendants((node) => {
    if (node.type.name === INLINE_NODE) now.add(idOf(node));
    return node.isTextblock ? node.type.spec.code !== true : true;
  });
  const composing = transactions.some((each) => each.getMeta("composition") !== undefined);
  // A node inside a deleted range is placed at the range's start.
  const lost = new Map<number, ProseNode[]>();
  previous.doc.descendants((node, pos) => {
    if (node.type.name !== INLINE_NODE) return node.isTextblock ? node.type.spec.code !== true : true;
    if (now.has(idOf(node))) return false;
    let at = pos;
    for (const each of transactions) at = each.mapping.map(at, -1);
    if (composing) {
      const $at = tr.doc.resolve(at);
      if ($at.parent.inlineContent) at = $at.start();
    }
    const group = lost.get(at);
    if (group) group.push(node);
    else lost.set(at, [node]);
    return false;
  });
  for (const [pos, nodes] of [...lost].sort(([a], [b]) => a - b)) {
    const content = Fragment.from(nodes);
    const at = placeNear(tr.doc, tr.mapping.map(pos, 1), content);
    if (at !== undefined) tr.insert(at, content);
    else insertAtStart(tr, content);
  }
}

/// Whether `slice` holds only placed attachments' nodes: no text, no other leaf. In the strip view
/// such a selection copies nothing and the clipboard keeps what it had.
export function onlyInline(slice: Slice): boolean {
  if (!sliceHoldsInline(slice)) return false;
  return !holds(slice.content, (node) => node.isLeaf && node.type.name !== INLINE_NODE);
}

/// Removes attachment `id`'s node from the prompt as an undoable edit.
export function removeInline(view: EditorView, id: string, caret = false) {
  const positions: number[] = [];
  view.state.doc.descendants((node, pos) => {
    if (node.type.name === INLINE_NODE && idOf(node) === id) positions.push(pos);
    return node.isTextblock ? node.type.spec.code !== true : true;
  });
  if (!positions.length) {
    // A chip with no place (oversized paste in a code fence keeps its chip in the strip): what goes in
    // next goes after the selection, never over the selected draft.
    const { selection } = view.state;
    if (caret && !selection.empty) {
      view.dispatch(view.state.tr.setSelection(TextSelection.near(view.state.doc.resolve(selection.to), -1)));
    }
    return;
  }
  // `caret`: what goes in next (a pasted chip's text) takes the attachment's place, not the caret's,
  // as its own undo step, like a Backspace over the node: undo restores the chip, not earlier typing.
  const tr = (caret ? closeHistory(view.state.tr) : view.state.tr).setMeta(INLINE_REMOVE, true);
  const first = positions[0]!;
  for (let i = positions.length - 1; i >= 0; i -= 1) {
    const pos = positions[i]!;
    tr.delete(pos, pos + 1);
  }
  if (caret) tr.setSelection(TextSelection.create(tr.doc, first));
  view.dispatch(tr);
}

/// Reorders placed attachments to `ids`' order; nodes keep their text places and trade attachments
/// (the strip's drag, composer/stripReorder.ts).
export function orderInline(view: EditorView, ids: readonly string[]) {
  const wanted = new Set(ids);
  const nodes: { id: string; pos: number }[] = [];
  const present = new Set<string>();
  view.state.doc.descendants((node, pos) => {
    if (node.type.name === INLINE_NODE) {
      const id = idOf(node);
      if (wanted.has(id)) {
        nodes.push({ id, pos });
        present.add(id);
      }
    }
    return node.isTextblock ? node.type.spec.code !== true : true;
  });
  const order: string[] = [];
  for (let i = 0; i < ids.length; i += 1) {
    const id = ids[i]!;
    if (present.has(id)) order.push(id);
  }
  if (nodes.length !== order.length) return;
  let sameOrder = true;
  for (let i = 0; i < nodes.length; i += 1) {
    if (nodes[i]!.id !== order[i]) {
      sameOrder = false;
      break;
    }
  }
  if (sameOrder) return;
  const tr = view.state.tr;
  for (let i = 0; i < nodes.length; i += 1) tr.setNodeMarkup(nodes[i]!.pos, undefined, { id: order[i] });
  view.dispatch(tr);
}
