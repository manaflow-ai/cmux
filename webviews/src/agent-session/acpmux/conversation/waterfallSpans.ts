// A finished turn's waterfall (TurnWaterfall.tsx): each timed tool call and thought as a span on
// one time axis from the turn's start, so a slow turn shows where its time went. Pure, so the
// footer's toggle costs nothing until the reader opens it.
import type { AcpmuxActivity, AcpmuxRow, AcpmuxModelCall } from "../model";
import { rowFailed } from "./toolFailure";
import { isDraftCall } from "./toolGroups";

/// The bar's tone: what kind of work the span was (TurnWaterfall.css).
export type WaterfallTone = "shell" | "read" | "edit" | "web" | "other" | "thought";

export type WaterfallSpan = {
  item: AcpmuxActivity;
  /// The call's id, which a tap on its bar opens; a thought has none.
  toolId?: string;
  tone: WaterfallTone;
  /// Offsets from the axis's start, in ms.
  from: number;
  to: number;
  failed: boolean;
};

export type Waterfall = {
  /// The axis: the turn's start to its end (or the last span's end, if later), in epoch ms.
  start: number;
  total: number;
  spans: WaterfallSpan[];
  /// The call that took longest, called out on its row (never a thought: the tag says which call
  /// to look at); undefined with fewer than two calls.
  slowest?: number;
  /// The stretches of the axis no span covers, as offsets in ms: the model reading, deciding and
  /// writing its reply with no tool or thought running. Without them a turn of one 2.7s call on a
  /// 14.1s axis drew most of its time as nothing (Leo, 2026-11-05: "im not sure what the total thing
  /// is meant to represent").
  gaps: { from: number; to: number }[];
  /// The gaps' sum: the spans' union and this make the whole axis.
  gapTotal: number;
};

/// The stretches of [0, total] that no span covers, in order.
export function waterfallGaps(
  spans: readonly Pick<WaterfallSpan, "from" | "to">[],
  total: number,
): { from: number; to: number }[] {
  const gaps: { from: number; to: number }[] = [];
  let sorted = true;
  for (let i = 1; i < spans.length; i += 1) {
    if (spans[i]!.from < spans[i - 1]!.from) {
      sorted = false;
      break;
    }
  }
  const ordered = sorted ? spans : [...spans].sort((a, b) => a.from - b.from);
  let covered = 0;
  for (let i = 0; i < ordered.length; i += 1) {
    const span = ordered[i]!;
    if (span.from > covered) gaps.push({ from: covered, to: span.from });
    if (span.to > covered) covered = span.to;
  }
  if (covered < total) gaps.push({ from: covered, to: total });
  return gaps;
}

/// How many spans an opened waterfall draws before its "Show N more": a turn of hundreds of calls
/// opens in constant time, and the rest draw only when asked.
export const WATERFALL_FIRST = 40;

export function waterfallTone(item: AcpmuxActivity): WaterfallTone {
  const tool = item.tool;
  if (!tool) return "thought";
  switch (tool.kind) {
    case "execute":
      return tool.command ? "shell" : "other";
    case "read":
    case "search":
      return "read";
    case "edit":
    case "delete":
    case "move":
    case "fileChange":
      return "edit";
    case "fetch":
      return "web";
    default:
      return "other";
  }
}

/// When a span began and ended: a shell that went on in the background ran until it ended there
/// (toolGroups.ts toolDuration); a thought, from its first chunk to its latest.
function spanTimes(item: AcpmuxActivity): [number | undefined, number | undefined] {
  const tool = item.tool;
  if (!tool) return [item.startedAt, item.endedAt];
  return [tool.startedAt, tool.background ? tool.background.endedAt : tool.endedAt];
}

/// Failed by its status or exit, or in the background by how it ended there.
const spanFailed = (item: AcpmuxActivity) =>
  item.tool ? rowFailed(item.tool) || item.tool.background?.state === "failed" : false;

const endsKeys = new WeakMap<readonly AcpmuxActivity[], string>();

