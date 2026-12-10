// The thread minimap's model: one tick per user message at the pane's left edge
// (the Codex desktop app's prompt rail). Pure functions, so geometry and previews need no DOM.
import { withoutRelayLabelOfMessage } from "../conversation/relayEnvelope";
import { senderName } from "../conversation/senderIdentity";
import { transcriptColumn, type AcpmuxRow } from "../model";
import { opensTurn } from "../turnStart";
import { rowsDelta } from "../conversation/rowsDelta";
import { inboxCounts } from "../conversation/inboxNotice";
import { MOTION_MS } from "../../../motion/scale.generated";
import type { SenderReference } from "../senderIdentity";
import { indexKeys, keyIndexOf, keysInFront } from "./keyIndex";

export type ReplySpan = { text: string; bold: boolean; code?: true };
export type ReplyBlock = { kind: "paragraph" | "item"; spans: ReplySpan[] };
export type MinimapTurnMetadata = {
  at: number;
  durationMs?: number;
  toolCount?: number;
  fileCount?: number;
  links: string[];
  failed?: boolean;
  failure?: string;
  /** A received agent message keeps its identity; it is not labelled as the person's prompt. */
  sender?: SenderReference;
};
export type MinimapTurn = {
  /// The user row's place in the reading's fixed numbering of the rows: its index in the transcript
  /// rows (and the layout's tops) is `slot - base` (MinimapTurns `base`, `turnRow`). A page of older
  /// rows lowers `base` and moves no turn, so the turns after it are the same objects. Absent for a
  /// prompt no row holds yet (an earlier or pending one).
  slot?: number;
  id: string;
  /// The turn's stable key (turnKey): session id and the prompt's promptId, else its row id, since
  /// every session numbers its rows `user-<seq>` and a row's `at` is not stable across snapshots.
  /// Bookmarks use the row id's seq instead (bookmarks.ts), which acpmux checks against its log.
  key: string;
  /// The prompt, preserving its line breaks for the card's bounded three-line title.
  prompt: string;
  /// Who sent it, when it is another session's message and not the person's (promptSender): its
  /// tick draws apart from the person's and its card names the sender.
  from?: string;
  /// The start of the first reply after the prompt.
  reply: ReplyBlock[];
  metadata?: MinimapTurnMetadata;
  /// A prompt the chat's count says exists but neither the rows nor the prompt index hold yet
  /// (pendingTurn): it draws a resting tick in its final row so the rail is full length on its
  /// first frame. Its jump loads history and its card stays blank until the prompt is known.
  pending?: true;
  /// A run of other chats' messages folded into this one tick (`foldIncoming`): every message's row
  /// id, the first (this turn's own) first. Absent for a tick of one prompt.
  members?: readonly string[];
};

