// 1994 Peter M. Fenwick Binary Indexed Tree (BIT) over Float64Array for O(log N) virtualizer
// height updates, prefix-sum offsets, and single-pass binary-lifting offset lookup with zero
// per-update heap allocation.

function normalizeHeight(value: number): number {
  return Number.isFinite(value) && value >= 0 ? value : 0;
}

function highestPowerOfTwo(n: number): number {
  if (n <= 0) return 0;
  return 1 << (31 - Math.clz32(n));
}

/**
 * Mutable Fenwick Tree (Binary Indexed Tree) storing non-negative row heights.
 *
 * - Build / reset: O(N) linear time (reuses backing typed arrays when capacity suffices).
 * - Point height update (`set` / `add`): O(log N), zero allocations.
 * - Offset lookup (`prefixSum`): O(log N), zero allocations.
 * - Total height (`totalHeight`): O(1).
 * - Row at scroll offset (`findIndexAtOffset`): O(log N) single-pass binary lifting
 *   (no extra binary search wrapper), zero allocations.
 */
export class FenwickHeightIndex {
  private count = 0;
  private maxBit = 0;
  private total = 0;
  private heights: Float64Array;
  private tree: Float64Array;

  constructor(initialHeights?: ArrayLike<number> | number) {
    if (typeof initialHeights === "number") {
      const length = Math.max(0, Math.floor(initialHeights));
      this.heights = new Float64Array(length);
      this.tree = new Float64Array(length + 1);
      this.count = length;
      this.maxBit = highestPowerOfTwo(length);
    } else if (initialHeights && initialHeights.length > 0) {
      const length = initialHeights.length;
      this.heights = new Float64Array(length);
      this.tree = new Float64Array(length + 1);
      this.reset(initialHeights);
    } else {
      this.heights = new Float64Array(0);
      this.tree = new Float64Array(1);
    }
  }

  get length(): number {
    return this.count;
  }

  get totalHeight(): number {
    return this.total;
  }

  heightAt(index: number): number {
    if (index < 0 || index >= this.count) return 0;
    return this.heights[index]!;
  }

  /** Rebuilds the index in O(N) time, reusing existing typed arrays when large enough. */
  reset(initialHeights: ArrayLike<number>): void {
    const n = initialHeights.length;
    if (n > this.heights.length) {
      this.heights = new Float64Array(n);
      this.tree = new Float64Array(n + 1);
    } else {
      this.tree.fill(0, 1, n + 1);
    }
    this.count = n;
    this.maxBit = highestPowerOfTwo(n);
    const heights = this.heights;
    const tree = this.tree;
    let total = 0;
    for (let i = 1; i <= n; i++) {
      const h = normalizeHeight(initialHeights[i - 1]!);
      heights[i - 1] = h;
      total += h;
      const sum = tree[i]! + h;
      tree[i] = sum;
      const parent = i + (i & -i);
      if (parent <= n) tree[parent] = tree[parent]! + sum;
    }
    this.total = total;
  }

  /** Sets row `index` height in O(log N) with zero allocations. Returns true if the height changed. */
  set(index: number, height: number): boolean {
    if (index < 0 || index >= this.count) return false;
    const next = normalizeHeight(height);
    const prev = this.heights[index]!;
    if (next === prev) return false;
    const delta = next - prev;
    this.heights[index] = next;
    this.total += delta;
    const n = this.count;
    const tree = this.tree;
    for (let i = index + 1; i <= n; i += i & -i) {
      tree[i] = tree[i]! + delta;
    }
    return true;
  }

  /** Adds `delta` to row `index` height (clamped at 0) in O(log N). */
  add(index: number, delta: number): boolean {
    if (index < 0 || index >= this.count || !Number.isFinite(delta) || delta === 0) return false;
    return this.set(index, Math.max(0, this.heights[index]! + delta));
  }

  /** Sum of heights of rows `[0, count)` (the top offset of row `count`) in O(log N). */
  prefixSum(count: number): number {
    const n = this.count;
    if (count <= 0) return 0;
    if (count >= n) return this.total;
    const tree = this.tree;
    let sum = 0;
    for (let i = count; i > 0; i -= i & -i) {
      sum += tree[i]!;
    }
    return sum;
  }

