import type {
  AgentKind,
  ChatEvent,
  CreateThreadRequest,
  FromControl,
  FromMachine,
  MachineInfo,
  MachineSize,
  StartMarks,
  StoredEvent,
  ThreadInfo,
  ToMachine,
} from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import { compact, type Store } from "./db.ts";
import type { MachineBoot, MachineDriver } from "./drivers/types.ts";

export type Subscriber = { send(m: FromControl): void };
type Link = { send(m: ToMachine): void; warm: Partial<Record<AgentKind, number>>; connectedAt: number };

type Machine = MachineInfo & { providerId: string; token: string };

export type ControlOpts = {
  store: Store;
  driver: MachineDriver;
  controlUrl: () => string; // ws://…/v1/machine, known once the server listens
  pool: Partial<Record<MachineSize, number>>; // warm machines kept per size
  warmAgents: string; // CLOUD_TS_WARM for new machines, e.g. "claude:1"
  idlePauseMs: number; // pause a non-pooled machine idle this long; 0: never
};

/**
 * The control plane's logic, independent of the HTTP server: machines and their links,
 * the warm pool, threads and their event logs, and the start path with its marks.
 */
export class Control {
  readonly machines = new Map<string, Machine>();
  private links = new Map<string, Link>();
  private linkWaiters = new Map<string, ((l: Link) => void)[]>();
  private threads = new Map<string, ThreadInfo>();
  private bySession = new Map<string, string>(); // sessionId -> threadId
  private subs = new Map<string, Set<Subscriber>>(); // threadId -> subscribers
  private globalSubs = new Set<Subscriber>();
  private t0 = new Map<string, number>(); // threadId -> start time (performance.now)
  private termOwners = new Map<string, { machineId: string; sub: Subscriber }>();
  private idleTimer: Timer | null = null;

  constructor(private readonly o: ControlOpts) {
    for (const m of o.store.machines()) if (m.state !== "deleted") this.machines.set(m.id, m as Machine);
    for (const t of o.store.threads(1000)) {
      this.threads.set(t.id, t);
      this.bySession.set(t.sessionId, t.id);
    }
    if (o.idlePauseMs) this.idleTimer = setInterval(() => void this.pauseIdle(), Math.min(o.idlePauseMs, 30_000));
  }

  // ---------- machines ----------

  private boot(m: Machine): MachineBoot {
    return { machineId: m.id, token: m.token, controlUrl: this.o.controlUrl(), warm: this.o.warmAgents };
  }

  private setMachine(m: Machine, patch: Partial<Machine>) {
    Object.assign(m, patch);
    this.o.store.putMachine(m);
    const { providerId: _p, token: _t, ...info } = m;
    for (const s of this.globalSubs) s.send({ op: "machine", machine: info });
  }

  async createMachine(size: MachineSize, pooled: boolean, name?: string): Promise<Machine> {
    const now = Date.now();
    const m: Machine = {
      id: newId("m"),
      name: name ?? `machine-${this.machines.size + 1}`,
      size,
      state: "creating",
      driver: this.o.driver.name,
      createdAt: now,
      lastActiveAt: now,
      pooled,
      providerId: "",
      token: newId("tok"),
    };
    this.machines.set(m.id, m);
    this.setMachine(m, {});
    const { providerId } = await this.o.driver.create({ size, boot: this.boot(m) });
    this.setMachine(m, { providerId, state: "booting" });
    return m;
  }

  machineInfo(m: Machine): MachineInfo {
    const { providerId: _p, token: _t, ...info } = m;
    return info;
  }

  listMachines(): MachineInfo[] {
    return [...this.machines.values()].filter((m) => m.state !== "deleted").map((m) => this.machineInfo(m));
  }

  async pauseMachine(id: string) {
    const m = this.machines.get(id);
    if (!m || m.state === "paused") return;
    this.setMachine(m, { state: "pausing" });
    await this.o.driver.pause(m.providerId);
    this.setMachine(m, { state: "paused" });
  }

  async resumeMachine(id: string) {
    const m = this.machines.get(id);
    if (!m) throw new Error("no such machine");
    if (m.state !== "paused") return;
    this.setMachine(m, { state: "resuming" });
    await this.o.driver.resume(m.providerId, this.boot(m));
    // A SIGCONT'd process keeps its socket; a cold-booted one says hello again.
    if (this.links.has(m.id)) this.setMachine(m, { state: "ready" });
  }

  async deleteMachine(id: string) {
    const m = this.machines.get(id);
    if (!m) return;
    await this.o.driver.destroy(m.providerId);
    this.links.delete(id);
    this.setMachine(m, { state: "deleted" });
    this.machines.delete(id);
    this.refillPool();
  }

  async snapshotMachine(id: string) {
    const m = this.machines.get(id);
    if (!m) throw new Error("no such machine");
    return this.o.driver.snapshot(m.providerId);
  }

