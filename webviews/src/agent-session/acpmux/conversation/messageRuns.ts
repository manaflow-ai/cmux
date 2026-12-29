// A run of one-line rows that carries messages between agents folds into one line, as a run of
// tool calls does (Leo, 2026-11-01, on a turn of "Sent to" rows, reads, another agent's line, a
// compaction and "Ran a command, read a file", each on its own row: "this should be collapsible").
// The line reads what the run did ("Sent 5 messages, ran 2 commands, read a file, received a
// message") and opens to the rows exactly as they drew before, each message on its own row (Leo,
// 2026-10-31: "you guys should just render them all separately", cmux#29800, still holds open).
//
// Only where a turn's runs fold (the Codex-style runs, and a Claude turn's per-run folding,
// turns.ts `shapeTurn`): the members are those folded runs, another agent's lines and the turn's
// compactions between them, which fold with the turn's work (Leo, 2026-10-21: fold the work,
// "compaction and subagent/system notices" among it). Prose, a steer, a card kept in sight and the
// live line end the run. The line is a fold of the transcript's fold set, like a background turn's
// line (backgroundTurns.ts): its rows follow it while open and never draw while closed, so each
// keeps its own estimate and the scroll never jumps. A run of other agents' lines alone is no
// message run: it is the turn's "Received N messages" row (laneNoticeBatches.ts; Leo, 2026-11-02:
// "can't we simply just display most of these as recieved x messages").
import {
  isLineRow,
  MESSAGE_RUN,
  rowFrameKey,
  type AcpmuxActivity,
  type AcpmuxMessageRun,
  type AcpmuxRow,
} from "../model";
import type { Translate } from "../i18n";
import { inboxCounts } from "./inboxNotice";
import { joinsReceivedRow } from "./laneNoticeBatches";
import { isWaitingMessage } from "./pendingMessages";
import { awaitsPermission, countsFailed, isRunning, runStretches, toolGroups, type ToolGroup } from "./toolGroups";
import { toolRunPhrases, toolRunCategories } from "./toolRunSummary";
import { visibleToolItems } from "./mcpPresentation";
import type { Folds } from "./viewFolds";
import { RowMemo } from "../../shared/rowMemo";

export const messageRunRowId = (firstId: string) => `${MESSAGE_RUN}-${firstId}`;

/// A message to another agent in a run: Claude Code's SendMessage and the other message cards, a
/// shell or MCP `acpmux send` (one per message of a batch), a sub-session's `send_message`.
const isSend = (group: ToolGroup) =>
  group.type === "message" || group.type === "send" || (group.type === "subsession" && group.call.tool === "send");

/// Another agent's one-line message in the turn (IncomingMessageCard.tsx, InboxNoticeCard.tsx). One
/// the agent has not read yet leaves for the waiting group (pendingMessages.ts), never into a run.
const isReceivedLine = (row: AcpmuxRow) => row.kind === "user" && isLineRow(row) && !isWaitingMessage(row);

/// What one member adds to its run's line, or undefined for a row that ends the run.
type Member = {
  lines: number;
  sent: number;
  received: number;
  work: AcpmuxActivity[];
  failed: number;
  running: boolean;
  /// The kinds of its line's phrases in the order they came ("sent", "received", a work category).
  order: string[];
};

const EMPTY_WORK: AcpmuxActivity[] = [];
const EMPTY_ORDER: string[] = [];
const RECEIVED_ORDER: string[] = ["received"];
const SINGLE_ACTIVITY: AcpmuxActivity[] = [];

/// Each row's `member`, by the row: a function of the row alone, read for every row of the running
/// turn on every record, and a run's member groups its calls and parses each command line
/// (`toolGroups`). The running turn's earlier runs keep their row objects across records (turns.ts
/// `earlierRun`), so a record reads only the rows it changed.
const memberOf = new RowMemo<AcpmuxRow, Member | null>();

function member(row: AcpmuxRow): Member | undefined {
  let kept = memberOf.get(row);
  if (kept === undefined) memberOf.set(row, (kept = readMember(row) ?? null));
  return kept ?? undefined;
}

