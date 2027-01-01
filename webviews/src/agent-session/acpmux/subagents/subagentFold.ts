import { AgentProgressStore } from "./agentProgressSource";
import type { AcpmuxBackgroundReaction, AcpmuxRow } from "../model";
import { textFromContent } from "../toolActivity";
import {
  markPullRequestActivityVersion,
  markPullRequestCommandVersion,
  markTranscriptSummaryVersion,
} from "../summary/transcriptPullRequests";
import { ChildRowView, type ChildEntry } from "./childRows";
import {
  mergeSubagentReplies,
  SUBAGENTS,
  unwrapTruncatedJsonString,
  type Subagent,
  type SubagentStopReason,
} from "./subagent";
import { hiddenCall, isPlumbingName, showsNothing } from "../hiddenTools";
import { toolForName } from "../toolNames";
import { applyRetry, applyRetryStep } from "./retryState";
import { applyResume } from "./resumeState";
import { mergeWorkflowAgents, workflowPhases } from "./workflowAgents";
import {
  type AgentRun,
  agentRun,
  agentRunOf,
  backgroundOutputPath,
  harnessFamily,
  harnessLabel,
  promptTitle,
  runModel,
  runReply,
} from "./agentRuns";

export { SUBAGENTS, type Subagent, type SubagentStopReason } from "./subagent";

/// A call titled only by its shell tool's name ("Bash", "shell").
const isBareShellTitle = (title: string): boolean => /^\S+$/.test(title.trim()) && toolForName(title) === "shell";

/// A subagent stopped while awaiting background work of its own: Claude Code said so when its task
/// ended (acpmux's interim cause, direct.ts `attachReaction`) and no final report has come. It
/// still counts as live: the tray lists it and "Subagent finished" waits for the report (Leo,
/// 2026-11-03, on the tray's lines: "Tray only, richer").
export function awaitsOwnWork(agent: Pick<Subagent, "state" | "reaction">): boolean {
  return agent.reaction?.interim === true && (agent.state === "running" || agent.state === "completed");
}

/// Subagent stops the pane knows, kept across the fold's rebuilds (direct.ts): those this pane
/// asked to stop, and each stopped one's reason once known. After a page reload only acpmux's
/// records remain (a Send now's `queue_order`).
export type SubagentStops = { requested: Set<string>; reasons: Map<string, SubagentStopReason> };
export const subagentStops = (): SubagentStops => ({ requested: new Set(), reasons: new Map() });

/// `kind`: the record's kind as acpmux logged it; a `.replay` suffix marks history a resumed
/// harness replayed, timed by the replay, not the subagent.
export type Event = { seq: number; at: number; msg?: any; kind?: string };
type Step = { event: Event; update: any };
/// Most `acpmux run --parent` calls waiting at once for their sub-session's start.
const PENDING_CHILDREN = 16;
/// Newest calls that start no run, remembered by `noteNotRun`.
const NOT_RUNS_KEPT = 4096;
type Group = { id: string; at: number; version: number; ids: string[]; seq?: number };
type ChildIdentity = { name?: string; prompt?: string };
type PendingParent = {
  run: AgentRun;
  command: string;
  first: Step;
  last?: Step;
  identity: ChildIdentity;
  ambiguous: boolean;
};
type ViewRevisions = { activity: symbol; command: symbol; summary: object };

function keyField(v: unknown): string {
  if (v === undefined) return "u";
  if (v === null) return "n";
  if (typeof v === "string") return `s${v.length}:${v}`;
  if (typeof v === "boolean") return v ? "t" : "f";
  if (typeof v === "number") return Number.isFinite(v) ? `#${v}` : "n";
  const raw = JSON.stringify(v);
  return raw === undefined ? "u" : `j${raw.length}:${raw}`;
}
function toolSummaryKey(u: NonNullable<ChildEntry["update"]>): string {
  return `${keyField(u.title)},${keyField(u.name)},${keyField(u.description ?? u.rawInput?.description)},${keyField(u.command ?? u.rawInput?.command)},${keyField(u.inputSummary)},${keyField(u.kind)},${keyField(u.status)},${keyField(u.exitCode)},${keyField(u.startedAt)},${keyField(u.background ?? u.rawInput?.run_in_background)},${keyField(u.rawInput)}`;
}
/// Folds a session's subagent records out of its transcript into group rows where each started.
function pruneOwnerCalls(set: Set<string>, ids: ReadonlySet<string>): void {
  if (set.size === 0) return;
  for (const key of set) {
    const sep = key.indexOf("\u0000");
    if (sep >= 0 && ids.has(key.slice(0, sep))) set.delete(key);
  }
}

export class SubagentFold {
  readonly progressSource = new AgentProgressStore();
  private readonly agents = new Map<string, Subagent>();
  /// The event that first introduced each agent, kept for a late top-level promotion.
  private readonly startedSeq = new Map<string, number>();
  /// Replay can show a child's spawn before its sender's. Keep the record to move the child under
  /// that sender later.
  private readonly pending = new Map<string, Map<string, Event>>();
  /// Native session ids that are the owning chat, not subagents. Codex collaboration metadata names
  /// the issuing thread; keeping this across replay stops an echoed root update becoming its child.
  private readonly rootThreads = new Set<string>();
  private readonly groupOf = new Map<string, Group>();
  private readonly spawnCalls = new Set<string>();
  /// The subagent each spawning call started, by call id.
  private readonly spawnedBy = new Map<string, string>();
  /// Codex `wait` and `closeAgent` calls between subagents, by call id: a later update of the same
  /// call may lack `_meta` and must draw no row either.
  private readonly collabCalls = new Set<string>();
  private readonly changed = new Set<Group>();
  private open: Group | undefined;
  /// Each subagent's own updates and spawn points, in order: its view.
  private readonly own = new Map<string, ChildEntry[]>();
  private readonly viewRevisions = new Map<string, ViewRevisions>();
  private readonly settledViews = new Map<string, { state: string; name: string }>();
  private readonly viewTools = new Map<string, Map<string, boolean>>();
  private readonly viewToolSummaries = new Map<string, Map<string, string>>();
  private readonly pendingReplySummaries = new Set<string>();
  /// Latest assistant message id per child, so a steer's new stream settles the prior reply.
  private readonly replyMessageIds = new Map<string, string>();
  /// Each subagent's incremental source fold and drawn rows, while its version holds.
  private readonly drawn = new Map<string, { version: number; view: ChildRowView; rows: AcpmuxRow[] }>();
  private readonly versions = new Map<string, number>();
  /// Subagents spawned since the current turn started; its stop ends them.
  private turn = new Set<string>();
  /// What stops the running turn, when known (direct.ts `turnStopCause`): a stop ending its
  /// foreground subagents is theirs too.
  cause: SubagentStopReason | undefined;
  /// The chat's own agent session (harness thread, the summary's `agentSessionId`), when known;
  /// never one of its subagents (``isChat``). If learned after records that made it one were folded,
  /// the pane refolds (direct.ts ``learnChatThread``).
  chat: string | undefined;
  /// The acpmux session this folds (direct.ts sets it). A Claude subagent streams under
  /// `<session>/<its Agent call>` (acpmux claude_stdio/subagent_route.rs), the id acpmux tags its
  /// lines with (``ownerOf``).
  session: string | undefined;
  /// Every id a record named as subagent, parent or owner (``names``).
  private readonly named = new Set<string>();
  /// The chat's harness (`claude`, `codex`, a profile like `claude-sr2`), when known: a shell call
  /// starting an agent of its own family stays a command.
  harness: string | undefined;
  /// The agent each starting shell call is (``reduceRun``), by call id; and calls starting none.
  private readonly runs = new Map<string, string>();
  private readonly notRuns = new Set<string>();
  /// Notes that `call` starts no run. A cache of that answer for the newest NOT_RUNS_KEPT calls: a
  /// chat running commands for days held every call (about 2 MB at 33k, chat-100k-flat running_x1).
  /// An older call that says more is reread like an unseen one.
  private noteNotRun(call: string): void {
    this.notRuns.delete(call);
    this.notRuns.add(call);
    if (this.notRuns.size > NOT_RUNS_KEPT) this.notRuns.delete(this.notRuns.values().next().value!);
  }
  /// A background run's output file (Claude Code's "Output is being written to") and the calls
  /// reading one: such a read shows the run's reply.
  private readonly runOutputs = new Map<string, string>();
  private readonly outputReads = new Map<string, string>();
  /// A parent-session call arrived before the harness was known; once known, replay can match it to
  /// an explicit child-session record.
  deferredRun = false;
  /// `acpmux run --parent` calls whose sub-session acpmux hasn't said started (``reduceChild``):
  /// what each runs, its first and newest update. Oldest go past PENDING_CHILDREN.
  private readonly parentCalls = new Map<string, PendingParent>();
  /// Active MCP starts can overlap a parent shell call. Completed starts leave an identity
  /// tombstone, as their queued child may arrive after the call ends.
  private readonly sessionStarts = new Map<string, ChildIdentity>();
  private readonly retiredStarts: ChildIdentity[] = [];
  /// The run each sub-session is, by session id; and runs whose reply acpmux recorded.
  private readonly children = new Map<string, string>();
  private readonly recorded = new Set<string>();

  constructor(private readonly stops: SubagentStops = subagentStops()) {}

