// The thread minimap's model: one tick per user message at the pane's left edge
// (Codex's prompt rail). Pure functions, no DOM.
import { withoutRelayLabelOfMessage } from "../conversation/relayEnvelope";
import { senderName } from "../conversation/senderIdentity";
import { transcriptColumn, type AcpmuxRow, sentByPerson } from "../model";
import { keptPrefix } from "../conversation/prefixFlatMap";
import { PromptHeads } from "../promptHeads";
import { opensTurn } from "../turnStart";
import { inboxCounts } from "../conversation/inboxNotice";
import { promptPreview } from "../conversation/nextStepAsk";
import { MOTION_MS } from "../../../motion/scale.generated";
import type { SenderReference } from "../senderIdentity";
import { SUBAGENTS } from "../subagents/subagentFold";
import { RAIL_SHOWS, type RailShow } from "./railShow";
import { SUBAGENT_DONE, SUBAGENT_ROW, SUBAGENT_STARTED } from "../subagents/subagentRows";
import { RowMemo } from "../../shared/rowMemo";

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
  /// The turn started a subagent (group, line, or end).
  subagents?: true;
  sender?: SenderReference;
};
export type MinimapTurn = {
  /// The user row's index in the transcript rows (and the layout's tops).
  index: number;
  id: string;
  /// The turn's stable key (turnKey): session id plus promptId, else row id (rows are `user-<seq>` per
  /// session; `at` is unstable across snapshots). Bookmarks use the row id's seq (bookmarks.ts).
  key: string;
  prompt: string;
  /// Who sent it when it is another session's message (promptSender): its tick draws apart and its
  /// card names the sender.
  from?: string;
  /// The person did not type it (model.ts `sentByPerson`): agent message, notice, task result,
  /// bookkeeping. The rail ticks only the person's prompts (`railEntries`).
  others?: true;
  /// The start of the first reply after the prompt.
  reply: ReplyBlock[];
  metadata?: MinimapTurnMetadata;
  /// The turn's first reply row, where an agent tick lands (railEntries): index and id.
  replyAt?: { index: number; id: string };
  /// What the entry stands for: the prompt (absent) or the agent's reply (railEntries).
  side?: "reply";
  /// A reply entry's prompt turn.
  turn?: MinimapTurn;
  /// A prompt the chat's count says exists but neither rows nor prompt index hold yet (pendingTurn):
  /// a resting tick keeps the rail full length on the first frame. Its jump loads history; its card
  /// stays blank.
  pending?: true;
  /// Other chats' messages folded into one tick (`foldIncoming`): every row id, this turn's own
  /// first. Absent for a single prompt.
  members?: readonly string[];
};

/// Rail geometry and timing, measured from 60 Hz recordings of Codex's prompt rail (minimap-ref/SPEC.md).
/// CSS px and ms; drawn sizes live in threadMinimap.css. Every prompt gets a tick, even if the chat
/// fits one screen.
export const MIN_PROMPTS = 1;
/// One row per prompt: fixed 10 px pitch (not proportional), 36 px wide to hit.
export const ROW_PITCH = 10;
export const ROW_WIDTH = 36;
/// The tick's line box; a tick draws `tickLength(progress)` of it from the left.
export const TICK_BOX = 26;

/// The rail always has a painted surface, even when its ticks overlap transcript text. Occlusion only
/// removes pointer capture until the edge strip, keyboard focus or an open card reveals the working rail.
export function railVisibility(
  overlapsText: boolean,
  revealed: boolean,
  focused: boolean,
  cardOpen: boolean,
  scrubbing: boolean,
): { rendered: true; interactive: boolean; occluded: boolean } {
  const interactive = !overlapsText || revealed || focused || cardOpen || scrubbing;
  return { rendered: true, interactive, occluded: overlapsText && !interactive };
}