function readMember(row: AcpmuxRow): Member | undefined {
  if (row.kind === "compaction")
    return {
      lines: 1,
      sent: 0,
      received: 0,
      work: EMPTY_WORK,
      failed: 0,
      running: row.compaction?.state === "running",
      order: EMPTY_ORDER,
    };
  // A tool's fire stays in sight: it ends a run, never folds into its line.
  if (isReceivedLine(row) && row.incoming?.kind === "message" && row.incoming.message.notice?.severity === "fire")
    return undefined;
  if (isReceivedLine(row)) {
    // An inbox notice counts the messages it brought, not its threads (inboxNotice.ts `inboxCounts`).
    const n = row.incoming?.kind === "inbox" ? Math.max(1, inboxCounts(row.incoming.notice).messages) : 1;
    return {
      lines: 1,
      sent: 0,
      received: n,
      work: EMPTY_WORK,
      failed: 0,
      running: false,
      order: RECEIVED_ORDER,
    };
  }
  // A folded run (codexRuns, shapeTurn): its lines as ToolRows draws them (`runStretches`).
  if (row.kind !== "activity" || row.foldRun !== true || !row.items?.length) return undefined;
  const items = visibleToolItems(row.items)!;
  const groups = toolGroups(items);
  // A card that stays in sight for its own sake (a sub-session started or waited on, a dispatch,
  // who else works on these files)
  // keeps the run open around it; only messages fold. So does a run whose edit still waits for its
  // permission: the change it asks about stays in sight (turns.ts codexRuns).
  for (let i = 0; i < items.length; i += 1) {
    if (awaitsPermission(items[i]!.tool)) return undefined;
  }
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    if (
      group.type === "subsessionGroup" ||
      group.type === "agentCall" ||
      group.type === "dispatch" ||
      group.type === "whoElse" ||
      group.type === "forum" ||
      (group.type === "subsession" && group.call.tool !== "send")
    ) {
      return undefined;
    }
  }
  let lines = 0;
  const stretches = runStretches(row, groups);
  for (let i = 0; i < stretches.length; i += 1) {
    const stretch = stretches[i]!;
    lines += stretch.fold ? 1 : stretch.groups.length;
  }
  // A group of sends counts each of its messages (toolGroups.ts `sendGroup`).
  let sent = 0;
  let sentItems: Set<AcpmuxActivity> | undefined;
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    if (group.type === "sendGroup") {
      sent += group.entries.length;
      sentItems ??= new Set();
      for (let j = 0; j < group.items.length; j += 1) sentItems.add(group.items[j]!);
    } else if (isSend(group)) {
      sent += 1;
      if ("item" in group) {
        sentItems ??= new Set();
        sentItems.add(group.item);
      }
    }
  }
  const work: AcpmuxActivity[] = [];
  const order: string[] = [];
  let failed = 0;
  let running = false;
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i]!;
    const isSentItem = sentItems !== undefined && sentItems.has(item);
    const tool = item.tool;
    if (tool) {
      if (!isSentItem) work.push(item);
      if (countsFailed(tool)) failed += 1;
      if (!running && isRunning(tool)) running = true;
    }
    if (isSentItem) {
      order.push("sent");
    } else if (tool) {
      SINGLE_ACTIVITY[0] = item;
      const cats = toolRunCategories(SINGLE_ACTIVITY);
      SINGLE_ACTIVITY.length = 0;
      for (let c = 0; c < cats.length; c += 1) order.push(cats[c]!);
    }
  }
  return {
    lines,
    sent,
    received: 0,
    work,
    failed,
    running,
    // Its calls' kinds in the order they ran: a message sent, or the work's category.
    order,
  };
}

/// A run of members as its line draws it, or null for a run that does not fold (one line, no
/// message, only received lines).
type FoldedRun = { run: AcpmuxMessageRun; version: number } | null;

/// The run read last time from the same member rows, by its first row, and the line drawn for it.
/// The running turn is shaped again on every record and keeps its earlier rows as the same objects
/// (turns.ts `earlierRun`), so its hundreds of runs come back unchanged: each is read once, and its
/// line stays the object drawn before, which the transcript passes by (a running turn of 10,000
/// records rebuilt and compared every run's line on every record).
type KeptRun = { members: readonly AcpmuxRow[]; folded: FoldedRun; opened?: string; line?: AcpmuxRow };
const keptRuns = new WeakMap<AcpmuxRow, KeptRun>();

