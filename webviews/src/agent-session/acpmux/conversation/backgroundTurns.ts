// Turns the agent ran on its own (acpmux `background_turn` records): a background task or subagent
// finished, a scheduled wakeup or /loop tick, a hook. One with nothing new to tell draws as one
// muted line that opens on click, and never as a message (Leo, on a chat message that said only
// "Nothing new for you yet.": "why do you guys keep sending me this/get pinged to send this").
// acpmux decides `quiet`; this pass never decides it again. A turn the person started, and a
// background turn acpmux did not call quiet, draw exactly as before.
//
// acpmux also weighs the task whose end started the turn, from the task's own event (Leo,
// 2026-11-03: "there's like... background tasks worth responding to and not worth responding
// to"; acpmux hub/background_cause.rs): a step, an interim stop or a monitor tick (`silent`) draws
// no line; a final result (`result`) goes onto the call that started the task, marked new; a
// failure always draws. Whatever the turn said is the agent's own message, never the call's
// (direct.ts `settleReaction`). backgroundReaction.experiment.ts holds the looks.
import { experimentArm } from "../../../experiments/experiment";
import type { AcpmuxBackgroundCause, AcpmuxBackgroundTurn, AcpmuxBackgroundWeight, AcpmuxRow } from "../model";
import type { Folds } from "./viewFolds";
import type { Translate } from "../i18n";
import { backgroundReactionLook, reactsOnCall } from "./backgroundReaction.experiment";
import { backgroundTurnLook, backgroundTurnsInline } from "./backgroundTurnLook.experiment";
import { isQuietThought, isThought } from "./thoughts";
import { isVisiblyEmptyMessage } from "./visibleMessage";

/// The line of one background turn (direct.ts makes it at the turn's started record). Its rows are
/// the rows an event between its started and ended record made (`inBackground`).
export const BACKGROUND_TURN = "backgroundTurn";

export const backgroundTurnRowId = (id: string) => `${BACKGROUND_TURN}-${id}`;

/// What a `background_turn` record says, or undefined for a malformed one.
export function backgroundTurnRecord(
  msg: Record<string, unknown> | undefined,
): (AcpmuxBackgroundTurn & { state: "started" | "ended" }) | undefined {
  if (!msg || typeof msg.id !== "string" || !msg.id) return undefined;
  if (msg.state !== "started" && msg.state !== "ended") return undefined;
  const trigger = typeof msg.trigger === "string" ? msg.trigger : "system";
  const record: AcpmuxBackgroundTurn & { state: "started" | "ended" } = {
    state: msg.state,
    id: msg.id,
    trigger,
    running: msg.state === "started",
  };
  if (msg.state === "ended") {
    record.quiet = msg.quiet === true;
    if (typeof msg.reason === "string") record.reason = msg.reason;
  } else {
    const cause = backgroundCause(msg.cause);
    if (cause) record.cause = cause;
  }
  return record;
}

const WEIGHT_SET: ReadonlySet<AcpmuxBackgroundWeight> = new Set(["silent", "result", "failure"]);
const SAYS_NOTHING_RE = /^[\s.·•…]*$/u;
const text = (value: unknown) => (typeof value === "string" && value ? value : undefined);

/// A started record's `cause`, or undefined for none or a malformed one.
function backgroundCause(value: unknown): AcpmuxBackgroundCause | undefined {
  if (!value || typeof value !== "object") return undefined;
  const cause = value as Record<string, unknown>;
  const weight =
    typeof cause.weight === "string" && WEIGHT_SET.has(cause.weight as AcpmuxBackgroundWeight)
      ? (cause.weight as AcpmuxBackgroundWeight)
      : undefined;
  const kind = text(cause.kind);
  const status = text(cause.status);
  if (!weight || !kind || !status) return undefined;
  const origin = text(cause.origin);
  const summary = text(cause.summary);
  const out: AcpmuxBackgroundCause = { kind, status, weight };
  if (origin) out.origin = origin;
  if (summary) out.summary = summary;
  return out;
}