/// Pure pane-edge geometry; useRailPlacement reads CSS spacing tokens once per layout change.
/// The inset is the widest spacing step while the pane's gutter leaves full room, so the sidebar
/// toggle never moves the rail; it shrinks toward the narrowest only when the gutter runs short
/// (Leo, 2026-11-01: "the left side scroll
/// rail needs to not really get affected by most other layout things it shouldn't really shift much
/// at all"). It reads the pane's width, not the chat column's (`textInset`), so Session Info
/// pushing the column doesn't move it; the column only compresses or occludes the rail.
export function railPlacement(
  paneWidth: number,
  textInset = transcriptColumn(paneWidth).inset,
  spacing: { min: number; max: number; compact: number; narrowest?: number } = { min: 8, max: 16, compact: 12 },
  /// The `inset-first` arm (restTick.experiment.ts): the inset also follows the text's gutter, shrinking
  /// before the hit width near the text (and moving when Session Info pushes).
  insetFirst = false,
): { left: number; width: number; overlapsText: boolean; gutter: number } {
  const paneInset = insetFirst
    ? Math.min(transcriptColumn(paneWidth).inset, textInset)
    : transcriptColumn(paneWidth).inset;
  // Narrowest hit width: the compact step for the tight gutter (gutter.experiment.ts); the inset plus
  // that step for the edge strip.
  const minimumWidth = spacing.narrowest ?? spacing.min + spacing.compact;
  // Tight gutter: one too short for the widest step keeps up to the compact step left of the ticks,
  // taken from hit width down to its narrowest, before the inset shrinks (Lawrence via Leo, 2026-10-28:
  // "needs more left padding"). The edge strip keeps its 2026-10-28 placement.
  const roomy =
    spacing.narrowest === undefined ? spacing.min : Math.min(spacing.compact, Math.floor(paneInset - minimumWidth));
  const left = Math.min(spacing.max, Math.max(spacing.min, Math.floor(paneInset - ROW_WIDTH), roomy));
  const width = Math.min(ROW_WIDTH, Math.max(minimumWidth, textInset - left));
  // `gutter` is the text's inset, so the occluded rail's hover strip stops at the text edge.
  return { left, width, overlapsText: left + width > textInset, gutter: Math.max(0, textInset) };
}
/// Height choices for the compact rail. The initial height keeps a short thread from looking like a
/// slice; the share and row cap let a long thread grow toward full pane height before its list
/// scrolls. `fixed-*` arms are one height for every chat, Codex's size, unaffected by prompt count,
/// window or pane; past it the list scrolls (Leo, 2026-11-04: "the left side session rail should just
/// be having a nicer max height instead of going all the way up and down. make it look like codex's
/// size." and "the height of the left scroll rail should never be affected by anything"). Only a
/// view too short clips it (railRoom). `fixed-480` (double height and pitch) spread ticks 20 px apart
/// (Leo, 2026-11-05: "the rail, ok keep it at this max size, but don't reduce the density. y'all reduced the
/// density"). `fit` arms keep that maximum as a slot and draw ticks at 10 px pitch in a rail as tall
/// as they are. At the slot's top it only grows down, so it never shifts (Leo, 2026-11-03: "i just
/// don't like it when the thing shifts"). `fit-480` shipped that, but a chat under 48 prompts drew
/// above the view's middle. `fit-480-center` ships: the rail's middle is the view's middle (Lucas,
/// 2026-11-17: "the timeline ... is always vertically aligned, and is
/// on the vertical center of the screen"); each prompt grows it half a row per end. The gallery
/// compares the arms.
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
/// Space kept free above and below the card in the transcript's viewport.
export const EDGE_MARGIN = 8;
/// A jump lands the prompt row's top (sent images, else bubble) this far below the viewport top.
export const LANDING_OFFSET = 35;
/// The transcript thread's top padding (.acpmux-thread): row tops start this far down.
export const THREAD_PADDING_TOP = 32;
/// A bookmark jump's smooth scroll (Codex's Chromium curve, fitted) and a Previous/Next Turn step's.
/// A rail click lands at once (ThreadMinimap.tsx `jump`).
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
/// When older turns load above and move the rows, the rail glides back over this long.
export const SHIFT_MS = MOTION_MS.standard;
/// A jump keeps correcting its landing for up to this many frames while crossed rows measure.
export const SETTLE_FRAMES = 45;
/// The landing highlight on the prompt's bubble.
export const HIGHLIGHT_MS = 1400;
export const HIGHLIGHT_EASING = "cubic-bezier(0.23, 1, 0.32, 1)";
/// What of a reply the preview keeps: enough for the card's few lines at its widest (clamped in
/// threadMinimap.css), for every turn, so a short bounded excerpt.
export type PreviewLimits = { blocks: number; chars: number };
const PREVIEW: PreviewLimits = { blocks: 6, chars: 480 };
/// What the card shows once the pointer enters it (PreviewCard `more`): read only for the opened
/// card, from its reply's row, still bounded, so cost is the same in any chat.
const PREVIEW_MORE: PreviewLimits = { blocks: 24, chars: 2400 };
const METADATA_TEXT_LIMIT = 1024;
const PR_LINK = /https:\/\/github\.com\/[\w.-]+\/[\w.-]+\/pull\/\d+(?:#[\w.-]+)?/g;

/// Magnification (0 to 1) at `distance` rows from the hovered row; undefined is no hover.
export function tickProgress(distance: number | undefined): number {
  if (distance === undefined) return 0;
  return PROGRESS[Math.abs(distance)] ?? 0;
}

/// A tick's drawn length at `progress`: 6 px at rest, 26 px hovered.
export const tickLength = (progress: number) => TICK_BOX * (0.2308 + 0.7692 * progress);

/// Hover wave shapes (wave.experiment.ts): magnification (0 to 1) at `distance` rows from the
/// pointer's fractional row to the tick's middle. Each is smooth and 0 at its `reach`.
export type WaveShape = { reach: number; at(distance: number): number };
const SIGMA = 1.4;
const bell = (distance: number) => Math.exp(-(distance * distance) / (2 * SIGMA * SIGMA));
export const WAVE_SHAPES = {
  "cosine-4": { reach: 4, at: (distance: number) => 0.5 + 0.5 * Math.cos((Math.PI * distance) / 4) },
  "cosine-5": { reach: 5, at: (distance: number) => 0.5 + 0.5 * Math.cos((Math.PI * distance) / 5) },
  // The bell less its value at the reach, rescaled to 1 at the peak, so it meets rest at 4.5 rows.
  gaussian: { reach: 4.5, at: (distance: number) => (bell(distance) - bell(4.5)) / (1 - bell(4.5)) },
} as const satisfies Record<string, WaveShape>;
export type WaveShapeId = keyof typeof WAVE_SHAPES;

/// Magnification of the tick at `index` with the pointer at fractional row `focus` (row `i` spans
/// `i` to `i + 1`, middle `i + 0.5`), at `amplitude` of the full bump.
export function waveProgress(shape: WaveShape, index: number, focus: number, amplitude = 1): number {
  const distance = Math.abs(index + 0.5 - focus);
  return distance >= shape.reach ? 0 : amplitude * shape.at(distance);
}

/// The wave's time constant following the pointer: it closes 95% of the way in 3 of these (90 ms),
/// within the motion scale's micro step, so a sweep reads smooth and a flick never jumps.
export const WAVE_FOLLOW_MS = 30;
/// The rail's spring (threadMinimap.css `--acpmux-minimap-spring`) as progress points over its
/// duration: the wave grows in on it on arrival. Full size at 58.75%, then flat; no point exceeds 1
/// (Lawrence: no bounce in any motion).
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
/// The fractional row a wave eases toward this frame, `elapsed` ms after the last.
export function waveFollow(focus: number, target: number, elapsed: number): number {
  const next = focus + (target - focus) * (1 - Math.exp(-Math.max(0, elapsed) / WAVE_FOLLOW_MS));
  // Within 0.01 row (0.1 px) it is there: the loop stops.
  return Math.abs(target - next) < 0.01 ? target : next;
}

/// The zipper (wave.experiment.ts `zipper`, default; Leo, 2026-11-03: "the in-between feels a
/// bit strange and gooey i'd rather keep it per zipper rail thing"). Each tick has a discrete length
/// by whole rows from the hovered row (26, 20, 14, 10, then 6 px, ChatGPT's rail's own: 52, 40, 28,
/// 20, 12 px at 2x) and eases on its own when the hovered row changes, so a sweep zips tick by tick.
/// A tick starts from where it is, never from rest.
export type ZipMotion = { from: number; to: number; start: number; ms: number };
/// A tick shrinking as the hovered row moves away: the zipper's trailing tail.
export const ZIP_MS = MOTION_MS.standard;
/// A tick growing: the hovered tick on arrival, and every tick the bump moves onto. The quick step
/// keeps the bump's leading side up with the pointer; over ZIP_MS a sweep left holes in the wave (Leo,
/// 2026-11-04: "hovering across the session rail gets a bit laggy and the missing chunks of the wave
/// bother me :( it needs to get faster"). Moving between rows, the hovered tick takes its full
/// length at once (`zipStep`).
export const ZIP_HOVER_MS = MOTION_MS.quick;
/// The pointer leaving: every tick shrinks to rest over the scale's ceiling (Leo, 2026-11-03:
/// "chatgpt has an animation for when it shrinks").
export const ZIP_RELEASE_MS = MOTION_MS.large;
/// Ease-out cubic: fast off the mark, gentle into place, never past its target or back.
export const zipEase = (at: number) => 1 - (1 - Math.max(0, Math.min(1, at))) ** 3;
/// A tick's magnification (0 to 1) `now` along its motion.
export function zipValue(motion: ZipMotion, now: number): number {
  if (motion.ms <= 0 || now - motion.start >= motion.ms) return motion.to;
  return motion.from + (motion.to - motion.from) * zipEase((now - motion.start) / motion.ms);
}
/// Each tick's target for `hovered` (undefined: pointer left, all at rest).
export function zipTargets(hovered: number | undefined, rows: number): Map<number, number> {
  const targets = new Map<number, number>();
  if (hovered === undefined) return targets;
  for (let distance = -(PROGRESS.length - 1); distance < PROGRESS.length; distance += 1) {
    const index = hovered + distance;
    if (index >= 0 && index < rows) targets.set(index, tickProgress(distance));
  }
  return targets;
}
/// Re-aims `motions` (by row) at `hovered`'s targets, `now`: a changed target starts a new motion
/// from its current value; one already heading there keeps its own; one at rest and staying is dropped.
export function zipRetarget(
  motions: Map<number, ZipMotion>,
  hovered: number | undefined,
  rows: number,
  now: number,
): void {
  const targets = zipTargets(hovered, rows);
  for (const [index, motion] of motions) {
    const to = targets.get(index) ?? 0;
    if (motion.to === to) continue;
    const value = zipValue(motion, now);
    if (value === 0 && to === 0) {
      motions.delete(index);
      continue;
    }
    const ms = hovered === undefined ? ZIP_RELEASE_MS : index === hovered || to > value ? ZIP_HOVER_MS : ZIP_MS;
    motions.set(index, { from: value, to, start: now, ms });
  }
  for (const [index, to] of targets) {
    if (motions.has(index) || to === 0) continue;
    const ms = hovered === undefined ? ZIP_RELEASE_MS : index === hovered || to > 0 ? ZIP_HOVER_MS : ZIP_MS;
    motions.set(index, { from: 0, to, start: now, ms });
  }
}
/// The ticks' values `now` by row. The hovered tick is always the single longest: if another tick
/// would draw as long this frame (the old hovered one shrinking), it takes its full length at once,
/// ending its motion.
export function zipStep(
  motions: Map<number, ZipMotion>,
  hovered: number | undefined,
  now: number,
  out?: Map<number, number>,
): Map<number, number> {
  const values = out ?? new Map<number, number>();
  values.clear();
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
export function zipSettled(motions: Map<number, ZipMotion>, now: number): boolean {
  for (const motion of motions.values()) if (now - motion.start < motion.ms) return false;
  return true;
}

/// The transcript's soft edges (conversation.css `.acpmux-scroll[data-fade-*]`): its mask fades rows
/// over this many px under the top once scrolled, and above the view's foot (the bottom stack's top)
/// while more lies below. The composer edge has no band: rows keep full ink to the stack's top, as in
/// Codex (Lucas, 2026-11-17). The rail is inside the scroller, so its rows stay clear of both bands at
/// their widest and never move as bands come and go. A test reads the CSS.
export const TRANSCRIPT_FADE_TOP = 24;
export const TRANSCRIPT_FADE_BOTTOM = 0;
/// Where the rail's rows may sit, px down the viewport: clear of the mask's bands by EDGE_MARGIN's
/// half. `foot` is where the mask's view ends (the bottom stack's top) when above `viewportHeight`
/// (a composer grown while following the latest row).
export function railRoom(viewportHeight: number, foot = viewportHeight): { top: number; bottom: number } {
  const clear = EDGE_MARGIN / 2;
  return {
    top: TRANSCRIPT_FADE_TOP + clear,
    bottom: Math.min(viewportHeight, foot) - TRANSCRIPT_FADE_BOTTOM - clear,
  };
}

/// The rail's height for `count` rows in a `windowHeight` window: every row up to 64 rows or 70% of
/// the window, then rows scroll. It fits the room the transcript gives (railRoom), so a short pane's
/// rows all scroll into view and no tick sits under the fades (Leo 2026-10-22: "it wouldn't show the highlighted bottom
/// ... it just didn't go to the bottom"). A `fixed` arm is its one height, clipped only by that room
/// (railSlot); a `fit` one is as tall as its rows, up to the slot.
/// Others are never shorter than the `band` prompts on screen: in a pane too short for both, the
/// mask's clearance gives way first, up to the whole view.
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

/// A fixed arm's box: its one height, clipped to the room the view gives the rail (railRoom).
export function railSlot(config: RailHeightConfig, viewportHeight: number, foot = viewportHeight): number {
  const room = railRoom(viewportHeight, foot);
  return viewportHeight > 0
    ? Math.max(0, Math.min(config.initial, Math.floor(room.bottom - room.top)))
    : config.initial;
}

/// The top of a rail `height` tall: a `top` or `bottom` fit arm sits at that end of its full-height slot (railTop), so added rows never move that end. A `center` one, and every other rail, is centered on the view, moving only as far as the room requires.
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

/// The rail's top: centered on the viewport like the Codex rail, moved as little as needed to stay inside railRoom. A rail taller than that room (tiny pane, railHeight) centers in the view.
export function railTop(height: number, viewportHeight: number, foot = viewportHeight): number {
  const room = railRoom(viewportHeight, foot);
  const centered = Math.round((viewportHeight - height) / 2);
  if (viewportHeight <= 0) return centered;
  if (room.bottom - height >= room.top) return Math.max(room.top, Math.min(centered, Math.floor(room.bottom - height)));
  const view = Math.min(viewportHeight, foot);
  return Math.max(0, Math.min(Math.round((room.top + room.bottom - height) / 2), Math.floor(view - height)));
}

/// The rail's height over a bottom stack higher than the one its box was laid out for (a draft-grown composer, an opened tray or bar): the box keeps its top so the rail does not move with the stack (Leo, 2026-11-01: "the left side scroll rail needs to not really get affected by most other layout things"), and its foot rises instead so no tick runs under it (Leo, 2026-11-03: "this left scroll rail prob goes a little bit too far down now"). Spare room keeps the height until the stack takes it; past that the list scrolls. `restFoot` is the foot the box was laid out for, `liveFoot` the stack's top now, both in rail coordinates.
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

/// Fade at a list edge with more rows past it, for a rail longer than its room: 2.5rem (threadMinimap.css `.acpmux-minimap__list[data-fade-*]`), at most a quarter of a short rail.
export const RAIL_FADE = 40;
export const railFade = (height: number) => Math.max(0, Math.min(RAIL_FADE, Math.floor(height / 4)));

/// Which list edge fades draw at offset `top`: an edge with more rows past it fades, unless following the transcript would put its highlighted prompts under the fade. A reader browsing the rail can scroll those out of view either way.
export function railFades(
  band: { first: number; last: number } | undefined,
  count: number,
  height: number,
  top: number,
  pitch = ROW_PITCH,
): { top: boolean; bottom: boolean } {
  const fade = railFade(height);
  return {
    top: top > 0 && (!band || band.first * pitch - top >= fade),
    bottom: count * pitch - top - height > 0 && (!band || (band.last + 1) * pitch - top <= height - fade),
  };
}

/// Depth of each list edge fade, 0 to 1: none at the very end, growing with distance scrolled from it until full at RAIL_FADE_RAMP fades, so rows roll under the edge like a wheel (Leo, 2026-11-07: "if you scroll to the very top, there should be no fade. But then as you scroll down, like gradually, there's more and more of a fade on the top edges" and, from the bottom, "the bottom should gradually have that same kind of fade").
export const RAIL_FADE_RAMP = 2;
export function railFadeReach(count: number, height: number, top: number, pitch = ROW_PITCH) {
  const ramp = Math.max(1, railFade(height) * RAIL_FADE_RAMP);
  const reach = (distance: number) => Math.max(0, Math.min(1, distance / ramp));
  return { top: reach(top), bottom: reach(count * pitch - top - height) };
}

/// The transcript's edge fades (conversation.css `--acpmux-fade-*-reach`) likewise: none at either end of the chat, full at TRANSCRIPT_FADE_RAMP px from it.
export const TRANSCRIPT_FADE_RAMP = 96;
export const transcriptFadeReach = (distance: number) =>
  Math.max(0, Math.min(1, Math.round((distance / TRANSCRIPT_FADE_RAMP) * 100) / 100));

/// The rail list's `scrollTop` so the band (prompts on screen, `first` to `last`) shows whole and clear of the fades: `current` if it already does; else the band's first row a third of the way down (as Codex), moved minimally. If the rail is too short for band and fades, the fades give way (railFades). A band taller than the rail shows its first row, or its last if it holds the chat's last prompt, which scrolls to the end with no bottom fade so the bottom ticks show lit (Leo 2026-10-22: "it wouldn't show the highlighted bottom ... it just didn't go to the bottom").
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
  // Offsets that show the band whole: clear of the fades (inner pair), or at all. An edge row needs no clearance: that end draws no fade.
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

/// The card's top for a row centered at `center`, kept inside the viewport.
export function cardOffset(center: number, cardHeight: number, viewportHeight: number): number {
  const top = center - cardHeight / 2;
  const max = viewportHeight - EDGE_MARGIN - cardHeight;
  return Math.max(EDGE_MARGIN, Math.min(top, max));
}

/// Duration of a bookmark jump's smooth scroll for `distance` px: ~200 ms at 150 px up to 400 ms at 650 px and more, matching recorded Chromium scrolls.
export function jumpDuration(distance: number): number {
  const share = Math.min(1, Math.max(0, (Math.abs(distance) - 150) / 500));
  return Math.round(200 + 200 * share);
}

/// Viewports of a long Jump to latest that are glided; the rest is skipped.
export const JUMP_GLIDE_VIEWPORTS = 1;

/// Where Jump to latest's glide starts: `from` if the end is within JUMP_GLIDE_VIEWPORTS, else that far above `target` (below it for a glide up). Gliding a long chat mounted every row between for a frame or two, drawn blank while measuring (Leo, 2026-10-28: "when I click the jump to bottom button, it should be, like, on the in-between. It shouldn't need to be doing that thing").
export function jumpGlideStart(from: number, target: number, viewport: number): number {
  const span = Math.max(0, viewport) * JUMP_GLIDE_VIEWPORTS;
  if (target - from > span) return target - span;
  return from - target > span ? target + span : from;
}

/// Each prompt's turn and previewed reply, by row object: rows are immutable, so a snapshot hashes and previews only changed turns.
const turnsByPrompt = new RowMemo<AcpmuxRow, { turn: MinimapTurn; sessionId: string; reply?: AcpmuxRow }>();

/// Each turn's reply row, for the longer excerpt (`replyMore`) read when the pointer enters the card. Weak by turn, so entries go with it.
const replyRows = new WeakMap<MinimapTurn, AcpmuxRow>();
/// Secondary lookup by a turn's preview array (`turn.reply`), which `movedTurn` shares verbatim on older-page prepends so prepending a page never has to copy `replyRows` WeakMap entries for every kept turn.
const replyRowsByPreview = new WeakMap<readonly ReplyBlock[], AcpmuxRow>();
const moreOf = new WeakMap<AcpmuxRow, { text: string; blocks: readonly ReplyBlock[] }>();

const replyRowFor = (turn: MinimapTurn): AcpmuxRow | undefined =>
  replyRows.get(turn) ?? (turn.reply.length > 0 ? replyRowsByPreview.get(turn.reply) : undefined);

/// The longer reply excerpt the expanded card shows: bounded (PREVIEW_MORE), read once per reply text, only for the hovered turn. A turn with no reply row (an earlier indexed prompt) keeps its own preview.
export function replyMore(turn: MinimapTurn): readonly ReplyBlock[] {
  const row = replyRowFor(turn);
  const text = row?.text;
  if (!row || !text) return turn.reply;
  const held = moreOf.get(row);
  if (held?.text === text) return held.blocks;
  const blocks = replyPreview(text, PREVIEW_MORE);
  moreOf.set(row, { text, blocks });
  return blocks;
}

/// A row that shows a subagent the turn started.
const isSubagentRow = (row: AcpmuxRow) =>
  row.kind === SUBAGENTS || row.kind === SUBAGENT_ROW || row.kind === SUBAGENT_STARTED || row.kind === SUBAGENT_DONE;

type CardState = { metadata: MinimapTurnMetadata; files: ReadonlySet<string> };
type CardContribution = {
  /// The `minimapTurns` pass that last read it (`cardPass`).
  pass: number;
  version: number;
  shape: string;
  before?: CardState;
  state: CardState;
  paths?: readonly string[];
};
// Contributions join during the row walk. An unchanged row and prefix reuse the whole state, sets included. turnView recreates live activity wrappers, so source id/version, not wrapper identity, keeps contributions stable across reply tokens. Each prompt owns one entry per row, replaced on revision; releasing the prompt releases the cache.
const cardStates = new WeakMap<AcpmuxRow, Map<string, CardContribution>>();
const noFiles: ReadonlySet<string> = new Set();
/// Each `minimapTurns` pass's number. A never-ending turn (a coordinator's) keeps its prompt while its oldest rows leave for good (direct.ts `shedOlderHeld`), so its entry by row id kept a contribution for every row it ever had: ~5 MB at 100k records (chat-100k-flat running_x1). A turn read whole whose entries exceed twice the rows read drops those this pass did not read (`forgetLeftCards`).
let cardPass = 0;

function cardState(prompt: AcpmuxRow, row: AcpmuxRow, before?: CardState): CardState {
  let contributions = cardStates.get(prompt);
  if (!contributions) cardStates.set(prompt, (contributions = new Map()));
  const previous = contributions.get(row.id);
  // Live runs and an ended turn's merged edits use different version arithmetic, so one numeric revision can name both. The drawn shape tells them apart without reading items.
  const shape = `${row.kind}:${row.ended ?? ""}:${row.foldRun ?? ""}:${row.settled ?? ""}`;
  const cached = previous?.version === row.version && previous.shape === shape ? previous : undefined;
  if (cached && cached.before === before) {
    cached.pass = cardPass;
    return cached.state;
  }
  let state = before ?? {
    metadata: {
      at: row.at,
      links: [],
      // An app or persona label (`[from Muse]`), a Chief or a person names its own sender; the session never replaces it, so the card keeps its "From <name>" line (IncomingMessageCard.tsx looks up no chat either).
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
  // A link in a still-streaming reply is not stable. Read its bounded prefix once it finishes; prompts are immutable and the row cache reads their links once.
  if (!before || (row.kind === "assistant" && !row.streaming)) {
    const rawText = row.text;
    if (rawText) {
      const bounded = rawText.length > METADATA_TEXT_LIMIT ? rawText.slice(0, METADATA_TEXT_LIMIT) : rawText;
      let nextLinks: string[] | undefined;
      for (const match of bounded.matchAll(PR_LINK)) {
        const link = match[0];
        const current = nextLinks ?? metadata.links;
        if (!current.includes(link)) {
          nextLinks ??= metadata.links.slice();
          nextLinks.push(link);
        }
      }
      if (nextLinks) metadata = { ...metadata, links: nextLinks };
    }
  }
  let paths = cached?.paths;
  if (row.kind === "activity") {
    if (!paths) {
      const items = row.items;
      const collected: string[] = [];
      if (items) {
        for (let i = 0; i < items.length; i += 1) {
          const diffs = items[i]!.tool?.diffs;
          if (!diffs) continue;
          for (let d = 0; d < diffs.length; d += 1) {
            const diff = diffs[d]!;
            collected.push(diff.canonical ?? diff.path);
          }
        }
      }
      paths = collected;
    }
    let nextFiles: Set<string> | undefined;
    for (let i = 0; i < paths.length; i += 1) {
      const path = paths[i]!;
      const current = nextFiles ?? files;
      if (!current.has(path)) {
        nextFiles ??= new Set(files);
        nextFiles.add(path);
      }
    }
    if (nextFiles) {
      files = nextFiles;
      metadata = { ...metadata, fileCount: files.size };
    }
  }
  if (!metadata.subagents && isSubagentRow(row)) metadata = { ...metadata, subagents: true };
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
  contributions.set(row.id, { pass: cardPass, version: row.version, shape, before, state, paths });
  return state;
}

/// Count of row card contributions kept for the turn `prompt` opened (tests).
export const cardEntries = (prompt: AcpmuxRow): number => cardStates.get(prompt)?.size ?? 0;

/// Drops `prompt`'s contributions this pass did not read once they exceed twice the `read` rows of its turn read whole (`cardPass`): O(entries) per as many departed rows, so O(1) a row.
function forgetLeftCards(prompt: AcpmuxRow, read: number): void {
  const contributions = cardStates.get(prompt);
  if (!contributions || contributions.size <= 2 * read + 16) return;
  for (const [id, contribution] of contributions) if (contribution.pass !== cardPass) contributions.delete(id);
}

/// What a turn's rail tick shows: its prompt, by key. It changes only when the prompt does, not as the previewed reply streams.
export type MinimapTick = Pick<MinimapTurn, "key" | "id" | "prompt" | "from" | "others" | "members" | "side">;

/// Who sent a prompt that is not the person's (conversation/incomingMessage.ts): another session's message, or acpmux's inbox notice of several. The rail keeps their ticks, set apart from the person's own (Leo, 2026-10-27: "Messages sent from other sessions, like do they really need to be forming a part of the side area? Like shouldn't they be designated as like a special sort of thing?").
export function promptSender(row: AcpmuxRow): string | undefined {
  const incoming = row.incoming;
  if (incoming?.kind === "message") return senderName(incoming.message.name) || undefined;
  if (incoming?.kind === "inbox") return inboxCounts(incoming.notice).senders.join(", ") || undefined;
  return undefined;
}

/// A turn's prompt as its tick shows it: another agent's message without the broker's label around
/// it (conversation/relayEnvelope.ts), the person's as written, an answer to an ask as the answer
/// without its quote of the ask (conversation/nextStepAsk.ts `promptPreview`).
function promptText(row: AcpmuxRow): string {
  const text = (row.text ?? "").trim();
  return row.incoming?.kind === "message" ? withoutRelayLabelOfMessage(text).trim() : promptPreview(text);
}

/// The turns of `rows`, their ticks, and the rows they were read from.
export type MinimapTurns = {
  rows: readonly AcpmuxRow[];
  sessionId: string;
  turns: readonly MinimapTurn[];
  ticks: readonly MinimapTick[];
  /// Indexed prompts older than the held rows. Not in `turns` or `ticks`: the rail reads each from here only when drawing or looking one up (railRows.ts), so a long chat's index costs no object per prompt.
  earlier?: PromptHeads;
  /// The held turns and ticks: `turns` and `ticks` themselves.
  loadedTurns?: readonly MinimapTurn[];
  loadedTicks?: readonly MinimapTick[];
  /// Rail row of the first held turn, past the indexed prompts (count-only ones come before both).
  loadedStart?: number;
  /// Prompts newer than the rows (the snapshot's `laterPrompts`, when the reader scrolled far up): rail rows after the held ones (railRows.ts), read like `earlier`.
  later?: PromptHeads;
  /// Historical prompts known only by count; not materialized in `turns` or `ticks`.
  pendingCount?: number;
  /// The list the next changed turns are written into (the one before `turns`), never `turns`.
  spare?: MinimapTurn[];
};

/// For a list the next turns are written into, the list whose first `same` turns it holds, and that
/// list's `rewrites` count when they agreed.
const agreed = new WeakMap<readonly MinimapTurn[], { list: readonly MinimapTurn[]; same: number; rewrites: number }>();
/// How many times a list was rewritten in place (the spare list, below). A cache keyed by a turns list
/// (filterTurns, railShowsOffered) holds only while this count is the one it read: React can drop a
/// render and retry from the same committed read, writing the same spare list again.
const rewrites = new WeakMap<readonly MinimapTurn[], number>();
const rewritesOf = (list: readonly MinimapTurn[]) => rewrites.get(list) ?? 0;
/// How many leading turns `turns` shares with `read` as it was at rewrite `version`; undefined when
/// unknown without comparing them (no recorded agreement, or `read` rewritten since).
function sharedWith(turns: readonly MinimapTurn[], read: readonly MinimapTurn[], version: number): number | undefined {
  if (rewritesOf(read) !== version) return undefined;
  if (read === turns) return turns.length;
  const agree = agreed.get(turns);
  return agree?.list === read && agree.rewrites === version ? agree.same : undefined;
}

/// Where a rows snapshot first differs (by object) from the previous, found once per snapshot for all readers (VirtualTranscript's arriving rows): rows before `from` in `rows` are those of `base`.
export type RowsChange = { base: readonly AcpmuxRow[]; rows: readonly AcpmuxRow[]; from: number };

/// The transcript's turns. A turn ending before the first row differing from `previous.rows` (by object) is kept; `turns` stays `previous.turns` when all are. `ticks` stays `previous.ticks` while prompts are the same, so streaming tokens leave the rail's ticks alone (ThreadMinimap draws from `ticks`). Only turns from the first changed one on are read.
///
/// `change`, if it is the step from `previous.rows` to `rows`, gives the first difference, so a streamed token reads only the live turn's rows however long the chat (#24058 review round 4). Without it (another session, first read, unseen step) rows are compared from the start.
///
/// `previous` is left untouched: React can render with next rows and drop it, and the committed result must still match its rows (#24058 review round 6). Changed turns go into `previous.spare`, which holds every turn up to where the two last differed, so a streamed token writes only the live turn. The result before `previous` is spent: pass the committed result or one read from it.
export function minimapTurns(
  rows: readonly AcpmuxRow[],
  sessionId = "",
  previous?: MinimapTurns,
  change?: RowsChange,
  earlier: PromptHeads = PromptHeads.EMPTY,
  promptCount = 0,
  later: PromptHeads = PromptHeads.EMPTY,
): MinimapTurns {
  const prior = previous?.sessionId === sessionId ? previous : undefined;
  const reuse = prior;
  let from = 0;
  if (reuse && change && change.base === reuse.rows && change.rows === rows) from = change.from;
  else if (reuse) while (from < rows.length && from < reuse.rows.length && rows[from] === reuse.rows[from]) from += 1;
  // A kept turn's rows all come before `from`: the next turn's prompt precedes it (a row inserted at that prompt's index joins the turn before). Turns are in row order: the last turn starting before `from` is the first re-read.
  let keep = 0;
  if (reuse) {
    let low = 0;
    let high = reuse.turns.length;
    while (low < high) {
      const middle = (low + high) >>> 1;
      if (reuse.turns[middle]!.index < from) low = middle + 1;
      else high = middle;
    }
    keep = Math.max(0, Math.min(reuse.turns.length - 1, low - 1));
  }
  // An older page landed above the rows (`olderPage`): read only its rows and the first kept turn's, then
  // take the later turns as they were, moved down by the page. O(page) rows, never the whole chat's.
  const page = from === 0 ? olderPage(reuse, rows) : undefined;
  const old = reuse?.turns;
  const oldTicks = reuse?.ticks;
  // Turns re-read, from `keep` on; the earlier ones are `reuse.turns`' own, never copied.
  const tail: MinimapTurn[] = [];
  let user: AcpmuxRow | undefined;
  let userIndex = 0;
  let reply: AcpmuxRow | undefined;
  let replyIndex = 0;
  let details: CardState | undefined;
  let cardsRead = 0;
  cardPass += 1;
  const close = () => {
    if (!user) return;
    forgetLeftCards(user, cardsRead);
    cardsRead = 0;
    const kept = turnsByPrompt.get(user);
    const sameSession = kept !== undefined && kept.sessionId === sessionId;
    let priorTurn: MinimapTurn | undefined;
    if (sameSession) {
      if (kept.turn.index === userIndex) {
        priorTurn = kept.turn;
      } else if (old) {
        // Older-page prepends shift kept turns via `movedTurn` without eagerly rewriting every
        // `turnsByPrompt` entry; resolve the already-shifted turn at its current position if re-read.
        const candidate = old[keep + tail.length];
        if (
          candidate &&
          candidate.id === user.id &&
          candidate.index === userIndex &&
          candidate.key === kept.turn.key &&
          candidate.prompt === kept.turn.prompt &&
          candidate.from === kept.turn.from &&
          candidate.others === kept.turn.others &&
          candidate.reply === kept.turn.reply
        ) {
          priorTurn = candidate;
        }
      }
    }
    const nextMetadata = details?.metadata;
    let preview: ReplyBlock[] | undefined;
    const sameReply =
      sameSession &&
      (kept.reply === reply ||
        Boolean(reply?.text && kept.reply?.text && samePreview(kept.turn.reply, (preview = replyPreview(reply.text)))));
    if (
      sameReply &&
      priorTurn &&
      priorTurn.metadata === nextMetadata &&
      priorTurn.replyAt?.id === reply?.id &&
      priorTurn.replyAt?.index === (reply ? replyIndex : undefined)
    ) {
      // A reply streamed past its preview (replyPreview stops once full): the turn is the same, so the turn list can be too.
      kept.reply = reply;
      if (reply) {
        replyRows.set(priorTurn, reply);
        if (priorTurn.reply.length > 0) replyRowsByPreview.set(priorTurn.reply, reply);
      }
      tail.push(priorTurn);
    } else {
      const turn: MinimapTurn = {
        index: userIndex,
        id: user.id,
        key: turnKey(sessionId, user),
        // Keep explicit prompt line breaks for the hover card; its CSS clamps the title, and white-space: pre-line normalizes spaces.
        prompt: promptText(user),
        ...withSender(user),
        reply: sameReply ? kept.turn.reply : (preview ?? (reply?.text ? replyPreview(reply.text) : [])),
        metadata: nextMetadata,
        ...(reply && { replyAt: { index: replyIndex, id: reply.id } }),
      };
      turnsByPrompt.set(user, { turn, sessionId, reply });
      if (reply) {
        replyRows.set(turn, reply);
        if (turn.reply.length > 0) replyRowsByPreview.set(turn.reply, reply);
      }
      tail.push(turn);
    }
    user = undefined;
    reply = undefined;
    details = undefined;
  };
  const start = keep < (reuse?.turns.length ?? 0) ? reuse!.turns[keep]!.index : 0;
  for (let index = reuse && keep > 0 ? start : 0; index < rows.length; index += 1) {
    const row = rows[index]!;
    // A "Worked for" folding its turn's prompt (other agents' messages, conversation/turns.ts `shapedTurn`) starts the turn in the prompt's place, open or closed; the prompt's copy drawn under an open fold starts none. The turn keeps its tick, key and prompt.
    const folded = row.foldedPrompt;
    // Every prompt the person typed gets a rail tick, including steers and send-now continuations,
    // so a visible user prompt bubble always has a tick that lights when on screen; carried hidden
    // turn openers (`openCarriedTurn`, which keep the original steer row) stay folded onto the
    // person steer they carry, while carried non-person openers and non-carried hidden openers
    // still close the preceding turn so its summary/reply never leak across turns.
    let continuesCarriedSteer = false;
    if (row.incoming?.kind === "hidden" && row.carries !== undefined && user !== undefined) {
      if (user.id === row.carries) {
        continuesCarriedSteer = true;
      } else if (user.steer !== undefined && sentByPerson(user)) {
        for (let back = index - 1; back >= 0; back -= 1) {
          const prior = rows[back]!;
          if (prior.id === row.carries) {
            continuesCarriedSteer = sentByPerson(prior);
            break;
          }
          if (opensTurn(prior) && prior.steer === undefined) break;
        }
      }
    }
    const startsRailTurn = !continuesCarriedSteer && (opensTurn(row) || sentByPerson(row));
    if (folded || (startsRailTurn && !(user && isFoldedPrompt(row, user, userIndex, rows)))) {
      close();
      // The page's read reached the second kept turn and it still starts here: the rest are as they were.
      if (page && index === page.stop && (folded ?? row).id === page.next.id) {
        page.reached = true;
        break;
      }
      user = folded ?? row;
      userIndex = index;
      details = cardState(user, user);
      cardsRead = 1;
    } else if (user) {
      if (!reply && row.kind === "assistant" && row.text) {
        reply = row;
        replyIndex = index;
        details = cardState(user, row, details);
        cardsRead += 1;
      }
      if (row.kind === "activity" || row.kind === "turnSummary" || isSubagentRow(row)) {
        details = cardState(user, row, details);
        cardsRead += 1;
      }
    }
  }
  close();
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
      tick.from !== turn.from ||
      tick.others !== turn.others
    )
      sameTicks = false;
  }
  // Changed turns go into the spare list, never `old`: it holds `old`'s turns up to where the two last differed, so a streamed token with a filling reply preview writes only the live turn (#24058 review round 5), and `previous` stays the committed rows' (round 6). A dropped render wrote only the spare; its agreement says how far it holds.
  // Indexed prompts older than the held rows (`earlier`) are not turns here: the rail reads them as its own rows before the held ones (railRows.ts), laying out every turn from the first frame with no object per prompt. The loaded turns' lists are the result's own.
  const withEarlier = (
    loadedTurns: readonly MinimapTurn[],
    loadedTicks: readonly MinimapTick[],
    spare?: MinimapTurn[],
  ): MinimapTurns => {
    // Prompts the count names that neither rows nor index hold yet draw as resting ticks above the held
    // ones, so the rail has its final length and every tick its final row on the first frame (Leo,
    // 2026-11-03: "mostly i just
    // don't like it when the thing shifts and whatnot trying to center itself").
    const pending = Math.max(0, promptCount - earlier.length - loadedTurns.length - later.length);
    return {
      rows,
      sessionId,
      turns: loadedTurns,
      ticks: loadedTicks,
      loadedTurns,
      loadedTicks,
      ...(spare ? { spare } : {}),
      ...(earlier.length ? { earlier } : {}),
      ...(later.length ? { later } : {}),
      loadedStart: earlier.length,
      pendingCount: pending,
    };
  };
  if (page?.reached && old && oldTicks) {
    const tailLen = tail.length;
    const oldLen = old.length;
    const list: MinimapTurn[] = [];
    list.length = tailLen + oldLen - 1;
    for (let at = 0; at < tailLen; at += 1) list[at] = tail[at]!;
    const by = page.by;
    const offset = tailLen - 1;
    for (let at = 1; at < oldLen; at += 1) list[offset + at] = movedTurn(old[at]!, by);
    // A page's turns go in front: the kept ticks sit `tail.length - 1` further on (the first kept turn was re-read as tail's last).
    return withEarlier(list, ticksOfPrepend(list, oldTicks, tail), old as MinimapTurn[]);
  }
  if (!old) {
    const loaded = ticksOf(tail, oldTicks);
    return withEarlier(tail, loaded);
  }
  if (sameTurns) return withEarlier(old, sameTicks ? oldTicks! : ticksOfTail(old, oldTicks, keep, tail), reuse!.spare);
  const spare = reuse!.spare;
  const list = spare ?? old.slice(0, keep);
  if (spare) {
    const agreement = agreed.get(list);
    for (let at = agreement?.list === old ? Math.min(agreement.same, keep) : 0; at < keep; at += 1) list[at] = old[at]!;
    list.length = keep;
  }
  for (let at = 0; at < tail.length; at += 1) list.push(tail[at]!);
  rewrites.set(list, rewritesOf(list) + 1);
  agreed.set(list, { list: old, same: keep, rewrites: rewritesOf(old) });
  agreed.set(old, { list, same: keep, rewrites: rewritesOf(list) });
  const loaded = sameTicks ? oldTicks! : ticksOfTail(list, oldTicks, keep, tail);
  return withEarlier(list, loaded, old as MinimapTurn[]);
}

/// When `rows` are `previous.rows` with `by` rows above them (an older page), where the read can stop:
/// the second kept turn's prompt, past the page and the first kept turn (a page's last turn may run into
/// the rows before it, and a "Worked for" may fold it). Undefined for any other change, or under two turns.
function olderPage(
  previous: MinimapTurns | undefined,
  rows: readonly AcpmuxRow[],
): { by: number; stop: number; next: MinimapTurn; reached: boolean } | undefined {
  const before = previous?.rows;
  const next = previous?.turns[1];
  if (!before || !next || next.index < 0) return undefined;
  const beforeLen = before.length;
  const by = rows.length - beforeLen;
  if (by <= 0) return undefined;
  // Every kept row the same object one page further down. Pointer reads only: no row is read again.
  for (let at = 0; at < beforeLen; at += 1) if (rows[at + by] !== before[at]) return undefined;
  return { by, stop: next.index + by, next, reached: false };
}

/// A kept turn `by` rows further down. Shares `turn.reply` verbatim so `replyMore` resolves via
/// `replyRowsByPreview` without per-turn WeakMap writes, and leaves `turnsByPrompt` lazy until re-read.
function movedTurn(turn: MinimapTurn, by: number): MinimapTurn {
  const moved: MinimapTurn = {
    index: turn.index + by,
    id: turn.id,
    key: turn.key,
    prompt: turn.prompt,
    reply: turn.reply,
    metadata: turn.metadata,
  };
  if (turn.from !== undefined) moved.from = turn.from;
  if (turn.others !== undefined) moved.others = turn.others;
  if (turn.replyAt !== undefined) moved.replyAt = { index: turn.replyAt.index + by, id: turn.replyAt.id };
  return moved;
}

/// Whether `row` is the open fold's copy of `user`, the prompt the "Worked for" at `rows[at]` folds:
/// the prompt itself or its inbox-notice delivery (laneNoticeBatches.ts).
const isFoldedPrompt = (row: AcpmuxRow, user: AcpmuxRow, at: number, rows: readonly AcpmuxRow[]) =>
  rows[at]?.foldedPrompt === user && (row.id === user.id || row.inboxSource === user.id);

/// A turn's `from` when it has one, and `others` when the person did not type it; a person's turn keeps its old shape.
function withSender(row: AcpmuxRow): Pick<MinimapTurn, "from" | "others"> {
  const from = promptSender(row);
  return { ...(from !== undefined ? { from } : {}), ...(sentByPerson(row) ? {} : { others: true as const }) };
}

/// A turn's key: its prompt's promptId, kept from the pane's send (`local-<promptId>`) through acpmux's
/// echo (`user-<seq>`) and later history reads (`user_message` record), else its row id. Never the
/// prompt text, which can render differently later (sender address line, incomingMessage.ts): the tick
/// stays one element and key lookups for jump or step still work (Leo
/// 2026-10-25: "my latest prompt that I sent in ... should be able to go in at the bottom as well").
///
/// A failed send keys on its row: acpmux may still have taken it (timeout), and the failed row stays
/// beside the echo, so only the echo holds the promptId and every tick's key is unique.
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

/// A tick's key when its turn's key is taken: the turn's key plus its row id.
const repeatKey = (turn: Pick<MinimapTurn, "key" | "id">) => `${turn.key}#${turn.id}`;

/// Each turn's tick, reusing the previous one for the same prompt. Keys are unique (list key, rail
/// focus/hover/card maps) and stable: two turns can share a key (a retried send beside acpmux's echo,
/// one promptId); the one that had it first keeps it, the other keys on its row too. Built when ticks
/// change (new prompt, older turns), never per token.
type TickKeyDelta = {
  child: TickKeyNode;
  removedKeys: string[];
  addedKeys: string[];
  removedIds: string[];
  addedIds: string[];
};
type TickKeyStore = {
  keys: Set<string>;
  ids: Set<string>;
  uniqueIds: boolean;
  head: TickKeyNode;
};
type TickKeyNode = {
  store: TickKeyStore;
  next?: TickKeyDelta;
};

const MAX_TICK_REWIND = 8;
const tickKeyNodes = new WeakMap<readonly MinimapTick[], TickKeyNode>();

function rewindTickStore(target: TickKeyNode): boolean {
  const store = target.store;
  if (!store.uniqueIds) return false;
  if (store.head === target) return true;
  const deltas: TickKeyDelta[] = [];
  let cur: TickKeyNode = target;
  while (cur !== store.head) {
    const step = cur.next;
    if (!step || deltas.length >= MAX_TICK_REWIND) return false;
    deltas.push(step);
    cur = step.child;
  }
  for (let i = deltas.length - 1; i >= 0; i -= 1) {
    const d = deltas[i]!;
    for (let j = 0; j < d.addedKeys.length; j += 1) store.keys.delete(d.addedKeys[j]!);
    for (let j = 0; j < d.removedKeys.length; j += 1) store.keys.add(d.removedKeys[j]!);
    for (let j = 0; j < d.addedIds.length; j += 1) store.ids.delete(d.addedIds[j]!);
    for (let j = 0; j < d.removedIds.length; j += 1) store.ids.add(d.removedIds[j]!);
  }
  target.next = undefined;
  store.head = target;
  return true;
}

function makeTick(turn: MinimapTurn, key: string, previous: MinimapTick | undefined): MinimapTick {
  if (
    previous &&
    previous.key === key &&
    previous.prompt === turn.prompt &&
    previous.id === turn.id &&
    previous.from === turn.from &&
    previous.others === turn.others
  ) {
    return previous;
  }
  const tick: MinimapTick = { key, id: turn.id, prompt: turn.prompt };
  if (turn.from !== undefined) tick.from = turn.from;
  if (turn.others) tick.others = turn.others;
  return tick;
}

/// Incremental `ticksOf` when only turns from `keep` onward changed: reuses `oldTicks[0 .. keep - 1]`
/// verbatim and checks duplicate keys against the undoable `TickKeyStore` in O(tail), avoiding an
/// O(turns) Map + Set rebuild on every prompt edit or new prompt in a long chat.
function ticksOfTail(
  turns: readonly MinimapTurn[],
  oldTicks: readonly MinimapTick[] | undefined,
  keep: number,
  tail: readonly MinimapTurn[],
): MinimapTick[] {
  if (!oldTicks) return ticksOf(turns, oldTicks);
  const droppedCount = oldTicks.length - keep;
  if (keep === 0 || droppedCount > 64 || tail.length > 256) return ticksOf(turns, oldTicks);
  const node = tickKeyNodes.get(oldTicks);
  if (!node || !rewindTickStore(node)) return ticksOf(turns, oldTicks);
  const store = node.store;

  const removedKeys: string[] = [];
  const removedIds: string[] = [];
  let droppedHad: Map<string, string> | undefined;
  for (let i = keep; i < oldTicks.length; i += 1) {
    const tick = oldTicks[i]!;
    removedKeys.push(tick.key);
    removedIds.push(tick.id);
    store.keys.delete(tick.key);
    store.ids.delete(tick.id);
    (droppedHad ??= new Map()).set(tick.id, tick.key);
  }

  // Bail cleanly to full `ticksOf` if any tail turn duplicates an id from the kept prefix or within `tail`.
  let collision = false;
  const seenTailIds = tail.length > 1 ? new Set<string>() : undefined;
  for (let j = 0; j < tail.length; j += 1) {
    const id = tail[j]!.id;
    if (store.ids.has(id) || (seenTailIds && seenTailIds.has(id))) {
      collision = true;
      break;
    }
    seenTailIds?.add(id);
  }
  if (collision) {
    for (let i = 0; i < removedKeys.length; i += 1) store.keys.add(removedKeys[i]!);
    for (let i = 0; i < removedIds.length; i += 1) store.ids.add(removedIds[i]!);
    return ticksOf(turns, oldTicks);
  }

  const keys: (string | undefined)[] = [];
  keys.length = tail.length;
  const addedKeys: string[] = [];
  const addedIds: string[] = [];
  // Pass 1: preserve existing keys for tail turns whose ids were in the replaced tail slice.
  if (droppedHad) {
    for (let j = 0; j < tail.length; j += 1) {
      const turn = tail[j]!;
      const key = droppedHad.get(turn.id);
      if (key === undefined || (key !== turn.key && key !== repeatKey(turn)) || store.keys.has(key)) continue;
      keys[j] = key;
      store.keys.add(key);
      addedKeys.push(key);
    }
  }
  // Pass 2: assign keys to remaining tail turns and build their ticks.
  const nextTicks = oldTicks.slice(0, keep);
  for (let j = 0; j < tail.length; j += 1) {
    const turn = tail[j]!;
    let key = keys[j];
    if (key === undefined) {
      key = store.keys.has(turn.key) ? repeatKey(turn) : turn.key;
      store.keys.add(key);
      addedKeys.push(key);
    }
    store.ids.add(turn.id);
    addedIds.push(turn.id);
    nextTicks.push(makeTick(turn, key, oldTicks[keep + j]));
  }

  const child: TickKeyNode = { store };
  node.next = { child, removedKeys, addedKeys, removedIds, addedIds };
  store.head = child;
  tickKeyNodes.set(nextTicks, child);
  return nextTicks;
}

/// Incremental `ticksOf` for an older-page prepend: `tail` holds the prepended page's turns plus the
/// re-read first kept turn (`oldTicks[0]`), while `oldTicks[1 ..]` stay the exact same objects.
function ticksOfPrepend(
  turns: readonly MinimapTurn[],
  oldTicks: readonly MinimapTick[],
  tail: readonly MinimapTurn[],
): MinimapTick[] {
  const shift = tail.length - 1;
  if (oldTicks.length < 2 || tail.length === 0) return ticksOf(turns, oldTicks, shift);
  const node = tickKeyNodes.get(oldTicks);
  if (!node || !rewindTickStore(node)) return ticksOf(turns, oldTicks, shift);
  const store = node.store;

  const firstOld = oldTicks[0]!;
  const removedKeys = [firstOld.key];
  const removedIds = [firstOld.id];
  store.keys.delete(firstOld.key);
  store.ids.delete(firstOld.id);

  let collision = false;
  const seenTailIds = tail.length > 1 ? new Set<string>() : undefined;
  for (let j = 0; j < tail.length; j += 1) {
    const id = tail[j]!.id;
    if (store.ids.has(id) || (seenTailIds && seenTailIds.has(id))) {
      collision = true;
      break;
    }
    seenTailIds?.add(id);
  }
  if (collision) {
    store.keys.add(firstOld.key);
    store.ids.add(firstOld.id);
    return ticksOf(turns, oldTicks, shift);
  }

  const keys: (string | undefined)[] = [];
  keys.length = tail.length;
  const addedKeys: string[] = [];
  const addedIds: string[] = [];
  // `oldTicks[1 ..]` already hold their keys in `store.keys`; only `firstOld` can be reclaimed in `tail`.
  for (let j = 0; j < tail.length; j += 1) {
    const turn = tail[j]!;
    if (turn.id !== firstOld.id) continue;
    const key = firstOld.key;
    if ((key === turn.key || key === repeatKey(turn)) && !store.keys.has(key)) {
      keys[j] = key;
      store.keys.add(key);
      addedKeys.push(key);
    }
    break;
  }

  const oldLen = oldTicks.length;
  const nextTicks: MinimapTick[] = [];
  nextTicks.length = tail.length + oldLen - 1;
  for (let j = 0; j < tail.length; j += 1) {
    const turn = tail[j]!;
    let key = keys[j];
    if (key === undefined) {
      key = store.keys.has(turn.key) ? repeatKey(turn) : turn.key;
      store.keys.add(key);
      addedKeys.push(key);
    }
    store.ids.add(turn.id);
    addedIds.push(turn.id);
    nextTicks[j] = makeTick(turn, key, j >= shift ? oldTicks[j - shift] : undefined);
  }
  for (let at = 1; at < oldLen; at += 1) nextTicks[shift + at] = oldTicks[at]!;

  const child: TickKeyNode = { store };
  node.next = { child, removedKeys, addedKeys, removedIds, addedIds };
  store.head = child;
  tickKeyNodes.set(nextTicks, child);
  return nextTicks;
}

function ticksOf(
  turns: readonly MinimapTurn[],
  previous: readonly MinimapTick[] = [],
  /// Where `previous` starts in `turns`: an older page's turns came in front of them.
  shift = 0,
): MinimapTick[] {
  const prevLen = previous.length;
  const had = prevLen > 0 ? new Map<string, string>() : undefined;
  if (had) {
    for (let i = 0; i < prevLen; i += 1) {
      const tick = previous[i]!;
      had.set(tick.id, tick.key);
    }
  }
  const len = turns.length;
  const keys: (string | undefined)[] = [];
  keys.length = len;
  const taken = new Set<string>();
  const ids = new Set<string>();
  let uniqueIds = true;
  // The keys the ticks already had, first.
  if (had) {
    for (let index = 0; index < len; index += 1) {
      const turn = turns[index]!;
      const key = had.get(turn.id);
      if (key === undefined || (key !== turn.key && key !== repeatKey(turn)) || taken.has(key)) continue;
      keys[index] = key;
      taken.add(key);
    }
  }
  const out: MinimapTick[] = [];
  out.length = len;
  for (let index = 0; index < len; index += 1) {
    const turn = turns[index]!;
    let key = keys[index];
    if (key === undefined) {
      key = taken.has(turn.key) ? repeatKey(turn) : turn.key;
      taken.add(key);
    }
    if (uniqueIds) {
      if (ids.has(turn.id)) uniqueIds = false;
      else ids.add(turn.id);
    }
    out[index] = makeTick(turn, key, index >= shift ? previous[index - shift] : undefined);
  }
  const store: TickKeyStore = { keys: taken, ids, uniqueIds, head: null as unknown as TickKeyNode };
  const node: TickKeyNode = { store };
  store.head = node;
  tickKeyNodes.set(out, node);
  return out;
}

/// The turn the reader is in: the last prompt above a third of the way down the viewport.
/// A row's layout top by index, undefined past the rows (an estimate's `tops[index]`, or a
/// placement's index read for only the rows asked).
export type RowTops = ((index: number) => number | undefined) & {
  /// Where a row's own box ends: its top and its height, without the gap the next row takes over
  /// itself. Absent on a reader of tops alone, where the next row's top stands in (`visibleTurns`).
  end?: (index: number) => number | undefined;
};

/// RowTops over a placed layout's geometry.
export const rowTopsOf = (geometry: {
  count: number;
  topAt: (index: number) => number;
  heightAt?: (index: number) => number;
}): RowTops => {
  const tops: RowTops = (index) => (index >= 0 && index < geometry.count ? geometry.topAt(index) : undefined);
  const { heightAt } = geometry;
  if (heightAt)
    tops.end = (index) => (index >= 0 && index < geometry.count ? geometry.topAt(index) + heightAt(index) : undefined);
  return tops;
};

export function currentTurn(
  turns: Pick<ReadonlyArray<MinimapTurn>, "length" | "at">,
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
    // A turn newer than the rows (railRows.ts `later`, index -1) has no top: it is below every held one.
    // A held turn not yet placed reads as above.
    const turn = turns.at(middle)!;
    if ((tops(turn.index) ?? (turn.index < 0 ? Infinity : 0)) <= anchor) low = middle + 1;
    else high = middle;
  }
  return Math.max(firstLoaded, low - 1);
}

/// The turns on screen, first to last, as the Codex rail's IntersectionObserver sees them. Codex
/// observes each turn's block, which starts LANDING_OFFSET (35 px) above its bubble, with a -16 px top
/// margin. So a turn stops counting once the next bubble is within 35 + 16 px of the top: a just-jumped
/// prompt is the first lit turn. A bubble draws THREAD_PADDING_TOP below its layout top, so the cutoff
/// is a layout top at or above `scrollTop + LANDING_OFFSET`. At the bottom a turn counts once its
/// bubble is on screen: our turns have no block above the bubble.
///
/// `first` to `last` is where the reader is: the rail keeps that band in its own view. `lit` is the
/// first of them whose own message is in the view, and the rail lights `lit` to `end`: a reader deep
/// in a long reply sees no prompt, so no tick is lit (`lit` is past `last`). A message counts until
/// its box (`RowTops.end`) leaves the view's top, `cover` px of which are under a floating tab row.
/// So `first` can be out (with every prompt below the view too), and a prompt before `first` can be
/// in: two short prompts sent one after the other both show above the landing line.
///
/// `end` is the last lit tick: the last prompt whose box starts above the view's foot, `seen` px under
/// the scroller's top (the bottom stack's top). That is not `last`: the band ends above the room under
/// the last row, which is more than the stack, so a prompt shows just above the composer before the
/// band holds it; and a stack that grew covers a prompt the band still holds. No tick is lit when
/// `lit` is past `end`.
export type TurnBand = { first: number; last: number; lit: number; end: number };
export function visibleTurns(
  turns: Pick<ReadonlyArray<MinimapTurn>, "length" | "at">,
  tops: RowTops,
  totalHeight: number,
  scrollTop: number,
  viewportHeight: number,
  firstLoaded = 0,
  cover = 0,
  seen = viewportHeight,
): TurnBand {
  // No turn is loaded: no prompt is in the view, so no tick is lit.
  if (firstLoaded >= turns.length) return { first: 0, last: 0, lit: 0, end: -1 };
  const bottom = scrollTop + viewportHeight - THREAD_PADDING_TOP;
  const first = currentTurn(turns, tops, scrollTop + LANDING_OFFSET, 0, firstLoaded);
  const topOf = (at: number) => tops(turns.at(at)!.index) ?? totalHeight;
  let last = first;
  while (last + 1 < turns.length && topOf(last + 1) < bottom) last += 1;
  // A row draws THREAD_PADDING_TOP under its layout top, so it starts in the view that much later.
  const foot = scrollTop + seen - THREAD_PADDING_TOP;
  let end = last;
  while (end + 1 < turns.length && topOf(end + 1) < foot) end += 1;
  while (end > first && topOf(end) >= foot) end -= 1;
  const row = turns.at(first)!.index;
  // As `currentTurn` reads a top: a turn newer than the rows is below them, a held one not placed yet is above.
  const top = tops(row) ?? (row < 0 ? Infinity : 0);
  // A row draws THREAD_PADDING_TOP under its layout top, so its end does too.
  const edge = scrollTop + cover - THREAD_PADDING_TOP;
  const endsInView = (at: number) => {
    const index = turns.at(at)!.index;
    return ((index < 0 ? undefined : (tops.end?.(index) ?? tops(index + 1))) ?? totalHeight) > edge;
  };
  if (top >= foot || !endsInView(first)) return { first, last, lit: first + 1, end };
  let lit = first;
  while (lit > firstLoaded && endsInView(lit - 1)) lit -= 1;
  return { first, last, lit, end };
}

/// The rows the rail's own list keeps in its view, clear of its fades (`railScrollTop`): the band, and
/// a lit tick past either end of it. A prompt shows above the bottom stack before the band holds it,
/// and its lit tick is not left in the list's bottom fade.
export const keptBand = (band: TurnBand): { first: number; last: number } =>
  band.lit > band.end
    ? { first: band.first, last: band.last }
    : { first: Math.min(band.first, band.lit), last: Math.max(band.last, band.end) };

/// Whether two bands draw the same rail: the same place and the same lit ticks.
export const sameBand = (a: TurnBand, b: TurnBand): boolean =>
  a.first === b.first && a.last === b.last && a.lit === b.lit && a.end === b.end;

/// The scroll offset that lands a turn's prompt row (images, else bubble) LANDING_OFFSET below the viewport top.
export function turnScrollTop(turn: MinimapTurn, tops: RowTops): number {
  return Math.max(0, THREAD_PADDING_TOP + (tops(turn.index) ?? 0) - LANDING_OFFSET);
}

const PREVIEW_FENCE_RE = /^(?:```|~~~)/;
const PREVIEW_RULE_RE = /^([-*_])\1{2,}$/;
const PREVIEW_ITEM_RE = /^(?:[-*+]|\d+[.)])\s+(.*)$/;
const PREVIEW_HEADING_RE = /^#{1,6}\s+(.*)$/;
const PREVIEW_QUOTE_RE = /^>\s?/;
const PREVIEW_LINK_RE = /!?\[([^\]]*)\]\([^)]*\)/g;
const PREVIEW_EMPHASIS_RE = /(^|[^\w*])[*_]([^*_\s][^*_]*?)[*_](?=[^\w*]|$)/g;
const PREVIEW_INLINE_TOKENS_RE = /(`+)(.*?)\1|(\*\*|__)(.+?)\3/g;

function hasInlineSyntax(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (code === 96 || code === 42 || code === 95 || code === 91) return true;
  }
  return false;
}

