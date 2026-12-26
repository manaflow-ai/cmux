import { existsSync, mkdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import type { CloudClient } from "@cloud-ts/client";
import { CloudError } from "@cloud-ts/client";
import type { AgentKind, MachineSize, ThreadInfo } from "@cloud-ts/protocol";
import type { ModelCredentials } from "@cloud-ts/protocol/ext/model-route";
import { type BringBackResult, type MoveChat, type MoveStep, type MoveToCloudResult, MoveError, type MovePolicy, bringBack, checkpoint, getChat, moveToCloud, presence, readyForMove, registerChat, setPolicy, whereabouts } from "../../../packages/client/src/move.ts";
import { EXIT, OpError } from "../../../packages/client/src/ops.ts";
import type { LocalChats } from "./acpmux.ts";

// Move to Cloud, Bring Back and AutoCloud for cmux chats, on Cloud v2.
//
// A chat that moves is one harness session (Claude Code's, Codex's) with two faces in cmux:
// the local chat, whose harness runs on this computer, and a chat on the `cloud-v2` harness
// that shows the same session's Cloud v2 thread. A move stops one face's harness, carries the
// folder and the transcript with packages/client/src/move.ts, and starts the other. Which face
// holds the chat is in the registry below, beside the chat-to-thread map, so every bridge
// process and the `cmux-cloud-v2 move` command agree.

/** One chat that has moved, or may move by itself (policy `auto`). */
export type MoveEntry = {
  /** Cloud v2's id for the chat (mv_...). */
  chatId: string;
  agent: AgentKind;
  agentSessionId: string;
  cwd: string;
  /** The local chat in cmux's agent daemon. */
  local?: string;
  /** The bridge's chat (cv2_...) that shows the thread. */
  session?: string;
  /** The agent daemon's id of that chat, when the daemon opened it for a move. */
  shown?: string;
  threadId?: string;
  policy: MovePolicy;
  place: "local" | "cloud";
  /** The agent daemon holds the local chat for Cloud: nothing wakes it here. Absent: moved before it could, or home. */
  held?: boolean;
  /** Cloud was asked to take the chat and has not said whether it did: `place` is "cloud" with no thread until it does
   * (`settle`). `threadId`: the thread it had before. `over`: the process that asked has given up on an answer. */
  asked?: { threadId?: string; over?: boolean };
  updatedAt: number;
};

type RegistryFile = { chats: Record<string, MoveEntry>; offers: Record<string, { chatId: string; at: number }> };

/** How long a thread waits for the chat the daemon opens for it. */
const OFFER_MS = 60_000;

/** The moved chats of this computer, one JSON file shared by every process. */
export class MoveRegistry {
  constructor(readonly path: string) {}

  /** Every chat of the list, or an error when it cannot be read: `all` reads such a list as empty. */
  whole(): MoveEntry[] {
    if (!existsSync(this.path)) return [];
    const chats = (JSON.parse(readFileSync(this.path, "utf8")) as Partial<RegistryFile> | null)?.chats;
    if (!chats || typeof chats !== "object") throw new Error("it names no chats");
    return Object.values(chats);
  }
  private read(): RegistryFile {
    try {
      if (existsSync(this.path)) return { chats: {}, offers: {}, ...(JSON.parse(readFileSync(this.path, "utf8")) as Partial<RegistryFile>) };
    } catch {}
    return { chats: {}, offers: {} };
  }
  private write(f: RegistryFile) {
    mkdirSync(dirname(this.path), { recursive: true });
    const tmp = `${this.path}.${process.pid}.tmp`;
    writeFileSync(tmp, JSON.stringify(f), { mode: 0o600 });
    renameSync(tmp, this.path);
  }
  all(): MoveEntry[] {
    return Object.values(this.read().chats);
  }
  /** By the chat's id, its thread, its local chat or the bridge chat that shows it. */
  find(id: string): MoveEntry | undefined {
    return this.all().find((e) => e.chatId === id || e.threadId === id || e.local === id || e.session === id || e.shown === id);
  }
  /**
   * The Cloud thread a message for `id` goes to: the thread a moved chat is on now, else `id` itself (a thread, or a
   * chat that started in Cloud). Unlike `find`, a record it cannot read is an error: read as "never moved", the
   * message would go to another chat or nowhere.
   */
  threadOf(id: string): string {
    if (id.startsWith("th_")) return id;
    const unreadable = (what: string) =>
      new OpError("chat.move_unreadable", `nothing was sent: ${what} in ${this.path}, so where this chat is now is not known; name its thread (th_…), or move the chat again`, EXIT.failed);
    let text: string;
    try {
      text = readFileSync(this.path, "utf8");
    } catch (e) {
      if ((e as NodeJS.ErrnoException).code === "ENOENT") return id;
      throw unreadable("the list of moved chats cannot be read");
    }
    let chats: unknown;
    try {
      chats = (JSON.parse(text) as Partial<RegistryFile> | null)?.chats;
    } catch {}
    if (!chats || typeof chats !== "object") throw unreadable("the list of moved chats is damaged");
    const entries = Object.values(chats) as (Partial<MoveEntry> | null)[];
    const whole = (e: Partial<MoveEntry> | null) => !!e && typeof e.chatId === "string" && (e.place === "local" || (e.place === "cloud" && (!!e.asked || (typeof e.threadId === "string" && e.threadId !== ""))));
    const mine = entries.filter((e) => e && [e.chatId, e.local, e.session, e.shown].includes(id));
    // A damaged entry may be this chat's, whatever ids are left in it.
    if (mine.length ? !mine.every(whole) : !entries.every(whole)) throw unreadable("the entry of a moved chat is damaged");
    if (!mine.length) return id;
    if (mine.some((e) => e!.place === "local"))
      throw new OpError("chat.not_in_cloud", "nothing was sent: this chat is on this computer, not in Cloud", EXIT.failed);
    if (mine.some((e) => e!.asked))
      throw new OpError("chat.waiting_for_cloud", "nothing was sent: Cloud has not said yet whether it has this chat; it is asked again until it does", EXIT.failed);
    const threads = new Set(mine.map((e) => e!.threadId!));
    if (threads.size > 1) throw new OpError("chat.ambiguous", `nothing was sent: ${id} is ${threads.size} chats in Cloud; name one by its thread: ${[...threads].join(", ")}`, EXIT.usage);
    return [...threads][0]!;
  }
  put(e: MoveEntry): MoveEntry {
    const f = this.read();
    f.chats[e.chatId] = { ...e, updatedAt: Date.now() };
    this.write(f);
    return f.chats[e.chatId]!;
  }
  /** The next `cloud-v2` chat opened in `cwd` is this chat's Cloud face (see `take`). */
  offer(cwd: string, chatId: string) {
    const f = this.read();
    f.offers[real(cwd)] = { chatId, at: Date.now() };
    this.write(f);
  }
  /** Called by the bridge for each new chat: the moved chat waiting for it, once. */
  take(cwd: string | undefined): MoveEntry | undefined {
    if (!cwd) return undefined;
    const f = this.read();
    const o = f.offers[real(cwd)];
    if (!o) return undefined;
    delete f.offers[real(cwd)];
    this.write(f);
    return Date.now() - o.at < OFFER_MS ? f.chats[o.chatId] : undefined;
  }
}

/** A folder by its real path: cmux's agent daemon may name it through a link (/tmp). */
function real(cwd: string): string {
  try {
    return realpathSync(cwd);
  } catch {
    return cwd;
  }
}

/** One stage of a move and how long it took (ms), in the order they ran; a stage that threw is `failed`. */
export type StepTime = { step: string; ms: number; failed?: true };

/** A recorder of a move's stages: `step` runs and times each one, `steps` is what ran so far. Time here only; no values. */
export function stepper(now: () => number = () => performance.now()): { step: MoveStep; steps: StepTime[] } {
  const steps: StepTime[] = [];
  const step: MoveStep = async (name, work) => {
    const t0 = now();
    try {
      const r = await work();
      steps.push({ step: name, ms: Math.round(now() - t0) });
      return r;
    } catch (e) {
      steps.push({ step: name, ms: Math.round(now() - t0), failed: true });
      throw e;
    }
  };
  return { step, steps };
}

const runStep = <T>(d: { step?: MoveStep }, name: string, work: () => Promise<T>): Promise<T> => (d.step ? d.step(name, work) : work());

export type MoveDeps = {
  client: CloudClient;
  registry: MoveRegistry;
  local: LocalChats;
  /** Names this computer to Cloud v2 (the presence lease and the chat's holder). */
  hostId: string;
  /** Where the local harness keeps its transcripts; default the person's home. */
  home?: string;
  size?: MachineSize;
  /**
   * The person's model login for a chat that moves to Cloud, as a start sends it (model-login.ts): `key` is the local
   * chat, whose own connection the agent daemon answers with. None: the chat runs on what its machine has.
   */
  /** Times each stage of a move (the `move --json` answer's `steps`); see `stepper`. */
  step?: MoveStep;
  login?: (key: string, agent: AgentKind, model?: string) => Promise<ModelCredentials | undefined>;
  /** The waits before Cloud is asked again where a chat is (`MoveToCloudOpts.askAgain`). */
  askAgain?: number[];
  log?: (line: string) => void;
};

/** `details`: what the server's refusal said beyond its words (a Cloud start's `cloud_setup_required` names the
 * machine's route facts), kept so `move --json` and the app show them. */
export type MoveFailure = { code: string; message: string; files?: string[]; details?: Record<string, unknown> };

/** A refusal in words, with the files a conflict names. */
export function failureOf(e: unknown): MoveFailure {
  if (e instanceof MoveError) return { code: e.code, message: e.message, ...(e.files.length ? { files: e.files } : {}) };
  if (e instanceof CloudError) {
    // The server's details go along (a Cloud setup refusal's route facts): words alone hid why (matrix run 48778368226).
    const code = e.status === 409 ? "busy" : e.status === 404 && e.refusal?.code ? e.refusal.code : `http_${e.status}`;
    return { code, message: e.message, ...(e.refusal?.details ? { details: e.refusal.details } : {}) };
  }
  return { code: "failed", message: e instanceof Error ? e.message : String(e) };
}

/**
 * Move the local chat `sessionId` to Cloud: its harness stops here, the folder and transcript
 * go up, and the same harness session goes on in a thread. If the move fails the local harness is
 * started again. If it is unclear whether Cloud took the chat, the chat is held here until Cloud
 * says (`settle`), so it never runs on both sides.
 */
export async function toCloud(d: MoveDeps, sessionId: string, o: { policy?: MovePolicy; interrupt?: boolean; prompt?: string } = {}): Promise<{ entry: MoveEntry; thread: ThreadInfo; skipped: string[] }> {
  const chat = await runStep(d, "local_get", () => d.local.get(sessionId));
  if (chat.working && !o.interrupt) throw new CloudError(409, "a turn is running in this chat; wait for it to end, then move the chat");
  const ready = await runStep(d, "cloud_ready", () => readyForMove(d.client, { cwd: chat.cwd, agent: chat.agent, agentSessionId: chat.agentSessionId, title: chat.title, home: d.home, hostId: d.hostId }, { size: d.size }));
  await runStep(d, "local_stop", () => d.local.stop(sessionId, { interrupt: o.interrupt, cloud: { list: d.registry.path } }));
  let asked: MoveEntry | undefined;
  let r: MoveToCloudResult & { thread: ThreadInfo };
  try {
    const credentials = await runStep(d, "model_login", async () => d.login?.(sessionId, chat.agent, chat.model ?? undefined).catch(() => undefined));
    const asking = (c: MoveChat) => {
      const before = d.registry.find(c.id);
      asked = d.registry.put({ ...before, chatId: c.id, agent: chat.agent, agentSessionId: chat.agentSessionId, cwd: chat.cwd, local: sessionId, threadId: undefined, policy: before?.policy ?? c.policy, place: "cloud", held: false, asked: { threadId: before?.threadId }, updatedAt: 0 });
    };
    const done = await moveToCloud(
      d.client,
      { cwd: chat.cwd, agent: chat.agent, agentSessionId: chat.agentSessionId, title: chat.title, home: d.home, hostId: d.hostId },
      { size: d.size, machineId: ready.machineId, prompt: o.prompt, model: chat.model, step: d.step, askAgain: d.askAgain, asking, ...(credentials ? { credentials } : {}) },
    );
    if (!done.thread) throw new Error("Cloud stored the chat but started no thread");
    r = { ...done, thread: done.thread };
  } catch (e) {
    if (asked && e instanceof MoveError && e.code === "unclear") {
      d.log?.(`${sessionId}: ${e.message}`);
      await wait(d, d.registry.put({ ...asked, asked: { ...asked.asked, over: true } }));
    } else {
      if (asked) d.registry.put(atHome(asked));
      await runStep(d, "local_resume_after_failure", () => d.local.resume(sessionId).catch(() => {}));
    }
    throw e;
  }
  // From here on the chat runs in Cloud: nothing that fails below may wake it here.
  let policy = r.chat.policy;
  if (o.policy && o.policy !== policy)
    policy = await runStep(d, "set_policy", () => setPolicy(d.client, r.chat.id, o.policy!)).then(
      (set) => set.chat.policy,
      (e) => (d.log?.(`policy of ${sessionId}: ${(e as Error).message}`), policy),
    );
  const before = d.registry.find(r.chat.id);
  const entry = d.registry.put({
    chatId: r.chat.id,
    agent: chat.agent,
    agentSessionId: chat.agentSessionId,
    cwd: chat.cwd,
    local: sessionId,
    session: before?.session,
    threadId: r.thread.id,
    policy,
    place: "cloud",
    updatedAt: 0,
  });
  await hold(d, entry);
  d.log?.(`moved ${sessionId} to Cloud: ${r.thread.id} (${r.bundleBytes} bundle bytes, ${r.skipped.length} files left here)`);
  return { entry, thread: r.thread, skipped: r.skipped };
}

/** The entry of a chat Cloud does not have after all. */
function atHome({ asked, ...e }: MoveEntry): MoveEntry {
  return { ...e, place: "local", threadId: asked?.threadId ?? e.threadId, held: false };
}

/** Tells the agent daemon the chat may run in Cloud, so its copy here waits for Cloud's word. */
async function wait(d: MoveDeps, entry: MoveEntry): Promise<void> {
  await d.local.inCloud?.(entry.local!, { chatId: entry.chatId, waiting: true }).catch((e) => d.log?.(`hold ${entry.local}: ${(e as Error).message}`));
}

/** Asks Cloud about a chat it never answered for, unless a live process is moving it now: there, it is held for its thread; clearly not there, it runs here
 * again; unclear, everything stays as it is. */
async function settle(d: MoveDeps, entry: MoveEntry): Promise<MoveEntry> {
  const at = entry.local ? await d.local.whereInCloud?.(entry.local) : undefined;
  // Its request may not have reached Cloud yet, so a "local" from there would say nothing.
  if (at && !at.waiting && !entry.asked?.over) return entry;
  const now = await whereabouts(d.client, entry.chatId);
  const { asked, ...rest } = d.registry.find(entry.chatId) ?? entry;
  if (!asked) return rest;
  if (now.place === "unclear") {
    d.log?.(`still unclear whether ${entry.local} is in Cloud: ${now.why}`);
    if (rest.local && at && !at.waiting) await wait(d, { ...rest, asked });
    return { ...rest, asked };
  }
  if (now.place === "cloud") {
    const there = d.registry.put({ ...rest, threadId: now.chat.threadId, policy: now.chat.policy, place: "cloud" });
    await hold(d, there);
    return d.registry.find(there.chatId) ?? there;
  }
  if (rest.local) await d.local.resume(rest.local, { force: true });
  return d.registry.put(atHome({ ...rest, asked }));
}

/** The longest pause between two questions about one chat. */
const LONGEST_PAUSE_MS = 60_000;

/**
 * When Cloud is asked again about a chat it never answered for: after `first`, then twice as long each time, up to a
 * minute, for as long as the chat waits. By the clock, so a computer that slept past the pause asks at once.
 */
export class AskPauses {
  private next = new Map<string, { at: number; pause: number }>();

  constructor(private readonly first: number) {}

  /** Whether to ask about `chatId` now; a yes counts as asked. */
  due(chatId: string, now = Date.now()): boolean {
    const last = this.next.get(chatId);
    if (last && now < last.at) return false;
    const pause = last ? Math.min(last.pause * 2, LONGEST_PAUSE_MS) : this.first;
    this.next.set(chatId, { at: now + pause, pause });
    return true;
  }

  /** Forgets every chat that no longer waits, so its next move starts with the short pause. */
  keep(waiting: MoveEntry[]) {
    for (const id of this.next.keys()) if (!waiting.some((e) => e.chatId === id)) this.next.delete(id);
  }
}

/** Settles every chat Cloud never answered for, or those `pauses` has due. */
export async function settleAsked(d: MoveDeps, pauses?: AskPauses): Promise<void> {
  const waiting = d.registry.all().filter((x) => x.asked && x.local);
  pauses?.keep(waiting);
  for (const e of waiting) {
    if (pauses && !pauses.due(e.chatId)) continue;
    try {
      const now = await settle(d, e);
      if (now.place === "cloud" && !now.asked) await show(d, now);
    } catch (x) {
      d.log?.(`${e.local}: ${(x as Error).message}`);
    }
  }
}

const UNCLEAR = "Cloud has not said yet whether it has this chat. It is asked again until it does. To go on from the copy on this computer now, run the same command with --force; if Cloud has the chat, it may then run twice";

/**
 * Bring a chat back from Cloud: the machine's folder and transcript replace the local ones and
 * the local harness resumes the session. A folder that changed here refuses (`conflict`, with
 * the files) unless `force`, which keeps the old state under a backup ref.
 */
export async function comeBack(d: MoveDeps, entry: MoveEntry, o: { force?: boolean; interrupt?: boolean; chat?: MoveChat } = {}): Promise<{ entry: MoveEntry; result: BringBackResult }> {
  const result = await bringBack(d.client, entry.chatId, { cwd: entry.cwd, home: d.home, force: o.force, interrupt: o.interrupt, step: d.step, ...(o.chat ? { chat: o.chat } : {}) });
  let next = d.registry.put({ ...entry, place: "local", policy: result.chat.policy });
  // The local harness loads its session again, now with the turns made in Cloud.
  if (entry.local)
    await runStep(d, "local_resume", () => d.local.resume(entry.local!)).then(
      () => (next = d.registry.put({ ...next, held: false })),
      (e) => d.log?.(`resume ${entry.local}: ${(e as Error).message}`),
    );
  d.log?.(`brought ${entry.chatId} back${result.backupRef ? ` (previous local state: ${result.backupRef})` : ""}`);
  return { entry: next, result };
}

/** Tells the agent daemon the moved chat runs in its thread now. One it does not hear is told at the next `holdMoved`. */
async function hold(d: MoveDeps, entry: MoveEntry): Promise<void> {
  if (!entry.local || !entry.threadId || !d.local.inCloud) return;
  try {
    if (await d.local.inCloud(entry.local, { chatId: entry.chatId, threadId: entry.threadId })) d.registry.put({ ...(d.registry.find(entry.chatId) ?? entry), held: true });
  } catch (e) {
    d.log?.(`hold ${entry.local}: ${(e as Error).message}`);
  }
}

/**
 * At a bridge's start, for what an earlier one left: a chat the list has in Cloud that the daemon does not hold yet (it
 * moved before the daemon could, or the move's process ended early) is held; one that is home but still held is let go.
 * Only a whole entry counts, a list that cannot be read changes nothing, and a chat used here since stays usable here.
 */
export async function holdMoved(d: MoveDeps): Promise<void> {
  let all: MoveEntry[];
  try {
    all = d.registry.whole();
  } catch (e) {
    d.log?.(`the list of moved chats cannot be read, so none is held for Cloud: ${(e as Error).message}`);
    return;
  }
  await settleAsked(d);
  for (const e of all) {
    if (!e?.chatId || !e.local || e.asked) continue;
    if (e.place === "local" && e.held) {
      await d.local.resume(e.local).then(
        () => d.registry.put({ ...(d.registry.find(e.chatId) ?? e), held: false }),
        (x) => d.log?.(`resume ${e.local}: ${(x as Error).message}`),
      );
    } else if (e.place === "cloud" && e.threadId && !e.held && d.local.inCloud) {
      const chat = await d.local.get(e.local).catch(() => undefined);
      if (!chat) continue;
      if (chat.working || (chat.lastTurnAt ?? 0) > e.updatedAt) d.log?.(`${e.local} was used here after its move: not held for Cloud`);
      else await hold(d, e);
    }
  }
}

/** The entry of a chat the daemon holds for Cloud though this computer's list lost it, so it can come home. */
async function heldEntry(d: MoveDeps, target: string, o: { force?: boolean }): Promise<MoveEntry | "freed" | undefined> {
  const at = await d.local.whereInCloud?.(target);
  if (!at) return undefined;
  if (!at.chatId || !(at.threadId || at.waiting)) {
    await d.local.resume(target, o);
    return "freed";
  }
  if (!at.threadId) {
    const chat = await d.local.get(target);
    return d.registry.put({ chatId: at.chatId, agent: chat.agent, agentSessionId: chat.agentSessionId, cwd: chat.cwd, local: target, policy: "here", place: "cloud", asked: {}, updatedAt: 0 });
  }
  const [here, { chat }] = [await d.local.get(target), await getChat(d.client, at.chatId)];
  return d.registry.put({ chatId: at.chatId, agent: here.agent, agentSessionId: here.agentSessionId, cwd: here.cwd, local: target, threadId: at.threadId, policy: chat.policy, place: "cloud", held: true, updatedAt: 0 });
}

/** Cloud does not know the chat: not a server that lacks the route. */
const unknownInCloud = (e: unknown): boolean => e instanceof CloudError && e.status === 404 && !e.noRoute;

/** The way home of a chat Cloud no longer has (its machine was deleted): from the copy here, and only when asked with
 * `force`, as what it did in Cloud is lost. */
async function homeWithoutCloud(d: MoveDeps, entry: MoveEntry, o: { force?: boolean }): Promise<MoveEntry> {
  if (!o.force || !entry.local) throw new CloudError(404, "Cloud no longer has this chat's machine. To go on from the copy on this computer, without what was done in Cloud, run the same command with --force", false, { code: "gone_in_cloud" });
  await d.local.resume(entry.local, o);
  return d.registry.put({ ...entry, place: "local", policy: "here", held: false });
}

/** Make sure a `cloud-v2` chat shows the entry's thread: the one that did before, or a new one the daemon opens. */
export async function show(d: MoveDeps, entry: MoveEntry): Promise<string | undefined> {
  if (entry.session) return undefined;
  d.registry.offer(entry.cwd, entry.chatId);
  const shown = await runStep(d, "show_in_cloud_chat", () => d.local.open(entry.cwd));
  // The bridge that took the offer wrote its own chat id meanwhile: keep it.
  d.registry.put({ ...(d.registry.find(entry.chatId) ?? entry), shown });
  return shown;
}

export type PlaceResult = {
  status: "moved" | "already" | "set";
  place: "local" | "cloud";
  policy: MovePolicy;
  chatId: string;
  threadId: string | null;
  /** The daemon's id of the chat that shows the thread, when this call opened one. */
  cloudSession?: string;
  local?: string;
  backupRef?: string | null;
  skipped?: string[];
  /** Where the time went, stage by stage (ms); a full move's, not a refusal's. */
  steps?: StepTime[];
  /** Milliseconds from the call to the answer. */
  totalMs?: number;
};

/**
 * `cmux chat move --on local|cloud|auto` for Cloud v2. `target` is a local chat of the daemon,
 * or anything that names a moved chat (its id, its thread, the bridge chat that shows it).
 */
/** How long `--on local` waits for another process's bring back that took its copy over (no_transfer) to land. */
const HOME_RACE_WAIT_MS = 30_000;

export async function place(d: MoveDeps, target: string, on: "local" | "cloud" | "auto", o: { force?: boolean; interrupt?: boolean } = {}): Promise<PlaceResult> {
  let entry = d.registry.find(target);
  // A Cloud chat named by the daemon's id: the bridge knows it by the id it gave the daemon.
  if (!entry) {
    const native = await d.local.native?.(target).catch(() => undefined);
    if (native) entry = d.registry.find(native);
  }
  const out = (status: PlaceResult["status"], e: MoveEntry, extra: Partial<PlaceResult> = {}): PlaceResult => ({
    status,
    place: e.place,
    policy: e.policy,
    chatId: e.chatId,
    threadId: e.threadId ?? null,
    ...(e.local ? { local: e.local } : {}),
    ...extra,
  });
  if (entry?.asked) entry = await settle(d, entry);
  if (on === "cloud") {
    if (entry?.asked) throw new MoveError("unclear", UNCLEAR.replace("run the same command with --force", "run `cmux chat move CHAT --on local --force`"));
    if (entry?.place === "cloud") return out("already", entry);
    const moved = await toCloud(d, entry?.local ?? target, { interrupt: o.interrupt, policy: entry?.policy === "auto" ? undefined : "cloud" });
    const cloudSession = await show(d, moved.entry);
    return out("moved", moved.entry, { skipped: moved.skipped, ...(cloudSession ? { cloudSession } : {}) });
  }
  if (on === "local") {
    if (!entry) {
      const held = await heldEntry(d, target, o);
      if (held === "freed") return { status: "moved", place: "local", policy: "here", chatId: "", threadId: null, local: target };
      if (!held) throw new Error("this chat has not been in Cloud");
      entry = held.asked ? await settle(d, held) : held;
    }
    if (entry.asked) {
      if (!o.force || !entry.local) throw new MoveError("unclear", UNCLEAR);
      await d.local.resume(entry.local, { force: true });
      return out("moved", d.registry.put(atHome(entry)));
    }
    // The policy call answers the chat as a read would: the bring back starts from it, one round trip fewer.
    let chat: MoveChat | undefined;
    if (entry.policy !== "here") {
      try {
        chat = (await runStep(d, "set_policy", () => setPolicy(d.client, entry!.chatId, "here"))).chat;
      } catch (e) {
        if (!unknownInCloud(e)) throw e;
        return out("moved", await homeWithoutCloud(d, entry, o));
      }
      // The answer says where the chat is now. An Auto chat comes home by itself while this computer is awake
      // (AutoCloud, in another process): it may be home already though the entry read before said Cloud.
      entry = d.registry.put({ ...(d.registry.find(entry.chatId) ?? entry), policy: chat.policy, place: chat.place });
    }
    if (entry.place === "local") {
      // Home, but the daemon still holds it: the bring back ended before it said so.
      if (entry.held && entry.local) {
        await d.local.resume(entry.local, o);
        entry = d.registry.put({ ...entry, held: false });
      }
      return out("already", entry);
    }
    try {
      const back = await comeBack(d, entry, { ...o, ...(chat ? { chat } : {}) });
      return out("moved", back.entry, { backupRef: back.result.backupRef });
    } catch (e) {
      // AutoCloud brought it home between the policy call and the bring back: it is where it was asked to be.
      // Chat move readback run 49103734711 failed "the chat does not run in Cloud" this way (its bring back ended
      // first). Run 49257583997 failed "no such copy to finish" (no_transfer): AutoCloud's bring back began after
      // ours, so Cloud kept its copy and dropped ours, and our commit found none; that one may still be finishing.
      const code = e instanceof CloudError ? e.refusal?.code : undefined;
      if (unknownInCloud(e)) return out("moved", await homeWithoutCloud(d, entry, o));
      if (code !== "not_in_cloud" && code !== "no_transfer") throw e;
      const until = Date.now() + (code === "no_transfer" ? HOME_RACE_WAIT_MS : 0);
      let now = (await getChat(d.client, entry.chatId)).chat;
      while (now.place !== "local" && Date.now() < until) {
        await new Promise((r) => setTimeout(r, 500));
        now = (await getChat(d.client, entry.chatId)).chat;
      }
      // Still Cloud's, but no machine there holds it.
      if (now.place !== "local" && code === "not_in_cloud") return out("moved", await homeWithoutCloud(d, entry, o));
      if (now.place !== "local") throw e;
      return out("already", d.registry.put({ ...(d.registry.find(entry.chatId) ?? entry), place: "local", policy: now.policy }));
    }
  }
  // auto: here while this computer is awake, in Cloud while it is away.
  if (entry?.asked) throw new MoveError("unclear", UNCLEAR.replace("run the same command with --force", "run `cmux chat move CHAT --on local --force`"));
  if (!entry) {
    const chat = await d.local.get(target);
    const s = { cwd: chat.cwd, agent: chat.agent, agentSessionId: chat.agentSessionId, title: chat.title, home: d.home, hostId: d.hostId };
    const r = await registerChat(d.client, s, "auto");
    entry = d.registry.put({ chatId: r.chat.id, agent: chat.agent, agentSessionId: chat.agentSessionId, cwd: chat.cwd, local: target, policy: "auto", place: r.chat.place, threadId: r.chat.threadId ?? undefined, updatedAt: 0 });
    // A copy Cloud can take the chat over from if this computer goes away without a word.
    await checkpoint(d.client, s, { home: d.home, hostId: d.hostId }).catch((e) => d.log?.(`checkpoint: ${(e as Error).message}`));
    return out("set", entry);
  }
  const r = await setPolicy(d.client, entry.chatId, "auto");
  entry = d.registry.put({ ...entry, policy: r.chat.policy });
  return out("set", entry);
}

export type TickResult = { action: string; chatId: string; error?: string }[];

/**
 * AutoCloud on this computer. `tick` reports presence for the chats set to `auto` and carries
 * out what Cloud v2 answers: at "sleeping" each one moves to Cloud (a working one goes on
 * there); awake, an idle one in Cloud comes home, and one Cloud took over while this computer
 * was away is stopped here. `run` ticks for as long as the process lives, one process at a
 * time (a lock file), and stops the local Auto chats itself when Cloud cannot be reached for
 * longer than the lease allows.
 */
export class AutoCloud {
  private timer: ReturnType<typeof setTimeout> | null = null;
  private failingSince = 0;
  private checkpointed = new Map<string, number>();
  private ticking: Promise<TickResult> | null = null;

  constructor(
    private readonly d: MoveDeps,
    private readonly o: { lockPath?: string; renewMs?: number; checkpointMs?: number; selfStopMs?: number } = {},
  ) {}

  tick(state: "awake" | "sleeping"): Promise<TickResult> {
    // One at a time: a sleep notice during a tick waits for it, then runs.
    const run = (this.ticking ?? Promise.resolve([])).catch(() => []).then(() => this.tickNow(state));
    this.ticking = run;
    return run;
  }

  private async tickNow(state: "awake" | "sleeping"): Promise<TickResult> {
    const d = this.d;
    const autos = d.registry.all().filter((e) => e.policy === "auto");
    if (!autos.length) return [];
    const local = [];
    for (const e of autos.filter((x) => x.place === "local" && x.local)) {
      const chat = await d.local.get(e.local!).catch(() => undefined);
      if (chat) local.push({ entry: e, working: chat.working });
    }
    const r = await presence(d.client, { hostId: d.hostId, state, chats: local.map((c) => ({ id: c.entry.chatId, working: c.working })) });
    const out: TickResult = [];
    for (const a of r.actions) {
      const entry = d.registry.find(a.chatId);
      if (!entry || entry.asked) continue;
      try {
        if (a.action === "move_to_cloud" && entry.local) {
          const working = local.find((c) => c.entry.chatId === entry.chatId)?.working;
          const moved = await toCloud(d, entry.local, { interrupt: true, prompt: working ? "Continue." : undefined });
          await show(d, moved.entry);
        } else if (a.action === "bring_back") await comeBack(d, entry);
        else if (a.action === "stop_local") {
          // Cloud took the chat over from its checkpoint while this computer was away.
          if (entry.local) await d.local.stop(entry.local, { interrupt: true }).catch(() => {});
          const there = d.registry.put({ ...entry, place: "cloud", threadId: a.threadId ?? entry.threadId });
          await hold(d, there);
          await show(d, d.registry.find(there.chatId) ?? there);
        } else continue;
        out.push({ action: a.action, chatId: a.chatId });
      } catch (e) {
        out.push({ action: a.action, chatId: a.chatId, error: (e as Error).message });
        d.log?.(`auto ${a.action} ${a.chatId}: ${(e as Error).message}`);
      }
    }
    // A working chat's copy goes up now and then, so a takeover starts from recent work.
    if (state === "awake") {
      for (const c of local) {
        if (!c.working || Date.now() - (this.checkpointed.get(c.entry.chatId) ?? 0) < (this.o.checkpointMs ?? 60_000)) continue;
        this.checkpointed.set(c.entry.chatId, Date.now());
        const e = c.entry;
        void checkpoint(d.client, { cwd: e.cwd, agent: e.agent, agentSessionId: e.agentSessionId, home: d.home, hostId: d.hostId }, { home: d.home }).catch(() => {});
      }
    }
    return out;
  }

  /** Whether another live process already runs the loop. The lock is a file with a pid, renewed by each tick. */
  private locked(): boolean {
    const p = this.o.lockPath;
    if (!p) return false;
    try {
      const pid = Number(readFileSync(p, "utf8"));
      if (pid === process.pid) return false;
      if (Date.now() - statSync(p).mtimeMs < 3 * (this.o.renewMs ?? 10_000)) return true;
    } catch {}
    try {
      mkdirSync(dirname(p), { recursive: true });
      writeFileSync(p, String(process.pid));
    } catch {}
    return false;
  }

  /** Tick every `renewMs` while any chat is set to `auto`. Safe to call again. */
  run() {
    if (this.timer) return;
    const renewMs = this.o.renewMs ?? 10_000;
    const pauses = new AskPauses(renewMs);
    const loop = async () => {
      this.timer = null;
      const all = this.d.registry.all();
      const [auto, asked] = [all.some((e) => e.policy === "auto"), all.some((e) => e.asked)];
      const ours = (auto || asked) && !this.locked();
      if (ours && asked) await settleAsked(this.d, pauses);
      if (ours && auto) {
        try {
          // A tick after a long gap is the wake: the answer says what Cloud did meanwhile.
          await this.tick("awake");
          this.failingSince = 0;
        } catch (e) {
          this.failingSince ||= Date.now();
          this.d.log?.(`presence: ${(e as Error).message}`);
          // Cloud will take working chats over when the lease lapses: stop them here first.
          if (Date.now() - this.failingSince > (this.o.selfStopMs ?? 35_000)) await this.stopLocal();
        }
      }
      this.timer = setTimeout(loop, renewMs);
      (this.timer as { unref?: () => void }).unref?.();
    };
    this.timer = setTimeout(loop, 0);
  }

  private async stopLocal() {
    for (const e of this.d.registry.all()) {
      if (e.policy !== "auto" || e.place !== "local" || !e.local) continue;
      const chat = await this.d.local.get(e.local).catch(() => undefined);
      if (chat?.working) await this.d.local.stop(e.local, { interrupt: true }).catch(() => {});
    }
  }

  stop() {
    if (this.timer) clearTimeout(this.timer);
    this.timer = null;
    const p = this.o.lockPath;
    try {
      if (p && Number(readFileSync(p, "utf8")) === process.pid) rmSync(p, { force: true });
    } catch {}
  }
}

/** Where the registry and the loop's lock live, beside the chat-to-thread map. */
export function movePaths(statePath: string) {
  const dir = dirname(statePath);
  return { registry: join(dir, "moves.json"), lock: join(dir, "auto.lock") };
}
