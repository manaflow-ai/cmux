import type { Principal, StoredEvent, ThreadInfo } from "@cloud-ts/protocol";
import type { Feature, FeatureCtx } from "./types.ts";

// A per-team feed of what happened: threads started, turns finished, approvals asked for,
// errors. Written from the thread hooks, so it costs one switch per event and one insert for
// the few events that matter (never for text deltas).

export type ActivityKind = "thread.created" | "turn.finished" | "turn.cancelled" | "permission.requested" | "thread.error";
export type ActivityItem = {
  id: number;
  ts: number;
  kind: ActivityKind;
  threadId: string | null;
  machineId: string | null;
  actor: string | null;
  title: string;
  detail: string | null;
};

type Row = {
  id: number;
  ts: number;
  kind: ActivityKind;
  thread_id: string | null;
  machine_id: string | null;
  actor: string | null;
  title: string;
  detail: string | null;
};

const teamOf = (p: Principal | null) => p?.teamId ?? "local";
const toItem = (r: Row): ActivityItem => ({
  id: r.id,
  ts: r.ts,
  kind: r.kind,
  threadId: r.thread_id,
  machineId: r.machine_id,
  actor: r.actor,
  title: r.title,
  detail: r.detail,
});

function record(ctx: FeatureCtx, t: ThreadInfo, kind: ActivityKind, detail: string | null, ts = Date.now()) {
  const teamId = t.teamId ?? "local";
  ctx.sql.run(
    "INSERT INTO activity_items (team_id, ts, kind, thread_id, machine_id, actor, title, detail) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
    teamId,
    ts,
    kind,
    t.id,
    t.machineId,
    t.createdBy ?? null,
    t.title,
    detail ? detail.slice(0, 500) : null,
  );
  // Only a nudge goes out (clients of any team hear it); the items come from the route.
  ctx.broadcast({ op: "ext", ns: "activity", type: "changed", body: { teamId } }, teamId);
}

/** What a chat event means for the feed; null for the many that mean nothing. */
export function activityFor(e: StoredEvent): { kind: ActivityKind; detail: string | null } | null {
  const ev = e.ev;
  switch (ev.t) {
    case "turn_end":
      return ev.stop === "cancelled" ? { kind: "turn.cancelled", detail: null } : { kind: "turn.finished", detail: ev.stop === "end_turn" ? null : ev.stop };
    case "permission":
      return { kind: "permission.requested", detail: ev.title };
    case "error":
      return { kind: "thread.error", detail: ev.message };
    default:
      return null;
  }
}

export const activity: Feature = {
  name: "activity",
  init(ctx) {
    ctx.sql.exec(`
      CREATE TABLE IF NOT EXISTS activity_items (id INTEGER PRIMARY KEY AUTOINCREMENT, team_id TEXT NOT NULL, ts INTEGER NOT NULL,
        kind TEXT NOT NULL, thread_id TEXT, machine_id TEXT, actor TEXT, title TEXT NOT NULL, detail TEXT);
      CREATE INDEX IF NOT EXISTS activity_items_team ON activity_items (team_id, id);
    `);
  },
  onThreadCreated(thread, _p, ctx) {
    record(ctx, thread, "thread.created", `${thread.agent}${thread.model ? ` · ${thread.model}` : ""}`, thread.createdAt);
  },
  onThreadEvent(thread, e, ctx) {
    const a = activityFor(e);
    if (a) record(ctx, thread, a.kind, a.detail, e.ts);
  },
  routes(ctx) {
    return {
      "GET /v1/activity": (_req, rc) => {
        const q = rc.url.searchParams;
        const limit = Math.min(Math.max(Number(q.get("limit") ?? 50) || 50, 1), 200);
        const before = Number(q.get("before") ?? 0) || Number.MAX_SAFE_INTEGER;
        const threadId = q.get("threadId");
        const team = teamOf(rc.principal);
        const rows = threadId
          ? ctx.sql.all<Row>("SELECT * FROM activity_items WHERE team_id = ? AND id < ? AND thread_id = ? ORDER BY id DESC LIMIT ?", team, before, threadId, limit + 1)
          : ctx.sql.all<Row>("SELECT * FROM activity_items WHERE team_id = ? AND id < ? ORDER BY id DESC LIMIT ?", team, before, limit + 1);
        const items = rows.slice(0, limit).map(toItem);
        return Response.json({ items, nextBefore: rows.length > limit ? items[items.length - 1]!.id : null });
      },
    };
  },
};
