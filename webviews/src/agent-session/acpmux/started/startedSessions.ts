// The chats this chat's agent started (acpmux `spawnedBy`, set when its agent runs `acpmux new`),
// as one card in its transcript (StartedSessionCard.tsx), the way Claude Code desktop's Changes
// card lists pull requests: a row for each chat, its title over its status and pull request, and a
// chevron that opens it. Behind the `started-session-cards` experiment, off by default.
//
// The card belongs to the turn its chats were started in (the last prompt made before the child's
// `createdAt`; rows and `createdAt` both come from the daemon's clock) and draws at that turn's end,
// after its reply and before its summary, so it reads after the text that names its chats and
// under the turn's fold line (conversation/turns.ts).
import { experimentArm } from "../../../experiments/experiment";
import type { AcpmuxRow } from "../model";
import { type AcpmuxSessionEntry, type SessionPullRequest, sessionMark } from "../sessionList";
import { sessionIndex } from "../sessionIndex";
import { keptPrefix, noteKeptPrefix, PrefixFlatCache } from "../conversation/prefixFlatMap";
import type { RetryState } from "../subagents/retryState";
import { startedSessionCards } from "./startedSessions.experiment";

/// The row kind of one or more started chats' cards, drawn together where they were started.
export const STARTED_SESSIONS = "startedSessions";

/// Whether started chats draw as cards (the experiment's `on` arm).
export const startedCardsShown = (): boolean => experimentArm(startedSessionCards) === "on";

/// What a started chat's dot says: its turn runs, it waits on the person, its turn failed (or its
/// agent went away), or it is idle.
export type StartedState = "running" | "waiting" | "failed" | "idle";

/// A started chat's pull requests, the way Claude Code's PR rows name one: `repo #N` and its status.
/// `number` and `tone` are those of the one PR acpmux reads the state of (the chat folder's branch
/// PR); without one, the newest recorded URL (`pullRequests`, the `gh pr create` calls acpmux
/// recorded) names it and `tone` is `unknown`. `repo` is the repository's name, from a recorded URL
/// of that number. `count` is every PR the chat opened; `others` names each one but that PR, newest
/// first, so the status line draws every pull request on its own instead of a "+N" count.
export type StartedPullRequests = {
  count: number;
  number: number;
  repo?: string;
  tone: "ready" | "open" | "draft" | "failing" | "merged" | "closed" | "unknown";
  others?: StartedPullRequestName[];
};

/// One pull request a chat opened: `repo #N`, or `#N` when its repository is not known.
export type StartedPullRequestName = { number: number; repo?: string };

export type StartedSession = {
  sessionId: string;
  title: string;
  state: StartedState;
  /// Its last turn ended and nobody has looked at it yet.
  unread?: boolean;
  pullRequests?: StartedPullRequests;
  /// When acpmux made the chat; places its card. Absent from an older acpmux: the card goes last.
  createdAt?: number;
  /// The title is one the chat was given (its title or name), not the first prompt or "New chat"
  /// standing in for one: only then can a reply name it by title.
  named?: boolean;
  /// A sub-session acpmux holds until its chat's running limit has a free slot (`waitsForSlot`).
  waitsForSlot?: boolean;
  /// What its running turn does now (acpmux's doing line, sessionList.ts `doingLine`), for the tray;
  /// only with `doing` asked for, so the transcript's cards do not redraw on each of its calls.
  doing?: string;
  /// The tool part of `doing` (sessionList.ts `doingTool`), with it.
  doingTool?: string;
  /// acpmux's retry of its failed turn while one waits (retryState.ts ``sessionRetry``).
  retry?: RetryState;
  /// The harness it runs (`claude`, `codex`, a profile), whose mark its rows draw.
  harness?: string;
  /// The chat's agent started it with its `start_session` tool (acpmux `startedBy`, hub/subsessions.rs):
  /// one of the chat's own sub-sessions. A lane a coordinator dispatched (`sessions new`, `acpmux new`
  /// from its shell, tagged `mux.parent`) has a lineage parent (`spawnedBy`) but no `startedBy`.
  subsession?: boolean;
  /// When its last turn ended stopped, for a sub-session that is idle: its rows say "Stopped" and
  /// offer Resume (subagents/resumeState.ts ``subsessionResumeRow``).
  stoppedAt?: number;
};

export function startedState(entry: AcpmuxSessionEntry): StartedState {
  const mark = sessionMark(entry, false);
  if (mark === "input" || entry.status === "waiting") return "waiting";
  if (mark === "running" || entry.status === "running") return "running";
  if (mark === "error") return "failed";
  return "idle";
}