/// How much the task whose end started this turn is worth, in the arms that read it; undefined in
/// the folded-run arm and for a turn acpmux did not weigh (a log from before it did).
export function backgroundWeight(turn: AcpmuxBackgroundTurn): AcpmuxBackgroundWeight | undefined {
  if (!turn.cause || experimentArm(backgroundReactionLook) === "fold") return undefined;
  return turn.cause.weight;
}

/// Whether a background turn's line stands for its rows: while it runs, and once it ended quiet.
/// One that ended with something to say draws its rows as they came, with no line.
/// A silent one always folds: whatever it said goes with its task's call.
/// One whose call took its task's end and that said something (`ownTurn`) never folds, whatever its
/// weight: its rows are the agent's own turn.
export const foldsBackground = (row: AcpmuxRow): boolean =>
  row.kind === BACKGROUND_TURN &&
  row.background !== undefined &&
  row.background.ownTurn !== true &&
  (row.background.running || row.background.quiet === true || backgroundWeight(row.background) === "silent");

/// Whether a background turn ended and its rows draw at rest: it ended with something to say
/// (`foldsBackground`), or, inline, it ended at all, as its calls draw where they ran
/// (`hiddenInBackground`) whatever acpmux called it. turns.ts ends such a turn on its row of actions.
export const endsDrawingRows = (row: AcpmuxRow): boolean =>
  row.kind === BACKGROUND_TURN &&
  row.background !== undefined &&
  !row.background.running &&
  (!foldsBackground(row) || backgroundTurnsInline(experimentArm(backgroundTurnLook)));

/// Whether a background turn's reply says nothing: only dots, middle dots, bullets or an ellipsis
/// ("·", ".", "…"), which Claude answers a task's end with (Leo, 2026-11-02: "why do you still do
/// these"). Such a reply is never the agent's own turn: its task's call keeps its mark and the turn
/// folds as quiet (direct.ts `settleReaction`).
export function saysNothing(reply: string): boolean {
  return SAYS_NOTHING_RE.test(reply);
}

/// Whether a background turn's reply is quiet, as acpmux decides it for the turns Claude Code runs on
/// its own (hub/background_turn.rs `is_quiet`, the one rule): at most one short line, with no
/// question and no link. The pane reads it only for the turn a background command's finish opens
/// (bgDoneNotice.ts), which acpmux prompts itself and so never brackets.
export function isQuietReply(reply: string): boolean {
  const text = reply.trim();
  const len = text.length;
  if (len === 0) return true;
  if (len > QUIET_LINE * 2 || text.includes("?") || text.includes("://")) return false;
  // `text` is trimmed, so any newline means both the first line and the last line are non-empty,
  // hence at least 2 non-empty lines.
  if (text.includes("\n")) return false;
  if (len <= QUIET_LINE) return true;
  let codePoints = 0;
  for (let i = 0; i < len; i += 1) {
    const code = text.charCodeAt(i);
    if (code >= 0xd800 && code <= 0xdbff && i + 1 < len) {
      const next = text.charCodeAt(i + 1);
      if (next >= 0xdc00 && next <= 0xdfff) i += 1;
    }
    codePoints += 1;
    if (codePoints > QUIET_LINE) return false;
  }
  return true;
}
/// acpmux's `SHORT_LINE`: the longest reply, in characters, that still reads as one short line.
const QUIET_LINE = 160;

/// A background command's finish that ran as a background turn (bgDoneNotice.ts `bg-done-<task>`).
const isBgDone = (turn: AcpmuxBackgroundTurn) => turn.id.startsWith("bg-done-");

