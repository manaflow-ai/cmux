// CustomEvent names and types shared between the composer prompt field and centered New Tab lift.
export const FIELD_GROWTH_EVENT = "acpmux-field-growth";
export const TILE_SHAPE_EVENT = "acpmux-tile-shape";

const pendingGrowth = new Set<Element>();

export function markGrowthPending(field: Element, pending: boolean): void {
  if (pending) pendingGrowth.add(field);
  else pendingGrowth.delete(field);
}

export function growthPendingIn(root: Element): boolean {
  for (const field of pendingGrowth) if (root.contains(field)) return true;
  return false;
}

export type FieldGrowthDetail = {
  to: number;
  progress?: readonly number[];
  easing: string;
  duration: number;
  animation: Animation;
  outside?: { claim: () => void };
};

export type FieldGrowthEvent = CustomEvent<FieldGrowthDetail>;

export function growthTranslate(detail: FieldGrowthDetail, delta: number): Keyframe[] {
  const progress = detail.progress ?? [0, 1];
  return progress.map((value) => ({ translate: `0 ${delta * (1 - value)}px` }));
}
