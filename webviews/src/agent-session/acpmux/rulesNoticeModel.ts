/// One current rule of this Mac's acpmux forum (`_acpmux/forum/rules`, hq#2570): the newest
/// announcement of its key. A person's rule is an instruction to every agent; an agent's is
/// information.
export type ForumRule = {
  id: string;
  key: string;
  body: string;
  author: { kind: "person"; account: string } | { kind: "agent"; sessionId: string; name: string };
  created: number;
  acks: { sessionId: string; at: number }[];
};

/// The rules in a `_acpmux/forum/rules` reply; malformed rows are left out.
export function forumRules(reply: unknown): ForumRule[] {
  const rows = (reply as { rules?: unknown } | null)?.rules;
  if (!Array.isArray(rows) || rows.length === 0) return [];
  const out: ForumRule[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i];
    if (!row || typeof row !== "object") continue;
    const r = row as Record<string, unknown>;
    const author = r.author as Record<string, unknown> | null | undefined;
    if (
      typeof r.id !== "string" ||
      typeof r.key !== "string" ||
      typeof r.body !== "string" ||
      !author ||
      typeof author !== "object"
    )
      continue;
    let who: ForumRule["author"] | undefined;
    if (author.kind === "person" && typeof author.account === "string") {
      who = { kind: "person", account: author.account };
    } else if (author.kind === "agent" && typeof author.name === "string") {
      who = { kind: "agent", sessionId: String(author.sessionId ?? ""), name: author.name };
    }
    if (!who) continue;
    const rawAcks = Array.isArray(r.acks) ? r.acks : undefined;
    const acks: ForumRule["acks"] = [];
    if (rawAcks) {
      for (let j = 0; j < rawAcks.length; j += 1) {
        const a = rawAcks[j] as Record<string, unknown> | null;
        if (a && typeof a.sessionId === "string") {
          acks.push({ sessionId: a.sessionId, at: Number(a.at ?? 0) });
        }
      }
    }
    out.push({ id: r.id, key: r.key, body: r.body, author: who, created: Number(r.created ?? 0), acks });
  }
  return out;
}