/// The rail's geometry and timing, measured from 60 Hz recordings of the Codex desktop app's prompt
/// rail (lane notes: minimap-ref/SPEC.md). CSS px and ms; the drawn sizes live in threadMinimap.css.
/// Every prompt has a tick, even when the whole chat fits on one screen.
export const MIN_PROMPTS = 1;
/// One row per prompt: a fixed 10 px pitch (not proportional to the thread), 36 px wide to hit.
export const ROW_PITCH = 10;
export const ROW_WIDTH = 36;
/// The tick's line box; a tick draws `tickLength(progress)` of it from the left.
export const TICK_BOX = 26;
/// Pure pane-edge geometry. CSS spacing tokens are read by useRailPlacement, once per layout change.
/// The inset is the widest spacing step whenever the pane's own gutter leaves the full rail room for
/// it, so a pane that only grows or shrinks (the sidebar toggle) never moves the rail; it shrinks
/// toward the narrowest step only once that gutter runs short (Leo, 2026-11-01: "the left side scroll
/// rail needs to not really get affected by most other layout things it shouldn't really shift much
/// at all"). It reads the pane's width, never the chat column's (`textInset`), so Session Info pushing
/// the column does not move it either; the column only compresses or occludes the rail.
export function railPlacement(
  paneWidth: number,
  textInset = transcriptColumn(paneWidth).inset,
  spacing: { min: number; max: number; compact: number; narrowest?: number } = { min: 8, max: 16, compact: 12 },
  /// The `inset-first` arm (restTick.experiment.ts): the inset follows the text's own gutter too, so it
  /// shrinks before the hit width where the text comes near (and moves the rail when Session Info pushes).
  insetFirst = false,
): { left: number; width: number; overlapsText: boolean; gutter: number } {
  const paneInset = insetFirst
    ? Math.min(transcriptColumn(paneWidth).inset, textInset)
    : transcriptColumn(paneWidth).inset;
  // The narrowest hit width: the compact step for the tight gutter (gutter.experiment.ts), so the
  // resting rail fits the page edge; the inset plus that step for the edge strip.
  const minimumWidth = spacing.narrowest ?? spacing.min + spacing.compact;
  // The tight gutter: a gutter too short for the widest step keeps up to the compact step of room left
  // of the ticks, taken from the hit width down to its narrowest, before the inset drops toward the
  // narrowest step (Lawrence via Leo, 2026-10-28: "needs more left padding"). The edge strip keeps its
  // 2026-10-28 placement.
  const roomy =
    spacing.narrowest === undefined ? spacing.min : Math.min(spacing.compact, Math.floor(paneInset - minimumWidth));
  const left = Math.min(spacing.max, Math.max(spacing.min, Math.floor(paneInset - ROW_WIDTH), roomy));
  const width = Math.min(ROW_WIDTH, Math.max(minimumWidth, textInset - left));
  // `gutter` is the text's own inset, so the occluded rail's hover strip can stop at the text edge.
  return { left, width, overlapsText: left + width > textInset, gutter: Math.max(0, textInset) };
}
/// Height choices for the compact rail. The initial height keeps a short thread from looking like a
/// transcript slice; the share and row cap let a long thread grow toward the pane's full height before
/// its own list scrolls. The `fixed-*` arms are one height for every chat, the Codex rail's size: the
/// prompt count, the window and the pane leave it alone, and past it the list scrolls (Leo,
/// 2026-11-04: "the left side session rail should just be having a nicer max height instead of going
/// all the way up and down. make it look like codex's size." and "the height of the left scroll rail
/// should never be affected by anything"). Only a view too short to hold it still clips it
/// (railRoom). A `fixed` arm is one height whatever the chat, window or bottom stack (Leo, 2026-11-04:
/// "the height of the left scroll rail should never be affected by anything"): only a view too short
/// for it clips it. `fixed-480` (twice the height and pitch) spread the ticks 20 px apart (Leo,
/// 2026-11-05: "the rail, ok keep it at this max size, but don't reduce the density. y'all reduced the
/// density"). A `fit` arm keeps that maximum as a slot and draws the ticks at the 10 px pitch in a rail
/// as tall as they are inside it. `fit` says where the rail sits in its slot: at the slot's top it only
/// grows down, so it never shifts as a chat grows (Leo, 2026-11-03: "i just don't like it when the
/// thing shifts"). `fit-480` shipped that, but a chat short of 48 prompts then drew its rail above the
/// view's middle. `fit-480-center` ships: the rail's middle is
/// always the view's middle (Lucas, 2026-11-17: "the timeline ... is always vertically aligned, and is
/// on the vertical center of the screen"); each new prompt grows it half a row at each end. The
/// gallery compares the arms.
export type RailHeightConfig = {
  initial: number;
  maxRows: number;
  maxShare: number;
  fixed?: boolean;
  pitch?: number;
  fit?: "top" | "center" | "bottom";
};
export const RAIL_HEIGHTS = {
  "fixed-200": { initial: 200, maxRows: 20, maxShare: 1, fixed: true },
  "fixed-240": { initial: 240, maxRows: 24, maxShare: 1, fixed: true },
  "fixed-360": { initial: 360, maxRows: 24, maxShare: 1, fixed: true, pitch: ROW_PITCH * 1.5 },
  "fixed-480": { initial: 480, maxRows: 24, maxShare: 1, fixed: true, pitch: ROW_PITCH * 2 },
  "fixed-280": { initial: 280, maxRows: 28, maxShare: 1, fixed: true },
  "fit-480": { initial: 480, maxRows: 48, maxShare: 1, fixed: true, fit: "top" },
  "fit-480-center": { initial: 480, maxRows: 48, maxShare: 1, fixed: true, fit: "center" },
  "fit-480-bottom": { initial: 480, maxRows: 48, maxShare: 1, fixed: true, fit: "bottom" },
  "fit-240": { initial: 240, maxRows: 24, maxShare: 1, fixed: true, fit: "top" },
  "initial-240-max-80": { initial: 240, maxRows: 96, maxShare: 0.8 },
  "initial-320-max-92": { initial: 320, maxRows: 128, maxShare: 0.92 },
  "initial-400-max-96": { initial: 400, maxRows: 160, maxShare: 0.96 },
  "initial-480-max-full": { initial: 480, maxRows: 200, maxShare: 1 },
} as const satisfies Record<string, RailHeightConfig>;
export type RailHeightArm = keyof typeof RAIL_HEIGHTS;
export const DEFAULT_RAIL_HEIGHT: RailHeightArm = "fit-480-center";
/// The fisheye by row distance from the hovered (or scrubbed) row: 26, 20, 14, 10, then 6 px.
const PROGRESS = [1, 0.7, 0.4, 0.2] as const;
/// Space kept free above and below the card inside the transcript's viewport.
export const EDGE_MARGIN = 8;
/// A jump lands the top of the prompt's row (its sent images, else its bubble) this far below the
/// top of the transcript's viewport.
export const LANDING_OFFSET = 35;
/// The transcript thread's top padding (.acpmux-thread): row tops start this far down the scroller.
export const THREAD_PADDING_TOP = 16;
/// A bookmark jump's smooth scroll (Codex's Chromium smooth scroll, fitted), and a Previous or Next
/// Turn step's. A click on the rail lands at once (ThreadMinimap.tsx `jump`).
export const JUMP_CURVE = [0.35, 0.05, 0, 1] as const;
export const STEP_CURVE = [0.3, 0.2, 0, 1] as const;
export const STEP_MS = MOTION_MS.standard;
/// The preview card opens on the frame the pointer reaches the rail, with no dwell and no fade (Leo,
/// 2026-10-29: "giving it faster scrttoll/hover over"; rulebook: the rail is "ultra fast ultra
/// responsive"). The rail is a deliberate target at the pane's edge, and the card is the point of
/// hovering it; it was Codex's 250 ms `delayOpen`. The app's other hover cards keep their dwell
/// (ui/hoverIntent.ts).
// hover-timing: the minimap is a scrubber, its card the point of hovering it (Leo 2026-10-29)
export const CARD_DELAY = 0;
/// When older turns load above the rail's rows and move them, the rail glides back over this long.
export const SHIFT_MS = MOTION_MS.standard;
/// A jump keeps correcting its landing for up to this many frames while the rows it crossed measure.
export const SETTLE_FRAMES = 45;
/// The landing highlight on the prompt's bubble.
export const HIGHLIGHT_MS = 1400;
export const HIGHLIGHT_EASING = "cubic-bezier(0.23, 1, 0.32, 1)";
/// What of a reply the preview keeps: enough to fill the card's few lines at its widest (it clamps
/// them, threadMinimap.css), held for every turn, so a short bounded excerpt.
export type PreviewLimits = { blocks: number; chars: number };
const PREVIEW: PreviewLimits = { blocks: 6, chars: 480 };
/// What the card shows once the pointer moves into it (PreviewCard `more`): read only for the card
/// that opens it, from its reply's row, and still bounded, so its cost is the same in any chat.
const PREVIEW_MORE: PreviewLimits = { blocks: 24, chars: 2400 };
const METADATA_TEXT_LIMIT = 1024;
const PR_LINK = /https:\/\/github\.com\/[\w.-]+\/[\w.-]+\/pull\/\d+(?:#[\w.-]+)?/g;

/// How magnified a row is (0 to 1) at `distance` rows from the hovered one; undefined is no hover.
export function tickProgress(distance: number | undefined): number {
  if (distance === undefined) return 0;
  return PROGRESS[Math.abs(distance)] ?? 0;
}

/// The drawn length of a tick at `progress`: 6 px at rest, 26 px hovered.
export const tickLength = (progress: number) => TICK_BOX * (0.2308 + 0.7692 * progress);

/// The hover wave's shapes (wave.experiment.ts): how magnified a tick is (0 to 1) at `distance` rows
/// from the pointer, measured from the tick's middle to the pointer's fractional row. Each is smooth
/// and reaches 0 at its `reach`, so a tick past it rests.
export type WaveShape = { reach: number; at(distance: number): number };
const SIGMA = 1.4;
const bell = (distance: number) => Math.exp(-(distance * distance) / (2 * SIGMA * SIGMA));
export const WAVE_SHAPES = {
  "cosine-4": { reach: 4, at: (distance: number) => 0.5 + 0.5 * Math.cos((Math.PI * distance) / 4) },
  "cosine-5": { reach: 5, at: (distance: number) => 0.5 + 0.5 * Math.cos((Math.PI * distance) / 5) },
  // The bell less its value at the reach, scaled back to 1 at the peak, so it meets rest at 4.5 rows.
  gaussian: { reach: 4.5, at: (distance: number) => (bell(distance) - bell(4.5)) / (1 - bell(4.5)) },
} as const satisfies Record<string, WaveShape>;
export type WaveShapeId = keyof typeof WAVE_SHAPES;

/// How magnified the tick at `index` is with the pointer at fractional row `focus` (row `i` spans
/// `i` to `i + 1`, its middle at `i + 0.5`), at `amplitude` of the full bump.
export function waveProgress(shape: WaveShape, index: number, focus: number, amplitude = 1): number {
  const distance = Math.abs(index + 0.5 - focus);
  return distance >= shape.reach ? 0 : amplitude * shape.at(distance);
}

/// The wave's time constant as it follows the pointer: the bump closes 95% of the way to a still
/// pointer in 3 of these (90 ms), inside the motion scale's micro step, so a sweep reads as one
/// smooth wave and a flick never jumps.
export const WAVE_FOLLOW_MS = 30;
/// The rail's spring (threadMinimap.css `--acpmux-minimap-spring`) as points of progress over its
/// duration: the wave grows in on it when the pointer arrives. It reaches full size at 58.75% and
/// stays there: no point is over 1 (Lawrence: no bounce in any motion).
const SPRING: ReadonlyArray<readonly [number, number]> = [
  [0, 0],
  [0.1, 0.398],
  [0.2, 0.682],
  [0.3, 0.843],
  [0.4, 0.925],
  [0.5, 0.972],
  [0.5875, 1],
  [1, 1],
];
export const WAVE_IN_MS = MOTION_MS.micro;
/// The wave's amplitude `elapsed` ms after the pointer arrived: the spring over the micro step.
export function waveAmplitude(elapsed: number): number {
  const at = Math.max(0, Math.min(1, elapsed / WAVE_IN_MS));
  for (let index = 1; index < SPRING.length; index += 1) {
    const [x1, y1] = SPRING[index]!;
    if (at > x1) continue;
    const [x0, y0] = SPRING[index - 1]!;
    return y0 + ((y1 - y0) * (at - x0)) / (x1 - x0);
  }
  return 1;
}
/// The pointer's fractional row a wave eases toward this frame, `elapsed` ms after the last.
export function waveFollow(focus: number, target: number, elapsed: number): number {
  const next = focus + (target - focus) * (1 - Math.exp(-Math.max(0, elapsed) / WAVE_FOLLOW_MS));
  // Within a hundredth of a row (0.1 px) it is there: the loop stops.
  return Math.abs(target - next) < 0.01 ? target : next;
}

/// The zipper (wave.experiment.ts `zipper`, the default; Leo, 2026-11-03: "the in-between feels a
/// bit strange and gooey i'd rather keep it per zipper rail thing"). Each tick has its own discrete
/// length by whole rows from the hovered row, the stepped fisheye's 26, 20, 14, 10, then 6 px, which
/// are ChatGPT's rail's own (52, 40, 28, 20 and 12 px in its 2x capture), and each tick runs its own
/// ease to its new length when the hovered row changes, so a sweep zips down the rail tick by tick.
/// A tick heading somewhere new starts from where it is, never from rest.
export type ZipMotion = { from: number; to: number; start: number; ms: number };
/// A tick shrinking to its new length as the hovered row moves away: the zipper's trailing tail.
export const ZIP_MS = MOTION_MS.standard;
/// A tick growing: the hovered tick as the pointer arrives from off the rail, and every tick the bump
/// moves onto. Growing over the quick step keeps the bump's leading side up with the pointer: over
/// ZIP_MS a sweep left the hovered tick long and the rows ahead of it short, holes in the wave (Leo,
/// 2026-11-04: "hovering across the session rail gets a bit laggy and the missing chunks of the wave
/// bother me :( it needs to get faster"). On a move between rows the hovered tick is already longer
/// than its old neighbours would allow it to wait, so it takes its full length at once (`zipStep`).
export const ZIP_HOVER_MS = MOTION_MS.quick;
/// The pointer leaving: every tick shrinks back to rest over the scale's ceiling (Leo, 2026-11-03:
/// "chatgpt has an animation for when it shrinks").
export const ZIP_RELEASE_MS = MOTION_MS.large;
/// The zipper's ease: an ease-out cubic, fast off the mark and gentle into place, so it is never
/// past its target and never turns back.
export const zipEase = (at: number) => 1 - (1 - Math.max(0, Math.min(1, at))) ** 3;
/// A tick's magnification (0 to 1) `now` along its motion.
export function zipValue(motion: ZipMotion, now: number): number {
  if (motion.ms <= 0 || now - motion.start >= motion.ms) return motion.to;
  return motion.from + (motion.to - motion.from) * zipEase((now - motion.start) / motion.ms);
}
/// Each tick's target with `hovered` the hovered row (undefined: the pointer left, all at rest).
export function zipTargets(hovered: number | undefined, rows: number): Map<number, number> {
  const targets = new Map<number, number>();
  if (hovered === undefined) return targets;
  for (let distance = -(PROGRESS.length - 1); distance < PROGRESS.length; distance += 1) {
    const index = hovered + distance;
    if (index >= 0 && index < rows) targets.set(index, tickProgress(distance));
  }
  return targets;
}
/// Re-aims `motions` (by row) at the targets for `hovered`, `now`: a tick whose target changed starts
/// a new motion from its current value; one already heading to its target keeps its own; one at rest
/// and staying there is dropped.
export function zipRetarget(
  motions: Map<number, ZipMotion>,
  hovered: number | undefined,
  rows: number,
  now: number,
): void {
  const targets = zipTargets(hovered, rows);
  for (const index of new Set([...motions.keys(), ...targets.keys()])) {
    const to = targets.get(index) ?? 0;
    const motion = motions.get(index);
    if (motion?.to === to) continue;
    const value = motion ? zipValue(motion, now) : 0;
    if (value === 0 && to === 0) {
      motions.delete(index);
      continue;
    }
    const ms = hovered === undefined ? ZIP_RELEASE_MS : index === hovered || to > value ? ZIP_HOVER_MS : ZIP_MS;
    motions.set(index, { from: value, to, start: now, ms });
  }
}
/// The ticks' values `now` by row. The hovered tick is always the single longest: if any other tick
/// would draw as long as it this frame (the old hovered tick shrinking as the pointer moves on), it
/// takes its full length at once, and its motion ends there.
export function zipStep(
  motions: Map<number, ZipMotion>,
  hovered: number | undefined,
  now: number,
): Map<number, number> {
  const values = new Map<number, number>();
  for (const [index, motion] of motions) values.set(index, zipValue(motion, now));
  if (hovered !== undefined && motions.has(hovered)) {
    let others = 0;
    for (const [index, value] of values) if (index !== hovered) others = Math.max(others, value);
    if (values.get(hovered)! <= others) {
      values.set(hovered, 1);
      motions.set(hovered, { from: 1, to: 1, start: now, ms: 0 });
    }
  }
  return values;
}
/// Whether every motion has reached its target by `now`.
export const zipSettled = (motions: Map<number, ZipMotion>, now: number) =>
  [...motions.values()].every((motion) => now - motion.start >= motion.ms);

/// The transcript's soft edges (conversation.css `.acpmux-scroll[data-fade-*]`): its mask fades
/// rows out over this many px under the top once scrolled from the start, and above the view's foot
/// (the bottom stack's top) while more lies below. The composer edge has no band: rows keep full ink
/// down to the stack's top, as the Codex app's do (Lucas, 2026-11-17), Jump to latest or not.
/// The rail is inside the scroller, so the mask fades it too: its rows stay clear of both bands, at
/// the widest they get, so the rail never moves as the bands come and go. A test reads the CSS.
export const TRANSCRIPT_FADE_TOP = 18;
export const TRANSCRIPT_FADE_BOTTOM = 0;
/// Where the rail's rows may sit, in px down the transcript's viewport: clear of the mask's bands by
/// EDGE_MARGIN's half. `foot` is where the mask's view ends (the bottom stack's top), when it is
/// above `viewportHeight` (a composer grown while the view follows the latest row).
export function railRoom(viewportHeight: number, foot = viewportHeight): { top: number; bottom: number } {
  const clear = EDGE_MARGIN / 2;
  return {
    top: TRANSCRIPT_FADE_TOP + clear,
    bottom: Math.min(viewportHeight, foot) - TRANSCRIPT_FADE_BOTTOM - clear,
  };
}

/// The rail's height for `count` rows in a window `windowHeight` tall: every row up to 64 rows or
/// 70% of the window, after which the rows scroll. It fits the room the transcript gives it
/// (railRoom: its viewport less the mask's bands), so a short pane's rows all scroll into view and no
/// tick sits under the transcript's fades (Leo 2026-10-22: "it wouldn't show the highlighted bottom
/// ... it just didn't go to the bottom"). A `fixed` arm is its one height, clipped only by that room
/// (railSlot); a `fit` one is as tall as its rows, up to that slot.
/// The others are never shorter than the band, the `band` prompts on screen: in a pane too short for
/// both, the mask's clearance gives way first, up to the whole view.
export function railHeight(
  count: number,
  windowHeight: number,
  viewportHeight = windowHeight,
  foot = viewportHeight,
  band = 1,
  config: RailHeightConfig = RAIL_HEIGHTS[DEFAULT_RAIL_HEIGHT],
): number {
  if (count <= 0) return 0;
  const room = railRoom(viewportHeight, foot);
  // A fixed rail does not grow for the band: its list scrolls to keep the band in view (railScrollTop).
  if (config.fixed) {
    const slot = railSlot(config, viewportHeight, foot);
    return config.fit ? Math.min(count * (config.pitch ?? ROW_PITCH), slot) : slot;
  }
  const height = Math.min(
    Math.max(count * ROW_PITCH, config.initial),
    config.maxRows * ROW_PITCH,
    Math.floor(windowHeight * config.maxShare),
    // A transcript not measured yet (0) does not cap it.
    viewportHeight > 0 ? Math.max(0, Math.floor(room.bottom - room.top)) : Infinity,
  );
  const need = Math.min(count, Math.max(1, band)) * ROW_PITCH;
  const view = viewportHeight > 0 ? Math.floor(Math.min(viewportHeight, foot)) : Infinity;
  return Math.max(0, height >= need ? height : Math.min(need, view));
}

/// A fixed arm's box: its one height, clipped only by the room the view gives the rail (railRoom).
export function railSlot(config: RailHeightConfig, viewportHeight: number, foot = viewportHeight): number {
  const room = railRoom(viewportHeight, foot);
  return viewportHeight > 0
    ? Math.max(0, Math.min(config.initial, Math.floor(room.bottom - room.top)))
    : config.initial;
}

/// The top of a rail `height` tall: a `top` or `bottom` fit arm's rail sits at that end of its slot,
/// placed as the slot of its full height would be (railTop), so the rows it adds never move that end.
/// A `center` one, and every other rail, is centered on the view itself (railTop): its middle stays
/// the view's middle, and it moves off it only as little as it takes to stay in the room.
export function railFitTop(
  height: number,
  viewportHeight: number,
  foot = viewportHeight,
  config: RailHeightConfig = RAIL_HEIGHTS[DEFAULT_RAIL_HEIGHT],
): number {
  if (!config.fixed || !config.fit || config.fit === "center") return railTop(height, viewportHeight, foot);
  const slot = railSlot(config, viewportHeight, foot);
  const top = railTop(slot, viewportHeight, foot);
  const spare = Math.max(0, slot - height);
  return config.fit === "top" ? top : top + spare;
}

/// The rail's top in the transcript's viewport: centered on it, as the Codex rail is, then moved as
/// little as it takes to keep the rail inside railRoom. A rail taller than that room (a tiny pane,
/// railHeight) centers on it, inside the view.
export function railTop(height: number, viewportHeight: number, foot = viewportHeight): number {
  const room = railRoom(viewportHeight, foot);
  const centered = Math.round((viewportHeight - height) / 2);
  if (viewportHeight <= 0) return centered;
  if (room.bottom - height >= room.top) return Math.max(room.top, Math.min(centered, Math.floor(room.bottom - height)));
  const view = Math.min(viewportHeight, foot);
  return Math.max(0, Math.min(Math.round((room.top + room.bottom - height) / 2), Math.floor(view - height)));
}

/// The rail's height over a bottom stack that reaches higher than the one its box was laid out for
/// (a composer grown by a draft, a tray or bar opened over the view): the box keeps its top, so the
/// rail does not move with the stack (Leo, 2026-11-01: "the left side scroll rail needs to not really
/// get affected by most other layout things"), and its foot rises with the stack instead, so no tick
/// runs under it (Leo, 2026-11-03: "this left scroll rail prob goes a little bit too far down now").
/// A rail with room to spare under it keeps its height until the stack takes that room; past it the
/// list scrolls in what is left. `restFoot` is the foot the box was laid out for, `liveFoot` the
/// stack's top now, both in the rail's coordinates.
export function railClearHeight(
  height: number,
  top: number,
  viewportHeight: number,
  restFoot: number,
  liveFoot: number,
): number {
  const grown = restFoot - liveFoot;
  if (grown <= 0) return height;
  const clear = Math.floor(railRoom(viewportHeight, liveFoot).bottom - top);
  return Math.max(0, Math.min(height, Math.max(clear, height - Math.ceil(grown))));
}

/// The fade a rail longer than its room draws at an edge with more rows past it: 2.5rem
/// (threadMinimap.css `.acpmux-minimap__list[data-fade-*]`), and at most a quarter of a short rail.
export const RAIL_FADE = 40;
export const railFade = (height: number) => Math.max(0, Math.min(RAIL_FADE, Math.floor(height / 4)));

/// Which of the list's edge fades draw at offset `top`: an edge with more rows past it fades, unless
/// the fade would lie over the band (the prompts on screen), which always draws in full ink.
export function railFades(
  band: { first: number; last: number },
  count: number,
  height: number,
  top: number,
  pitch = ROW_PITCH,
): { top: boolean; bottom: boolean } {
  const fade = railFade(height);
  return {
    top: top > 0 && band.first * pitch - top >= fade,
    bottom: count * pitch - top - height > 1 && (band.last + 1) * pitch - top <= height - fade,
  };
}

/// How deep each edge fade of the list draws, 0 to 1 of its full size: none at the very end, growing
/// with how far the list has scrolled from that end until it is full RAIL_FADE_RAMP fades on, so the
/// rows roll under the edge like a wheel turning (Leo, 2026-11-07: "if you scroll to the very top, there
/// should be no fade. But then as you scroll down, like gradually, there's more and more of a fade on
/// the top edges" and, from the bottom, "the bottom should gradually have that same kind of fade").
export const RAIL_FADE_RAMP = 2;
export function railFadeReach(count: number, height: number, top: number, pitch = ROW_PITCH) {
  const ramp = Math.max(1, railFade(height) * RAIL_FADE_RAMP);
  const reach = (distance: number) => Math.max(0, Math.min(1, distance / ramp));
  return { top: reach(top), bottom: reach(count * pitch - top - height) };
}

/// The transcript's edge fades (conversation.css `--acpmux-fade-*-reach`) the same way: none at either
/// end of the chat, full once the view is TRANSCRIPT_FADE_RAMP px from it.
export const TRANSCRIPT_FADE_RAMP = 96;
export const transcriptFadeReach = (distance: number) =>
  Math.max(0, Math.min(1, Math.round((distance / TRANSCRIPT_FADE_RAMP) * 100) / 100));

/// Where the rail's list scrolls (its `scrollTop`) so the band, the prompts on screen (`first` to
/// `last`), shows whole and clear of the fades: `current` while it already does; else the band's
/// first row a third of the way down, as the Codex rail puts it, moved as little as it takes to show
/// the whole band. In a rail too short for the band and the fades, the fades give way (railFades)
/// and the band still shows whole. A band taller than the rail shows its first row, or its last when
/// it holds the chat's last prompt. A band that holds the chat's last prompt scrolls the list to its
/// end, which draws no bottom fade, so at the bottom of the chat the bottom ticks show lit (Leo
/// 2026-10-22: "it wouldn't show the highlighted bottom ... it just didn't go to the bottom").
export function railScrollTop(
  band: { first: number; last: number },
  count: number,
  height: number,
  current: number,
  pitch = ROW_PITCH,
): number {
  const room = Math.max(0, count * pitch - height);
  if (room === 0) return 0;
  const clamp = (value: number) => Math.max(0, Math.min(room, value));
  // The offsets that show the band whole: with the fades clear of it (the inner pair), or at all.
  // An edge row of the list needs no clearance: the list at that end draws no fade there.
  const highest = band.first * pitch;
  const lowest = (band.last + 1) * pitch - height;
  if (lowest > highest) return clamp(band.last >= count - 1 ? room : highest);
  if (band.last >= count - 1) return room;
  const fade = railFade(height);
  const clearHighest = highest - (band.first > 0 ? fade : 0);
  const clearLowest = lowest + fade;
  const [low, high] = clearLowest <= clearHighest ? [clearLowest, clearHighest] : [lowest, highest];
  if (current >= low && current <= high) return clamp(current);
  return clamp(Math.min(high, Math.max(low, band.first * pitch - height / 3)));
}

/// The card's top for a row centered at `center`: centered on it, kept inside the viewport.
export function cardOffset(center: number, cardHeight: number, viewportHeight: number): number {
  const top = center - cardHeight / 2;
  const max = viewportHeight - EDGE_MARGIN - cardHeight;
  return Math.max(EDGE_MARGIN, Math.min(top, max));
}

/// How long a bookmark jump's smooth scroll takes for `distance` px: about 200 ms for 150 px up to 400 ms
/// for 650 px and more, as the recorded Chromium scrolls took.
export function jumpDuration(distance: number): number {
  const share = Math.min(1, Math.max(0, (Math.abs(distance) - 150) / 500));
  return Math.round(200 + 200 * share);
}

/// How many viewports of a long Jump to latest are glided; the rest is skipped at once.
export const JUMP_GLIDE_VIEWPORTS = 1;

/// Where Jump to latest's glide starts: from `from` when the end is within JUMP_GLIDE_VIEWPORTS,
/// else that far above `target` (below it for a glide up, Jump up's). Gliding the whole way through a long chat mounted every row in
/// between for a frame or two, drawn blank while they measured (Leo, 2026-10-28: "when I click the
/// jump to bottom button, it should be, like, on the in-between. It shouldn't need to be doing that
/// thing"). Skipping the middle draws only rows near the end.
export function jumpGlideStart(from: number, target: number, viewport: number): number {
  const span = Math.max(0, viewport) * JUMP_GLIDE_VIEWPORTS;
  if (target - from > span) return target - span;
  return from - target > span ? target + span : from;
}

/// Each prompt's turn and the reply it previews, by row object: rows are immutable, so a long
/// chat's snapshot hashes and previews only the turns that changed.
const turnsByPrompt = new WeakMap<AcpmuxRow, { turn: MinimapTurn; sessionId: string; reply?: AcpmuxRow }>();

/// Each turn's reply row, for the longer excerpt the card reads only when the pointer moves into it
/// (`replyMore`). Weak by the turn, so a turn that goes takes its entry with it.
const replyRows = new WeakMap<MinimapTurn, AcpmuxRow>();
/// A folded run's turn and its last message's turn, whose reply row the run's card expands to: read
/// through it, so a reply that streams on past its preview (the same turn, and a fold foldIncoming
/// keeps) still reaches the card.
const foldLast = new WeakMap<MinimapTurn, MinimapTurn>();
/// The longer excerpt of a reply row's text, kept while the row's text is the same.
const moreOf = new WeakMap<AcpmuxRow, { text: string; blocks: readonly ReplyBlock[] }>();

/// The longer excerpt of `turn`'s reply that the card shows expanded: bounded (PREVIEW_MORE), read
/// once per reply text, and only for the turn whose card the pointer moved into. A turn with no reply
/// row (an earlier prompt the index names) keeps its own preview.
export function replyMore(turn: MinimapTurn): readonly ReplyBlock[] {
  const row = replyRows.get(foldLast.get(turn) ?? turn);
  const text = row?.text;
  if (!row || !text) return turn.reply;
  const held = moreOf.get(row);
  if (held?.text === text) return held.blocks;
  const blocks = replyPreview(text, PREVIEW_MORE);
  moreOf.set(row, { text, blocks });
  return blocks;
}

type CardState = { metadata: MinimapTurnMetadata; files: ReadonlySet<string> };
type CardContribution = {
  version: number;
  shape: string;
  before?: CardState;
  state: CardState;
  paths?: readonly string[];
};
// Contributions join during the existing row walk. An unchanged row and prefix reuse the whole
// state, including its sets. turnView recreates live activity wrappers: source id/version, rather
// than the wrapper's identity, keeps those contributions stable across reply tokens. Each prompt
// owns one entry per row, replaced on revision; releasing the prompt releases the cache.
const cardStates = new WeakMap<AcpmuxRow, Map<string, CardContribution>>();
const noFiles: ReadonlySet<string> = new Set();

function cardState(prompt: AcpmuxRow, row: AcpmuxRow, before?: CardState): CardState {
  let contributions = cardStates.get(prompt);
  if (!contributions) cardStates.set(prompt, (contributions = new Map()));
  const previous = contributions.get(row.id);
  // Live runs and an ended turn's merged edits use different version arithmetic; the same numeric
  // revision can name both. Their drawn shape separates those contributions without reading items.
  const shape = `${row.kind}:${row.ended ?? ""}:${row.foldRun ?? ""}:${row.settled ?? ""}`;
  const cached = previous?.version === row.version && previous.shape === shape ? previous : undefined;
  if (cached && cached.before === before) return cached.state;
  let state = before ?? {
    metadata: {
      at: row.at,
      links: [],
      // An app or persona label (`[from Muse]`), a Chief or a person names its own sender; the
      // session it came through never replaces that name, so such a card keeps its "From <name>"
      // line (IncomingMessageCard.tsx looks no chat up for these either).
      ...(prompt.incoming?.kind === "message" &&
        !prompt.incoming.message.app &&
        !prompt.incoming.message.chief &&
        !prompt.incoming.message.fromPerson && {
          sender: {
            name: prompt.incoming.message.name,
            sessionId: prompt.incoming.message.sessionId,
            relation: prompt.incoming.message.relation,
          },
        }),
    },
    files: noFiles,
  };
  let metadata = state.metadata;
  let files = state.files;
  // A link discovered in a still-streaming reply is not stable yet. Read only its bounded prefix
  // once it finishes; prompts are immutable and the row cache reads their links once.
  if (!before || (row.kind === "assistant" && !row.streaming)) {
    const links = [...(row.text ?? "").slice(0, METADATA_TEXT_LIMIT).matchAll(PR_LINK)].map((match) => match[0]);
    const added = links.filter((link) => !metadata.links.includes(link));
    if (added.length) metadata = { ...metadata, links: [...metadata.links, ...new Set(added)] };
  }
  let paths = cached?.paths;
  if (row.kind === "activity") {
    if (!paths) {
      paths = (row.items ?? []).flatMap((item) => item.tool?.diffs?.map((diff) => diff.canonical ?? diff.path) ?? []);
    }
    if (paths.some((path) => !files.has(path))) {
      files = new Set([...files, ...paths]);
      metadata = { ...metadata, fileCount: files.size };
    }
  }
  const failure = row.error || row.delivery?.error || row.delivery?.reason;
  const failed =
    row.failed ||
    row.delivery?.state === "failed" ||
    (row.kind === "turnSummary" && (row.status === "failed" || row.status === "error"));
  if (row.kind === "turnSummary" || (!before && (failure || failed)))
    metadata = {
      ...metadata,
      ...(row.durationMs !== undefined && { durationMs: row.durationMs }),
      ...(row.toolCount !== undefined && { toolCount: row.toolCount }),
      ...(failed && { failed: true }),
      ...(failure && { failure }),
    };
  if (metadata !== state.metadata || files !== state.files) state = { metadata, files };
  contributions.set(row.id, { version: row.version, shape, before, state, paths });
  return state;
}

/// What a turn's tick on the rail shows: its prompt, by key. A tick changes only when its prompt
/// does, not when the reply it previews streams on.
export type MinimapTick = Pick<MinimapTurn, "key" | "id" | "prompt" | "from" | "members">;

/// Who sent a prompt that is not the person's (conversation/incomingMessage.ts): another session's
/// message, or acpmux's inbox notice of several. The rail keeps their ticks, set apart from the
/// person's own prompts (Leo, 2026-10-27: "Messages sent from other sessions, like do they really
/// need to be forming a part of the side area? Like shouldn't they be designated as like a special
/// sort of thing?").
export function promptSender(row: AcpmuxRow): string | undefined {
  const incoming = row.incoming;
  if (incoming?.kind === "message") return senderName(incoming.message.name) || undefined;
  if (incoming?.kind === "inbox") return inboxCounts(incoming.notice).senders.join(", ") || undefined;
  return undefined;
}

/// A turn's prompt as its tick shows it: another agent's message without the broker's label around
/// it (conversation/relayEnvelope.ts), the person's as written.
function promptText(row: AcpmuxRow): string {
  const text = (row.text ?? "").trim();
  return row.incoming?.kind === "message" ? withoutRelayLabelOfMessage(text).trim() : text;
}

/// The turns of `rows`, the ticks they draw, and the rows they were read from.
export type MinimapTurns = {
  rows: readonly AcpmuxRow[];
  sessionId: string;
  /// Where the turns' row numbering starts: a turn's row index is `slot - base` (`turnRow`).
  base: number;
  turns: readonly MinimapTurn[];
  ticks: readonly MinimapTick[];
  /// Prompts indexed by the rail but not materialized in the transcript yet.
  earlierRows?: readonly AcpmuxRow[];
  /// The loaded portion is kept separately so prepending indexed prompts never changes the
  /// incremental O(changed rows) work for a streamed reply.
  loadedTurns?: readonly MinimapTurn[];
  loadedTicks?: readonly MinimapTick[];
  loadedStart?: number;
  earlierTurns?: readonly MinimapTurn[];
  /// Historical prompts known only by count. They are not materialized in `turns` or `ticks`.
  pendingCount?: number;
  /// The list the next changed turns are written into (the one before `turns`), never `turns`.
  spare?: MinimapTurn[];
};

/// A turn's row index in a reading whose numbering starts at `base`, or -1 for a prompt no row holds.
export const turnRow = (base: number, turn: Pick<MinimapTurn, "slot">): number =>
  turn.slot === undefined ? -1 : turn.slot - base;

/// For a list the next turns are written into, the list whose first `same` turns it holds.
const agreed = new WeakMap<readonly MinimapTurn[], { list: readonly MinimapTurn[]; same: number }>();

/// Where a rows snapshot first differs (by object) from the one before it, as the transcript finds
/// it once per snapshot for everything that reads the rows (VirtualTranscript's arriving rows): the
/// rows before `from` in `rows` are the rows of `base`.
export type RowsChange = { base: readonly AcpmuxRow[]; rows: readonly AcpmuxRow[]; from: number };
const EMPTY_EARLIER_ROWS: readonly AcpmuxRow[] = [];

/// The transcript's turns. A turn that ends before the first row that differs from
/// `previous.rows` (by object) is kept, and `turns` stays `previous.turns` when every turn is.
/// `ticks` stays `previous.ticks` while the prompts are the same, so a token streaming into a reply
/// leaves the rail's ticks alone (ThreadMinimap draws them from `ticks`). Only the turns from the
/// first changed one on are read and compared: the ones before it are the previous ones.
///
/// `change`, when it is the step from `previous.rows` to `rows`, gives where they first differ, so a
/// streamed token reads only the live turn's rows, however long the chat (#24058 review round 4).
/// Without it (another session, a first read, a step the transcript did not see) the rows are
/// compared from the start.
///
/// `previous` is left as it was: React can render with the next rows and drop that render, and the
/// committed result must still be the rows it shows (#24058 review round 6). Changed turns go into
/// `previous.spare`, the list before `previous.turns`, which holds every turn up to where the two
/// last differed, so a streamed token writes the live turn alone and copies none of the others. The
/// result before `previous` is spent: pass the committed result, or one read from it.
export function minimapTurns(
  rows: readonly AcpmuxRow[],
  sessionId = "",
  previous?: MinimapTurns,
  change?: RowsChange,
  earlierRows: readonly AcpmuxRow[] = EMPTY_EARLIER_ROWS,
  promptCount = 0,
  /// Read every row from the first, never only a page above them (`keptAfterHead`).
  whole = false,
): MinimapTurns {
  const prior = previous?.sessionId === sessionId ? previous : undefined;
  const reuse = prior
    ? {
        ...prior,
        turns: prior.loadedTurns ?? prior.turns.filter((turn) => turn.slot !== undefined),
        ticks: prior.loadedTicks ?? prior.ticks.filter((_, index) => prior.turns[index]?.slot !== undefined),
      }
    : undefined;
  const was = reuse?.base ?? 0;
  let from = 0;
  if (reuse && change && change.base === reuse.rows && change.rows === rows) from = change.from;
  else if (reuse) while (from < rows.length && from < reuse.rows.length && rows[from] === reuse.rows[from]) from += 1;
  // A kept turn's rows all come before `from`: the next turn's prompt is before it (a row
  // inserted at that prompt's index joins the turn before). The turns are in row order: the last
  // turn that starts before `from` is the first one read again.
  let keep = 0;
  if (reuse) {
    let low = 0;
    let high = reuse.turns.length;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (reuse.turns[middle]!.slot! - was < from) low = middle + 1;
      else high = middle;
    }
    keep = Math.max(0, Math.min(reuse.turns.length - 1, low - 1));
  }
  // The turns read again, from `keep` on. The ones before are `reuse.turns`' own, never copied.
  const tail: MinimapTurn[] = [];
  let user: AcpmuxRow | undefined;
  let userIndex = 0;
  let reply: AcpmuxRow | undefined;
  let details: CardState | undefined;
  /// The numbering of this reading's rows: the last reading's, less the rows a page put above them.
  let base = was;
  const close = () => {
    if (!user) return;
    const kept = turnsByPrompt.get(user);
    const same = kept && kept.sessionId === sessionId && kept.turn.slot === userIndex + base;
    const nextMetadata = details?.metadata;
    const sameReply =
      same &&
      (kept.reply === reply ||
        (reply?.text && kept.reply?.text && samePreview(kept.turn.reply, replyPreview(reply.text))));
    if (sameReply && kept.turn.metadata === nextMetadata) {
      // A reply streamed on past its preview (replyPreview stops once the preview is full): the
      // turn is the same, so the list of turns can be too.
      kept.reply = reply;
      if (reply) replyRows.set(kept.turn, reply);
      tail.push(kept.turn);
    } else {
      const turn: MinimapTurn = {
        slot: userIndex + base,
        id: user.id,
        key: turnKey(sessionId, user),
        // Keep explicit prompt line breaks for the hover card; its CSS clamps the title without
        // changing what the person wrote. Spaces are normalized by white-space: pre-line there.
        prompt: promptText(user),
        ...withSender(user),
        reply: sameReply ? kept.turn.reply : reply?.text ? replyPreview(reply.text) : [],
        metadata: nextMetadata,
      };
      turnsByPrompt.set(user, { turn, sessionId, reply });
      if (reply) replyRows.set(turn, reply);
      tail.push(turn);
    }
    user = undefined;
    reply = undefined;
    details = undefined;
  };
  // A page of older history above the rows (or rows taken from their head): the turns from the first
  // one that starts after it are the last reading's, the same objects, and only the rows above that
  // turn's prompt are read (rowsDelta.ts: the rows after the page are the same objects). The page
  // moves the numbering's start (`base`), not the turns.
  const head = reuse && !whole && from === 0 ? keptAfterHead(reuse.turns, reuse.rows, rows, was) : undefined;
  if (head) base = was - head.by;
  const start = keep < (reuse?.turns.length ?? 0) ? reuse!.turns[keep]!.slot! - was : 0;
  const stop = head ? head.at : rows.length;
  for (let index = head ? 0 : reuse && keep > 0 ? start : 0; index < stop; index += 1) {
    const row = rows[index]!;
    // A "Worked for" that folds its turn's prompt (other agents' messages, conversation/turns.ts
    // `shapedTurn`) starts the turn in the prompt's place, open or closed; the prompt's copy the
    // open fold draws under it starts none. The turn keeps its tick, its key and its prompt.
    const folded = row.foldedPrompt;
    // A steer goes on with its turn (turnStart.ts): it starts no minimap turn.
    if (folded || (opensTurn(row) && !(user && isFoldedPrompt(row, user, userIndex, rows)))) {
      close();
      user = folded ?? row;
      userIndex = index;
      details = cardState(user, user);
    } else if (user) {
      if (!reply && row.kind === "assistant" && row.text) {
        reply = row;
        details = cardState(user, row, details);
      }
      if (row.kind === "activity" || row.kind === "turnSummary") details = cardState(user, row, details);
    }
  }
  // The kept turn's prompt still opens a turn after the page's rows (not the fold's copy of the
  // page's last prompt): the page's last turn ends there. Else every row is read.
  const headHolds =
    head !== undefined &&
    (rows[head.at]!.foldedPrompt !== undefined ||
      (opensTurn(rows[head.at]!) && !(user && isFoldedPrompt(rows[head.at]!, user, userIndex, rows))));
  close();
  const old = reuse?.turns;
  const oldTicks = reuse?.ticks;
  const length = keep + tail.length;
  let sameTurns = old !== undefined && old.length === length;
  let sameTicks = oldTicks !== undefined && oldTicks.length === length;
  for (let at = 0; at < tail.length && (sameTurns || sameTicks); at += 1) {
    const turn = tail[at]!;
    if (old?.[keep + at] !== turn) sameTurns = false;
    const tick = oldTicks?.[keep + at];
    // A tick keeps its key (its turn's, or that and its row: ticksOf) while its turn does.
    if (
      (tick?.key !== turn.key && tick?.key !== repeatKey(turn)) ||
      tick.prompt !== turn.prompt ||
      tick.id !== turn.id ||
      tick.from !== turn.from
    )
      sameTicks = false;
  }
  // Changed turns go into the spare list, never into `old`: it holds `old`'s turns up to where the
  // two last differed, so a streamed token whose reply preview is still filling writes the live turn
  // alone, not a copy of every turn (#24058 review round 5), and `previous` stays the committed rows'
  // (round 6). A dropped render wrote only the spare, and its agreement says how far it still holds.
  // The indexed prompts older than the held rows go first, as turns with no row (no slot), so the
  // rail lays out every turn from the first frame. The combined list is a new array whenever the
  // earlier or the loaded turns change, never one a committed result still holds: the loaded turns'
  // own lists stay `spare`'s alone. With no earlier prompts the loaded lists are the result's.
  const withEarlier = (
    loadedTurns: readonly MinimapTurn[],
    loadedTicks: readonly MinimapTick[],
    spare?: MinimapTurn[],
  ): MinimapTurns => {
    const result = { rows, sessionId, base, loadedTurns, loadedTicks, ...(spare ? { spare } : {}) };
    // The prompts the count names that neither the rows nor the index hold yet. They draw as resting
    // ticks above the held ones, so the rail has its final length and every tick its final row on the
    // first frame; the index or a page then names them in place (Leo, 2026-11-03: "mostly i just
    // don't like it when the thing shifts and whatnot trying to center itself").
    const pending = Math.max(0, promptCount - earlierRows.length - loadedTurns.length);
    if (!earlierRows.length)
      return { ...result, turns: loadedTurns, ticks: loadedTicks, loadedStart: 0, pendingCount: pending };
    const sameEarlier = prior?.earlierRows === earlierRows && prior.earlierTurns !== undefined;
    if (sameEarlier && prior!.loadedTurns === loadedTurns && prior!.loadedTicks === loadedTicks)
      return { ...prior!, ...result, pendingCount: pending };
    const earlier = sameEarlier
      ? prior!.earlierTurns!
      : earlierRows.map((row): MinimapTurn => ({
          id: row.id,
          key: turnKey(sessionId, row),
          prompt: promptText(row),
          ...withSender(row),
          reply: [],
        }));
    const turns = [...earlier, ...loadedTurns];
    return {
      ...result,
      turns,
      // A token streaming into a reply leaves the prompts, and so the ticks, as they were.
      ticks: sameEarlier && prior!.loadedTicks === loadedTicks ? prior!.ticks : ticksOf(turns, prior?.ticks),
      earlierRows,
      earlierTurns: earlier,
      pendingCount: pending,
      loadedStart: earlier.length,
    };
  };
  if (head) {
    if (!headHolds) return minimapTurns(rows, sessionId, previous, undefined, earlierRows, promptCount, true);
    // The page's turns, then the last reading's from the first one after the page: the same objects,
    // put behind the page's in one copy of the list, and the same ticks behind the page's (pageTicks).
    const kept = reuse!.turns;
    const list = tail.concat(kept.slice(head.first));
    notePage(list, tail.length, kept, head.first);
    return withEarlier(list, pageTicks(tail, oldTicks!, head.first));
  }
  if (!old) {
    const loaded = ticksOf(tail, oldTicks);
    return withEarlier(tail, loaded);
  }
  if (sameTurns) return withEarlier(old, sameTicks ? oldTicks! : ticksOf(old, oldTicks), reuse!.spare);
  let list = reuse!.spare ?? [];
  const agreement = agreed.get(list);
  const agrees = agreement?.list === old ? Math.min(agreement.same, keep) : 0;
  // A spare that agrees with none of `old` (the first token after a page, whose list was a new one)
  // is a new copy of `old`'s kept turns, made in one native copy, not a walk over every turn.
  if (agrees === 0) list = old.slice(0, keep);
  else {
    for (let at = agrees; at < keep; at += 1) list[at] = old[at]!;
    list.length = keep;
    // Written in place: the fold made from it holds the turns it had (foldIncoming's cache is keyed
    // by the list and the ticks' runs, which a streamed token leaves the same), and a page it was made
    // as would fold its kept part from the turns before that page.
    foldedLists.delete(list);
    pages.delete(list);
  }
  for (const turn of tail) list.push(turn);
  agreed.set(list, { list: old, same: keep });
  agreed.set(old, { list, same: keep });
  const loaded = sameTicks ? oldTicks! : ticksOf(list, oldTicks);
  return withEarlier(list, loaded, old as MinimapTurn[]);
}

