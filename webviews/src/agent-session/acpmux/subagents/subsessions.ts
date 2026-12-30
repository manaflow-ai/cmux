// The chats this chat's agent started with the cmux-subsessions `start_session` tool (acpmux
// `startedBy`, hub/subsessions.rs): name among its parent's (`shortName`), live state, news, queued
// messages, current turn, and what it waits on the person for (a question or permission). The
// summary card's Subagents section lists them (summary/SubagentStatusList.tsx); transcript cards
// (conversation/SubsessionCallCard.tsx) read state from a small store, so a card never redraws its turn.
import { createContext, useContext, useMemo, useSyncExternalStore } from "react";
import type { StringKey, Translate } from "../i18n";
import type { RetryState } from "./retryState";
import { cloudHost, listed, type AcpmuxSessionEntry, type SessionWaiting } from "../sessionList";
import { replacedSince, sessionIndex } from "../sessionIndex";
import { resolveSenderIdentity, type SenderIdentity, type SenderReference } from "../senderIdentity";
import { sameJson } from "../sameJson";
import type { HarnessIconSpec } from "../../shared/harnessIcons";

/// What a sub-session is doing: running, waiting on the person, failed (or its agent left), or done.
export type SubsessionState = "working" | "input" | "failed" | "done";

export type SubsessionInfo = {
  sessionId: string;
  /// Its harness identity.
  harness?: string;
  /// Its short name, else its title.
  name: string;
  /// Its title, when distinct from `name`; a finished task's line in its parent's transcript uses it (conversation/TaskLine.tsx).
  title?: string;
  state: SubsessionState;
  /// Its last turn ended and nobody has looked at it yet.
  unread?: true;
  /// Messages waiting behind its running turn.
  queued?: number;
  /// What its running turn does now, while it works.
  doing?: string;
  /// What it waits on the person for, when acpmux says.
  waiting?: SessionWaiting;
  /// Waiting for a run slot (its parent already runs `maxRunning`): not started.
  slot?: true;
  /// Its model, as acpmux names it.
  model?: string;
  /// Its thinking effort, as acpmux names it.
  effort?: string;
  /// Its parent session id, from the proven `startedBy` link.
  parent?: string;
  /// The latest bounded message text from the session summary.
  lastMessage?: string;
  /// acpmux's pending retry of its failed turn (retryState.ts).
  retry?: RetryState;
  /// acpmux is settling, starting or running the retry: no Retry meanwhile.
  retryDeciding?: true;
  /** Why its turn failed (acpmux's `lane.error`). */
  error?: string;
  /// When its last turn ended stopped, while done: offers Resume (resumeState.ts).
  stoppedAt?: number;
};

/// The user-facing name. `session.name` keeps the raw id for matching; an opaque optchat id is never shown as identity.
export function subsessionDisplayName(t: Translate, session: Pick<SubsessionInfo, "name" | "sessionId">): string {
  return session.name === session.sessionId || OPAQUE_ID.test(session.name) ? t("tray.kind.subagent") : session.name;
}

/// An optchat session id, which names nothing.
const OPAQUE_ID = /(?:^|\/)optchat-[0-9a-f]{8,}(?:-[0-9a-f]+)*$/iu;

/// A subagent's display name. Until a record names it, its name is the raw `<session>/<tool call>` id (Claude) or bare thread UUID (Codex), which the line shows as "Subagent" (Leo, 2026-10-22, on "Subagent finished:
/// 01a15779-…/toolu_01H9…": "this needs to be rendered better"). Any other name is a real one and stays.
/// `child`: the sub-session's own chat name (`subsessionName`), tried before "Subagent".
export function subagentDisplayName(
  t: Translate,
  agent: { id: string; name: string; task?: string; kind?: string; prompt?: string },
  child?: string,
): string {
  return namedBy(agent, agent.name) ?? fallbackName(agent) ?? child ?? t("tray.kind.subagent");
}

/// A subagent's label on the running tray: its task (Claude's Agent `description`, a workflow's summary), else its name; "Subagent" only when nothing names it (Leo, 2026-11-02, on a done line that read just
/// "Subagent": "this running thing now looks mildly awkward"). Its name stays in the tooltip.
export function subagentTaskLabel(
  t: Translate,
  agent: { id: string; name: string; task?: string; kind?: string; prompt?: string },
  child?: string,
): string {
  return namedBy(agent, firstLine(agent.task)) ?? subagentDisplayName(t, agent, child);
}

/// What a sub-session's own chat calls it: title, else name unless that is only its id; undefined if neither.
export function subsessionName(
  session: Pick<SubsessionInfo, "name" | "sessionId" | "title"> | undefined,
): string | undefined {
  if (!session) return undefined;
  if (session.title?.trim()) return session.title.trim();
  return session.name === session.sessionId || OPAQUE_ID.test(session.name) ? undefined : session.name;
}

/// Whether anything names the subagent (task, name, prompt, kind) beyond "Subagent" or a raw id. A start line names only these and counts the rest (runningTray.ts `startedLine`).
export function subagentNamed(agent: {
  id: string;
  name: string;
  task?: string;
  kind?: string;
  prompt?: string;
}): boolean {
  return (namedBy(agent, firstLine(agent.task)) ?? namedBy(agent, agent.name) ?? fallbackName(agent)) !== undefined;
}

/// `text` if it names the subagent: non-empty and not a raw id.
function namedBy(agent: { id: string; name: string }, text: string | undefined): string | undefined {
  if (!text) return undefined;
  const rawId = agent.id.includes("/") || /^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/iu.test(agent.id);
  return (text === agent.id && rawId) || /(?:^|\/)toolu_[0-9A-Za-z]+$/u.test(text) ? undefined : text;
}

/// What names a subagent its record left unnamed: its task, first line of its prompt, then its kind (Explore, general-purpose).
function fallbackName(agent: { id: string; name: string; task?: string; kind?: string; prompt?: string }) {
  return namedBy(agent, firstLine(agent.task)) ?? namedBy(agent, firstLine(agent.prompt)) ?? namedBy(agent, agent.kind);
}

function firstLine(text: string | undefined): string | undefined {
  if (!text) return undefined;
  let pos = 0;
  const len = text.length;
  while (pos < len) {
    const nl = text.indexOf("\n", pos);
    const end = nl < 0 ? len : nl;
    const trimmed = text.slice(pos, end).trim();
    if (trimmed) return trimmed;
    if (nl < 0) break;
    pos = nl + 1;
  }
  return undefined;
}

