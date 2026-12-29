import { type AcpmuxRow } from "./model";
import { OPEN, type ReferenceScope } from "./conversation/bareReferences";
import { isEditRow } from "./turnChanges/sessionRows";
import { LIVE_THINKING, THINKING, WORKING } from "./conversation/turns";
import { PULSE_FIELDS } from "./conversation/liveLinePulse";
import { workEnds } from "./conversation/waterfallSpans";
import { sameLiveWait, type LiveWait } from "./conversation/liveWait";

export const NO_ROWS: readonly AcpmuxRow[] = [];

/// RowFrame redraws only when a prop it or its row's renderer reads changed. `children` is left out:
/// it is a new element every render, built from `row` and the content props passed beside it
/// (`contentType` and the rest), so comparing every other prop is enough. The callbacks are stable
/// across snapshots (VirtualTranscript and the pane hold them), so a streaming snapshot that changes
/// only the latest row leaves every other mounted row alone.
export function sameReferenceScope(previous: ReferenceScope | undefined, next: ReferenceScope | undefined): boolean {
  if (previous === next) return true;
  if (!previous || !next || previous.at !== next.at || previous.end !== next.end) return false;
  if (previous.evidence.chat !== next.evidence.chat) return false;
  if (previous.evidence.generation !== next.evidence.generation) return false;
  // A closed turn's links stay while its reading does; the open one's follow what the chat names.
  return next.end !== OPEN || previous.evidence.version === next.evidence.version;
}

/// The fields turns.ts shapes as a new object on every snapshot, compared by what they say. The live
/// line's `liveWait` was a fresh `{ kind, step }` on each streamed event, so under a stream the line's
/// frame drew again on every one (277 of 277 events in bench/composer-typing.bench.ts stream mode,
/// while a key was typed in each) though its words had not changed; its content's memo
/// (ThinkingRow.tsx) already compared it by `sameLiveWait`.
const SAME_FIELD: Readonly<Record<string, (before: unknown, after: unknown) => boolean>> = {
  liveWait: (before, after) => sameLiveWait(before as LiveWait | undefined, after as LiveWait | undefined),
};

/// Whether two rows hold the same value in every own field (one level deep), past `heard`'s.
function sameFields(previous: AcpmuxRow, next: AcpmuxRow, heard?: ReadonlySet<string>): boolean {
  if (previous === next) return true;
  const before = previous as unknown as Record<string, unknown>;
  const after = next as unknown as Record<string, unknown>;
  let afterCount = 0;
  for (const key in after) {
    if (!Object.prototype.hasOwnProperty.call(after, key)) continue;
    afterCount += 1;
    if (
      !heard?.has(key) &&
      !Object.is(before[key], after[key]) &&
      !(SAME_FIELD[key]?.(before[key], after[key]) ?? false)
    ) {
      return false;
    }
  }
  let beforeCount = 0;
  for (const key in before) {
    if (Object.prototype.hasOwnProperty.call(before, key)) beforeCount += 1;
  }
  return afterCount === beforeCount;
}

/// Whether `next` is a clone of `previous`: every field the same value (the copy snapshot rebuilding
/// makes of an unchanged row when a prompt is sent). Content handed either draws the same.
export const isRowClone = (previous: AcpmuxRow, next: AcpmuxRow): boolean => sameFields(previous, next);

/// The live line's fields that move with every event: the transcript notes them in its pulse, which
/// the line hears without its frame drawing (conversation/liveLinePulse.ts).
const PULSE_HEARD: ReadonlySet<string> = new Set(PULSE_FIELDS);

/// Whether a row draws the same: renderers use id and version as their draw identity, so a clone of
/// an unchanged row (snapshot rebuilding clones them when a prompt is sent) draws the same. The
/// frame's own flags (`below`, `ended`) are compared too, as they are read outside the renderer.
function sameRowDraw(before: AcpmuxRow, after: AcpmuxRow): boolean {
  // The running turn's live, working and activity lines are drawn by turns.ts on every snapshot
  // with a version that does not cover all they say (the call in flight, who a send goes to, its
  // time, the clock offset): those are in their fields, so they redraw whenever a field changes.
  // A turn's header in its running phase (turns.ts `turnHeaderId`) is one of them too.
  if (
    after.kind === THINKING ||
    after.kind === WORKING ||
    after.turnPhase === "running" ||
    before.turnPhase !== after.turnPhase
  )
    return sameFields(
      before,
      after,
      after.id === LIVE_THINKING && before.id === LIVE_THINKING ? PULSE_HEARD : undefined,
    );
  return (
    before.id === after.id &&
    // Recreated chats can reuse local ids and versions. A different message must reach its
    // renderer so the reply's identity key can discard the previous body's reveal state.
    before.at === after.at &&
    before.version === after.version &&
    before.below === after.below &&
    before.ended === after.ended &&
    // A turn footer's Timeline also redraws when a background shell ends after the turn, which
    // leaves its version as it was (conversation/waterfallSpans.ts workEnds, cached per array).
    (after.kind !== "turnSummary" || workEnds(before.turnWork) === workEnds(after.turnWork))
  );
}

export function sameRowFrame(previous: Record<string, unknown>, next: Record<string, unknown>): boolean {
  let nextCount = 0;
  for (const key in next) {
    if (!Object.prototype.hasOwnProperty.call(next, key)) continue;
    nextCount += 1;
    if (key === "children" || key === "offscreen" || key === "placedHeight" || key === "enterUnseen") continue;
    // Snapshot rebuilding can clone unchanged rows when a prompt is sent; comparing the object here
    // made every mounted frame repaint on that send even though its content had not changed.
    if (key === "row") {
      if (!previous.row || !next.row || !sameRowDraw(previous.row as AcpmuxRow, next.row as AcpmuxRow)) return false;
      continue;
    }
    if (key === "referenceScope") {
      if (
        !sameReferenceScope(
          previous.referenceScope as ReferenceScope | undefined,
          next.referenceScope as ReferenceScope | undefined,
        )
      ) {
        return false;
      }
      continue;
    }
    if (!Object.is(previous[key], next[key])) return false;
  }
  let prevCount = 0;
  for (const key in previous) {
    if (Object.prototype.hasOwnProperty.call(previous, key)) prevCount += 1;
  }
  return nextCount === prevCount;
}

export const rowKind = (row: AcpmuxRow) => (isEditRow(row) ? "editedFiles" : row.kind);

/// Small layout changes arrive constantly while a reply streams. Treat the bottom as a short
/// resting zone so every token does not write a new fractional scroll offset (and make the thumb
/// visibly twitch at the same cadence). A meaningful displacement still corrects immediately.
/// Four CSS pixels is below the visual rhythm of a transcript line, so the reader gets a little
/// give while a burst is measured and one correction when that burst is meaningful.
export const FOLLOW_BOTTOM_DEADBAND_PX = 4;

/// A scroll that rests this long is where the chat reopens (cx-6bgzj), reported once, not per frame.
export const SCROLL_ANCHOR_SETTLE_MS = 400;
