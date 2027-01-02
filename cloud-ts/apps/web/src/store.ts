import { useSyncExternalStore } from "react";
import { KEEP_CURSOR } from "@cloud-ts/client";
import type { CreateThreadRequest, Ext, FromControl, MachineInfo, PromptPart, QueuedPrompt, SlashCommand, ThreadInfo, ToControl } from "@cloud-ts/protocol";
import { addPending, apply, applyAll, emptyTranscript, type Item, markAnswered, markQuestion, markUnconfirmed, revive, type Transcript } from "./transcript.ts";

// The app's live state: one socket for the thread list, the machine list and the open thread's
// stream (terminals have their own socket: terminal.tsx). Lists and each thread's transcript have separate subscribers, so a
// token stream re-renders the chat view and nothing else, at most once per frame.
//
// Three things here make the app feel instant:
// - lists and recent transcripts are kept in this browser, so a reload paints them before the
//   socket is open, then `sub` with `since` fetches only what is new;
// - a new thread exists locally before the server answers (`createThread` returns at once);
// - a message typed before the thread's agent exists is held here and sent the moment it does.
//
// The queue is the server's: a prompt sent while a turn runs goes straight out, the machine
// queues it and reports the list in `queue` events; `unqueue` drops one, and a prompt with
// `steer` goes into the running turn instead.

export type Lists = {
  threads: Record<string, ThreadInfo>;
  machines: Record<string, MachineInfo>;
  /** Lists came from the server (not only from this browser's copy). */
  loaded: boolean;
  initialLoadFailed: boolean;
  unauthorized: boolean;
  /** local id -> server id, for threads made in this session. */
  aliases: Record<string, string>;
};

export type ThreadView = {
  items: Item[];
  working: boolean;
  /** A message sent now would be queued (a turn is running or the agent is still starting). */
  busy: boolean;
  /** The server's snapshot has arrived. */
  loaded: boolean;
  /** Painted from this browser's copy before the snapshot arrived. */
  fromCache: boolean;
  loadMs?: number;
  /** The server's queue (the latest `queue` event), then what this browser still holds (`held`). */
  queue: (QueuedPrompt & { held?: boolean })[];
  /** The harness's slash commands (the latest `commands` event). */
  commands: SlashCommand[];
};

export type Transport = {
  readonly connected?: boolean;
  send(m: ToControl): void;
  createThread(req: CreateThreadRequest): Promise<ThreadInfo>;
  lists(): Promise<{ threads: ThreadInfo[]; machines: MachineInfo[] } | { unauthorized: true } | null>;
};

type KV = Pick<Storage, "getItem" | "setItem" | "removeItem">;

const LISTS_KEY = "cloud-ts.lists";
const INDEX_KEY = "cloud-ts.t.index";
const T_KEY = (id: string) => `cloud-ts.t.${id}`;

let saving = true;
/** After this the page writes no more copies: used with forgetSavedThreads just before the page is left. */
export function stopSaving(): void {
  saving = false;
}

/** Drops the copies of thread lists and transcripts a browser keeps. Called when the person signs out or enters
 *  another team, so the next person at this browser never sees them. Drafts go too. */
export function forgetSavedThreads(kv: Pick<Storage, "removeItem"> & { length: number; key(i: number): string | null }, drafts?: typeof kv): void {
  for (const store of drafts ? [kv, drafts] : [kv]) {
    const keys: string[] = [];
    for (let i = 0; i < store.length; i++) keys.push(store.key(i) ?? "");
    for (const k of keys) if (k.startsWith("cloud-ts.t.") || k === LISTS_KEY || k.startsWith("cloud-ts.draft.")) store.removeItem(k);
  }
}

function openCard(item: Item): boolean {
  if (item.k === "tool") return item.status === "pending" || item.status === "running";
  return (item.k === "question" || item.k === "permission") && !item.stale;
}

const MAX_CACHED_THREADS = 20;
const MAX_CACHED_BYTES = 400_000;

const EMPTY_VIEW: ThreadView = { items: [], working: false, busy: false, loaded: false, fromCache: false, queue: [], commands: [] };
const isLocal = (id: string) => id.startsWith("local_");
const now = () => (typeof performance === "undefined" ? Date.now() : performance.now());

