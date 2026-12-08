// The trackpad tick a drag-to-reorder gives as the items shift under the pointer (Arc's sidebar does
// the same), for the lists a page draws: the model picker's harness rail, the composer's attachment
// strip, Session Info's sections, Settings > Menus. The rule is the native one (CmuxNextDesign
// DragReorderHaptics.swift): one tap each time the live drop slot moves to a new place, none for the
// drag's first slot, none while it stays, none on the drop. The tap itself is the app's
// (`cmux.app.haptic.drag_reorder`, a built-in op of every page, PageRouter+Swipe.swift): it goes
// through NSHapticFeedbackManager, which plays nothing when the person turned off "Force Click and
// haptic feedback" or the trackpad has no Force Touch. A page in the app installs the host's call at
// boot (pageClient.ts); the dev loop, the gallery and tests have none, and a drag ticks nothing.

/** `alignment` for a move to the next place; `levelChange` when the drop changes depth (into a folder). */
export type DragReorderPattern = "alignment" | "levelChange";

/** The page host's op (PageNativeOp.dragReorderHaptic). */
export const DRAG_REORDER_HAPTIC_OP = "cmux.app.haptic.drag_reorder";

export type DragReorderHapticSend = (pattern: DragReorderPattern) => void;

let installed: DragReorderHapticSend | null = null;

/** Sets the host's tap; null removes it (tests). */
export function installDragReorderHaptics(send: DragReorderHapticSend | null): void {
  installed = send;
}

function playInstalled(pattern: DragReorderPattern): void {
  installed?.(pattern);
}

/**
 * One drag's tick: feed it the live slot on every move (`update`); a new tracker per drag starts
 * quiet. `key` turns a slot into a comparable string (an index, an id, a "before:x" mark); null or
 * undefined (over no target) taps nothing and keeps the last slot, so leaving and coming back to
 * the same place is quiet too.
 */
export class DragReorderHaptics<Slot> {
  private current: string | undefined;

  constructor(
    private readonly key: (slot: Slot) => string = (slot) => String(slot),
    private readonly pattern: (previous: string, next: string) => DragReorderPattern = () => "alignment",
    private readonly play: DragReorderHapticSend = playInstalled,
  ) {}

  /** The live slot now; returns the pattern it played, or null. */
  update(slot: Slot | null | undefined): DragReorderPattern | null {
    if (slot === null || slot === undefined) return null;
    const next = this.key(slot);
    const previous = this.current;
    this.current = next;
    if (previous === undefined || previous === next) return null;
    const played = this.pattern(previous, next);
    this.play(played);
    return played;
  }

  /** The drag ended: the next `update` starts a new drag. */
  reset(): void {
    this.current = undefined;
  }
}