  /// Seeds the native root before a persisted event window replays, since a malformed old record
  /// can name the root a subagent; do it before the first `apply`. True when a folded record already
  /// named the root (``names``): the fold repaired its tree, and a pane that drew it refolds
  /// (direct.ts `seedRoots`).
  setRoot(id: string | undefined): boolean {
    if (typeof id !== "string" || id.length === 0 || this.rootThreads.has(id)) return false;
    this.rootThreads.add(id);
    const named = this.named.has(id);
    this.resolvePending(id, null, true);
    // A live update can precede the session summary. Remove that phantom and promote what it
    // acquired, so a later root seed repairs the in-memory tree.
    const phantom = this.agents.get(id);
    if (phantom) this.dropPhantom(id);
    // Children can name the root as parent though it never gets a row.
    let promoted: Subagent[] | undefined;
    for (const agent of this.agents.values()) {
      if (agent.parent === id) {
        if (promoted) promoted.push(agent);
        else promoted = [agent];
      }
    }
    if (promoted) {
      for (let i = 0; i < promoted.length; i += 1) this.moveAgent(promoted[i]!, null);
    }
    return named;
  }
  /// Drops subagents only records a chat let go of named (direct.ts `dropHeldRun`): their group rows
  /// left with those records, so nothing should remain to draw a row again (a turn's stop, a later
  /// batch joining) or hold memory. O(what they left) plus a walk of the per-call sets.
  forget(ids: ReadonlySet<string>): void {
    if (ids.size === 0) return;
    let singleGroup: Group | undefined;
    let touchedGroups: Set<Group> | undefined;
    for (const id of ids) {
      const group = this.groupOf.get(id);
      if (group) {
        if (touchedGroups) touchedGroups.add(group);
        else if (singleGroup === undefined) singleGroup = group;
        else if (singleGroup !== group) {
          touchedGroups = new Set<Group>([singleGroup, group]);
        }
      }
      this.agents.delete(id);
      this.progressSource.remove(id);
      this.startedSeq.delete(id);
      this.groupOf.delete(id);
      this.own.delete(id);
      this.viewRevisions.delete(id);
      this.settledViews.delete(id);
      this.viewTools.delete(id);
      this.viewToolSummaries.delete(id);
      this.replyMessageIds.delete(id);
      this.drawn.delete(id);
      this.versions.delete(id);
      this.turn.delete(id);
      this.ended.delete(id);
      this.latestCall.delete(id);
      this.called.delete(id);
    }
    if (touchedGroups) {
      for (const group of touchedGroups) this.pruneGroupIds(group, ids);
    } else if (singleGroup) {
      this.pruneGroupIds(singleGroup, ids);
    }
    if (this.spawnedBy.size > 0)
      for (const [key, agent] of this.spawnedBy) if (ids.has(agent)) this.spawnedBy.delete(key);
    if (this.runs.size > 0) for (const [key, agent] of this.runs) if (ids.has(agent)) this.runs.delete(key);
    if (this.children.size > 0) for (const [key, agent] of this.children) if (ids.has(agent)) this.children.delete(key);
    pruneOwnerCalls(this.shellCalls, ids);
    pruneOwnerCalls(this.bareShellCalls, ids);
    pruneOwnerCalls(this.calls, ids);
    pruneOwnerCalls(this.openCalls, ids);
    pruneOwnerCalls(this.hiddenCalls, ids);
  }

  private pruneGroupIds(group: Group, ids: ReadonlySet<string>): void {
    const kept: string[] = [];
    for (let i = 0; i < group.ids.length; i += 1) {
      const child = group.ids[i]!;
      if (!ids.has(child)) kept.push(child);
    }
    group.ids = kept;
    if (kept.length === 0) {
      this.changed.delete(group);
      if (this.open === group) this.open = undefined;
    }
  }

  /// Removes a root thread folded as a subagent before its identity was known.
  private dropPhantom(id: string): void {
    const groups = new Set<Group>();
    for (const group of this.groupOf.values()) groups.add(group);
    for (const group of this.changed) groups.add(group);
    if (this.open) groups.add(this.open);
    this.agents.delete(id);
    this.progressSource.remove(id);
    this.startedSeq.delete(id);
    const phantomGroup = this.groupOf.get(id);
    this.groupOf.delete(id);
    this.own.delete(id);
    this.drawn.delete(id);
    this.versions.delete(id);
    for (const group of groups) {
      if (!group.ids.includes(id)) continue;
      group.ids = group.ids.filter((child) => child !== id);
      this.changed.add(group);
    }
    if (phantomGroup) this.changed.add(phantomGroup);
    // An open batch the phantom emptied isn't reused: later workers start their own group.
    if (this.open && this.open.ids.length === 0) this.open = undefined;
    for (const parent of this.own.keys()) this.removeSpawn(parent, id);
  }
  /// Subagents whose end the harness reported (not one ``stopRunning`` guessed): a trailing progress
  /// report (Claude's last task_progress) doesn't rerun them.
  private readonly ended = new Set<string>();
  /// When each subagent was last heard from (any record or own event): where an end acpmux
  /// recovered later goes when its record has no time (``recoveredEnd``).
  private readonly heard = new Map<string, number>();
  /// Each subagent's newest tool call and all its calls: an update to an older one doesn't take
  /// its action back.
  private readonly latestCall = new Map<string, string>();
  /// Each subagent's calls with ACP kind `execute` (`agent\u0000call`): their title is the command.
  private readonly shellCalls = new Set<string>();
  /// Calls titled only by their shell tool's name (`isBareShellTitle`), by `<owner>\u0000<call>`.
  private readonly bareShellCalls = new Set<string>();
  private readonly calls = new Set<string>();
  /// Each subagent's open calls (`agent\u0000call`): any open means not quiet (``quietSince``).
  private readonly openCalls = new Set<string>();
  /// Each subagent's plumbing calls (hiddenTools.ts): they and their results set no action.
  private readonly hiddenCalls = new Set<string>();
  /// Subagents a tool call started (Claude's Agent call, awaited by its turn): only these end with
  /// a completed turn. Codex's native children outlive it.
  private readonly called = new Set<string>();

  /// Folds one session/update record; true when it belongs to subagents and draws no row.
  reduce(event: Event, update: any): boolean {
    const kind = update?.sessionUpdate;
    const call = typeof update?.toolCallId === "string" ? update.toolCallId : undefined;
    const sessionStart = startsSession(update);
    if (call && (sessionStart || this.sessionStarts.has(call))) {
      if (kind === "tool_call" || (kind === "tool_call_update" && !isTerminal(update.status))) {
        if (sessionStart) this.sessionStarts.set(call, sessionStart);
        const identity = this.sessionStarts.get(call);
        if (identity) this.markAmbiguous(identity);
      } else if (isTerminal(update.status)) {
        const identity = this.sessionStarts.get(call) ?? sessionStart;
        this.sessionStarts.delete(call);
        if (identity) this.retire(identity);
      }
    }
    const mux = event.msg?.params?._meta?.acpmux;
    const events: any[] = Array.isArray(mux?.subagents) ? mux.subagents : [];
    // Codex puts collaboration on the update itself; the event-level fallback covers older records
    // that lifted `_meta` beside `update`.
    const collaboration = update?._meta?.codex?.collaboration ?? event.msg?.params?._meta?.codex?.collaboration;
    const reporter = typeof collaboration?.senderThreadId === "string" ? collaboration.senderThreadId : undefined;
    // Only a spawnAgent's sender is parent of the threads it lists (Rust's codex_legacy); `wait` or
    // `closeAgent` names whoever waits, not a worker's parent.
    const sender = collaboration?.tool === "spawnAgent" ? reporter : undefined;
    const tag = typeof mux?.subagent === "string" ? mux.subagent : this.ownerOf(event.msg?.params?.sessionId);
    if (tag !== undefined) this.named.add(tag);
    // Met first via progress: its spawn predates this fold, so not this turn's.
    const spawn = update?.sessionUpdate !== "subagent_progress";
    // Met first via progress or end: its start predates this fold.
    const unseenStart = kind === "subagent_progress" || kind === "subagent_state_update";
    // Resumed-harness replay (a Codex thread's old agents): spawn time is the replay's.
    const replayed = typeof event.kind === "string" && event.kind.endsWith(".replay");
    const recoveryMark = event.msg?._acpmuxRecovery === true;
    // Antigravity's `invoke_subagent` always launches a background child conversation that outlives
    // its parent turn. Stamp `background: true` here as well so already-logged sessions (written
    // before acpmux marked every non-failed `invoke_subagent` as background) never flip live
    // children to "finished" when the parent turn completes or replays on reload.
    const antigravityInvoke = update?.name === "invoke_subagent";
    for (const change of events) {
      if (typeof change?.id !== "string" || this.rootThreads.has(change.id)) continue;
      const rootRepair =
        typeof change.parent === "string" &&
        this.rootThreads.has(change.parent) &&
        (reporter === undefined || this.rootThreads.has(reporter));
      const normalized =
        sender === undefined
          ? rootRepair
            ? { ...change, parent: null, __rootRepair: true }
            : change
          : {
              ...change,
              parent: this.parentFor(sender, change.parent, change.id, event),
              ...(rootRepair ? { __rootRepair: true } : {}),
            };
      const authoritative =
        sender !== undefined &&
        (this.rootThreads.has(sender) || (this.agents.has(sender) && this.canParent(change.id, sender)));
      let applied = normalized;
      if (antigravityInvoke && change.state !== "failed" && applied.background !== true) {
        applied = { ...applied, background: true };
      }
      // A record from a daemon's own restart recovery (acpmux `RECOVERY_MARK`) is an end after the
      // fact like `recovered`, even if an older acpmux wrote none (retry settle,
      // `settle_subagent_retries`; cmux#52916).
      if (recoveryMark && change.state !== "running") {
        applied = { ...applied, __recovered: true };
      }
      this.apply(applied, event, spawn, authoritative, unseenStart, replayed);
    }
    // An update tagged with the chat's own session is the chat's (``isChat``).
    const owner = tag !== undefined && !this.isChat(tag) ? this.agents.get(tag) : undefined;
    // A subagent's own `acpmux run --parent` never becomes a chat call, but its child reaches the
    // chat's log too and competes for the parent's child records, like a start_session.
    if (tag !== undefined && !this.isChat(tag) && call) this.reduceNestedRun(`${tag}\u0000${call}`, update);
    // A tail page can start after the child's spawn. Its ownership tag keeps its work out of the
    // parent transcript; retain it for its own view without a lifecycle row. Later metadata supplies
    // identity.
    if (tag !== undefined && !this.isChat(tag) && !owner) {
      // Its open calls count once its identity arrives (``noteActivity``).
      if (call && (kind === "tool_call" || kind === "tool_call_update")) this.noteCall(tag, call, kind, update.status);
      const spawnCall = call !== undefined && this.spawnCalls.has(call);
      if (kind !== "subagent_spawned" && kind !== "subagent_state_update" && !spawnCall)
        this.record(tag, { event, update });
      return true;
    }
    if (owner) {
      // Its action is its newest call: a later update of an older call keeps it.
      const call = typeof update?.toolCallId === "string" ? update.toolCallId : undefined;
      // Plumbing (Claude Code's ToolSearch, hiddenTools.ts) is never its action or result.
      const hidden = call !== undefined && hiddenCall(this.hiddenCalls, `${owner.id}\u0000${call}`, update);
      // A nested subagent's Agent call says its agentId and worktree too.
      if (call && this.spawnCalls.has(call)) this.readSpawnCall(call, update);
      // A call met first via its update (harness sends no tool_call) is new too.
      const tool = !hidden && (update?.sessionUpdate === "tool_call" || update?.sessionUpdate === "tool_call_update");
      if (tool && call && (update.sessionUpdate === "tool_call" || !this.calls.has(`${owner.id}\u0000${call}`))) {
        this.calls.add(`${owner.id}\u0000${call}`);
        this.latestCall.set(owner.id, call);
      }
      const newest = call === undefined || (this.latestCall.get(owner.id) ?? call) === call;
      const key = call === undefined ? undefined : `${owner.id}\u0000${call}`;
      // A call titled only by its shell tool ("Bash", announced before input) is its command, whether
      // in that title or a later update with no title.
      const title = update?.title ? String(update.title) : undefined;
      if (tool && key && title !== undefined) {
        if (isBareShellTitle(title)) this.bareShellCalls.add(key);
        else this.bareShellCalls.delete(key);
      }
      const command = update?.rawInput?.command;
      const typed =
        typeof command === "string" &&
        command.trim() !== "" &&
        (title !== undefined ? isBareShellTitle(title) : key !== undefined && this.bareShellCalls.has(key));
      if (tool && newest && (title !== undefined || typed)) {
        owner.action = typed ? command : title!;
        // A shell call's title is its command (ACP kind `execute`); the tray says it in words. An update
        // without kind keeps its own call's, never another's.
        if (key && typeof update.kind === "string") {
          if (update.kind === "execute") this.shellCalls.add(key);
          else this.shellCalls.delete(key);
        }
        const shell =
          typed ||
          update.kind === "execute" ||
          (update.kind === undefined && key !== undefined && this.shellCalls.has(key));
        if (shell) owner.actionShell = true;
        else delete owner.actionShell;
        if (typeof update.kind === "string") owner.actionKind = update.kind;
        else if (title !== undefined) delete owner.actionKind;
      }
      const kind = update?.sessionUpdate;
      // The Agent call that spawned it is the parent's, not its step.
      const spawnCall = typeof update?.toolCallId === "string" && this.spawnCalls.has(update.toolCallId);
      if (kind !== "subagent_spawned" && kind !== "subagent_state_update" && !spawnCall)
        this.record(owner.id, { event, update });
      if (tool && call) this.noteCall(owner.id, call, update.sessionUpdate, update.status);
      this.noteActivity(owner, event.at);
      this.touch(owner);
      return true;
    }
    if (kind === "subagent_spawned" || kind === "subagent_state_update" || kind === "subagent_progress") return true;
    if (this.reduceRun(event, update)) return true;
    if (call && this.spawnCalls.has(call)) {
      this.readSpawnCall(call, update);
      return true;
    }
    // Codex bookkeeping between subagents (`wait`, `closeAgent`): the group row already shows who
    // works, so these draw no row.
    if (call && this.collabCalls.has(call)) return true;
    const collab = update?._meta?.codex?.collaboration?.tool;
    if (this.agents.size > 0 && (collab === "wait" || collab === "closeAgent")) {
      if (call) this.collabCalls.add(call);
      return true;
    }
    // Antigravity `send_message` updates the target subagent (waking it) while still rendering its
    // own message row in the transcript via MessageCard.
    const isAntigravitySend =
      update?.name === "send_message" ||
      (typeof update?.title === "string" && /^(?:run\s+)?send_message$/i.test(update.title.trim()));
    if (isAntigravitySend && (!call || !this.spawnCalls.has(call))) return false;
    return events.length > 0;
  }

