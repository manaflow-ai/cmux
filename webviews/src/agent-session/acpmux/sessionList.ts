// Session sidebar model: row contents and project grouping, following the acpmux TUI sidebar (crates/acpmux/src/tui/render).
import { type AutoSession, autoSessionOf, heldInCloud } from "./autoSession/autoSession";
import { type Translate, translate } from "./i18n";
import { withoutRelayLabel, withoutRelayLabelOfMessage } from "./conversation/relayEnvelope";
import { readRetry, type RetryState } from "./subagents/retryState";
import { parseSessionIcon, type HarnessIconSpec } from "../shared/harnessIcons";
import { senderSessionName } from "./senderIdentity";
import { replacedSince } from "./sessionIndex";
import { type SessionUsageStats, usageStatsOf } from "./usageStats";

/** A session as the sidebar sees it, cut from acpmux's session summary. */
export type AcpmuxSessionEntry = {
  sessionId: string;
  displayTitle?: string;
  /** Given name (acpmux `displayName`, "Mango"), shown first everywhere. */
  displayName?: string;
  /** Names before renames, oldest first (`formerNames`); "fka" lines read the last. */
  formerNames?: string[];
  /** Icon it set (`icon`), drawn instead of its harness mark (`SessionMark`). */
  icon?: HarnessIconSpec;
  title?: string;
  /** Title origin (`titleSource`): `kept` is a fork's, the name its chat showed. */
  titleSource?: string;
  name?: string;
  harness?: string;
  /** The harness's own chat id (Claude Code's session id); the device chat index lists it too. */
  agentSessionId?: string;
  status?: string;
  /** The session's current mode from the list, before its full mode options arrive. */
  currentModeId?: string;
  model?: string;
  /** Harness thinking effort, when the summary supplies it. */
  effort?: string;
  cwd?: string;
  /** acpmux's last write to the session, including warm, resume or stop of its agent. */
  updatedAt?: number;
  /** Last person or agent action in the chat (`activityAt`): lists sort and label by it, so warming, resuming or stopping an agent moves no row. */
  activityAt?: number;
  /** When acpmux made the session (`SessionSummary.createdAt`). */
  createdAt?: number;
  pendingPermissions?: number;
  unread?: boolean;
  /** Turns ended while nobody showed the chat, since a person last did (`unreadTurns`). */
  unreadTurns?: number;
  /** Log seq seen when the person left the chat (`seenSeq`): where "New since you looked" goes. */
  seenSeq?: number;
  /** Status dot acpmux decided (`SessionSummary.indicator`, cx-zlox); absent for none. */
  indicator?: SessionIndicator;
  /** Machine the session runs on ("This Mac" or a cloud machine's name), and its kind. */
  host?: string;
  /** The acpmux peer name for a remote daemon. */
  peer?: string;
  /** Where a hub-discovered peer runs (`"cloud"` for a Cloud machine, `"device"` for a person's own machine). */
  where?: "cloud" | "device";
  hostKind?: "local" | "cloud";
  branch?: string;
  /** Worktree path; set only when the session runs in a git worktree. */
  worktree?: string;
  /** Pinned by fixture flag or `pinned` tag (`_acpmux/tag`); listed under Pinned, not its project. */
  pinned?: boolean;
  /** Tagged `archived` (`_acpmux/tag`, chat menu Archive): off every list, found only by search. */
  archived?: boolean;
  /** Why acpmux settled the chat (`settled` tag, hub/auto_settle.rs). Settled implies `archived`; a plain Archive has no reason. */
  settled?: SettleReason;
  /** Chat's auto-settle override (`autoSettle` tag): `never` stops settling; absent follows settings. */
  autoSettle?: "never";
  /** Side chat: a fork tagged `side` with its chat's session, shown beside that chat, off every list. */
  side?: boolean;
  pullRequest?: SessionPullRequest;
  /** PR URLs printed by the session's `gh pr create` calls (`pullRequests`), oldest first; absent from an older acpmux. */
  pullRequestUrls?: string[];
  /** A line of the session's latest reply, for previews. */
  preview?: string;
  /** Log is in acpmux's cold archive (`coldArchive`, hub/cold_archive.rs): row draws the preview only; opening the chat restores the log. */
  coldArchive?: ColdArchive;
  /** Latest message text from acpmux's summary, when present. */
  lastMessage?: string;
  /** Fork: its source chat and that chat's event it branched after (cx-ncc.61). */
  parentId?: string;
  /** Started by another session's agent (`spawnedBy`): folds under that chat, off every list. */
  spawnedBy?: string;
  /** Sub-session: chat whose agent started it via `start_session` (`startedBy`, kept at any depth and after that chat closes). */
  startedBy?: string;
  /** Chat it reports to (tag `lane.reportsTo`, bare id on its own machine): the session that started it as a lane (leads.ts). */
  reportsTo?: string;
  /** Started by a Chief (`mux.parent` tag, `optchat-chief:<home>`), which manages it. */
  chiefChild?: true;
  /** Home of the Chief that started it (`mux.parent` tag value). */
  chiefHome?: string;
  /** A Chief's own turn session: home whose chats it starts (`mux.children`) and Chief participant id (`cmux.chief.participant`, optchat-chief acpmux.rs). */
  chiefTurn?: { home: string; participant: string };
  /** Sub-session's name among its parent's (`shortName`, "tests"). */
  shortName?: string;
  /** Current state (`lane.state`): working, waiting on the person, failed, lost or idle. */
  lane?: SessionLane;
  /** Prompts waiting behind its running turn, when any. */
  queued?: number;
  /** Parent already runs `maxRunning` sub-sessions: its first prompt waits for a slot (`waitsForSlot`), not started. */
  waitsForSlot?: true;
  /** One line of its running turn now: plan step and latest tool (`doing`). */
  doing?: string;
  /** Tool part of `doing` (`turn.activity`, latest tool call title); the tray shows a shell call's command as "Running <command>". */
  doingTool?: string;
  /** What it waits on the person for: an agent question (with first prompt) or tool permission. acpmux names it on sub-session family rows (`waitingOn`, subsession_send.rs `waiting_on`); otherwise unknown. */
  waitingOn?: SessionWaiting;
  forkSeq?: number;
  /** acpmux forks and edits through any completed turn (`forksAnyTurn`), not only the latest; unset from an older acpmux. */
  forksAnyTurn?: boolean;
  /** Turns dispatched (acpmux counts a turn as its prompt goes out), the copied ones of a fork included. */
  turnCount?: number;
  /** Nothing sent yet (no last prompt, turn, queue, or wait, none running): a New Tab chip pick starts such a session before its first prompt. */
  unsent?: boolean;
  /** Last turn completed: its harness profile runs here (signed in, routed). */
  worked?: boolean;
  /** Last turn ended stopped (`lastTurn.status` `cancelled`); acpmux can resume it (subagents/resumeState.ts ``subsessionResumeRow``). */
  stoppedAt?: number;
  /** Explicit lifecycle evidence; absent until the producer supplies a validated receipt. */
  lifecycleReceipt?: LifecycleReceipt;
  /** Folder a sub-session needs trusted before this chat's agent can start it (tag `trust.pending:<name>`, hub/trust_wait.rs); row says "Needs trust". */
  trustPending?: string;
  /** acpmux's retry of its failed turn while one waits (session/list `retry`, subagents/retryState.ts). */
  retry?: RetryState;
  /** acpmux is deciding on, starting or running a retry (`retryDeciding`): no Retry offered meanwhile. */
  retryDeciding?: true;
  /** Why its failed or lost turn failed (`lane.error`, secrets masked); a retry refused before the turn started leaves it with this. */
  laneError?: string;
  /** Spend: context, 24h tokens and cost, subagents (`usageStats`, usageStats.ts). */
  usageStats?: SessionUsageStats;
  /** Auto chat state (`autoSession`, autoSession/autoSession.ts); unset from an acpmux without Auto. */
  autoSession?: AutoSession;
};