/// One line for what a sub-session waits on the person for: a question (first prompt, cut if no room), tool permission, secret, root command or MCP connect. Only the person answers, in its chat (person proof), not its parent's agent; the line says where.
export function waitingLine(t: Translate, waiting: SessionWaiting): string {
  if (waiting.on === "permission") return t("subsession.waitingPermission");
  if (waiting.on === "secret") return t("subsession.waitingSecret");
  if (waiting.on === "elevation") return t("subsession.waitingElevation");
  if (waiting.on === "mcpConnect") return t("subsession.waitingMcpConnect");
  const line = t("subsession.waitingQuestion");
  return waiting.prompt ? `${line} · ${waiting.prompt}` : line;
}

/// Each state's word.
export const SUBSESSION_STATE_LABEL: Record<SubsessionState, StringKey> = {
  working: "subsession.state.working",
  input: "subsession.state.input",
  failed: "subagents.state.failed",
  done: "subagents.state.completed",
};

/// acpmux's `lane.state` if given, else its status dot, else its status.
export function subsessionState(entry: AcpmuxSessionEntry): SubsessionState {
  switch (entry.lane ?? entry.indicator) {
    case "working":
      return "working";
    case "input":
      return "input";
    case "failed":
    case "lost":
      return "failed";
    case "idle":
    case "done":
      return "done";
  }
  if (entry.status === "running") return "working";
  if (entry.status === "waiting") return "input";
  return "done";
}

export function subsessionInfo(entry: AcpmuxSessionEntry): SubsessionInfo {
  const state = subsessionState(entry);
  const id = entry.sessionId;
  const name = entry.shortName || entry.displayTitle || entry.title || id;
  // First title that is not its name or id: the display title is the session name (`lead/october-review`) when acpmux gave one, hiding the real title.
  let title: string | undefined;
  const d = entry.displayTitle;
  if (d && d !== name && d !== entry.name && d !== id) title = d;
  else {
    const t = entry.title;
    if (t && t !== name && t !== entry.name && t !== id) title = t;
  }
  const info: SubsessionInfo = { sessionId: id, name, state };
  if (entry.harness) info.harness = entry.harness;
  if (title) info.title = title;
  if (state === "done" && entry.unread) info.unread = true;
  if (entry.queued) info.queued = entry.queued;
  if (state === "working" && entry.doing) info.doing = entry.doing;
  if (state === "input" && entry.waitingOn) info.waiting = entry.waitingOn;
  if (entry.waitsForSlot) info.slot = true;
  if (entry.model) info.model = entry.model;
  if (entry.effort) info.effort = entry.effort;
  if (entry.startedBy) info.parent = entry.startedBy;
  if (entry.lastMessage) info.lastMessage = entry.lastMessage;
  // Read via retryState.ts `sessionRetry`, which ignores them on a non-failed row.
  if (entry.retry) info.retry = entry.retry;
  if (entry.retryDeciding) info.retryDeciding = true;
  if (state === "failed" && !entry.retry && entry.laneError) info.error = entry.laneError;
  // Only a stop of a sub-session its parent started resumes (hub/subsession_resume.rs).
  if (state === "done" && entry.startedBy && entry.stoppedAt !== undefined) info.stoppedAt = entry.stoppedAt;
  return info;
}

const nf = (v: string | undefined) => (v === undefined ? "-" : `${v.length}:${v}`);

function joinNf(list: readonly string[]): string {
  let out = `${list.length}:`;
  for (let i = 0; i < list.length; i += 1) {
    if (i > 0) out += ",";
    out += nf(list[i]);
  }
  return out;
}

/// What SubsessionStore's name index reads of a listed chat, as one string: an unchanged string leaves the index alone.
function nameFields(entry: AcpmuxSessionEntry): string {
  const host = cloudHost(entry);
  const former = entry.formerNames ? joinNf(entry.formerNames) : "-";
  const title = host && !entry.name?.trim() ? entry.displayTitle : undefined;
  return `${nf(entry.name)},${nf(entry.displayName)},${former},${nf(iconKey(entry.icon))},${nf(entry.shortName)},${nf(entry.peer)},${nf(entry.harness)},${nf(entry.host)},${nf(entry.hostKind)},${nf(entry.startedBy)},${nf(entry.spawnedBy)},${entry.archived ? 1 : 0},${nf(entry.model)},${nf(entry.effort)},${nf(entry.cwd)},${nf(title)},${nf(host ?? "")},${listed(entry) ? 1 : 0}`;
}

/// What tells chat icons apart (an image is keyed by length and tail, not its base64).
function iconKey(icon: AcpmuxSessionEntry["icon"]): string | undefined {
  if (!icon) return undefined;
  switch (icon.kind) {
    case "image":
      return `image:${icon.mime}:${icon.data.length}:${icon.data.slice(-24)}`;
    case "brand":
      return `brand:${icon.brand}`;
    case "symbol":
      return `symbol:${icon.name}:${icon.text}:${icon.hue}`;
    case "emoji":
    case "monogram":
      return `${icon.kind}:${icon.text}`;
    case "glyph":
      return `glyph:${icon.name}`;
  }
}

/// A sub-session's summary-card row: `depth` 0 if this chat started it, 1 if one of those did, etc.
export type SubsessionRow = SubsessionInfo & { depth: number };

/// Rank per level: needs the person, then running, then ended.
const RANK: Record<SubsessionState, number> = { input: 0, working: 1, failed: 2, done: 2 };

