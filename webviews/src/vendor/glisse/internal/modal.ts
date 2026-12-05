// Glisse by Kelvin Zhang (0kzh), https://github.com/0kzh/glisse at 91ea5e93786588b57c952ba28add1a4192caecc0.
// MIT License, Copyright (c) 2026 Kelvin Zhang: see LICENSE in this folder. Vendored source; see README.md.

import { useCallback, useEffect, useRef, useState, type RefObject } from "react";

import { quiet, unseen } from "./lens";
import { rehearsing } from "./refraction";

// The page behind doesn't scroll while a sheet or dialog is open, however
// many are.
let locks = 0;
let unlock = (): void => {};
/** Stops the page scrolling until the function it returns is called. */
export function lock(): () => void {
  if (!locks++) {
    const root = document.documentElement;
    const body = document.body;
    const { overflow, paddingRight } = root.style;
    const gutter = window.innerWidth - root.clientWidth;
    const [left, top] = [window.scrollX, window.scrollY];
    root.style.overflow = "hidden";
    if (gutter > 0) root.style.paddingRight = `${parseFloat(getComputedStyle(root).paddingRight) + gutter}px`;
    // On a page whose body scrolls, a browser hands that scrolling up to the
    // window, and takes it back once the root has an overflow of its own:
    // the page would jump to its top. The body is put where the window was,
    // and the window back there after.
    const jumped = window.scrollX !== left || window.scrollY !== top;
    if (jumped) {
      body.scrollLeft = left;
      body.scrollTop = top;
    }
    unlock = () => {
      root.style.overflow = overflow;
      root.style.paddingRight = paddingRight;
      if (jumped) window.scrollTo({ left, top, behavior: "instant" });
    };
  }
  return () => {
    if (!--locks) unlock();
  };
}

/**
 * A sheet's or dialog's first opening is drawn ahead, as a first lift is (see
 * segments.tsx): while the page is idle its glass comes into view once, empty
 * and where it can't be seen or reached, so a browser has what it takes to
 * draw it before it's asked for. Returns whether that's under way, and what
 * to call once it's drawn. `shown` is whether the real one is in the page.
 */
export function useAhead(dialog: RefObject<HTMLDialogElement | null>, shown: boolean, name: string): [boolean, () => void] {
  const [ahead, setAhead] = useState(false);
  const done = useRef<((drew?: boolean) => void) | null>(null);
  const busy = useRef(shown);
  busy.current = shown;

  useEffect(
    () =>
      rehearsing(
        (finish) => {
          const parent = dialog.current!.parentElement;
          if (quiet() || busy.current || !parent || unseen(parent)) return finish();
          done.current = finish;
          setAhead(true);
        },
        () => {
          done.current = null;
          setAhead(false);
        },
        () => `${name}|${dialog.current!.className}|${dialog.current!.closest<HTMLElement>("[data-theme]")?.dataset.theme ?? ""}`,
        dialog.current?.parentElement,
      ),
    [dialog, name],
  );

  // Opened while it's being drawn ahead, the real one takes its place.
  useEffect(() => {
    if (!shown || !done.current) return;
    done.current();
    done.current = null;
    setAhead(false);
  }, [shown]);

  const drawn = useCallback(() => {
    setAhead(false);
    done.current?.(true);
    done.current = null;
  }, []);

  return [ahead && !shown, drawn];
}

/** How many frames a first opening takes when it's drawn ahead. */
export const AHEAD = 20;

/** Shows a closed dialog where it can't be seen or reached, until the function it returns is called. */
export function hide(root: HTMLDialogElement): () => void {
  root.dataset.ahead = "";
  root.inert = true;
  root.setAttribute("aria-hidden", "true");
  return () => {
    delete root.dataset.ahead;
    root.inert = false;
    root.removeAttribute("aria-hidden");
  };
}