function stripInlinePlain(value: string): string {
  let out = value;
  if (out.indexOf("[") >= 0) out = out.replace(PREVIEW_LINK_RE, "$1");
  if (out.indexOf("*") >= 0 || out.indexOf("_") >= 0) out = out.replace(PREVIEW_EMPHASIS_RE, "$1$2");
  return out;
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
    for (let i = 0; i < spans.length; i += 1) chars += spans[i]!.text.length;
    blocks.push({ kind, spans });
  };
  const flush = () => {
    if (paragraph.length) {
      push("paragraph", paragraph.length === 1 ? paragraph[0]! : paragraph.join(" "));
      paragraph = [];
    }
  };
  // A streaming reply previews on every token: stop once the preview is full and read line by line, not by splitting the whole reply.
  const mdLen = markdown.length;
  for (let start = 0; start <= mdLen;) {
    if (blocks.length >= maxBlocks || chars >= maxChars) break;
    const newline = markdown.indexOf("\n", start);
    const end = newline < 0 ? mdLen : newline;
    const line = markdown.slice(start, end).trim();
    start = end + 1;
    const c0 = line.charCodeAt(0);
    if ((c0 === 96 || c0 === 126) && PREVIEW_FENCE_RE.test(line)) {
      flush();
      fenced = !fenced;
      continue;
    }
    if (fenced) continue;
    if (
      !line ||
      c0 === 124 ||
      ((c0 === 45 || c0 === 42 || c0 === 95) && line.length >= 3 && PREVIEW_RULE_RE.test(line))
    ) {
      flush();
      continue;
    }
    if (c0 === 45 || c0 === 42 || c0 === 43 || (c0 >= 48 && c0 <= 57)) {
      const item = PREVIEW_ITEM_RE.exec(line);
      if (item) {
        flush();
        push("item", item[1]!);
        continue;
      }
    }
    if (c0 === 35) {
      const heading = PREVIEW_HEADING_RE.exec(line);
      if (heading) {
        flush();
        push("paragraph", heading[1]!);
        continue;
      }
    }
    paragraph.push(c0 === 62 ? line.replace(PREVIEW_QUOTE_RE, "") : line);
  }
  flush();
  return blocks;
}