function sameMembers(kept: readonly AcpmuxRow[], rows: readonly AcpmuxRow[], start: number, end: number): boolean {
  if (kept.length !== end - start) return false;
  for (let at = start; at < end; at += 1) if (kept[at - start] !== rows[at]) return false;
  return true;
}

function foldedRun(members: readonly AcpmuxRow[]): FoldedRun {
  const count = members.length;
  const parts: Member[] = [];
  let lines = 0;
  let sent = 0;
  let received = 0;
  let messages: Set<string> | undefined;
  let onlyReceived = true;
  let actCount = 0;
  let firstActBg: string | undefined;
  let sameBg = true;
  let sawCompAfterAct = false;
  let hasCompBetweenActs = false;

  for (let i = 0; i < count; i += 1) {
    const row = members[i]!;
    const part = member(row)!;
    parts.push(part);
    lines += part.lines;
    sent += part.sent;
    if (sent > 0) onlyReceived = false;
    else if (onlyReceived && part.lines !== 0 && !joinsReceivedRow(row)) onlyReceived = false;

    /// The ids of the messages a received row brought: a message's `msgId`, an inbox notice's prompt ids.
    const incoming = row.incoming;
    if (incoming?.kind === "inbox") {
      const threads = incoming.notice.threads;
      let anyId = false;
      for (let t = 0; t < threads.length; t += 1) {
        const promptIds = threads[t]!.promptIds;
        for (let p = 0; p < promptIds.length; p += 1) {
          anyId = true;
          const id = promptIds[p]!;
          messages ??= new Set();
          if (!messages.has(id)) {
            messages.add(id);
            received += 1;
          }
        }
      }
      if (!anyId) received += part.received;
    } else if (incoming?.kind === "message" && incoming.message.msgId) {
      const id = incoming.message.msgId;
      messages ??= new Set();
      if (!messages.has(id)) {
        messages.add(id);
        received += 1;
      }
    } else {
      received += part.received;
    }

    if (row.kind === "activity") {
      if (actCount === 0) firstActBg = row.inBackground;
      else if (row.inBackground !== firstActBg) sameBg = false;
      actCount += 1;
      if (sawCompAfterAct) hasCompBetweenActs = true;
    } else if (row.kind === "compaction" && actCount > 0) {
      sawCompAfterAct = true;
    }
  }

  const compacted = actCount > 1 && sameBg && hasCompBetweenActs;
  if (lines < 2 || (sent + received === 0 && !compacted) || onlyReceived) return null;

  const work: AcpmuxActivity[] = [];
  const order: string[] = [];
  const rows: string[] = [];
  let failed = 0;
  let running = false;
  let version = count;

  for (let i = 0; i < count; i += 1) {
    const row = members[i]!;
    const part = parts[i]!;
    for (let j = 0; j < part.work.length; j += 1) work.push(part.work[j]!);
    failed += part.failed;
    if (part.running) running = true;
    for (let j = 0; j < part.order.length; j += 1) {
      const kind = part.order[j]!;
      if (order.indexOf(kind) === -1) order.push(kind);
    }
    rows.push(row.id);
    if (row.id.endsWith(":fold")) rows.push(row.id.slice(0, -5));
    if (row.joined) {
      for (let j = 0; j < row.joined.length; j += 1) rows.push(row.joined[j]!);
    }
    version = (version * 31 + row.version) % 1_000_003;
  }

  return {
    run: {
      sent,
      received,
      work,
      failed,
      running,
      order,
      rows,
      messages: messages ? Array.from(messages) : [],
    },
    version,
  };
}

/// When a running turn's message runs fold (gallery `agent-pane.message-run-fold-timing`,
/// `<html data-message-run-fold>`): `run-end` (shipped), once prose or a card ends the run, the
/// moment its calls fold into their run's line (turns.ts `codexRuns`); `turn-end`, only when the turn
/// ends; `now`, as soon as the run carries a message and draws two lines, the run the agent is still
/// in included, which it did before (Leo, 2026-11-21: "the messages and whatever collapsing and
/// stuff, sometimes it does so too soon in the midst of a turn"). Read once per running turn's shape.
export type MessageRunFoldLook = "run-end" | "turn-end" | "now";
export function messageRunFoldLook(): MessageRunFoldLook {
  const set = typeof document === "undefined" ? undefined : document.documentElement?.dataset.messageRunFold;
  return set === "turn-end" || set === "now" ? set : "run-end";
}

