// Turns something other than the person started that said nothing to them leave the transcript and
// go into the composer hat as one finished line each (subagents/SubagentTray.tsx, kind `turn`). Leo,
// 2026-11-25, on a transcript of bare "Worked for 3s >" rows with nothing between them: "so... why
// were these 0 text output from you (is that a personal setting on my end)", then "oh. i guess if
// there was no reply... but you still had the worked for/thinking... should it stay in the
// transcript or just get folded into the composer hat?". The hat it is.
//
// A turn is silent when all of these hold:
// - Something other than the person started it: acpmux's background turn (a task's or a subagent's
//   end, a scheduled wakeup, a hook; backgroundTurns.ts), or a prompt that is not the person's
//   (acpmux's inbox notice, a task notification, bookkeeping, a tool's notice; incomingMessage.ts)
//   that started work. Another agent's message is words for the person and stays, as does a fire.
// - It ended: a running turn stays where it runs until it ends.
// - It said nothing that draws: no reply with words, or acpmux called it quiet (its reply is hidden
//   then anyway). A failed task's turn always stays.
// - Its rows are only work: calls, thoughts, a compaction and its footer. Anything else (an ask, a
//   permission, a plan, a failure, a card) keeps the whole turn where it is.
// - It had no effects: no file edit, no message to another agent or chat, no PR opened, merged or
//   landed, no push. Such a turn keeps its one folded "Worked for" line in the transcript, since work
//   happened there.
import type { AcpmuxActivity, AcpmuxBackgroundTurn, AcpmuxRow } from "../model";
import { continuesTurn, opensTurn } from "../turnStart";
import { BACKGROUND_TURN, backgroundWeight } from "./backgroundTurns";
import { toolGroups } from "./toolGroups";
import { isVisiblyEmptyMessage } from "./visibleMessage";
import { exactKeptPrefix, keptWith, noteKeptPrefix } from "./prefixFlatMap";

/// One silent turn, as the hat lists it.
export type SilentTurn = {
  /// Its opener's row id: the hat line's key.
  id: string;
  /// The background turn acpmux recorded, which names what started it; none for a prompt's turn.
  background?: AcpmuxBackgroundTurn;
  startedAt: number;
  endedAt: number;
  /// What a quiet turn wrote that the transcript never drew.
  reply?: string;
  /// Each call's words, in order (at most `MAX_STEPS`).
  steps: readonly string[];
};

export type SilentSplit = { rows: AcpmuxRow[]; silent: readonly SilentTurn[] };

const MAX_STEPS = 12;
const NONE: readonly SilentTurn[] = [];

/// Shell commands with an effect past the turn: a PR opened, changed, merged or landed, a push, a
/// message to a person or another agent.
const EFFECT_COMMAND =
  /\b(?:gh\s+pr\s+(?:create|merge|close|edit|comment|review|ready)|glaeda-gh\s+(?:land|merge)|git\s+push|wt\s+push|slack-post|acpmux\s+(?:send|task\s+done|deliver|inbox\s+send)|cmux\s+agent\s+message)\b/;
const EDIT_KINDS = new Set(["edit", "fileChange", "delete", "move"]);
const EFFECT_GROUP_TYPES = new Set(["send", "sendGroup", "message", "subsession", "subsessionGroup"]);

/// Whether `items` did something past the turn (see the file's head).
function hasEffects(items: readonly AcpmuxActivity[]): boolean {
  if (items.length === 0) return false;
  for (let i = 0; i < items.length; i += 1) {
    const tool = items[i]!.tool;
    if (!tool) continue;
    if (tool.kind && EDIT_KINDS.has(tool.kind)) return true;
    if ((tool.command && EFFECT_COMMAND.test(tool.command)) || EFFECT_COMMAND.test(tool.title)) return true;
  }
  const groups = toolGroups(items);
  for (let i = 0; i < groups.length; i += 1) {
    if (EFFECT_GROUP_TYPES.has(groups[i]!.type)) return true;
  }
  return false;
}

/// A prompt that is not the person's and is no fire: its turn may be silent.
function agentOpener(row: AcpmuxRow): boolean {
  const incoming = row.incoming;
  // The hidden opener of a turn carrying the person's steer (direct.ts `openCarriedTurn`) answers him.
  if (row.kind !== "user" || !incoming || row.pending || row.failed || row.received || row.carries) return false;
  if (incoming.kind === "inbox" || incoming.kind === "notice" || incoming.kind === "hidden") return true;
  // Another agent's message is words for the person; only a tool's notice that is no fire may go.
  return (
    incoming.kind === "message" &&
    !incoming.message.fromPerson &&
    incoming.message.notice !== undefined &&
    incoming.message.notice.severity !== "fire"
  );
}