function inlineSpans(text: string): ReplySpan[] {
  if (!text) return [];
  if (!hasInlineSyntax(text)) return [{ text, bold: false }];
  const spans: ReplySpan[] = [];
  const add = (value: string, bold: boolean, code = false) => {
    if (!value) return;
    const clean = code ? value : stripInlinePlain(value);
    if (!clean) return;
    const last = spans[spans.length - 1];
    if (last && last.bold === bold && Boolean(last.code) === code) last.text += clean;
    else spans.push(code ? { text: clean, bold, code: true } : { text: clean, bold });
  };
  PREVIEW_INLINE_TOKENS_RE.lastIndex = 0;
  let at = 0;
  for (let match = PREVIEW_INLINE_TOKENS_RE.exec(text); match; match = PREVIEW_INLINE_TOKENS_RE.exec(text)) {
    if (match.index > at) add(text.slice(at, match.index), false);
    add(match[1] ? match[2]! : match[4]!, !match[1], Boolean(match[1]));
    at = match.index + match[0].length;
  }
  if (at < text.length) add(text.slice(at), false);
  return spans;
}

/// The rail's `turns` and `ticks` with each run of adjacent other-chat messages (two or more held
/// turns with a sender, model.ts `promptSender`) folded into one tick (Leo,
/// 2026-11-03: "i've always been on the fence about messages from other chats showing up in that
/// prompt jump scroll rail individual elements"; incoming.experiment.ts). The folded tick keeps the
/// first message's key, row and jump target, so it stays one element as messages join, and a bookmark
/// marks that first message (ThreadMinimap `groupMarks`). Its card previews the last reply. Index-read
/// turns (index -1) are never folded, so `loadedStart` is unchanged.
///
/// Built per change of `ticks`, never per token: with no run both lists return as they are. With runs,
/// a token rebuilds the turn list and reuses each folded turn while its members are the same objects.
export function foldIncoming(
  turns: readonly MinimapTurn[],
  ticks: readonly MinimapTick[],
  loadedStart = 0,
): { turns: readonly MinimapTurn[]; ticks: readonly MinimapTick[] } {
  const runs = incomingRuns(ticks, loadedStart);
  if (!runs.ranges.length) return { turns, ticks };
  const folded: MinimapTurn[] = [];
  let at = 0;
  for (const [start, end] of runs.ranges) {
    for (; at < start; at += 1) folded.push(turns[at]!);
    folded.push(foldedTurn(turns.slice(start, end)));
    at = end;
  }
  for (; at < turns.length; at += 1) folded.push(turns[at]!);
  return { turns: folded, ticks: runs.ticks };
}

