const choreographyKeys = new WeakMap<object, string>();
export function choreographyDocKey(value: unknown): string {
  if (value === undefined || value === null) return "null";
  if (typeof value !== "object") return JSON.stringify(value) ?? "null";
  let cached = choreographyKeys.get(value);
  if (cached === undefined) {
    cached = JSON.stringify(value) ?? "null";
    choreographyKeys.set(value, cached);
  }
  return cached;
}
