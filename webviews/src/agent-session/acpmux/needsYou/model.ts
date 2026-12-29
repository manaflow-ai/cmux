// Needs you (Leo 2026-10-20): one list of every open ask, so no agent has to restate "still waiting
// on you". It holds approvals, decisions, verify-this asks and held messages from the Chief, its
// subagents and every other agent chat. Nothing here is a store of its own: every item is derived
// from what acpmux already reports (asks.ts tracks its pending permission requests, the same ones
// `acpmux pending` lists and the Feed bridge posts; the session list's `indicator` and
// `pendingPermissions`; the open chat's agent pair holds), so an ask leaves the list as soon as
// acpmux says it was answered, wherever it was answered.
//
// The item is the shared shape (plans/cmux-next/needs-you.md): the header's pinned list draws it,
// the Feed keys the same prompt `acpmux:<permissionId>` (its dedupe key), and an agent points at an
// item with `cmux://needs-you/<permissionId>` (links.ts) instead of restating it.
import { PrefixFlatCache } from "../conversation/prefixFlatMap";
import type { AcpmuxAgentPair, AcpmuxPermission, AcpmuxRow, QueuedPrompt } from "../model";
import { hasPreviews, questionSummary, type AgentQuestion } from "../question/model";
import type { AcpmuxSessionEntry } from "../sessionList";
import type { HarnessIconSpec } from "../../shared/harnessIcons";
import { sessionIndex } from "../sessionIndex";
import type { AttentionTab } from "./attentionTabs";

/// What the ask wants: an allow or deny of a tool (`approval`), a pick among choices
/// (`decision`), a check of the agent's work (`verify`), messages acpmux holds between two agents
/// (`held`), or a chat that waits on the person with no ask the page can read (`input`: a chat on
/// another computer, whose prompts reach this pane only as its session's indicator), or a tab an
/// agent marked for the person to act in (`tab`: log in, confirm, pick; attentionTabs.ts).
export type NeedsYouKind = "approval" | "decision" | "verify" | "held" | "input" | "tab";

/// A one-click answer: an allow, a deny, one of a question's choices, or a held pair's Resume.
export type NeedsYouAnswer = { id: string; label: string; tone: "allow" | "deny" | "choice" };

/// Who asked: the chat's title and agent, whether it is the Chief, and the chat that started it.
/// `icon`: the icon the chat set (acpmux `icon`), drawn over its harness mark.
export type NeedsYouWho = { name: string; harness?: string; icon?: HarnessIconSpec; chief: boolean; via?: string };

export type NeedsYouItem = {
  /// Stable while the ask is open: `acpmux:<permissionId>` (the Feed's key for the same prompt),
  /// `held:<sessionId>:<peer>`, `chat:<sessionId>` or `tab:<tabId>`.
  id: string;
  kind: NeedsYouKind;
  /// The asking chat; empty for a `tab` item, which names no chat.
  sessionId: string;
  /// The ask on one line.
  ask: string;
  /// More about the ask, when it says more than its line: a description, or the command it would run.
  detail?: string;
  /// `detail` is a command (drawn as code).
  command?: boolean;
  who: NeedsYouWho;
  /// When it was asked, as near as acpmux tells (epoch ms).
  at?: number;
  /// One-click answers; none when the ask needs more than a click (several questions, free text).
  answers: NeedsYouAnswer[];
  permissionId?: string;
  /// The turn the ask was made in, for Go to source (`#turn-<turnId>`).
  turnId?: string;
  /// A held pair's other agent (its acpmux peer id), which Resume names, and how many messages
  /// acpmux holds; `ask` is that agent's name.
  peer?: string;
  held?: number;
  /// A guest's held prompt (`awaitingOwner`), which Review opens on its card; `ask` is its text.
  promptId?: string;
  question?: AgentQuestion;
  /// A `tab` item's tab (its daemon id, only for Go to; never shown); `who.name` is its workspace
  /// and `detail` the tab's title.
  tabId?: string;
};

/// A permission request acpmux reports pending (asks.ts), with when the page first saw it.
export type WatchedAsk = { sessionId: string; permission: AcpmuxPermission; at: number };

export type NeedsYouInput = {
  sessions: readonly AcpmuxSessionEntry[];
  asks: readonly WatchedAsk[];
  /// The open chat and its rows: its agent pair holds are read from them, and its guests' held
  /// prompts from its queue, answered here only where acpmux serves Approve (`queueApproval`).
  open?: { sessionId?: string; rows: readonly AcpmuxRow[]; queue?: readonly QueuedPrompt[]; queueApproval?: boolean };
  /// The tabs agents marked as needing the person (attentionTabs.ts).
  tabs?: readonly AttentionTab[];
};