  /** Keep `pool[size]` booted, linked, agent-warm machines waiting. */
  refillPool() {
    for (const [size, want] of Object.entries(this.o.pool) as [MachineSize, number][]) {
      const have = [...this.machines.values()].filter((m) => m.pooled && m.size === size && m.state !== "deleted").length;
      for (let i = have; i < want; i++) void this.createMachine(size, true, `pool-${size}`);
    }
  }

  private claimPooled(size: MachineSize): Machine | null {
    // Prefer one whose link is up and whose agents are warm; else any booting one.
    const cands = [...this.machines.values()].filter((m) => m.pooled && m.size === size && m.state !== "deleted");
    cands.sort((a, b) => Number(this.links.has(b.id)) - Number(this.links.has(a.id)));
    const m = cands[0];
    if (!m) return null;
    this.setMachine(m, { pooled: false, name: `chat-${m.id.slice(2, 10)}` });
    this.refillPool();
    return m;
  }

  private waitLink(machineId: string): Promise<Link> {
    const l = this.links.get(machineId);
    if (l) return Promise.resolve(l);
    return new Promise((res) => {
      const arr = this.linkWaiters.get(machineId) ?? [];
      arr.push(res);
      this.linkWaiters.set(machineId, arr);
    });
  }

  private async pauseIdle() {
    const now = Date.now();
    for (const m of this.machines.values()) {
      if (m.pooled || m.state !== "ready") continue;
      const busy = [...this.threads.values()].some((t) => t.machineId === m.id && t.status === "working");
      if (!busy && now - m.lastActiveAt > this.o.idlePauseMs) await this.pauseMachine(m.id);
    }
  }

  // ---------- machine links ----------

  machineToken(machineId: string): string | undefined {
    return this.machines.get(machineId)?.token;
  }

  onMachineOpen(machineId: string, send: (m: ToMachine) => void): Link {
    const link: Link = { send, warm: {}, connectedAt: Date.now() };
    return link;
  }

  onMachineMessage(machineId: string, link: Link, msg: FromMachine) {
    const m = this.machines.get(machineId);
    if (!m) return;
    switch (msg.op) {
      case "hello": {
        link.warm = msg.warm;
        this.links.set(machineId, link);
        if (m.state !== "busy") this.setMachine(m, { state: "ready" });
        for (const w of this.linkWaiters.get(machineId) ?? []) w(link);
        this.linkWaiters.delete(machineId);
        return;
      }
      case "warm":
        link.warm = msg.warm;
        return;
      case "session.ready": {
        const tid = this.bySession.get(msg.sessionId);
        if (tid) this.mark(tid, "session_ready");
        return;
      }
      case "session.event": {
        const tid = this.bySession.get(msg.sessionId);
        if (!tid) return;
        m.lastActiveAt = Date.now();
        const t = this.threads.get(tid)!;
        if (msg.ev.t === "text" && t.marks.first_text === undefined) this.mark(tid, "first_text");
        if (msg.ev.t === "turn_end" && t.marks.turn_end === undefined) this.mark(tid, "turn_end");
        if (msg.ev.t === "status") this.setThread(t, { status: msg.ev.status });
        this.append(tid, msg.ev);
        return;
      }
      case "term.data":
      case "term.exit": {
        const owner = this.termOwners.get(msg.termId);
        owner?.sub.send(msg);
        if (msg.op === "term.exit") this.termOwners.delete(msg.termId);
        return;
      }
      case "exec.result":
        this.execWaiters.get(msg.reqId)?.(msg);
        this.execWaiters.delete(msg.reqId);
        return;
      case "pong":
        return;
    }
  }

  onMachineClose(machineId: string, link: Link) {
    if (this.links.get(machineId) === link) this.links.delete(machineId);
  }

  private execWaiters = new Map<string, (r: Extract<FromMachine, { op: "exec.result" }>) => void>();
  async exec(machineId: string, cmd: string[], cwd?: string) {
    const link = await this.waitLink(machineId);
    const reqId = newId("x");
    const p = new Promise<Extract<FromMachine, { op: "exec.result" }>>((res) => this.execWaiters.set(reqId, res));
    link.send({ op: "exec", reqId, cmd, cwd, timeoutMs: 120_000 });
    return p;
  }

  // ---------- threads ----------

  private mark(threadId: string, k: Exclude<keyof StartMarks, "path">) {
    const t = this.threads.get(threadId);
    const t0 = this.t0.get(threadId);
    if (!t || t0 === undefined) return;
    t.marks[k] = Math.round((performance.now() - t0) * 10) / 10;
    this.setThread(t, {});
  }

  private setThread(t: ThreadInfo, patch: Partial<ThreadInfo>) {
    Object.assign(t, patch);
    this.o.store.putThread(t);
    const msg: FromControl = { op: "thread", thread: t };
    for (const s of this.subs.get(t.id) ?? []) s.send(msg);
    for (const s of this.globalSubs) s.send(msg);
  }

  private append(threadId: string, ev: ChatEvent) {
    const t = this.threads.get(threadId)!;
    const e: StoredEvent = { seq: ++t.lastSeq, ts: Date.now(), ev };
    this.o.store.appendEvent(threadId, e);
    const msg: FromControl = { op: "event", threadId, e };
    for (const s of this.subs.get(threadId) ?? []) s.send(msg);
  }

