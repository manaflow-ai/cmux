/// The prompt field's growth motion, told to what moves with it (fieldGrowth.ts). Dispatched on the
/// field (`.acpmux-md-field`), bubbling, in the edit's own task as the motion starts or retargets.
/// The transcript reserves the final height once. Both dock observers derive the row offset
/// from the measured field height before paint.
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
  /// The drawn height when this edit took over, including a retarget mid-flight.
  from: number;
  /// The height the field lands on (px); its drawn height minus this is what the stack has yet to grow.
  to: number;
  /// The motion's curve as progress points from 0 to 1, run linearly over `duration` (the spring
  /// arms); unset, a two-point move on `easing`.
  progress?: readonly number[];
  easing: string;
  duration: number;
  /// The field animation identifies this edit and signals its finish or cancellation.
  animation: Animation;
  /// Set for a change of the value from outside (a send clearing a tall prompt): the field lands at
  /// once, as such a change always did, unless a listener calls `claim` during the dispatch and plays
  /// `animation` on its own clock (VirtualTranscript: the send's one motion, motionTransaction.ts).
  outside?: { claim: () => void };
};

export type FieldGrowthEvent = CustomEvent<FieldGrowthDetail>;

/** The dock observer already runs before paint whenever the field changes height. Read that
 *  height there, so even a stalled frame or a retarget cannot advance the rows independently.
 *  Use transform for this offset alone. The reader's follow chase owns translate and can add
 *  its own offset. Neither the spring nor a timeline is an input to this calculation. */
export function followFieldHeight(
  rows: HTMLElement,
  field: HTMLElement,
  { from, to }: Pick<FieldGrowthDetail, "from" | "to">,
  start: number,
  end: number,
) {
  const prior = rows.style.transform;
  const suffix = prior && prior !== "none" ? ` ${prior}` : "";
  let y = start;
  const update = () => {
    const height = field.getBoundingClientRect().height;
    const progress = from === to ? 1 : (height - from) / (to - from);
    y = start + (end - start) * progress;
    rows.style.transform = `translateY(${y}px)${suffix}`;
  };
  update();
  return {
    update,
    offset: () => y,
    cancel() {
      rows.style.transform = prior;
    },
  };
}

export type FieldFollower = ReturnType<typeof followFieldHeight>;