/// Where the last reading's turns go on after a page of older history above its rows (or rows taken
/// from their head): `first`, its first turn whose prompt is after the rows that changed, and every
/// one after it, are the same turns `by` rows later, from row `at` of `rows` on. O(log turns).
/// `base` is the last reading's.
function keptAfterHead(
  turns: readonly MinimapTurn[],
  rowsBefore: readonly AcpmuxRow[],
  rows: readonly AcpmuxRow[],
  base: number,
): { first: number; at: number; by: number } | undefined {
  if (!rowsBefore.length || rowsBefore === rows) return undefined;
  const delta = rowsDelta(rowsBefore, rows);
  if (delta.from !== 0 || delta.baseEnd >= rowsBefore.length) return undefined;
  let low = 0;
  let high = turns.length;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if (turns[middle]!.slot! - base < delta.baseEnd) low = middle + 1;
    else high = middle;
  }
  if (low >= turns.length) return undefined;
  const by = delta.end - delta.baseEnd;
  return { first: low, at: turns[low]!.slot! - base + by, by };
}

/// A rail list that is a page's items followed by the last list's from `from` on: its first `front`
/// items are the page's, the rest `kept`'s own (by reference). Set by the page path (minimapTurns)
/// for its turns and ticks, so the passes over them (foldIncoming, hasIncoming, the key maps) read
/// the page alone and reuse what they read of `kept`. The hint keeps only a weak reference so a
/// sequence of older pages cannot retain every prior list after the render drops them.
type Page<T> = { kept: readonly T[]; front: number; from: number };
type PageHint<T> = { kept: WeakRef<readonly T[]>; front: number; from: number };
const pages = new WeakMap<readonly object[], PageHint<object>>();
function notePage<T extends object>(list: readonly T[], front: number, kept: readonly T[], from: number): void {
  pages.set(list, { kept: new WeakRef(kept), front, from });
}
function pageOf<T extends object>(list: readonly T[]): Page<T> | undefined {
  const hint = pages.get(list);
  if (!hint) return undefined;
  const kept = hint.kept.deref();
  return kept ? { kept: kept as readonly T[], front: hint.front, from: hint.from } : undefined;
}

