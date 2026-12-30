// A turn's end folds its work once, in one motion (Leo, 2026-11-08: "while you're working on stuff,
// you expose it. You show it ... and you only do the overarching fold at the very end. And so the
// special thing about this is all of a sudden you know what the target line height will be, instead
// of, like, constantly doing the instant disappear, reappear type shuffle business").
//
// While a turn runs its calls stay visible (turns.ts `codexRuns`). When it ends, one update swaps them
// for the closed "Worked for" line and the answer. This file plays that swap as a FLIP on the house
// settle (`--cmux-motion-settle` on `--cmux-ease-settle`: 180 ms, cubic-bezier(0.16, 1, 0.3, 1)):
// - before the swap renders, `captureTurnEnd` (from VirtualTranscript's render) reads each drawn row's
//   top and copies each row the swap removes;
// - after placement (which pins the bottom when following), kept rows slide to their places, removed
//   rows leave their copy until it goes as the look says (`TurnEndLook`), added rows fade in.
// Only `translate` and `opacity` play, so layout the virtualizer measures never moves. Reduce Motion,
// `data-agent-motion="off"` or no Web Animations: the swap applies at once. Work is bounded by the
// mounted rows, never the whole chat.
import { declareMove } from "../../../layout/motionContract";
import { motionTokens } from "../../../ui/motion/motionTokens";
import {
  MOTION_MS,
  MOTION_SETTLE,
  MOTION_SETTLE_MS,
  MOTION_SPRING,
  MOTION_SPRING_STEP,
  MOTION_EASE_OUT,
} from "../../../motion/scale.generated";
import { bezierAt, cssBezier, parseBezier, type CubicBezier } from "../../../ui/cubicBezier";
import { subscribePageVisibilityWake } from "../../../ui/pageVisibilityWake";
import { isPageHidden } from "../../../ui/visibleInterval";
import { currentChatMetrics } from "../chatDisplay";
import { EXIT_EASING, exitLeadMs } from "./exitLead";
import { cssTimeMs, foldMs } from "./fold";
import { ARRIVAL_FRAME_LINES } from "./followChase";
import {
  boxOf,
  clippedBottom,
  clippedBottomOf,
  coverClip,
  ghostOf,
  type CoverPath,
  isLiveClockNode,
  placeCopy,
} from "./turnFold";
import { LIVE_THINKING, WORKED, NEXT_STEP, WORKING, SUPERSEDED } from "./turns";
import { isLineRow, type AcpmuxRow, type AcpmuxSnapshot } from "../model";
import { experimentArm } from "../../../experiments/experiment";
import { retainedFoldCover, type RetainedFoldEnvelope, type RetainedFoldPath } from "./retainedFoldCover";

function sameFoldCover(a: RetainedFoldEnvelope, b: RetainedFoldEnvelope): boolean {
  if (a === b) return true;
  if (a.duration !== b.duration || a.easing !== b.easing || a.delay !== b.delay) return false;
  const fa = a.frames;
  const fb = b.frames;
  if (fa.length !== fb.length) return false;
  for (let i = 0; i < fa.length; i += 1) {
    const ka = fa[i]!;
    const kb = fb[i]!;
    if (ka.offset !== kb.offset || ka.clipPath !== kb.clipPath) return false;
  }
  return true;
}
import { turnEndFoldLook, turnEndRecapLook, turnEndSubagentLook, turnEndCrossLook } from "./turnEndFoldLook.experiment";

/// How the rows the fold removes go. `fade` (shipped): copies fade out in place while kept rows slide
/// over them. `tuck`: copies slide up under the folded line as they fade. `stagger`: copies fade from
/// the last up, one after another.
///
/// Variants for Leo's "gash" (2026-11-22: "the big fold we do for claude is not good
/// looking enough. it looks like a gash collapsing"): with `fade` the copies are gone in 40 ms and the
/// rows then close a blank band (144 px in the big Claude turn) on the settle's fast start. Each fills
/// or softens that band; all play only `translate`, `opacity` and `clip-path`:
/// - `crossfade`: no lead; each copy fades over the whole move, cropped by the rows closing over it;
/// - `morph`: a tinted card fades in where the work was, shrinking into the folded line as rows close;
/// - `cascade`: copies fold up into the folded line top first, fading as they go;
/// - `glide`: the settle's move on a soft-start ease-in-out (240 ms);
/// - `spring`: critically damped spring (no overshoot, 360 ms), first frame still;
/// - `wait`: the work stays 320 ms after the answer lands, then folds as `fade`;
/// - `dissolve`: nothing slides; each moved row fades out where it was and in where it lands.
///
/// Motion-path looks (Leo, 2026-11-05: "imagine the surface tension of water and water into one
/// another"): content moves on, never leaves a band. Each changes one thing from `fade` or the look it
/// names:
/// - `sheet` (copy path): no lead; each copy rides with the row under it, so the work slides under the
///   folded line as one sheet with the answer, cropped by closing rows, ink going over the second half.
/// - `capped` (curve and length): speed limit of half the house frame bound, then decelerates over the
///   second half, 180 to 480 ms by distance: no fast first frame, long moves take longer.
/// - `viscous` (per-row timing): each moving row starts a frame after the one nearer the seam.
/// - `water` (`sheet` on the house spring): sheet path on MOTION_SPRING (`spring` with sheet copies).
/// - `edge` (start places): a kept row starting out of sight starts just past the view's edge, so no
///   row travels farther than it is seen (long turns otherwise bring rows from hundreds of px up).
/// - `anchored` (view offset): `fade`, scrolled so the kept row nearest the center lands where it was
///   drawn; the height change goes to rows around it (at the bottom, the bottom wins).
///
/// Reveal/replace family (Leo, 2026-11-22: "the folding or whatever so-called you... have identified
/// interesting things. but these have conflating variables ... go explore"): nothing slides. Moved rows
/// are drawn at their new places at once and the old frame (snapshots of moved rows, copies of folded
/// ones) gives way in place (`playReplace`), like View Transitions:
/// - `snapshot`: old and new cross-dissolve on the settle, new on ease-out, old on ease-in, so ink never dips;
/// - `wipe`: an edge runs down from the Worked for line over the large step, new above, old below;
/// - `sprout`: the same edge, feathered: each row crossfades as it passes;
/// - `defer`: the old frame stays until the reader scrolls, types or points (or four large steps pass),
///   then wipes: nothing changes under a reading eye.
export type TurnEndLook =
  | "fade"
  | "tuck"
  | "stagger"
  | "crossfade"
  | "morph"
  | "cascade"
  | "glide"
  | "spring"
  | "wait"
  | "dissolve"
  | "sheet"
  | "capped"
  | "viscous"
  | "water"
  | "edge"
  | "anchored"
  | "snapshot"
  | "wipe"
  | "sprout"
  | "defer";
export const TURN_END_LOOKS: readonly TurnEndLook[] = [
  "fade",
  "tuck",
  "stagger",
  "crossfade",
  "morph",
  "cascade",
  "glide",
  "spring",
  "wait",
  "dissolve",
  "sheet",
  "capped",
  "viscous",
  "water",
  "edge",
  "anchored",
  "snapshot",
  "wipe",
  "sprout",
  "defer",
];
const REPLACE_LOOKS: ReadonlySet<TurnEndLook> = new Set(["snapshot", "wipe", "sprout", "defer"]);
/// On a moved row's snapshot: the id of the row it pictures (the recorder pairs them).
export const TURN_END_SNAPSHOT_ATTR = "data-fold-snapshot";

/// How the turn's closing recap (wrapUp.ts next-step card) enters under the answer in the sliding
/// looks. Leo, 2026-11-22: "that's the recap". It arrives with the fold, waiting until no moving row
/// crosses its box (`clearFraction`):
/// - `hold`: fades in over the fold's clock;
/// - `rise`: fades in rising half a line, on the house ease-out;
/// - `unfurl`: opens down from its top edge (clip) as it fades in;
/// - `bead`: fades in growing from 96% size from its top;
/// - `place` (shipped): full ink in place in the frame it comes, no entrance;
/// - `open`: full ink at once, its room opening down from the top edge (clip, no fade) while rows above
///   rise on the follow's chase a line a frame (VirtualTranscript `recapCame`).
/// Leo, 2026-11-22: "i think the fade in from the bottom is pretty awkward sometimes when you finish
/// chats. this is in relation to me calling the folding looking like a gash."
export type TurnEndRecap = "hold" | "rise" | "unfurl" | "bead" | "place" | "open";
export const TURN_END_RECAPS: readonly TurnEndRecap[] = ["hold", "rise", "unfurl", "bead", "place", "open"];
export const TURN_END_RECAP_ATTR = "data-turn-end-recap";

/// How a subagent block (outside the fold, turns.ts `staysOut`) reaches its place under the Worked for
/// line in the sliding looks. Leo, 2026-11-22, point 2: "the other one, you can decide as well".
/// - `slide` (shipped): slides with surrounding rows;
/// - `swap`: its snapshot fades out where it was as it fades in where it lands;
/// - `dip`: `dissolve` for it alone.
export type TurnEndSubagent = "slide" | "swap" | "dip";
export const TURN_END_SUBAGENTS: readonly TurnEndSubagent[] = ["slide", "swap", "dip"];
export const TURN_END_SUBAGENT_ATTR = "data-turn-end-subagent";
/// How the fold plays when it crosses the person's message (`foldCrossesPerson`; Leo, 2026-11-25: "we
/// simply need to make sure it looks good while doing so. aka fast fades and comfy (maybe eased) and fast
/// and snappy"). Uses the `fade` look: work copies fade out on the house ease-out over `fadeMs`, then
/// kept rows move together over `moveMs` on `easing`; a row landing across the person's message (the
/// answer under a late steer) goes with the copies and is drawn whole, so nothing slides over the bubble
/// or draws twice. Only where the reader sees it (`captureTurnEnd`, rule 1); `snap` draws in one frame.
export type TurnEndCross = "snap" | "quick" | "even" | "eased";
export const TURN_END_CROSSES: readonly TurnEndCross[] = ["snap", "quick", "even", "eased"];
export const TURN_END_CROSS_ATTR = "data-turn-end-cross";
/// Each arm's clocks on the house scale (schemas/motion-scale): shipped `quick` is the house motion,
/// fade the `micro` step and move the settle (`--cmux-motion-settle` on `--cmux-ease-settle`), read
/// from the page so one token times every fold and ui.animationSpeed scales it; `even` and `eased` are
/// a beat longer. Reduce Motion and a 0 ms token fold at once (`playTurnEnd` reads `foldMs` first).
const CROSS_TIMING: Record<
  Exclude<TurnEndCross, "snap">,
  (settled: { ms: number; easing: string }, scale: number) => { fadeMs: number; moveMs: number; easing: string }
> = {
  quick: (settled, scale) => ({ fadeMs: MOTION_MS.micro * scale, moveMs: settled.ms, easing: settled.easing }),
  even: (settled, scale) => ({ fadeMs: 140 * scale, moveMs: 200 * scale, easing: settled.easing }),
  eased: (_settled, scale) => ({ fadeMs: 160 * scale, moveMs: 220 * scale, easing: "cubic-bezier(0.4, 0, 0.2, 1)" }),
};

/// The crossing fold set over `node`, else the dev setting's, else `quick`.
export function turnEndCross(node: Element): TurnEndCross {
  const set = node.closest(`[${TURN_END_CROSS_ATTR}]`)?.getAttribute(TURN_END_CROSS_ATTR);
  if (TURN_END_CROSSES.includes(set as TurnEndCross)) return set as TurnEndCross;
  const arm = experimentArm(turnEndCrossLook);
  return TURN_END_CROSSES.includes(arm) ? arm : "quick";
}

/// The crossing fold's clocks over `node` on the page's settle token; undefined for `snap`.
export function turnEndCrossTiming(node: HTMLElement): { fadeMs: number; moveMs: number; easing: string } | undefined {
  const cross = turnEndCross(node);
  if (cross === "snap") return undefined;
  const settled = settle(node);
  return CROSS_TIMING[cross](settled, settled.ms / MOTION_SETTLE_MS);
}

/// The subagent block's rows: header, start and done lines.
const SUBAGENT_CLASSES = ["acpmux-subagents", "acpmux-subagentStarted", "acpmux-subagentDone"];
const isSubagentNode = (node: Element) => SUBAGENT_CLASSES.some((name) => node.classList.contains(name));
/// The look's attribute, on the transcript or an element over it (the gallery's variants set it).
export const TURN_END_LOOK_ATTR = "data-turn-end-fold";
/// `morph`'s card: the tinted surface standing in for the folded rows while the fold closes.
export const TURN_END_CARD = "acpmux-fold-card";
/// Set on the thread while the fold plays (tests and the gallery's shift gate read it).
export const TURN_END_ATTR = "data-turn-end-folding";

/// The house settle when the page has no token (a test DOM).
const SETTLE_FALLBACK_MS = MOTION_SETTLE_MS;
const SETTLE_FALLBACK_EASE = MOTION_SETTLE;
/// Trailing rows that can hold the running turn's line: it is the turn's last row, followed only by
/// view-added rows (a date, the queue's line).
const LINE_TAIL = 6;

const LIVE_LINE = LIVE_THINKING;

/// Whether `rows` holds a running turn's line near its end.
export function hasLiveLine(rows: readonly AcpmuxRow[]): boolean {
  for (let index = rows.length - 1; index >= 0 && index >= rows.length - LINE_TAIL; index -= 1)
    if (rows[index]!.id === LIVE_LINE) return true;
  return false;
}

/// Whether the update `before` to `after` ends the running turn: its line goes, the prompt stays. A
/// transcript cut and redrawn (Edit forks before a prompt, a refetch replays the chat under new ids)
/// takes the line with the prompt: no turn ended, nothing folds (a fold there left copies of removed
/// rows, the edited prompt's among them, over the new transcript).
export function endsTurn(before: readonly AcpmuxRow[] | undefined, after: readonly AcpmuxRow[]): boolean {
  if (before === undefined || before === after || !hasLiveLine(before)) return false;
  if (hasLiveLine(after)) {
    let worked: string | undefined;
    for (let index = after.length - 1; index >= 0 && index >= after.length - LINE_TAIL; index -= 1) {
      if (after[index]!.kind === "user" && !isLineRow(after[index]!)) break;
      // An ended header: the running one is still the running turn's.
      if (after[index]!.kind === WORKED && after[index]!.turnPhase !== "running") {
        worked = after[index]!.id;
        break;
      }
    }
    // Turn end and next prompt in one update (a queued message sent as the turn ends, a busy page drawing
    // both): the next prompt and live line sit under the ended turn's Worked for, so search back from the end.
    if (worked === undefined) worked = workedUnderNextPrompt(before, after);
    if (worked === undefined) return false;
    // The ended header was the running one before (turns.ts `turnHeaderId`: one row, two phases).
    for (let index = before.length - 1; index >= 0 && index >= before.length - LINE_TAIL; index -= 1)
      if (before[index]!.id === worked && before[index]!.turnPhase !== "running") return false;
    if (!before.some((row) => row.id === worked && row.turnPhase === "running")) return false;
  }
  let prompt: string | undefined;
  for (let index = before.length - 1; index >= 0 && prompt === undefined; index -= 1)
    // The prompt, not a line another agent's message or the inbox drew (model.ts `isLineRow`): such a
    // line regroups under a new id at turn end, which is no cut transcript.
    if (before[index]!.kind === "user" && !isLineRow(before[index]!)) prompt = before[index]!.id;
  return prompt === undefined || after.some((row) => row.id === prompt);
}

/// The running turn's Worked for in `after`, searched from the end back to that turn's prompt (next
/// turn's rows may sit under it). O(rows from prompt to end).
function workedUnderNextPrompt(before: readonly AcpmuxRow[], after: readonly AcpmuxRow[]): string | undefined {
  let prompt: string | undefined;
  for (let index = before.length - 1; index >= 0 && prompt === undefined; index -= 1)
    if (before[index]!.kind === "user" && !isLineRow(before[index]!)) prompt = before[index]!.id;
  if (prompt === undefined) return undefined;
  // The next prompt may be another agent's message drawn as a line (`isLineRow`), so any row after the
  // ended turn's own counts.
  const worked = `${WORKED}-${prompt}`;
  for (let index = after.length - 1; index >= 0; index -= 1) {
    const row = after[index]!;
    if (row.id === prompt) return undefined;
    // A mid-turn steer (`steeredLiveTurn`) closes the pre-steer stretch's `worked-<prompt>` while
    // the same turn keeps running, placing a steer prompt and synthetic `superseded-*` footer below
    // it. That is a steer, not a turn end: playing `playTurnEnd` there holds the sent steer bubble
    // invisible (`opacity: 0`) and clips/shifts the live line and preceding reply.
    if (
      (row.kind === "user" &&
        !isLineRow(row) &&
        (row.steer !== undefined ||
          row.continues === true ||
          (row.pending === true && row.delivery?.queued === true))) ||
      (row.kind === "turnSummary" && row.id.startsWith(`${SUPERSEDED}-`))
    ) {
      return undefined;
    }
    // An ended header only (turns.ts `turnHeaderId`).
    if (row.id === worked) return row.turnPhase === "running" ? undefined : worked;
  }
  return undefined;
}

