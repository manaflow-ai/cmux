import { useEffect, useLayoutEffect, useRef } from "react";
import { isPageHidden, onPageVisibilityChange } from "./visibleInterval";

/// While a popover that is not a ui/Popover is open, Escape anywhere in the page closes it, not only
/// while its own control has the focus (the Effort popover: a click on its title takes the focus off
/// its slider). The listener is on the document in the bubble phase: a control that handles Escape
/// itself (the slider) stops the event first, and an Escape that something else in the page used
/// (`defaultPrevented`) is left alone, as is one inside `ignore` (a selector: the popover's own menus,
/// which close themselves first). Hibernates the keydown listener while the page is hidden.
export function useEscapeCloses(open: boolean, close: () => void, ignore?: string): void {
  const latest = useRef(close);
  useLayoutEffect(() => {
    latest.current = close;
  }, [close]);
  useEffect(() => {
    if (!open) return;
    const escape = (event: KeyboardEvent) => {
      if (
        event.key !== "Escape" ||
        event.defaultPrevented ||
        event.isComposing ||
        event.keyCode === 229 ||
        event.metaKey ||
        event.ctrlKey ||
        event.altKey ||
        event.shiftKey
      )
        return;
      if (ignore && event.target instanceof Element && event.target.closest(ignore)) return;
      event.preventDefault();
      latest.current();
    };
    let attached = false;
    const attach = () => {
      if (attached) return;
      attached = true;
      document.addEventListener("keydown", escape);
    };
    const detach = () => {
      if (!attached) return;
      attached = false;
      document.removeEventListener("keydown", escape);
    };
    if (!isPageHidden()) attach();
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) detach();
      else attach();
    });
    return () => {
      stopVisibility();
      detach();
    };
  }, [open, ignore]);
}
