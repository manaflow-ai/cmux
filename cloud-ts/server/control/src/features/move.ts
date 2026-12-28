import type { Principal, ThreadInfo } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import type {
  BackBeginRequest,
  BackBeginResponse,
  BackCommitRequest,
  MachineExportResponse,
  MachineHavesResponse,
  MachineRestoreRequest,
  MachineRestoreResponse,
  MoveAction,
  MoveChat,
  MoveManifest,
  MovePolicy,
  PresenceRequest,
  PresenceResponse,
  ReadyRequest,
  ReadyResponse,
  MachineReadyResponse,
  RegisterChatRequest,
  ToCloudRequest,
  ToCloudResponse,
  MachineLoadReport,
  MoveLoadStep,
} from "@cloud-ts/protocol/ext/move";
import { MOVE_CHUNK_BYTES, MOVE_MAX_BYTES, MOVE_NS, MOVE_LOAD_STEPS } from "@cloud-ts/protocol/ext/move";
import { visibleTo } from "../control.ts";
import { Refused, refusalFields } from "../refusal.ts";
import { perControl } from "./per-control.ts";
import type { Feature, FeatureCtx, LiveClient, RequestCtx, Routes } from "./types.ts";

// Move to Cloud / Bring Back / AutoCloud.
//
// A chat (one harness session) runs in one place at a time. Move to Cloud stores a copy of the
// local state (three commits in a bundle plus the transcript, as content-addressed chunks),
// restores it on a machine and resumes the same harness session there. Bring Back asks the
// machine for the same kind of copy and stops the machine's session once the person's computer
// has applied it. AutoCloud is a policy per chat plus a presence lease per computer; this
// feature answers what the client should do, and takes a chat over from its last stored copy
// when the computer goes away mid-work.

const json = (v: unknown, status = 200) => Response.json(v, { status });
const fail = (status: number, code: string, message: string, details?: Record<string, unknown>) =>
  json({ error: message, code, ...(details ? { details } : {}) }, status);

const NO_ANSWER = "Your Cloud machine did not answer. This chat stays on your computer. Try again in a moment.";
const NOT_STARTED = "This chat could not start on your Cloud machine. It stays on your computer.";
const PINNED = "Moving this chat would lose its privacy or billing settings. Start a new chat at the destination instead.";

type Row = {
  id: string;
  thread_id: string | null;
  agent: MoveChat["agent"];
  agent_session_id: string;
  title: string;
  policy: MovePolicy;
  place: MoveChat["place"];
  epoch: number;
  owner_id: string | null;
  team_id: string | null;
  local_cwd: string | null;
  host_id: string | null;
  checkpoint: string | null; // transfer id of the stored local copy
  working: number;
  updated_at: number;
};

type Transfer = { id: string; chat_id: string; direction: "up" | "down"; state: string; manifest: string; opts: string | null; guard: number };
type Deferred = { resolve: () => void; reject: (e: Error) => void };

export type MoveOptions = {
  /** How long a computer's presence lasts without a renewal. */
  leaseMs?: number;
  renewMs?: number;
  /** How often lapsed leases are checked; 0 disables the timer (tests call `sweep`). */
  sweepMs?: number;
  /** How long to wait for a machine to restore and load a session. */
  startTimeoutMs?: number;
  /** How long a machine has to say whether the chat's agent starts there (default 15 s). */
  readyMs?: number;
  /** When the machine says where a load is that somebody waits for, in ms since the wait began. */
  loadReportMs?: number[];
};

/** How long a report may take to arrive before the machine counts as silent. */
const REPORT_SLACK_MS = 2_000;

/** A load somebody waits for: since when, when the machine was asked for reports, and the last one it sent. */
export type LoadWait = { since: number; marks: number[]; asked?: boolean; last?: { report: MachineLoadReport; at: number } };

const count = (n: unknown): n is number => typeof n === "number" && Number.isFinite(n) && n >= 0;

/** A machine's word about a load, kept only as fixed words and whole numbers; undefined when it is not one. */
export function loadReportOf(body: unknown): MachineLoadReport | undefined {
  const b = (body ?? {}) as Partial<MachineLoadReport>;
  if (typeof b.sessionId !== "string" || !MOVE_LOAD_STEPS.includes(b.step as MoveLoadStep) || !count(b.atMs) || !count(b.inStepMs)) return undefined;
  return { sessionId: b.sessionId, step: b.step!, atMs: Math.round(b.atMs), inStepMs: Math.round(b.inStepMs), outputAgoMs: count(b.outputAgoMs) ? Math.round(b.outputAgoMs) : null };
}

/**
 * What is known of a load that failed. `not_asked`: the move never got as far as the machine. `no_report`: nothing came
 * back at all (the machine, or one with an older agent, which has no such report). `machine_silent`: it spoke first and
 * then missed a report, so the machine or its link is the fault; `reported`: it kept speaking, so the step it names is.
 */
export function loadStateOf(w: LoadWait, now: number): Record<string, unknown> {
  if (!w.asked) return { state: "not_asked" };
  if (!w.last) return { state: "no_report" };
  const { step, inStepMs, outputAgoMs } = w.last.report;
  const saidAtMs = w.last.at - w.since;
  const due = w.marks.filter((m) => w.since + m + REPORT_SLACK_MS <= now).at(-1);
  return { state: due !== undefined && saidAtMs < due - REPORT_SLACK_MS ? "machine_silent" : "reported", step, inStepMs, outputAgoMs, saidAtMs };
}

const hex = (b: ArrayBuffer) => Array.from(new Uint8Array(b), (x) => x.toString(16).padStart(2, "0")).join("");
const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));

export type MoveFeature = Feature & {
  /** Check leases now: take over chats whose computer went away mid-work. */
  sweep(now?: number): Promise<void>;
};