export class Store {
  lists: Lists = { threads: {}, machines: {}, loaded: false, initialLoadFailed: false, unauthorized: false, aliases: {} };
  private listListeners = new Set<() => void>();
  private transcripts = new Map<string, Transcript>();
  private views = new Map<string, ThreadView>();
  private meta = new Map<string, { loaded: boolean; fromCache: boolean; replayCards?: boolean; loadMs?: number; subAt?: number; open: number }>();
  private threadListeners = new Map<string, Set<() => void>>();
  private held = new Map<string, (QueuedPrompt & { content?: PromptPart[] })[]>(); // typed before the thread could take a prompt
  private heldN = 0;
  private extListeners = new Map<string, Set<(m: Ext) => void>>();
  private dirty = new Set<string>();
  private scheduled = false;
  private localN = 0;
  private pendingLists?: { threads: Set<string>; machines: Set<string> };
  private saveListsTimer: ReturnType<typeof setTimeout> | null = null;

  constructor(
    private readonly transport: Transport,
    private readonly kv: KV | null = null,
    private readonly schedule: (f: () => void) => void = typeof requestAnimationFrame === "undefined" ? (f) => setTimeout(f, 0) : (f) => requestAnimationFrame(f),
  ) {
    const cached = this.read<{ threads: ThreadInfo[]; machines: MachineInfo[] }>(LISTS_KEY);
    if (cached) {
      this.lists = {
        ...this.lists,
        threads: Object.fromEntries((cached.threads ?? []).map((t) => [t.id, t])),
        machines: Object.fromEntries((cached.machines ?? []).map((m) => [m.id, m])),
      };
    }
  }

  /** Subscribes to everything and loads the lists. Never awaited by the first paint. */
  start() {
    this.transport.send({ op: "sub", threadId: "*" });
    void this.refreshLists();
  }

  async refreshLists(recheck = true): Promise<void> {
    // lastSeq orders transcript events, not project moves. Track the rows changed
    // during each read, including deletions of machines we haven't listed yet.
    const changed = { threads: new Set<string>(), machines: new Set<string>() };
    this.pendingLists = changed;
    if (this.lists.initialLoadFailed) this.setLists({ initialLoadFailed: false });
    let r;
    try {
      // A response interrupted while reading the body can reject instead of returning null.
      r = await this.transport.lists().catch(() => null);
      if (this.pendingLists !== changed) return;
    } finally {
      if (this.pendingLists === changed) this.pendingLists = undefined;
    }
    if (!r) {
      if (!this.lists.loaded) this.setLists({ initialLoadFailed: true });
      return;
    }
    if ("unauthorized" in r) return this.setLists({ unauthorized: true });

    const threads = Object.fromEntries(r.threads.map((t) => [t.id, t]));
    const machines = Object.fromEntries(r.machines.map((m) => [m.id, m]));
    let missed = false;
    for (const [id, t] of Object.entries(this.lists.threads)) {
      const listed = threads[id];
      if (isLocal(id) || (listed && t.lastSeq > listed.lastSeq)) threads[id] = t;
      else if (changed.threads.has(id) && (!listed || t.lastSeq === listed.lastSeq)) {
        if (!listed) missed = true;
        threads[id] = t;
      }
    }
    for (const id of changed.machines) {
      const current = this.lists.machines[id];
      if (!current) delete machines[id];
      else {
        if (!machines[id]) missed = true;
        machines[id] = current;
      }
    }
    this.setLists({ threads, machines, loaded: true, unauthorized: false });
    // Ask once after an omission in case a row really was deleted.
    if (missed && recheck) await this.refreshLists(false);
  }

  // ---------- lists ----------

  subscribeLists = (l: () => void) => {
    this.listListeners.add(l);
    return () => void this.listListeners.delete(l);
  };

  private setLists(patch: Partial<Lists>) {
    this.lists = { ...this.lists, ...patch };
    for (const l of this.listListeners) l();
    if (this.kv && !this.saveListsTimer) {
      this.saveListsTimer = setTimeout(() => {
        this.saveListsTimer = null;
        const threads = Object.values(this.lists.threads)
          .filter((t) => !isLocal(t.id))
          .sort((a, b) => b.createdAt - a.createdAt)
          .slice(0, 200);
        this.write(LISTS_KEY, { threads, machines: Object.values(this.lists.machines) });
      }, 500);
    }
  }