  /// Puts the chat's reaction on the subagent `call` started (its Agent call or a shell call
  /// running one). Returns whether there is one.
  react(call: string, reaction: AcpmuxBackgroundReaction): boolean {
    const agent = this.agents.get(call) ?? this.agents.get(this.spawnedBy.get(call) ?? this.runs.get(call) ?? "");
    if (!agent) return false;
    agent.reaction = reaction;
    this.touch(agent);
    return true;
  }

  /// Whether shell call `call` started an agent, drawn as that agent, not the call.
  isRun(call: string): boolean {
    return this.runs.has(call);
  }

  /// Whether `call` spawned a subagent acpmux named (record `toolCallId`): Claude Code's Agent call.
  isSpawnCall(call: string): boolean {
    return this.spawnCalls.has(call);
  }

  /// A call becomes a session card only after `reduceChild` gets its explicit child-session record.
  /// Parsing a command only finds a possible parent call; ordinary Bash stays a tool.
  private reduceRun(event: Event, update: any): boolean {
    const kind = update?.sessionUpdate;
    const call = typeof update?.toolCallId === "string" ? update.toolCallId : undefined;
    if (!call) return false;
    const known = this.runs.get(call);
    if (kind === "background_task_update") {
      const agent = known ? this.agents.get(known) : undefined;
      // An ended `--parent` call still awaiting its child's start starts none.
      if (!agent && isTerminal(update.state)) {
        this.retire(this.parentCalls.get(call)?.identity);
        this.parentCalls.delete(call);
        this.noteNotRun(call);
      }
      if (!agent) return false;
      const state = update.state;
      // Every terminal state ends it (timeout failed, stopped cancelled): none leaves its card running.
      const timedOut = String(state).startsWith("time");
      const failed = state === "failed" || timedOut || (Number.isInteger(update.exitCode) && update.exitCode !== 0);
      const cancelled = state === "stopped" || state === "cancelled";
      if (isTerminal(state)) this.endRun(agent, failed ? "failed" : cancelled ? "cancelled" : "completed", event.at);
      return true;
    }
    if (kind !== "tool_call" && kind !== "tool_call_update") return false;
    // Only a call naming its input or already known to read run output: no scan per streamed update.
    const reads = this.outputReads.has(call) || (this.runOutputs.size > 0 && update?.rawInput);
    if (reads) this.readOutput(call, update);
    if (known) {
      this.updateRun(this.agents.get(known)!, event, update);
      return true;
    }
    if (this.notRuns.has(call)) return false;
    const pending = this.parentCalls.get(call);
    if (pending) {
      // Drawn as the call until acpmux says the sub-session started. One that ended (not backgrounded)
      // started none, or its start already came.
      pending.last = { event, update };
      const ended = isTerminal(update.status);
      if (ended && !(update.status === "completed" && backgroundOutputPath(outputOf(update)))) {
        this.retire(pending.identity);
        this.parentCalls.delete(call);
        this.noteNotRun(call);
      }
      return false;
    }
    const command = update?.rawInput?.command;
    // A call whose command has not come yet may still be one.
    if (typeof command !== "string" && !Array.isArray(command)) return false;
    const run = typeof command === "string" ? agentRun(command) : agentRunOf(command.map(String));
    const line = typeof command === "string" ? command : command.join(" ");
    // A chat sub-session (acpmux #25019): its records name its harness even if the command doesn't,
    // and only this chat's children reach its log.
    if (run?.parent !== undefined && this.harness) {
      // Child names are daemon-unique and prompts can repeat; neither distinguishes concurrent shell
      // starts, even after a call ends or fails.
      const identity = runIdentity(run);
      let ambiguous = false;
      for (const pending of this.parentCalls.values()) {
        if (identitiesOverlap(identity, pending.identity)) {
          ambiguous = true;
          pending.ambiguous = true;
        }
      }
      if (!ambiguous) {
        for (const start of this.sessionStarts.values()) {
          if (identitiesOverlap(identity, start)) {
            ambiguous = true;
            break;
          }
        }
      }
      if (!ambiguous) {
        for (let i = 0; i < this.retiredStarts.length; i += 1) {
          if (identitiesOverlap(identity, this.retiredStarts[i]!)) {
            ambiguous = true;
            break;
          }
        }
      }
      this.parentCalls.set(call, { run, command: line, first: { event, update }, identity, ambiguous });
      for (const old of this.parentCalls.keys()) {
        if (this.parentCalls.size <= PENDING_CHILDREN) break;
        this.retire(this.parentCalls.get(old)?.identity);
        this.parentCalls.delete(old);
        this.noteNotRun(old);
      }
      return false;
    }
    if (run?.parent !== undefined && !this.harness) this.deferredRun = true;
    this.noteNotRun(call);
    return false;
  }

  /// The agent shell call `call` started, from its first update.
  private startRun(call: string, { event, update }: Step, run: AgentRun, command: string): Subagent {
    const description = text(update.rawInput.description);
    const model = runModel(run);
    const label = run.harness ? harnessLabel(run.harness) : undefined;
    const agent: Subagent = {
      id: `run:${call}`,
      parent: null,
      // Never "acpmux": the starting tool names nothing (Leo, 2026-11-27, on an "acpmux" chip in the
      // composer hat). Else the session's name, else empty, which lines read as the localized
      // "Subagent" (subsessions.ts `subagentDisplayName`).
      name: promptTitle(run.prompt) ?? description ?? label ?? run.session ?? "",
      ...(description && { task: description }),
      ...((label || model) && { kind: label && model ? `${label} · ${model}` : (label || model)! }),
      state: "running",
      startedAt: event.at,
      command,
      ...(run.harness && { harness: run.harness }),
      ...(model && { model }),
      ...(run.effort && { effort: run.effort }),
      ...(run.session && { session: run.session }),
      ...(run.host && { host: run.host }),
      ...(update.rawInput.run_in_background === true && { background: true }),
    };
    this.runs.set(call, agent.id);
    this.agents.set(agent.id, agent);
    this.startedSeq.set(agent.id, event.seq);
    this.named.add(agent.id);
    this.turn.add(agent.id);
    // A foreground run ends with its call; the turn's end ends one whose end never came.
    if (!agent.background) this.called.add(agent.id);
    // Its own card where it started, never batched with Claude's subagents.
    const group: Group = { id: `${SUBAGENTS}-${event.seq}`, at: event.at, version: 0, ids: [agent.id], seq: event.seq };
    this.groupOf.set(agent.id, group);
    this.open = undefined;
    this.updateRun(agent, event, update);
    return agent;
  }

