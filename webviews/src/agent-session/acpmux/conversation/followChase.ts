// The followed transcript's motion on a send and while a reply streams (Leo, 2026-11-07: "When it
// comes to sending messages, I feel like the jump, the jolt is a bit too jarring ... the way the
// messages actually stream through, like, that can be made a lot smoother ... what is satisfying at
// 120 hertz? That's what we want to aim at.").
//
// The scroll offset still lands at the latest row in the pass that moved it, before paint
// (VirtualTranscript's follow, "IMMEDIATELY ... at the bottom", Leo 2026-10-21); only what the reader
// sees moves smoothly. Each pass measures how far the visible rows moved on screen (VirtualTranscript
// `chaseFollow`), whatever moved them: new line, sent row, composer shrinking, block landing. The
// thread is drawn back by that (`translate`, so layout, scroll offset and scrollbar stay exact) and
// the drawn offset chases home on display frames. All moves in a pass are one displacement of one
// chase, and a move during a chase continues from the drawn position and speed: no restart per chunk.
//
// The chase (`spring` arm and default `blocks` arm of followMotion.experiment.ts) is a critically
// damped spring over the motion scale's standard step (no overshoot), at most CHASE_MAX_SPEED px/s
// (under 4 px a 120 Hz frame) while trailing by under a line, faster past that. The trail is bounded to
// CHASE_MAX_TRAIL_LINES: a block landing past it catches up within BURST_S (six 120 Hz frames), never
// in one jump, and no frame moves more than CHASE_MAX_FRAME_LINES. In the `blocks` arm content may
// pass under the glass composer while settling, held only by that bound (cmux#37614); the `spring`
// arm keeps new text at most a line under the bottom stack (VirtualTranscript CHASE_UNDER_STACK_PX)
// and moves the rest at once, as followGlide.ts did. A send's rows rise out from behind the composer
// in every arm (`below` unbounded).
//
// Stop: the frame loop runs only while the thread is drawn away from layout and ends at rest (within
// REST_PX and REST_SPEED); `stop` ends it at once (Jump to latest, chat switch, resize, a fold that
// animates the thread, unmount); `hold` ends it where drawn (reader input). With Reduce Motion, the
// host's motion switch off (`data-agent-motion`/`data-cmux-motion`) or a zero move token, `shift`
// moves nothing and the view steps at once.
import { MOTION_MS, MOTION_SEND_CURVE, MOTION_SEND_MS } from "../../../motion/scale.generated";
import { motionMode } from "../../../ui/motion/motionMode";
import { isPageHidden } from "../../../ui/visibleInterval";
import { motionToken } from "../../../ui/motion/motionTokens";
import { currentChatMetrics } from "../chatDisplay";
import { bezierAt, parseBezier } from "../../../ui/cubicBezier";
import { MAX_FRAME_STEP_MS } from "../threadMinimap/scrollMotion";
import { cssTimeMs } from "./fold";
import { FOLLOW_GLIDE_OFF } from "./followGlide";
import type { FollowMotionArm } from "./followMotion.experiment";
import { drawPinned } from "./pinnedLiveLine";