/// A marked tab as a Needs you item: the agent's reason is the ask, the workspace says where.
export function tabItem(tab: AttentionTab): NeedsYouItem {
  const item = {
    id: `tab:${tab.tabId}`,
    kind: "tab",
    sessionId: "",
    ask: tab.reason,
  } as NeedsYouItem;
  if (tab.tabTitle) item.detail = tab.tabTitle;
  item.who = { name: tab.workspaceTitle, chief: false };
  if (tab.atMs > 0) item.at = tab.atMs;
  item.answers = [];
  item.tabId = tab.tabId;
  return item;
}

/// The Feed's key for a prompt (CmuxNextApp AcpmuxPermissionFeedBridge `dedupe_key`).
export const askItemId = (permissionId: string) => `acpmux:${permissionId}`;

/// A question's choices as one-click answers: only a single question with one pick among at most
/// four choices; anything else opens at its source.
export const QUICK_CHOICES = 4;

/// Verify-this asks: an ask that starts by asking the person to check something.
const VERIFY = /^\s*(?:please\s+|can you\s+|could you\s+)?(?:verify|check|confirm|review|test|try|look at)\b/i;

const UNICODE_WS = /\s/;

function isAsciiSpace(c: number): boolean {
  return c === 32 || (c >= 9 && c <= 13);
}

function isSpaceAt(text: string, index: number): boolean {
  const c = text.charCodeAt(index);
  if (c < 128) return isAsciiSpace(c);
  return UNICODE_WS.test(text[index]!);
}

