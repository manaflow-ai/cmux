import { useEffect } from "react";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";
import type { DiffFindController } from "./useDiffFind";

export type FindKeyboardBridge = {
  open: boolean;
  controller: DiffFindController;
};

/**
 * Document-level find keys. Inside cmux the native app intercepts the
 * configured Find shortcut and forwards it through the viewer-navigation
 * bridge, so this listener mostly serves Cmd+G/Shift+Cmd+G (which cmux
 * routes into web content first) and any non-embedded (plain browser)
 * serving of the diff viewer. Cmd+Shift+F is left alone: that is cmux's
 * find-in-directory shortcut. Hibernates while the page is hidden.
 */
export function useFindKeyboard(
  dispatch: React.Dispatch<{ type: "request-find" }>,
  bridgeRef: React.MutableRefObject<FindKeyboardBridge>,
): void {
  useEffect(() => {
    const onKeyDown = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing || event.keyCode === 229) {
        return;
      }
      const primary = event.metaKey !== event.ctrlKey;
      const key = event.key.toLowerCase();
      if (primary && !event.shiftKey && !event.altKey && key === "f") {
        event.preventDefault();
        dispatch({ type: "request-find" });
        return;
      }
      const bridge = bridgeRef.current;
      if (!bridge.open) {
        return;
      }
      if (primary && !event.altKey && key === "g") {
        event.preventDefault();
        if (event.shiftKey) {
          bridge.controller.goToPrevious();
        } else {
          bridge.controller.goToNext();
        }
        return;
      }
      if (event.key === "Escape" && !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey) {
        // Only close when the key belongs to the viewer or the find bar;
        // other overlays (file search, options menu) own their own Escape.
        const target = event.target;
        if (target instanceof Element && target.closest("#viewer, #diff-find-bar") != null) {
          event.preventDefault();
          bridge.controller.closeFind();
        }
      }
    };
    let attached = false;
    const attach = () => {
      if (attached) return;
      attached = true;
      document.addEventListener("keydown", onKeyDown);
    };
    const detach = () => {
      if (!attached) return;
      attached = false;
      document.removeEventListener("keydown", onKeyDown);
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
  }, [dispatch, bridgeRef]);
}
