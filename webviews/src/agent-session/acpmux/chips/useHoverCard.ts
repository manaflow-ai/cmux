// A hover card's open and close (ui/hoverIntent.ts): it opens after the card dwell on hover, at
// once on keyboard focus, and closes after a short grace unless the pointer or the keyboard focus
// moved into the card, or a menu the card opened (Open in) is still open. Every link's card shares
// it (LinkHoverCard.tsx): reply links, pull request chips and the pull request bars. A wheel or
// touchpad scroll puts the card away at once, and a link sliding under a still pointer opens
// nothing until the pointer moves on it (ui/scrollHover.ts).
import { useCallback, useEffect, useRef, useState, type FocusEvent, type PointerEvent } from "react";
import { HOVER_INTENT, HoverBridge, LINK_CARD_DWELL, type Point } from "../../../ui/hoverIntent";
import {
  movedFrom,
  onWheel,
  pointerPlace,
  slidUnderStillPointer,
  trackPointerRest,
  type PointerPlace,
} from "../../../ui/scrollHover";
import { focusRingShown } from "../../../ui/focusModality";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

export type HoverCard = ReturnType<typeof useHoverCard>;

let nextBridgeId = 0;
type Rect = { left: number; top: number; right: number; bottom: number };
type PointerBridgeListener = (point: Point) => void;
const activePointerBridges = new Set<PointerBridgeListener>();
let removePointerBridgeListener: (() => void) | undefined;

function watchPointerBridge(listener: PointerBridgeListener): () => void {
  activePointerBridges.add(listener);
  if (!removePointerBridgeListener && typeof document !== "undefined") {
    const onMove = (event: globalThis.PointerEvent) => {
      if (isPageHidden(document)) return;
      const point = { x: event.clientX, y: event.clientY };
      for (const active of activePointerBridges) active(point);
    };
    document.addEventListener("pointermove", onMove, { capture: true, passive: true });
    removePointerBridgeListener = () => {
      document.removeEventListener("pointermove", onMove, true);
      removePointerBridgeListener = undefined;
    };
  }
  return () => {
    activePointerBridges.delete(listener);
    if (activePointerBridges.size === 0) removePointerBridgeListener?.();
  };
}

/// While a card is open, what ends it with no pointer event on its trigger or card: a pointer that
/// leaves the page (onto the window's native sidebar or tab row) or a window that loses focus sends
/// no leave at all (Lucas, 2026-11-11: an image's card stayed on screen with the pointer no longer on
/// it). A scroll puts it away through `onWheel` (ui/scrollHover.ts).
function watchCardEnd(card: () => HTMLElement | null, end: () => void, onHide: () => void = end): () => void {
  if (typeof document === "undefined") return () => {};
  const view = document.defaultView;
  // A card the keyboard is in stays when the pointer leaves: its focused control is still the
  // reader's target. A window that loses focus ends it either way.
  const onOut = (event: globalThis.PointerEvent) => {
    if (event.relatedTarget !== null || card()?.contains(document.activeElement)) return;
    end();
  };
  const stopVisibility =
    typeof document.addEventListener === "function"
      ? onPageVisibilityChange((hidden) => {
          if (hidden) onHide();
        }, document)
      : undefined;
  document.addEventListener("pointerout", onOut, true);
  view?.addEventListener("blur", end);
  return () => {
    stopVisibility?.();
    document.removeEventListener("pointerout", onOut, true);
    view?.removeEventListener("blur", end);
  };
}

/// Every link's card (LinkHoverCard.tsx, a cmux link's card): one hover path, which waits the link
/// card dwell (`LINK_CARD_DWELL`, the tooltip delay) instead of the rows' Chrome delay.
export function useLinkHoverCard() {
  return useHoverCard(LINK_CARD_DWELL);
}