/// Whether `snapshot`'s rows are a copy drawn before acpmux's chat attach answered: a kept tail
/// (restored tab after Restart to Update, cache-first open) or the page's saved snapshot. A copy can't
/// say whether a running turn still runs, so the attach that reveals its end is none the reader
/// watches (Leo, 2026-11-22: "the crazy [very] stupid folding animations somehow replay even though
/// these messages had already been seen by me"). The transcript draws that end in place, like a turn
/// that ended while the page was away (VirtualTranscript.tsx `turnEnds`).
export function drawsCopy(
  snapshot: Pick<AcpmuxSnapshot, "chatAttached" | "drewKeptTail" | "connection" | "peerCopy">,
): boolean {
  if (snapshot.chatAttached === true) return false;
  return (
    snapshot.drewKeptTail === true || snapshot.peerCopy !== undefined || snapshot.connection.startsWith("connecting")
  );
}

/// A row drawn at the swap: its top in the view, and its copy when the swap removes it.
/// `clip`: how much of its bottom a clip hid (tailGlide.ts clips the row above a row gliding under it);
/// `shown`: the bottom of what it drew.
type Drawn = {
  id: string;
  top: number;
  height?: number;
  person?: boolean;
  replacesHeader?: boolean;
  copy?: HTMLElement;
  /// A kept row drawn across a person's message (`landsAcrossPerson`): its copy stays put, and it
  /// enters at its new place once nothing moving crosses it.
  crosses?: boolean;
  snapshot?: HTMLElement;
  clip?: number;
  shown?: number;
};

/// Clip hiding `bottom` px of a row's bottom, nothing at the other edges (tailGlide.ts's).
const clipBottom = (bottom: number) => `inset(-4096px -4096px ${bottom}px -4096px)`;

/// The rows drawn when the turn ended, read before the swap renders.
export type TurnEndCapture = {
  rows: Drawn[];
  /// The view's offset then.
  scrollTop: number;
  sessionId?: string;
  /// The turn ended out of the reader's sight: the swap draws at once, no fold plays (captureTurnEnd,
  /// rule 1). Still captured so the end settles the earlier fold, follow motion and tail glide's held clip;
  /// without it a paused clip hid the reply's last lines (review of cmux#41034).
  silent?: boolean;
};

/// What a fold plays, so a later fold or an unmount can settle it first.
export type TurnEndFold = {
  animations: Set<Animation>;
  copies: Set<HTMLElement>;
  timer?: ReturnType<typeof setTimeout>;
  /// Stops the passes that follow rows as they are placed again (observer and listener).
  stop?: () => void;
  /// Ends the fold's `turn-end` declaration (motionContract.ts) so the judge stops excusing it.
  release?: () => void;
  /// Runs once when the fold settles (timer, later fold, unmount): the transcript re-places its
  /// mounted rows (VirtualTranscript.tsx `settleMotion`).
  ended?: () => void;
  /// Settled (`settleTurnEnd`): copies gone, no pass draws one again.
  done?: boolean;
};

const mounted = (thread: HTMLElement) => thread.querySelectorAll<HTMLElement>(":scope > .acpmux-row[data-row-id]");

/// A message the person sent, drawn as their bubble (prompt or steer), not another agent's or a
/// notice's line (model.ts `isLineRow`).
const isPersonMessage = (node: HTMLElement) =>
  node.classList.contains("acpmux-user") && !node.classList.contains("acpmux-row--line");

/// Whether the fold after `capture` would play across a person's message: the swap removes a row above
/// one of their messages that stays, or removes one of their messages. Such a swap applies in its
/// frame with no motion (`playTurnEnd`): rows over and under the message would move by different
/// amounts, the bubble sliding over the folded work's place (Leo, 2026-11-22: "it tries to
/// fold and it folds up past my [...] steer ... the way i see that [...] passing over my [...]
/// message is so dumb"). A fold plays only under the person's newest message. Read from the capture
/// alone: no layout, O(rows drawn).
export function foldCrossesPerson(capture: TurnEndCapture): boolean {
  let lowest = -Infinity;
  for (const row of capture.rows) {
    if (!row.person) continue;
    if (row.copy) return true;
    lowest = Math.max(lowest, row.top);
  }
  return capture.rows.some((row) => row.copy !== undefined && row.top < lowest);
}
const heightOf = (node: HTMLElement) => node.offsetHeight;

/// Fold pass costs, counted for tests and benches (turn-end-fold-restyle.browser.test.ts): passes,
/// rows and copies read per pass, events that asked for a pass (row re-placed, view scroll), passes
/// repeated within a frame, and `arrivalChecks` (a few per row read).
export const turnEndFoldPerf = {
  passes: 0,
  arrivalChecks: 0,
  rowsRead: 0,
  mostRowsRead: 0,
  mutationEvents: 0,
  scrollEvents: 0,
  sameFramePasses: 0,
};
export function resetTurnEndFoldPerf(): void {
  for (const key in turnEndFoldPerf) {
    if (Object.hasOwn(turnEndFoldPerf, key)) {
      turnEndFoldPerf[key as keyof typeof turnEndFoldPerf] = 0;
    }
  }
}

/// Reads the rows `thread` draws now, before `after` replaces them: undefined when the fold would not
/// show (no motion, running line not drawn, turn's end out of view). `held`: the swap closes an ended
/// turn's Worked for that was held open while scrolled up (App.tsx `heldWorked`), so no live line exists.
export function captureTurnEnd(
  thread: HTMLElement | null,
  scroller: HTMLElement | null,
  after: readonly AcpmuxRow[],
  sessionId: string | undefined,
  held = false,
): TurnEndCapture | undefined {
  if (!thread || !scroller || foldMs(thread) <= 0) return undefined;
  const nodes = [...mounted(thread)];
  const liveLine = (node: HTMLElement) => node.dataset.rowId === LIVE_LINE;
  if (!held && !nodes.some(liveLine)) return undefined;
  // Ids the swap keeps, from the first mounted row on: earlier rows never matter.
  let minPos = Number.POSITIVE_INFINITY;
  for (let i = 0; i < nodes.length; i += 1) {
    const pos = (Number(nodes[i]!.getAttribute("aria-posinset")) || 1) - 1;
    if (pos < minPos) minPos = pos;
  }
  const first = Math.max(0, minPos - 1);
  const kept = new Set<string>();
  // The edits card takes its first edit's row id (turns.ts `editsCard`) but is a new row under the
  // answer, not that run moved: the run goes, the card comes in.
  for (let index = Math.min(first, after.length); index < after.length; index += 1)
    if (!after[index]!.merged) kept.add(after[index]!.id);
  const look = turnEndLook(thread);
  const replaces = REPLACE_LOOKS.has(look);
  const swapsSubagents = turnEndSubagent(thread) !== "slide";
  // The fold plays only where the reader sees it (cmuxterm-hq docs/design/transcript-animation-rules.md,
  // rules 1 and 6): the running line, or a removed row, in view. Mounted is not seen: overscan holds
  // viewports of rows around it. Out of sight the swap draws at once and the anchor keeps the view (Leo,
  // 2026-11-22: "i scroll down, some nonsense ABOVE folds...? and plays an animation!?"). A held Worked
  // for (`held`) has no running line: its work in view folds.
  const view = scroller.getBoundingClientRect();
  /// A view of no height is not laid out yet (a pane measured before first layout). Judging rows against
  /// it would read a sliver at the top and swallow a fold the reader will see, so everything counts as
  /// seen; nothing shows there anyway, so a playing fold costs only the compositor.
  const unmeasured = view.height === 0;
  // Edges count: an empty slot (a words-only turn keeps its running line's row at no height) at the
  // view's bottom edge is where the reader looks.
  const seen = (node: HTMLElement) => {
    if (unmeasured) return true;
    const box = node.getBoundingClientRect();
    return box.bottom >= view.top && box.top <= view.bottom;
  };
  const goes = (node: HTMLElement) => {
    const id = node.dataset.rowId!;
    if (kept.has(id)) return false;
    // The live header stays as the ended one in its slot (below): it does not go.
    return !(node.classList.contains(`acpmux-${WORKING}`) && kept.has(`${WORKED}-${id.slice(WORKING.length + 1)}`));
  };
  if (!nodes.some((node) => seen(node) && ((!held && liveLine(node)) || goes(node))))
    return { rows: [], scrollTop: scroller.scrollTop, sessionId, silent: true };
  const crosses = landsAcrossPerson(nodes, after, kept);
  const rows = nodes.map((node) => {
    const box = node.getBoundingClientRect();
    const priorId = node.dataset.rowId!;
    // The running header is the ended header, one row (turns.ts `turnHeaderId`): it stays, and is the
    // folded line the copies go under. Running, it holds its chevron's slot unseen (WorkingFor.tsx).
    const id = priorId;
    const header = node.classList.contains(`acpmux-${WORKED}`) && isLiveClockNode(node);
    // A row clipped over the row gliding under it (tailGlide.ts) drew only down to that row's top: the
    // fold continues from that, not its whole box (one read, only while clipped).
    const clip = clippedBottom(node);
    return {
      id,
      top: box.top,
      height: box.height,
      ...(isPersonMessage(node) && { person: true }),
      ...(header && kept.has(id) && { replacesHeader: true }),
      ...(clip > 0 && { clip, shown: box.bottom - clip }),
      ...((!kept.has(id) || crosses.has(id)) && { copy: ghostOf(node) }),
      ...(crosses.has(id) && { crosses: true }),
      ...(kept.has(id) &&
        !crosses.has(id) &&
        (replaces || (swapsSubagents && isSubagentNode(node))) && { snapshot: snapshotOf(node, id) }),
    };
  });
  return { rows, scrollTop: scroller.scrollTop, sessionId };
}

/// Kept rows the swap draws across a person's message from where they are now (turns.ts
/// `lateSteersLast`: the answer over a late steer lands under it). Such a row goes with the copies and
/// is drawn whole where it lands, never slid across the bubble. O(rows mounted).
function landsAcrossPerson(nodes: readonly HTMLElement[], after: readonly AcpmuxRow[], kept: ReadonlySet<string>) {
  const crosses = new Set<string>();
  const person = new Set<string>();
  for (const node of nodes) if (isPersonMessage(node)) person.add(node.dataset.rowId!);
  if (person.size === 0) return crosses;
  // Each kept row's count of the person's kept messages above it, before and after the swap.
  const placeAfter = new Map<string, number>();
  const personAboveAfter = new Int32Array(after.length);
  let seenPerson = 0;
  for (let index = 0; index < after.length; index += 1) {
    const id = after[index]!.id;
    placeAfter.set(id, index);
    personAboveAfter[index] = seenPerson;
    if (person.has(id)) seenPerson += 1;
  }
  let above = 0;
  for (const node of nodes) {
    const id = node.dataset.rowId!;
    if (person.has(id)) {
      if (placeAfter.has(id)) above += 1;
      continue;
    }
    const at = placeAfter.get(id);
    if (at === undefined || !kept.has(id)) continue;
    if (personAboveAfter[at]! !== above) crosses.add(id);
  }
  return crosses;
}

/// A kept row's picture as drawn now: its copy, marked with its row.
function snapshotOf(node: HTMLElement, id: string): HTMLElement {
  const copy = ghostOf(node);
  copy.setAttribute(TURN_END_SNAPSHOT_ATTR, id);
  return copy;
}

/// The recap entrance set over `node`, else the dev setting's, else the shipped `place`.
export function turnEndRecap(node: Element): TurnEndRecap {
  const set = node.closest(`[${TURN_END_RECAP_ATTR}]`)?.getAttribute(TURN_END_RECAP_ATTR);
  if (TURN_END_RECAPS.includes(set as TurnEndRecap)) return set as TurnEndRecap;
  const arm = experimentArm(turnEndRecapLook);
  return TURN_END_RECAPS.includes(arm) ? arm : "place";
}

/// Attribute on a live-arriving recap card: its entrance (conversation.css plays it).
export const RECAP_ENTRANCE_ATTR = "data-recap-entrance";

/// Marks `row` with its recap entrance if it is the recap card, before the entrance's style resolves.
export function markRecapEntrance(row: Element): void {
  if (row.classList.contains(`acpmux-${NEXT_STEP}`)) row.setAttribute(RECAP_ENTRANCE_ATTR, turnEndRecap(row));
}

/// The subagent block's fold set over `node`, else the dev setting's, else the shipped `slide`.
export function turnEndSubagent(node: Element): TurnEndSubagent {
  const set = node.closest(`[${TURN_END_SUBAGENT_ATTR}]`)?.getAttribute(TURN_END_SUBAGENT_ATTR);
  if (TURN_END_SUBAGENTS.includes(set as TurnEndSubagent)) return set as TurnEndSubagent;
  const arm = experimentArm(turnEndSubagentLook);
  return TURN_END_SUBAGENTS.includes(arm) ? arm : "slide";
}

/// The look set over `node`, else the dev setting's (turnEndFoldLook.experiment.ts), else the shipped one.
export function turnEndLook(node: Element): TurnEndLook {
  const set = node.closest(`[${TURN_END_LOOK_ATTR}]`)?.getAttribute(TURN_END_LOOK_ATTR);
  if (TURN_END_LOOKS.includes(set as TurnEndLook)) return set as TurnEndLook;
  const arm = experimentArm(turnEndFoldLook);
  return TURN_END_LOOKS.includes(arm) ? arm : "fade";
}

/// `glide`'s curve: soft start and landing, so no frame takes the biggest step first.
const GLIDE = { ms: MOTION_MS.large, easing: "cubic-bezier(0.4, 0, 0.2, 1)" };
/// `spring`'s length: a critically damped spring as a CSS linear() curve (starts still, never
/// overshoots: Leo's "decelerate, no overshoot").
const SPRING_MS = 360;
const SPRING_EASING = (() => {
  const omega = 8.5;
  const points = Array.from({ length: 25 }, (_, index) => {
    const t = index / 24;
    const x = index === 24 ? 1 : 1 - (1 + omega * t) * Math.exp(-omega * t);
    return x.toFixed(4);
  });
  return `linear(${points.join(", ")})`;
})();
/// `wait`'s hold: how long the ended turn's work stays in sight before the fold.
const WAIT_HOLD_MS = 320;

/// `capped`'s curve: constant speed for the first half, then constant deceleration to rest (continuous
/// speed, zero at the end), as a CSS linear(). Lowest possible speed for that shape: 4/3 of the straight line's.
const CAPPED_CRUISE = 0.5;
const CAPPED_EASING = (() => {
  const speed = 1 / (1 - CAPPED_CRUISE / 2);
  const points = Array.from({ length: 25 }, (_, index) => {
    const t = index / 24;
    const u = Math.max(0, t - (1 - CAPPED_CRUISE));
    const x =
      index === 24 ? 1 : speed * Math.min(t, 1 - CAPPED_CRUISE) + speed * u - (speed * u * u) / (2 * CAPPED_CRUISE);
    return x.toFixed(4);
  });
  return `linear(${points.join(", ")})`;
})();
/// `capped`'s speed limit: half the house fold's frame bound (foldFrameBound). Length keeps a move of
/// `px` under it on CAPPED_EASING, from the settle's length to twice the large step.
function cappedMs(px: number): number {
  const speed = 1 / (1 - CAPPED_CRUISE / 2);
  const ms = (Math.abs(px) * speed * FRAME_MS) / (foldFrameBound() / 2);
  return Math.min(2 * MOTION_MS.large, Math.max(MOTION_SETTLE_MS, ms));
}
/// Motion-path looks whose copies ride with the row under them (`sheet`, `water`).
const ridesSheet = (look: TurnEndLook) => look === "sheet" || look === "water";