  /// A `subsession` record on the chat's log (acpmux #25019, `hub/subsession_results.rs`). A child
  /// of another family started by the chat's `acpmux run --parent` call is that call's run, with
  /// acpmux's harness, model and effort; each `turn_ended` gives state and reply. A `start_session`
  /// child already has its card (SubsessionCallCard.tsx). Returns the call whose row the run replaces.
  /// A `subagent_retry` record (retryState.ts ``applyRetryStep``): whether acpmux gave up.
  reduceRetryStep(record: any): void {
    const agent = typeof record?.subagentId === "string" ? this.agents.get(record.subagentId) : undefined;
    if (agent && applyRetryStep(agent, record)) this.touch(agent);
  }

  reduceChild(event: Event, record: any): string | undefined {
    const child = text(record?.childSessionId);
    if (!child) return undefined;
    if (record.event === "started") return this.startChild(record, child);
    const agent = record.event === "turn_ended" ? this.agents.get(this.children.get(child) ?? "") : undefined;
    if (!agent) return undefined;
    // Each turn repeats the child's model and effort. Keep the old value if omitted; an explicit
    // null is acpmux's deletion signal.
    for (const key of ["model", "effort"] as const) {
      if (!Object.prototype.hasOwnProperty.call(record, key)) continue;
      if (record[key] === null) delete agent[key];
      else if (typeof record[key] === "string") agent[key] = record[key];
    }
    // Each turn's end says it all: a silent turn has no reply, not the last one's.
    const said = text(record.result?.reply) ?? text(record.result?.error);
    if (said) {
      agent.result = said;
      agent.lastMessage = said;
    } else {
      delete agent.result;
      delete agent.lastMessage;
    }
    this.recorded.add(agent.id);
    agent.state = record.state === "done" ? "completed" : record.state === "cancelled" ? "cancelled" : "failed";
    agent.endedAt = event.at;
    this.ended.add(agent.id);
    this.forgetOutput(agent.id);
    this.touch(agent);
    return undefined;
  }

  private startChild(record: any, child: string): string | undefined {
    if (this.children.has(child)) return undefined;
    // The call that named it (`-n`) or asked what it was asked: never a guess, as a concurrent
    // start_session child has the same parent. A call naming neither (prompt in a file) stays its
    // command.
    const name = daemonShortName(record.shortName);
    const asked = promptKey(record.prompt);
    // The daemon allocates `base-2`, `base-3`, ... when a short name is taken. If a start requested
    // that base, the suffix has no provenance here: never promote a shell call whose requested name
    // equals the renamed child. An explicit `-n fix-2` with no competing `fix` is its own name.
    if (name && this.mayBeRenamed(name)) return undefined;
    const identity = { name, prompt: asked };
    if (this.retiredStarts.some((start) => identitiesOverlap(start, identity))) return undefined;
    let call: string | undefined;
    let pending: PendingParent | undefined;
    for (const [candidateCall, candidatePending] of this.parentCalls) {
      if (name !== undefined && candidatePending.identity.name === name) {
        call = candidateCall;
        pending = candidatePending;
        break;
      }
      if (
        call === undefined &&
        !candidatePending.identity.name &&
        asked !== undefined &&
        candidatePending.identity.prompt === asked
      ) {
        call = candidateCall;
        pending = candidatePending;
      }
    }
    if (call === undefined || !pending || pending.ambiguous) return undefined;
    this.parentCalls.delete(call);
    const harness = text(record.harness);
    if (!harness || !this.harness || harnessFamily(harness) === harnessFamily(this.harness)) {
      this.noteNotRun(call);
      return undefined;
    }
    const model = text(record.model);
    const effort = text(record.effort);
    const prompt = pending.run.prompt ?? text(record.prompt);
    // Identity comes only from the session record, including absent metadata; CLI flags describe a
    // requested run and cannot fill protocol gaps.
    const run: AgentRun = {
      harness,
      ...(model && { model }),
      ...(effort && { effort }),
      ...(prompt && { prompt }),
      ...(name && { session: name }),
      ...(text(record.host) && { host: text(record.host) }),
    };
    const agent = this.startRun(call, pending.first, run, pending.command);
    agent.child = child;
    const startedBy = text(record.startedBy);
    if (startedBy) agent.startedBySession = startedBy;
    if (!promptTitle(prompt)) agent.name = text(record.title) ?? agent.name;
    this.children.set(child, agent.id);
    if (pending.last) this.updateRun(agent, pending.last.event, pending.last.update);
    return call;
  }

  /// A subagent's shell call (`key`: tag and call id). While it runs, an `acpmux run --parent` it
  /// made is a competing start; once it ends, its identity is a tombstone, as its child may still arrive.
  private reduceNestedRun(key: string, update: any): void {
    const kind = update?.sessionUpdate;
    if (kind !== "tool_call" && kind !== "tool_call_update") return;
    if (!this.sessionStarts.has(key)) {
      const command = update?.rawInput?.command;
      if (typeof command !== "string" && !Array.isArray(command)) return;
      const run = typeof command === "string" ? agentRun(command) : agentRunOf(command.map(String));
      if (run?.parent === undefined) return;
      this.sessionStarts.set(key, runIdentity(run));
    }
    const identity = this.sessionStarts.get(key)!;
    if (isTerminal(update.status)) {
      this.sessionStarts.delete(key);
      this.retire(identity);
    } else this.markAmbiguous(identity);
  }

  private markAmbiguous(identity: ChildIdentity): void {
    for (const pending of this.parentCalls.values())
      if (identitiesOverlap(identity, pending.identity)) pending.ambiguous = true;
  }

  /// `name` ends in `-N` and a pending, running or retired start requested it without that suffix.
  private mayBeRenamed(name: string): boolean {
    let end = name.length;
    while (end > 0) {
      const code = name.charCodeAt(end - 1);
      if (code < 48 || code > 57) break;
      end -= 1;
    }
    if (end === name.length || end <= 1 || name.charCodeAt(end - 1) !== 45) return false;
    const base = name.slice(0, end - 1);
    for (const pending of this.parentCalls.values()) if (pending.identity.name === base) return true;
    for (const start of this.sessionStarts.values()) if (start.name === base) return true;
    for (let i = 0; i < this.retiredStarts.length; i += 1) if (this.retiredStarts[i]!.name === base) return true;
    return false;
  }

  private retire(identity: ChildIdentity | undefined): void {
    // A start with neither name nor prompt (`--prompt-file`) has nothing to compare; kept, it would
    // overlap every later start.
    if (!identity || (!identity.name && !identity.prompt)) return;
    if (this.retiredStarts.some((start) => sameIdentity(start, identity))) return;
    this.retiredStarts.push(identity);
  }

  private updateRun(agent: Subagent, event: Event, update: any): void {
    this.record(agent.id, { event, update });
    const status = update?.status;
    if (agent.state === "running" && (status === "completed" || status === "failed")) {
      const output = outputOf(update);
      const file = status === "completed" ? backgroundOutputPath(output) : undefined;
      // Moved to the background (by the call, or by Claude Code mid-run): it runs on.
      if (file || (status === "completed" && agent.background)) {
        agent.background = true;
        if (file) this.runOutputs.set(file, agent.id);
      } else {
        const reply = runReply(output);
        // What acpmux recorded is its reply, not what the shell printed.
        if (reply && !this.recorded.has(agent.id)) {
          agent.result = reply;
          agent.lastMessage = reply;
        }
        this.endRun(agent, status === "failed" ? "failed" : "completed", event.at);
        return;
      }
    }
    this.touch(agent);
  }

  private endRun(agent: Subagent, state: string, at: number): void {
    if (agent.state !== "running") return;
    agent.state = state;
    agent.endedAt = at;
    this.ended.add(agent.id);
    // Its file was read while it ran; a read after its end repeats that reply and is drawn.
    if (agent.result) this.forgetOutput(agent.id);
    this.touch(agent);
  }

  private forgetOutput(id: string): void {
    for (const [file, owner] of this.runOutputs) if (owner === id) this.runOutputs.delete(file);
  }

  /// A call reading a background run's output file (Read, `cat`, `tail`): once it returns, what it
  /// read is the run's reply.
  private readOutput(call: string, update: any): void {
    let id = this.outputReads.get(call);
    if (!id) {
      const input = update?.rawInput;
      const path = text(input?.file_path) ?? text(input?.path);
      const command = typeof input?.command === "string" ? input.command : undefined;
      for (const [file, agent] of this.runOutputs)
        if (path === file || command?.includes(file)) {
          id = agent;
          this.outputReads.set(call, agent);
        }
    }
    const agent = id ? this.agents.get(id) : undefined;
    if (!agent || update?.status !== "completed") return;
    this.outputReads.delete(call);
    const reply = runReply(withoutLineNumbers(outputOf(update)));
    if (reply && reply !== agent.result && !this.recorded.has(agent.id)) {
      agent.result = reply;
      agent.lastMessage = reply;
      this.touch(agent);
    }
    // Read once the run ended, its file says nothing more.
    if (agent.state !== "running") this.forgetOutput(agent.id);
  }