function isWordChar(c: number): boolean {
  return (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || (c >= 48 && c <= 57) || c === 95;
}

function matchAsciiWord(text: string, pos: number, lowerWord: string): boolean {
  const wLen = lowerWord.length;
  if (pos + wLen > text.length) return false;
  for (let i = 0; i < wLen; i++) {
    let c = text.charCodeAt(pos + i);
    if (c >= 65 && c <= 90) c |= 32;
    if (c !== lowerWord.charCodeAt(i)) return false;
  }
  return true;
}

function matchAsciiWordBoundary(text: string, pos: number, lowerWord: string): boolean {
  if (!matchAsciiWord(text, pos, lowerWord)) return false;
  const end = pos + lowerWord.length;
  return end === text.length || !isWordChar(text.charCodeAt(end));
}

function isVerifyAsk(ask: string): boolean {
  const len = ask.length;
  if (len < 3) return false;
  let pos = 0;
  while (pos < len) {
    const c = ask.charCodeAt(pos);
    if (c < 128) {
      if (isAsciiSpace(c)) {
        pos += 1;
        continue;
      }
      break;
    }
    return VERIFY.test(ask);
  }
  if (pos >= len) return false;
  const ch = ask.charCodeAt(pos) | 32;
  if (ch !== 112 && ch !== 99 && ch !== 118 && ch !== 114 && ch !== 116 && ch !== 108) return false;
  // Optional polite prefix: `please\s+` | `can you\s+` | `could you\s+`
  let verbPos = pos;
  if (ch === 112 && matchAsciiWord(ask, pos, "please") && pos + 6 < len && isSpaceAt(ask, pos + 6)) {
    verbPos = pos + 7;
    while (verbPos < len && isSpaceAt(ask, verbPos)) verbPos += 1;
  } else if (ch === 99) {
    if (matchAsciiWord(ask, pos, "can you") && pos + 7 < len && isSpaceAt(ask, pos + 7)) {
      verbPos = pos + 8;
      while (verbPos < len && isSpaceAt(ask, verbPos)) verbPos += 1;
    } else if (matchAsciiWord(ask, pos, "could you") && pos + 9 < len && isSpaceAt(ask, pos + 9)) {
      verbPos = pos + 10;
      while (verbPos < len && isSpaceAt(ask, verbPos)) verbPos += 1;
    }
  }
  if (verbPos >= len) return false;
  const vc = ask.charCodeAt(verbPos) | 32;
  if (vc === 118) return matchAsciiWordBoundary(ask, verbPos, "verify");
  if (vc === 99)
    return matchAsciiWordBoundary(ask, verbPos, "check") || matchAsciiWordBoundary(ask, verbPos, "confirm");
  if (vc === 114) return matchAsciiWordBoundary(ask, verbPos, "review");
  if (vc === 116) return matchAsciiWordBoundary(ask, verbPos, "test") || matchAsciiWordBoundary(ask, verbPos, "try");
  if (vc === 108) return matchAsciiWordBoundary(ask, verbPos, "look at");
  return false;
}

export function needsYouItems(input: NeedsYouInput): NeedsYouItem[] {
  // The list's shared index (sessionIndex.ts): its id map, and the few chats waiting on the person,
  // so one session's change costs that session here, not a pass over every listed chat.
  const byId = sessionIndex(input.sessions);
  const waiting = byId.of("waiting");
  const items: NeedsYouItem[] = [];
  const asked = waiting.length > 0 ? new Set<string>() : undefined;
  for (let i = 0; i < input.asks.length; i++) {
    const watched = input.asks[i]!;
    const session = byId.get(watched.sessionId);
    // Another computer's chat is answered there: it is one `input` item below, with no answers.
    if (session?.archived || session?.peer) continue;
    asked?.add(watched.sessionId);
    items.push(askItem(watched, session, byId));
  }
  const openSessionId = input.open?.sessionId;
  if (openSessionId) {
    const pairs = heldPairs(input.open!.rows);
    const queue = input.open!.queueApproval ? input.open!.queue : undefined;
    let session: AcpmuxSessionEntry | undefined;
    let sessionLoaded = false;
    const getOpenWho = () => {
      if (!sessionLoaded) {
        session = byId.get(openSessionId);
        sessionLoaded = true;
      }
      return who(session, openSessionId, byId);
    };
    for (let i = 0; i < pairs.length; i++) {
      const pair = pairs[i]!;
      // The chat's held messages are what it waits on: no second, vaguer item for it below.
      asked?.add(openSessionId);
      items.push({
        id: `held:${openSessionId}:${pair.peer}`,
        kind: "held",
        sessionId: openSessionId,
        ask: pair.peerName,
        detail: pair.held[0]?.text,
        who: getOpenWho(),
        answers: [{ id: "resume", label: "resume", tone: "allow" }],
        peer: pair.peer,
        held: pair.held.length,
      });
    }
    // A guest's prompt waits for the owner as a permission ask does (design/chat-multiplayer.md).
    if (queue) {
      for (let i = 0; i < queue.length; i++) {
        const entry = queue[i]!;
        if (!entry.awaitingOwner) continue;
        asked?.add(openSessionId);
        items.push({
          id: `guest:${openSessionId}:${entry.id}`,
          kind: "held",
          sessionId: openSessionId,
          ask: entry.prompt,
          who: getOpenWho(),
          // Never approved from here: a preview is not what the owner approves. Review goes to the
          // held card, which shows the whole message and has Approve (QueuedMessageCard.tsx).
          answers: [{ id: "review", label: "review", tone: "choice" }],
          promptId: entry.id,
        });
      }
    }
  }
  // A chat that waits on the person with no ask read here (a chat on another computer, a grouped
  // request, or one whose ask is still being read): one item, so it is never missing from the list.
  for (let i = 0; i < waiting.length; i++) {
    const session = waiting[i]!;
    if (asked!.has(session.sessionId)) continue;
    const w = waitingAsk(session);
    const item = {
      id: `chat:${session.sessionId}`,
      kind: w.kind,
      ask: w.ask,
      sessionId: session.sessionId,
      who: who(session, session.sessionId, byId),
    } as NeedsYouItem;
    if (session.updatedAt) item.at = session.updatedAt;
    item.answers = [];
    items.push(item);
  }
  const tabs = input.tabs;
  if (tabs) {
    for (let i = 0; i < tabs.length; i++) items.push(tabItem(tabs[i]!));
  }
  // Newest first, as every list of chats in the pane; an ask without a time last.
  if (items.length > 1) items.sort((a, b) => (b.at ?? 0) - (a.at ?? 0));
  return items;
}

/// What a chat whose ask is not read here waits on, as acpmux names it: a question by its first
/// prompt (`waitingPrompt`), a permission as a permission. Never the chat's last message
/// (`preview`): that is what the agent said, not what it asks (Leo 2026-10-21). An empty ask
/// reads as its kind's line (NeedsYou.tsx `askText`).
function waitingAsk(session: AcpmuxSessionEntry): Pick<NeedsYouItem, "kind" | "ask"> {
  const waiting = session.waitingOn;
  if (waiting?.on === "question") {
    const ask = waiting.prompt ?? "";
    return { kind: isVerifyAsk(ask) ? "verify" : "decision", ask };
  }
  if (waiting?.on === "permission") return { kind: "approval", ask: "" };
  return { kind: "input", ask: "" };
}

function askItem(
  watched: WatchedAsk,
  session: AcpmuxSessionEntry | undefined,
  byId: Pick<ReadonlyMap<string, AcpmuxSessionEntry>, "get">,
): NeedsYouItem {
  const { permission } = watched;
  const question = permission.question;
  const ask = question
    ? questionSummary(question)
    : (permission.title ?? permission.description ?? permission.kind ?? "");
  const detail = question ? undefined : (permission.command ?? permission.description);
  const kind: NeedsYouKind = isVerifyAsk(ask) ? "verify" : question ? "decision" : "approval";
  const asker = who(session, watched.sessionId, byId);
  if (question?.source.harness === "chief") asker.chief = true;
  const item = {
    id: askItemId(permission.permissionId),
    kind,
    sessionId: watched.sessionId,
    ask,
  } as NeedsYouItem;
  if (detail && detail !== ask) {
    item.detail = detail;
    if (permission.command) item.command = true;
  }
  item.who = asker;
  item.at = watched.at;
  item.answers = question ? questionAnswers(question) : permissionAnswers(permission);
  item.permissionId = permission.permissionId;
  if (permission.turnId) item.turnId = permission.turnId;
  if (question) item.question = question;
  return item;
}

/// Allow once and deny once: the answers a click may give. An allow that lasts (always, for the
/// chat) is the card's to give, where its scope is spelled out.
function permissionAnswers(permission: AcpmuxPermission): NeedsYouAnswer[] {
  let allow: AcpmuxPermission["options"][number] | undefined;
  let deny: AcpmuxPermission["options"][number] | undefined;
  const options = permission.options;
  for (let i = 0; i < options.length; i++) {
    const option = options[i]!;
    if (!allow && option.kind === "allow_once" && option.allow) {
      allow = option;
      if (deny) break;
    } else if (!deny && option.kind === "reject_once" && !option.allow) {
      deny = option;
      if (allow) break;
    }
  }
  const answers: NeedsYouAnswer[] = [];
  if (allow) answers.push({ id: allow.id, label: allow.name, tone: "allow" });
  if (deny) answers.push({ id: deny.id, label: deny.name, tone: "deny" });
  return answers;
}

/// A one-pick question's choices, answered in place. A generic interactive ask (`acp`, whose answer
/// is a permission option, not a question's reply) and a question with previews open the chat,
/// where its card shows them.
export function questionAnswers(question: AgentQuestion): NeedsYouAnswer[] {
  if (!answersInPlace(question) || question.items.length !== 1) return [];
  const item = question.items[0]!;
  if (item.multiSelect || hasPreviews(item) || item.options.length > QUICK_CHOICES) return [];
  const options = item.options;
  const answers: NeedsYouAnswer[] = [];
  for (let i = 0; i < options.length; i++) {
    const option = options[i]!;
    answers.push({ id: option.id, label: option.label, tone: "choice" });
  }
  return answers;
}

/// Whether the host can send this question's reply for another chat (`chat.asks.answer` with
/// `answers`): a question's reply, so not the generic interactive ask, whose answer is an option.
export const answersInPlace = (question: AgentQuestion) => question.source.harness !== "acp";

const NO_PAIRS: readonly AcpmuxAgentPair[] = [];
const pairReads = new PrefixFlatCache<AcpmuxRow, AcpmuxAgentPair>((row) =>
  row.kind === "agentPair" && row.agentPair ? [row.agentPair] : NO_PAIRS,
);

/// The open chat's agent pairs that still hold messages for the person to release.
export function heldPairs(rows: readonly AcpmuxRow[]): AcpmuxAgentPair[] {
  // Only the rows a snapshot changed are read again (conversation/prefixFlatMap.ts).
  const items = pairReads.read(rows).items;
  const count = items.length;
  if (count === 0) return [];
  if (count === 1) {
    const only = items[0]!;
    return only.resumed || only.held.length === 0 ? [] : [only];
  }
  const pairs = new Map<string, AcpmuxAgentPair>();
  for (let i = 0; i < count; i++) {
    const pair = items[i]!;
    // A later row for the same peer replaces an earlier one (a re-pause takes over what it held).
    if (pair.resumed || pair.held.length === 0) pairs.delete(pair.peer);
    else pairs.set(pair.peer, pair);
  }
  if (pairs.size === 0) return [];
  const out: AcpmuxAgentPair[] = [];
  for (const pair of pairs.values()) out.push(pair);
  return out;
}

function who(
  session: AcpmuxSessionEntry | undefined,
  sessionId: string,
  byId: Pick<ReadonlyMap<string, AcpmuxSessionEntry>, "get">,
): NeedsYouWho {
  const name = session?.displayTitle ?? session?.name ?? sessionId;
  const parent = session?.spawnedBy ? byId.get(session.spawnedBy) : undefined;
  const out: NeedsYouWho = { name } as NeedsYouWho;
  if (session?.harness) out.harness = session.harness;
  if (session?.icon) out.icon = session.icon;
  out.chief = isChief(session);
  if (parent) out.via = parent.displayTitle ?? parent.name ?? parent.sessionId;
  return out;
}

/// The Chief asks through its own harness (`chief`), and its chats are named for it.
function isChief(session: AcpmuxSessionEntry | undefined): boolean {
  if (!session) return false;
  if (session.harness === "chief") return true;
  const name = session.name;
  return !!name && name.length >= 5 && matchAsciiWordBoundary(name, 0, "chief");
}