  listThreads(): ThreadInfo[] {
    return [...this.threads.values()].sort((a, b) => b.createdAt - a.createdAt);
  }

  getThread(id: string) {
    return this.threads.get(id);
  }

  /**
   * The start path. Answers as soon as the thread exists (the page can render and subscribe),
   * then places the machine and starts the agent with the first prompt pipelined into the
   * same message, so no round trip separates "agent ready" from "prompt sent".
   */
  createThread(req: CreateThreadRequest): ThreadInfo {
    const t0 = performance.now();
    const id = newId("th");
    const t: ThreadInfo = {
      id,
      title: req.title ?? (req.prompt ? req.prompt.slice(0, 60) : "New thread"),
      machineId: null,
      sessionId: newId("s"),
      agent: req.agent ?? "claude",
      model: req.model ?? null,
      createdAt: Date.now(),
      lastSeq: 0,
      status: "starting",
      marks: { received: 0 },
    };
    this.threads.set(id, t);
    this.bySession.set(t.sessionId, id);
    this.t0.set(id, t0);
    this.o.store.putThread(t);
    if (req.prompt) this.append(id, { t: "user", text: req.prompt });
    for (const s of this.globalSubs) s.send({ op: "thread", thread: t });
    void this.place(t, req).catch((e) => {
      this.append(id, { t: "error", message: (e as Error).message });
      this.setThread(t, { status: "error" });
    });
    return t;
  }

  private async place(t: ThreadInfo, req: CreateThreadRequest) {
    const size = req.size ?? "sm";
    let m: Machine | null = null;
    let path: StartMarks["path"];
    if (req.machineId) {
      m = this.machines.get(req.machineId) ?? null;
      if (!m) throw new Error(`no machine ${req.machineId}`);
      path = m.state === "paused" ? "resume" : "warm";
      if (m.state === "paused") await this.resumeMachine(m.id);
    } else if (req.usePool !== false && (m = this.claimPooled(size))) {
      path = "pool";
    } else {
      m = await this.createMachine(size, false);
      path = "cold";
    }
    t.marks.path = path;
    this.setThread(t, { machineId: m.id });
    this.mark(t.id, "machine_claimed");
    const link = await this.waitLink(m.id);
    this.mark(t.id, "machine_ready");
    m.lastActiveAt = Date.now();
    link.send({ op: "session.start", sessionId: t.sessionId, agent: t.agent, model: t.model ?? undefined, prompt: req.prompt });
    this.mark(t.id, "session_sent");
    if (req.prompt) this.mark(t.id, "prompt_sent");
  }

  async prompt(threadId: string, text: string) {
    const t = this.threads.get(threadId);
    if (!t?.machineId) throw new Error("thread has no machine yet");
    const m = this.machines.get(t.machineId);
    if (m?.state === "paused") await this.resumeMachine(m.id);
    const link = await this.waitLink(t.machineId);
    this.append(threadId, { t: "user", text });
    link.send({ op: "session.prompt", sessionId: t.sessionId, text });
  }

  cancel(threadId: string) {
    const t = this.threads.get(threadId);
    if (t?.machineId) this.links.get(t.machineId)?.send({ op: "session.cancel", sessionId: t.sessionId });
  }

  permission(threadId: string, requestId: string, optionId: string) {
    const t = this.threads.get(threadId);
    if (t?.machineId) this.links.get(t.machineId)?.send({ op: "session.permission", sessionId: t.sessionId, requestId, optionId });
  }

  // ---------- subscribers ----------

  subscribe(threadId: string, sub: Subscriber, since = 0) {
    const t = this.threads.get(threadId);
    if (!t) return sub.send({ op: "error", message: `no thread ${threadId}` });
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

  dropSubscriber(sub: Subscriber) {
    this.globalSubs.delete(sub);
    for (const set of this.subs.values()) set.delete(sub);
    for (const [termId, o] of this.termOwners) if (o.sub === sub) this.termClose(termId);
  }

  // ---------- terminals ----------

  async termOpen(machineId: string, termId: string, cols: number, rows: number, sub: Subscriber) {
    const link = await this.waitLink(machineId);
    this.termOwners.set(termId, { machineId, sub });
    link.send({ op: "term.open", termId, cols, rows });
  }
  termInput(termId: string, data: string) {
    const o = this.termOwners.get(termId);
    if (o) this.links.get(o.machineId)?.send({ op: "term.input", termId, data });
  }
  termResize(termId: string, cols: number, rows: number) {
    const o = this.termOwners.get(termId);
    if (o) this.links.get(o.machineId)?.send({ op: "term.resize", termId, cols, rows });
  }
  termClose(termId: string) {
    const o = this.termOwners.get(termId);
    if (o) this.links.get(o.machineId)?.send({ op: "term.close", termId });
    this.termOwners.delete(termId);
  }

  shutdown() {
    if (this.idleTimer) clearInterval(this.idleTimer);
    this.o.store.flush();
  }
}
