import type { AgentKind, CreateThreadRequest, MachineInfo, MachineSize, Principal } from "@cloud-ts/protocol";
import { SIZES, newId } from "@cloud-ts/protocol";
import type {
  CreateFromSnapshotRequest,
  CreateSnapshotRequest,
  ForkMachineRequest,
  LimitsResponse,
  MachineCaps,
  MachineLifecycleResponse,
  PatchMachineRequest,
  ResizeMachineRequest,
  RestoreMachineRequest,
  SnapshotInfo,
  SparesResponse,
} from "@cloud-ts/protocol/ext/lifecycle";
import { visibleTo } from "../control.ts";
import { perControl } from "./per-control.ts";
import { snapshotMachine } from "./snapshot-hooks.ts";
import type { Feature, FeatureCtx, MachineAdmission, RequestCtx, RouteHandler, RouteRequest, Routes } from "./types.ts";

// Machine lifecycle: paused spares, resize, snapshots (list, create from, fork, restore),
// rename, keep with an expiry, TTL auto-delete, and per-team caps.
//
// Env: CLOUD_TS_PAUSED_POOL ("sm:2": paused spares kept per size), CLOUD_TS_SPARE_SETTLE_MS
// (how long a new spare may take to warm its harnesses before it is paused anyway, 10000),
// CLOUD_TS_LIFECYCLE_SWEEP_MS (5000), CLOUD_TS_MAX_MACHINES and CLOUD_TS_MAX_RUNNING
// (default caps per team; unset: no limit).

/** Paused spares belong to this team until claimed, so no principal lists them. */
export const SPARE_TEAM = "~spares";

class HttpError extends Error {
  constructor(
    readonly status: number,
    message: string,
  ) {
    super(message);
  }
}

const json = (v: unknown, status = 200) => Response.json(v, { status });
const isSize = (s: unknown): s is MachineSize => typeof s === "string" && s in SIZES;

type SnapshotRow = { id: string; machine_id: string; team_id: string | null; name: string; size: string; created_at: number; created_by: string | null };
type SpareRow = { machine_id: string; size: string; state: "warming" | "paused" };

function parseCounts(s: string | undefined): Map<string, number> {
  const out = new Map<string, number>();
  for (const p of (s ?? "").split(",").filter(Boolean)) {
    const [k, n] = p.split(":");
    const v = Number(n ?? 1);
    if (k && v > 0) out.set(k, v);
  }
  return out;
}

function capNumber(v: unknown, field: string): number | null {
  if (v === null || v === undefined) return null;
  if (typeof v !== "number" || !Number.isInteger(v) || v < 0) throw new HttpError(400, `${field} must be a whole number of 0 or more, or null`);
  return v;
}

export type MachinesLifecycle = Feature & {
  /** One pass of keep expiry, TTL deletes and the spare refill (the timer calls it too). */
  sweep(now?: number): Promise<void>;
};