/// Sub-sessions chat `chatId` started, each followed by its own, depth first; archived omitted. Per level: waiting on the person, working, ended; each newest first.
export function subsessionRows(sessions: readonly AcpmuxSessionEntry[], chatId: string | undefined): SubsessionRow[] {
  if (!chatId) return [];
  const children = new Map<string, AcpmuxSessionEntry[]>();
  // Only chats another started (sessionIndex.ts).
  for (const entry of sessionIndex(sessions).of("started")) {
    if (!entry.startedBy || entry.archived) continue;
    const list = children.get(entry.startedBy);
    if (list) list.push(entry);
    else children.set(entry.startedBy, [entry]);
  }
  const out: SubsessionRow[] = [];
  // A session listed twice (a peer's copy) or a link loop draws once.
  const seen = new Set<string>([chatId]);
  const visit = (parent: string, depth: number) => {
    const raw = children.get(parent);
    if (!raw || raw.length === 0) return;
    if (raw.length === 1) {
      const entry = raw[0]!;
      if (seen.has(entry.sessionId)) return;
      seen.add(entry.sessionId);
      out.push({ ...subsessionInfo(entry), depth });
      visit(entry.sessionId, depth + 1);
      return;
    }
    const level: Array<{ entry: AcpmuxSessionEntry; info: SubsessionInfo }> = [];
    for (let i = 0; i < raw.length; i += 1) {
      const entry = raw[i]!;
      if (!seen.has(entry.sessionId)) level.push({ entry, info: subsessionInfo(entry) });
    }
    if (level.length > 1) {
      level.sort(
        (a, b) => RANK[a.info.state] - RANK[b.info.state] || (b.entry.createdAt ?? 0) - (a.entry.createdAt ?? 0),
      );
    }
    for (let i = 0; i < level.length; i += 1) {
      const { entry, info } = level[i]!;
      if (seen.has(entry.sessionId)) continue;
      seen.add(entry.sessionId);
      out.push({ ...info, depth });
      visit(entry.sessionId, depth + 1);
    }
  };
  visit(chatId, 0);
  return out;
}

/// Every listed session's sub-session view by id, read by cards via ``useSubsessionInfo``.
/// One listed chat as the name index holds it: what it added to each map, so a change removes exactly that.
type NameRow = {
  entry: AcpmuxSessionEntry;
  /// Names it answers to (``nameLabels``), and whether it counts as archived for them.
  labels: readonly string[];
  /// Former names (acpmux `formerNames`, "fka"): each names it only where no chat has it now.
  formers: readonly string[];
  archived: boolean;
  harness?: string;
  host?: string;
  run?: SenderRun;
  place?: SenderPlace;
  /// Its line in its machine's menu, when it has one.
  machine?: MachineChat;
};

/// Names a listed chat answers to: its name, given name ("Mango", acpmux `displayName`, which signs its messages), short name, and a peer chat's bare name (listed `<peer>/<name>` but may sign bare).
function nameLabels(entry: AcpmuxSessionEntry): string[] {
  const labels: string[] = [];
  const add = (name: string | undefined) => {
    const label = name?.trim();
    if (label && !labels.includes(label)) labels.push(label);
  };
  add(entry.name);
  add(entry.displayName);
  add(entry.shortName);
  const name = entry.name?.trim();
  add(entry.peer && name?.startsWith(`${entry.peer}/`) ? name.slice(entry.peer.length + 1) : undefined);
  return labels;
}

/// A listed chat's former names, trimmed, each once.
function formerLabels(entry: AcpmuxSessionEntry): string[] {
  const formers = entry.formerNames;
  if (!formers?.length) return [];
  const labels: string[] = [];
  if (formers.length > 8) {
    const seen = new Set<string>();
    for (let i = 0; i < formers.length; i += 1) {
      const label = formers[i]!.trim();
      if (label && !seen.has(label)) {
        seen.add(label);
        labels.push(label);
      }
    }
    return labels;
  }
  for (let i = 0; i < formers.length; i += 1) {
    const label = formers[i]!.trim();
    if (label && !labels.includes(label)) labels.push(label);
  }
  return labels;
}

function sameStrings(a: readonly string[] | undefined, b: readonly string[] | undefined): boolean {
  if (a === b) return true;
  if (!a || !b || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) if (a[i] !== b[i]) return false;
  return true;
}

function sameIcon(a: AcpmuxSessionEntry["icon"], b: AcpmuxSessionEntry["icon"]): boolean {
  if (a === b) return true;
  if (!a || !b || a.kind !== b.kind) return false;
  switch (a.kind) {
    case "image": {
      const bi = b as typeof a;
      return (
        a.mime === bi.mime &&
        a.data.length === bi.data.length &&
        (a.data === bi.data || a.data.slice(-24) === bi.data.slice(-24))
      );
    }
    case "brand":
      return a.brand === (b as typeof a).brand;
    case "symbol": {
      const bs = b as typeof a;
      return a.name === bs.name && a.text === bs.text && a.hue === bs.hue;
    }
    case "emoji":
    case "monogram":
      return a.text === (b as typeof a).text;
    case "glyph":
      return a.name === (b as typeof a).name;
  }
}

function sameNameFields(a: AcpmuxSessionEntry, b: AcpmuxSessionEntry): boolean {
  if (
    a.name !== b.name ||
    a.displayName !== b.displayName ||
    a.shortName !== b.shortName ||
    a.peer !== b.peer ||
    a.harness !== b.harness ||
    a.host !== b.host ||
    a.hostKind !== b.hostKind ||
    a.startedBy !== b.startedBy ||
    a.spawnedBy !== b.spawnedBy ||
    (a.archived ?? false) !== (b.archived ?? false) ||
    a.model !== b.model ||
    a.effort !== b.effort ||
    a.cwd !== b.cwd
  ) {
    return false;
  }
  const hostA = cloudHost(a);
  const hostB = cloudHost(b);
  if (hostA !== hostB || listed(a) !== listed(b)) return false;
  const titleA = hostA && !a.name?.trim() ? a.displayTitle : undefined;
  const titleB = hostB && !b.name?.trim() ? b.displayTitle : undefined;
  if (titleA !== titleB) return false;
  return sameStrings(a.formerNames, b.formerNames) && sameIcon(a.icon, b.icon);
}

function sameNameRowKey(before: NameRow, row: NameRow): boolean {
  const a = before.entry;
  const b = row.entry;
  return (
    before.harness === row.harness &&
    before.host === row.host &&
    before.run === row.run &&
    before.place === row.place &&
    before.machine?.name === row.machine?.name &&
    a.name === b.name &&
    a.displayName === b.displayName &&
    a.shortName === b.shortName &&
    a.peer === b.peer &&
    a.host === b.host &&
    a.hostKind === b.hostKind &&
    a.startedBy === b.startedBy &&
    a.spawnedBy === b.spawnedBy &&
    sameStrings(a.formerNames, b.formerNames) &&
    sameIcon(a.icon, b.icon)
  );
}

function sameRun(a: SenderRun, b: SenderRun): boolean {
  return a.model === b.model && a.effort === b.effort;
}

function samePlace(a: SenderPlace, b: SenderPlace): boolean {
  return a.cwd === b.cwd && a.host === b.host;
}