/// Whether a background turn draws its line: one that folds, while it runs or once it has a row of
/// its own to open to. A quiet one that ended with none has nothing to show (Leo, 2026-11-03: "these
/// background updates don't really expand out to anything? idk what those are even for").
/// Weighed by acpmux: a turn whose call carries it (`attached`, in the arms that put it there) draws
/// no line; a silent one draws none either, unless it ended with something to say and no call took
/// it, so its words keep a line to open; a result names its task even with no row to open; a
/// failure always draws.
export function drawsBackgroundLine(row: AcpmuxRow): boolean {
  if (!foldsBackground(row)) return false;
  const turn = row.background!;
  const weight = backgroundWeight(turn);
  // Inline (backgroundTurnLook.experiment.ts), only a line that names its task stays: its failure
  // or its result. "Background update", "Scheduled check" and the rest draw nothing; the turn's
  // tool calls draw where they ran (`hiddenInBackground`).
  if (backgroundTurnsInline(experimentArm(backgroundTurnLook)) && weight !== "failure" && weight !== "result")
    return false;
  if (weight !== "failure" && turn.attached && reactsOnCall(experimentArm(backgroundReactionLook))) return false;
  switch (weight) {
    case "silent":
      return !turn.running && turn.quiet !== true && turn.hasRows === true;
    case "result":
    case "failure":
      return true;
    default:
      return turn.running || turn.hasRows === true;
  }
}

/// Whether a background turn that does not fold still draws its line, over its rows: a failure
/// that ended with something to say keeps its named line, so a long reply never hides what failed
/// (cmux#33319). Its rows draw as they came under it; the line opens nothing.
/// A background command's finish that reported something keeps its line too: the line is the
/// prompt its report answers, and without it the report read as an answer to nothing.
export function headsBackground(row: AcpmuxRow): boolean {
  if (row.kind !== BACKGROUND_TURN || !row.background || foldsBackground(row)) return false;
  const weight = backgroundWeight(row.background);
  return weight === "failure" || (weight === "result" && isBgDone(row.background));
}

/// Update the owner set while a caller is already walking the transcript. Keeping this mutation
/// beside that walk avoids a second O(rows) pass on every streamed snapshot.
export function collectFoldedBackgroundId(closed: Set<string>, row: AcpmuxRow, expanded: Folds): void {
  if (row.kind !== BACKGROUND_TURN || !row.background) return;
  // Inline there is no line to open: a running or quiet turn's reply stays hidden whatever `expanded`
  // holds, and any other turn's reply draws, as a silent one that ended with something to say has no
  // line left to open to it.
  const inline = backgroundTurnsInline(experimentArm(backgroundTurnLook));
  const hides = inline
    ? foldsBackground(row) && (row.background.running || row.background.quiet === true)
    : foldsBackground(row) && !expanded.has(row.id);
  if (hides) closed.add(row.background.id);
  else closed.delete(row.background.id);
}

/// `rows` with each background turn's line and rows as they draw: a folding line stands alone
/// while closed and its rows follow it while open (`expanded` holds its id); a line that does not
/// fold draws nothing and its rows stay; a folding line with nothing to open to draws nothing. Without a background turn, `rows` itself.
/** IDs whose owner background line currently hides its rows. Kept separately from the
 * current prompt: a background subagent may end after a newer user prompt, but its done line
 * still belongs behind the original background line. A later owner update wins for an ID.
 */
function collectFoldedBackgroundIdWithInline(
  closed: Set<string>,
  row: AcpmuxRow,
  expanded: Folds,
  inline: boolean,
): void {
  if (row.kind !== BACKGROUND_TURN || !row.background) return;
  const hides = inline
    ? foldsBackground(row) && (row.background.running || row.background.quiet === true)
    : foldsBackground(row) && !expanded.has(row.id);
  if (hides) closed.add(row.background.id);
  else closed.delete(row.background.id);
}

export function foldedBackgroundIds(rows: readonly AcpmuxRow[], expanded: Folds): Set<string> {
  const closed = new Set<string>();
  const inline = backgroundTurnsInline(experimentArm(backgroundTurnLook));
  for (let i = 0; i < rows.length; i += 1) collectFoldedBackgroundIdWithInline(closed, rows[i]!, expanded, inline);
  return closed;
}

