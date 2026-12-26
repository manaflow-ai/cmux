/// Zero-allocation structural equality matching JSON.stringify value semantics (modulo object key order):
/// - Primitives, arrays (order-sensitive), and plain objects (order-insensitive).
/// - `toJSON(key)` (e.g. `Date`) and boxed primitives (`new Number/String/Boolean`) normalize as in ECMA-262.
/// - Non-finite numbers (`NaN`, `Infinity`, `-Infinity`) match `null`.
/// - `undefined`, functions, and symbols are omitted as object properties, treated as `null` inside arrays,
///   and compare equal to each other (but not `null`) at the root.

const hasOwn = Object.prototype.hasOwnProperty;

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function normalizeObjectOrBigInt(value: unknown, key: string): unknown {
  let current = value;
  const toJson = (current as { toJSON?: unknown }).toJSON;
  if (typeof toJson === "function") current = toJson.call(current, key);
  if (current !== null && typeof current === "object") {
    const proto = Object.getPrototypeOf(current);
    if (proto !== Object.prototype && proto !== Array.prototype && proto !== null) {
      if (current instanceof Number) return Number(current);
      if (current instanceof String) return String(current);
      if (current instanceof Boolean) return current.valueOf();
    }
  }
  return current;
}

function normalizeArrayObjectOrBigInt(value: unknown, index: number): unknown {
  let current = value;
  const toJson = (current as { toJSON?: unknown }).toJSON;
  if (typeof toJson === "function") current = toJson.call(current, String(index));
  if (current !== null && typeof current === "object") {
    const proto = Object.getPrototypeOf(current);
    if (proto !== Object.prototype && proto !== Array.prototype && proto !== null) {
      if (current instanceof Number) return Number(current);
      if (current instanceof String) return String(current);
      if (current instanceof Boolean) return current.valueOf();
    }
  }
  return current;
}

function sameNormalizedJson(a: unknown, b: unknown, inArray: boolean): boolean {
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
      const lv = left[i];
      const rv = right[i];
      if (lv === rv && typeof lv !== "bigint") continue;
      const nl =
        lv !== null && (typeof lv === "object" || typeof lv === "bigint") ? normalizeArrayObjectOrBigInt(lv, i) : lv;
      const nr =
        rv !== null && (typeof rv === "object" || typeof rv === "bigint") ? normalizeArrayObjectOrBigInt(rv, i) : rv;
      if (!sameNormalizedJson(nl, nr, true)) return false;
    }
    return true;
  }
  return sameJsonObjectProps(a as Record<string, unknown>, b as Record<string, unknown>, undefined);
}

function sameJsonObjectProps(
  left: Record<string, unknown>,
  right: Record<string, unknown>,
  omitKey: string | undefined,
): boolean {
  let omittedLeftToJson: Set<string> | null = null;
  for (const key in left) {
    if (key === omitKey || !hasOwn.call(left, key)) continue;
    const rawL = left[key];
    const tl = typeof rawL;
    if (rawL === undefined || tl === "function" || tl === "symbol") continue;
    const lv = rawL !== null && (tl === "object" || tl === "bigint") ? normalizeObjectOrBigInt(rawL, key) : rawL;
    if (lv !== rawL && isOmittedJsonProp(lv)) {
      omittedLeftToJson ??= new Set();
      omittedLeftToJson.add(key);
      continue;
    }
    if (!hasOwn.call(right, key)) return false;
    const rawR = right[key];
    if (rawL === rawR && tl !== "bigint") continue;
    const tr = typeof rawR;
    if (rawR === undefined || tr === "function" || tr === "symbol") return false;
    const rv = rawR !== null && (tr === "object" || tr === "bigint") ? normalizeObjectOrBigInt(rawR, key) : rawR;
    if ((rv !== rawR && isOmittedJsonProp(rv)) || !sameNormalizedJson(lv, rv, false)) return false;
  }
  for (const key in right) {
    if (key === omitKey || !hasOwn.call(right, key)) continue;
    if (hasOwn.call(left, key)) {
      const rawL = left[key];
      const tl = typeof rawL;
      if (rawL !== undefined && tl !== "function" && tl !== "symbol" && !omittedLeftToJson?.has(key)) {
        continue;
      }
    }
    const rawR = right[key];
    const tr = typeof rawR;
    if (rawR === undefined || tr === "function" || tr === "symbol") continue;
    if (rawR !== null && (tr === "object" || tr === "bigint")) {
      const normalized = normalizeObjectOrBigInt(rawR, key);
      if (typeof normalized === "bigint") throw new TypeError("Do not know how to serialize a BigInt");
      if (isOmittedJsonProp(normalized)) continue;
    }
    return false;
  }
  return true;
}

/** Zero-allocation JSON property equality comparing two plain objects while ignoring one top-level key. */
export function sameJsonObjectsWithoutKey(
  left: Record<string, unknown>,
  right: Record<string, unknown>,
  omitKey: string,
): boolean {
  return sameJsonObjectProps(left, right, omitKey);
}

export function sameJson(a: unknown, b: unknown): boolean {
  if (a === b && typeof a !== "bigint") return true;
  const na = a !== null && (typeof a === "object" || typeof a === "bigint") ? normalizeObjectOrBigInt(a, "") : a;
  const nb = b !== null && (typeof b === "object" || typeof b === "bigint") ? normalizeObjectOrBigInt(b, "") : b;
  return sameNormalizedJson(na, nb, false);
}