/// Where and how `work`'s background shells ended, exactly: a shell that ends after its turn's
/// summary changes only its activity row, never the footer's version, so the footer's memo
/// (rows/SummaryRow.tsx) compares this too and its Timeline redraws. Kept per work array, which a
/// footer holds until its turn's rows change.
export function workEnds(work: readonly AcpmuxActivity[] | undefined): string {
  if (!work) return "";
  let key = endsKeys.get(work);
  if (key === undefined) {
    let out = "";
    for (let i = 0; i < work.length; i += 1) {
      if (i > 0) out += ",";
      const background = work[i]!.tool?.background;
      if (background?.endedAt !== undefined) out += `${background.endedAt}:${background.state}`;
    }
    key = out;
    endsKeys.set(work, key);
  }
  return key;
}

/// A Timeline span's kind for one model call acpmux timed (claude_stdio/model_calls.rs).
export const MODEL_CALL = "model";

/// A model call as a span: from its request to its last token, the model's whole time on it,
/// "from anthropic and back" (Leo, 2026-11-27, on a Timeline that read "Thinking 3ms").
function modelCallItem(call: AcpmuxModelCall): AcpmuxActivity {
  return {
    kind: MODEL_CALL,
    text: "",
    startedAt: call.requestAt ?? call.firstTokenAt,
    endedAt: call.lastTokenAt,
    firstTokenAt: call.firstTokenAt,
    ...(call.thought && { thought: true }),
  };
}

/// The timed work of a turn's rows, in order: its tool calls (not the drafts the transcript hides,
/// turns.ts withoutDrafts), and its model calls as acpmux timed them (`modelCallItem`), each with a
/// start and an end. A turn whose daemon timed no call (an older one, another harness) has its
/// thoughts instead, timed from their first chunk to their last: Claude Code's thinking comes in
/// one burst at its call's end, so those measure milliseconds of a call's seconds. Undefined when
/// nothing was timed, so a footer carries nothing it cannot draw.
export function turnWork(rows: readonly AcpmuxRow[]): AcpmuxActivity[] | undefined {
  const timed = rows.some((row) => row.modelCalls?.length);
  const work: AcpmuxActivity[] = [];
  for (const row of rows) {
    if (row.kind === "activity")
      for (const item of row.items ?? []) {
        const [from, to] = spanTimes(item);
        if (from === undefined || to === undefined) continue;
        if (item.tool ? isDraftCall(item.tool) : timed || item.kind !== "thought") continue;
        work.push(item);
      }
    for (const call of row.modelCalls ?? []) work.push(modelCallItem(call));
  }
  // In the order they ran: a row's calls ended after the work it shows began.
  if (timed && work.length > 1) {
    work.sort((a, b) => (a.tool ? a.tool.startedAt! : a.startedAt!) - (b.tool ? b.tool.startedAt! : b.startedAt!));
  }
  return work.length ? work : undefined;
}

/// A turn's wall span: from the earlier of `began` and its first timed span's start to the later of
/// `ended` and its last span's end (a tool's own timeline, a background shell to where it ended
/// there, a thought). The one span the footer's Timeline draws as its axis and the "Worked for"
/// reads (turns.ts `turnClock`), so the line never reads less than the panel's total (Leo,
/// 2026-11-27: "but shouldn't the worked for count the timelines of the tool calls"). A bound left
/// out is the spans' own; with neither, nor any span, it is empty (start Infinity).
export function wallSpan(
  began: number | undefined,
  ended: number | undefined,
  work: readonly AcpmuxActivity[] | undefined,
): { start: number; end: number } {
  let start = began ?? Infinity;
  let end = ended ?? -Infinity;
  for (const item of work ?? []) {
    const [from, to] = spanTimes(item);
    if (from === undefined || to === undefined) continue;
    start = Math.min(start, from);
    end = Math.max(end, to);
  }
  return { start, end };
}

