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

const firstLine = (text: string | undefined) =>
  text
    ?.split("\n")
    .map((line) => line.trim())
    .find(Boolean);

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
  const name = entry.shortName || entry.displayTitle || entry.title || entry.sessionId;
  // First title that is not its name or id: the display title is the session name (`lead/october-review`) when acpmux gave one, hiding the real title.
  const title = [entry.displayTitle, entry.title].find(
    (candidate) => candidate && candidate !== name && candidate !== entry.name && candidate !== entry.sessionId,
  );
  return {
    sessionId: entry.sessionId,
    ...(entry.harness ? { harness: entry.harness } : {}),
    name,
    ...(title ? { title } : {}),
    state,
    ...(state === "done" && entry.unread ? { unread: true as const } : {}),
    ...(entry.queued ? { queued: entry.queued } : {}),
    ...(state === "working" && entry.doing ? { doing: entry.doing } : {}),
    ...(state === "input" && entry.waitingOn ? { waiting: entry.waitingOn } : {}),
    ...(entry.waitsForSlot ? { slot: true as const } : {}),
    ...(entry.model ? { model: entry.model } : {}),
    ...(entry.effort ? { effort: entry.effort } : {}),
    ...(entry.startedBy ? { parent: entry.startedBy } : {}),
    ...(entry.lastMessage ? { lastMessage: entry.lastMessage } : {}),
    // Read via retryState.ts `sessionRetry`, which ignores them on a non-failed row.
    ...(entry.retry ? { retry: entry.retry } : {}),
    ...(entry.retryDeciding ? { retryDeciding: true as const } : {}),
    ...(state === "failed" && !entry.retry && entry.laneError ? { error: entry.laneError } : {}),
    // Only a stop of a sub-session its parent started resumes (hub/subsession_resume.rs).
    ...(state === "done" && entry.startedBy && entry.stoppedAt !== undefined ? { stoppedAt: entry.stoppedAt } : {}),
  };
}