const PR_URL = /^https:\/\/github\.com\/([^/\s]+\/[^/\s]+)\/pull\/(\d+)(?:[/?#]|$)/i;

/// The badge of a chat's pull requests: each counted once, whether acpmux recorded its URL, reads it
/// as the folder's branch PR, or both.
export function startedPullRequests(entry: AcpmuxSessionEntry): StartedPullRequests | undefined {
  const rawUrls = entry.pullRequestUrls;
  const branch = entry.pullRequest;
  if ((!rawUrls || rawUrls.length === 0) && !branch) return undefined;
  // `owner/repo#N` (lowercase) to the repository's name as written.
  const recorded = new Map<string, { repo: string; number: number }>();
  if (rawUrls) {
    for (let i = 0; i < rawUrls.length; i += 1) {
      const match = PR_URL.exec(rawUrls[i]!);
      if (!match) continue;
      const number = Number(match[2]);
      const fullRepo = match[1]!;
      const key = `${fullRepo.toLowerCase()}#${number}`;
      if (!recorded.has(key)) {
        const slash = fullRepo.indexOf("/");
        recorded.set(key, { repo: fullRepo.slice(slash + 1), number });
      }
    }
  }
  const urls = [...recorded.values()];
  // The branch PR carries a number only: a recorded URL with that number is the same one. When
  // recorded URLs in more than one repository have that number, it is one of them, but which is
  // not known, so the badge names no repository.
  let sameCount = 0;
  let singleSame: { repo: string; number: number } | undefined;
  if (branch) {
    for (let i = 0; i < urls.length; i += 1) {
      const pr = urls[i]!;
      if (pr.number === branch.number) {
        sameCount += 1;
        singleSame = pr;
      }
    }
  }
  const count = urls.length + (branch && sameCount === 0 ? 1 : 0);
  if (count === 0) return undefined;
  const named = branch ? (sameCount === 1 ? singleSame : undefined) : urls[urls.length - 1];
  // Every other one, newest first. A branch PR whose number more than one repository has stands
  // for one of them (unnamed), so one of those is left out to keep the count.
  const others: StartedPullRequestName[] = [];
  let dropOneBranch = sameCount > 1;
  for (let i = urls.length - 1; i >= 0; i -= 1) {
    const pr = urls[i]!;
    if (pr === named) continue;
    if (dropOneBranch && pr.number === branch!.number) {
      dropOneBranch = false;
      continue;
    }
    others.push(pr);
  }
  return {
    count,
    number: branch?.number ?? named!.number,
    ...(named ? { repo: named.repo } : {}),
    tone: branch ? pullRequestTone(branch) : "unknown",
    ...(others.length > 0 ? { others } : {}),
  };
}

/// What a chat's status line leads with (StartedSessionCard.tsx `SessionStatusLine`): what needs the
/// person (it waits on them, or it failed), else its pull request's status, else that it runs, has
/// new activity, or is done.
export type SessionStatus = "waiting" | "failed" | "running" | "unread" | "done" | PullRequestStatus;
export type PullRequestStatus = Exclude<StartedPullRequests["tone"], "unknown">;

export function sessionStatus(
  state: StartedState,
  unread: boolean | undefined,
  pullRequests: StartedPullRequests | undefined,
): SessionStatus {
  if (state === "waiting" || state === "failed") return state;
  if (pullRequests && pullRequests.tone !== "unknown") return pullRequests.tone;
  if (state === "running") return "running";
  return unread ? "unread" : "done";
}

/// Whether a started chat's row draws a status line under its title: anything but a done chat
/// with no pull request.
export const hasStatusLine = (child: StartedSession): boolean =>
  child.pullRequests !== undefined || sessionStatus(child.state, child.unread, child.pullRequests) !== "done";

function pullRequestTone(pr: SessionPullRequest): StartedPullRequests["tone"] {
  if (pr.state !== "open") return pr.state;
  if (pr.checks === "failing") return "failing";
  if (pr.reviewReady || pr.checks === "passing") return "ready";
  return "open";
}

/// The chats chat `chatId` started, oldest first, but those in `exclude` (an offer's started
/// task, which its suggested tasks card already shows) and archived ones.
const EMPTY_STARTED_OPTIONS: { exclude?: ReadonlySet<string>; doing?: boolean } = {};

export function startedSessions(
  sessions: readonly AcpmuxSessionEntry[],
  chatId: string | undefined,
  options: { exclude?: ReadonlySet<string>; doing?: boolean } = EMPTY_STARTED_OPTIONS,
): StartedSession[] {
  if (!chatId) return [];
  const exclude = options.exclude;
  const doing = options.doing === true;
  const hasExclude = exclude !== undefined && exclude.size > 0;
  const out: StartedSession[] = [];
  for (let i = 0; i < sessions.length; i += 1) {
    const entry = sessions[i]!;
    if (entry.spawnedBy !== chatId || entry.archived) continue;
    if (hasExclude && exclude.has(entry.sessionId)) continue;
    const state = startedState(entry);
    const pullRequests = startedPullRequests(entry);
    const title = entry.displayTitle || entry.title || entry.sessionId;
    const named = title === entry.name || title === entry.title?.trim();
    const item: StartedSession = {
      sessionId: entry.sessionId,
      title,
      state,
    };
    if (named) item.named = true;
    if (state === "idle" && entry.unread) item.unread = true;
    if (pullRequests) item.pullRequests = pullRequests;
    if (entry.createdAt !== undefined) item.createdAt = entry.createdAt;
    if (entry.waitsForSlot) item.waitsForSlot = true;
    if (doing && entry.doing) {
      item.doing = entry.doing;
      if (entry.doingTool) item.doingTool = entry.doingTool;
    }
    if (entry.retry) item.retry = entry.retry;
    if (entry.harness) item.harness = entry.harness;
    if (entry.startedBy === chatId) {
      item.subsession = true;
      if (state === "idle" && entry.stoppedAt !== undefined) item.stoppedAt = entry.stoppedAt;
    }
    out.push(item);
  }
  if (out.length > 1) out.sort((a, b) => (a.createdAt ?? Infinity) - (b.createdAt ?? Infinity));
  return out;
}

/// The chats chat `chatId` started that are not archived, as the session list gives them.
export function spawnedSessions(sessions: readonly AcpmuxSessionEntry[], chatId: string): AcpmuxSessionEntry[] {
  // Among the chats another started only (sessionIndex.ts), not every listed chat.
  const started = sessionIndex(sessions).of("started");
  const out: AcpmuxSessionEntry[] = [];
  for (let i = 0; i < started.length; i += 1) {
    const entry = started[i]!;
    if (entry.spawnedBy === chatId && !entry.archived) out.push(entry);
  }
  return out;
}

/// The chats an offer's started tasks name, which their suggested tasks card draws.
export function offerChildren(rows: readonly AcpmuxRow[]): Set<string> {
  const children = new Set<string>();
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.kind !== "sessionOffer" || !row.offers) continue;
    for (let j = 0; j < row.offers.length; j += 1) {
      const childSessionId = row.offers[j]!.childSessionId;
      if (childSessionId) children.add(childSessionId);
    }
  }
  return children;
}