  private setThread(t: ThreadInfo) {
    this.pendingLists?.threads.add(t.id);
    const prev = this.lists.threads[t.id];
    this.setLists({ threads: { ...this.lists.threads, [t.id]: t } });
    if (prev?.status !== t.status || this.meta.has(t.id)) this.touch(t.id);
    this.flushHeld(t.id);
  }

  /** The server id of a thread made in this session, or the id itself. */
  resolve(id: string): string {
    return this.lists.aliases[id] ?? id;
  }

  // ---------- incoming ----------

  disconnected() {
    // The next socket flushes queued writes before its first snapshot. Invalidate
    // only capability discovery, keeping every attempted send for reconciliation.
    for (const t of this.transcripts.values()) t.promptReceipts = undefined;
  }

  receive(m: FromControl) {
    switch (m.op) {
      case "thread":
        return this.setThread(m.thread);
      case "machine": {
        this.pendingLists?.machines.add(m.machine.id);
        const machines = { ...this.lists.machines };
        if (m.machine.state === "deleted") delete machines[m.machine.id];
        else machines[m.machine.id] = m.machine;
        return this.setLists({ machines });
      }
      case "snapshot": {
        let t = this.transcript(m.threadId);
        const meta = this.metaOf(m.threadId);
        const replay = meta.replayCards;
        if (replay) {
          // A sub from zero includes the complete compacted log. Replace the
          // preview only when the log covers both its cursor and the server's
          // advertised tail. Otherwise the next socket still needs the prefix.
          if ((m.events.at(-1)?.seq ?? 0) < Math.max(t.lastSeq, m.thread.lastSeq)) return KEEP_CURSOR;
          this.transcripts.set(m.threadId, (t = emptyTranscript()));
          meta.replayCards = false;
        }
        const before = t.lastSeq;
        if (meta.loaded && m.thread.lastSeq < before && (m.events.at(-1)?.seq ?? 0) <= before) return;
        t.promptReceipts = m.promptReceipts;
        applyAll(t, m.events);
        // Older browser caches stored only the rows and sequence.
        if (meta.fromCache && !meta.loaded && m.thread.status === "working") t.working = true;
        if (meta.loaded) markUnconfirmed(t);
        if (!meta.loaded && meta.subAt !== undefined) meta.loadMs = Math.round((now() - meta.subAt) * 10) / 10;
        meta.loaded = true;
        this.touch(m.threadId);
        this.setThread(m.thread);
        if (replay || !t.working) this.persist(m.threadId);
        return;
      }
      case "event": {
        if (this.meta.get(m.threadId)?.replayCards) return KEEP_CURSOR;
        const t = this.transcript(m.threadId);
        if (!apply(t, m.e)) return;
        this.touch(m.threadId);
        const k = m.e.ev.t;
        if (k === "turn_end" || k === "error") this.persist(m.threadId);
        return;
      }
      case "error": {
        // An unrelated socket error says nothing about the fate of another send.
        if (!m.threadId || !m.submissionId) return;
        const t = this.transcripts.get(m.threadId);
        const key = `send:${m.submissionId}`;
        if (!t?.awaiting.has(key) || t.awaiting.get(key)) return;
        t.awaiting.delete(key);
        const at = t.items.findIndex((i) => i.key === key);
        const item = t.items[at];
        if (item?.k === "user") t.items[at] = { ...item, unconfirmed: false };
        t.items.push({ k: "error", key: `error:${m.submissionId}`, message: m.message });
        this.touch(m.threadId);
        return;
      }
      case "ext":
        for (const l of this.extListeners.get(m.ns) ?? []) l(m);
        return;
    }
  }

  onExt(ns: string, l: (m: Ext) => void) {
    let set = this.extListeners.get(ns);
    if (!set) this.extListeners.set(ns, (set = new Set()));
    set.add(l);
    return () => void set.delete(l);
  }

  send(m: ToControl) {
    this.transport.send(m);
  }

  // ---------- transcripts ----------

  private transcript(id: string): Transcript {
    let t = this.transcripts.get(id);
    if (!t) this.transcripts.set(id, (t = emptyTranscript()));
    return t;
  }

  private metaOf(id: string) {
    let m = this.meta.get(id);
    if (!m) this.meta.set(id, (m = { loaded: false, fromCache: false, open: 0 }));
    return m;
  }

  private touch(id: string) {
    this.dirty.add(id);
    if (this.scheduled) return;
    this.scheduled = true;
    this.schedule(() => this.flush());
  }

