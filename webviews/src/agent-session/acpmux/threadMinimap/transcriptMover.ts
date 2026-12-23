// The transcript's own mover, as the prompt rail asks it for a jump.
//
// On the shipped list the rail moves the transcript itself: it writes the scroller's offset, rides
// it on a curve and corrects the landing frame by frame (ThreadMinimap.tsx `jump`). A list that
// places its rows and writes its offset itself (list/AnchoredList.tsx) hands the rail this instead:
// the rail says which row goes where, and the list makes the move and keeps the row there.

import type { CubicBezier } from "../../../ui/cubicBezier";

/// How a jump rides to its row: over `ms(distance)` on `curve`. `kind`: which of the rail's two rides it is, for a list that
/// is drawn by another view with its own clock (metalRows/moveApp.ts).
export type MoverRide = { kind: "step" | "jump"; ms: (distance: number) => number; curve: CubicBezier };

export type TranscriptMover = {
  /// Puts the top of row `rowId` `under` px below the foot of a floating tab row (the scroller's
  /// top with none), and keeps it there while rows measure and pages of history land. A row the
  /// list does not hold yet is gone to in the commit that draws it, before that frame paints.
  /// `ride`: the view rides there if the row is drawn now, else it cuts; none is a cut.
  /// `drawn` is called once with the row's node, when the row is drawn: now, or in the commit that
  /// mounts it, unless the reader's input came first.
  /// False when the list has no view to move.
  toRow(rowId: string, under: number, ride?: MoverRide, drawn?: (row: HTMLElement) => void): boolean;
};
