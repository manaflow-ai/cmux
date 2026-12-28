import type {
  AgentKind,
  ChatEvent,
  CreateThreadRequest,
  Ext,
  FromControl,
  FromMachine,
  MachineInfo,
  MachineSize,
  Principal,
  StartMarks,
  StartStage,
  StoredEvent,
  ThreadInfo,
  ToMachine,
  TypedAt,
  TypedFrom,
  TermSeq,
} from "@cloud-ts/protocol";
import type { HarnessInfo, PromptPart, SessionResume, LinkSeq } from "@cloud-ts/protocol";
import {
  changesInferenceMode,
  isInferenceMode,
  isModelSetting,
  migrateLegacyModel,
  MODEL_FIELD_REQUIRED,
  NEW_INFERENCE_CHAT,
  newId,
  TYPED_MS,
  speaksProtocol,
} from "@cloud-ts/protocol";
import { binFrame, binParse } from "@cloud-ts/protocol/ext/bin";
import { LIMIT_CODES } from "@cloud-ts/protocol/ext/pricing";
import { compact, type Store } from "./db.ts";
import type { MachineBoot, MachineDriver, MachineOwner, ProviderState, ResumeHooks } from "./drivers/types.ts";
import type { Feature, FeatureCtx, LiveClient, MachineAdmission } from "./features/types.ts";
import { type PoolClock, PoolRetry, processClock } from "./pool-retry.ts";
import { refusalFields, Refused } from "./refusal.ts";
import { type NamedMessage, Unheard } from "./unheard.ts";
import { processRuntime, type Runtime } from "./runtime.ts";

export type Subscriber = LiveClient;
type LinkWaiter = { res: (l: Link) => void; rej: (e: Error) => void };
type Link = {
  send(m: ToMachine): void;
  sendBin?(frame: Uint8Array): void;
  warm: Partial<Record<AgentKind, number>>;
  connectedAt: number;
  harnesses?: HarnessInfo[];
  /** When the machine last sent anything on this link. */
  lastRx?: number;
  /** Its agent takes a named message once and says when it has it (`Named`): what was sent here may be sent again. */
  takesOnce?: boolean;
  epoch?: string;
  /** Its agent types what a viewer numbered once (`TypedFrom`): what was sent here may be sent again. */
  typesOnce?: boolean;
  /** The final config or error identifies the setting request that produced it. */
  confirmsConfig?: boolean;
  /** Which agent is on it (`hello.build`): the SHA-256 of its file. None from an agent of before it was said. */
  build?: string;
  /** It makes room for a next agent by itself (`hello.makesRoom`) and speaks this plane's protocol. */
  makesRoom?: boolean;
  /** Close the socket (a link gone silent). */
  close?(): void;
};

/**
 * A terminal and the client socket that drives it.
 * `open`: the terminal's open as sent, kept until the machine answers with the terminal's first bytes.
 * `reopen`: the same, kept for the terminal's life: sent first on a link the terminal was never asked for on (the
 * machine keeps a shell it still has, and one that lost it starts it again). `on`: the link it was last asked for on.
 * `queue`: what was typed while the machine's link is being asked for (a quiet link, a machine being woken), in
 * order; set only while that is under way. `queued`: its size. `dropped`: what did not fit.
 */
type TermOwner = {
  machineId: string;
  sub: Subscriber;
  open?: ToMachine;
  reopen?: ToMachine;
  on?: Link;
  /** Asked for while its machine slept, and nothing heard of its shell yet: `said` is called with its first word. */
  unmet?: { first: Promise<void>; said(): void };
  /** Its client counts what it has (`term.open` with `has`) and hears where each piece begins. */
  counts?: boolean;
  /** Its client is back and may lack output: the machine is asked for that before anything else (`termResume`). */
  behind?: boolean;
  resuming?: Promise<Link | "over" | "no link">;
  /** Its client is back: how far it had the output, and how much beyond that had gone into its dead connection as shown. */
  back?: { from: TermSeq; unseen: number };
  /** While the machine is asked. `met`: what follows the client's last byte has come. `past`: the end of what came beyond it. */
  asked?: { met?: boolean; past?: TermSeq };
  /** Its program ended while its client was away, and the client lacks some of the output before that. */
  exit?: FromControl;
  /** How far this side has what its shell printed. */
  out?: TermSeq;
  queue?: Waiting[];
  queued?: number;
  dropped?: number;
  closed?: boolean;
  /** Its client's connection was lost and may come back: until when it waits, and what the client is told then. */
  waits?: TermWait;
};

/** Closed terminals whose exit may still come: a shell asked for again meanwhile sends none, and its name stays. */
const TERMS_CLOSED_MAX = 200;

const unmet = () => {
  let said!: () => void;
  const first = new Promise<void>((res) => (said = res));
  return { first, said };
};

/** What a client asked for its terminal, as a runtime keeps it over a loss of memory. */
export type TermAsk = { cols: number; rows: number; threadId?: string };

/**
 * A terminal whose client's connection is gone. A client that ends its terminal says so (`term.close`). Its socket's end
 * says nothing about that, whatever the close code: a proxy or a deploy in between closes in the ordinary way as well,
 * and must not take the person's running program with it.
 * `sub` of its `TermOwner` keeps what is said meanwhile here. In memory only: it is what the terminal shows.
 */
type TermWait = { until: number; kept: FromControl[]; bytes: number; left: number; exited: boolean; over(): void };
/** How long such a terminal waits: as long as its client looks for a new connection (cmux-bridge term.ts TERM_REJOIN_MS). */
const TERM_HOLD_MS = 30_000;
/** What one may print meanwhile (base64). Past it the oldest goes: the newest is what the screen ends as. */
const TERM_HOLD_BYTES = 256 * 1024;
/** Terminals of one machine that may wait at a time; one more ends the one that has waited longest. */
const TERM_HOLD_MAX = 8;
/** How often it is looked whether one has waited long enough. */
const TERM_HOLD_SWEEP_MS = 5_000;

/** What of `data` (base64), which begins at `seq`, its client does not have yet: output sent again after a lost link overlaps. */
function unheardOf(o: TermOwner, data: string, [shell, at]: TermSeq): string {
  const end = at + Buffer.byteLength(data, "base64");
  const have = o.out?.[0] === shell ? o.out[1] : at;
  if (end <= have) return "";
  o.out = [shell, end];
  return have > at ? Buffer.from(data, "base64").subarray(have - at).toString("base64") : data;
}

/** A piece of a terminal's output, to its client: once, and with no hole in it while the machine is asked for what lacks. */
function pass(o: TermOwner, termId: string, data: string, seq: TermSeq) {
  if (o.asked && !o.asked.met) {
    if (o.out?.[0] === seq[0] && seq[1] > o.out[1]) {
      o.asked.past = [seq[0], seq[1] + Buffer.byteLength(data, "base64")];
      return;
    }
    o.asked.met = true;
  }
  const rest = unheardOf(o, data, seq);
  if (!rest) return;
  // While its client is away the place is kept too: whether that client counts is known when it is back.
  const at = o.out![1] - Buffer.byteLength(rest, "base64");
  o.sub.send({ op: "term.data", termId, data: rest, ...(o.counts || o.waits ? { seq: [seq[0], at] satisfies TermSeq } : {}) });
}

/** Kept for a client that is away, at most `TERM_HOLD_BYTES` of output: the oldest goes first. */
function keep(w: TermWait, m: FromControl) {
  // An error of the time it was away says nothing to a client that opens the terminal again.
  if (m.op === "error") return;
  w.kept.push(m);
  if (m.op !== "term.data") return;
  w.bytes += m.data.length;
  for (let i = 0; w.bytes > TERM_HOLD_BYTES && i < w.kept.length; ) {
    const old = w.kept[i]!;
    if (old.op !== "term.data") {
      i++;
      continue;
    }
    // The newest alone may be too much: its end stays.
    const rest = old === m ? Buffer.from(old.data, "base64").subarray(-((TERM_HOLD_BYTES / 4) * 3)).toString("base64") : "";
    w.left += old.data.length - rest.length;
    w.bytes -= old.data.length - rest.length;
    const cut = Buffer.byteLength(old.data, "base64") - Buffer.byteLength(rest, "base64");
    if (rest) w.kept[i++] = { ...old, data: rest, ...(old.seq ? { seq: [old.seq[0], old.seq[1] + cut] satisfies TermSeq } : {}) };
    else w.kept.splice(i, 1);
  }
}

/** `typed`: when a person typed it, by this side's clock; only for input its viewer numbered. */
type Waiting = { msg: ToMachine; typed?: number };

/** How long a machine that was asked for the output a client lacks may take to have sent it. */
const TERM_ASK_MS = 5_000;

/** What waits for one sleeping machine's next link, at most (`sendAwake`). */
const AWAKE_MAX = 64;

/** Pickers a client may change on a thread: model, effort, mode, and other harness settings by config id. */
export type ThreadConfig = { model?: string; inferenceMode?: ThreadInfo["inferenceMode"]; effort?: string; mode?: string; config?: Record<string, string> };

function checkExtraSettings(config: ThreadConfig["config"], thread?: ThreadInfo) {
  if (config && Object.keys(config).some((id) => isModelSetting(id, thread?.options?.config))) throw new Error(MODEL_FIELD_REQUIRED);
}

export type PromptExtras = { content?: PromptPart[]; steer?: boolean; submissionId?: string; onReplay?: (seq: number) => void };

/** `ownerId`: the person the machine was made for (null: a pool spare, an internal caller). `held`: the
 * chat a spare is kept for until then (`machineForChat`). `wakeAt`: when the wake under way was asked for, only while
 * the state is "resuming". Never sent to clients. */
export type Machine = MachineInfo & { providerId: string; token: string; ownerId?: string | null; held?: { by: string; until: number }; wakeAt?: number };
/** How long a spare is held for a chat that asked about it: a move's upload, and no longer if none follows. */
const SPARE_HOLD_MS = 3 * 60_000;
/**
 * When a spare is given up and another machine taken: when its agent has not dialed in this long after it was made (or
 * asked for, if it was made before), and when its making has gone on for longer than a making does. That one counts
 * from its start, not from the ask: a spare the pool began a few seconds before is nearly always done sooner than a new
 * machine would be, and one long past its time is not waited for at all.
 *
 * Production, the day to 2026-12-26 06:07Z: an agent dialed in within 2.3 s of its machine's making (p95 of 27 cold
 * starts) and 2.9 s of a wake (p95 of 20). A making is the provider's create (p95 18.6 s of 27 cold, 30.3 s of 19 on
 * their own machine) and the agent's install (p95 2.8 s of those 19; the other groups' p95 is a stalled download, fixed
 * at 04:06Z that day): 33 s, and some room. Three starts in staging waited up to 23.2 s for a spare being made.
 */
export const SPARE_LINK_MS = 10_000;
export const SPARE_MAKE_MS = 40_000;
/** How long a wake may go without its agent's link or its provider's answer. Five times the
 * slowest wake seen in use, and as long as the link was waited for before. */
const WAKE_LIMIT_MS = 60_000;
/**
 * How long an older agent's link is held back for its successor's: until this long after the install ended, and while
 * the install runs, this long from its start (below WAKE_LIMIT_MS, so what waits for the machine still gets a link).
 */
const OLDER_AFTER_INSTALL_MS = 5_000;
const OLDER_HELD_MS = 45_000;
/** A wake an earlier life of the plane left this long ago is started again without being asked: someone was waiting for it. */
const WAKE_WANTED_MS = 2 * 60_000;
/** How long the provider may take to say where a machine is (`takeUp`). */
const STATE_READ_MS = 5_000;

export type ControlOpts = {
  store: Store;
  driver: MachineDriver;
  controlUrl: () => string; // ws://…/v1/machine, known once the server listens
  pool: Partial<Record<MachineSize, number>>; // warm machines kept per size
  warmAgents: string; // CLOUD_TS_WARM for new machines, e.g. "claude:1"
  idlePauseMs: number; // pause a non-pooled machine idle this long; 0: never
  /** How long a request for a thread waits for its machine to dial in before it is refused (default 60 s). */
  linkWaitMs?: number;
  /** How long a wake may go without an answer before the machine can be asked again (default 60 s). */
  wakeLimitMs?: number;
  /** How long a spare is held for a chat about to start (`machineForChat`). */
  spareHoldMs?: number;
  features?: Feature[];
  env?: Record<string, string | undefined>;
  /** Timers and keep-alive of the host runtime. Default: a long-lived process. */
  runtime?: Runtime;
  /**
   * Ping every linked machine this often and drop a link silent for three periods, so a link a
   * relay between the two dropped without a close is noticed on both ends (the agent redials when
   * pings stop). 0 or unset: no pings (an edge object that must be free to sleep).
   */
  linkPingMs?: number;
  /**
   * With a driver that pauses machines by itself (`pausesIdle`): a link quiet this long is asked (`ping`) before it
   * is used (default 15 s), and a machine that has not answered within `linkProbeMs` (default 2.5 s) is woken.
   */
  linkQuietMs?: number;
  linkProbeMs?: number;
  /** How long keys wait for the first word of a terminal that was asked for while its machine slept (default 1 s). */
  termMeetMs?: number;
  /** What one terminal may hold of typed input while its machine wakes (default 256 KiB); the rest is dropped. */
  termQueueBytes?: number;
  /** How long a terminal waits for a client whose connection is gone (default 30 s; 0: not at all). */
  termHoldMs?: number;
  /** One line per machine lifecycle event (link up and down, create failures). */
  log?: (line: string) => void;
  /** Something for a chat went out again on its machine's next link: what it was, and how often it has been sent now. */
  onSentAgain?: (what: SentAgain) => void;
  /** A spare never dialed in for whoever waited, and another machine was taken (`spareLink`). */
  onSpareSilent?: (what: SpareSilent) => void;
  /**
   * The SHA-256 of the machine agent this host's driver installs with every `resume`. A machine that woke with an
   * older one gets nothing on that agent's link while the install may still end it (`driverResume`).
   */
  agentBuild?: string;
  /**
   * The driver lays that agent beside a running one that makes room by itself (`hello.makesRoom`) and does not end it,
   * unless it speaks another protocol. Such an agent is used like the current one.
   */
  agentBeside?: boolean;
  /** Which agent a machine linked with, against the one the driver installs. No id: for a count. */
  onAgent?: (what: { is: "current" | "older" | "refused"; makesRoom: boolean; waitedMs?: number }) => void;
  /** The clock an older agent's link is held back by (the tests'). */
  olderClock?: Pick<PoolClock, "after" | "now">;
  /** `FeatureCtx.routeTag`: how a stateless front finds this control plane from a token it issued. Default: nothing. */
  routeTag?: () => string;
  /** Live sockets carry a `LiveClient.id` that outlives memory (edge): features may store state under it. */
  socketNames?: boolean;
  /** `FeatureCtx.localFetch`. */
  localFetch?: (req: Request) => Promise<Response>;
  /**
   * For a driver that acts as the person asking: a mark of the sign-in the current request carries, never the sign-in
   * itself; undefined outside a person's request. A pool a refusal stopped is tried again with a new one.
   */
  signIn?: () => string | undefined;
  /** The clock of the pool's retries (the tests'). */
  poolClock?: PoolClock;
  /** The clock a spare's silence is measured on (`spareLink`). Default: the process's. */
  spareClock?: Pick<PoolClock, "after" | "now">;
};

export type CreateMachineOpts = {
  size: MachineSize;
  pooled?: boolean;
  name?: string;
  snapshot?: string;
  teamId?: string | null;
  environmentId?: string | null;
  /** The person it is made for; a driver that acts for a person reads it from the record (drivers/types.ts MachineOwner). */
  ownerId?: string | null;
};

type ExtReply = Extract<FromMachine, { op: "ext" }>;

/** The team of the built-in local/operator principal (no accounts, or CLOUD_TS_API_TOKEN). */
export const LOCAL_TEAM = "local";

/**
 * A wake of a machine that was paused or asleep, for someone's work: timed from the request that needed the machine
 * (a prompt, the person typing in a chat, a command, a terminal) to the agent being ready for it, the end a start's
 * `session_ready` has. For a prompt that is its `turn_start` (the agent took it); for anything else the link (the
 * agent can be asked now). Marks: ms since that request. `provider_resumed`: the provider answered the wake;
 * `vm_started`: the provider said the VM runs (drivers that can say); `linked`: the agent dialed in;
 * `session_loaded`: an agent that lost the session loaded it again before the prompt.
 */
export type ResumeMarks = Partial<Record<"vm_started" | "provider_resumed" | "linked" | "session_loaded" | "ready", number>>;
/** What asked for the wake: a prompt, a person typing in a chat, another chat action, or the machine itself (exec, terminal, files, API). */
export type ResumeVia = "prompt" | "typing" | "thread" | "machine";
export type ResumeSample = { at: number; machineId: string; threadId: string | null; via: ResumeVia; ready_ms: number; marks: ResumeMarks };
/** How long after it was sent a prompt no agent took is still sent again on the machine's next link. */
const PROMPT_AGAIN_MS = 120_000;
export type SentAgain = { op: NamedMessage["op"] | "session.start"; sends: number };
/** Who waited for a spare in vain, and how long. */
export type SpareSilent = { for: "chat" | "move"; waited_ms: number };
type Wake = { at: number; t0: number; via: ResumeVia; threadId: string | null; promptId?: string; marks: ResumeMarks };
/** A wake not done in this long is not a resume time (the prompt failed, the machine never came back): dropped. */
const WAKE_SAMPLE_MAX_MS = 10 * 60_000;
/** Resume samples kept (the census reads the last day). */
const RESUME_KEEP_MS = 48 * 3_600_000;

/**
 * True when a principal may see a team-scoped record. No principal is an internal caller and
 * sees everything. A record without a team (a pool spare, anything an internal caller made)
 * belongs to the operator: only the local principal sees it, never a signed-in team.
 */
export function visibleTo(p: Principal | null | undefined, teamId: string | null | undefined) {
  if (!p) return true;
  return teamId ? p.teamId === teamId : p.teamId === LOCAL_TEAM;
}

/** How long a question to a machine waits for the machine's link before it fails. */
const LINK_WAIT_MS = 120_000;

/**
 * The control plane's logic, independent of the HTTP server: machines and their links,
 * the warm pool, threads and their event logs, the start path with its marks, and the
 * feature hooks (see features/types.ts).
 */
