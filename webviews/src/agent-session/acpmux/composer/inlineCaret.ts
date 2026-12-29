// The caret on a line that holds an attachment is as tall as the text, never the chip (#40941:
// "after pasting an image the text caret becomes very tall"). A placed attachment is an atom in the
// line (composer/inlineNode.ts), a thumbnail two control rows tall, so the line's box is that tall.
// WebKit, the app's engine, draws the caret over the whole line box (its caret rect is the line's
// content top to bottom), so beside a thumbnail the caret ran the thumbnail's height, far above the
// words. No layout makes the chip both sit in the line and leave the line its text's height, so on
// such a line the field draws the caret itself: the native caret is clear on that paragraph only
// (markdownField.css .acpmux-md-caret-line) and a bar of the text's line height stands where the
// caret is, in the field's own caret color, blinking as the native one does. Every other line keeps
// the native caret.
import { createSharedResizeObserver, type SharedResizeObserverHandle } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import type { Node as ProseNode } from "@milkdown/kit/prose/model";
import { type EditorState, Plugin, PluginKey, TextSelection } from "@milkdown/kit/prose/state";
import { Decoration, DecorationSet, type EditorView } from "@milkdown/kit/prose/view";
import { watchPageKey } from "../pageKey";
import {
  applyInlineAttachmentPresence,
  initInlineAttachmentPresence,
  type InlineAttachmentPresence,
} from "./inlineAttachmentTrack";
import { INLINE_NODE } from "./inlineNode";

export const inlineCaretKey = new PluginKey<InlineAttachmentPresence>("acpmux-inline-caret");
const COMPOSITION_EVENTS = ["compositionstart", "compositionupdate", "compositionend"] as const;

/// The paragraph the caret is in, when the caret is a plain caret in a paragraph that holds an
/// attachment: its position and node. Null for a range, a node selection, or a line of text alone.
function caretLine(state: EditorState): { pos: number; node: ProseNode } | null {
  const { selection } = state;
  if (!selection.empty || !(selection instanceof TextSelection)) return null;
  const { $head } = selection;
  const block = $head.parent;
  if ($head.depth < 1 || !block.isTextblock || block.type.spec.code) return null;
  let holds = false;
  block.forEach((child) => {
    if (child.type.name === INLINE_NODE) holds = true;
  });
  return holds ? { pos: $head.before(), node: block } : null;
}

function lineDecorations(state: EditorState): DecorationSet | null {
  const line = caretLine(state);
  if (!line) return null;
  return DecorationSet.create(state.doc, [
    Decoration.node(line.pos, line.pos + line.node.nodeSize, {
      class: "acpmux-md-caret-line",
    }),
  ]);
}

/// The paragraph's line height in CSS px.
function lineHeightOf(element: Element): number {
  const style = getComputedStyle(element);
  const height = parseFloat(style.lineHeight);
  return Number.isFinite(height) && height > 0 ? height : parseFloat(style.fontSize) * 1.2;
}

/// The vertical middle of the words on the line that spans `top`..`bottom` in `block`: the first
/// run of its own text (never a chip's label) whose box sits inside that band. Undefined when the
/// line holds no text (chips alone).
function textMiddleOnLine(block: HTMLElement, top: number, bottom: number): number | undefined {
  const nodeFilter = block.ownerDocument.defaultView?.NodeFilter;
  const showElement = nodeFilter?.SHOW_ELEMENT ?? 1;
  const showText = nodeFilter?.SHOW_TEXT ?? 4;
  const filterAccept = nodeFilter?.FILTER_ACCEPT ?? 1;
  const filterReject = nodeFilter?.FILTER_REJECT ?? 2;
  const filterSkip = nodeFilter?.FILTER_SKIP ?? 3;
  const walker = block.ownerDocument.createTreeWalker(block, showElement | showText, {
    acceptNode: (node) =>
      node.nodeType === 1
        ? (node as Element).hasAttribute("data-inline-attachment")
          ? filterReject
          : filterSkip
        : filterAccept,
  });
  const range = document.createRange();
  for (let text = walker.nextNode(); text; text = walker.nextNode()) {
    if (!text.textContent) continue;
    range.selectNodeContents(text);
    for (const rect of range.getClientRects()) {
      const middle = (rect.top + rect.bottom) / 2;
      if (rect.height > 0 && middle >= top && middle <= bottom) return middle;
    }
  }
  return undefined;
}

/// The collapsed DOM selection's rect when it is the editor's caret, else undefined.
function domCaretRect(view: EditorView): { left: number; top: number; bottom: number } | undefined {
  const selection = view.dom.ownerDocument.getSelection();
  if (!selection?.rangeCount || !selection.isCollapsed || !view.dom.contains(selection.anchorNode)) return undefined;
  const rects = selection.getRangeAt(0).getClientRects();
  const rect = rects[rects.length - 1];
  return rect && rect.bottom > rect.top ? { left: rect.left, top: rect.top, bottom: rect.bottom } : undefined;
}

