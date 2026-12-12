// The virtual stack reads the same lengths as the generated CSS grid tokens.
import grid from "../../../../schemas/layout-grid/layout-grid.json";

export const gridLength = (name: string): number => {
  const metric = grid.metrics.find((value) => value.name === name);
  // l10n-allow: developer invariant on the bundled grid schema; fails at load, never in front of a person.
  if (!metric) throw new Error(`Missing layout grid metric: ${name}`);
  return metric.pt;
};
export const TRANSCRIPT_BLOCK_GAP = gridLength("gap-block");
export const TRANSCRIPT_INNER_GAP = gridLength("gap-inner");
export const TRANSCRIPT_TURN_GAP = gridLength("gap-turn");
export const TRANSCRIPT_COMPOSER_GAP = gridLength("gap-composer");
/// Codex leaves 16px between transcript items, including prose next to activity.
export const TRANSCRIPT_RUN_GAP = gridLength("gap-run");
/// Reply footer (design/transcript-spacing.md "Reply footer"; Leo, 2026-11-02: "didn't i always
/// say we can do it like chatgpt"): ChatGPT's 32 button around a 20 glyph, 8 under the reply's last
/// line, then the block gap.
export const TRANSCRIPT_FOOTER_GAP = gridLength("gap-footer");
export const TRANSCRIPT_FOOTER_CONTROL = gridLength("transcript-footer-control");
/// Air a one-line row gets over its 22 line of words, split evenly above and below: one token for every
/// activity, tool, notice and message row (conversation.css `--cv-row-air`). Leo, 2026-11-22 10:55Z: "it's just too much
/// text crammed together. let's just follow the newer chatgpt that his this sort of spacing ... just add some
/// more. our is too much of a dense eyesore right now." Gallery `agent-pane.row-air` (`<html data-row-air>`); `shipped` is the default.
export const ROW_AIR_LOOKS = {
  /// Before: the 22 pitch (#29965), rows flush.
  before: 0,
  /// Candidate A: a 28 pitch.
  a: 6,
  /// Candidate C: a 34 pitch, ChatGPT's 33.
  c: 12,
  /// The pick: a 32 pitch.
  shipped: 10,
} as const;
export type RowAirLook = keyof typeof ROW_AIR_LOOKS;
export function rowAirLook(): RowAirLook {
  const set = typeof document === "undefined" ? undefined : document.documentElement?.dataset?.rowAir;
  return set !== undefined && set in ROW_AIR_LOOKS ? (set as RowAirLook) : "shipped";
}
/// A one-line row's words: the 22 line it had before any air (#29965).
export const TRANSCRIPT_LINE_WORDS = 22;
/// A one-line row's height (conversation.css `--cv-tool-row-height`, "One-line row pitch", #29965): its line of words plus the row air.
export const TRANSCRIPT_LINE_ROW = TRANSCRIPT_LINE_WORDS + ROW_AIR_LOOKS.shipped;
/// The same for the look in force (`rowAirLook`), read per layout.
export const transcriptLineRow = (): number => TRANSCRIPT_LINE_WORDS + ROW_AIR_LOOKS[rowAirLook()];

/// The tool-row height as drawn by conversation.css. Tight and roomy gallery looks replace the
/// row-air metric with fixed pitches, so virtual placement reads the same document attribute.
export const transcriptToolRowHeight = (): number => {
  const spacing =
    typeof document === "undefined" ? undefined : document.documentElement?.dataset?.transcriptToolSpacing;
  if (spacing === "tight") return 20;
  if (spacing === "roomy") return 26;
  return transcriptLineRow();
};