function sameSubsessionInfo(a: SubsessionInfo, b: SubsessionInfo): boolean {
  return (
    a.sessionId === b.sessionId &&
    a.harness === b.harness &&
    a.name === b.name &&
    a.title === b.title &&
    a.state === b.state &&
    a.unread === b.unread &&
    a.queued === b.queued &&
    a.doing === b.doing &&
    a.slot === b.slot &&
    a.model === b.model &&
    a.effort === b.effort &&
    a.parent === b.parent &&
    a.lastMessage === b.lastMessage &&
    a.retryDeciding === b.retryDeciding &&
    a.error === b.error &&
    a.stoppedAt === b.stoppedAt &&
    sameJson(a.waiting, b.waiting) &&
    sameJson(a.retry, b.retry)
  );
}

/// A machine menu's order: by name, then id.
const byMachineName = (a: MachineChat, b: MachineChat) =>
  a.name.localeCompare(b.name) || (a.sessionId < b.sessionId ? -1 : a.sessionId > b.sessionId ? 1 : 0);

function nameRow(entry: AcpmuxSessionEntry, before: NameRow | undefined): NameRow {
  const id = entry.sessionId;
  const host = cloudHost(entry);
  const cwd = entry.cwd?.trim();
  const run =
    entry.model || entry.effort
      ? { ...(entry.model && { model: entry.model }), ...(entry.effort && { effort: entry.effort }) }
      : undefined;
  const place = cwd || host ? { ...(cwd && { cwd }), ...(host && { host }) } : undefined;
  let machine: MachineChat | undefined;
  if (host && listed(entry)) {
    // A peer's chat is listed `<machine>/<name>`; the machine menu already names the machine.
    const full = entry.name?.trim() || entry.displayTitle?.trim() || id;
    const name = full.startsWith(`${host}/`) && full.length > host.length + 1 ? full.slice(host.length + 1) : full;
    machine = { sessionId: id, name };
  }
  return {
    entry,
    labels: nameLabels(entry),
    formers: formerLabels(entry),
    archived: Boolean(entry.archived),
    ...(entry.harness && { harness: entry.harness }),
    ...(host && { host }),
    // An unchanged value keeps its object, so readers don't redraw.
    ...(run && { run: before?.run && sameRun(before.run, run) ? before.run : run }),
    ...(place && { place: before?.place && samePlace(before.place, place) ? before.place : place }),
    ...(machine && { machine: before?.machine?.name === machine.name ? before.machine : machine }),
  };
}

export class SubsessionStore {
  private infos = new Map<string, SubsessionInfo>();
  private readonly listeners = new Set<() => void>();

  private entries = new Map<string, AcpmuxSessionEntry>();
  private senders = new Map<string, AcpmuxSessionEntry>();
  /// `senders` as readers get it: the same map until a name changes (``senderEntries``).
  private sendersView: ReadonlyMap<string, AcpmuxSessionEntry> | undefined;
  /// Chat ids by name (name, short name; not title, which can be "New chat"), and by id the harness and other machine it runs on: a message's sender is marked with its harness and opened, tooltip naming the machine. Separate listeners, so a name change never tells a sub-session card.
  private named = new Map<string, string>();
  private harnesses = new Map<string, string>();
  /// By id, the model and thinking effort each chat runs on, for a sender's hover.
  private runs = new Map<string, SenderRun>();
  private hosts = new Map<string, string>();
  /// By id, each chat's folder and other machine, for the files its messages name (IncomingMessageCard.tsx); same listeners.
  private places = new Map<string, SenderPlace>();
  /// By machine, the chats on it by name (IncomingMessageCard.tsx MachineMenu); this Mac's are under none.
  private machines = new Map<string, readonly MachineChat[]>();
  private ids = new Set<string>();
  /// Name index by chat, and per name the live and archived chats answering to it: a session's change moves only its own names (Leo, 2026-11-22: "Why should
  /// non visible thing even affect the renderer thread anyways?"; at 3,000 chats every new chat rebuilt the whole index on the main thread). Undefined while the list names a session twice (``setWhole``).
  private rows: Map<string, NameRow> | undefined;
  private candidates = new Map<string, { live: Set<string>; archived: Set<string> }>();
  /// Chats each former name once belonged to; read only when no chat has it now.
  private formerCandidates = new Map<string, { live: Set<string>; archived: Set<string> }>();
  /// For a list naming a session twice (``setWhole``): what the index read of each entry, and its whole content, which says whether name readers are told.
  private nameFrom = new Map<string, AcpmuxSessionEntry>();
  private nameSigs = new Map<string, string>();
  private nameCount = -1;
  private namedKey = "";
  /// The list the last `set` got: one made from it in place (sessionIndex.ts `noteReplaced`) is patched at the replaced entries only.
  private last: readonly AcpmuxSessionEntry[] | undefined;
  private readonly nameListeners = new Set<() => void>();

  senderEntries = (): ReadonlyMap<string, AcpmuxSessionEntry> => {
    this.rebuild();
    return (this.sendersView ??= new Map(this.senders));
  };

  /// Replaces the views with those of the sub-sessions in `sessions`; unchanged content keeps its object. The pane reuses unchanged entries, so a seen entry isn't reread: cost is the changed, new or removed entries, not the list.
  set(sessions: readonly AcpmuxSessionEntry[]): void {
    if (this.released) {
      this.dirty ||= sessions !== this.pending;
      this.pending = sessions;
      return;
    }
    const last = this.last;
    this.last = sessions;
    const change = this.changeSince(last, sessions);
    if (change) this.apply(change.removed, change.upserts);
    else this.setWhole(sessions);
  }