/// Whether the agent is still in the run that ends at `rows[end - 1]`: no paragraph of its own
/// comes after it yet. A message that comes in, the live line or the next call never ends a run;
/// the agent's prose does, as it ends a run of calls (turns.ts `codexRuns`).
function stillInRun(rows: readonly AcpmuxRow[], end: number): boolean {
  for (let at = end; at < rows.length; at += 1) if (rows[at]!.kind === "assistant") return false;
  return true;
}

/// `rows` with each run that carries a message and draws two or more lines folded under its line:
/// the line alone while closed, the line and its rows while open (`expanded` holds the line's id).
/// A run without a message, or of one line, is `rows` as they were. `live`: the rows are a running
/// turn's, whose last run (after the agent's last paragraph) is still going and never folds: a
/// message that comes in, or the next call, stays in sight until the run ends (`messageRunFoldLook`).
export function foldMessageRuns(rows: AcpmuxRow[], expanded: Folds, live = false): AcpmuxRow[] {
  const look = live ? messageRunFoldLook() : "now";
  if (look === "turn-end") return rows;
  let out: AcpmuxRow[] | undefined;
  let index = 0;
  // Rows an open background run already holds (backgroundRuns.ts, which runs first) are its own: a
  // run of task notifications or peers there is never grouped a second time.
  let held: Set<string> | undefined;
  const len = rows.length;
  while (index < len) {
    const rowAtIndex = rows[index]!;
    const run = rowAtIndex.backgroundRun;
    if (run?.rows.length && rowAtIndex.foldOpen) {
      held ??= new Set();
      for (let i = 0; i < run.rows.length; i += 1) held.add(run.rows[i]!);
    }
    let end = index;
    while (end < len) {
      const candidate = rows[end]!;
      if ((held !== undefined && held.has(candidate.id)) || !member(candidate)) break;
      end += 1;
    }
    if (end === index) {
      if (out !== undefined) out.push(rowAtIndex);
      index += 1;
      continue;
    }
    if (look === "run-end" && stillInRun(rows, end)) {
      if (out !== undefined) {
        for (let k = index; k < end; k += 1) out.push(rows[k]!);
      }
      index = end;
      continue;
    }
    const first = rowAtIndex;
    let kept = keptRuns.get(first);
    if (!kept || !sameMembers(kept.members, rows, index, end)) {
      const members = rows.slice(index, end);
      kept = { members, folded: foldedRun(members) };
      keptRuns.set(first, kept);
    }
    const { members, folded } = kept;
    if (!folded) {
      if (out !== undefined) {
        for (let k = 0; k < members.length; k += 1) out.push(members[k]!);
      }
      index = end;
      continue;
    }
    if (out === undefined) out = rows.slice(0, index);
    // The line's id is its first row's key, or the key of the row Find or a link opened it for
    // (`revealFolds`): while that key is in the fold set the line is open, and a click on it
    // closes it by that same key.
    let opened: string | undefined;
    if (expanded.size > 0) {
      const runRows = folded.run.rows;
      for (let k = 0; k < runRows.length; k += 1) {
        const rowId = runRows[k]!;
        if (expanded.has(messageRunRowId(rowId))) {
          opened = rowId;
          break;
        }
      }
    }
    const open = opened !== undefined;
    // The line draws in its first row's frame: the run on screen becomes the line in place, with no
    // unmount and no second entrance (Leo, 2026-11-07, on a run whose steered message the agent
    // read: "the tool call of this thing that got sent in, that came in, flickered a bit"). While
    // open, that first row draws under the line in a frame of its own.
    const frame = rowFrameKey(first);
    if (!kept.line || kept.opened !== opened) {
      kept.opened = opened;
      const line: AcpmuxRow = {
        id: messageRunRowId(opened ?? first.id),
        frame,
        // With the open state: the memoized line and the height cache compare versions only.
        version: folded.version * 2 + (open ? 1 : 0),
        at: first.at,
        kind: MESSAGE_RUN,
        foldOpen: open,
        messageRun: folded.run,
      };
      if (first.settled) line.settled = true;
      kept.line = line;
    }
    out.push(kept.line);
    if (open) {
      out.push({ ...first, frame: `${frame}:${MESSAGE_RUN}` });
      for (let k = 1; k < members.length; k += 1) out.push(members[k]!);
    }
    index = end;
  }
  return out ?? rows;
}

