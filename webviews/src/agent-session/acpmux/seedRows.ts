// Live rows reconcile in place over a chat's render seed (chatSnapshot/dataSeed.ts): while the seed is what
// the pane holds and acpmux's attach has not landed, each frame keeps the seeded row object wherever the
// client's row is the same row with the same content, keyed by row id. The transcript then keeps each such
// row's height (its estimates are kept by row object, keptLayouts.ts) and memoized render, so a live frame
// equal to the seed changes nothing on screen, and one that differs replaces only the rows that differ. No
// blank, no reflow, no scroll jump (Leo, 2026-12-09: "the chats unloading and reloading cause a few shifts").
//
// Armed by a seed's draw, disarmed after the attach's frame (or the client says the chat will not be read):
// from then on frames are drawn as the client gives them, so a streaming reply pays nothing for this.
import type { AcpmuxRow, AcpmuxSnapshot } from "./model";
import type { ShownChrome } from "./shownChrome";

/// The most a seed stays armed without an attach: a daemon that never answers stops paying for the compare.
export const SEED_ROWS_MS = 15_000;

/// Whether two rows' contents are the same (plain JSON data: objects, arrays, scalars).
export function sameValue(a: unknown, b: unknown): boolean {
  if (Object.is(a, b)) return true;
  if (typeof a !== "object" || typeof b !== "object" || a === null || b === null) return false;
  if (Array.isArray(a) !== Array.isArray(b)) return false;
  if (Array.isArray(a)) {
    const bs = b as unknown[];
    if (a.length !== bs.length) return false;
    for (let i = 0; i < a.length; i++) if (!sameValue(a[i], bs[i])) return false;
    return true;
  }
  const ao = a as Record<string, unknown>;
  const bo = b as Record<string, unknown>;
  const keys = Object.keys(ao).filter((key) => ao[key] !== undefined);
  if (keys.length !== Object.keys(bo).filter((key) => bo[key] !== undefined).length) return false;
  for (const key of keys) if (!sameValue(ao[key], bo[key])) return false;
  return true;
}

/// `next` with each row equal to `previous`'s row of the same id replaced by that object; `previous` itself
/// when every row is (same ids, same order), so the rows store sees no change. O(rows) id lookups, and a
/// content compare only for rows of the same id and version.
export function reuseRows<T extends readonly AcpmuxRow[]>(previous: T, next: T): T {
  if (previous === next || previous.length === 0) return next;
  const byId = new Map<string, AcpmuxRow>();
  for (const row of previous) byId.set(row.id, row);
  let changed = previous.length !== next.length;
  let out: AcpmuxRow[] | undefined;
  for (let i = 0; i < next.length; i++) {
    const row = next[i]!;
    const was = byId.get(row.id);
    const keep = was !== undefined && was !== row && was.version === row.version && sameValue(was, row);
    if (keep) {
      out ??= [...next];
      out[i] = was;
    }
    if ((keep ? was : row) !== previous[i]) changed = true;
  }
  if (!changed) return previous;
  return (out ?? next) as T;
}

/// `inner` with the seed's reconcile over it; `arm` when a seed drew.
export function withSeedRows(
  inner: ShownChrome,
  armed = false,
  now: () => number = () => performance.now(),
): ShownChrome & { arm(): void; armed(): boolean } {
  let until = armed ? now() + SEED_ROWS_MS : 0;
  return {
    arm() {
      until = now() + SEED_ROWS_MS;
    },
    armed: () => until > now(),
    clientLost: () => inner.clientLost(),
    keep(previous: AcpmuxSnapshot | undefined, next: AcpmuxSnapshot): AcpmuxSnapshot {
      const kept = inner.keep(previous, next);
      if (until === 0) return kept;
      if (until <= now()) {
        until = 0;
        return kept;
      }
      // The attach's frame is the last one reconciled; a chat that will not be read ends it too.
      if (kept.connection === "attached" || kept.connection === "failed" || kept.connection === "disconnected")
        until = 0;
      if (!previous || previous.sessionId !== kept.sessionId) return kept;
      const rows = reuseRows(previous.rows, kept.rows);
      return rows === kept.rows ? kept : { ...kept, rows };
    },
  };
}
