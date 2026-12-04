// A page kept mounted while another covers it (`<Activity mode="hidden">`: New Tab under the
// Harnesses page) hides its own DOM, but not what it portals out of itself: a popover or menu open
// on the page as it hid stayed drawn over the page that covers it (Leo 2026-11-30: "the context menu
// didn't disappear when i went to the harnesses area thing"). The hiding owner says so here; every
// portaled popup (ui/Popover, ui/Menu) reads it, draws nothing while hidden, and reports itself
// closed when the page shows again, so it never comes back open either.
import { createContext, use, useEffect, useState } from "react";

/** True while the surrounding page is hidden under another (the owner of its `<Activity>` sets it). */
export const SurfaceHidden = createContext(false);

/** Whether the surrounding page is hidden under another. */
export function useSurfaceHidden(): boolean {
  return use(SurfaceHidden);
}

/// For a popup whose open state its owner holds: true while the page is hidden and until the close
/// it reports once the page shows again lands (the popup is unmounted then, not closed: a closing Base
/// UI popup waits for its exit in effects, which a hidden `<Activity>` does not run, so it stayed).
/// Effects do not run inside a hidden `<Activity>`, so the close waits for the page to show.
export function useClosesWhenSurfaceHidden(open: boolean, close: () => void): boolean {
  const hidden = useSurfaceHidden();
  const [hidWhileOpen, setHidWhileOpen] = useState(false);
  if (hidden && open && !hidWhileOpen) setHidWhileOpen(true);
  useEffect(() => {
    if (hidden || !hidWhileOpen) return;
    setHidWhileOpen(false);
    if (open) close();
  }, [hidden, hidWhileOpen, open, close]);
  return hidden || hidWhileOpen;
}