/// Where the drawn caret stands, in the viewport: its x and its top and bottom.
/// `scale`: viewport px per CSS px of the field (an ancestor's CSS `zoom`, Agent Chat Zoom or the
/// gallery's scale): the caret's rects are the viewport's, the paragraph's line height its own.
function caretPlace(
  view: EditorView,
  block: HTMLElement,
  scale: number,
): { x: number; top: number; bottom: number } | null {
  const head = view.state.selection.head;
  const $head = view.state.doc.resolve(head);
  // Beside text, the text's own character (its box is the words' height); beside a chip alone, the
  // chip's edge.
  // The browser's own caret place first: at a soft wrap its collapsed range keeps the side the
  // native caret is drawn on (the end of the line after End, the start after typing on), which a
  // document position alone cannot tell.
  const at = domCaretRect(view) ?? view.coordsAtPos(head, $head.nodeAfter?.isText || !$head.nodeBefore ? 1 : -1);
  const height = lineHeightOf(block) * scale;
  const tall = at.bottom - at.top > height * 1.25;
  let middle = (at.top + at.bottom) / 2;
  if (tall || at.bottom - at.top <= 0) {
    // A chip's box: the words on its line, else the line's foot, where a chip's line keeps its text
    // (markdownField.css .acpmux-md-inline, vertical-align: bottom).
    middle = textMiddleOnLine(block, at.top, at.bottom) ?? at.bottom - height / 2;
  }
  if (!Number.isFinite(middle) || !Number.isFinite(at.left)) return null;
  return { x: at.left, top: middle - height / 2, bottom: middle + height / 2 };
}