export function moveFeature(o: MoveOptions = {}): MoveFeature {
  let ctx!: FeatureCtx;
  let leaseMs = o.leaseMs ?? 45_000;
  let renewMs = o.renewMs ?? 10_000;
  const startTimeoutMs = o.startTimeoutMs ?? 120_000;
  let timer: (() => void) | null = null;
  const byThread = new Map<string, string>(); // threadId -> chatId
  const starting = new Map<string, Deferred>(); // threadId -> waiting for the session to load
  const loads = new Map<string, LoadWait>(); // threadId -> a load its asker waits for
  // The last one just before the wait ends, so that it still counts.
  const loadMarks = o.loadReportMs ?? [30_000, 60_000, startTimeoutMs - 5_000].filter((ms, i, all) => ms > 0 && (i === all.length - 1 || ms < all.at(-1)!));
  const firstRestore = new Map<string, { chatId: string; manifest: MoveManifest; load?: LoadWait }>(); // threadId -> restore to run before session.start
  let creating: { chatId: string; manifest: MoveManifest; load?: LoadWait } | null = null;
  const watchers = new Set<LiveClient>();
  const busy = new Set<string>(); // chat ids with a move in flight

  // ---------- records ----------

  const toChat = (r: Row): MoveChat => ({
    id: r.id,
    agent: r.agent,
    agentSessionId: r.agent_session_id,
    title: r.title,
    threadId: r.thread_id,
    policy: r.policy,
    place: r.place,
    epoch: r.epoch,
    ownerId: r.owner_id,
    teamId: r.team_id,
    localCwd: r.local_cwd,
    hostId: r.host_id,
    hasCheckpoint: !!r.checkpoint,
    updatedAt: r.updated_at,
  });

  const find = (id: string) => ctx.sql.get<Row>("SELECT * FROM move_chats WHERE id = ? OR thread_id = ?", id, id);

  function save(r: Row) {
    r.updated_at = Date.now();
    ctx.sql.run(
      `INSERT OR REPLACE INTO move_chats (id, thread_id, agent, agent_session_id, title, policy, place, epoch, owner_id, team_id,
        local_cwd, host_id, checkpoint, working, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      r.id, r.thread_id, r.agent, r.agent_session_id, r.title, r.policy, r.place, r.epoch, r.owner_id, r.team_id,
      r.local_cwd, r.host_id, r.checkpoint, r.working, r.updated_at,
    ); // prettier-ignore
    if (r.thread_id) byThread.set(r.thread_id, r.id);
    notify(r, "chat", { chat: toChat(r) });
  }

  function notify(r: Row, type: string, body: unknown) {
    for (const w of watchers) if ((w.principal?.userId ?? null) === r.owner_id) w.send({ op: "ext", ns: MOVE_NS, type, body });
  }

  const owned = (id: string, rc: RequestCtx): Row | null => {
    const r = find(id);
    return r && r.owner_id === (rc.principal?.userId ?? null) ? r : null;
  };

  const userTurns = (threadId: string) => ctx.control.events(threadId).filter((e) => e.ev.t === "user").length;

  // MoveManifest v1 cannot carry a route restriction. An existing chat can acquire one
  // on its first included turn, after registration, a checkpoint or even a previous export.
  const pinned = (chat: Row) => !!chat.thread_id && ctx.control.getThread(chat.thread_id)?.inferenceMode !== undefined;
  function requireMovable(chat: Row) {
    if (pinned(chat)) throw new Refused("inference_mode", PINNED, undefined, 409);
  }

  // ---------- blobs and transfers ----------

  const hasBlob = (sha: string) => !!ctx.sql.get<{ sha: string }>("SELECT sha FROM move_blobs WHERE sha = ?", sha);

  async function putBlob(sha: string, req: Request): Promise<Response> {
    const data = new Uint8Array(await req.arrayBuffer());
    if (data.byteLength > MOVE_CHUNK_BYTES) return fail(413, "too_big", "a chunk is at most 1 MiB");
    const got = hex(await crypto.subtle.digest("SHA-256", data));
    if (got !== sha) return fail(400, "bad_chunk", "the chunk does not match its name");
    ctx.sql.run("INSERT OR IGNORE INTO move_blobs (sha, data, size, created_at) VALUES (?, ?, ?, ?)", sha, data, data.byteLength, Date.now());
    return json({ ok: true });
  }

  function getBlob(sha: string): Response {
    const r = ctx.sql.get<{ data: Uint8Array }>("SELECT data FROM move_blobs WHERE sha = ?", sha);
    return r ? new Response(r.data as unknown as BodyInit, { headers: { "content-type": "application/octet-stream" } }) : fail(404, "not_found", "no such chunk");
  }

  async function missing(req: Request): Promise<Response> {
    const b = (await req.json().catch(() => ({}))) as { shas?: string[] };
    return json({ missing: (b.shas ?? []).filter((s) => typeof s === "string" && !hasBlob(s)) });
  }

  function manifestShas(m: MoveManifest): string[] {
    return [...(m.git.bundle?.chunks ?? []), ...m.transcript.flatMap((f) => f.blob.chunks)];
  }

  function checkManifest(m: MoveManifest | undefined): string | null {
    if (!m || m.v !== 1 || !m.git || !Array.isArray(m.transcript)) return "bad manifest";
    if (m.agent !== "claude" && m.agent !== "codex") return `the ${m.agent} harness has no session to resume`;
    if (!m.transcript.some((f) => f.kind === "session")) return "the copy has no transcript";
    const size = (m.git.bundle?.size ?? 0) + m.transcript.reduce((n, f) => n + f.blob.size, 0);
    if (size > MOVE_MAX_BYTES) return "the copy is larger than a move may carry";
    const lost = manifestShas(m).find((s) => !hasBlob(s));
    return lost ? `chunk ${lost.slice(0, 12)} was not uploaded` : null;
  }

  function storeTransfer(chat: Row, direction: "up" | "down", manifest: MoveManifest, opts: unknown, guard: number): string {
    const id = newId("tr");
    ctx.sql.transaction(() => {
      // One stored copy per chat and direction; older ones and their chunks go.
      const old = ctx.sql.all<{ id: string }>("SELECT id FROM move_transfers WHERE chat_id = ? AND direction = ?", chat.id, direction);
      for (const t of old) {
        ctx.sql.run("DELETE FROM move_transfer_blobs WHERE transfer_id = ?", t.id);
        ctx.sql.run("DELETE FROM move_transfers WHERE id = ?", t.id);
      }
      ctx.sql.run(
        "INSERT INTO move_transfers (id, chat_id, direction, state, manifest, opts, guard, created_at) VALUES (?, ?, ?, 'stored', ?, ?, ?, ?)",
        id, chat.id, direction, JSON.stringify(manifest), opts ? JSON.stringify(opts) : null, guard, Date.now(),
      ); // prettier-ignore
      for (const sha of new Set(manifestShas(manifest))) ctx.sql.run("INSERT OR IGNORE INTO move_transfer_blobs (transfer_id, sha) VALUES (?, ?)", id, sha);
      // Chunks nothing refers to, old enough that no upload in flight still needs them.
      ctx.sql.run("DELETE FROM move_blobs WHERE created_at < ? AND sha NOT IN (SELECT sha FROM move_transfer_blobs)", Date.now() - 3_600_000);
    });
    return id;
  }

  const transfer = (id: string) => ctx.sql.get<Transfer>("SELECT * FROM move_transfers WHERE id = ?", id);

  const storedTransfer = (chatId: string, direction: Transfer["direction"], guard: number) =>
    ctx.sql.get<Transfer>(
      "SELECT * FROM move_transfers WHERE chat_id = ? AND direction = ? AND state = 'stored' AND guard = ? ORDER BY created_at DESC LIMIT 1",
      chatId, direction, guard,
    );

  // ---------- to Cloud ----------

  function waitStarted(threadId: string): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      const t = setTimeout(() => {
        starting.delete(threadId);
        reject(new Error("the machine did not load the session in time"));
      }, startTimeoutMs);
      starting.set(threadId, {
        resolve: () => {
          clearTimeout(t);
          starting.delete(threadId);
          resolve();
        },
        reject: (e) => {
          clearTimeout(t);
          starting.delete(threadId);
          reject(e);
        },
      });
    });
  }

  /** The machine a chat's thread runs on, linked and awake; a new one if the old one is gone. */
  async function machineFor(t: ThreadInfo, size: ToCloudRequest["size"], chat: Row): Promise<string> {
    let m = t.machineId ? ctx.control.getMachine(t.machineId) : undefined;
    if (!m || m.state === "deleted" || m.state === "error") {
      const made = await ctx.control.createMachine({ size: size ?? "sm", teamId: chat.team_id, ownerId: chat.owner_id });
      ctx.control.updateThread(t.id, { machineId: made.id });
      return made.id;
    }
    if (m.state === "paused") await ctx.control.resumeMachine(m.id);
    return m.id;
  }

  /** The machine a chat's readiness step found last, until its thread starts. `own`: made for it (else a spare it holds). */
  const found = (chatId: string) => ctx.sql.get<{ machine_id: string; own: number }>("SELECT machine_id, own FROM move_ready WHERE chat_id = ?", chatId);
  /** A machine made for a move whose agent never dialed in has nothing on it and never will: the next try gets another. */
  async function dropUnlinked(chatId: string, machineId: string) {
    const had = found(chatId);
    if (!had?.own || had.machine_id !== machineId || ctx.control.getMachine(machineId)?.state !== "booting") return;
    ctx.sql.run("DELETE FROM move_ready WHERE chat_id = ?", chatId);
    await ctx.control.deleteMachine(machineId).catch(() => {}); // refused: it stays in the person's list, and no chat's
  }
  /** One question at a time per chat: a second one asked meanwhile gets the first one's machine. */
  const readying = new Map<string, Promise<string>>();

  /** The machine a chat with no thread yet will start on. Asked again it is the same one, whether a held spare or its own. */
  function readyMachine(chat: Row, size: ToCloudRequest["size"], principal: Principal | null): Promise<string> {
    const asked = readying.get(chat.id);
    if (asked) return asked;
    const p = (async () => {
      const had = found(chat.id);
      const m = had?.own ? ctx.control.getMachine(had.machine_id) : undefined;
      if (m && m.state !== "deleted" && m.state !== "error" && m.size === (size ?? "sm")) {
        if (m.state === "paused") await ctx.control.resumeMachine(m.id);
        return m.id;
      }
      const got = await ctx.control.machineForChat({ by: chat.id, size, agent: chat.agent, teamId: chat.team_id, ownerId: chat.owner_id }, principal);
      ctx.sql.run("INSERT OR REPLACE INTO move_ready (chat_id, machine_id, own) VALUES (?, ?, ?)", chat.id, got.machine.id, got.spare ? 0 : 1);
      return got.machine.id;
    })().finally(() => readying.delete(chat.id));
    readying.set(chat.id, p);
    // Whoever asked may be gone before a new machine is made: it is still written down as this chat's, for the next try.
    ctx.waitUntil(p.catch(() => {}));
    return p;
  }

  /**
   * The machine a chat's start names. For a spare its readiness step holds it names none: the start takes that spare where
   * any start takes one, after the same checks, or, if it is gone or another chat has it by now, what any start gets.
   */
  function startMachine(chat: Row, asked: string | undefined): string | undefined {
    const had = asked ? found(chat.id) : undefined;
    if (!asked || had?.machine_id !== asked) return asked;
    const m = had.own ? ctx.control.getMachine(asked) : undefined;
    return m && m.state !== "deleted" && m.state !== "error" ? asked : undefined;
  }

  /** The chat's thread, unless its start ended before it had a machine: nothing is there, and the next move starts anew. */
  function threadOf(chat: Row): ThreadInfo | undefined {
    const t = chat.thread_id ? ctx.control.getThread(chat.thread_id) : undefined;
    return t?.status === "error" && !t.machineId ? undefined : t;
  }

  /** The moments still ahead, for a machine asked now. The first is now: it shows that this machine's agent can say it. */
  function askReports(w: LoadWait): number[] {
    const gone = Date.now() - w.since;
    w.asked = true;
    return [0, ...w.marks.map((ms) => ms - gone).filter((ms) => ms > 0)];
  }

  /** `waits`: somebody waits for this load, so its machine is asked to say where it is. */
  async function activate(chat: Row, manifest: MoveManifest, req: Omit<ToCloudRequest, "manifest">, principal: Principal | null, waits = false): Promise<ThreadInfo> {
    requireMovable(chat); // AutoCloud can also activate a checkpoint without a new client request.
    let t = threadOf(chat);
    let pipelined = false;
    const load: LoadWait | undefined = waits ? { since: Date.now(), marks: loadMarks } : undefined;
    if (!t) {
      // First time in Cloud: a new thread. Its placement runs while `beforeSessionStart` below
      // restores the copy, and the machine loads the session instead of creating one.
      // A machine that could not say whether the chat's agent starts there: the chat is Cloud's only once it did.
      const unsaid = !!ctx.sql.get("SELECT chat_id FROM move_unsaid WHERE chat_id = ?", chat.id);
      pipelined = !!req.prompt && !unsaid;
      creating = { chatId: chat.id, manifest, ...(load && !pipelined ? { load } : {}) }; // a pipelined start is waited for by nobody
      try {
        // The person's model login rides with the thread's start, as any start's does (model-route.ts).
        const start = {
          agent: chat.agent,
          title: chat.title,
          model: req.model,
          size: req.size,
          machineId: startMachine(chat, req.machineId),
          ...(pipelined ? { prompt: req.prompt } : {}),
          ...(req.credentials ? { credentials: req.credentials } : {}),
        };
        t = ctx.control.createThread(start, principal, chat.id);
      } finally {
        creating = null;
      }
      if (load && !pipelined) loads.set(t.id, load);
      if (chat.thread_id) ctx.control.deleteThread(chat.thread_id); // the start that got nowhere (`threadOf`)
      chat.thread_id = t.id;
      save(chat);
      // The first prompt rides with session.start. Returning while that start loads keeps the
      // move request bounded by transfer time instead of the cold machine and harness startup.
      if (!pipelined)
        await waitStarted(t.id).catch((e: Error) => {
          throw unsaid ? new Refused("restore_failed", NOT_STARTED, { cause: e.message }, 502) : e;
        });
    } else {
      const machineId = await machineFor(t, req.size, chat);
      requireMovable(chat);
      if (load) loads.set(t.id, load);
      const body: MachineRestoreRequest = { chatId: chat.id, sessionId: t.sessionId, manifest, skipUserTurns: userTurns(t.id), ...(load ? { reportAt: askReports(load) } : {}) };
      const r = await ctx.requestMachine<MachineRestoreResponse>(machineId, MOVE_NS, "restore", body, startTimeoutMs);
      requireMovable(chat);
      ctx.control.updateThread(t.id, { cwd: r.cwd, status: "starting" });
      const started = waitStarted(t.id);
      ctx.sendToMachine(machineId, { op: "session.start", sessionId: t.sessionId, agent: t.agent, model: req.model ?? t.model ?? undefined, cwd: r.cwd });
      await started;
    }
    chat.place = "cloud";
    chat.epoch++;
    chat.working = 0;
    chat.checkpoint = null;
    save(chat);
    if (req.prompt && !pipelined) await ctx.control.prompt(t.id, req.prompt);
    return ctx.control.getThread(t.id)!;
  }

  async function exclusive<T>(chat: Row, f: () => Promise<T>): Promise<T> {
    if (busy.has(chat.id)) throw Object.assign(new Error("a move of this chat is already running"), { code: "moving" });
    busy.add(chat.id);
    try {
      return await f();
    } finally {
      busy.delete(chat.id);
    }
  }

  // ---------- AutoCloud ----------

  type Presence = { owner_id: string; host_id: string; state: "awake" | "sleeping"; expires_at: number };
  const ownerKey = (id: string | null) => id ?? "";

  function presence(chat: Row, now: number): Presence | undefined {
    const rows = ctx.sql.all<Presence>("SELECT * FROM move_presence WHERE owner_id = ? AND expires_at > ?", ownerKey(chat.owner_id), now);
    // The computer that holds the chat decides; before any is known, any of the owner's.
    return rows.find((p) => p.host_id === chat.host_id) ?? (chat.host_id ? undefined : rows[0]);
  }

  function decide(chat: Row, now = Date.now()): MoveAction {
    const a = (action: MoveAction["action"], reason: string): MoveAction => ({ chatId: chat.id, threadId: chat.thread_id, action, reason });
    if (busy.has(chat.id)) return a("none", "a move is running");
    if (pinned(chat)) return a("none", PINNED);
    const p = presence(chat, now);
    if (chat.place === "cloud") {
      if (chat.policy === "cloud") return a("none", "kept in Cloud");
      if (chat.policy === "auto" && p?.state !== "awake") return a("none", "the computer is away");
      const t = chat.thread_id ? ctx.control.getThread(chat.thread_id) : undefined;
      if (t && (t.status === "working" || t.status === "starting")) return a("wait_turn_end", "a turn is running in Cloud");
      return a("bring_back", chat.policy === "here" ? "set to run here" : "the computer is back");
    }
    if (chat.policy === "cloud") return a("move_to_cloud", "set to run in Cloud");
    if (chat.policy === "auto" && p?.state === "sleeping") return a("move_to_cloud", "the computer is going to sleep");
    return a("none", chat.policy === "auto" ? "the computer is awake" : "set to run here");
  }

  async function sweep(now = Date.now()) {
    const rows = ctx.sql.all<Row>("SELECT * FROM move_chats WHERE policy = 'auto' AND place = 'local' AND working = 1 AND checkpoint IS NOT NULL");
    for (const chat of rows) {
      if (busy.has(chat.id) || presence(chat, now)) continue;
      // Only when a computer held it and its lease ran out (never seen: nothing to take over from).
      const seen = ctx.sql.get<Presence>("SELECT * FROM move_presence WHERE owner_id = ? AND host_id = ?", ownerKey(chat.owner_id), chat.host_id ?? "");
      const tr = transfer(chat.checkpoint!);
      if (!seen || !tr) continue;
      const principal: Principal | null = chat.owner_id ? { kind: "user", userId: chat.owner_id, teamId: chat.team_id ?? chat.owner_id, role: "member" } : null;
      try {
        await exclusive(chat, () => activate(chat, JSON.parse(tr.manifest) as MoveManifest, tr.opts ? JSON.parse(tr.opts) : {}, principal));
        notify(chat, "action", { chatId: chat.id, threadId: chat.thread_id, action: "stop_local", reason: "Cloud took the chat over" } satisfies MoveAction);
      } catch {
        // Left local; the next sweep tries again while the copy and the lapse still hold.
      }
    }
  }

  // ---------- routes ----------

  const routes: Routes = {
    "POST /v1/move/chats": async (req, rc) => {
      const b = (await req.json().catch(() => ({}))) as RegisterChatRequest;
      if (!b.agent || !b.agentSessionId) return fail(400, "bad_request", "agent and agentSessionId are required");
      const owner = rc.principal?.userId ?? null;
      let r = ctx.sql.get<Row>(
        "SELECT * FROM move_chats WHERE agent = ? AND agent_session_id = ? AND owner_id IS ?", b.agent, b.agentSessionId, owner,
      ); // prettier-ignore
      if (!r) {
        r = {
          id: newId("mv"), thread_id: null, agent: b.agent, agent_session_id: b.agentSessionId, title: b.title ?? "Chat",
          policy: b.policy ?? "here", place: "local", epoch: 0, owner_id: owner, team_id: rc.principal?.teamId ?? null,
          local_cwd: b.localCwd ?? null, host_id: b.hostId ?? null, checkpoint: null, working: 0, updated_at: 0,
        }; // prettier-ignore
      } else {
        if (b.policy && b.policy !== r.policy) requireMovable(r);
        if (b.title) r.title = b.title;
        if (b.policy) r.policy = b.policy;
        if (b.localCwd) r.local_cwd = b.localCwd;
        if (b.hostId) r.host_id = b.hostId;
      }
      save(r);
      return json({ chat: toChat(r), action: decide(r) });
    },
    "GET /v1/move/chats": (_req, rc) => {
      const rows = ctx.sql.all<Row>("SELECT * FROM move_chats WHERE owner_id IS ? ORDER BY updated_at DESC", rc.principal?.userId ?? null);
      return json({ chats: rows.map(toChat) });
    },
    "GET /v1/move/chats/:id": (req, rc) => {
      const r = owned(req.params.id!, rc);
      return r ? json({ chat: toChat(r), action: decide(r) }) : fail(404, "not_found", "no such chat");
    },
    "PUT /v1/move/chats/:id/policy": async (req, rc) => {
      const r = owned(req.params.id!, rc);
      if (!r) return fail(404, "not_found", "no such chat");
      const b = (await req.json().catch(() => ({}))) as { policy?: MovePolicy };
      if (b.policy !== "here" && b.policy !== "auto" && b.policy !== "cloud") return fail(400, "bad_request", "policy is here, auto or cloud");
      if (b.policy !== r.policy) requireMovable(r);
      r.policy = b.policy;
      save(r);
      const action = decide(r);
      if (action.action !== "none") notify(r, "action", action);
      return json({ chat: toChat(r), action });
    },
    "POST /v1/move/chats/:id/haves": async (req, rc) => {
      const r = owned(req.params.id!, rc);
      if (!r) return fail(404, "not_found", "no such chat");
      requireMovable(r);
      const t = r.thread_id ? ctx.control.getThread(r.thread_id) : undefined;
      const m = t?.machineId ? ctx.control.getMachine(t.machineId) : undefined;
      if (!t || !m || m.state === "deleted" || m.state === "error") return json({ haves: [] });
      try {
        if (m.state === "paused") await ctx.control.resumeMachine(m.id);
        return json(await ctx.requestMachine<MachineHavesResponse>(m.id, MOVE_NS, "haves", { chatId: r.id }, 15_000));
      } catch {
        return json({ haves: [] }); // a full copy still works
      }
    },
    "POST /v1/move/chats/:id/ready": async (req, rc) => {
      const r = owned(req.params.id!, rc);
      if (!r) return fail(404, "not_found", "no such chat");
      if (r.place === "cloud") return fail(409, "in_cloud", "the chat already runs in Cloud");
      const b = (await req.json().catch(() => ({}))) as ReadyRequest;
      if (b.agent !== r.agent) return fail(400, "bad_request", "the readiness harness does not match the chat");
      requireMovable(r);
      try {
        let machineId: string;
        const t = threadOf(r);
        if (t) {
          machineId = await machineFor(t, b.size, r);
        } else if (b.machineId && b.machineId !== found(r.id)?.machine_id) {
          const m = ctx.control.getMachine(b.machineId);
          if (m && !visibleTo(rc.principal, m.teamId)) throw new Error(`no machine ${b.machineId}`); // same check as to-cloud
          if (!m || m.state === "deleted" || m.state === "error") {
            machineId = await readyMachine(r, b.size, rc.principal);
          } else {
            if (m.state === "paused") await ctx.control.resumeMachine(m.id);
            machineId = m.id;
          }
        } else {
          // The machine a start would take: a waiting spare first. This step is most of what a person waits for.
          machineId = await readyMachine(r, b.size, rc.principal);
        }
        let probe: MachineReadyResponse;
        try {
          probe = await ctx.requestMachine<MachineReadyResponse>(machineId, MOVE_NS, "ready", { agent: r.agent }, o.readyMs ?? 15_000);
        } catch (e) {
          const cause = (e as Error).message;
          // An awake machine keeps its agent until it wakes the next time, and one from before `ready` does not know the
          // question. It takes a move all the same, as every machine did before the question: only a "no" stops one.
          if (cause.startsWith("unknown move request")) {
            ctx.sql.run("INSERT OR REPLACE INTO move_unsaid (chat_id) VALUES (?)", r.id); // `activate` finds out instead
            return json({ machineId, agent: r.agent } satisfies ReadyResponse);
          }
          ctx.control.releaseSpare(machineId, r.id); // no move follows a no: the spare is anybody's again
          await dropUnlinked(r.id, machineId);
          // The person reads this sentence: what the machine said goes in the details.
          return fail(502, "ready_failed", NO_ANSWER, { cause });
        }
        ctx.sql.run("DELETE FROM move_unsaid WHERE chat_id = ?", r.id);
        if (!probe.ok) ctx.control.releaseSpare(machineId, r.id);
        if (!probe.ok) return fail(422, probe.code, probe.message, probe.details);
        return json({ machineId, agent: probe.agent } satisfies ReadyResponse);
      } catch (e) {
        return fail(502, "ready_failed", (e as Error).message);
      }
    },
    "POST /v1/move/chats/:id/to-cloud": async (req, rc) => {
      const r = owned(req.params.id!, rc);
      if (!r) return fail(404, "not_found", "no such chat");
      const { manifest, ...opts } = (await req.json().catch(() => ({}))) as ToCloudRequest;
      if (r.place === "cloud") return fail(409, "in_cloud", "the chat already runs in Cloud");
      requireMovable(r);
      const bad = checkManifest(manifest);
      if (bad) return fail(400, "bad_manifest", bad);
      if (manifest.agentSessionId !== r.agent_session_id || manifest.agent !== r.agent) return fail(400, "bad_manifest", "the copy is of another chat");
      if (opts.localCwd) r.local_cwd = opts.localCwd;
      if (opts.hostId) r.host_id = opts.hostId;
      try {
        return await exclusive(r, async () => {
          const id = storeTransfer(r, "up", manifest, { size: opts.size, model: opts.model, prompt: opts.prompt }, 0);
          if (opts.activate === false) {
            r.checkpoint = id;
            save(r);
            return json({ chat: toChat(r), thread: null } satisfies ToCloudResponse);
          }
          // Asking for Cloud by hand on a chat set to run here means: keep it there.
          if (r.policy === "here") r.policy = "cloud";
          const thread = await activate(r, manifest, opts, rc.principal, true);
          return json({ chat: toChat(r), thread } satisfies ToCloudResponse);
        });
      } catch (e) {
        const code = (e as { code?: string }).code;
        // The machine the move got, which the chat keeps for its next try: whoever asked can look at it, or delete it.
        const machineId = code === "moving" || !r.thread_id ? undefined : ctx.control.getThread(r.thread_id)?.machineId;
        const load = code === "moving" || !r.thread_id ? undefined : loads.get(r.thread_id);
        const details = { ...refusalFields(e).details, ...(machineId ? { machineId } : {}), ...(load ? { load: loadStateOf(load, Date.now()) } : {}) };
        return fail(code === "moving" || code === "inference_mode" ? 409 : 502, code ?? "restore_failed", (e as Error).message, Object.keys(details).length ? details : undefined);
      } finally {
        if (r.thread_id && !busy.has(r.id)) loads.delete(r.thread_id);
      }
    },
    "POST /v1/move/chats/:id/back/begin": async (req, rc) => {
      const r = owned(req.params.id!, rc);
      if (!r) return fail(404, "not_found", "no such chat");
      const b = (await req.json().catch(() => ({}))) as BackBeginRequest;
      const t = r.thread_id ? ctx.control.getThread(r.thread_id) : undefined;
      if (r.place !== "cloud" || !t?.machineId) return fail(409, "not_in_cloud", "the chat does not run in Cloud");
      requireMovable(r);
      try {
        return await exclusive(r, async () => {
          if (t.status === "working" || t.status === "starting") {
            if (!b.interrupt) return fail(409, "busy", "a turn is running; wait for it or interrupt it");
            ctx.control.cancel(t.id);
            for (let i = 0; i < 200 && t.status === "working"; i++) await sleep(50);
            if (t.status === "working") return fail(409, "busy", "the turn did not stop");
            requireMovable(r);
          }
          const guard = userTurns(t.id);
          const existing = storedTransfer(r.id, "down", guard);
          if (existing) {
            return json({ transferId: existing.id, manifest: JSON.parse(existing.manifest) as MoveManifest, chat: toChat(r) } satisfies BackBeginResponse);
          }
          const machineId = await machineFor(t, undefined, r);
          requireMovable(r);
          const out = await ctx.requestMachine<MachineExportResponse>(
            machineId, MOVE_NS, "export", { chatId: r.id, sessionId: t.sessionId, haves: (b.haves ?? []).slice(0, 64) }, startTimeoutMs,
          ); // prettier-ignore
          requireMovable(r);
          const bad = checkManifest(out.manifest);
          if (bad) return fail(502, "export_failed", bad);
          const transferId = storeTransfer(r, "down", out.manifest, null, guard);
          return json({ transferId, manifest: out.manifest, chat: toChat(r) } satisfies BackBeginResponse);
        });
      } catch (e) {
        const code = (e as { code?: string }).code;
        return fail(code === "moving" || code === "inference_mode" ? 409 : 502, code ?? "export_failed", (e as Error).message, refusalFields(e).details);
      }
    },
    "POST /v1/move/chats/:id/back/commit": async (req, rc) => {
      const r = owned(req.params.id!, rc);
      if (!r) return fail(404, "not_found", "no such chat");
      const b = (await req.json().catch(() => ({}))) as BackCommitRequest;
      const tr = b.transferId ? transfer(b.transferId) : undefined;
      const t = r.thread_id ? ctx.control.getThread(r.thread_id) : undefined;
      if (tr?.chat_id === r.id && tr.direction === "down" && tr.state === "applied" && r.place === "local") return json({ chat: toChat(r) });
      if (!tr || tr.chat_id !== r.id || tr.direction !== "down" || tr.state !== "stored" || !t) return fail(409, "no_transfer", "no such copy to finish");
      if (r.place !== "cloud") return fail(409, "not_in_cloud", "the chat does not run in Cloud");
      requireMovable(r);
      // The copy must still be the chat's latest state: a prompt sent after it was made voids it.
      if (t.status === "working" || userTurns(t.id) !== tr.guard) {
        ctx.sql.run("UPDATE move_transfers SET state = 'aborted' WHERE id = ?", tr.id);
        return fail(409, "changed", "the chat went on in Cloud after the copy was made; bring it back again");
      }
      if (t.machineId && ctx.control.isLinked(t.machineId))
        await ctx.requestMachine(t.machineId, MOVE_NS, "release", { chatId: r.id, sessionId: t.sessionId }, 15_000).catch(() => {});
      requireMovable(r);
      ctx.sql.run("UPDATE move_transfers SET state = 'applied' WHERE id = ?", tr.id);
      r.place = "local";
      r.epoch++;
      r.checkpoint = null;
      if (r.policy === "cloud") r.policy = "here"; // brought back by hand: it stays here
      save(r);
      ctx.control.updateThread(t.id, { status: "idle" });
      return json({ chat: toChat(r) });
    },
    "POST /v1/move/chats/:id/back/abort": async (req, rc) => {
      const r = owned(req.params.id!, rc);
      if (!r) return fail(404, "not_found", "no such chat");
      const b = (await req.json().catch(() => ({}))) as BackCommitRequest;
      ctx.sql.run("UPDATE move_transfers SET state = 'aborted' WHERE id = ? AND chat_id = ? AND state = 'stored'", b.transferId ?? "", r.id);
      return json({ chat: toChat(r) }); // the session never stopped, so the chat simply stays in Cloud
    },
    "POST /v1/move/presence": async (req, rc) => {
      const b = (await req.json().catch(() => ({}))) as PresenceRequest;
      if (!b.hostId || (b.state !== "awake" && b.state !== "sleeping")) return fail(400, "bad_request", "hostId and state are required");
      const owner = rc.principal?.userId ?? null;
      const now = Date.now();
      ctx.sql.run(
        "INSERT OR REPLACE INTO move_presence (owner_id, host_id, state, expires_at) VALUES (?, ?, ?, ?)", ownerKey(owner), b.hostId, b.state, now + leaseMs,
      ); // prettier-ignore
      const actions: MoveAction[] = [];
      const claimed = new Set<string>();
      for (const c of b.chats ?? []) {
        const r = find(c.id);
        if (!r || r.owner_id !== owner) continue;
        if (pinned(r)) continue;
        claimed.add(r.id);
        if (r.place === "cloud") {
          // The computer still thinks it runs the chat, but Cloud took it over.
          actions.push({ chatId: r.id, threadId: r.thread_id, action: "stop_local", reason: "Cloud took the chat over" });
          continue;
        }
        const working = c.working ? 1 : 0;
        if (r.working !== working || r.host_id !== b.hostId) {
          r.working = working;
          r.host_id = b.hostId;
          save(r);
        }
      }
      for (const r of ctx.sql.all<Row>("SELECT * FROM move_chats WHERE owner_id IS ?", owner)) {
        if (claimed.has(r.id) && r.place === "cloud") continue;
        const a = decide(r, now);
        if (a.action !== "none") actions.push(a);
      }
      return json({ leaseMs, renewMs, actions } satisfies PresenceResponse);
    },
    "POST /v1/move/blobs/missing": (req) => missing(req),
    "PUT /v1/move/blobs/:sha": (req) => putBlob(req.params.sha!, req),
    "GET /v1/move/blobs/:sha": (req) => getBlob(req.params.sha!),
    // The machine's side of the same store, authenticated by its link token.
    "POST /v1/move/machine/missing": { public: true, handler: (req, rc) => (isMachine(rc) ? missing(req) : fail(403, "forbidden", "forbidden")) },
    "PUT /v1/move/machine/blobs/:sha": {
      public: true,
      handler: (req, rc) => (isMachine(rc) ? putBlob(req.params.sha!, req) : fail(403, "forbidden", "forbidden")),
    },
    "GET /v1/move/machine/blobs/:sha": { public: true, handler: (req, rc) => (isMachine(rc) ? getBlob(req.params.sha!) : fail(403, "forbidden", "forbidden")) },
  };

  function isMachine(rc: RequestCtx): boolean {
    const tok = ctx.control.machineToken(rc.url.searchParams.get("machine") ?? "");
    return !!tok && tok === rc.url.searchParams.get("token");
  }

  return {
    name: "move",
    // Who watches for move actions is a socket's standing state: kept with the socket where memory is dropped.
    // The waits of a move are held by the request (or the sweep) that runs it.
    stickyExt: { ns: MOVE_NS, keep: ["watch"], drop: { unwatch: "watch" } },
    init(c) {
      ctx = c;
      leaseMs = o.leaseMs ?? Number(c.env.CLOUD_TS_MOVE_LEASE_MS ?? leaseMs);
      renewMs = o.renewMs ?? Math.min(renewMs, Math.max(1, Math.floor(leaseMs / 4)));
      c.sql.exec(`
        CREATE TABLE IF NOT EXISTS move_chats (id TEXT PRIMARY KEY, thread_id TEXT, agent TEXT NOT NULL, agent_session_id TEXT NOT NULL,
          title TEXT NOT NULL, policy TEXT NOT NULL, place TEXT NOT NULL, epoch INTEGER NOT NULL, owner_id TEXT, team_id TEXT,
          local_cwd TEXT, host_id TEXT, checkpoint TEXT, working INTEGER NOT NULL DEFAULT 0, updated_at INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS move_chats_thread ON move_chats (thread_id);
        CREATE TABLE IF NOT EXISTS move_unsaid (chat_id TEXT PRIMARY KEY);
        CREATE TABLE IF NOT EXISTS move_ready (chat_id TEXT PRIMARY KEY, machine_id TEXT NOT NULL, own INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS move_blobs (sha TEXT PRIMARY KEY, data BLOB NOT NULL, size INTEGER NOT NULL, created_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS move_transfers (id TEXT PRIMARY KEY, chat_id TEXT NOT NULL, direction TEXT NOT NULL, state TEXT NOT NULL,
          manifest TEXT NOT NULL, opts TEXT, guard INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS move_transfer_blobs (transfer_id TEXT NOT NULL, sha TEXT NOT NULL, PRIMARY KEY (transfer_id, sha)) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS move_transfer_blobs_sha ON move_transfer_blobs (sha);
        CREATE TABLE IF NOT EXISTS move_presence (owner_id TEXT NOT NULL, host_id TEXT NOT NULL, state TEXT NOT NULL, expires_at INTEGER NOT NULL,
          PRIMARY KEY (owner_id, host_id)) WITHOUT ROWID;
      `);
      for (const r of c.sql.all<Row>("SELECT * FROM move_chats WHERE thread_id IS NOT NULL")) byThread.set(r.thread_id!, r.id);
      const sweepMs = o.sweepMs ?? 5_000;
      timer?.();
      // Only while a chat could be taken over: an idle team arms no wake-up for this.
      if (sweepMs)
        timer = c.timers.every(sweepMs, () => sweep(), {
          when: () => !!c.sql.get("SELECT 1 AS x FROM move_chats WHERE policy = 'auto' AND place = 'local' AND working = 1 AND checkpoint IS NOT NULL LIMIT 1"),
        });
    },
    routes: () => routes,
    onThreadCreated(thread) {
      if (creating) firstRestore.set(thread.id, creating);
    },
    async beforeSessionStart({ thread, machine }) {
      const f = firstRestore.get(thread.id);
      if (!f) return;
      firstRestore.delete(thread.id);
      ctx.sql.run("DELETE FROM move_ready WHERE chat_id = ?", f.chatId); // the thread has its machine: a retry goes there
      const body: MachineRestoreRequest = { chatId: f.chatId, sessionId: thread.sessionId, manifest: f.manifest, skipUserTurns: 0, ...(f.load ? { reportAt: askReports(f.load) } : {}) };
      const r = await ctx.requestMachine<MachineRestoreResponse>(machine.id, MOVE_NS, "restore", body, startTimeoutMs);
      return { cwd: r.cwd };
    },
    onThreadEvent(thread, e) {
      const w = starting.get(thread.id);
      if (w) {
        if (e.ev.t === "status" && e.ev.status === "ready") w.resolve();
        else if (e.ev.t === "error") w.reject(new Error(e.ev.message));
        else if (e.ev.t === "status" && e.ev.status === "error") w.reject(new Error(e.ev.detail ?? "the session failed to start"));
      }
      if (e.ev.t !== "status" || e.ev.status !== "idle") return;
      const id = byThread.get(thread.id);
      const r = id ? find(id) : undefined;
      if (!r) return;
      // A turn ended in Cloud: tell the owner's clients if the chat should come home now.
      const a = decide(r);
      if (a.action === "bring_back") notify(r, "action", a);
    },
    onMachineExt(machineId, msg) {
      if (msg.ns !== MOVE_NS || msg.type !== "load") return;
      const report = loadReportOf(msg.body);
      if (!report) return;
      for (const [threadId, w] of loads) {
        const t = ctx.control.getThread(threadId);
        if (t?.sessionId !== report.sessionId || t.machineId !== machineId) continue;
        w.last = { report, at: Date.now() };
        const { step, atMs, inStepMs, outputAgoMs } = report;
        console.log(JSON.stringify({ msg: "cloud_v2.move_load", machine: machineId, step, at_ms: atMs, in_step_ms: inStepMs, output_ago_ms: outputAgoMs }));
      }
    },
    onClientExt(client, msg) {
      if (msg.ns !== MOVE_NS) return;
      if (msg.type === "watch") {
        watchers.add(client);
        if (msg.id) client.send({ op: "ext", ns: MOVE_NS, type: "watch.result", id: msg.id, body: { ok: true } });
      } else if (msg.type === "unwatch") watchers.delete(client);
    },
    onClientClose(client) {
      watchers.delete(client);
    },
    shutdown() {
      timer?.();
      timer = null;
      for (const w of starting.values()) w.reject(new Error("the control plane is stopping"));
    },
    sweep,
  };
}

/** Listed in FEATURES: one instance per control plane (see per-control.ts). */
export const move = perControl(() => moveFeature());