  /// Removes `removed` from the index and puts in `upserts`, replacing what each put before: O(their names and fields). `renamed` tells every name reader even if no name moved (index rebuilt).
  private apply(removed: readonly string[], upserts: readonly AcpmuxSessionEntry[], renamed = false): void {
    let changed = false;
    const touched = new Set<string>();
    const rows = this.rows!;
    const drop = (row: NameRow) => {
      const id = row.entry.sessionId;
      for (const label of row.labels) {
        const matches = this.candidates.get(label);
        if (!matches) continue;
        (row.archived ? matches.archived : matches.live).delete(id);
        if (!matches.live.size && !matches.archived.size) this.candidates.delete(label);
        touched.add(label);
      }
      for (const label of row.formers) {
        const matches = this.formerCandidates.get(label);
        if (!matches) continue;
        (row.archived ? matches.archived : matches.live).delete(id);
        if (!matches.live.size && !matches.archived.size) this.formerCandidates.delete(label);
        touched.add(label);
      }
      this.harnesses.delete(id);
      this.hosts.delete(id);
      this.runs.delete(id);
      this.places.delete(id);
      if (row.machine) this.moveMachine(row.host!, row.machine, undefined);
    };
    const add = (row: NameRow) => {
      const id = row.entry.sessionId;
      for (const label of row.labels) {
        let matches = this.candidates.get(label);
        if (!matches) this.candidates.set(label, (matches = { live: new Set(), archived: new Set() }));
        (row.archived ? matches.archived : matches.live).add(id);
        touched.add(label);
      }
      for (const label of row.formers) {
        let matches = this.formerCandidates.get(label);
        if (!matches) this.formerCandidates.set(label, (matches = { live: new Set(), archived: new Set() }));
        (row.archived ? matches.archived : matches.live).add(id);
        touched.add(label);
      }
      if (row.harness) this.harnesses.set(id, row.harness);
      if (row.host) this.hosts.set(id, row.host);
      if (row.run) this.runs.set(id, row.run);
      if (row.place) this.places.set(id, row.place);
      if (row.machine) this.moveMachine(row.host!, undefined, row.machine);
    };
    for (const id of removed) {
      const row = rows.get(id);
      if (row) {
        drop(row);
        rows.delete(id);
        this.ids.delete(id);
        this.senders.delete(id);
        renamed = true;
      }
      if (this.infos.delete(id)) changed = true;
      this.entries.delete(id);
    }
    for (const entry of upserts) {
      const id = entry.sessionId;
      const before = rows.get(id);
      if (before?.entry === entry) continue;
      if (before && sameNameFields(before.entry, entry)) before.entry = entry;
      else {
        // The senders map hands out entries only when names change.
        this.senders.set(id, entry);
        const row = nameRow(entry, before);
        if (before) drop(before);
        else this.ids.add(id);
        add(row);
        rows.set(id, row);
        if (!before || !sameNameRowKey(before, row)) renamed = true;
      }
      if (!entry.startedBy) {
        if (this.infos.delete(id)) changed = true;
        this.entries.delete(id);
        continue;
      }
      const prevInfo = this.infos.get(id);
      if (this.entries.get(id) === entry && prevInfo) continue;
      const next = subsessionInfo(entry);
      this.entries.set(id, entry);
      if (prevInfo && sameSubsessionInfo(prevInfo, next)) continue;
      this.infos.set(id, next);
      changed = true;
    }
    // A name resolves only when exactly one live session has it (across peers two live chats can share one; opening the first would show the wrong chat); archived chats are the fallback. Aliases of one session count once. A former name counts only where no chat has it now.
    for (const label of touched) {
      const matches = this.candidates.get(label) ?? this.formerCandidates.get(label);
      const active = matches && (matches.live.size ? matches.live : matches.archived);
      const id = active?.size === 1 ? active.values().next().value! : undefined;
      if (id === this.named.get(label)) continue;
      if (id) this.named.set(label, id);
      else this.named.delete(label);
      renamed = true;
    }
    if (renamed) {
      this.sendersView = undefined;
      this.notify(this.nameListeners);
    }
    if (changed) this.notify(this.listeners);
  }

  /// What changed from `last` to `sessions`: ids that left and entries new or not the indexed object. O(changed) for a list made in place from the last (`noteReplaced`), else identity checks only. Undefined (``setWhole`` reads it) before the first list, after one naming a session twice, and for one that does.
  private changeSince(
    last: readonly AcpmuxSessionEntry[] | undefined,
    sessions: readonly AcpmuxSessionEntry[],
  ): { removed: readonly string[]; upserts: readonly AcpmuxSessionEntry[] } | undefined {
    const rows = this.rows;
    if (!rows) return undefined;
    const replaced = replacedSince(last, sessions);
    if (replaced) {
      const upserts: AcpmuxSessionEntry[] = [];
      for (let i = 0; i < replaced.length; i += 1) upserts.push(sessions[replaced[i]!]!);
      return { removed: [], upserts };
    }
    // A purge usually removes one entry while preserving every other object and its order. The
    // general path allocates an id set and scans both lists, so recognize that shape without the
    // temporary set. A duplicate id cannot reach this path because `rows` is undefined for such a
    // list.
    if (last && rows.size === last.length && sessions.length + 1 === last.length) {
      let at = 0;
      while (at < sessions.length && sessions[at] === last[at]) at++;
      if (at < last.length) {
        let shifted = true;
        for (let next = at; next < sessions.length; next++) {
          if (sessions[next] !== last[next + 1]) {
            shifted = false;
            break;
          }
        }
        if (shifted) return { removed: [last[at]!.sessionId], upserts: [] };
      }
    }
    // Chats listed after the last list (new ones): the earlier ones are the same objects.
    if (last && sessions.length > last.length && rows.size === last.length) {
      let at = 0;
      while (at < last.length && sessions[at] === last[at]) at++;
      if (at === last.length) {
        const ids = new Set<string>();
        let cleanAppend = true;
        for (let i = at; i < sessions.length; i += 1) {
          const id = sessions[i]!.sessionId;
          if (ids.has(id) || rows.has(id)) {
            cleanAppend = false;
            break;
          }
          ids.add(id);
        }
        if (cleanAppend) return { removed: [], upserts: sessions.slice(at) };
      }
    }
    const upserts: AcpmuxSessionEntry[] = [];
    const seen = new Set<string>();
    let added = 0;
    for (const entry of sessions) {
      const id = entry.sessionId;
      if (seen.has(id)) return undefined;
      seen.add(id);
      const row = rows.get(id);
      if (!row) added += 1;
      if (row?.entry !== entry) upserts.push(entry);
    }
    const removed: string[] = [];
    if (rows.size + added !== seen.size) for (const id of rows.keys()) if (!seen.has(id)) removed.push(id);
    return { removed, upserts };
  }

  /// Chat `from` leaves machine `host`'s menu and `to` takes its place in order (either may be absent); that menu is a new array, others keep theirs.
  private moveMachine(host: string, from: MachineChat | undefined, to: MachineChat | undefined): void {
    const chats = [...(this.machines.get(host) ?? [])];
    if (from) {
      const at = chats.indexOf(from);
      if (at >= 0) chats.splice(at, 1);
    }
    if (to) {
      let low = 0;
      let high = chats.length;
      while (low < high) {
        const mid = (low + high) >>> 1;
        if (byMachineName(chats[mid]!, to) < 0) low = mid + 1;
        else high = mid;
      }
      chats.splice(low, 0, to);
    }
    if (chats.length) this.machines.set(host, chats);
    else this.machines.delete(host);
  }

