// The minimap's preview card: the prompt as a one-line title with its bookmark, recorded turn details
// and the reply's first lines under it in regular weight, as wide as its words up to the arm's widest
// (card.experiment.ts). The pointer moving from the rail into the card opens it to more of the reply
// (Leo, 2026-11-07: "if you, you know, you're in the rail, and then you hover over to the right,
// perhaps you can expand"). The rail (ThreadMinimap.tsx) draws it.
//
// The card draws in the transcript scroller's parent, not in the rail. The scroller masks its soft
// edges (conversation.css), and a masked ancestor is the card's backdrop root: inside it the blur
// had nothing under it to read, so the rows showed through the tint sharp (#23782). From the
// parent the card blurs the rows, as the chat's other glass does. An anchor left in the rail marks
// where the card's x and y count from, so it lands where it always did. The wheel over the card and
// a scrolling key on its bookmark still scroll the transcript, and reach the scroller's own
// listeners first (wheelPassThrough.ts), as they did when the card was inside it.
import React, { useCallback, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { forwardWheel, wheelPixels } from "../wheelPassThrough";
import { BookmarkIcon } from "./BookmarkIcon";
import { CARD_LOOK, threadMinimapCard } from "./card.experiment";
import { cardOffset, EDGE_MARGIN, type MinimapTurnMetadata, type ReplyBlock } from "./model";
import { experimentArm } from "../../../experiments/experiment";
import { Button } from "../../../ui/Button";
import {
  createSharedResizeBatchObserver,
  hasDeliveredInitialResize,
  hasResizeObserver,
} from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { sliceWhole, sliceWholeEnd } from "../../../ui/wholeChars";
import { type CoveredCandidates, useSeeThroughBlur } from "../../../ui/glass/seeThroughBlur";
import { hostGlassCover } from "../chatUnderGlass";
import { useSenderIdentity } from "../subagents/subsessions";
import { SenderIdentityLabel } from "../SenderIdentityLabel";
import { PromptMarksSession } from "./promptMarks";
import { timeLabel } from "./previewCardTime";
import { writeBoxScrollTop, writeScrollBy } from "../conversation/scrollController";

const GITHUB_PR_RE = /^https:\/\/github\.com\/([^/]+)\/([^/]+)\/pull\/(\d+)/;
const LONG_TOKEN_RE = /(\S{40,})/;
const PATH_OR_HEX_RE = /[/.\\]|^[a-f\d]+$/i;

const middleEllipsis = (value: string, max = 36) => {
  if (value.length <= max) return value;
  const side = Math.max(4, Math.floor((max - 1) / 2));
  return `${sliceWhole(value, side)}…${sliceWholeEnd(value, side)}`;
};

const linkLabel = (href: string) => {
  const match = GITHUB_PR_RE.exec(href);
  return match ? `${match[1]}/${match[2]}#${match[3]}` : href;
};

function sameReplyBlocks(a: readonly ReplyBlock[], b: readonly ReplyBlock[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const left = a[i]!;
    const right = b[i]!;
    if (left.kind !== right.kind || left.spans.length !== right.spans.length) return false;
    for (let j = 0; j < left.spans.length; j += 1) {
      const ls = left.spans[j]!;
      const rs = right.spans[j]!;
      if (ls.text !== rs.text || ls.code !== rs.code || ls.bold !== rs.bold) return false;
    }
  }
  return true;
}

// Only bounded preview spans pass here. Preserve both ends of hashes, paths and URLs; the full
// token stays available to hover and assistive technology instead of taking over the whole card.
const previewText = (value: string) => {
  if (value.length < 40) return value;
  return value.split(LONG_TOKEN_RE).map((token, index) =>
    index % 2 === 1 && PATH_OR_HEX_RE.test(token) ? (
      <span key={index}>
        <span aria-hidden="true">{middleEllipsis(token)}</span>
        <span className="acpmux-minimap__full-token">{token}</span>
      </span>
    ) : (
      token
    ),
  );
};

/// How far a key scrolls the transcript while focus is in it: a line, most of a page, or to an end.
function keyScroll(key: string, scroller: HTMLElement): number | undefined {
  const page = scroller.clientHeight * 0.875;
  if (key === "ArrowUp") return -40;
  if (key === "ArrowDown") return 40;
  if (key === "PageUp") return -page;
  if (key === "PageDown") return page;
  if (key === "Home") return -scroller.scrollTop;
  if (key === "End") return scroller.scrollHeight;
  return undefined;
}

/// A scrolling key on any card control scrolls the transcript, as when the card drew inside it.
/// The scroller gets a copy first, so its own key listeners run as for a key in
/// it (the scroll counts as the reader's, a jump in flight ends).
function forwardScrollKey(scroller: HTMLElement, event: React.KeyboardEvent): void {
  if (event.defaultPrevented || event.altKey || event.ctrlKey || event.metaKey) return;
  const by = keyScroll(event.key, scroller);
  if (by === undefined) return;
  event.preventDefault();
  scroller.dispatchEvent(new KeyboardEvent("keydown", { key: event.key, bubbles: false }));
  writeScrollBy(scroller, by, "keys");
}

/// What the card covers when it draws in the scroller's parent: the transcript scroller alone, never
/// the rail or a Find bar beside it. In a see-through Chromium page the card's backdrop blur draws
/// over the rows, not in their place, so they read sharp through its tint (Lawrence via Leo,
/// 2026-10-28: "popovers in general need glassier bg blur"); the scroller blurs its own rows under
/// the card instead (ui/glass/seeThroughBlur.ts). In place (no layer) the card is inside the
/// scroller and covers nothing.
const underCard: CoveredCandidates = (surface) =>
  surface.parentElement?.querySelectorAll(":scope > .acpmux-scroll") ?? [];

/// Whether the wheel over `target` scrolls the open card's reply itself: it is inside the reply, and
/// the reply has more to scroll that way. Otherwise the wheel goes on to the transcript.
function replyScrolls(target: EventTarget | null, deltaY: number): boolean {
  const reply = target instanceof Element ? target.closest<HTMLElement>(".acpmux-minimap__reply") : null;
  if (!reply || !reply.closest(".acpmux-minimap__card[data-open]")) return false;
  if (deltaY < 0) return reply.scrollTop > 0;
  return reply.scrollTop + reply.clientHeight < reply.scrollHeight - 1;
}

/// Whether the pointer is currently hovering `card` via CSS `:hover`.
function isCardHovered(card: HTMLElement): boolean {
  try {
    return card.matches(":hover");
  } catch {
    return false;
  }
}

/// Scrolls the card's `.acpmux-minimap__reply` when a vertical wheel lands elsewhere inside the
/// hovered preview card (title, metadata, padding). Wheels directly inside `.acpmux-minimap__reply`
/// scroll natively with `overscroll-behavior: contain`.
function scrollCardReply(card: HTMLElement, target: EventTarget | null, event: WheelEvent): void {
  if (event.ctrlKey || Math.abs(event.deltaY) <= Math.abs(event.deltaX)) return;
  if (target instanceof Element && target.closest(".acpmux-minimap__reply")) return;
  const reply = card.querySelector<HTMLElement>(".acpmux-minimap__reply");
  if (!reply || reply.scrollHeight <= reply.clientHeight) return;
  writeBoxScrollTop(reply, reply.scrollTop + wheelPixels(event, reply.clientHeight));
}

type PlacedContent = {
  failure: string | undefined;
  failed: boolean | undefined;
  prompt: string | undefined;
  from: string | undefined;
  reply: readonly ReplyBlock[];
  row: number | undefined;
};

type CachedOrigin = {
  x: number;
  y: number;
  layer: HTMLElement;
  base: HTMLElement;
  side: "left" | "right";
};

export type PreviewBookmark = { marked: boolean; toggle(): void };

export const PreviewCard = React.forwardRef<
  HTMLDivElement,
  {
    id: string;
    /// From the rail's origin (`.acpmux-minimap`), wherever the card draws.
    x: number;
    /// Where the card centers itself (from the rail's origin), kept inside `viewportHeight` with its
    /// own height (model.ts cardOffset). The card measures that height itself, so its owner holds no
    /// height state and a card that opens or changes renders once.
    center: number;
    viewportHeight: number;
    /// The transcript scroller: the card draws in its parent, outside its mask. Without one the card
    /// draws in place.
    scroller?: HTMLElement | null;
    /// The prompt's line; a reply's card has none.
    prompt?: string;
    /// The prompt is not loaded yet (a pending tick, model.ts `pendingTurns`): the card holds a blank
    /// line where its words go, and they fade in there when they arrive.
    pending?: boolean;
    /// The rail row the card is open on: the fade of arriving words is this row's, never replayed on
    /// the row the card moves to.
    row?: number;
    /// The prompt's sender, when another session sent it (model.ts `promptSender`): a line above it
    /// names them, so it never reads as the person's own words.
    from?: string;
    reply: readonly ReplyBlock[];
    /// More of the reply, for the card opened by the pointer moving into it (model.ts `replyMore`):
    /// asked for only then, so a sweep over the rail reads none of it.
    more?(): readonly ReplyBlock[];
    metadata?: MinimapTurnMetadata;
    /// The rail's unshifted left edge, for the same pane-edge clamp in both CSS translations.
    railLeft?: number;
    /// The rail's edge of the pane (railSide.ts). On the right, `x` counts in from the pane's right
    /// edge and the card opens to its left, so card.right == rail.left.
    side?: "left" | "right";
    bookmark?: PreviewBookmark;
    onPointerEnter?(): void;
    onPointerLeave(event: React.PointerEvent<HTMLDivElement>): void;
    onFocus?(): void;
    onBlur?(event: React.FocusEvent<HTMLDivElement>): void;
  }
>(function PreviewCard(
  {
    id,
    x,
    center,
    viewportHeight,
    scroller,
    prompt,
    pending = false,
    row,
    from,
    reply,
    more,
    metadata,
    railLeft = 0,
    side = "left",
    bookmark,
    onPointerEnter,
    onPointerLeave,
    onFocus,
    onBlur,
  },
  ref,
) {
  const t = useT();
  /// The reply's lines, at first and once the pointer moves into the card, and the card's widest, as
  /// the hover-card experiment's arm sets them (card.experiment.ts), read once per card.
  const [look] = useState(() => CARD_LOOK[experimentArm(threadMinimapCard)]);
  const layer = scroller?.parentElement;
  /// The words of a prompt that was pending under the open card arrived: they fade in (opacity only,
  /// threadMinimap.css `[data-arrived]`), in the place the blank line held. Set before paint.
  const [arrived, setArrived] = useState(false);
  const wasPending = useRef(pending);
  const wasRow = useRef(row);
  useLayoutEffect(() => {
    if (wasRow.current !== row) setArrived(false);
    else if (wasPending.current && !pending) setArrived(true);
    else if (pending) setArrived(false);
    wasPending.current = pending;
    wasRow.current = row;
  }, [pending, row]);
  const anchor = useRef<HTMLSpanElement>(null);
  const self = useRef<HTMLDivElement | null>(null);
  /// Where the card goes, as of the last render: read by `place`, which a commit or a resize runs.
  const at = useRef({ x, center, viewportHeight, layer, side });
  useLayoutEffect(() => {
    at.current = { x, center, viewportHeight, layer, side };
  });
  /// Where the card's row is: the rail's origin in the card's containing block (none without a
  /// layer). Reads only: the anchor and the layer, never the card's own size.
  ///
  /// Read once and kept (`originAt`) while nothing can move it. The rail's root is sticky at the
  /// top of the transcript scroller, its first child, so the transcript's own scroll leaves it where
  /// it is in the layer, and its shift (the `translate` here) is taken out. Only a resize of the
  /// layer, the scroller, the rail or the containing block, or a scroll of something holding the
  /// layer, moves it: those drop it (the effect below). Read on each place, it forced the streaming
  /// transcript's style and layout from the frame's callbacks or the task after its paint (49
  /// recalcs, 32 ms in a 1000-turn run under load).
  const originAt = useRef<CachedOrigin | null>(null);
  const origin = useCallback((node: HTMLElement) => {
    const into = at.current.layer;
    const from = anchor.current;
    if (!into || !from) return { x: 0, y: 0 };
    const kept = originAt.current;
    if (kept && kept.layer === into && kept.side === at.current.side) return kept;
    const offsetParent = node.offsetParent;
    const base = offsetParent instanceof HTMLElement ? offsetParent : into;
    const mark = from.getBoundingClientRect();
    const frame = base.getBoundingClientRect();
    const rail = from.parentElement;
    const inlineTranslate = rail?.style.translate;
    const shiftX = inlineTranslate
      ? Number.parseFloat(inlineTranslate) || 0
      : Number.parseFloat(from.ownerDocument.defaultView?.getComputedStyle(rail!).translate ?? "") || 0;
    const read: CachedOrigin = {
      x: mark.left - shiftX - frame.left - base.clientLeft + base.scrollLeft,
      y: mark.top - frame.top - base.clientTop + base.scrollTop,
      layer: into,
      base,
      side: at.current.side,
    };
    originAt.current = read;
    return read;
  }, []);
  /// The card's top as `move` last wrote it, and where an open card keeps its top (`open`): it grows
  /// down from where it was, under the pointer, never re-centering on its row, and moves up only as
  /// far as the view's foot makes it. A card for another row centers again.
  const lastTop = useRef(0);
  const lastCenter = useRef(center);
  const openTop = useRef<number | undefined>(undefined);
  /// Writes the card's transform: `from` (the rail's origin, `origin`) plus `x`, and its `height`
  /// centered on `center` inside the viewport. Writes only.
  const move = useCallback((node: HTMLElement, from: { x: number; y: number }, height: number) => {
    const { x: inset, center: middle, viewportHeight: room, layer: into, side: edge } = at.current;
    const held = openTop.current;
    const top =
      held === undefined
        ? cardOffset(middle, height, room)
        : Math.max(EDGE_MARGIN, Math.min(held, room - EDGE_MARGIN - height));
    lastTop.current = top;
    // On the left the card starts `inset` past the rail's origin (card.left == rail.right). On the
    // right the origin is the pane's right edge and the card ends `inset` in from it (card.right ==
    // rail.left): placed in the layer by its own width, or pinned to the right edge without one.
    const transform =
      edge === "left"
        ? `translate3d(${from.x + inset}px, ${from.y + top}px, 0)`
        : into
          ? `translate3d(${from.x - inset}px, ${from.y + top}px, 0) translateX(-100%)`
          : `translate3d(${-inset}px, ${top}px, 0)`;
    if (node.style.transform !== transform) node.style.transform = transform;
  }, []);
  /// The card's height as of its last place: a resize notification of that height (the observer's
  /// first) places nothing again.
  const placedHeight = useRef(-1);
  /// Puts the card beside its row. It writes the transform itself, before paint, with no state: a
  /// card that opens, follows the pointer to another row or grows renders once, and lays out once for
  /// the reads here (#28540: an origin and a height held in state took three commits and six forced
  /// layouts to open a card). Every read comes before the one write.
  ///
  /// The card's size is CSS's alone: a one-line title and the reply clamped to the arm's lines
  /// (threadMinimap.css), so nothing here measures the text. A sweep's row reads once (the rail's
  /// origin and the card's height, one layout) and writes the transform: the measuring passes the
  /// three-line prompt needed, which shared its lines with the reply, are gone (Leo, 2026-11-04:
  /// "hovering across the session rail gets a bit laggy ... it needs to get faster").
  ///
  /// The height is the card's resize notification's (`measured`), or the one last placed: a card
  /// whose content changes size is placed again by that notification, after layout and before paint.
  /// Only the card's first place reads it.
  const place = useCallback(
    (measured?: number) => {
      const node = self.current;
      if (!node) return;
      const from = origin(node);
      const height = measured ?? (placedHeight.current >= 0 ? placedHeight.current : node.offsetHeight);
      move(node, from, height);
      placedHeight.current = height;
    },
    [origin, move],
  );
  /// The pointer moved from the rail into the card: it opens to more of the reply (`more`), growing
  /// down from where it is (`openTop`). It closes again when the pointer leaves, and a card for another
  /// row starts closed.
  const [open, setOpen] = useState(false);
  /// Whether the pointer is currently inside the preview card (`onPointerEnter`..`onPointerLeave`).
  const pointerInCard = useRef(false);
  const [openRow, setOpenRow] = useState(row);
  if (openRow !== row) {
    setOpenRow(row);
    if (open) setOpen(false);
  }
  /// The content the card was last placed for: a card for another row centers again on its row.
  const placedFor = useRef<PlacedContent | null>(null);
  /// The one place a commit asked for, waiting: in the next frame's animation callbacks (before it
  /// paints) or right after it paints. 0 when none waits; a newer place or unmount clears it.
  const placeLater = useRef<{
    token: number;
    frame: number;
    timer: ReturnType<typeof setTimeout> | undefined;
    beforePaint: boolean;
  }>({
    token: 0,
    frame: 0,
    timer: undefined,
    beforePaint: false,
  });
  const cancelPlaceLater = useCallback(() => {
    const waiting = placeLater.current;
    if (waiting.frame !== 0) cancelAnimationFrame(waiting.frame);
    if (waiting.timer !== undefined) clearTimeout(waiting.timer);
    placeLater.current = { token: 0, frame: 0, timer: undefined, beforePaint: false };
  }, []);
  const placeTokens = useRef(0);
  const placeSoon = useCallback(
    (beforePaint: boolean) => {
      // With no frames to wait for (a DOM test's environment), the commit places it, as before.
      if (typeof requestAnimationFrame !== "function") {
        place();
        return;
      }
      const waiting = placeLater.current;
      if (waiting.token !== 0 && (waiting.beforePaint || !beforePaint)) return;
      cancelPlaceLater();
      const token = ++placeTokens.current;
      const run = () => {
        if (placeLater.current.token !== token) return;
        placeLater.current = { token: 0, frame: 0, timer: undefined, beforePaint: false };
        place();
      };
      placeLater.current = {
        token,
        beforePaint,
        timer: undefined,
        frame: requestAnimationFrame(
          beforePaint
            ? run
            : () => {
                if (placeLater.current.token !== token) return;
                placeLater.current.frame = 0;
                placeLater.current.timer = setTimeout(run, 0);
              },
        ),
      };
    },
    [place],
  );
  // After every commit on purpose: the rail can move under the card with any render. Only a card
  // that opens is placed in the commit. A rail click's transcript commits many times a frame (pages
  // arriving, rows mounting), and each moved the rail under the resting pointer, so the open card
  // showed another turn, and each placed it here: a forced layout of the freshly mounted transcript
  // per commit, the largest single cost of the click (40 to 145 ms of a 160 to 450 ms click). An open
  // card that shows another turn is placed once in the next frame, before it paints; one that shows
  // the same turn once right after the paint, when the read costs nothing.
  useLayoutEffect(() => {
    const node = self.current;
    if (!node) return;
    // Compare reply structurally without JSON.stringify allocation on every hover render.
    const prev = placedFor.current;
    const opening = prev === null;
    const sameRow = !opening && Object.is(prev.row, row);
    const sameContent =
      !opening &&
      Object.is(prev.failure, metadata?.failure) &&
      Object.is(prev.failed, metadata?.failed) &&
      Object.is(prev.prompt, prompt) &&
      Object.is(prev.from, from) &&
      sameRow &&
      sameReplyBlocks(prev.reply, reply);
    const centerMoved = !opening && lastCenter.current !== center;
    lastCenter.current = center;
    if (!open && centerMoved) openTop.current = undefined;
    if (!sameContent) {
      // Another row centers again; content arriving for the same row grows from its current top.
      placedFor.current = {
        failure: metadata?.failure,
        failed: metadata?.failed,
        prompt,
        from,
        reply,
        row,
      };
      openTop.current = sameRow && (open || !centerMoved) ? (openTop.current ?? lastTop.current) : undefined;
    }
    // Cached origins and known heights need no layout read. Move in this commit so a rapid sweep
    // keeps the preview card attached to its row instead of trailing a frame behind React.
    const cachedOrigin = !layer
      ? { x: 0, y: 0 }
      : originAt.current && originAt.current.layer === layer && originAt.current.side === side
        ? originAt.current
        : null;
    if (!opening && cachedOrigin && placedHeight.current >= 0) {
      cancelPlaceLater();
      move(node, cachedOrigin, placedHeight.current);
      return;
    }
    if (sameContent) {
      placeSoon(false);
      return;
    }
    if (!opening) {
      placeSoon(true);
      return;
    }
    cancelPlaceLater();
    place();
  });
  useLayoutEffect(() => cancelPlaceLater, []);
  // After the card is placed, so the blur's first measure finds it where it draws.
  // Over the composer, which takes no filter, it keeps the page's glass (data-glass-keeps-underlay):
  // on the App's glass alone the composer's text would read crisp through it.
  useSeeThroughBlur(self, !!layer, underCard, hostGlassCover);
  // Single consolidated ResizeObserver for the card's own height AND what moves the rail's origin
  // (`layer`, `scroller`, `rail`, containing `base`): avoids allocating two observers per card open
  // and reuses `originAt.current.base` so mount never reads `node.offsetParent` a second time right
  // after `move()` wrote `node.style.transform`.
  useLayoutEffect(() => {
    const node = self.current;
    if (!node || !hasResizeObserver(node)) return;
    const doc = (layer ?? node).ownerDocument;
    const rail = anchor.current?.parentElement;
    // Reuse the containing block already resolved during the placement layout effect above.
    const base = layer ? (originAt.current?.layer === layer ? originAt.current.base : layer) : null;
    const seen = new WeakSet<Element>();
    let pendingHidden = isPageHidden(doc);
    const observer = createSharedResizeBatchObserver((entries) => {
      if (isPageHidden(doc)) {
        for (const entry of entries) {
          if (entry.target !== node) seen.add(entry.target);
        }
        originAt.current = null;
        pendingHidden = true;
        return;
      }
      let originChanged = false;
      let nextHeight: number | undefined;
      for (const entry of entries) {
        if (entry.target === node) {
          const box = entry.borderBoxSize?.[0];
          nextHeight = box ? Math.round(box.blockSize) : node.offsetHeight;
          continue;
        }
        // Each layout-ancestor target's first notification is its observing, not a change.
        if (seen.has(entry.target)) originChanged = true;
        else seen.add(entry.target);
      }
      if (originChanged) {
        originAt.current = null;
        place(nextHeight);
      } else if (nextHeight !== undefined && nextHeight !== placedHeight.current) {
        place(nextHeight);
      }
    });
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (placeLater.current.token !== 0) {
          cancelPlaceLater();
          pendingHidden = true;
        }
        return;
      }
      if (!pendingHidden) return;
      pendingHidden = false;
      originAt.current = null;
      placedHeight.current = -1;
      place();
    }, doc);
    observer.observe(node);
    if (!layer || !scroller) {
      return () => {
        stopVisibility();
        observer.disconnect();
      };
    }
    for (const target of new Set([layer, scroller, rail, base])) {
      if (target instanceof Element && target !== node) {
        if (hasDeliveredInitialResize(target)) seen.add(target);
        observer.observe(target);
      }
    }
    const scrolled = (event: Event) => {
      const target = event.target;
      if (target === scroller) return;
      if (target === doc || (target instanceof Node && (target === base || target.contains(layer))))
        originAt.current = null;
    };
    const resized = () => {
      originAt.current = null;
      if (isPageHidden(doc)) pendingHidden = true;
    };
    doc.addEventListener("scroll", scrolled, { capture: true, passive: true });
    doc.defaultView?.addEventListener("resize", resized, { passive: true });
    return () => {
      stopVisibility();
      observer.disconnect();
      doc.removeEventListener("scroll", scrolled, { capture: true });
      doc.defaultView?.removeEventListener("resize", resized);
      originAt.current = null;
    };
  }, [layer, scroller, place, cancelPlaceLater]);
  const promptCard = prompt !== undefined && !pending;
  const canOpen = promptCard && reply.length > 0;
  const openCard = () => {
    if (!canOpen || open) return;
    // Grows down from where it is now: the title stays under the pointer.
    openTop.current = lastTop.current;
    setOpen(true);
  };
  const shown = open && more ? more() : reply;
  const own = useCallback(
    (node: HTMLDivElement | null) => {
      self.current = node;
      if (typeof ref === "function") ref(node);
      else if (ref) ref.current = node;
    },
    [ref],
  );
  const scrollKey = layer ? (event: React.KeyboardEvent) => forwardScrollKey(scroller!, event) : undefined;
  const { width: widest, lines, open: openLines } = look;
  const cardStyle: React.CSSProperties & Record<`--${string}`, string> = {
    "--acpmux-rail-left": `${railLeft}px`,
    "--acpmux-minimap-card-max": `${widest}px`,
    "--acpmux-minimap-reply-lines": String(lines),
    "--acpmux-minimap-reply-open-lines": String(openLines),
    ...(side === "right" && !layer ? { left: "auto", right: 0 } : {}),
  };
  const card = (
    <div
      ref={own}
      id={id}
      // One material (design/glass-system.md): the hover-card glass, on the App's popover glass in a
      // see-through pane (ui/glass/hostGlass.ts). It blurs what it covers itself (useSeeThroughBlur),
      // so it is no cover surface.
      className="acpmux-minimap__card ui-glass ui-glass-transient"
      data-host-glass="popover"
      data-prompt={prompt !== undefined ? "" : undefined}
      data-incoming={from !== undefined || undefined}
      data-pending={pending || undefined}
      data-arrived={arrived || undefined}
      data-open={(open && canOpen) || undefined}
      aria-busy={pending || undefined}
      // Its transform is `place`'s, written before paint; on the right with no layer it is pinned to
      // the right edge (left: auto; right: 0) and `place` counts `x` in from there.
      style={cardStyle}
      onPointerEnter={() => {
        pointerInCard.current = true;
        openCard();
        onPointerEnter?.();
      }}
      onPointerMove={() => {
        if (!pointerInCard.current) {
          pointerInCard.current = true;
          openCard();
        }
      }}
      onPointerLeave={(event) => {
        pointerInCard.current = false;
        setOpen(false);
        onPointerLeave(event);
      }}
      onWheel={
        layer
          ? (event) => {
              // Once the pointer is inside the hover preview card (or it is open), keep wheels
              // contained in the card rather than forwarding them to the transcript — forwarding
              // fires `hideOnReaderWheel` and closes the preview as soon as `.acpmux-minimap__reply`
              // hits its scroll end, fits without overflow, or the pointer sits on the header/padding.
              if (pointerInCard.current || open || isCardHovered(event.currentTarget)) {
                openCard();
                scrollCardReply(event.currentTarget, event.target, event.nativeEvent);
                return;
              }
              if (replyScrolls(event.target, event.deltaY)) return;
              forwardWheel(scroller!, event.nativeEvent);
            }
          : undefined
      }
      onFocus={onFocus}
      onBlur={onBlur}
    >
      {prompt !== undefined && from !== undefined && (
        <div className="acpmux-minimap__from">
          {/* One sender the turn records reads as its session (senderIdentity.ts); a run of several,
              or a sender no session list or id names, keeps "From <name>". */}
          {metadata?.sender && metadata.sender.name === from ? (
            <PreviewSender sender={metadata.sender} fallback={t("minimap.from", { name: from })} />
          ) : (
            t("minimap.from", { name: from })
          )}
        </div>
      )}
      {prompt !== undefined && (
        <div className="acpmux-minimap__title">
          {pending ? (
            <span className="acpmux-minimap__prompt" data-pending="" aria-hidden />
          ) : (
            <span className="acpmux-minimap__prompt">{prompt}</span>
          )}
          {bookmark && (
            <Button
              variant="ghost"
              size="sm"
              icon
              className="acpmux-minimap__bookmark"
              aria-pressed={bookmark.marked}
              aria-label={t(bookmark.marked ? "minimap.bookmarkRemove" : "minimap.bookmarkAdd")}
              title={t(bookmark.marked ? "minimap.bookmarkRemove" : "minimap.bookmarkAdd")}
              onClick={bookmark.toggle}
              onKeyDown={scrollKey}
            >
              <BookmarkIcon filled={bookmark.marked} />
            </Button>
          )}
        </div>
      )}
      {metadata && (
        <div className="acpmux-minimap__metadata" aria-label={t("minimap.label")}>
          <span className="acpmux-minimap__meta-token" data-meta="time">
            {timeLabel(metadata.at)}
          </span>
          {metadata.durationMs !== undefined && (
            <span className="acpmux-minimap__meta-token" data-meta="duration">
              {t("duration.s", { n: Math.max(0, Math.round(metadata.durationMs / 1000)) })}
            </span>
          )}
          {metadata.toolCount !== undefined && metadata.toolCount > 0 && (
            <span className="acpmux-minimap__meta-token" data-meta="tools">
              {metadata.toolCount === 1 ? t("toolRun.used.one") : t("toolRun.used.other", { n: metadata.toolCount })}
            </span>
          )}
          {metadata.fileCount !== undefined && (
            <span className="acpmux-minimap__meta-token" data-meta="files">
              {metadata.fileCount === 1
                ? t("toolRun.edited.one")
                : t("toolRun.edited.other", { n: metadata.fileCount })}
            </span>
          )}
          {metadata.links.map((href) => (
            <a
              key={href}
              className="acpmux-minimap__meta-link"
              data-meta="pr"
              href={href}
              rel="noreferrer"
              target="_blank"
              onKeyDown={scrollKey}
            >
              {middleEllipsis(linkLabel(href))}
            </a>
          ))}
        </div>
      )}
      {(metadata?.failure || metadata?.failed) && (
        <div className="acpmux-minimap__failure" data-failure="true">
          <Icon name="status.error" size={14} className="acpmux-minimap__failure-icon" />
          <span>{metadata.failure || t("turn.failed")}</span>
        </div>
      )}
      {reply.length > 0 && (
        <div className="acpmux-minimap__reply" data-only={prompt === undefined || undefined}>
          {shown.map((block, blockIndex) => (
            <p key={blockIndex} className={block.kind === "item" ? "acpmux-minimap__item" : undefined}>
              {block.spans.map((span, spanIndex) =>
                span.code ? (
                  <code key={spanIndex}>{previewText(span.text)}</code>
                ) : span.bold ? (
                  <strong key={spanIndex}>{previewText(span.text)}</strong>
                ) : (
                  <React.Fragment key={spanIndex}>{previewText(span.text)}</React.Fragment>
                ),
              )}
            </p>
          ))}
        </div>
      )}
    </div>
  );

  if (!layer) return card;
  return (
    <>
      <span
        ref={anchor}
        className="acpmux-minimap__anchor"
        style={side === "right" ? { left: "auto", right: 0 } : undefined}
        aria-hidden
      />
      {createPortal(card, layer)}
    </>
  );
});

function PreviewSender({ sender, fallback }: { sender: NonNullable<MinimapTurnMetadata["sender"]>; fallback: string }) {
  const identity = useSenderIdentity(sender, React.useContext(PromptMarksSession));
  return identity.known ? <SenderIdentityLabel identity={identity} /> : <>{fallback}</>;
}