/// Whose prompts the rail shows, set from its right-click menu (Leo, 2026-11-07: "when you
/// right-click the left scroll rail, you should be able to ... filter out the other agent messages to
/// only your own, or filtering out your own to only the agent messages"): all, the person's own, or
/// only those they did not type (a tick's `others`: agent message, notice, task result).
export type RailFilter = "all" | "mine" | "agents";

/// A filter's kept ticks for one ticks list, and the kept turns it last read with them (`lastTurns` at
/// rewrite `lastRewrites`).
type FilteredTicksPlan = {
  indices: Int32Array;
  keptTicks: readonly MinimapTick[];
  loadedStart: number;
  lastTurns?: readonly MinimapTurn[];
  lastRewrites?: number;
  lastKeptTurns?: readonly MinimapTurn[];
};
const othersInTicks = new WeakMap<readonly MinimapTick[], boolean>();
const filteredPlans = new WeakMap<readonly MinimapTick[], Map<string, FilteredTicksPlan>>();

function ticksHaveOthers(ticks: readonly MinimapTick[]): boolean {
  let has = othersInTicks.get(ticks);
  if (has === undefined) {
    has = false;
    for (let at = 0; at < ticks.length; at += 1) {
      if (ticks[at]!.others) {
        has = true;
        break;
      }
    }
    othersInTicks.set(ticks, has);
  }
  return has;
}

