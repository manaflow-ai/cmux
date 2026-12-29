// An immutable map that a change copies only in part: each change is a layer over the last value,
// and a layer folds into the one under it while that one is no more than twice its size, so a
// lookup walks O(log n) layers and a change copies O(log n) entries amortized. React state that
// grows with the transcript (VirtualTranscript's drawn heights, one per row drawn) changes a row or
// two per streamed token; a `new Map(current)` per change copied every row's entry, and made each
// token's work grow with the chat (bench/transcript-replay.bench.ts long log, 5,000 rows).
//
// A value is never changed after it is made, so React may call an updater again on an older value
// (a rebased update) and get the same answer.

/// A layer's entry: a value, or `undefined` where the layer deletes the key.
type Layer<V> = ReadonlyMap<string, V | undefined>;

const EMPTY_LAYER: Layer<never> = new Map();

export class LayeredMap<V> {
  private constructor(
    private readonly own: Layer<V>,
    private readonly under: LayeredMap<V> | undefined,
    /// Keys with a value, over every layer.
    readonly size: number,
    private readonly hasDeletes: boolean,
  ) {}

  static empty<V>(): LayeredMap<V> {
    return new LayeredMap<V>(EMPTY_LAYER, undefined, 0, false);
  }

  get(key: string): V | undefined {
    const own = this.own;
    const hit = own.get(key);
    if (hit !== undefined) return hit;
    if (this.hasDeletes && own.has(key)) return undefined;
    for (let at: LayeredMap<V> | undefined = this.under; at !== undefined; at = at.under) {
      const layer = at.own;
      const value = layer.get(key);
      if (value !== undefined) return value;
      if (at.hasDeletes && layer.has(key)) return undefined;
    }
    return undefined;
  }

  has(key: string): boolean {
    return this.get(key) !== undefined;
  }

  /// Every key with a value, newest layer first (O(entries): for rare whole-map passes only).
  *keys(): IterableIterator<string> {
    if (this.under === undefined) {
      yield* this.own.keys();
      return;
    }
    const seen = new Set<string>();
    for (const [key, value] of this.own) {
      seen.add(key);
      if (value !== undefined) yield key;
    }
    for (let at: LayeredMap<V> | undefined = this.under; at !== undefined; at = at.under) {
      for (const [key, value] of at.own) {
        if (seen.has(key)) continue;
        seen.add(key);
        if (value !== undefined) yield key;
      }
    }
  }

  /// Each layer's entries, newest first.
  private *layers(): IterableIterator<Layer<V>> {
    yield this.own;
    for (let at = this.under; at; at = at.under) yield at.own;
  }

  /// This map with only the keys `keep` keeps; itself when it keeps them all (O(entries)).
  retain(keep: (key: string) => boolean): LayeredMap<V> {
    if (this.under === undefined) {
      let dropped = false;
      for (const key of this.own.keys()) {
        if (!keep(key)) {
          dropped = true;
          break;
        }
      }
      if (!dropped) return this;
      const kept = new Map<string, V | undefined>();
      for (const [key, value] of this.own) {
        if (value !== undefined && keep(key)) kept.set(key, value);
      }
      return new LayeredMap(kept, undefined, kept.size, false);
    }
    const seen = new Set<string>();
    let drop: Map<string, undefined> | undefined;
    for (const [key, value] of this.own) {
      seen.add(key);
      if (value !== undefined && !keep(key)) {
        if (drop === undefined) drop = new Map();
        drop.set(key, undefined);
      }
    }
    for (let at: LayeredMap<V> | undefined = this.under; at !== undefined; at = at.under) {
      for (const [key, value] of at.own) {
        if (seen.has(key)) continue;
        seen.add(key);
        if (value !== undefined && !keep(key)) {
          if (drop === undefined) drop = new Map();
          drop.set(key, undefined);
        }
      }
    }
    return drop ? this.with(drop) : this;
  }

  /// This map with `changes` over it (`undefined` deletes a key); itself when nothing changes.
  with(changes: ReadonlyMap<string, V | undefined>): LayeredMap<V> {
    if (changes.size === 0) return this;
    if (this.under === undefined && this.own.size === 0) {
      let own: Map<string, V | undefined> | undefined;
      for (const [key, value] of changes) {
        if (value === undefined) continue;
        if (own === undefined) own = new Map();
        own.set(key, value);
      }
      return own ? new LayeredMap(own, undefined, own.size, false) : this;
    }
    let size = this.size;
    let own: Map<string, V | undefined> | undefined;
    let hasDeletes = false;
    for (const [key, value] of changes) {
      const was = this.get(key);
      if (was === value) continue;
      if (was === undefined) size += 1;
      else if (value === undefined) {
        size -= 1;
        hasDeletes = true;
      }
      if (own === undefined) own = new Map();
      own.set(key, value);
    }
    if (own === undefined) return this;
    // Fold the layers under it that are no more than twice its size into it, oldest first under
    // the newer, so the newest value of each key wins.
    let merged: Map<string, V | undefined> = own;
    let under: LayeredMap<V> | undefined;
    if (this.own.size <= 2 * merged.size) {
      const next = new Map(this.own);
      for (const [key, value] of merged) next.set(key, value);
      hasDeletes = hasDeletes || this.hasDeletes;
      merged = next;
      under = this.under;
      while (under && under.own.size <= 2 * merged.size) {
        const folded = new Map(under.own);
        for (const [key, value] of merged) folded.set(key, value);
        hasDeletes = hasDeletes || under.hasDeletes;
        merged = folded;
        under = under.under;
      }
    } else {
      return new LayeredMap(merged, this, size, hasDeletes);
    }
    // A bottom layer has nothing to delete under it.
    if (!under) {
      if (hasDeletes) {
        for (const [key, value] of merged) if (value === undefined) merged.delete(key);
      }
      return new LayeredMap(merged, undefined, size, false);
    }
    return new LayeredMap(merged, under, size, hasDeletes);
  }
}