  private parentFor(sender: string, recordedParent: unknown, child: string, event: Event): string | null {
    if (this.rootThreads.has(sender)) return null;
    if (this.agents.has(sender)) return this.canParent(child, sender) ? sender : null;
    if (!this.pending.has(sender)) this.pending.set(sender, new Map());
    this.pending.get(sender)!.set(child, event);
    const recorded =
      typeof recordedParent === "string" && !this.rootThreads.has(recordedParent) ? recordedParent : undefined;
    return recorded !== undefined && this.canParent(child, recorded) ? recorded : null;
  }

  /// Whether putting `child` under `parent` would close a lineage cycle.
  private canParent(child: string, parent: string): boolean {
    if (child === parent) return false;
    let at: string | undefined = parent;
    for (let i = 0; i <= this.agents.size; i += 1) {
      if (at === child) return false;
      at = this.agents.get(at)?.parent ?? undefined;
      if (at === undefined) return true;
    }
    return false;
  }

  private forgetPending(child: string): void {
    for (const [sender, pending] of this.pending) {
      pending.delete(child);
      if (pending.size === 0) this.pending.delete(sender);
    }
  }

  private resolvePending(sender: string, parent: string | null, authoritative = false): void {
    const pending = this.pending.get(sender);
    if (!pending) return;
    this.pending.delete(sender);
    for (const [child, event] of pending) {
      const agent = this.agents.get(child);
      if (agent) {
        if (authoritative) this.forgetPending(child);
        this.moveAgent(agent, parent, event);
      }
    }
  }

  private removeSpawn(parent: string, child: string): void {
    const entries = this.own.get(parent);
    if (!entries) return;
    const kept = entries.filter((entry) => entry.spawned !== child);
    if (kept.length === entries.length) return;
    this.own.set(parent, kept);
    // ChildRowView consumes an append-only log; removing an entry resets its cursor and groups.
    this.drawn.delete(parent);
    this.bumpViewRevision(parent);
    this.bump(parent);
  }

  private moveAgent(agent: Subagent, parent: string | null, event?: Event): void {
    if (agent.parent === parent || (parent !== null && (!event || !this.canParent(agent.id, parent)))) return;
    if (agent.parent !== null) this.removeSpawn(agent.parent, agent.id);
    const previous = this.groupOf.get(agent.id);
    if (previous) {
      previous.ids = previous.ids.filter((child) => child !== agent.id);
      previous.version += 1;
      this.changed.add(previous);
      this.groupOf.delete(agent.id);
    }
    agent.parent = parent;
    if (parent === null) {
      const group: Group = {
        id: `${SUBAGENTS}-root-${agent.id}`,
        at: agent.startedAt,
        version: 0,
        ids: [agent.id],
        seq: this.startedSeq.get(agent.id),
      };
      this.groupOf.set(agent.id, group);
      this.changed.add(group);
    } else if (event) this.record(parent, { event, spawned: agent.id });
    this.bump(agent.id);
  }

  /// A turn starts: its stop ends the subagents spawned from here on.
  startTurn(): void {
    this.turn = new Set();
  }

  /// Ends running subagents that nothing will end (``subagentsLeft``): the turn's foreground ones at
  /// its stop, or all when the agent process went away. One that reports `running` again runs again.
  /// Returns whether any changed.
  stopRunning(left: SubagentsLeft, at: number): boolean {
    let changed = false;
    for (const agent of this.agents.values()) {
      if (agent.state !== "running") continue;
      // An `acpmux run --parent` child is its own acpmux session on its own harness: this chat's
      // harness going away, or the daemon losing this chat's turn (a restart, which continues the
      // child in its own session), ends none of it, and its own `turn_ended` says when it ends
      // (``reduceChild``). Marked lost, it read "stopped" in the hat while it ran on (cmux#85070).
      if (agent.child && left.state === "disconnected") continue;
      if (left.turn && (!this.turn.has(agent.id) || agent.background)) continue;
      if (left.state === "completed" && !this.called.has(agent.id)) continue;
      agent.state = left.state;
      agent.endedAt = at;
      // A run's output file says nothing more once it ended.
      if (agent.command) this.forgetOutput(agent.id);
      this.settleReason(agent);
      this.touch(agent);
      changed = true;
    }
    return changed;
  }

  /// Ends the current batch: the next spawned subagent starts a new group.
  closeBatch(): void {
    this.open = undefined;
  }

  /// The group rows that changed since the last call.
  takeRows(): AcpmuxRow[] {
    if (this.changed.size === 0) return [];
    const rows: AcpmuxRow[] = [];
    for (const group of this.changed) {
      const subagents: Subagent[] = [];
      for (let i = 0; i < group.ids.length; i += 1) subagents.push({ ...this.agents.get(group.ids[i]!)! });
      rows.push({
        id: group.id,
        version: group.version,
        at: group.at,
        ...(group.seq !== undefined ? { seq: group.seq } : {}),
        kind: SUBAGENTS,
        subagents,
      });
    }
    this.changed.clear();
    return rows;
  }

  /// Every subagent seen, nested ones included.
  all(): Subagent[] {
    const out: Subagent[] = [];
    for (const agent of this.agents.values()) out.push(agent);
    return out;
  }

  /// Subagent ids `event` names, for a rebuild's cut (direct.ts `rebuild`): `_meta.acpmux` tag and
  /// progress list (ids, parents), child sessions under the chat's (`ownerOf`) and acpmux child
  /// sessions. Over-naming is fine: it only moves a cut back.
  static namedIn(event: Event, update: any, chat: string | undefined, add: (id: string) => void): void {
    const params = event.msg?.params;
    const mux = params?._meta?.acpmux;
    if (typeof mux?.subagent === "string") add(mux.subagent);
    if (Array.isArray(mux?.subagents))
      for (const change of mux.subagents) {
        if (typeof change?.id === "string") add(change.id);
        if (typeof change?.parent === "string") add(change.parent);
      }
    const session = params?.sessionId;
    if (typeof session === "string" && chat && session.startsWith(`${chat}/`)) add(session);
    if (typeof event.msg?.childSessionId === "string") add(event.msg.childSessionId);
  }

  /// Whether `id` is the chat's own thread, not a subagent (``isChat``).
  isChatThread(id: string): boolean {
    return this.isChat(id);
  }

  /// Each subagent's own view (text, thoughts, tool calls, spawned subagents as group rows) for the
  /// child view. Unchanged views keep their rows.
  views(): Record<string, AcpmuxRow[]> {
    const views: Record<string, AcpmuxRow[]> = {};
    for (const [id, entries] of this.own) {
      const version = this.versions.get(id) ?? 0;
      let drawn = this.drawn.get(id);
      if (drawn?.version !== version) {
        const view = drawn?.view ?? new ChildRowView(id);
        drawn = { version, view, rows: view.update(entries, this.agents, version) };
        this.drawn.set(id, drawn);
      }
      // Publish revisions from the first chunk, avoiding the unversioned O(rows) fallback.
      const revisions = this.viewRevisions.get(id) ?? {
        activity: Symbol(),
        command: Symbol(),
        summary: {},
      };
      this.viewRevisions.set(id, revisions);
      markPullRequestActivityVersion(drawn.rows, revisions.activity);
      markPullRequestCommandVersion(drawn.rows, revisions.command);
      markTranscriptSummaryVersion(drawn.rows, revisions.summary);
      views[id] = drawn.rows;
    }
    // Same record while every view is the same array, so an unchanged snapshot compares equal by
    // identity (HOT PATH AUDIT area F, row W1).
    const kept = this.publishedViews;
    if (kept && this.publishedViewsCount === this.own.size) {
      let same = true;
      for (const id in views) {
        if (Object.hasOwn(views, id) && kept[id] !== views[id]) {
          same = false;
          break;
        }
      }
      if (same) return kept;
    }
    this.publishedViews = views;
    this.publishedViewsCount = this.own.size;
    return views;
  }

  private publishedViews: Record<string, AcpmuxRow[]> | undefined;
  private publishedViewsCount = 0;

  private record(id: string, entry: ChildEntry): void {
    const entries = this.own.get(id) ?? [];
    entries.push(entry);
    this.own.set(id, entries);
    const update = entry.update;
    const state = this.agents.get(id)?.state;
    const active = state === undefined || state === "running";
    let streaming =
      active && (update?.sessionUpdate === "agent_message_chunk" || update?.sessionUpdate === "agent_thought_chunk");
    let replySettled = false;
    const messageId = typeof update?.messageId === "string" ? update.messageId : undefined;
    const messageChanged =
      update?.sessionUpdate === "agent_message_chunk" &&
      !!messageId &&
      this.replyMessageIds.has(id) &&
      this.replyMessageIds.get(id) !== messageId;
    if (messageChanged && textFromContent(update?.content)) {
      this.pendingReplySummaries.delete(id);
      this.bumpViewRevision(id);
    }
    if (streaming && textFromContent(update?.content)) {
      if (update?.sessionUpdate === "agent_message_chunk") {
        this.pendingReplySummaries.add(id);
        if (messageId) this.replyMessageIds.set(id, messageId);
      }
      // The first thought can settle a reply; later thought deltas keep its summary cached.
      if (update?.sessionUpdate === "agent_thought_chunk" && this.pendingReplySummaries.delete(id)) streaming = false;
    }
    if (update?.sessionUpdate === "tool_call" || update?.sessionUpdate === "tool_call_update") {
      const call = String(update.toolCallId ?? `tool-${entry.event.seq}`);
      // ToolSearch is hidden from the child view, so it cannot settle the visible reply; keep the
      // marker until a rendered tool or thought follows.
      const hidden = hiddenCall(this.hiddenCalls, `${id}\u0000${call}`, update);
      const tools = this.viewTools.get(id) ?? new Map<string, boolean>();
      const summaries = this.viewToolSummaries.get(id) ?? new Map<string, string>();
      const summaryKey = toolSummaryKey(update);
      const metadataChanged = summaries.has(call) && summaries.get(call) !== summaryKey;
      summaries.set(call, summaryKey);
      this.viewToolSummaries.set(id, summaries);
      // A page opened after a ToolSearch started has only its title-less result; a result with no
      // renderable content is hidden too, matching direct transcript folding.
      const unknownHiddenResult =
        update?.sessionUpdate === "tool_call_update" && !tools.has(call) && (!update.title || showsNothing(update));
      replySettled = !hidden && !unknownHiddenResult && this.pendingReplySummaries.delete(id);
      if (hidden || unknownHiddenResult) {
        this.bump(id);
        return;
      }
      const settled =
        update.status === undefined ? tools.get(call) : update.status === "completed" || update.status === "failed";
      // New tools and every update of a settled tool change the summary, even without a status. A
      // running-tool update after the reply settled must keep the settled state so the revision publishes.
      streaming = tools.has(call) && !settled && !replySettled;
      tools.set(call, settled ?? false);
      this.viewTools.set(id, tools);
      if (metadataChanged) this.bumpViewRevision(id);
    }
    if (replySettled) streaming = false;
    if (!streaming) this.bumpViewRevision(id);
    this.bump(id);
  }