/// The last card rows drawn, by id, so an unchanged card keeps its object (and its version) from
/// one snapshot to the next: the turn view reshapes only from the first row that changed.
export type StartedCache = Map<string, { key: string; row: AcpmuxRow }>;

/// `rows` with a card row for `children` (``startedSessions``, oldest first) at the end of the turn
/// each was started in: after that turn's last row but its summary. A chat with no `createdAt` (an
/// older acpmux) goes in the last turn's card. `rows` comes back as it is when there are none.
export function withStartedSessions(
  rows: readonly AcpmuxRow[],
  children: readonly StartedSession[],
  cache?: StartedCache,
): readonly AcpmuxRow[] {
  if (children.length === 0) return rows;
  cache ??= new Map();
  // Each turn opens with its prompt; rows before the first prompt are a turn of their own. Turn 0
  // starts at row 0, turn `t` at `prompts[t - 1]`. The prompts and the summaries come from passes
  // that read only the rows a snapshot changed (conversation/prefixFlatMap.ts).
  const prompts = promptReads.read(rows).from;
  const turns = prompts.length + 1;
  // One pass: `children` is oldest first, those with no `createdAt` last. Prompts come in the order
  // they were made, so a child's turn (the last from the previous child's on whose prompt was made
  // at or before it) is found by halving, not by a walk of the chat's turns.
  // Because `next` is monotonic non-decreasing across the loop, each distinct turn is encountered in
  // ascending order with zero extra sort needed.
  const turnOrder: number[] = [];
  const turnGroups: StartedSession[][] = [];
  let next = 0;
  let lastTurn = -1;
  for (let i = 0; i < children.length; i += 1) {
    const child = children[i]!;
    if (child.createdAt === undefined) next = turns - 1;
    else {
      let high = turns - 1;
      while (next < high) {
        const mid = (next + high + 1) >> 1;
        const startIdx = mid === 0 ? 0 : prompts[mid - 1]!;
        if (rows[startIdx]!.at <= child.createdAt) next = mid;
        else high = mid - 1;
      }
    }
    if (next === lastTurn) {
      turnGroups[turnGroups.length - 1]!.push(child);
    } else {
      lastTurn = next;
      turnOrder.push(next);
      turnGroups.push([child]);
    }
  }
  const summaries = summaryReads.read(rows).from;
  // Where each card goes (before the row at that index; `rows.length` is the end), ascending as the
  // turns are, and the card.
  const cardCount = turnOrder.length;
  const marks: number[] = [];
  const cards: AcpmuxRow[] = [];
  for (let i = 0; i < cardCount; i += 1) {
    const turn = turnOrder[i]!;
    const start = turn === 0 ? 0 : prompts[turn - 1]!;
    const end = turn + 1 < turns ? prompts[turn]! : rows.length;
    const summary = summaries[firstAtOrAfter(summaries, start)];
    const at = summary !== undefined && summary < end ? summary : end;
    marks.push(at);
    cards.push(cardRow(turnGroups[i]!, rows[at - 1]?.at ?? rows[at]?.at ?? 0, cache));
  }
  // Only this pass's cards stay cached, so another chat's cards do not pile up.
  if (cardCount === 1) {
    if (cache.size > 1) {
      const keepId = cards[0]!.id;
      for (const id of cache.keys()) if (id !== keepId) cache.delete(id);
    }
  } else {
    const made = new Set<string>();
    for (let i = 0; i < cardCount; i += 1) made.add(cards[i]!.id);
    if (cache.size > made.size) {
      for (const id of cache.keys()) if (!made.has(id)) cache.delete(id);
    }
  }
  return placeCards(rows, marks, cards, cache);
}