/** Cold-archived chat's preview, as kept in `session.json` (`ColdPreview`). */
export type ColdArchive = {
  archivedAt: number;
  /** The prompts and replies its log held. */
  messages: number;
  bytesBefore: number;
  bytesAfter: number;
  /** Its last few messages, oldest first, each cut short. */
  last: { role: string; text: string; at: number }[];
};

const coldCount = (value: unknown) => (typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : 0);

/** acpmux's `coldArchive`, else undefined. */
export function coldArchive(value: unknown): ColdArchive | undefined {
  if (!value || typeof value !== "object") return undefined;
  const cold = value as Record<string, unknown>;
  const last = (Array.isArray(cold.last) ? cold.last : []).flatMap((item) => {
    const message = item as Record<string, unknown> | null;
    const body = text(message?.text);
    return body ? [{ role: text(message?.role) ?? "assistant", text: body, at: coldCount(message?.at) }] : [];
  });
  return {
    archivedAt: coldCount(cold.archivedAt),
    messages: coldCount(cold.messages),
    bytesBefore: coldCount(cold.bytesBefore),
    bytesAfter: coldCount(cold.bytesAfter),
    last,
  };
}

export type LifecycleReceipt = {
  id: string;
  sequence: number;
  state: string;
  source: string;
};

export type SessionPullRequest = {
  number: number;
  title: string;
  state: "open" | "draft" | "merged" | "closed";
  reviewReady?: boolean;
  /** Head commit's CI rollup, when the daemon reports one. */
  checks?: "passing" | "failing" | "pending";
};
const PR_STATES = new Set(["open", "draft", "merged", "closed"]);
const CHECK_STATES = new Set(["passing", "failing", "pending"]);

/** A non-empty string, else undefined. */
export const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);
/** "local" or "cloud", else undefined. */
export const hostKind = (value: unknown) => (value === "local" || value === "cloud" ? value : undefined);
/** "cloud" or "device" (hub peer location), else undefined. */
export const peerWhere = (value: unknown) => (value === "cloud" || value === "device" ? value : undefined);

/** The tag that pins a session to the top of the list. */
export const PINNED_TAG = "pinned";
/** The tag the chat menu's Archive sets. */
export const ARCHIVED_TAG = "archived";
/** Why a chat settled (hub/auto_settle.rs `SETTLED_TAG`): PRs merged or closed, idle, or manual `acpmux session settle`. */
export const SETTLED_TAG = "settled";
export const SETTLE_REASONS = ["merged", "closed", "idle", "manual"] as const;
export type SettleReason = (typeof SETTLE_REASONS)[number];
/** A chat's auto-settle override (`OVERRIDE_TAG`); only `never` matters. */
export const AUTO_SETTLE_TAG = "autoSettle";
/** Tag New side chat sets on its fork (value is the chat's session). */
export const SIDE_TAG = "side";
/** acpmux tag on the fork a side question (`/btw`) is asked in, while it lives. */
const ASIDE_TAG = "aside";

/** In the sidebar, Home and recents: neither archived nor a side chat. */
export const listed = (session: AcpmuxSessionEntry) => !session.archived && !session.side;

/** `entries` minus chats folded under another (`spawnedBy`). A child whose parent is absent (gone, archived, filtered) or that waits on the user lists itself, so no chat is hidden everywhere. */
export function withoutChildren(entries: AcpmuxSessionEntry[]): AcpmuxSessionEntry[] {
  const parents = new Set(entries.filter((entry) => !entry.spawnedBy).map((entry) => entry.sessionId));
  return entries.filter((entry) => !folded(entry, parents));
}

/** A child with a live ask stays discoverable though its dot says "working". Home inbox and sidebar share this rule; acpmux may report a pending permission or question before the indicator moves to "input". A lost host cannot answer old asks. */
export const folded = (entry: AcpmuxSessionEntry, parents: Pick<ReadonlySet<string>, "has">) => {
  const needsPerson =
    entry.indicator !== "lost" &&
    ((entry.pendingPermissions ?? 0) > 0 || entry.waitingOn !== undefined || entry.status === "waiting");
  return Boolean(
    entry.spawnedBy && parents.has(entry.spawnedBy) && sessionMark(entry, false) !== "input" && !needsPerson,
  );
};

/** Whether acpmux's tags (key-to-value object; a list in older fixtures) hold `tag`. */
function tagged(tags: unknown, tag: string): boolean {
  if (Array.isArray(tags)) return tags.includes(tag);
  return typeof tags === "object" && tags !== null && tag in tags;
}