  private bumpViewRevision(id: string): void {
    this.viewRevisions.set(id, { activity: Symbol(), command: Symbol(), summary: {} });
  }

  private settleView(agent: Subagent): boolean {
    const previous = this.settledViews.get(agent.id);
    if (previous?.state === agent.state && previous.name === agent.name) return false;
    this.settledViews.set(agent.id, { state: agent.state, name: agent.name });
    const last = this.own.get(agent.id)?.at(-1);
    // Completion can precede the final reply chunk; keep that completed tail before a resume
    // streams new chunks.
    if (last && previous && previous.state !== "running" && agent.state === "running") last.settled = true;
    if (agent.state !== "running") {
      this.pendingReplySummaries.delete(agent.id);
      this.replyMessageIds.delete(agent.id);
    }
    this.bumpViewRevision(agent.id);
    this.bump(agent.id);
    return true;
  }

  private bump(id: string): void {
    this.versions.set(id, (this.versions.get(id) ?? 0) + 1);
  }

  /// Whether `id` is the chat's own session. A Codex child reports its parent thread's state under
  /// its own session, which acpmux once recorded as a spawn: the chat became its own subagent and
  /// every later subagent nested under it (Leo's staircase, 2026-10-22). Old records still say so,
  /// so the fold reads them by lineage.
  /// The subagent an untagged update streams under, from its `sessionId`: a known subagent's id, or
  /// the chat's session plus a subagent part (`<session>/<Agent call>`). A hub that just adopted its
  /// host lost its subagent tree until the next progress event, so lines between came untagged.
  /// Folded as the chat's own, a background subagent's call drew as a "Running grep …" row that never
  /// ended (Leo, 2026-11-01: "why does it say you're still running grep"). Its own view and the
  /// running tray show it instead.
  private ownerOf(sessionId: unknown): string | undefined {
    if (typeof sessionId !== "string" || sessionId.length === 0 || this.isChat(sessionId)) return undefined;
    if (this.agents.has(sessionId)) return sessionId;
    const session = this.session;
    return session && sessionId.length > session.length + 1 && sessionId.startsWith(`${session}/`)
      ? sessionId
      : undefined;
  }

  private isChat(id: string): boolean {
    return id === this.chat || this.rootThreads.has(id);
  }

  /// Whether a folded record named `id` as a subagent, parent or update owner.
  names(id: string): boolean {
    return this.named.has(id);
  }

  private apply(
    change: any,
    event: Event,
    spawn = true,
    authoritative = false,
    unseenStart = false,
    replayed = false,
  ): void {
    if (typeof change?.id !== "string") return;
    this.named.add(change.id);
    if (typeof change.parent === "string") this.named.add(change.parent);
    if (this.isChat(change.id)) return;
    // An end acpmux wrote after the fact (a daemon rebuilding the chat, a harness gone, a long
    // silence: acpmux `subagents::expiry`) is history, not news. One for a subagent this fold never
    // met ends a run older than what it read: it draws nothing, neither a new group nor a line in
    // the turn the person is reading (Leo, 2026-11-22, on 20+ "Subagent disconnected" lines after a
    // restart: "and more nonsense somehow happened here").
    const recovered = recoveredEnd(change);
    if (recovered && !this.agents.has(change.id)) return;
    // An end naming nothing, for a subagent whose spawn this fold never read: a retry's bookkeeping
    // entry with only id and state. Drawn, it was a 0s "Subagent Failed" line with no reason
    // (cmux#52916). Its spawn's page draws it with its name once loaded.
    if (unseenStart && !this.agents.has(change.id) && endsNamingNothing(change)) return;
    if (!recovered) this.heard.set(change.id, Math.max(event.at, this.heard.get(change.id) ?? 0));
    if (authoritative || change.__rootRepair) this.forgetPending(change.id);
    if (typeof change.toolCallId === "string") {
      this.spawnCalls.add(change.toolCallId);
      this.spawnedBy.set(change.toolCallId, change.id);
    }
    let agent = this.agents.get(change.id);
    if (!agent) {
      const parent =
        typeof change.parent === "string" && !this.isChat(change.parent) && this.canParent(change.id, change.parent)
          ? change.parent
          : null;
      // Named by name or task; if first met through progress, by its prompt's first line; by id only
      // when nothing else names it.
      const name = text(change.name) ?? text(change.task) ?? promptTitle(text(change.prompt)) ?? change.id;
      const start = startOf(change, event, unseenStart || replayed, replayed);
      agent = {
        id: change.id,
        parent,
        name,
        task: text(change.task),
        kind: text(change.kind),
        prompt: text(change.prompt),
        state: "running",
        startedAt: start ?? event.at,
        ...(unseenStart && { startUnseen: true as const }),
        // Only a live spawn's own record is its start; history and a timeless later record say none.
        ...(start === undefined && (unseenStart || replayed) && { startUnknown: true as const }),
      };
      this.agents.set(agent.id, agent);
      this.noteActivity(agent, event.at);
      this.startedSeq.set(agent.id, event.seq);
      if (spawn) this.turn.add(agent.id);
      if (typeof change.toolCallId === "string") this.called.add(agent.id);
      if (parent === null) {
        this.open ??= { id: `${SUBAGENTS}-${event.seq}`, at: event.at, version: 0, ids: [], seq: event.seq };
        this.open.ids.push(agent.id);
        this.groupOf.set(agent.id, this.open);
      } else this.record(parent, { event, spawned: agent.id });
      this.resolvePending(agent.id, agent.id);
    } else {
      if (authoritative || change.__rootRepair) this.moveAgent(agent, change.parent, event);
      // A subagent first seen nameless (history paged in after its spawn) takes its task once a
      // record carries one.
      agent.name =
        text(change.name) ??
        (agent.name === agent.id ? (text(change.task) ?? promptTitle(text(change.prompt))) : undefined) ??
        agent.name;
      agent.task = text(change.task) ?? agent.task;
      agent.kind = text(change.kind) ?? agent.kind;
      agent.prompt = text(change.prompt) ?? agent.prompt;
      // A start from a later record (acpmux stamps it, or estimates it from `elapsedMs`) replaces one
      // this fold only guessed.
      if (agent.startUnknown) {
        const start = startOf(change, event, true, replayed);
        if (start !== undefined) {
          agent.startedAt = start;
          delete agent.startUnknown;
        }
      }
    }
    // Claude's progress names its last tool when it has no summary: plumbing is never what it does.
    const action = text(change.action);
    if (action && !isPlumbingName(action)) {
      agent.action = action;
      delete agent.actionShell;
      const actionKind = text(change.actionKind);
      if (actionKind) agent.actionKind = actionKind;
      else delete agent.actionKind;
    }
    // The agentId a SendMessage names it by, from acpmux's progress, so a "Sent to" row names it
    // when the Agent call's result is on an unloaded page.
    agent.agentId ??= text(change.agentId);
    const before = [agent.tokens, agent.toolUses];
    agent.tokens = count(change.tokens) ?? agent.tokens;
    agent.toolUses = count(change.toolUses) ?? agent.toolUses;
    // New tokens or tool uses are work; a progress report repeating them is not. A recovered end is
    // not work done when written.
    if (!recovered && (spawn || agent.tokens !== before[0] || agent.toolUses !== before[1]))
      this.noteActivity(agent, event.at);
    // Optional fields may be removed explicitly when a resumed harness stops reporting them: omitted
    // fields stay unchanged, but `null` must not leave stale values.
    for (const key of ["model", "effort", "permissionMode", "lastMessage"] as const) {
      if (!Object.prototype.hasOwnProperty.call(change, key)) continue;
      if (change[key] === null) delete agent[key];
      else {
        const value = text(change[key]);
        if (value !== undefined) agent[key] = key === "lastMessage" ? unwrapTruncatedJsonString(value) : value;
      }
    }
    const replies = mergeSubagentReplies(agent.replies, change.parentMessages, event.at);
    if (replies) agent.replies = replies;
    // A completed subagent's whole last reply (for its report card); never overwrites `reduceChild`.
    const said = text(change.result);
    if (said && change.state === "completed" && !this.recorded.has(agent.id))
      agent.result = unwrapTruncatedJsonString(said);
    // A resumed run's reply is a new one: the last run's result is not it.
    else if (change.state === "running" && !this.recorded.has(agent.id)) delete agent.result;
    if (change.background === true) agent.background = true;
    const done = count(change.agents?.done);
    const started = count(change.agents?.started);
    if (done !== undefined && started !== undefined) {
      const failed = count(change.agents?.failed);
      const queued = count(change.agents?.queued);
      agent.agents = { done, started, ...(failed ? { failed } : {}), ...(queued ? { queued } : {}) };
    }
    agent.runId = text(change.runId) ?? agent.runId;
    agent.scriptPath = text(change.scriptPath) ?? agent.scriptPath;
    if (change.args !== undefined && change.args !== null) agent.args = change.args;
    agent.phases = workflowPhases(change.phases) ?? agent.phases;
    agent.workflowAgents = mergeWorkflowAgents(
      agent.workflowAgents,
      change.workflowAgents,
      change.workflowAgentsFull === true,
    );
    if (!spawn) agent.progressVersion = event.seq;
    if (change.reason === "paused") agent.paused = true;
    applyRetry(agent, change);
    applyResume(agent, change);
    // A recovered end only ends a run still read as running; one that ended live keeps its harness's end.
    let state = recovered && agent.state !== "running" ? undefined : text(change.state);
    // A recovered end of a run whose end already reached the chat (task notification, `reaction`)
    // finishes or fails as that said, whatever older acpmux wrote ("disconnected").
    if (recovered && state === "disconnected" && agent.reaction && !agent.reaction.interim)
      state = agent.reaction.weight === "failure" ? "failed" : "completed";
    // A harness-reported end holds against a trailing progress report; a spawn or state update
    // saying it runs again still overrides.
    if (state && state !== "running" && spawn) this.ended.add(agent.id);
    else if (state === "running" && spawn) this.ended.delete(agent.id);
    if (state && state !== agent.state && !(state === "running" && !spawn && this.ended.has(agent.id))) {
      agent.state = state;
      agent.endedAt =
        state === "running"
          ? undefined
          : recovered
            ? this.recoveredAt(agent, change)
            : (count(change.endedAt) ?? event.at);
      this.settleReason(agent);
    }
    // A subagent that runs again, or finished, gave nothing up.
    if (agent.state === "running" || agent.state === "completed") delete agent.retriedOut;
    this.touch(agent);
  }

