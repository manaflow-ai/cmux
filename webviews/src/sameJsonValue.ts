// Zero-allocation structural equality matching JSON.stringify(a) === JSON.stringify(b)
// semantics (key-order independent): handles undefined/function/symbol omission in objects,
// nullish coercion (NaN/Infinity/-Infinity and omitted array slots -> null), boxed primitives,
// single-step toJSON(key), and BigInt rejection without allocating serialized strings.

const hasOwn = Object.prototype.hasOwnProperty;
const propIsEnum = Object.prototype.propertyIsEnumerable;

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function unwrapBoxedObject(current: object): unknown {
  const proto = Object.getPrototypeOf(current) as unknown;
  if (proto === Object.prototype || proto === Array.prototype || proto === null) return current;
  if (current instanceof Number) return current.valueOf();
  if (current instanceof String) return current.valueOf();
  if (current instanceof Boolean) return current.valueOf();
  return current;
}

function normalizeJsonValue(value: unknown, key: string): unknown {
  if (value === null) return null;
  const type = typeof value;
  if (type !== "object") {
    if (type === "bigint") {
      const toJson = (value as { toJSON?: unknown }).toJSON;
      if (typeof toJson === "function") {
        return (toJson as (k: string) => unknown).call(value, key);
      }
    }
    return value;
  }
  let current: unknown = value;
  const toJson = (current as { toJSON?: unknown }).toJSON;
  if (typeof toJson === "function") {
    current = (toJson as (k: string) => unknown).call(current, key);
    if (current === null || typeof current !== "object") return current;
  }
  return unwrapBoxedObject(current as object);
}

function normalizeArraySlot(value: unknown, index: number): unknown {
  if (value === null) return null;
  const type = typeof value;
  if (type !== "object") {
    if (type === "bigint") {
      const toJson = (value as { toJSON?: unknown }).toJSON;
      if (typeof toJson === "function") {
        return (toJson as (k: string) => unknown).call(value, String(index));
      }
    }
    return value;
  }
  let current: unknown = value;
  const toJson = (current as { toJSON?: unknown }).toJSON;
  if (typeof toJson === "function") {
    // Only allocate String(index) when an element actually defines a callable toJSON.
    current = (toJson as (k: string) => unknown).call(current, String(index));
    if (current === null || typeof current !== "object") return current;
  }
  return unwrapBoxedObject(current as object);
}

function sameNormalizedObject(
  left: Record<string, unknown>,
  right: Record<string, unknown>,
  skipKey: string | undefined,
): boolean {
  for (const key in left) {
    if (key === skipKey || !hasOwn.call(left, key)) continue;
    const rawL = left[key];
    if (propIsEnum.call(right, key)) {
      const rawR = right[key];
      if (rawL === rawR && typeof rawL !== "bigint") continue;
      const lv = normalizeJsonValue(rawL, key);
      const rv = normalizeJsonValue(rawR, key);
      if (typeof lv === "bigint" || typeof rv === "bigint") {
        throw new TypeError("Do not know how to serialize a BigInt");
      }
      if (isOmittedJsonProp(lv)) {
        if (!isOmittedJsonProp(rv)) return false;
        continue;
      }
      if (isOmittedJsonProp(rv) || !sameNormalizedJsonValue(lv, rv, false)) return false;
    } else {
      const lv = normalizeJsonValue(rawL, key);
      if (typeof lv === "bigint") {
        throw new TypeError("Do not know how to serialize a BigInt");
      }
      if (!isOmittedJsonProp(lv)) return false;
    }
  }
  for (const key in right) {
    // Every own enumerable key on left was already validated (both defined and omitted cases),
    // so toJSON() is never invoked twice on the same property; non-enumerable own keys on left
    // were skipped by for..in above and must not hide enumerable keys on right.
    if (key === skipKey || !hasOwn.call(right, key) || propIsEnum.call(left, key)) continue;
    const rv = normalizeJsonValue(right[key], key);
    if (typeof rv === "bigint") {
      throw new TypeError("Do not know how to serialize a BigInt");
    }
    if (!isOmittedJsonProp(rv)) return false;
  }
  return true;
}

function sameNormalizedJsonValue(a: unknown, b: unknown, inArray: boolean): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) return true;
  if (!inArray) {
    const aOmitted = isOmittedJsonProp(a);
    const bOmitted = isOmittedJsonProp(b);
    if (aOmitted || bOmitted) return aOmitted && bOmitted;
  }
  if (a === null || b === null || typeof a !== "object" || typeof b !== "object") {
    const aNullish = a === null || (inArray && isOmittedJsonProp(a)) || (typeof a === "number" && !Number.isFinite(a));
    const bNullish = b === null || (inArray && isOmittedJsonProp(b)) || (typeof b === "number" && !Number.isFinite(b));
    return aNullish && bNullish;
  }
  const aArr = Array.isArray(a);
  if (aArr !== Array.isArray(b)) return false;
  if (aArr) {
    const left = a as readonly unknown[];
    const right = b as readonly unknown[];
    const len = left.length;
    if (len !== right.length) return false;
    for (let i = 0; i < len; i += 1) {
      const rawL = left[i];
      const rawR = right[i];
      if (rawL === rawR && typeof rawL !== "bigint") continue;
      const lv = normalizeArraySlot(rawL, i);
      const rv = normalizeArraySlot(rawR, i);
      if (!sameNormalizedJsonValue(lv, rv, true)) return false;
    }
    return true;
  }
  return sameNormalizedObject(a as Record<string, unknown>, b as Record<string, unknown>, undefined);
}

/**
 * Structural equality matching `JSON.stringify(a) === JSON.stringify(b)` semantics
 * (key-order independent) with zero string or array allocations.
 */
export function sameJsonValue(a: unknown, b: unknown): boolean {
  if (a === b) {
    if (typeof a === "bigint") {
      const norm = normalizeJsonValue(a, "");
      if (typeof norm === "bigint") {
        throw new TypeError("Do not know how to serialize a BigInt");
      }
    }
    return true;
  }
  return sameNormalizedJsonValue(normalizeJsonValue(a, ""), normalizeJsonValue(b, ""), false);
}

/**
 * Structural JSON equality of two non-null objects while ignoring `skipKey`,
 * matching `sameJsonValue({ ...a, [skipKey]: 0 }, { ...b, [skipKey]: 0 })` without allocating clones.
 */
export function sameJsonObjectExcept(a: unknown, b: unknown, skipKey: string): boolean {
  if (typeof a !== "object" || a === null || typeof b !== "object" || b === null) return false;
  if (a === b) return true;
  return sameNormalizedObject(a as Record<string, unknown>, b as Record<string, unknown>, skipKey);
}