/// The spring's response: the standard motion step (180 ms), damping 1 (critical), like the native
/// `move` spring (motion.md, 150 ms).
const RESPONSE_S = MOTION_MS.standard / 1000;
/// The most the chase moves rows per second near home: 3.75 px a 120 Hz frame, within CATCH_UP_LINES.
export const CHASE_MAX_SPEED = 450;
/// The most the view trails the newest line, in chat lines (chatDisplay's line height). What lands
/// past it is brought back within BURST_S, never in one jump: the chase moves at least the excess over
/// BURST_S a second until back inside, and on to a line (CATCH_UP_LINES) so the next block has room.
export const CHASE_MAX_TRAIL_LINES = 2;
/// How soon (s) the trail is back within bound after a block lands past it: six 120 Hz frames.
export const BURST_S = 0.05;
/// The most any frame moves the rows, in chat lines per 120 Hz frame.
export const CHASE_MAX_FRAME_LINES = 1;
/// How much of a reply's growth (not a send's rise) the `blocks` arm draws back, in lines. Past it,
/// the landing frame moves the rest at once, up to CHASE_LAND_LINES plus the chase's step; the chase
/// takes the remainder. Holding a whole block pushed the live line down then up again: the
/// streaming-text gallery's live line travelled 2110 px where base's travelled 1393 px.
export const CHASE_HOLD_LINES = 1;
/// A row that arrived above the live line (finished call, thought, steer) holds all its move back.
/// Moving CHASE_LAND_LINES at once moved seen rows 18-21 px in one frame (turn-transition-jumps.test.ts).
/// The chase brings it home on the arrival step (`arrivalStep`): one timed curve ending on its last
/// frame, not the spring, whose tail crept then snapped 228 ms after a call finished (Leo, 2026-11-09:
/// "there's some sort of "settling" and like ok maybe but the animations end to end need to just
/// resolve faster"; row-arrival-settle.test.ts). Rows under it glide on the same step (tailGlide.ts)
/// and the new row fades in on it (`--agent-motion-arrive`), so all motion starts and rests together.
export const CHASE_ARRIVAL_HOLD_LINES = Number.POSITIVE_INFINITY;
/// In the earlier looks (spring brings an arrival home), how soon (s) the trail is back within bound
/// after an arrived row: 18 120 Hz frames, so a steer and its call (115 px) move under a third of a
/// line a frame. A reply's own growth keeps BURST_S.
export const ARRIVAL_BURST_S = 0.075;
/// The most an arrival's step moves rows in one 120 Hz frame, in lines: under the two thirds
/// turn-transition-jumps.test.ts holds every transition to.
export const ARRIVAL_FRAME_LINES = 0.6;
/// The arrival curve: a sine ease-out, whose first frame moves π/2 times the step's mean (quadratic
/// moves twice, needing a longer step for the same frame).
export const ARRIVAL_EASE = "cubic-bezier(0.39, 0.575, 0.565, 1)";
const arrivalEase = (progress: number) => Math.sin((progress * Math.PI) / 2);
/// The arrival step for a move of `px` (ms): the quick step (80 ms), longer only when a move past
/// ~70 px needs it to keep frames under ARRIVAL_FRAME_LINES (115 px: 110 ms), at the host's speed
/// `scale` (`--agent-motion-move`; 0 with motion off). `floor`: the shortest step (mid-step moves keep
/// that step's end, so the floor is the time left).
export function arrivalStepMs(px: number, scale = 1, floor = MOTION_MS.quick * scale): number {
  const frames = ((Math.PI / 2) * Math.abs(px)) / (ARRIVAL_FRAME_LINES * currentChatMetrics().lineHeight);
  return Math.max(floor, (frames * 1000) / 120);
}
/// A send's rise (Leo, 2026-11-11: "the animation is just way too slow ... when the rest of
/// the transcript moves up and your message comes in ... It's not fast enough and it's not
/// together enough"). The thread rises on the send motion (`--agent-motion-send`, 180 ms, on
/// MOTION_SEND_CURVE), the clock the bubble and thinking row enter on (conversation.css SEND-ENTRANCE),
/// so both rest in the same frame. The old spring crept home: a 60 px send rested 78 ms after its
/// bubble and trailed it by up to 27 px (44 px for 180 px). No frame moves more than a line, and a
/// move during the rise (thinking row, composer room) joins the same step and keeps its end.
const sendEase = (progress: number) => bezierAt(MOTION_SEND_CURVE, progress);
/// The most a landing frame moves (at once plus the chase's step), in lines: under the 0.85 line
/// that 95% of the stream's frames keep to (send-stream-motion.test.ts).
export const CHASE_LAND_LINES = 0.8;
/// How far behind layout the thread may be drawn, in viewports; only a move past it (a whole screen
/// landing) moves at once.
const CHASE_MAX_LAG = 0.75;
/// Past this many lines behind, the chase speeds up by the excess over CATCH_UP_S (at the bound,
/// 600 px/s: 5 px a 120 Hz frame).
const CATCH_UP_LINES = 1;
const CATCH_UP_S = 0.15;
/// At rest: drawn within this of layout and moving slower than REST_SPEED px/s.
const REST_PX = 0.25;
/// The most of a send pop's rise one 60 Hz frame moves (SEND-RISE): its curve nominally moves ~14%
/// in the first frame, so a late frame stays near that.
const RISE_FRAME_SHARE = 0.12;
const REST_SPEED = 4;
/// A frame gap longer than this (hidden page, long task) integrates as this long, like the shared
/// scroll clock's paced rides (scrollMotion.ts).
const MAX_STEP_S = MAX_FRAME_STEP_MS / 1000;
/// A frame requested this long ago (ms) and still not run means the page draws no frames (a
/// switched-away workspace parks its view yet reads visible). What lands meanwhile moves at once, so
/// the first frame back shows rows at rest (Leo, 2026-11-11: "austin was navigating between
/// workspaces ... a sliver of space at the bottom"; agent-pane-reveal-in-place.shared.ts). A busy page
/// runs a frame well within it.
const FRAMELESS_MS = 150;
/// The fixed-duration arm's step: the standard step, eased out (MOTION_EASE_OUT's start slope).
const CHUNK_S = MOTION_MS.standard / 1000;

/// The `steady` arm (Leo, 2026-11-22: "it's just not great design to have the jolts ... it's not
/// smooth"): the view drifts at the stream's own pace instead of chasing each chunk. The smoothed rate
/// rows moved (px/s, over STEADY_RATE_S) sets the speed, and a reserve of STEADY_RESERVE_S of newest
/// text waits drawn under the reply's foot so the drift never runs dry between chunks. Speed changes at
/// most STEADY_ACCEL px/s², so a tool row or burst bends the drift; past the trail bound it speeds up
/// by the excess over STEADY_CATCH_S, at once. When the stream stops the reserve drains at no less
/// than STEADY_MIN_SPEED and rests.
export const STEADY_RATE_S = 0.4;
export const STEADY_RESERVE_S = 0.1;
export const STEADY_LAG_S = 0.25;
export const STEADY_ACCEL = 4000;
export const STEADY_MIN_SPEED = 60;
export const STEADY_CATCH_S = 0.12;

export type SteadyState = {
  /// How far the thread is drawn from its layout (px; positive: down).
  x: number;
  /// The drift's speed toward home (px/s, never negative).
  speed: number;
  /// The smoothed rate the rows moved in (px/s).
  rate: number;
};

/// One `steady` frame: `inflow` px moved into the trail since the last frame (what `shift` drew back),
/// `dt` s since it, `trail` the trail bound (px), `cap` the most this frame may move (px: a line per
/// 120 Hz slot, less other motion), `landing` the turn ended (reserve drains over STEADY_LAG_S at most).
/// Pure: the unit test drives it frame by frame.
export function steadyStep(
  state: SteadyState,
  inflow: number,
  dt: number,
  { trail, cap, landing = false }: { trail: number; cap: number; landing?: boolean },
): SteadyState {
  const alpha = dt > 0 ? 1 - Math.exp(-dt / STEADY_RATE_S) : 0;
  const rate = Math.max(0, state.rate + (inflow / Math.max(dt, 1e-3) - state.rate) * alpha);
  const away = Math.abs(state.x);
  if (away < REST_PX && state.speed < REST_SPEED * 4) return { x: 0, speed: 0, rate };
  const reserve = landing ? 0 : rate * STEADY_RESERVE_S;
  let want = Math.max(0, rate + (away - reserve) / STEADY_LAG_S);
  if (away > trail) want += (away - trail) / STEADY_CATCH_S;
  want = Math.max(want, STEADY_MIN_SPEED);
  // Past the trail bound speed rises to what catches up at once: held to STEADY_ACCEL, a fast stream
  // filled the room under the composer and overflowed 38 px in one 120 Hz frame
  // (send-stream-motion.test.ts). The per-frame cap still bounds each move.
  const accel = STEADY_ACCEL * dt;
  const rise = away > trail ? Number.POSITIVE_INFINITY : accel;
  const speed = Math.max(0, state.speed + Math.max(-accel, Math.min(rise, want - state.speed)));
  const move = Math.min(away, speed * dt, Math.max(0, cap));
  const left = away - move;
  const x = left < 1e-6 ? 0 : Math.sign(state.x) * left;
  return { x, speed: x === 0 ? 0 : speed, rate };
}