  /** Publishes changed transcripts to their subscribers. Runs once per frame at most. */
  flush() {
    this.scheduled = false;
    const ids = [...this.dirty];
    this.dirty.clear();
    for (const id of ids) {
      this.views.delete(id);
      for (const l of this.threadListeners.get(id) ?? []) l();
    }
  }

  view(id: string): ThreadView {
    let v = this.views.get(id);
    if (v) return v;
    const t = this.transcripts.get(id);
    const meta = this.meta.get(id);
    const held = this.held.get(id);
    if (!t && !meta && !held) return EMPTY_VIEW;
    const status = this.lists.threads[id]?.status;
    v = {
      // A prompt waiting in the queue is in the queue strip, not in the timeline.
      items: t ? t.items.filter((i) => !(i.k === "user" && i.q) && !(meta?.replayCards && openCard(i))) : [],
      working: !!t?.working || status === "working" || !!t?.awaiting.size,
      busy: this.busy(id),
      loaded: !!meta?.loaded,
      fromCache: !!meta?.fromCache,
      loadMs: meta?.loadMs,
      queue: [...(t?.queue ?? []), ...(held ?? []).map((h) => ({ id: h.id, text: h.text, held: true }))],
      commands: t?.commands ?? [],
    };
    this.views.set(id, v);
    return v;
  }

  subscribeThread(id: string, l: () => void) {
    let set = this.threadListeners.get(id);
    if (!set) this.threadListeners.set(id, (set = new Set()));
    set.add(l);
    return () => void set.delete(l);
  }

  /** Opens a thread's stream: paints what this browser has, then asks for what is newer. */
  open(id: string) {
    const meta = this.metaOf(id);
    if (meta.open++ > 0 || isLocal(id)) return;
    let t = this.transcripts.get(id);
    if (!t) {
      const cached = this.read<{ lastSeq: number; items: Item[]; commands?: SlashCommand[]; working?: boolean; activeTurn?: string; turnFrom?: number; cardsChecked?: boolean }>(T_KEY(id));
      if (cached?.items) {
        this.transcripts.set(id, (t = revive(cached.items, cached.lastSeq)));
        t.commands = cached.commands ?? [];
        t.working = !!cached.working;
        t.activeTurn = cached.activeTurn;
        const from = cached.turnFrom;
        if (t.working && from !== undefined && Number.isInteger(from) && from >= 0 && from <= t.items.length) t.turnFrom = from;
        // Older caches can still offer a question from a stopped turn if a
        // steer followed it. Keep text and queue visible while checking the log.
        const boundary = t.turnFrom ?? t.items.length;
        meta.replayCards = !cached.cardsChecked && (
          (t.working && t.turnFrom === undefined) || t.items.some((item, i) => i < boundary && openCard(item))
        );
        meta.fromCache = true;
        this.touch(id);
      }
    }
    meta.subAt = now();
    this.transport.send({ op: "sub", threadId: id, since: meta.replayCards ? 0 : t?.lastSeq ?? 0 });
  }

  /** The server's list has no such thread for this account: drop this browser's copy of it, shown or saved. */
  forget(id: string) {
    this.transcripts.delete(id);
    const meta = this.metaOf(id);
    meta.fromCache = false;
    meta.replayCards = false;
    try {
      this.kv?.removeItem(T_KEY(id));
    } catch {}
    this.touch(id);
  }

  close(id: string) {
    const meta = this.metaOf(id);
    if (--meta.open > 0 || isLocal(id)) return;
    meta.open = 0;
    meta.loaded = false; // the next open asks again; events missed meanwhile come with `since`
    this.transport.send({ op: "unsub", threadId: id });
    this.persist(id);
  }

  // ---------- actions ----------

  private busy(id: string): boolean {
    const th = this.lists.threads[id];
    const t = this.transcripts.get(id);
    // A thread started without a prompt stays "starting" with its agent ready: that one is free.
    const starting = th?.status === "starting" && (th.marks.session_ready === undefined || !!t?.items.some((i) => i.k === "user"));
    return starting || th?.status === "working" || !!t?.working || !!t?.awaiting.size || isLocal(id);
  }

  /**
   * The server can take a prompt for this thread: it has an id there, a machine, and its agent
   * session exists (a prompt that arrives before the session does is refused or lost).
   */
  private sendable(id: string): boolean {
    if (isLocal(id)) return false;
    const th = this.lists.threads[id];
    if (!th) return true;
    return !!th.machineId && !(th.status === "starting" && th.marks.session_ready === undefined);
  }