/// The running turn's live line as the last row (`below`): the gap over it under a step or status row (model.ts
/// `isLiveStep`, MARK_LIVE_STEP), its row room and its word box are set here only. model.ts places it, conversation.css
/// draws it via the custom properties `transcriptLiveVars` sets, and transcriptSpacing.ts and tests derive from them
/// (Leo, 2026-11-15: "why do we have so many files that get affected
/// each time anyways").
///   `line`  one more one-line row, TRANSCRIPT_LINE_ROW tall (#29965)
///   `slot`  the footer's TRANSCRIPT_FOOTER_CONTROL slot under a reply, so what lands over it moves nothing
///           (cmux#24569)
/// Since #41213 made live-turn-work `runs` the default, the row flips between run and reply; a `line` row under a run
/// and a `slot` row under a reply moved the line 10 px each switch (transcript_replay.live.cls about 1.1, cmux#47098),
/// so the row stays `slot` (#43627, #47111). Its words are drawn in TRANSCRIPT_LIVE_LINE_BOX at the top of that row
/// under a run, reply or prompt, so nothing moves, including when the footer takes the slot. Leo, 2026-11-21 05:23Z:
/// "see the space/gap between tool calls and the current shimmer?
/// this isnt great." A 16 gap over a 32 box put its words 43 under a step row's centre; 8 over a 22 box puts them 30
/// under, one row pitch plus the 8 a footer stands under its reply (variant B).
/// `<html data-live-gap>` (gallery `agent-pane.chat-live-gap`) compares looks; `shipped` is the default.
export const LIVE_GAP_LOOKS = {
  /// Before: run gap (16) over the 32 slot, words centred in it.
  before: { gap: "gap-run", row: "slot", box: "slot" },
  /// The bare flip: footer gap (8) over a 22 row under a run, the 32 slot under a reply, words centred. It jumps.
  jumps: { gap: "gap-footer", row: "line", box: "slot" },
  /// Fallback: footer gap (8) over the 32 slot, words centred (35 under a step row's centre).
  slot8: { gap: "gap-footer", row: "slot", box: "slot" },
  /// Variant B: footer gap (8) over a 22 box at the top of the 32 slot, under every row.
  shipped: { gap: "gap-footer", row: "slot", box: "line" },
} as const satisfies Record<string, { gap: string; row: "line" | "slot"; box: "line" | "slot" }>;
export type LiveGapLook = keyof typeof LIVE_GAP_LOOKS;
export function liveGapLook(): (typeof LIVE_GAP_LOOKS)[LiveGapLook] {
  const set = typeof document === "undefined" ? undefined : document.documentElement.dataset.liveGap;
  return set !== undefined && set in LIVE_GAP_LOOKS ? LIVE_GAP_LOOKS[set as LiveGapLook] : LIVE_GAP_LOOKS.shipped;
}
const boxLength = (box: "line" | "slot", line = TRANSCRIPT_LINE_ROW) =>
  box === "slot" ? TRANSCRIPT_FOOTER_CONTROL : line;
const boxVar = (box: "line" | "slot") => (box === "slot" ? "var(--cv-footer-row)" : "var(--cv-tool-row-height)");
/// The room its row takes right under a step row.
export const TRANSCRIPT_LIVE_STEP_BOX = LIVE_GAP_LOOKS.shipped.row as "line" | "slot";
/// Grid token of the gap right under a step row: the footer gap, 8.
export const TRANSCRIPT_LIVE_STEP_GAP_TOKEN = LIVE_GAP_LOOKS.shipped.gap as string;
export const TRANSCRIPT_LIVE_STEP_GAP = gridLength(TRANSCRIPT_LIVE_STEP_GAP_TOKEN);
/// Its row's height under a step row at Interface Size 1.
export const TRANSCRIPT_LIVE_STEP_HEIGHT = boxLength(TRANSCRIPT_LIVE_STEP_BOX);
/// The box its words are drawn in, at the top of its row: a one-line row's 22.
export const TRANSCRIPT_LIVE_LINE_BOX = Math.min(boxLength(LIVE_GAP_LOOKS.shipped.box), TRANSCRIPT_LIVE_STEP_HEIGHT);
/// Live gap and row height under a step row for the look in force (`liveGapLook`), read per layout.
export const liveStepGap = (): number => gridLength(liveGapLook().gap);
export const liveStepHeight = (): number => boxLength(liveGapLook().row, transcriptLineRow());
/// Its box and gap as CSS custom properties on the transcript root (VirtualTranscript.tsx): conversation.css
/// uses `--cv-live-step-height`, `--cv-live-line-box`, and the gallery reads `--cv-live-step-gap`.
export function transcriptLiveVars(): Record<
  "--cv-live-step-height" | "--cv-live-step-gap" | "--cv-live-line-box",
  string