/** Lane tag naming the session it reports to (hub/lane_reports.rs `TAG`). */
const REPORTS_TO_TAG = "lane.reportsTo";

/** String value of tag `tag` (tags are a key-to-value object), else undefined. */
function tagValue(tags: unknown, tag: string): string | undefined {
  if (typeof tags !== "object" || tags === null || Array.isArray(tags)) return undefined;
  const value = (tags as Record<string, unknown>)[tag];
  return typeof value === "string" && value ? value : undefined;
}

/** Tag a Chief puts on sessions it starts (cmux_chief::rules::PARENT_TAG): `optchat-chief` or `optchat-chief:<home id>`. */
const CHIEF_PARENT_TAG = "mux.parent";

/** Tags on a Chief's own turn session (cmux_chief::rules::CHILDREN_TAG, optchat-chief acpmux.rs CHIEF_PARTICIPANT_TAG). */
const CHIEF_CHILDREN_TAG = "mux.children";
const CHIEF_PARTICIPANT_TAG = "cmux.chief.participant";

function chiefTurn(tags: unknown): { home: string; participant: string } | undefined {
  const home = tagValue(tags, CHIEF_CHILDREN_TAG);
  const participant = tagValue(tags, CHIEF_PARTICIPANT_TAG);
  return home && participant && /^optchat-chief(?::|$)/.test(home) && /^agent_[A-Za-z0-9_-]{1,58}$/.test(participant)
    ? { home, participant }
    : undefined;
}

function chiefParent(tags: unknown): boolean {
  if (typeof tags !== "object" || tags === null || Array.isArray(tags)) return false;
  const value = (tags as Record<string, unknown>)[CHIEF_PARENT_TAG];
  return typeof value === "string" && /^optchat-chief(?::|$)/.test(value);
}

/** Tag acpmux sets on a chat while its sub-session waits for folder trust (hub/trust_wait.rs). */
const TRUST_PENDING_TAG = "trust.pending:";

/** Folder a chat's waiting sub-session needs trusted, from its tags. */
function trustPending(tags: unknown): string | undefined {
  if (typeof tags !== "object" || tags === null || Array.isArray(tags)) return undefined;
  for (const [key, value] of Object.entries(tags)) {
    if (key.startsWith(TRUST_PENDING_TAG) && typeof value === "string" && value) return value;
  }
  return undefined;
}

/** acpmux's status dots (`SessionSummary.indicator`). */
export type SessionIndicator = "input" | "working" | "failed" | "lost" | "done";
const INDICATORS: readonly string[] = ["input", "working", "failed", "lost", "done"];

/** acpmux's lane states (`SessionSummary.lane.state`). */
export type SessionLane = "working" | "input" | "failed" | "lost" | "idle";
const LANES: readonly string[] = ["working", "input", "failed", "lost", "idle"];

/** Running turn's line: latest tool, else what the turn was asked (`lane.step`). */
function doingLine(session: Record<string, any>): string | undefined {
  if (session.lane?.state !== "working") return undefined;
  return text(session.turn?.activity) ?? text(session.lane?.step);
}

/** What a session waits on the person for, answered only in the app. acpmux names each (`waitingOn`, subsession_send.rs `waiting_on`): question, tool permission, secret value, root password for one command, or MCP server to connect. */
export type SessionWaiting =
  | { on: "question"; prompt?: string }
  | { on: "permission" }
  | { on: "secret" }
  | { on: "elevation" }
  | { on: "mcpConnect" };

/** `waitingOn` while waiting on the person, with a question's first prompt (`waitingPrompt`) when given. */
export function sessionWaiting(session: Record<string, any>): SessionWaiting | undefined {
  if (session.waitingOn === "permission") return { on: "permission" };
  if (session.waitingOn === "secret") return { on: "secret" };
  if (session.waitingOn === "elevation") return { on: "elevation" };
  if (session.waitingOn === "mcp_connect") return { on: "mcpConnect" };
  if (session.waitingOn !== "question") return undefined;
  const prompt = text(session.waitingPrompt);
  return prompt ? { on: "question", prompt } : { on: "question" };
}

/** `formerNames` (oldest first), non-blank strings only; absent for none. */
export function formerNamesOf(value: unknown): string[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const names = value.filter((name): name is string => typeof name === "string" && name.trim() !== "");
  return names.length > 0 ? names : undefined;
}

/** Newest former name ("fka claude-sr2-coord-old"), unless it is the current name. */
export function formerName(entry: { formerNames?: string[]; displayTitle?: string }): string | undefined {
  const last = entry.formerNames?.at(-1);
  return last && last !== entry.displayTitle ? last : undefined;
}

/** What a row draws at its right edge, most urgent first. */
export type SessionMark = "input" | "running" | "error" | "unread" | undefined;

