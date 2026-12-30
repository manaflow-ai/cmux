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
  /// The height the field started this motion from (px), before any backdated progress advances it.
  from?: number;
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

const DEFAULT_PROGRESS: readonly number[] = [0, 1];

/// `delta` px to 0 on the growth's curve, as translate keyframes (what moves with the field).
export function growthTranslate(detail: FieldGrowthDetail, delta: number): Keyframe[] {
  const progress = detail.progress ?? DEFAULT_PROGRESS;
  const out: Keyframe[] = [];
  for (let i = 0; i < progress.length; i += 1) {
    out.push({ translate: `0 ${delta * (1 - progress[i]!)}px` });
  }
  return out;
}

/// `frames` (translate keyframes, as `growthTranslate` makes) moved by `by` px each: a move replayed on
/// the same clock this far over draws where the first did, laid out `by` px higher.
export function shiftTranslate(frames: readonly Keyframe[], by: number): Keyframe[] {
  const out: Keyframe[] = [];
  for (let i = 0; i < frames.length; i += 1) {
    const frame = frames[i]!;
    const raw = frame.translate;
    let y = 0;
    if (typeof raw === "string") {
      const space = raw.indexOf(" ");
      if (space >= 0) y = Number.parseFloat(raw.slice(space + 1)) || 0;
    } else if (raw !== undefined) {
      const text = String(raw);
      const space = text.indexOf(" ");
      if (space >= 0) y = Number.parseFloat(text.slice(space + 1)) || 0;
    }
    out.push({ ...frame, translate: `0 ${y + by}px` });
  }
  return out;
}