> {
  const look = liveGapLook();
  return {
    "--cv-live-step-height": boxVar(look.row),
    "--cv-live-step-gap": `var(--grid-${look.gap})`,
    "--cv-live-line-box": boxVar(look.box),
  };
}
/// Spec distance (transcriptSpacing.ts "step-to-live" and "...-to-live" status rows) from a one-line row's centre to the live line's centre, words centred in their box.
export const TRANSCRIPT_LINE_TO_LIVE_STEP =
  TRANSCRIPT_LINE_ROW / 2 + TRANSCRIPT_LIVE_STEP_GAP + TRANSCRIPT_LIVE_LINE_BOX / 2;

/// Interface scale the CSS grid tokens multiply by (desktop.css: `calc(24px *
/// var(--cmux-interface-scale, 1))`). The virtual stack uses the same factor so placed gaps match drawn ones at any Interface Size. Read once
/// per layout pass and in the transcript's render (model.ts `transcriptColumn`).
///
/// The app writes the scale inline on <html> (DesignSettings.interfaceScaleScript), so it is read
/// from that: `getComputedStyle(...).getPropertyValue` in render forced a style recalc, 3.8-5.1 ms of each reply token's 8-11 ms (bench/transcript-replay.bench.ts
/// PROFILE=1, long log). With no inline value the computed one is read once
/// and kept until <html>'s attributes change or the app says the scale changed.
export function gridScale(): number {
  if (typeof document === "undefined" || typeof getComputedStyle !== "function") return 1;
  const root = document.documentElement;
  const inline = (root as Partial<HTMLElement>).style?.getPropertyValue?.(INTERFACE_SCALE_VAR);
  const raw = parseFloat(inline || computedScale(root));
  return Number.isFinite(raw) && raw > 0 ? raw : 1;
}

const INTERFACE_SCALE_VAR = "--cmux-interface-scale";
/// Computed `--cmux-interface-scale` of a page with no inline one, while <html> holds still.
let computed: { root: Element; value: string } | undefined;
const computedScale = (root: Element): string => {
  // A stand-in root (a test's plain object) has no attributes to watch: read every time.
  if (typeof MutationObserver !== "function" || typeof Node === "undefined" || !(root instanceof Node))
    return getComputedStyle(root).getPropertyValue(INTERFACE_SCALE_VAR);
  if (computed?.root === root) return computed.value;
  const value = getComputedStyle(root).getPropertyValue(INTERFACE_SCALE_VAR);
  const kept = { root, value };
  computed = kept;
  const forget = () => {
    if (computed === kept) computed = undefined;
    watch.disconnect();
    root.ownerDocument.defaultView?.removeEventListener("cmux-ui-scale-change", forget);
  };
  const watch = new MutationObserver(forget);
  watch.observe(root, { attributes: true });
  root.ownerDocument.defaultView?.addEventListener("cmux-ui-scale-change", forget);
  return value;
};