/** Cuts acpmux's session summary to the fields the pane uses. */
export function sessionEntry(session: Record<string, any> & { sessionId: string }): AcpmuxSessionEntry {
  const pending = Number(session.pendingPermissions ?? 0);
  const turn = chiefTurn(session.tags);
  const cold = coldArchive(session.coldArchive);
  const auto = autoSessionOf(session.autoSession);
  return {
    sessionId: session.sessionId,
    displayTitle: sessionTitle(session),
    displayName: text(session.displayName),
    formerNames: formerNamesOf(session.formerNames),
    icon: parseSessionIcon(session.icon),
    title: session.title,
    titleSource: text(session.titleSource),
    name: session.name,
    harness: session.harness,
    agentSessionId: text(session.agentSessionId),
    status: session.status,
    currentModeId: text(session.currentModeId),
    model: text(session.model),
    effort: text(session.effort),
    cwd: typeof session.cwd === "string" ? session.cwd : undefined,
    updatedAt: typeof session.updatedAt === "number" ? session.updatedAt : undefined,
    activityAt: summaryActivityAt(session),
    createdAt: typeof session.createdAt === "number" ? session.createdAt : undefined,
    pendingPermissions: Number.isFinite(pending) ? pending : 0,
    unread: session.unread === true,
    unreadTurns: count(session.unreadTurns),
    seenSeq: count(session.seenSeq),
    indicator: INDICATORS.includes(session.indicator) ? session.indicator : undefined,
    host: text(session.host),
    peer: text(session.peer),
    where: peerWhere(session.where),
    hostKind: hostKind(session.hostKind),
    branch: text(session.branch),
    worktree: text(session.worktree),
    pinned: session.pinned === true || tagged(session.tags, PINNED_TAG),
    archived: session.archived === true || tagged(session.tags, ARCHIVED_TAG),
    ...settleTags(session.tags),
    // A side question's throwaway copy (`aside`, hub/aside.rs) is never listed.
    side: session.side === true || tagged(session.tags, SIDE_TAG) || tagged(session.tags, ASIDE_TAG),
    pullRequest: pullRequest(session.pullRequest),
    pullRequestUrls: pullRequestUrls(session.pullRequests),
    // Relayed message text holds the broker's agent label (conversation/relayEnvelope.ts); previews read the message.
    preview: shown(session.preview),
    lastMessage: shown(session.lastMessage?.text) ?? shown(session.preview),
    ...(cold && { coldArchive: cold }),
    parentId: text(session.parentId),
    spawnedBy: text(session.spawnedBy),
    startedBy: text(session.startedBy),
    reportsTo: tagValue(session.tags, REPORTS_TO_TAG),
    ...(chiefParent(session.tags) && {
      chiefChild: true as const,
      chiefHome: tagValue(session.tags, CHIEF_PARENT_TAG),
    }),
    ...(turn && { chiefTurn: turn }),
    shortName: text(session.shortName),
    lane: LANES.includes(session.lane?.state) ? session.lane.state : undefined,
    queued: Number(session.queued) > 0 ? Number(session.queued) : undefined,
    ...(session.waitsForSlot === true && { waitsForSlot: true as const }),
    doing: doingLine(session),
    doingTool: session.lane?.state === "working" ? text(session.turn?.activity) : undefined,
    waitingOn: sessionWaiting(session),
    forkSeq: typeof session.forkSeq === "number" ? session.forkSeq : undefined,
    ...(typeof session.forksAnyTurn === "boolean" && { forksAnyTurn: session.forksAnyTurn }),
    turnCount: typeof session.turnCount === "number" ? session.turnCount : undefined,
    unsent:
      session.lastPrompt === null &&
      !(typeof session.turnCount === "number" && session.turnCount > 0) &&
      // A first prompt waiting in the queue, a turn, or the person is sent.
      !(Number(session.queued) > 0) &&
      !(Number(session.pendingPermissions) > 0) &&
      session.inputSince == null &&
      // Running or waiting means a first turn is under way; other states (agent gone) do not.
      session.status !== "running" &&
      session.status !== "waiting",
    worked: session.lastTurn?.status === "completed",
    ...(session.lastTurn?.status === "cancelled" && { stoppedAt: time(session.lastTurn.endedAt) ?? 0 }),
    lifecycleReceipt: lifecycleReceipt(session.lifecycleReceipt),
    trustPending: trustPending(session.tags),
    retry: readRetry(session.retry) ?? undefined,
    ...(session.retryDeciding === true && { retryDeciding: true as const }),
    laneError: text(session.lane?.error),
    usageStats: usageStatsOf(session.usageStats),
    ...(auto && { autoSession: auto }),
  };
}

/** `settled` reason and `autoSettle` override from tags. A reason counts only on an archived chat: un-settling (`_acpmux/archive` false) drops both, so a reason without the archive is stale. An unknown reason (newer acpmux) reads as `manual`. */
export function settleTags(tags: unknown): { settled?: SettleReason; autoSettle?: "never" } {
  const reason = tagValue(tags, SETTLED_TAG);
  const known = (SETTLE_REASONS as readonly string[]).includes(reason ?? "");
  const settled = reason === undefined || !tagged(tags, ARCHIVED_TAG) ? undefined : known ? reason : "manual";
  return {
    ...(settled !== undefined && { settled: settled as SettleReason }),
    ...(tagValue(tags, AUTO_SETTLE_TAG) === "never" && { autoSettle: "never" as const }),
  };
}

const count = (value: unknown) =>
  typeof value === "number" && Number.isInteger(value) && value >= 0 ? value : undefined;
const time = (value: unknown) => (typeof value === "number" && Number.isFinite(value) && value > 0 ? value : undefined);

/** Last person or agent action in a chat. `updatedAt` moves on every logged record (warming, resuming, idle-pool stop), so it counts only while a turn runs. Waiting on the person counts from when the wait began; otherwise from last turn end, else creation: never now. */
export function summaryActivityAt(session: Record<string, any>): number | undefined {
  const updated = time(session.updatedAt);
  // Waiting on the person (permission in a turn too) counts from the wait's start, so drafts or tags saved meanwhile move nothing.
  const waiting = time(session.inputSince);
  if (waiting !== undefined) return waiting;
  if (session.status === "running" || session.status === "waiting" || Number(session.pendingPermissions) > 0)
    return updated;
  // A turn never ended on a chat no longer running (disconnected, unreachable) counts from its start, so reconnect retries move nothing.
  if (session.turn && typeof session.turn === "object") return time(session.turn.startedAt) ?? updated;
  return time(session.lastTurn?.endedAt) ?? time(session.createdAt) ?? updated;
}

/** Sort/label time of an entry: its activity, or `updatedAt` for entries from older producers (gallery fixtures). */
export const activityTime = (entry: Pick<AcpmuxSessionEntry, "activityAt" | "updatedAt">) =>
  entry.activityAt ?? entry.updatedAt;

/** Reuses a direct-client entry; stays compatible with raw summary fixtures. */
export function normalizedSessionEntry(session: Record<string, any> & { sessionId: string }): AcpmuxSessionEntry {
  return typeof session.displayTitle === "string" ? (session as AcpmuxSessionEntry) : sessionEntry(session);
}

function lifecycleReceipt(value: unknown): LifecycleReceipt | undefined {
  if (typeof value !== "object" || value === null) return undefined;
  const raw = value as Record<string, unknown>;
  const sequence = raw.sequence;
  if (typeof raw.id !== "string" || !raw.id) return undefined;
  if (typeof sequence !== "number" || !Number.isSafeInteger(sequence) || sequence < 1) return undefined;
  if (typeof raw.state !== "string" || !raw.state) return undefined;
  if (typeof raw.source !== "string" || !raw.source) return undefined;
  return { id: raw.id, sequence, state: raw.state, source: raw.source };
}