export type FollowChase = {
  readonly arm: FollowMotionArm;
  /// The seen rows moved `moved` px on screen this pass (negative: up). The thread is drawn back by
  /// that and chases home, drawn down at most `below` px (room under the last row plus a line,
  /// VirtualTranscript); the rest moves at once. `held` keeps to `below` in every arm (Jump to latest
  /// just landed). False when it moved at once. `arrived`: a row came, not reply growth, and holds back
  /// up to CHASE_ARRIVAL_HOLD_LINES. `sent`: a send's own rows; rises on `sendEase`.
  shift(
    thread: HTMLElement | null,
    moved: number,
    below?: number,
    held?: boolean,
    arrived?: boolean,
    sent?: boolean,
  ): boolean;
  /// What may lie under the bottom stack is now `below` px: a chase drawn further down rests there.
  fit(below: number): void;
  /// Px the thread is drawn from layout (positive: down), 0 at rest.
  outstanding(): number;
  /// Ends the chase where the rows lay out.
  stop(): void;
  /// The reader took the view: the chase stops where drawn, so only the reader's scroll moves (a parked
  /// view holds still, streaming-parked-still.test.ts) until `resume` or `stop`. `following`, if given,
  /// is asked once next frame: input that left the view followed (a wheel or key at the bottom, which
  /// scrolls nothing and brings no layout pass) goes on home.
  hold(following?: () => boolean): void;
  /// Followed again: a held chase goes on home from where it is drawn.
  resume(): void;
  /// The reader took the view while another thread motion (composer growth's rise, VirtualTranscript
  /// `rowsMove`) still drew it `px` from layout: that motion ends and the chase draws the thread there,
  /// so it holds where painted (with `hold`) and goes home if followed again (`resume`), in every arm:
  /// on the spring in `eased` and chasing arms, in one frame in `instant`.
  carry(thread: HTMLElement, px: number): void;
  /// A held chase hands `px` of what it draws to the scroll offset (VirtualTranscript's quiet fold): the
  /// thread is drawn `px` nearer its layout, at once, with no frame loop. False, no change, while its frame loop runs.
  release(px: number): boolean;
  /// The turn ended: lands at once if that frame plus what it already moved stays within CHASE_LAND_LINES;
  /// else within BURST_S at no more than a line a frame (a whole-trail snap moved rows 26-40 px in a frame).
  land(): void;
  /// Other motion on Web Animations that moves the same rows (the turn's end fold, turnEndFold.ts): each
  /// frame reads how far it moves them on the same clock and moves at most what is left of
  /// ARRIVAL_FRAME_LINES (`alongsideMove`). Kept until replaced; ended animations move nothing.
  alongside(animations: ReadonlySet<Animation> | undefined): void;
  /// `rested` runs each time the chase comes to rest from a move (home, or `stop`), never while held: the
  /// transcript places its mounted rows then (VirtualTranscript.tsx `settleMotion`). May run inside a
  /// commit, so it must not render.
  onRest(rested: (() => void) | undefined): void;
};

/// The send motion's length (ms, `--agent-motion-send`), at the host's `scale` when it sets none.
export function sendMotionMs(node: HTMLElement): number {
  return sendMsOf(node, 1);
}

function sendMsOf(node: HTMLElement, scale: number): number {
  const token = cssTimeMs(motionToken(node, "--agent-motion-send"));
  return token ?? MOTION_SEND_MS * scale;
}

/// SEND-RISE (composerStates.css). Leo, 2026-11-22, after the send pop: "the chat transcript above
/// doesn't quite smoothly account for things." The pop plays the bubble on its own 450 ms curve while
/// the rows above jumped up by its room in one frame. With the pop on, the thread rises on the pop's
/// clock and curve (`--agent-motion-send-rise`, `--agent-ease-send-rise`), so everything moves as one.
/// Off (the default), the rise uses the send step's clock (0: all lands at once).
export function sendRiseMs(node: HTMLElement): number {
  return cssTimeMs(motionToken(node, "--agent-motion-send-rise")) ?? sendMsOf(node, 1);
}

/// The pop's own rise (`--agent-motion-send-rise`, set only by the send pop): 0 when the pop is off,
/// even with a page send clock. Pop-only paths read this so pop off changes nothing (review of #55252,
/// F1: SEND-SLIM's `data-send-entrance` clock).
export function popRiseMs(node: HTMLElement): number {
  return cssTimeMs(motionToken(node, "--agent-motion-send-rise")) ?? 0;
}

function sendRiseMsOf(node: HTMLElement, scale: number): number {
  return cssTimeMs(motionToken(node, "--agent-motion-send-rise")) ?? sendMsOf(node, scale);
}

/// The rise's curve (`--agent-ease-send-rise`), else the send motion's own.
function sendRiseEase(node: HTMLElement): (progress: number) => number {
  const raw = motionToken(node, "--agent-ease-send-rise");
  const curve = raw ? parseBezier(raw) : undefined;
  return curve ? (progress) => bezierAt(curve, progress) : sendEase;
}