/// Reads one turn's own rows; undefined as soon as one keeps the turn in the transcript.
function readWork(rows: readonly AcpmuxRow[], quiet: boolean): Work | undefined {
  const items: AcpmuxActivity[] = [];
  let reply = "";
  let endedAt = 0;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    endedAt = Math.max(endedAt, row.workEndedAt ?? row.at);
    switch (row.kind) {
      case "activity": {
        const rowItems = row.items;
        if (rowItems) {
          for (let j = 0; j < rowItems.length; j += 1) {
            const item = rowItems[j]!;
            if (item.status === "failed" || item.tool?.status === "failed") return undefined;
            items.push(item);
          }
        }
        break;
      }
      case "assistant":
        if (isVisiblyEmptyMessage(row)) break;
        if (!quiet) return undefined;
        reply += (reply ? "\n" : "") + (row.text ?? "").trim();
        break;
      case "turnSummary":
        if (row.status !== undefined && row.status !== "completed") return undefined;
        if (row.durationMs !== undefined) endedAt = Math.max(endedAt, rows[0]!.at + row.durationMs);
        break;
      case "compaction":
        break;
      default:
        return undefined;
    }
  }
  if (hasEffects(items)) return undefined;
  return { items, reply, endedAt };
}

type Work = { items: AcpmuxActivity[]; reply: string; endedAt: number };

/// Each turn's reading by its opener row, kept while its rows are the same objects: a streamed
/// snapshot rebuilds only the rows that changed (direct.ts), so a long chat's ended turns are read
/// once, never per token.
const readings = new WeakMap<AcpmuxRow, { own: readonly AcpmuxRow[]; quiet: boolean; work: Work | undefined }>();