/// The ticks of a page's turns (`turns`) put in front of `previous` from `first` on, as ticksOf
/// would make them for the whole list, reading only the page: the ticks after it keep their keys and
/// stay the same objects (a tick keeps the key it had), and a page tick takes its own tick's key from
/// before (the rows the page read again), else its turn's key unless a tick has it, else its repeat key.
function pageTicks(turns: readonly MinimapTurn[], previous: readonly MinimapTick[], first: number): MinimapTick[] {
  const had = new Map<string, MinimapTick>();
  for (let at = 0; at < first; at += 1) had.set(previous[at]!.id, previous[at]!);
  const taken = new Set<string>();
  const isTaken = (key: string) => taken.has(key) || (keyIndexOf(previous, key) ?? -1) >= first;
  const keys: (string | undefined)[] = [];
  turns.forEach((turn, index) => {
    const key = had.get(turn.id)?.key;
    if (key === undefined || (key !== turn.key && key !== repeatKey(turn)) || isTaken(key)) return;
    keys[index] = key;
    taken.add(key);
  });
  const front = turns.map((turn, index): MinimapTick => {
    let key = keys[index];
    if (key === undefined) {
      key = isTaken(turn.key) ? repeatKey(turn) : turn.key;
      taken.add(key);
    }
    const tick = had.get(turn.id);
    return tick && tick.key === key && tick.prompt === turn.prompt && tick.from === turn.from
      ? tick
      : { key, id: turn.id, prompt: turn.prompt, ...(turn.from !== undefined ? { from: turn.from } : {}) };
  });
  const ticks = front.concat(previous.slice(first));
  notePage(ticks, front.length, previous, first);
  keysInFront(ticks, front.length, previous);
  return ticks;
}