  /**
   * Returns the row whose `[top, bottom)` box holds scroll offset `y` (clamped to `[0, length - 1]`,
   * or `0` when empty), using single-pass O(log N) Fenwick binary lifting.
   *
   * Matches the binary-search `rowAt` contract identically, including negative offsets, zero-height
   * rows, exact row boundaries, and offsets at or past `totalHeight`.
   */
  findIndexAtOffset(y: number): number {
    const n = this.count;
    if (n <= 1 || !(y >= 0)) return 0;
    if (y >= this.total) return n - 1;
    const tree = this.tree;
    let pos = 0;
    let acc = 0;
    for (let bit = this.maxBit; bit > 0; bit >>= 1) {
      const next = pos + bit;
      if (next <= n) {
        const candidate = acc + tree[next]!;
        if (candidate <= y) {
          pos = next;
          acc = candidate;
        }
      }
    }
    return pos < n ? pos : n - 1;
  }
}

/**
 * Dual-BIT Fenwick height index for variable-height lists where unmeasured rows share a dynamic
 * `defaultEstimate` (e.g. the mean of measured rows).
 *
 * For any prefix `[0, k)`:
 *   offset(k) = BIT_height(k) + defaultEstimate * (k - BIT_measuredCount(k))
 *
 * Updating `defaultEstimate` takes O(1) for all unmeasured rows simultaneously; measuring or
 * resizing a single row takes O(log N) with zero allocations; `findIndexAtOffset(y)` runs in
 * one O(log N) dual binary-lifting pass.
 */
export class MeasuredFenwickHeightIndex {
  private count = 0;
  private maxBit = 0;
  private estimate: number;
  private inListMeasuredSum = 0;
  private inListMeasuredCount = 0;
  private measuredFlags: Uint8Array;
  private measuredHeights: Float64Array;
  private treeH: Float64Array;
  private treeC: Int32Array;

  constructor(length: number, defaultEstimate: number) {
    const n = Math.max(0, Math.floor(length));
    this.count = n;
    this.maxBit = highestPowerOfTwo(n);
    this.estimate = normalizeHeight(defaultEstimate);
    this.measuredFlags = new Uint8Array(n);
    this.measuredHeights = new Float64Array(n);
    this.treeH = new Float64Array(n + 1);
    this.treeC = new Int32Array(n + 1);
  }

  get length(): number {
    return this.count;
  }

  get defaultEstimate(): number {
    return this.estimate;
  }

  get totalHeight(): number {
    return this.inListMeasuredSum + this.estimate * (this.count - this.inListMeasuredCount);
  }

  /** Updates the default height used for every unmeasured row in O(1). */
  setDefaultEstimate(estimate: number): void {
    this.estimate = normalizeHeight(estimate);
  }

  heightAt(index: number): number {
    if (index < 0 || index >= this.count) return 0;
    return this.measuredFlags[index] ? this.measuredHeights[index]! : this.estimate;
  }

  isMeasured(index: number): boolean {
    return index >= 0 && index < this.count && this.measuredFlags[index] === 1;
  }

  /** Linear O(N) build from a per-index lookup returning a measured height or `undefined`. */
  reset(length: number, defaultEstimate: number, measuredAt: (index: number) => number | undefined): void {
    const n = Math.max(0, Math.floor(length));
    if (n > this.measuredHeights.length) {
      this.measuredFlags = new Uint8Array(n);
      this.measuredHeights = new Float64Array(n);
      this.treeH = new Float64Array(n + 1);
      this.treeC = new Int32Array(n + 1);
    } else {
      this.treeH.fill(0, 1, n + 1);
      this.treeC.fill(0, 1, n + 1);
    }
    this.count = n;
    this.maxBit = highestPowerOfTwo(n);
    this.estimate = normalizeHeight(defaultEstimate);
    const flags = this.measuredFlags;
    const heights = this.measuredHeights;
    const treeH = this.treeH;
    const treeC = this.treeC;
    let sum = 0;
    let measuredCount = 0;
    for (let i = 1; i <= n; i++) {
      const raw = measuredAt(i - 1);
      if (raw !== undefined) {
        const h = normalizeHeight(raw);
        flags[i - 1] = 1;
        heights[i - 1] = h;
        sum += h;
        measuredCount += 1;
        treeH[i] = treeH[i]! + h;
        treeC[i] = treeC[i]! + 1;
      } else {
        flags[i - 1] = 0;
        heights[i - 1] = 0;
      }
      const parent = i + (i & -i);
      if (parent <= n) {
        treeH[parent] = treeH[parent]! + treeH[i]!;
        treeC[parent] = treeC[parent]! + treeC[i]!;
      }
    }
    this.inListMeasuredSum = sum;
    this.inListMeasuredCount = measuredCount;
  }