/// The first index of `sorted` whose value is at least `value` (`sorted.length` when none is).
function firstAtOrAfter(sorted: readonly number[], value: number): number {
  let low = 0;
  let high = sorted.length;
  while (low < high) {
    const mid = (low + high) >> 1;
    if (sorted[mid]! < value) low = mid + 1;
    else high = mid;
  }
  return low;
}

const ROW: readonly true[] = [true];
const NO_ROW: readonly never[] = [];
/// The prompts that open a turn, by index (one at row 0 opens the first turn, which starts there anyway).
const promptReads = new PrefixFlatCache<AcpmuxRow, true>((row, index) =>
  row.kind === "user" && index > 0 ? ROW : NO_ROW,
);
/// The turn summaries, by index.
const summaryReads = new PrefixFlatCache<AcpmuxRow, true>((row) => (row.kind === "turnSummary" ? ROW : NO_ROW));

/// The last pass that used a cache (one per view: App.tsx keeps one for the chat), its rows and
/// output held weakly so a closed chat leaves no rows here.
const lastPasses = new WeakMap<
  StartedCache,
  {
    marks: readonly number[];
    cards: readonly AcpmuxRow[];
    rows: WeakRef<readonly AcpmuxRow[]>;
    out: WeakRef<readonly AcpmuxRow[]>;
  }
>();