/// Whether `row` is the open fold's copy of `user`, the prompt the "Worked for" at `rows[at]` folds:
/// the prompt itself, or a delivery its inbox notice draws as (laneNoticeBatches.ts).
const isFoldedPrompt = (row: AcpmuxRow, user: AcpmuxRow, at: number, rows: readonly AcpmuxRow[]) =>
  rows[at]?.foldedPrompt === user && (row.id === user.id || row.inboxSource === user.id);

/// A turn's `from`, only when it has one, so a person's turn keeps the shape it had.
function withSender(row: AcpmuxRow): Pick<MinimapTurn, "from"> {
  const from = promptSender(row);
  return from !== undefined ? { from } : {};
}

/// A turn's key: its prompt's promptId, which the row keeps from the moment this pane sends it
/// (`local-<promptId>`, its delivery's) through acpmux's echo (`user-<seq>`) and every later read of
/// the history (the `user_message` record's), else its row id. Never the prompt's text, which the
/// row can show differently once more is known (a sender's address line, incomingMessage.ts): the
/// tick stays one element and a jump or step that looks a turn up by key still finds it (Leo
/// 2026-10-25: "my latest prompt that I sent in ... should be able to go in at the bottom as well").
///
/// A send that failed keys on its row: acpmux may still have taken it (a send that timed out), and
/// the failed row stays beside acpmux's echo of it, anywhere in the list once the log is read again,
/// so only the echo holds the promptId and every tick's key is its own.
export function turnKey(sessionId: string, user: AcpmuxRow): string {
  const promptId = user.promptId ?? (user.delivery?.state === "failed" ? undefined : user.delivery?.promptId);
  return `${sessionId}#${promptId ? `prompt-${promptId}` : user.id}`;
}