/// The plugin: the line decoration (native caret clear on that paragraph) and the drawn caret.
export function inlineCaretPlugin(): Plugin {
  return new Plugin({
    key: inlineCaretKey,
    state: {
      init: (_config, state) => initInlineAttachmentPresence(state.doc),
      apply: (tr, prev, _old, next) => applyInlineAttachmentPresence(tr, prev, next),
    },
    props: {
      decorations: (state) => {
        const presence = inlineCaretKey.getState(state);
        if (presence?.active && !presence.hasInline) return null;
        return lineDecorations(state);
      },
    },
    view(view) {
      const caret = document.createElement("span");
      caret.className = "acpmux-md-caret";
      caret.setAttribute("aria-hidden", "true");
      let field: HTMLElement | null = null;
      let stopFieldEvents: (() => void) | undefined;
      let caretWidth = 0;
      let lastLeft = Number.NaN;
      let lastTop = Number.NaN;
      let lastHeight = Number.NaN;
      let lastBg = "";
      const resetLast = () => {
        lastLeft = Number.NaN;
        lastTop = Number.NaN;
        lastHeight = Number.NaN;
        lastBg = "";
      };
      const hide = () => {
        if (caret.hidden) return;
        caret.hidden = true;
        resetLast();
      };
      caret.hidden = true;
      // The field and every chip drawn on a caret line (`draw`); a chip gone from the editor is
      // let go by the observer with its node.
      const doc = view.dom.ownerDocument;
      let pendingDraw = false;
      let observer: SharedResizeObserverHandle | undefined;
      const observed = new WeakSet<Element>();
      // perf-hot: one caret layout read per selection change, only on a line with an attachment composer-draft-typing
      const draw = () => {
        if (isPageHidden(doc)) {
          pendingDraw = true;
          return;
        }
        pendingDraw = false;
        const presence = inlineCaretKey.getState(view.state);
        if (presence?.active && !presence.hasInline) return hide();
        const line = caretLine(view.state);
        // During IME composition too: the paragraph's native caret is clear, so the bar stays.
        if (!line || !view.hasFocus()) return hide();
        const block = view.nodeDOM(line.pos);
        if (!(block instanceof HTMLElement)) return hide();
        if (!field) {
          field = view.dom.closest<HTMLElement>(".acpmux-md-field") ?? view.dom.parentElement;
          field?.append(caret);
          if (field) {
            const redraw = () => {
              resetLast();
              draw();
            };
            field.addEventListener("scroll", redraw, { passive: true });
            for (let i = 0; i < COMPOSITION_EVENTS.length; i += 1)
              view.dom.addEventListener(COMPOSITION_EVENTS[i]!, redraw);
            stopFieldEvents = () => {
              field?.removeEventListener("scroll", redraw);
              for (let i = 0; i < COMPOSITION_EVENTS.length; i += 1)
                view.dom.removeEventListener(COMPOSITION_EVENTS[i]!, redraw);
            };
          }
        }
        if (!field) return hide();
        // Each chip on the caret's line too: a chip's view draws its box after the transaction that
        // placed it (its picture, its name), and the caret placed beside its empty box stood at the
        // line's start until the field itself resized (Leo, 2026-11-22: "there's a breif moment where
        // i see the caret at the beginning of the composer after the preview for the attachment has
        // already shown up, and then it doesn't follow as fast"). The observer answers after layout
        // and before paint, so the caret moves in the frame the chip first draws at its size.
        if (observer)
          for (const chip of block.querySelectorAll("[data-inline-attachment]"))
            if (!observed.has(chip)) {
              observed.add(chip);
              observer.observe(chip);
            }
        const box = field.getBoundingClientRect();
        const scale = field.offsetWidth > 0 ? box.width / field.offsetWidth || 1 : 1;
        const place = caretPlace(view, block, scale);
        if (!place) return hide();
        // In the field's scrolled content, so a scroll carries the caret with the text.
        if (!(caretWidth > 0)) caretWidth = parseFloat(getComputedStyle(caret).width) || 2;
        // Viewport px back to the field's own CSS px, where its absolute children are placed.
        const left = (place.x - box.left) / scale - caretWidth / 2 - field.clientLeft + field.scrollLeft;
        const top = (place.top - box.top) / scale - field.clientTop + field.scrollTop;
        const height = (place.bottom - place.top) / scale;
        const viewStyle = getComputedStyle(view.dom);
        const color = viewStyle.caretColor;
        const bg = color === "auto" ? viewStyle.color : color;
        if (left === lastLeft && top === lastTop && height === lastHeight && bg === lastBg && !caret.hidden) return;
        if (left !== lastLeft || top !== lastTop) caret.style.transform = `translate(${left}px, ${top}px)`;
        if (height !== lastHeight) caret.style.height = `${height}px`;
        if (bg !== lastBg) caret.style.backgroundColor = bg;
        lastLeft = left;
        lastTop = top;
        lastHeight = height;
        lastBg = bg;
        caret.hidden = false;
        // A caret that moved shows at once and starts its blink again, as the native one does.
        for (const blink of caret.getAnimations()) {
          blink.cancel();
          blink.play();
        }
      };
      observer = createSharedResizeObserver(() => {
        caretWidth = 0;
        draw();
      });
      observer.observe(view.dom);
      // Each attachment's node too: a chip changes its width with no transaction and, beside other
      // chips or text, without changing the field's size (its React chip portals in after the
      // transaction that placed the node, its picture or its ready chip comes in later), and the bar
      // drawn beside it stood where the empty node was, at the start of the prompt, until a picture's
      // `load` drew it again (Leo, 2026-11-22: "there's a breif moment where i see the caret at the
      // beginning of the composer after the preview for the attachment has already shown up, and
      // then it doesn't follow as fast"). A ResizeObserver runs after the frame's layout and before
      // its paint, so the bar moves in the frame the chip changed in.
      // Looked for again when the document changed, never on a caret move alone; a node gone from
      // the text is let go.
      const watched = new Set<Element>();
      const watchChips = () => {
        if (!observer) return;
        for (const chip of watched)
          if (!chip.isConnected) {
            observer.unobserve(chip);
            watched.delete(chip);
          }
        for (const chip of view.dom.querySelectorAll("[data-inline-attachment]")) {
          if (watched.has(chip)) continue;
          watched.add(chip);
          observer.observe(chip);
        }
      };
      watchChips();
      view.dom.addEventListener("focus", draw);
      view.dom.addEventListener("blur", hide);
      // The page becoming the key one again: the field's caret color comes back from transparent
      // (composerStates.css), so the bar takes it again.
      const stopKey = watchPageKey(() => {
        caretWidth = 0;
        resetLast();
        draw();
      }, doc);
      const stopVisibility = onPageVisibilityChange((hidden) => {
        if (hidden || !pendingDraw) return;
        pendingDraw = false;
        caretWidth = 0;
        resetLast();
        draw();
      }, doc);
      // A chip's picture loading grows its line without a transaction.
      view.dom.addEventListener("load", draw, true);
      return {
        update: (_view: EditorView, previous: EditorState) => {
          const presence = inlineCaretKey.getState(view.state);
          if (
            previous.doc !== view.state.doc &&
            (!presence?.active || presence.dirty || presence.hasInline || watched.size > 0)
          ) {
            watchChips();
          }
          draw();
        },
        destroy() {
          stopVisibility();
          observer?.disconnect();
          stopFieldEvents?.();
          view.dom.removeEventListener("focus", draw);
          view.dom.removeEventListener("blur", hide);
          stopKey();
          view.dom.removeEventListener("load", draw, true);
          caret.remove();
        },
      };
    },
  });
}
