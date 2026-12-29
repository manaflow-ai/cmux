// The native tab-row popup's hooks and anchor (NativeRowPopups.tsx draws the menu), in a plain module so the
// component file exports only components and keeps Fast Refresh.
import { useEffect, useRef, useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import {
  closeNativeRowPopup,
  nativeRowPopupSnapshot,
  subscribeNativeRowPopup,
  type NativeRowPopupRect,
  type NativeRowPopupRequest,
} from "./nativeRowPopup";

/// The popup a native tab-row button opened (nativeRowPopup.ts), or null.
export function useNativeRowPopup(): NativeRowPopupRequest | null {
  return useSyncExternalStore(subscribeNativeRowPopup, nativeRowPopupSnapshot, nativeRowPopupSnapshot);
}

/// What the popup is placed against: the host button's bottom edge, one CSS pixel tall and kept inside the page. The
/// button sits on the Swift tab strip above this web view, so its own frame is above the page's top, and Base UI hides
/// a popup whose anchor is fully clipped (ui.css `.ui-positioner[data-anchor-hidden]`). Opening below the bottom edge
/// is where a popup under the button opens anyway, so the place is the same.
export function nativeRowPopupAnchor(rect: NativeRowPopupRect) {
  const bottom = rect.y + rect.height;
  const top = Math.max(0, bottom - 1);
  const height = Math.max(1, bottom - top);
  // A plain rect: what Floating UI reads of a virtual element (a DOMRect needs a DOM).
  const box = {
    x: rect.x,
    y: top,
    left: rect.x,
    top,
    width: rect.width,
    height,
    right: rect.x + rect.width,
    bottom: top + height,
  };
  return { getBoundingClientRect: () => ({ ...box, toJSON: () => box }) as DOMRect };
}

/// Closes the popup as the host must hear it: Escape gives the keyboard back to the button; a pick or a press outside
/// leaves it where it lands. Clicking anywhere outside this web view (native chrome, another pane) blurs it and closes.
export function useNativeRowPopupClose(request: NativeRowPopupRequest | null | undefined): (picked?: boolean) => void {
  const escaped = useRef(false);
  useEffect(() => {
    if (!request) return;
    escaped.current = false;
    const onKey = (event: KeyboardEvent) => {
      if (
        event.key === "Escape" &&
        !event.defaultPrevented &&
        !event.isComposing &&
        event.keyCode !== 229 &&
        !event.metaKey &&
        !event.ctrlKey &&
        !event.altKey &&
        !event.shiftKey
      )
        escaped.current = true;
    };
    const onBlur = () => closeNativeRowPopup("outside");
    let attached = false;
    const attach = () => {
      if (attached) return;
      attached = true;
      window.addEventListener("keydown", onKey, true);
      window.addEventListener("blur", onBlur);
    };
    const detach = () => {
      escaped.current = false;
      if (!attached) return;
      attached = false;
      window.removeEventListener("keydown", onKey, true);
      window.removeEventListener("blur", onBlur);
    };
    if (!isPageHidden(document)) attach();
    const unsubscribe = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else attach();
    }, document);
    return () => {
      unsubscribe();
      detach();
    };
  }, [request]);
  return (picked = false) => closeNativeRowPopup(escaped.current ? "escape" : picked ? "pick" : "outside");
}