  /// Records why a just-stopped subagent stopped (``stopReasonOf``), or forgets the reason of one
  /// that runs again.
  private settleReason(agent: Subagent): void {
    // The turn's stop is a reason only for subagents that turn started and its stop ends.
    const cause = this.turn.has(agent.id) ? this.cause : undefined;
    const reason = stopReasonOf(agent, this.stops, cause);
    if (reason) {
      agent.stopReason = reason;
      this.stops.reasons.set(agent.id, reason);
    } else {
      delete agent.stopReason;
      // One that runs again starts a new life: an old stop's reason is not its next one's.
      if (agent.state === "running") this.stops.reasons.delete(agent.id);
    }
    if (agent.state !== "running") this.stops.requested.delete(agent.id);
  }

  /// Redraws the group row a subagent is listed in, or its parent's view.
  /// What a spawning call (Claude Code's Agent call) says of its subagent: from input, whether it
  /// runs in its own worktree and the folder given; from result, the agentId and worktree used.
  private readSpawnCall(call: string, update: any): void {
    const id = this.spawnedBy.get(call);
    const agent = id ? this.agents.get(id) : undefined;
    if (!agent) return;
    let changed = false;
    const input = update?.rawInput ?? update?.args;
    if (input && typeof input === "object") {
      const workspace = text(input.Workspace ?? input.workspace)?.toLowerCase();
      if ((input.isolation === "worktree" || workspace === "branch" || workspace === "share") && !agent.isolated) {
        agent.isolated = true;
        changed = true;
      }
      const cwd = text(input.cwd);
      if (cwd?.startsWith("/") && agent.cwd !== cwd) {
        agent.cwd = cwd;
        changed = true;
      }
      // The model the call asked for (Claude's Agent `model` or Antigravity `Model`: alias or
      // release); none or `inherit` runs on the chat's (SubagentForkChips.tsx).
      const spawnModel = text(input.model ?? input.Model);
      if (spawnModel && spawnModel.toLowerCase() !== "inherit" && agent.spawnModel !== spawnModel) {
        agent.spawnModel = spawnModel;
        changed = true;
      }
    }
    for (const part of Array.isArray(update?.content) ? update.content : []) {
      const said = part?.content?.text;
      if (typeof said !== "string") continue;
      const found = agent.agentId ? undefined : (agentIdIn(said) ?? conversationIdIn(said));
      if (found) {
        agent.agentId = found;
        changed = true;
      }
      const worktree = worktreeIn(said);
      if (worktree && (worktree.path !== agent.worktree?.path || worktree.branch !== agent.worktree?.branch)) {
        agent.worktree = worktree;
        changed = true;
      }
    }
    if (!agent.agentId && update?.rawOutput !== undefined) {
      const raw = update.rawOutput;
      const fromRaw =
        typeof raw === "string"
          ? (agentIdIn(raw) ?? conversationIdIn(raw))
          : text(raw?.conversationId ?? raw?.conversation_id);
      if (fromRaw) {
        agent.agentId = fromRaw;
        changed = true;
      }
    }
    if (changed) this.touch(agent);
  }

  /// Call `call` of subagent `id` opened or, at a terminal status, closed. An update without a
  /// status leaves a call as it was, unless it is the call's start.
  private noteCall(id: string, call: string, kind: unknown, status: unknown): void {
    const key = `${id}\u0000${call}`;
    if (isTerminal(status)) this.openCalls.delete(key);
    else if (kind === "tool_call" || status !== undefined) this.openCalls.add(key);
  }

  /// When a recovered end says `agent` ended: acpmux's recorded time (task notification, else last
  /// own event), else when this fold last heard of it; never the record's write time. Its start moves
  /// back to acpmux's, when earlier.
  private recoveredAt(agent: Subagent, change: any): number {
    const started = count(change.startedAt);
    if (started !== undefined && started > 0 && started < agent.startedAt) agent.startedAt = started;
    const at = count(change.endedAt) || this.heard.get(agent.id) || agent.startedAt;
    return Math.max(at, agent.startedAt);
  }

  /// `agent` did something at `at`: quiet from then, unless one of its calls is open.
  private noteActivity(agent: Subagent, at: number): void {
    this.heard.set(agent.id, Math.max(at, this.heard.get(agent.id) ?? 0));
    const prefix = `${agent.id}\u0000`;
    let open = false;
    for (const key of this.openCalls)
      if (key.startsWith(prefix)) {
        open = true;
        break;
      }
    if (open) delete agent.quietSince;
    else agent.quietSince = Math.max(at, agent.quietSince ?? 0);
  }

  private touch(agent: Subagent): void {
    this.progressSource.updateAgent(agent);
    const summaryChanged = this.settleView(agent);
    if (agent.parent !== null) {
      if (summaryChanged) this.bumpParentViews(agent.parent);
      else this.bump(agent.parent);
    }
    const group = this.groupOf.get(agent.id);
    if (!group) return;
    group.version += 1;
    this.changed.add(group);
  }

  private bumpParentViews(id: string): void {
    // Historical records can make two agents each other's parent (an echoed root): walk once.
    const seen = new Set<string>();
    for (let at: string | null | undefined = id; typeof at === "string" && !seen.has(at);) {
      seen.add(at);
      this.bumpViewRevision(at);
      this.bump(at);
      at = this.agents.get(at)?.parent;
    }
  }
}

const AGENT_ID_AFTER_Y = /\s*([A-Za-z0-9_-]+)/y;
const AGENT_ID_RE = /\bagentId:\s*([A-Za-z0-9_-]+)/g;
const CONVERSATION_ID_AFTER_Y = /"?\s*:\s*"?([A-Za-z0-9_-]+)/y;
const CONVERSATION_ID_RE = /"?conversationId"?\s*:\s*"?([A-Za-z0-9_-]+)"?/g;
const WORKTREE_PATH_RE = /^worktreePath:[ \t]*(\/[^\r\n]*?)[ \t]*$/m;
const WORKTREE_BRANCH_RE = /^worktreeBranch:[ \t]*(\S+)/m;

function isWordChar(code: number): boolean {
  return (code >= 48 && code <= 57) || (code >= 65 && code <= 90) || (code >= 97 && code <= 122) || code === 95;
}

/// The agentId a Claude Code Agent call's result names (`agentId: a39e817af38ddf5e7 (…)`): the
/// last, as Claude appends it after the report, which may itself say `agentId:`.
export function agentIdIn(text: string): string | undefined {
  const first = text.indexOf("agentId:");
  if (first < 0) return undefined;
  const last = text.lastIndexOf("agentId:");
  if (first === last) {
    if (first > 0 && isWordChar(text.charCodeAt(first - 1))) return undefined;
    AGENT_ID_AFTER_Y.lastIndex = first + 8;
    return AGENT_ID_AFTER_Y.exec(text)?.[1];
  }
  AGENT_ID_RE.lastIndex = first;
  let found: string | undefined;
  for (let match = AGENT_ID_RE.exec(text); match !== null; match = AGENT_ID_RE.exec(text)) {
    found = match[1];
  }
  return found;
}

/// The child conversationId an Antigravity `invoke_subagent` result names (`"conversationId": "..."`
/// or `conversationId: ...`), so `AgentNamesContext` and `AgentOpenContext` map a `send_message`
/// recipient UUID back to the subagent's role and view even when daemon metadata omitted `agentId`.
export function conversationIdIn(text: string): string | undefined {
  const first = text.indexOf("conversationId");
  if (first < 0) return undefined;
  const last = text.lastIndexOf("conversationId");
  if (first === last) {
    CONVERSATION_ID_AFTER_Y.lastIndex = last + 14;
    return CONVERSATION_ID_AFTER_Y.exec(text)?.[1];
  }
  CONVERSATION_ID_RE.lastIndex = first > 0 && text.charCodeAt(first - 1) === 34 ? first - 1 : first;
  let found: string | undefined;
  for (let match = CONVERSATION_ID_RE.exec(text); match !== null; match = CONVERSATION_ID_RE.exec(text)) {
    found = match[1];
  }
  return found;
}

/// The worktree a Claude Code Agent call's result reports for a subagent that ran in one and
/// changed something (`worktreePath: …` and `worktreeBranch: …`, a line each), or undefined.
export function worktreeIn(text: string): { path: string; branch?: string } | undefined {
  if (!text.includes("worktreePath:")) return undefined;
  // The rest of the line: a worktree path may hold a space.
  const path = WORKTREE_PATH_RE.exec(text)?.[1];
  if (!path) return undefined;
  const branch = text.includes("worktreeBranch:") ? WORKTREE_BRANCH_RE.exec(text)?.[1] : undefined;
  return branch ? { path, branch } : { path };
}