  /**
   * Sends the prompt. While a turn runs the server queues it (or, with `steer`, puts it into
   * the running turn). Returns "held" when the thread cannot take it yet: it goes out by
   * itself once it can. `content` is the prompt's images and files.
   */
  prompt(threadId: string, text: string, steer = false, content?: PromptPart[]): "held" | "sent" {
    const id = this.resolve(threadId);
    const parts = content?.length ? content : undefined;
    if (!this.sendable(id)) {
      this.held.set(id, [...(this.held.get(id) ?? []), { id: `held_${++this.heldN}`, text, ...(parts ? { content: parts } : {}) }]);
      this.touch(id);
      return "held";
    }
    this.sendPrompt(id, text, steer, parts);
    return "sent";
  }

  private sendPrompt(id: string, text: string, steer = false, content?: PromptPart[]) {
    // One key per user action. Never resend a write on the strength of a socket close.
    const t = this.transcript(id);
    // Before a capable snapshot (including on old Control), render only the
    // server's user row. There is no safe way to match optimistic text.
    // readyState can leave OPEN before the close callback runs.
    const submissionId = t.promptReceipts && this.transport.connected !== false && Array.from(crypto.getRandomValues(new Uint32Array(4))).join("-");
    if (submissionId) {
      addPending(t, text, content, submissionId);
      this.touch(id);
    }
    this.transport.send({ op: "prompt", threadId: id, text, ...(submissionId ? { submissionId } : {}), ...(content ? { content } : {}), ...(steer ? { steer: true } : {}) });
  }

  /**
   * Sends this into the running turn. A harness that cannot take a prompt mid-turn has its
   * turn stopped by the machine and runs this next, ahead of the queue.
   */
  steer(threadId: string, text: string, content?: PromptPart[]) {
    return this.prompt(threadId, text, true, content);
  }

  /** Drops a queued prompt: the server's by its prompt id, or one still held here. */
  unqueue(threadId: string, promptId: string) {
    const id = this.resolve(threadId);
    const held = this.held.get(id);
    if (held?.some((h) => h.id === promptId)) {
      this.held.set(
        id,
        held.filter((h) => h.id !== promptId),
      );
      return this.touch(id);
    }
    this.transport.send({ op: "unqueue", threadId: id, promptId });
  }

  private flushHeld(id: string) {
    const held = this.held.get(id);
    if (!held?.length || !this.sendable(id)) return;
    this.held.delete(id);
    for (const h of held) this.sendPrompt(id, h.text, false, h.content);
  }

  cancel(threadId: string) {
    this.transport.send({ op: "cancel", threadId: this.resolve(threadId) });
  }

  answer(threadId: string, requestId: string, optionId: string) {
    const id = this.resolve(threadId);
    markAnswered(this.transcript(id), requestId, optionId);
    this.touch(id);
    this.transport.send({ op: "permission", threadId: id, requestId, optionId });
  }

  /** Answers an ask-user question: `content` is the form's values by field key, for "accept". */
  answerQuestion(threadId: string, requestId: string, action: "accept" | "decline" | "cancel", content?: Record<string, unknown>) {
    const id = this.resolve(threadId);
    markQuestion(this.transcript(id), requestId, action, content);
    this.touch(id);
    this.transport.send({ op: "answer", threadId: id, requestId, action, ...(action === "accept" ? { content: content ?? {} } : {}) });
  }

  /** Changes the thread's model, effort or mode; the server answers with a `thread` update (and an `error` event when the harness refuses). */
  configure(threadId: string, patch: { model?: string; effort?: string; mode?: string }) {
    this.transport.send({ op: "config", threadId: this.resolve(threadId), ...patch });
  }

