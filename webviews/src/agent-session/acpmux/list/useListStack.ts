// What the anchored list hears of the bottom stack besides its size (useListView.ts `useListDock`),
// for the room the engine keeps apart from the stack's reach (listStackRoom.ts): the reader's toggle
// in the running tray, and the room the chat's saved copy took for its stack.

import { useEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { chatSnapshotDock, showsChatSnapshot } from "../chatSnapshot/live";
import { DOCK_NOTICE } from "../noticeSlotModel";
import { dockTrayOf } from "./useListView";

/// The engine as this file reads it.
type TrayView = { trayToggled(on: boolean): void };

/// Whether the tray's own fold still plays (ui/useFold animates its height, and can sit at its start
/// height for a frame or two: the hat's fold starts at 0px).
const folding = (tray: HTMLElement | null) =>
  tray
    ?.querySelector(":scope > .acpmux-running-tray__fold")
    ?.getAnimations?.()
    .some((animation) => animation.playState !== "finished") ?? false;

/**
 * Tells the engine of the reader's click on one of the running tray's disclosures (its header, View
 * all, a command's line): what it opens lies over the rows' foot and moves no row (VirtualTranscript's
 * `trayToggled`). A click that changes no height holds nothing: the engine is told so two frames
 * later, unless the tray's height changed or its fold is still to move.
 */
export function useTrayToggle(dock: HTMLElement | null | undefined, engine: TrayView) {
  useEffect(() => {
    if (!dock) return;
    const doc = dock.ownerDocument;
    let frame = 0;
    let pendingAt: number | undefined;
    const cancelFrame = () => {
      if (frame) {
        cancelAnimationFrame(frame);
        frame = 0;
      }
    };
    const height = () => dockTrayOf(dock)?.getBoundingClientRect().height ?? 0;
    const scheduleCheck = (at: number) => {
      cancelFrame();
      pendingAt = at;
      if (isPageHidden(doc)) return;
      frame = requestAnimationFrame(() => {
        frame = 0;
        if (isPageHidden(doc)) return;
        frame = requestAnimationFrame(() => {
          frame = 0;
          if (isPageHidden(doc)) return;
          const expected = pendingAt;
          pendingAt = undefined;
          if (expected !== undefined && Math.abs(height() - expected) < 0.5 && !folding(dockTrayOf(dock))) {
            engine.trayToggled(false);
          }
        });
      });
    };
    const toggled = (event: MouseEvent) => {
      if (isPageHidden(doc)) return;
      const target = event.target instanceof Element ? event.target : null;
      const toggle = target?.closest("[aria-expanded]");
      if (!toggle || toggle.closest(".acpmux-running-tray")?.parentElement !== dock) return;
      engine.trayToggled(true);
      scheduleCheck(height());
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) cancelFrame();
      else if (pendingAt !== undefined) scheduleCheck(pendingAt);
    }, doc);
    dock.addEventListener("click", toggled, { capture: true });
    return () => {
      stopVisibility();
      dock.removeEventListener("click", toggled, { capture: true });
      cancelFrame();
      pendingAt = undefined;
    };
  }, [dock, engine]);
}

/**
 * The room the saved copy's bottom stack took under its last row (chatSnapshot/live.ts
 * `chatSnapshotDock`): its reach over the view's foot less notices over the foot (within the rest gap
 * `restExtra`), read once as the list mounts under the copy. The copy draws the queue, and the live
 * first frame does not until acpmux's list comes, so the rows would move by the queue's height at the
 * swap and back when the list comes (test/chat-copy-dock-swap.test.ts, queued). 0 with no copy, and
 * once the stack has acpmux's state (`pending` off) and the copy is off screen. VirtualTranscript's `copyDock`.
 */
export function useCopyDock(pending: boolean, restExtra: number): number {
  const [copyDock, setCopyDock] = useState(() => {
    const copy = chatSnapshotDock(DOCK_NOTICE);
    return Math.max(0, copy.space - Math.min(copy.notice, restExtra));
  });
  // Let go only once the copy is off screen: while it still shows, the rows would move under it by the
  // stacks' difference in the swap's frame.
  useEffect(() => {
    if (pending || copyDock <= 0) return;
    let frame = 0;
    const release = () => {
      frame = 0;
      if (!showsChatSnapshot()) {
        setCopyDock(0);
        return;
      }
      if (!isPageHidden()) frame = requestAnimationFrame(release);
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (frame) {
          cancelAnimationFrame(frame);
          frame = 0;
        }
      } else if (!frame) {
        release();
      }
    });
    release();
    return () => {
      stopVisibility();
      if (frame) cancelAnimationFrame(frame);
    };
  }, [pending, copyDock]);
  return copyDock;
}