export class Control {
  readonly machines = new Map<string, Machine>();
  private links = new Map<string, Link>();
  /** Each machine's harnesses as it last reported them, kept while it sleeps (its link gone) until it is deleted. */
  private lastHarnesses = new Map<string, HarnessInfo[]>();
  private linkWaiters = new Map<string, LinkWaiter[]>();
  /**
   * The last numbered session message taken from each machine (see LinkSeq). Also in SQL (`link_seq`): a plane
   * that restarted while a machine's link was down still knows what it has, so the agent sends the rest again
   * (a turn end lost with the link would otherwise leave its chat working for ever).
   */
  private linkSeq = new Map<string, LinkSeq>();
  /**
   * The session start each thread still waits on (sent, not yet answered by `session.ready`). Memory only: it
   * carries the session's environment. A machine that links again gets it again (its agent joins a start under
   * way, and answers one it already finished), so a start sent into a dying link, or to an agent that restarted,
   * is not lost.
   */
  private pendingStart = new Map<string, { machineId: string; msg: Extract<ToMachine, { op: "session.start" }>; sends: number }>();
  /** What a person did in a chat that its machine's agent has not said it has. Kept past a restart (see there). */
  private unheard: Unheard<Link>;
  /** Messages that wait for their machine's link; Stop reaches them here, before they are sent. */
  private unsent = new Set<{ threadId: string; stopped: boolean }>();
  private startSweep: (() => void) | null = null;
  private wakeSweep: (() => void) | null = null;
  private threads = new Map<string, ThreadInfo>();
  private bySession = new Map<string, string>(); // sessionId -> threadId
  private subs = new Map<string, Set<Subscriber>>(); // threadId -> subscribers
  private globalSubs = new Set<Subscriber>();
  private clients = new Map<string, Subscriber>(); // LiveClient.id -> the connected socket (runtimes that name sockets)
  private t0= new Map<string, number>(); // threadId -> start time (performance.now)
  /** The wake under way of each machine, for its resume sample (`resumeSamples`). */
  private wakes = new Map<string, Wake>();
  /** Each machine's last finished wake whose provider had not answered yet: the answer still marks its sample. */
  private wakesDone = new Map<string, Wake>();
  /** The chat request waiting for each machine now: what a wake that begins meanwhile is timed from. */
  private wakeFor = new Map<string, { via: ResumeVia; threadId: string; promptId?: string; at: number; t0: number }>();
  /** Machines a new thread's start is waiting for: their wake is that start's (`marks.path`), not a resume sample. */
  private placing = new Set<string>();
  private termOwners = new Map<string, TermOwner>();
  /** The asks (`term.open`'s `as`) whose terminal was closed since: their exit is news to nobody, whoever has the id by then. */
  private termsClosed = new Set<string>();
  private holdSweep: (() => void) | null = null;
  private extWaiters = new Map<string, { resolve: (v: unknown) => void; reject: (e: Error) => void }>();
  private idleTimer: (() => void) | null = null;
  private pingTimer: (() => void) | null = null;
  private readonly rt: Runtime;
  readonly features: Feature[];
  private binFeatures = new Map<string, Feature>(); // binNs -> feature
  readonly ctx: FeatureCtx;

  constructor(private readonly o: ControlOpts) {
    this.features = o.features ?? [];
    for (const f of this.features) if (f.binNs) this.binFeatures.set(f.binNs, f);
    this.rt = o.runtime ?? processRuntime;
    this.olderClock = o.olderClock ?? processClock;
    this.spareClock = o.spareClock ?? processClock;
    this.poolRetry = new PoolRetry(() => this.refillPool(), o.signIn, o.poolClock);
    for (const m of o.store.machines()) if (m.state !== "deleted") this.machines.set(m.id, m as Machine);
    for (const t of o.store.threads(1000)) {
      this.threads.set(t.id, t);
      this.bySession.set(t.sessionId, t.id);
    }
    this.unheard = new Unheard(o.store.sql);
    o.store.sql.exec("CREATE TABLE IF NOT EXISTS link_seq (machine_id TEXT PRIMARY KEY, epoch TEXT NOT NULL, n INTEGER NOT NULL) WITHOUT ROWID");
    o.store.sql.exec(
      "CREATE TABLE IF NOT EXISTS resume_samples (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL, machine_id TEXT NOT NULL, thread_id TEXT, via TEXT NOT NULL, ready_ms REAL NOT NULL, marks TEXT NOT NULL)",
    );
    for (const r of o.store.sql.all<{ machine_id: string; epoch: string; n: number }>("SELECT machine_id, epoch, n FROM link_seq")) {
      if (this.machines.has(r.machine_id)) this.linkSeq.set(r.machine_id, [r.epoch, r.n]);
      else o.store.sql.run("DELETE FROM link_seq WHERE machine_id = ?", r.machine_id);
    }
    const self = this;
    this.ctx = {
      control: this,
      sql: o.store.sql,
      driver: o.driver,
      env: o.env ?? process.env,
      timers: this.rt.timers,
      waitUntil: (p) => this.rt.waitUntil(p),
      ...(o.socketNames ? { clientById: (id: string) => self.clients.get(id) } : {}),
      ...(o.localFetch ? { localFetch: o.localFetch } : {}),
      routeTag: () => o.routeTag?.() ?? "",
      sendToMachine: (id, m) => {
        const l = self.links.get(id);
        if (!l) return false;
        l.send(m);
        return true;
      },
      sendBinToMachine: (id, ns, payload) => {
        const l = self.links.get(id);
        if (!l?.sendBin) return false;
        l.sendBin(binFrame(ns, payload));
        // Stream bytes (a terminal's keys, a transfer) to a machine that has said nothing lately: it is asked, and
        // woken when its provider paused it. What went on the paused link is the stream's own to send again.
        if (self.linkQuiet(id, l)) self.rt.waitUntil(self.probed(id, l).catch(() => {}));
        return true;
      },
      requestMachine: <T>(id: string, ns: string, type: string, body?: unknown, timeoutMs = 120_000) => {
        const p = self.requestMachine<T>(id, ns, type, body, timeoutMs);
        // The answer comes on the machine's socket: stay in memory for it (a no-op on a long-lived process).
        self.rt.waitUntil(p);
        return p;
      },
      broadcast: (m, teamId) => {
        for (const s of self.globalSubs) if (teamId === undefined || visibleTo(s.principal, teamId)) s.send(m);
      },
    };
    if (o.linkPingMs)
      this.pingTimer = this.rt.timers.every(o.linkPingMs, async () => {
        this.pingLinks(o.linkPingMs!);
        await this.republish();
        await this.nudgeUnlinked();
      });
    this.holdSweep = this.rt.timers.every(TERM_HOLD_SWEEP_MS, () => this.endWaited(), { when: () => this.waitingTerms().length > 0 });
    // A start whose session was sent by an earlier life of this plane has nothing here that could send it again.
    this.startSweep = this.rt.timers.every(15_000, () => this.endLostStarts(), { when: () => this.lostStarts().length > 0 });
    if (o.idlePauseMs)
      this.idleTimer = this.rt.timers.every(Math.min(o.idlePauseMs, 30_000), () => this.pauseIdle(), {
        when: () => [...this.machines.values()].some((m) => m.state === "ready" && !m.pooled && !m.keep),
      });
  }

  /** Runs every feature's init. Call once after construction, before serving. */
  async init() {
    for (const f of this.features) await f.init?.(this.ctx);
    this.takeUpLeft();
    // Needed while a machine wakes or pauses, so an edge object that is restarted in the middle comes back for it.
    const between = () => [...this.machines.values()].some((m) => m.state === "resuming" || m.state === "pausing");
    this.wakeSweep = this.rt.timers.every(60_000, () => this.takeUpLeft(), { when: between });
  }

  // ---------- machines ----------

  private async boot(m: Machine): Promise<MachineBoot> {
    // CLOUD_TS_MACHINE_ENV: a JSON object of extra env for every machine's agent. A local machine
    // inherits this process's env; a real one only gets what its boot carries. Features win.
    const env: Record<string, string> = {};
    try {
      for (const [k, v] of Object.entries(JSON.parse(this.ctx.env.CLOUD_TS_MACHINE_ENV || "{}") as Record<string, unknown>)) if (typeof v === "string") env[k] = v;
    } catch {
      // not JSON: no extra env
    }
    for (const f of this.features) Object.assign(env, (await f.machineEnv?.(this.machineInfo(m), this.ctx)) ?? {});
    return { machineId: m.id, token: m.token, controlUrl: this.o.controlUrl(), warm: this.o.warmAgents, env };
  }

  private setMachine(m: Machine, patch: Partial<Machine>) {
    Object.assign(m, patch);
    if (m.state !== "resuming") delete m.wakeAt;
    this.o.store.putMachine(m);
    for (const s of this.globalSubs) if (visibleTo(s.principal, m.teamId)) s.send({ op: "machine", machine: this.machineInfo(m) });
  }

  /** Patch a machine's record (name, keep, ttlAt, …) and tell clients. */
  updateMachine(id: string, patch: Partial<MachineInfo>) {
    const m = this.machines.get(id);
    if (!m) throw new Error(`no machine ${id}`);
    this.setMachine(m, patch);
    return this.machineInfo(m);
  }

  getMachine(id: string): MachineInfo | undefined {
    const m = this.machines.get(id);
    return m && this.machineInfo(m);
  }

  providerId(id: string): string | undefined {
    return this.machines.get(id)?.providerId;
  }

  isLinked(id: string) {
    return this.links.has(id);
  }

  /** Features may refuse a create or resume (caps). Synchronous hooks run with no yield before the record exists. */
  private admit(a: MachineAdmission): Promise<unknown> | null {
    const waits: Promise<void>[] = [];
    for (const f of this.features) {
      const r = f.admitMachine?.(a, this.ctx);
      if (r) waits.push(r);
    }
    return waits.length ? Promise.all(waits) : null;
  }

  /**
   * The name of the next machine a person did not name: `machine-N`, one past the highest N in use. Counting the
   * machines instead gave two machines one name once any had been deleted.
   */
  private nextMachineName(): string {
    let top = 0;
    for (const m of this.machines.values()) {
      const n = m.state === "deleted" ? null : /^machine-(\d{1,9})$/.exec(m.name);
      if (n) top = Math.max(top, Number(n[1]));
    }
    return `machine-${top + 1}`;
  }

  async createMachine(o: CreateMachineOpts): Promise<Machine> {
    const admitted = this.admit({ action: "create", size: o.size, teamId: o.teamId ?? null, pooled: !!o.pooled });
    if (admitted) await admitted;
    const now = Date.now();
    const m: Machine = {
      id: newId("m"),
      name: o.name ?? this.nextMachineName(),
      size: o.size,
      state: "creating",
      driver: this.o.driver.name,
      createdAt: now,
      lastActiveAt: now,
      pooled: !!o.pooled,
      teamId: o.teamId ?? null,
      environmentId: o.environmentId ?? null,
      providerId: "",
      token: `${newId("tok")}${this.ctx.routeTag()}`,
      ownerId: o.ownerId ?? null,
    };
    this.machines.set(m.id, m);
    this.setMachine(m, {});
    let answered!: () => void;
    this.making.set(m.id, { since: this.spareClock.now(), done: new Promise<void>((res) => (answered = res)) });
    let providerId: string;
    try {
      ({ providerId } = await this.o.driver.create({ size: o.size, boot: await this.boot(m), snapshot: o.snapshot, owner: this.ownerOf(m) }));
    } catch (e) {
      this.making.delete(m.id);
      this.silent.delete(m.id);
      this.unwanted.delete(m.id);
      answered();
      // A machine whose create failed is gone (the driver deletes what it made of it): a pool
      // spare stuck in "creating" would hold its place in the pool for ever. Whether and when
      // the pool tries again is pool-retry.ts's.
      this.log(`machine ${m.id} create failed: ${(e as Error).message}`);
      this.machines.delete(m.id);
      this.lastHarnesses.delete(m.id);
      // Whoever waits for its agent (a chat placed on a spare that was still being made) waits for nothing now:
      // told so, it makes its own machine (`place`). Left waiting, the chat sat on "machine" for good.
      for (const w of this.linkWaiters.get(m.id) ?? []) w.rej(new NotMade(e));
      this.linkWaiters.delete(m.id);
      this.setMachine(m, { state: "deleted" });
      if (m.pooled) this.poolRetry.failed(e);
      throw e;
    }
    this.making.delete(m.id);
    answered();
    if (this.unwanted.delete(m.id)) {
      this.setMachine(m, { providerId, state: "booting" });
      await this.deleteMachine(m.id);
      throw new Refused(MACHINE_DELETED, "the machine was given up before it was made", undefined, 410);
    }
    if (m.pooled) this.poolRetry.made();
    // Its minute to dial in (`claimPooled`, `nudgeUnlinked`) counts from now, when the VM exists, not from the record.
    if (!this.links.has(m.id)) this.unlinkedSince.set(m.id, Date.now());
    this.log(`machine ${m.id} created (${providerId})${m.pooled ? " for the pool" : ""}`);
    this.setMachine(m, { providerId, state: this.links.has(m.id) ? "ready" : "booting" });
    if (!m.pooled) this.poolChanged();
    return m;
  }

  private log(line: string) {
    this.o.log?.(line);
  }

  /** Whose machine a driver call is about, from its record (so it survives a memory drop). */
  ownerOf(m: Machine): MachineOwner {
    return { machineId: m.id, teamId: m.teamId ?? null, ownerId: m.ownerId ?? null };
  }

  /** `ownerOf` by machine id, for a feature that calls the driver itself. */
  machineOwner(id: string): MachineOwner | undefined {
    const m = this.machines.get(id);
    return m && this.ownerOf(m);
  }

  /** A live socket that has a name (`LiveClient.id`): found again by it after a memory drop. */
  registerClient(sub: Subscriber) {
    if (sub.id) this.clients.set(sub.id, sub);
  }

  private publishedUrl = "";
  /** Since when each machine has had no link (the plane's start counts as a loss), and when it was last nudged. */
  private unlinkedSince = new Map<string, number>();
  private nudgedAt = new Map<string, number>();
  private readonly startedAt = Date.now();

  /**
   * A running machine without a link for a minute gets its boot written again, with the current
   * address: the agent takes that as "dial now", and as the new address when it changed. This
   * reaches an agent holding an address that no longer answers, e.g. after the plane restarted
   * behind a relay with a new name. Not for local machines: they are this process's children.
   */
  private async nudgeUnlinked() {
    if (this.o.driver.name === "local") return;
    const now = Date.now();
    for (const m of [...this.machines.values()]) {
      if (!m.providerId || this.links.has(m.id) || !(m.state === "ready" || m.state === "booting" || m.state === "busy")) continue;
      // A machine that has linked and whose provider pauses by itself is asleep, not lost: writing its boot would
      // wake it every two minutes, for nobody. It is woken when something needs it (`waitLink`). One with a turn
      // running is not asleep: its link is lost, or its VM is, and only this sweep would find that out.
      const working = [...this.threads.values()].some((t) => t.machineId === m.id && t.status === "working");
      if (this.o.driver.capabilities.pausesIdle && !m.pooled && m.state !== "booting" && !working) continue;
      const since = Math.max(this.unlinkedSince.get(m.id) ?? this.startedAt, m.createdAt);
      if (m.pooled && now - since > 5 * 60_000) {
        // A spare nobody uses that has not dialed in for minutes will not: make a new one.
        this.log(`pool machine ${m.id} has had no link for ${Math.round((now - since) / 1000)} s: replacing it`);
        await this.deleteMachine(m.id).catch((e) => this.log(`machine ${m.id}: not deleted: ${(e as Error).message}`));
        continue;
      }
      if (now - since < 60_000 || now - (this.nudgedAt.get(m.id) ?? 0) < 120_000) continue;
      this.nudgedAt.set(m.id, now);
      this.log(`machine ${m.id} has had no link for ${Math.round((now - since) / 1000)} s: writing its boot again`);
      await this.driverResume(m, await this.boot(m)).catch(async (e) => {
        this.log(`machine ${m.id}: boot not written: ${(e as Error).message}`);
        // The provider no longer has the VM: a spare is replaced now, not after five more minutes, and a chat's
        // machine is gone with its chats, which say so instead of working for ever.
        await this.vmGone(m, e);
      });
    }
  }
  /**
   * The address machines dial changed (the relay in front of this plane came back under a new
   * name): rewrite the boot of every running machine, so its agent dials the new one. A paused
   * machine gets it when it resumes.
   */
  private async republish() {
    const u = this.o.controlUrl();
    if (!u || u === this.publishedUrl) return;
    const first = !this.publishedUrl;
    this.publishedUrl = u;
    if (first) return;
    this.log(`machine address is now ${u}: telling the running machines`);
    for (const m of [...this.machines.values()]) {
      if (!m.providerId || m.state === "paused" || m.state === "pausing" || m.state === "deleted") continue;
      await this.driverResume(m, await this.boot(m)).catch((e) => this.log(`machine ${m.id}: new address not written: ${(e as Error).message}`));
    }
  }

  /** Ping every link; drop one that has said nothing for three periods (the agent redials). */
  private pingLinks(every: number) {
    const now = Date.now();
    for (const [id, l] of this.links) {
      if (now - (l.lastRx ?? l.connectedAt) > 3 * every + 5000) {
        this.unlinkedSince.set(id, now);
        this.log(`machine ${id} link silent for ${Math.round((now - (l.lastRx ?? l.connectedAt)) / 1000)} s: dropped`);
        this.links.delete(id);
        l.close?.();
        continue;
      }
      l.send({ op: "ping", at: now });
    }
  }

  machineInfo(m: Machine): MachineInfo {
    const { providerId: _p, token: _t, ownerId: _o, held: _h, wakeAt: _w, ...info } = m;
    return info;
  }

  listMachines(p?: Principal | null): MachineInfo[] {
    return [...this.machines.values()]
      .filter((m) => m.state !== "deleted" && visibleTo(p, m.teamId))
      .map((m) => this.machineInfo(m));
  }

  async pauseMachine(id: string) {
    const m = this.machines.get(id);
    if (!m || m.state === "paused") return;
    this.setMachine(m, { state: "pausing" });
    this.pausing.add(id);
    try {
      await this.o.driver.pause(m.providerId, this.ownerOf(m));
    } catch (e) {
      // Not paused: it runs on. Left as "pausing" nothing paused it again, and no request woke it.
      if ((m.state as MachineInfo["state"]) === "pausing") this.setMachine(m, { state: "ready" });
      const link = this.links.get(id);
      if (link) this.termsAwake(id, link);
      throw e;
    } finally {
      this.pausing.delete(id);
    }
    this.setMachine(m, { state: "paused" });
  }

  private readonly olderClock: Pick<PoolClock, "after" | "now">;
  private readonly spareClock: Pick<PoolClock, "after" | "now">;
  /** The driver's resumes under way, by machine: how many, and when the last began. */
  private installing = new Map<string, { n: number; since: number }>();
  /** The links of older agents held back meanwhile (`driverResume`); `drop` ends the wait for a successor. */
  private older = new Map<string, { link: Link; hello?: Extract<FromMachine, { op: "hello" }>; drop: () => void }>();

  /**
   * The driver's resume. With `agentBuild` it also puts this version's agent on the machine and ends an older one, but
   * the older one runs on in the machine's memory and dials in first. What it was sent then went with it: the turn began,
   * its agent was ended, and the chat stayed "working" with no answer. So its link is held back, and the machine
   * counts as linked at its successor's hello. One that nothing replaces is used after all, a little later.
   */
  private async driverResume(m: Machine, boot: MachineBoot, hooks?: ResumeHooks): Promise<void> {
    if (!this.o.agentBuild) return this.o.driver.resume(m.providerId, boot, this.ownerOf(m), hooks);
    this.installing.set(m.id, { n: (this.installing.get(m.id)?.n ?? 0) + 1, since: this.olderClock.now() });
    const l = this.links.get(m.id);
    if (l && this.endsWithInstall(l)) {
      this.links.delete(m.id);
      this.holdOlder(m.id, l);
    }
    try {
      await this.o.driver.resume(m.providerId, boot, this.ownerOf(m), hooks);
    } finally {
      const i = this.installing.get(m.id);
      if (i && --i.n <= 0) this.installing.delete(m.id);
      const o = this.older.get(m.id);
      if (o && !this.installing.has(m.id)) {
        o.drop();
        o.drop = this.olderClock.after(OLDER_AFTER_INSTALL_MS, () => this.useOlder(m.id, o.link));
      }
    }
  }