/// What `alongsideMove` reads once per animation: its keyframes' `translate` y span (px) and easing.
type Slide = { span: number; ease: (progress: number) => number };
const slides = new WeakMap<Animation, Slide | null>();
const NAMED_EASES: Record<string, readonly [number, number, number, number]> = {
  ease: [0.25, 0.1, 0.25, 1],
  "ease-in": [0.42, 0, 1, 1],
  "ease-out": [0, 0, 0.58, 1],
  "ease-in-out": [0.42, 0, 0.58, 1],
};
const LINEAR_EASE = (p: number) => p;
const STEP_EASE = (p: number) => (p > 0 ? 1 : 0);

function parseTranslateY(value: string): number {
  if (value === "none") return 0;
  const trimmed = value.trim();
  const len = trimmed.length;
  let i = 0;
  while (i < len && trimmed.charCodeAt(i) > 32) i += 1;
  while (i < len && trimmed.charCodeAt(i) <= 32) i += 1;
  if (i >= len) return 0;
  return Number.parseFloat(trimmed.slice(i));
}

function slideOf(animation: Animation): Slide | null {
  const known = slides.get(animation);
  if (known !== undefined) return known;
  const effect = animation.effect as KeyframeEffect | null;
  const frames = effect?.getKeyframes?.();
  let count = 0;
  let minY = Infinity;
  let maxY = -Infinity;
  if (frames) {
    for (let i = 0; i < frames.length; i += 1) {
      const raw = frames[i]!.translate;
      if (typeof raw !== "string") continue;
      const y = parseTranslateY(raw);
      if (!Number.isFinite(y)) continue;
      count += 1;
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
    }
  }
  let slide: Slide | null = null;
  if (count > 1) {
    const easing = (effect?.getTiming().easing ?? "linear").trim();
    const curve = parseBezier(easing) ?? NAMED_EASES[easing];
    slide = {
      span: maxY - minY,
      // A curve this cannot read (steps()) may move its whole span in any frame.
      ease: easing === "linear" ? LINEAR_EASE : curve ? (p) => bezierAt(curve, p) : STEP_EASE,
    };
  }
  slides.set(animation, slide);
  return slide;
}

/// How far `animations` move a row in the display frame at `now` (the document timeline's time), from
/// the frame `dt` s earlier: the most any one moves, from its own timing and easing, with no style or
/// layout read. One awaiting its start time counts its first `dt`. O(animations).
export function alongsideMove(animations: Iterable<Animation> | undefined, dt: number): number {
  if (!animations) return 0;
  let most = 0;
  const dtMs = dt * 1000;
  for (const animation of animations) {
    if (animation.playState === "idle" || animation.playState === "finished" || animation.playState === "paused")
      continue;
    const slide = slideOf(animation);
    if (!slide || slide.span < 0.5) continue;
    const timing = animation.effect?.getComputedTiming();
    const duration = typeof timing?.duration === "number" ? timing.duration : 0;
    if (!(duration > 0)) continue;
    const delay = timing?.delay ?? 0;
    const local = typeof timing?.localTime === "number" ? timing.localTime : 0;
    const to = animation.startTime === null ? local + dtMs : local;
    const from = to - dtMs;
    const pTo = (to - delay) / duration;
    const pFrom = (from - delay) / duration;
    const atTo = slide.ease(pTo <= 0 ? 0 : pTo >= 1 ? 1 : pTo);
    const atFrom = slide.ease(pFrom <= 0 ? 0 : pFrom >= 1 ? 1 : pFrom);
    const move = slide.span * Math.abs(atTo - atFrom);
    if (move > most) most = move;
  }
  return most;
}

/// The host's motion speed as a factor of the standard step (`--agent-motion-move`), 0 with motion
/// off, Reduce Motion or a hidden page.
function speedOf(node: HTMLElement): number {
  const doc = node.ownerDocument;
  if (motionMode(doc, node) !== "full") return 0;
  const token = cssTimeMs(motionToken(node, "--agent-motion-move"));
  return token === undefined ? 1 : token / MOTION_MS.standard;
}

/// Whether an arrival comes home on the arrival step (the shipped look). The gallery's and harness's
/// earlier looks (`data-tail-glide`: tailGlide.ts) keep the spring.
function arrivalLook(node: HTMLElement): boolean {
  const look = node.closest("[data-tail-glide]")?.getAttribute("data-tail-glide");
  return !look || look === "arrive";
}

/// The trail bound (px): CHASE_MAX_TRAIL_LINES chat lines.
export function chaseMaxTrail(): number {
  return CHASE_MAX_TRAIL_LINES * currentChatMetrics().lineHeight;
}

