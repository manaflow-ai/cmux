import type { AgentKind, FromControl, FromMachine, Principal, ToControl, ToMachine, TermSeq } from "@cloud-ts/protocol";
import { newId, parse, PROTOCOL_VERSION } from "@cloud-ts/protocol";
import { binFrame } from "@cloud-ts/protocol/ext/bin";
import { parsePool } from "../../control/src/config.ts";
import { Control, type SentAgain, type Subscriber, type TermAsk, type ControlOpts } from "../../control/src/control.ts";
import { Store } from "../../control/src/db.ts";
import { NoDriver, RemoteDriver } from "../../control/src/drivers/remote.ts";
import type { MachineDriver } from "../../control/src/drivers/types.ts";
import { FEATURES } from "../../control/src/features/index.ts";
import type { Feature } from "../../control/src/features/types.ts";
import { authenticate, buildRoutes, dispatch } from "../../control/src/http.ts";
import { handleLive } from "../../control/src/live.ts";
import { EdgeRuntime } from "./alarms.ts";
import { type DurableObjectState, type Env, type HibernatableSocket, stringEnv, upgradeResponse } from "./cf.ts";
import { DoSql } from "./sql.ts";
import type { Vars } from "./teams.ts";

export const TEAM_HEADER = "x-cloud-ts-team";
export const PRINCIPAL_HEADER = "x-cloud-ts-principal";

export type TeamConfig = {
  /** Default: FEATURES from features/index.ts, minus those whose `runtimes` leave out "edge". */
  features?: Feature[];
  /** Default: `RemoteDriver` at CLOUD_TS_DRIVER_URL, else a driver that refuses to create. */
  driver?: (env: Vars) => MachineDriver;
  /** `ControlOpts.signIn`: a mark of the sign-in of the request being served, for a driver that acts as the person. */
  signIn?: () => string | undefined;
  /** `ControlOpts.onSentAgain`, for a host that counts them: the edge has no `log`. */
  onSentAgain?: (what: SentAgain) => void;
  /** `ControlOpts.agentBuild`: the agent this host puts on a machine at every wake. */
  agentBuild?: string;
  /** `ControlOpts.agentBeside`. */
  agentBeside?: boolean;
  /** `ControlOpts.onAgent`. */
  onAgent?: ControlOpts["onAgent"];
};

type Link = ReturnType<Control["onMachineOpen"]>;
type Warm = Partial<Record<AgentKind, number>>;

// What a socket remembers across hibernation (the platform stores it with the socket).
type MachineAtt = { k: "m"; id: string; hello?: boolean; warm?: Warm; takesOnce?: boolean; typesOnce?: boolean; build?: string; makesRoom?: boolean };
type LiveAtt = {
  k: "c";
  /** The socket's name: what features store their per-socket state under (stream channels, standing registrations). */
  id: string;
  p: Principal | null;
  all?: boolean;
  subs?: string[];
  /**
   * `counts`: its client counts its output (`term.open` with `has`). `ask`: opened without waking its machine
   * (`wake: false`), which has said nothing of it since.
   */
  terms?: { termId: string; machineId: string; out?: TermSeq; ask?: TermAsk; counts?: true }[];
  over?: boolean; // too much to remember: on a wake-up the socket is closed and the client re-subscribes by seq
};
/**
 * Too large, it goes without how far each terminal's output came: what is lost of those with a link stays lost then. An
 * older place must not stay behind instead, or the client gets again what it has.
 */
const fitting = (att: LiveAtt): LiveAtt =>
  JSON.stringify(att).length <= ATTACHMENT_LIMIT ? att : { ...att, terms: att.terms?.map(({ out: _, ...t }) => t) };
type Att = MachineAtt | LiveAtt;

const ATTACHMENT_LIMIT = 1900; // bytes; the platform allows about 2 KiB per socket
const OUT_SAVE_MS = 250;
const RESUBSCRIBE = 4001;
/** A standing registration larger than this is not kept: its socket is closed on the next wake-up and registers again. */
const STICKY_LIMIT = 256 * 1024;

/** Joins a token or state this object issued to the object's name, for the stateless front (worker.ts `taggedTeam`). */
export const ROUTE_TAG = "~";

