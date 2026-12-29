// The live preview card of computer use (B6, as the Codex app draws it): at the chat's top right, the
// app the agent drives as its own window and nothing around it (the frame's rounded corners are
// its own, with a soft shadow that follows them). The app's name is for screen readers only (the
// card's label). It floats over the chat and never moves or narrows it (computerUsePreview.ts).
// When the session ends, the window dims under the app's icon with a green check on the icon's
// corner; the page hides a done card by itself after a moment (computerUsePreview.ts
// COMPUTER_USE_PREVIEW_DONE_LINGER_MS), with the card's exit.
// A click enlarges the card over the chat's top right (as the Codex app enlarges its preview) and a
// second click shrinks it back; the close button (always shown, on the window's top left corner)
// hides the card for that run (the session's next run shows it again). A new session's card starts small. The host owns the card; a close hides it here at
// once, before the host's next push. It eases in, and when it goes it plays a short exit first
// (cardMotion.ts); a new frame shows once it has decoded, so the stream never blanks.
// The person drags it anywhere inside the pane (a press that moves less than
// COMPUTER_USE_PREVIEW_DRAG_SLOP is still the click that enlarges it); it stays inside the pane at any
// size, and the daemon remembers where it was for the session (computerUsePreview.ts). The button on the
// window's top right corner makes it fill the pane and back (Leo, 2026-10-29: "And why can't I full
// screen this picture?"). Closed, it is dismissed for that run (the next run shows it) with nothing left in its place. Small, its width is a share of the
// pane's (computerUsePreview.ts computerUsePreviewWidth); enlarged, a larger share of the pane. Moving and
// full size are behind `useComputerUsePreviewControls`: off, the card is the top right card a click
// enlarges and the close button hides.
// With Session Info open, the card sits directly under it (session-info/underSessionInfo.ts) and keeps
// its own room there.
// While it runs, the agent's cursor shows where the helper draws it on screen (the window stream
// has no cursor of its own): the helper's own cursor, drawn the same (cursorArt.tsx) and at the
// window's scale, gliding as it does, with a ripple on each click. The person's pointer over the
// same window shows as a second telepointer (PersonPointerArt): a neutral arrow labelled "You",
// hidden while it is outside the window and dimmed once it stays still. Both are metadata from the
// host, drawn over the frame; neither is in the frame's pixels.
import { memo, useEffect, useRef, useState, type CSSProperties, type PointerEvent } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useT } from "../i18n";
import { Check, Close, Expand } from "../conversation/icons";
import { useUnderSessionInfoRoom } from "../session-info/underSessionInfo";
import { useLeavingCard, useLoadedFrame } from "./cardMotion";
import { AgentCursorArt, PersonPointerArt } from "./cursorArt";
import { cursorStyle, personPointerStyle } from "./cursorArtModel";
import { usePaneView } from "../paneViewStore";
import {
  closeComputerUsePreview,
  computerUsePreviewTitle,
  type ComputerUsePreview,
  COMPUTER_USE_PREVIEW_DRAG_SLOP,
  COMPUTER_USE_PREVIEW_MIN_WIDTH,
  computerUsePreviewDocked,
  computerUsePreviewPlace,
  computerUsePreviewWidth,
  dragFraction,
  moveComputerUsePreview,
  resizePreviewBox,
  useComputerUsePreviewControls,
  useComputerUsePreviewMoves,
  type ComputerUsePreviewMove,
  type ComputerUsePreviewResizeEdge,
} from "./computerUsePreview";
import "./computerUsePreview.css";

/// A press on the card: where it started, and the place it started from.
type Press = {
  id: number;
  x: number;
  y: number;
  from: { x: number; y: number };
  room: { w: number; h: number };
  moved: boolean;
};

/// A drag on one of the card's resize handles.
type ResizePress = {
  edge: ComputerUsePreviewResizeEdge;
  id: number;
  x: number;
  y: number;
  start: { left: number; top: number; width: number; height: number };
  pane: { width: number; height: number; top: number; margin: number };
};

const RESIZE_EDGES: readonly ComputerUsePreviewResizeEdge[] = ["n", "s", "e", "w", "nw", "ne", "sw", "se"];