function pullRequestUrls(value: unknown): string[] | undefined {
  if (!Array.isArray(value)) return undefined;
  const urls = value.filter((url): url is string => typeof url === "string" && url.startsWith("https://"));
  return urls.length ? urls : undefined;
}

function pullRequest(value: any): SessionPullRequest | undefined {
  // A PR the pane can't name or place is dropped, not guessed.
  if (!Number.isInteger(value?.number) || value.number <= 0 || !text(value.title) || !PR_STATES.has(value.state))
    return undefined;
  return {
    number: value.number,
    title: value.title,
    state: value.state,
    reviewReady: value.reviewReady === true || undefined,
    checks: CHECK_STATES.has(value.checks) ? value.checks : undefined,
  };
}

/// A raw id instead of a name: session or thread UUID ("01a18a35-b1e8-7951-ba2f-…"), Claude's `<session>/<tool call>` or bare `toolu_…` id.
export function isRawId(text: string): boolean {
  const value = text.trim();
  return (
    /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}(?:\/.*)?$/iu.test(value) || /(?:^|\/)toolu_[0-9A-Za-z]+$/u.test(value)
  );
}

/// A name that reads as an id or counter (`session_name::opaque_reason`, AgentTurnStates.swift `isOpaqueName`): Chief machine name (`optchat-sub-6b68ac4a-a26`), trailing counter (`cloud-item-14`), or hex run of 6+ with a digit (`dispatch-019a3f2e`).
/// The title reads instead (Leo 2026-11-02: "that's the agents naming them like that").
export function isOpaqueName(bare: string): boolean {
  if (bare.startsWith("optchat-")) return true;
  const parts = bare.split(/[-_.]/u).filter(Boolean);
  if (parts.length > 1 && /^\d+$/u.test(parts[parts.length - 1]!)) return true;
  return parts.some((part) => part.length >= 6 && /^[0-9a-f]+$/iu.test(part) && /\d/u.test(part));
}

/**
 * Given name (`displayName`) if any. Else, when the name was generated (`codex`, `codex-3`, `codex-fork`, profile or family), the title (agent's title, else first prompt); else the user's name. A generated name is the launch profile's (`claude-sr`), so a chat with no prompt is "New chat".
 */
export function sessionTitle(
  session: {
    displayName?: string;
    title?: string;
    titleSource?: string;
    lastPrompt?: string;
    name?: string;
    peer?: string;
    harness?: string;
    family?: string;
    sessionId: string;
  },
  t: Translate = translate,
): string {
  // An acpmux-given name (a given handle) reads first everywhere.
  const given = session.displayName?.trim();
  if (given) return given;
  // A fork's title is its chat's name (acpmux titles.rs `KEPT`), read before the `<name>-fork` handle,
  // so forks, including a model change that forks the tab's chat, keep the chat's name (Lucas, 2026-11-28).
  const kept = session.titleSource === "kept" ? session.title?.trim() : undefined;
  if (kept) return kept;
  const name = senderSessionName(session.name ?? "", session.peer);
  const bare = name.split("/").pop() ?? name;
  // acpmux names sessions `agent` or `agent-N`, forks `<name>-fork`, made unique with `-N`.
  const generatedFrom = (agent: string | undefined) =>
    !!agent && bare.startsWith(agent) && /^(?:-(?:fork|\d+))*$/.test(bare.slice(agent.length));
  // A name that is only a raw id (the session's UUID) is no name: the title reads instead.
  if (name && !generatedFrom(session.harness) && !generatedFrom(session.family) && !isRawId(bare)) {
    // A name that reads as an id or counter (`cloud-item-14`) yields to the chat's title, but still
    // beats "New chat" while there is none.
    if (!isOpaqueName(bare)) return name;
    return session.title?.trim() || firstPrompt(session.lastPrompt) || name;
  }
  return session.title?.trim() || firstPrompt(session.lastPrompt) || t("sidebar.newChat");
}

/// Length acpmux keeps of `lastPrompt` (hub/turns.rs `short_text(&line, 200)`), in Rust `chars`
/// (code points here), not UTF-16 units.
const LAST_PROMPT_CHARS = 200;

/// A chat's first prompt as its title: a relayed lane message reads as the message, not the broker's
/// label (conversation/relayEnvelope.ts). `lastPrompt` is one line (acpmux hub/turns.rs), so words
/// that merely start like a label stay. A long sender's head can run past acpmux's cut; a head cut
/// inside itself holds none of the message and titles nothing (cmux#38642 review).
const firstPrompt = (prompt: string | undefined) => {
  const line = prompt?.trim() ?? "";
  const cut = line.endsWith("…") && Array.from(line).length > LAST_PROMPT_CHARS;
  return (cut ? withoutRelayLabel(line) : withoutRelayLabelOfMessage(line)).trim();
};

/// A list's preview text without the broker's label; undefined when none is left.
const shown = (value: unknown): string | undefined => {
  const read = text(value);
  return read === undefined ? undefined : withoutRelayLabel(read).trim() || undefined;
};

/**
 * A folderless workspace's private chat folder: `~/Library/Application Support/cmux/agent-home/<workspace-id>`
 * (AGENT-CWD-FOR-FOLDERLESS-WORKSPACE), DEV's `cmux-next/builds/<key>/agent-home/<id>` (BuildStatePaths
 * `agentHome`), or NIGHTLY's `cmux-next/agent-home/<id>` (persona walk P1 step 0a082d21).
 * Not a project, so never shown by id (cmux#53226).
 */
export function isAgentHome(cwd: string | undefined): boolean {
  return /\/Library\/Application Support\/(?:cmux|cmux-next|cmux-next\/builds\/[^/]+)\/agent-home(?:\/|$)/.test(
    cwd ?? "",
  );
}

