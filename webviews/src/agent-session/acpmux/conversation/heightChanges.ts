// Row objects are immutable, but the layout can replace their measurements between
// cache writes. Track only remeasurements at the recorded width, by prefix index.
// A shared prefix has the same rows at those indices. The cache checks that before
// using them. No row or layout is held alive here.
type HeightPass = {
  width: number;
  settledPrefix: number;
  remeasured?: Set<number>;
};

export const heightPasses = new WeakMap<object, HeightPass>();

export function noteRemeasuredHeight(heights: object, index: number, width: number): void {
  const pass = heightPasses.get(heights);
  if (pass && pass.width === width && index < pass.settledPrefix) {
    (pass.remeasured ??= new Set()).add(index);
  }
}