/// `rows` with each card before the row its mark names. Rows change at their tail, so the output
/// starts with the last pass's up to the first row that changed (`keptPrefix`) or the first card
/// that moved or changed, copied, not read, and says so (`noteKeptPrefix`). A streamed token in a
/// chat with started chats then costs the passes after this one (runningTray.ts
/// `withSubagentLines`, turns.ts `turnViewFrom`, the layout) the rows it changed, not a walk of the
/// chat (Leo, 2026-11-12: "even if a chat is long, there should be no percievable difference").
// perf-hot: 1ms agent-chat-token-rows
function placeCards(
  rows: readonly AcpmuxRow[],
  marks: readonly number[],
  cards: readonly AcpmuxRow[],
  cache: StartedCache,
): readonly AcpmuxRow[] {
  const last = lastPasses.get(cache);
  const lastRows = last?.rows.deref();
  const lastOut = last?.out.deref();
  const reuse = last && lastRows && lastOut ? last : undefined;
  if (reuse && rows === lastRows && marks.length === reuse.marks.length) {
    let allSame = true;
    for (let i = 0; i < marks.length; i += 1) {
      if (marks[i] !== reuse.marks[i] || cards[i] !== reuse.cards[i]) {
        allSame = false;
        break;
      }
    }
    if (allSame) return lastOut!;
  }
  // `from`: the first row whose output may differ from the last pass's; `marked` cards come before it.
  let from = 0;
  let marked = 0;
  let out: AcpmuxRow[] = [];
  if (reuse) {
    from = keptPrefix(lastRows!, rows);
    while (
      marked < marks.length &&
      marked < reuse.marks.length &&
      marks[marked]! < from &&
      marks[marked] === reuse.marks[marked] &&
      cards[marked] === reuse.cards[marked]
    ) {
      marked += 1;
    }
    // A card from `marked` on (either pass's) may differ: the output may differ from where it goes.
    if (marked < reuse.marks.length) from = Math.min(from, reuse.marks[marked]!);
    if (marked < marks.length) from = Math.min(from, marks[marked]!);
    // Rows before `from` and the cards among them are what they were: the last output up to row
    // `from` is this one's.
    out = lastOut!.slice(0, from + marked);
  }
  const kept = out.length;
  let next = from;
  for (let index = marked; index < marks.length; index += 1) {
    const mark = marks[index]!;
    for (; next < mark; next += 1) out.push(rows[next]!);
    out.push(cards[index]!);
  }
  for (; next < rows.length; next += 1) out.push(rows[next]!);
  if (reuse) noteKeptPrefix(out, lastOut!, kept);
  lastPasses.set(cache, { marks, cards, rows: new WeakRef(rows), out: new WeakRef(out) });
  return out;
}

function sameJsonNumber(a: number | undefined, b: number | undefined): boolean {
  if (a === b) return true;
  // JSON.stringify maps NaN and +/-Infinity to null, while undefined is omitted.
  if (a === undefined || b === undefined) return false;
  return !Number.isFinite(a) && !Number.isFinite(b);
}

function samePullRequests(a: StartedPullRequests | undefined, b: StartedPullRequests | undefined): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  if (
    !sameJsonNumber(a.count, b.count) ||
    !sameJsonNumber(a.number, b.number) ||
    a.repo !== b.repo ||
    a.tone !== b.tone
  ) {
    return false;
  }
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

function sameRetry(a: RetryState | undefined, b: RetryState | undefined): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return (
    sameJsonNumber(a.attempt, b.attempt) &&
    sameJsonNumber(a.of, b.of) &&
    a.reason === b.reason &&
    sameJsonNumber(a.nextAt, b.nextAt)
  );
}

function sameStartedSession(a: StartedSession, b: StartedSession): boolean {
  if (a === b) return true;
  return (
    a.sessionId === b.sessionId &&
    a.title === b.title &&
    a.state === b.state &&
    a.unread === b.unread &&
    sameJsonNumber(a.createdAt, b.createdAt) &&
    a.named === b.named &&
    a.waitsForSlot === b.waitsForSlot &&
    a.doing === b.doing &&
    a.doingTool === b.doingTool &&
    a.harness === b.harness &&
    a.subsession === b.subsession &&
    sameJsonNumber(a.stoppedAt, b.stoppedAt) &&
    samePullRequests(a.pullRequests, b.pullRequests) &&
    sameRetry(a.retry, b.retry)
  );
}

function sameStartedGroup(a: readonly StartedSession[] | undefined, b: readonly StartedSession[]): boolean {
  if (a === b) return true;
  if (!a || a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (!sameStartedSession(a[i]!, b[i]!)) return false;
  }
  return true;
}

function cardRow(group: StartedSession[], at: number, cache: StartedCache): AcpmuxRow {
  const id = `${STARTED_SESSIONS}-${group[0]!.sessionId}`;
  const kept = cache.get(id);
  if (kept && kept.row.at === at && sameStartedGroup(kept.row.started, group)) return kept.row;
  const row: AcpmuxRow = { id, version: (kept?.row.version ?? 0) + 1, at, kind: STARTED_SESSIONS, started: group };
  cache.set(id, { key: "", row });
  return row;
}

/// A session id or title in a reply that names a chat this chat started, for its name chip
/// (StartedSessionChip). Titles shorter than this stay text: a short one ("Fix") is a word.
export const MIN_TITLE_MENTION = 8;

/// The chats a reply can name, longest name first so a title holding another wins.
export type SessionMention = { text: string; sessionId: string; title: string; state: StartedState };