/** The bytes of a frame as their own buffer (a view into a larger one would send its neighbours too). */
const buffer = (b: Uint8Array): ArrayBuffer => b.buffer.slice(b.byteOffset, b.byteOffset + b.byteLength) as ArrayBuffer;

function defaultDriver(env: Vars): MachineDriver {
  if (env.CLOUD_TS_DRIVER_URL) return new RemoteDriver({ url: env.CLOUD_TS_DRIVER_URL, token: env.CLOUD_TS_DRIVER_TOKEN });
  return new NoDriver();
}

/**
 * One team's control plane as a Durable Object: the unchanged `Control` core on the object's
 * SQLite, HTTP through the shared route table, and both socket kinds (machine links, live
 * clients) accepted as hibernatable sockets.
 *
 * Memory can be dropped whenever the object is idle, while its sockets stay connected. So
 * nothing that matters lives only in memory:
 * - machines, threads and the event log are in SQLite, and an event is written before it is
 *   sent (`syncAppend`), so the log is always ahead of every client;
 * - `lastSeq` is read back from the log on a wake-up (db.ts), so a stream that continues
 *   after hibernation carries on at the next seq;
 * - each socket carries its own re-attach state (who it is, what it subscribed to), and the
 *   constructor adopts every connected socket back into the fresh `Control`.
 */