function ComputerUsePreviewCardView({
  preview,
  onClose,
  onMove,
}: {
  preview: ComputerUsePreview | null;
  onClose(session: string): void;
  /// The person moved or resized the card (the host remembers it).
  onMove?(session: string, move: ComputerUsePreviewMove): void;
}) {
  const t = useT();
  const view = usePaneView();
  const [card, setCard] = useState<HTMLDivElement | null>(null);
  // The place while a drag runs (fractions): drawn at once, sent to the host when the drag ends.
  const [dragging, setDragging] = useState<{ x: number; y: number } | null>(null);
  // Pointer events can arrive before React commits the state update from the preceding move. Keep
  // the latest place in a ref so a fast release still sends the position the person saw.
  const draggingRef = useRef<{ x: number; y: number } | null>(null);
  const press = useRef<Press | null>(null);
  // The place and width while a manual edge/corner resize runs.
  const [resizing, setResizing] = useState<{ x: number; y: number; width: number } | null>(null);
  const resizingRef = useRef<{ x: number; y: number; width: number } | null>(null);
  const resizePress = useRef<ResizePress | null>(null);
  // The frame's natural aspect ratio (height / width), used to keep vertical clamping distortion-free.
  const [aspect, setAspect] = useState(0.625);
  // A drag just ended: the click it fires is the drag's, not a plain click.
  const dragged = useRef(false);
  const { card: left, leaving } = useLeavingCard(preview, card);
  const shown = useComputerUsePreviewMoves(left);
  const movable = useComputerUsePreviewControls();
  const frame = useLoadedFrame(shown?.frame);
  useUnderSessionInfoRoom(card);
  const stopInteractionVisibility = useRef<(() => void) | null>(null);
  const stopInteractionWatch = () => {
    stopInteractionVisibility.current?.();
    stopInteractionVisibility.current = null;
  };
  const cancelInteraction = () => {
    stopInteractionWatch();
    press.current = null;
    draggingRef.current = null;
    setDragging(null);
    resizePress.current = null;
    resizingRef.current = null;
    setResizing(null);
  };
  const hasShown = shown !== null;
  useEffect(() => {
    if (!hasShown) {
      stopInteractionVisibility.current?.();
      stopInteractionVisibility.current = null;
      press.current = null;
      draggingRef.current = null;
      resizePress.current = null;
      resizingRef.current = null;
    }
    return () => {
      stopInteractionVisibility.current?.();
      stopInteractionVisibility.current = null;
    };
  }, [hasShown]);
  if (!shown) return null;
  const session = shown.session;
  const place = computerUsePreviewPlace(shown);
  const customWidth = resizing?.width ?? place.width;
  const resized = customWidth !== undefined;
  // Never take over the whole pane: "full" from an older daemon renders as the enlarged floating card.
  const large = place.size === "large" || place.size === "full";
  const expanded = large && !resized;
  const docked = computerUsePreviewDocked(shown, movable) && !dragging && !resizing;
  const at = resizing ?? dragging ?? place;
  const move = (change: ComputerUsePreviewMove) => {
    moveComputerUsePreview(session, change, view);
    // Only send keys the native host bridge accepts (x, y, size); manual width lives in the page store.
    const hostMove: ComputerUsePreviewMove = {};
    if (change.x !== undefined) hostMove.x = change.x;
    if (change.y !== undefined) hostMove.y = change.y;
    if (change.size !== undefined) hostMove.size = change.size;
    if (Object.keys(hostMove).length > 0) onMove?.(session, hostMove);
  };
  // The app's name is in the label only; with no name and no window title, the label names none
  // (never "Unknown app").
  const title = computerUsePreviewTitle(shown);
  // The agent's cursor: the host's pointer (with its click and window width), else its telepointer
  // when that is all a host sends (no click to play then).
  const agentTele = shown.telepointers?.agent;
  const agent = shown.pointer ?? (agentTele?.visible ? { x: agentTele.x, y: agentTele.y, click: 0 } : undefined);
  const person = shown.telepointers?.person;
  const frameStyle = {
    ...(agent ? cursorStyle(agent) : {}),
    ...(person ? personPointerStyle(person) : {}),
  } as CSSProperties;
  const label = title
    ? t(shown.done ? "computerUse.preview.doneLabel" : "computerUse.preview.runningLabel", { app: title })
    : t(shown.done ? "computerUse.preview.doneLabelNoApp" : "computerUse.preview.runningLabelNoApp");
  const cardStyle: Record<string, string | number> = {};
  if (!docked) {
    cardStyle["--cu-x"] = at.x;
    cardStyle["--cu-y"] = at.y;
  }
  if (customWidth !== undefined) {
    cardStyle["--cu-width"] = `${customWidth}px`;
    cardStyle["--cu-aspect"] = aspect;
  }
  const placeStyle = Object.keys(cardStyle).length > 0 ? (cardStyle as CSSProperties) : undefined;
  const restingWidth = computerUsePreviewWidth(typeof window === "undefined" ? 900 : window.innerWidth);
  const toggleEnlarged = large || (customWidth !== undefined && customWidth > restingWidth + 8);
  // A press on the card body moves it; moving or clicking the body never resizes it when controls are on.
  const onPointerDown = (event: PointerEvent<HTMLButtonElement>) => {
    if (!movable || event.button !== 0 || !card || isPageHidden(card.ownerDocument)) return;
    const pane = card.offsetParent?.getBoundingClientRect();
    const box = card.getBoundingClientRect();
    if (!pane) return;
    // The room the card moves in: the pane less the card and the margins it keeps (computerUsePreview.css).
    press.current = {
      id: event.pointerId,
      x: event.clientX,
      y: event.clientY,
      from: { x: place.x, y: place.y },
      room: {
        w: pane.width - box.width - 2 * PANE_MARGIN,
        h: pane.height - box.height - headerTop(card) - PANE_MARGIN,
      },
      moved: false,
    };
    draggingRef.current = null;
    stopInteractionWatch();
    stopInteractionVisibility.current = onPageVisibilityChange((hidden) => {
      if (hidden) cancelInteraction();
    }, card.ownerDocument);
    event.currentTarget.setPointerCapture?.(event.pointerId);
  };
  const onPointerMove = (event: PointerEvent<HTMLButtonElement>) => {
    const start = press.current;
    if (!start || start.id !== event.pointerId) return;
    if (isPageHidden(card?.ownerDocument)) {
      cancelInteraction();
      return;
    }
    const dx = event.clientX - start.x;
    const dy = event.clientY - start.y;
    if (!start.moved && Math.hypot(dx, dy) < COMPUTER_USE_PREVIEW_DRAG_SLOP) return;
    start.moved = true;
    const next = { x: dragFraction(start.from.x, dx, start.room.w), y: dragFraction(start.from.y, dy, start.room.h) };
    draggingRef.current = next;
    setDragging(next);
  };
  const onPointerUp = (event: PointerEvent<HTMLButtonElement>) => {
    const start = press.current;
    if (!start || start.id !== event.pointerId) return;
    stopInteractionWatch();
    press.current = null;
    dragged.current = start.moved;
    const next = draggingRef.current;
    draggingRef.current = null;
    if (!start.moved || !next) return;
    move({ x: next.x, y: next.y });
    setDragging(null);
  };
  // Edge and corner handles let the person freely resize the card while keeping the opposite edge anchored.
  const onResizeDown = (edge: ComputerUsePreviewResizeEdge) => (event: PointerEvent<HTMLDivElement>) => {
    if (!movable || event.button !== 0 || !card || isPageHidden(card.ownerDocument)) return;
    event.stopPropagation();
    const pane = card.offsetParent?.getBoundingClientRect();
    const box = card.getBoundingClientRect();
    if (!pane || box.width <= 0 || box.height <= 0) return;
    resizePress.current = {
      edge,
      id: event.pointerId,
      x: event.clientX,
      y: event.clientY,
      start: {
        left: box.left - pane.left,
        top: box.top - pane.top,
        width: box.width,
        height: box.height,
      },
      pane: {
        width: pane.width,
        height: pane.height,
        top: headerTop(card),
        margin: PANE_MARGIN,
      },
    };
    resizingRef.current = null;
    stopInteractionWatch();
    stopInteractionVisibility.current = onPageVisibilityChange((hidden) => {
      if (hidden) cancelInteraction();
    }, card.ownerDocument);
    event.currentTarget.setPointerCapture?.(event.pointerId);
  };
  const onResizeMove = (event: PointerEvent<HTMLDivElement>) => {
    const start = resizePress.current;
    if (!start || start.id !== event.pointerId) return;
    event.stopPropagation();
    if (isPageHidden(card?.ownerDocument)) {
      cancelInteraction();
      return;
    }
    const next = resizePreviewBox({
      edge: start.edge,
      dx: event.clientX - start.x,
      dy: event.clientY - start.y,
      start: start.start,
      pane: start.pane,
      minWidth: COMPUTER_USE_PREVIEW_MIN_WIDTH,
    });
    resizingRef.current = next;
    setResizing(next);
  };
  const onResizeUp = (event: PointerEvent<HTMLDivElement>) => {
    const start = resizePress.current;
    if (!start || start.id !== event.pointerId) return;
    event.stopPropagation();
    stopInteractionWatch();
    resizePress.current = null;
    const next = resizingRef.current;
    resizingRef.current = null;
    setResizing(null);
    if (!next) return;
    move({ x: next.x, y: next.y, width: next.width });
  };
  const onResizeCancel = () => {
    stopInteractionWatch();
    resizePress.current = null;
    resizingRef.current = null;
    setResizing(null);
  };
  return (
    <div
      ref={setCard}
      className="acpmux-cu-preview"
      data-done={shown.done ? "" : undefined}
      data-expanded={expanded ? "" : undefined}
      data-resized={resized ? "" : undefined}
      data-placed={docked ? undefined : ""}
      data-movable={movable ? "" : undefined}
      data-dragging={dragging ? "" : undefined}
      data-resizing={resizing ? "" : undefined}
      data-leaving={leaving ? "" : undefined}
      inert={leaving || undefined}
      style={placeStyle}
    >
      <button
        type="button"
        className="acpmux-cu-preview__open"
        aria-label={label}
        aria-expanded={toggleEnlarged}
        onPointerDown={onPointerDown}
        onPointerMove={onPointerMove}
        onPointerUp={onPointerUp}
        onPointerCancel={() => {
          stopInteractionWatch();
          press.current = null;
          draggingRef.current = null;
          setDragging(null);
        }}
        onClick={() => {
          if (dragged.current) {
            dragged.current = false;
            return;
          }
          // When drag/resize controls are on, clicking the preview body never resizes it unexpectedly.
          if (movable) return;
          move({ size: large ? "small" : "large", width: null });
        }}
      >
        <span className="acpmux-cu-preview__frame" style={agent || person ? frameStyle : undefined}>
          <img
            src={frame}
            alt=""
            draggable={false}
            onLoad={(event) => {
              const { naturalWidth, naturalHeight } = event.currentTarget;
              if (naturalWidth > 0 && naturalHeight > 0) setAspect(naturalHeight / naturalWidth);
            }}
          />
          {person && <PersonPointerArt pointer={person} label={t("computerUse.preview.you")} />}
          {agent && (
            <>
              {shown.pointer && (
                <span key={shown.pointer.click} className="acpmux-cu-preview__ripple" aria-hidden="true" />
              )}
              <AgentCursorArt />
            </>
          )}
          {shown.done && (
            <span className="acpmux-cu-preview__badge" aria-hidden="true">
              <span className="acpmux-cu-preview__mark" data-icon={shown.icon ? "" : undefined}>
                {shown.icon && <img src={shown.icon} alt="" draggable={false} />}
                <span className="acpmux-cu-preview__check">
                  <Check size={shown.icon ? 10 : 12} />
                </span>
              </span>
            </span>
          )}
        </span>
      </button>
      {movable &&
        RESIZE_EDGES.map((edge) => (
          <div
            key={edge}
            className="acpmux-cu-preview__resize"
            data-resize={edge}
            aria-hidden="true"
            onPointerDown={onResizeDown(edge)}
            onPointerMove={onResizeMove}
            onPointerUp={onResizeUp}
            onPointerCancel={onResizeCancel}
          />
        ))}
      <button
        type="button"
        className="acpmux-cu-preview__close"
        aria-label={t("computerUse.preview.close")}
        onClick={() => {
          closeComputerUsePreview(session, view);
          onClose(session);
        }}
      >
        <Close size={12} />
      </button>
      {movable && (
        <button
          type="button"
          className="acpmux-cu-preview__full"
          aria-label={t(toggleEnlarged ? "computerUse.preview.exitFullSize" : "computerUse.preview.fullSize")}
          aria-pressed={toggleEnlarged}
          onClick={() => move({ size: toggleEnlarged ? "small" : "large", width: null })}
        >
          <Expand size={12} />
        </button>
      )}
    </div>
  );
}

/// The margin the card keeps from the pane's sides and bottom (computerUsePreview.css, --ds-space-3).
const PANE_MARGIN = 12;

/// The card's top bound in the pane: under the chat's header (computerUsePreview.css).
function headerTop(card: HTMLElement): number {
  const header = Number.parseFloat(getComputedStyle(card).getPropertyValue("--acpmux-header-height"));
  return (Number.isFinite(header) ? header : 44) + 8;
}

/// Drawn again only when its props change: the pane renders on every streamed token and hands it
/// stable callbacks (pane/paneHeld.ts), so a token draws none of it.
export const ComputerUsePreviewCard = memo(ComputerUsePreviewCardView);