  private agentSeen(msg: Extract<FromMachine, { op: "hello" }>) {
    if (!this.o.agentBuild || !this.o.onAgent) return;
    const is = msg.build === this.o.agentBuild ? "current" : msg.refused && this.o.agentBuild.startsWith(msg.refused) ? "refused" : "older";
    try {
      this.o.onAgent({ is, makesRoom: msg.makesRoom === true, ...(typeof msg.nextWaitsMs === "number" ? { waitedMs: Math.round(msg.nextWaitsMs) } : {}) });
    } catch (e) {
      this.log(`onAgent threw: ${(e as Error)?.message ?? e}`);
    }
  }

  /** Whether an install ends the agent on this link. */
  private endsWithInstall(l: Link): boolean {
    return this.o.agentBuild !== undefined && l.build !== this.o.agentBuild && !(this.o.agentBeside && l.makesRoom);
  }

  private holdOlder(machineId: string, link: Link, hello?: Extract<FromMachine, { op: "hello" }>) {
    this.dropOlder(machineId);
    this.log(`machine ${machineId} linked with an older agent while this version's is installed: waiting for that one`);
    const ran = this.olderClock.now() - (this.installing.get(machineId)?.since ?? 0);
    const drop = this.olderClock.after(Math.max(OLDER_HELD_MS - ran, OLDER_AFTER_INSTALL_MS), () => this.useOlder(machineId, link));
    this.older.set(machineId, { link, hello, drop });
  }

  private dropOlder(machineId: string) {
    this.older.get(machineId)?.drop();
    this.older.delete(machineId);
  }

  /** Its successor did not come (the install failed, changed nothing, or hangs): the older agent's link is the machine's. */
  private useOlder(machineId: string, link: Link) {
    const o = this.older.get(machineId);
    if (o?.link !== link) return;
    this.dropOlder(machineId);
    if (this.links.has(machineId)) return;
    if (o.hello) return this.linkUp(machineId, link, o.hello);
    this.links.set(machineId, link);
    for (const w of this.linkWaiters.get(machineId) ?? []) w.res(link);
    this.linkWaiters.delete(machineId);
  }

  /** The pauses and the wakes this life of the plane has under way. */
  private pausing = new Set<string>();
  private resumes = new Map<string, Promise<void>>();

  /** `work` as the machine's wake under way: whoever asks for the machine meanwhile waits for it (`resumeMachine`). */
  private oneResume(m: Machine, work: () => Promise<void>): Promise<void> {
    const p = work().finally(() => {
      if (this.resumes.get(m.id) === p) this.resumes.delete(m.id);
    });
    this.resumes.set(m.id, p);
    return p;
  }

  /**
   * A machine stored as "resuming" or "pausing" that nothing here is waking or pausing: the plane was restarted in the
   * middle. Each is looked at once. Before, it stayed so for good: every wake asked for did nothing ("paused" is what a
   * wake starts from), a chat on it was told "did not answer" each time, and no idle clock ran for a machine that did run.
   */
  private takeUpLeft() {
    for (const m of [...this.machines.values()]) {
      if ((m.state !== "resuming" && m.state !== "pausing") || this.resumes.has(m.id) || this.pausing.has(m.id)) continue;
      this.rt.waitUntil(this.takeUp(m).catch((e) => this.log(`machine ${m.id}: left by a restart, not woken: ${(e as Error).message}`)));
    }
  }

  private takeUp(m: Machine): Promise<void> {
    return this.oneResume(m, async () => {
      const left = m.state;
      const seen = await this.providerState(m);
      const still = () => this.machines.get(m.id) === m && m.state === left;
      if (!still()) return; // its agent dialed in meanwhile, or it was deleted
      if (seen?.state === "gone") return void (await this.vmGone(m, { status: 404 }));
      if (seen?.state === "failed") {
        // Its start or its wake failed; that says nothing of its disk, so nothing is deleted. "paused" is what the next
        // request wakes it from, and whoever waits now is told the provider's reason.
        this.setMachine(m, { state: "paused" });
        throw new Refused(seen.error?.code ?? "machine_failed", seen.error?.message ?? "The machine could not be started. Nothing on it was deleted.", undefined, 503);
      }
      const asleep = seen?.state === "paused" || seen?.state === "stopped";
      const wanted = (left === "resuming" && Date.now() - (m.wakeAt ?? 0) < WAKE_WANTED_MS) || !!this.linkWaiters.get(m.id)?.length;
      this.log(`machine ${m.id} was left ${left} by a restart: the provider says ${seen?.state ?? "nothing"}${wanted ? ", waking it" : ""}`);
      // A wake is asked for again also when the machine runs: the provider takes it as "is it up", and its agent dials.
      if (wanted && !(this.links.has(m.id) && !asleep)) {
        try {
          return await this.wake(m, {});
        } finally {
          if (still()) this.setMachine(m, { state: this.unanswered(!asleep) });
        }
      }
      this.setMachine(m, { state: this.links.has(m.id) && !asleep ? "ready" : this.unanswered(!asleep) });
    });
  }

  /** Where the provider has the machine, when its driver can say (`MachineDriver.state`) and says it in time. */
  private async providerState(m: Machine): Promise<ProviderState | undefined> {
    if (!m.providerId || !this.o.driver.state) return undefined;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const late = new Promise<undefined>((r) => (timer = setTimeout(() => r(undefined), STATE_READ_MS)));
    try {
      return await Promise.race([this.o.driver.state(m.providerId), late]);
    } catch {
      return undefined;
    } finally {
      clearTimeout(timer);
    }
  }

  /**
   * The state of a machine whose agent has not linked, from which the next request wakes it. `runs`: it runs, or may.
   * With a provider that pauses by itself that is "ready": a request asks the provider when there is no link
   * (`wokenLink`), and the idle clock runs from now on. Else "paused", the one state a wake starts from.
   */
  private unanswered(runs: boolean): "ready" | "paused" {
    return runs && this.o.driver.capabilities.pausesIdle ? "ready" : "paused";
  }

  /** `timed: false`: the wake of a new thread's start, timed as that start (`marks.path` "resume"), not as a resume sample. */
  async resumeMachine(id: string, o: { timed?: boolean } = {}) {
    const m = this.machines.get(id);
    if (!m) throw new Error("no such machine");
    // One wake for each machine: whoever asks during it waits for that one, and is told the same when it fails.
    const under = this.resumes.get(id);
    if (under) await under;
    else if (m.state === "resuming") await this.takeUp(m);
    if (this.machines.get(id) !== m) throw machineDeleted();
    // Another who waited may have begun the next one first.
    if (m.state !== "paused") return this.resumes.get(id);
    return this.resumes.get(id) ?? this.oneResume(m, () => this.wake(m, o));
  }

  private async wake(m: Machine, o: { timed?: boolean }) {
    const from = m.state;
    const w = o.timed === false ? undefined : this.wakeBegin(m.id);
    const admitted = this.admit({ action: "resume", size: m.size, teamId: m.teamId ?? null, pooled: m.pooled, machine: this.machineInfo(m) });
    if (admitted) await admitted;
    if (m.state !== from) {
      if (w) this.wakeLost(m.id, w);
      return;
    }
    this.setMachine(m, { state: "resuming", wakeAt: Date.now() });
    // The agent dials as soon as its VM runs, so its link is waited for from the provider's answer to the wake on,
    // beside the rest of the resume (the boot write), not after it. Each part is timed apart for the log.
    const asked = performance.now();
    const limitMs = this.o.wakeLimitMs ?? WAKE_LIMIT_MS;
    let startMs: number | null = null;
    let onStarted!: () => void;
    const started = new Promise<void>((r) => (onStarted = r));
    const linked = started.then(() =>
      this.links.has(m.id) ? undefined : Promise.race([this.waitLink(m.id), new Promise((r) => setTimeout(r, limitMs))]),
    );
    linked.catch(() => {});
    const resuming = (async () => {
      await this.driverResume(m, await this.boot(m), {
        started: (ms) => {
          startMs = ms;
          if (w) this.wakeLateMark(m.id, w, "vm_started");
          onStarted();
        },
      });
      if (w) this.wakeLateMark(m.id, w, "provider_resumed");
    })();
    resuming.catch(() => {});
    let timer: ReturnType<typeof setTimeout> | undefined;
    let tooLate = false;
    const late = new Promise<never>((_, rej) => {
      timer = setTimeout(() => {
        tooLate = true;
        rej(unreachable());
      }, limitMs);
    });
    late.catch(() => {});
    try {
      if ((await Promise.race([this.helloOrResume(m.id, resuming), late])) === "linked") {
        // The agent dialed in while the provider's call was still out (its tail: the provider's bookkeeping, the
        // boot write): the machine can be used now, and its hello set it ready. The rest finishes behind.
        this.log(`machine ${m.id} linked before the provider answered: linked ${Math.round(performance.now() - asked)} ms`);
        this.rt.waitUntil(
          resuming.then(
            () => this.log(`machine ${m.id}: provider answered ${Math.round(performance.now() - asked)} ms after the wake`),
            (e) => this.log(`machine ${m.id}: linked, but the provider's resume failed: ${(e as Error).message}`),
          ),
        );
        return;
      }
    } catch (e) {
      if (w) this.wakeLost(m.id, w);
      // The provider no longer has the VM: the machine is gone, and its chats are told so.
      if (await this.vmGone(m, e)) throw machineDeleted();
      // Not woken (the provider refused, or did not say in time): it is still paused, and the next request that
      // needs it asks again. Left as "resuming" it was never asked again, and every request waited for a link.
      // One that did start (its provider said so, or never answered) has its idle clock from now on.
      if ((m.state as MachineInfo["state"]) === "resuming") this.setMachine(m, { state: this.unanswered(startMs !== null || tooLate) });
      if (tooLate) this.log(`machine ${m.id}: its wake was not answered in ${limitMs} ms`);
      throw e;
    } finally {
      clearTimeout(timer);
    }
    // A memory-resumed agent may keep its socket; one that closed it before the pause, or that
    // booted from disk, says hello again (and that hello sets the state). A resume is done when
    // the machine can be used, so wait for the link, but not forever on a machine that never dials.
    const resumedMs = performance.now() - asked;
    onStarted(); // a driver that cannot say when the VM ran: the wait begins now, as before
    await linked;
    const ms = (n: number) => Math.round(n);
    this.log(
      `machine ${m.id} resumed: start ${startMs === null ? "?" : ms(startMs)} ms, ` +
        `boot write ${startMs === null ? "?" : ms(resumedMs - startMs)} ms, linked ${ms(performance.now() - asked)} ms`,
    );
    // No link in time: it runs with an agent that does not dial. The next request asks again.
    if ((m.state as MachineInfo["state"]) === "resuming") this.setMachine(m, { state: this.links.has(m.id) ? "ready" : this.unanswered(true) });
    // An agent that kept its socket through the pause says no hello: the link it has is the one. (A prompt's wake
    // ends at its turn_start, which a held socket that is dead never sends.)
    const kept = this.links.get(m.id);
    if (w && !w.promptId && kept) this.wakeLinked(m.id);
    if (kept) this.termsAwake(m.id, kept);
  }

  /**
   * A wake's end: the agent's fresh hello (its VM runs and it dialed in), or the provider's answer, whichever comes
   * first. The agent redials as soon as its VM runs, so its hello often comes while the provider's call still
   * finishes its own bookkeeping; a request that waited for that call waited for nothing the link does not prove.
   * A failed resume before any hello rejects; one after it is the caller's to handle.
   */
  private async helloOrResume(machineId: string, resuming: Promise<void>): Promise<"linked" | "resumed"> {
    let waiter!: LinkWaiter;
    const hello = new Promise<"linked">((res) => (waiter = { res: () => res("linked"), rej: () => {} }));
    const arr = this.linkWaiters.get(machineId) ?? [];
    arr.push(waiter);
    this.linkWaiters.set(machineId, arr);
    try {
      return await Promise.race([resuming.then(() => "resumed" as const), hello]);
    } finally {
      this.dropLinkWaiter(machineId, waiter);
    }
  }

  private dropLinkWaiter(machineId: string, waiter: LinkWaiter) {
    const left = this.linkWaiters.get(machineId)?.filter((x) => x !== waiter);
    if (left?.length) this.linkWaiters.set(machineId, left);
    else if (left) this.linkWaiters.delete(machineId);
  }

  // ---------- resume samples ----------

  /**
   * A machine is being woken for someone's work: the wake under way, else a new one, timed from the chat request
   * waiting for the machine (`wakeFor`) or from now. None for a new thread's start (`placing`).
   */
  private wakeBegin(machineId: string): Wake | undefined {
    if (this.placing.has(machineId)) return undefined;
    const held = this.wakes.get(machineId);
    if (held && performance.now() - held.t0 < WAKE_SAMPLE_MAX_MS) return held;
    const f = this.wakeFor.get(machineId);
    const w: Wake = f
      ? { at: f.at, t0: f.t0, via: f.via, threadId: f.threadId, ...(f.promptId ? { promptId: f.promptId } : {}), marks: {} }
      : { at: Date.now(), t0: performance.now(), via: "machine", threadId: null, marks: {} };
    this.wakes.set(machineId, w);
    return w;
  }

  /** Marks a phase of the machine's wake under way, once. */
  private wakeMark(machineId: string, k: keyof ResumeMarks): Wake | undefined {
    const w = this.wakes.get(machineId);
    if (w && w.marks[k] === undefined) w.marks[k] = Math.round((performance.now() - w.t0) * 10) / 10;
    return w;
  }

  /**
   * A provider mark of the wake (`vm_started`: its VM runs; `provider_resumed`: its whole call answered). An agent
   * that dialed in before the provider's call answered finished a wake no prompt waited on, and the sample was
   * written without them: the census could not split it into restore and link, and every production wake after the
   * hello-ended resume (cmux#78975) read resume_s and link_s null. A late mark now lands on the written sample, and
   * the features hear of it (`onResumeMarked`) so the census sends the sample again with it.
   */
  private wakeLateMark(machineId: string, w: Wake, k: "vm_started" | "provider_resumed") {
    if (this.wakes.get(machineId) === w) {
      this.wakeMark(machineId, k);
      return;
    }
    if (this.wakesDone.get(machineId) !== w) return;
    if (k === "provider_resumed") this.wakesDone.delete(machineId);
    if (w.marks[k] !== undefined) return;
    w.marks[k] = Math.round((performance.now() - w.t0) * 10) / 10;
    this.o.store.sql.run("UPDATE resume_samples SET marks = ? WHERE machine_id = ? AND at = ?", JSON.stringify(w.marks), machineId, w.at);
    const sample: ResumeSample = { at: w.at, machineId, threadId: w.threadId, via: w.via, ready_ms: w.marks.ready ?? 0, marks: w.marks };
    for (const f of this.features) {
      try {
        f.onResumeMarked?.(sample, this.ctx);
      } catch (e) {
        this.log(`feature ${f.name}: onResumeMarked failed: ${(e as Error).message}`);
      }
    }
  }

  /** The wake failed: no sample. */
  private wakeLost(machineId: string, w?: Wake) {
    if (!w || this.wakes.get(machineId) === w) this.wakes.delete(machineId);
  }

  /** The machine linked: a wake no prompt waits on is done (it can be asked now); one with a prompt waits for its turn. */
  private wakeLinked(machineId: string) {
    const fresh = this.wakes.get(machineId)?.marks.linked === undefined;
    const w = this.wakeMark(machineId, "linked");
    // Ready is the link itself, the same instant: timed again, the two could round apart by a tenth.
    if (w && !w.promptId) this.wakeDone(machineId, w, fresh ? w.marks.linked : undefined);
  }

  /** A turn started on the machine: the prompt that waited on its wake reached the agent. */
  private wakeTurn(machineId: string, threadId: string, promptId: string | undefined) {
    const w = this.wakes.get(machineId);
    if (!w?.promptId || (promptId ? promptId !== w.promptId : threadId !== w.threadId)) return;
    this.wakeMark(machineId, "linked");
    this.wakeDone(machineId, w);
  }

  private wakeDone(machineId: string, w: Wake, at?: number) {
    if (this.wakes.get(machineId) !== w) return;
    this.wakes.delete(machineId);
    const ready = at ?? Math.round((performance.now() - w.t0) * 10) / 10;
    w.marks.ready = ready;
    if (ready > WAKE_SAMPLE_MAX_MS) return;
    const sample: ResumeSample = { at: w.at, machineId, threadId: w.threadId, via: w.via, ready_ms: ready, marks: w.marks };
    this.o.store.sql.run(
      "INSERT INTO resume_samples (at, machine_id, thread_id, via, ready_ms, marks) VALUES (?, ?, ?, ?, ?, ?)",
      w.at,
      machineId,
      w.threadId,
      w.via,
      ready,
      JSON.stringify(w.marks),
    );
    this.o.store.sql.run("DELETE FROM resume_samples WHERE at < ?", Date.now() - RESUME_KEEP_MS);
    if (w.marks.provider_resumed === undefined) this.wakesDone.set(machineId, w);
    else this.wakesDone.delete(machineId);
    this.log(`machine ${machineId} resume (${w.via}) ready in ${Math.round(ready)} ms: ${JSON.stringify(w.marks)}`);
    for (const f of this.features) {
      try {
        f.onResume?.(sample, this.ctx);
      } catch (e) {
        this.log(`feature ${f.name}: onResume failed: ${(e as Error).message}`);
      }
    }
  }

  /** The wakes of paused or sleeping machines for someone's work since `since` (ms since the epoch), oldest first. */
  resumeSamples(since = Date.now() - 24 * 3_600_000): ResumeSample[] {
    return this.o.store.sql
      .all<{ at: number; machine_id: string; thread_id: string | null; via: string; ready_ms: number; marks: string }>(
        "SELECT at, machine_id, thread_id, via, ready_ms, marks FROM resume_samples WHERE at >= ? ORDER BY at, id",
        since,
      )
      .map((r) => ({ at: r.at, machineId: r.machine_id, threadId: r.thread_id, via: r.via as ResumeVia, ready_ms: r.ready_ms, marks: JSON.parse(r.marks) as ResumeMarks }));
  }

  async deleteMachine(id: string) {
    const m = this.machines.get(id);
    if (!m) return;
    await this.o.driver.destroy(m.providerId, this.ownerOf(m));
    this.forgetMachine(m);
  }