/// `dwell`: the pointer rest before it opens (the hover-card dwell; an icon-only control whose
/// card replaces its tooltip waits the tooltip delay).
export function useHoverCard(dwell: number = HOVER_INTENT.cardDwell, initialOpen = false) {
  const [open, setOpen] = useState(initialOpen);
  /// The card's Open in menu is open: the card stays until it closes.
  const menuOpen = useRef(false);
  const trigger = useRef<HTMLElement | null>(null);
  /// What to start when the pointer first arrives on the trigger, before the dwell: the card's own
  /// data (a pull request card's read, LinkHoverCard.tsx), so it opens filled. Focus opens the card
  /// at once, and the card asks for itself then.
  const intent = useRef<(() => void) | undefined>(undefined);
  const unwatch = useRef<(() => void) | undefined>(undefined);
  const [bridgeId] = useState(allocateBridgeId);
  const bridge = useRef<HoverBridge | null>(null);
  /// The pointer is on the trigger, from pointer enter to leave.
  const onTrigger = useRef(false);
  /// The trigger came under a still pointer (a scroll, a layout change), or a scroll put its card
  /// away with the pointer on it: the card waits for the pointer to move from this place.
  const parked = useRef<PointerPlace | null>(null);
  /// Ends the open card's page-leave and blur watch (`watchCardEnd`).
  const unwatchEnd = useRef<(() => void) | undefined>(undefined);
  /// Ends the active wheel subscription (`onWheel`); only subscribed while on-trigger or open so
  /// idle list rows register zero wheel listeners.
  const unwatchWheel = useRef<(() => void) | undefined>(undefined);
  const stopEndWatch = () => {
    unwatchEnd.current?.();
    unwatchEnd.current = undefined;
  };
  const stopWheelWatch = () => {
    unwatchWheel.current?.();
    unwatchWheel.current = undefined;
  };

  const point = (event: PointerEvent<HTMLElement>): Point => ({ x: event.clientX, y: event.clientY });
  const rect = (element: Element | null): Rect | undefined => {
    if (!element) return undefined;
    const box = element.getBoundingClientRect();
    return { left: box.left, top: box.top, right: box.right, bottom: box.bottom };
  };
  const cardElement = () =>
    typeof document === "undefined"
      ? null
      : (document
          .querySelector<HTMLElement>(`[data-cmux-hover-bridge="${bridgeId}"]`)
          ?.closest<HTMLElement>(".ui-tooltip") ?? null);
  const refresh = () => bridge.current?.update({ trigger: rect(trigger.current), card: rect(cardElement()) });
  const watch = () => {
    if (unwatch.current) return;
    const stopBridge = watchPointerBridge((point) => {
      refresh();
      bridge.current?.move(point);
    });
    const stopVis =
      typeof document !== "undefined" && typeof document.addEventListener === "function"
        ? onPageVisibilityChange((hidden) => {
            if (hidden) dismissNow();
          }, document)
        : undefined;
    unwatch.current = () => {
      stopVis?.();
      stopBridge();
    };
  };
  const stopWatching = () => {
    unwatch.current?.();
    unwatch.current = undefined;
  };
  // A wheel or touchpad scroll, momentum included, puts the card (or its pending dwell) away at
  // once; one inside the card itself keeps it. With the pointer still on the trigger, the card waits
  // for the pointer to move again.
  const watchWheel = () => {
    if (unwatchWheel.current) return;
    unwatchWheel.current = onWheel((target) => {
      const state = bridge.current;
      if (!state || menuOpen.current || !(state.open || onTrigger.current)) return;
      if (target instanceof Node && cardElement()?.contains(target)) return;
      if (onTrigger.current && !parked.current) parked.current = pointerPlace() ?? { x: NaN, y: NaN };
      stopWatching();
      stopEndWatch();
      stopWheelWatch();
      state.stop();
      setOpen(false);
    });
  };
  /// Closes the card now, however it opened; the next hover or focus opens it again.
  function dismissNow() {
    menuOpen.current = false;
    onTrigger.current = false;
    parked.current = null;
    stopWatching();
    stopEndWatch();
    stopWheelWatch();
    bridge.current?.stop();
    setOpen(false);
  }
  /// Lazily creates the `HoverBridge` on first hover or focus so idle list rows allocate none.
  const ensureBridge = () => {
    if (!bridge.current) {
      bridge.current = new HoverBridge({
        dwell,
        grace: HOVER_INTENT.cardGrace,
        open: () => {
          setOpen(true);
          watchWheel();
          // A card whose Open in menu is open stays, as it does for the pointer.
          if (!unwatchEnd.current) {
            unwatchEnd.current = watchCardEnd(
              cardElement,
              () => {
                if (!menuOpen.current) dismissNow();
              },
              dismissNow,
            );
          }
        },
        close: () => {
          stopWatching();
          if (!menuOpen.current) {
            stopEndWatch();
            if (!onTrigger.current) stopWheelWatch();
            setOpen(false);
          }
        },
      });
    }
    return bridge.current;
  };
  const move = (event: PointerEvent<HTMLElement>) => {
    if (isPageHidden(event.currentTarget.ownerDocument)) return;
    const still = parked.current;
    if (still) {
      if (!movedFrom(still, event)) return;
      // The pointer itself moved on the trigger: the normal dwell starts here. Not through `enter`:
      // the document's capture listener has already put this move's place in `last`, so the slide
      // check would read it as still and park it again on every move (review of #40035, F1).
      parked.current = null;
      start("trigger", event);
      return;
    }
    refresh();
    bridge.current?.move(point(event));
  };
  const enter = (region: "trigger" | "card", event: PointerEvent<HTMLElement>, immediate = false) => {
    if (isPageHidden(event.currentTarget.ownerDocument)) return;
    if (region === "trigger") {
      trigger.current = event.currentTarget;
      onTrigger.current = true;
      if (!immediate && slidUnderStillPointer(event)) {
        parked.current = { x: event.clientX, y: event.clientY };
        return;
      }
    }
    start(region, event, immediate);
  };
  /// Hover intent on `region`, past the slide check: the trigger's data starts, and the dwell.
  const start = (region: "trigger" | "card", event: PointerEvent<HTMLElement>, immediate = false) => {
    if (isPageHidden(event.currentTarget.ownerDocument)) return;
    if (region === "trigger") {
      trigger.current = event.currentTarget;
      onTrigger.current = true;
      parked.current = null;
      intent.current?.();
    }
    const active = ensureBridge();
    watchWheel();
    watch();
    refresh();
    active.enter(
      region,
      region === "trigger" ? rect(event.currentTarget) : rect(cardElement()),
      point(event),
      immediate,
    );
  };
  const startHover = (element: HTMLElement, at: Point) => {
    if (isPageHidden(element.ownerDocument)) return;
    trigger.current = element;
    onTrigger.current = true;
    parked.current = null;
    intent.current?.();
    const active = ensureBridge();
    watchWheel();
    watch();
    refresh();
    active.enter("trigger", rect(element), at, false);
  };
  const startFocus = (element: HTMLElement) => {
    if (isPageHidden(element.ownerDocument)) return;
    trigger.current = element;
    const active = ensureBridge();
    watchWheel();
    watch();
    refresh();
    active.enter("trigger", rect(element), undefined, true);
  };
  const leave = (region: "trigger" | "card", event?: PointerEvent<HTMLElement>) => {
    if (region === "trigger" && event) {
      onTrigger.current = false;
      parked.current = null;
    }
    refresh();
    bridge.current?.leave(
      region,
      region === "trigger" ? rect(event?.currentTarget ?? trigger.current) : rect(cardElement()),
      event ? point(event) : undefined,
    );
    if (!bridge.current?.open && region === "trigger") {
      stopWatching();
      stopWheelWatch();
    }
  };

  // The portal gap has no React owner. One shared document listener fans pointer moves to active
  // bridges; each bridge's one timer owns the delayed close/stop condition.
  useEffect(() => {
    trackPointerRest();
    return () => {
      stopWatching();
      stopEndWatch();
      stopWheelWatch();
      bridge.current?.stop();
    };
  }, []);

  // Stable across renders, so a caller's Escape listener can depend on it.
  const dismiss = useCallback(() => dismissNow(), []);

  return {
    open,
    /// For the element the card describes.
    trigger: {
      onPointerEnter: (event: PointerEvent<HTMLElement>) => enter("trigger", event),
      onPointerMove: move,
      onPointerLeave: (event: PointerEvent<HTMLElement>) => leave("trigger", event),
      onFocus: (event: FocusEvent<HTMLElement>) => startFocus(event.currentTarget),
      onBlur: () => leave("trigger"),
    },
    /// For the card's content: the pointer or the keyboard focus inside keeps the card open.
    card: {
      "data-cmux-hover-bridge": bridgeId,
      onPointerEnter: (event: PointerEvent<HTMLElement>) => enter("card", event),
      onPointerMove: move,
      onPointerLeave: (event: PointerEvent<HTMLElement>) => leave("card", event),
      onFocusCapture: (event: FocusEvent<HTMLElement>) => {
        if (isPageHidden(event.currentTarget.ownerDocument)) return;
        // Keyboard focus keeps the card. A pointer pick in Open in puts focus back on its trigger
        // with no ring (Menu's focusAfterClose); that alone doesn't pin the card once the pointer
        // has left it.
        if (!focusRingShown(event.target as Element) && !event.currentTarget.matches(":hover")) return;
        const active = ensureBridge();
        watchWheel();
        watch();
        refresh();
        active.enter("card", rect(cardElement()), undefined, true);
      },
      onBlurCapture: () => leave("card"),
    },
    /// Closes the card now (Escape), however it opened; the next hover or focus opens it again.
    dismiss,
    /// Programmatic entry for a lazily activated trigger whose first pointerenter/focus mounted this hook.
    startHover,
    startFocus,
    /// Set by the card's content: called on hover intent, before the card opens.
    intent,
    /// The card's Open in menu opened or closed.
    menuChanged: (next: boolean) => {
      menuOpen.current = next;
      if (next) ensureBridge().hold();
      else bridge.current?.release();
    },
  };
}

function allocateBridgeId(): number {
  return ++nextBridgeId;
}
