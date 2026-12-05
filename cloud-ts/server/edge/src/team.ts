import type { AgentKind, FromControl, FromMachine, Principal, ToControl, ToMachine } from "@cloud-ts/protocol";
import { newId, parse } from "@cloud-ts/protocol";
import { parsePool } from "../../control/src/config.ts";
import { Control, type Subscriber } from "../../control/src/control.ts";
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
};

type Link = ReturnType<Control["onMachineOpen"]>;
type Warm = Partial<Record<AgentKind, number>>;

// What a socket remembers across hibernation (the platform stores it with the socket).
type MachineAtt = { k: "m"; id: string; hello?: boolean; warm?: Warm };
type LiveAtt = {
  k: "c";
  p: Principal | null;
  all?: boolean;
  subs?: string[];
  terms?: { termId: string; machineId: string }[];
  over?: boolean; // too much to remember: on a wake-up the socket is closed and the client re-subscribes by seq
};
type Att = MachineAtt | LiveAtt;

const ATTACHMENT_LIMIT = 1900; // bytes; the platform allows about 2 KiB per socket
const RESUBSCRIBE = 4001;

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
    links = new Map<HibernatableSocket, Link>();
    subs = new Map<HibernatableSocket, Subscriber>();
    team = "";
    origin = "";
    pooled = false;
    readonly instance = newId("do");
    readonly builtAt = Date.now();
    buildMs = 0;
    adopted = { machines: 0, clients: 0, resubscribed: 0, orphans: 0 };

    constructor(
      readonly state: DurableObjectState,
      rawEnv: Env,
    ) {
      this.env = stringEnv(rawEnv);
      void state.blockConcurrencyWhile(() => this.build());
    }

    async build() {
      const t0 = performance.now();
      const env = this.env;
      this.sql = new DoSql(this.state.storage);
      this.rt = new EdgeRuntime(this.state.storage);
      this.sql.exec("CREATE TABLE IF NOT EXISTS edge_meta (k TEXT PRIMARY KEY, v TEXT NOT NULL) WITHOUT ROWID");
      for (const r of this.sql.all<{ k: string; v: string }>("SELECT k, v FROM edge_meta")) {
        if (r.k === "team") this.team = r.v;
        if (r.k === "origin") this.origin = r.v;
      }
      const store = new Store(this.sql, { syncAppend: true });
      const features = [this.edgeFeature(), ...(cfg.features ?? FEATURES).filter((f) => !f.runtimes || f.runtimes.includes("edge"))];
      this.featureNames = features.map((f) => f.name);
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
      for (const ws of this.state.getWebSockets()) {
        const att = ws.deserializeAttachment() as Att | null;
        if (!att) continue;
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
          this.subOf(ws, att);
          this.adopted.clients++;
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
        this.control.append(t.id, { t: "error", message: "The start was interrupted by a control plane restart. Send the prompt again." });
        this.control.updateThread(t.id, { status: "error" });
      }
    }

    linkOf(ws: HibernatableSocket, att: MachineAtt): Link {
      let link = this.links.get(ws);
      if (link) return link;
      link = this.control.onMachineOpen(att.id, (m: ToMachine) => {
        try {
          ws.send(JSON.stringify(m));
        } catch {}
      });
      this.links.set(ws, link);
      if (att.hello) this.control.adoptLink(att.id, link, att.warm ?? {});
      return link;
    }

    subOf(ws: HibernatableSocket, att: LiveAtt): Subscriber {
      let sub = this.subs.get(ws);
      if (sub) return sub;
      sub = {
        principal: att.p,
        send: (m: FromControl) => {
          try {
            ws.send(JSON.stringify(m));
          } catch {}
        },
      };
      this.subs.set(ws, sub);
      this.control.adoptSubscriber(sub, { all: att.all, threads: att.subs, terms: att.terms });
      return sub;
    }

    // ---------- requests ----------

    machineUrl() {
      const base = this.env.CLOUD_TS_PUBLIC_WS ?? `${this.origin.replace(/^http/, "ws")}/v1/machine`;
      return `${base.replace(/\/$/, "")}/${encodeURIComponent(this.team)}`;
    }

    setMeta(k: "team" | "origin", v: string) {
      if (!v || this[k] === v) return;
      this[k] = v;
      this.sql.run("INSERT OR REPLACE INTO edge_meta (k, v) VALUES (?, ?)", k, v);
    }

    /** After every event: arm timers that became needed, and keep the pool filled. */
    settle() {
      if (!this.pooled && this.team && (this.origin || this.env.CLOUD_TS_PUBLIC_WS)) {
        this.pooled = true;
        this.control.refillPool();
      }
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
      const { server, response } = upgradeResponse();
      this.state.acceptWebSocket(server, ["c"]);
      const att: LiveAtt = { k: "c", p: principal };
      server.serializeAttachment(att);
      this.subOf(server, att);
      return response;
    }

    // ---------- sockets (called by the platform, after a wake-up if needed) ----------

    webSocketMessage(ws: HibernatableSocket, raw: string | ArrayBuffer) {
      const att = ws.deserializeAttachment() as Att | null;
      if (!att) return;
      if (att.k === "m") {
        const link = this.linkOf(ws, att);
        const msg = parse<FromMachine>(raw);
        if (msg.op === "hello" || msg.op === "warm") ws.serializeAttachment({ ...att, hello: true, warm: msg.warm } satisfies MachineAtt);
        this.control.onMachineMessage(att.id, link, msg);
      } else {
        const sub = this.subOf(ws, att);
        const msg = parse<ToControl>(raw);
        this.remember(ws, att, msg);
        handleLive(this.control, sub, msg);
      }
      this.settle();
    }

    /** Keep a live socket's re-attach state current with what it asked for. */
    remember(ws: HibernatableSocket, att: LiveAtt, m: ToControl) {
      if (att.over) return;
      let next: LiveAtt | null = null;
      if (m.op === "sub") {
        if (m.threadId === "*") next = att.all ? null : { ...att, all: true };
        else if (!att.subs?.includes(m.threadId)) next = { ...att, subs: [...(att.subs ?? []), m.threadId] };
      } else if (m.op === "unsub") next = { ...att, subs: att.subs?.filter((id) => id !== m.threadId) };
      else if (m.op === "term.open") next = { ...att, terms: [...(att.terms ?? []).filter((t) => t.termId !== m.termId), { termId: m.termId, machineId: m.machineId }] };
      else if (m.op === "term.close") next = { ...att, terms: att.terms?.filter((t) => t.termId !== m.termId) };
      if (!next) return;
      if (JSON.stringify(next).length > ATTACHMENT_LIMIT) next = { k: "c", p: att.p, over: true };
      ws.serializeAttachment(next);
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
      const sub = this.subs.get(ws);
      if (sub) this.control.dropSubscriber(sub);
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
              machineUrl: this.machineUrl(),
            }),
        }),
      };
    }
  };
}