/// The look's clock: `glide`, `spring`, `capped`, `water` play their own; the rest the house settle.
function lookTiming(look: TurnEndLook, settled: { ms: number; easing: string }): { ms: number; easing: string } {
  if (look === "glide") return GLIDE;
  if (look === "spring") return { ms: SPRING_MS, easing: SPRING_EASING };
  if (look === "capped") return { ms: settled.ms, easing: CAPPED_EASING };
  if (look === "water") return { ms: MOTION_MS[MOTION_SPRING_STEP], easing: MOTION_SPRING };
  return settled;
}

/// A curve's progress at a time fraction: a cubic-bezier() or a linear() of evenly spaced points.
function curveProgress(easing: string): ((x: number) => number) | undefined {
  const curve = parseBezier(easing);
  if (curve) return (x) => bezierAt(curve, x);
  const linear = /^linear\((.*)\)$/.exec(easing.trim());
  if (!linear) return undefined;
  const points = linear[1]!.split(",").map((point) => Number.parseFloat(point));
  if (points.length < 2 || points.some((point) => !Number.isFinite(point))) return undefined;
  return (x) => {
    const at = Math.min(1, Math.max(0, x)) * (points.length - 1);
    const low = Math.floor(at);
    const high = Math.min(points.length - 1, low + 1);
    return points[low]! + (points[high]! - points[low]!) * (at - low);
  };
}

function settle(thread: HTMLElement): { ms: number; easing: string } {
  const [settleRaw, easeRaw] = motionTokens(
    thread,
    ["--cmux-motion-settle", "--cmux-ease-settle"],
    thread.ownerDocument,
  );
  const token = cssTimeMs(settleRaw) ?? SETTLE_FALLBACK_MS;
  const easing = easeRaw || SETTLE_FALLBACK_EASE;
  // The fold runs at its own pace on the house settle: a page that slows or speeds the token moves it
  // in step, and a page on the 0 token still folds at once.
  return { ms: (token * turnEndPaceMs(thread)) / MOTION_SETTLE_MS, easing };
}

/// The turn-end fold's clock at the house settle token (ms). Leo, 2026-11-29: "when your stream your
/// reply and tool calls fold that animation i think needs to be faster. it's jarring right now"; on
/// the settle's 180 ms the work's rows kept moving for a beat after the reply had landed.
export const TURN_END_PACE_MS = 120; // motion-allow: the fold's own pace, deliberately faster than the 180 ms settle (Leo, 2026-11-29)
/// Sets the fold's pace (ms) on the transcript or any element over it (the gallery's pace variants).
export const TURN_END_PACE_ATTR = "data-turn-end-pace";

/// The fold's pace over `node`: the attribute's, else the shipped TURN_END_PACE_MS.
export function turnEndPaceMs(node: Element): number {
  const set = Number(node.closest(`[${TURN_END_PACE_ATTR}]`)?.getAttribute(TURN_END_PACE_ATTR));
  return Number.isFinite(set) && set > 0 ? set : TURN_END_PACE_MS;
}

/// One 120 Hz frame (ms), as turn-transition-jumps.test.ts reads moves.
const FRAME_MS = 1000 / 120;

/// Most a fold moves in one 120 Hz frame (px): ARRIVAL_FRAME_LINES of a line, as the arrival step
/// (followChase.ts `arrivalStepMs`), under the two thirds of a line no transition frame may move
/// (turn-transition-jumps.test.ts).
const foldFrameBound = () => ARRIVAL_FRAME_LINES * currentChatMetrics().lineHeight;

/// Most a move of `px` over `ms` on `curve` moves in any one 120 Hz frame: every frame-long window at
/// quarter-frame offsets, since the first frame may land anywhere on the grid. Window ends are four
/// quarter frames apart, so each step reads the curve once. Stops at the first window past `over`.
/// A straight line moves the frame's share each frame.
function longestFoldFrame(px: number, ms: number, curve: CubicBezier, over = Infinity): number {
  if (curve[0] === curve[1] && curve[2] === curve[3]) return px * Math.min(1, FRAME_MS / ms);
  const quarter = FRAME_MS / 4;
  const ring = [
    bezierAt(curve, 0),
    bezierAt(curve, quarter / ms),
    bezierAt(curve, (2 * quarter) / ms),
    bezierAt(curve, (3 * quarter) / ms),
  ];
  let longest = 0;
  for (let index = 0; index * quarter < ms; index += 1) {
    const end = bezierAt(curve, ((index + 4) * quarter) / ms);
    longest = Math.max(longest, px * (end - ring[index % 4]!));
    if (longest > over) return longest;
    ring[index % 4] = end;
  }
  return longest;
}

/// Whether a fold of `px` on `ms` and `easing` keeps every frame under the bound. Non-cubic-bezier()
/// curves are not read, and fit.
function foldFits(px: number, ms: number, easing: string): boolean {
  const curve = parseBezier(easing);
  const move = Math.abs(px);
  const most = foldFrameBound() + 1e-9;
  return !curve || ms <= 0 || move <= foldFrameBound() || longestFoldFrame(move, ms, curve, most) <= most;
}

/// The first of `count` candidates that `fits`, or undefined. Longer folds or curves leaned further
/// toward straight only slow the fastest frame, so fitting ones follow non-fitting ones: it bisects
/// (about log2(count) reads), reading the first first since most folds fit there.
function firstFit(count: number, fits: (index: number) => boolean): number | undefined {
  if (count <= 0) return undefined;
  if (fits(0)) return 0;
  if (!fits(count - 1)) return undefined;
  let low = 1;
  let high = count - 1;
  while (low < high) {
    const middle = (low + high) >> 1;
    if (fits(middle)) high = middle;
    else low = middle + 1;
  }
  return low;
}

/// The straight line as a cubic-bezier(): all frames equal.
const LINEAR_BEZIER: CubicBezier = [1 / 3, 1 / 3, 2 / 3, 2 / 3];
/// Lean granularity toward the straight line at the cap: 1/32 of a step.
const LEAN_STEPS = 32;
/// Timings found, by move (whole pixels rounded up), settle and bound: a fold's passes repeat moves.
/// Only the latest few are kept.
const TIMINGS_KEPT = 64;
const timings = new Map<string, { ms: number; easing: string }>();

/// Forgets the timings found (bench and tests time a search from cold).
export function clearTurnEndFoldMemo(): void {
  timings.clear();
}

/// The fold's curve for a move of `px`: the settle's (`ms`, `easing`), its curve changed only as a long
/// move needs, never its length. The settle runs 180 ms since #39380 ("the animations end to
/// end need to just resolve faster"). #40350 and #40627 lengthened long folds to keep each 120 Hz frame
/// under ARRIVAL_FRAME_LINES of a line (100 px: 372 ms, 274 px: 720 ms, 2000 px: 1222 ms), and a long
/// reply crept up its whole move (Leo, 2026-11-11: "It looks like the Star Wars
/// scroll-up animation ... It should just be there, because it already was there. Now all you're
/// doing is just moving s*** around. So, like, it should not be slow."). Now:
/// - under about 45 px: the settle as is;
/// - longer: 180 ms, the curve leaning toward a straight line just as far as the frames need
///   (100 px: cubic-bezier(0.236, 0.708, 0.46, 0.854); 274 px: cubic-bezier(0.328, 0.354, 0.655, 0.677));
/// - past about 295 px even a straight line exceeds the bound, so the fold ends with the settle on the
///   straight line.
/// Non-cubic-bezier() curves keep `ms` and `easing`.
export function turnEndFoldTiming(px: number, ms: number, easing: string): { ms: number; easing: string } {
  const curve = parseBezier(easing);
  const most = foldFrameBound();
  if (!curve || ms <= 0 || Math.abs(px) <= most) return { ms, easing };
  // Read for whole pixels over the move: what fits them fits the move.
  const move = Math.ceil(Math.abs(px));
  const key = `${move} ${ms} ${easing} ${most}`;
  const known = timings.get(key);
  if (known) {
    timings.delete(key);
    timings.set(key, known);
    return known;
  }
  const found = searchFoldTiming(move, ms, easing, curve, most);
  timings.set(key, found);
  if (timings.size > TIMINGS_KEPT) timings.delete(timings.keys().next().value!);
  return found;
}

/// turnEndFoldTiming's search for a move past the bound: bisects the leans (`firstFit`), each candidate
/// stopping at its first frame past the bound, so any move reads a few hundred curve points, not tens
/// of thousands (review of #40627: 9.6 ms for 274 px).
function searchFoldTiming(
  move: number,
  ms: number,
  easing: string,
  curve: CubicBezier,
  most: number,
): { ms: number; easing: string } {
  const over = most + 1e-9;
  const fits = (on: CubicBezier) => longestFoldFrame(move, ms, on, over) <= over;
  // The browser plays the CSS text's curve, so each lean is read back from it.
  const leanText = (step: number) => {
    if (step === 0) return easing;
    const lean = curve.map((value, index) => value + ((LINEAR_BEZIER[index]! - value) * step) / LEAN_STEPS);
    return cssBezier(lean as unknown as CubicBezier);
  };
  const lean = firstFit(LEAN_STEPS + 1, (step) => fits(parseBezier(leanText(step))!));
  return { ms, easing: lean !== undefined ? leanText(lean) : cssBezier(LINEAR_BEZIER) };
}
/// How long after its first painted frame a fold's curve may still flatten: three 120 Hz frames (two at
/// 60 Hz), while the virtualizer mounts rows above the swap. A later pass (row unmounted far above,
/// pinned bottom's scroll) keeps the clock: a retarget moved rows 35 px in one frame (turn-transition-jumps
/// `text-tool`, end step, 208 ms in).
const GROW_WINDOW_MS = 3 * FRAME_MS;

/// Ends `fold` at once, drawn where it lands: copies go, animations finish.
export function settleTurnEnd(thread: HTMLElement | null, fold: TurnEndFold | undefined): void {
  if (!fold) return;
  fold.done = true;
  clearTimeout(fold.timer);
  fold.stop?.();
  fold.stop = undefined;
  // Remove copies and the fold attribute before finishing animations so a throwing `finish()`
  // (e.g. InvalidStateError on a detached/suspended animation) can never leave copies behind
  // over the transcript or skip `release` / `ended`.
  for (const copy of fold.copies) copy.remove();
  fold.copies.clear();
  thread?.removeAttribute(TURN_END_ATTR);
  for (const animation of fold.animations) {
    try {
      animation.finish();
    } catch {
      try {
        animation.cancel();
      } catch {
        // Ignore already-detached animations.
      }
    }
  }
  fold.animations.clear();
  fold.release?.();
  fold.release = undefined;
  const ended = fold.ended;
  fold.ended = undefined;
  ended?.();
}

/// Settles `fold` immediately if its document becomes hidden (e.g. switching away from a Cloud chat
/// whose page stays alive/frozen rather than being released by hibernation): copies are removed before
/// the renderer freezes, never paused mid-fold over the final reply.
function endOnHidden(thread: HTMLElement, fold: TurnEndFold): () => void {
  const doc = thread.ownerDocument;
  return subscribePageVisibilityWake(() => isPageHidden(doc) && settleTurnEnd(thread, fold), doc);
}

/// The reader's own scroll ends a fold in flight (cmuxterm-hq docs/design/transcript-animation-rules.md,
/// rule 4): rows drawn where they land, copies gone. Played on, passes would turn the scroll into motion
/// (a mounted row faded in, the scroll distance read as a move). The fold's `scroll` listener stays for
/// the view's own scrolls (bottom pinned).
const READER_SCROLLS = ["wheel", "touchmove", "pointerdown"] as const;
/// Keys that scroll the view: keyboard readers scroll too (rule 4).
const SCROLL_KEYS = new Set(["PageDown", "PageUp", "Home", "End", "ArrowDown", "ArrowUp", " ", "Spacebar"]);
function endOnReaderScroll(
  thread: HTMLElement,
  scroller: HTMLElement | null | undefined,
  fold: TurnEndFold,
): () => void {
  if (!scroller) return () => {};
  // Input alone is not the reader's scroll: a wheel over a row's own scroller (code block, diff, terminal)
  // or at an immovable bottom bubbles here while the view stays; a press on the scroller may not be its
  // scrollbar (space under a short chat targets it). So an input arms, and the view's own `scroll` from it
  // ends the fold.
  let from: number | undefined;
  const arm = () => {
    if (from === undefined) from = scroller.scrollTop;
  };
  const key = (event: Event) => {
    if (SCROLL_KEYS.has((event as KeyboardEvent).key)) arm();
  };
  const moved = () => {
    if (from === undefined || scroller.scrollTop === from) return;
    settleTurnEnd(thread, fold);
  };
  for (const name of READER_SCROLLS) scroller.addEventListener(name, arm, { passive: true });
  scroller.addEventListener("keydown", key, true);
  scroller.addEventListener("scroll", moved, { passive: true });
  return () => {
    for (const name of READER_SCROLLS) scroller.removeEventListener(name, arm);
    scroller.removeEventListener("keydown", key, true);
    scroller.removeEventListener("scroll", moved);
  };
}

/// Inline vertical offset from `style.transform` (`RowFrame` places composited rows like
/// `LIVE_THINKING` with `top: 0; transform: translateY(placedTop)` so downward travel produces zero
/// CLS). Reading `style.transform` costs no layout and ignores Web Animations on CSS `translate`.
function inlineTranslateY(node: HTMLElement): number {
  const transform = node.style.transform;
  if (!transform) return 0;
  if (!transform.includes("translate") && !transform.includes("TRANSLATE")) return 0;
  const matchY = TRANSLATE_Y_RE.exec(transform);
  if (matchY) return Number.parseFloat(matchY[1]!) || 0;
  const match3d = TRANSLATE_3D_RE.exec(transform);
  if (match3d) return Number.parseFloat(match3d[1]!) || 0;
  const match2d = TRANSLATE_2D_RE.exec(transform);
  if (match2d) return Number.parseFloat(match2d[1]!) || 0;
  return 0;
}

const TRANSLATE_Y_RE = /translateY\(\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)(?:px)?\s*\)/i;
const TRANSLATE_3D_RE = /translate3d\(\s*[^,]+,\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)(?:px)?\s*,/i;
const TRANSLATE_2D_RE = /translate\(\s*[^,]+,\s*([+-]?(?:\d+\.?\d*|\.\d+)(?:e[+-]?\d+)?)(?:px)?\s*\)/i;

/// Fast deterministic key for coverClip keyframes without JSON.stringify allocation.
function coverClipKey(frames: readonly Keyframe[]): string {
  let out = "";
  for (let i = 0; i < frames.length; i += 1) {
    const frame = frames[i]!;
    if (i > 0) out += "|";
    out += `${frame.offset ?? ""}:${frame.clipPath ?? ""}`;
  }
  return out;
}

/// Where `nodes` lie in the view without any fold translate: offset parent's top plus their offsets
/// (including any composited `style.transform` vertical translate used in place of `top`). All read
/// before any write.
function layoutTops(nodes: readonly HTMLElement[]): number[] {
  const len = nodes.length;
  const out: number[] = [];
  if (len === 0) return out;
  // Common case: every mounted row shares one offsetParent (the thread), avoiding a Map allocation.
  let hasFirst = false;
  let firstParent: Element | null = null;
  let firstTop = 0;
  let parents: Map<Element | null, number> | undefined;
  for (let i = 0; i < len; i += 1) {
    const node = nodes[i]!;
    const parent = node.offsetParent;
    let top: number | undefined;
    if (!hasFirst) {
      hasFirst = true;
      firstParent = parent;
      firstTop = parent ? parent.getBoundingClientRect().top + parent.clientTop : 0;
      top = firstTop;
    } else if (parent === firstParent) {
      top = firstTop;
    } else {
      if (!parents) {
        parents = new Map<Element | null, number>();
        parents.set(firstParent, firstTop);
      }
      top = parents.get(parent);
      if (top === undefined) {
        top = parent ? parent.getBoundingClientRect().top + parent.clientTop : 0;
        parents.set(parent, top);
      }
    }
    out.push(top + node.offsetTop + inlineTranslateY(node));
  }
  return out;
}

/// What one fold row plays: its start offset `delta` and its animations.
/// `covered`: a row or copy's clip against covering rows (`coverClip`), as keyframe text.
type Moving = {
  delta: number;
  fades: boolean;
  animations: Animation[];
  clip?: number;
  /// An arriving row's hold: how long into the move its fade starts (when no kept row crosses it).
  hold?: number;
  end?: number;
  covered?: string;
  crop?: string;
};