/// What a row is for the gap rules (grid.md 5.5). Kept per row so a placement skipping DOM-empty rows still picks the gap from neighbours that draw.
export const MARK_OTHER = 0;
export const MARK_PROMPT = 1;
export const MARK_MESSAGE = 2;
export const MARK_INDICATOR = 3;
/// A settled turn's footer with nothing to show at rest (turns.ts isEmptyFooter): no height, hover controls laid over the gap above. A failed or stopped turn's footer (card, Continue) is content with this mark too.
export const MARK_FOOTER = 4;
/// A step row: a tool run or one-line activity row (model.ts `isLineRow`). Consecutive step rows
/// sit flush, 22px apart top to top (design/chat-transcript.md "One-line row pitch", #29965);
/// the block gap is around a run only.
export const MARK_STEP = 5;
/// A finished reply's footer row (buttons, then time): ChatGPT's 32 line, 8 under the reply.
export const MARK_FOOTER_ROW = 6;
/// The running turn's last-row line (`below`): the slot its footer takes when the turn
/// ends, same place and height (chat-transcript.md "A turn that
/// ends moves nothing").
export const MARK_FOOTER_SLOT = 7;
/// A status row that is not a step row (model.ts `isStatusRow`: background task or subagent end, background turn line, compaction, failover, ...): one quiet line flush with
/// neighbouring step and status rows, a run gap from surrounding prose (row-alignment.test.ts: every status row between two replies has
/// one gap above and below).
export const MARK_STATUS = 8;
/// A finished turn's "Worked for" line (model.ts `WORKED`). Its rule sits between its words
/// and the next row, so the room under it is the row's own (conversation.css
/// `.cv-worked.has-divider.is-toggle`) and no stack gap follows inside the turn (Lucas,
/// 2026-11-07, Codex parity). Toward rows above, it is a step row.
export const MARK_WORKED = 9;
/// An edited-files card (turnChanges/sessionRows.ts `isEditRow`): a bordered card, not a line. It
/// stands the run gap from one-line rows and prose, never flush under "Subagent finished" or a tool run (Lucas, 2026-11-08). Toward a footer
/// row, prompt or the live line it is a step row.
export const MARK_CARD = 10;
/// The running turn's last-row line right under a step or status row (model.ts `isLiveStep`): box and
/// gap are TRANSCRIPT_LIVE_STEP_BOX and TRANSCRIPT_LIVE_STEP_GAP; under it, the room of a row of that box
/// (tailGap). Not a step, which would sit flush.
export const MARK_LIVE_STEP = 12;
/// The same line right under a step row whose last item is a thought (model.ts `isLiveThought`): it stands the run
/// gap a reply has under that thought (TRANSCRIPT_RUN_GAP), not the live step's 8, so the reply that takes its place
/// lands at its top and the thought's gap is its final 16 from the thought's first frame. Under the 8 the reply came
/// 8 lower than the line and everything over it moved up 8 more than the reply's own line, the reply overlapping the
/// line's words while the follow caught up (Leo, 2026-11-24: "the extra spacing after thinking added more layout
/// shifts"; test/agent-pane-thinking-cls.test.ts). Its box and the room under it are MARK_LIVE_STEP's.
/// Once the reply is drawn the same line ("Writing") sits TRANSCRIPT_FOOTER_GAP (8) under it, in the place the
/// turn's footer takes when the turn ends (test/agent-pane-stream-jitter.test.ts "a turn that ends leaves its reply
/// where it was"). So with "Working for" opened, where the follow lets go, the line comes down by the reply's first
/// line plus that 8 when the reply starts. Standing it 16 there instead would move the same 8 to the turn's end.
export const MARK_LIVE_THOUGHT = 13;
/// Added to a row's mark (reply or tool run) opening a turn the agent ran on its own, drawn as its own turn with no line over it (model.ts `opensBackgroundTurn`): a task
/// notification started it, not a prompt. It stands the turn gap from the row over it, as a prompt
/// does, so it never reads as the tail of the subagent or tool row above (Leo, 2026-11-08: "the
/// text in this situation isn't from the subagent?"). Toward later rows, it is its own mark.
export const MARK_OPENS_TURN = 64;
/// Added to a row heading a turn another agent's line opened (model.ts `gridMark`): the live line ("Thinking", "Working") right under that notice or message; or the notice or message itself right under the previous turn's "Worked
/// for" line when that footer draws nothing (no stack gap follows "Worked for", so it stood flush). Either stands the "Working for" head gap over it
/// (`workedHeadGap`). Toward later rows, it is its own mark.
export const MARK_HEADS_TURN = 128;
/// Added to the top row of a turn another agent's line opened (model.ts `topsIncomingTurn`): that notice or
/// message, or the turn's "Working for" / "Worked for" line, right under the previous turn's last reply
/// when that turn draws no footer (own-run turn, folded footer). It stands the
/// block gap (under a footer, the run gap, FOOTER_WORKING_GAP_LOOKS), not the 16 a status line
/// has under its own turn's prose, where the new turn read as the reply's tail (Leo, 2026-11-21: "it is
/// noticeably bad when you start a new working for whatever and there is no space before"; found by
/// replaying recorded chats through the chat simulator, sim/README.md). Toward later rows, it is
/// its own mark. (Bit 32: every mark fits the layout's Uint8Array.)
export const MARK_TOPS_TURN = 32;
/// A mark without its MARK_OPENS_TURN, MARK_HEADS_TURN and MARK_TOPS_TURN bits.
export const baseMark = (mark: number): number => mark & ~(MARK_OPENS_TURN | MARK_HEADS_TURN | MARK_TOPS_TURN);