  /**
   * Makes the thread locally and returns its id at once, so the chat view is on screen before
   * the server answers. The local id becomes an alias of the server's when it arrives.
   */
  createThread(req: CreateThreadRequest): string {
    const id = `local_${++this.localN}_${Date.now().toString(36)}`;
    const thread: ThreadInfo = {
      id,
      title: req.title ?? (req.prompt ? req.prompt.replace(/<attachment[\s\S]*?<\/attachment>\s*/g, "").slice(0, 60) : (req.content?.map((c) => ("name" in c ? c.name : "image")).join(", ").slice(0, 60) ?? "New thread")),
      machineId: req.machineId ?? null,
      sessionId: "",
      agent: req.agent ?? "claude",
      model: req.model ?? null,
      createdAt: Date.now(),
      lastSeq: 0,
      status: "starting",
      marks: {},
      effort: req.effort ?? null,
      mode: req.mode ?? null,
      repo: req.repo ?? null,
      projectId: req.projectId ?? null,
    };
    if (req.prompt || req.content?.length) addPending(this.transcript(id), req.prompt ?? "", req.content);
    this.metaOf(id);
    this.setThread(thread);
    this.touch(id);
    this.transport.createThread(req).then(
      (real) => {
        const threads = { ...this.lists.threads };
        delete threads[id];
        // A `thread` message may have arrived first; keep whichever is newer.
        threads[real.id] = threads[real.id] ?? real;
        this.pendingLists?.threads.add(real.id);
        const t = this.transcripts.get(id);
        if (t && !this.transcripts.has(real.id)) this.transcripts.set(real.id, t);
        else if (t && (req.prompt || req.content?.length) && !this.transcripts.get(real.id)!.items.length) addPending(this.transcript(real.id), req.prompt ?? "", req.content);
        this.transcripts.delete(id);
        const held = this.held.get(id);
        if (held) this.held.set(real.id, held);
        this.held.delete(id);
        this.setLists({ threads, aliases: { ...this.lists.aliases, [id]: real.id } });
        this.touch(id);
        this.touch(real.id);
        this.flushHeld(real.id);
      },
      (e: Error) => {
        const t = this.transcript(id);
        t.items.push({ k: "error", key: "create-error", message: e.message || "The thread could not be created" });
        this.setThread({ ...thread, status: "error" });
        this.touch(id);
      },
    );
    return id;
  }

  // ---------- this browser's copy ----------

  private read<T>(key: string): T | null {
    try {
      const s = this.kv?.getItem(key);
      return s ? (JSON.parse(s) as T) : null;
    } catch {
      return null;
    }
  }

  private write(key: string, v: unknown): boolean {
    if (!saving) return false;
    try {
      this.kv?.setItem(key, JSON.stringify(v));
      return true;
    } catch {
      return false;
    }
  }

  private persist(id: string) {
    const t = this.transcripts.get(id);
    if (!saving || !this.kv || !t || !t.lastSeq || this.meta.get(id)?.replayCards || isLocal(id)) return;
    // Keep the turn boundary in the coordinates of the saved rows.
    let omittedBeforeTurn = 0;
    const items = t.items.filter((item, i) => {
      if (item.k !== "user" || !item.pending) return true;
      if (i < (t.turnFrom ?? 0)) omittedBeforeTurn++;
      return false;
    });
    const turnFrom = t.turnFrom === undefined ? undefined : t.turnFrom - omittedBeforeTurn;
    const s = JSON.stringify({ cardsChecked: true, lastSeq: t.lastSeq, working: t.working, activeTurn: t.activeTurn, turnFrom, items, commands: t.commands });
    const index = (this.read<string[]>(INDEX_KEY) ?? []).filter((x) => x !== id);
    if (s.length > MAX_CACHED_BYTES) {
      this.kv.removeItem(T_KEY(id));
      return void this.write(INDEX_KEY, index);
    }
    index.unshift(id);
    for (const old of index.splice(MAX_CACHED_THREADS)) this.kv.removeItem(T_KEY(old));
    try {
      this.kv.setItem(T_KEY(id), s);
      this.write(INDEX_KEY, index);
    } catch {
      // Over this browser's quota: drop the oldest copies and go on without this one.
      for (const old of index.splice(1)) this.kv.removeItem(T_KEY(old));
      this.write(INDEX_KEY, []);
    }
  }
}

// ---------- hooks ----------

let current: Store | null = null;
export function setStore(s: Store) {
  current = s;
}
export function store(): Store {
  if (!current) throw new Error("store not started");
  return current;
}

export function useLists(): Lists {
  const s = store();
  return useSyncExternalStore(s.subscribeLists, () => s.lists);
}

export function useThreadView(id: string): ThreadView {
  const s = store();
  return useSyncExternalStore(
    (l) => s.subscribeThread(id, l),
    () => s.view(id),
  );
}
