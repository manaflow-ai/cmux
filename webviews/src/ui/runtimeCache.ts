/** Promotes `key` to most-recently-used on hit and returns its value (or `undefined`). */
export function getLru<K, V>(map: Map<K, V>, key: K): V | undefined {
  const value = map.get(key);
  if (value !== undefined) {
    map.delete(key);
    map.set(key, value);
  }
  return value;
}

/** Inserts or promotes `key` to most-recently-used in `map` and returns `value`. */
export function touchLru<K, V>(map: Map<K, V>, key: K, value: V): V {
  map.delete(key);
  map.set(key, value);
  return value;
}

const weakJsonKeys = new WeakMap<object, string>();

/** Memoizes `JSON.stringify(value)` by object identity for immutable snapshot arrays/objects. */
export function weakJsonKey(value: object): string {
  let cached = weakJsonKeys.get(value);
  if (cached === undefined) {
    cached = JSON.stringify(value) ?? "";
    weakJsonKeys.set(value, cached);
  }
  return cached;
}

export type StorageLike = Pick<Storage, "setItem"> & Partial<Pick<Storage, "getItem" | "removeItem">>;

/**
 * Writes `value` to `storage` (or removes `key` when `value === null`) only when the live stored
 * value actually differs, avoiding redundant synchronous IPC / disk writes while still recovering
 * if `storage.clear()` or another tab mutated the key externally.
 */
export function writeStorageIfChanged(
  storage: StorageLike | null | undefined,
  key: string,
  value: string | null,
): void {
  if (!storage) return;
  if (value === null) {
    if (storage.removeItem && (!storage.getItem || storage.getItem(key) !== null)) storage.removeItem(key);
    return;
  }
  if (!storage.getItem || storage.getItem(key) !== value) storage.setItem(key, value);
}