/// A title more than one chat has stays text: which chat it names is not known. Session ids still name theirs.
export function sessionMentions(children: readonly StartedSession[]): SessionMention[] {
  const claims = new Map<string, number>();
  for (let i = 0; i < children.length; i += 1) {
    const child = children[i]!;
    if (child.named && child.title.length >= MIN_TITLE_MENTION) {
      claims.set(child.title, (claims.get(child.title) ?? 0) + 1);
    }
  }
  const mentions: SessionMention[] = [];
  for (let i = 0; i < children.length; i += 1) {
    const child = children[i]!;
    if (child.named && child.title.length >= MIN_TITLE_MENTION && claims.get(child.title) === 1) {
      mentions.push({ sessionId: child.sessionId, title: child.title, state: child.state, text: child.title });
    }
    mentions.push({ sessionId: child.sessionId, title: child.title, state: child.state, text: child.sessionId });
  }
  return mentions.sort((a, b) => b.text.length - a.text.length);
}

/// `text` cut into plain pieces and the mentions in it, in order. A mention must stand alone: no
/// letter, digit, `-` or `_` right before or after it, and never inside a URL or path (no `/`, `:`,
/// `#`, `?`, `=`, `@`, `~` or `.` before it; no `/`, `:`, `#`, `?`, `=`, `@` or `.x` after it), so a
/// session id in `https://host/sessions/<id>/log` or a longer token stays text.
export function splitMentions(
  text: string,
  mentions: readonly SessionMention[],
): (string | { mention: SessionMention; text: string })[] {
  if (!text || mentions.length === 0) return [text];
  const built = mentionPattern(mentions);
  if (text.length < built.minLen) return [text];
  if (built.rawNames.length === 1) {
    if (text.indexOf(built.rawNames[0]!) < 0) return [text];
  } else if (!built.quickPattern!.test(text)) {
    return [text];
  }
  const { pattern, byText } = built;
  const out: (string | { mention: SessionMention; text: string })[] = [];
  let plain = 0;
  if (built.minLen === 0) {
    for (const match of text.matchAll(pattern)) {
      const mention = byText.get(match[0])!;
      if (match.index > plain) out.push(text.slice(plain, match.index));
      out.push({ mention, text: match[0] });
      plain = match.index + match[0].length;
    }
  } else {
    pattern.lastIndex = 0;
    let match: RegExpExecArray | null;
    while ((match = pattern.exec(text)) !== null) {
      const matchedText = match[0];
      const mention = byText.get(matchedText)!;
      if (match.index > plain) out.push(text.slice(plain, match.index));
      out.push({ mention, text: matchedText });
      plain = match.index + matchedText.length;
    }
  }
  if (out.length === 0) return [text];
  if (plain < text.length) out.push(text.slice(plain));
  return out;
}

type BuiltMentionPattern = {
  pattern: RegExp;
  quickPattern: RegExp | undefined;
  rawNames: string[];
  minLen: number;
  byText: Map<string, SessionMention>;
};

const patterns = new WeakMap<readonly SessionMention[], BuiltMentionPattern>();
const ESCAPE_RE = /[.*+?^${}()|[\]\\]/g;
const escapeRegExp = (value: string) => value.replace(ESCAPE_RE, "\\$&");

/// One alternation of every mention, longest first (``sessionMentions`` sorts them), built once a list.
function mentionPattern(mentions: readonly SessionMention[]): BuiltMentionPattern {
  let built = patterns.get(mentions);
  if (!built) {
    const byText = new Map<string, SessionMention>();
    for (let i = 0; i < mentions.length; i += 1) {
      const mention = mentions[i]!;
      if (!byText.has(mention.text)) byText.set(mention.text, mention);
    }
    const rawNames = [...byText.keys()].sort((a, b) => b.length - a.length);
    const minLen = rawNames.length > 0 ? rawNames[rawNames.length - 1]!.length : 0;
    let escaped = "";
    for (let i = 0; i < rawNames.length; i += 1) {
      const part = escapeRegExp(rawNames[i]!);
      escaped = i === 0 ? part : `${escaped}|${part}`;
    }
    const pattern = new RegExp(
      `(?<![\\p{L}\\p{N}_\\-/:#?=@~.\\\\])(?:${escaped})(?![\\p{L}\\p{N}_\\-/:#?=@\\\\]|\\.[\\p{L}\\p{N}])`,
      "gu",
    );
    const quickPattern = rawNames.length > 1 ? new RegExp(escaped) : undefined;
    built = { pattern, quickPattern, rawNames, minLen, byText };
    patterns.set(mentions, built);
  }
  return built;
}