function lowerBoundInt32(arr: Int32Array, target: number): number {
  let low = 0;
  let high = arr.length;
  while (low < high) {
    const mid = (low + high) >>> 1;
    if (arr[mid]! < target) low = mid + 1;
    else high = mid;
  }
  return low;
}

/// The turns and ticks a filter keeps, in order, and the new `loadedStart` (counts earlier indexed
/// turns kept). Pending ticks are dropped: they have no sender yet (ThreadMinimap).
export function filterTurns(
  turns: readonly MinimapTurn[],
  ticks: readonly MinimapTick[],
  loadedStart: number,
  filter: RailFilter,
): { turns: readonly MinimapTurn[]; ticks: readonly MinimapTick[]; loadedStart: number } {
  if (filter === "all") return { turns, ticks, loadedStart };
  if (filter === "mine" && !ticksHaveOthers(ticks)) return { turns, ticks, loadedStart };
  let byKey = filteredPlans.get(ticks);
  if (!byKey) filteredPlans.set(ticks, (byKey = new Map()));
  const cacheKey = `${filter}:${loadedStart}`;
  let plan = byKey.get(cacheKey);
  if (!plan) {
    const idxList: number[] = [];
    const keptTicks: MinimapTick[] = [];
    let start = 0;
    const wantAgents = filter === "agents";
    for (let at = 0; at < ticks.length; at += 1) {
      if ((ticks[at]!.others === true) !== wantAgents) continue;
      if (at < loadedStart) start += 1;
      idxList.push(at);
      keptTicks.push(ticks[at]!);
    }
    plan = { indices: Int32Array.from(idxList), keptTicks, loadedStart: start };
    byKey.set(cacheKey, plan);
  }
  const { indices, keptTicks } = plan;
  const version = rewritesOf(turns);
  const shared =
    plan.lastTurns && plan.lastKeptTurns ? sharedWith(turns, plan.lastTurns, plan.lastRewrites!) : undefined;
  if (shared !== undefined) {
    // Kept turns before `shared` are the last read's: compare and copy only from there on.
    const last = plan.lastKeptTurns!;
    const from = lowerBoundInt32(indices, shared);
    let at = from;
    while (at < indices.length && last[at] === turns[indices[at]!]) at += 1;
    plan.lastTurns = turns;
    plan.lastRewrites = version;
    if (at === indices.length) return { turns: last, ticks: keptTicks, loadedStart: plan.loadedStart };
    const nextTurns = last.slice();
    for (; at < indices.length; at += 1) nextTurns[at] = turns[indices[at]!]!;
    plan.lastKeptTurns = nextTurns;
    return { turns: nextTurns, ticks: keptTicks, loadedStart: plan.loadedStart };
  }
  const keptTurns: MinimapTurn[] = [];
  for (let j = 0; j < indices.length; j += 1) keptTurns.push(turns[indices[j]!]!);
  plan.lastTurns = turns;
  plan.lastRewrites = version;
  plan.lastKeptTurns = keptTurns;
  return { turns: keptTurns, ticks: keptTicks, loadedStart: plan.loadedStart };
}