type MarkedRow = {
  kind: string;
  incoming?: unknown;
  received?: unknown;
  text?: string;
  status?: string;
  resumable?: boolean;
  below?: boolean;
  turnCopy?: readonly unknown[];
  turnPhase?: string;
  /// A footer's Connect GitHub card (conversation/githubConnect.ts): content, like a failure card.
  githubConnect?: unknown;
  /// What the live line says the turn does (model.ts `liveState`).
  liveState?: string;
  /// A footer the turn that just ended keeps at the live line's slot (conversation/turnEndKeep.ts).
  turnEndKept?: true;
};
export function rowMark(row: MarkedRow): number {
  if (row.kind === "user" && !row.incoming && !row.received) return MARK_PROMPT;
  if (row.kind === "assistant" && (row.text?.length ?? 0) > 0) return MARK_MESSAGE;
  // A compaction's live line drawn as its turn's last row stands where its note lands when the
  // compaction ends (a status row), so the note takes its place and nothing under it moves: as the
  // footer's slot it stood the block gap under the prompt, 8 over the note's turn gap, and the prompt
  // sent behind it moved down 8 when the compaction ended (Leo, 2026-11-29: "when you press enter, the
  // stuff should just start playing").
  if (row.kind === "thinking" && row.below === true && row.liveState === "compacting") return MARK_STATUS;
  // The live line in the footer's slot (turns.ts WORKING, THINKING, by value).
  if ((row.kind === "working" || row.kind === "thinking") && row.below === true) return MARK_FOOTER_SLOT;
  // The live line (turns.ts WORKING, THINKING, by value: module stays import-free).
  // The running turn's header is that clock too (turns.ts `turnHeaderId`).
  if (row.kind === "working" || row.kind === "thinking" || (row.kind === "worked" && row.turnPhase === "running"))
    return MARK_INDICATOR;
  if (row.kind === "turnSummary")
    // Inverse of turns.ts isEmptyFooter, inline to stay import-free (a kept footer, turnEndKeep.ts,
    // is never empty).
    return row.status !== "failed" &&
      row.status !== "error" &&
      !row.githubConnect &&
      (row.turnEndKept === true || (row.text?.length ?? 0) > 0 || (row.turnCopy?.length ?? 0) > 0)
      ? MARK_FOOTER_ROW
      : MARK_FOOTER;
  return MARK_OTHER;
}

/// Gap over a turn's "Working for"/"Worked for" line right under a one-line row (transcriptGap), and over a
/// MARK_HEADS_TURN row: `row` (shipped), the gap `<html data-row-gap>` gives "Worked for" under a line (rowGapLook
/// `workedAfterLine`, run gap 16 default, #48591); `run`, 16; `block`, 24; `turn`, 32 under a prompt;
/// `flush`, the old 0 (gallery `agent-pane.working-turn-gap`, `<html data-worked-head-gap>`). Read only for such a pair.
export type WorkedHeadGapLook = "row" | "flush" | "run" | "block" | "turn";
export function workedHeadGapLook(): WorkedHeadGapLook {
  const set = typeof document === "undefined" ? undefined : document.documentElement?.dataset.workedHeadGap;
  return set === "flush" || set === "run" || set === "block" || set === "turn" ? set : "row";
}
const workedHeadGap = (): number => {
  const look = workedHeadGapLook();
  return look === "flush"
    ? 0
    : look === "run"
      ? TRANSCRIPT_RUN_GAP
      : look === "block"
        ? TRANSCRIPT_BLOCK_GAP
        : look === "turn"
          ? TRANSCRIPT_TURN_GAP
          : rowGapLook().workedAfterLine;
};

const isLineMark = (mark: number): boolean => mark === MARK_STEP || mark === MARK_STATUS || mark === MARK_WORKED;

