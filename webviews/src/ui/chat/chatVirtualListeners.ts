// Viewport event bindings for ChatVirtualStore (scroll, wheel, pointer hold quiet window).

const POINTER_HOLD_QUIET_MS = 1_000;

export type ViewportListenerCallbacks = {
  onScroll: () => void;
  onWheelUp: (event: WheelEvent) => void;
  onWheelDown: () => void;
  onPointerHoldChange: (active: boolean) => void;
};

export function attachViewportListeners(node: HTMLDivElement, callbacks: ViewportListenerCallbacks): () => void {
  let pendingRafCheck: number | undefined;
  let pointerDown = false;
  let pointerHoldActive = false;
  let pointerHoldTimer: ReturnType<typeof setTimeout> | undefined;

  const clearPointerHoldTimer = () => {
    if (pointerHoldTimer !== undefined) {
      clearTimeout(pointerHoldTimer);
      pointerHoldTimer = undefined;
    }
  };

  const onScroll = () => {
    callbacks.onScroll();
    if (typeof requestAnimationFrame !== "function") return;
    if (pendingRafCheck !== undefined && typeof cancelAnimationFrame === "function") {
      cancelAnimationFrame(pendingRafCheck);
    }
    pendingRafCheck = requestAnimationFrame(() => {
      pendingRafCheck = undefined;
      callbacks.onScroll();
    });
  };

  const onWheel = (event: WheelEvent) => {
    if (event.deltaY < 0) {
      callbacks.onWheelUp(event);
    } else if (event.deltaY > 0) {
      callbacks.onWheelDown();
    }
  };

  const onPointerDown = (event: PointerEvent) => {
    // Interactions on the timeline scrubber overlay must not arm the transcript's pointer-hold freeze.
    if (event.target instanceof Element && event.target.closest(".acpmux-minimap")) return;
    clearPointerHoldTimer();
    pointerDown = true;
    if (!pointerHoldActive) {
      pointerHoldActive = true;
      callbacks.onPointerHoldChange(true);
    }
  };

  const onPointerUp = () => {
    if (!pointerDown) return;
    pointerDown = false;
    clearPointerHoldTimer();
    pointerHoldTimer = setTimeout(() => {
      pointerHoldTimer = undefined;
      if (!pointerHoldActive) return;
      pointerHoldActive = false;
      callbacks.onPointerHoldChange(false);
    }, POINTER_HOLD_QUIET_MS);
  };

  node.addEventListener("scroll", onScroll, { passive: true });
  node.addEventListener("wheel", onWheel, { passive: true });
  node.addEventListener("pointerdown", onPointerDown, { passive: true });
  const ownerDoc = node.ownerDocument;
  ownerDoc.addEventListener("pointerup", onPointerUp, { passive: true });
  ownerDoc.addEventListener("pointercancel", onPointerUp, { passive: true });

  return () => {
    node.removeEventListener("scroll", onScroll);
    node.removeEventListener("wheel", onWheel);
    node.removeEventListener("pointerdown", onPointerDown);
    ownerDoc.removeEventListener("pointerup", onPointerUp);
    ownerDoc.removeEventListener("pointercancel", onPointerUp);
    if (pendingRafCheck !== undefined && typeof cancelAnimationFrame === "function") {
      cancelAnimationFrame(pendingRafCheck);
      pendingRafCheck = undefined;
    }
    clearPointerHoldTimer();
    pointerDown = false;
    pointerHoldActive = false;
  };
}
