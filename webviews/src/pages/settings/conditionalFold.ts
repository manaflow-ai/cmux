import { PHASE1_CONDITIONAL } from "./phase1Overhaul";

type ChildCondition = {
  readonly key: string;
  readonly active: (value: unknown) => boolean;
};

const byParent: Record<string, ChildCondition[]> = {};
for (const [key, spec] of Object.entries(PHASE1_CONDITIONAL)) {
  let list = byParent[spec.parent];
  if (!list) {
    list = [];
    byParent[spec.parent] = list;
  }
  list.push({ key, active: spec.active });
}

export const CONDITIONAL_CHILDREN_BY_PARENT: Readonly<Record<string, readonly ChildCondition[]>> = byParent;

/** Number of conditional child settings currently inactive for `parentKey` at `parentValue`. */
export function foldedChildrenCount(parentKey: string, parentValue: unknown): number {
  const children = CONDITIONAL_CHILDREN_BY_PARENT[parentKey];
  if (!children) return 0;
  let hidden = 0;
  for (const child of children) {
    if (!child.active(parentValue)) hidden += 1;
  }
  return hidden;
}

/** Quiet single-line summary rendered beneath a parent setting while its dependent rows are folded. */
export function foldedParentSummary(count: number): string {
  return count === 1 ? "1 dependent setting hidden while off" : `${count} dependent settings hidden while off`;
}