/// Gaps a one-line row stands over a turn boundary, px at Interface Size 1 (design/chat-surfaces.md "Row rhythm"). Gallery `agent-pane.chat-row-spacing` compares looks (`<html data-row-gap>`); `shipped` is default. `opensAfterLine`: a background turn's first row under a one-line row (was turn gap 32, a blank band). `workedAfterLine`: "Worked for" under one (was flush, 0).
export const ROW_GAP_LOOKS = {
  before: { opensAfterLine: TRANSCRIPT_TURN_GAP, workedAfterLine: 0 },
  tight: { opensAfterLine: 0, workedAfterLine: 8 },
  shipped: { opensAfterLine: 0, workedAfterLine: TRANSCRIPT_RUN_GAP },
  roomy: { opensAfterLine: 0, workedAfterLine: TRANSCRIPT_BLOCK_GAP },
} as const;
export type RowGapLook = keyof typeof ROW_GAP_LOOKS;
export function rowGapLook(): (typeof ROW_GAP_LOOKS)[RowGapLook] {
  const set = typeof document === "undefined" ? undefined : document.documentElement.dataset.rowGap;
  return set !== undefined && set in ROW_GAP_LOOKS ? ROW_GAP_LOOKS[set as RowGapLook] : ROW_GAP_LOOKS.shipped;
}

/// The gap from a reply's footer row (Copy, Branch, ...) to the next turn's "Working for" / "Worked for" line, the
/// waiting indicator or a step row (a woken turn's first tool row, another agent's line), in px at Interface Size 1. It matched no rule and stood the block gap (24): the 24 buttons sit
/// centred in their 32 row and the 20 line in its 32 row, so it read as ~38 from the icons to the words (Leo,
/// 2026-11-25: "did we identify the cause between the gap here? betwen the copy branch etc buttons and the next
/// working for?"). Not flush either: "it is noticeably bad when you start a new working for whatever and there is no
/// space before" (Leo, 2026-11-21). It ships the run gap (16), the gap "Worked for" stands under any one-line row
/// (ROW_GAP_LOOKS `shipped`), so a new turn's line reads as a new run, not the footer's tail (8) nor a block away.
/// Gallery `agent-pane.woken-turn-gap` compares the looks (`<html data-footer-working-gap>`): `block` (24, before)
/// and `footer` (8). Read only for such a pair.
export const FOOTER_WORKING_GAP_LOOKS = {
  block: TRANSCRIPT_BLOCK_GAP,
  run: TRANSCRIPT_RUN_GAP,
  footer: TRANSCRIPT_FOOTER_GAP,
} as const;
export type FooterWorkingGapLook = keyof typeof FOOTER_WORKING_GAP_LOOKS;
export function footerWorkingGapLook(): FooterWorkingGapLook {
  const set = typeof document === "undefined" ? undefined : document.documentElement?.dataset.footerWorkingGap;
  return set === "block" || set === "footer" ? set : "run";
}

/// Two of the person's own messages with nothing drawn between them (a steer under the prompt or the prior steer): `turn` (32) ships, so each keeps its action row under its bubble (Leo, 2026-11-29: "these steered messages probably should just have enough space between to have the icons"); `group` (footer gap, 8, row beside the bubble) is the before (Leo, 2026-11-27: "potentially we can just stick the steered together"). Gallery `agent-pane.steer-group` (`<html data-own-message-gap>`).
export function ownMessagesJoin(): boolean {
  const set = typeof document === "undefined" ? undefined : document.documentElement?.dataset.ownMessageGap;
  return set === "group";
}

/// The rows an edited-files card stands the run gap from (`transcriptGap`). Module-level, as is
/// `isLine`: a closure made inside `transcriptGap` was garbage on every call, and a streamed token
/// asks for a leaf's gaps again (placedHeightIndex.ts `placesOf`).
const nearCard = (mark: number) =>
  mark === MARK_STEP || mark === MARK_STATUS || mark === MARK_MESSAGE || mark === MARK_CARD;
/// A one-line row: a step or a status line (`transcriptGap`).
const isLine = (mark: number) => mark === MARK_STEP || mark === MARK_STATUS;