  /**
   * Whether `e`, a failed wake or boot write, is the provider saying the machine's VM does not exist (a definite
   * 404; a timeout, a fault or any other refusal is not). Such a machine never dials in again: it is gone as a
   * deleted one is, so its chats end with the same words and the next request is answered at once.
   */
  private async vmGone(m: Machine, e: unknown): Promise<boolean> {
    if ((e as { status?: unknown } | null)?.status !== 404) return false;
    if (this.machines.get(m.id) !== m) return true; // another request found out first
    this.log(`machine ${m.id}: its VM no longer exists at the provider: the machine is gone`);
    // What else the provider holds for it is released; the VM itself is not there to delete.
    await this.o.driver.destroy(m.providerId, this.ownerOf(m)).catch((x) => this.log(`machine ${m.id}: not destroyed: ${(x as Error).message}`));
    if (this.machines.get(m.id) === m) this.forgetMachine(m);
    return true;
  }

  private forgetMachine(m: Machine) {
    const id = m.id;
    // Whoever waits for this machine's agent to dial in (a thread being placed on it) waits for nothing now.
    for (const w of this.linkWaiters.get(id) ?? []) w.rej(new Refused(MACHINE_DELETED, "the machine was deleted before its agent connected", undefined, 410));
    this.linkWaiters.delete(id);
    this.links.delete(id);
    this.linkSeq.delete(id);
    this.whenLinked.delete(id);
    for (const [termId, o] of this.waitingTerms(id)) this.termForget(termId, o);
    this.lastHarnesses.delete(id);
    this.o.store.sql.run("DELETE FROM link_seq WHERE machine_id = ?", id);
    for (const [tid, p] of this.pendingStart) if (p.machineId === id) this.pendingStart.delete(tid);
    for (const [mid, p] of this.unheard) if (p.machineId === id) this.unheard.delete(mid);
    this.setMachine(m, { state: "deleted" });
    this.machines.delete(id);
    this.silent.delete(id);
    // Its chats ended with it: each says so, where the person reads it when they open the chat again.
    for (const t of [...this.threads.values()]) if (t.machineId === id) this.endWithMachine(t);
    this.poolChanged();
  }

  /** The thread's machine is gone: said once in the chat, and the thread is in its end state. */
  private endWithMachine(t: ThreadInfo) {
    // Its newest word is this one already: a request that came again is not said twice.
    const last = this.o.store.events(t.id, Math.max(0, t.lastSeq - 1)).at(-1);
    if (last?.ev.t === "error" && last.ev.code === MACHINE_DELETED) return;
    // A start that failed has said why, with what the start card offers (Retry); the machine made for it is deleted
    // right after. Its reason stays the chat's newest word: this one would replace it on the card.
    if (t.status === "error" && last?.ev.t === "error" && last.ev.code === "cloud_start_failed") return;
    this.append(t.id, { t: "error", message: machineDeleted().message, code: MACHINE_DELETED });
    this.setThread(t, { status: "error" });
  }

  async snapshotMachine(id: string) {
    const m = this.machines.get(id);
    if (!m) throw new Error("no such machine");
    return this.o.driver.snapshot(m.providerId, this.ownerOf(m));
  }

  /** When a spare whose create failed is made again (pool-retry.ts). */
  private readonly poolRetry: PoolRetry;

  /** A person's request reached this plane: a pool a final refusal stopped tries their sign-in, if it is a new one. */
  poolAsked() {
    this.poolRetry.asked();
  }

  /** A machine was made, taken or deleted: a pool a final refusal stopped may be filled now. */
  private poolChanged() {
    this.poolRetry.changed();
    this.refillPool();
  }

  /** Keep `pool[size]` booted, linked, agent-warm machines waiting. */
  refillPool() {
    if (!this.poolRetry.open) return;
    for (const [size, want] of Object.entries(this.o.pool) as [MachineSize, number][]) {
      const have = [...this.machines.values()].filter((m) => m.pooled && m.size === size && m.state !== "deleted" && !this.silent.has(m.id)).length;
      for (let i = have; i < want; i++) void this.createMachine({ size, pooled: true, name: `pool-${size}` }).catch(() => {});
    }
  }

  /** Machines whose provider create is in flight in this life of the plane (`createMachine`), and since when. */
  private making = new Map<string, { since: number; done: Promise<void> }>();
  /** Spares that did not dial in for whoever waited: each is being deleted (`giveUp`), and nobody else is given one. */
  private silent = new Set<string>();
  /** Those of them whose provider create is still in flight: deleted when it answers. */
  private unwanted = new Set<string>();

  /** `by`: the chat that starts, if it may hold a spare. */
  private claimPooled(size: MachineSize, teamId: string | null, ownerId: string | null = null, by?: string, linked = false): Machine | null {
    const m = this.freeSpare(size, by, linked);
    if (!m) return null;
    // A spare a chat took is that chat's machine: it is named as one made for the chat would be.
    this.setMachine(m, { pooled: false, held: undefined, name: this.nextMachineName(), teamId, ownerId });
    this.poolChanged();
    return m;
  }

  /**
   * The spare a start gets now, none held for another chat; for `by`, the one it holds already comes first. `linked`:
   * only one whose agent is connected, for who has waited for another in vain.
   */
  private freeSpare(size: MachineSize, by?: string, linked = false): Machine | null {
    // Prefer one whose link is up and whose agents are warm; else any booting one.
    // One with no link is taken only while it can still be booting: a spare that has not dialed in for a minute
    // (its VM gone, or one this plane found in its store after a restart) would hold the chat on "machine" forever.
    // A spare whose provider create is still in flight is booting however long the provider takes: nothing says it
    // is gone, and if its making fails the start is told (NotMade) and makes its own (`place`). Its minute used to
    // count from the record, so a standby the provider was still making after 60 s was passed over and the start
    // made a second machine from nothing. One the provider made gets its minute from when it was made.
    const now = Date.now();
    const booting = (m: Machine) => this.making.has(m.id) || now - Math.max(m.createdAt, this.unlinkedSince.get(m.id) ?? 0) < 60_000;
    // A spare that was paused is nobody's to take: its old link answers nothing, and what is sent on it would wake
    // it unasked. Whoever paused it wakes it, and it is taken once it has dialed in again.
    const asleep = (m: Machine) => m.state === "paused" || m.state === "pausing";
    /** Held for `by` (true), for another chat (false), or for nobody. */
    const mine = (m: Machine) => (m.held && m.held.by === by ? true : m.held && m.held.until > now ? false : undefined);
    const cands = [...this.machines.values()].filter((m) => m.pooled && m.size === size && m.state !== "deleted" && !asleep(m) && !this.silent.has(m.id) && mine(m) !== false && (this.links.has(m.id) || (!linked && booting(m))));
    cands.sort((a, b) => Number(mine(b) ?? false) - Number(mine(a) ?? false) || Number(this.links.has(b.id)) - Number(this.links.has(a.id)));
    return cands[0] ?? null;
  }

  /**
   * The machine a chat that is about to start will run on, for who must ask that machine something first (a move asks
   * whether its harness answers, before the chat stops here). It is the one `place` would take: a waiting spare, else a
   * new one. A move that made its own waited for a whole machine while a spare stood by (production 2026-12-25: 30 and
   * 33 s of a 45 s move, where a start on a waiting spare takes 4 s).
   *
   * The spare is held for `by`, not taken: it stays the pool's (nobody's plan, its own expiry), no other start gets it
   * for `spareHoldMs`, and the chat's own start (`createThread` with `by`) takes it where any start takes its spare, after
   * every check of a start. A chat that never starts, or whose start is refused, leaves nothing to give back.
   */
  async machineForChat(
    o: { by: string; size?: MachineSize; agent: AgentKind; teamId: string | null; ownerId: string | null },
    principal: Principal | null,
  ): Promise<{ machine: Machine; spare: boolean }> {
    const size = o.size ?? "sm";
    for (const f of this.features) {
      try {
        const r = await f.placeThread?.({ agent: o.agent, size }, principal && { ...principal, teamId: o.teamId ?? principal.teamId }, this.ctx);
        const m = r && this.machines.get(r.machineId);
        if (m) return { machine: m, spare: false };
      } catch (e) {
        // "No model login": the chat brings the person's with its start, which asks again. Any other no is the answer.
        if (!(e instanceof Refused && e.code === "cloud_setup_required")) throw e;
      }
    }
    for (let spare = this.freeSpare(size, o.by); spare; spare = this.freeSpare(size, o.by, true)) {
      this.setMachine(spare, { held: { by: o.by, until: Date.now() + (this.o.spareHoldMs ?? SPARE_HOLD_MS) } });
      if (await this.spareLink(spare, "move")) return { machine: spare, spare: true };
      // Left in the pool it would count as its spare: no other is made, and the next person finds none. One the chat's
      // own start took meanwhile is that chat's.
      const held = spare.pooled && spare.held?.by === o.by;
      this.releaseSpare(spare.id, o.by);
      if (held) this.giveUp(spare);
    }
    return { machine: await this.createMachine({ size, teamId: o.teamId, ownerId: o.ownerId }), spare: false };
  }

  /**
   * A spare's link, or nothing when it does not come in time (`SPARE_LINK_MS`, `SPARE_MAKE_MS`) or at all: its making
   * failed, or it is gone. Whoever asked takes another machine then: nobody asked for this one, so no chat fails for
   * it. A move failed so on 2026-12-26, and a new chat waited two minutes for the same.
   */
  private async spareLink(m: Machine, by: SpareSilent["for"]): Promise<Link | undefined> {
    const from = this.spareClock.now();
    let drop = () => {};
    const over = (ms: number) => new Promise<undefined>((res) => (drop = this.spareClock.after(ms, () => res(undefined))));
    const waiting = new AbortController();
    const linked = this.startLink(m.id, waiting.signal);
    linked.catch(() => {});
    let why: string;
    try {
      const making = this.making.get(m.id);
      const left = making ? Math.max(0, making.since + SPARE_MAKE_MS - from) : 0;
      const made = making ? await Promise.race([linked.then(() => true), making.done.then(() => true), over(left)]) : true;
      drop();
      const link = made && (await Promise.race([linked, over(SPARE_LINK_MS)]));
      if (link) return link;
      this.o.onSpareSilent?.({ for: by, waited_ms: this.spareClock.now() - from });
      why = made ? `did not connect in ${SPARE_LINK_MS / 1000} s` : `was not made ${SPARE_MAKE_MS / 1000} s after it was begun`;
    } catch (e) {
      why = `was not to be had (${((e as Error).cause as Error | undefined)?.message ?? (e as Error).message})`;
    } finally {
      drop();
    }
    // Deletion can wait on the provider. This placement no longer needs a hello, but other callers still might.
    waiting.abort();
    this.placing.delete(m.id);
    if (this.machines.get(m.id) === m) this.silent.add(m.id);
    this.log(`spare ${m.id} ${why}: another machine is taken`);
    return undefined;
  }

  /** Deletes a machine nobody uses, now or, while its provider create is in flight, when that answers. */
  private giveUp(m: Machine) {
    if (this.making.has(m.id)) this.unwanted.add(m.id);
    else if (this.machines.get(m.id) === m) this.rt.waitUntil(this.deleteMachine(m.id).catch((e) => this.log(`machine ${m.id}: not deleted: ${(e as Error).message}`)));
  }

  /** `by` will not start on the spare it holds: any start may take it now. */
  releaseSpare(id: string, by: string) {
    const m = this.machines.get(id);
    if (m?.pooled && m.held?.by === by) this.setMachine(m, { held: undefined });
  }

  /** Machines whose quiet link is being asked now, and who waits for each one's `pong`. */
  private probing = new Map<string, Promise<Link>>();
  private pongWaiters = new Map<string, Array<() => void>>();

  /**
   * The link of a machine whose provider may have paused it unasked: one that spoke a moment ago is used as it
   * is; a quiet one is asked first. A paused machine keeps its socket open and answers nothing, so whatever was
   * sent on it (a session's start, a prompt, a command) waited for ever. One that does not answer is woken, and
   * its agent's next dial is the link.
   */
  private probed(machineId: string, l: Link): Promise<Link> {
    let p = this.probing.get(machineId);
    if (!p) {
      p = this.probe(machineId, l).finally(() => this.probing.delete(machineId));
      this.probing.set(machineId, p);
    }
    return p;
  }

  /** Whether the machine answers on `l` now: one question, and `linkProbeMs` for its answer. */
  private pinged(machineId: string, l: Link): Promise<boolean> {
    const asked = Date.now();
    return new Promise<boolean>((res) => {
      const end = (answered: boolean) => {
        clearTimeout(timer);
        clearInterval(replaced);
        if (!answered) {
          const left = (this.pongWaiters.get(machineId) ?? []).filter((w) => w !== done);
          if (left.length) this.pongWaiters.set(machineId, left);
          else this.pongWaiters.delete(machineId);
        }
        res(answered);
      };
      const done = () => end(true);
      const timer = setTimeout(() => end(false), this.o.linkProbeMs ?? 2_500);
      // The machine dialed in anew (or its socket closed) meanwhile: this link is not the one, and nothing is waited for.
      const replaced = setInterval(() => {
        if (this.links.get(machineId) !== l) end(false);
      }, 25);
      const arr = this.pongWaiters.get(machineId) ?? [];
      arr.push(done);
      this.pongWaiters.set(machineId, arr);
      try {
        l.send({ op: "ping", at: asked });
      } catch {
        end(false);
      }
    });
  }

  private async probe(machineId: string, l: Link): Promise<Link> {
    const asked = Date.now();
    const answered = await new Promise<boolean>((res) => {
      const timer = setTimeout(() => res(false), this.o.linkProbeMs ?? 2_500);
      const arr = this.pongWaiters.get(machineId) ?? [];
      arr.push(() => {
        clearTimeout(timer);
        res(true);
      });
      this.pongWaiters.set(machineId, arr);
      try {
        l.send({ op: "ping", at: asked });
      } catch {
        clearTimeout(timer);
        res(false);
      }
    });
    if (answered) return l;
    this.pongWaiters.delete(machineId);
    const m = this.machines.get(machineId);
    if (!m) throw machineDeleted();
    // It dialed in again meanwhile (it woke by itself): that link is the one.
    const now = this.links.get(machineId);
    if (now && now !== l) return now;
    this.log(`machine ${machineId} did not answer on its link (quiet ${Math.round((asked - (l.lastRx ?? l.connectedAt)) / 1000)} s): waking it`);
    if (now === l) {
      this.links.delete(machineId);
      this.unlinkedSince.set(machineId, Date.now());
      l.close?.();
    }
    const woken = Date.now();
    const w = this.wakeBegin(machineId);
    // This wake is the one: the wait below does not ask for a second (`wakeUnlinked`).
    const wake = (async () => {
      await this.driverResume(m, await this.boot(m), {
        started: () => {
          if (w) this.wakeLateMark(machineId, w, "vm_started");
        },
      });
      if (w) this.wakeLateMark(machineId, w, "provider_resumed");
    })().catch(async (e) => {
      if (w) this.wakeLost(machineId, w);
      throw (await this.vmGone(m, e)) ? machineDeleted() : e;
    });
    const held = wake.then(
      () => {},
      () => {},
    );
    this.waking.set(machineId, held);
    void held.then(() => {
      if (this.waking.get(machineId) === held) this.waking.delete(machineId);
    });
    // The link is waited for from now, while this wake holds `waking`, so the wait does not ask for a second.
    const linking = this.waitLink(machineId);
    linking.catch(() => {});
    await this.helloOrResume(machineId, wake);
    const link = await linking;
    this.log(`machine ${machineId} woke and linked in ${Date.now() - woken} ms`);
    return link;
  }

  private waking = new Map<string, Promise<void>>();
  /**
   * Wakes a machine that is up as far as this plane knows and has no link, where the provider pauses machines by
   * itself: one wake at a time for each machine. Its agent dials in when it runs again, which is what the
   * caller waits for. A wake that fails is only written down: the caller's own wait says so to whoever asked.
   */
  private wakeUnlinked(machineId: string) {
    const m = this.machines.get(machineId);
    if (!this.o.driver.capabilities.pausesIdle || !m?.providerId || !(m.state === "ready" || m.state === "busy")) return;
    // One wake for each machine, and not again within ten seconds of the last ask (`wokenLink` asks too).
    if (this.waking.has(machineId) || Date.now() - (this.wokeAt.get(machineId) ?? 0) < 10_000) return;
    const asked = Date.now();
    this.wokeAt.set(machineId, asked);
    this.log(`machine ${machineId} has no link: waking it`);
    const w = this.wakeBegin(machineId);
    const wake = (async () => {
      try {
        await this.driverResume(m, await this.boot(m), {
          started: () => {
            if (w) this.wakeLateMark(machineId, w, "vm_started");
          },
        });
        if (w) this.wakeLateMark(machineId, w, "provider_resumed");
        this.log(`machine ${machineId} woken in ${Date.now() - asked} ms`);
      } catch (e) {
        if (w) this.wakeLost(machineId, w);
        this.log(`machine ${machineId}: not woken: ${(e as Error).message}`);
        // The provider no longer has the VM: whoever waits for its link is told the machine is gone.
        await this.vmGone(m, e);
        // A limit will not pass by waiting: whoever waits for the link is told it now, not "did not answer" later.
        if (limitRefusal(e)) {
          const waiters = this.linkWaiters.get(machineId) ?? [];
          this.linkWaiters.delete(machineId);
          for (const w of waiters) w.rej(e);
        }
      } finally {
        this.waking.delete(machineId);
      }
    })();
    this.waking.set(machineId, wake);
  }

  waitLink(machineId: string): Promise<Link> {
    return this.linkOrWait(machineId);
  }

  private linkOrWait(machineId: string, signal?: AbortSignal): Promise<Link> {
    const l = this.links.get(machineId);
    if (l) return this.linkQuiet(machineId, l) ? this.probed(machineId, l) : Promise.resolve(l);
    // A machine that is gone never dials in: whoever asks is told so, and does not wait for ever.
    if (!this.machines.has(machineId)) return Promise.reject(machineDeleted());
    // A machine its provider paused closed its link before it froze: nothing on the machine will dial in until
    // it is woken, so whoever needs it wakes it.
    this.wakeUnlinked(machineId);
    return new Promise((res, rej) => {
      const arr = this.linkWaiters.get(machineId) ?? [];
      const waiter = { res, rej };
      arr.push(waiter);
      this.linkWaiters.set(machineId, arr);
      signal?.addEventListener("abort", () => {
        this.dropLinkWaiter(machineId, waiter);
        rej(signal.reason);
      }, { once: true });
    });
  }

  /** A link to ask before it is used: its provider may have paused the machine unasked, and it has said nothing lately. */
  private linkQuiet(machineId: string, l: Link): boolean {
    if (!this.o.driver.capabilities.pausesIdle) return false;
    const m = this.machines.get(machineId);
    // A machine this plane paused or is making has its own path; one that just spoke is awake.
    const quiet = l.lastRx === undefined || Date.now() - l.lastRx >= (this.o.linkQuietMs ?? 15_000);
    return !!m && quiet && m.state !== "paused" && m.state !== "pausing" && m.state !== "creating";
  }

  private async pauseIdle() {
    const now = Date.now();
    for (const m of this.machines.values()) {
      if (m.pooled || m.keep || m.state !== "ready") continue;
      const limit = m.idlePauseMs ?? this.o.idlePauseMs;
      if (!limit) continue;
      const busy = [...this.threads.values()].some((t) => t.machineId === m.id && t.status === "working");
      if (!busy && now - m.lastActiveAt > limit) await this.pauseMachine(m.id);
    }
  }