export function foldBackgroundTurns(rows: AcpmuxRow[], expanded: Folds): AcpmuxRow[] {
  let hasBackgroundTurn = false;
  for (let i = 0; i < rows.length; i += 1) {
    if (rows[i]!.kind === BACKGROUND_TURN) {
      hasBackgroundTurn = true;
      break;
    }
  }
  if (!hasBackgroundTurn) return rows;
  const inline = backgroundTurnsInline(experimentArm(backgroundTurnLook));
  const closed = new Set<string>();
  for (let i = 0; i < rows.length; i += 1) collectFoldedBackgroundIdWithInline(closed, rows[i]!, expanded, inline);
  const folding = closed.size === 0 ? closed : foldedWithoutWork(rows, 0, rows.length, closed);
  const out: AcpmuxRow[] = [];
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    // A line that draws nothing still draws while open (Find opened it), so it can close again.
    if (row.kind === BACKGROUND_TURN) {
      if (
        drawsBackgroundLine(row) ||
        headsBackground(row) ||
        (!inline && expanded.has(row.id) && foldsBackground(row) && row.background?.hasRows === true)
      ) {
        out.push(row);
      }
      continue;
    }
    if (row.inBackground !== undefined && folding.has(row.inBackground) && (row.kind === "assistant" || !inline)) {
      continue;
    }
    out.push(row);
  }
  return out;
}

/// Whether `row` is hidden behind its background turn (`folded`, from `foldedBackgroundIds`). With
/// one line per turn, every row of a closed one is. Inline (Leo, 2026-11-11: "it should maybe
/// arguably just be treated like a normal tool call"), a folding turn's tool calls draw where they
/// ran, as any other call does, and only its reply stays hidden: a turn acpmux called quiet has
/// nothing to tell (Leo: "why do you guys keep sending me this/get pinged to send this"), and a
/// running one's reply waits until acpmux says whether it is.
export function hiddenInBackground(row: AcpmuxRow, folded: ReadonlySet<string>): boolean {
  if (row.inBackground === undefined || !folded.has(row.inBackground)) return false;
  return row.kind === "assistant" || !backgroundTurnsInline(experimentArm(backgroundTurnLook));
}

/// Whether `row` draws work of its own inline (a call, a thought with words to read, any row that is
/// not the agent's text): what a turn's "Worked for" folds over.
/// What a row of a quiet background turn draws inline: "thought" (a thought that draws, which a
/// "Worked for" folds), "call" (a tool call or any other row that is the turn's own content), or
/// nothing (its reply, its line, its footer).
const inlineWork = (row: AcpmuxRow): "thought" | "call" | undefined => {
  if (row.kind === "activity") {
    const items = row.items;
    if (!items || items.length === 0) return undefined;
    let hasThought = false;
    for (let i = 0; i < items.length; i += 1) {
      const item = items[i]!;
      if (item.tool !== undefined) return "call";
      if (!hasThought && isThought(item) && !isQuietThought(item)) hasThought = true;
    }
    return hasThought ? "thought" : undefined;
  }
  return row.kind === "assistant" || row.kind === BACKGROUND_TURN || row.kind === "turnSummary" || row.kind === "typing"
    ? undefined
    : "call";
};

/// `folded` without the ended background turns in `rows[start..end)` whose only inline work is
/// thought: such a turn draws a "Worked for" over its thought, and its answer always draws under it.
/// Inline, a quiet turn hid its reply while its thought drew, so a turn of one thought and two
/// sentences read as "Background task finished", "Worked for", then nothing, its answer nowhere
/// (Leo, 2026-11-25: "this is extremely strange"). A quiet turn of calls keeps its calls as its
/// content and its quiet reply hidden (backgroundTurnInline.test.ts), and one that only replied
/// still draws nothing but its line. `folded` itself when nothing changes (no allocation on the
/// common path).
const CHANGING_TOOL_KINDS = new Set(["edit", "delete", "move"]);