/// What SubsessionStore's name index reads of a listed chat, as one string: an unchanged string leaves the index alone.
function nameFields(entry: AcpmuxSessionEntry): string {
  return JSON.stringify([
    entry.name,
    entry.displayName,
    entry.formerNames,
    iconKey(entry.icon),
    entry.shortName,
    entry.peer,
    entry.harness,
    entry.host,
    entry.hostKind,
    entry.startedBy,
    entry.spawnedBy,
    entry.archived ?? false,
    entry.model,
    entry.effort,
    entry.cwd,
    // Used only as another machine's chat name in its machine menu, when unnamed.
    cloudHost(entry) && !entry.name?.trim() ? entry.displayTitle : undefined,
    cloudHost(entry) ?? "",
    listed(entry),
  ]);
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
    const level = (children.get(parent) ?? [])
      .filter((entry) => !seen.has(entry.sessionId))
      .map((entry) => ({ entry, info: subsessionInfo(entry) }))
      .sort((a, b) => RANK[a.info.state] - RANK[b.info.state] || (b.entry.createdAt ?? 0) - (a.entry.createdAt ?? 0));
    for (const { entry, info } of level) {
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
  /// The chat's last copy in the list: what ``SubsessionStore.sender`` hands out.
  entry: AcpmuxSessionEntry;
  /// Every copy of it in list order: one, or more when peers list the same session (a chat moved to another
  /// machine is listed by the one it runs on and, closed, by the one it left).
  copies: readonly AcpmuxSessionEntry[];
  /// What the index read of the copies (``nameFields``); the same value changes nothing.
  sig: string;
  /// Names it answers to (``nameLabels``) as a live chat, and as an archived one: each copy counts as it is.
  labels: readonly string[];
  archivedLabels: readonly string[];
  /// Former names (acpmux `formerNames`, "fka"): each names it only where no chat has it now.
  formers: readonly string[];
  archivedFormers: readonly string[];
  harness?: string;
  host?: string;
  run?: SenderRun;
  place?: SenderPlace;
  /// Its lines in machines' menus: one per copy that has one.
  machines: readonly MachineLine[];
  /// What readers see of it: an equal key tells no name reader.
  key: string;
};

/// A chat's line in machine `host`'s menu.
type MachineLine = { host: string; chat: MachineChat };

/// Names a listed chat answers to: its name, given name ("Mango", acpmux `displayName`, which signs its messages), short name, and a peer chat's bare name (listed `<peer>/<name>` but may sign bare).
function nameLabels(entry: AcpmuxSessionEntry, labels: string[] = []): string[] {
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
function formerLabels(entry: AcpmuxSessionEntry, labels: string[] = []): string[] {
  for (const former of entry.formerNames ?? []) {
    const label = former.trim();
    if (label && !labels.includes(label)) labels.push(label);
  }
  return labels;
}

/// A machine menu's order: by name, then id.
const byMachineName = (a: MachineChat, b: MachineChat) =>
  a.name.localeCompare(b.name) || (a.sessionId < b.sessionId ? -1 : a.sessionId > b.sessionId ? 1 : 0);

/// What the index reads of a chat's copies, as one string (``nameFields`` of each).
function copiesSig(copies: readonly AcpmuxSessionEntry[]): string {
  return copies.length === 1 ? nameFields(copies[0]!) : JSON.stringify(copies.map(nameFields));
}

/// Whether two lists of one chat's copies hold the same objects in the same order.
function sameCopies(a: readonly AcpmuxSessionEntry[], b: readonly AcpmuxSessionEntry[]): boolean {
  if (a.length !== b.length) return false;
  for (let at = 0; at < a.length; at++) if (a[at] !== b[at]) return false;
  return true;
}

/// The index's row for one chat from its copies: every copy's names count, live or archived as that copy is;
/// the last copy that has a harness, machine, model or folder gives it; each copy listed on a machine is a line in
/// that machine's menu. One copy reads as that entry alone.
function nameRow(copies: readonly AcpmuxSessionEntry[], sig: string, before: NameRow | undefined): NameRow {
  const entry = copies[copies.length - 1]!;
  const id = entry.sessionId;
  const labels: string[] = [];
  const archivedLabels: string[] = [];
  const formers: string[] = [];
  const archivedFormers: string[] = [];
  const machines: MachineLine[] = [];
  let harness: string | undefined;
  let host: string | undefined;
  let run: SenderRun | undefined;
  let place: SenderPlace | undefined;
  for (const copy of copies) {
    nameLabels(copy, copy.archived ? archivedLabels : labels);
    formerLabels(copy, copy.archived ? archivedFormers : formers);
    if (copy.harness) harness = copy.harness;
    const copyHost = cloudHost(copy);
    if (copyHost) host = copyHost;
    if (copy.model || copy.effort)
      run = { ...(copy.model && { model: copy.model }), ...(copy.effort && { effort: copy.effort }) };
    const cwd = copy.cwd?.trim();
    if (cwd || copyHost) place = { ...(cwd && { cwd }), ...(copyHost && { host: copyHost }) };
    if (copyHost && listed(copy)) {
      // A peer's chat is listed `<machine>/<name>`; the machine menu already names the machine.
      const full = copy.name?.trim() || copy.displayTitle?.trim() || id;
      const name =
        full.startsWith(`${copyHost}/`) && full.length > copyHost.length + 1 ? full.slice(copyHost.length + 1) : full;
      const was = before?.machines[machines.length];
      machines.push(
        was?.host === copyHost && was.chat.name === name ? was : { host: copyHost, chat: { sessionId: id, name } },
      );
    }
  }
  const key = JSON.stringify([
    harness,
    host,
    run,
    place,
    machines.map((line) => [line.host, line.chat.name]),
    copies.map((copy) => [
      copy.name,
      copy.displayName,
      copy.formerNames,
      iconKey(copy.icon),
      copy.shortName,
      copy.peer,
      copy.host,
      copy.hostKind,
      copy.startedBy,
      copy.spawnedBy,
    ]),
  ]);
  const same = (a: unknown, b: unknown) => JSON.stringify(a) === JSON.stringify(b);
  return {
    entry,
    copies,
    sig,
    labels,
    archivedLabels,
    formers,
    archivedFormers,
    ...(harness && { harness }),
    ...(host && { host }),
    // An unchanged value keeps its object, so readers don't redraw.
    ...(run && { run: before?.run && same(before.run, run) ? before.run : run }),
    ...(place && { place: before?.place && same(before.place, place) ? before.place : place }),
    machines,
    key,
  };
}

export class SubsessionStore {
  private infos = new Map<string, SubsessionInfo>();
  private keys = new Map<string, string>();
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
  /// non visible thing even affect the renderer thread anyways?"; at 3,000 chats every new chat rebuilt the whole index on the main thread). A chat listed
  /// more than once (peers' copies of one session) is one row of its copies, so such a list patches like any other. Undefined until the first list.
  private rows: Map<string, NameRow> | undefined;
  private candidates = new Map<string, { live: Set<string>; archived: Set<string> }>();
  /// Chats each former name once belonged to; read only when no chat has it now.
  private formerCandidates = new Map<string, { live: Set<string>; archived: Set<string> }>();
  /// The list the last `set` got: one made from it in place (sessionIndex.ts `noteReplaced`) is patched at the replaced entries only.
  private last: readonly AcpmuxSessionEntry[] | undefined;
  /// Where in `last` each chat listed more than once sits; in place changes keep ids at their positions, so it holds for them.
  private copiesAt: ReadonlyMap<string, readonly number[]> | undefined;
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
    if (!this.rows) return this.setWhole(sessions);
    const change = this.changeSince(last, sessions, this.rows);
    this.copiesAt = change.copiesAt;
    this.apply(change.removed, change.upserts);
  }

  /// Removes `removed` from the index and puts in `upserts` (each a chat's copies), replacing what each put before: O(their names and fields). `renamed` tells every name reader even if no name moved (index rebuilt).
  private apply(
    removed: readonly string[],
    upserts: readonly (readonly AcpmuxSessionEntry[])[],
    renamed = false,
  ): void {
    let changed = false;
    const touched = new Set<string>();
    const rows = this.rows!;
    const index = (
      map: Map<string, { live: Set<string>; archived: Set<string> }>,
      labels: readonly string[],
      archived: boolean,
      id: string,
      add: boolean,
    ) => {
      for (const label of labels) {
        let matches = map.get(label);
        if (add) {
          if (!matches) map.set(label, (matches = { live: new Set(), archived: new Set() }));
          (archived ? matches.archived : matches.live).add(id);
        } else {
          if (!matches) continue;
          (archived ? matches.archived : matches.live).delete(id);
          if (!matches.live.size && !matches.archived.size) map.delete(label);
        }
        touched.add(label);
      }
    };
    const drop = (row: NameRow) => {
      const id = row.entry.sessionId;
      index(this.candidates, row.labels, false, id, false);
      index(this.candidates, row.archivedLabels, true, id, false);
      index(this.formerCandidates, row.formers, false, id, false);
      index(this.formerCandidates, row.archivedFormers, true, id, false);
      this.harnesses.delete(id);
      this.hosts.delete(id);
      this.runs.delete(id);
      this.places.delete(id);
      for (const line of row.machines) this.moveMachine(line.host, line.chat, undefined);
    };
    const add = (row: NameRow) => {
      const id = row.entry.sessionId;
      index(this.candidates, row.labels, false, id, true);
      index(this.candidates, row.archivedLabels, true, id, true);
      index(this.formerCandidates, row.formers, false, id, true);
      index(this.formerCandidates, row.archivedFormers, true, id, true);
      if (row.harness) this.harnesses.set(id, row.harness);
      if (row.host) this.hosts.set(id, row.host);
      if (row.run) this.runs.set(id, row.run);
      if (row.place) this.places.set(id, row.place);
      for (const line of row.machines) this.moveMachine(line.host, undefined, line.chat);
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
      this.keys.delete(id);
      this.entries.delete(id);
    }
    for (const copies of upserts) {
      const entry = copies[copies.length - 1]!;
      const id = entry.sessionId;
      const before = rows.get(id);
      if (before && sameCopies(before.copies, copies)) continue;
      const sig = copiesSig(copies);
      if (before?.sig === sig) {
        before.entry = entry;
        before.copies = copies;
      } else {
        // The senders map hands out entries only when names change.
        this.senders.set(id, entry);
        const row = nameRow(copies, sig, before);
        if (before) drop(before);
        else this.ids.add(id);
        add(row);
        rows.set(id, row);
        if (row.key !== before?.key) renamed = true;
      }
      // A sub-session's view is its last copy that a chat started.
      let started: AcpmuxSessionEntry | undefined;
      for (let at = copies.length - 1; at >= 0 && !started; at--) if (copies[at]!.startedBy) started = copies[at];
      if (!started) {
        if (this.infos.delete(id)) changed = true;
        this.keys.delete(id);
        this.entries.delete(id);
        continue;
      }
      if (this.entries.get(id) === started && this.infos.has(id)) continue;
      const next = subsessionInfo(started);
      const key = JSON.stringify(next);
      this.entries.set(id, started);
      if (this.keys.get(id) === key) continue;
      this.infos.set(id, next);
      this.keys.set(id, key);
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

  /// What changed from `last` to `sessions`: ids that left, and the copies of each chat new or not the indexed objects, with where `sessions` lists a chat more than once. O(changed) for a list made in place from the last (`noteReplaced`) or one adding new chats at the end, else one identity check per entry.
  private changeSince(
    last: readonly AcpmuxSessionEntry[] | undefined,
    sessions: readonly AcpmuxSessionEntry[],
    rows: ReadonlyMap<string, NameRow>,
  ): {
    removed: readonly string[];
    upserts: readonly (readonly AcpmuxSessionEntry[])[];
    copiesAt: ReadonlyMap<string, readonly number[]> | undefined;
  } {
    const copiesAt = this.copiesAt;
    const replaced = replacedSince(last, sessions);
    if (replaced) {
      // Same ids at the same positions: a replaced chat's other copies are where they were.
      const upserts: (readonly AcpmuxSessionEntry[])[] = [];
      const seen = new Set<string>();
      for (const at of replaced) {
        const id = sessions[at]!.sessionId;
        if (seen.has(id)) continue;
        seen.add(id);
        const positions = copiesAt?.get(id);
        upserts.push(positions ? positions.map((position) => sessions[position]!) : [sessions[at]!]);
      }
      return { removed: [], upserts, copiesAt };
    }
    // Chats listed after the last list (new ones): the earlier ones are the same objects, each listed once.
    if (last && !copiesAt && sessions.length > last.length && rows.size === last.length) {
      let at = 0;
      while (at < last.length && sessions[at] === last[at]) at++;
      if (at === last.length) {
        const added = sessions.slice(at);
        const ids = new Set(added.map((entry) => entry.sessionId));
        if (ids.size === added.length && added.every((entry) => !rows.has(entry.sessionId)))
          return { removed: [], upserts: added.map((entry) => [entry]), copiesAt: undefined };
      }
    }
    const first = new Map<string, number>();
    let copies: Map<string, number[]> | undefined;
    for (let at = 0; at < sessions.length; at++) {
      const id = sessions[at]!.sessionId;
      const was = first.get(id);
      if (was === undefined) {
        first.set(id, at);
        continue;
      }
      copies ??= new Map();
      const positions = copies.get(id);
      if (positions) positions.push(at);
      else copies.set(id, [was, at]);
    }
    const upserts: (readonly AcpmuxSessionEntry[])[] = [];
    let added = 0;
    for (const [id, at] of first) {
      const row = rows.get(id);
      if (!row) added += 1;
      const positions = copies?.get(id);
      if (positions) {
        const listed = positions.map((position) => sessions[position]!);
        if (!row || !sameCopies(row.copies, listed)) upserts.push(listed);
      } else {
        const entry = sessions[at]!;
        if (row?.entry !== entry || row.copies.length !== 1) upserts.push([entry]);
      }
    }
    const removed: string[] = [];
    if (rows.size + added !== first.size) for (const id of rows.keys()) if (!first.has(id)) removed.push(id);
    return { removed, upserts, copiesAt: copies };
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

  /// Reads the whole list: the first, and the first after the page showed again (``release``). It builds the index from nothing by the change path, so they never disagree, and tells every name reader.
  private setWhole(sessions: readonly AcpmuxSessionEntry[]): void {
    const rows = new Map<string, NameRow>();
    this.rows = rows;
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
    this.copiesAt = undefined;
    const change = this.changeSince(undefined, sessions, rows);
    this.copiesAt = change.copiesAt;
    const listed = new Set(change.upserts.map((copies) => copies[0]!.sessionId));
    const gone = [...this.infos.keys()].filter((id) => !listed.has(id));
    this.apply(gone, change.upserts, true);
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
    this.keys = new Map();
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
    this.copiesAt = undefined;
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

/// A group's children from the same store as useSubsessionInfo. Keep the snapshot stable when
/// unrelated sessions change; subscribe once even when a group gains another start call.
export function useSubsessionInfos(
  sessionIds: readonly (string | undefined)[],
): readonly (SubsessionInfo | undefined)[] {
  const store = useContext(SubsessionContext)?.store ?? EMPTY;
  const read = useMemo(() => {
    let previous: readonly (SubsessionInfo | undefined)[] = [];
    return () => {
      const next = sessionIds.map((id) => (id ? store.get(id) : undefined));
      if (next.length !== previous.length || next.some((info, index) => info !== previous[index])) previous = next;
      return previous;
    };
  }, [store, sessionIds]);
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