  // ---------- machine links ----------

  machineToken(machineId: string): string | undefined {
    return this.machines.get(machineId)?.token;
  }

  onMachineOpen(_machineId: string, send: (m: ToMachine) => void, sendBin?: (frame: Uint8Array) => void, close?: () => void): Link {
    return { send, sendBin, close, warm: {}, connectedAt: Date.now() };
  }

  /** A binary frame from a machine: handed to the feature that owns its namespace. */
  onMachineBin(machineId: string, raw: Uint8Array) {
    const f = binParse(raw);
    if (f) this.binFeatures.get(f.ns)?.onMachineBin?.(machineId, f.payload, this.ctx);
  }

  /** A binary frame from a live client. */
  onClientBin(sub: Subscriber, raw: Uint8Array) {
    const f = binParse(raw);
    if (f) this.binFeatures.get(f.ns)?.onClientBin?.(sub, f.payload, this.ctx);
  }

  /** Warm harness counts the machine last reported. */
  warmCounts(machineId: string): Partial<Record<AgentKind, number>> {
    return this.links.get(machineId)?.warm ?? {};
  }

  /** The machine is linked: what waited for it goes, and what its agent has not confirmed goes again. */
  private linkUp(machineId: string, link: Link, msg: Extract<FromMachine, { op: "hello" }>) {
    const m = this.machines.get(machineId);
    if (!m) return;
    if (msg.harnesses) this.heardHarnesses(machineId, link, msg.harnesses);
    this.log(`machine ${machineId} link up${msg.bootMs !== undefined ? ` (agent up ${msg.bootMs} ms)` : ""}`);
    this.links.set(machineId, link);
    this.wakeLinked(machineId);
    this.askedInVain(machineId);
    const terms: Record<string, TermSeq> = {};
    for (const [termId, o] of this.termOwners) {
      // Asked for and nothing heard: all of it, whichever shell it is.
      const has = o.out ?? (o.open ? (["", 0] satisfies TermSeq) : undefined);
      if (o.machineId === machineId && has && !o.behind) terms[termId] = has;
    }
    link.send({ op: "link.seq", seq: this.linkSeq.get(machineId) ?? null, terms });
    if (m.state !== "busy" && m.state !== "creating") this.setMachine(m, { state: "ready" });
    for (const w of this.linkWaiters.get(machineId) ?? []) w.res(link);
    this.linkWaiters.delete(machineId);
    this.termsAwake(machineId, link, true);
    this.resendStarts(machineId, link);
    this.resendUnheard(machineId, link);
  }

  onMachineMessage(machineId: string, link: Link, msg: FromMachine) {
    link.lastRx = Date.now();
    const m = this.machines.get(machineId);
    if (!m) return;
    // A late frame from a replaced socket must not move the cursor back to its
    // old epoch, acknowledge another link's delivery or mutate a session.
    if ((msg.op === "session.event" || msg.op === "session.ready" || msg.op === "session.got") && this.links.get(machineId) !== link) return;
    if ((msg.op === "session.event" || msg.op === "session.ready") && msg.seq) {
      // Sent again after a redial: taken already.
      if (link.epoch && link.epoch !== msg.seq[0]) return;
      const last = this.linkSeq.get(machineId);
      if (last && last[0] === msg.seq[0] && msg.seq[1] <= last[1]) return;
      this.linkSeq.set(machineId, msg.seq);
      this.o.store.sql.run("INSERT OR REPLACE INTO link_seq (machine_id, epoch, n) VALUES (?, ?, ?)", machineId, msg.seq[0], msg.seq[1]);
    }
    switch (msg.op) {
      case "hello": {
        link.epoch = msg.epoch;
        link.warm = msg.warm;
        link.takesOnce = msg.takesOnce === true;
        link.typesOnce = msg.typesOnce === true;
        link.confirmsConfig = msg.confirmsConfig === true;
        link.build = msg.build;
        link.makesRoom = msg.makesRoom === true && speaksProtocol(msg.version);
        this.agentSeen(msg);
        if (this.endsWithInstall(link) && this.installing.has(machineId)) return this.holdOlder(machineId, link, msg);
        this.dropOlder(machineId);
        this.linkUp(machineId, link, msg);
        return;
      }
      case "session.got":
        this.unheard.delete(msg.mid);
        return;
      case "warm":
        link.warm = msg.warm;
        if (msg.harnesses) this.heardHarnesses(machineId, link, msg.harnesses);
        return;
      case "session.ready": {
        const tid = this.bySession.get(msg.sessionId);
        if (!tid) return;
        const t = this.threads.get(tid)!;
        if (t.machineId !== machineId) return;
        // The harness's own session id: what a machine that lost the session loads it by.
        if (msg.acpSessionId) t.acpSessionId = msg.acpSessionId;
        // Where the session works on the machine. A chat with no folder learns it here (the machine made one), so
        // its terminal opens there and a machine that lost the session loads it in the same place.
        if (msg.cwd && msg.cwd !== t.cwd) this.setThread(t, { cwd: msg.cwd, ...(t.cwd ? {} : { cwdOwn: true }) });
        if (msg.options) t.options = msg.options;
        this.pendingStart.delete(tid);
        if (msg.resumed) this.wakeMark(machineId, "session_loaded");
        if (msg.resumed) this.setThread(t, {});
        else this.mark(tid, "session_ready");
        return;
      }
      case "session.event": {
        const tid = this.bySession.get(msg.sessionId);
        if (!tid) return;
        m.lastActiveAt = Date.now();
        const t = this.threads.get(tid)!;
        if (t.machineId !== machineId) return;
        if (msg.ev.t === "text" && t.marks.first_text === undefined) this.mark(tid, "first_text");
        if (msg.ev.t === "turn_end" && t.marks.turn_end === undefined) this.mark(tid, "turn_end");
        if (msg.ev.t === "turn_start") this.wakeTurn(machineId, tid, msg.ev.id);
        if (msg.ev.t === "turn_start" && msg.ev.id) this.unheard.delete(msg.ev.id); // begun: it has it, whatever became of its word
        // The prompt that waited on the wake failed on the machine: that wake has no ready time.
        if (msg.ev.t === "error" && this.wakes.get(machineId)?.threadId === tid && this.wakes.get(machineId)?.promptId) this.wakeLost(machineId);
        if (msg.ev.t === "status") this.setThread(t, { status: msg.ev.status });
        // The start failed on the machine (no such harness, a harness that would not start): nothing to send again.
        if (msg.ev.t === "status" && msg.ev.status === "error") this.pendingStart.delete(tid);
        // The pickers and the context numbers ride on the thread too, so a list or a
        // composer shows them without reading the log.
        const pending = t.pendingInference;
        if (msg.ev.t === "config") {
          const { options, configMid } = msg.ev;
          // A machine can identify a model option that the controller did not know when the
          // patch arrived. Never replay that rejected setting as a saved model on a later boot.
          const cleaned = migrateLegacyModel(t, options.config, true);
          if (cleaned) t.config = cleaned.config;
          // A resumed session and unsolicited picker updates also emit config. Neither can
          // confirm a request, even if the model happens to match.
          if (pending && pending.mid === configMid) {
            const { model, inferenceMode } = pending;
            const accepted = options.model === model && isInferenceMode(inferenceMode) && !changesInferenceMode(t.inferenceMode, inferenceMode);
            this.setThread(t, { options, pendingInference: undefined, ...(accepted ? { model, inferenceMode } : {}) });
          } else this.setThread(t, { options });
        }
        if (msg.ev.t === "error" && pending && pending.mid === msg.ev.configMid) this.setThread(t, { pendingInference: undefined });
        if (msg.ev.t === "usage") this.setThread(t, { usage: { ...t.usage, ...msg.ev.usage } });
        this.append(tid, msg.ev);
        return;
      }
      case "term.data":
      case "term.exit": {
        if (msg.op === "term.exit" && msg.as && this.termsClosed.delete(msg.as)) return;
        const owner = this.termOwners.get(msg.termId);
        const nothingHeard = !!owner?.open;
        if (owner?.open) owner.open = undefined;
        owner?.unmet?.said();
        if (owner) owner.unmet = undefined;
        if (msg.op === "term.data" && msg.seq && owner) {
          // It speaks, so it is awake, whatever led here without its hello: what this terminal still waits to ask is asked.
          if (owner.behind) void this.termResume(msg.termId, owner, link);
          // Which of it its client has is not known here any more: better a gap than all of it twice.
          if (msg.again && !owner.out && !nothingHeard) return;
          pass(owner, msg.termId, msg.data, msg.seq);
          return;
        }
        owner?.sub.send(msg);
        // Ended while its client was away: kept, so that the client hears it and does not get a new shell instead.
        if (msg.op === "term.exit" && owner?.waits) owner.waits.exited = true;
        else if (msg.op === "term.exit") this.termOwners.delete(msg.termId);
        return;
      }
      case "term.typed": {
        const owner = this.termOwners.get(msg.termId);
        if (!owner) return;
        // The machine has met this viewer now. One that has not, when the terminal is asked for again, has a new shell.
        if (owner.reopen?.op === "term.open" && owner.reopen.typed?.w === msg.w && msg.at !== null) owner.reopen.typed.known = true;
        owner.sub.send({ ...msg, repeats: true });
        return;
      }
      case "term.have":
        // A control plane that started again forgot who held a terminal, and a client that never came back
        // (its tab closed meanwhile) will not close it: its shell would stay on the machine for good.
        for (const termId of msg.termIds) if (!this.termOwners.has(termId)) link.send({ op: "term.close", termId });
        return;
      case "exec.result":
        this.execWaiters.get(msg.reqId)?.(msg);
        this.execWaiters.delete(msg.reqId);
        return;
      case "pong": {
        const waiting = this.pongWaiters.get(machineId);
        this.pongWaiters.delete(machineId);
        for (const w of waiting ?? []) w();
        if (this.caughtUp.get(msg.at)?.link === link) this.caughtUp.get(msg.at)!.done(true);
        return;
      }
      case "ext":
        return this.onMachineExt(machineId, msg);
    }
  }

  private onMachineExt(machineId: string, msg: ExtReply) {
    if (msg.id && msg.type.endsWith(".result")) {
      const w = this.extWaiters.get(msg.id);
      if (w) {
        this.extWaiters.delete(msg.id);
        const b = msg.body as { error?: string } | undefined;
        if (b && typeof b === "object" && typeof b.error === "string") w.reject(new Error(b.error));
        else w.resolve(msg.body);
        return;
      }
    }
    for (const f of this.features) f.onMachineExt?.(machineId, msg, this.ctx);
  }

  /**
   * One question to a machine's agent and its answer. `timeoutMs` covers the whole of it, the wait for the machine's
   * link too: a machine that went away after the question was decided on (paused, lost, never dialed in) answers
   * nothing, and whoever asked (a clone, a setup script) is told so instead of waiting for ever.
   */
  private async requestMachine<T>(machineId: string, ns: string, type: string, body: unknown, timeoutMs: number): Promise<T> {
    const id = newId("rq");
    let timer: ReturnType<typeof setTimeout> | undefined;
    const late = new Promise<never>((_, reject) => {
      timer = setTimeout(() => {
        this.extWaiters.delete(id);
        reject(new Error(`${ns}/${type} timed out`));
      }, timeoutMs);
    });
    // Whoever lost the race is not an unhandled rejection.
    late.catch(() => {});
    try {
      // A machine its provider paused is woken for the question, not only waited for.
      const linked = this.wakeLink(machineId, Math.max(timeoutMs, this.o.linkWaitMs ?? 60_000));
      linked.catch(() => {});
      // A machine that wakes links within a minute; one that has not after two is not coming for this question.
      let linkTimer: ReturnType<typeof setTimeout> | undefined;
      const unlinked = new Promise<never>((_, reject) => {
        linkTimer = setTimeout(() => reject(new Error(`${ns}/${type} timed out: the machine did not connect`)), Math.min(timeoutMs, LINK_WAIT_MS));
      });
      unlinked.catch(() => {});
      const link = await Promise.race([linked, late, unlinked]).finally(() => clearTimeout(linkTimer));
      const answered = new Promise<T>((resolve, reject) => {
        this.extWaiters.set(id, { resolve: (v) => resolve(v as T), reject });
      });
      answered.catch(() => {});
      link.send({ op: "ext", ns, type, id, body });
      return await Promise.race([answered, late]);
    } finally {
      clearTimeout(timer);
    }
  }

  onMachineClose(machineId: string, link: Link) {
    if (this.older.get(machineId)?.link === link) this.dropOlder(machineId);
    if (this.links.get(machineId) === link) {
      this.links.delete(machineId);
      this.unlinkedSince.set(machineId, Date.now());
      this.askedInVain(machineId);
      this.log(`machine ${machineId} link down after ${Math.round((Date.now() - link.connectedAt) / 1000)} s`);
    }
  }

  // ---------- re-attach after a memory drop (edge hibernation keeps the sockets) ----------

  /** A machine socket that had said hello before memory was dropped: its link, without a new hello. */
  adoptLink(machineId: string, link: Link, warm: Link["warm"], takesOnce = false, typesOnce = false, build?: string, makesRoom = false, confirmsConfig = false) {
    link.warm = warm;
    link.build = build;
    link.makesRoom = makesRoom;
    link.takesOnce = takesOnce;
    link.typesOnce = typesOnce;
    link.confirmsConfig = confirmsConfig;
    if (this.machines.has(machineId)) this.links.set(machineId, link);
  }

  /** A client socket's subscriptions, without sending a snapshot again. */
  adoptSubscriber(sub: Subscriber, a: { all?: boolean; threads?: string[]; terms?: { termId: string; machineId: string; out?: TermSeq; ask?: TermAsk; counts?: true }[] }) {
    if (a.all) this.globalSubs.add(sub);
    for (const id of a.threads ?? []) {
      let set = this.subs.get(id);
      if (!set) this.subs.set(id, (set = new Set()));
      set.add(sub);
    }
    for (const t of a.terms ?? []) {
      const o: TermOwner = { machineId: t.machineId, sub, out: t.out, counts: t.counts };
      if (t.ask) {
        // Asked for while the machine slept. It may not know the terminal, so the question goes before anything else; one
        // it has stays as it is.
        const chat = typeof t.ask.threadId === "string" ? this.threads.get(t.ask.threadId) : undefined;
        o.reopen = this.termAsk(t.machineId, { ...t.ask, termId: t.termId, threadId: chat && visibleTo(sub.principal, chat.teamId) ? chat.id : undefined });
        if (t.counts && t.out) {
          o.behind = true;
          o.asked = {};
        }
        if (!t.out || o.behind) {
          o.open = o.reopen;
          o.unmet = unmet();
        }
      }
      this.termOwners.set(t.termId, o);
    }
  }

  /** Threads whose first turn was cancelled before their session start went out. */
  private cancelledStart = new Set<string>();
  private execWaiters = new Map<string, (r: Extract<FromMachine, { op: "exec.result" }>) => void>();
  async exec(machineId: string, cmd: string[], cwd?: string) {
    // A machine asleep wakes for a command, as it does for a prompt: sent on its link as it was, it was never run.
    if (this.machines.get(machineId)?.state === "paused") await this.resumeMachine(machineId);
    const link = await this.wakeLink(machineId);
    const reqId = newId("x");
    const p = new Promise<Extract<FromMachine, { op: "exec.result" }>>((res, rej) => {
      // The machine ends the command itself at `timeoutMs`; one that went away after taking it never answers.
      const timer = setTimeout(() => {
        this.execWaiters.delete(reqId);
        rej(unreachable("The machine did not answer the command. Try again in a moment."));
      }, EXEC_TIMEOUT_MS + 30_000);
      this.execWaiters.set(reqId, (r) => {
        clearTimeout(timer);
        res(r);
      });
    });
    link.send({ op: "exec", reqId, cmd, cwd, timeoutMs: EXEC_TIMEOUT_MS });
    return p;
  }

  /** When the driver was last asked to wake each machine that has no link, and the asks under way. */
  private wokeAt = new Map<string, number>();
  private probesSeen = new WeakSet<Promise<Link>>();

  /**
   * A machine's link for what a person asked of it now (a command, a terminal, a file): `waitLink`, within
   * `waitMs`, and then a refusal that says so instead of a request that never ends. A machine still being made is
   * waited for as long as it takes, as before.
   */
  private async wakeLink(machineId: string, waitMs = this.o.linkWaitMs ?? 60_000): Promise<Link> {
    const m = this.machines.get(machineId);
    if (!m) throw machineDeleted();
    if (m.state === "creating" || m.state === "booting") return this.waitLink(machineId);
    let timer: ReturnType<typeof setTimeout> | undefined;
    const late = new Promise<never>((_, rej) => {
      timer = setTimeout(() => rej(unreachable()), waitMs);
    });
    try {
      return await Promise.race([this.wokenLink(m), late]);
    } finally {
      clearTimeout(timer);
    }
  }

  /**
   * `waitLink`, for a machine that may have no link at all. With a provider that pauses machines unasked, a running
   * machine without a link (its silent link was dropped, or this plane restarted while it slept) may be asleep:
   * nothing dials in, and there is no link to ask on. The driver is asked to wake it, at most once in ten seconds.
   */
  private async wokenLink(m: Machine): Promise<Link> {
    if (m.state === "resuming" || this.resumes.has(m.id)) await this.resumeMachine(m.id);
    if (!this.links.has(m.id) && this.o.driver.capabilities.pausesIdle && (m.state === "ready" || m.state === "busy")) {
      // A quiet link that did not answer is being woken already (`probe`): that is the ask, counted from now.
      const asking = this.probing.get(m.id);
      if (asking && !this.probesSeen.has(asking)) {
        this.probesSeen.add(asking);
        this.wokeAt.set(m.id, Date.now());
      }
      let p = this.waking.get(m.id);
      if (!p && Date.now() - (this.wokeAt.get(m.id) ?? 0) >= 10_000) {
        this.wokeAt.set(m.id, Date.now());
        this.log(`machine ${m.id} has no link and is asked for: waking it`);
        const w = this.wakeBegin(m.id);
        p = (async () => {
          await this.driverResume(m, await this.boot(m), {
            started: () => {
              if (w) this.wakeLateMark(m.id, w, "vm_started");
            },
          });
          if (w) this.wakeLateMark(m.id, w, "provider_resumed");
        })();
        if (w) p.catch(() => this.wakeLost(m.id, w));
        // One wake for each machine, shared with `wakeUnlinked`: held until the wait below has seen it, so that
        // wait does not ask for a second.
        const held = p.then(
          () => {},
          () => {},
        );
        this.waking.set(m.id, held);
        void held.then(() => {
          if (this.waking.get(m.id) === held) this.waking.delete(m.id);
        });
      }
      try {
        if (p) await this.helloOrResume(m.id, p);
      } catch (e) {
        this.log(`machine ${m.id}: not woken: ${(e as Error).message}`);
        if (await this.vmGone(m, e)) throw machineDeleted();
        if (limitRefusal(e)) throw e;
        throw unreachable(`The machine could not be woken: ${(e as Error).message}`);
      }
    }
    return this.waitLink(m.id);
  }