/// Whether two reply previews are the same blocks and spans.
function samePreview(a: readonly ReplyBlock[], b: readonly ReplyBlock[]): boolean {
  if (a.length !== b.length) return false;
  return a.every((block, index) => {
    const other = b[index]!;
    return (
      block.kind === other.kind &&
      block.spans.length === other.spans.length &&
      block.spans.every(
        (span, at) =>
          span.text === other.spans[at]!.text &&
          !!span.bold === !!other.spans[at]!.bold &&
          !!span.code === !!other.spans[at]!.code,
      )
    );
  });
}

/// A tick's key when its turn's key is already taken: the turn's key and its row id.
const repeatKey = (turn: Pick<MinimapTurn, "key" | "id">) => `${turn.key}#${turn.id}`;

/// Each turn's tick, the previous one where its prompt is the same. Every tick's key is its own (the
/// list's key, and the rail's focus, hover and card maps), and a tick keeps the key it had: two turns
/// can share a key (a retried send beside acpmux's echo of it, one promptId), and the one that had it
/// first keeps it wherever the other arrives (an older echo read in above it); the other keys on its
/// row too. Built when the ticks change (a new prompt, older turns), never per token.
function ticksOf(turns: readonly MinimapTurn[], previous: readonly MinimapTick[] = []): MinimapTick[] {
  const had = new Map(previous.map((tick) => [tick.id, tick.key]));
  const keys: (string | undefined)[] = [];
  const taken = new Set<string>();
  // The keys the ticks already had, first.
  turns.forEach((turn, index) => {
    const key = had.get(turn.id);
    if (key === undefined || (key !== turn.key && key !== repeatKey(turn)) || taken.has(key)) return;
    keys[index] = key;
    taken.add(key);
  });
  const ticks = turns.map((turn, index) => {
    let key = keys[index];
    if (key === undefined) {
      key = taken.has(turn.key) ? repeatKey(turn) : turn.key;
      taken.add(key);
    }
    const tick = previous[index];
    return tick && tick.key === key && tick.prompt === turn.prompt && tick.id === turn.id && tick.from === turn.from
      ? tick
      : { key, id: turn.id, prompt: turn.prompt, ...(turn.from !== undefined ? { from: turn.from } : {}) };
  });
  // Every tick's place by key, while this pass walks them anyway: a page then adds only its own.
  indexKeys(ticks);
  return ticks;
}