export function teamControlClass(cfg: TeamConfig = {}) {
  return class TeamControl {
    control!: Control;
    sql!: DoSql;
    rt!: EdgeRuntime;
    compiled!: ReturnType<typeof buildRoutes>;
    env: Vars;
    featureNames: string[] = [];
    /** ns -> the client Ext types a feature keeps as a socket's standing registration (features/types.ts stickyExt). */
    sticky = new Map<string, { keep: Set<string>; drop: Map<string, string> }>();
    links = new Map<HibernatableSocket, Link>();
    subs = new Map<HibernatableSocket, Subscriber>();
    team = "";
    origin = "";
    pooled = false;
    readonly instance = newId("do");
    readonly builtAt = Date.now();
    buildMs = 0;
    adopted = { machines: 0, clients: 0, resubscribed: 0, orphans: 0 };

    fixedPublicUrl = false;

    constructor(
      readonly state: DurableObjectState,
      rawEnv: Env,
    ) {
      this.env = stringEnv(rawEnv);
      this.fixedPublicUrl = !!this.env.CLOUD_TS_PUBLIC_URL;
      void state.blockConcurrencyWhile(() => this.build());
    }

    async build() {
      const t0 = performance.now();
      const env = this.env;
      this.sql = new DoSql(this.state.storage);
      this.rt = new EdgeRuntime(this.state.storage);
      this.sql.exec("CREATE TABLE IF NOT EXISTS edge_meta (k TEXT PRIMARY KEY, v TEXT NOT NULL) WITHOUT ROWID");
      this.sql.exec("CREATE TABLE IF NOT EXISTS edge_sticky (client_id TEXT NOT NULL, ns TEXT NOT NULL, type TEXT NOT NULL, body TEXT NOT NULL, PRIMARY KEY (client_id, ns, type)) WITHOUT ROWID");
      for (const r of this.sql.all<{ k: string; v: string }>("SELECT k, v FROM edge_meta")) {
        if (r.k === "team") this.team = r.v;
        if (r.k === "origin") this.origin = r.v;
      }
      this.publishOrigin();
      const store = new Store(this.sql, { syncAppend: true });
      const features = [this.edgeFeature(), ...(cfg.features ?? FEATURES).filter((f) => !f.runtimes || f.runtimes.includes("edge"))];
      this.featureNames = features.map((f) => f.name);
      for (const f of features)
        if (f.stickyExt) this.sticky.set(f.stickyExt.ns, { keep: new Set(f.stickyExt.keep), drop: new Map(Object.entries(f.stickyExt.drop ?? {})) });
      this.control = new Control({
        store,
        driver: cfg.driver ? cfg.driver(env) : defaultDriver(env),
        controlUrl: () => this.machineUrl(),
        pool: parsePool(env.CLOUD_TS_POOL ?? ""),
        warmAgents: env.CLOUD_TS_WARM ?? "claude:1",
        idlePauseMs: Number(env.CLOUD_TS_IDLE_PAUSE_MS ?? 5 * 60_000),
        features,
        env,
        runtime: this.rt,
        // Read when a token is made, by which time the first request has named the team.
        routeTag: () => (this.team ? `${ROUTE_TAG}${this.team}` : ""),
        socketNames: true,
        ...(env.CLOUD_TS_TERM_HOLD_MS ? { termHoldMs: Number(env.CLOUD_TS_TERM_HOLD_MS) } : {}),
        // A feature's call to this API (the MCP tools) is answered here: the front is never called back through.
        localFetch: (req) => this.fetch(req),
        ...(cfg.signIn ? { signIn: cfg.signIn } : {}),
        ...(cfg.onSentAgain ? { onSentAgain: cfg.onSentAgain } : {}),
        ...(cfg.agentBuild ? { agentBuild: cfg.agentBuild, agentBeside: cfg.agentBeside, onAgent: cfg.onAgent } : {}),
        // Counted from the platform's log: whom it kept waiting and how long, nobody's name and no machine's.
        onSpareSilent: (what) => console.log(JSON.stringify({ msg: "cloud.v2.spare_silent", ...what })),
      });
      await this.control.init();
      this.compiled = buildRoutes(this.control, this.control.ctx);
      this.adoptSockets();
      this.failOrphanedStarts();
      this.buildMs = Math.round((performance.now() - t0) * 10) / 10;
    }

    // ---------- wake-up ----------

    /** Sockets that stayed connected while memory was dropped: back into the fresh Control. */
    adoptSockets() {
      const named = new Set<string>();
      const replay: { sub: Subscriber; id: string }[] = [];
      for (const ws of this.state.getWebSockets()) {
        const att = ws.deserializeAttachment() as Att | null;
        if (!att) continue;
        if (att.k === "c" && att.id) named.add(att.id);
        if (att.k === "m") {
          if (att.hello) {
            this.linkOf(ws, att);
            this.adopted.machines++;
          }
        } else if (att.over) {
          this.adopted.resubscribed++;
          try {
            ws.close(RESUBSCRIBE, "resubscribe");
          } catch {}
        } else {
          replay.push({ sub: this.subOf(ws, att), id: att.id });
          this.adopted.clients++;
        }
      }
      // Standing registrations of sockets that are gone go; the others are said again to the fresh features,
      // without an id, so nothing is answered twice.
      for (const r of this.sql.all<{ client_id: string }>("SELECT DISTINCT client_id FROM edge_sticky"))
        if (!named.has(r.client_id)) this.sql.run("DELETE FROM edge_sticky WHERE client_id = ?", r.client_id);
      for (const { sub, id } of replay)
        for (const r of this.sql.all<{ ns: string; type: string; body: string }>("SELECT ns, type, body FROM edge_sticky WHERE client_id = ?", id)) {
          try {
            this.control.onClientExt(sub, { op: "ext", ns: r.ns, type: r.type, body: JSON.parse(r.body) });
          } catch (e) {
            console.error("cloud-ts edge: a standing registration could not be restored", e);
          }
        }
    }

    /**
     * A thread whose placement was running when memory was dropped (a deploy, an eviction)
     * has nothing left that will finish it. Say so in its log instead of leaving it
     * "starting" forever; `waitUntil` keeps this rare.
     */
    failOrphanedStarts() {
      for (const t of this.control.listThreads()) {
        if (t.status !== "starting" || t.marks.session_sent !== undefined) continue;
        this.adopted.orphans++;
        this.control.append(t.id, { t: "error", message: "The start was interrupted by a control plane restart. Send the prompt again.", code: "cloud_start_failed", details: { retryable: true } });
        this.control.updateThread(t.id, { status: "error" });
      }
    }

    linkOf(ws: HibernatableSocket, att: MachineAtt): Link {
      let link = this.links.get(ws);
      if (link) return link;
      link = this.control.onMachineOpen(
        att.id,
        (m: ToMachine) => {
          try {
            ws.send(JSON.stringify(m));
          } catch {}
        },
        // Extension byte streams (terminals, files, tunnels): binary frames, no JSON on that path.
        (frame: Uint8Array) => {
          try {
            ws.send(buffer(frame));
          } catch {}
        },
        () => {
          try {
            ws.close(4000, "silent");
          } catch {}
        },
      );
      this.links.set(ws, link);
      if (att.hello) this.control.adoptLink(att.id, link, att.warm ?? {}, att.takesOnce, att.typesOnce, att.build, att.makesRoom);
      return link;
    }

    subOf(ws: HibernatableSocket, att: LiveAtt): Subscriber {
      let sub = this.subs.get(ws);
      if (sub) return sub;
      sub = {
        id: att.id,
        principal: att.p,
        send: (m: FromControl) => {
          try {
            ws.send(JSON.stringify(m));
          } catch {}
        },
        sendBin: (ns: string, payload: Uint8Array) => {
          try {
            ws.send(buffer(binFrame(ns, payload)));
          } catch {}
        },
      };
      this.subs.set(ws, sub);
      this.control.registerClient(sub);
      this.control.adoptSubscriber(sub, { all: att.all, threads: att.subs, terms: att.terms });
      return sub;
    }

    // ---------- requests ----------

    machineUrl() {
      // A deploy's own public URL (which may carry a path before /v1: a control plane mounted under one) over the
      // origin of the last request, which a front that forwards here may have rewritten.
      const http = this.fixedPublicUrl ? this.env.CLOUD_TS_PUBLIC_URL!.replace(/\/+$/, "") : this.origin;
      const base = this.env.CLOUD_TS_PUBLIC_WS ?? `${http.replace(/^http/, "ws")}/v1/machine`;
      return `${base.replace(/\/$/, "")}/${encodeURIComponent(this.team)}`;
    }

    setMeta(k: "team" | "origin", v: string) {
      if (!v || this[k] === v) return;
      this[k] = v;
      this.sql.run("INSERT OR REPLACE INTO edge_meta (k, v) VALUES (?, ?)", k, v);
      if (k === "origin") this.publishOrigin();
    }

    /**
     * The public origin, for features that hand a machine an address of this control plane (the model route).
     * A deploy that sets CLOUD_TS_PUBLIC_URL keeps its value.
     */
    publishOrigin() {
      if (this.origin && !this.fixedPublicUrl) this.env.CLOUD_TS_PUBLIC_URL = this.origin;
    }

    /** After every event: arm timers that became needed, and keep the pool filled. */
    settle() {
      if (!this.pooled && this.team && (this.origin || this.fixedPublicUrl || this.env.CLOUD_TS_PUBLIC_WS)) {
        this.pooled = true;
        this.control.refillPool();
      } else this.control.poolAsked();
      this.rt.poke();
    }

    async fetch(req: Request): Promise<Response> {
      const url = new URL(req.url);
      this.setMeta("team", req.headers.get(TEAM_HEADER) ?? "");
      this.setMeta("origin", url.origin);
      try {
        if (url.pathname === "/v1/machine") return this.acceptMachine(req, url);
        if (url.pathname === "/v1/live") return await this.acceptLive(req);
        return (await dispatch(this.compiled, this.control, req, this.env.CLOUD_TS_API_TOKEN)) ?? new Response("not found", { status: 404 });
      } finally {
        this.settle();
      }
    }

    acceptMachine(req: Request, url: URL): Response {
      const machineId = url.searchParams.get("machine") ?? "";
      const tok = this.control.machineToken(machineId);
      if (!tok || tok !== url.searchParams.get("token")) return new Response("forbidden", { status: 403 });
      if (req.headers.get("upgrade")?.toLowerCase() !== "websocket") return new Response("expected a websocket", { status: 426 });
      const tag = `m:${machineId}`;
      for (const old of this.state.getWebSockets(tag)) {
        try {
          old.close(4000, "replaced");
        } catch {}
        // Nothing sent on it arrives from here on. What comes waits for the next link's hello.
        const link = this.links.get(old);
        if (link) this.control.onMachineReplaced(machineId, link);
      }
      const { server, response } = upgradeResponse();
      this.state.acceptWebSocket(server, [tag]);
      const att: MachineAtt = { k: "m", id: machineId };
      server.serializeAttachment(att);
      this.linkOf(server, att);
      return response;
    }

    async acceptLive(req: Request): Promise<Response> {
      const principal = await authenticate(this.control, req, this.env.CLOUD_TS_API_TOKEN);
      if (!principal) return Response.json({ error: "unauthorized" }, { status: 401 });
      if (req.headers.get("upgrade")?.toLowerCase() !== "websocket") return new Response("expected a websocket", { status: 426 });
      // A client that offers subprotocols (team.<id>, ticket.<t>) needs one echoed, or a browser drops the socket.
      const offered = req.headers.get("sec-websocket-protocol")?.split(",")[0]?.trim();
      const { server, response } = upgradeResponse(offered ? { "sec-websocket-protocol": offered } : undefined);
      this.state.acceptWebSocket(server, ["c"]);
      const att: LiveAtt = { k: "c", id: newId("lc"), p: principal };
      server.serializeAttachment(att);
      this.subOf(server, att);
      return response;
    }

    // ---------- sockets (called by the platform, after a wake-up if needed) ----------

    webSocketMessage(ws: HibernatableSocket, raw: string | ArrayBuffer) {
      const att = ws.deserializeAttachment() as Att | null;
      if (!att) return;
      // Binary frames carry extension byte streams: handed to the feature that owns the namespace, never parsed here.
      if (typeof raw !== "string") {
        const bytes = new Uint8Array(raw);
        if (att.k === "m") {
          this.linkOf(ws, att);
          this.control.onMachineBin(att.id, bytes);
        } else this.control.onClientBin(this.subOf(ws, att), bytes);
        return this.settle();
      }
      if (att.k === "m") {
        const link = this.linkOf(ws, att);
        const msg = parse<FromMachine>(raw);
        if (msg.op === "hello" || msg.op === "warm")
          ws.serializeAttachment({ ...att, hello: true, warm: msg.warm, ...(msg.op === "hello" ? { takesOnce: msg.takesOnce === true, typesOnce: msg.typesOnce === true, build: msg.build, makesRoom: msg.makesRoom === true && msg.version === PROTOCOL_VERSION } : {}) } satisfies MachineAtt);
        this.control.onMachineMessage(att.id, link, msg);
        if (msg.op === "term.data" && msg.seq) this.rememberOut(msg.termId);
      } else {
        const sub = this.subOf(ws, att);
        const msg = parse<ToControl>(raw);
        this.remember(ws, att, msg);
        handleLive(this.control, sub, msg);
      }
      this.settle();
    }

    /**
     * How far each terminal's output came goes with its client's socket: a pause outlasts this object's memory. Written a
     * moment later for all output since: a memory dropped with its sockets kept has been quiet for much longer.
     */
    rememberOut(termId: string) {
      this.outOf.add(termId);
      this.outTimer ??= setTimeout(() => {
        this.outTimer = undefined;
        const by = new Map<Subscriber, Map<string, TermSeq>>();
        for (const id of this.outOf) {
          const sub = this.control.termOwner(id);
          const out = this.control.termOut(id);
          if (sub && out) by.set(sub, (by.get(sub) ?? new Map()).set(id, out));
        }
        this.outOf.clear();
        for (const [ws, sub] of this.subs) {
          const outs = by.get(sub);
          const att = outs && (ws.deserializeAttachment() as LiveAtt | null);
          if (!att?.terms) continue;
          ws.serializeAttachment(fitting({ ...att, terms: att.terms.map((t) => (outs!.has(t.termId) ? { ...t, out: outs!.get(t.termId), ask: undefined } : t)) }));
        }
      }, OUT_SAVE_MS);
    }
    private outOf = new Set<string>();
    private outTimer: ReturnType<typeof setTimeout> | undefined;

    /** Keep a live socket's re-attach state current with what it asked for. */
    remember(ws: HibernatableSocket, att: LiveAtt, m: ToControl) {
      if (m.op === "ext") return this.rememberExt(ws, att, m);
      if (att.over) return;
      let next: LiveAtt | null = null;
      if (m.op === "sub") {
        if (m.threadId === "*") next = att.all ? null : { ...att, all: true };
        else if (!att.subs?.includes(m.threadId)) next = { ...att, subs: [...(att.subs ?? []), m.threadId] };
      } else if (m.op === "unsub") next = { ...att, subs: att.subs?.filter((id) => id !== m.threadId) };
      else if (m.op === "term.open") next = { ...att, terms: [...(att.terms ?? []).filter((t) => t.termId !== m.termId), { termId: m.termId, machineId: m.machineId, ...(m.has ? { counts: true as const, ...(m.has[0] ? { out: m.has } : {}) } : {}), ...(m.wake === false ? { ask: { cols: m.cols, rows: m.rows, threadId: m.threadId } } : {}) }] };
      else if (m.op === "term.close") next = { ...att, terms: att.terms?.filter((t) => t.termId !== m.termId) };
      if (!next) return;
      next = fitting(next);
      if (JSON.stringify(next).length > ATTACHMENT_LIMIT) next = { k: "c", id: att.id, p: att.p, over: true };
      ws.serializeAttachment(next);
    }

    /** A feature's standing registration from this socket: kept in SQL (it can be far larger than an attachment). */
    rememberExt(ws: HibernatableSocket, att: LiveAtt, m: Extract<ToControl, { op: "ext" }>) {
      const s = this.sticky.get(m.ns);
      if (!s) return;
      const ends = s.drop.get(m.type);
      if (ends) this.sql.run("DELETE FROM edge_sticky WHERE client_id = ? AND ns = ? AND type = ?", att.id, m.ns, ends);
      if (!s.keep.has(m.type)) return;
      const body = JSON.stringify(m.body ?? null);
      if (body.length > STICKY_LIMIT) {
        // Too large to keep: the socket is closed on the next wake-up, and its client registers again.
        if (!att.over) ws.serializeAttachment({ k: "c", id: att.id, p: att.p, over: true } satisfies LiveAtt);
        return;
      }
      this.sql.run("INSERT OR REPLACE INTO edge_sticky (client_id, ns, type, body) VALUES (?, ?, ?, ?)", att.id, m.ns, m.type, body);
    }

    webSocketClose(ws: HibernatableSocket, code: number) {
      this.dropSocket(ws);
      try {
        ws.close(code === 1005 || code === 1006 ? 1000 : code);
      } catch {}
    }

    webSocketError(ws: HibernatableSocket) {
      this.dropSocket(ws);
    }

    dropSocket(ws: HibernatableSocket) {
      const att = ws.deserializeAttachment() as Att | null;
      const link = this.links.get(ws);
      if (link && att?.k === "m") this.control.onMachineClose(att.id, link);
      // A socket closing may be the event that woke the object: build its subscriber so the features can let go of it.
      const sub = this.subs.get(ws) ?? (att?.k === "c" && !att.over ? this.subOf(ws, att) : undefined);
      if (sub) this.control.dropSubscriber(sub);
      if (att?.k === "c" && att.id) this.sql.run("DELETE FROM edge_sticky WHERE client_id = ?", att.id);
      this.links.delete(ws);
      this.subs.delete(ws);
      this.settle();
    }

    async alarm() {
      await this.rt.onAlarm();
    }

    // ---------- the edge's own feature ----------

    edgeFeature(): Feature {
      return {
        name: "edge",
        // The Worker verified this request and names the principal; nothing else can reach the object.
        authenticate: (req) => {
          const h = req.headers.get(PRINCIPAL_HEADER);
          return h ? (JSON.parse(h) as Principal) : null;
        },
        routes: () => ({
          "GET /v1/edge/status": async () =>
            Response.json({
              alarmAt: await this.state.storage.getAlarm(),
              team: this.team,
              instance: this.instance, // changes each time the object is built (cold start or wake-up)
              builtAt: this.builtAt,
              buildMs: this.buildMs,
              adopted: this.adopted,
              sockets: this.state.getWebSockets().length,
              held: this.rt.held,
              alarmsRun: this.rt.alarmsRun,
              sql: { rowsRead: this.sql.rowsRead, rowsWritten: this.sql.rowsWritten, bytes: this.state.storage.sql.databaseSize },
              features: this.featureNames,
              sticky: this.sql.get<{ n: number }>("SELECT COUNT(*) AS n FROM edge_sticky")?.n ?? 0,
              machineUrl: this.machineUrl(),
            }),
        }),
      };
    }
  };
}
