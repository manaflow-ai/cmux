// What a session reference's hover card says (SessionHoverCard.tsx), the way a row of Claude Code
// desktop's PR list does: the title, then the status line (the status, then `· repo #N`), then what
// it is doing now (its running turn's step, what it waits on you for, else its latest reply's line),
// then where it runs (its folder, then its cloud machine, worktree or branch) and when it last
// changed. Leo, 2026-11-05, on Claude desktop's card (a status pill, the project and "now"):
// "the metadata.... ehh..": the card says what is useful about the session, not only where it is.
// The pane keeps it in one small store fed from the session list, so a chip in a reply reads the
// session's current state when its card opens, and a reply never redraws because a session changed.
import { useCallback, useSyncExternalStore } from "react";
import {
  type AcpmuxSessionEntry,
  type SessionWaiting,
  activityTime,
  cloudHost,
  listed,
  projectLabel,
  sessionPlace,
} from "../sessionList";
import { replacedSince } from "../sessionIndex";
import {
  MIN_TITLE_MENTION,
  type SessionMention,
  type SessionStatus,
  type StartedPullRequests,
  type StartedSession,
  sessionStatus,
  startedPullRequests,
  startedState,
} from "./startedSessions";

export type SessionHoverInfo = {
  sessionId: string;
  title: string;
  /// What its status line leads with, as on a started chat's row (``sessionStatus``).
  status: SessionStatus;
  /// Its pull requests, as its row names them (``startedPullRequests``).
  pullRequests?: StartedPullRequests;
  /// Where it runs, for the meta line: its folder, then its cloud machine, worktree or branch
  /// (``sessionPlace``). Absent without a folder.
  meta?: string[];
  /// What its running turn does now (acpmux `doing`), absent while it runs nothing.
  doing?: string;
  /// What it waits on the person for, while it does (acpmux `waitingOn`).
  waiting?: SessionWaiting;
  /// A line of its latest reply, for a chat that runs nothing and waits on nobody.
  preview?: string;
  /// When the person or its agent last did something in it (``activityTime``), epoch ms.
  changedAt?: number;
};

/// One line of `text`: its first non-empty line, trimmed; undefined when it has none.
function oneLine(text: string | undefined): string | undefined {
  if (!text) return undefined;
  let start = 0;
  const len = text.length;
  while (start < len) {
    const nl = text.indexOf("\n", start);
    if (nl < 0) {
      const trimmed = (start === 0 ? text : text.slice(start)).trim();
      return trimmed || undefined;
    }
    const trimmed = text.slice(start, nl).trim();
    if (trimmed) return trimmed;
    start = nl + 1;
  }
  return undefined;
}

export function hoverInfo(entry: AcpmuxSessionEntry): SessionHoverInfo {
  const pullRequests = startedPullRequests(entry);
  const place = sessionPlace(entry)?.label;
  const meta = entry.cwd ? (place ? [projectLabel(entry.cwd), place] : [projectLabel(entry.cwd)]) : undefined;
  const doing = oneLine(entry.doing);
  const waiting = doing ? undefined : entry.waitingOn;
  const preview = doing || waiting ? undefined : oneLine(entry.preview ?? entry.lastMessage);
  const changedAt = activityTime(entry);
  const info: SessionHoverInfo = {
    sessionId: entry.sessionId,
    title: entry.displayTitle || entry.title || entry.sessionId,
    status: sessionStatus(startedState(entry), entry.unread, pullRequests),
  };
  if (pullRequests) info.pullRequests = pullRequests;
  if (meta) info.meta = meta;
  if (doing) info.doing = doing;
  if (waiting) info.waiting = waiting;
  if (preview) info.preview = preview;
  if (changedAt) info.changedAt = changedAt;
  return info;
}

/// The shortest session id of a chat this chat did not start that a reply's text links: a full
/// acpmux id (a UUID), never a word or a short name that happens to be one.
export const MIN_ID_MENTION = 16;
const MIN_LINKED_ID_LEN = Math.max(MIN_ID_MENTION, MIN_TITLE_MENTION);

