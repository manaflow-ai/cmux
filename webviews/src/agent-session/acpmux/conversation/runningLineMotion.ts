/**
 * The running line's text shimmer has one finite sweep on each of its two layers: the masked
 * band and the generated lit copy. Keep the layers separate so a duplicate loop on one element
 * still fails the gallery check instead of being mistaken for the approved pair.
 */
export const RUNNING_LINE_SHIMMER_NAMES = ["cmux-cadenced-shimmer-band", "cmux-cadenced-shimmer-lit"] as const;

export type RunningLineLoop = {
  name: string | undefined;
  target: Element | null;
  playState: AnimationPlayState;
  playbackRate: number;
  currentTime: CSSNumberish | null;
  duration: number;
  iterations: number;
  progress: number | null;
};

export type RunningLineLoopCheck = {
  shimmer: RunningLineLoop[];
  unapproved: RunningLineLoop[];
  duplicateTargets: Element[];
};

export function checkRunningLineLoops(loops: readonly RunningLineLoop[]): RunningLineLoopCheck {
  const shimmer: RunningLineLoop[] = [];
  const unapproved: RunningLineLoop[] = [];
  const counts = new Map<Element, number>();
  for (let i = 0; i < loops.length; i += 1) {
    const loop = loops[i]!;
    const isActive =
      loop.playState === "running" &&
      loop.playbackRate !== 0 &&
      Number.isFinite(loop.duration) &&
      loop.duration === 1_000 &&
      loop.iterations === 1 &&
      typeof loop.currentTime === "number" &&
      Number.isFinite(loop.currentTime) &&
      typeof loop.progress === "number" &&
      Number.isFinite(loop.progress) &&
      loop.progress >= 0 &&
      loop.progress <= 1;
    if (!isActive) {
      unapproved.push(loop);
      continue;
    }
    if (loop.target !== null) counts.set(loop.target, (counts.get(loop.target) ?? 0) + 1);
    const isShimmer =
      loop.name === "cmux-cadenced-shimmer-band"
        ? (loop.target?.classList.contains("cv-shimmer__band") ?? false)
        : loop.name === "cmux-cadenced-shimmer-lit"
          ? loop.target?.classList.contains("cv-shimmer__lit") === true &&
            loop.target.parentElement?.classList.contains("cv-shimmer__band") === true
          : false;
    if (isShimmer) shimmer.push(loop);
    else unapproved.push(loop);
  }
  const duplicateTargets: Element[] = [];
  for (const [target, count] of counts) {
    if (count > 1) duplicateTargets.push(target);
  }
  return { shimmer, unapproved, duplicateTargets };
}

export function hasCompleteRunningLineShimmer(check: RunningLineLoopCheck): boolean {
  return (
    check.unapproved.length === 0 &&
    check.duplicateTargets.length === 0 &&
    check.shimmer.length === RUNNING_LINE_SHIMMER_NAMES.length &&
    check.shimmer[0]!.name !== check.shimmer[1]!.name
  );
}