/// One gap per adjacent pair, most specific rule first: waiting, turn, block. (Composer gap is tailGap's.) Gaps never add.
export function transcriptGap(previous: number, next: number): number {
  previous = baseMark(previous);
  if ((next & MARK_OPENS_TURN) !== 0) {
    // Under a one-line row (step, status line, "Worked for", group head) a turn's first row is one more line of the run: the turn gap left a blank band inside an opened group (Leo, 2026-11-21, video of an opened "Sent 3 messages, used a tool, ..." group: "spacing is off"). Prose opening a turn keeps the turn gap.
    if (!isLineMark(previous) || !isLineMark(baseMark(next))) return TRANSCRIPT_TURN_GAP;
    const gap = rowGapLook().opensAfterLine;
    if (gap > 0) return gap;
    next = baseMark(next);
  }
  // A turn another agent's line opened, under the turn before's last reply (MARK_TOPS_TURN).
  if ((next & MARK_TOPS_TURN) !== 0 && previous === MARK_MESSAGE) return TRANSCRIPT_BLOCK_GAP;
  // The live line under the notice or message that opened its turn, or that notice under the previous "Worked for" (was flush): same gap as the "Worked for" rule below.
  if ((next & MARK_HEADS_TURN) !== 0) return workedHeadGap();
  next = baseMark(next);
  // Two own messages with nothing drawn between them stand the turn gap apart, holding the upper one's action row; under the `group` look (ownMessagesJoin) they sit the footer gap apart and that row moves beside its bubble (conversation.css `acpmux-row--before-own-message`), so nothing overlaps.
  if (previous === MARK_PROMPT && next === MARK_PROMPT && ownMessagesJoin()) return TRANSCRIPT_FOOTER_GAP;
  if (previous === MARK_WORKED && next !== MARK_PROMPT) return 0;
  if (previous === MARK_WORKED) previous = MARK_STEP;
  // A turn's "Working for" or "Worked for" line opens that turn's work. Right under a one-line row
  // (the notice or another agent's line that opened the turn, or the turn before's last run when the
  // prompt draws nothing) it stood flush as one more step, and the new turn read as the old one's
  // tail (Leo, 2026-11-21: "it is noticeably bad when you start a new working for whatever and there
  // is no space before"). The "Working for" and the "Worked for" that replaces it stand the same gap.
  // (The "Working for" and the "Worked for" that replaces it stand the same gap, workedHeadGap.)
  // "Worked for" opens a finished turn's work: right under another turn's last one-line row it stood flush with it,
  // so "Sent to", another agent's line and "Worked for" read as one run (Leo, 2026-11-21: "way too close. no way.").
  if (next === MARK_WORKED && (previous === MARK_STEP || previous === MARK_STATUS)) return workedHeadGap();
  // The next turn's first row under a reply's footer row: "Working for"/"Worked for", the waiting indicator, or a step. A status line keeps the footer gap, below.
  if (previous === MARK_FOOTER_ROW && (next === MARK_WORKED || next === MARK_INDICATOR || next === MARK_STEP))
    return FOOTER_WORKING_GAP_LOOKS[footerWorkingGapLook()];
  if (next === MARK_WORKED) next = MARK_STEP;
  if ((previous === MARK_CARD && nearCard(next)) || (next === MARK_CARD && nearCard(previous)))
    return TRANSCRIPT_RUN_GAP;
  if (previous === MARK_CARD) previous = MARK_STEP;
  if (next === MARK_CARD) next = MARK_STEP;
  // A reply's footer sits 8 under its last line (Claude's placement, ChatGPT's 5); later rules give 24 or a prompt's turn gap.
  if ((next === MARK_FOOTER_ROW || next === MARK_FOOTER_SLOT) && previous === MARK_MESSAGE)
    return TRANSCRIPT_FOOTER_GAP;
  // A turn that ended on work (turns.ts endsOnWork): its footer row sits 8 under the run's last line, not a block gap (Leo, 2026-11-02: "this spacing would be good", on ChatGPT's row under the last line).
  if (next === MARK_FOOTER_ROW && (previous === MARK_STEP || previous === MARK_STATUS)) return TRANSCRIPT_FOOTER_GAP;
  // A status line right under a reply's footer row ("Background update", "Background task
  // finished", "Subagent finished", "4 background tasks finished": the agent's own work that came in
  // after the turn ended, and the line that opens the turn it woke) sits flush under the footer, as
  // Claude Code desktop draws "Message from subagent" right under the actions; 8 under it read as a
  // band between the two (Lucas, 2026-11-27: "less top padding and make it closer to the actions").
  // Never a block gap away with the turn gap under it, a lone line in the middle of the band (Leo,
  // 2026-11-04; design/transcript-spacing.md "Lone system rows"). Another agent's line or a tool run
  // there is a step row and opens the next turn: the run gap, above (footer-to-received).
  if (previous === MARK_FOOTER_ROW && next === MARK_STATUS) return 0;
  // Waiting for first output: the indicator under its prompt takes the block gap.
  if ((next === MARK_INDICATOR || next === MARK_FOOTER_SLOT) && previous === MARK_PROMPT) return TRANSCRIPT_BLOCK_GAP;
  if (previous === MARK_PROMPT || next === MARK_PROMPT) return TRANSCRIPT_TURN_GAP;
  // Any two one-line rows in a row, a status line among them ("Scheduled check", "Compacting the
  // conversation…", a background task's end), sit flush on the 22 pitch: one row height and no gap
  // (design/transcript-spacing.md rule 3; Leo, 2026-11-02, on a Claude chat where they stood a
  // block apart: "these are all so stupid looking").
  if (isLine(previous) && isLine(next)) return 0;
  // Live state is separate from completed activity (Leo, 2026-11-04: "the gap between tool calls and thinking needs to be bigger"): same run gap as activity to prose.
  if (isLine(previous) && (next === MARK_INDICATOR || next === MARK_FOOTER_SLOT)) return TRANSCRIPT_RUN_GAP;
  if (next === MARK_LIVE_STEP) return liveStepGap();
  if (next === MARK_LIVE_THOUGHT) return TRANSCRIPT_RUN_GAP;
  // A run or status line and the reply's prose around it sit 16 apart, either way.
  if ((isLine(previous) && next === MARK_MESSAGE) || (previous === MARK_MESSAGE && isLine(next)))
    return TRANSCRIPT_RUN_GAP;
  return TRANSCRIPT_BLOCK_GAP;
}