export function machinesLifecycle(): MachinesLifecycle {
  let ctx!: FeatureCtx;
  let timer: (() => void) | null = null;
  let firstRefill: Timer | null = null;
  let stopped = false;
  let bypassCaps = false; // a restore's replacement machine stands in for the one it replaces
  let sweeping = false;
  const sparesInFlight = new Map<string, number>(); // size -> creates not yet recorded

  // ---------- caps ----------

  const defaultCaps = (): MachineCaps => {
    const n = (k: string) => {
      const v = ctx.env[k];
      return v === undefined || v === "" || !Number.isFinite(Number(v)) ? null : Number(v);
    };
    return { maxMachines: n("CLOUD_TS_MAX_MACHINES"), maxRunning: n("CLOUD_TS_MAX_RUNNING") };
  };

  const capsFor = (teamId: string): MachineCaps => {
    const d = defaultCaps();
    const r = ctx.sql.get<{ max_machines: number | null; max_running: number | null }>(
      "SELECT max_machines, max_running FROM lifecycle_caps WHERE team_id = ?",
      teamId,
    );
    return { maxMachines: r?.max_machines ?? d.maxMachines, maxRunning: r?.max_running ?? d.maxRunning };
  };

  const isRunning = (m: MachineInfo) => m.state !== "paused" && m.state !== "pausing" && m.state !== "error" && m.state !== "deleted";

  const usage = (teamId: string) => {
    const mine = ctx.control.listMachines(null).filter((m) => m.teamId === teamId && !m.pooled);
    return { machines: mine.length, running: mine.filter(isRunning).length };
  };

  /** Throws when one more machine (create) or one more running machine (resume) is over the team's caps. */
  const checkCaps = (teamId: string | null | undefined, action: "create" | "resume") => {
    if (!teamId || teamId === SPARE_TEAM || bypassCaps) return;
    const caps = capsFor(teamId);
    const u = usage(teamId);
    if (action === "create" && caps.maxMachines !== null && u.machines >= caps.maxMachines)
      throw new HttpError(409, `machine limit reached (${u.machines} of ${caps.maxMachines}): delete a machine first`);
    if (caps.maxRunning !== null && u.running >= caps.maxRunning)
      throw new HttpError(409, `running machine limit reached (${u.running} of ${caps.maxRunning}): pause a machine first`);
  };

  // ---------- paused spares ----------

  const wantSpares = () => (ctx.driver.capabilities.pause ? parseCounts(ctx.env.CLOUD_TS_PAUSED_POOL) : new Map<string, number>());
  const spareRows = () => ctx.sql.all<SpareRow>("SELECT machine_id, size, state FROM lifecycle_spares");
  const dropSpareRow = (id: string) => ctx.sql.run("DELETE FROM lifecycle_spares WHERE machine_id = ?", id);
  const isSpare = (id: string) => !!ctx.sql.get("SELECT 1 FROM lifecycle_spares WHERE machine_id = ?", id);

  /** Link up, harnesses warm (or the settle time over), then pause: a claim resumes into a warm machine. */
  const warmThenPause = async (id: string) => {
    await ctx.control.waitLink(id);
    const targets = parseCounts(ctx.env.CLOUD_TS_WARM);
    const end = Date.now() + Number(ctx.env.CLOUD_TS_SPARE_SETTLE_MS ?? 10_000);
    const warm = () => {
      const have = ctx.control.warmCounts(id);
      return [...targets].every(([k, n]) => (have[k as AgentKind] ?? 0) >= n);
    };
    while (!stopped && !warm() && Date.now() < end) await new Promise((r) => setTimeout(r, 25));
    if (stopped || !isSpare(id) || !ctx.control.getMachine(id)) return; // claimed or deleted meanwhile
    await ctx.control.pauseMachine(id);
    ctx.sql.run("UPDATE lifecycle_spares SET state = 'paused' WHERE machine_id = ?", id); // not claimable while pausing
  };

  const refillSpares = () => {
    if (stopped) return;
    const rows = spareRows();
    for (const r of rows) if (!ctx.control.getMachine(r.machine_id)) dropSpareRow(r.machine_id);
    for (const [size, want] of wantSpares()) {
      if (!isSize(size)) continue;
      const have = rows.filter((r) => r.size === size && ctx.control.getMachine(r.machine_id)).length + (sparesInFlight.get(size) ?? 0);
      for (let i = have; i < want; i++) {
        sparesInFlight.set(size, (sparesInFlight.get(size) ?? 0) + 1);
        const created = ctx.control.createMachine({ size, name: `spare-${size}`, teamId: SPARE_TEAM });
        void created
          .then((m) => {
            ctx.sql.run("INSERT OR REPLACE INTO lifecycle_spares (machine_id, size, state) VALUES (?, ?, 'warming')", m.id, size);
            return m.id;
          })
          .finally(() => sparesInFlight.set(size, (sparesInFlight.get(size) ?? 1) - 1))
          .then((id) => warmThenPause(id))
          .catch((e) => console.error(`lifecycle: spare ${size} failed: ${(e as Error).message}`));
      }
    }
  };

  /** A spare of this size for a team: a linked one still warming first (no resume needed), else a paused one. */
  const claimSpare = (size: MachineSize, teamId: string | null): MachineInfo | null => {
    const cands = spareRows()
      .filter((r) => r.size === size)
      .map((r) => ({ r, m: ctx.control.getMachine(r.machine_id) }))
      .filter((c): c is { r: SpareRow; m: MachineInfo } => !!c.m);
    const pick =
      cands.find((c) => c.r.state === "warming" && c.m.state === "ready" && ctx.control.isLinked(c.m.id)) ??
      cands.find((c) => c.r.state === "paused" && c.m.state === "paused");
    if (!pick) return null;
    dropSpareRow(pick.m.id);
    return ctx.control.updateMachine(pick.m.id, { teamId, name: `chat-${pick.m.id.slice(2, 10)}`, lastActiveAt: Date.now() });
  };

  // ---------- snapshots ----------

  const snapshotInfo = (r: SnapshotRow): SnapshotInfo => ({
    id: r.id,
    machineId: r.machine_id,
    name: r.name,
    size: r.size as MachineSize,
    teamId: r.team_id,
    createdAt: r.created_at,
    createdBy: r.created_by,
  });

  const snapshotFor = (id: string, p: Principal | null): SnapshotInfo => {
    const r = ctx.sql.get<SnapshotRow>("SELECT * FROM lifecycle_snapshots WHERE id = ?", id);
    if (!r || !visibleTo(p, r.team_id)) throw new HttpError(404, "no such snapshot");
    return snapshotInfo(r);
  };

  const takeSnapshot = async (m: MachineInfo, name: string | undefined, p: Principal | null): Promise<SnapshotInfo> => {
    if (!ctx.driver.capabilities.snapshot) throw new HttpError(501, `the ${ctx.driver.name} driver has no snapshots`);
    const { snapshotId } = await snapshotMachine(ctx, m.id);
    const s: SnapshotInfo = {
      id: snapshotId,
      machineId: m.id,
      name: cleanName(name ?? `${m.name}-${new Date().toISOString().slice(0, 19)}`),
      size: m.size,
      teamId: m.teamId ?? null,
      createdAt: Date.now(),
      createdBy: p?.userId ?? null,
    };
    ctx.sql.run(
      "INSERT OR REPLACE INTO lifecycle_snapshots (id, machine_id, team_id, name, size, created_at, created_by) VALUES (?, ?, ?, ?, ?, ?, ?)",
      s.id,
      s.machineId,
      s.teamId,
      s.name,
      s.size,
      s.createdAt,
      s.createdBy,
    );
    return s;
  };

  const dropSnapshot = async (id: string) => {
    await ctx.driver.deleteSnapshot?.(id);
    ctx.sql.run("DELETE FROM lifecycle_snapshots WHERE id = ?", id);
  };

  // ---------- helpers ----------

  const cleanName = (v: unknown): string => {
    const name = typeof v === "string" ? v.trim() : "";
    // biome-ignore lint/suspicious/noControlCharactersInRegex: control characters are what this rejects
    if (!name || name.length > 64 || /[\u0000-\u001f\u007f]/.test(name)) throw new HttpError(400, "name must be 1 to 64 characters, with no control characters");
    return name;
  };

  /** A machine the principal owns: visible, not a pool machine and not a spare. */
  const machineFor = (id: string, p: Principal | null): MachineInfo => {
    const m = ctx.control.getMachine(id);
    if (!m || m.pooled || m.teamId === SPARE_TEAM || !visibleTo(p, m.teamId)) throw new HttpError(404, "not found");
    return m;
  };

  const busy = (id: string) => ctx.control.listThreads(null).some((t) => t.machineId === id && t.status === "working");

  const keepUntil = (id: string) =>
    ctx.sql.get<{ keep_until: number }>("SELECT keep_until FROM lifecycle_keep WHERE machine_id = ?", id)?.keep_until ?? null;

  const lifecycleOf = (m: MachineInfo): MachineLifecycleResponse => ({ machine: m, keepUntil: m.keep ? keepUntil(m.id) : null });

  const time = (at: unknown, inMs: unknown, field: string): number | null | undefined => {
    if (at === null || inMs === null) return null;
    if (at !== undefined) {
      if (typeof at !== "number" || !Number.isFinite(at)) throw new HttpError(400, `${field} must be a time in ms`);
      return at;
    }
    if (inMs !== undefined) {
      if (typeof inMs !== "number" || !Number.isFinite(inMs) || inMs <= 0) throw new HttpError(400, `${field} needs a duration above 0 ms`);
      return Date.now() + inMs;
    }
    return undefined;
  };

  const body = async <T>(req: Request): Promise<T> => {
    const b = await req.json().catch(() => ({}));
    return (b && typeof b === "object" ? b : {}) as T;
  };

  /** Route wrapper: an HttpError becomes its status; anything else a 400 with the message. */
  const route =
    (fn: (req: RouteRequest, rc: RequestCtx) => Response | Promise<Response>): RouteHandler =>
    async (req, rc) => {
      try {
        return await fn(req, rc);
      } catch (e) {
        return json({ error: (e as Error).message }, e instanceof HttpError ? e.status : 400);
      }
    };

  // ---------- sweep ----------

  const sweep = async (now = Date.now()) => {
    if (sweeping || stopped) return;
    sweeping = true;
    try {
      for (const r of ctx.sql.all<{ machine_id: string; keep_until: number }>("SELECT machine_id, keep_until FROM lifecycle_keep")) {
        const m = ctx.control.getMachine(r.machine_id);
        if (m && r.keep_until > now) continue;
        ctx.sql.run("DELETE FROM lifecycle_keep WHERE machine_id = ?", r.machine_id);
        if (m?.keep) ctx.control.updateMachine(m.id, { keep: false, lastActiveAt: now }); // idle time counts from here
      }
      for (const m of ctx.control.listMachines(null)) {
        if (m.pooled || m.teamId === SPARE_TEAM || !m.ttlAt || m.ttlAt > now) continue;
        if (m.state === "creating" || busy(m.id)) continue; // a running turn finishes first
        await ctx.control.deleteMachine(m.id).catch((e) => console.error(`lifecycle: ttl delete ${m.id} failed: ${(e as Error).message}`));
      }
      refillSpares();
    } finally {
      sweeping = false;
    }
  };

  return {
    name: "machines-lifecycle",
    sweep,

    init(c) {
      timer?.();
      if (firstRefill) clearTimeout(firstRefill);
      ctx = c;
      stopped = false;
      sparesInFlight.clear();
      ctx.sql.exec(`
        CREATE TABLE IF NOT EXISTS lifecycle_snapshots (id TEXT PRIMARY KEY, machine_id TEXT NOT NULL, team_id TEXT, name TEXT NOT NULL,
          size TEXT NOT NULL, created_at INTEGER NOT NULL, created_by TEXT);
        CREATE TABLE IF NOT EXISTS lifecycle_keep (machine_id TEXT PRIMARY KEY, keep_until INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS lifecycle_caps (team_id TEXT PRIMARY KEY, max_machines INTEGER, max_running INTEGER);
        CREATE TABLE IF NOT EXISTS lifecycle_spares (machine_id TEXT PRIMARY KEY, size TEXT NOT NULL, state TEXT NOT NULL);
      `);
      // A spare that was still warming when the control plane stopped never got paused: replace it.
      for (const r of spareRows()) {
        if (r.state === "paused" && ctx.control.getMachine(r.machine_id)?.state === "paused") continue;
        dropSpareRow(r.machine_id);
        if (ctx.control.getMachine(r.machine_id)) void ctx.control.deleteMachine(r.machine_id).catch(() => {});
      }
      const every = Number(ctx.env.CLOUD_TS_LIFECYCLE_SWEEP_MS ?? 5000) || 5000;
      // Needed only while something can come due: a keep or a TTL, or a spare pool to hold.
      timer = ctx.timers.every(every, () => sweep(), {
        when: () =>
          wantSpares().size > 0 ||
          !!ctx.sql.get("SELECT 1 FROM lifecycle_keep LIMIT 1") ||
          !!ctx.sql.get("SELECT 1 FROM lifecycle_spares LIMIT 1") ||
          ctx.control.listMachines(null).some((m) => !!m.ttlAt),
      });
      // Not in init itself: machines can only dial home once the server listens.
      if (wantSpares().size > 0) firstRefill = setTimeout(refillSpares, Math.min(every, 50));
    },

    shutdown() {
      stopped = true;
      timer?.();
      if (firstRefill) clearTimeout(firstRefill);
      timer = firstRefill = null;
    },

    admitMachine(a: MachineAdmission) {
      if (!a.pooled) checkCaps(a.teamId, a.action);
    },

    async placeThread(req: CreateThreadRequest, principal: Principal | null) {
      if (req.machineId) return null; // a resume, if needed, is checked in admitMachine
      const teamId = principal?.teamId ?? null;
      checkCaps(teamId, "create"); // a pool claim never reaches admitMachine
      if (req.environmentId || req.usePool === false) return null;
      const size = req.size ?? "sm";
      // A running pool machine with its link up is faster than a resume: leave it to the core.
      if (ctx.control.listMachines(null).some((m) => m.pooled && m.size === size && ctx.control.isLinked(m.id))) return null;
      const m = claimSpare(size, teamId);
      if (!m) return null;
      if (m.state === "paused") await ctx.control.resumeMachine(m.id);
      refillSpares();
      return { machineId: m.id };
    },

    routes(): Routes {
      const control = ctx.control;
      return {
        // ----- rename, keep, TTL -----
        "GET /v1/machines/:id/lifecycle": route((req, rc) => json(lifecycleOf(machineFor(req.params.id!, rc.principal)))),
        "PATCH /v1/machines/:id": route(async (req, rc) => {
          const m = machineFor(req.params.id!, rc.principal);
          const b = await body<PatchMachineRequest>(req);
          const patch: Partial<MachineInfo> = {};
          if (b.name !== undefined) {
            const name = cleanName(b.name);
            const taken = control.listMachines(null).some((o) => o.id !== m.id && !o.pooled && (o.teamId ?? null) === (m.teamId ?? null) && o.name === name);
            if (taken) throw new HttpError(409, `a machine named ${name} already exists`);
            patch.name = name;
          }
          if (b.keep !== undefined && typeof b.keep !== "boolean") throw new HttpError(400, "keep must be true or false");
          const until = time(b.keepUntil, b.keepForMs, "keepUntil");
          if (until && b.keep === false) throw new HttpError(400, "keep: false cannot have an expiry");
          const ttlAt = time(b.ttlAt, b.ttlMs, "ttlAt");
          if (ttlAt !== undefined) patch.ttlAt = ttlAt;
          if (b.idlePauseMs !== undefined) {
            if (b.idlePauseMs !== null && (typeof b.idlePauseMs !== "number" || !Number.isFinite(b.idlePauseMs) || b.idlePauseMs < 0))
              throw new HttpError(400, "idlePauseMs must be 0 or more, or null");
            patch.idlePauseMs = b.idlePauseMs;
          }
          const keep = until ? true : b.keep;
          if (keep !== undefined) {
            patch.keep = keep;
            if (!keep) patch.lastActiveAt = Date.now(); // idle time counts from the moment keep ends
          }
          // All checks passed: write the expiry, then the record.
          if (until) ctx.sql.run("INSERT OR REPLACE INTO lifecycle_keep (machine_id, keep_until) VALUES (?, ?)", m.id, until);
          else if (until === null || keep !== undefined) ctx.sql.run("DELETE FROM lifecycle_keep WHERE machine_id = ?", m.id);
          return json(lifecycleOf(Object.keys(patch).length ? control.updateMachine(m.id, patch) : m));
        }),

        // ----- resize -----
        "POST /v1/machines/:id/resize": route(async (req, rc) => {
          const m = machineFor(req.params.id!, rc.principal);
          const { size } = await body<ResizeMachineRequest>(req);
          if (!isSize(size)) throw new HttpError(400, `size must be one of ${Object.keys(SIZES).join(", ")}`);
          if (!ctx.driver.capabilities.resize || !ctx.driver.resize) throw new HttpError(501, `the ${ctx.driver.name} driver cannot resize`);
          if (m.size === size) return json({ machine: m });
          if (m.state !== "ready" && m.state !== "paused") throw new HttpError(409, `machine is ${m.state}: try again when it is ready or paused`);
          if (busy(m.id)) throw new HttpError(409, "a turn is running on this machine");
          await ctx.driver.resize(control.providerId(m.id)!, size, control.machineOwner(m.id));
          return json({ machine: control.updateMachine(m.id, { size }) });
        }),

        // ----- snapshots -----
        "GET /v1/snapshots": route((_req, rc) => {
          const rows = ctx.sql.all<SnapshotRow>("SELECT * FROM lifecycle_snapshots ORDER BY created_at DESC, id");
          return json({ snapshots: rows.filter((r) => visibleTo(rc.principal, r.team_id)).map(snapshotInfo) });
        }),
        "GET /v1/machines/:id/snapshots": route((req, rc) => {
          const m = machineFor(req.params.id!, rc.principal);
          const rows = ctx.sql.all<SnapshotRow>("SELECT * FROM lifecycle_snapshots WHERE machine_id = ? ORDER BY created_at DESC, id", m.id);
          return json({ snapshots: rows.map(snapshotInfo) });
        }),
        // More specific than the core's `/:action`, so it wins: the same call, now recorded.
        "POST /v1/machines/:id/snapshot": route(async (req, rc) => {
          const m = machineFor(req.params.id!, rc.principal);
          const b = await body<CreateSnapshotRequest>(req);
          const snapshot = await takeSnapshot(m, b.name, rc.principal);
          return json({ snapshot, snapshotId: snapshot.id });
        }),
        "DELETE /v1/snapshots/:id": route(async (req, rc) => {
          await dropSnapshot(snapshotFor(req.params.id!, rc.principal).id);
          return json({ ok: true });
        }),
        "POST /v1/snapshots/:id/machines": route(async (req, rc) => {
          const s = snapshotFor(req.params.id!, rc.principal);
          const b = await body<CreateFromSnapshotRequest>(req);
          if (b.size !== undefined && !isSize(b.size)) throw new HttpError(400, "unknown size");
          const m = await control.createMachine({
            size: b.size ?? s.size,
            name: b.name === undefined ? undefined : cleanName(b.name),
            snapshot: s.id,
            teamId: rc.principal?.teamId ?? null,
            ownerId: rc.principal?.userId ?? null,
          });
          return json({ machine: control.machineInfo(m) });
        }),
        "POST /v1/machines/:id/fork": route(async (req, rc) => {
          const src = machineFor(req.params.id!, rc.principal);
          const b = await body<ForkMachineRequest>(req);
          if (b.size !== undefined && !isSize(b.size)) throw new HttpError(400, "unknown size");
          const name = cleanName(b.name ?? `${src.name}-fork`.slice(0, 64));
          checkCaps(rc.principal?.teamId, "create"); // before the copy, not after it
          const s = await takeSnapshot(src, `${src.name}-fork`.slice(0, 64), rc.principal);
          try {
            const m = await control.createMachine({ size: b.size ?? src.size, name, snapshot: s.id, teamId: rc.principal?.teamId ?? null, ownerId: rc.principal?.userId ?? null });
            return json({ machine: control.machineInfo(m) });
          } finally {
            // The fork has its own copy; a driver that cannot delete snapshots keeps it listed.
            if (ctx.driver.deleteSnapshot) await dropSnapshot(s.id).catch(() => {});
          }
        }),
        "POST /v1/machines/:id/restore": route(async (req, rc) => {
          const old = machineFor(req.params.id!, rc.principal);
          const b = await body<RestoreMachineRequest>(req);
          if (typeof b.snapshotId !== "string") throw new HttpError(400, "snapshotId is required");
          const s = snapshotFor(b.snapshotId, rc.principal);
          if (!b.keepOriginal && busy(old.id)) throw new HttpError(409, "a turn is running on this machine");
          const opts = { size: old.size, name: b.keepOriginal ? `${old.name}-restored`.slice(0, 64) : old.name, snapshot: s.id, teamId: old.teamId ?? null, ownerId: rc.principal?.userId ?? null };
          // The replacement takes the original's place, so it does not count against the caps.
          bypassCaps = !b.keepOriginal;
          let created: ReturnType<typeof control.createMachine>;
          try {
            created = control.createMachine(opts); // caps are checked before its first await
          } finally {
            bypassCaps = false;
          }
          const m = await created;
          const until = old.keep ? keepUntil(old.id) : null;
          if (until) ctx.sql.run("INSERT OR REPLACE INTO lifecycle_keep (machine_id, keep_until) VALUES (?, ?)", m.id, until);
          const machine = control.updateMachine(m.id, { keep: old.keep, ttlAt: old.ttlAt, idlePauseMs: old.idlePauseMs, environmentId: old.environmentId });
          if (!b.keepOriginal) {
            // The replacement is the same machine to its people: its threads and snapshots follow it to the new id.
            for (const t of control.listThreads()) if (t.machineId === old.id) control.updateThread(t.id, { machineId: m.id });
            ctx.sql.run("UPDATE lifecycle_snapshots SET machine_id = ? WHERE machine_id = ?", m.id, old.id);
            await control.deleteMachine(old.id);
          }
          return json({ machine, replaced: b.keepOriginal ? null : old.id });
        }),

        // ----- caps -----
        "GET /v1/limits": route((_req, rc) => {
          const teamId = rc.principal?.teamId ?? "";
          return json({ teamId, caps: capsFor(teamId), usage: usage(teamId) } satisfies LimitsResponse);
        }),
        "PUT /v1/teams/:teamId/limits": route(async (req, rc) => {
          const p = rc.principal;
          // Caps are the operator's to set: a service principal, or the single local admin.
          if (!p || !(p.kind === "service" || (p.role === "admin" && p.userId === "local" && p.teamId === "local")))
            throw new HttpError(403, "only an operator can change limits");
          const teamId = req.params.teamId!;
          const b = await body<Partial<MachineCaps>>(req);
          const cur = ctx.sql.get<{ max_machines: number | null; max_running: number | null }>(
            "SELECT max_machines, max_running FROM lifecycle_caps WHERE team_id = ?",
            teamId,
          );
          const maxMachines = b.maxMachines === undefined ? (cur?.max_machines ?? null) : capNumber(b.maxMachines, "maxMachines");
          const maxRunning = b.maxRunning === undefined ? (cur?.max_running ?? null) : capNumber(b.maxRunning, "maxRunning");
          ctx.sql.run("INSERT OR REPLACE INTO lifecycle_caps (team_id, max_machines, max_running) VALUES (?, ?, ?)", teamId, maxMachines, maxRunning);
          return json({ teamId, caps: capsFor(teamId), usage: usage(teamId) } satisfies LimitsResponse);
        }),

        // ----- spares -----
        "GET /v1/spares": route(() => {
          const out: SparesResponse["spares"] = {};
          const at = (size: string) => (out[size as MachineSize] ??= { running: 0, paused: 0, warming: 0, wantPaused: 0 });
          for (const m of control.listMachines(null)) if (m.pooled) at(m.size).running++;
          for (const r of spareRows()) if (control.getMachine(r.machine_id)) at(r.size)[r.state]++;
          for (const [size, want] of wantSpares()) if (isSize(size)) at(size).wantPaused = want;
          return json({ spares: out } satisfies SparesResponse);
        }),
      };
    },
  };
}

/** Listed in FEATURES: one instance per control plane (see per-control.ts). */
export const machinesLifecycleFeature = perControl(machinesLifecycle);
