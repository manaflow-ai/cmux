import { useCallback, useEffect, useLayoutEffect, useRef, useState, type FocusEvent, type RefObject } from "react";
import { focusRoute } from "../../../ui/focusRoute";
import { onPageVisibilityChange } from "../../../ui/visibleInterval";

// Its own .ts file, not EditorFace.tsx's export: a component file that also exports a hook loses Fast
// Refresh (scripts/check-refresh-exports.mjs).

/** The row's events that draw its real editor in place of the face. */
export interface WakeHandlers {
  onPointerEnter: () => void;
  onPointerDown: () => void;
  onPointerUp: () => void;
  onFocus: (event: FocusEvent<HTMLElement>) => void;
}

/**
 * A lazy editor's wake (SettingRow): `live` is whether the real editor draws. The pointer entering
 * the row wakes it, as does the focus coming in from the keyboard, and then the real control takes
 * the focus the face had. A press does not wake the row: the face would leave between the press and
 * the release, so the click would miss it; the face does what the control does. `open()` wakes the
 * row and opens the real menu (a menu face activated).
 */
export function useFaceWake(lazy: boolean, frame: RefObject<HTMLElement | null>) {
  const [live, setLive] = useState(!lazy);
  const [handOff, setHandOff] = useState<"focus" | "open" | null>(null);
  const pressed = useRef(false);
  const releasePressRef = useRef<(() => void) | null>(null);
  useEffect(() => () => releasePressRef.current?.(), []);
  useLayoutEffect(() => {
    if (!handOff || !live) return;
    setHandOff(null);
    const control = frame.current?.querySelector<HTMLElement>('.ui-select-button, [role="switch"]');
    // The person's own move: their Tab or click put the focus on the face, and the control it drew takes it.
    focusRoute(control, "person", "a settings face hands its focus to the real control");
    if (handOff === "open") control?.click();
  }, [handOff, live, frame]);
  const wake = useCallback(() => setLive(true), []);
  const on: WakeHandlers = {
    onPointerEnter: wake,
    onPointerDown: () => {
      releasePressRef.current?.();
      pressed.current = true;
      let stopped = false;
      let unsubscribe: () => void = () => {};
      // The press ends wherever the pointer is let go (or the press is taken away), in the row or not.
      const release = () => {
        if (stopped) return;
        stopped = true;
        pressed.current = false;
        unsubscribe();
        window.removeEventListener("pointerup", release, true);
        window.removeEventListener("pointercancel", release, true);
        if (releasePressRef.current === release) releasePressRef.current = null;
      };
      releasePressRef.current = release;
      unsubscribe = onPageVisibilityChange((hidden) => {
        if (hidden) release();
      });
      window.addEventListener("pointerup", release, true);
      window.addEventListener("pointercancel", release, true);
    },
    onPointerUp: () => {
      releasePressRef.current?.();
      pressed.current = false;
    },
    onFocus: (event) => {
      if (pressed.current) return;
      if (event.target instanceof Element && event.target.closest("[data-face]")) setHandOff("focus");
      setLive(true);
    },
  };
  const open = () => {
    setHandOff("open");
    setLive(true);
  };
  return { live, on, open };
}