  /// Rereads the whole list: the first, the first after one naming a session twice, and one that does (``setTwice``). It builds the index from nothing by the change path, so they never disagree, and tells every name reader.
  private setWhole(sessions: readonly AcpmuxSessionEntry[]): void {
    const ids = new Set<string>();
    for (const entry of sessions) {
      if (ids.has(entry.sessionId)) return this.setTwice(sessions);
      ids.add(entry.sessionId);
    }
    this.rows = new Map();
    this.candidates = new Map();
    this.formerCandidates = new Map();
    this.named = new Map();
    this.harnesses = new Map();
    this.hosts = new Map();
    this.runs = new Map();
    this.places = new Map();
    this.machines = new Map();
    this.ids = new Set();
    this.senders = new Map();
    this.nameFrom = new Map();
    this.nameSigs = new Map();
    this.nameCount = -1;
    this.namedKey = "";
    const gone: string[] = [];
    for (const id of this.infos.keys()) if (!ids.has(id)) gone.push(id);
    this.apply(gone, sessions, true);
  }

  /// A list naming a session twice (a peer's copy): every copy's names count and the later copy's fields win, which an id-keyed index can't say, so it is read whole. The next list without a copy rebuilds (``setWhole``).
  private setTwice(sessions: readonly AcpmuxSessionEntry[]): void {
    this.rows = undefined;
    const infos = new Map<string, SubsessionInfo>();
    const entries = new Map<string, AcpmuxSessionEntry>();
    let changed = false;
    // Rebuilt only when a chat changed what it reads (``nameFields``): status, unread, title or cost changes, most of what the pane sends, cost one entry's fields, not the list.
    const nameFrom = new Map<string, AcpmuxSessionEntry>();
    const nameSigs = new Map<string, string>();
    let names = sessions.length !== this.nameCount;
    for (const entry of sessions) {
      const id = entry.sessionId;
      const kept = this.nameFrom.get(id) === entry ? this.nameSigs.get(id) : undefined;
      const sig = kept ?? nameFields(entry);
      if (sig !== this.nameSigs.get(id)) names = true;
      nameFrom.set(id, entry);
      nameSigs.set(id, sig);
    }
    // A session replaced by another keeps the length; the ids' count shows it left.
    if (nameFrom.size !== this.nameFrom.size) names = true;
    // Listed twice, the later entry's names hide the earlier's: an alias can leave unseen.
    if (nameFrom.size !== sessions.length) names = true;
    this.nameFrom = nameFrom;
    this.nameSigs = nameSigs;
    this.nameCount = sessions.length;
    if (names) {
      const named = new Map<string, string>();
      const harnesses = new Map<string, string>();
      // A sender can arrive with only a name. Across peers two live chats can share it, and opening the first would show the wrong chat: a name resolves only for exactly one live session; archived chats are the fallback. Aliases of one session (full, short, peer's bare name) count once.
      const candidates = new Map<string, { live: Set<string>; archived: Set<string> }>();
      const addName = (name: string | undefined, entry: AcpmuxSessionEntry) => {
        const label = name?.trim();
        if (!label) return;
        let matches = candidates.get(label);
        if (!matches) candidates.set(label, (matches = { live: new Set(), archived: new Set() }));
        (entry.archived ? matches.archived : matches.live).add(entry.sessionId);
      };
      for (const entry of sessions) {
        addName(entry.name, entry);
        // The given name ("Mango", acpmux `displayName`) signs messages too.
        addName(entry.displayName, entry);
        addName(entry.shortName, entry);
        // A peer chat is listed `<peer>/<name>` but may sign bare; the bare alias is safe only if unique.
        const name = entry.name?.trim();
        const bare = entry.peer && name?.startsWith(`${entry.peer}/`) ? name.slice(entry.peer.length + 1) : undefined;
        addName(bare, entry);
      }
      // A former name (acpmux `formerNames`, "fka") names its chat where no chat has it now.
      const current = new Set(candidates.keys());
      for (const entry of sessions)
        for (const former of entry.formerNames ?? []) if (!current.has(former.trim())) addName(former, entry);
      for (const [name, matches] of candidates) {
        const active = matches.live.size ? matches.live : matches.archived;
        if (active.size === 1) named.set(name, active.values().next().value!);
      }
      const hosts = new Map<string, string>();
      const places = new Map<string, SenderPlace>();
      const runs = new Map<string, SenderRun>();
      const machines = new Map<string, MachineChat[]>();
      for (const entry of sessions) {
        if (entry.harness) harnesses.set(entry.sessionId, entry.harness);
        if (entry.model || entry.effort)
          runs.set(entry.sessionId, {
            ...(entry.model && { model: entry.model }),
            ...(entry.effort && { effort: entry.effort }),
          });
        const host = cloudHost(entry);
        if (host) hosts.set(entry.sessionId, host);
        if (host && listed(entry)) {
          // A peer's chat is listed `<machine>/<name>`; the machine menu already names the machine.
          const full = entry.name?.trim() || entry.displayTitle?.trim() || entry.sessionId;
          const name =
            full.startsWith(`${host}/`) && full.length > host.length + 1 ? full.slice(host.length + 1) : full;
          let chats = machines.get(host);
          if (!chats) machines.set(host, (chats = []));
          chats.push({ sessionId: entry.sessionId, name });
        }
        const cwd = entry.cwd?.trim();
        if (cwd || host) places.set(entry.sessionId, { ...(cwd && { cwd }), ...(host && { host }) });
      }
      // Reordering the list with the same identities and metadata must not notify every sender card.
      const ids = new Set<string>();
      const sortedIds: string[] = [];
      for (let i = 0; i < sessions.length; i += 1) {
        const sid = sessions[i]!.sessionId;
        if (!ids.has(sid)) {
          ids.add(sid);
          sortedIds.push(sid);
        }
      }
      sortedIds.sort();
      for (const chats of machines.values())
        chats.sort((a, b) => a.name.localeCompare(b.name) || (a.sessionId < b.sessionId ? -1 : 1));
      const mapKey = <T>(m: Map<string, T>, fmt: (v: T) => string) => {
        const entries = [...m].sort(([a], [b]) => (a < b ? -1 : a > b ? 1 : 0));
        let out = `${m.size}:`;
        for (let i = 0; i < entries.length; i += 1) {
          if (i > 0) out += ",";
          const [k, v] = entries[i]!;
          out += `${nf(k)}=${fmt(v)}`;
        }
        return out;
      };
      const sortedSessions = sessions
        .slice()
        .sort((a, b) => (a.sessionId < b.sessionId ? -1 : a.sessionId > b.sessionId ? 1 : 0));
      let sessionsKey = `${sessions.length}:`;
      for (let i = 0; i < sortedSessions.length; i += 1) {
        if (i > 0) sessionsKey += ";";
        const s = sortedSessions[i]!;
        sessionsKey += `${nf(s.sessionId)},${nf(s.name)},${nf(s.displayName)},${s.formerNames ? joinNf(s.formerNames) : "-"},${nf(iconKey(s.icon))},${nf(s.shortName)},${nf(s.peer)},${nf(s.harness)},${nf(s.host)},${nf(s.hostKind)},${nf(s.startedBy)},${nf(s.spawnedBy)}`;
      }
      const namedKey = [
        mapKey(named, nf),
        mapKey(harnesses, nf),
        mapKey(places, (v) => `${nf(v.cwd)},${nf(v.host)}`),
        mapKey(runs, (v) => `${nf(v.model)},${nf(v.effort)}`),
        mapKey(machines, (v) => {
          let out = `${v.length}:`;
          for (let i = 0; i < v.length; i += 1) {
            if (i > 0) out += ";";
            const c = v[i]!;
            out += `${nf(c.sessionId)},${nf(c.name)}`;
          }
          return out;
        }),
        joinNf(sortedIds),
        sessionsKey,
      ].join("|");
      const renamed = namedKey !== this.namedKey;
      this.named = named;
      this.ids = ids;
      this.harnesses = harnesses;
      this.hosts = hosts;
      if (renamed) {
        const senders = new Map<string, AcpmuxSessionEntry>();
        for (let i = 0; i < sessions.length; i += 1) {
          const entry = sessions[i]!;
          senders.set(entry.sessionId, entry);
        }
        this.senders = senders;
      }
      if (renamed) this.sendersView = undefined;
      if (renamed) this.places = places;
      if (renamed) this.runs = runs;
      if (renamed) this.machines = machines;
      this.namedKey = namedKey;
      if (renamed) this.notify(this.nameListeners);
    }
    for (const entry of sessions) {
      if (!entry.startedBy) continue;
      const id = entry.sessionId;
      const before = this.infos.get(id);
      let info: SubsessionInfo;
      if (before && this.entries.get(id) === entry) {
        info = before;
      } else {
        const next = subsessionInfo(entry);
        info = before && sameSubsessionInfo(before, next) ? before : next;
        if (info !== before) changed = true;
      }
      infos.set(id, info);
      entries.set(id, entry);
    }
    if (infos.size !== this.infos.size) changed = true;
    this.infos = infos;
    this.entries = entries;
    if (changed) this.notify(this.listeners);
  }

