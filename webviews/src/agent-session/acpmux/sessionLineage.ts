import type { AcpmuxSessionEntry } from "./sessionList";

/** Session fields that can connect one transcript to another. */
type SessionLink = Pick<AcpmuxSessionEntry, "sessionId" | "parentId" | "spawnedBy" | "startedBy" | "reportsTo">;

const linksOf = (entry: SessionLink): readonly string[] =>
  [entry.parentId, entry.spawnedBy, entry.startedBy, entry.reportsTo].filter(
    (id): id is string => typeof id === "string" && id.length > 0 && id !== entry.sessionId,
  );

/**
 * Session ids in the connected lineage of `sessionId`, with the requested chat first.
 *
 * A lineage can be incomplete while a remote session is loading, and old data can contain
 * cycles. Unknown links are ignored and each known id is visited once. Neighbours retain the
 * order in which their entries occur in the session list so the result is stable between reads.
 */
export function linkedSessionIds(sessions: readonly SessionLink[], sessionId: string | undefined): string[] {
  if (!sessionId) return [];
  const byId = new Map(sessions.map((entry) => [entry.sessionId, entry]));
  if (!byId.has(sessionId)) return [];

  const neighbours = new Map<string, string[]>();
  for (const entry of sessions) {
    const add = (left: string, right: string) => {
      if (!byId.has(right)) return;
      const list = neighbours.get(left);
      if (list) list.push(right);
      else neighbours.set(left, [right]);
    };
    for (const link of linksOf(entry)) {
      add(entry.sessionId, link);
      add(link, entry.sessionId);
    }
  }

  const out: string[] = [];
  const seen = new Set<string>([sessionId]);
  const queue = [sessionId];
  for (let at = 0; at < queue.length; at += 1) {
    const id = queue[at]!;
    out.push(id);
    for (const next of neighbours.get(id) ?? []) {
      if (seen.has(next)) continue;
      seen.add(next);
      queue.push(next);
    }
  }
  return out;
}

/** Entries in `linkedSessionIds` order, useful when loading their event journals. */
export function linkedSessions(
  sessions: readonly AcpmuxSessionEntry[],
  sessionId: string | undefined,
): AcpmuxSessionEntry[] {
  const byId = new Map(sessions.map((entry) => [entry.sessionId, entry]));
  return linkedSessionIds(sessions, sessionId).flatMap((id) => {
    const entry = byId.get(id);
    return entry ? [entry] : [];
  });
}