export function createFollowChase(arm: FollowMotionArm): FollowChase {
  let thread: HTMLElement | null = null;
  /// Drawn offset (px, positive: down) and its speed (px/s).
  let x = 0;
  let v = 0;
  /// The fixed-duration arm: the segment in flight (from, elapsed s, duration s).
  let chunk = { from: 0, at: 0, duration: CHUNK_S };
  /// A row that arrived: the arrival step in flight (from px, elapsed s, duration s), on its `ease`
  /// (ARRIVAL_EASE, or a send's MOTION_SEND_CURVE) to 0. Other row motion (reply growth, `land`, `hold`)
  /// hands it back to the spring from where it is drawn; a send's step keeps every move that raises rows.
  let arrival:
    | {
        from: number;
        at: number;
        duration: number;
        ease: (progress: number) => number;
        sent: boolean;
        /// The send pop's rise only (SEND-RISE): the whole move this step carries (px), so no frame moves more
        /// than RISE_FRAME_SHARE of it. Unset with the pop off, keeping the line cap.
        span?: number;
      }
    | undefined;
  /// The `steady` arm: the drift's state, and what `shift` drew back since its last frame (px).
  let steady: SteadyState = { x: 0, speed: 0, rate: 0 };
  let inflow = 0;
  /// What runs when the chase rests (`onRest`), and whether it drew the thread off home since.
  let rested: (() => void) | undefined;
  let drawnOff = false;
  let frame: number | undefined;
  /// When the pending `frame` was asked for (performance.now ms).
  let askedAt = 0;
  /// No frame drawn for FRAMELESS_MS: moves land at once until a frame runs again.
  let frameless = false;
  /// A send's rows, or the `blocks` arm: may pass under the glass composer while settling, so `below`
  /// holds nothing back (the trail bound still does). Set by each `shift`.
  let rising = false;
  /// `hold(following)`: the one frame that asks whether the view is still followed.
  let recheck: number | undefined;
  const cancelRecheck = () => {
    if (recheck !== undefined) thread?.ownerDocument.defaultView?.cancelAnimationFrame(recheck);
    recheck = undefined;
  };
  let last: number | undefined;
  /// The last step's frame time: the frames a step's move was painted over (`span`'s cap). Unset until a
  /// step ran, so the first step after a move counts one frame however late the move came.
  let painted: number | undefined;
  let scale = 1;
  /// While the trail is past its bound: the speed (px/s) bringing it back within BURST_S of the landing
  /// that put it there; 0 inside the bound.
  let burst = 0;
  /// When (ms, frame clock) the trail must be back within its bound: BURST_S after the landing that first
  /// put it past, kept while more lands before then.
  let due: number | undefined;
  /// `land`: home within BURST_S whatever the trail, nothing more to chase.
  let landing = false;
  /// What `shift` moved at once since the last step (px): that frame's step moves less by it, keeping the
  /// frame to CHASE_LAND_LINES (a line in a burst).
  let spent = 0;
  /// How far the last display frame moved the rows so far (px): its step plus what moved at once before
  /// it. A landing in the same frame moves less by it (commit landings before and after the step moved
  /// one send frame 34.5 px when only the step was counted).
  let stepped = 0;
  /// Other motion on the rows (`alongside`): the turn's end fold.
  let along: ReadonlySet<Animation> | undefined;
  /// What a frame `dt` s long may still move after that motion's own move (px): the fold keeps each frame
  /// to ARRIVAL_FRAME_LINES, but the reply's draining last lines on top summed past the two thirds of a
  /// line no transition frame may move (11.5 + 3.8 = 15.3 px, turn-transition-jumps `thought-text` end).
  /// Infinite with nothing else moving.
  const leftBeside = (dt: number, slots: number) => {
    if (!along?.size) return Number.POSITIVE_INFINITY;
    const other = alongsideMove(along, dt);
    return other > 0
      ? Math.max(0, ARRIVAL_FRAME_LINES * currentChatMetrics().lineHeight * slots - other)
      : Number.POSITIVE_INFINITY;
  };
  /// While chasing, the thread is its own compositor layer, so a step moves it without repainting rows
  /// (a `translate` on an unpromoted thread repainted every row each frame).
  const draw = () => {
    if (!thread) return;
    // The live line held at the bottom moves against the thread in the same frame (pinnedLiveLine.ts).
    // Drawn first: its reads are unaffected by the thread's translate, and after the thread's style write
    // each read waited on its own style recalc (2.4 ms of a key's frame, bench/composer-typing).
    drawPinned(thread, x);
    if (x === 0) {
      thread.style.removeProperty("translate");
      thread.style.removeProperty("will-change");
    } else {
      thread.style.willChange = "translate";
      thread.style.translate = `0 ${x}px`;
      drawnOff = true;
    }
  };
  const stop = () => {
    cancelRecheck();
    const moving = drawnOff || frame !== undefined || x !== 0;
    if (frame !== undefined) thread?.ownerDocument.defaultView?.cancelAnimationFrame(frame);
    frame = undefined;
    last = undefined;
    painted = undefined;
    x = 0;
    v = 0;
    burst = 0;
    due = undefined;
    rising = false;
    landing = false;
    spent = 0;
    stepped = 0;
    arrival = undefined;
    steady = { x: 0, speed: 0, rate: 0 };
    inflow = 0;
    draw();
    drawnOff = false;
    if (moving) rested?.();
  };
  const step = (now: number) => {
    frame = undefined;
    if (!thread || isPageHidden(thread.ownerDocument)) {
      stop();
      return;
    }
    // This frame came FRAMELESS_MS or more after being asked for: the page drew nothing (covered by
    // another workspace), so nobody saw the chase start. Land before paint instead of sliding from where
    // it was held: one block arriving while away drew 79 px off on the first frame back (#41252).
    // A send's rise is never frameless: the reader watches it, and the send's own render is the long task
    // that held this frame (see `shift`).
    if (!arrival?.sent && performance.now() - askedAt >= FRAMELESS_MS) {
      stop();
      return;
    }
    const dt = last === undefined ? 1 / 120 : Math.min(MAX_STEP_S, Math.max(0, (now - last) / 1000));
    last = now;
    const paintedFrames = painted === undefined ? 1 : Math.max(1, Math.round(((now - painted) * 60) / 1000));
    painted = now;
    const from = x;
    // Past CATCH_UP_LINES behind (a burst faster than the limit) the limit rises by the excess over
    // CATCH_UP_S, so a frame never moves far while the view stays near the newest line.
    const line = currentChatMetrics().lineHeight;
    const catchUp = CATCH_UP_LINES * line;
    // A burst brings the trail back within its bound and on to a line (`drain`), so the next landing has
    // room instead of starting another burst.
    const drain = landing ? Math.abs(x) : Math.max(0, Math.abs(x) - catchUp);
    if (!(burst > 0 && drain > 0)) {
      burst = 0;
      due = undefined;
    }
    // Past the trail bound the chase moves at least `burst`, and no frame more than a line.
    const fastest = (CHASE_MAX_FRAME_LINES * line) / (1 / 120);
    const limit = Math.min(
      fastest,
      Math.max(burst, (CHASE_MAX_SPEED + Math.max(0, Math.abs(x) - catchUp) / CATCH_UP_S) / Math.max(scale, 0.25)),
    );
    if (arrival) {
      // The arrival step: its curve to its last frame, which draws the rows home (and stops).
      arrival.at += dt;
      const progress = Math.min(1, arrival.at / arrival.duration);
      let nextX = progress >= 1 ? 0 : arrival.from * (1 - arrival.ease(progress));
      // A send's step moves no frame more than a line (the curve's fast start moves a fifth of a long move
      // in frame one); the slowing curve takes back what a frame held over.
      if (arrival.sent) {
        let most = CHASE_MAX_FRAME_LINES * line * Math.max(1, Math.round(dt * 120));
        // The pop's rise runs on real time, so a late frame (loaded page) painted the curve's fast start at
        // once: 34-52 px of a 177-236 px rise (agent-pane.send-rise on CI). Move at most RISE_FRAME_SHARE of
        // the rise per 60 Hz frame covered; the slowing curve takes the rest back before its end.
        if (arrival.span !== undefined)
          most = Math.min(most, Math.max(REST_PX, arrival.span * RISE_FRAME_SHARE * paintedFrames));
        if (Math.abs(nextX - x) > most) nextX = x + Math.sign(nextX - x) * most;
      }
      v = (nextX - x) / Math.max(dt, 1e-3);
      x = arrival.sent && Math.abs(nextX) < REST_PX ? 0 : nextX;
      spent = 0;
      if (x === 0) {
        stop();
        return;
      }
      stepped = Math.abs(x - from);
      draw();
      askedAt = performance.now();
      frame = thread?.ownerDocument.defaultView?.requestAnimationFrame(step);
      return;
    } else if (arm === "instant") {
      // At once, as every move in this arm: what another motion left with the chase (`carry`, the composer
      // growth's frozen rise) lands in the first frame it goes home in.
      x = 0;
      v = 0;
    } else if (arm === "spring" || arm === "blocks" || arm === "eased") {
      // Critically damped toward 0, exact over the step: x(t) = (x0 + (v0 + w x0) t) e^(-w t).
      // The `eased` arm chases nothing itself (followGlide.ts moves its rows); it holds only what `carry`
      // handed it, which springs home as in the default arm (it used to fall through to `linear`).
      const w = (2 * Math.PI) / (RESPONSE_S * scale);
      const decay = Math.exp(-w * dt);
      const carry = v + w * x;
      let nextX = (x + carry * dt) * decay;
      let nextV = (v - w * carry * dt) * decay;
      // No frame moves more than the speed limit allows, nor more than a line per 120 Hz slot (`cap`, which
      // the burst below also keeps to).
      const slots = Math.max(1, Math.round(dt * 120));
      const frameMost = CHASE_MAX_FRAME_LINES * line * slots;
      // A frame that already moved at once keeps to CHASE_LAND_LINES in all, unless a burst is bringing the
      // trail back (up to a line in all). Other motion's move in this frame (`alongside`) is bounded too.
      const cap = Math.min(
        Math.max(0, (spent > 0 && !(burst > 0) ? Math.min(frameMost, CHASE_LAND_LINES * line) : frameMost) - spent),
        leftBeside(dt, slots),
      );
      const most = Math.min(limit * dt, cap);
      if (Math.abs(nextX - x) > most) {
        nextX = x + Math.sign(nextX - x) * most;
        nextV = Math.sign(nextV) * Math.min(Math.abs(nextV), limit);
      }
      // In a burst, at least its step (the spring from rest starts slower), up to a line from home; within
      // that the chase keeps its own speed (the burst on to home overshot by a line a frame). Landing: all
      // the way home.
      const floor = Math.min(drain, burst * dt, cap);
      if (Math.abs(nextX - x) < floor) {
        nextX = x - Math.sign(x) * floor;
        nextV = -Math.sign(x) * Math.min(burst, limit);
      }
      // Critically damped never crosses its rest; a clamp's rounding must not either.
      if (Math.sign(nextX) !== Math.sign(x) && x !== 0) nextX = nextV = 0;
      x = nextX;
      v = nextV;
    } else if (arm === "steady") {
      const slots = Math.max(1, Math.round(dt * 120));
      const next = steadyStep({ ...steady, x }, inflow, dt, {
        trail: chaseMaxTrail(),
        cap: Math.min(CHASE_MAX_FRAME_LINES * line * slots - spent, leftBeside(dt, slots)),
        landing,
      });
      inflow = 0;
      steady = next;
      v = -Math.sign(x) * next.speed;
      x = next.x;
      if (x === 0) {
        stop();
        return;
      }
    } else if (arm === "chunk") {
      chunk.at += dt;
      const progress = Math.min(1, chunk.at / (chunk.duration * scale));
      const nextX = chunk.from * (1 - progress) * (1 - progress);
      v = (nextX - x) / Math.max(dt, 1e-3);
      x = nextX;
    } else {
      // `linear`: a steady approach at the speed limit, then a stop.
      const most = Math.min(limit * dt, leftBeside(dt, Math.max(1, Math.round(dt * 120))));
      const nextX = Math.abs(x) <= most ? 0 : x - Math.sign(x) * most;
      v = (nextX - x) / Math.max(dt, 1e-3);
      x = nextX;
    }
    stepped = Math.abs(x - from) + spent;
    spent = 0;
    if (Math.abs(x) < REST_PX && Math.abs(v) < REST_SPEED) {
      stop();
      return;
    }
    draw();
    askedAt = performance.now();
    frame = thread?.ownerDocument.defaultView?.requestAnimationFrame(step);
  };
  /// Runs the frame loop again from where the thread is drawn (after `hold`, or for `land`).
  const resume = () => {
    cancelRecheck();
    if (x === 0 || frame !== undefined || !thread) return;
    if (isPageHidden(thread.ownerDocument)) {
      stop();
      return;
    }
    const view = thread.ownerDocument.defaultView;
    const timeline = thread.ownerDocument.timeline?.currentTime;
    last = typeof timeline === "number" ? timeline : performance.now();
    askedAt = performance.now();
    frame = view?.requestAnimationFrame(step);
  };
  return {
    arm,
    outstanding: () => x,
    stop,
    hold(following) {
      cancelRecheck();
      if (frame !== undefined) thread?.ownerDocument.defaultView?.cancelAnimationFrame(frame);
      frame = undefined;
      last = undefined;
      painted = undefined;
      v = 0;
      burst = 0;
      due = undefined;
      stepped = 0;
      arrival = undefined;
      steady = { ...steady, speed: 0 };
      inflow = 0;
      if (x === 0) {
        stop();
        return;
      }
      if (!following || !thread) return;
      if (isPageHidden(thread.ownerDocument)) {
        stop();
        return;
      }
      recheck = thread.ownerDocument.defaultView?.requestAnimationFrame(() => {
        recheck = undefined;
        if (following()) resume();
      });
    },
    resume,
    alongside(animations) {
      along = animations;
    },
    onRest(next) {
      rested = next;
    },
    carry(node, px) {
      if (!(Math.abs(px) >= 0.01)) return;
      if (isPageHidden(node.ownerDocument)) {
        stop();
        return;
      }
      if (thread && thread !== node) stop();
      thread = node;
      x += px;
      v = 0;
      chunk = { from: x, at: 0, duration: CHUNK_S };
      arrival = undefined;
      draw();
    },
    release(px) {
      if (frame !== undefined || recheck !== undefined) return false;
      x -= px;
      // The `chunk` arm's curve goes on from what is left, not from what was handed over.
      chunk = { from: x, at: 0, duration: CHUNK_S };
      if (Math.abs(x) < REST_PX) stop();
      else draw();
      return true;
    },
    land() {
      const line = currentChatMetrics().lineHeight;
      // At once only when that frame plus what it already moved (`spent`, `stepped`) stays within
      // CHASE_LAND_LINES: a quiet turn stops where drawn, and nothing moves after (agent-pane-stream-jitter).
      // Otherwise the ending frame has often moved already (last line landing, the chase's step), and a snap
      // on top moved rows 26-40 px (send-stream-motion). Nothing under the stack holds it back (`fit`); it
      // moves at least the rest of the trail over BURST_S, no frame more than a line with what moved.
      if (!thread || Math.abs(x) + spent + stepped <= CHASE_LAND_LINES * line) {
        stop();
        return;
      }
      landing = true;
      rising = true;
      arrival = undefined;
      burst = Math.min((CHASE_MAX_FRAME_LINES * line) / (1 / 120), Math.abs(x) / BURST_S);
      resume();
    },
    fit(below) {
      if (!rising && x > Math.max(0, below)) {
        x = Math.max(0, below);
        chunk = { from: x, at: 0, duration: CHUNK_S };
        if (x === 0) stop();
        else draw();
      }
    },
    shift(node, moved, below = Number.POSITIVE_INFINITY, held = false, arrived = false, sent = false) {
      // A shell that opts out (`data-follow-glide="off"`, the gallery's and harnesses') steps.
      if (!node || !(Math.abs(moved) > 0.5) || arm === "instant" || node.closest(FOLLOW_GLIDE_OFF)) return false;
      if (isPageHidden(node.ownerDocument)) {
        stop();
        return false;
      }
      const speed = speedOf(node);
      if (!(speed > 0)) {
        stop();
        return false;
      }
      if (thread && thread !== node) stop();
      // No frame ran since one was asked FRAMELESS_MS ago: nobody sees the chase, so rows move at once,
      // with what it held. One frame running again ends it. Not a send's rows, nor a move during their rise
      // (the thinking row measured a pass later): their commits are the long tasks that held the frame
      // (130-168 ms on a runner with 14 of 16 cores busy) and the reader watches, so landing at once drew
      // the whole rise in one paint (agent-pane.send-rise: 118-230 px in frame one).
      if (
        !sent &&
        !arrival?.sent &&
        (frameless || (frame !== undefined && performance.now() - askedAt >= FRAMELESS_MS))
      ) {
        stop();
        thread = node;
        if (!frameless) {
          frameless = true;
          node.ownerDocument.defaultView?.requestAnimationFrame(() => {
            frameless = false;
          });
        }
        return false;
      }
      thread = node;
      landing = false;
      scale = speed;
      // Drawn back by the move: rows stay where the reader saw them this frame (up to CHASE_MAX_LAG of the
      // view; only a whole screen landing moves at once).
      const most = CHASE_MAX_LAG * (node.parentElement?.parentElement?.clientHeight || 600);
      const trail = chaseMaxTrail();
      // A send's rows rise from behind the composer (`below` unbounded). The `blocks` arm may pass under the
      // glass composer while settling, held only by the trail bound; `spring` keeps a line to `below`, the
      // rest moving at once. Each move says which: a finite `below` after a send's rise keeps to it again
      // (otherwise streamed text passed under the composer past the bound). A move down while a rise still
      // draws rows down (room a cleared composer card gives back) shortens that rise: kept to `below`, the
      // rest of the rise moved at once and the room then drew rows back down (`spring`, `chunk`, `linear`
      // bounce on a prompt: 149 px up in a frame, 10-32 px back).
      rising =
        ((arm === "blocks" || arm === "steady") && !held) ||
        below === Number.POSITIVE_INFINITY ||
        (rising && !held && moved > 0 && x > 0);
      // A block landing past the bound starts its own stretch with all of BURST_S (the last
      // stretch's deadline moved it to a line a frame, its time spent).
      if (Math.abs(x) <= chaseMaxTrail()) due = undefined;
      const drawnBefore = x;
      x = Math.max(-most, Math.min(most, rising ? most : Math.max(0, below), x - moved));
      // The steady drift's rate reads what the stream moved the rows by, not a send's rise.
      if (arm === "steady" && !sent) inflow += Math.abs(x - drawnBefore);
      // A reply's growth (`below` bounded: not a send's rise, not after Jump to latest) holds back
      // at most CHASE_HOLD_LINES; the landing frame moves the rest, up to CHASE_LAND_LINES less
      // what already moved and the chase's last step. The text above starts home as the block lands
      // instead of the block pushing the live line down and raising it again.
      if (arm === "blocks" && !held && below !== Number.POSITIVE_INFINITY && x > 0) {
        const line = currentChatMetrics().lineHeight;
        const hold = arrived ? CHASE_ARRIVAL_HOLD_LINES : CHASE_HOLD_LINES;
        const atOnce = Math.min(x - hold * line, CHASE_LAND_LINES * line - spent - stepped, leftBeside(1 / 120, 1));
        if (atOnce > 0) {
          x -= atOnce;
          spent += atOnce;
        }
      }
      // Past the trail bound: back within it BURST_S after the landing that first crossed it
      // (more landing speeds it up), at most a line a frame.
      const timeline = node.ownerDocument.timeline?.currentTime;
      const at = typeof timeline === "number" ? timeline : performance.now();
      if (Math.abs(x) > trail) {
        due ??= at + (arrived ? ARRIVAL_BURST_S : BURST_S) * 1000;
        const left = Math.max(1 / 120, (due - at) / 1000);
        const fastest = (CHASE_MAX_FRAME_LINES * currentChatMetrics().lineHeight) / (1 / 120);
        burst = Math.min(fastest, Math.max(burst, (Math.abs(x) - trail) / left));
      }
      chunk = { from: x, at: 0, duration: CHUNK_S };
      // An arrived row comes home on the arrival step from where the thread is drawn now; anything
      // else goes to the spring. A move during a step (the arrived row's measured height a pass
      // later) keeps that step's end, longer only as its frames need, so a second pass never restarts it.
      const left = arrival ? (arrival.duration - arrival.at) * 1000 : undefined;
      // The steady arm times only a send's rise; an arrived row joins the drift. With the send pop on,
      // a move that raises the rows during the rise (the thinking row measured after the send's rows)
      // joins the rise: dropped to the drift, it ended the rise early and the rows rested 175 ms
      // before the bubble (SEND-RISE, agent-pane.send-rise pop-3-lines). Off, the send step's 0 rise
      // lands at once and the drift keeps it; so does a page with its own send clock (`popRiseMs`).
      const joinsRise = arm === "steady" && !sent && arrival?.sent === true && moved < 0 && popRiseMs(node) > 0;
      // A row that arrived (the reply's first words over the live line) takes the arrival step in the
      // steady arm too: on the drift it crept home at STEADY_MIN_SPEED, 22.8 px in 380 ms against the
      // contract's 150 ms (send-motion contract, chromium latest message). The step keeps each frame
      // under ARRIVAL_FRAME_LINES, so it never jumps.
      const timed =
        !held &&
        (arm === "blocks" ||
          arm === "spring" ||
          (arm === "steady" && (sent || joinsRise || (arrived && !arrival?.sent)))) &&
        x !== 0;
      // A send's rows, or any move that raises the rows while a send's step plays, rise on the send
      // motion to that step's end (one motion with the bubble's entrance, `sendEase`).
      const sending = sent || (arrival?.sent === true && moved < 0);
      // Joining a send's step keeps its progress: the offset is rescaled to the curve still to play,
      // so the rise continues at the bubble's pace, not the curve's fast start.
      const joining = timed && sending && arrival?.sent === true && arrival.at > 0 ? arrival : undefined;
      const rest = joining ? 1 - joining.ease(Math.min(1, joining.at / joining.duration)) : 0;
      arrival =
        joining && rest > 1e-6
          ? {
              ...joining,
              from: x / rest,
              span: joining.span === undefined ? undefined : joining.span + Math.abs(moved),
            }
          : timed && sending
            ? {
                from: x,
                at: 0,
                duration: Math.max(1000 / 120, arrival?.sent ? (left ?? 0) : sendRiseMsOf(node, scale)) / 1000,
                ease: sendRiseEase(node),
                sent: true,
                span: popRiseMs(node) > 0 ? Math.abs(x) : undefined,
              }
            : timed && arrived && arrivalLook(node)
              ? {
                  from: x,
                  at: 0,
                  duration: arrivalStepMs(x, scale, left) / 1000,
                  ease: arrivalEase,
                  sent: false,
                }
              : undefined;
      // A send's step starting now counts frames from now: the frame already asked for came late
      // because these rows' commit held it (148 ms under load), and crediting that let the first step
      // move 44 px of a 178 px rise (RISE_FRAME_SHARE per frame).
      if (arrival?.sent && arrival.at === 0) painted = undefined;
      draw();
      cancelRecheck();
      if (frame === undefined) {
        // Integrate from this frame's time: the first step lands one display frame on.
        const view = node.ownerDocument.defaultView;
        last = at;
        painted = undefined;
        askedAt = performance.now();
        frame = view?.requestAnimationFrame(step);
      }
      return true;
    },
  };
}