/// The turn the reader is in: the last prompt above a third of the way down the viewport.
/// A row's layout top by index, undefined past the rows (an estimate's `tops[index]`, or a
/// placement's index read for just the rows asked: the rail reads a few turns, never every row).
export type RowTops = (index: number) => number | undefined;

/// RowTops over a placed layout's geometry.
export const rowTopsOf =
  (geometry: { count: number; topAt: (index: number) => number }): RowTops =>
  (index) =>
    index >= 0 && index < geometry.count ? geometry.topAt(index) : undefined;

/// The rail's turns as the band reads them: how many, and each one's prompt row (RailRows `rowAt`).
export type TurnRows = { readonly length: number; rowAt(index: number): number };

export function currentTurn(
  turns: TurnRows,
  tops: RowTops,
  scrollTop: number,
  viewportHeight: number,
  firstLoaded = 0,
): number {
  if (firstLoaded >= turns.length) return 0;
  const anchor = scrollTop + viewportHeight / 3;
  let low = 0;
  let high = turns.length;
  low = firstLoaded;
  while (low < high) {
    const middle = (low + high) >>> 1;
    if ((tops(turns.rowAt(middle)) ?? 0) <= anchor) low = middle + 1;
    else high = middle;
  }
  return Math.max(firstLoaded, low - 1);
}

/// The turns on screen, first to last, as the Codex rail's IntersectionObserver sees them. Codex
/// observes each turn's block, which starts LANDING_OFFSET (35 px) above its prompt's bubble (a jump
/// puts the block's top at the view's top and the bubble 35 px down), with a -16 px top margin. So a
/// turn stops counting once the next prompt's bubble is within 35 + 16 px of the top: a prompt just
/// jumped to is the first lit turn, not the one above it. A bubble draws THREAD_PADDING_TOP below its
/// layout top, so that is a layout top at or above `scrollTop + LANDING_OFFSET`. At the bottom a turn
/// counts once its bubble is on screen: our turns have no block above the bubble to show first.
export function visibleTurns(
  turns: TurnRows,
  tops: RowTops,
  totalHeight: number,
  scrollTop: number,
  viewportHeight: number,
  firstLoaded = 0,
): { first: number; last: number } {
  if (firstLoaded >= turns.length) return { first: 0, last: 0 };
  const bottom = scrollTop + viewportHeight - THREAD_PADDING_TOP;
  const first = currentTurn(turns, tops, scrollTop + LANDING_OFFSET, 0, firstLoaded);
  let last = first;
  while (last + 1 < turns.length && (tops(turns.rowAt(last + 1)) ?? totalHeight) < bottom) last += 1;
  return { first, last };
}

/// The scroll offset that lands a turn's prompt row `row` (its images, else its bubble) LANDING_OFFSET
/// below the viewport's top.
export function turnScrollTop(row: number, tops: RowTops): number {
  return Math.max(0, THREAD_PADDING_TOP + (tops(row) ?? 0) - LANDING_OFFSET);
}