/**
 * A folder acpmux made for a peer's chat that named none: `<temp>/acpmux-peer-scratch-<uid>-<id>/<name>`
 * (acpmux `trust.rs` `peer_scratch_root`, `hub/worktree_care/scratch.rs`), on this Mac or the peer
 * (`/tmp/…` on Linux, `/private/var/folders/…/T/…` on a Mac). Internal: never a project, a recent
 * folder or a start suggestion (Leo 2026-12-08: "errant suggestions flicker in and out").
 */
export function isPeerScratch(cwd: string | undefined): boolean {
  return /(?:^|\/)acpmux-peer-scratch-\d+-[0-9a-f]+(?:\/|$)/.test(cwd ?? "");
}

/// A folder no list offers as a place to work: an agent-home folder or a peer's scratch folder.
export function isInternalFolder(cwd: string | undefined): boolean {
  return isAgentHome(cwd) || isPeerScratch(cwd);
}

/**
 * A system temporary folder (`/tmp`, `/private/tmp`, `/var/folders`, under `/private/var`): scratch
 * runs, never a project (cmux#49610: New Tab started on "tmp" instead of the last folder used).
 */
export function isTemporaryFolder(cwd: string | undefined): boolean {
  return /^\/(?:tmp|var\/tmp|var\/folders|private\/tmp|private\/var)(?:\/|$)/.test(cwd ?? "");
}

/// Folder of the most recently used chat on this Mac (Leo 2026-10-18): where a New Tab with no
/// folder starts. Excludes agent-home folders, home, `/`, and chats on other machines. With `known`
/// (the host's project list, which drops deleted folders) only folders in it count. An empty list
/// is not loaded yet, so every local chat folder counts until it lands.
export function mostRecentProject(
  sessions: readonly AcpmuxSessionEntry[],
  home?: string,
  known?: readonly string[] | null,
): string | undefined {
  return firstProject(recentLocalFolders(sessions), home, known);
}

/// `sessions` as of the last change to what `fields` reads: the same array while only other fields
/// change (status dot, unread, title, cost), so a memo over `fields` reruns only when its input
/// moved, at one entry's cost, not a pass over every chat. The pane keeps unchanged entry objects
/// (direct.ts `sessionEntryList`), so seen entries are not reread. Added, removed or moved sessions
/// count as changes.
export class SessionsBy {
  private kept: readonly AcpmuxSessionEntry[] | undefined;
  /// The list `of` last got; a list made from it in place (sessionIndex.ts `noteReplaced`) is
  /// compared at the replaced entries only.
  private last: readonly AcpmuxSessionEntry[] | undefined;

  constructor(private readonly fields: (entry: AcpmuxSessionEntry) => readonly unknown[]) {}

  of(sessions: readonly AcpmuxSessionEntry[]): readonly AcpmuxSessionEntry[] {
    const previous = this.last;
    if (sessions === previous) return this.kept!;
    this.last = sessions;
    if (previous && previous.length === sessions.length) {
      // Both immutable lists hold the entries: compare only changed ones, with no per-session key.
      const replaced = replacedSince(previous, sessions);
      if (replaced) {
        for (let i = 0; i < replaced.length; i += 1) {
          const at = replaced[i]!;
          const entry = sessions[at]!;
          const before = previous[at]!;
          if (before === entry) continue;
          if (before.sessionId !== entry.sessionId || !sameJsonValue(this.fields(before), this.fields(entry))) {
            return (this.kept = sessions);
          }
        }
      } else {
        for (let at = 0; at < sessions.length; at += 1) {
          const entry = sessions[at]!;
          const before = previous[at]!;
          if (before === entry) continue;
          if (before.sessionId !== entry.sessionId || !sameJsonValue(this.fields(before), this.fields(entry))) {
            return (this.kept = sessions);
          }
        }
      }
      return this.kept!;
    }
    return (this.kept = sessions);
  }
}

function isOmittedJsonProp(value: unknown): boolean {
  return value === undefined || typeof value === "function" || typeof value === "symbol";
}

function normalizeJsonValue(value: unknown, key: string): unknown {
  let current = value;
  if (current !== null && (typeof current === "object" || typeof current === "bigint")) {
    const toJson = (current as { toJSON?: unknown }).toJSON;
    if (typeof toJson === "function") current = toJson.call(current, key);
  }
  if (current !== null && typeof current === "object") {
    const proto = Object.getPrototypeOf(current);
    if (proto !== Object.prototype && proto !== Array.prototype && proto !== null) {
      if (current instanceof Number) return Number(current);
      if (current instanceof String) return String(current);
      if (current instanceof Boolean) return current.valueOf();
    }
  }
  return current;
}

function sameJsonValue(a: unknown, b: unknown, key = "", inArray = false): boolean {
  if (a === b && (a === null || (typeof a !== "object" && typeof a !== "bigint"))) return true;
  return sameNormalizedJsonValue(normalizeJsonValue(a, key), normalizeJsonValue(b, key), inArray);
}

function sameNormalizedJsonValue(a: unknown, b: unknown, inArray: boolean): boolean {
  if (typeof a === "bigint" || typeof b === "bigint") {
    throw new TypeError("Do not know how to serialize a BigInt");
  }
  if (a === b) return true;
  if (!inArray) {
    const aOmitted = isOmittedJsonProp(a);
    const bOmitted = isOmittedJsonProp(b);
    if (aOmitted || bOmitted) return aOmitted && bOmitted;
  }
  if (a === null || b === null || typeof a !== "object" || typeof b !== "object") {
    const aNullish = a === null || (inArray && isOmittedJsonProp(a)) || (typeof a === "number" && !Number.isFinite(a));
    const bNullish = b === null || (inArray && isOmittedJsonProp(b)) || (typeof b === "number" && !Number.isFinite(b));
    return aNullish && bNullish;
  }
  const aArr = Array.isArray(a);
  if (aArr !== Array.isArray(b)) return false;
  if (aArr) {
    const left = a as readonly unknown[];
    const right = b as readonly unknown[];
    if (left.length !== right.length) return false;
    for (let i = 0; i < left.length; i += 1) {
      if (!sameJsonValue(left[i], right[i], String(i), true)) return false;
    }
    return true;
  }
  const left = a as Record<string, unknown>;
  const right = b as Record<string, unknown>;
  let leftDefined = 0;
  for (const key in left) {
    if (!Object.prototype.hasOwnProperty.call(left, key)) continue;
    const lv = normalizeJsonValue(left[key], key);
    if (isOmittedJsonProp(lv)) continue;
    leftDefined += 1;
    if (!Object.prototype.hasOwnProperty.call(right, key)) return false;
    const rv = normalizeJsonValue(right[key], key);
    if (isOmittedJsonProp(rv) || !sameNormalizedJsonValue(lv, rv, false)) return false;
  }
  let rightDefined = 0;
  for (const key in right) {
    if (!Object.prototype.hasOwnProperty.call(right, key)) continue;
    if (!isOmittedJsonProp(normalizeJsonValue(right[key], key))) rightDefined += 1;
  }
  return leftDefined === rightDefined;
}