/// Gap between the last drawn row and the bottom stack's top. The waiting indicator is centred between its prompt and the stack (block gap both sides); a message, a reply's footer row, or an element followed by an empty turn footer (no height, hover controls in the gap) keeps the block gap; else the composer gap.
export function tailGap(last: number, beforeLast: number, footerAfter = false): number {
  last = baseMark(last);
  // The live line in a run gets the room under it of its box's row: an indicator's or the footer slot's.
  if (last === MARK_LIVE_STEP || last === MARK_LIVE_THOUGHT)
    last = liveGapLook().row === "slot" ? MARK_FOOTER_SLOT : MARK_INDICATOR;
  beforeLast = baseMark(beforeLast);
  if (footerAfter) return TRANSCRIPT_BLOCK_GAP;
  if (last === MARK_INDICATOR && beforeLast === MARK_PROMPT) return TRANSCRIPT_BLOCK_GAP;
  if (last === MARK_PROMPT || last === MARK_MESSAGE || last === MARK_FOOTER_ROW || last === MARK_FOOTER_SLOT)
    return TRANSCRIPT_BLOCK_GAP;
  return TRANSCRIPT_COMPOSER_GAP;
}

/// Over a floating stack (model.ts `REST_GAP`), the band under the last drawn row before the rest gap: a trailing turn footer's action row is centred in the block gap under its reply (conversation.css `.cv-turn-actions`), so the rest gap starts at its bottom edge; with no footer it starts at the row itself.
export function restBand(footerAfter: boolean): number {
  return footerAfter ? (TRANSCRIPT_BLOCK_GAP + gridLength("transcript-action-control")) / 2 : 0;
}

/// Whether a turn footer follows the last drawn row: only trailing rows that draw nothing.
export function footerAfter(marks: Uint8Array | undefined, heights: Float64Array): boolean {
  if (!marks) return false;
  for (let index = heights.length - 1; index >= 0 && heights[index] === 0; index -= 1)
    if (marks[index] === MARK_FOOTER) return true;
  return false;
}
