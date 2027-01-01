/** The daemon's built-in routes (routes.rs `builtin_routes`, accounts.rs): `route/list` leaves them
 * out, and a route file of their id replaces them, so a new account never takes one. */
const BUILT_IN_ID_SET: ReadonlySet<string> = new Set(["cmux", "codex-login", "claude-login", "antigravity-login"]);
const ACCOUNT_SLUG_BAD_RE = /[^a-z0-9]+/g;
const ACCOUNT_SLUG_EDGE_DASH_RE = /^-+|-+$/g;

function accountSlug(text: string): string {
  let ascii = true;
  for (let i = 0; i < text.length; i += 1) {
    if (text.charCodeAt(i) >= 128) {
      ascii = false;
      break;
    }
  }
  return (ascii ? text : text.normalize("NFKD"))
    .toLowerCase()
    .replace(ACCOUNT_SLUG_BAD_RE, "-")
    .replace(ACCOUNT_SLUG_EDGE_DASH_RE, "")
    .slice(0, 48);
}

/** A route id from a name: lowercase letters, digits and `-` (routes.rs), unique among `taken` and
 * the built-in routes. */
export function accountIdFor(name: string, fallback: string, existing: readonly string[]): string {
  const base = accountSlug(name) || accountSlug(fallback) || "account";
  if (!BUILT_IN_ID_SET.has(base) && !existing.includes(base)) return base;
  const existingSet = new Set(existing);
  for (let n = 2; ; n += 1) {
    const candidate = `${base}-${n}`;
    if (!BUILT_IN_ID_SET.has(candidate) && !existingSet.has(candidate)) return candidate;
  }
}