/// Which running subagents nothing will end, and how they read: `turn` only the current turn's
/// foreground ones, else all.
export type SubagentsLeft = { state: "completed" | "cancelled" | "disconnected"; turn: boolean };

/// Whom acpmux's record `kind` leaves running with no one to end them: a stopped turn's foreground
/// subagents (`cancelled`; background ones keep running), a completed turn's foreground ones whose
/// end never came (`completed`; they read running for good, Leo's Session Info counted 5 running
/// with about 3 live), a turn the daemon lost (`outcome_unknown`), or, when the agent process went
/// away or restarted (exit, stop, reopen, resume, new or ended host), every one, as acpmux's
/// process table reads them (hub/processes.rs).
export function subagentsLeft(kind: string, msg: any): SubagentsLeft | undefined {
  if (kind === "turn_result" && msg?.detail === "outcome_unknown") return { state: "disconnected", turn: true };
  if (kind === "turn_result" && msg?.status === "cancelled") return { state: "cancelled", turn: true };
  if (kind === "turn_result" && msg?.status === "completed") return { state: "completed", turn: true };
  return HARNESS_GONE.has(kind) ? { state: "disconnected", turn: false } : undefined;
}
/// Why `agent` stopped, when the pane knows; only `cancelled` has a reason. One this pane asked to
/// stop was stopped by the person; a foreground one its own turn started, stopped while the pane's
/// Stop or a Send now (`cause`, given only for those) ended that turn, stopped for that (background
/// ones outlive the turn's stop); else the reason recorded before a rebuild. Anything else (Claude's
/// TaskStop, another client's cancel, a Codex interrupt) has none rather than a guess.
export function stopReasonOf(
  agent: Pick<Subagent, "id" | "state" | "background">,
  stops: SubagentStops,
  cause: SubagentStopReason | undefined,
): SubagentStopReason | undefined {
  if (agent.state !== "cancelled") return undefined;
  if (stops.requested.has(agent.id)) return "user";
  if (cause && !agent.background) return cause;
  return stops.reasons.get(agent.id);
}

/// A tool call's output: its content's text (Claude Code), else its raw output's.
function outputOf(update: any): string | undefined {
  const parts = Array.isArray(update?.content) ? update.content : [];
  const said = parts
    .map((part: any) =>
      typeof part?.content?.text === "string" ? part.content.text : typeof part?.text === "string" ? part.text : "",
    )
    .join("");
  if (said) return said;
  const raw = update?.rawOutput;
  if (typeof raw === "string") return raw;
  return typeof raw?.output === "string" ? raw.output : typeof raw?.stdout === "string" ? raw.stdout : undefined;
}

/// A file Claude Code's Read returned, minus the line numbers before each line.
function withoutLineNumbers(output: string | undefined): string | undefined {
  if (!output) return output;
  const lines = output.split("\n");
  const numbered = /^\s*\d+(?:\t|→)/;
  return lines.every((line) => !line.trim() || numbered.test(line))
    ? lines.map((line) => line.replace(numbered, "")).join("\n")
    : output;
}

const HARNESS_GONE = new Set(["exited", "stopped", "reopened", "resumed", "host_started", "host_ended"]);

/// A prompt's start as acpmux's `started` record quotes it (masked, whitespace as was), for
/// matching a call's own prompt.
function promptKey(prompt: unknown): string | undefined {
  const start = typeof prompt === "string" ? prompt.replace(/\s+/g, " ").trim().slice(0, 60) : "";
  return start || undefined;
}

/// Both MCP servers expose start_session; Claude names the tool, Codex nests its arguments. An
/// unknown server's same-named tool is conservatively a possible competing start.
function startsSession(update: any): ChildIdentity | undefined {
  const named = [update?._meta?.claude?.tool, update?.title, update?.rawInput?.tool].some(
    (name) => typeof name === "string" && /(?:^|[_.])start_session(?: call)?$/.test(name),
  );
  if (!named) return undefined;
  const input = update?.rawInput;
  const args = input && typeof input.arguments === "object" && input.arguments !== null ? input.arguments : input;
  return {
    ...(daemonShortName(args?.name) && { name: daemonShortName(args.name) }),
    ...(promptKey(args?.prompt) && { prompt: promptKey(args.prompt) }),
  };
}

function runIdentity(run: AgentRun): ChildIdentity {
  return {
    ...(daemonShortName(run.session) && { name: daemonShortName(run.session) }),
    ...(promptKey(run.prompt) && { prompt: promptKey(run.prompt) }),
  };
}

/// A child record with no call id pairs safely only when no other candidate could produce the same
/// name or prompt. Distinct explicit names are deterministic even with one prompt; an absent name
/// keeps prompt matching conservative.
function identitiesOverlap(a: ChildIdentity, b: ChildIdentity): boolean {
  if (a.name && b.name) return nameFamily(a.name) === nameFamily(b.name);
  if (a.prompt && b.prompt) return a.prompt === b.prompt;
  return true;
}

const NAME_FAMILY_SUFFIX_RE = /(?:-\d+)+$/;
const SHORT_NAME_WORD_RE = /[\p{Letter}\p{Number}]+/gu;

function codePointCount(value: string): number {
  let count = 0;
  for (let i = 0; i < value.length; i += 1) {
    const code = value.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff && i + 1 < value.length) {
      const next = value.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) i += 1;
    }
    count += 1;
  }
  return count;
}

function sliceCodePoints(value: string, max: number): string {
  let count = 0;
  let i = 0;
  while (i < value.length && count < max) {
    const code = value.charCodeAt(i);
    i += 1;
    if (code >= 0xd800 && code <= 0xdbff && i < value.length) {
      const next = value.charCodeAt(i);
      if (next >= 0xdc00 && next <= 0xdfff) i += 1;
    }
    count += 1;
  }
  return value.slice(0, i);
}

/// `claim_name` reserves the base then appends `-2`, `-3`, ...; without call provenance compare the
/// whole rename family. alpha and beta stay independent; alpha, alpha-2 and alpha-2-2 cannot pair.
function nameFamily(name: string): string {
  return name.replace(NAME_FAMILY_SUFFIX_RE, "");
}

/// Mirrors acpmux `short_name_of`: Unicode words, lowercased, dash-joined, capped at forty
/// characters. Match the daemon's spelling before family matching; raw text (`Alpha`,
/// `review/router`) is not protocol identity.
function daemonShortName(value: unknown): string | undefined {
  const source = text(value);
  if (!source) return undefined;
  let out = "";
  let outPoints = 0;
  SHORT_NAME_WORD_RE.lastIndex = 0;
  try {
    let match: RegExpExecArray | null;
    while ((match = SHORT_NAME_WORD_RE.exec(source)) !== null) {
      const lower = match[0].toLowerCase();
      const lowerPoints = codePointCount(lower);
      const nextPoints = out ? outPoints + 1 + lowerPoints : lowerPoints;
      if (nextPoints > 40) {
        if (!out) out = sliceCodePoints(lower, 40);
        break;
      }
      out = out ? `${out}-${lower}` : lower;
      outPoints = nextPoints;
    }
  } finally {
    SHORT_NAME_WORD_RE.lastIndex = 0;
  }
  return out || "task";
}

function sameIdentity(a: ChildIdentity, b: ChildIdentity): boolean {
  return a.name === b.name && a.prompt === b.prompt;
}

const TERMINAL_STATUSES = new Set(["completed", "failed", "stopped", "cancelled", "timed_out", "timed-out", "timeout"]);

function isTerminal(status: unknown): boolean {
  return TERMINAL_STATUSES.has(typeof status === "string" ? status : String(status));
}

/// When a subagent started: acpmux's `startedAt` if present; else, for one first seen via progress,
/// that record's time less `elapsedMs`; else, for a live spawn, the record's time. Undefined when
/// nothing says (`guess` false). A replayed record's `startedAt` within a second of it is the
/// replay's clock (acpmux stamps replayed spawns with the record's time), not the start.
function startOf(change: any, event: Event, unseenStart: boolean, replayed = false): number | undefined {
  const said = change?.startedAt;
  if (
    typeof said === "number" &&
    Number.isFinite(said) &&
    said > 0 &&
    said <= event.at &&
    !(replayed && event.at - said < REPLAY_CLOCK_MS)
  )
    return said;
  const elapsed = change?.elapsedMs;
  if (unseenStart && typeof elapsed === "number" && Number.isFinite(elapsed) && elapsed > 0 && elapsed < event.at)
    return event.at - elapsed;
  return unseenStart ? undefined : event.at;
}

/// Max gap from a replayed record for `startedAt` to count as the replay's clock.
const REPLAY_CLOCK_MS = 1_000;

/// Why acpmux ended a subagent after the fact (`subagents::expiry`): harness exit, silence past
/// the bound, or Claude Code's task list dropped it.
const RECOVERED_REASONS = new Set(["harness_exit", "aged_out", "task_gone"]);

/// Whether `change` is an end acpmux recovered after the fact, not one reported live.
const recoveredEnd = (change: any): boolean =>
  change?.recovered === true ||
  change?.__recovered === true ||
  (typeof change?.reason === "string" && RECOVERED_REASONS.has(change.reason) && change.state !== "running");

/// Whether `change` ends a subagent (any state but running) and says nothing that names it.
// acpmux's own retry bookkeeping (`retryable` set) that names neither the subagent nor its failure:
// a harness end that carries an error or a result still draws, named by its id.
const endsNamingNothing = (change: any): boolean =>
  typeof change?.state === "string" &&
  change.state !== "running" &&
  change.retryable !== undefined &&
  !text(change.error) &&
  change.result === undefined &&
  !text(change.name) &&
  !text(change.task) &&
  !text(change.prompt);

const text = (value: unknown) => (typeof value === "string" && value.trim() ? value.trim() : undefined);
const count = (value: unknown) =>
  typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : undefined;
