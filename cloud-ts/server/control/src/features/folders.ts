import type { Ext } from "@cloud-ts/protocol";
import type {
  FolderArrived,
  FolderManifest,
  FolderProjection,
  FolderPutRequest,
  FolderStart,
  MachineFolderProjectRequest,
  MachineFolderRestoreRequest,
  MachineFolderRestoreResponse,
  ProjectionAsk,
  ProjectionErrorCode,
  ProjectionFetch,
} from "@cloud-ts/protocol/ext/folder";
import { FOLDER_MAX_BYTES, FOLDER_NS, PROJECTION_BULK_FILES, PROJECTION_FETCH_MS, PROJECTION_FORGOT_PATHS, PROJECTION_READ_BYTES, folderHomeParts } from "@cloud-ts/protocol/ext/folder";
import { perControl } from "./per-control.ts";
import type { Feature, FeatureCtx, LiveClient, RequestCtx } from "./types.ts";

// A folder of the person's computer as a new thread's working folder (protocol/src/ext/folder.ts).
//
// The thread names the folder (`CreateThreadRequest.folder`) and is placed at once; the client
// streams the folder's chunks into the move feature's chunk store meanwhile and posts the
// manifest here. Before the harness starts (stage "folder") this waits for the manifest, has
// the machine fetch and unpack the chunks over HTTP (so a VM needs no shared disk), and starts
// the session in the folder the machine made. The chunks are dropped once the folder is there.
// Needs the move feature (its chunk store and its machine chunk routes).
//
// A folder over the caps is projected instead (`{ projection }` in place of a manifest): the
// machine shows the folder and asks for each directory and each file's bytes when the agent
// first reads them. This relays those questions: the machine asks over HTTP with its link
// token, the question goes to the live socket of the person's computer that said it serves the
// folder (Ext `serve`), and the computer's answer (`POST /v1/folders/:id/answers/:req`) is the
// HTTP answer the machine was waiting for. Only the machine the folder's thread runs on may
// ask, and only a socket of the folder's owner may serve it. Nothing is stored here.

const json = (v: unknown, status = 200) => Response.json(v, { status });
const fail = (status: number, code: string, message: string) => json({ error: message, code }, status);

type Arrival = { manifest: FolderManifest } | { projection: FolderProjection } | { error: string };
/** A projected folder in use: who owns it, which machine may read it, which sockets serve it. */
type Projected = { owner: string | null; machineId: string; servers: Set<LiveClient>; waiters: Set<() => void> };
type Waiting = { id: string; done(r: Response): void; timer: ReturnType<typeof setTimeout> };
type Pending = {
  owner: string | null;
  at: number;
  arrived?: Arrival;
  wait?: (a: Arrival) => void;
};

/** Max early `serve` folder ids kept before a thread starts (prevents unbounded memory from stale/invalid ids). */
const EARLY_SERVE_MAX = 4096;

function normalizeProjection(pr: FolderProjection | undefined): FolderProjection | null {
  if (!pr || pr.v !== 1 || typeof pr.name !== "string" || !pr.name || pr.name.includes("/") || pr.name === "." || pr.name === ".." || pr.root?.t !== "d") return null;
  const home = folderHomeParts(pr.home) ? (pr.home as string) : undefined;
  return {
    v: 1,
    name: pr.name,
    ...(home ? { home } : {}),
    root: { n: "", t: "d", m: Number(pr.root.m) & 0o7777, s: 0, mt: Number(pr.root.mt) || 0 },
    ...(pr.fold === true ? { fold: true } : {}),
  };
}

export type FoldersOptions = {
  /** How long a start waits for the client to finish the upload. */
  waitMs?: number;
  /** How long the machine may take to fetch and unpack the folder. */
  restoreMs?: number;
  /** How long a projected folder's question waits for the person's computer. */
  fetchMs?: number;
};