/// Whether a turn has what a kind's choice keeps (`errors` and on).
function turnHas(turn: MinimapTurn, show: RailShow): boolean {
  const metadata = turn.metadata;
  if (show === "errors") return metadata?.failed === true;
  if (show === "edits") return (metadata?.fileCount ?? 0) > 0;
  if (show === "tools") return (metadata?.toolCount ?? 0) > 0;
  if (show === "subagents") return metadata?.subagents === true;
  return false;
}

/// A turn's reply as its own rail entry: lands on the reply row, keeps the turn's card.
const replyEntries = new WeakMap<MinimapTurn, MinimapTurn>();
export function replyEntry(turn: MinimapTurn): MinimapTurn | undefined {
  const at = turn.replyAt;
  if (!at) return undefined;
  const kept = replyEntries.get(turn);
  if (kept) return kept;
  const entry: MinimapTurn = {
    ...turn,
    index: at.index,
    id: at.id,
    key: `${turn.key}#reply`,
    side: "reply",
    turn,
    members: undefined,
  };
  replyEntries.set(turn, entry);
  return entry;
}

/// A reply entry's tick, kept per prompt tick while the reply row stays: a streamed token makes a new
/// turn (the card reads it) but leaves the ticks alone, so the tick list renders nothing.
const replyTicks = new WeakMap<MinimapTick, MinimapTick>();
function replyTick(tick: MinimapTick, at: { id: string }): MinimapTick {
  const kept = replyTicks.get(tick);
  if (kept && kept.id === at.id) return kept;
  const entry: MinimapTick = {
    ...tick,
    id: at.id,
    key: `${tick.key}#reply`,
    side: "reply",
    from: undefined,
    others: undefined,
    members: undefined,
  };
  replyTicks.set(tick, entry);
  return entry;
}