/// What folder lists (`recentLocalFolders`, project pickers) read of a session: folder, where it
/// runs, whether listed, last-active time. The time counts only for chats on this Mac: other
/// machines' lanes were most changes at Leo's scale, rebuilding every page's project list from 10K
/// chats (bench/session-scale-typing.bench.ts). Where, not when: the folders named, not their order.
export const placeFields = (session: AcpmuxSessionEntry): readonly unknown[] => [
  session.cwd,
  session.host,
  session.hostKind,
  session.peer,
  listed(session),
  startedByPerson(session),
];

export const folderFields = (session: AcpmuxSessionEntry): readonly unknown[] => [
  ...placeFields(session),
  !session.peer && (!session.hostKind || session.hostKind === "local") ? activityTime(session) : undefined,
];

/// This Mac's chat folders, newest first, each once; no agent-home, `~` or other-machine chats.
/// `mostRecentProject` picks from it; a New Tab page keeps it for the next page's first frame
/// (newtab/recentProject.ts).
export function recentLocalFolders(sessions: readonly AcpmuxSessionEntry[], limit = Infinity): string[] {
  return recentFolders(sessions, localFolder, limit);
}

/// Folders `folderOf` names, newest chat first, each once (ties keep list order). One pass keeps
/// each folder's newest chat, then sorts only folders: sorting all chats on every local change took
/// the scrolled page's frames (bench/session-scale-scroll.bench.ts).
export function recentFolders(
  sessions: readonly AcpmuxSessionEntry[],
  folderOf: (session: AcpmuxSessionEntry) => string | undefined,
  limit = Infinity,
): string[] {
  const newest = new Map<string, { at: number; index: number }>();
  sessions.forEach((session, index) => {
    const folder = folderOf(session);
    if (folder === undefined) return;
    const at = activityTime(session) ?? 0;
    const kept = newest.get(folder);
    if (!kept || at > kept.at) newest.set(folder, { at, index });
  });
  const folders = [...newest].sort(([, left], [, right]) => right.at - left.at || left.index - right.index);
  return folders.slice(0, limit).map(([folder]) => folder);
}

/// The folder `recentLocalFolders` lists a session under, else undefined. Only chats the person
/// started count (not `startedBy`, `spawnedBy`, `chiefChild` or a Chief's turn): agents' folders
/// (a Chief's `session` or `tmp`) are no recent folder of the person's (cmux#53226).
export function startedByPerson(session: AcpmuxSessionEntry): boolean {
  return !session.startedBy && !session.spawnedBy && !session.chiefChild && !session.chiefTurn;
}

/// The folders of this Mac's chats the person started (`startedByPerson`), each once, newest chat
/// first by when it was made (its id: acpmux ids are UUIDv7, time first). Not the list's order: that
/// moves whenever a chat works, and a list capped after this one (launchRows.ts
/// `MAX_KNOWN_FOLDERS`) then showed a folder at its edge and hid it again four times a second (Leo
/// 2026-12-08: "errant suggestions flicker in and out of suggestion"). A chat on a peer or a Cloud
/// machine names no folder here, nor does a peer's scratch folder or an agent-home folder.
export function chatFolders(sessions: readonly AcpmuxSessionEntry[]): string[] {
  const newest = new Map<string, string>();
  for (const session of sessions) {
    const cwd = session.cwd;
    if (typeof cwd !== "string" || !cwd || isInternalFolder(cwd)) continue;
    if (session.peer || (session.host && session.hostKind !== "local") || session.hostKind === "cloud") continue;
    // Only person-picked folders: an agent or Chief's chat names its own (cmux#53226).
    if (!startedByPerson(session)) continue;
    const id = session.sessionId;
    const kept = newest.get(cwd);
    if (kept === undefined || id > kept) newest.set(cwd, id);
  }
  return [...newest]
    .sort(([leftCwd, left], [rightCwd, right]) =>
      left === right ? (leftCwd < rightCwd ? -1 : 1) : left > right ? -1 : 1,
    )
    .map(([cwd]) => cwd);
}

/// `localFolder` of a chat the person started, the folder menu's recent folders.
export function pickedFolder(session: AcpmuxSessionEntry): string | undefined {
  return startedByPerson(session) ? localFolder(session) : undefined;
}

export function localFolder(session: AcpmuxSessionEntry): string | undefined {
  const cwd = session.cwd?.replace(/\/+$/, "");
  if (!cwd || cwd === "~" || isInternalFolder(cwd)) return undefined;
  return !session.peer && (!session.hostKind || session.hostKind === "local") && listed(session) ? cwd : undefined;
}

/// `recentFolders` kept incrementally: a local chat working moves its folder to the front without
/// re-sorting. Same array while the order holds. Any other change (chat added or gone, folder
/// moved, a time going back or tying another folder's) rebuilds from the whole list. Leo,
/// 2026-11-18, "typing in the composer still slow 😞 there must be a lot of open stuff?": each page
/// sorted all 10K chats per local event (bench/session-scale-typing.bench.ts).
export class FolderRecency {
  constructor(private readonly folderOf: (session: AcpmuxSessionEntry) => string | undefined = localFolder) {}

  private last: readonly AcpmuxSessionEntry[] | undefined;
  private order: string[] = [];
  private newest = new Map<string, number>();

  of(sessions: readonly AcpmuxSessionEntry[]): readonly string[] {
    if (sessions === this.last) return this.order;
    const previous = this.last;
    const replaced = replacedSince(previous, sessions);
    this.last = sessions;
    if (!previous || !replaced || !replaced.every((at) => this.moved(sessions[at]!, previous[at]!)))
      this.build(sessions);
    return this.order;
  }