  /**
   * What a person did in a chat (an answer, a permission, a cancel), to the chat's machine. With a provider that
   * pauses machines unasked, a link that has been quiet (a turn that waited long for its answer) is asked first
   * and the machine woken: sent on the link as it was, the answer was lost and the turn waited for ever.
   */
  private threadSend(t: ThreadInfo, msg: NamedMessage) {
    if (!t.machineId) return;
    const m = this.machines.get(t.machineId);
    const l = this.links.get(t.machineId);
    // A machine this plane paused has no turn that waits; a driver that does not pause unasked is as before.
    if (!m || m.state === "paused") return void l?.send(msg);
    if (!this.o.driver.capabilities.pausesIdle || (l && !this.linkQuiet(m.id, l))) return this.sendNamed(t, l, msg);
    this.rt.waitUntil(
      this.threadLink(t).then(
        (link) => this.sendNamed(t, link, msg),
        (e) => this.log(`thread ${t.id}: ${msg.op} not delivered: ${(e as Error).message}`),
      ),
    );
  }

  // ---------- threads ----------

  private mark(threadId: string, k: Exclude<keyof StartMarks, "path">) {
    const t = this.threads.get(threadId);
    const t0 = this.t0.get(threadId);
    if (!t) return;
    // A plane that restarted since the start no longer has its clock: the wall clock since the record was made.
    t.marks[k] = t0 !== undefined ? Math.round((performance.now() - t0) * 10) / 10 : Math.max(0, Date.now() - t.createdAt);
    this.setThread(t, {});
  }

  /** Whether this deployment's machines can show a folder of the person's computer as it is read. */
  linksFolders(): boolean {
    return this.o.driver.capabilities.linksFolders === true;
  }

  private setThread(t: ThreadInfo, patch: Partial<ThreadInfo>) {
    Object.assign(t, patch);
    this.o.store.putThread(t);
    const msg: FromControl = { op: "thread", thread: t };
    for (const s of this.subs.get(t.id) ?? []) s.send(msg);
    for (const s of this.globalSubs) if (visibleTo(s.principal, t.teamId)) s.send(msg);
  }

  /** Patch a thread's record (title, projectId, …) and tell clients. */
  updateThread(id: string, patch: Partial<ThreadInfo>) {
    const t = this.threads.get(id);
    if (!t) throw new Error(`no thread ${id}`);
    this.setThread(t, patch);
    return t;
  }

  /** Append a chat event to a thread's log (also usable by features, e.g. a system note). */
  append(threadId: string, ev: ChatEvent, submissionId?: string) {
    const t = this.threads.get(threadId)!;
    const e: StoredEvent = { seq: ++t.lastSeq, ts: Date.now(), ev };
    this.o.store.appendEvent(threadId, e, submissionId);
    const msg: FromControl = { op: "event", threadId, e };
    for (const s of this.subs.get(threadId) ?? []) s.send(msg);
    for (const f of this.features) f.onThreadEvent?.(t, e, this.ctx);
  }

  events(threadId: string, since = 0) {
    return this.o.store.events(threadId, since);
  }

  listThreads(p?: Principal | null): ThreadInfo[] {
    return [...this.threads.values()].filter((t) => visibleTo(p, t.teamId)).sort((a, b) => b.createdAt - a.createdAt);
  }

  getThread(id: string) {
    return this.threads.get(id);
  }

  /**
   * Removes a chat for good: its record and its log. Not while it starts or a turn runs (stop it first): its
   * machine would go on with a session nothing here knows. The machine stays, as it does when a chat ends.
   */
  deleteThread(id: string): "deleted" | "running" | "missing" {
    const t = this.threads.get(id);
    if (!t) return "missing";
    if (t.status === "working" || t.status === "starting") return "running";
    this.threads.delete(id);
    this.bySession.delete(t.sessionId);
    this.t0.delete(id);
    this.pendingStart.delete(id);
    this.cancelledStart.delete(id);
    for (const [mid, p] of this.unheard) if (p.threadId === id) this.unheard.delete(mid);
    this.subs.delete(id);
    this.o.store.deleteThread(id);
    return "deleted";
  }

  /**
   * The start path. Answers as soon as the thread exists (the page can render and subscribe),
   * then places the machine and starts the agent with the first prompt pipelined into the
   * same message, so no round trip separates "agent ready" from "prompt sent".
   * `by`: who held a spare for this start (`machineForChat`); it gets that one first.
   */
  createThread(req: CreateThreadRequest, principal: Principal | null = null, by?: string): ThreadInfo {
    if (req.inferenceMode !== undefined && !isInferenceMode(req.inferenceMode)) throw new Error("Unknown inference mode");
    // A fork inherits its source's choice even when a retry only carries the source id.
    let inferenceMode = req.inferenceMode;
    const source = req.forkSourceThreadId !== undefined ? this.threads.get(req.forkSourceThreadId) : undefined;
    if (req.forkSourceThreadId !== undefined) {
      if (!source || !visibleTo(principal, source.teamId)) throw new Error("The source chat is unavailable");
      if (changesInferenceMode(source.inferenceMode, inferenceMode)) throw new Error(NEW_INFERENCE_CHAT);
      inferenceMode ??= source.inferenceMode;
    }
    checkExtraSettings(req.config, source);
    // A chat is one thread: a start sent twice under the same `clientRef` by the same person (a client that
    // retried a request whose answer it lost) answers the thread the first one made, and makes no second
    // machine. One that failed does not count: starting the chat again is how a person retries it.
    const ref = typeof req.clientRef === "string" && req.clientRef ? req.clientRef.slice(0, 200) : undefined;
    if (ref) {
      for (const had of this.threads.values()) {
        if (had.clientRef === ref && had.status !== "error" && (had.createdBy ?? null) === (principal?.userId ?? null) && (had.teamId ?? null) === (principal?.teamId ?? null)) {
          if (inferenceMode && had.inferenceMode !== inferenceMode) throw new Error(NEW_INFERENCE_CHAT);
          if (had.inferenceMode) for (const f of this.features) f.validateInferenceMode?.(had.id, req, this.ctx);
          return had;
        }
      }
    }
    const t0 = performance.now();
    const id = newId("th");
    if (inferenceMode) for (const f of this.features) f.validateInferenceMode?.(id, req, this.ctx);
    const t: ThreadInfo = {
      id,
      title: req.title ?? (req.prompt ? req.prompt.slice(0, 60) : "New thread"),
      machineId: null,
      sessionId: newId("s"),
      agent: req.agent ?? "claude",
      model: req.model ?? null,
      ...(inferenceMode ? { inferenceMode } : {}),
      createdAt: Date.now(),
      lastSeq: 0,
      status: "starting",
      marks: { received: 0 },
      teamId: principal?.teamId ?? null,
      createdBy: principal?.userId ?? null,
      projectId: req.projectId ?? null,
      effort: req.effort ?? null,
      mode: req.mode ?? null,
      repo: req.repo ?? null,
      cwd: req.cwd ?? null,
      ...(typeof req.clientRef === "string" && req.clientRef ? { clientRef: req.clientRef.slice(0, 200) } : {}),
      config: req.config ?? null,
    };
    this.threads.set(id, t);
    this.bySession.set(t.sessionId, id);
    this.t0.set(id, t0);
    this.o.store.putThread(t);
    const promptId = req.prompt || req.content?.length ? newId("p") : undefined;
    if (promptId) this.append(id, { t: "user", text: req.prompt ?? "", id: promptId, ...(req.content?.length ? { content: req.content } : {}) });
    for (const s of this.globalSubs) if (visibleTo(s.principal, t.teamId)) s.send({ op: "thread", thread: t });
    for (const f of this.features) f.onThreadCreated?.(t, principal, this.ctx);
    this.rt.waitUntil(
      this.place(t, req, principal, promptId, by).catch((e) => {
        // A start something already ended (a host's own limit on a start, say) has said why.
        if (t.status === "error") return;
        this.append(id, { t: "error", message: (e as Error).message, ...refusalFields(e) });
        this.setThread(t, { status: "error" });
      }),
    );
    return t;
  }

  private async place(t: ThreadInfo, req: CreateThreadRequest, principal: Principal | null, promptId?: string, by?: string) {
    const size = req.size ?? "sm";
    let m: Machine | null = null;
    let path: StartMarks["path"];
    // The stage a start is in, for a client that shows progress (StartStage).
    const stage = (detail: StartStage) => this.append(t.id, { t: "status", status: "starting", detail });
    stage("machine");
    for (const f of this.features) {
      const r = await f.placeThread?.(req, principal, this.ctx);
      if (r) {
        m = this.machines.get(r.machineId) ?? null;
        path = m && this.links.has(m.id) ? "warm" : "cold";
        break;
      }
    }
    if (m) {
      // placed by a feature
    } else if (req.machineId) {
      m = this.machines.get(req.machineId) ?? null;
      if (!m || !visibleTo(principal, m.teamId)) throw new Error(`no machine ${req.machineId}`);
      path = m.state === "paused" ? "resume" : "warm";
      if (m.state === "paused") await this.resumeMachine(m.id, { timed: false });
    } else if (req.usePool !== false && (m = this.claimPooled(size, principal?.teamId ?? null, principal?.userId ?? null, by))) {
      path = "pool";
    } else {
      m = await this.createMachine({ size, teamId: principal?.teamId ?? null, ownerId: principal?.userId ?? null });
      path = "cold";
      // The start was ended while its machine was being made: it does not come back, and the machine made for it goes.
      if (t.status === "error") return void this.deleteMachine(m.id).catch(() => {});
    }
    t.marks.path = path;
    this.setThread(t, { machineId: m.id });
    this.mark(t.id, "machine_claimed");
    let link: Link | undefined;
    if (path === "pool") {
      while (!(link = await this.spareLink(m, "chat"))) {
        // The chat is not failed for a machine it never asked for: it gets another spare that is connected, or its own.
        // The silent one was taken from the pool for this chat and has nothing on it: it goes.
        const silent = m;
        if (t.status === "error") return this.giveUp(silent);
        const other = this.claimPooled(size, principal?.teamId ?? null, principal?.userId ?? null, by, true);
        // Its own machine starts as any start's does, with none claimed until it is made: a host that ends a start whose
        // machine is late counts from there. Once at most, since a machine of its own is the last one it gets.
        if (!other) delete t.marks.machine_claimed;
        this.setThread(t, { machineId: null });
        this.giveUp(silent);
        m = other ?? (await this.createMachine({ size, teamId: principal?.teamId ?? null, ownerId: principal?.userId ?? null }));
        if ((t.status as ThreadInfo["status"]) === "error") return this.giveUp(m);
        if (!other) t.marks.path = "cold";
        this.setThread(t, { machineId: m.id });
        if (other) continue;
        this.mark(t.id, "machine_claimed");
        break;
      }
    }
    link ??= await this.startLink(m.id);
    this.mark(t.id, "machine_ready");
    m.lastActiveAt = Date.now();
    let cwd = req.cwd;
    // The person's own variables first: what a feature sets (a repo token) wins over them.
    let env: Record<string, string> | undefined;
    let context: string[] = [];
    if (t.repo) stage("clone");
    for (let replaced = false; ; ) {
      cwd = req.cwd;
      env = undefined;
      for (const [k, v] of Object.entries(req.env && typeof req.env === "object" ? req.env : {})) {
        if (!/^[A-Za-z_][A-Za-z0-9_]{0,127}$/.test(k) || typeof v !== "string" || v.length > 32_768) continue;
        const more: Record<string, string> = { ...env, [k]: v };
        env = more;
      }
      context = [];
      // The caller's own (a fork's conversation so far): to the agent with the first prompt, never into the log.
      if (typeof req.context === "string" && req.context) context.push(req.context.slice(0, 200_000));
      try {
        for (const f of this.features) {
          const r = await f.beforeSessionStart?.({ thread: t, machine: this.machineInfo(m), req }, this.ctx);
          if (r?.cwd) cwd = r.cwd;
          if (r?.env) env = { ...env, ...r.env };
          if (r?.context) context.push(r.context);
        }
        break;
      } catch (e) {
        // A feature found that the machine this start was given can never serve it (a route that never reaches it)
        // and retired it (`details.replace_machine`): the start gets a machine of its own once, as a spare that was
        // never made does above, instead of the person seeing a refusal the next start would not. A machine the
        // person picked keeps its refusal. Cloud move matrix 2026-12-11 (run 48879585030): three of three Codex moves
        // refused team-unreachable on the machine they were given; the same chat's next move got a new one and worked.
        if (replaced || req.machineId || !(e instanceof Refused) || e.details?.replace_machine !== true || t.status === "error") throw e;
        replaced = true;
        this.log(`thread ${t.id}: its machine ${m.id} cannot serve it (${e.code}): making its own machine`);
        this.setThread(t, { machineId: null });
        m = await this.createMachine({ size, teamId: principal?.teamId ?? null, ownerId: principal?.userId ?? null });
        if ((t.status as ThreadInfo["status"]) === "error") return void this.deleteMachine(m.id).catch(() => {});
        t.marks.path = "cold";
        this.setThread(t, { machineId: m.id });
        link = await this.startLink(m.id);
        m.lastActiveAt = Date.now();
      }
    }
    if (cwd && cwd !== t.cwd) this.setThread(t, { cwd });
    stage("harness");
    // Cancelled while the machine was still coming up: the session starts, the first prompt does not run.
    const dropPrompt = this.cancelledStart.delete(t.id) && !!promptId;
    if (dropPrompt) {
      this.sendStart(t, m.id, link, { op: "session.start", sessionId: t.sessionId, agent: t.agent, model: t.model ?? undefined, effort: t.effort ?? undefined, mode: t.mode ?? undefined, cwd, env, config: t.config ?? undefined });
      this.mark(t.id, "session_sent");
      this.append(t.id, { t: "turn_end", stop: "cancelled" });
      this.setThread(t, { status: "idle" });
      return;
    }
    this.sendStart(t, m.id, link, {
      op: "session.start",
      sessionId: t.sessionId,
      agent: t.agent,
      model: t.model ?? undefined,
      effort: t.effort ?? undefined,
      mode: t.mode ?? undefined,
      cwd,
      env,
      // What features add for the agent (`context`) rides in front of the first prompt's text.
      prompt: promptId && context.length ? [...context, req.prompt].filter(Boolean).join("\n\n") : req.prompt,
      content: req.content?.length ? req.content : undefined,
      promptId,
      config: t.config ?? undefined,
    });
    this.mark(t.id, "session_sent");
    if (promptId) this.mark(t.id, "prompt_sent");
  }

  /** `waitLink` for a new thread's start: a wake it asks for is the start's own time, not a resume sample. */
  private async startLink(machineId: string, signal?: AbortSignal): Promise<Link> {
    this.placing.add(machineId);
    try {
      return await this.linkOrWait(machineId, signal);
    } finally {
      this.placing.delete(machineId);
    }
  }

  /** Sends a session's start on the machine's link as it is now, and keeps it until the machine says the session is ready. */
  private sendStart(t: ThreadInfo, machineId: string, link: Link, msg: Extract<ToMachine, { op: "session.start" }>) {
    this.pendingStart.set(t.id, { machineId, msg, sends: 1 });
    // The link the placement waited for may have been replaced while the folder, repository or environment was readied.
    (this.links.get(machineId) ?? link).send(msg);
  }

  /** A machine linked (again): the starts it has not answered go again. Its agent takes the same start once. */
  private resendStarts(machineId: string, link: Link) {
    for (const [tid, p] of this.pendingStart) {
      if (p.machineId !== machineId) continue;
      const t = this.threads.get(tid);
      if (!t || t.status === "error" || t.marks.session_ready !== undefined) {
        this.pendingStart.delete(tid);
        continue;
      }
      // An agent that keeps losing the start is not going to take it: the start's own limit ends the thread.
      if (p.sends >= 4) continue;
      p.sends++;
      this.log(`machine ${machineId} linked again before session ${t.sessionId} was ready: its start is sent again`);
      link.send(p.msg);
      this.sentAgain({ op: "session.start", sends: p.sends });
    }
  }

  /** Sends what a person did in a chat, and keeps it until the agent says it has it. No link now: the next one gets it. */
  private sendNamed(t: ThreadInfo, link: Link | undefined, what: NamedMessage, mid = newId("m"), dispatchEpoch?: string | null) {
    if (!t.machineId) return;
    const msg = { ...what, mid };
    if (!link || link.takesOnce) this.unheard.set(mid, { threadId: t.id, machineId: t.machineId, on: link ?? null, at: Date.now(), msg, sends: link ? 1 : 0, dispatchEpoch });
    link?.send(msg);
  }

  /** A machine linked (again): what its agent has not said it has goes again, in order. */
  private resendUnheard(machineId: string, link: Link) {
    for (const [mid, p] of this.unheard) {
      if (p.machineId !== machineId || p.on === link) continue;
      // Too old, for a message: the person has long seen no answer, and a turn that starts by itself now would surprise them.
      const late = p.msg.op === "session.prompt" && Date.now() - p.at > PROMPT_AGAIN_MS;
      const gone = this.threads.get(p.threadId)?.machineId !== machineId;
      // An agent that does not take a message once gets only what was never sent.
      // The original process may have acted before its acknowledgement was
      // lost. A new process has no record of taking that ID. Leave the outcome
      // unknown, even across a Control restart. Legacy messages have no fence.
      const uncertain = p.dispatchEpoch !== undefined && (!p.dispatchEpoch || p.dispatchEpoch !== link.epoch);
      if (uncertain || late || gone || p.sends >= 4 || (p.sends > 0 && !link.takesOnce)) {
        this.unheard.delete(mid);
        continue;
      }
      if (p.sends > 0) this.log(`machine ${machineId} linked again before it had ${p.msg.op} ${mid}: sent again`);
      if (!link.takesOnce) this.unheard.delete(mid);
      p.sends++;
      p.on = link;
      // One from before a restart has none (`kept`): its env is not written down.
      if (p.msg.op === "session.prompt" || p.msg.op === "session.config") p.msg.resume ??= this.resumeOf(this.threads.get(p.threadId)!);
      if (link.takesOnce) this.unheard.set(mid, p);
      link.send(p.dispatchEpoch && p.msg.op === "session.prompt" ? { ...p.msg, retryEpoch: p.dispatchEpoch } : p.msg);
      if (p.sends > 1) this.sentAgain({ op: p.msg.op, sends: p.sends });
    }
  }

  /** Tells the host, after the send: a counter that throws must not cost the message, nor the ones behind it. */
  private sentAgain(what: SentAgain) {
    try {
      this.o.onSentAgain?.(what);
    } catch (e) {
      this.log(`onSentAgain threw: ${(e as Error)?.message ?? e}`);
    }
  }

  /** Threads whose session start was sent by an earlier life of this plane and never answered. */
  private lostStarts(): ThreadInfo[] {
    const out: ThreadInfo[] = [];
    for (const t of this.threads.values())
      if (t.status === "starting" && t.marks.session_sent !== undefined && t.marks.session_ready === undefined && !this.pendingStart.has(t.id)) out.push(t);
    return out;
  }