/// The entries `show` keeps, in transcript order, and the new `loadedStart` (as filterTurns). A reply
/// entry is in both lists. Every choice but `received` ticks only the person's prompts (Leo, 2026-11-27:
/// "honestly non-user messages shouldnt appear in the scroll rail
/// anymore"); non-user replies keep theirs. Earlier indexed prompts follow `keepsIndexed` (others are
/// dropped by `PromptHeads.persons`).
export function railEntries(
  turns: readonly MinimapTurn[],
  ticks: readonly MinimapTick[],
  loadedStart: number,
  show: RailShow,
): { turns: readonly MinimapTurn[]; ticks: readonly MinimapTick[]; loadedStart: number } {
  if (show === "prompts" || show === "mine" || show === "received")
    return filterTurns(turns, ticks, loadedStart, show === "received" ? "agents" : "mine");
  const keptTurns: MinimapTurn[] = [];
  const keptTicks: MinimapTick[] = [];
  let start = 0;
  for (let at = 0; at < turns.length; at += 1) {
    const turn = turns[at]!;
    const reply = replyEntry(turn);
    const before = keptTurns.length;
    const tick = ticks[at]!;
    const replyRow = reply && turn.replyAt ? replyTick(tick, turn.replyAt) : undefined;
    if (show === "everything") {
      if (!tick.others) {
        keptTurns.push(turn);
        keptTicks.push(tick);
      }
      if (reply && replyRow) {
        keptTurns.push(reply);
        keptTicks.push(replyRow);
      }
    } else if (show === "replies") {
      if (reply && replyRow) {
        keptTurns.push(reply);
        keptTicks.push(replyRow);
      }
    } else if (turnHas(turn, show)) {
      keptTurns.push(reply ?? turn);
      keptTicks.push(replyRow ?? tick);
    }
    if (at < loadedStart) start += keptTurns.length - before;
  }
  return { turns: keptTurns, ticks: keptTicks, loadedStart: start };
}

/// Whether `show` keeps the chat's indexed prompts (older than the held rows; railRows.ts).
export const keepsIndexed = (show: RailShow) => show === "prompts" || show === "mine" || show === "everything";

/// `next`, or `previous` when it holds the same entries, so a streamed token that changes no entry
/// does not re-render ticks.
export function sameEntries<T>(previous: readonly T[] | undefined, next: readonly T[]): readonly T[] {
  if (!previous || previous.length !== next.length) return next;
  for (let at = 0; at < next.length; at += 1) if (previous[at] !== next[at]) return next;
  return previous;
}

const runsByTicks = new WeakMap<
  readonly MinimapTick[],
  { loadedStart: number; ranges: [number, number][]; ticks: readonly MinimapTick[] }
>();

/// The runs of two or more adjacent held ticks with a sender, and the folded ticks.
function incomingRuns(ticks: readonly MinimapTick[], loadedStart: number) {
  const held = runsByTicks.get(ticks);
  if (held && held.loadedStart === loadedStart) return held;
  const ranges: [number, number][] = [];
  for (let start = loadedStart; start < ticks.length;) {
    if (ticks[start]!.from === undefined) {
      start += 1;
      continue;
    }
    let end = start + 1;
    while (end < ticks.length && ticks[end]!.from !== undefined) end += 1;
    if (end - start > 1) ranges.push([start, end]);
    start = end;
  }
  let folded: readonly MinimapTick[] = ticks;
  if (ranges.length) {
    const list: MinimapTick[] = [];
    let at = 0;
    for (const [start, end] of ranges) {
      for (; at < start; at += 1) list.push(ticks[at]!);
      const members: string[] = [];
      for (let i = start; i < end; i += 1) members.push(ticks[i]!.id);
      list.push({ ...ticks[start]!, from: sendersSlice(ticks, start, end), members });
      at = end;
    }
    for (; at < ticks.length; at += 1) list.push(ticks[at]!);
    folded = list;
  }
  const result = { loadedStart, ranges, ticks: folded };
  runsByTicks.set(ticks, result);
  return result;
}

/// A run's senders, each once, in first-written order.
function sendersSlice(run: readonly Pick<MinimapTurn, "from">[], start: number, end: number): string {
  let first: string | undefined;
  let out = "";
  let seen: Set<string> | undefined;
  for (let i = start; i < end; i += 1) {
    const from = run[i]!.from;
    if (from === undefined) continue;
    if (first === undefined) {
      first = from;
      out = from;
      continue;
    }
    if (from === first) continue;
    if (!seen) {
      seen = new Set([first, from]);
      out = `${out}, ${from}`;
    } else if (!seen.has(from)) {
      seen.add(from);
      out = `${out}, ${from}`;
    }
  }
  return out;
}

const senders = (run: readonly Pick<MinimapTurn, "from">[]) => sendersSlice(run, 0, run.length);

const foldedTurns = new WeakMap<MinimapTurn, { run: readonly MinimapTurn[]; turn: MinimapTurn }>();

/// One turn for a run: first message's place and key, the run's senders and all member rows, with the
/// last message's reply and details.
function foldedTurn(run: readonly MinimapTurn[]): MinimapTurn {
  const first = run[0]!;
  const held = foldedTurns.get(first);
  const last = run.at(-1)!;
  // The run's card expands to its last message's reply (`replyMore`), which streams in place.
  const lastReply = replyRowFor(last);
  if (held && held.run.length === run.length) {
    let same = true;
    for (let i = 0; i < run.length; i += 1) {
      if (held.run[i] !== run[i]) {
        same = false;
        break;
      }
    }
    if (same) {
      if (lastReply) replyRows.set(held.turn, lastReply);
      return held.turn;
    }
  }
  const members: string[] = [];
  for (let i = 0; i < run.length; i += 1) members.push(run[i]!.id);
  const turn: MinimapTurn = {
    ...first,
    from: senders(run),
    reply: last.reply,
    metadata: last.metadata,
    members,
  };
  if (lastReply) replyRows.set(turn, lastReply);
  foldedTurns.set(first, { run, turn });
  return turn;
}

/// The choices that keep something in this chat (others offered disabled); every prompt always.
/// Kept as a running union (`offeredRuns`), so an update reads only turns after the last kept: reading
/// whole walked every turn per streamed record (0.15 ms at 20,000 rows, bench/transcript-replay.bench.ts PROFILE=1).
type OfferedRun = {
  turns: readonly MinimapTurn[];
  /// `turns`' rewrite count when read (rewritesOf).
  rewrites: number;
  ticks: readonly MinimapTick[];
  length: number;
  unions: Uint16Array;
  union: number;
  offered: ReadonlySet<RailShow>;
};
const OFFERED_CACHE_LIMIT = 4;
const offeredRuns: OfferedRun[] = [];

function findOfferedRun(turns: readonly MinimapTurn[], ticks: readonly MinimapTick[]): OfferedRun | undefined {
  const agree = agreed.get(turns);
  let fallback: OfferedRun | undefined;
  for (let i = 0; i < offeredRuns.length; i += 1) {
    const run = offeredRuns[i]!;
    if (run.turns === turns && run.ticks === ticks) return run;
    if (agree && agree.list === run.turns) return run;
    if (!fallback && run.ticks === ticks) fallback = run;
  }
  return fallback;
}

export function railShowsOffered(turns: readonly MinimapTurn[], ticks: readonly MinimapTick[]): ReadonlySet<RailShow> {
  const last = findOfferedRun(turns, ticks);
  const len = turns.length;
  let from = 0;
  if (last) {
    // A list rewritten in place since it was read (a dropped render's retry) shares nothing known.
    const turnsFrom =
      rewritesOf(last.turns) !== last.rewrites
        ? 0
        : (sharedWith(turns, last.turns, last.rewrites) ?? keptPrefix(last.turns, turns));
    const ticksFrom = last.ticks === ticks ? Math.min(last.length, ticks.length) : keptPrefix(last.ticks, ticks);
    from = Math.min(turnsFrom, ticksFrom, last.length, len);
    if (from === len && len === last.length) {
      last.turns = turns;
      last.rewrites = rewritesOf(turns);
      last.ticks = ticks;
      return last.offered;
    }
  }
  let unions: Uint16Array;
  if (last && last.unions.length >= len) {
    unions = last.unions;
  } else {
    unions = new Uint16Array(Math.max(len, last ? last.unions.length * 2 : 0));
    if (last && from > 0) unions.set(last.unions.subarray(0, from));
  }
  let union = from > 0 ? unions[from - 1]! : OFFERED_BIT.prompts;
  for (let at = from; at < len; at += 1) {
    const turn = turns[at]!;
    union |= OFFERED_BIT[ticks[at]?.others ? "received" : "mine"];
    if (turn.replyAt) union |= OFFERED_BIT.replies | OFFERED_BIT.everything;
    for (const kind of TURN_KINDS) if (turnHas(turn, kind)) union |= OFFERED_BIT[kind];
    unions[at] = union;
  }
  let offered: ReadonlySet<RailShow>;
  if (last && union === last.union) {
    offered = last.offered;
  } else {
    const next = new Set<RailShow>();
    for (let i = 0; i < RAIL_SHOWS.length; i += 1) {
      const each = RAIL_SHOWS[i]!;
      if ((union & OFFERED_BIT[each]) !== 0) next.add(each);
    }
    offered = next;
  }
  if (last) {
    last.turns = turns;
    last.rewrites = rewritesOf(turns);
    last.ticks = ticks;
    last.length = len;
    last.unions = unions;
    last.union = union;
    last.offered = offered;
    const idx = offeredRuns.indexOf(last);
    if (idx > 0) {
      offeredRuns.splice(idx, 1);
      offeredRuns.unshift(last);
    }
  } else {
    offeredRuns.unshift({ turns, rewrites: rewritesOf(turns), ticks, length: len, unions, union, offered });
    if (offeredRuns.length > OFFERED_CACHE_LIMIT) offeredRuns.pop();
  }
  return offered;
}
const TURN_KINDS = ["errors", "edits", "tools", "subagents"] as const;
const OFFERED_BIT = Object.fromEntries(RAIL_SHOWS.map((each, at) => [each, 1 << at])) as Record<RailShow, number>;
