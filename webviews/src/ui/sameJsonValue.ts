function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

// Mirrors ECMAScript SerializeJSONProperty: invokes toJSON(key) at most once, then unboxes
// boxed Number/String/Boolean primitives.
function normalizeJsonValue(value: unknown, key: string): unknown {
  let current = value;
  if (current !== null && (typeof current === "object" || typeof current === "bigint")) {
    const toJson = (current as { toJSON?: unknown }).toJSON;
    if (typeof toJson === "function") current = toJson.call(current, key);
  }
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
    if (left.length !== right.length) return false;
    for (let i = 0; i < left.length; i += 1) {
      if (!sameJsonValue(left[i], right[i], String(i), true)) return false;
    }
    return true;
  }
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  let leftDefined = 0;
  for (const key in left) {
    if (!Object.prototype.hasOwnProperty.call(left, key)) continue;
    const lv = normalizeJsonValue(left[key], key);
    if (isOmittedJsonProp(lv)) continue;
    leftDefined += 1;
    if (!Object.prototype.hasOwnProperty.call(right, key)) return false;
    const rv = normalizeJsonValue(right[key], key);
    if (isOmittedJsonProp(rv) || !sameNormalizedJsonValue(lv, rv, false)) return false;
  }
  let rightDefined = 0;
  for (const key in right) {
    if (!Object.prototype.hasOwnProperty.call(right, key)) continue;
    if (!isOmittedJsonProp(normalizeJsonValue(right[key], key))) rightDefined += 1;
  }
  return leftDefined === rightDefined;
}

/**
 * Structural JSON equality matching `JSON.stringify(a) === JSON.stringify(b)` semantics without
 * allocating serialized strings: single-step `toJSON(key)`, boxed primitive unboxing,
 * `NaN`/`Infinity` -> `null`, array-only `undefined`/function/symbol -> `null` coercion, and
 * object-property omission.
 */
export function sameJsonValue(a: unknown, b: unknown, key = "", inArray = false): boolean {
  if (a === b && (a === null || (typeof a !== "object" && typeof a !== "bigint"))) return true;
  return sameNormalizedJsonValue(normalizeJsonValue(a, key), normalizeJsonValue(b, key), inArray);
}