  /** Clears all measured flags/heights in O(N) typed-array fill, keeping length & capacity. */
  clearAllMeasured(defaultEstimate: number): void {
    const n = this.count;
    this.estimate = normalizeHeight(defaultEstimate);
    this.inListMeasuredSum = 0;
    this.inListMeasuredCount = 0;
    this.measuredFlags.fill(0, 0, n);
    this.measuredHeights.fill(0, 0, n);
    this.treeH.fill(0, 1, n + 1);
    this.treeC.fill(0, 1, n + 1);
  }

  /** Marks row `index` as measured with `height` in O(log N) with zero allocations. */
  setMeasured(index: number, height: number): boolean {
    if (index < 0 || index >= this.count) return false;
    const next = normalizeHeight(height);
    const wasMeasured = this.measuredFlags[index] === 1;
    const prev = wasMeasured ? this.measuredHeights[index]! : 0;
    if (wasMeasured && prev === next) return false;
    const deltaH = next - prev;
    const deltaC = wasMeasured ? 0 : 1;
    this.measuredFlags[index] = 1;
    this.measuredHeights[index] = next;
    this.inListMeasuredSum += deltaH;
    this.inListMeasuredCount += deltaC;
    const n = this.count;
    const treeH = this.treeH;
    const treeC = this.treeC;
    for (let i = index + 1; i <= n; i += i & -i) {
      treeH[i] = treeH[i]! + deltaH;
      if (deltaC !== 0) treeC[i] = treeC[i]! + deltaC;
    }
    return true;
  }

  /** Reverts row `index` back to unmeasured in O(log N) with zero allocations. */
  clearMeasured(index: number): boolean {
    if (index < 0 || index >= this.count || this.measuredFlags[index] === 0) return false;
    const prev = this.measuredHeights[index]!;
    this.measuredFlags[index] = 0;
    this.measuredHeights[index] = 0;
    this.inListMeasuredSum -= prev;
    this.inListMeasuredCount -= 1;
    const n = this.count;
    const treeH = this.treeH;
    const treeC = this.treeC;
    for (let i = index + 1; i <= n; i += i & -i) {
      treeH[i] = treeH[i]! - prev;
      treeC[i] = treeC[i]! - 1;
    }
    return true;
  }

  /** Offset of row `count` (sum of heights of `[0, count)`) in O(log N), zero allocations. */
  prefixSum(count: number): number {
    const n = this.count;
    if (count <= 0) return 0;
    if (count >= n) return this.totalHeight;
    const treeH = this.treeH;
    const treeC = this.treeC;
    let sumH = 0;
    let sumC = 0;
    for (let i = count; i > 0; i -= i & -i) {
      sumH += treeH[i]!;
      sumC += treeC[i]!;
    }
    return sumH + this.estimate * (count - sumC);
  }

  /** Single-pass O(log N) dual binary lifting to find the row holding scroll offset `y`. */
  findIndexAtOffset(y: number): number {
    const n = this.count;
    if (n <= 1 || !(y >= 0)) return 0;
    if (y >= this.totalHeight) return n - 1;
    const treeH = this.treeH;
    const treeC = this.treeC;
    const est = this.estimate;
    let pos = 0;
    let accH = 0;
    let accC = 0;
    for (let bit = this.maxBit; bit > 0; bit >>= 1) {
      const next = pos + bit;
      if (next <= n) {
        const nextH = accH + treeH[next]!;
        const nextC = accC + treeC[next]!;
        if (nextH + est * (next - nextC) <= y) {
          pos = next;
          accH = nextH;
          accC = nextC;
        }
      }
    }
    return pos < n ? pos : n - 1;
  }
}