  /// The page is hidden: every index made from the list goes, the list stays (the pane's snapshot
  /// holds it). A hidden chat keeps its data and nothing derived from it, so 100 open chats do not
  /// each hold a name index over every listed chat (hq#21290). Lists set while released wait for
  /// ``restore``; a read while released makes the indexes again first, telling no one.
  release(): void {
    if (this.released) return;
    this.pending = this.last;
    this.released = true;
    this.infos = new Map();
    this.entries = new Map();
    this.senders = new Map();
    this.sendersView = undefined;
    this.named = new Map();
    this.harnesses = new Map();
    this.runs = new Map();
    this.hosts = new Map();
    this.places = new Map();
    this.machines = new Map();
    this.ids = new Set();
    this.rows = undefined;
    this.candidates = new Map();
    this.formerCandidates = new Map();
    this.namedKey = "";
    this.nameFrom = new Map();
    this.nameSigs = new Map();
    this.nameCount = -1;
    this.last = undefined;
  }

  /// The page shows again: the indexes are made from the latest list, and readers are told when a
  /// list came while it was hidden.
  restore(): void {
    if (!this.released) return;
    const dirty = this.dirty;
    this.rebuild();
    if (dirty) {
      this.notify(this.nameListeners);
      this.notify(this.listeners);
    }
  }

  private released = false;
  /// A list set while released (``dirty``), or the last one before it.
  private pending: readonly AcpmuxSessionEntry[] | undefined;
  private dirty = false;
  private quiet = false;

  private rebuild(): void {
    if (!this.released) return;
    this.released = false;
    this.dirty = false;
    const pending = this.pending;
    this.pending = undefined;
    if (!pending) return;
    this.quiet = true;
    try {
      this.set(pending);
    } finally {
      this.quiet = false;
    }
  }

  private notify(listeners: ReadonlySet<() => void>): void {
    if (this.quiet) return;
    for (const listener of listeners) listener();
  }

  get(sessionId: string): SubsessionInfo | undefined {
    this.rebuild();
    return this.infos.get(sessionId);
  }

  /// The listed chat named `name`, if one is.
  find(name: string): string | undefined {
    this.rebuild();
    return this.named.get(name.trim());
  }

  /// Whether the list has chat `sessionId` (any listed chat, not only a sub-session).
  has(sessionId: string): boolean {
    this.rebuild();
    return this.ids.has(sessionId);
  }

  harness(sessionId: string): string | undefined {
    this.rebuild();
    return this.harnesses.get(sessionId);
  }

  sender(sessionId: string): AcpmuxSessionEntry | undefined {
    this.rebuild();
    return this.senders.get(sessionId);
  }

  /// The model and effort listed chat `sessionId` runs on, when the list names them.
  run(sessionId: string): SenderRun | undefined {
    this.rebuild();
    return this.runs.get(sessionId);
  }

  /// The other machine listed chat `sessionId` runs on; undefined for this Mac's.
  host(sessionId: string): string | undefined {
    this.rebuild();
    return this.hosts.get(sessionId);
  }

  /// The listed chats on machine `host`, by name; none for this Mac's (no host). The same array
  /// until the list changes, so a reader can hand it to `useSyncExternalStore`.
  chatsOn(host: string): readonly MachineChat[] {
    this.rebuild();
    return this.machines.get(host) ?? NO_CHATS;
  }

  /// Where listed chat `sessionId` works: its folder, and the other machine it runs on.
  place(sessionId: string): SenderPlace | undefined {
    this.rebuild();
    return this.places.get(sessionId);
  }