/// The mentions of every listed session but `chatId` by its full id, after `mentions` (the chats this
/// chat started, by title and id) and without repeating one of theirs. Longest first.
export function withSessionIds(
  mentions: readonly SessionMention[],
  sessions: readonly AcpmuxSessionEntry[],
  chatId: string | undefined,
): SessionMention[] {
  if (mentions.length === 0 && sessions.length === 0) return [];
  const named = new Set<string>();
  const out: SessionMention[] = [];
  for (let i = 0; i < mentions.length; i += 1) {
    const mention = mentions[i]!;
    named.add(mention.text);
    out.push(mention);
  }
  for (let i = 0; i < sessions.length; i += 1) {
    const entry = sessions[i]!;
    const id = entry.sessionId;
    if (id === chatId || id.length < MIN_LINKED_ID_LEN || named.has(id) || !listed(entry)) continue;
    named.add(id);
    out.push({ text: id, sessionId: id, title: entry.displayTitle || entry.title || id, state: startedState(entry) });
  }
  if (out.length > 1) out.sort((a, b) => b.text.length - a.text.length);
  return out;
}

/// Stable identity key for started-session mention chips (`App.tsx`). Tracks only the started
/// children's chip fields and other sessions' ids so unrelated list churn does not rebuild mentions.
export function startedMentionsKey(
  startedOn: boolean,
  started: readonly StartedSession[],
  otherIds: readonly SessionMention[],
): string {
  if (!startedOn) return "0";
  let key = "1";
  for (let i = 0; i < started.length; i += 1) {
    const child = started[i]!;
    key += `\0${child.sessionId}\x1f${child.title ?? ""}\x1f${child.named ? "1" : "0"}\x1f${child.state}`;
  }
  key += "\x1e";
  for (let i = 0; i < otherIds.length; i += 1) {
    key += `\0${otherIds[i]!.sessionId}`;
  }
  return key;
}

/// The sessions' hover cards by id, which components read with ``useSessionHoverInfo``.
/// The key an outside agent's link finds its chat by (`cmux://agent/<harness>/<session>`): the
/// harness and the harness's own session id.
export const agentLinkKey = (harness: string, agentSessionId: string) => `${harness}/${agentSessionId}`;

/// Whether two id maps say the same thing.
function sameEntries(a: ReadonlyMap<string, string>, b: ReadonlyMap<string, string>): boolean {
  if (a.size !== b.size) return false;
  for (const [key, value] of a) {
    if (b.get(key) !== value) return false;
  }
  return true;
}

const sameJsonNumber = (a: number | undefined, b: number | undefined): boolean =>
  a === b || (typeof a === "number" && typeof b === "number" && !Number.isFinite(a) && !Number.isFinite(b));

function sameWaiting(a: SessionWaiting | undefined, b: SessionWaiting | undefined): boolean {
  if (a === b) return true;
  if (!a || !b || a.on !== b.on) return false;
  return (a.on === "question" ? a.prompt : undefined) === (b.on === "question" ? b.prompt : undefined);
}