/// The open message-run lines among a turn's rows `rows[start..end)`, which a cached turn compares.
/// A line's id is its first member's (a folded copy of an edit run keeps a suffix, turns.ts FOLDED).
export function openMessageRuns(rows: readonly AcpmuxRow[], start: number, end: number, expanded: Folds): string {
  if (expanded.size === 0) return "";
  let open = "";
  for (let at = start; at < end; at += 1) {
    const id = messageRunRowId(rows[at]!.id);
    if (expanded.has(id)) open += `${id} `;
    if (expanded.has(`${id}:fold`)) open += `${id}:fold `;
  }
  return open;
}

/// The message-run line among `drawn` that folds the row `rowId` away, so Find or a link opens it.
/// When no drawn line holds it (it is behind a closed "Worked for" too, so the line is not drawn
/// yet), `messageRunRowId(rowId)`: once that fold opens, the run that holds the row opens with it
/// (`foldMessageRuns` opens a run for any of its rows' keys). Only for a row that can be in a run.
export function messageRunRevealKey(drawn: readonly AcpmuxRow[], row: AcpmuxRow): string | undefined {
  const line = messageRunFoldFor(drawn, row.id);
  if (line) return line;
  return row.kind === "activity" || row.kind === "compaction" || isReceivedLine(row)
    ? messageRunRowId(row.id)
    : undefined;
}

export function messageRunFoldFor(drawn: readonly AcpmuxRow[], rowId: string): string | undefined {
  for (let i = 0; i < drawn.length; i += 1) {
    const row = drawn[i]!;
    if (row.kind === MESSAGE_RUN && !row.foldOpen && row.messageRun?.rows.includes(rowId)) return row.id;
  }
  return undefined;
}

/// The line's words, in the order a reader takes them in: "Sent 5 messages, ran 2 commands, read a
/// file, received a message". The work between is counted as a run of tool calls counts
/// (toolRunSummary.ts).
export function messageRunSummary(t: Translate, run: AcpmuxMessageRun): string {
  const sentText = run.sent
    ? run.sent === 1
      ? t("messageRun.sent.one")
      : t("messageRun.sent.other", { n: run.sent })
    : undefined;
  const receivedText = run.received
    ? run.received === 1
      ? t("messageRun.received.one")
      : t("messageRun.received.other", { n: run.received })
    : undefined;
  const work = toolRunPhrases(t, run.work);
  // Each phrase in the order its kind first came in the run (`order`), so the line only grows at its
  // end while the run runs, and reads the same once it ended: a message sent after a command never
  // jumps in before it. A finished background task's lead stays first (toolRunSummary.ts).
  const categories = toolRunCategories(run.work);
  const catLen = categories.length;
  const leadLen = work.length - catLen;
  const phrases: string[] = [];
  for (let i = 0; i < leadLen; i += 1) phrases.push(work[i]!);

  let sentUsed = sentText === undefined;
  let receivedUsed = receivedText === undefined;
  let catUsedMask = 0;

  const order = run.order;
  if (order) {
    for (let i = 0; i < order.length; i += 1) {
      const kind = order[i]!;
      if (kind === "sent") {
        if (!sentUsed) {
          sentUsed = true;
          phrases.push(sentText!);
        }
      } else if (kind === "received") {
        if (!receivedUsed) {
          receivedUsed = true;
          phrases.push(receivedText!);
        }
      } else {
        for (let c = 0; c < catLen; c += 1) {
          if (categories[c] === kind) {
            const bit = 1 << c;
            if ((catUsedMask & bit) === 0) {
              catUsedMask |= bit;
              phrases.push(work[leadLen + c]!);
            }
            break;
          }
        }
      }
    }
  }
  // A run read before it kept its order draws as it did: messages sent, the work, then received.
  if (!sentUsed) phrases.push(sentText!);
  for (let c = 0; c < catLen; c += 1) {
    if ((catUsedMask & (1 << c)) === 0) phrases.push(work[leadLen + c]!);
  }
  if (!receivedUsed) phrases.push(receivedText!);

  if (phrases.length === 0) return "";
  const sep = t("toolRun.separator");
  let text = phrases[0]!;
  for (let i = 1; i < phrases.length; i += 1) text += sep + phrases[i]!;
  return text.charAt(0).toUpperCase() + text.slice(1);
}