/// The footer's spans on one axis. The axis starts at the turn's start (where its work ended less its
/// duration), or at the first span when that came earlier, and ends at the turn's end or the last
/// span's end. Its work ended at its own time, or later for a stretch the person came in on, which
/// worked until his steer (model.ts `workEndedAt`).
export function waterfall(
  row: Pick<AcpmuxRow, "at" | "durationMs" | "workEndedAt">,
  work: readonly AcpmuxActivity[],
): Waterfall {
  const ended = row.workEndedAt ?? row.at;
  const timed = row.durationMs !== undefined;
  const { start, end } = wallSpan(timed ? ended - row.durationMs! : undefined, timed ? ended : undefined, work);
  const spans: WaterfallSpan[] = [];
  let toolCount = 0;
  let slowestIndex = -1;
  let slowestDuration = -1;
  for (let i = 0; i < work.length; i += 1) {
    const item = work[i]!;
    const [began, itemEnd] = spanTimes(item);
    const from = began! - start;
    const to = Math.max(from, itemEnd! - start);
    spans.push({
      item,
      ...(item.tool?.id && { toolId: item.tool.id }),
      tone: waterfallTone(item),
      from,
      to,
      failed: spanFailed(item),
    });
    if (item.tool) {
      toolCount += 1;
      const duration = to - from;
      if (slowestIndex < 0 || duration > slowestDuration) {
        slowestIndex = i;
        slowestDuration = duration;
      }
    }
  }
  const slowest = toolCount > 1 ? slowestIndex : undefined;
  const total = Math.max(1, end - start);
  const gaps = waterfallGaps(spans, total);
  let gapTotal = 0;
  for (let i = 0; i < gaps.length; i += 1) {
    const gap = gaps[i]!;
    gapTotal += gap.to - gap.from;
  }
  return { start, total, spans, ...(slowest !== undefined && { slowest }), gaps, gapTotal };
}

/// A bar under this share of the axis is a tick, not a bar: it shows a call happened, not how long.
export const WATERFALL_VISIBLE_BAR = 0.02;

/// Whether a turn's Timeline is worth a chart (Leo, 2026-11-22, on "1 call · 1m 40s" drawn as a
/// 551ms tick, one 24.5s bar and 1m 15s of stripes: "If this is the case, then don't display
/// this nonsense like this"). A chart compares bars on one axis, so it needs two or more tool calls
/// whose bars are visible (each at least 2% of the axis), and the model's time outside every call
/// and thought under half the turn. Anything else (a lone call, a turn that only thought, a turn
/// that was mostly the model) reads as plain lines instead (`waterfallLines`).
export function waterfallCharts(chart: Pick<Waterfall, "spans" | "total" | "gapTotal">): boolean {
  if (chart.gapTotal * 2 >= chart.total) return false;
  let visible = 0;
  for (const span of chart.spans)
    if (span.item.tool && span.to - span.from >= chart.total * WATERFALL_VISIBLE_BAR && ++visible >= 2) return true;
  return false;
}

/// One line of the plain form: a call with its own time, or (no span) the turn's thinking.
export type WaterfallLine = { span?: WaterfallSpan; ms: number };

/// The plain form's lines: one "Thinking" line for the model's time, then each call with its own
/// time, in the order they ran. The model's time is its timed calls' (`modelCallItem`, request to last
/// token) when acpmux timed them, else all of the turn's time with no tool running (its thoughts and
/// the model's time around them, which the chart split into a tick and a striped row). Under 1ms of
/// thinking is no line.
export function waterfallLines(chart: Pick<Waterfall, "spans" | "total">): WaterfallLine[] {
  const calls: WaterfallSpan[] = [];
  let hasModels = false;
  let modelThinking = 0;
  for (let i = 0; i < chart.spans.length; i += 1) {
    const span = chart.spans[i]!;
    if (span.item.tool) calls.push(span);
    if (span.item.kind === MODEL_CALL) {
      hasModels = true;
      modelThinking += span.to - span.from;
    }
  }
  let thinking = modelThinking;
  if (!hasModels) {
    const gaps = waterfallGaps(calls, chart.total);
    thinking = 0;
    for (let i = 0; i < gaps.length; i += 1) thinking += gaps[i]!.to - gaps[i]!.from;
  }
  const lines: WaterfallLine[] = thinking >= 1 ? [{ ms: thinking }] : [];
  for (let i = 0; i < calls.length; i += 1) {
    const span = calls[i]!;
    lines.push({ span, ms: span.to - span.from });
  }
  return lines;
}