function sameStringList(a: readonly string[] | undefined, b: readonly string[] | undefined): boolean {
  if (a === b) return true;
  if (!a || !b || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function samePullRequests(a: StartedPullRequests | undefined, b: StartedPullRequests | undefined): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  if (
    !sameJsonNumber(a.count, b.count) ||
    !sameJsonNumber(a.number, b.number) ||
    a.repo !== b.repo ||
    a.tone !== b.tone
  )
    return false;
  const ao = a.others;
  const bo = b.others;
  if (ao === bo) return true;
  if (!ao || !bo || ao.length !== bo.length) return false;
  for (let i = 0; i < ao.length; i += 1) {
    const x = ao[i]!;
    const y = bo[i]!;
    if (!sameJsonNumber(x.number, y.number) || x.repo !== y.repo) return false;
  }
  return true;
}

function sameHoverInfo(a: SessionHoverInfo | undefined, b: SessionHoverInfo): boolean {
  if (a === b) return true;
  if (!a) return false;
  return (
    a.sessionId === b.sessionId &&
    a.title === b.title &&
    a.status === b.status &&
    a.doing === b.doing &&
    a.preview === b.preview &&
    sameJsonNumber(a.changedAt, b.changedAt) &&
    sameWaiting(a.waiting, b.waiting) &&
    sameStringList(a.meta, b.meta) &&
    samePullRequests(a.pullRequests, b.pullRequests)
  );
}

function sameAgentLink(prev: AcpmuxSessionEntry | undefined, next: AcpmuxSessionEntry): boolean {
  const prevHas = Boolean(prev?.harness && prev.agentSessionId);
  const nextHas = Boolean(next.harness && next.agentSessionId);
  if (prevHas !== nextHas) return false;
  if (!prevHas) return true;
  if (prev!.harness === next.harness && prev!.agentSessionId === next.agentSessionId) return true;
  return agentLinkKey(prev!.harness!, prev!.agentSessionId!) === agentLinkKey(next.harness!, next.agentSessionId!);
}

export class SessionHoverStore {
  private infos = new Map<string, SessionHoverInfo>();
  /// Each listed chat by its agent link key (``agentLinkKey``), built with the cards: a pasted
  /// agent link finds its chat in one lookup however many chats are listed.
  private agents = new Map<string, string>();
  /// Agent link keys shared by two or more listed chats: only these need a fallback scan on remove.
  private sharedAgents = new Set<string>();
  /// Each listed chat by its harness's own session id alone: a cmux.com agent link may name the
  /// session with no harness (`?session=`), which is that id, never an acpmux one.
  private agentSessions = new Map<string, string>();
  /// Harness session ids shared by two or more listed chats: only these need a fallback scan on remove.
  private sharedAgentSessions = new Set<string>();
  /// The machine each chat on another machine runs on, as the session list names it.
  private hosts = new Map<string, string>();
  /// The entry each card was made from: the pane keeps an unchanged session's entry object
  /// (direct.ts `sessionEntryList`), so an entry seen last time keeps its card and key unread, and
  /// one session's change costs one card, not one per listed chat.
  private from = new Map<string, AcpmuxSessionEntry>();
  /// The list the last `set` was given: a list made from it in place (sessionIndex.ts `noteReplaced`)
  /// is patched at the replaced entries only, with no lookup per listed chat.
  private last: readonly AcpmuxSessionEntry[] | undefined;
  /// The entries in the last list, a session listed twice counted twice: with ``from``'s size it
  /// shows a list that held a duplicate, which the patch path cannot read.
  private count = -1;
  /// The last list's ids in order: the agent-link indexes take the first chat that matches, so a
  /// reordered list rebuilds them.
  private order: string[] = [];
  private readonly listeners = new Set<() => void>();

  /// Replaces the cards with `sessions`'; a card whose content did not change keeps its object.
  set(sessions: readonly AcpmuxSessionEntry[]): void {
    if (this.released) {
      this.dirty ||= sessions !== this.pending;
      this.pending = sessions;
      return;
    }
    const last = this.last;
    this.last = sessions;
    if (this.patch(sessions, replacedSince(last, sessions))) return;
    if (last && this.append(last, sessions)) return;
    if (last && this.remove(last, sessions)) return;
    const infos = new Map<string, SessionHoverInfo>();
    const agents = new Map<string, string>();
    const sharedAgents = new Set<string>();
    const agentSessions = new Map<string, string>();
    const sharedAgentSessions = new Set<string>();
    const hosts = new Map<string, string>();
    const from = new Map<string, AcpmuxSessionEntry>();
    const order: string[] = [];
    let changed = false;
    for (let i = 0; i < sessions.length; i += 1) {
      const entry = sessions[i]!;
      const id = entry.sessionId;
      order.push(id);
      const agent = entry.harness && entry.agentSessionId ? agentLinkKey(entry.harness, entry.agentSessionId) : "";
      if (agent) {
        if (!agents.has(agent)) agents.set(agent, id);
        else sharedAgents.add(agent);
      }
      if (entry.agentSessionId) {
        if (!agentSessions.has(entry.agentSessionId)) agentSessions.set(entry.agentSessionId, id);
        else sharedAgentSessions.add(entry.agentSessionId);
      }
      // This Mac's chats name no machine: only another machine's chat says where it runs.
      const host = cloudHost(entry);
      if (host) hosts.set(id, host);
      from.set(id, entry);
      const prevEntry = this.from.get(id);
      const prevInfo = this.infos.get(id);
      if (prevEntry === entry && prevInfo !== undefined) {
        infos.set(id, prevInfo);
        continue;
      }
      const info = hoverInfo(entry);
      const kept =
        prevInfo !== undefined &&
        sameHoverInfo(prevInfo, info) &&
        sameAgentLink(prevEntry, entry) &&
        (prevEntry ? (cloudHost(prevEntry) ?? "") : "") === (host ?? "")
          ? prevInfo
          : undefined;
      if (!kept) changed = true;
      infos.set(id, kept ?? info);
    }
    // A page can list a session twice: the count that matters is of ids, not of entries.
    if (infos.size !== this.infos.size) changed = true;
    // A reorder can move which chat an agent link opens with no card changing: a link reads these.
    if (!changed && (!sameEntries(agents, this.agents) || !sameEntries(agentSessions, this.agentSessions)))
      changed = true;
    this.infos = infos;
    this.agents = agents;
    this.sharedAgents = sharedAgents;
    this.agentSessions = agentSessions;
    this.sharedAgentSessions = sharedAgentSessions;
    this.hosts = hosts;
    this.from = from;
    this.count = sessions.length;
    this.order = order;
    if (changed) this.notify();
  }

  /// The same sessions as last time, some of them changed: only the changed ones' cards are made
  /// again, in place. False (nothing done) when a session came or went, a page lists one twice, or a
  /// change moved what the link indexes read (its agent link, its machine): `set` rebuilds them.
  private patch(sessions: readonly AcpmuxSessionEntry[], replaced?: readonly number[]): boolean {
    if (sessions.length !== this.from.size || sessions.length !== this.count) return false;
    const changed: AcpmuxSessionEntry[] = [];
    if (replaced) {
      // A recorded in-place change keeps every id where it was, so only the replaced entries are read.
      const seen = replaced.length > 1 ? new Set<string>() : undefined;
      for (let i = 0; i < replaced.length; i += 1) {
        const entry = sessions[replaced[i]!]!;
        const id = entry.sessionId;
        const before = this.from.get(id);
        // Equal length with every id known can still hide one listed twice in place of another.
        if (!before || (seen && seen.has(id))) return false;
        if (seen) seen.add(id);
        if (before === entry) continue;
        if (
          before.harness !== entry.harness ||
          before.agentSessionId !== entry.agentSessionId ||
          cloudHost(before) !== cloudHost(entry)
        )
          return false;
        changed.push(entry);
      }
    } else {
      for (let at = 0; at < sessions.length; at += 1) {
        const entry = sessions[at]!;
        const id = entry.sessionId;
        if (id !== this.order[at]) return false;
        const before = this.from.get(id);
        if (!before) return false;
        if (before === entry) continue;
        if (
          before.harness !== entry.harness ||
          before.agentSessionId !== entry.agentSessionId ||
          cloudHost(before) !== cloudHost(entry)
        )
          return false;
        changed.push(entry);
      }
    }
    let notify = false;
    for (let i = 0; i < changed.length; i += 1) {
      const entry = changed[i]!;
      const id = entry.sessionId;
      this.from.set(id, entry);
      const info = hoverInfo(entry);
      if (sameHoverInfo(this.infos.get(id), info)) continue;
      this.infos.set(id, info);
      notify = true;
    }
    if (notify) this.notify();
    return true;
  }

  /// The page is hidden: the cards and link indexes go, the list they are made from stays (the
  /// pane's snapshot holds it). A hidden chat keeps its data and nothing derived from it, so 100 open
  /// chats do not each hold a card per listed chat (hq#21290). Lists set while released wait for
  /// ``restore``; a read while released makes the cards again first, telling no one.
  release(): void {
    if (this.released) return;
    this.pending = this.last;
    this.released = true;
    this.infos = new Map();
    this.agents = new Map();
    this.sharedAgents = new Set();
    this.agentSessions = new Map();
    this.sharedAgentSessions = new Set();
    this.hosts = new Map();
    this.from = new Map();
    this.last = undefined;
    this.count = -1;
    this.order = [];
  }

  /// The page shows again: the cards are made from the latest list, and readers are told when a list
  /// came while it was hidden.
  restore(): void {
    if (!this.released) return;
    const dirty = this.dirty;
    this.rebuild();
    if (dirty) this.notify();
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

  private notify(): void {
    if (this.quiet) return;
    for (const listener of this.listeners) listener();
  }

  /// `last` with chats listed after it (a new chat, a sub-agent started): only the new chats' cards are
  /// made, and the agent-link indexes, which take the first chat that matches, keep every earlier one.
  /// O(list) identity checks and O(new) reads, where `set` would read the whole list again. False
  /// (nothing done) when the earlier entries are not the same objects in the same places, or a new
  /// chat is one already listed.
  private append(last: readonly AcpmuxSessionEntry[], sessions: readonly AcpmuxSessionEntry[]): boolean {
    if (sessions.length <= last.length || last.length !== this.count || this.count !== this.from.size) return false;
    for (let at = 0; at < last.length; at++) if (sessions[at] !== last[at]) return false;
    const seen = sessions.length - last.length > 1 ? new Set<string>() : undefined;
    for (let at = last.length; at < sessions.length; at += 1) {
      const id = sessions[at]!.sessionId;
      if (this.from.has(id) || (seen && seen.has(id))) return false;
      if (seen) seen.add(id);
    }
    for (let at = last.length; at < sessions.length; at += 1) {
      const entry = sessions[at]!;
      const id = entry.sessionId;
      const agent = entry.harness && entry.agentSessionId ? agentLinkKey(entry.harness, entry.agentSessionId) : "";
      if (agent) {
        if (!this.agents.has(agent)) this.agents.set(agent, id);
        else this.sharedAgents.add(agent);
      }
      if (entry.agentSessionId) {
        if (!this.agentSessions.has(entry.agentSessionId)) this.agentSessions.set(entry.agentSessionId, id);
        else this.sharedAgentSessions.add(entry.agentSessionId);
      }
      const host = cloudHost(entry);
      if (host) this.hosts.set(id, host);
      const info = hoverInfo(entry);
      this.from.set(id, entry);
      this.infos.set(id, info);
      this.order.push(id);
    }
    this.count = sessions.length;
    this.notify();
    return true;
  }

  /// `last` with one or more chats gone (a chat deleted or purged from the list): only the removed
  /// chats leave the maps, and every kept chat keeps its card, key and map slot unread. O(list)
  /// identity checks and O(removed) deletes, where `set` would allocate and refill six maps over the
  /// whole list. False (nothing done) when any remaining entry is not the same object in the same
  /// relative order.
  private remove(last: readonly AcpmuxSessionEntry[], sessions: readonly AcpmuxSessionEntry[]): boolean {
    if (sessions.length >= last.length || last.length !== this.count || this.count !== this.from.size) return false;
    let kept = 0;
    const removed: AcpmuxSessionEntry[] = [];
    for (let at = 0; at < last.length; at += 1) {
      const entry = last[at]!;
      if (kept < sessions.length && sessions[kept] === entry) kept += 1;
      else removed.push(entry);
    }
    if (kept !== sessions.length) return false;
    let missingAgents: Set<string> | undefined;
    let missingAgentSessions: Set<string> | undefined;
    for (const entry of removed) {
      const id = entry.sessionId;
      this.from.delete(id);
      this.infos.delete(id);
      this.hosts.delete(id);
      if (entry.harness && entry.agentSessionId) {
        const agent = agentLinkKey(entry.harness, entry.agentSessionId);
        if (this.agents.get(agent) === id) {
          this.agents.delete(agent);
          if (this.sharedAgents.has(agent)) (missingAgents ??= new Set()).add(agent);
        }
      }
      if (entry.agentSessionId && this.agentSessions.get(entry.agentSessionId) === id) {
        this.agentSessions.delete(entry.agentSessionId);
        if (this.sharedAgentSessions.has(entry.agentSessionId))
          (missingAgentSessions ??= new Set()).add(entry.agentSessionId);
      }
    }
    // A removed chat may have been the first owner of a shared harness session id: restore the first
    // remaining chat that matches, preserving `set`'s first-in-list rule.
    if (missingAgents || missingAgentSessions) {
      for (let at = 0; at < sessions.length; at += 1) {
        const entry = sessions[at]!;
        if (missingAgents && entry.harness && entry.agentSessionId) {
          const agent = agentLinkKey(entry.harness, entry.agentSessionId);
          if (missingAgents.has(agent)) {
            this.agents.set(agent, entry.sessionId);
            missingAgents.delete(agent);
          }
        }
        if (missingAgentSessions && entry.agentSessionId && missingAgentSessions.has(entry.agentSessionId)) {
          this.agentSessions.set(entry.agentSessionId, entry.sessionId);
          missingAgentSessions.delete(entry.agentSessionId);
        }
        if ((missingAgents?.size ?? 0) === 0 && (missingAgentSessions?.size ?? 0) === 0) break;
      }
    }
    const order: string[] = [];
    for (let at = 0; at < sessions.length; at += 1) order.push(sessions[at]!.sessionId);
    this.order = order;
    this.count = sessions.length;
    this.notify();
    return true;
  }

  get(sessionId: string): SessionHoverInfo | undefined {
    this.rebuild();
    return this.infos.get(sessionId);
  }

  /// The listed chat an agent link names (``agentLinkKey``), or undefined.
  byAgent(harness: string, agentSessionId: string): string | undefined {
    this.rebuild();
    return this.agents.get(agentLinkKey(harness, agentSessionId));
  }

  /// The listed chat whose harness's own session id is `agentSessionId`, whatever its harness.
  byAgentSession(agentSessionId: string): string | undefined {
    this.rebuild();
    return this.agentSessions.get(agentSessionId);
  }

  /// The harness listed chat `sessionId` runs (`claude`, `codex`), as the session list names it.
  harness(sessionId: string): string | undefined {
    this.rebuild();
    return this.from.get(sessionId)?.harness || undefined;
  }

  /// The machine chat `sessionId` runs on, as the session list names it.
  host(sessionId: string): string | undefined {
    this.rebuild();
    return this.hosts.get(sessionId);
  }

  subscribe = (listener: () => void): (() => void) => {
    this.listeners.add(listener);
    return () => this.listeners.delete(listener);
  };
}

/// Session `sessionId`'s card from `store`, live while the component shows; undefined while the
/// store does not know it.
export function useSessionHoverInfo(store: SessionHoverStore, sessionId: string): SessionHoverInfo | undefined {
  const getSnapshot = useCallback(() => store.get(sessionId), [store, sessionId]);
  return useSyncExternalStore(store.subscribe, getSnapshot, getSnapshot);
}