  subscribeNames = (listener: () => void): (() => void) => {
    this.nameListeners.add(listener);
    return () => this.nameListeners.delete(listener);
  };

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };
}

/// Where the cards read sessions from, and how a click opens one beside this chat. Absent (a
/// gallery stage, a test), a card draws its name without its state and without a link.
export type Subsessions = {
  store: SubsessionStore;
  open(sessionId: string): void;
  /// Opens the chat that sent this one a message (its received line's chip): any listed chat, not
  /// only this chat's family; `open` when absent.
  openSender?(sessionId: string): void;
  /// Says the sender a received line's chip names is no chat acpmux lists (App.tsx: a notice line),
  /// so the click is never a silent no-op.
  senderMissing?(name: string): void;
};
export const SubsessionContext = createContext<Subsessions | null>(null);

const EMPTY = new SubsessionStore();

/// Session `sessionId`'s view, live while the component shows; undefined while the list does not
/// have it.
export function useSubsessionInfo(sessionId: string | undefined): SubsessionInfo | undefined {
  const store = useContext(SubsessionContext)?.store ?? EMPTY;
  const read = () => (sessionId ? store.get(sessionId) : undefined);
  return useSyncExternalStore(store.subscribe, read, read);
}

function createSubsessionInfosReader(
  store: SubsessionStore,
  sessionIds: readonly (string | undefined)[],
): () => readonly (SubsessionInfo | undefined)[] {
  let previous: readonly (SubsessionInfo | undefined)[] = [];
  return () => {
    const len = sessionIds.length;
    if (previous.length === len) {
      let changed = false;
      for (let i = 0; i < len; i += 1) {
        const id = sessionIds[i];
        const info = id ? store.get(id) : undefined;
        if (info !== previous[i]) {
          changed = true;
          break;
        }
      }
      if (!changed) return previous;
    }
    const next: (SubsessionInfo | undefined)[] = [];
    for (let i = 0; i < len; i += 1) {
      const id = sessionIds[i];
      next.push(id ? store.get(id) : undefined);
    }
    previous = next;
    return previous;
  };
}

/// A group's children from the same store as useSubsessionInfo. Keep the snapshot stable when
/// unrelated sessions change; subscribe once even when a group gains another start call.
export function useSubsessionInfos(
  sessionIds: readonly (string | undefined)[],
): readonly (SubsessionInfo | undefined)[] {
  const store = useContext(SubsessionContext)?.store ?? EMPTY;
  const read = useMemo(() => createSubsessionInfosReader(store, sessionIds), [store, sessionIds]);
  return useSyncExternalStore(store.subscribe, read, read);
}

/// Where a message's sender works: its folder (`cwd`), and the other machine it runs on (`host`,
/// undefined for this Mac's).
export type SenderPlace = { cwd?: string; host?: string };

/// The model and thinking effort a listed chat runs on (its sender's hover, IncomingMessageCard.tsx).
export type SenderRun = { model?: string; effort?: string };

/// A listed chat on another machine, as that machine's menu names it.
export type MachineChat = { sessionId: string; name: string };
const NO_CHATS: readonly MachineChat[] = [];

/// Where the chat a message came from works, while the list has it (subsessions.ts `place`).
export function useSenderPlace(sessionId: string | undefined): SenderPlace | undefined {
  const store = useContext(SubsessionContext)?.store ?? EMPTY;
  const read = () => (sessionId ? store.place(sessionId) : undefined);
  return useSyncExternalStore(store.subscribeNames, read, read);
}

/// The chat a message's sender is: its own id when the message gives one, else the listed chat
/// with its name (a message `acpmux send` sent from a shell names its sender only, a chat on
/// another machine its bare name), that chat's harness and the other machine it runs on. Undefined
/// while the list has neither.
export function useSenderChat(
  name: string,
  sessionId: string | undefined,
): {
  sessionId?: string;
  harness?: string;
  host?: string;
  run?: SenderRun;
  /// The name it was given (acpmux `displayName`) and the icon it set: a sender line shows them first.
  displayName?: string;
  icon?: HarnessIconSpec;
} {
  const store = useContext(SubsessionContext)?.store ?? EMPTY;
  // `name` may be the chat's id itself (a sender acpmux proved, incomingMessage.ts `lookup`).
  const readId = () => sessionId ?? (store.has(name.trim()) ? name.trim() : store.find(name));
  const id = useSyncExternalStore(store.subscribeNames, readId, readId);
  const readHarness = () => (id ? store.harness(id) : undefined);
  const harness = useSyncExternalStore(store.subscribeNames, readHarness, readHarness);
  const readHost = () => (id ? store.host(id) : undefined);
  const host = useSyncExternalStore(store.subscribeNames, readHost, readHost);
  const readRun = () => (id ? store.run(id) : undefined);
  const run = useSyncExternalStore(store.subscribeNames, readRun, readRun);
  const readEntry = () => (id ? store.sender(id) : undefined);
  const entry = useSyncExternalStore(store.subscribeNames, readEntry, readEntry);
  const displayName = entry?.displayName;
  const icon = entry?.icon;
  return {
    ...(id && { sessionId: id }),
    ...(harness && { harness }),
    ...(host && { host }),
    ...(run && { run }),
    ...(displayName && { displayName }),
    ...(icon && { icon }),
  };
}

/// The listed chats on machine `host`, live while the component shows.
export function useMachineChats(host: string): readonly MachineChat[] {
  const store = useContext(SubsessionContext)?.store ?? EMPTY;
  const read = () => store.chatsOn(host);
  return useSyncExternalStore(store.subscribeNames, read, read);
}

/** One identity path for preview cards and session lists. No body-text inference. */
export function useSenderIdentity(sender: SenderReference, viewerSessionId?: string): SenderIdentity {
  const store = useContext(SubsessionContext)?.store ?? EMPTY;
  const readId = () => sender.sessionId ?? store.find(sender.name);
  const id = useSyncExternalStore(store.subscribeNames, readId, readId);
  const read = () => (id ? store.sender(id) : undefined);
  const entry = useSyncExternalStore(store.subscribeNames, read, read);
  return useMemo(
    () =>
      resolveSenderIdentity(
        {
          name: sender.name,
          sessionId: sender.sessionId,
          relation: sender.relation,
          ...(sender.displayName && { displayName: sender.displayName }),
        },
        entry,
        viewerSessionId,
      ),
    [sender.name, sender.sessionId, sender.relation, sender.displayName, entry, viewerSessionId],
  );
}
