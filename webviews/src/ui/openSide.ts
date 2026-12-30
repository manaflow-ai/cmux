// A portaled popover's side is decided once, when it opens (cx-ncc.53): Base UI's positioner
// would flip it whenever its height changes against the room left (a filter shrinking the list,
// rows loading), so the composer's location menus could jump between above and below their chip
// while open, each on its own. `useOpenSide` resolves the side with the shared rule
// (`resolveUiSide`) from the control's room at the moment it opens; the popup then keeps it
// (`flip={false}`) and fits the room it got (`--available-height`).
import { useCallback, useLayoutEffect, useState, type RefObject } from "react";
import { resolveUiSide } from "./anchor";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

export type UiPopupSide = "top" | "bottom";

/// How a portaled popup keeps clear of the window's edges. `true`: it flips to the other side when
/// this one has no room (Base UI's default). `false`: it keeps `side` and fits the room it got
/// (`useOpenSide` chose the side). `"shift"`: it keeps `side` and slides along it, over its own
/// anchor, to stay in the window: a composer's location menu that must not open onto the chat.
export type UiPopupFlip = boolean | "shift";

/// Base UI's `collisionAvoidance` for a `UiPopupFlip` (undefined: Base UI's default, which flips).
export function popupCollision(flip: UiPopupFlip) {
  if (flip === true) return undefined;
  if (flip === "shift") return { side: "shift", align: "shift", fallbackAxisSide: "none" } as const;
  return { side: "none" } as const;
}

/// `open` and `setOpen` for a popover whose side is chosen when `setOpen(true)` runs: `preferred`
/// when `height` fits there or it has the more room, else the other side.
export function useOpenSide(
  control: RefObject<HTMLElement | null>,
  preferred: UiPopupSide,
  height: number,
): { open: boolean; setOpen(open: boolean): void; side: UiPopupSide } {
  const [state, setState] = useState<{ open: boolean; side: UiPopupSide; deferred: boolean }>({
    open: false,
    side: preferred,
    deferred: false,
  });
  const measureSide = useCallback(
    (element: HTMLElement | null): UiPopupSide | undefined => {
      if (!element || isPageHidden(element.ownerDocument)) return undefined;
      const rect = element.getBoundingClientRect();
      const viewportHeight = element.ownerDocument.defaultView?.innerHeight ?? window.innerHeight;
      const fits = resolveUiSide(rect, height, viewportHeight, { side: preferred === "top" ? "above" : "below" });
      return fits === "above" ? "top" : "bottom";
    },
    [preferred, height],
  );
  const setOpen = useCallback(
    (open: boolean) => {
      if (!open) {
        setState((last) => (!last.open && !last.deferred ? last : { open: false, side: last.side, deferred: false }));
        return;
      }
      const element = control.current;
      const doc = element?.ownerDocument ?? (typeof document === "undefined" ? undefined : document);
      if (isPageHidden(doc)) {
        setState((last) => (last.open && last.deferred ? last : { open: true, side: last.side, deferred: true }));
        return;
      }
      const nextSide = measureSide(element);
      setState((last) =>
        last.open && !last.deferred ? last : { open: true, side: nextSide ?? last.side, deferred: false },
      );
    },
    [control, measureSide],
  );
  useLayoutEffect(() => {
    if (!state.open || !state.deferred) return;
    const doc = control.current?.ownerDocument ?? document;
    const resolve = () => {
      const element = control.current;
      if (!element || isPageHidden(element.ownerDocument)) return;
      const nextSide = measureSide(element);
      setState((last) =>
        !last.open || !last.deferred ? last : { open: true, side: nextSide ?? last.side, deferred: false },
      );
    };
    const stop = onPageVisibilityChange((hidden) => {
      if (!hidden) resolve();
    }, doc);
    if (!isPageHidden(doc)) resolve();
    return stop;
  }, [control, measureSide, state.open, state.deferred]);
  return { open: state.open, setOpen, side: state.side };
}
