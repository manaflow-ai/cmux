/** Past this depth of nested elements, drawn output counts as changed. */
const SAME_DRAWN_DEPTH = 12;

/** Whether two drawn outputs (React nodes) draw the same: equal primitives, or elements of the same
 * kind, type and key whose props are each `Object.is`-equal or, for elements and arrays, the same
 * drawn output again. A function compares by identity, so an inline handler counts as a change. */
export function sameDrawn(a: unknown, b: unknown, depth = 0): boolean {
  if (Object.is(a, b)) return true;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  if (depth >= SAME_DRAWN_DEPTH) return false;
  if (Array.isArray(a) || Array.isArray(b)) {
    if (!Array.isArray(a) || !Array.isArray(b) || a.length !== b.length) return false;
    return a.every((value, index) => sameDrawn(value, b[index], depth + 1));
  }
  const x = a as { $$typeof?: unknown; type?: unknown; key?: unknown; props?: Record<string, unknown> };
  const y = b as typeof x;
  if (typeof x.$$typeof !== "symbol" || x.$$typeof !== y.$$typeof) return false;
  if (x.type !== y.type || x.key !== y.key || !x.props || !y.props) return false;
  const keys = Object.keys(x.props);
  if (keys.length !== Object.keys(y.props).length) return false;
  return keys.every((key) => Object.hasOwn(y.props!, key) && sameDrawn(x.props![key], y.props![key], depth + 1));
}