function hasChangingTool(row: AcpmuxRow): boolean {
  if (row.kind !== "activity" || !row.items) return false;
  const items = row.items;
  for (let i = 0; i < items.length; i += 1) {
    const kind = items[i]!.tool?.kind;
    if (kind !== undefined && CHANGING_TOOL_KINDS.has(kind)) return true;
  }
  return false;
}

export function foldedWithoutWork(
  rows: readonly AcpmuxRow[],
  start: number,
  end: number,
  folded: ReadonlySet<string>,
): ReadonlySet<string> {
  if (folded.size === 0 || !backgroundTurnsInline(experimentArm(backgroundTurnLook))) return folded;
  // Per ended turn whose line this stretch holds: the most its rows draw inline, a call outranking
  // a thought. Per running turn whose line this stretch holds: once it has already produced
  // anything that can never end as `quiet: true` on the server (joined reply text crossing the
  // quiet threshold, or a file-changing tool call), reveal its replies immediately rather than
  // hiding them behind a running bracket that may stay open for hours.
  let work: Map<string, "thought" | "call" | undefined> | undefined;
  let running: Map<string, { text: string; loud: boolean }> | undefined;
  for (let at = start; at < end; at += 1) {
    const row = rows[at]!;
    if (row.kind === BACKGROUND_TURN && row.background && folded.has(row.background.id)) {
      if (row.background.running) {
        if (!running) running = new Map();
        running.set(row.background.id, { text: "", loud: false });
      } else {
        if (!work) work = new Map();
        work.set(row.background.id, undefined);
      }
      continue;
    }
    const id = row.inBackground;
    if (id === undefined) continue;
    const live = running?.get(id);
    if (live && !live.loud) {
      if (row.kind === "assistant" && !isVisiblyEmptyMessage(row)) {
        if (row.text) live.text += row.text;
        if (!isQuietReply(live.text)) live.loud = true;
      } else if (hasChangingTool(row)) {
        live.loud = true;
      }
      continue;
    }
    if (!work) continue;
    const existing = work.get(id);
    if (existing === "call" || (existing === undefined && !work.has(id))) continue;
    const drawn = inlineWork(row);
    if (drawn) work.set(id, drawn);
  }
  let out: Set<string> | undefined;
  if (work) {
    for (const [id, drawn] of work) {
      if (drawn !== "thought") continue;
      if (!out) out = new Set(folded);
      out.delete(id);
    }
  }
  if (running) {
    for (const [id, state] of running) {
      if (!state.loud) continue;
      if (!out) out = new Set(folded);
      out.delete(id);
    }
  }
  return out ?? folded;
}

/// The ids of the open background lines in `rows[start..end)`, which a cached turn compares.
export function openBackgroundTurns(rows: readonly AcpmuxRow[], start: number, end: number, expanded: Folds): string {
  if (expanded.size === 0) return "";
  let open = "";
  for (let at = start; at < end; at += 1) {
    const row = rows[at]!;
    if (row.kind !== BACKGROUND_TURN) continue;
    // Its own line, and the "Worked for" over its work once it ended (turns.ts `foldTailTurns`).
    const worked = expanded.has(`worked-${row.id}`);
    if (worked || expanded.has(row.id)) open += `${row.id}${worked ? "+" : ""} `;
  }
  return open;
}

/// The line's words: what started the turn.
/// Weighed, a failure says so and a result names its task in the notification's own words.
export function backgroundTurnLabel(t: Translate, turn: AcpmuxBackgroundTurn): string {
  const weight = backgroundWeight(turn);
  if (weight === "failure") return turn.cause?.summary ?? t("backgroundTurn.failed");
  if (weight === "result" && turn.cause?.summary) return turn.cause.summary;
  if (turn.trigger === "task_notification") return t("backgroundTurn.task");
  if (turn.trigger === "scheduled") return t("backgroundTurn.scheduled");
  return t("backgroundTurn.other");
}