export function foldersFeature(o: FoldersOptions = {}): Feature {
  let ctx!: FeatureCtx;
  const waitMs = o.waitMs ?? 10 * 60_000;
  const restoreMs = o.restoreMs ?? 10 * 60_000;
  const pending = new Map<string, Pending>();
  const projected = new Map<string, Projected>();
  /** Sockets that said they serve a folder before its start bound it to a machine (socket -> principal owner). */
  const early = new Map<string, Map<LiveClient, string | null>>();
  const waiting = new Map<string, Waiting>();
  const fetchMs = o.fetchMs ?? PROJECTION_FETCH_MS;
  /** Said in the chat's events once the folder is on the machine: a client reads how it came (`cloud status`, `start-chat --wait`). */
  const arrived = (threadId: string, how: FolderArrived) => ctx.control.append(threadId, { t: "raw", kind: FOLDER_NS, data: how });
  const errno = (code: ProjectionErrorCode, status: number, message: string) => json({ error: message, code }, status);
  const okPath = (p: unknown): p is string => typeof p === "string" && p.length <= 16_384 && (p === "" || p.split("/").every((x) => x && x !== "." && x !== ".." && !x.includes("\0")));

  function takeEarlyServers(id: string, owner: string | null): Set<LiveClient> {
    const map = early.get(id);
    early.delete(id);
    const servers = new Set<LiveClient>();
    if (map) for (const [c, who] of map) if (who === owner) servers.add(c);
    return servers;
  }

  function loadProjected(id: string): Projected | undefined {
    let p = projected.get(id);
    if (!p) {
      const row = ctx.sql.get<{ owner: string | null; machine_id: string }>("SELECT owner, machine_id FROM folder_projections WHERE id = ?", id);
      if (row) projected.set(id, (p = { owner: row.owner, machineId: row.machine_id, servers: takeEarlyServers(id, row.owner), waiters: new Set() }));
    }
    return p;
  }

  /** The machine's question, held until the computer answers or the wait runs out. */
  async function relay(id: string, p: Projected, ask: ProjectionFetch): Promise<Response> {
    // A computer that is reconnecting (or has not said `serve` yet, right after the start) is waited for briefly,
    // waking immediately when `serve` arrives instead of polling.
    if (!p.servers.size) {
      const wait = Math.min(fetchMs, 4000);
      await new Promise<void>((resolve) => {
        const done = () => {
          clearTimeout(timer);
          p.waiters.delete(done);
          resolve();
        };
        const timer = setTimeout(done, wait);
        p.waiters.add(done);
      });
    }
    const server = p.servers.values().next().value;
    if (!server) return errno("EIO", 503, "the person's computer is not connected");
    const req = `q${crypto.randomUUID().replace(/-/g, "")}`;
    return new Promise<Response>((resolve) => {
      const timer = setTimeout(() => {
        waiting.delete(req);
        // If the pinned server timed out and another socket also serves this folder, demote it so the next call fails over.
        if (p.servers.size > 1 && p.servers.has(server)) {
          p.servers.delete(server);
          p.servers.add(server);
        }
        resolve(errno("EIO", 504, "the person's computer did not answer in time"));
      }, fetchMs);
      waiting.set(req, { id, done: resolve, timer });
      server.send({ op: "ext", ns: FOLDER_NS, type: "fetch", body: { ...ask, req, id } satisfies ProjectionAsk });
    });
  }

  function isMachine(rc: RequestCtx, machineId: string): boolean {
    const given = rc.url.searchParams.get("machine") ?? "";
    const tok = ctx.control.machineToken(given);
    return given === machineId && !!tok && tok === rc.url.searchParams.get("token");
  }

  /**
   * A folder that came before its start is also written down: the upload and the start are two requests,
   * and a runtime that drops memory in between (edge) must still find what came.
   */
  const stored = (id: string): Pending | undefined => {
    const p = pending.get(id);
    if (p) return p;
    const row = ctx.sql.get<{ owner: string | null; at: number; arrival: string }>("SELECT owner, at, arrival FROM folder_arrivals WHERE id = ?", id);
    if (!row) return undefined;
    const back: Pending = { owner: row.owner, at: row.at, arrived: JSON.parse(row.arrival) as Arrival };
    pending.set(id, back);
    return back;
  };
  const forget = (id: string) => {
    pending.delete(id);
    ctx.sql.run("DELETE FROM folder_arrivals WHERE id = ?", id);
  };
  const entry = (id: string, owner: string | null): Pending => {
    let p = stored(id);
    if (!p) {
      // Folders whose start never came (or never finished) are forgotten after the wait.
      for (const [k, x] of pending) if (!x.wait && Date.now() - x.at > waitMs) pending.delete(k);
      ctx.sql.run("DELETE FROM folder_arrivals WHERE at < ?", Date.now() - waitMs);
      pending.set(id, (p = { owner, at: Date.now() }));
    }
    return p;
  };

  const shas = (m: FolderManifest) => m.payload.chunks;
  const hasBlob = (sha: string) => !!ctx.sql.get<{ sha: string }>("SELECT sha FROM move_blobs WHERE sha = ?", sha);

  function check(m: FolderManifest | undefined): string | null {
    if (!m || m.v !== 1 || (m.kind !== "git" && m.kind !== "files") || !m.payload || !Array.isArray(m.payload.chunks)) return "bad folder manifest";
    if (typeof m.name !== "string" || !m.name || m.name.includes("/") || m.name === "." || m.name === "..") return "bad folder name";
    if (m.kind === "git" && !m.git) return "a git folder without its commits";
    if (m.payload.size > FOLDER_MAX_BYTES) return "the folder is larger than a start may bring";
    const lost = shas(m).find((s) => !hasBlob(s));
    return lost ? `chunk ${lost.slice(0, 12)} of the folder was not uploaded` : null;
  }

  /** Drop a folder's chunks, unless a move's stored copy or another folder still waiting holds them. */
  function release(m: FolderManifest) {
    const held = new Set<string>();
    for (const r of ctx.sql.all<{ id: string }>("SELECT id FROM folder_arrivals")) stored(r.id);
    for (const p of pending.values()) if (p.arrived && "manifest" in p.arrived) for (const s of shas(p.arrived.manifest)) held.add(s);
    for (const sha of new Set(shas(m))) {
      if (held.has(sha)) continue;
      ctx.sql.run("DELETE FROM move_blobs WHERE sha = ? AND sha NOT IN (SELECT sha FROM move_transfer_blobs)", sha);
    }
  }

  function arrive(id: string, a: Arrival) {
    const p = pending.get(id)!;
    p.arrived = a;
    // A start that is already waiting takes it from memory; one that has not come yet reads it back.
    if (p.wait) p.wait(a);
    else ctx.sql.run("INSERT OR REPLACE INTO folder_arrivals (id, owner, at, arrival) VALUES (?, ?, ?, ?)", id, p.owner, p.at, JSON.stringify(a));
  }

  return {
    name: "folders",
    // Which folders a socket serves is its standing state: kept with the socket where memory is dropped.
    stickyExt: { ns: FOLDER_NS, keep: ["serve"] },
    init(c) {
      ctx = c;
      c.sql.exec("CREATE TABLE IF NOT EXISTS folder_projections (id TEXT PRIMARY KEY, owner TEXT, machine_id TEXT NOT NULL, name TEXT NOT NULL, created_at INTEGER NOT NULL)");
      c.sql.exec("CREATE TABLE IF NOT EXISTS folder_arrivals (id TEXT PRIMARY KEY, owner TEXT, at INTEGER NOT NULL, arrival TEXT NOT NULL)");
    },
    onClientExt(client, msg: Ext) {
      if (msg.ns !== FOLDER_NS || (msg.type !== "serve" && msg.type !== "changed")) return;
      const ids = (msg.body as { ids?: unknown })?.ids;
      if (!Array.isArray(ids)) return;
      const owner = client.principal?.userId ?? null;
      // Something changed in a folder on its owner's computer: its machine is told, and asks what. A machine
      // that is asleep or not linked is not woken for it; it asks by itself when the folder is next used.
      if (msg.type === "changed") {
        for (const id of ids.slice(0, 256)) {
          if (typeof id !== "string") continue;
          const p = loadProjected(id);
          if (p && p.owner === owner) {
            const active = p.servers.values().next().value;
            // Ignore startup `changed` wakes from secondary bridge sockets while a pinned active server already serves the folder.
            if (active && active !== client) continue;
            ctx.sendToMachine(p.machineId, { op: "ext", ns: FOLDER_NS, type: "changed", body: { id } });
          }
        }
        return;
      }
      for (const id of ids.slice(0, 256)) {
        if (typeof id !== "string") continue;
        const p = loadProjected(id);
        if (p) {
          if (p.owner === owner) {
            // Keep the active server pinned across periodic `serve` heartbeats and secondary tabs so `ProjectionSource`
            // keeps one epoch, `sent` set, and `ready` lookahead instead of ping-ponging `{ all: true }` every 5s.
            if (!p.servers.has(client)) p.servers.add(client);
            for (const wake of [...p.waiters]) wake();
          }
          continue;
        }
        // Not started yet: hold by (id, owner) so a `serve` sent before `createThread` or `POST /v1/folders/:id`
        // is already registered when `beforeSessionStart` binds the folder for the same owner.
        const w = stored(id);
        if (w && w.owner !== owner) continue;
        let map = early.get(id);
        if (!map) {
          if (early.size >= EARLY_SERVE_MAX) early.delete(early.keys().next().value!);
          early.set(id, (map = new Map()));
        }
        if (!map.has(client)) map.set(client, owner);
      }
    },
    onClientClose(client) {
      for (const p of projected.values()) p.servers.delete(client);
      for (const [id, map] of early) {
        map.delete(client);
        if (!map.size) early.delete(id);
      }
    },
    routes: () => ({
      "POST /v1/folders/:id": async (req, rc) => {
        const id = req.params.id!;
        if (!/^[A-Za-z0-9_-]{8,80}$/.test(id)) return fail(400, "bad_request", "bad folder id");
        const owner = rc.principal?.userId ?? null;
        const p = entry(id, owner);
        if (p.owner !== owner) return fail(404, "not_found", "no such folder");
        if (p.arrived) return fail(409, "arrived", "this folder already came");
        const b = (await req.json().catch(() => ({}))) as FolderPutRequest;
        if ("error" in b && typeof b.error === "string") {
          arrive(id, { error: b.error.slice(0, 2000) });
          return json({ ok: true });
        }
        const pr = (b as { projection?: FolderProjection }).projection;
        if (pr) {
          const norm = normalizeProjection(pr);
          if (!norm) {
            arrive(id, { error: "bad folder projection" });
            return fail(400, "bad_projection", "bad folder projection");
          }
          // Already bound inline via `CreateThreadRequest.folder.projection`: accept the backwards-compat POST cleanly
          // and drop the pending entry created above.
          const existing = loadProjected(id);
          if (existing && existing.owner === owner) {
            forget(id);
            return json({ ok: true });
          }
          arrive(id, { projection: norm });
          return json({ ok: true });
        }
        const m = (b as { manifest?: FolderManifest }).manifest;
        const bad = check(m);
        if (bad) {
          arrive(id, { error: bad });
          return fail(400, "bad_manifest", bad);
        }
        arrive(id, { manifest: m! });
        return json({ ok: true });
      },
      // The machine's questions about a projected folder, with its link token.
      "POST /v1/folders/machine/:id/fetch": {
        public: true,
        handler: async (req, rc) => {
          const id = req.params.id!;
          const p = loadProjected(id);
          if (!p || !isMachine(rc, p.machineId)) return fail(403, "forbidden", "forbidden");
          const b = (await req.json().catch(() => ({}))) as { op?: unknown; path?: unknown; off?: unknown; len?: unknown };
          const path = b.path;
          if (b.op !== "changes" && !okPath(path)) return errno("ENOENT", 400, "bad path");
          rc.setIdleTimeout?.(Math.ceil(fetchMs / 1000) + 5);
          if (b.op === "list") {
            const forgot = Array.isArray((b as { forgot?: unknown }).forgot) ? ((b as { forgot: unknown[] }).forgot.filter((f) => f === "" || okPath(f)) as string[]).slice(0, PROJECTION_FORGOT_PATHS) : [];
            const walk = (b as { walk?: unknown }).walk;
            const only = (b as { only?: unknown }).only === true;
            return relay(id, p, { op: "list", path: path as string, ...(forgot.length ? { forgot } : {}), ...(walk === "deep" || walk === "wide" ? { walk } : {}), ...(only ? { only } : {}) });
          }
          // What changed on the computer since the machine last asked: the machine reads those directories again.
          if (b.op === "changes") {
            const since = (b as { since?: unknown }).since;
            return relay(id, p, { op: "changes", since: typeof since === "string" && since.length <= 64 ? since : "" });
          }
          if (b.op === "read" && Number.isSafeInteger(b.off) && Number.isSafeInteger(b.len) && (b.off as number) >= 0 && (b.len as number) >= 0)
            return relay(id, p, { op: "read", path: path as string, off: b.off as number, len: Math.min(b.len as number, PROJECTION_READ_BYTES) });
          if (b.op === "bulk" && b.path === "" && Array.isArray((b as { paths?: unknown }).paths)) {
            const paths = ((b as { paths: unknown[] }).paths.filter((x) => x !== "" && okPath(x)) as string[]).slice(0, PROJECTION_BULK_FILES);
            if (paths.length) return relay(id, p, { op: "bulk", path: "", paths });
          }
          return errno("EIO", 400, "bad fetch");
        },
      },
      // The computer's answer to one question: the listing as JSON, the bytes as they are, or `?error=`.
      "POST /v1/folders/:id/answers/:req": async (req, rc) => {
        const w = waiting.get(req.params.req!);
        const p = loadProjected(req.params.id!);
        if (!w || !p || w.id !== req.params.id || p.owner !== (rc.principal?.userId ?? null)) return fail(404, "not_found", "no such question");
        waiting.delete(req.params.req!);
        clearTimeout(w.timer);
        const code = rc.url.searchParams.get("error");
        if (code) w.done(errno((["ENOENT", "ENOTDIR", "EISDIR", "EACCES"].includes(code) ? code : "EIO") as ProjectionErrorCode, code === "EIO" ? 502 : 404, "the person's computer could not read it"));
        else {
          // `enc=gzip`: the body is packed (a listing); it is passed on as it came, and the machine's fetch unpacks it.
          const packed = rc.url.searchParams.get("enc") === "gzip";
          // `encodeBody: "manual"`: on the edge (a Worker) a body that says it is gzip is packed again unless told it
          // already is, and the machine then read gzip where it expected a listing. Elsewhere the field means nothing.
          const init = { headers: { "content-type": packed ? "application/json" : "application/octet-stream", ...(packed ? { "content-encoding": "gzip" } : {}) }, ...(packed ? { encodeBody: "manual" } : {}) };
          w.done(new Response(await req.arrayBuffer(), init as ResponseInit));
        }
        return json({ ok: true });
      },
    }),
    async beforeSessionStart({ thread, machine, req }) {
      const f = req.folder as FolderStart | undefined;
      if (!f || typeof f.id !== "string") return;
      ctx.control.append(thread.id, { t: "status", status: "starting", detail: "folder" });
      const owner = thread.createdBy ?? null;
      const inline = f.projection ? normalizeProjection(f.projection) : null;
      const p = inline ? null : entry(f.id, owner);
      if (p && p.owner !== owner) throw new Error("the folder belongs to someone else");
      try {
        const a: Arrival = inline
          ? { projection: inline }
          : (p!.arrived ??
            (await new Promise<Arrival>((resolve) => {
              const t = setTimeout(() => resolve({ error: "the folder did not arrive in time" }), waitMs);
              p!.wait = (x) => {
                clearTimeout(t);
                resolve(x);
              };
            })));
        if ("error" in a) throw new Error(`The folder ${f.name} could not be brought to the machine: ${a.error}`);
        if ("projection" in a) {
          projected.set(f.id, { owner, machineId: machine.id, servers: takeEarlyServers(f.id, owner), waiters: new Set() });
          ctx.sql.run("INSERT OR REPLACE INTO folder_projections (id, owner, machine_id, name, created_at) VALUES (?, ?, ?, ?, ?)", f.id, owner, machine.id, a.projection.name, Date.now());
          const ask: MachineFolderProjectRequest = { sessionId: thread.sessionId, id: f.id, projection: a.projection };
          const r = await ctx.requestMachine<MachineFolderRestoreResponse>(machine.id, FOLDER_NS, "project", ask, restoreMs);
          arrived(thread.id, { mode: "projected", transport: r.transport === "9p" || r.transport === "nfs4" ? r.transport : null });
          return { cwd: r.cwd };
        }
        const body: MachineFolderRestoreRequest = { sessionId: thread.sessionId, manifest: a.manifest };
        const r = await ctx.requestMachine<MachineFolderRestoreResponse>(machine.id, FOLDER_NS, "restore", body, restoreMs);
        forget(f.id);
        release(a.manifest);
        arrived(thread.id, { mode: "copied" });
        return { cwd: r.cwd };
      } finally {
        forget(f.id);
      }
    },
  };
}

/** Listed in FEATURES: one instance per control plane (see per-control.ts). */
export const folders = perControl(() => foldersFeature());