/// Ease-in: leavers start slowly, so with the house ease-out arrivals the two draw at least ~nine tenths of a line's ink.
const EASE_IN = "cubic-bezier(0.42, 0, 1, 1)";
/// `rise`'s offset, in lines of the chat's text.
const RISE_LINES = 0.5;
/// `bead`'s starting size.
const BEAD_SCALE = 0.96;

/// Keyframes for the recap card's entrance (`TurnEndRecap`) from ink `from`; `height` is its box's.
function recapEntrance(recap: TurnEndRecap, from: number, height: number): Keyframe[] {
  if (recap === "rise") {
    const rise = RISE_LINES * currentChatMetrics().lineHeight;
    return [
      { opacity: from, translate: `0 ${rise}px` },
      { opacity: 1, translate: "0 0" },
    ];
  }
  if (recap === "unfurl")
    return [
      { opacity: from, clipPath: clipBottom(Math.ceil(height)) },
      { opacity: 1, clipPath: clipBottom(0) },
    ];
  if (recap === "place") return [{ opacity: 1 }, { opacity: 1 }];
  if (recap === "open")
    return [
      { opacity: 1, clipPath: clipBottom(Math.ceil(height)) },
      { opacity: 1, clipPath: clipBottom(0) },
    ];
  if (recap === "bead")
    return [
      { opacity: from, scale: `${BEAD_SCALE}`, transformOrigin: "50% 0" },
      { opacity: 1, scale: "1", transformOrigin: "50% 0" },
    ];
  return [{ opacity: from }, { opacity: 1 }];
}

/// Replace-look clocks. `snapshot` dissolves on the settle; `wipe` and `defer` run the edge over the large step on `glide`'s soft-start curve; `sprout` runs it over the standard step, fading each row over the micro step.
const WIPE = GLIDE;
const SPROUT_TRAVEL_MS = MOTION_MS.standard;
const SPROUT_FADE_MS = MOTION_MS.micro;
/// `defer`: the longest the old frame stays drawn with no reader's gesture.
const DEFER_MS = MOTION_MS.large * 4;
/// Points of a wipe's edge each clip's keyframes sample (straight line between them).
const WIPE_POINTS = 24;
/// A stretch of the view a wipe's edge runs over, `from` to `to` (px).
export type WipeSpan = { from: number; to: number };

/// The stretches a wipe's edge runs over: changed boxes, merged where they touch or overlap, clipped to the view (`top`, `bottom`), top to bottom. Unchanged rows between them are left out, since the edge crossing them changes nothing on screen; otherwise folds with distant changes played as 2-3 motions with stills between (fold fuzzer: 78 of 500 seeds). Never empty: with nothing in view, a 1 px run at the first box's start.
export function wipeSpans(boxes: { top: number; height: number }[], top?: number, bottom?: number): WipeSpan[] {
  const sorted: WipeSpan[] = [];
  let minTop = bottom ?? Number.POSITIVE_INFINITY;
  for (let i = 0; i < boxes.length; i += 1) {
    const box = boxes[i]!;
    if (box.top < minTop) minTop = box.top;
    const from = top === undefined ? box.top : Math.max(top, box.top);
    const to = bottom === undefined ? box.top + box.height : Math.min(bottom, box.top + box.height);
    if (to > from) sorted.push({ from, to });
  }
  if (sorted.length === 0) {
    const fallback = Number.isFinite(minTop) ? minTop : 0;
    return [{ from: fallback, to: fallback + 1 }];
  }
  if (sorted.length > 1) sorted.sort((a, b) => a.from - b.from);
  const spans: WipeSpan[] = [sorted[0]!];
  for (let i = 1; i < sorted.length; i += 1) {
    const span = sorted[i]!;
    const last = spans[spans.length - 1]!;
    if (span.from <= last.to + WIPE_SPAN_JOIN_PX) {
      if (span.to > last.to) last.to = span.to;
    } else {
      spans.push(span);
    }
  }
  return spans;
}

/// Rows closer than this join into one wipe stretch: a gap one frame's step crosses anyway.
const WIPE_SPAN_JOIN_PX = 8;

/// Edge position (px, in the view) after running `along` (0 to 1) of the spans' length.
export function wipeEdge(spans: WipeSpan[], along: number, up = false): number {
  let total = 0;
  for (let i = 0; i < spans.length; i += 1) total += spans[i]!.to - spans[i]!.from;
  let left = Math.min(1, Math.max(0, up ? 1 - along : along)) * total;
  for (let i = 0; i < spans.length; i += 1) {
    const span = spans[i]!;
    const length = span.to - span.from;
    if (left <= length) return span.from + left;
    left -= length;
  }
  return spans[spans.length - 1]!.to;
}

/// How far along the spans (0 to 1) the edge reaches `y`; inverse of `wipeEdge`.
export function wipeReach(spans: WipeSpan[], y: number, up = false): number {
  let total = 0;
  let before = 0;
  let reached = false;
  for (let i = 0; i < spans.length; i += 1) {
    const span = spans[i]!;
    const len = span.to - span.from;
    total += len;
    if (!reached) {
      if (y < span.to) {
        if (y > span.from) before += y - span.from;
        reached = true;
      } else {
        before += len;
      }
    }
  }
  const along = total > 0 ? Math.min(1, before / total) : 0;
  return up ? 1 - along : along;
}

/// A clip hiding `top` px of a box's top, nothing else.
const clipTop = (top: number) => `inset(${top}px -4096px -4096px -4096px)`;
/// Reader gestures that end `defer`'s hold. Scrolls aren't included: the view scrolls itself to keep the bottom pinned.
const READER_GESTURES = ["wheel", "touchstart", "keydown", "pointerdown"] as const;

/// Plays a replace look (`snapshot`, `wipe`, `sprout`, `defer`); nothing slides. Moved and added rows are drawn where they land from the first frame; over them the old frame (snapshots of moved rows, copies of removed rows) is held, and the two trade places on one clock. Unmoved rows are drawn as is. As in `playTurnEnd`, each placement pass re-reads places and plays on from the same clock, so the old frame stays where the reader saw it.
function playReplace(
  thread: HTMLElement,
  capture: TurnEndCapture,
  look: TurnEndLook,
  scroller?: HTMLElement | null,
): TurnEndFold | undefined {
  const fold: TurnEndFold = { animations: new Set(), copies: new Set() };
  const View = thread.ownerDocument.defaultView;
  const timeline = thread.ownerDocument.timeline;
  const now = () => (typeof timeline?.currentTime === "number" ? timeline.currentTime : performance.now());
  const settleMs = settle(thread).ms;
  const ms = look === "snapshot" ? settleMs : look === "sprout" ? SPROUT_TRAVEL_MS + SPROUT_FADE_MS : WIPE.ms;
  const edgeAt = curveProgress(WIPE.easing) ?? ((x: number) => x);
  const was = new Map<string, (typeof capture.rows)[number]>();
  const gone: (typeof capture.rows)[number][] = [];
  /// The old frame: each element and the top it was drawn at (in the view, as `layoutTops`).
  const old = new Map<HTMLElement, number>();
  for (let i = 0; i < capture.rows.length; i += 1) {
    const row = capture.rows[i]!;
    if (row.copy) {
      gone.push(row);
      old.set(row.copy, row.top);
    } else {
      was.set(row.id, row);
    }
  }
  for (const row of was.values()) {
    if (row.snapshot) old.set(row.snapshot, row.top);
  }
  /// When the swap starts: first painted frame, `defer`'s hold after it, or a reader gesture.
  let startsAt: number | undefined;
  let hold = look === "defer" ? DEFER_MS : 0;
  /// The edge's run, fixed at the first pass over what changes (`spans`). `up`: runs bottom-up when more rows move down than up, so it reaches most rows' new place before their old one.
  let edge: { spans: WipeSpan[]; up: boolean } | undefined;
  const played = new Map<HTMLElement, { key: string; animations: Animation[] }>();
  const toStart = () => (startsAt === undefined ? hold : startsAt - now());
  const arm = () => {
    clearTimeout(fold.timer);
    fold.timer = setTimeout(() => settleTurnEnd(thread, fold), Math.max(0, toStart() + ms + 50));
  };
  const drop = (element: HTMLElement) => {
    for (const animation of played.get(element)?.animations ?? []) {
      animation.cancel();
      fold.animations.delete(animation);
    }
    played.delete(element);
  };
  /// Plays `frames` on `element` on the swap's clock, unless unchanged (`key`) or its box is outside the view (`seen`, read by the caller with the places: a rect read here between `animate()` writes would force a style pass per row, chat-render-pipeline R2).
  ///
  /// The view test lives here as the one door to `element.animate` in this path, so a later call site can't animate unseen rows. It precedes `drop` so running animations run out rather than get cancelled: every keyframe set ends at the new frame whole, so an out-of-view row finishes there quietly.
  const play = (
    element: HTMLElement,
    key: string,
    seen: boolean,
    frames: () => [Keyframe[], KeyframeAnimationOptions][],
  ) => {
    if (!seen || played.get(element)?.key === key) return;
    drop(element);
    const animations = frames().map(([keyframes, timing]) => {
      const animation = element.animate(keyframes, {
        duration: ms,
        fill: "backwards",
        ...timing,
        delay: (timing.delay ?? 0) + toStart(),
      });
      fold.animations.add(animation);
      return animation;
    });
    played.set(element, { key, animations });
  };
  let inserted = false;
  const pass = () => {
    // A settled fold draws nothing: a pass queued before it settled would put copies back with nothing to remove them.
    if (fold.done) return;
    const nodes = [...mounted(thread)];
    if (!inserted) {
      inserted = true;
      const below = nodes[0] ?? null;
      for (const element of old.keys()) {
        placeCopy(thread, element, below);
        fold.copies.add(element);
      }
    }
    const tops = layoutTops(nodes);
    const layers: HTMLElement[] = [];
    for (const element of old.keys()) {
      if (fold.copies.has(element)) layers.push(element);
    }
    const layerTops = layoutTops(layers);
    const heights: number[] = [];
    for (let i = 0; i < nodes.length; i += 1) heights.push(nodes[i]!.offsetHeight);
    const layerHeights: number[] = [];
    for (let i = 0; i < layers.length; i += 1) layerHeights.push(layers[i]!.offsetHeight);
    const view = scroller?.getBoundingClientRect();
    // Rows that change: added and moved ones. An unmoved kept row is identical in both frames, so its snapshot goes.
    const fresh: { node: HTMLElement; top: number; height: number }[] = [];
    const still = new Set<HTMLElement>();
    let travel = 0;
    nodes.forEach((node, index) => {
      const before = was.get(node.dataset.rowId!);
      if (before && Math.abs(before.top - tops[index]!) < 0.5 && !played.has(node)) {
        if (before.snapshot) still.add(before.snapshot);
        return;
      }
      if (before) travel += tops[index]! - before.top;
      fresh.push({ node, top: tops[index]!, height: heights[index]! });
    });
    // A moved row's new place, by its snapshot: the old copy stays whole until the edge draws the row there, so it is drawn somewhere on every frame, never in neither.
    const lands = new Map<HTMLElement, { top: number; height: number }>();
    for (const box of fresh) {
      const snapshot = was.get(box.node.dataset.rowId!)?.snapshot;
      if (snapshot) lands.set(snapshot, box);
    }
    const stale: { element: HTMLElement; top: number; height: number; lands?: { top: number; height: number } }[] = [];
    layers.forEach((element, index) => {
      if (still.has(element)) {
        drop(element);
        element.remove();
        fold.copies.delete(element);
        return;
      }
      // Held where it was drawn, whatever the view did since.
      const drawn = old.get(element)!;
      element.style.translate = `0 ${drawn - layerTops[index]!}px`;
      stale.push({ element, top: drawn, height: layerHeights[index]!, lands: lands.get(element) });
    });
    if (!edge) {
      const boxes = [...fresh, ...stale];
      if (boxes.length === 0) return;
      edge = { spans: wipeSpans(boxes, view?.top, view?.bottom), up: travel > 0 };
    }
    const { spans, up } = edge;
    /// Where a view box crosses the edge's run, as a fraction (0 at start, 1 at end).
    const reach = (y: number) => wipeReach(spans, y, up);
    /// The edge at `step` of WIPE_POINTS. The run covers only the changing part, so boxes past the view or spans' ends would stay partly clipped; the last point puts the edge past every box (`top`, `height`), ending the new frame whole and the old gone on the last step.
    const edgeY = (step: number, top: number, height: number) => {
      const y = wipeEdge(spans, edgeAt(step / WIPE_POINTS), up);
      if (step < WIPE_POINTS) return y;
      return up ? Math.min(y, top) : Math.max(y, top + height);
    };
    /// A box's clip at edge `y`: new frame on the side the edge has passed, old on the other.
    const clipAt = (fresh: boolean, top: number, height: number, y: number) => {
      const above = Math.min(height, Math.max(0, y - top));
      const below = Math.min(height, Math.max(0, top + height - y));
      // Running down, the edge has passed what is above it; running up, what is below.
      return fresh === !up ? clipBottom(below) : clipTop(above);
    };
    /// Whether a box meets the view, edge included, as `captureTurnEnd`'s `seen`. A view of no height is unlaid-out, so all counts as seen (`unmeasured`).
    /// Nothing slides here, so a box outside the view is a swap the reader never sees; it takes its final state: new frame whole, unclipped, full ink.
    /// `wipeSpans` still reads every box: narrowing the run to seen boxes would move where the edge starts and stops and change the in-view animation. The guard changes which rows animate, never the edge.
    const boxSeen = (top: number, height: number) =>
      !view || view.height === 0 || (top + height >= view.top && top <= view.bottom);
    // `snapshot`: new frame eases out as the old eases in, one clock.
    // `sprout`: each box crossfades over the micro step once the edge reaches its middle.
    // `wipe`, `defer`: each box clipped at the edge, new above, old below.
    for (const { node, top, height } of fresh) {
      const key = `${Math.round(top)} ${Math.round(height)}`;
      // Out of view the row is drawn whole where it lands: no fade, no clip, nothing played (`play`). Not latched: a later pass animates it once seen. A reader scroll never does: it ends the swap (`endOnReaderScroll`).
      const seen = boxSeen(top, height);
      // A row still playing its own entrance keeps its fade; only the clip is the swap's. The class stays after the entrance ends, so the entrance itself counts.
      const enters =
        node.matches(".acpmux-row--enter, .acpmux-row--message-enter") &&
        node.getAnimations().some((animation) => animation.playState === "running" || animation.playState === "paused");
      if (look === "snapshot") {
        if (!enters) play(node, key, seen, () => [[[{ opacity: 0 }, { opacity: 1 }], { easing: MOTION_EASE_OUT }]]);
      } else if (look === "sprout") {
        const delay = reach(top + height / 2) * SPROUT_TRAVEL_MS;
        if (!enters)
          play(node, key, seen, () => [
            [[{ opacity: 0 }, { opacity: 1 }], { delay, duration: SPROUT_FADE_MS, easing: MOTION_EASE_OUT }],
          ]);
      } else
        play(node, key, seen, () => {
          const kf: Keyframe[] = [];
          for (let step = 0; step <= WIPE_POINTS; step += 1) {
            kf.push({ clipPath: clipAt(true, top, height, edgeY(step, top, height)) });
          }
          return [[kf, { easing: "linear" }]];
        });
    }
    for (const { element, top, height, lands } of stale) {
      // An unseen row's old copy has no visible final state, so drop it now like a never-moved copy (`still`): `drop`, out of the thread and `fold.copies`. Left undrawn-animated it would hold full ink for the whole fold, then vanish in one frame. The edge was measured over every box, so in-view rows keep their run.
      // A copy already playing is left to reach the same end itself; removing it mid-animation would drop the old frame in one frame where the reader may scroll back.
      if (!played.has(element) && !boxSeen(top, height)) {
        drop(element);
        element.remove();
        fold.copies.delete(element);
        continue;
      }
      const key = `${Math.round(top)} ${Math.round(height)}`;
      // An unseen copy was dropped above, so one reaching here is in view or already playing and runs out to the same end.
      const seen = boxSeen(top, height) || played.has(element);
      if (look === "snapshot")
        play(element, key, seen, () => [[[{ opacity: 1 }, { opacity: 0 }], { easing: EASE_IN, fill: "both" }]]);
      else if (look === "sprout") {
        const delay = reach(top + height / 2) * SPROUT_TRAVEL_MS;
        play(element, key, seen, () => [
          [[{ opacity: 1 }, { opacity: 0 }], { delay, duration: SPROUT_FADE_MS, easing: EASE_IN, fill: "both" }],
        ]);
      } else
        play(element, key, seen, () => {
          const kf: Keyframe[] = [];
          const spanStart = spans[0]!.from;
          const spanEnd = spans[spans.length - 1]!.to;
          for (let step = 0; step <= WIPE_POINTS; step += 1) {
            const y = edgeY(step, top, height);
            // On the last step the row is drawn in its new place and the old copy goes. A row landing where its copy is drawn, or wholly past the run's far end (out of view), is not drawn twice in view, so both copies go with the edge. Held whole to the last step, such a copy (14 px in view) vanished in one frame 60 ms after the edge stopped (wipe seed 193 on cmux#50751).
            const drawnThere =
              !lands ||
              step === WIPE_POINTS ||
              (Math.abs(lands.top - top) < 0.5 && Math.abs(lands.height - height) < 0.5) ||
              (up ? lands.top + lands.height <= spanStart : lands.top >= spanEnd) ||
              (up ? y <= lands.top : y >= lands.top + lands.height);
            kf.push({ clipPath: drawnThere ? clipAt(false, top, height, y) : clipTop(0) });
          }
          return [[kf, { easing: "linear", fill: "both" }]];
        });
    }
  };
  pass();
  if (fold.animations.size === 0) {
    settleTurnEnd(thread, fold);
    return undefined;
  }
  thread.setAttribute(TURN_END_ATTR, look);
  const firstFrame = View?.requestAnimationFrame(() => {
    startsAt = now() + hold;
    // The clock starts with the first painted frame: every animation plays again on it.
    for (const element of played.keys()) drop(element);
    pass();
    arm();
  });
  // `defer`: the reader's first gesture starts the swap now.
  const page = thread.ownerDocument;
  const gesture = () => {
    for (const name of READER_GESTURES) page.removeEventListener(name, gesture, true);
    if (toStart() <= 0) return;
    hold = 0;
    startsAt = now();
    for (const element of played.keys()) drop(element);
    pass();
    arm();
  };
  if (look === "defer") for (const name of READER_GESTURES) page.addEventListener(name, gesture, true);
  const observer = View?.MutationObserver
    ? new View.MutationObserver((records) => {
        const placed = (record: MutationRecord) =>
          record.type === "childList"
            ? record.target === thread
            : record.target.parentNode === thread && (record.target as Element).hasAttribute("data-row-id");
        if (records.some(placed)) pass();
      })
    : undefined;
  observer?.observe(thread, {
    childList: true,
    subtree: true,
    attributes: true,
    attributeFilter: ["style", "aria-posinset"],
  });
  // A reader scroll ends the swap at once, as it ends `playTurnEnd`'s fold (rule 4): rows drawn where they land, copies gone. Otherwise the `scroll` pass below would read it as a new place for every row (key is a top in the view) and restart wipes (motion gate `offscreen-start` residual). Registered first so the swap settles before that pass: `settleTurnEnd` removes the pass's listener, and a listener removed during dispatch isn't called. The view's own scroll (bottom pinned) still reaches the pass and plays on from the same clock.
  const unscroll = endOnReaderScroll(thread, scroller, fold);
  const unhide = endOnHidden(thread, fold);
  scroller?.addEventListener("scroll", pass, { passive: true });
  fold.stop = () => {
    if (firstFrame !== undefined) View?.cancelAnimationFrame(firstFrame);
    observer?.disconnect();
    scroller?.removeEventListener("scroll", pass);
    unscroll();
    unhide();
    for (const name of READER_GESTURES) page.removeEventListener(name, gesture, true);
  };
  arm();
  return fold;
}