  /**
   * Ends a start this plane cannot finish: it restarted after the session's start went out, so it no longer holds
   * what to send again. The agent gets a while to answer on its own (it may have taken the start before the
   * restart); after that the thread says so, in the code a client offers Retry for, instead of starting for ever.
   */
  private endLostStarts(graceMs = Number(this.ctx.env.CLOUD_TS_LOST_START_GRACE_MS) || 150_000) {
    if (Date.now() - this.startedAt < graceMs) return;
    for (const t of this.lostStarts()) {
      this.append(t.id, { t: "error", message: "The start was interrupted by a control plane restart. Send the prompt again.", code: "cloud_start_failed", details: { retryable: true } });
      this.setThread(t, { status: "error" });
    }
  }

  /**
   * The thread's machine link, resuming a paused machine first. `via` and `promptId`: what asks, for the resume
   * sample of a wake this request waits on (`wakeBegin`); a prompt's sample ends when its turn starts.
   */
  private async threadLink(t: ThreadInfo, via: ResumeVia = "thread", promptId?: string): Promise<Link> {
    if (!t.machineId) throw new Error("thread has no machine yet");
    const m = this.machines.get(t.machineId);
    if (!m) {
      // Deleted (now, or before this control plane said so in the chat): the request is answered, not left waiting.
      this.endWithMachine(t);
      throw machineDeleted();
    }
    // A wake under way (the person's typing asked for it) that has not linked yet: this prompt waits on it, so its
    // sample ends when this prompt's turn starts.
    const under = this.wakes.get(m.id);
    if (promptId && under && under.marks.linked === undefined && !under.promptId) {
      under.promptId = promptId;
      under.threadId ??= t.id;
    }
    const ask = { via, threadId: t.id, ...(promptId ? { promptId } : {}), at: Date.now(), t0: performance.now() };
    this.wakeFor.set(m.id, ask);
    try {
      return await this.threadLinkOf(t, m);
    } catch (e) {
      const w = this.wakes.get(m.id);
      if (promptId && w?.promptId === promptId) this.wakeLost(m.id, w);
      throw e;
    } finally {
      if (this.wakeFor.get(m.id) === ask) this.wakeFor.delete(m.id);
    }
  }

  private async threadLinkOf(t: ThreadInfo, m: Machine): Promise<Link> {
    if (m.state === "paused") {
      const before = this.links.get(m.id);
      await this.resumeMachine(m.id);
      // The link from before the pause is the machine's only if something still answers on it: a wake that starts
      // the agent again (a provider that installs it anew) leaves the old socket open here for a moment, and a
      // prompt sent on it reached nobody, with the chat left waiting for an answer that never came.
      const held = this.links.get(m.id);
      if (held && held === before && !(await this.pinged(m.id, held)) && this.links.get(m.id) === held) {
        this.links.delete(m.id);
        this.unlinkedSince.set(m.id, Date.now());
        held.close?.();
      }
    }
    // A machine that never dials in (it did not come back from pause) is an answer too, not a request that never ends.
    let timer: ReturnType<typeof setTimeout> | undefined;
    const late = new Promise<never>((_, rej) => {
      timer = setTimeout(() => rej(new Refused("cloud_machine_unreachable", "This chat's machine did not answer. Try again in a moment.", { retryable: true }, 503)), this.o.linkWaitMs ?? 60_000);
    });
    try {
      return await Promise.race([this.wokenLink(m), late]);
    } finally {
      clearTimeout(timer);
    }
  }

  /** What a machine that no longer holds the thread's session loads it from (after a restart from disk). */
  private resumeOf(t: ThreadInfo): SessionResume | undefined {
    // Do this before merging another patch, so neither a speed change nor a later
    // explicit model choice can bring the old generic setting back.
    const saved = migrateLegacyModel(t, t.options?.config, !!t.inferenceMode);
    if (saved) this.setThread(t, { model: saved.model ?? null, config: saved.config });
    if (!t.acpSessionId) return undefined;
    let env: Record<string, string> | undefined;
    for (const f of this.features) {
      const more = f.sessionEnv?.(t, this.ctx);
      if (more) env = { ...env, ...more };
    }
    return {
      ...(env ? { env } : {}),
      agent: t.agent,
      acpSessionId: t.acpSessionId,
      cwd: t.cwd ?? undefined,
      model: t.model ?? undefined,
      config: t.config ?? undefined,
      ...(t.inferenceMode ? { modelPinned: true } : {}),
      effort: t.effort ?? undefined,
      mode: t.mode ?? undefined,
    };
  }

  /**
   * Sends a prompt. While a turn runs it waits in the machine's queue (a `queue` event lists
   * it); with `steer` it goes into the running turn instead. Returns the prompt's id.
   */
  async prompt(threadId: string, text: string, extra: PromptExtras = {}) {
    const t = this.threads.get(threadId);
    if (!t) throw new Error(`no thread ${threadId}`);
    const { submissionId } = extra;
    const content = extra.content?.length ? extra.content : undefined;
    const replay = () => {
      if (submissionId === undefined) return;
      if (typeof submissionId !== "string" || !submissionId.trim() || submissionId.length > 256) throw new Error("invalid submissionId");
      const prior = this.o.store.submission(threadId, submissionId);
      if (!prior) return;
      const { ev } = prior;
      if (ev.t !== "user" || !ev.id || ev.text !== text || !!ev.steer !== !!extra.steer || JSON.stringify(ev.content) !== JSON.stringify(content)) {
        throw new Error("submissionId already used for a different prompt");
      }
      extra.onReplay?.(prior.seq);
      return ev.id;
    };
    const prior = replay();
    if (prior) return prior;
    const promptId = newId("p");
    const waiting = { threadId, stopped: false };
    this.unsent.add(waiting);
    let link: Link;
    try {
      link = await this.threadLink(t, "prompt", promptId);
    } finally {
      this.unsent.delete(waiting);
    }
    // A concurrent POST can win while this one waits for a link. No await between
    // this check and the durable append. A retry must never enter sendNamed again.
    const winner = replay();
    if (winner) return winner;
    this.append(threadId, { t: "user", text, id: promptId, ...(content ? { content } : {}), ...(extra.steer ? { steer: true } : {}) }, submissionId);
    if (waiting.stopped) {
      // Stopped while the machine was still being reached: the message stays in the chat and starts nothing.
      const w = t.machineId ? this.wakes.get(t.machineId) : undefined;
      if (w?.promptId === promptId) this.wakeLost(t.machineId!, w);
      return promptId;
    }
    const dispatchEpoch = submissionId ? (link.epoch ?? null) : undefined;
    this.sendNamed(t, link, { op: "session.prompt", sessionId: t.sessionId, text, content, promptId, steer: extra.steer || undefined, resume: this.resumeOf(t) }, promptId, dispatchEpoch);
    return promptId;
  }

  /**
   * The person is about to use this thread (they are writing its next prompt): a machine that sleeps is woken now,
   * so it is up when the prompt is sent. Answered at once, with nothing waited for; the wake is the one a prompt
   * would ask for (`threadLink`: one at a time for each machine), and a wake that fails is the prompt's to say.
   */
  wakeThread(threadId: string): { machineId?: string; asked: boolean } {
    const t = this.threads.get(threadId);
    if (!t) throw new Error(`no thread ${threadId}`);
    const m = t.machineId ? this.machines.get(t.machineId) : undefined;
    if (!m) return { asked: false };
    const l = this.links.get(m.id);
    // Awake and heard from: nothing to do. A machine being made or coming back is on its way already.
    const asleep = m.state === "paused" || ((m.state === "ready" || m.state === "busy") && this.o.driver.capabilities.pausesIdle === true && (!l || this.linkQuiet(m.id, l)));
    if (!asleep) return { machineId: m.id, asked: false };
    this.rt.waitUntil(
      this.threadLink(t, "typing").then(
        () => {},
        (e) => this.log(`thread ${t.id}: not woken for typing: ${(e as Error).message}`),
      ),
    );
    return { machineId: m.id, asked: true };
  }

  /**
   * Changes a thread's model, effort, mode or another harness setting mid-thread. A pinned
   * model also determines the upstream request, so wait for the machine's `config` event
   * before committing that change. A refusal leaves the previous model and mode in effect.
   */
  async configure(threadId: string, patch: ThreadConfig, principal: Principal | null = null) {
    const t = this.threads.get(threadId);
    if (!t) throw new Error(`no thread ${threadId}`);
    if (patch.inferenceMode !== undefined && (!isInferenceMode(patch.inferenceMode) || !patch.model)) throw new Error("An inference mode requires a model selection");
    const checkRoute = () => {
      checkExtraSettings(patch.config, t);
      if (principal && t.createdBy && principal.userId !== t.createdBy && (patch.inferenceMode || ((t.inferenceMode || t.pendingInference) && patch.model !== undefined)))
        throw new Error("Only the chat owner can change its inference route");
      if (changesInferenceMode(t.inferenceMode, patch.inferenceMode)) throw new Error(NEW_INFERENCE_CHAT);
      // A lost answer must not prevent an explicit retry after the bridge's wait expires.
      // Replacing the request id makes any late answer harmless.
      if (patch.model !== undefined && t.pendingInference && Date.now() - t.pendingInference.at < 10_000)
        throw new Error("The previous model is still being confirmed. Try again.");
      if (!t.inferenceMode && patch.inferenceMode) for (const f of this.features) f.validateInferenceMode?.(t.id, undefined, this.ctx);
    };
    // Reject a conflict before spending machine minutes. A login or route can change during a wake.
    checkRoute();
    const link = await this.threadLink(t);
    checkRoute();
    const resume = this.resumeOf(t);
    const mid = newId("m");
    const next: Partial<ThreadInfo> = {};
    if (patch.model !== undefined) {
      // Every model in this thread can see earlier messages, including when an old client omits the mode.
      const inferenceMode = patch.inferenceMode ?? t.inferenceMode;
      if (inferenceMode) {
        if (!link.confirmsConfig) throw new Error("Update the Cloud agent before switching models in this chat.");
        next.pendingInference = { mid, at: Date.now(), model: patch.model, inferenceMode };
      } else {
        if (t.pendingInference) throw new Error("Choose an inference mode to retry the model change.");
        next.model = patch.model;
      }
      if (t.pendingInference) this.unheard.delete(t.pendingInference.mid);
    }
    if (patch.effort !== undefined) next.effort = patch.effort;
    if (patch.mode !== undefined) next.mode = patch.mode;
    if (patch.config) next.config = { ...t.config, ...patch.config };
    this.setThread(t, next);
    this.sendNamed(t, link, { op: "session.config", sessionId: t.sessionId, model: patch.model, effort: patch.effort, mode: patch.mode, config: patch.config, resume }, mid);
    return next.pendingInference ? { configMid: mid } : undefined;
  }

  /** Answers an ask-user question (`question` event). */
  answer(threadId: string, requestId: string, action: "accept" | "decline" | "cancel", content?: Record<string, unknown>) {
    const t = this.threads.get(threadId);
    if (t) this.threadSend(t, { op: "session.answer", sessionId: t.sessionId, requestId, action, content });
  }

  /** Drops a prompt that is still queued behind the running turn. */
  unqueue(threadId: string, promptId: string) {
    this.unheard.delete(promptId);
    const t = this.threads.get(threadId);
    if (t) this.threadSend(t, { op: "session.unqueue", sessionId: t.sessionId, promptId });
  }

  /**
   * Every harness with what the machines report about it: installed, its models, efforts,
   * modes and slash commands. A machine that has started the harness knows its pickers; ask
   * one (`probeHarness`) when none has. With `machineId`, that machine's view only;
   * with a principal, its team's machines only.
   */
  harnesses(machineId?: string, principal: Principal | null = null): HarnessInfo[] {
    const out = new Map<string, HarnessInfo>();
    const score = (h: HarnessInfo) => (h.options ? 2 : 0) + (h.available ? 1 : 0);
    const take = (id: string, list: HarnessInfo[] | undefined) => {
      if (machineId && id !== machineId) return;
      if (!this.harnessVisible(id, principal)) return;
      for (const h of list ?? []) {
        const have = out.get(h.id);
        if (!have || score(h) > score(have)) out.set(h.id, h);
      }
    };
    for (const [id, link] of this.links) take(id, link.harnesses);
    // A machine that is asleep still has what it last said: the pickers do not empty when the last link goes.
    for (const [id, list] of this.lastHarnesses) if (!this.links.has(id)) take(id, list);
    return [...out.values()];
  }

  /** What a machine says of its harnesses, on its link and kept past it (`lastHarnesses`). */
  private heardHarnesses(machineId: string, link: Link, list: HarnessInfo[]) {
    link.harnesses = list;
    this.lastHarnesses.set(machineId, list);
  }

  /** A team sees its own machines' harnesses and the shared pool's (pool machines belong to no team yet). */
  private harnessVisible(machineId: string, principal: Principal | null) {
    const m = this.machines.get(machineId);
    return !!m && (m.pooled || visibleTo(principal, m.teamId));
  }

  /** Asks machines to start a harness once, so its pickers are known before a thread uses it. */
  probeHarness(agent: AgentKind, machineId?: string, principal: Principal | null = null) {
    for (const [id, link] of this.links) {
      if (machineId && id !== machineId) continue;
      if (!this.harnessVisible(id, principal)) continue;
      link.send({ op: "harness.probe", agent });
    }
  }

  cancel(threadId: string) {
    const t = this.threads.get(threadId);
    if (!t) return;
    // A message on its way does not start after Stop: neither one that waits for the machine, nor one sent and not heard of.
    for (const w of this.unsent) if (w.threadId === threadId) w.stopped = true;
    const drop = [...this.unheard].filter(([, p]) => p.threadId === threadId && p.msg.op === "session.prompt").map(([mid]) => mid);
    for (const mid of drop) this.unheard.delete(mid);
    // Before the session start has gone out there is nothing on a machine to cancel yet: remember it.
    if (t.status === "starting" && t.marks.session_sent === undefined) return void this.cancelledStart.add(threadId);
    this.threadSend(t, { op: "session.cancel", sessionId: t.sessionId, ...(drop.length ? { drop } : {}) });
  }

  permission(threadId: string, requestId: string, optionId: string) {
    const t = this.threads.get(threadId);
    if (t) this.threadSend(t, { op: "session.permission", sessionId: t.sessionId, requestId, optionId });
  }

  // ---------- subscribers ----------

  subscribe(threadId: string, sub: Subscriber, since = 0) {
    const t = this.threads.get(threadId);
    if (!t || !visibleTo(sub.principal, t.teamId)) return sub.send({ op: "error", message: `no thread ${threadId}` });
    let set = this.subs.get(threadId);
    if (!set) this.subs.set(threadId, (set = new Set()));
    set.add(sub);
    // Snapshot and live tail in one message on the already-open socket: one round trip.
    sub.send({ op: "snapshot", threadId, thread: t, events: compact(this.o.store.events(threadId, since)) });
  }

  unsubscribe(threadId: string, sub: Subscriber) {
    this.subs.get(threadId)?.delete(sub);
  }

  subscribeAll(sub: Subscriber) {
    this.globalSubs.add(sub);
  }

  onClientExt(sub: Subscriber, msg: Ext) {
    for (const f of this.features) f.onClientExt?.(sub, msg, this.ctx);
  }

  /** A client's socket is gone. Its terminals wait for the client a while. */
  dropSubscriber(sub: Subscriber) {
    if (sub.id && this.clients.get(sub.id) === sub) this.clients.delete(sub.id);
    this.globalSubs.delete(sub);
    for (const set of this.subs.values()) set.delete(sub);
    for (const [termId, o] of this.termOwners) if (o.sub === sub) this.termWait(termId, o);
    for (const f of this.features) f.onClientClose?.(sub, this.ctx);
  }

  // ---------- terminals ----------

  private waitingTerms(machineId?: string): [string, TermOwner & { waits: TermWait }][] {
    return [...this.termOwners].filter((e): e is [string, TermOwner & { waits: TermWait }] => !!e[1].waits && (machineId === undefined || e[1].machineId === machineId));
  }

  /**
   * The terminal's client may come back: until then its shell goes on, unseen. Nothing here counts as use of the
   * machine, so it is paused when it would have been. A client that cannot be told from another gets no such wait.
   */
  private termWait(termId: string, o: TermOwner) {
    const hold = this.o.termHoldMs ?? TERM_HOLD_MS;
    const principal = o.sub.principal;
    if (!hold || !principal) return this.termClose(termId);
    const others = this.waitingTerms(o.machineId);
    if (others.length >= TERM_HOLD_MAX) this.termClose(others.sort((a, b) => a[1].waits.until - b[1].waits.until)[0]![0]);
    const w: TermWait = { until: Date.now() + hold, kept: [], bytes: 0, left: 0, exited: false, over: () => {} };
    o.waits = w;
    o.sub = { principal, send: (m) => keep(w, m) };
    // What it prints is in memory here: stay for it (a no-op on a long-lived process).
    this.rt.waitUntil(new Promise<void>((res) => (w.over = res)));
  }

  /** Those whose client did not come back end as they do when it closes them. */
  private endWaited() {
    for (const [termId, o] of this.waitingTerms()) if (o.waits.until <= Date.now()) this.termClose(termId);
  }

  /** `teamId`'s person `userId` has no access any more: what waits for them ends now. */
  endTermsOf(teamId: string, userId: string) {
    for (const [termId, o] of this.waitingTerms()) if (o.sub.principal?.teamId === teamId && o.sub.principal.userId === userId) this.termClose(termId);
  }

  /**
   * The machine takes messages on `link` now: a new link, or the one it kept while it slept. A terminal asked for
   * meanwhile, or on a link that went before the machine answered, is asked for on this one. Until then nothing of
   * its output is passed on (`pass`), and one that nobody types into has nothing else to ask for it.
   * `hello`: the machine began anew on it, so what was asked on it before is asked again.
   */
  private termsAwake(machineId: string, link: Link, hello = false) {
    for (const [termId, o] of this.termOwners)
      if (o.machineId === machineId && o.behind) void this.termResume(termId, o, link);
      else if (o.machineId === machineId && o.open && (hello || o.on !== link)) {
        link.send(o.open);
        o.on = link;
      }
    // Sizes that changed while it slept, for which nobody woke it.
    for (const send of this.whenLinked.get(machineId)?.values() ?? []) send(link);
    this.whenLinked.delete(machineId);
  }

  private termForget(termId: string, o: TermOwner) {
    if (this.termOwners.get(termId) === o) this.termOwners.delete(termId);
    o.waits?.over();
  }

  /**
   * Whether `sub` may have a terminal that is known already: the same person, with the same role in the same team.
   * (That they may see its machine is asked before, on every open.)
   */
  mayTakeTerm(termId: string, sub: Subscriber): boolean {
    const o = this.termOwners.get(termId);
    if (!o || o.sub === sub) return true;
    const [a, b] = [o.sub.principal, sub.principal];
    return !!a && !!b && a.kind === b.kind && a.userId === b.userId && a.teamId === b.teamId && a.role === b.role;
  }