function sameRows(a: readonly AcpmuxRow[], b: readonly AcpmuxRow[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function readTurn(opener: AcpmuxRow, own: readonly AcpmuxRow[], quiet: boolean): Work | undefined {
  const kept = readings.get(opener);
  if (kept && kept.quiet === quiet && sameRows(kept.own, own)) return kept.work;
  const work = readWork(own, quiet);
  readings.set(opener, { own, quiet, work });
  return work;
}

function stepsOf(items: readonly AcpmuxActivity[]): string[] {
  const steps: string[] = [];
  for (let i = 0; i < items.length; i += 1) {
    const tool = items[i]!.tool;
    if (!tool) continue;
    const step = tool.description || tool.title;
    if (step.trim() === "") continue;
    steps.push(step);
    if (steps.length === MAX_STEPS) break;
  }
  return steps;
}

function silentTurn(id: string, startedAt: number, work: Work, background?: AcpmuxBackgroundTurn): SilentTurn {
  const turn: SilentTurn = {
    id,
    startedAt,
    endedAt: Math.max(startedAt, work.endedAt),
    steps: stepsOf(work.items),
  };
  if (background) turn.background = background;
  if (work.reply) turn.reply = work.reply;
  return turn;
}

/// A row that changes no turn's reading while the chat's last turn runs: no prompt (every turn
/// boundary is a `user` row, turnStart.ts), no background turn line and none of one's rows.
const inertTail = (row: AcpmuxRow): boolean =>
  row.kind !== "user" && row.kind !== BACKGROUND_TURN && row.inBackground === undefined;

/// The last split, which the next reuses when only the running turn's tail changed.
let lastSplit: { rows: readonly AcpmuxRow[]; split: SilentSplit } | undefined;

/// `rows` without the silent turns' rows, and those turns oldest first. `working`: the chat's last
/// turn still runs, so it stays. Without a silent turn, `rows` itself.
///
/// A streamed token, thought or call replaces or appends rows of the running last turn and keeps
/// every other row object (direct.ts): such a split is the last one with its tail swapped, a
/// pointer compare per row instead of reading every turn again. The running turn always stays
/// (`working`), and a tail of inert rows (`inertTail`) moves no turn's bounds, so the split's
/// drop set and silent turns are the same.
function allInertFrom(rows: readonly AcpmuxRow[], from: number): boolean {
  for (let at = from; at < rows.length; at += 1) if (!inertTail(rows[at]!)) return false;
  return true;
}

export function splitSilentTurns(rows: AcpmuxRow[], working: boolean): SilentSplit {
  const last = lastSplit;
  if (working && last) {
    if (last.rows === rows) return last.split;
    if (rows.length >= last.rows.length) {
      const prev = last.rows;
      const same = exactKeptPrefix(prev, rows);
      // Rows past `same` hold no prompt, so they sit in the chat's last turn, which runs and stays:
      // the last split kept them as its own last rows (checked, never assumed).
      const tailReusable =
        same > 0 &&
        allInertFrom(prev, same) &&
        allInertFrom(rows, same) &&
        (last.split.rows === prev || tailKept(prev, same, last.split.rows));
      if (tailReusable) {
        let split: SilentSplit;
        if (last.split.rows === prev) {
          split = { rows, silent: last.split.silent };
        } else {
          const keep = last.split.rows.length - (prev.length - same);
          const out = keptWith(last.split.rows, keep, rows.slice(same));
          noteKeptPrefix(out, last.split.rows, keep, true);
          split = { rows: out, silent: last.split.silent };
        }
        lastSplit = { rows, split };
        return split;
      }
    }
  }
  const split = splitSilentTurnsFull(rows, working);
  lastSplit = working ? { rows, split } : undefined;
  return split;
}

/// Whether the last split kept `prev`'s rows from `from` on, as its own last rows.
function tailKept(prev: readonly AcpmuxRow[], from: number, kept: readonly AcpmuxRow[]): boolean {
  const offset = kept.length - (prev.length - from);
  if (offset < 0) return false;
  for (let at = from; at < prev.length; at += 1) if (kept[offset + at - from] !== prev[at]) return false;
  return true;
}

/// The split read from every row, no reuse (tests compare the reused split with it).
const EMPTY_OWN: readonly AcpmuxRow[] = [];

export function splitSilentTurnsFull(rows: AcpmuxRow[], working: boolean): SilentSplit {
  // Single pass: collect candidate background turns, their members, and whether any agent opener exists.
  let bgCandidates: AcpmuxRow[] | undefined;
  let members: Map<string, AcpmuxRow[]> | undefined;
  let hasAgentOpener = false;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.inBackground !== undefined) {
      if (!members) members = new Map();
      const list = members.get(row.inBackground);
      if (list) list.push(row);
      else members.set(row.inBackground, [row]);
    }
    if (row.kind === BACKGROUND_TURN) {
      if (!bgCandidates) bgCandidates = [];
      bgCandidates.push(row);
    } else if (!hasAgentOpener && agentOpener(row)) {
      hasAgentOpener = true;
    }
  }
  if (!bgCandidates && !hasAgentOpener) return { rows, silent: NONE };
  const drop = new Set<string>();
  const silent: SilentTurn[] = [];
  // Background turns: their line and the rows they made (`inBackground`), wherever they sit.
  if (bgCandidates) {
    for (let i = 0; i < bgCandidates.length; i += 1) {
      const row = bgCandidates[i]!;
      const turn = row.background;
      if (!turn || turn.running || turn.ownTurn) continue;
      if (backgroundWeight(turn) === "failure") continue;
      // A subagent's end hands the chat its report: the turn's line is "Report from <the subagent>",
      // which opens to the report (subagents/SubagentReportLine.tsx). Those are the subagent's words
      // for the person, as another agent's message is, so the turn stays even when the agent's own
      // reply was quiet.
      if (turn.cause?.kind === "subagent") continue;
      const own = members?.get(turn.id) ?? EMPTY_OWN;
      const work = readTurn(row, own, turn.quiet === true);
      if (!work) continue;
      drop.add(row.id);
      for (let j = 0; j < own.length; j += 1) drop.add(own[j]!.id);
      silent.push(silentTurn(row.id, row.at, work, turn));
    }
  }
  // Prompts' turns: the opener up to the next prompt that opens one, without the background turns'
  // rows among them.
  if (hasAgentOpener) {
    let at = 0;
    while (at < rows.length) {
      const candidateOpener = rows[at]!;
      if (!(opensTurn(candidateOpener) && !candidateOpener.pending && !candidateOpener.failed)) {
        at += 1;
        continue;
      }
      const start = at++;
      while (at < rows.length) {
        const row = rows[at]!;
        if (row.kind === "user" && !row.pending && !row.failed && !continuesTurn(row)) break;
        at += 1;
      }
      if (!agentOpener(candidateOpener) || (working && at === rows.length)) continue;
      const own: AcpmuxRow[] = [];
      let hasNestedUser = false;
      for (let i = start + 1; i < at; i += 1) {
        const row = rows[i]!;
        if (row.kind === BACKGROUND_TURN || row.inBackground !== undefined) continue;
        if (row.kind === "user") {
          hasNestedUser = true;
          break;
        }
        own.push(row);
      }
      if (hasNestedUser) continue;
      const work = readTurn(candidateOpener, own, false);
      // A prompt with no work after it is only its own line; it stays.
      if (!work || work.items.length === 0) continue;
      drop.add(candidateOpener.id);
      for (let i = 0; i < own.length; i += 1) drop.add(own[i]!.id);
      silent.push(silentTurn(candidateOpener.id, candidateOpener.at, work));
    }
  }
  if (silent.length === 0) return { rows, silent: NONE };
  if (silent.length > 1) {
    silent.sort((a, b) => a.startedAt - b.startedAt || a.id.localeCompare(b.id));
  }
  const kept: AcpmuxRow[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (!drop.has(row.id)) kept.push(row);
  }
  return { rows: kept, silent };
}
