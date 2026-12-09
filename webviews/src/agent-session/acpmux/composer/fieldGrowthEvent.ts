/// The prompt field's growth motion, told to what moves with it (fieldGrowth.ts). Dispatched on the
/// field (`.acpmux-md-field`), bubbling, in the edit's own task as the motion starts or retargets.
/// The transcript (VirtualTranscript) takes the field's end height into its room at once, in one
/// render, and moves its rows from where they are drawn on the same curve and clock, so no frame of
/// the motion renders it again.
export const FIELD_GROWTH_EVENT = "acpmux-field-growth";

/// An attachment tile in the text took a new shape with no edit (its header read, its loading tile
/// turned into its chip, its chip dropped before its node goes): dispatched on the tile's node, bubbling,
/// in the render's own commit (inlineAttachments.tsx), so the field's move (fieldGrowth.ts) starts
/// before the frame lays out, as an edit's does.
export const TILE_SHAPE_EVENT = "acpmux-tile-shape";

/// Fields whose edit waits for their own ResizeObserver to start the growth (fieldGrowth.ts, the
/// deferred path since #48134). In that frame's observer round the dock may be told first, with the
/// field already at its natural height: what moves with the field leaves that change to the growth
/// event, which comes in the same round, instead of moving on a curve of its own (a 5 px lead).
const pendingGrowth = new Set<Element>();

export function markGrowthPending(field: Element, pending: boolean): void {
  if (pending) pendingGrowth.add(field);
  else pendingGrowth.delete(field);
}

/// Whether `field` has an edit whose growth has yet to start.
export function growthPending(field: Element): boolean {
  return pendingGrowth.has(field);
}

/// Whether a field inside `root` has an edit whose growth has yet to start.
export function growthPendingIn(root: Element): boolean {
  for (const field of pendingGrowth) if (root.contains(field)) return true;
  return false;
}

export type FieldGrowthDetail = {
  /// The height the field lands on (px); its drawn height minus this is what the stack has yet to grow.
  to: number;
  /// The motion's curve as progress points from 0 to 1, run linearly over `duration` (the spring
  /// arms); unset, a two-point move on `easing`.
  progress?: readonly number[];
  easing: string;
  duration: number;
  /// The field's own animation: what moves with it starts on its start time (the same frame).
  animation: Animation;
  /// Set for a change of the value from outside (a send clearing a tall prompt): the field lands at
  /// once, as such a change always did, unless a listener calls `claim` during the dispatch and plays
  /// `animation` on its own clock (VirtualTranscript: the send's one motion, motionTransaction.ts).
  outside?: { claim: () => void };
};

export type FieldGrowthEvent = CustomEvent<FieldGrowthDetail>;

/// `delta` px to 0 on the growth's curve, as translate keyframes (what moves with the field).
export function growthTranslate(detail: FieldGrowthDetail, delta: number): Keyframe[] {
  const progress = detail.progress ?? [0, 1];
  return progress.map((value) => ({ translate: `0 ${delta * (1 - value)}px` }));
}

/// 0 to `-room` px on the growth's curve: rows whose room is not drawn yet, moved as if it were
/// (listDockMotion.ts `grew`, the frames before the list takes the room).
export function growthLead(detail: FieldGrowthDetail, room: number): Keyframe[] {
  const progress = detail.progress ?? [0, 1];
  return progress.map((value) => ({ translate: `0 ${-room * value}px` }));
}

/// The growth's progress (0 to 1, as its keyframes read it) on `doc`'s clock now, for a growth started
/// at `start`: what a move on its curve and clock draws in the next frame. Null when that clock or the
/// curve can't be read here (a pending start, an eased two-point move): the caller reads the field.
export function curveAt(detail: FieldGrowthDetail, start: CSSNumberish | null, doc: Document): number | null {
  const clock = doc.timeline?.currentTime;
  if (typeof start !== "number" || typeof clock !== "number" || !(detail.duration > 0)) return null;
  const time = Math.min(1, Math.max(0, (clock - start) / detail.duration));
  const progress = detail.progress ?? (detail.easing === "linear" ? [0, 1] : undefined);
  if (!progress || progress.length < 2) return null;
  const at = time * (progress.length - 1);
  const index = Math.min(progress.length - 2, Math.floor(at));
  return progress[index] + (progress[index + 1] - progress[index]) * (at - index);
}