  /** How far this side has a terminal's output, for a runtime that keeps it over a loss of memory. */
  termOut(termId: string): TermSeq | undefined {
    return this.termOwners.get(termId)?.out;
  }
  /** The client socket that opened a terminal; only it may drive the terminal. */
  termOwner(termId: string): Subscriber | undefined {
    return this.termOwners.get(termId)?.sub;
  }
  /**
   * Opens a terminal on a machine. With `threadId`, a chat on that machine, it opens where the chat's agent works:
   * the folder brought for it, its clone, or its own folder. Without, or for a chat of another machine, at home.
   */
  async termOpen(machineId: string, termId: string, cols: number, rows: number, sub: Subscriber, threadId?: string, typed?: TypedFrom, wake = true, given?: TermSeq) {
    // Known from now on: what is typed before the machine is there (it may be waking) waits for the open.
    let was = this.termOwners.get(termId);
    // The same id on another machine is another terminal: the one that had it ends.
    if (was && was.machineId !== machineId) {
      this.termClose(termId);
      was = undefined;
    }
    const has = given?.[0] ? given : undefined;
    let asked: TermOwner["asked"];
    let out = was?.out;
    let exit: FromControl | undefined;
    if (has) {
      // The client says itself how far it has it: what went into a dead connection counted as heard here. What was kept and
      // follows on that goes at once, also from a machine that sleeps. The machine has the rest.
      const o: TermOwner = { machineId, sub, out: has, counts: true, asked: {} };
      for (const m of was?.waits?.kept ?? [])
        if (m.op === "term.data" && m.seq) pass(o, termId, m.data, m.seq);
        else if (m.op === "term.exit") exit = m;
        else sub.send(m);
      asked = o.asked;
      out = o.out;
    }
    if (was?.waits && has) this.termForget(termId, was);
    else if (was?.waits) {
      if (was.waits.left) this.log(`terminal ${termId}: ${was.waits.left} bytes of its output were not kept while its client was away`);
      for (const m of was.waits.kept) sub.send(m.op === "term.data" ? { op: m.op, termId, data: m.data } : m);
      this.termForget(termId, was);
      // Its shell ended meanwhile, and the client has heard so.
      if (was.waits.exited) return;
    } else if (was && was.sub !== sub) {
      // One connection has it: the one before ends, and neither its keys nor any output go its way again.
      was.sub.send({ op: "term.exit", termId, code: null });
    }
    // What was typed and still waits for the machine goes with it, once.
    const o: TermOwner = { machineId, sub, queue: was?.queue ?? [], queued: was?.queued ?? 0, dropped: was?.dropped, out, counts: !!given, behind: !!has, asked, exit };
    if (was) was.queue = [];
    this.termOwners.set(termId, o);
    const state = this.machines.get(machineId)?.state;
    const awake = state !== "paused" && state !== "pausing" ? this.links.get(machineId) : undefined;
    if (has) o.back = { from: has, unseen: was?.out?.[0] === has[0] ? Math.max(0, was.out[1] - has[1]) : 0 };
    if (exit) {
      const lacks = !!was?.out && was.out[0] === out?.[0] && was.out[1] > out[1];
      if (lacks && awake) return void this.termResume(termId, o, awake);
      this.termOwners.delete(termId);
      this.termCaughtUp(o, true);
      return sub.send(exit);
    }
    // Nobody is waiting for it: this is no use of the machine. Typed input that waits is somebody.
    if (!wake && !o.queue?.length) {
      o.queue = undefined;
      o.open = o.reopen = this.termAsk(machineId, { termId, cols, rows, threadId, typed });
      o.unmet = unmet();
      // Without a link that is awake it goes with the next `hello`, or before the first key.
      if (awake && o.behind) void this.termResume(termId, o, awake);
      else if (awake) this.termDeliver(o, awake, []);
      return;
    }
    this.termTouch(machineId);
    const opening = (async () => {
      let link: Link | undefined;
      try {
        link = await this.termReady(termId, o);
      } catch (e) {
        if (this.termOwners.get(termId) === o) this.termOwners.delete(termId);
        throw e;
      }
      // Closed, or asked for again, while its machine woke; or its program has ended.
      if (!link || this.termOwners.get(termId) !== o) return this.termEnded(termId, o);
      o.open = o.reopen = this.termAsk(machineId, { termId, cols, rows, threadId, typed });
      this.termDrain(termId, o, link);
    })();
    // The answer comes on the machine's socket (it may be waking): stay in memory for it (a no-op on a long-lived process).
    this.rt.waitUntil(opening.catch(() => {}));
    return opening;
  }
  /** Below zero no ping is numbered elsewhere. From the clock: a plane that started again does not use a number twice. */
  private askNo = Date.now() * 1000;
  /**
   * By the number of the ping that went after the question: a machine answers in order, so its pong ends the answer, on the
   * link it was asked on.
   */
  private caughtUp = new Map<number, { machineId: string; link: Link; done(all: boolean): void }>();
  /**
   * One line for each client that lacked output when it came back: how much, and whether it has all of it now. Never what.
   * To the console: the edge has no `log`. scripts/cmux-next/cmux-platform-prod-logs.py counts it and takes only these words.
   */
  private termCaughtUp(o: TermOwner, whole: boolean) {
    const b = o.back;
    o.back = undefined;
    if (!b || !o.out) return;
    const behind = o.out[0] === b.from[0] ? o.out[1] - b.from[1] : 0;
    if (behind || b.unseen || !whole) console.log(`terminal client back: ${behind} bytes behind, ${b.unseen} lost in its dead connection, ${whole ? "all" : "not all"} sent again`);
  }
  /** The machine has another link, or none: what was asked on the one before is not answered any more. */
  private askedInVain(machineId: string) {
    for (const a of this.caughtUp.values()) if (a.machineId === machineId && a.link !== this.links.get(machineId)) a.done(false);
  }
  /**
   * What the client of a terminal lacks of its output (its connection was dead before anyone knew) comes from the machine,
   * which keeps the last 2 MiB, and then the word that this was all. Only then is the terminal asked for: a program that
   * ended meanwhile is heard to have ended, instead of a new shell in its place.
   * Answers with the link this ended on: only that one takes what comes next.
   * "over": it has ended, or is no longer this one's. "no link": still to be asked, on the machine's next link.
   */
  private termResume(termId: string, o: TermOwner, link: Link): Promise<Link | "over" | "no link"> {
    if (o.resuming) return o.resuming;
    const p = (async (): Promise<Link | "over" | "no link"> => {
      const no = -++this.askNo;
      o.asked ??= {};
      let timer: ReturnType<typeof setTimeout> | undefined;
      const all = await new Promise<boolean>((res) => {
        this.caughtUp.set(no, { machineId: o.machineId, link, done: res });
        timer = setTimeout(() => res(false), TERM_ASK_MS);
        link.send({ op: "link.seq", seq: null, terms: { [termId]: o.out! } });
        link.send({ op: "ping", at: no });
      });
      clearTimeout(timer);
      this.caughtUp.delete(no);
      o.resuming = undefined;
      // Its exit came with the rest, or its client is gone again.
      if (this.termOwners.get(termId) !== o) return "over";
      // The link died meanwhile: its next one asks again.
      const now = this.links.get(o.machineId);
      if (now !== link) return now ? this.termResume(termId, o, now) : "no link";
      const past = o.asked?.met ? undefined : o.asked?.past;
      o.asked = undefined;
      o.behind = false;
      if (past) o.out = past;
      this.termCaughtUp(o, all && !past);
      // Not all of it, and more has been passed over meanwhile: it hears of the hole.
      if (all || past) o.sub.send({ op: "term.data", termId, data: "", seq: o.out! });
      if (o.exit) {
        this.termOwners.delete(termId);
        o.sub.send(o.exit);
        return "over";
      }
      if (o.open && !o.queue) this.termDeliver(o, link, []);
      return link;
    })();
    o.resuming = p;
    this.rt.waitUntil(p);
    return p;
  }
  /** What the machine is asked for a terminal, with the place its chat works in. */
  private termAsk(machineId: string, a: TermAsk & { termId: string; typed?: TypedFrom }): ToMachine {
    const t = a.threadId ? this.threads.get(a.threadId) : undefined;
    const place = t && t.machineId === machineId ? { sessionId: t.sessionId, ...(t.cwd ? { cwd: t.cwd } : {}) } : {};
    return { op: "term.open", termId: a.termId, as: newId("ask"), cols: a.cols, rows: a.rows, ...place, ...(a.typed ? { typed: { ...a.typed } } : {}) };
  }
  /**
   * Keys for a terminal. A machine its provider paused under an open terminal (`pausesIdle`) holds a link that
   * answers nothing: keys sent on it were lost, and the terminal looked frozen for good. So a quiet link is asked
   * first and the machine woken (`waitLink`), and the keys of one terminal go out in the order they came.
   */
  termInput(termId: string, data: string, typed?: TypedAt, wake = true) {
    const o = wake ? undefined : this.termOwners.get(termId);
    if (o && !o.queue && typed) {
      // Sent again, and nobody typed it now: only a machine that is awake gets it. Nothing is kept for later: its viewer
      // sends it once more, as long as it may still be typed.
      const l = this.links.get(o.machineId);
      if (l && !o.behind && this.machines.get(o.machineId)?.state !== "paused" && !this.linkQuiet(o.machineId, l)) this.termDeliver(o, l, [{ op: "term.input", termId, data, typed }]);
      return;
    }
    if (o && !o.queue) return this.sendAwake(o.machineId, `keys ${termId}`, (link) => this.termOwners.get(termId) === o && this.termDeliver(o, link, [{ op: "term.input", termId, data }]));
    if (!typed) return this.termSend(termId, { op: "term.input", termId, data }, data.length);
    this.termSend(termId, { op: "term.input", termId, data, typed }, data.length, Date.now() - typed.age);
  }
  termResize(termId: string, cols: number, rows: number, wake = true) {
    const o = this.termOwners.get(termId);
    const msg: ToMachine = { op: "term.resize", termId, cols, rows };
    if (wake || !o || o.queue) return this.termSend(termId, msg, 0);
    this.sendAwake(o.machineId, `resize ${termId}`, (link) => this.termOwners.get(termId) === o && this.termDeliver(o, link, [msg]));
  }

  private whenLinked = new Map<string, Map<string, (link: Link) => void>>();
  /**
   * For what is not worth waking a machine: `send` runs now where there is a link. A link that may be a paused machine's
   * gets it too, and as it may never arrive there, the machine's next link gets it again: the last one of each `key`, and
   * the newest AWAKE_MAX of them, as a client names them.
   */
  sendAwake(machineId: string, key: string, send: (link: Link) => void) {
    const l = this.links.get(machineId);
    const later = this.whenLinked.get(machineId) ?? new Map<string, (link: Link) => void>();
    later.delete(key);
    if (l) send(l);
    if (!l || this.machines.get(machineId)?.state === "paused" || this.linkQuiet(machineId, l)) later.set(key, send);
    if (later.size > AWAKE_MAX) later.delete(later.keys().next().value!);
    if (later.size) this.whenLinked.set(machineId, later);
    else this.whenLinked.delete(machineId);
  }
  /** Somebody types into a stream terminal and the machine has not confirmed it: one asleep, or with no link, wakes. */
  wakeForTyping(machineId: string): Promise<unknown> {
    this.termTouch(machineId);
    const woken = this.termLink(machineId);
    this.rt.waitUntil(woken.catch(() => {}));
    return woken;
  }
  termClose(termId: string) {
    const o = this.termOwners.get(termId);
    if (!o) return;
    this.termForget(termId, o);
    if (o.waits?.exited) return;
    if (o.reopen?.op === "term.open" && o.reopen.as) {
      this.termsClosed.add(o.reopen.as);
      if (this.termsClosed.size > TERMS_CLOSED_MAX) this.termsClosed.delete(this.termsClosed.keys().next().value!);
    }
    // While its machine is asked for, the link in hand may be a paused machine's: the close goes when it answers.
    if (o.queue) o.closed = true;
    else this.links.get(o.machineId)?.send({ op: "term.close", termId });
  }

  /** A terminal in use is its machine in use: it is not paused as idle under someone typing. */
  private termTouch(machineId: string) {
    const m = this.machines.get(machineId);
    if (m) m.lastActiveAt = Date.now();
  }

  /** A machine's link for a terminal. A machine asleep wakes for it, as it does for a prompt: waiting for its link alone never ends. */
  private async termLink(machineId: string): Promise<Link> {
    if (this.machines.get(machineId)?.state === "paused") await this.resumeMachine(machineId);
    return this.wakeLink(machineId);
  }

  /**
   * `termLink`, for keys. A terminal asked for while its machine slept may have ended there meanwhile, and the machine
   * hears of that end, of the question and of the keys in one breath: the keys went to the shell that was ending. They
   * wait for the shell's first word, or a moment under a program that says nothing.
   */
  private async termMet(termId: string, o: TermOwner): Promise<Link | undefined> {
    for (;;) {
      const link = await this.termReady(termId, o);
      if (!link || !o.unmet) return link;
      if (o.on !== link) this.termDeliver(o, link, []);
      let timer: ReturnType<typeof setTimeout> | undefined;
      await Promise.race([o.unmet?.first, new Promise<void>((res) => (timer = setTimeout(res, this.o.termMeetMs ?? 1_000)))]);
      clearTimeout(timer);
      // Gone while the keys waited: they go on the next one, not into this.
      if (this.links.get(o.machineId) !== link) continue;
      o.unmet = undefined;
      return link;
    }
  }

  /** Closed while its machine was asked: nothing else tells the machine. */
  private termEnded(termId: string, o: TermOwner) {
    if (o.closed && !this.termOwners.has(termId)) this.links.get(o.machineId)?.send({ op: "term.close", termId });
  }

  /** `termLink`, with the output its client lacks sent again first. The link is the machine's now. None: it is over. */
  private async termReady(termId: string, o: TermOwner): Promise<Link | undefined> {
    for (;;) {
      const link = await this.termLink(o.machineId);
      if (!o.behind) return link;
      const on = await this.termResume(termId, o, link);
      if (on === "over") return undefined;
      if (on !== "no link" && this.links.get(o.machineId) === on) return on;
    }
  }

  /**
   * What a person types, to the terminal's machine. A link that spoke a moment ago takes it at once. A quiet one of
   * a provider that pauses machines unasked is asked first, as for a prompt (`waitLink`): a paused machine keeps its
   * socket open and answers nothing, so keystrokes sent on it were lost with no echo and no error. Until the link
   * answers (or the machine is woken and dials in again), what is typed is kept in order, up to `termQueueBytes`.
   */
  private termSend(termId: string, msg: ToMachine, bytes: number, typed?: number) {
    const o = this.termOwners.get(termId);
    if (!o) return;
    this.termTouch(o.machineId);
    if (!o.queue) {
      const l = this.links.get(o.machineId);
      if (l && !o.behind && this.machines.get(o.machineId)?.state !== "paused" && !this.linkQuiet(o.machineId, l)) return this.termDeliver(o, l, [msg]);
      o.queue = [];
      o.queued = 0;
      const sent = this.termMet(termId, o).then(
        (link) => (link ? this.termDrain(termId, o, link) : this.termEnded(termId, o)),
        (e) => {
          const lost = o.queue?.length ?? 0;
          o.queue = undefined;
          if (this.termOwners.get(termId) !== o) return;
          this.log(`terminal ${termId}: machine ${o.machineId} not reached (${(e as Error).message}): ${lost} typed message(s) dropped`);
          o.sub.send({ op: "error", message: (e as Error).message });
        },
      );
      // The answer comes on the machine's socket: stay in memory for it (a no-op on a long-lived process).
      this.rt.waitUntil(sent);
    }
    // Past the cap nothing more is kept until the link answers: a hole in what was typed would be worse than its end.
    const size = bytes + 16;
    if (o.dropped || (o.queued ?? 0) + size > (this.o.termQueueBytes ?? 256 * 1024)) {
      if (!o.dropped) this.log(`terminal ${termId}: more than ${this.o.termQueueBytes ?? 256 * 1024} bytes typed while machine ${o.machineId} wakes: dropping the rest`);
      o.dropped = (o.dropped ?? 0) + 1;
      return;
    }
    o.queue.push({ msg, ...(typed === undefined ? {} : { typed }) });
    o.queued = (o.queued ?? 0) + size;
  }

  /** The link answered: what waited goes on it, in the order it was typed. */
  private termDrain(termId: string, o: TermOwner, link: Link) {
    let q = o.queue ?? [];
    o.queue = undefined;
    o.queued = 0;
    if (o.dropped) this.log(`terminal ${termId}: ${o.dropped} typed message(s) dropped while machine ${o.machineId} woke`);
    o.dropped = 0;
    if (this.termOwners.get(termId) !== o) {
      if (o.closed) link.send({ op: "term.close", termId });
      return;
    }
    // By this side's clock: the machine's is wrong right after a wake. Nothing numbered after it goes either: the end of a
    // command without its start could be another command. Its viewer says so to the person (it keeps what is unconfirmed).
    if (q.some((w) => w.typed !== undefined && Date.now() - w.typed > TYPED_MS)) {
      const typed = q.filter((w) => w.typed !== undefined).length;
      this.log(`terminal ${termId}: machine ${o.machineId} took over a minute: ${typed} typed message(s) not sent`);
      q = q.filter((w) => w.typed === undefined);
    }
    this.termDeliver(o, link, q.map((w) => w.msg));
  }

  /** Sends on a link, the terminal's open first when it was never asked for on this one (the machine dialed in again). */
  private termDeliver(o: TermOwner, link: Link, msgs: ToMachine[]) {
    if (o.on !== link && o.reopen) link.send(o.reopen);
    o.on = link;
    for (const m of msgs) {
      // Sent before, and this agent would type it a second time.
      if (m.op === "term.input" && m.typed?.again && !link.typesOnce) continue;
      link.send(m);
    }
  }

  shutdown() {
    this.idleTimer?.();
    this.pingTimer?.();
    this.holdSweep?.();
    this.startSweep?.();
    this.wakeSweep?.();
    this.poolRetry.stop();
    for (const f of this.features) f.shutdown?.(this.ctx);
    this.o.store.flush();
  }
}

/** The code of the end of a chat whose machine was deleted: an `error` event's, and a refused request's. */
/** A machine's create failed while someone waited for its agent: `cause` is what the create said. */
export class NotMade extends Error {
  constructor(override readonly cause: unknown) {
    super("the machine was not made");
  }
}
export const MACHINE_DELETED = "cloud_machine_deleted";
/** What a command may run for on a machine before the machine ends it. */
const EXEC_TIMEOUT_MS = 120_000;
/**
 * A wake the provider refused for a limit of the person's plan (machine minutes used, a spend cap): said as it is,
 * with its details, so the chat shows the limit and the ways past it instead of "the machine did not answer".
 */
const limitRefusal = (e: unknown): e is Refused => e instanceof Refused && (LIMIT_CODES as readonly string[]).includes(e.code);
const unreachable = (message = "The machine did not answer. Try again in a moment.") => new Refused("cloud_machine_unreachable", message, { retryable: true }, 503);
const machineDeleted = () => new Refused(MACHINE_DELETED, "This chat's machine was deleted, and the chat ended with it. Start a new chat to go on.", undefined, 410);