/// The start of a reply as blocks with bold/code spans; fenced code, heading marks and link targets drop.
export function replyPreview(markdown: string, limits: PreviewLimits = PREVIEW): ReplyBlock[] {
  const { blocks: maxBlocks, chars: maxChars } = limits;
  const blocks: ReplyBlock[] = [];
  let chars = 0;
  let fenced = false;
  let paragraph: string[] = [];
  const push = (kind: ReplyBlock["kind"], text: string) => {
    if (blocks.length >= maxBlocks || chars >= maxChars) return;
    const spans = inlineSpans(text.slice(0, maxChars - chars));
    if (!spans.length) return;
    chars += spans.reduce((sum, span) => sum + span.text.length, 0);
    blocks.push({ kind, spans });
  };
  const flush = () => {
    if (paragraph.length) push("paragraph", paragraph.join(" "));
    paragraph = [];
  };
  // A streaming reply previews again on every token: stop reading once the preview is full, and
  // read line by line instead of splitting the whole reply.
  for (let start = 0; start <= markdown.length;) {
    if (blocks.length >= maxBlocks || chars >= maxChars) break;
    const newline = markdown.indexOf("\n", start);
    const end = newline < 0 ? markdown.length : newline;
    const line = markdown.slice(start, end).trim();
    start = end + 1;
    if (/^(```|~~~)/.test(line)) {
      flush();
      fenced = !fenced;
      continue;
    }
    if (fenced) continue;
    if (!line || /^([-*_])\1{2,}$/.test(line) || line.startsWith("|")) {
      flush();
      continue;
    }
    const item = /^(?:[-*+]|\d+[.)])\s+(.*)$/.exec(line);
    if (item) {
      flush();
      push("item", item[1]);
      continue;
    }
    const heading = /^#{1,6}\s+(.*)$/.exec(line);
    if (heading) {
      flush();
      push("paragraph", heading[1]);
      continue;
    }
    paragraph.push(line.replace(/^>\s?/, ""));
  }
  flush();
  return blocks;
}

function inlineSpans(text: string): ReplySpan[] {
  const plain = (value: string) =>
    value.replace(/!?\[([^\]]*)\]\([^)]*\)/g, "$1").replace(/(^|[^\w*])[*_]([^*_\s][^*_]*?)[*_](?=[^\w*]|$)/g, "$1$2");
  const spans: ReplySpan[] = [];
  const add = (value: string, bold: boolean, code = false) => {
    const clean = code ? value : plain(value);
    if (!clean) return;
    const last = spans.at(-1);
    if (last && last.bold === bold && !!last.code === code) last.text += clean;
    else spans.push({ text: clean, bold, ...(code && { code: true }) });
  };
  const tokens = /(`+)(.*?)\1|(\*\*|__)(.+?)\3/g;
  let at = 0;
  for (let match = tokens.exec(text); match; match = tokens.exec(text)) {
    add(text.slice(at, match.index), false);
    add(match[1] ? match[2] : match[4], !match[1], !!match[1]);
    at = match.index + match[0].length;
  }
  add(text.slice(at), false);
  return spans;
}

/// The rail's view of `turns` and `ticks` with each run of other chats' messages next to each other
/// (two or more held turns with a sender, model.ts `promptSender`) folded into one tick (Leo,
/// 2026-11-03: "i've always been on the fence about messages from other chats showing up in that
/// prompt jump scroll rail individual elements"; incoming.experiment.ts). The folded tick is its
/// first message's: its key, row and jump target, so it stays the same element as more messages
/// join the run, and a bookmark on it marks that first message (ThreadMinimap `groupMarks`). Its
/// card previews the run's last reply. Turns read from the prompt index (not held yet, index -1)
/// are never folded, so `loadedStart` stays as it was.
///
/// Built per change of `ticks` (a new prompt, older turns), never per streamed token: the run
/// boundaries are read from the ticks, and with no run to fold both lists are returned as they are.
/// With runs, a token rebuilds the turn list (one entry per tick) and reuses each folded turn while
/// its members are the same objects. A page of older turns (minimapTurns' page path) folds only its
/// own turns and the run it may join: past the first tick of the last reading that is no other chat's
/// message, the fold is the last one's, the same list from there on.
export function foldIncoming(
  turns: readonly MinimapTurn[],
  ticks: readonly MinimapTick[],
  loadedStart = 0,
): { turns: readonly MinimapTurn[]; ticks: readonly MinimapTick[] } {
  const runs = incomingRuns(ticks, loadedStart);
  if (runs.ticks === ticks) return { turns, ticks };
  const held = foldedLists.get(turns);
  if (held?.runs === runs) return held.folded;
  const folded = { turns: pageFoldedTurns(turns, runs) ?? foldTurns(turns, rangesOf(ticks, runs)), ticks: runs.ticks };
  foldedLists.set(turns, { runs, folded });
  return folded;
}

/// The folded turns of `turns` over `ranges` (runs of its ticks, in order).
function foldTurns(turns: readonly MinimapTurn[], ranges: readonly (readonly [number, number])[], end = turns.length) {
  const folded: MinimapTurn[] = [];
  let at = 0;
  for (const [start, stop] of ranges) {
    for (; at < start; at += 1) folded.push(turns[at]!);
    folded.push(foldedTurn(turns.slice(start, stop)));
    at = stop;
  }
  for (; at < end; at += 1) folded.push(turns[at]!);
  return folded;
}

/// The last folded lists made from a turn list, and the ticks' runs they were made with.
const foldedLists = new WeakMap<
  readonly MinimapTurn[],
  { runs: Runs; folded: { turns: readonly MinimapTurn[]; ticks: readonly MinimapTick[] } }
>();

/// A page's folded turns: its own folded, then the last reading's from the same place its ticks
/// took theirs (`Runs.page`). Undefined when the turns are not that page's or the last fold is gone.
function pageFoldedTurns(turns: readonly MinimapTurn[], runs: Runs): MinimapTurn[] | undefined {
  const page = runs.page;
  const turnsPage = pageOf(turns);
  const tickPage = page && pageOf(page.ticks);
  if (!page || !turnsPage || !tickPage || turnsPage.front !== tickPage.front || turnsPage.from !== tickPage.from)
    return undefined;
  const beforeRuns = page.before.deref();
  if (!beforeRuns) return undefined;
  const before =
    beforeRuns.ticks === tickPage.kept
      ? turnsPage.kept
      : foldedLists.get(turnsPage.kept)?.runs === beforeRuns
        ? foldedLists.get(turnsPage.kept)!.folded.turns
        : undefined;
  if (!before) return undefined;
  return foldTurns(turns, page.ranges, page.end).concat(before.slice(page.at));
}

/// Whose prompts the rail shows, picked from its right-click menu (Leo, 2026-11-07: "when you
/// right-click the left scroll rail, you should be able to ... filter out the other agent messages to
/// only your own, or filtering out your own to only the agent messages"): every prompt, the person's
/// own, or only other agents' messages (a tick with a sender, promptSender).
export type RailFilter = "all" | "mine" | "agents";

/// The turns and ticks a filter keeps, in order, and where the loaded ones now start (`loadedStart`
/// counts the earlier, indexed turns kept before it). Pending ticks are not here: they have no sender
/// yet, so a filtered rail draws none (ThreadMinimap).
export function filterTurns(
  turns: readonly MinimapTurn[],
  ticks: readonly MinimapTick[],
  loadedStart: number,
  filter: RailFilter,
): { turns: readonly MinimapTurn[]; ticks: readonly MinimapTick[]; loadedStart: number } {
  if (filter === "all") return { turns, ticks, loadedStart };
  const keptTurns: MinimapTurn[] = [];
  const keptTicks: MinimapTick[] = [];
  let start = 0;
  for (let at = 0; at < ticks.length; at += 1) {
    if ((ticks[at]!.from !== undefined) !== (filter === "agents")) continue;
    if (at < loadedStart) start += 1;
    keptTurns.push(turns[at]!);
    keptTicks.push(ticks[at]!);
  }
  return { turns: keptTurns, ticks: keptTicks, loadedStart: start };
}

/// The runs of a tick list and its folded ticks (`ticks` itself when nothing folds). `ranges` (each
/// run's start and end) is read lazily for a page's list, whose folded ticks came from its own runs
/// (`page.ranges`, up to `page.end`) and the last list's from `page.at` of its folded ticks on.
type Runs = {
  loadedStart: number;
  ticks: readonly MinimapTick[];
  ranges?: [number, number][];
  page?: {
    ticks: readonly MinimapTick[];
    before: WeakRef<Runs>;
    ranges: [number, number][];
    end: number;
    at: number;
  };
};
const runsByTicks = new WeakMap<readonly MinimapTick[], Runs>();

/// The runs of two or more held ticks with a sender next to each other, and the folded ticks.
function incomingRuns(ticks: readonly MinimapTick[], loadedStart: number): Runs {
  const held = runsByTicks.get(ticks);
  if (held && held.loadedStart === loadedStart) return held;
  const result = (loadedStart === 0 && pageRuns(ticks)) || allRuns(ticks, loadedStart);
  runsByTicks.set(ticks, result);
  return result;
}

const rangesOf = (ticks: readonly MinimapTick[], runs: Runs) =>
  (runs.ranges ??= runsIn(ticks, runs.loadedStart, ticks.length));

/// The runs in `ticks` from `start` to `end`, which no run crosses.
function runsIn(ticks: readonly MinimapTick[], start: number, end: number): [number, number][] {
  const ranges: [number, number][] = [];
  for (let at = start; at < end;) {
    if (ticks[at]!.from === undefined) {
      at += 1;
      continue;
    }
    let stop = at + 1;
    while (stop < end && ticks[stop]!.from !== undefined) stop += 1;
    if (stop - at > 1) ranges.push([at, stop]);
    at = stop;
  }
  return ranges;
}

/// The folded ticks of `ticks` up to `end` over `ranges`.
function foldTicks(ticks: readonly MinimapTick[], ranges: readonly (readonly [number, number])[], end: number) {
  const list: MinimapTick[] = [];
  let at = 0;
  for (const [start, stop] of ranges) {
    for (; at < start; at += 1) list.push(ticks[at]!);
    const run = ticks.slice(start, stop);
    list.push({ ...run[0]!, from: senders(run), members: run.map((tick) => tick.id) });
    at = stop;
  }
  for (; at < end; at += 1) list.push(ticks[at]!);
  return list;
}

function allRuns(ticks: readonly MinimapTick[], loadedStart: number): Runs {
  const ranges = runsIn(ticks, loadedStart, ticks.length);
  return { loadedStart, ranges, ticks: ranges.length ? foldTicks(ticks, ranges, ticks.length) : ticks };
}

/// A page's runs (minimapTurns' page path), reading the page alone: the last list's ticks from its
/// first one past the page that is no other chat's message (`kept[q]`) fold as they did, so the
/// folded ticks from there are the last fold's. Only the page and the run it joins are read.
function pageRuns(ticks: readonly MinimapTick[]): Runs | undefined {
  const page = pageOf(ticks);
  const before = page && runsByTicks.get(page.kept);
  if (!page || !before || before.loadedStart !== 0) return undefined;
  const kept = page.kept;
  let q = page.from;
  while (q < kept.length && kept[q]!.from !== undefined) q += 1;
  if (q >= kept.length) return undefined;
  const at = before.ticks === kept ? q : keyIndexOf(before.ticks, kept[q]!.key);
  if (at === undefined || before.ticks[at] !== kept[q]) return undefined;
  const end = page.front + (q - page.from);
  const ranges = runsIn(ticks, 0, end);
  const head = ranges.length ? foldTicks(ticks, ranges, end) : ticks.slice(0, end);
  // Nothing folded on either side of the page's end: the folded ticks are the ticks.
  if (!ranges.length && before.ticks === kept) return { loadedStart: 0, ticks, ranges: [] };
  const folded = head.concat(before.ticks.slice(at));
  if (folded.length === ticks.length) return { loadedStart: 0, ticks, ranges: [] };
  keysInFront(folded, head.length, before.ticks);
  return { loadedStart: 0, ticks: folded, page: { ticks, before: new WeakRef(before), ranges, end, at } };
}

/// Whether any of `ticks` is another chat's message (the rail menu's filter): a page counts its own.
export function hasIncoming(ticks: readonly MinimapTick[]): boolean {
  return incomingCount(ticks) > 0;
}
const incomingCounts = new WeakMap<readonly MinimapTick[], number>();
function incomingCount(ticks: readonly MinimapTick[]): number {
  let count = incomingCounts.get(ticks);
  if (count !== undefined) return count;
  const page = pageOf(ticks);
  const kept = page && incomingCounts.get(page.kept);
  const counted = (from: number, to: number, list: readonly MinimapTick[]) => {
    let sum = 0;
    for (let at = from; at < to; at += 1) if (list[at]!.from !== undefined) sum += 1;
    return sum;
  };
  count =
    page && kept !== undefined
      ? counted(0, page.front, ticks) + kept - counted(0, page.from, page.kept)
      : counted(0, ticks.length, ticks);
  incomingCounts.set(ticks, count);
  return count;
}

/// The senders of a run, each once, in the order they first wrote.
const senders = (run: readonly Pick<MinimapTurn, "from">[]) =>
  [...new Set(run.map((turn) => turn.from).filter((from): from is string => from !== undefined))].join(", ");

const foldedTurns = new WeakMap<MinimapTurn, { run: readonly MinimapTurn[]; turn: MinimapTurn }>();

/// One turn for a run: the first message's place and key, the run's senders and every member's row,
/// with the last message's reply and details (what the agent did once they were all in).
function foldedTurn(run: readonly MinimapTurn[]): MinimapTurn {
  const first = run[0]!;
  const held = foldedTurns.get(first);
  const last = run.at(-1)!;
  if (held && held.run.length === run.length && held.run.every((turn, i) => turn === run[i])) return held.turn;
  const turn: MinimapTurn = {
    ...first,
    from: senders(run),
    reply: last.reply,
    metadata: last.metadata,
    members: run.map((member) => member.id),
  };
  // The run's card expands to its last message's reply (`replyMore`), which streams on in place.
  foldLast.set(turn, last);
  foldedTurns.set(first, { run, turn });
  return turn;
}