  /// When a chat here last worked in `folder` (of the list last read), if any did.
  usedAt(folder: string): number | undefined {
    return this.newest.get(folder);
  }

  private build(sessions: readonly AcpmuxSessionEntry[]) {
    this.order = recentFolders(sessions, this.folderOf);
    this.newest = new Map();
    for (const session of sessions) {
      const folder = this.folderOf(session);
      const at = activityTime(session) ?? 0;
      if (folder !== undefined && at > (this.newest.get(folder) ?? -Infinity)) this.newest.set(folder, at);
    }
  }

  /// Applies one replaced session; false when the whole list must be reread.
  private moved(session: AcpmuxSessionEntry, before: AcpmuxSessionEntry): boolean {
    if (before.sessionId !== session.sessionId) return false;
    const beforeFolder = this.folderOf(before);
    const beforeAt = activityTime(before) ?? 0;
    const folder = this.folderOf(session);
    const at = activityTime(session) ?? 0;
    if (beforeFolder !== folder || at < beforeAt) return false;
    if (folder === undefined || at === beforeAt) return true;
    const newest = this.newest.get(folder)!;
    if (at < newest) return true;
    // Its folder's newest time came from another chat: a tie may reorder.
    if (at === newest) return false;
    this.newest.set(folder, at);
    const from = this.order.indexOf(folder);
    if (from < 0) return false;
    // Its new place is after every newer folder. A tie keeps list order: rebuild.
    let to = 0;
    while (to < this.order.length) {
      const other = this.order[to]!;
      if (other !== folder) {
        const time = this.newest.get(other)!;
        if (time === at) return false;
        if (time < at) break;
      }
      to += 1;
    }
    if (to >= from) return true;
    const next = this.order.slice();
    next.splice(from, 1);
    next.splice(to, 0, folder);
    this.order = next;
    return true;
  }
}

/// First of `folders` (newest first) a New Tab may start in: not home or temporary, and in `known`
/// (the host's project list; absent or empty is not loaded yet). `null`: the host lists no project,
/// so no folder qualifies.
export function firstProject(
  folders: readonly string[],
  home?: string,
  known?: readonly string[] | null,
): string | undefined {
  if (known === null) return undefined;
  const projects = known?.length ? new Set(known.map((path) => path.replace(/(.)\/+$/, "$1"))) : undefined;
  const homeFolder = home?.replace(/\/+$/, "");
  return folders.find((cwd) => cwd !== homeFolder && !isTemporaryFolder(cwd) && (!projects || projects.has(cwd)));
}

/**
 * A project's header name: the folder's last component, `~` for home, `/` for root. Only no folder
 * at all reads No folder.
 */
export function projectLabel(cwd: string | undefined, t: Translate = translate): string {
  const trimmed = (cwd ?? "").replace(/\/+$/, "");
  if (!trimmed) return cwd ? "/" : t("project.noFolder");
  const parts = trimmed.split("/").filter(Boolean);
  if (parts.length === 2 && (parts[0] === "Users" || parts[0] === "home")) return "~";
  return parts[parts.length - 1] ?? trimmed;
}

/** A folder for display, home prefix written `~`. */
export function homePath(path: string): string {
  return path.replace(/^\/(?:Users|home)\/[^/]+(?=\/|$)/, "~");
}

/** The remote machine a session runs on. A host not marked local counts as remote; this Mac is never named. */
export const cloudHost = (session: AcpmuxSessionEntry) =>
  session.hostKind === "local" ? undefined : (session.peer ?? session.host);

/** Where a row says it runs beyond its project: cloud machine, worktree, then branch. */
export type SessionPlace =
  | {
      kind: "cloud" | "worktree" | "branch";
      label: string;
      /** A cloud row's branch, for its label. */ branch?: string;
    }
  | undefined;

export function sessionPlace(session: AcpmuxSessionEntry, groupHost?: string, t: Translate = translate): SessionPlace {
  const host = cloudHost(session);
  if (host && host !== groupHost) return { kind: "cloud", label: host, branch: session.branch };
  // An Auto chat of this Mac that the Cloud runs reads as a Cloud chat, with the composer's Where
  // menu word and no machine name.
  if (!host && heldInCloud(session.autoSession))
    return { kind: "cloud", label: t("composer.cloud"), branch: session.branch };
  if (session.worktree) return { kind: "worktree", label: session.branch ?? projectLabel(session.worktree) };
  if (session.branch) return { kind: "branch", label: session.branch };
  return undefined;
}

/** The row's mark from acpmux's `indicator`; a done chat is marked only until opened. */
export function sessionMark(session: AcpmuxSessionEntry, selected: boolean): SessionMark {
  switch (session.indicator) {
    case "input":
      return "input";
    case "working":
      return "running";
    case "failed":
    case "lost":
      return "error";
    case "done":
      return session.unread && !selected ? "unread" : undefined;
    default:
      return undefined;
  }
}

/** A compact age for the history list: `now`, `5m`, `3h`, `2d`, `6w`. */
export function shortAge(updatedAt: number | undefined, now: number, t: Translate = translate): string {
  if (updatedAt === undefined) return "";
  const minutes = Math.max(0, Math.floor((now - updatedAt) / 60_000));
  if (minutes < 1) return t("age.now");
  if (minutes < 60) return t("age.minutes", { n: minutes });
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return t("age.hours", { n: hours });
  const days = Math.floor(hours / 24);
  return days < 14 ? t("age.days", { n: days }) : t("age.weeks", { n: Math.floor(days / 7) });
}

/** First shared wall-clock minute where shortAge's text changes (clock.ts useLabelClock). */
export function nextShortAge(at: number, now: number): number {
  if (!Number.isFinite(at)) return Infinity;
  const minute = 60_000;
  const hour = 60 * minute;
  const day = 24 * hour;
  const elapsed = Math.max(0, now - at);
  const size = elapsed < hour ? minute : elapsed < day ? hour : elapsed < 14 * day ? day : 7 * day;
  const change = at + (Math.floor(elapsed / size) + 1) * size;
  return Math.max(now + minute, Math.ceil(change / minute) * minute);
}