/// Plays the fold the swap after `capture` makes, from the pass that placed the new rows. Rows drawn before and now slide to their place, removed rows get a copy where they were drawn, added rows fade in. Rows are re-placed while it plays (new row measured, bottom pinned): each time every start is re-read against the new place on the fold's one clock, so motion lands where rows are, not where an estimate put them. Undefined when nothing moves (another chat, or no row both drawn then and now, or gone). Passes stop with the fold: its timer, a later fold, or unmount.
export function playTurnEnd(
  thread: HTMLElement,
  capture: TurnEndCapture,
  sessionId: string | undefined,
  scroller?: HTMLElement | null,
): TurnEndFold | undefined {
  // Out of the reader's view there is nothing to play: the caller already settled the turn end's effects (prior fold, follow motion, tail glide) and the swap is drawn.
  if (capture.silent || capture.sessionId !== sessionId || foldMs(thread) <= 0) return undefined;
  // Across a person's message: the crossing fold's one transition (`TurnEndCross`), or for `snap` none: the swap stays as rendered, in one frame.
  const cross = foldCrossesPerson(capture) ? turnEndCrossTiming(thread) : undefined;
  if (foldCrossesPerson(capture) && !cross) return undefined;
  const look = cross ? "fade" : turnEndLook(thread);
  if (REPLACE_LOOKS.has(look)) return playReplace(thread, capture, look, scroller);
  const recapLook = turnEndRecap(thread);
  const subagentLook = turnEndSubagent(thread);
  const { ms: settleMs, easing: settleEasing } = cross
    ? { ms: cross.moveMs, easing: cross.easing }
    : lookTiming(look, settle(thread));
  // The fold's one clock: the settle's length, its curve flattened as a pass finds a longer move (turnEndFoldTiming). Rows the virtualizer mounts above after the swap move rows under them, so the first pass isn't the longest (turn-transition-jumps `tool-group`: 2 px first, 77 px next). When the curve changes the clock restarts from that pass and every row and copy continues from its last painted place and ink, so nothing is drawn back and no fading copy returns.
  // Only `capped` changes the length, as its move is read (cappedMs).
  let ms = settleMs;
  let easing = settleEasing;
  let grew = false;
  const fold: TurnEndFold = { animations: new Set(), copies: new Set() };
  const retainedCovers = new Map<HTMLElement, { cover: RetainedFoldEnvelope; animation: Animation }>();
  const retainedPaths = new Map<HTMLElement, RetainedFoldPath>();
  // What the fold moves, declared while it plays (contract `turn-end`, motionContract.ts): every box it animates, filled in as passes find them, with `strict`, so a box the fold doesn't play is a shift even if pushed -- "No row above it moves, no row below it is pushed or pulled". The judge reads boxes after transforms, so these moves need declaring; a box moved by layout change is not here and is flagged.
  const played: Element[] = [];
  const playedSet = new Set<Element>();
  // Except rows above everything changed that the fold carries *up* (`risen`). Declaring every animated box declared the jump too: a turn appending a row lifted every row above it (judged scenario, base: 208 px, every frame marked targeted), so the gate read 0. Coming *down* is the fold's own doing ("everything above it comes down to meet the folded line") and stays declared; rising means the end added height under drawn rows, which the contract forbids ("No row above it moves"), however gracefully the fold slid it. `strict` and scope are unchanged.
  const risen = new Set<Element>();
  fold.release = declareMove({
    event: "turn-end",
    scope: "targets",
    targets: played,
    strict: true,
    by: "turn-end fold",
  });
  // The fold's clock starts with the first frame that paints it. A pass before that frame (rows
  // re-measured in the swap's long frame) plays from the start, so the first painted frame is the
  // fold's first, never most of the way there.
  const View = thread.ownerDocument.defaultView;
  const timeline = thread.ownerDocument.timeline;
  const now = () => (typeof timeline?.currentTime === "number" ? timeline.currentTime : performance.now());
  // Exit before move (exitLead.ts): copies of the rows the swap took away fade out over the exit lead
  // from the first painted frame; every move (kept rows, copies, clips, arriving rows) starts when it
  // ends, held at its start until then. No copies, no lead. Leo, 2026-11-21: "that text hiding as it
  // travels so it doesnt show weird overlays is the big one ... we must hide text faster and sooner".
  // `wait` holds first; `crossfade` and `cascade` fade copies on the move's clock.
  const lead = !capture.rows.some((row) => row.copy)
    ? 0
    : look === "wait"
      ? WAIT_HOLD_MS
      : look === "crossfade" || look === "cascade" || ridesSheet(look)
        ? 0
        : cross
          ? cross.fadeMs
          : exitLeadMs(ms, 1, thread);
  /// The first painted frame (the exit's clock), and when the move's clock starts.
  let startedAt: number | undefined;
  let movesAt: number | undefined;
  const firstFrame = View?.requestAnimationFrame(() => {
    startedAt = now();
    movesAt = startedAt + lead;
    // Release moves, clips and fades together, from the origin later rows use for clearance.
    for (const animation of fold.animations) animation.startTime = startedAt;
    // The fold's clock starts here, so its backstop does too: armed only at the swap, a late first frame
    // (busy main thread, 130 ms+: entranceClock.ts) let the timer finish the fold part way in one jump
    // (Leo, 2026-11-21: "sometimes animations sprint for no reason"). A hidden page paints no frame
    // and keeps the swap's timer.
    if (fold.timer !== undefined) arm(lead);
  });
  /// How long until the move starts (negative once it runs).
  const toMove = () => (movesAt === undefined ? lead : movesAt - now());
  /// How long past the move's end the fold runs: the latest hold of an arriving row, whose fade starts
  /// once the kept rows clear its box and lasts the move's length. The backstop waits for it: armed at
  /// the move's end alone, it cut a held fade short, the reply going 28% ink to full in one step
  /// (cmux#48689 F2).
  let tail = 0;
  /// A row arrived playing its own entrance, so the fold drew nothing on it. The fold still runs:
  /// later passes ease that row to its place as rows above settle (a words-only turn has no other
  /// animation at its first pass; dropping the fold let the reply step 35 px in a frame).
  let entering = false;
  // `wait`: until the move starts, negative once it runs, so a pass mid-move arms what is left.
  const arm = (wait = toMove()) => {
    clearTimeout(fold.timer);
    fold.timer = setTimeout(() => settleTurnEnd(thread, fold), Math.max(0, wait + ms + tail + 50));
  };
  const track = (animation: Animation) => {
    // animate() schedules playback. Clear that pending start so WebKit cannot advance one row
    // before the first frame. Later additions already include elapsed time in their delay.
    animation.startTime = startedAt === undefined ? null : now();
    fold.animations.add(animation);
  };
  const play = (node: HTMLElement, keyframes: Keyframe[], timing: KeyframeAnimationOptions = {}) => {
    // On the fold's clock: a pass after its first frame starts each animation part way, in step.
    const delay = (timing.delay ?? 0) + toMove();
    const fill: FillMode | undefined =
      lead > 0 ? (timing.fill === "forwards" || timing.fill === "both" ? "both" : "backwards") : timing.fill;
    const animation = node.animate(keyframes, { duration: ms, easing, ...timing, delay, ...(fill && { fill }) });
    track(animation);
    // A row the fold carries up from above everything the swap changed is played, never declared.
    if (risen.has(node)) {
      if (playedSet.delete(node)) {
        const at = played.indexOf(node);
        if (at >= 0) played.splice(at, 1);
      }
    } else if (!playedSet.has(node)) {
      playedSet.add(node);
      played.push(node);
    }
    return animation;
  };
  /// A copy's ink going to 0 on the exit's clock, `offset` ms into it (a stagger's step). A copy whose
  /// clock started again (`starts` has its drawn ink) goes on from that ink over the exit left.
  // With no lead (the gallery's `none` arm, the look before) the copy fades on the move's own clock,
  // gone by 60% of it, as #41078 had it.
  const exitMs = look === "crossfade" || look === "cascade" || ridesSheet(look) ? ms : lead > 0 ? lead : ms * 0.6; // motion-allow: the `none` arm's share of the settle
  /// `wait`: the copies keep their ink through the hold, and fade over the house exit lead at its end.
  /// `sheet` and `water`: the copies keep their ink over the move's first half, riding in under the line.
  const exitFrom =
    look === "wait" ? Math.max(0, lead - exitLeadMs(settleMs, 1, thread)) : ridesSheet(look) ? ms / 2 : 0;
  /// `morph`'s card, behind the rows, and the geometry it plays (replayed only when that changes).
  let card: { element: HTMLElement; key: string; animations: Animation[] } | undefined;
  const exit = (copy: HTMLElement, offset: number) => {
    const drawn = starts.get(copy)?.opacity;
    const since = startedAt === undefined ? 0 : now() - startedAt;
    const timing: KeyframeAnimationOptions =
      drawn === undefined
        ? { duration: Math.max(1, exitMs - offset), delay: offset - since }
        : { duration: Math.max(1, exitMs - Math.max(offset, since)), delay: 0 };
    const animation = copy.animate([{ opacity: drawn ?? 1 }, { opacity: 0 }], {
      ...timing,
      easing: EXIT_EASING,
      fill: "both",
    });
    track(animation);
    if (!playedSet.has(copy)) {
      playedSet.add(copy);
      played.push(copy);
    }
    return animation;
  };
  // Rows the swap kept, by id; a row it took away left its copy, and its id may return as a new row
  // (the edits card), which comes in as one.
  const was = new Map<string, (typeof capture.rows)[number]>();
  const gone: (typeof capture.rows)[number][] = [];
  const goneByCopy = new Map<HTMLElement, (typeof capture.rows)[number]>();
  const crossed = new Set<string>();
  for (let i = 0; i < capture.rows.length; i += 1) {
    const row = capture.rows[i]!;
    if (row.copy) {
      gone.push(row);
      goneByCopy.set(row.copy, row);
      if (row.crosses) crossed.add(row.id);
    } else {
      was.set(row.id, row);
    }
  }
  const moving = new Map<HTMLElement, Moving>();
  const copyMoves = new Map<HTMLElement, Moving>();
  /// Where each row's or copy's motion on the current clock starts (a top in the view, as `tops`),
  /// and its ink then: the swap's for the first clock, the drawn ones when the curve changes.
  const starts = new Map<HTMLElement, { top?: number; opacity?: number; shown?: number }>();
  /// Each row's and copy's laid-out top at the last pass: with its translate then, where it was drawn.
  const laid = new Map<HTMLElement, number>();
  /// Copies taken out before the fold ended (a row came in under them).
  const dropped = new Set<HTMLElement>();
  /// Copies put in their final state (no ink) because their whole travel was out of view. Latched,
  /// unlike a row: a row out of sight is drawn at its place, so a later pass may still animate the
  /// rest of its path. A copy's final state is gone, and a reader scrolling to its place must find the
  /// swap there, not a removed row fading in from full ink.
  const unseen = new Set<HTMLElement>();
  // `anchored`: the kept row the reader is on, drawn nearest the view's center before the swap.
  const anchor =
    look === "anchored" && scroller
      ? (() => {
          const view = scroller.getBoundingClientRect();
          const center = view.top + scroller.clientHeight / 2;
          const away = (row: Drawn) => {
            const bottom = row.top + (row.height ?? 0);
            return row.top <= center && center <= bottom
              ? 0
              : Math.min(Math.abs(row.top - center), Math.abs(bottom - center));
          };
          let best: Drawn | undefined;
          let bestDist = Number.POSITIVE_INFINITY;
          for (const candidate of was.values()) {
            const dist = away(candidate);
            if (dist < bestDist) {
              bestDist = dist;
              best = candidate;
            }
          }
          return best;
        })()
      : undefined;
  /// The subagent block's snapshots (`swap`), by row pictured; in before the rows, like the copies.
  const snapshots = new Map<string, HTMLElement>();
  let snapshotsIn = subagentLook !== "swap";
  /// The view as this pass read it, taken once with the places: a rect read between the `animate()`
  /// writes would force a style pass per row (chat-render-pipeline R2). Undefined until the first
  /// pass and on a pane with no scroller.
  let viewNow: DOMRect | undefined;
  /// Whether a box's band meets the view, edge included, like `captureTurnEnd`'s `seen`: an empty slot
  /// at the edge is where the reader looks. A view of no height is unlaid-out (pane measured before
  /// first layout), so everything counts as seen, as `unmeasured`.
  const bandSeen = (top: number, height: number) =>
    !viewNow || viewNow.height === 0 || (top + height >= viewNow.top && top <= viewNow.bottom);
  /// Whether the box an animation would START on meets the view: where the row is drawn at that
  /// moment, not where it lands nor the band between.
  ///
  /// This is rule 1 of docs/design/transcript-animation-rules.md ("a motion starts only on a row whose
  /// box meets the scroller's box WHEN IT STARTS") and what the detector measures (`strayStarts` reads
  /// `start.top`/`start.bottom`). A looser "seen anywhere along the sweep" test passes almost every
  /// start the detector flags (rows sliding in from outside): over the fuzzer corpus it cut
  /// `offscreen-start` only about a tenth.
  ///
  /// A row that starts outside and lands inside is drawn whole at its landing place, unanimated (the
  /// doc's "drawn in its final state").
  ///
  /// `captureTurnEnd` drops a fold with nothing seen (`silent`); this is that rule per row for a fold
  /// that plays. `restart` applies it and says why there.
  const startSeen = (from: number, height: number) => bandSeen(from, height);
  const pass = () => {
    // A settled fold draws nothing: its copies went with it, and a pass already queued when it settled
    // would put them back with nothing to remove them.
    if (fold.done) return;
    let nodes = [...mounted(thread)];
    // Scrolled before any place is read, so the pass plays each row from where it was to where it is
    // with the anchor's move removed (the scroll it causes reruns this pass, finding none).
    if (anchor && scroller) {
      const node = nodes.find((n) => n.dataset.rowId === anchor.id);
      const moved = node ? node.getBoundingClientRect().top - (starts.get(node)?.top ?? anchor.top) : 0;
      if (node && !moving.has(node) && Math.abs(moved) > 0.5) {
        scroller.scrollTop += moved;
        nodes = [...mounted(thread)];
      }
    }
    if (gone.length > 0 && fold.copies.size === 0 && copyMoves.size === 0 && dropped.size === 0) {
      // Rows that went: each copy goes in before the rows that stay, so they draw over it.
      const below = nodes[0] ?? null;
      for (const row of gone) {
        placeCopy(thread, row.copy!, below);
        fold.copies.add(row.copy!);
      }
    }
    if (!snapshotsIn) {
      snapshotsIn = true;
      const below = nodes[0] ?? null;
      for (const row of was.values())
        if (row.snapshot) {
          placeCopy(thread, row.snapshot, below);
          fold.copies.add(row.snapshot);
          snapshots.set(row.id, row.snapshot);
        }
    }
    // Every place is read before anything plays, so a pass lays the page out once.
    const tops = layoutTops(nodes);
    // Read with the places, for `bandSeen`: what the reader can see this pass.
    viewNow = scroller?.getBoundingClientRect();
    const snapshotList = [...snapshots.values()];
    const snapshotTops = layoutTops(snapshotList);
    const snapshotTopByNode = new Map<HTMLElement, number>();
    for (let i = 0; i < snapshotList.length; i += 1) snapshotTopByNode.set(snapshotList[i]!, snapshotTops[i]!);
    /// Where each row is DRAWN this pass (its rect, so a running translate counts), against `tops`, where
    /// it is laid out. Read in the pass's read phase so it costs no layout; `restart` says why.
    const drawnTop = new Map<HTMLElement, number>();
    const preciseHeights = new Map<HTMLElement, number>();
    for (const node of nodes) {
      const box = node.getBoundingClientRect();
      drawnTop.set(node, box.top);
      preciseHeights.set(node, box.height);
    }
    for (const snapshot of snapshots.values()) drawnTop.set(snapshot, snapshot.getBoundingClientRect().top);
    // The lowest kept row, where it was drawn, and how far from its place it starts. A row arriving under
    // it (next turn's prompt, live line and reply during the fold) moves with it: placed and drawn at
    // once, it sat over the kept row still sliding in, by as much as that row's move (Leo, 2026-11-18:
    // "not sure if we've fixed this doubled up looking bad text fixed yet"; agent-pane-stream-row-overlap,
    // replayed coordinator chat: reply 242 px from place over the next turn's first tool row, 158 px).
    let lowest = -Infinity;
    let lowestWas = -Infinity;
    nodes.forEach((node, index) => {
      const before = was.get(node.dataset.rowId!);
      if (before && tops[index]! > lowest) {
        lowest = tops[index]!;
        lowestWas = before.top;
      }
    });
    // A row drawn across the person's message arrives too, wherever it lands: carried, it ran through
    // the steer's text as they swapped; it holds at no ink until nothing moving crosses it.
    const arrives = (node: HTMLElement, index: number) =>
      ++turnEndFoldPerf.arrivalChecks > 0 &&
      !was.has(node.dataset.rowId!) &&
      (tops[index]! > lowest || crossed.has(node.dataset.rowId!));
    // The ended turn's footer (direct.ts `summary-TURN`) comes in with the swap where its live line was,
    // taking only that line's place, not its work's: a turn ending on its calls lost their copy on the
    // first frame, and the view stood blank 108 ms (fold matrix `ends-on-tool`; Leo, 2026-11-22:
    // "tool calls at various times and turn ends at various").
    const nextTurn = nodes.some((node, index) => arrives(node, index) && !node.dataset.rowId!.startsWith("summary-"));
    // Copies of what the ended turn drew under its last kept row (its live line) go once the next
    // turn's rows come in there: a copy fading under them drew its text through theirs (same replay:
    // new tool row over the old "Thinking" line, 107 px).
    if (Number.isFinite(lowest) && nodes.some(arrives))
      for (const row of gone)
        if (row.top > lowestWas && fold.copies.has(row.copy!) && (nextTurn || row.id === LIVE_LINE)) {
          for (const animation of copyMoves.get(row.copy!)?.animations ?? []) {
            animation.cancel();
            fold.animations.delete(animation);
          }
          copyMoves.delete(row.copy!);
          fold.copies.delete(row.copy!);
          dropped.add(row.copy!);
          row.copy!.remove();
        }
    const copies: HTMLElement[] = [];
    for (let i = 0; i < gone.length; i += 1) {
      const copy = gone[i]!.copy!;
      if (fold.copies.has(copy)) copies.push(copy);
    }
    // The copies' drawn tops, with the rows' above: still the read phase, before anything plays.
    for (let i = 0; i < copies.length; i += 1) {
      const copy = copies[i]!;
      drawnTop.set(copy, copy.getBoundingClientRect().top);
    }
    const copyTops = layoutTops(copies);
    // Each box's height and paddings, read with the places (only while a copy shows): where text draws
    // (`coverClip`).
    // Each row's and copy's height, read with the places: a height read between the `animate()` writes
    // forced a style pass per row (chat-render-pipeline R2). Translate, clip and opacity never change
    // height, so these are the loop's heights.
    const boxes: ReturnType<typeof boxOf>[] = [];
    const heights: number[] = [];
    const copyHeights: number[] = [];
    if (copies.length > 0) {
      for (let i = 0; i < nodes.length; i += 1) {
        const box = boxOf(nodes[i]!);
        boxes.push(box);
        heights.push(box.height);
      }
      for (let i = 0; i < copies.length; i += 1) {
        const box = boxOf(copies[i]!);
        boxes.push(box);
        copyHeights.push(box.height);
      }
    } else {
      for (let i = 0; i < nodes.length; i += 1) heights.push(heightOf(nodes[i]!));
    }
    // The top of everything the swap changed: the highest row it took away (where drawn) or added
    // (where it lands). Rows whole above it aren't the turn's; the fold may carry them down as the work
    // folds away, never up (`risen`).
    let changedTop = Number.POSITIVE_INFINITY;
    for (const row of gone) changedTop = Math.min(changedTop, row.top);
    nodes.forEach((node, index) => {
      if (!was.has(node.dataset.rowId!)) changedTop = Math.min(changedTop, tops[index]!);
    });
    turnEndFoldPerf.passes += 1;
    turnEndFoldPerf.rowsRead += nodes.length + copies.length;
    turnEndFoldPerf.mostRowsRead = Math.max(turnEndFoldPerf.mostRowsRead, nodes.length + copies.length);
    /// Each row's path on this clock, for copies under or over it.
    const paths: CoverPath[] = [];
    // The folded line: the first row the swap added (the turn's "Worked for"). Copies tuck under it.
    const line =
      tops.find((_, index) => was.get(nodes[index]!.dataset.rowId!)?.replacesHeader) ??
      tops.find((_, index) => !was.has(nodes[index]!.dataset.rowId!));
    const startTop = (node: HTMLElement, fallback: number) => starts.get(node)?.top ?? fallback;
    // `edge`: a kept row starting wholly out of view starts just past the view's edge, stacked on its
    // neighbour, so nothing travels farther than it is seen; a row already moving keeps its start. Read
    // before anything plays.
    if (look === "edge" && scroller) {
      const view = scroller.getBoundingClientRect();
      const heights = nodes.map((node) => node.offsetHeight);
      const kept = (index: number) => {
        const before = was.get(nodes[index]!.dataset.rowId!);
        return before && !arrives(nodes[index]!, index) ? before : undefined;
      };
      let next: number | undefined;
      for (let index = nodes.length - 1; index >= 0; index -= 1) {
        const before = kept(index);
        if (!before) continue;
        const node = nodes[index]!;
        let from = startTop(node, before.top);
        if (!moving.has(node) && from + heights[index]! <= view.top && from < tops[index]!) {
          const nearest = Math.min(view.top, next ?? view.top) - heights[index]!;
          from = Math.min(tops[index]!, Math.max(from, nearest));
          starts.set(node, { ...starts.get(node), top: from });
        }
        next = from;
      }
      let previous: number | undefined;
      for (let index = 0; index < nodes.length; index += 1) {
        const before = kept(index);
        if (!before) continue;
        const node = nodes[index]!;
        let from = startTop(node, before.top);
        if (!moving.has(node) && from >= view.bottom && from > tops[index]!) {
          const nearest = Math.max(view.bottom, previous ?? view.bottom);
          from = Math.max(tops[index]!, Math.min(from, nearest));
          starts.set(node, { ...starts.get(node), top: from });
        }
        previous = from + heights[index]!;
      }
    }
    const longestMove = () => {
      let longest = 0;
      nodes.forEach((node, index) => {
        const before = was.get(node.dataset.rowId!);
        if (before) longest = Math.max(longest, Math.abs(startTop(node, before.top) - tops[index]!));
      });
      if ((look === "tuck" || look === "cascade") && line !== undefined)
        copies.forEach((copy) => {
          const row = goneByCopy.get(copy)!;
          longest = Math.max(longest, Math.abs(line - startTop(copy, row.top)));
        });
      return longest;
    };
    // From where each row now starts: a move too fast for the clock's curve flattens it, in the fold's
    // first frames only. A move past what the straight line fits keeps it: the curve is already as flat
    // as it goes and the clock never restarts for it.
    const early = movesAt === undefined || now() - movesAt <= GROW_WINDOW_MS;
    const longest = early ? longestMove() : 0;
    // `glide` and `spring` keep their own curve whole: leaned to the frame bound, a long move ran on the
    // straight line, which they exist to be compared against.
    const ownCurve = look === "glide" || look === "spring" || look === "capped" || look === "water";
    const timing =
      look === "capped"
        ? early
          ? { ms: cappedMs(longest), easing }
          : undefined
        : early && !ownCurve && !foldFits(longest, ms, easing)
          ? turnEndFoldTiming(longest, settleMs, settleEasing)
          : undefined;
    grew = timing !== undefined && (timing.easing !== easing || Math.abs(timing.ms - ms) >= FRAME_MS);
    if (grew) {
      if (startedAt !== undefined) {
        // A frame has painted: each row and copy goes on from where it was drawn. All reads first.
        // Before the move starts (the exit lead) a clipped row keeps the clip captured at the first frame,
        // never read back from what is drawn: that moved the reply's clip 8 px on the second frame and split
        // the fold around the lead (fade seed 74 on cmux#50751).
        const moveRuns = movesAt !== undefined && now() >= movesAt;
        const drawn: Array<{ node: HTMLElement; top: number; opacity: number; shown: number | undefined }> = [];
        const readDrawn = (node: HTMLElement) => {
          const top = laid.get(node);
          if (top === undefined) return;
          const style = (View ?? window).getComputedStyle(node);
          const y = style.translate === "none" ? 0 : Number.parseFloat(style.translate.split(" ")[1] ?? "") || 0;
          const captured = moving.get(node)?.clip;
          const clip = captured ? (moveRuns ? clippedBottom(node) : captured) : 0;
          const shown = clip > 0 ? top + y + node.offsetHeight - clip : undefined;
          drawn.push({ node, top: top + y, opacity: Number.parseFloat(style.opacity), shown });
        };
        for (const node of moving.keys()) readDrawn(node);
        for (const node of copyMoves.keys()) readDrawn(node);
        for (const { node, top, opacity, shown } of drawn)
          starts.set(node, { top, opacity: Number.isFinite(opacity) ? opacity : undefined, shown });
        // The move's clock restarts from this pass, or where the exit ends if later.
        movesAt = Math.max(now(), movesAt ?? 0);
      }
      // The clock restarts from this pass: its end moves out with it.
      easing = timing!.easing;
      ms = timing!.ms;
      if (fold.timer !== undefined) arm();
    }
    const startsAndDrawnInView = (node: HTMLElement, from: number, height: number) => {
      const drawn = drawnTop.get(node);
      return (drawn === undefined || bandSeen(drawn, height)) && startSeen(from, height);
    };
    // A row that starts in the view but is laid out this pass above or below it (a send's rows moving the thread
    // up) still plays when the row under it plays: that row plays from its captured place, so the captured places
    // hold, and the two start joined. Gated out, it jumped to its place while the row under it played from where it
    // was drawn: a band as tall as the move stood bare at the view's top for the fold's first frame (52 px over a
    // row straddling the top, agent-pane-send-keeps-history-browser; https://github.com/manaflow-ai/cmux/issues/73317).
    // A captured place gone stale by a scroll (turn-end-fold-row-out-of-view) leaves no row under it playing.
    const joined = new Set<HTMLElement>();
    for (let index = nodes.length - 2; index >= 0; index -= 1) {
      const node = nodes[index]!;
      const under = nodes[index + 1]!;
      const before = was.get(node.dataset.rowId!);
      const underBefore = was.get(under.dataset.rowId!);
      if (!before || !underBefore) continue;
      const height = preciseHeights.get(node) ?? 0;
      const underHeight = preciseHeights.get(under) ?? 0;
      if (
        !startsAndDrawnInView(node, startTop(node, before.top), height) &&
        startSeen(startTop(node, before.top), height) &&
        (joined.has(under) || startsAndDrawnInView(under, startTop(under, underBefore.top), underHeight))
      )
        joined.add(node);
    }
    const startsInView = (node: HTMLElement, from: number, height: number) =>
      joined.has(node) ? startSeen(from, height) : startsAndDrawnInView(node, from, height);
    // Rows excluded from motion are already at their final places. Moving rows must stay outside those
    // boxes, as ghosts do; captured positions no longer bound them.
    const atRest: { from: number; to: number; height: number; padTop: number; padBottom: number }[] = [];
    for (let index = 0; index < nodes.length; index += 1) {
      const node = nodes[index]!;
      const before = was.get(node.dataset.rowId!);
      if (!before || moving.has(node) || startsInView(node, startTop(node, before.top), heights[index]!)) continue;
      const top = tops[index]!;
      atRest.push({ from: top, to: top, height: heights[index]!, padTop: 0, padBottom: 0 });
    }
    // Record what each retained row really plays, each half of a swap included. Clearance runs after
    // motion selection; a new clip must not turn dip/swap into slide.
    const retainedGroups: RetainedFoldPath[][] = nodes.map((node, index) =>
      was.has(node.dataset.rowId!)
        ? [
            {
              node,
              from: tops[index]!,
              to: tops[index]!,
              height: heights[index]!,
              delay: 0,
              ms,
              easing,
              mode: "end",
              clip: [],
              movable: false,
            },
          ]
        : [],
    );
    const retainedIndex = new Map<HTMLElement, number>();
    const restarted = new Set<HTMLElement>();
    nodes.forEach((node, index) => {
      if (!was.has(node.dataset.rowId!)) return;
      retainedIndex.set(node, index);
      const snapshot = snapshots.get(node.dataset.rowId!);
      if (snapshot) retainedIndex.set(snapshot, index);
    });
    const keepRetainedPath = (node: HTMLElement) => {
      const prior = retainedPaths.get(node);
      const index = retainedIndex.get(node);
      const animation = moving.get(node)?.animations[0];
      if (!prior || index === undefined || !animation) return;
      const timing = animation.effect?.getTiming();
      if (!timing) return;
      const origin = now() + toMove();
      const started =
        typeof animation.startTime === "number" ? animation.startTime : now() - Number(animation.currentTime ?? 0);
      const shift = tops[index]! - prior.to;
      const snapshot = node !== nodes[index];
      const path = {
        ...prior,
        from: snapshot ? (drawnTop.get(node) ?? prior.from) : prior.from + shift,
        to: snapshot ? prior.to : tops[index]!,
        height: snapshot ? prior.height : heights[index]!,
        delay: started + (timing.delay ?? 0) - origin,
      };
      const slot = retainedGroups[index]!.findIndex((entry) => entry.node === node);
      if (slot < 0) retainedGroups[index]!.push(path);
      else retainedGroups[index]![slot] = path;
    };
    const restart = (
      node: HTMLElement,
      store: Map<HTMLElement, Moving>,
      /// The band this animation covers: where the row starts, lands, and its height (a non-moving row gives
      /// its place for both). Required, so a new call site can't animate without saying what it covers.
      band: { from: number; to: number; height: number },
      next: Moving,
      keyframes: () => Keyframe[][],
      timing: KeyframeAnimationOptions = {},
      coverMotion: "move" | "jump" | "start" | "end" = "move",
    ) => {
      /// Nothing plays on a row drawn outside the view when it would start: the row is laid out at its
      /// place, so not animating IS its final state, full ink (Leo, 2026-11-22: "i scroll down, some
      /// nonsense ABOVE folds...? and plays an animation!? so there's some nonsense animation where i dont
      /// expect it to be, which is horrendous").
      ///
      /// The gate is here, not in `play`, because it must precede the cancel below: by `play`, `restart` has
      /// cancelled the running animation, so a row scrolled out mid-move would snap to its place. Returning
      /// here lets a running animation run out, which lands right (every keyframe set ends at `translate: 0`
      /// and full ink). Only the START of a new animation on an unseen row is skipped.
      ///
      /// Nothing is latched: `pass()` reruns on every scroll and placement, so a row scrolled into view
      /// mid-fold animates from that pass, in step with the fold's clock (`play`'s negative delay).
      /// Two boxes must meet the view, because `band.from` alone isn't where the row is: it is
      /// `startTop(node, before.top)`, the top captured in the view's coordinates then. Only the anchor row
      /// is carried across a scroll (`scrollTop += moved` above), so for every other row `before.top` is
      /// stale by the reader's scroll distance (a row tested at `from` 78 was drawn at -534). Testing the
      /// stale box let a fold animate rows far outside the view, Leo's reported fault.
      ///
      /// `drawnTop` is where the row is drawn this pass, read with the other places so the pass lays out
      /// once (chat-render-pipeline R2).
      if (!startsInView(node, band.from, band.height)) {
        keepRetainedPath(node);
        return;
      }
      // A swap draws two stationary boxes; a dissolve jumps only once its ink fades.
      // Coverage follows that geometry; the visibility gate keeps the captured band.
      const coverBand = {
        ...band,
        ...(coverMotion === "start" && { to: band.from }),
        ...(coverMotion === "end" && { from: band.to }),
        padTop: 0,
        padBottom: 0,
      };
      const endpoints =
        store === moving && (was.has(node.dataset.rowId!) || coverMotion === "start") && Math.abs(next.delta) >= 0.5
          ? coverClip(coverBand, atRest, Math.max(0, next.clip ?? 0), 0)
          : undefined;
      const cover =
        endpoints && coverMotion === "jump"
          ? [endpoints[0], { ...endpoints[0], offset: 0.35 }, { ...endpoints[1], offset: 0.35 }, endpoints[1]]
          : endpoints;
      next.covered = cover ? coverClipKey(cover) : undefined;
      const frames = keyframes();
      // One clip combines the bottom reveal with the stationary row cover: separate clip
      // animations replace each other and would reopen the bottom mid-move.
      if (cover) {
        for (const sequence of frames) for (const frame of sequence) delete frame.clipPath;
        frames.push(cover);
      }
      const index = retainedIndex.get(node);
      let retainedPath: RetainedFoldPath | undefined;
      if (store === moving && index !== undefined) {
        const snapshot = node !== nodes[index];
        const record: RetainedFoldPath = {
          node,
          ...band,
          height: snapshot ? (was.get(nodes[index]!.dataset.rowId!)?.height ?? band.height) : band.height,
          mode: coverMotion,
          delay: timing.delay ?? 0,
          ms: Number(timing.duration ?? ms),
          easing: timing.easing ?? easing,
          clip: frames.find((sequence) => sequence.some((frame) => frame.clipPath !== undefined)) ?? [],
          movable: true,
          snapshot,
        };
        retainedPath = record;
        if (snapshot) retainedGroups[index]!.push(record);
        else retainedGroups[index]![0] = record;
      }
      const last = store.get(node);
      if (
        !grew &&
        last &&
        Math.abs(last.delta - next.delta) < 0.5 &&
        last.fades === next.fades &&
        last.covered === next.covered &&
        Math.abs((last.clip ?? 0) - (next.clip ?? 0)) < 0.5 &&
        Math.abs((last.hold ?? 0) - (next.hold ?? 0)) < FRAME_MS
      ) {
        keepRetainedPath(node);
        return;
      }
      for (const animation of last?.animations ?? []) {
        animation.cancel();
        fold.animations.delete(animation);
      }
      if (retainedPath) retainedPaths.set(node, retainedPath);
      restarted.add(node);
      next.animations = frames.map((sequence) => {
        // WebKit can sample replacement translations at different instants in one frame, even
        // with identical animation clocks. Add just the slide to the row's layout position.
        // A pinned line already has an inline offset that the move must replace.
        const slide =
          sequence[0]?.translate !== undefined && sequence[0].opacity === undefined && !node.style.translate;
        return play(node, sequence, slide ? { ...timing, composite: "add" } : timing);
      });
      store.set(node, next);
    };
    /// Rows that start clipped this pass: start, drawn bottom, bottom at rest.
    const covers: { top: number; bottom: number }[] = [];
    /// Where each copy starts drawn (a top in the view, as `tops`).
    const copyStarts = copies.map((copy) => startTop(copy, goneByCopy.get(copy)!.top));
    // Each kept row's start distance from its place, and the settle curve's progress at a time
    // fraction. An arriving row holds at its place until no kept row's drawn box overlaps it
    // (sampled along the move), then fades in.
    const drift = nodes.map((node, index) => {
      const before = was.get(node.dataset.rowId!);
      return before && !arrives(node, index) ? startTop(node, before.top) - tops[index]! : 0;
    });
    const progressAt = curveProgress(easing);
    // Heights come from the pass's reads (`heights`), never offsetHeight: this runs after the first
    // animation started, so each read forced a style pass (R2; cmux#48689: 46,640 in one turn end,
    // turn-end-fold-restyle.browser.test.ts).
    // Moving kept rows and the curve's 201 samples are read once per pass, not per arriving row:
    // at 6000 rows this cost ~32 ms of the turn end's long task (composer-typing.bench busy-run;
    // Leo, c-1105ee4cc6: "especially the typing-related speed ones"). Steps scan from the
    // last, so the first overlap is the answer.
    const crossers: number[] = [];
    if (progressAt) {
      for (let k = 0; k < nodes.length; k += 1) {
        if (drift[k] !== 0 && !arrives(nodes[k]!, k)) crossers.push(k);
      }
    }
    let samples: Float64Array | undefined;
    if (progressAt && crossers.length > 0) {
      samples = new Float64Array(201);
      for (let step = 0; step < 201; step += 1) samples[step] = 1 - progressAt(step / 200);
    }
    const clearFraction = (index: number) => {
      if (!progressAt) return 1;
      if (!samples) return 0;
      const top = tops[index]!;
      const bottom = top + heights[index]!;
      for (let step = samples.length - 1; step >= 0; step--) {
        const left = samples[step]!;
        for (const k of crossers) {
          if (k === index) continue;
          const drawn = tops[k]! + drift[k]! * left;
          if (Math.min(bottom, drawn + heights[k]!) - Math.max(top, drawn) > 0.5) return Math.min(1, (step + 1) / 200);
        }
      }
      return 0;
    };
    /// How far into the move this pass runs, and the latest hold of an arriving row.
    const elapsed = Math.max(0, -toMove());
    let holds = 0;
    /// `viscous`: each moving row's delay is one 120 Hz frame per row from the fold's seam, nearest
    /// first; the spread stays inside the quick step.
    const seam = line ?? tops[0] ?? 0;
    const viscousDelay = new Map<HTMLElement, number>();
    if (look === "viscous") {
      const movers: { node: HTMLElement; dist: number }[] = [];
      for (let index = 0; index < nodes.length; index += 1) {
        if (Math.abs(drift[index]!) >= 0.5) {
          movers.push({ node: nodes[index]!, dist: Math.abs(tops[index]! - seam) });
        }
      }
      movers.sort((a, b) => a.dist - b.dist);
      const step = Math.min(FRAME_MS, MOTION_MS.quick / Math.max(1, movers.length - 1));
      for (let rank = 0; rank < movers.length; rank += 1) {
        viscousDelay.set(movers[rank]!.node, rank * step);
      }
      if (movers.length > 0) {
        const maxDelay = (movers.length - 1) * step;
        if (maxDelay > holds) holds = maxDelay;
      }
    }
    /// `swap`'s snapshot places, written once every row is read (one layout per pass).
    const snapshotPlaces: [HTMLElement, number][] = [];
    nodes.forEach((node, index) => {
      const before = was.get(node.dataset.rowId!);
      // Its path for the copies under or over it (`coverClip`), plus the clip it starts under.
      const path = boxes.length ? { from: tops[index]!, to: tops[index]!, ...boxes[index]! } : undefined;
      if (path) paths.push(path);
      if (arrives(node, index)) {
        // A row first mounted in the settle snapshot has its final layout top, so it is placed there
        // at once. The kept rows above it still slide into their places, and drawn over them it
        // doubled its text (Leo, 2026-11-18: "doubled up looking bad text"; agent-pane-stream-row-
        // overlap). Carrying it with them flew it in from hundreds of pixels away. So it holds at no
        // ink until the move has landed (the move's delay, then its length), and fades in there. This
        // covers a renamed streaming reply, a reply outside the warm window, and rows that arrive with
        // the next turn.
        // The hold is read again on every pass (cmux#48689 F1): a row above measured shorter, or the
        // view scrolled, and a kept row now crosses a box it did not at the first pass. The reply then
        // goes back to no ink until that row has passed. A hold that ends before this pass (nothing
        // crosses any more) starts the fade now, and a fade already running is left to run.
        const clear = ms * clearFraction(index);
        const last = moving.get(node);
        // Nothing crosses a row playing its own entrance: that is its only fade.
        if (clear === 0 && !last && node.matches(".acpmux-row--enter, .acpmux-row--message-enter")) {
          entering = true;
          return;
        }
        const running = !grew && last?.fades && (last.hold ?? 0) <= elapsed;
        const hold = clear > elapsed ? clear : running ? (last.hold ?? 0) : elapsed;
        holds = Math.max(holds, hold);
        const from = hold > elapsed ? 0 : (starts.get(node)?.opacity ?? 0);
        const recap = node.classList.contains(`acpmux-${NEXT_STEP}`) ? recapLook : "hold";
        // Its band is its place, already laid out: hold at no ink, fade in. Out of the reader's view
        // `restart` draws it at full ink, where that fade ends.
        restart(
          node,
          moving,
          { from: tops[index]!, to: tops[index]!, height: heights[index]! },
          { delta: 0, fades: true, animations: [], hold },
          () => [recapEntrance(recap, from, heights[index]!)],
          { delay: hold, fill: "backwards", ...(recap !== "hold" && { easing: MOTION_EASE_OUT }) },
        );
        return;
      }
      if (!before) {
        // It holds at no ink while a kept row sliding into place still crosses its box, like an
        // arriving row (above): the "Worked for" after a steer lands under the steer, which slides out
        // as rows above close the fold. Fading from the move's start drew the line's ink inside the
        // steer's box (11.5 px in steer-fold-boundary-browser.test.ts; Leo, 2026-11-22,
        // ask-6cbe3d05b7: the fold swept rows up past his steer). Re-read each pass.
        const clear = ms * clearFraction(index);
        const last = moving.get(node);
        // Its own entrance suffices only when no kept row crosses it. Rows inserted between retained
        // rows take this path too and need the same clearance as tail arrivals.
        if (clear === 0 && !last && node.matches(".acpmux-row--enter, .acpmux-row--message-enter")) {
          entering = true;
          return;
        }
        const running = !grew && last?.fades && (last.hold ?? 0) <= elapsed;
        const hold = clear > elapsed ? clear : running ? (last.hold ?? 0) : 0;
        holds = Math.max(holds, hold);
        const from = hold > elapsed ? 0 : (starts.get(node)?.opacity ?? 0);
        // Its band is where it lands. Out of view it is drawn there at full ink: an unseen fade is a
        // half-state for whoever scrolls to it (the closed "Worked for" of a turn that ended above).
        restart(
          node,
          moving,
          { from: tops[index]!, to: tops[index]!, height: heights[index]! },
          { delta: 0, fades: true, animations: [], ...(hold > 0 && { hold }) },
          () => [[{ opacity: from }, { opacity: 1 }]],
          hold > 0 ? { delay: hold, fill: "backwards" } : {},
        );
        return;
      }
      const delta = startTop(node, before.top) - tops[index]!;
      // A row the tail glide clipped over the gliding row when the turn ended (117 px under lag): its
      // clip went with the glide, so its whole box drew over the live line's copy (agent-pane-
      // stream-row-overlap: 103 px over "Writing"; Leo, 2026-11-11: "esp when it's lagging, there's a
      // breif moment where ther'es overlapping text between the sent out text (from you) and the
      // subequent tool calls/thinking"). It starts clipped where it drew then and opens on the fold's
      // clock; each copy it covers goes down on the same clock (below).
      // It also never starts drawn past the top of a copy under it: the swap's render can grow it
      // (last lines revealed, 91 px) after the clip was read, leaving its newest line over the copy in
      // the first frame (agent-pane-stream-row-overlap, chromium lagging: 14 px).
      const from = startTop(node, before.top);
      const shown = starts.get(node)?.shown ?? before.shown;
      const height = heights[index]!;
      let clip = shown === undefined ? 0 : Math.max(0, from + height - shown);
      for (const copyTop of copyStarts) if (copyTop > from) clip = Math.max(clip, from + height - copyTop);
      // A row the swap's render grew (last lines shown in the commit ending its stream:
      // revealedMarkdownModel.ts) starts as tall as it drew and opens to full height on the fold's
      // clock. Grown at once, the lines showed their own motion before the fold, a second motion
      // (cmux#50299). Read as the capture read it (a box, not rounded offsetHeight), so an ungrown row
      // clips nothing.
      if (!starts.has(node) && !before.replacesHeader && before.height !== undefined)
        clip = Math.max(clip, preciseHeights.get(node)! - before.height);
      // An offscreen start skips the move below and draws the row at rest, so its ghost cover must
      // use that place too: the captured path may be wholly above the view while the row now covers a
      // visible copy (CMUX-896, reply-settle-frames F5). An existing move's path is kept.
      if (path && (moving.has(node) || startsInView(node, from, height)))
        Object.assign(path, { from, clip: clip >= 0.5 ? clip : undefined });
      // Work stays below the header as it moves into the closed turn's place. Both share this clock,
      // so ordered start and end keep every frame ordered.
      if (clip >= 0.5 || node.classList.contains(`acpmux-${WORKED}`))
        covers.push({ top: from, bottom: tops[index]! + height });
      // Whole-box above everything the swap changed while the fold carries it up: played, not
      // declared (`risen`), so the judge reads it as a shift. A row that came down with the folding
      // work, or one inside the turn, is the fold's own motion and stays declared.
      if (Number.isFinite(changedTop) && from + height <= changedTop + 0.5 && delta > 0.5) risen.add(node);
      else risen.delete(node);
      if (Math.abs(delta) < 0.5 && clip < 0.5 && !moving.has(node)) return;
      /// The move's band for `restart`'s gate: start box, landing box, and the sweep between. The
      /// row's box stays in `covers` and `path` whether it animates or not, so clips use the same boxes
      /// as today; the rule is which rows animate, never which exist.
      const band = { from, to: tops[index]!, height };
      // `dissolve`: the row holds where it was while its ink goes, then returns at its place. Its two
      // halves are timed in the keyframes, so the animation runs linear.
      const subagent = isSubagentNode(node) ? subagentLook : "slide";
      const snapshot = snapshots.get(node.dataset.rowId!);
      // `swap`: the subagent block is drawn at its landing at once, fading in over the move while its
      // snapshot, held where it was drawn, fades out.
      if (subagent === "swap" && snapshot && Math.abs(delta) >= 0.5 && clip < 0.5) {
        // Where the slide starts the row (`from`): its drawn top, carried with rows mounted above since.
        snapshotPlaces.push([snapshot, from - snapshotTopByNode.get(snapshot)!]);
        restart(
          node,
          moving,
          band,
          { delta, fades: true, animations: [] },
          () => [[{ opacity: 0 }, { opacity: 1 }]],
          { easing: MOTION_EASE_OUT },
          "end",
        );
        // The snapshot is drawn and fades where the row started, so the move's band is its band too.
        restart(
          snapshot,
          moving,
          band,
          { delta, fades: true, animations: [] },
          () => [[{ opacity: 1 }, { opacity: 0 }]],
          { easing: EASE_IN, fill: "both" },
          "start",
        );
        return;
      }
      if ((look === "dissolve" || subagent === "dip") && Math.abs(delta) >= 0.5 && clip < 0.5) {
        restart(
          node,
          moving,
          band,
          { delta, fades: false, animations: [], clip },
          () => [
            [
              { translate: `0 ${delta}px`, opacity: 1, easing: EXIT_EASING },
              { offset: 0.35, translate: `0 ${delta}px`, opacity: 0 },
              { offset: 0.35, translate: "0 0", opacity: 0, easing },
              { translate: "0 0", opacity: 1 },
            ],
          ],
          { easing: "linear" },
          "jump",
        );
        return;
      }
      const lag = viscousDelay.get(node) ?? 0;
      // A held reply may still be fading after the slide landed. Replaying the slide with
      // a negative delay longer than its duration can show an earlier position in WebKit
      // when it samples just before the assigned start. Leave the row at its layout top.
      if (elapsed >= lag + ms) return;
      restart(
        node,
        moving,
        band,
        { delta, fades: false, animations: [], clip, ...(lag > 0 && { hold: lag }) },
        () => [
          [{ translate: `0 ${delta}px` }, { translate: "0 0" }],
          // The clip as read, not rounded up: a whole pixel more hid part of a line the reader had seen,
          // up to 1 px on the fold's first frame (fade seed 74 on cmux#50751).
          ...(clip >= 0.5 ? [[{ clipPath: clipBottom(clip) }, { clipPath: clipBottom(0) }]] : []),
        ],
        lag > 0 ? { delay: lag, fill: "backwards" } : {},
      );
    });
    for (const node of retainedPaths.keys()) if (!retainedIndex.has(node)) retainedPaths.delete(node);
    const clearance = retainedFoldCover(retainedGroups);
    for (const [node, prior] of retainedCovers) {
      if (clearance.has(node)) continue;
      prior.animation.cancel();
      fold.animations.delete(prior.animation);
      retainedCovers.delete(node);
    }
    for (const [node, cover] of clearance) {
      const prior = retainedCovers.get(node);
      if (
        !grew &&
        !restarted.has(node) &&
        prior !== undefined &&
        prior.animation.playState !== "idle" &&
        sameFoldCover(prior.cover, cover)
      )
        continue;
      if (prior) {
        prior.animation.cancel();
        fold.animations.delete(prior.animation);
      }
      const animation = play(node, cover.frames, {
        duration: cover.duration,
        easing: cover.easing ?? "linear",
        delay: cover.delay ?? 0,
        fill: "backwards",
      });
      retainedCovers.set(node, { cover, animation });
    }
    for (const [snapshot, offset] of snapshotPlaces) snapshot.style.translate = `0 ${offset}px`;
    const placedById = new Map<string, { node: HTMLElement; index: number }>();
    for (let i = 0; i < nodes.length; i += 1) {
      const node = nodes[i]!;
      placedById.set(node.dataset.rowId!, { node, index: i });
    }
    // A snapshot whose row did not move (or is not drawn) pictures nothing that changes: drop it.
    for (const [id, snapshot] of snapshots) {
      const row = placedById.get(id)?.node;
      if (row && moving.has(row)) continue;
      for (const animation of moving.get(snapshot)?.animations ?? []) {
        animation.cancel();
        fold.animations.delete(animation);
      }
      moving.delete(snapshot);
      snapshot.remove();
      fold.copies.delete(snapshot);
      snapshots.delete(id);
    }
    if (Math.abs(holds - tail) >= 1) {
      tail = holds;
      if (fold.timer !== undefined) arm();
    }
    type Boundary = { row: Drawn; node: HTMLElement; index: number };
    const boundaries = new Map<HTMLElement, { above?: Boundary; below?: Boundary }>();
    for (const step of [1, -1]) {
      let boundary: Boundary | undefined;
      for (let at = step === 1 ? 0 : capture.rows.length - 1; at >= 0 && at < capture.rows.length; at += step) {
        const row = capture.rows[at]!;
        if (row.copy) {
          const pair = boundaries.get(row.copy) ?? {};
          if (step === 1) pair.above = boundary;
          else pair.below = boundary;
          boundaries.set(row.copy, pair);
        } else {
          const placed = placedById.get(row.id);
          if (placed) boundary = { row, ...placed };
        }
      }
    }
    copies.forEach((copy, order) => {
      const from = copyStarts[order]!;
      const at = from - copyTops[order]!;
      let end = (look === "tuck" || look === "cascade") && line !== undefined ? line - copyTops[order]! : at;
      // `sheet`, `water`: the copy moves with the row under it (else the one over it), so the work
      // and answer travel as one surface and closing rows crop it.
      if (ridesSheet(look)) {
        const { above: over, below: under } = boundaries.get(copy) ?? {};
        const rider = under ?? over;
        if (rider) end = at + tops[rider.index]! - startTop(rider.node, rider.row.top);
      }
      // Under a clipped row (above): it ends no higher than that row's bottom at rest. With the clip
      // opening on the same clock and both moves linear in fold progress, holding at the first and
      // last frame means holding on every frame between.
      for (const cover of covers) if (cover.top < from) end = Math.max(end, cover.bottom - copyTops[order]!);
      // The work fades only between the surviving rows that surrounded it. They can move over its
      // former place, so crop the copy on their shared clock rather than draw its text through the
      // header or final answer.
      const { above, below } = boundaries.get(copy) ?? {};
      const height = copyHeights[order]!;
      const topFrom = above
        ? Math.max(0, startTop(above.node, above.row.top) + (above.row.height ?? heights[above.index]!) - from)
        : 0;
      const topTo = above ? Math.max(0, tops[above.index]! + heights[above.index]! - (copyTops[order]! + end)) : 0;
      const bottomFrom = Math.max(
        goneByCopy.get(copy)!.clip ?? 0,
        below ? from + height - startTop(below.node, below.row.top) : 0,
      );
      const bottomTo = below ? Math.max(0, copyTops[order]! + end + height - tops[below.index]!) : 0;
      const hasCrop = topFrom >= 0.5 || topTo >= 0.5 || bottomFrom >= 0.5 || bottomTo >= 0.5;
      const cropFrom = hasCrop ? `inset(${topFrom}px -4096px ${Math.max(0, bottomFrom)}px -4096px)` : undefined;
      const cropTo = hasCrop ? `inset(${topTo}px -4096px ${bottomTo}px -4096px)` : undefined;
      const crop = hasCrop ? `${cropFrom}|${cropTo}` : undefined;
      const box = boxes[nodes.length + order]!;
      const cover = coverClip({ from, to: copyTops[order]! + end, ...box }, paths, clippedBottomOf(copy));
      const covered = cover ? coverClipKey(cover) : undefined;
      // A copy drawn outside the view where its animation would start takes its final state at once: no ink,
      // no exit fade and no move. The row it pictures is gone from the new frame, so there is no other
      // place it could be drawn -- but neither place is in the view, and the "drawn in at least one
      // place" rule is about what the reader sees, so nothing of his is dropped.
      // The element stays in the thread, at no ink, rather than being removed: it is still in
      // `copyStarts`, `boundaries` and `covers`, so every row and copy that IS in view is clipped
      // against exactly the box set it reads today. Removing it would change a visible row's clip on
      // the next pass, which is the edge's-run problem in another shape.
      // A copy already moving is gated the same way, and for the same reason `restart` gates a row that
      // is: the test comes before the cancel below, so what is running is left to run out. Its exit
      // ends at no ink and its move at its landing place, which is the final state this branch writes
      // anyway, so a copy carried out of the view finishes there quietly instead of starting again.
      // Latched, unlike a row: a row out of sight is drawn where it belongs, so a later pass may still
      // animate what is left of its path, but a copy's final state is gone -- a reader who scrolls to
      // its place must find the swap there, not a row the turn took away fading in from full ink.
      /// `from` is remembered (`startTop`), so a scroll since the capture leaves it stale; `drawnTop`
      /// is where this copy is drawn in this pass. Either box outside the view is a start the reader
      /// cannot see (`restart` says it at length).
      const copyDrawn = drawnTop.get(copy);
      const copySeen = (copyDrawn === undefined || bandSeen(copyDrawn, height)) && startSeen(from, height);
      if (unseen.has(copy) || !copySeen) {
        unseen.add(copy);
        copy.style.opacity = "0";
        return;
      }
      const last = copyMoves.get(copy);
      if (
        !grew &&
        last &&
        Math.abs(last.delta - at) < 0.5 &&
        Math.abs((last.end ?? at) - end) < 0.5 &&
        last.covered === covered &&
        last.crop === crop
      )
        return;
      for (const animation of last?.animations ?? []) {
        animation.cancel();
        fold.animations.delete(animation);
      }
      // Held at its start until the move, so a faded copy never shows full again.
      // `cascade`: first row first, each a step after the one over it, within the move's first half.
      const foldDelay = look === "cascade" ? (ms * 0.5 * order) / Math.max(1, copies.length) : 0;
      const timing: KeyframeAnimationOptions = { fill: "both", ...(foldDelay > 0 && { delay: foldDelay }) };
      // The last row first, each a step after the one under it, inside the exit lead.
      const step = look === "stagger" ? exitMs / Math.max(2, copies.length * 2) : 0;
      // The copy's text is gone when the exit lead ends, before it or anything over it moves. Faded
      // on the move's clock (60%, #41078), its faint text still travelled while rows slid over its
      // place (agent-pane-stream-row-overlap: 5.5 px under the reply at 94%).
      const faded = exit(copy, exitFrom + foldDelay + (copies.length - 1 - order) * step);
      const motion = play(
        copy,
        [
          { translate: `0 ${at}px`, ...(crop && { clipPath: cropFrom }) },
          { translate: `0 ${end}px`, ...(crop && { clipPath: cropTo }) },
        ],
        timing,
      );
      // The clip on the rows' own clock (a stagger's delay is the copy's fade alone), held at its end.
      const clipped = cover ? play(copy, cover, { fill: "both" }) : undefined;
      copyMoves.set(copy, {
        delta: at,
        fades: true,
        animations: clipped ? [faded, motion, clipped] : [faded, motion],
        end,
        covered,
        crop,
      });
    });
    /// `morph`: one card from the line over the folded rows to the row under them. It fades in as
    /// the copies go, shrinks on the rows' clock to the gap they close, and fades as it lands, so the
    /// band is never blank. Drawn under every row (first in the thread).
    const playCard = () => {
      const first = gone[0]?.copy;
      const above = first ? boundaries.get(first)?.above : undefined;
      // The lowest row that stays with folded rows over it: the live line, the turn's last row, has none.
      let below: Boundary | undefined;
      for (let i = gone.length - 1; i >= 0; i -= 1) {
        const candidate = boundaries.get(gone[i]!.copy!)?.below;
        if (candidate !== undefined) {
          below = candidate;
          break;
        }
      }
      if (!first || !below || nodes.length === 0) return;
      const parentTop = tops[0]! - nodes[0]!.offsetTop - inlineTranslateY(nodes[0]!);
      // The line over the work was out of the window at turn end (long turn, read at its bottom): the
      // card starts at the first folded row's top and lands under the folded line.
      const header = nodes.findIndex((node) => node.classList.contains(`acpmux-${WORKED}`));
      const fromTop = above
        ? startTop(above.node, above.row.top) + (above.row.height ?? above.node.offsetHeight)
        : startTop(first, gone[0]!.top);
      const toTop = above
        ? tops[above.index]! + above.node.offsetHeight
        : header >= 0
          ? tops[header]! + nodes[header]!.offsetHeight
          : tops[below.index]!;
      const fromBottom = startTop(below.node, below.row.top);
      const toBottom = tops[below.index]!;
      const top = Math.min(fromTop, toTop);
      const bottom = Math.max(fromBottom, toBottom);
      if (!(bottom - top > 1)) return;
      const key = `${Math.round(fromTop)} ${Math.round(toTop)} ${Math.round(fromBottom)} ${Math.round(toBottom)}`;
      if (card && card.key === key && !grew) return;
      if (!card) {
        const element = thread.ownerDocument.createElement("div");
        element.className = TURN_END_CARD;
        element.setAttribute("aria-hidden", "true");
        const fill = thread.ownerDocument.createElement("div");
        element.append(fill);
        placeCopy(thread, element, thread.firstElementChild);
        fold.copies.add(element);
        card = { element, key, animations: [] };
        const comesIn = fill.animate([{ opacity: 0 }, { opacity: 1 }], {
          duration: Math.max(1, lead || exitMs),
          easing: EXIT_EASING,
          fill: "both",
        });
        track(comesIn);
      }
      for (const animation of card.animations) {
        animation.cancel();
        fold.animations.delete(animation);
      }
      card.key = key;
      Object.assign(card.element.style, { top: `${top - parentTop}px`, height: `${bottom - top}px` });
      const inset = (from: number, to: number) => `inset(${from - top}px 0 ${bottom - to}px 0 round 10px)`;
      card.animations = [
        play(
          card.element,
          [
            { clipPath: inset(fromTop, fromBottom), opacity: 1 },
            { offset: 0.6, opacity: 1 },
            { clipPath: inset(toTop, toBottom), opacity: 0 },
          ],
          { fill: "both" },
        ),
      ];
    };
    if (look === "morph") playCard();
    nodes.forEach((node, index) => laid.set(node, tops[index]!));
    copies.forEach((copy, order) => laid.set(copy, copyTops[order]!));
  };
  pass();
  if (fold.animations.size === 0 && !entering) {
    settleTurnEnd(thread, fold);
    return undefined;
  }
  thread.setAttribute(TURN_END_ATTR, look);
  // When rows are placed again (mount, leave, offset change) or the view's offset moves (bottom
  // pinned), the next pass reads at once: deferring to the next frame left a row placed after that
  // frame's callbacks one frame off its path (agent-pane-stream-jitter, WebKit, queued prompt sent
  // as the turn ends: reply drawn 35 px back up). Mutations batch once per microtask and scroll
  // once per frame; `sameFramePasses` counts passes still sharing a frame.
  let lastFrame: number | null | undefined;
  const passAgain = () => {
    const frame = typeof timeline?.currentTime === "number" ? timeline.currentTime : null;
    if (frame !== null && frame === lastFrame) turnEndFoldPerf.sameFramePasses += 1;
    lastFrame = frame;
    pass();
  };
  // Watches the thread's children (mount/leave) and each row's `style` and `aria-posinset`
  // (offset), never row subtrees: deep writes (roll-out width, reply text) don't wake it
  // (chat-render-pipeline R9). Rows mounting during the fold are watched from mount. Stops with the fold.
  const watched = new WeakSet<Element>();
  const watchRows = (observer: MutationObserver) => {
    for (const row of mounted(thread)) {
      if (watched.has(row)) continue;
      watched.add(row);
      observer.observe(row, { attributes: true, attributeFilter: ["style", "aria-posinset"] });
    }
  };
  const observer = View?.MutationObserver
    ? new View.MutationObserver((records, self) => {
        turnEndFoldPerf.mutationEvents += 1;
        const placed = (record: MutationRecord) =>
          record.type === "childList"
            ? record.target === thread
            : record.target.parentNode === thread && (record.target as Element).hasAttribute("data-row-id");
        if (records.some((record) => record.type === "childList")) watchRows(self);
        if (records.some(placed)) passAgain();
      })
    : undefined;
  if (observer) {
    observer.observe(thread, { childList: true });
    watchRows(observer);
  }
  const onScroll = () => {
    turnEndFoldPerf.scrollEvents += 1;
    passAgain();
  };
  scroller?.addEventListener("scroll", onScroll, { passive: true });
  const unscroll = endOnReaderScroll(thread, scroller, fold);
  const unhide = endOnHidden(thread, fold);
  fold.stop = () => {
    if (firstFrame !== undefined) View?.cancelAnimationFrame(firstFrame);
    observer?.disconnect();
    scroller?.removeEventListener("scroll", onScroll);
    unscroll();
    unhide();
  };
  // A hidden page suspends animations: nothing of the fold outlasts its length.
  arm(lead);
  return fold;
}
