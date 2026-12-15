import {
  type AcpmuxActivity,
  type AcpmuxRow,
  type AcpmuxSnapshot,
  type ConversationLayout,
  contentsUnknown,
  isEditCard,
  isIncomingLine,
  isLiveLine,
  pathKey,
  SINCE_DIVIDER,
  isLineRow,
  LANE_NOTICE_BATCH,
  MESSAGE_RUN,
  notePreparedText,
  PENDING_MESSAGES,
  type PlacedLayout,
  type PreparedRow,
  type PreparedText,
  type PromptContentPart,
  QUEUED_MESSAGE,
  ROW_HEIGHT_WIDTHS,
  type RowHeight,
  type RowHeights,
  type StatusEdge,
  type TranscriptLayout,
} from "./modelTypes";
import { plainEditLabels } from "./plainEditLabels";
import { onlyQuietThoughts } from "./conversation/thoughts";
import { experimentArm } from "../../experiments/experiment";
import { nextStepCardHeight, permissionCardHeight } from "./permissions/cardHeight";
import { BUBBLE } from "./transcriptSpacing";
import {
  footerAfter,
  gridLength,
  MARK_FOOTER,
  MARK_FOOTER_ROW,
  MARK_LIVE_STEP,
  MARK_LIVE_THOUGHT,
  MARK_CARD,
  MARK_STATUS,
  MARK_STEP,
  MARK_OPENS_TURN,
  MARK_HEADS_TURN,
  MARK_TOPS_TURN,
  MARK_WORKED,
  rowMark,
  gridScale,
  restBand,
  tailGap,
  TRANSCRIPT_RUN_GAP,
  TRANSCRIPT_FOOTER_CONTROL,
  TRANSCRIPT_INNER_GAP,
  TRANSCRIPT_LINE_ROW,
  transcriptLineRow,
  liveStepHeight,
  transcriptGap,
} from "./transcriptGrid";
import { webSources } from "./conversation/webSourceList";
import { isRunPart } from "./conversation/runPartId";
import { keptPrefix } from "./conversation/prefixFlatMap";
import { LayoutCarry, layoutWork } from "./conversation/layoutCarry";
import { disclosureRevision } from "./conversation/disclosureStore";
import { outputTail, stripAnsi } from "./conversation/toolOutputModel";
import { MEMORY_OFFER, memoryCardState } from "./conversation/memoryInbox";
import { PRESET_APPROVAL } from "./conversation/presetApproval";
import { appHref, linkHref, safeHref } from "./replyHref";
import { SUBAGENTS } from "./subagents/subagent";
import { BACKGROUND_TURN } from "./conversation/backgroundTurns";
import { TASK_LINE } from "./conversation/taskLineKind";
import {
  isRunGroup,
  SUBAGENT_DONE,
  SUBAGENT_STARTED,
  SUBAGENT_EMPTY,
  SUBAGENT_ROW,
  WORKFLOW_CARD,
} from "./subagents/subagentRows";
import { STARTED_SESSIONS, hasStatusLine } from "./started/startedSessions";
import { PLAN_BUILD_KIND, planBuildHeight } from "./planBuild/planBuild";
import {
  COLLAPSED_PROMPT_LINES,
  PASTE_FROM_HEIGHT,
  PROMPT_MORE_HEIGHT,
  HUGE_PROMPT_HEAD_CHARS,
  collapsedPromptHeight,
  drawnBody,
  hasHugeTypedPart,
  isHugePrompt,
  promptHead,
  recordedBody,
} from "./conversation/promptCollapse";
import { sentPasteJoin } from "./conversation/sentPasteJoin.experiment";
import { attachmentOnlyPrompt, bubbleLayout, stripAttachments } from "./conversation/bubbleParts";
import { composerSettingsSnapshot } from "./composerSettings";
import { isPromptMarkdown } from "./conversation/promptMarkdown";
import { sentUIPick, sentUIPickSegments, type SentPromptSegment } from "./conversation/sentUIPickModel";
import { linkedImagePath, sentImageSize, sentVideoSize } from "./conversation/userBubbleModel";
import { sentVideoOf, sentVideosOf } from "./conversation/sentVideos";
import { fileSizeLabel, shownFileSize } from "./fileAttachmentModel";
import { mcpCall } from "./conversation/mcpCalls";
import { hidesEveryCall, visibleToolItems } from "./conversation/mcpPresentation";
import { subsessionCall } from "./conversation/subsessionCalls";
import { agentMessage } from "./conversation/agentMessages";
import { MessagePlacement } from "./conversation/messagePlacement";
import { isVisiblyEmptyMessage } from "./conversation/visibleMessage";
import {
  geometryFromArrays,
  geometryFromIndex,
  geometryOf,
  type IndexedLayoutGeometry,
  type LayoutGeometry,
} from "./conversationGeometry";
import { PASS_MARK, PlacedHeightIndex } from "./placedHeightIndex";

import { lexer, Tokenizer, type Token, type Tokens } from "marked";
import { runStretches, staysInSight, stretchStart, toolGroups, type ToolGroup } from "./conversation/toolGroups";
import {
  callDisclosureKey,
  callDisclosureKeys,
  disclosureOpen,
  sendDisclosureKey,
  viewChat,
} from "./conversation/transcriptDisclosureModel";
import { transcriptViewOf, type TranscriptView } from "./conversation/transcriptView";
import { groupDisclosureKey, runDisclosureKey, runLinks, thoughtIds } from "./conversation/turnRowsModel";
import { thoughtChoices } from "./conversation/thoughtChoices";
import { PREVIEW_LINES } from "./conversation/blockPartsModel";
import { blockWrapOf, fileBlockKind } from "./conversation/blockWrap";
import { toolFiles, type TurnFile } from "./diff";
import { cardOpen } from "./turnChanges/openStore";
import { runScroll } from "./conversation/runScroll.experiment";
import { acpmuxSendCalls } from "./conversation/acpmuxSends";
import { isFoldedRun } from "./conversation/toolRunSummary";
import { isQuietThought, isThought, thoughtParts } from "./conversation/thoughts";
import { RENDER_FRAME_MIN_HEIGHT } from "./conversation/renderCall";
import {
  DATE,
  isEmptyFooter,
  isFoldedCopy,
  NEXT_STEP,
  RENDER,
  THINKING,
  WALKTHROUGH,
  WORKED,
  WORKING,
} from "./conversation/turns";
import { chatAgentName } from "./agents";
import { type Translate, translate, currentLanguage } from "./i18n";
import { recapHeight } from "./conversation/recapPoints";
import { lastBlockBoundary } from "./conversation/incrementalMarkdown";
import { chiefEnvelope } from "./conversation/chiefEnvelope";
import { chatColumn, type ChatColumn } from "./chatWidth";
import {
  chatCodeBlock,
  chatDensityTextScale,
  chatDisplay,
  chatDisplayVariables,
  currentChatMetrics,
  type ChatMetrics,
  drawnFontSize,
  transcriptGapScale,
} from "./chatDisplay";
import { EDIT_DIFF_LANE, editDiffBox } from "./conversation/editDiffBox";
import { experimentSwitchOn } from "../../experiments/switches";
import { userBubbleBox } from "./conversation/transcriptLook";
import { messageOpened } from "./conversation/incomingOpened";
import { rowOpenState } from "./conversation/rowOpenState";
import { inboxThreadKey } from "./conversation/inboxNotice";
import { foldsThreads, inboxNoticeLook } from "./conversation/inboxNoticeLook";
import { noticeRowLook } from "./conversation/noticeRowLook";
import { fitsLine, newestWholeKey, readForIds, THREAD_PAGE, threadRead } from "./conversation/inboxThreadRead";
import { inboxThreadLook } from "./conversation/inboxThreadLook";
import { CLAMP_MORE_HEIGHT, CLAMPED_LINES } from "./conversation/lineCut";
import { laneNotice } from "./conversation/laneReport";
import { receivedLook } from "./conversation/receivedLook";
import { MESSAGE_PREVIEW_LINE_PT, messageLineLook } from "./conversation/messageLineLook";
import { ROW_METRIC } from "./rowMetric";
import { replyHeight } from "./replyHeight";
import { parseAnnotatedPrompt, withoutAnnotationsRow } from "./annotations/annotationModel";
import { isDiagram, isUnlabeledLang } from "./conversation/codeShape";

/// Metrics of conversation/conversation.css (`--cv-font-size`, `--cv-line-height`, `.cv-*`): text font,
/// line and code sizes follow the user's chat look (chatDisplay.ts); default 14px system-ui on 22.75px
/// lines, 12px code on 20px lines.
/// A reply or prompt is measured in its own text (look's `reply.*`, `userMessage.font*`; ChatMetrics
/// `reply`, `prompt`), as conversation.css rebinds them in `.cv-reply` and `.cv-user__bubble`.
const metrics = (): ChatMetrics => {
  const base = currentChatMetrics();
  if (measuringPart === null) return base;
  // A reply's prose measures in `replyMeasureFont` (proseFont); its line is the reply's own.
  if (measuringPart === "reply") return { ...base, lineHeight: base.reply.lineHeight };
  return { ...base, measureFont: base.prompt.measureFont, lineHeight: base.prompt.lineHeight };
};
/// Which part's row is being measured: the agent's reply (font set apart by a pack or look, chatDisplay.ts
/// `replyMeasureFont`, `.cv-reply`) or the person's prompt; layoutConversation sets it per row.
let measuringPart: "reply" | "prompt" | null = null;
/// Canvas font of the text measured: the reply's during a reply, else the chat's (or prompt's).
const proseFont = () => (measuringPart === "reply" ? metrics().replyMeasureFont : metrics().measureFont);
/// Codex's user bubble has 10px padding per side at the chat's density text scale (`.cv-user__bubble`:
/// grid Interface Size scale times the bubble's own). A look's padding (transcriptLook.ts userBubbleBox)
/// replaces the 10.
const userBubblePadding = () =>
  2 * (userBubbleBox(chatDisplay().transcriptLook).padBlock ?? 2.5 * gridLength("base")) * chatDensityTextScale();
/// Status line under a queued prompt (`.cv-user__status`: 4px above a 16px line).
const USER_STATUS_HEIGHT = 20;
/// Transcript rhythm (`--cv-meta-gap`, `--cv-meta-row`, `--cv-message-gap`, `--cv-turn-gap` in
/// conversation.css): meta row 4px under its message on a 24px line, 8px between messages, 16px between
/// turns.
const META_GAP = 0;
/// Grid lengths scale with Interface Size like their CSS tokens (desktop.css `calc(Npx *
/// var(--cmux-interface-scale, 1))`). layoutConversation sets the factor once per pass.
let chromeScale = 1;
const META_ROW_PT = gridLength("transcript-action-control");
const metaRow = () => META_ROW_PT * chromeScale;
/// A reply footer's line: its 32 buttons (transcriptGrid.ts `TRANSCRIPT_FOOTER_CONTROL`).
const footerRow = () => TRANSCRIPT_FOOTER_CONTROL * chromeScale;
/// A prompt's response annotations chip row over its bubble (UserBubble.tsx, annotations.css): the
/// 32 chip and its 8 gap.
const annotationChipRow = () => 40 * chromeScale;
/// Connect GitHub card above a footer: its line and button, in the failure card's padding.
const GITHUB_CONNECT_CARD = 56;
const MESSAGE_GAP = 0;
/// A collapsed sub-session disclosure (subagents/AgentCard.css): one 26px line plus rhythm margins.
/// Expanded Markdown is measured by the virtual transcript once opened.
const cardHeight = (_state: string) => 32;

/// Compact tool run rhythm (`conversation.css --cv-tool-row-height` and its run bottom gap).
const TOOL_RUN_TOP = 0;
/// A step row: tool run, live run line over its work, or one-line row (transcriptGrid.ts MARK_STEP).
const isStepRow = (row: AcpmuxRow) =>
  row.kind === "activity" ||
  row.kind === SUBAGENT_ROW ||
  (row.kind === SUBAGENTS && !isRunGroup(row)) ||
  isWorkedLine(row) ||
  isLineRow(row);
/// The live line (`below`) right under a step row or status row ("Subagent finished", "Scheduled check",
/// compaction): box and gap are transcriptGrid.ts's (TRANSCRIPT_LIVE_STEP_BOX, MARK_LIVE_STEP;
/// `.acpmux-row--below.acpmux-row--after-step`); waiting messages' head draws over it (pendingMessages.ts
/// `withWaitingRows`). Under a status row it took the footer's slot, 55 and 70 from neighbours (Leo,
/// 2026-11-03: "this is pretty bad spacing and formatting"; design/transcript-spacing.md rule 3).
export const isLiveStep = (row: AcpmuxRow, prev: AcpmuxRow | undefined) =>
  isLiveLine(row) && prev !== undefined && (isStepRow(prev) || isStatusRow(prev));
/// The live line under a step row that ends on a thought (transcriptGrid.ts MARK_LIVE_THOUGHT): it stands the
/// run gap the following reply stands, so the reply takes its place and nothing above it moves.
export const isLiveThought = (row: AcpmuxRow, prev: AcpmuxRow | undefined) => {
  if (prev?.kind !== "activity" || !isLiveStep(row, prev)) return false;
  const last = prev.items?.at(-1);
  return last !== undefined && isThought(last);
};
/// A row's kind for the gap rules (transcriptGrid.ts transcriptGap), `prev` the drawn row above.
/// A live line under a step is MARK_LIVE_STEP, not a flush step. `above` (the row over `prev`) tells a received
/// line under its own turn's "Working for" from one opening its turn (`headsIncomingTurn`).
export const gridMark = (row: AcpmuxRow, prev: AcpmuxRow | undefined, above?: AcpmuxRow): number =>
  ((wokenUnderFooter(row, prev) && wokenGapLook() === "tail") || noticeUnderFooter(row, prev)
    ? MARK_STATUS
    : rowGridMark(row, prev)) |
  (opensBackgroundTurn(row, prev) ? MARK_OPENS_TURN : 0) |
  (headsIncomingTurn(row, prev, above) ? MARK_HEADS_TURN : 0) |
  (topsIncomingTurn(row, prev) ? MARK_TOPS_TURN : 0);
/// Whether `row` tops a turn another agent's line opened, under the prior turn's last reply
/// (transcriptGrid.ts MARK_TOPS_TURN): that notice or message (not a steer into the running turn), or the turn's
/// "Working for" / "Worked for" line over it. A person's prompt has its own mark. O(1).
const topsIncomingTurn = (row: AcpmuxRow, prev: AcpmuxRow | undefined): boolean =>
  prev !== undefined &&
  prev.kind === "assistant" &&
  (prev.text?.length ?? 0) > 0 &&
  (isWorkedLine(row) ||
    (row.kind === "user" &&
      (row.incoming !== undefined || row.received !== undefined) &&
      row.incoming?.kind !== "hidden" &&
      row.steer === undefined));
/// Whether `row` heads a turn another agent's line opened (transcriptGrid.ts MARK_HEADS_TURN): the
/// running turn's live line right under that notice or message, or the notice or message itself right
/// under the closed "Worked for" line of a turn that ended on work (its footer draws nothing), where it
/// stood flush as that turn's last step. Under an opened "Worked for" the message is that fold's own
/// entry (the message that opened its turn, folded in as its first entry, turns.ts `foldsPrompt`, or one
/// received mid-turn): an activity row, flush as a tool row is there. With the head gap it stood 16
/// under the fold's rule, over its "Sent to" (Leo, 2026-11-22 08:29Z, ST-02: "this one seems to have an
/// unnecessary gap due to being a recieved message. these aren't categorized properly under our tool
/// call formatting"; sim scenario `received-sent-as-activity`). O(1).
/// Neither when the line sits under its own turn's "Working for" / "Worked for" (`worked-<its id>`,
/// conversation/turns.ts): that line already heads the turn, and the received line is one step of
/// its work, flush under it on the tool rows' pitch, with the live line a step's gap under it. The
/// head gap there drew it as a prompt, 16 under the turn's line and 16 over "Thinking" (Leo,
/// 2026-11-22: "sometimes you get these way-too-big gaps. i think it's the message recieving not
/// properly getting treated like the tool call ish thing it should be and instead as if it were a
/// message?"; sim/scenarios.ts `incoming-message-turn`, rule (d)).
const headsIncomingTurn = (row: AcpmuxRow, prev: AcpmuxRow | undefined, above?: AcpmuxRow): boolean =>
  prev !== undefined &&
  (prev.kind === "user"
    ? isLiveLine(row) && isStatusRow(prev) && !isOwnTurnLine(above, prev)
    : prev.kind === "worked" &&
      prev.foldOpen !== true &&
      row.kind === "user" &&
      isStatusRow(row) &&
      !(prev.turnPhase === "running" && isOwnTurnLine(prev, row)));
/// Under its own turn's closed "Worked for" the line still opens the next turn: the head gap stays
/// (test/received-sent-activity-gap.test.ts, ST-02); only the running header takes it as a step.
/// Whether `line` is the "Working for" / "Worked for" line of the turn `user` opened. O(1).
const isOwnTurnLine = (line: AcpmuxRow | undefined, user: AcpmuxRow): boolean =>
  line !== undefined && isWorkedLine(line) && line.id === `${WORKED}-${user.id}`;
/// Whether `row` is a notice line ("Background command finished", a task end that woke the agent) right under the
/// previous turn's footer row: like a status line it opens the woken turn flush under the footer
/// (transcriptGrid.ts). Another agent's message keeps its own gap (footer-to-received). O(1).
/// The footer check goes first: `incoming` is read only for a row under a footer row, so the pass stays one
/// `incoming` read per row (rowLayoutLinearity.test.ts "bookkeeping runs are visited linearly").
const noticeUnderFooter = (row: AcpmuxRow, prev: AcpmuxRow | undefined): boolean =>
  row.kind === "user" &&
  prev !== undefined &&
  rowMark(prev) === MARK_FOOTER_ROW &&
  !row.received &&
  row.incoming?.kind === "notice";
/// Whether `row` is the first tool row of a turn the agent ran on its own, right under the previous turn's footer
/// row: a background task's end woke the agent, and the task's line between draws nothing (backgroundTurns.ts
/// `drawsBackgroundLine`). O(1).
const wokenUnderFooter = (row: AcpmuxRow, prev: AcpmuxRow | undefined): boolean =>
  row.kind === "activity" &&
  row.inBackground !== undefined &&
  prev !== undefined &&
  prev.inBackground !== row.inBackground &&
  rowMark(prev) === MARK_FOOTER_ROW;
/// Every look the page can set that a row's mark, gap or height reads (`<html data-woken-gap>`,
/// `data-live-gap`, `data-row-gap`, `data-rest-gap`: wokenGapLook, transcriptGrid.ts liveGapLook and
/// rowGapLook, restRoom), as one string: a layout made under another is not one to take rows from
/// (conversation/layoutCarry.ts). Once per layout.
function pageLooks(): string {
  if (typeof document === "undefined") return "";
  const set = document.documentElement.dataset;
  return `${set.wokenGap ?? ""}|${set.liveGap ?? ""}|${set.rowGap ?? ""}|${set.restGap ?? ""}`;
}
/// How that row stands under the footer (gallery `agent-pane.woken-turn-gap`, `<html data-woken-gap>`): `block`
/// (shipped), the block gap any row under a footer stands; `turn`, the earlier turn gap; `tail`, flush like a status
/// line, in the hidden line's place. Read only for such a row.
export function wokenGapLook(): "block" | "turn" | "tail" {
  const set = typeof document === "undefined" ? undefined : document.documentElement.dataset.wokenGap;
  return set === "turn" || set === "tail" ? set : "block";
}
/// Whether `row` is the first drawn row of a turn the agent ran on its own that draws as its own
/// turn (a reply or a tool run with no background line over it, backgroundTurns.ts
/// `foldsBackground`): `prev`, the drawn row above, is neither its line nor one of its rows. O(1).
/// Right under "Worked for" it opens nothing: that line is the turn's header and keeps its own room
/// under its rule (transcriptGrid.ts MARK_WORKED), so a turn gap there doubled it (Leo, 2026-11-10:
/// "too much space in between here"). Right under a subagent's start line it opens nothing either:
/// that line says the agent started it, so nothing under it reads as the subagent's words, and the
/// reply keeps the run gap a reply has under any status line, whichever turn it came in (Leo,
/// 2026-11-14: "the spacing after the subagent starting is inconsistent? it grows too big"). Right
/// under a received line (a background task's notice, another agent's message) it opens nothing
/// either: that line is what the agent answers with the turn, its prompt, and a prompt is never
/// tracked as the turn's row (direct.ts), so the run under it took the 32 turn gap where every other
/// line in the group sits flush on the 22 pitch (Leo, 2026-11-16: "why is the background task space
/// after so big"; test/agent-pane-worked-group-pitch-browser.test.ts).
/// A tool row right under the ended turn's footer row opens nothing either (`wokenUnderFooter`): the
/// footer already closes the turn above, and the turn gap over a muted tool row, with no prompt in
/// it, left an empty band the hidden task line seemed to leave behind (Leo, 2026-11-15: "idk it
/// loads funny sometimes"). A reply there keeps the turn gap, as a prompt has.
export const opensBackgroundTurn = (row: AcpmuxRow, prev: AcpmuxRow | undefined): boolean =>
  row.inBackground !== undefined &&
  !(wokenUnderFooter(row, prev) && wokenGapLook() !== "turn") &&
  (row.kind === "activity" || (row.kind === "assistant" && (row.text?.length ?? 0) > 0)) &&
  prev !== undefined &&
  prev.kind !== WORKED &&
  prev.kind !== SUBAGENT_STARTED &&
  !(prev.kind === "user" && !prev.received && isIncomingLine(prev.incoming?.kind)) &&
  prev.inBackground !== row.inBackground &&
  !(prev.kind === BACKGROUND_TURN && prev.background?.id === row.inBackground);
/// A turn's "Worked for" line, or the running turn's "Working for" (turns.ts `shapeLiveTurn`), which keeps its
/// place and room.
const isWorkedLine = (row: AcpmuxRow) => row.kind === WORKED || (row.kind === WORKING && row.below !== true);
const rowGridMark = (row: AcpmuxRow, prev: AcpmuxRow | undefined): number =>
  isWorkedLine(row)
    ? MARK_WORKED
    : isEditCard(row)
      ? MARK_CARD
      : isStepRow(row)
        ? MARK_STEP
        : isLiveStep(row, prev)
          ? isLiveThought(row, prev)
            ? MARK_LIVE_THOUGHT
            : MARK_LIVE_STEP
          : isStatusRow(row)
            ? MARK_STATUS
            : rowMark(row);
const LIVE_STEP_EDGE = "+step";
/// One-line activity rows sit one row apart top to top (design/chat-transcript.md "One-line row pitch", #29965),
/// `--cv-tool-row-height`: the 22 line plus row air (transcriptGrid.ts ROW_AIR_LOOKS), per rowMetric.ts ROW_METRIC.
/// Room around "Worked for"'s rule (rowMetric.ts `ruleAbove`, `ruleBelow`; Leo, 2026-11-17: "these are too big"),
/// conversation.css `.cv-worked.has-divider.is-toggle`; no stack gap follows (MARK_WORKED).
const WORKED_GAP_PT = ROW_METRIC.ruleAbove + ROW_METRIC.ruleBelow;
/// Read once per layout pass (layoutConversation). `--cv-tool-row-height` is 22px plus row air at every Interface
/// Size (conversation.css `:root`), so it is not scaled: scaling put a closed group's line 22 × (scale − 1) px too
/// tall.
let lineRowPt = TRANSCRIPT_LINE_ROW;
const toolRowHeight = () => (editsEstimateOn() ? lineRowPt : lineRowPt * chromeScale);
/// Estimate for an opened run's call of unknown drawn height: one row, as calls stack flush (`.cv-tools` gap 0,
/// transcriptSpacing.ts call-pitch).
const callRow = () => toolRowHeight();
/// Settings > Advanced > Experiments > Expanded Edits Estimate (`experiments.expandedEditsEstimate`, default off;
/// Leo, 2026-11-24, ask-82b08b7ed7: UI changes wait behind a switch). On: an opened edits group is estimated at its
/// diff cards (`openEditsBody`), a tool row at its 22 px line at every Interface Size. Off: the old estimates.
const editsEstimateOn = () => experimentSwitchOn("expandedEditsEstimate");
/// A later part of a running turn's long run keeps the room the run's flex gap gave its first entry
/// (conversation/runParts.ts; conversation.css `.acpmux-row--run-part`).
const runPartTop = (row: AcpmuxRow) => (isRunPart(row) ? gridLength("base") * chromeScale : 0);
const TOOL_RUN_BOTTOM = 0;
/// A one-line row that is not a tool run (`isLineRow`) draws one tool row's line, like a one-call run (#29965; Leo,
/// 2026-11-01: "doesn't make sense for these to be spaced differently"). The stack's gap is the spacing, so the
/// frame is 0.
const LINE_FRAME = TOOL_RUN_TOP + TOOL_RUN_BOTTOM;
const lineRow = () => LINE_FRAME + toolRowHeight();
/// A message row (a send, SentMessageLine.tsx, AgentMessageRow.tsx; a received line; a folded group's head): one
/// tool row (default single look, conversation/messageLineLook.ts); in the stacked gallery look, plus its first
/// line's own line while shut and non-empty.
const messagePreviewLine = (shown: boolean) =>
  shown && messageLineLook() === "stacked" ? MESSAGE_PREVIEW_LINE_PT * chromeScale : 0;
const messageRowHeight = (preview: boolean) => toolRowHeight() + messagePreviewLine(preview);

/// Ordinary tool rows use the compact rhythm. Notes and specialized MCP cards keep a conservative estimate until
/// their renderer reports a measured height (a wait can hold several three-line replies).
/// A short interim note in a run (conversation.css `.cv-tool-note`): text on 20px lines at the column width, plain
/// status gap above and below. It wraps, so it is estimated from its text like a reply (cmux#31148).
const NOTE_LINE = 20;
/// Room above and below a note (#30400's --cv-note-gap): the run gap, as for prose by a run, since run lines are
/// otherwise flush (conversation.css `.cv-tool-note`).
const noteGap = () => TRANSCRIPT_RUN_GAP * chromeScale;
/// Prepared texts of notes for estimates; cleared past 256, as a row's are.
const notePrepared = new Map<string, PreparedText | null>();
function noteHeight(text: string | undefined, width: number): number {
  if (notePrepared.size > 256) notePrepared.clear();
  // `.cv-tool-note` wraps with `white-space: normal`, so newlines and space runs draw as one space: measure that way,
  // not as the replies' pre-wrap.
  const flat = text?.replace(/\s+/g, " ").trim();
  const lines = flat ? textHeight(flat, width, notePrepared, undefined, NOTE_LINE) : NOTE_LINE;
  return Math.max(NOTE_LINE, lines) + 2 * noteGap();
}
/// What a step's estimate reads of the reader's open lines (transcriptDisclosureModel.ts, thoughtChoices.ts): the
/// chat (`sessionId`) and a thought's id (`thought`, TurnRows.tsx `${rowId}:thought:<n>`). Without them a step is
/// estimated closed.
type StepState = { sessionId?: string; thought?: string };

/// The chat's transcript view (transcriptView.ts) as its rows open by: Normal, Thinking (thoughts open, and the runs
/// and groups that hold one) or Verbose (every run, group and call's output open too). Read once per layout
/// (`layoutConversation`), as the scale is.
let chatView: TranscriptView = "normal";
/// Whether line `key` draws open, as `useTranscriptDisclosure` reads it (transcriptDisclosureModel.ts): the reader's
/// choices are kept per view (`<chat>#<view>` outside Normal), and `verboseOpen` lines open by default in Verbose. The
/// estimate read Normal's choices and defaults in every view, so at Verbose each run drawn open (its 228 px scroll
/// box) was estimated as its closed line, and every such row grew by that much as it mounted above the reader
/// scrolling up: the offset had to follow each one (Leo, 2026-12-10, of Lucas's screen: "a lot of tool calls in the
/// transcript e.g. from gemini and scrolling up will cause hitches up and down a little bit ... the tool calling not
/// being calculated correctly").
function lineOpen(
  sessionId: string | undefined,
  key: string,
  defaultOpen: boolean,
  verboseOpen: boolean,
  links?: Parameters<typeof disclosureOpen>[3],
): boolean {
  const session = sessionId && chatView !== "normal" ? `${sessionId}#${chatView}` : sessionId;
  return disclosureOpen(session, key, defaultOpen || (verboseOpen && chatView === "verbose"), links);
}

function activityStepHeight(item: AcpmuxActivity, width: number, state: StepState = {}): number {
  const tool = item.tool;
  if (!tool) {
    if (item.kind === "note") return noteHeight(item.text, width);
    // A done thought is one tool line (ThoughtRow.tsx, StepThought), plus its text once opened: the reader's choice,
    // kept per view, else open in Thinking and Verbose (ThoughtRow.tsx `open`).
    if (isThought(item)) {
      const open =
        state.thought !== undefined &&
        (chatView === "normal"
          ? thoughtChoices.get(state.thought) === true
          : thoughtChoices.get(`${chatView}:${state.thought}`) !== false);
      return toolRowHeight() + (open ? openThoughtBody(item.text, width) : 0);
    }
    return callRow();
  }
  // A message to another agent (SendMessage, `acpmux send`, a sub-session's `send_message`) is one tool-row line
  // (AgentMessageRow.tsx); an opened `acpmux send` draws its message under it.
  const message = agentMessage(tool);
  if (message) return messageRowHeight(Boolean(message.text.trim())) + openSendBody(tool, width, state.sessionId);
  const mcp = mcpCall(tool);
  if (mcp) {
    const subsession = subsessionCall(tool, mcp);
    if (!subsession) return callRow();
    // Each card (cardHeight), a finished one's reply (replyHeight), and the Raw toggle's row.
    if ((subsession.tool === "wait" || subsession.tool === "list") && !subsession.running)
      return Math.max(
        40,
        subsession.sessions.reduce(
          (sum, session) =>
            sum +
            cardHeight(session.state) +
            (session.reply && session.state !== "working" ? replyHeight(session.reply) : 0),
          0,
        ) + toolRowHeight(),
      );
    // A start's card, its doing line while starting, and its prompt (cut like a reply).
    if (subsession.tool === "start" && subsession.prompt)
      return cardHeight("working") + replyHeight(subsession.prompt) + toolRowHeight();
    // A message to a sub-session is the sent-message row a shell `acpmux send` draws (SubsessionCallCard.tsx SentLine,
    // SentMessageLine.tsx): one tool row.
    if (subsession.tool === "send") return messageRowHeight(Boolean(subsession.text.trim()));
    return 40;
  }
  switch (tool.kind) {
    case "execute":
      return toolRowHeight() + openShellBody(tool, width, state.sessionId);
    case "read":
    case "edit":
    case "delete":
    case "move":
    case "fileChange":
    case "search":
      return toolRowHeight() + openCallBody(tool, state.sessionId);
    // A web call's sources chip draws a 24px line 4px below it (WebSources.tsx).
    case "fetch":
      return toolRowHeight() + (webSources(tool).length ? 28 : 0) + openCallBody(tool, state.sessionId);
    default:
      return callRow();
  }
}
/// The steps of a run's `items`, each as `activityStepHeight` estimates, thoughts numbered as ToolRows does
/// (TurnRows.tsx `thoughtIds`): from `thoughts` on, `${rowId}:thought:<n>`. A quiet thought draws nothing
/// (ThoughtRow.tsx), unless it is the last of a live row (`live`), which may still stream.
function stepsHeight(
  items: readonly AcpmuxActivity[],
  width: number,
  sessionId: string | undefined,
  rowId: string,
  thoughts = 0,
  live = false,
): number {
  let height = 0;
  for (const [index, item] of items.entries()) {
    const thought = !item.tool && item.kind !== "note";
    if (thought && isQuietThought(item) && !(live && index === items.length - 1)) {
      thoughts += 1;
      continue;
    }
    const id = thought ? `${rowId}:thought:${thoughts}` : undefined;
    height += activityStepHeight(item, width, { sessionId, thought: id });
    if (thought) thoughts += 1;
  }
  return height;
}

/// Prepared texts of opened thoughts and sent messages for estimates; cleared past 256.
const openedPrepared = new Map<string, PreparedText | null>();
/// Where an opened thought's text starts: the tools' text column (conversation.css `.cv-thought__body`,
/// `--cv-tool-text-inset`).
const TOOL_TEXT_INSET_PT = 24;
/// An opened thought's text (ThoughtRow.tsx): the fold's gap, then parts on 20px lines from the text column, a title
/// 10px under the text before it (`.cv-thought__title`).
function openThoughtBody(text: string, width: number): number {
  if (openedPrepared.size > 256) openedPrepared.clear();
  const room = Math.max(80, width - TOOL_TEXT_INSET_PT * chromeScale);
  let height = gridLength("base") * chromeScale;
  let after = false;
  for (const part of thoughtParts(text.trim())) {
    const title = "title" in part;
    if (title && after) height += 10;
    height += textHeight(title ? part.title : part.text, room, openedPrepared, undefined, 20);
    after = !title;
  }
  return height;
}

/// A notice's row (rows/NoticeRow.tsx, conversation.css `.cv-notice`): one row, or for a long text (an error's
/// reason) 20px lines plus row air, so the reason is never cut off.
function noticeHeight(text: string, width: number): number {
  const line = toolRowHeight();
  if (!text) return line;
  if (openedPrepared.size > 256) openedPrepared.clear();
  const lines = textHeight(text, Math.max(80, width), openedPrepared, undefined, 20 * chromeScale);
  return Math.max(line, lines + line - 22 * chromeScale);
}

/// An opened shell call (`useRowDisclosure`, ToolRow.tsx): the fold's gap over its Shell card (ShellBlock.tsx,
/// conversation.css `.cv-shell`): 4px above, 8px below, 12px padding, 20px "Shell" label, the command's 18px lines
/// 8px under it, a failed exit code's 20px line 8px under that, then output's 18px lines 8px under, at most
/// PREVIEW_LINES before the box scrolls; a long output's Show all (toolOutputModel.ts `outputTail`, ShellBlock.tsx
/// `OutputMore`) is 4px over a 16px line, same height shown or not. Closed: nothing.
const SHELL_LINE = 18;
/// An opened call that is not a shell (ToolRow.tsx, its row disclosure; Verbose opens every one): the fold's gap over
/// its output, or its diff, on 18px lines up to PREVIEW_LINES before the box scrolls, in a card with 12px padding.
/// Closed, or with nothing to show: nothing. Before, an opened read, search, fetch or edit was its line alone, so a
/// Verbose run of them (each drawn open) was estimated a few hundred px short.
function openCallBody(tool: NonNullable<AcpmuxActivity["tool"]>, sessionId?: string): number {
  const text = tool.diffs?.length
    ? tool.diffs.map((diff) => `${diff.oldText ?? ""}${diff.newText ?? ""}`).join("")
    : (tool.output ?? "");
  if (!text.trim() || !lineOpen(sessionId, callDisclosureKey(tool.id), false, true)) return 0;
  const lines = Math.min(PREVIEW_LINES, text.replace(/\n$/, "").split("\n").length);
  return (gridLength("base") + 4 + 8) * chromeScale + 12 + lines * SHELL_LINE + 12;
}
function openShellBody(tool: NonNullable<AcpmuxActivity["tool"]>, width: number, sessionId?: string): number {
  if (!tool.command || !lineOpen(sessionId, callDisclosureKey(tool.id), false, true)) return 0;
  // A monospace cell is about 0.6 of the 12px font; the card's sides take 12px padding.
  const perLine = Math.max(20, Math.floor((width - 24) / 7.2));
  const command = tool.command
    .trim()
    .split("\n")
    .reduce((sum, line) => sum + Math.max(1, Math.ceil((line.length + 2) / perLine)), 0);
  const output = tool.output?.replace(/\n$/, "") ?? "";
  const lines = output ? Math.min(PREVIEW_LINES, output.split("\n").length) : 0;
  const failed = tool.exitCode !== undefined && tool.exitCode !== 0;
  const card = 12 + 20 + 8 + command * SHELL_LINE + 9 + (failed ? 28 : 0) + (lines ? 8 + lines * SHELL_LINE : 0) + 12;
  const more = output && outputTail(stripAnsi(output)) !== undefined ? gridLength("base") + 16 : 0;
  return (gridLength("base") + 4 + 8 + more) * chromeScale + card;
}

/// An opened `acpmux send` (SentMessageLine.tsx, its `send:` disclosure): the whole message in a card under its line
/// (`.cv-agentmsg__open`, 12px above and below, 12px padding, text on reply lines 62px narrower than the row), plus
/// a 24px Raw line. A message with no words (a file's) opens to Raw alone, left out here. Closed: nothing.
function openSendBody(
  tool: NonNullable<AcpmuxActivity["tool"]>,
  width: number,
  sessionId?: string,
  sends = acpmuxSendCalls(tool),
): number {
  if (!sends) return 0;
  let height = 0;
  for (const send of sends) {
    if (!send.text?.trim() || !lineOpen(sessionId, sendDisclosureKey(tool.id, send.index), false, false)) continue;
    if (openedPrepared.size > 256) openedPrepared.clear();
    height += 12 + 24 + textHeight(send.text.trim(), Math.max(80, width - 62), openedPrepared) + 24 + 12;
  }
  return height;
}

/// A folded run's lines as ToolRows draws them (TurnRows.tsx, toolGroups.ts `runStretches`): the
/// work between coordination cards folds under one summary line per stretch, and every card the run
/// keeps in sight is its own row. A run of agent-to-agent messages ("Sent to lane-a", a command,
/// "Sent to lane-b") is a line per entry, not the one summary line a run of plain work is, or each
/// such run grows by its other lines when it mounts and the scroll thumb jumps (Leo, 2026-10-25:
/// "when I'm seeing all of these agent messages back and forth, that's when it sort of, like, gets
/// confused").
/// Each stretch starts as ToolRows draws it (toolGroups.ts `stretchStart`): a folding stretch is its
/// summary line, with its steps under it when the line starts open (`runOpen`; ToolRunSteps.tsx draws
/// each call on its own line, a quiet thought not at all); another stretch is its entries, groups
/// closed or open alike.
/// A line or group the reader opened or closed (transcriptDisclosureModel.ts) is estimated as they left
/// it, read with the same key, default and links ToolRows gives it (TurnRows.tsx): the estimate is what
/// places the row whenever its drawn height is gone (another width, its fold closed and opened again,
/// history paged out and back).
/// `live`: the row is the live turn's latest, so its last entry's thought may still stream (TurnRows.tsx).
function foldedRunSteps(
  row: AcpmuxRow,
  groups: readonly ToolGroup[],
  width: number,
  sessionId?: string,
  live = false,
): number {
  // `.cv-tools` and `.cv-tool-run` stack lines flush (conversation.css), 22 apart.
  const stretches = runStretches(row, groups);
  // Thoughts are numbered from the row's earlier ones (TurnRows.tsx `thoughtIds`).
  const thoughts = thoughtIds(groups);
  return stretches.reduce((height, stretch, index) => {
    const start = stretchStart(row, stretch);
    const runKey = runDisclosureKey(stretch, row.id);
    if (stretch.fold) {
      // ToolRun.tsx: Thinking opens a run that holds a thought; Verbose, every run.
      const holdsThought = chatView === "thinking" && stretch.items.some(isThought);
      const open = lineOpen(sessionId, runKey, start.lineOpen || holdsThought, true, {
        ...runLinks(stretch, row.id),
        members: callDisclosureKeys(stretch.items),
      });
      if (!open) return height + toolRowHeight();
      const steps = stepsHeight(stretch.items, width, sessionId, row.id, thoughts[stretch.from]);
      return height + toolRowHeight() + openRunBody(steps);
    }
    return (
      height +
      stretch.groups.reduce((sum, group, offset) => {
        const key = group.type === "group" ? groupDisclosureKey(group, stretch.from + offset, row.id) : undefined;
        // ToolGroupRow.tsx: open unless the run keeps it closed; an edits group keeps its own state.
        const edits = group.type === "group" && group.kind === "edits";
        const open =
          key !== undefined &&
          lineOpen(
            sessionId,
            key,
            (!edits && !start.groupsClosed) ||
              (chatView === "thinking" && "items" in group && group.items.some(isThought)),
            true,
            {
              inherits: edits ? undefined : [runKey],
              closedBy: edits ? undefined : [runKey],
              members: callDisclosureKeys("items" in group ? group.items : [group.item]),
            },
          );
        const before = thoughts[stretch.from + offset];
        const last = live && index === stretches.length - 1 && offset === stretch.groups.length - 1;
        return sum + foldedGroupHeight(group, width, !open, sessionId, row.id, before, last);
      }, 0)
    );
  }, 0);
}

/// An opened run line's or group's body (ToolRun.tsx, ToolGroupRow.tsx): the line's gap, held inside the fold
/// (conversation.css `.cv-tools > * + .cv-fold::before`), over its steps, kept to a 56-unit (224px) scroll box
/// by the default arm (RunScroll.tsx `.cv-run-scroll`).
const RUN_SCROLL_UNITS = 56;
export function openRunBody(steps: number): number {
  const base = gridLength("base") * chromeScale;
  return base + (experimentArm(runScroll) === "box" ? Math.min(steps, RUN_SCROLL_UNITS * base) : steps);
}

/// An opened edits group's body (ToolGroupRow.tsx `kind === "edits"`): the line's gap, a diff card per changed
/// file (EditDiff.tsx), and a row per edit without a diff (delete, move); with no file, the edits' rows. No
/// scroll box.
function openEditsBody(
  items: readonly AcpmuxActivity[],
  width: number,
  sessionId?: string,
  rowId = "",
  thoughts = 0,
): number {
  const files = toolFiles(items.flatMap((item) => (item.tool ? [item.tool] : [])));
  const gap = gridLength("base") * chromeScale;
  if (!files.length) return gap + stepsHeight(items, width, sessionId, rowId, thoughts);
  const plain = items.filter((item) => !item.tool?.diffs?.length);
  return (
    gap +
    files.reduce((sum, file) => sum + editDiffHeight(file, width), 0) +
    (plain.length ? stepsHeight(plain, width, sessionId, rowId, thoughts) : 0)
  );
}

/// One changed file's diff card (EditDiff.tsx, `.cv-edit-diff`), at the lengths conversation/editDiffBox.ts gives
/// for the chat's text, code size and Interface Size: room above and below, head, and body: edit rows, the
/// separator Pierre draws before a hunk that skips lines (EditDiffLoading.tsx `editParts`, whose placeholder
/// matches the rendered height), and the scrollbar lane under unwrapped rows (`--cv-edit-diff-lane`, padded in every
/// engine). Past PREVIEW_LINES rows the body is cut to that many plus the lane (`--cv-block-cut`). An edit with no
/// line changes is its note. Wrapped (prose files, by default), a row takes as many lines as its text needs.
function editDiffHeight(file: TurnFile, width: number): number {
  const box = editDiffBox(drawnFontSize(chatDisplay()), chatCodeBlock(), chromeScale);
  const wrap = blockWrapOf(fileBlockKind(file.path));
  // The card is as wide as the group's body, inside its icon column (`.cv-tool-group`).
  const card = width - gridLength("icon-box") * chromeScale;
  let rows = 0;
  let body = 0;
  for (const edit of file.edits) {
    if (!edit.hunks.length) {
      body += box.empty;
      continue;
    }
    // Wrapped room: the card less the number column (or indicator lane) and the hanging indent
    // (sideways.ts PIERRE_BLOCK_CSS), in monospace cells.
    const room = wrap ? wrapRoom(edit, card, box.code) : undefined;
    let lastEnd = 0;
    for (const hunk of edit.hunks) {
      const kept = hunk.lines.filter((line) => line.type !== "del");
      const start = kept[0]?.newLine ?? Math.max(0, (hunk.lines.find((line) => line.type !== "add")?.oldLine ?? 1) - 1);
      if (start - 1 - lastEnd > 0) body += box.separator;
      lastEnd = start + kept.length - 1;
      for (const line of hunk.lines) {
        const lines = room ? wrappedRows(line.text, room.first, room.rest) : 1;
        rows += lines;
        body += lines * box.row;
      }
    }
  }
  if (rows > PREVIEW_LINES) body = PREVIEW_LINES * box.row + (wrap ? 0 : EDIT_DIFF_LANE);
  else if (!wrap && rows) body += EDIT_DIFF_LANE;
  return box.margins + box.head + body;
}

/// A wrapped diff row's room in monospace cells (`monoAdvance()` of the code size): card width less Pierre's
/// number column (digits, 4 at least, 3ch padding, 2px divider; as EditDiffLoading.tsx) or, unnumbered, its 6px
/// indicator lane, then the row's 1ch end padding and hanging indent: 2ch on the first line, 4ch after
/// (sideways.ts PIERRE_BLOCK_CSS).
function wrapRoom(edit: TurnFile["edits"][number], card: number, code: number): { first: number; rest: number } {
  const cell = code * monoAdvance();
  let digits = 4;
  for (const hunk of edit.hunks)
    for (const line of hunk.lines)
      digits = Math.max(digits, String(Math.max(line.newLine ?? 0, line.oldLine ?? 0)).length);
  const lead = edit.numbered ? (digits + 3) * cell + 2 : 6;
  const cells = (card - lead) / cell - 1;
  return { first: Math.max(8, Math.floor(cells - 2)), rest: Math.max(8, Math.floor(cells - 4)) };
}

/// A monospace cell's width per px of size, in the chat's code face (`--cv-mono`, or chatDisplay.ts's code font):
/// read once per font from a laid-out probe so wrapped diff rows break where the engine breaks them (Menlo and
/// SF Mono are 0.602; another advance moves a long line's wrap by a row). 0.602 where nothing lays out or the
/// font is still loading (not kept then).
const MONO_ADVANCE = 0.602;
const monoAdvanceRead = new Map<string, number>();
function monoAdvance(): number {
  const display = chatDisplay();
  const key = display.codeFamily ?? "";
  const known = monoAdvanceRead.get(key);
  if (known !== undefined) return known;
  if (typeof document === "undefined" || !document.body) return MONO_ADVANCE;
  const family = chatDisplayVariables(display)["--cv-mono"] ?? "var(--cv-mono)";
  const probe = document.createElement("span");
  probe.style.cssText = "position:absolute;left:-10000px;top:0;visibility:hidden;white-space:pre";
  probe.style.fontFamily = family;
  probe.textContent = "0".repeat(50);
  document.body.append(probe);
  // The probe takes the page's own size (webviews/src/ui/README.md Type scale): the advance is a share of it.
  const width = probe.getBoundingClientRect().width;
  const size = Number.parseFloat(document.defaultView?.getComputedStyle(probe).fontSize ?? "");
  probe.remove();
  const styled =
    (document.defaultView?.getComputedStyle(document.documentElement).getPropertyValue("--cv-mono").trim() ?? "") !==
    "";
  if (!styled || !(width > 0) || !(size > 0) || document.fonts?.status === "loading") return MONO_ADVANCE;
  const advance = width / (50 * size);
  monoAdvanceRead.set(key, advance);
  return advance;
}

/// Lines `text` takes wrapped as `pre-wrap` with `break-word`: whole words while they fit, an overlong word
/// broken at line end; `first` cells on the first line, `rest` on the others.
function wrappedRows(text: string, first: number, rest: number): number {
  let rows = 1;
  let room = first;
  let used = 0;
  for (const word of text.split(" ")) {
    let left = word.length;
    if (used > 0 && used + 1 + left <= room) {
      used += 1 + left;
      continue;
    }
    if (used > 0) {
      rows += 1;
      room = rest;
    }
    while (left > room) {
      left -= room;
      rows += 1;
      room = rest;
    }
    used = left;
  }
  return rows;
}

/// An entry a folded run keeps on its own line: a group starts closed (ToolGroupRow.tsx `folded`), one line like
/// a sent message (SentMessageLine.tsx); else its calls. Open (`closed` false), a group is its line over its
/// calls; an edits group, over its files' diffs (`openEditsBody`).
/// `sessionId`, `rowId`, `thoughts` (the row's earlier thoughts) read lines the reader opened (`stepsHeight`);
/// `live`: the last thought may still stream.
function foldedGroupHeight(
  group: ToolGroup,
  width: number,
  closed = true,
  sessionId?: string,
  rowId = "",
  thoughts = 0,
  live = false,
): number {
  if (group.type === "group" && !closed && (group.kind !== "edits" || editsEstimateOn()))
    return (
      toolRowHeight() +
      (group.kind === "edits"
        ? openEditsBody(group.items, width, sessionId, rowId, thoughts)
        : openRunBody(stepsHeight(group.items, width, sessionId, rowId, thoughts)))
    );
  if (group.type === "send")
    return (
      messageRowHeight(group.send.state !== "failed" && Boolean(group.send.text?.trim() || group.send.file)) +
      openSendBody(group.item.tool!, width, sessionId, [group.send])
    );
  // A group of sends starts closed: a message row naming the recipients
  // (SentMessageLine.tsx `SentMessageGroup`, MessageGroupHead.tsx).
  if (group.type === "sendGroup") return messageRowHeight(true);
  if (group.type === "group") return toolRowHeight();
  // `.cv-tool-group` lists its calls flush too.
  const items = "items" in group ? group.items : [group.item];
  return stepsHeight(items, width, sessionId, rowId, thoughts, live);
}

/// Prepared texts of those messages; cleared past 256, as a row's are.
const receivedPrepared = new Map<string, PreparedText | null>();

/// An inbox thread's card (conversation/InboxNoticeCard.tsx) from the messages it draws (notice's, else the
/// line's, else the preview): shut, the newest message cut to CLAMPED_LINES with Show more when longer (whole
/// once shown); opened, the newest THREAD_PAGE messages ("Show earlier messages" above if more), each under
/// its head when several, or in the drill look a row per message under the back control.
function inboxThreadCard(
  sessionId: string | undefined,
  key: string,
  messages: readonly { text: string }[] | undefined,
  preview: string,
  width: number,
  newest?: string,
): number {
  // A short one-line newest message reads on the line, no card (inboxThreadRead.ts `fitsLine`).
  if (!messageOpened(sessionId, key) && fitsLine(messages?.at(-1)?.text ?? newest)) return messagePreviewLine(true);
  const { lineHeight } = metrics();
  if (receivedPrepared.size > 256) receivedPrepared.clear();
  const measure = (text: string) => (text ? textHeight(text, Math.max(80, width - 44), receivedPrepared) : lineHeight);
  // 2px above, 4px below, 8px padding each side, as an opened received message's panel.
  const panel = 2 + 4 + 16;
  if (!messageOpened(sessionId, key)) {
    // What the card draws (InboxNoticeCard.tsx `newestText`): the message read, else acpmux's newest, else the preview.
    const height = measure(messages?.at(-1)?.text ?? newest ?? preview);
    const limit = CLAMPED_LINES * lineHeight;
    if (height <= limit + 1) return panel + height;
    return panel + (messageOpened(sessionId, newestWholeKey(key)) ? height : limit) + CLAMP_MORE_HEIGHT;
  }
  const list = messages ?? [{ text: newest ?? preview }];
  // The back control's line over a 22px row per message.
  if (inboxThreadLook() === "drill" && messages) return panel + 4 + 24 + 22 * list.length;
  const shown = list.slice(-THREAD_PAGE);
  // Several messages each have a 20px head, 8px apart (`.cv-inbox__message`).
  const heads = list.length > 1 ? shown.length * lineHeight + (shown.length - 1) * 8 : 0;
  const earlier = list.length > shown.length ? CLAMP_MORE_HEIGHT + 8 : 0;
  return panel + earlier + heads + shown.reduce((sum, m) => sum + measure(m.text), 0);
}

/// A row keeps no gap on the grid (grid.md 5.5): the stack gives it.
const TURN_GAP = 0;
/// The rest gap (Leo 2026-11-01: "more space between composer and latest messages ... tho maybe not
/// as much as claude code"): from the newest row's line (turn footer action row in `restBand`,
/// transcriptGrid.ts, or the running turn's live line) to the top of the floating bottom stack. About 2.5 body
/// lines, as Codex; Claude Code leaves about 4.5. Includes the last row's turn gap; `restRoom` adds the rest.
/// leo-workspace design/chat-transcript.md.
/// settled-spacing: rest-gap (schemas/layout-grid/settled-spacing.json)
export const REST_GAP = 56;
/// What the room under the last row adds over a floating stack to the last row's turn gap. The gallery compares
/// other values via `<html data-rest-gap>` (composerRestGap.gallery.ts).
export function restRoom(): number {
  const set = typeof document === "undefined" ? undefined : document.documentElement.dataset.restGap;
  const gap = set === undefined || !Number.isFinite(Number(set)) ? REST_GAP : Number(set);
  return Math.max(0, gap - TURN_GAP);
}
/// A prompt's meta row (`.cv-user__actions`, UserBubble.tsx). Under a bubble it takes no layout height, waiting
/// or sent (design/grid.md 5.5), so sending a steer changes no height. A waiting image-only prompt has no
/// bubble, so its row (Send now first, PendingSteer.tsx) stays in flow.
const userMetaHeight = (row: AcpmuxRow) => (row.steer === "waiting" && !row.text?.trim() ? META_GAP + metaRow() : 0);
/// The author line over a shared chat's prompt (multiplayer/multiplayer.css `.cv-author`): the taller of the
/// 18 line and the face (`--cv-author-face`, five grid units, 20 at 1x, scales with the interface), plus 4 under.
const AUTHOR_LINE = 18;
const AUTHOR_FACE = 20;
const AUTHOR_GAP = 4;
const authorHeight = () => Math.max(AUTHOR_LINE, AUTHOR_FACE * chromeScale) + AUTHOR_GAP;
const chromeHeight = (row: AcpmuxRow, _actions: boolean) =>
  row.kind === "user"
    ? userBubblePadding() +
      userMetaHeight(row) +
      (row.status ? USER_STATUS_HEIGHT : 0) +
      (row.author ? authorHeight() : 0)
    : 0; // Reply controls overlay the container gap.
/// The bubble's share of its row and its side padding, which sits inside that share (border-box).
/// A transcript look's share and side padding replace them (`--cv-user-bubble-share`, `-pad-inline`).
const USER_BUBBLE_SHARE = 0.7;
const userBubbleShare = () => userBubbleBox(chatDisplay().transcriptLook).share ?? USER_BUBBLE_SHARE;
const userBubbleSides = () =>
  2 * (userBubbleBox(chatDisplay().transcriptLook).padInline ?? BUBBLE.paddingInline) * chatDensityTextScale();
/// Gap between a row's markdown blocks, list indent, and quote bar and padding.
const blockGap = () => TRANSCRIPT_INNER_GAP * chromeScale;
const LIST_INDENT = 28;
const QUOTE_INDENT = 21;
/// Code cards: 45.5px header, 12px monospace on 20px lines, never wrapping, 13px inset. An unlabeled fence has
/// no header (CodeHeader.tsx), only the inset; a box-drawing diagram's lines are 1.15 of its font
/// (`.cv-codeblock--diagram`).
const CODE_CHROME = 58.5;
const CODE_PADDING = 13;
const UNLABELED_CODE_CHROME = 2 * CODE_PADDING;
const DIAGRAM_LINE_RATIO = 1.15;
/// Text's share of a card's width: body's 13px and 1px margins plus the plain card's 8px and 12px padding
/// (`.cv-codeblock__body`, `.cv-code-plain`).
const CODE_TEXT_INSET = 34;
/// Room an unlabeled card's first line keeps for corner actions (`--cv-code-corner-reserve`, 30px each plus 5):
/// copy on a diagram; wrap and copy on a highlighted card.
const codeCornerReserve = (diagram: boolean) => (diagram ? 1 : 2) * 30 + 5;
/// Table rows: 23px lines with 17px of padding.
const TABLE_ROW_HEIGHT = 40;
const SCROLLBAR_HEIGHT = 15;
/// Generous character width where text can't be measured (no canvas).
const FALLBACK_CHAR_WIDTH = 8;
/// The chat's one column (`--cv-column`, `--cv-inset` in conversation/conversation.css): pane width up to Chat
/// Text Width (chatWidth.ts, 800px default), at least 720px or that width, centered, at least the page edge from
/// each side. `endReserve` is room a card keeps at the right (computer use live preview, `--cv-inset-end`): the
/// end moves in, the start stays.
const PAGE_EDGE = gridLength("icon-box");
/// The column's own width (`--cv-column`), before the page edge limits it.
export const transcriptColumnSpan = (paneWidth: number, { min, max }: ChatColumn = chatColumn()) =>
  Math.min(max, Math.max(min, paneWidth));
export function transcriptColumn(paneWidth: number, chat: ChatColumn = chatColumn(), endReserve = 0) {
  const column = transcriptColumnSpan(paneWidth, chat);
  const inset = Math.max(PAGE_EDGE * gridScale(), (paneWidth - column) / 2);
  const insetEnd = Math.max(inset, endReserve);
  return { inset, insetEnd, width: paneWidth - inset - insetEnd };
}
/// Where a row starts from the column's left edge (`--cv-lead`, conversation/conversation.css): the composer's +
/// glyph center less half a row's icon box (+ at composer density), less the composer card's 8px narrow outset
/// under 298px of column.
const NARROW_COMPOSER_COLUMN = 297.5;
const NARROW_COMPOSER_OUTSET = 8;
export function transcriptLead(columnWidth: number): number {
  const scale = gridScale();
  const density = Math.max(0.8, composerDensityScale() ?? scale);
  const lead = gridLength("composer-lead-center") * density - (gridLength("transcript-icon-box") * scale) / 2;
  return lead - (columnWidth < NARROW_COMPOSER_COLUMN ? NARROW_COMPOSER_OUTSET : 0);
}
function composerDensityScale(): number | undefined {
  if (typeof document === "undefined") return undefined;
  const raw = parseFloat(document.documentElement?.style?.getPropertyValue?.("--cmux-density-scale") ?? "");
  return Number.isFinite(raw) && raw > 0 ? raw : undefined;
}
export const transcriptRowWidth = (paneWidth: number, column?: ChatColumn, endReserve = 0) => {
  const { width } = transcriptColumn(paneWidth, column, endReserve);
  return Math.max(120, width - transcriptLead(width));
};

/// A setext underline (`===` or `---` alone on a line, up to 3 spaces in) on a line of `src` after its first and
/// before its first blank line: the only text marked's `lheading` can match. False: the rule cannot match; true: it may.
const SETEXT_UNDERLINE = /^ {0,3}(?:=+|-+) *$/;
export function maySetextHeading(src: string): boolean {
  let start = src.indexOf("\n") + 1;
  while (start > 0) {
    const end = src.indexOf("\n", start);
    const line = end < 0 ? src.slice(start) : src.slice(start, end);
    if (SETEXT_UNDERLINE.test(line)) return true;
    if (line.trim() === "") return false;
    start = end + 1;
  }
  return false;
}

/// marked's tokenizer, with `lheading` asked only of text that may hold a setext heading. Under JavaScriptCore
/// (WKWebView) its regex is quadratic in paragraph length when it fails (nearly always): the streaming reply's
/// open paragraph, re-lexed per token (`lexIncrementally`), spent most of its estimate there
/// (bench/markdown-estimate-lex.bench.ts). Tokens are unchanged.
class EstimateTokenizer extends Tokenizer {
  override lheading(src: string) {
    return maySetextHeading(src) ? super.lheading(src) : undefined;
  }
}

export function markdownBlocks(source: string): Token[] {
  try {
    return lexer(source, { gfm: true, breaks: true, tokenizer: new EstimateTokenizer() }).filter(
      (token) => token.type !== "space",
    );
  } catch {
    return [{ type: "text", raw: source, text: source } as Token];
  }
}

export function visibleRowRange(
  rowCount: number,
  scrollTop: number,
  viewportHeight: number,
  estimate = 96,
  overscan = 8,
) {
  const first = Math.max(0, Math.floor(scrollTop / estimate) - overscan);
  const last = Math.min(rowCount, Math.ceil((scrollTop + viewportHeight) / estimate) + overscan);
  return { first, last };
}

/// Room under the edited-files card (styles.css `.acpmux-edited` margin-bottom).
const EDITED_CARD_BELOW = 6;
/// The edited-files card's height for `files` diff files and `plain` diffless edits (`.acpmux-edited`): one 64px
/// row, and once opened the stacked diffs (EditedFilesCard.css `.acpmux-edited-stack`): a file's 32px name plus
/// about six lines, a plain edit's 36px line, at most 60% of `viewport`. The drawn height replaces it once measured.
export function editedCardHeight(files: number, plain = 0, open = false, viewport = 800): number {
  if (!open || files + plain === 0) return 64;
  return 64 + Math.min(files * (32 + 6 * 18) + plain * 36, Math.round(viewport * 0.6));
}

/// First-layout estimates for undrawn rows; a drawn row uses its drawn height. Each includes the row's bottom
/// padding (`.acpmux-row`: message gap for messages, 8px else; a turn's footer row closes with the turn gap).
/// Under a message row: the meta gap over its turn's footer (`.acpmux-row--before-footer`, which also drops the
/// 34px floor), else the message gap.
const messageBelow = (beforeFooter: boolean) => (beforeFooter ? META_GAP : MESSAGE_GAP);
/// A reply right over its turn's footer, or over the running turn's last-row line (`below`) that the
/// footer replaces when the turn ends: the reply keeps the one gap, so the end moves nothing. App.tsx
/// marks these rows `acpmux-row--before-footer`.
/// No reply draws its own action row (MessageActions.tsx ReplyActions): a turn has one, its footer,
/// whose Copy copies the whole turn (conversation/turnCopy.ts), as in Claude Code desktop (Leo,
/// 2026-10-31: "claude code doesn't have individual copy
/// pastable things for the entire thing, only the bottom. ironically we have literally the complete
/// opposite. so let's invert our behaviour"). Callers' height plumbing stays until ReplyActions goes.
export const hasReplyActions = (_row: AcpmuxRow, _next: AcpmuxRow | undefined) => false;
/// Whether a reply keeps the room its action row took on 2026-10-30 (meta gap, 24px line, message
/// gap: 36px under its text) though no row draws now. Leo, 2026-11-01: "i like this spacing kinda i prefer it to what we have now tho it's just
/// minor differences". Applies to every finished reply with text that something follows, as
/// `hasReplyActions` read it then; never over a turn's footer or while streaming. Inside an opened
/// "Worked for" (`settled`) only a `foldedReply` keeps it, so a turn's end moves nothing. App.tsx marks
/// `acpmux-row--reply-room` (conversation.css `--cv-reply-room`); the estimate counts it as action-row chrome.
export const keepsReplyRoom = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  row.kind === "assistant" &&
  next !== undefined &&
  !isBeforeFooter(row, next) &&
  row.streaming !== true &&
  (row.settled !== true || row.foldedReply === true) &&
  (row.text ?? "").trim().length > 0;
export const isBeforeFooter = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  row.kind === "assistant" &&
  (next?.kind === "turnSummary" || ((next?.kind === WORKING || next?.kind === THINKING) && next.below === true));
/// A status row: one quiet line in the tool rows' column among the replies (tool run, background
/// task or subagent end, background turn, compaction, failover, unkeepable policy, paused agent pair,
/// session start, another agent's message or notice); an edited-files card is not one. Between two
/// replies it sits mid-gap, as in Claude Code desktop (Leo, 2026-10-30: "see how claude code has those centered tool calls /
/// id like more alignment too"): `statusEdge`.
export const isStatusRow = (row: AcpmuxRow | undefined) =>
  row !== undefined && (row.kind === "user" ? isIncomingLine(row.incoming?.kind) : isStatusKind(row));
/// `incoming` is read once per call here and in isLineRow: layoutConversation asks both of every
/// row, and rowLayoutLinearity.test.ts counts those reads.
const isStatusKind = (row: AcpmuxRow) =>
  // A notice ("Forked from <chat>", a fork's start failing) is one quiet `.cv-tools` line (rows/NoticeRow.tsx),
  // flush under a footer and beside other lines. As a block it stood 24 from both neighbours (Lucas, 2026-11-28).
  row.kind === "notice" ||
  row.kind === "backgroundTask" ||
  row.kind === SUBAGENT_DONE ||
  row.kind === SUBAGENT_STARTED ||
  row.kind === "compaction" ||
  row.kind === "failover" ||
  row.kind === "policyUnenforced" ||
  row.kind === "agentPair" ||
  row.kind === BACKGROUND_TURN ||
  row.kind === TASK_LINE ||
  row.kind === MESSAGE_RUN ||
  (row.kind === "activity" && isToolRun(row));
/// A row drawn as an edited-files card (turnChanges/sessionRows.ts `isEditRow`): its own run, not
/// `foldRun` or a folded copy, with an edit that ran.
/// A tool run with at least one call, not an edited-files card (`isEditRow`): a thoughts-only run may
/// draw nothing, so it keeps its own spacing.
function isToolRun(row: AcpmuxRow): boolean {
  const card = row.foldRun === undefined && !isFoldedCopy(row);
  let tool = false;
  for (const item of visibleToolItems(row.items) ?? []) {
    if (!item.tool) continue;
    tool = true;
    if (card && (item.tool.kind === "edit" || item.tool.kind === "fileChange") && item.tool.status !== "pending")
      return false;
  }
  return tool;
}
/// A row's edge next to a status row, read from the next drawn row alone. Reply over status: its
/// action row is the room above the line (`before-status`), or the plain gap for a reply without one
/// (copy in an opened "Worked for", still streaming): `before-status-plain`. Status over reply: the
/// same room under the line (`before-reply`), or plain over a copy in an opened fold
/// (`before-reply-plain`). A status row takes it only between two replies; under a prompt it keeps
/// its own spacing, so `prev` is read for that side only. App.tsx marks `acpmux-row--<edge>`
/// (conversation.css `--cv-status-gap`, `--cv-status-gap-plain`).
export const statusEdge = (
  row: AcpmuxRow,
  next: AcpmuxRow | undefined,
  prev: AcpmuxRow | undefined,
): StatusEdge | undefined =>
  row.kind === "assistant"
    ? // A reply that keeps its room (`keepsReplyRoom`) ends at that room.
      isStatusRow(next) && !isBeforeFooter(row, next) && !keepsReplyRoom(row, next)
      ? hasReplyActions(row, next)
        ? "before-status"
        : "before-status-plain"
      : undefined
    : next?.kind === "assistant" && prev?.kind === "assistant" && isStatusRow(row)
      ? // Same room as above the line, read from the same reply, so they match.
        hasReplyActions(prev, row)
        ? "before-reply"
        : "before-reply-plain"
      : undefined;
/// The room above and below a status row between two replies (conversation.css `--cv-status-gap`).
/// On the grid (grid.md 5.5) the block gap already centres it, so both add 0
/// (`--cv-status-gap`, `--cv-status-gap-plain`).
const STATUS_GAP = 0;
const STATUS_GAP_PLAIN = 0;
/// Estimate change for a row at a status edge, against its usual bottom.
function statusDelta(row: AcpmuxRow, edge: StatusEdge | undefined): number {
  if (edge === "before-status") return -MESSAGE_GAP;
  if (edge === "before-status-plain") return STATUS_GAP_PLAIN - TOOL_RUN_TOP - MESSAGE_GAP;
  if (edge === undefined) return 0;
  const gap = edge === "before-reply" ? STATUS_GAP : STATUS_GAP_PLAIN;
  // A tool run and a one-line row (another agent's line, a notice) both end at the run gap elsewhere.
  if (row.kind === "activity" || isLineRow(row)) return gap - TOOL_RUN_BOTTOM;
  return gap - MESSAGE_GAP;
}
/// A row that draws nothing: turn bookkeeping (conversation/turns.ts), a session start
/// (rows/SessionStartRow.tsx), or a run whose every call is hidden.
const drawsNothing = (row: AcpmuxRow) =>
  row.incoming?.kind === "hidden" || row.kind === "sessionStart" || hidesEveryCall(row);
/// The row after `index` that draws something.
export function nextDrawnRow(rows: readonly AcpmuxRow[], index: number): AcpmuxRow | undefined {
  for (let next = index + 1; next < rows.length; next += 1) if (!drawsNothing(rows[next]!)) return rows[next];
  return undefined;
}
/// Rows a mounted row's frame props are read from (step joins, footer and status edges, reply room):
/// the drawn row above `index - 1` through the next drawn row under `index`. `last` is `rows.length`
/// when nothing follows, so an appended row changes the window too.
export function rowPropsWindow(rows: readonly AcpmuxRow[], index: number): { first: number; last: number } {
  let first = index - 2;
  while (first > 0 && drawsNothing(rows[first]!)) first -= 1;
  let last = index + 1;
  while (last < rows.length && drawsNothing(rows[last]!)) last += 1;
  return { first: Math.max(0, first), last };
}
/// The drawn row above `index` (`statusEdge` reads it).
export function prevDrawnRow(rows: readonly AcpmuxRow[], index: number): AcpmuxRow | undefined {
  for (let prev = index - 1; prev >= 0; prev -= 1) if (!drawsNothing(rows[prev]!)) return rows[prev];
  return undefined;
}
/// The chat's last footer ends at the message gap, not the turn gap: no band over the composer
/// (App.tsx `acpmux-row--last-footer`). So does a footer over another agent's line (message, notice,
/// started task's result), which belongs with the text above. `next` is the next drawn row.
export const isLastFooter = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  row.kind === "turnSummary" &&
  (!next ||
    next.kind === PENDING_MESSAGES ||
    next.kind === LANE_NOTICE_BATCH ||
    ((next.kind === "user" || next.kind === QUEUED_MESSAGE) &&
      (next.received !== undefined ||
        next.incoming?.kind === "message" ||
        next.incoming?.kind === "notice" ||
        next.incoming?.kind === "inbox")));
/// The footer whose actions show at rest (App.tsx `acpmux-row--final-footer`): the last ended turn,
/// as ChatGPT's and Claude's last reply keep Copy visible, until the next prompt opens a turn.
/// Another agent's message, notice, recap or background line under it leaves it shown (Leo, 2026-11-04: "we don't have ... the thing always showing at hte bottom").
export function finalFooterId(rows: readonly AcpmuxRow[]): string | undefined {
  for (let index = rows.length - 1; index >= 0; index -= 1) {
    const row = rows[index]!;
    // An empty footer (turns.ts isEmptyFooter) draws nothing at rest, so the answer above keeps its row.
    if (row.kind === "turnSummary" && !isBlankFooter(row)) return row.id;
    if (row.kind === "turnSummary") continue;
    // A later turn's own work (another agent's message, or no summary yet) or the person's prompt:
    // that turn's footer is the chat's last.
    if (row.lastTurn || isTurnWork(row)) return undefined;
    if (row.kind === "user" && !row.incoming && row.received === undefined) return undefined;
  }
  return undefined;
}
/// turns.ts isEmptyFooter, which this module cannot import.
const isBlankFooter = (row: AcpmuxRow) =>
  row.turnEndKept !== true &&
  !row.text &&
  !row.githubConnect &&
  ((row.recovered === true && (row.status === "failed" || row.status === "error")) ||
    (row.status !== "failed" && row.status !== "error" && !((row.turnCopy?.length ?? 0) > 0)));
const isTurnWork = (row: AcpmuxRow) =>
  row.kind === "assistant" ||
  row.kind === "activity" ||
  row.kind === WORKED ||
  row.kind === WORKING ||
  row.kind === THINKING;
/// A completed turn followed by more of this chat's assistant. Incoming agents are user rows, so a
/// user/agent change keeps the full turn gap. Checks only the next drawn row.
export const isContinuationFooter = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  row.kind === "turnSummary" &&
  next !== undefined &&
  (next.kind === "assistant" ||
    next.kind === "activity" ||
    next.kind === WORKED ||
    next.kind === WORKING ||
    next.kind === THINKING);
/// What the next row changes about a row's height (`beforeFooter`, `keepsReplyRoom`), as one key.
const rowEdge = (row: AcpmuxRow, next: AcpmuxRow | undefined, prev: AcpmuxRow | undefined) => {
  const status = statusEdge(row, next, prev);
  if (isLiveStep(row, prev)) return LIVE_STEP_EDGE;
  const edge = status ? `${footerEdge(row, next) ?? ""}${STATUS_EDGE}${status}` : footerEdge(row, next);
  return keepsReplyRoom(row, next) ? `${edge ?? ""}${ACTIONS_EDGE}` : edge;
};
const STATUS_EDGE = "+";
const ACTIONS_EDGE = "+actions";
const footerEdge = (row: AcpmuxRow, next: AcpmuxRow | undefined) =>
  isBeforeFooter(row, next)
    ? "footer"
    : isContinuationFooter(row, next)
      ? "continuation"
      : isLastFooter(row, next)
        ? "last"
        : row.lastTurn
          ? "last-turn"
          : undefined;

function fallbackRowHeight(
  row: AcpmuxRow,
  width: number,
  beforeFooter = false,
  lastTurn = false,
  actions = false,
  /// The chat the row is from; keys the lines the reader opened (transcriptDisclosureModel.ts).
  sessionId?: string,
): number {
  const finish = (height: number) =>
    height === 0 || !lastTurn
      ? height
      : height + TURN_GAP - (row.kind === "activity" || isLineRow(row) ? TOOL_RUN_BOTTOM : MESSAGE_GAP);
  const textLines = Math.max(1, Math.ceil((row.text?.length ?? 0) / Math.max(24, Math.floor(width / 8))));
  if (row.kind === "activity") {
    const items = visibleToolItems(row.items) ?? [];
    // Successful discovery leaves no rendered steps; keep a mountable slot so Find can reveal the call
    // before ToolRows expands.
    if (row.items?.length && !items.length) return finish(toolRowHeight());
    // Edited-files card (conversation/EditedFilesCard.tsx, `editedCardHeight`), 6px under it; one file is
    // named in the head. Otherwise tool rows (`.cv-tools`: 2px above compact rows, small run gap), as a
    // copy in an open "Worked for" draws.
    const edits = items.filter((item) => item.tool?.kind === "edit" || item.tool?.kind === "fileChange");
    if (edits.length && row.foldRun === undefined && !isFoldedCopy(row)) {
      const files = new Set(
        edits.flatMap(
          (item) => item.tool?.diffs?.flatMap((diff) => (contentsUnknown(diff) ? [] : [pathKey(diff)])) ?? [],
        ),
      );
      const plain = plainEditLabels(edits).filter((entry) => !entry.path || !files.has(entry.canonical ?? entry.path));
      // One row until opened (EditedFilesCard.tsx, turnChanges/openStore.ts); opened, stacked diffs in a
      // box at most 60% of the view tall.
      const open = cardOpen(row.id);
      const viewport = typeof window === "undefined" ? undefined : window.innerHeight || undefined;
      return finish(EDITED_CARD_BELOW + editedCardHeight(files.size, plain.length, open, viewport));
    }
    // A folded run (Codex-style) that keeps an entry in sight (a message to another agent) draws its
    // stretches; otherwise one summary line, or its one call.
    if (row.foldRun && items.length) {
      const groups = toolGroups(items);
      // A run line open from the start (`runOpen`) or by the reader draws each stretch's line over its
      // steps. An edits group draws as a group even alone (toolGroups.ts), opening to diffs (`openEditsBody`).
      const editsGroup = editsEstimateOn() && groups.some((group) => group.type === "group" && group.kind === "edits");
      if (row.runOpen || groups.some(staysInSight) || isFoldedRun(items) || editsGroup)
        return finish(runPartTop(row) + TOOL_RUN_TOP + TOOL_RUN_BOTTOM + foldedRunSteps(row, groups, width, sessionId));
    }
    if (!items.length) return finish(runPartTop(row) + TOOL_RUN_TOP + TOOL_RUN_BOTTOM + toolRowHeight());
    // Any other row draws as ToolRows does (TurnRows.tsx): one node per group, so commands are one
    // "Ran N commands" group, open by default in its scroll box (`openRunBody`), not a line per call
    // (Leo, 2026-11-17: a gap under the row, and rows shifting when it was measured).
    return finish(
      runPartTop(row) +
        TOOL_RUN_TOP +
        TOOL_RUN_BOTTOM +
        foldedRunSteps(row, toolGroups(items), width, sessionId, row.live === true),
    );
  }
  // A subagent group: 48px line with 8px above, and when open a 48px line per subagent, the last with
  // 8px below (subagents/SubagentGroup.tsx).
  // An agent a shell call started (subagents/AgentRunCard.tsx): one collapsed line; reply and Raw are
  // measured once opened.
  if (isRunGroup(row)) return finish(cardHeight("working"));
  // Image/file-only prompts draw their attachment strip before the footer: reserve the fixed thumbnail
  // height so virtualization never overlaps the next row. A prompt whose parts give nothing to read
  // (bubbleParts.ts `attachmentOnlyPrompt`) draws the strip and no bubble (UserBubble.tsx).
  if (
    row.kind === "user" &&
    (!row.text?.trim() || attachmentOnlyPrompt(row)) &&
    (row.images?.length || row.retryAttachments?.length || row.inlineParts?.some((part) => part.kind !== "text"))
  ) {
    // A prompt whose parts are attachments alone draws the strip (UserBubble.tsx `inlineAttachmentOnly`),
    // each at its sent size, so a short wide video is not reserved 160px. One whose `images` exceed its
    // parts (`looseImages`) keeps the rows below.
    const recorded = attachmentOnlyPrompt(row) ? stripAttachments(row) : undefined;
    const recordedImages = recorded?.filter((part) => part.kind === "image").length ?? 0;
    if (recorded?.length && (row.images?.length ?? 0) <= recordedImages) {
      const bandWidth = USER_BUBBLE_SHARE * width + 2 * INLINE_ATTACHMENT_MARGIN.x;
      const band =
        attachmentBandHeight(row, recorded, bandWidth, new Map(), new Set()) +
        ATTACHMENT_BAND_BELOW -
        INLINE_ATTACHMENT_MARGIN.y;
      return finish(band + messageBelow(beforeFooter) + chromeHeight(row, actions));
    }
    // Thumbnail band (conversation.css .cv-user__images: flex-wrap in the 70% user column, 8px gap):
    // videos lead, then images, each at its sent size (UserBubble.tsx sentVideoSize, sentImageSize; 160px
    // square if unknown).
    const inlineParts = row.inlineParts ?? [];
    const videos = sentVideosOf(row);
    const imageSources = [
      row.images ?? [],
      inlineParts.filter((part) => part.kind === "image"),
      row.retryAttachments?.filter((part) => part.kind === "image") ?? [],
    ];
    const images = imageSources.reduce((most, one) => (one.length > most.length ? one : most), imageSources[0]!);
    const boxes = [
      ...videos.map((video) => sentVideoSize(video)),
      ...images.map((image) => sentImageSize(image as { width?: number; height?: number })),
    ];
    const column = width * USER_BUBBLE_SHARE;
    let bandHeight = 0;
    let rowWidth = 0;
    let rowHeight = 0;
    for (const box of boxes) {
      const shown = Math.min(box.width, column);
      const tall = (box.height * shown) / box.width;
      if (rowWidth > 0 && rowWidth + 8 + shown > column) {
        bandHeight += rowHeight + 8;
        rowWidth = 0;
        rowHeight = 0;
      }
      rowWidth += (rowWidth > 0 ? 8 : 0) + shown;
      rowHeight = Math.max(rowHeight, tall);
    }
    bandHeight += rowHeight;
    const otherAttachments = Math.max(
      0,
      Math.max(
        row.retryAttachments?.filter((part) => part.kind !== "image").length ?? 0,
        inlineParts.filter((part) => part.kind !== "text" && part.kind !== "image").length,
      ) - videos.length,
    );
    // The band plus its ATTACHMENT_BAND_BELOW margin, then each file chip.
    const attachmentHeight = (boxes.length ? bandHeight + ATTACHMENT_BAND_BELOW : 0) + otherAttachments * 36;
    // Its pending state is its footer's time slot (PromptDelivery.tsx), no line of its own, so the height
    // holds when the send lands.
    return finish(attachmentHeight + messageBelow(beforeFooter) + chromeHeight(row, actions));
  }
  if (row.kind === SUBAGENTS) return finish(56);
  // A workflow card (summary/WorkflowCard.css): head, metadata, latest line, progress bar and focus
  // line in a hairline box.
  if (row.kind === WORKFLOW_CARD) return finish(124);
  if (row.kind === SUBAGENT_ROW) return finish(row.status === "last" || row.status === "only" ? 56 : 48);
  // Empty child copy (blank while loading, one line after) is one body line.
  if (row.kind === SUBAGENT_EMPTY) return finish(metrics().lineHeight);
  // The 27px disclosure line, and the live status lines in its place.
  // As the last row, the running turn's line is the footer's slot (footerRow(), conversation.css
  // `.cv-worked.is-below`; transcriptGrid.ts MARK_FOOTER_SLOT), so the end-of-turn swap keeps its place.
  if ((row.kind === WORKING || row.kind === THINKING) && row.below) return finish(footerRow());
  // A finished work disclosure is one activity line, open or shut. Its estimate and MARK_STEP
  // use the 22px rhythm of the calls it reveals (transcript-spacing.md rule 3), plus the room around
  // its rule (conversation.css `.cv-worked.has-divider.is-toggle`). "Working for" keeps the
  // "Worked for" box (WorkingFor.tsx).
  if (row.kind === WORKED || row.kind === WORKING) return finish(toolRowHeight() + WORKED_GAP_PT * chromeScale);
  if (row.kind === WORKING || row.kind === THINKING) return finish(metaRow());
  // The 20px date line with 8px above it.
  if (row.kind === DATE) return finish(20);
  // A machine / Cloud handoff divider (`conversation/MovedDivider.tsx`): one 20px centered rule.
  if (row.kind === "moved") return finish(20);
  // A tagged ask's card (conversation/NextStepCard.tsx), the same waiting or answered
  // (permissions/cardHeight.ts `nextStepCardHeight`).
  if (row.kind === NEXT_STEP && row.nextStep) {
    const { ask, answer, superseded } = row.nextStep;
    return finish(nextStepCardHeight(ask, width, { answer, superseded }));
  }
  // A walkthrough strip (conversation/Walkthrough.tsx): 28px head; open, a 96px row of shots
  // over two 16px caption lines, 8px above and below.
  if (row.kind === WALKTHROUGH) return finish(8 + 28 + 8 + 96 + 6 + 32 + 8);
  // The render card: 36px head over the frame (until it reports a height), 8px below.
  if (row.kind === RENDER) return finish(36 + RENDER_FRAME_MIN_HEIGHT + 8);
  // Permission and question cards: own frames and content, at the grid padding.
  if (row.kind === "permission") return finish(permissionCardHeight(row.permission, width, chromeScale));
  // A suggested tasks card (offer/SuggestedTasks.tsx): 28px heading, ~84px per open task,
  // 30px per started one, 8px margins.
  if (row.kind === "sessionOffer" && row.offers) {
    const open = row.offers.filter((offer) => !offer.outcome).length;
    const started = row.offers.filter((offer) => offer.outcome === "accepted").length;
    return finish(8 + 8 + 28 + open * 84 + started * 30);
  }
  // A turn's started chats (started/StartedSessionCard.tsx): one card, 1px edges, a 34px row each
  // (50px with a status line), 1px hairlines between, 8px row padding.
  if (row.kind === STARTED_SESSIONS && row.started)
    return finish(
      8 + 2 + row.started.reduce((sum, child) => sum + (hasStatusLine(child) ? 50 : 34), 0) + (row.started.length - 1),
    );
  // A plan's builds (planBuild/PlanBuildCard.tsx): every column reserves its lines, so one height per width.
  if (row.kind === PLAN_BUILD_KIND && row.planBuild) return finish(planBuildHeight(row.planBuild, width));
  // A finished turn's task lines (conversation/TaskLine.tsx): one tool row each.
  if (row.kind === TASK_LINE && row.tasks) return finish(row.tasks.length * toolRowHeight());
  // A paused agent pair: sentence over the held count and Resume; resumed, one line.
  if (row.kind === "agentPair") return finish(row.agentPair?.resumed ? 37 : 37 + 24);
  // A recap's heading and bullets; the unread divider supplies its own heading.
  if (row.kind === "recap")
    return finish(recapHeight(row.recap?.text ?? "", width, metrics().lineHeight, currentLanguage()));
  // The unread line takes no height (conversation/SinceDivider.tsx: it overlays the gap it
  // marks); only its recap does.
  if (row.kind === SINCE_DIVIDER)
    return finish(
      row.since?.recap ? recapHeight(row.since.recap.text, width, metrics().lineHeight, currentLanguage(), false) : 0,
    );
  // A memory offer (conversation/MemoryOfferCard.tsx): file line, a 24px diff line per open fact
  // plus the heading's, Accept all under two or more, 1px edges, 8px row margins; settled, one 24px note.
  if (row.kind === MEMORY_OFFER && row.memory) {
    const card = memoryCardState(row.memory);
    if (card.settled) return finish(8 + 24);
    return finish(
      8 +
        2 +
        16 +
        24 +
        (card.pending + (card.heading ? 1 : 0)) * 24 +
        (card.pending > 1 ? 32 : 0) +
        (card.error ? 22 : 0),
    );
  }
  // A preset approval card (conversation/PresetApprovalCard.tsx): open, 8px padding around the
  // question, description, starts and warning (20px lines, English lengths), an error line, and a
  // 32px button foot, 1px edges, 8px row margins; closed, one 24px note.
  if (row.kind === PRESET_APPROVAL && row.presetApproval) {
    const { ask, outcome, error } = row.presetApproval;
    if (outcome) return finish(8 + 24);
    const perLine = Math.max(120, width - 40) / 7.5;
    const lines = (chars: number) => (chars > 0 ? Math.max(1, Math.ceil(chars / perLine)) : 0);
    const starts = [ask.harness, ask.model, ask.effort, ask.policy, ask.host].join(" ").length;
    // English words around the values: the question, what it starts, the warning.
    const text = lines(ask.preset.length + 40) + lines(ask.description?.length ?? 0) + lines(starts + 24) + lines(98);
    return finish(8 + 2 + 16 + text * 20 + 4 + (error ? 28 : 0) + 32);
  }
  // A session start draws nothing (rows/SessionStartRow.tsx).
  if (row.kind === "sessionStart") return finish(0);
  // A turn's footer: one line of buttons (the stack gives the gaps). An empty footer (only hover
  // controls, conversation/turns.ts isEmptyFooter) adds no line. A Connect GitHub card
  // (conversation/GitHubConnectCard.tsx) adds its line and button above.
  if (row.kind === "turnSummary")
    return finish(
      isEmptyFooter(row) ? Math.max(metaRow(), TURN_GAP) : footerRow() + (row.githubConnect ? GITHUB_CONNECT_CARD : 0),
    );
  // A finished subagent's line: the chat's reply is its own message, never under it
  // (direct.ts `settleReaction`).
  if (row.kind === SUBAGENT_DONE || row.kind === SUBAGENT_STARTED) return finish(toolRowHeight());
  if (
    row.kind === "notice" ||
    row.kind === "backgroundTask" ||
    row.kind === "compaction" ||
    row.kind === "failover" ||
    row.kind === "policyUnenforced" ||
    row.kind === "typing" ||
    row.kind === BACKGROUND_TURN
  )
    // A standalone note is one `.cv-tools` grid line (conversation.css), no frame.
    return finish(toolRowHeight());
  return finish(messageBelow(beforeFooter) + chromeHeight(row, actions) + textLines * metrics().lineHeight);
}

/// A link target the page opens: absolute http and https only (replyHref.ts).
export { appHref, linkHref, safeHref };

/// The text `renderInline` (conversation/Markdown.tsx) draws for `tokens`, as the estimator
/// measures it. Inline code is 12px monospace (conversation.css), no wider than the prose
/// font's digits, so each code character measures as "0" and a code space as "0" plus a space
/// (keeps the line break).
export function measuredText(tokens: Token[] | undefined, fallback: string): string {
  if (!tokens?.length) return fallback;
  return tokens
    .map((token) => {
      if (token.type === "codespan") return (token as Tokens.Codespan).text.replace(/\S/g, "0").replace(/ /g, "0 ");
      if (token.type === "link" && !linkHref((token as Tokens.Link).href)) return (token as Tokens.Link).text;
      if ("tokens" in token) return measuredText(token.tokens, "text" in token ? token.text : (token.raw ?? ""));
      return token.raw ?? ("text" in token ? token.text : "");
    })
    .join("");
}

/// The prepared text cache is per row, keyed by text revision and measuring font. A streamed
/// tail never returns to earlier text, so revisions the last measure didn't use are dead: the
/// cache keeps the used ones plus this many of the most recent (a font or look flipping back).
/// The old max(64, 4 x blocks) held whole prepared blocks in every row of every chat and grew
/// the shared renderer's heap until it stopped answering input (cmux#45888).
export const PREPARED_CACHE_SPARE = 4;

/// Rows whose prepared text (PreparedRow) the transcript keeps, most recently measured: rows
/// around the view, the live ones every pass measures, and a short tail. A chat of any length
/// holds this many (cmuxterm-hq goals/chats-flat-at-any-length.md); one entry per row ever
/// measured was most of a long chat's heap, which V8's memory reducer kept collecting while idle.
/// An evicted row is lexed and prepared again when measured; a new width keeps its last height
/// while away from the view (layoutConversation `near`).
export const PREPARED_ROWS = 256;

/// `id`'s prepared text, made most recent, or a new empty entry. A Map's first key is the least
/// recently measured. A pass trims to PREPARED_ROWS at its end (trimPreparedRows), so rows cached
/// at its start survive it; within it the oldest goes only past twice that, bounding a pass that
/// measures every row.
function preparedRow(cache: Map<string, PreparedRow>, id: string): PreparedRow {
  let entry = cache.get(id);
  if (entry) cache.delete(id);
  else
    entry = {
      text: "",
      blocks: [],
      closedBlocks: [],
      closedEnd: 0,
      lexedLength: 0,
      prepared: new Map(),
    };
  cache.set(id, entry);
  if (cache.size > 2 * PREPARED_ROWS) {
    const oldest = cache.keys().next().value;
    if (oldest !== undefined) cache.delete(oldest);
  }
  return entry;
}

/// Drops the least recently measured rows' prepared text past PREPARED_ROWS.
function trimPreparedRows(cache: Map<string, PreparedRow>): void {
  if (cache.size <= PREPARED_ROWS) return;
  for (const id of cache.keys()) {
    cache.delete(id);
    if (cache.size <= PREPARED_ROWS) break;
  }
}

function trimPreparedCache(
  prepared: Map<string, PreparedText | null>,
  used: ReadonlySet<string>,
  /// The closed blocks' prepared texts, measured once (`closedHeight`) and kept as used.
  kept?: ReadonlySet<string>,
): void {
  const limit = used.size + (kept?.size ?? 0) + PREPARED_CACHE_SPARE;
  if (prepared.size <= limit) return;
  for (const key of prepared.keys()) {
    if (prepared.size <= limit) break;
    if (!used.has(key) && !kept?.has(key)) prepared.delete(key);
  }
}

/// The sum of `entry`'s closed block heights in a column `width` wide: the blocks measured before
/// at the same width and metrics count as they did, and only the ones that closed since measure.
// perf-hot: 1ms/delta agent-chat-stream-reveal
function closedBlocksHeight(entry: PreparedRow, width: number): { height: number; used: Set<string> } {
  const closed = entry.closedBlocks;
  const { lineHeight, blockCodeSize, codeLineHeight, codeCharWidth } = metrics();
  // proseFont: a reply measures in the reply face (measuringReply), other rows in the chat's.
  const key = `${width}\n${proseFont()}\n${lineHeight}\n${blockCodeSize}\n${codeLineHeight}\n${codeCharWidth}`;
  let kept = entry.closedHeight;
  // Closed blocks only grow by appending; if dropped (text not a continuation), their objects are
  // new, so the last measured one moved.
  if (!kept || kept.key !== key || kept.count > closed.length || (kept.count && closed[kept.count - 1] !== kept.last))
    kept = { key, count: 0, last: undefined, height: 0, used: new Set() };
  let height = kept.height;
  entry.measuredBlocks = closed.length - kept.count;
  for (let index = kept.count; index < closed.length; index += 1)
    height += blockHeight(closed[index]!, width, entry.prepared, kept.used);
  entry.closedHeight = { key, count: closed.length, last: closed.at(-1), height, used: kept.used };
  return entry.closedHeight;
}

function textHeight(
  text: string,
  width: number,
  prepared: Map<string, PreparedText | null>,
  used?: Set<string>,
  /// Line height when not the prose's (a folded note's 20px lines).
  lineHeight = metrics().lineHeight,
): number {
  const measureFont = proseFont();
  // Keyed by font too: a new chat font re-measures.
  const key = `${measureFont}\n${text}`;
  used?.add(key);
  let measured = prepared.get(key);
  if (measured === undefined) {
    measured = { text };
    notePreparedText(text.length);
  }
  // Refresh recency on every hit: live block revisions stay, older streaming tails get evicted by trimPreparedCache.
  prepared.delete(key);
  prepared.set(key, measured);
  const charWidth = FALLBACK_CHAR_WIDTH * (metrics().lineHeight / 21);
  const perLine = Math.max(12, Math.floor(Math.max(1, width) / Math.max(4, charWidth)));
  let lines = 0;
  let start = 0;
  for (let i = 0; i <= text.length; i += 1) {
    if (i === text.length || text.charCodeAt(i) === 10) {
      const len = i - start;
      lines += Math.max(1, Math.ceil(len / perLine));
      start = i + 1;
    }
  }
  return lines * lineHeight;
}

/// Each item's text at the list's indent; nested lists a further indent in.
function listHeight(
  list: Tokens.List,
  width: number,
  prepared: Map<string, PreparedText | null>,
  used?: Set<string>,
): number {
  const inner = width - LIST_INDENT;
  // `.cv-list` stacks items with the inner gap (conversation.css), scaled per pass.
  const itemGaps = Math.max(0, list.items.length - 1) * blockGap();
  return (
    itemGaps +
    list.items.reduce((sum, item) => {
      const nested = item.tokens.filter((token): token is Tokens.List => token.type === "list");
      const text = measuredText(
        item.tokens.filter((token) => token.type !== "list"),
        nested.length ? "" : item.text,
      );
      // An empty or still-streaming item still draws its bullet's line.
      const own = text ? textHeight(text, inner, prepared, used) : 0;
      return (
        sum +
        Math.max(
          metrics().lineHeight,
          own + nested.reduce((total, child) => total + listHeight(child, inner, prepared, used), 0),
        )
      );
    }, 0)
  );
}

/** A fenced code card's estimated height at column `width`, without its outer margin. */
export function codeCardHeight(text: string, info: string | undefined, width: number): number {
  // marked keeps the fence's whole info string; the card reads only its first word (Markdown.tsx),
  // so `text title="tree"` draws unlabeled.
  const lang = info?.trim().split(/\s/, 1)[0];
  const lines = text.split("\n");
  const { codeCharWidth, codeLineHeight, blockCodeSize } = metrics();
  const unlabeled = isUnlabeledLang(lang);
  const diagram = isDiagram(text, lang);
  const room = width - CODE_TEXT_INSET;
  const reserve = unlabeled ? codeCornerReserve(diagram) : 0;
  const scrolls = lines.some((line, index) => line.length * codeCharWidth + (index ? 0 : reserve) > room);
  const chrome = unlabeled ? UNLABELED_CODE_CHROME : CODE_CHROME;
  const lineHeight = diagram ? blockCodeSize * DIAGRAM_LINE_RATIO : codeLineHeight;
  return chrome + lines.length * lineHeight + (scrolls ? SCROLLBAR_HEIGHT : 0);
}

function blockHeight(
  block: Token,
  width: number,
  prepared: Map<string, PreparedText | null>,
  used?: Set<string>,
): number {
  switch (block.type) {
    case "list":
      return listHeight(block as Tokens.List, width, prepared, used);
    case "blockquote":
      return textHeight(
        measuredText((block as Tokens.Blockquote).tokens, (block as Tokens.Blockquote).text),
        width - QUOTE_INDENT,
        prepared,
        used,
      );
    case "hr":
      return 2;
    case "code":
      return codeCardHeight((block as Tokens.Code).text, (block as Tokens.Code).lang, width);
    case "table":
      return (1 + (block as Tokens.Table).rows.length) * TABLE_ROW_HEIGHT;
    case "paragraph":
    case "text":
    case "heading":
      return textHeight(
        measuredText("tokens" in block ? block.tokens : undefined, (block as Tokens.Text).text),
        width,
        prepared,
        used,
      );
    // Anything else is estimated as its source; the drawn height replaces it once mounted.
    default:
      return textHeight(block.raw, width, prepared, used);
  }
}

/// Lexes `text` into `entry`, reusing blocks before the last safe boundary when `text` grew.
function lexIncrementally(entry: PreparedRow, text: string): void {
  if (!text.startsWith(entry.text.slice(0, entry.closedEnd))) {
    entry.closedBlocks = [];
    entry.closedEnd = 0;
  }
  entry.lexedLength = 0;
  const boundary = lastBlockBoundary(text, entry.closedEnd);
  if (boundary > entry.closedEnd) {
    const chunk = text.slice(entry.closedEnd, boundary);
    entry.closedBlocks = [...entry.closedBlocks, ...markdownBlocks(chunk)];
    entry.lexedLength += chunk.length;
    entry.closedEnd = boundary;
  }
  const tail = text.slice(entry.closedEnd);
  entry.lexedLength += tail.length;
  entry.blocks = [...entry.closedBlocks, ...markdownBlocks(tail)];
  entry.text = text;
}

/**
 * UserBubble renders this narrow class as literal spans. The fast path is conservative: anything
 * whose Markdown meaning could differ from its source stays on the parser-backed estimator until
 * the DOM measures it. Every marker promptMarkdown.ts looks for (`$` too) is excluded, so a row
 * PromptText sends to Markdown never lands here.
 */
const PLAIN_MARKDOWN_CHARS = "\\`*_~<>[]{}#|&/$";

function isPlainUserPrompt(text: string): boolean {
  return (
    text.length > 0 &&
    text.trim() === text &&
    !/[\r\n\t]/.test(text) &&
    !PLAIN_MARKDOWN_CHARS.split("").some((character) => text.includes(character)) &&
    !/^- *(?:- *){2,}$/.test(text) &&
    !/^(?:[-+*]\s|\d+[.)]\s|!\s?)/.test(text)
  );
}

function measuredRowHeight(
  row: AcpmuxRow,
  width: number,
  cache: Map<string, PreparedRow>,
  beforeFooter = false,
  lastTurn = false,
  sessionId?: string,
  continuation = false,
  /// Whether a reply keeps its action row's room (`keepsReplyRoom`).
  actions = false,
): number {
  const finish = (height: number) =>
    height === 0 || !lastTurn
      ? height
      : height + TURN_GAP - (row.kind === "activity" || isLineRow(row) ? TOOL_RUN_BOTTOM : MESSAGE_GAP);
  // A task's result is one 26px line, however long its prompt (offer/SuggestedTasks.tsx).
  if (row.received) return finish(metaRow());
  // A prompt sent with response annotations draws its words alone, under the annotations' chip.
  if (row.kind === "user" && row.text && parseAnnotatedPrompt(row.text)) {
    const words = withoutAnnotationsRow(row);
    return (
      measuredRowHeight(words, width, cache, beforeFooter, lastTurn, sessionId, continuation, actions) +
      annotationChipRow()
    );
  }
  // A turn's footer carries its answer's text for Copy (conversation/turns.ts); it draws one line.
  if (row.kind === "turnSummary") {
    if (isOverlayFooter(row)) return 0;
    return footerRow();
  }
  // A message run's line (conversation/messageRuns.ts); its open rows are rows of their own.
  if (row.kind === MESSAGE_RUN) return finish(lineRow());
  // A task notification from another agent is one tool row line (conversation/IncomingMessageCard.tsx)
  // in the lineRow frame.
  // Waiting messages as one group (conversation/PendingMessagesCard.tsx): one-line head; opened,
  // each sender's 22px head, then each message as its own row, 24px in, less the row frame the
  // group has once.
  if (row.kind === LANE_NOTICE_BATCH && row.laneNoticeBatch) {
    // Shut, a waiting inbox batch's head shows senders under its count (stacked look); a
    // delivered one names them only on hover (LaneNoticeBatch.tsx `received`).
    if (!messageOpened(sessionId, row.id)) {
      const waiting = row.laneNoticeBatch.rows.some(
        (member) => member.kind === "queuedMessage" || member.steer === "waiting",
      );
      return finish(lineRow() + messagePreviewLine(row.laneNoticeBatch.kind === "inbox" && waiting));
    }
    const head = finish(lineRow());
    // An inbox batch's messages use its own columns, no indent (LaneNoticeBatch.css).
    const inner = row.laneNoticeBatch.kind === "inbox" ? width : width - 24;
    return (
      head +
      row.laneNoticeBatch.rows.reduce(
        (height, member) =>
          height + measuredRowHeight(member, Math.max(80, inner), cache, false, false, sessionId) - LINE_FRAME,
        0,
      )
    );
  }
  if (row.kind === PENDING_MESSAGES && row.pendingMessages) {
    // One waiting message draws as its own line, no group head (PendingMessagesCard.tsx).
    const shown = row.pendingMessages.displayRows ?? row.pendingMessages.rows;
    if (shown.length === 1 && shown[0]!.incoming?.kind === "message")
      return measuredRowHeight(shown[0]!, width, cache, beforeFooter, lastTurn, sessionId);
    // Shut, the head shows senders under the count (stacked look).
    if (!messageOpened(sessionId, row.id)) return finish(lineRow() + messagePreviewLine(true));
    const head = finish(lineRow());
    const senders = new Set<string>();
    let height = head;
    for (const member of row.pendingMessages.displayRows ?? row.pendingMessages.rows) {
      const from =
        member.incoming?.kind === "message"
          ? (member.incoming.message.sessionId ?? member.incoming.message.name)
          : member.id;
      if (!row.pendingMessages.flat && member.kind !== LANE_NOTICE_BATCH && !senders.has(from)) {
        senders.add(from);
        height += toolRowHeight();
      }
      // A Stop-held queued message's lead note sits above its received line; keep the group estimate
      // in sync with `.cv-received__queued-head`'s 18px line.
      const heldLead = member.queuedMessage?.lead && member.queuedMessage.heldByStop ? 18 : 0;
      height +=
        heldLead + measuredRowHeight(member, Math.max(80, width - 24), cache, false, false, sessionId) - LINE_FRAME;
    }
    return height;
  }
  if (row.incoming?.kind === "message") {
    // A message of only "." draws nothing (visibleMessage.ts isBareAgentText).
    if (isVisiblyEmptyMessage(row)) return finish(0);
    // One lineRow() line; one the person opened (incomingOpened.ts) adds a panel (2px above, 4px
    // below, 8px padding, 24px in from the icon column, 10px padding across): the whole text
    // (conversation/IncomingMessageCard.tsx), images' 128px, Details' 24px line.
    const line = lineRow();
    // Shut, the first line sits under the sender (stacked look); a tool's notice keeps its title
    // on the line (IncomingMessageCard.tsx).
    // A preview-only inbox thread's line (rows/MessageRow.tsx `inboxThread`) keeps its open state
    // under inboxNotice.ts `inboxThreadKey`, which the digest's head opens too.
    const openKey = row.inboxThread ? inboxThreadKey(row.id, row.inboxThread.threadId) : row.id;
    // Its card is always under it, shut or open (inboxThreadCard).
    if (row.inboxThread) {
      const read = threadRead(sessionId, openKey, readForIds(row.inboxThread.promptIds)) ?? undefined;
      return finish(
        line + inboxThreadCard(sessionId, openKey, read, row.incoming.message.text, width, row.inboxThread.newest),
      );
    }
    const message = row.incoming.message;
    // The `card` look's message row (conversation/receivedLook.ts; not a tool's notice or lane
    // report): its card is under the line even shut, text cut to CLAMPED_LINES with Show more.
    const card = receivedLook() === "card" && !message.notice && !laneNotice(message);
    const opened = messageOpened(sessionId, openKey);
    if (!opened && !card) return finish(line + messagePreviewLine(!message.notice));
    const { lineHeight } = metrics();
    const text = message.text;
    if (receivedPrepared.size > 256) receivedPrepared.clear();
    // A title-only notice opens to its title (agentNotice.ts `openedNoticeText`).
    const shown = text || (message.notice?.title ?? "");
    const whole = shown ? textHeight(shown, Math.max(80, width - 44), receivedPrepared) : lineHeight;
    const cut = card && whole > CLAMPED_LINES * lineHeight + 1;
    const lines = cut && !opened ? CLAMPED_LINES * lineHeight : whole;
    // Opened: Details' 24px line, and the sent-from line (SentFromLine.tsx) on a row over it.
    const details = (opened && message.raw.trim() !== text ? 24 : 0) + (opened && row.sentFrom ? toolRowHeight() : 0);
    return finish(line + 2 + 4 + 16 + lines + (cut ? CLAMP_MORE_HEIGHT : 0) + (row.images?.length ? 128 : 0) + details);
  }
  if (row.incoming?.kind === "notice") return finish(lineRow());
  if (row.incoming?.kind === "inbox") {
    // acpmux's inbox notice (conversation/InboxNoticeCard.tsx): a received line per thread, under
    // the group's line when the group look holds two or more, each with its card (inboxThreadCard).
    const { threads } = row.incoming.notice;
    const line = toolRowHeight();
    // The group's head is a tool row (MessageGroupHead.tsx) on the lineRow line.
    const head = toolRowHeight();
    const grouped = threads.length > 1 && foldsThreads(inboxNoticeLook());
    if (grouped && !messageOpened(sessionId, row.id))
      return finish(head + LINE_FRAME + messagePreviewLine(inboxNoticeLook() !== "group-count"));
    let height = (grouped ? head : 0) + (threads.length > 1 && inboxNoticeLook() === "card" ? 6 : 0);
    for (const thread of threads) {
      const key = inboxThreadKey(row.id, thread.threadId);
      // A tool's notice shut is one compact line (noticeRowLook.ts), no card.
      if (thread.notice && noticeRowLook() !== "off" && !messageOpened(sessionId, key)) {
        height += line + messagePreviewLine(true);
        continue;
      }
      const messages = thread.messages?.length
        ? thread.messages
        : (threadRead(sessionId, key, readForIds(thread.promptIds)) ?? undefined);
      height +=
        line + inboxThreadCard(sessionId, key, messages, thread.preview, width - (grouped ? 24 : 0), thread.newest);
    }
    return finish(height + LINE_FRAME);
  }
  // Empty or zero-width message text has no article; attachments and incoming cards returned
  // above stay visible via `isVisiblyEmptyMessage`.
  if (isVisiblyEmptyMessage(row)) return finish(0);
  // A turn start that draws nothing: bookkeeping only (conversation/turns.ts).
  if (row.incoming?.kind === "hidden") return finish(0);
  // A finished step of only quiet thoughts draws nothing (conversation/ThoughtRow.tsx).
  if (onlyQuietThoughts(row)) return finish(0);
  // A notice is one `.cv-tools` line (rows/NoticeRow.tsx), never Markdown; long text wraps on 20px lines.
  if (row.kind === "notice") return finish(noticeHeight(row.text ?? "", width));
  if (!row.text) return fallbackRowHeight(row, width, beforeFooter, lastTurn, actions, sessionId);
  // An attachment-only prompt draws its strip and no bubble (UserBubble.tsx `inlineAttachmentOnly`), so its text is not measured as a bubble.
  if (row.kind === "user" && row.from !== "chief" && !chiefEnvelope(row.text) && attachmentOnlyPrompt(row))
    return fallbackRowHeight(row, width, beforeFooter, lastTurn, actions);
  const entry = preparedRow(cache, row.id);
  const pasted = row.kind === "user" && Boolean(row.pasted?.length);
  // Whether the reader opened the prompt's fold (PromptText.tsx `prompt:${rowId}`); open, a paste draws whole.
  // The bubble draws under no chat's disclosure provider (rows/MessageRow.tsx): its fold is on the shared key.
  const promptOpen = row.kind === "user" && disclosureOpen(undefined, `prompt:${row.id}`);
  // A huge prompt opens collapsed to its first lines (conversation/PromptText.tsx): height is those lines plus Show more, never a lex of megabytes.
  // A prompt in parts is huge by its typed parts alone (a paste is a chip).
  if (
    row.kind === "user" &&
    !pasted &&
    row.from !== "chief" &&
    isHugePrompt(row.text) &&
    (!row.inlineParts || hasHugeTypedPart(row.inlineParts)) &&
    !chiefEnvelope(row.text)
  ) {
    const height =
      messageBelow(beforeFooter) +
      chromeHeight(row, actions) +
      collapsedPromptHeight(Number.POSITIVE_INFINITY, metrics().lineHeight);
    return finish(beforeFooter ? height : Math.max(34, height));
  }
  // A prompt drawn in parts' order (conversation/InlinePromptContent.tsx) measures what the bubble draws, not its recorded text: a text file's body is behind its chip.
  // The pane's attachment view decides which attachments draw above the bubble (UserBubble.tsx).
  const layout =
    row.kind === "user" && row.inlineParts && row.from !== "chief" && !chiefEnvelope(row.text)
      ? bubbleLayout(row, composerSettingsSnapshot().attachmentView)
      : undefined;
  const inline = layout?.parts;
  const plainUser =
    row.kind === "user" &&
    !inline &&
    !pasted &&
    !row.images?.length &&
    !row.retryAttachments?.length &&
    !row.from &&
    !chiefEnvelope(row.text) &&
    isPlainUserPrompt(row.text);
  const contentWidth = Math.max(80, row.kind === "user" ? userBubbleShare() * width - userBubbleSides() : width);
  const picks = row.kind === "user" && !inline && !pasted && !plainUser ? sentUIPickSegments(row.text) : undefined;
  const usedPrepared = new Set<string>();
  let keptPrepared: Set<string> | undefined;
  // A long prompt shut on its fold draws its first lines and Show more (collapsedPromptHeight), so if its head is past the fold, only the head is lexed and measured.
  // Measured whole, a draft of thousands of lines laid out every line in the send's task, delaying the composer's collapse (Leo, 2026-11-22: "The fucsking collapsing of the composer / it takes too long").
  // A head not past the fold (very wide bubble) measures the whole text.
  const foldLimit = COLLAPSED_PROMPT_LINES * metrics().lineHeight + 1;
  const shutLong =
    row.kind === "user" &&
    !promptOpen &&
    row.from !== "chief" &&
    !chiefEnvelope(row.text) &&
    row.text.length > HUGE_PROMPT_HEAD_CHARS;
  let contentHeight: number;
  if (plainUser) {
    // UserBubble -> PromptText draws literal spans, so no Markdown tokens are prepared.
    const plainWidth = contentWidth;
    const { measureFont, lineHeight } = metrics();
    const plainKey = `${measureFont}\n${lineHeight}\n${plainWidth}\n${row.text}`;
    if (entry.plainHeight?.key === plainKey) contentHeight = entry.plainHeight.height;
    else {
      const head = shutLong
        ? textHeight(promptHead(row.text, HUGE_PROMPT_HEAD_CHARS), plainWidth, entry.prepared, usedPrepared)
        : 0;
      contentHeight = head > foldLimit ? head : textHeight(row.text, plainWidth, entry.prepared, usedPrepared);
      entry.plainHeight = { key: plainKey, height: contentHeight };
    }
  } else {
    // The text lexed: a shut long prompt's head first (`shutLong`).
    let lexed = shutLong ? promptHead(row.text, HUGE_PROMPT_HEAD_CHARS) : row.text;
    if (!inline && !pasted && !picks && (entry.text !== lexed || entry.lexedLength === 0)) {
      lexIncrementally(entry, lexed);
    }
    if (inline) {
      contentHeight = inlinePromptHeight(row, inline, contentWidth, entry.prepared, usedPrepared);
    } else if (picks) {
      // Inspector picks draw as chips (conversation/SentUIPick.tsx) with the surrounding text; never the report's fenced lines.
      contentHeight = pickedPromptHeight(picks, contentWidth, entry.prepared, usedPrepared);
    } else if (pasted) {
      // Pasted blocks: one body of typed text and the person's pastes; another agent's paste sits apart under "Pasted from" (conversation/PromptText.tsx). A huge part draws collapsed to its head, so only the head is measured.
      const { lineHeight } = metrics();
      contentHeight = 0;
      for (const part of recordedBody(row.text, row.pasted!, experimentArm(sentPasteJoin)))
        contentHeight +=
          (part.kind === "paste" ? PASTE_FROM_HEIGHT : 0) +
          Math.max(
            lineHeight,
            textHeight(
              (part.kind === "paste" && !promptOpen) || isHugePrompt(part.text)
                ? promptHead(part.text, HUGE_PROMPT_HEAD_CHARS)
                : part.text,
              contentWidth,
              entry.prepared,
              usedPrepared,
            ),
          );
    } else {
      if (entry.blocks.length === 0) return fallbackRowHeight(row, width, beforeFooter, lastTurn, actions);
      // `entry.blocks` is closed blocks plus the tail's (lexIncrementally): closed ones are measured once (closedBlocksHeight), the tail every time.
      const blocksHeight = () => {
        const closed = closedBlocksHeight(entry, contentWidth);
        keptPrepared = closed.used;
        let height = (entry.blocks.length - 1) * blockGap() + closed.height;
        for (let index = entry.closedBlocks.length; index < entry.blocks.length; index += 1)
          height += blockHeight(entry.blocks[index]!, contentWidth, entry.prepared, usedPrepared);
        entry.measuredBlocks! += entry.blocks.length - entry.closedBlocks.length;
        return height;
      };
      contentHeight = blocksHeight();
      if (lexed !== row.text && contentHeight <= foldLimit) {
        lexIncrementally(entry, (lexed = row.text));
        contentHeight = blocksHeight();
      }
    }
  }
  // A stream changes only its tail block: keep prepared entries for unchanged blocks and trim stale revisions once per row, not per token. `usedPrepared` includes list items, which can far outnumber blocks.
  trimPreparedCache(entry.prepared, usedPrepared, keptPrepared);
  // A long prompt opens collapsed to its first lines over Show more (conversation/UserBubble.tsx); a Chief's draws its own bubble (ChiefPromptBubble.tsx). One the reader opened (`prompt:` disclosure) draws whole with Show less.
  if (row.kind === "user" && row.from !== "chief" && !chiefEnvelope(row.text))
    contentHeight = promptOpen
      ? contentHeight + (contentHeight > COLLAPSED_PROMPT_LINES * metrics().lineHeight + 1 ? PROMPT_MORE_HEIGHT : 0)
      : collapsedPromptHeight(contentHeight, metrics().lineHeight);
  // The band's tiles span the bubble's column (conversation.css `.cv-user__inline-strip`: 70% plus tile side margins), with a gap to the bubble.
  const bandWidth = USER_BUBBLE_SHARE * width + 2 * INLINE_ATTACHMENT_MARGIN.x;
  const band = layout?.band.length
    ? attachmentBandHeight(row, layout.band, bandWidth, entry.prepared, usedPrepared) +
      ATTACHMENT_BAND_BELOW -
      INLINE_ATTACHMENT_MARGIN.y
    : 0;
  // A strip prompt with nothing to read beside its attachments draws no bubble (UserBubble.tsx).
  if (layout && !layout.parts.some((part) => part.kind !== "text" || part.text.trim()))
    return finish(messageBelow(beforeFooter) + chromeHeight(row, actions) - userBubblePadding() + band);
  const height = messageBelow(beforeFooter) + chromeHeight(row, actions) + band + contentHeight;
  return finish(height);
}

/// Gap from a prompt's attachments to its bubble (conversation.css --cv-user-attachment-gap): the legacy image band's margin, and the strip's with tiles' 2px margin.
export const ATTACHMENT_BAND_BELOW = 6;
/// A sent attachment in bubble text (`.cv-user__inline-image`, `.cv-user__inline-file`): inline block, 4px from neighbors, 2px above and below.
export const INLINE_ATTACHMENT_MARGIN = { x: 4, y: 2 };
/// A sent file chip (composerAttachments.css `.acpmux-file-chip`): 32px tall, max 340px wide, 8px each side of a 16px glyph, name and size 6px apart.
export const INLINE_FILE_CHIP = {
  height: 32,
  maxWidth: 340,
  side: 8,
  glyph: 16,
  gap: 6,
};
/// An inspector pick chip in a sent message (composerAttachments.css `.cv-user__chip`): its own block, two control rows tall, 4px above and below. Closed only; an opened one is measured.
export const SENT_UI_PICK_CHIP = { height: 48, marginY: 4 };
const SENT_UI_PICK_BOX = SENT_UI_PICK_CHIP.height + 2 * SENT_UI_PICK_CHIP.marginY;

/// One line of `text` (no line break) laid from `x` in a line `width` wide, as the bubble's `pre-wrap` flows (`.cv-user__inline-content`): whether it starts a new line (first word doesn't fit), how many more lines it ends after, and the width its last line takes.
function flowRun(
  text: string,
  width: number,
  x: number,
  prepared: PreparedRow["prepared"],
  used: Set<string>,
): { wraps: boolean; breaks: number; end: number } {
  const font = proseFont();
  const key = `lines\n${font}\n${text}`;
  used.add(key);
  if (!prepared.has(key)) prepared.set(key, { text });
  const charWidth = FALLBACK_CHAR_WIDTH * (metrics().lineHeight / 21);
  const word = text.match(/^\s*\S*/)![0].length * charWidth;
  const wraps = x > 0 && x + word > width;
  const total = (wraps ? 0 : x) + text.length * charWidth;
  const breaks = Math.max(0, Math.ceil(total / Math.max(1, width)) - 1);
  return { wraps, breaks, end: total - breaks * Math.max(1, width) };
}

/// A text's width on one line (a file chip's name).
function lineWidth(text: string, prepared: PreparedRow["prepared"], used: Set<string>): number {
  const font = proseFont();
  const key = `lines\n${font}\n${text}`;
  used.add(key);
  if (!prepared.has(key)) prepared.set(key, { text });
  return text.length * FALLBACK_CHAR_WIDTH * (metrics().lineHeight / 21);
}

/// A prompt drawn in parts' order (InlinePromptContent.tsx), laid out as its CSS flows (`.cv-user__inline-content`, `pre-wrap`): one body of lines with attachments as inline blocks, each line as tall as its tallest; Markdown parts and another agent's "Pasted from" paste are blocks. A huge part is only its head; a text file is its chip alone. `parts` are bubbleParts.ts `bubbleParts`.
/// A sent attachment's box with margins (`.cv-user__inline-image`, `.cv-user__inline-file`) in a line `width` wide: image thumbnail at its own size (UserBubble.tsx `sentImageSize`), video tile, file chip as wide as name and size.
function attachmentBox(
  part: Exclude<PromptContentPart, { kind: "text" }>,
  videos: ReturnType<typeof sentVideosOf>,
  width: number,
  prepared: PreparedRow["prepared"],
  used: Set<string>,
): { width: number; height: number } {
  const { x: marginX, y: marginY } = INLINE_ATTACHMENT_MARGIN;
  const thumbnail = (size: { width: number; height: number }) => {
    // `max-width: calc(100% - 8px)`: a narrow bubble scales it down whole.
    const shown = Math.min(size.width, Math.max(1, width - 2 * marginX));
    return {
      width: shown + 2 * marginX,
      height: (size.height * shown) / size.width + 2 * marginY,
    };
  };
  if (part.kind === "image") return thumbnail(sentImageSize(part));
  const video = part.kind === "file" ? sentVideoOf(part, videos) : undefined;
  // A video's tile: its own shape, same rule (UserBubble.tsx `sentVideoSize`).
  if (video) return thumbnail(sentVideoSize(video));
  // An image sent as its file's link draws as a sent image of unknown size (UserBubble.tsx `SentLinkedImage`) until read.
  if (linkedImagePath(part)) return thumbnail(sentImageSize({}));
  const chip = INLINE_FILE_CHIP;
  // The Transcript Work Log's chip says "added to context" instead of the size (PromptFile).
  const size = experimentSwitchOn("transcriptWorkLog")
    ? translate("worklog.addedToContext")
    : part.name.endsWith("/")
      ? undefined
      : fileSizeLabel(shownFileSize(part), "en");
  const content =
    2 * chip.side +
    chip.glyph +
    chip.gap +
    lineWidth(part.name, prepared, used) +
    (size ? chip.gap + lineWidth(size, prepared, used) : 0);
  return {
    width: Math.min(chip.maxWidth, content) + 2 * marginX,
    height: chip.height + 2 * marginY,
  };
}

/// The attachment row above a prompt's bubble (UserBubble.tsx `.cv-user__inline-strip`, a wrapping `.cv-user__files` flex row, 4px gap): each attachment's box, in a row `width` wide.
const ATTACHMENT_BAND_GAP = 4;
function attachmentBandHeight(
  row: AcpmuxRow,
  parts: readonly Exclude<PromptContentPart, { kind: "text" }>[],
  width: number,
  prepared: PreparedRow["prepared"],
  used: Set<string>,
): number {
  const videos = sentVideosOf(row);
  let height = 0;
  let line = 0;
  let x = 0;
  for (const part of parts) {
    const box = attachmentBox(part, videos, width, prepared, used);
    if (x > 0 && x + ATTACHMENT_BAND_GAP + box.width > width) {
      height += line + ATTACHMENT_BAND_GAP;
      line = 0;
      x = 0;
    }
    x += (x > 0 ? ATTACHMENT_BAND_GAP : 0) + box.width;
    line = Math.max(line, box.height);
  }
  return height + line;
}

function inlinePromptHeight(
  row: AcpmuxRow,
  parts: readonly PromptContentPart[],
  width: number,
  prepared: PreparedRow["prepared"],
  used: Set<string>,
): number {
  const { lineHeight } = metrics();
  const videos = sentVideosOf(row);
  let height = 0;
  // The open line: width taken and height, 0 while none is open.
  let x = 0;
  let line = 0;
  const close = () => {
    height += line;
    line = 0;
    x = 0;
  };
  const attachment = (box: { width: number; height: number }) => {
    if (line > 0 && x > 0 && x + box.width > width) close();
    x += box.width;
    line = Math.max(line, lineHeight, box.height);
  };
  const text = (value: string) =>
    value.split("\n").forEach((run, index) => {
      // A line break ends the line, an empty one included.
      if (index > 0) {
        line = Math.max(line, lineHeight);
        close();
      }
      if (!run) return;
      const flow = flowRun(run, width, x, prepared, used);
      if (flow.wraps) close();
      line = Math.max(line, lineHeight);
      if (flow.breaks > 0) {
        height += line + (flow.breaks - 1) * lineHeight;
        line = lineHeight;
      }
      x = flow.end;
    });
  const block = (blockHeight: number) => {
    close();
    height += blockHeight;
  };
  const measure = (value: string) => Math.max(lineHeight, textHeight(value, width, prepared, used));
  const body = drawnBody(parts, experimentArm(sentPasteJoin));
  body.forEach((part, index) => {
    // Adjacent text parts read as the recorded text does, with a newline between.
    if (index > 0 && part.kind === "text" && body[index - 1]!.kind === "text") text("\n");
    if (part.kind === "text") {
      const huge = ("huge" in part && part.huge === true) || isHugePrompt(part.text);
      // PromptText.tsx PromptTyped: plain text is a line span; Markdown is blocks.
      if (huge) text(isHugePrompt(part.text) ? promptHead(part.text, HUGE_PROMPT_HEAD_CHARS) : part.text);
      else if (isPromptMarkdown(part.text)) block(measure(part.text));
      else text(part.text);
    } else if (part.kind === "pasted" && part.text) {
      block(PASTE_FROM_HEIGHT + measure(promptHead(part.text, HUGE_PROMPT_HEAD_CHARS)));
    } else if (part.kind === "file" && !part.uri && part.text && sentUIPick(part.text)) {
      // An inspector pick in the text: its chip, its own block (InlinePromptContent.tsx).
      block(SENT_UI_PICK_BOX);
    } else {
      attachment(attachmentBox(part, videos, width, prepared, used));
    }
  });
  close();
  return height;
}

/// A legacy prompt with inspector picks (`sentUIPickSegments`), as PromptText.tsx PromptTyped draws it: text segments as lines, each pick a chip.
function pickedPromptHeight(
  segments: readonly SentPromptSegment[],
  width: number,
  prepared: PreparedRow["prepared"],
  used: Set<string>,
): number {
  const { lineHeight } = metrics();
  let height = 0;
  for (const segment of segments)
    height +=
      segment.kind === "pick"
        ? SENT_UI_PICK_BOX
        : Math.max(
            lineHeight,
            textHeight(
              isHugePrompt(segment.text) ? promptHead(segment.text, HUGE_PROMPT_HEAD_CHARS) : segment.text,
              width,
              prepared,
              used,
            ),
          );
  return height;
}

/// A row's estimated height at a width, kept by the row object: rows are immutable, so a long chat measures only changed rows.
/// The row's edge is kept too: a reply's height changes when its turn's footer arrives, a footer's when a prompt follows.
/// The row's kept height at `width`, if measured there at this edge and scale.
function heightAt(
  kept: RowHeight | undefined,
  width: number,
  edge: string | undefined,
  scale: number,
): number | undefined {
  if (!kept || kept.edge !== edge || (kept.scale ?? 1) !== scale) return undefined;
  if (kept.width === width) return kept.height;
  return kept.older?.find((entry) => entry.width === width)?.height;
}
/// The row's entry with `height` at `width` as newest; other widths stay while edge, scale and open state do.
function withHeight(
  kept: RowHeight | undefined,
  width: number,
  height: number,
  edge: string | undefined,
  scale: number,
  open: string | undefined,
): RowHeight {
  if (!kept || kept.edge !== edge || (kept.scale ?? 1) !== scale || (kept.open ?? "") !== (open ?? ""))
    return { width, height, edge, scale, open };
  if (kept.width === width) return { ...kept, height };
  const older = [{ width: kept.width, height: kept.height }];
  for (const entry of kept.older ?? [])
    if (entry.width !== width && older.length < ROW_HEIGHT_WIDTHS - 1) older.push(entry);
  return { width, height, edge, scale, open, older };
}

/// A footer with nothing to show at rest (turns.ts isEmptyFooter) lays hover controls over the gap and takes no height. A reply's footer is its own row: ChatGPT's 32 line of buttons, 8 under the reply (transcriptGrid.ts `MARK_FOOTER_ROW`; Leo, 2026-11-02: "didn't i always say we can do it
/// like chatgpt").
export const isOverlayFooter = (row: AcpmuxRow) => row.kind === "turnSummary" && isEmptyFooter(row);

type LayoutArrays = { gaps: Float64Array; marks: Uint8Array; tops: Float64Array; heights: Float64Array };

/// New arrays of `length` rows holding `previous`'s first `start` rows.
function freshLayoutArrays(previous: ConversationLayout | undefined, start: number, length: number): LayoutArrays {
  const arrays = {
    gaps: new Float64Array(length),
    marks: new Uint8Array(length),
    tops: new Float64Array(length),
    heights: new Float64Array(length),
  };
  if (previous && start > 0) copyLayoutRows(arrays, previous, 0, start);
  return arrays;
}

function copyLayoutRows(into: LayoutArrays, from: ConversationLayout, begin: number, end: number): void {
  if (end <= begin) return;
  if (from.gaps) into.gaps.set(from.gaps.subarray(begin, end), begin);
  else into.gaps.fill(0, begin, end);
  if (from.marks) into.marks.set(from.marks.subarray(begin, end), begin);
  else into.marks.fill(0, begin, end);
  into.tops.set(from.tops.subarray(begin, end), begin);
  into.heights.set(from.heights.subarray(begin, end), begin);
}

/// Layout array sets kept before overwriting the oldest. The transcript reads the newest estimate and its last committed placement (`hold`), which reads an older one, so three leave one to write.
const LAYOUT_BUFFER_SETS = 3;

/// A transcript's layout arrays, reused across layouts (chat-instant-under-load.md piece 4). Allocating four row-count arrays per streamed token was about 128 KB of garbage a token in a 4,000-row chat. Now capacity grows by doubling and a layout writes into the set written longest ago, copying only rows changed since.
export class LayoutBuffers {
  private sets: { arrays?: LayoutArrays; generation: number; unchanged: number }[] = Array.from(
    { length: LAYOUT_BUFFER_SETS },
    () => ({ generation: -1, unchanged: 0 }),
  );
  private generation = 0;
  private last: { layout?: ConversationLayout; set: number } = { set: -1 };
  private pending?: { set: number; from: number };
  private held?: ArrayBufferLike;
  /// What the next layout may take from the last one unvisited (conversation/layoutCarry.ts).
  readonly carry = new LayoutCarry();

  // perf-hot: O(changed rows) per streamed token chat-100k-flat
  take(previous: ConversationLayout | undefined, start: number, length: number): LayoutArrays {
    // The set written longest ago that neither the last nor the held layout reads.
    let index = -1;
    for (let at = 0; at < this.sets.length; at += 1) {
      const each = this.sets[at]!;
      if (at === this.last.set || (this.held !== undefined && each.arrays?.gaps.buffer === this.held)) continue;
      if (index < 0 || each.generation < this.sets[index]!.generation) index = at;
    }
    const set = this.sets[index]!;
    let arrays = set.arrays;
    const lineal = previous !== undefined && previous === this.last.layout;
    if (!arrays || arrays.tops.length < length) {
      const capacity = Math.max(length, (arrays?.tops.length ?? 0) * 2, 64);
      arrays = {
        gaps: new Float64Array(capacity),
        marks: new Uint8Array(capacity),
        tops: new Float64Array(capacity),
        heights: new Float64Array(capacity),
      };
      set.arrays = arrays;
      set.generation = -1;
    }
    // Rows this set already holds as `previous` does: those before the first row any layout changed since this set was written. The rest are copied from `previous`.
    const agree = lineal && set.generation >= 0 ? Math.min(start, set.unchanged) : 0;
    if (previous && start > agree) copyLayoutRows(arrays, previous, agree, start);
    // Rows a layout leaves alone (no gap) read 0, as in new arrays.
    arrays.gaps.fill(0, start, length);
    // Until `wrote`, the set holds no whole layout (a throwing layout leaves it so).
    set.generation = -1;
    this.pending = { set: index, from: lineal ? start : 0 };
    return {
      gaps: arrays.gaps.subarray(0, length),
      marks: arrays.marks.subarray(0, length),
      tops: arrays.tops.subarray(0, length),
      heights: arrays.heights.subarray(0, length),
    };
  }

  /// The layout kept past the next estimates (last committed placement, VirtualTranscript previousLayout). A placement reads its estimate's arrays (placedFromEstimate, geometry), and several estimates can precede a commit (a send during a running call), so `take` never writes the set it reads.
  hold(layout: { gaps?: Float64Array } | null): void {
    this.held = layout?.gaps?.buffer;
  }

  /// Records the layout `take`'s arrays went into.
  wrote(layout: ConversationLayout): void {
    const pending = this.pending;
    if (!pending) return;
    this.pending = undefined;
    // Each set needs only the prefix it still shares with this layout, even if a placement holds its arrays through thousands of estimates.
    for (const set of this.sets) set.unchanged = Math.min(set.unchanged, pending.from);
    const written = this.sets[pending.set]!;
    written.unchanged = layout.tops.length;
    written.generation = this.generation;
    this.generation += 1;
    this.last = { layout, set: pending.set };
  }
}

/** DOM-free row geometry; only visible rows paint React elements. */
export function layoutConversation(
  rows: readonly AcpmuxRow[],
  width: number,
  cache = new Map<string, PreparedRow>(),
  measureOverride?: (row: AcpmuxRow, width: number) => number | undefined,
  known?: RowHeights,
  /// The last layout at this width: rows (by object) the new rows start with keep their places; only rows after the first change are placed again.
  previous?: { rows: readonly AcpmuxRow[]; layout: ConversationLayout },
  /// The chat the rows are from; keys the messages the person opened (incomingOpened.ts).
  sessionId?: string,
  /// A live resize (divider drag): the last layout at another width and the rows around view `[from, to)`. Only those are measured at `width`; other same-object rows keep their height until the resize settles and a full layout runs, so a drag frame costs the rows in view (Leo, 2026-11-11: "the dragging
  /// responsiveness is slow for agent chat but fast for browser hmmm").
  resizing?: {
    rows: readonly AcpmuxRow[];
    layout: ConversationLayout;
    from: number;
    to: number;
  },
  /// Rows around view `[from, to)`. Other rows whose prepared text the cache dropped (PREPARED_ROWS) and that were measured at another width, same scale and edge, keep that height (`known`) instead of being re-lexed: like Chromium's `content-visibility: auto` with `contain-intrinsic-size: auto`, the drawn height replaces it on mount.
  /// `all`: every row away from the view keeps its last height, prepared or not, so a new box width costs only rows near the view whatever the chat's length.
  near?: { from: number; to: number; all?: boolean },
  /// A cold open at the chat's end: rows within this many px of the end are measured; rows above with no known height take `fallbackRowHeight` (no text prepared). The layout is `rough`, and the transcript lays it out whole after first paint, so the first frame costs only mounted rows.
  roughAbove?: number,
  /// The transcript's own reusable arrays (LayoutBuffers); never shared between transcripts.
  buffers?: LayoutBuffers,
): ConversationLayout {
  const scale = gridScale();
  chromeScale = scale;
  lineRowPt = transcriptLineRow();
  chatView = transcriptViewOf(viewChat(sessionId));
  // Gaps also take the transcript look's density and row spacing (1 at cmux).
  const gapFactor = transcriptGapScale();
  const gapScale = scale * gapFactor;
  let start = 0;
  // Kept rows keep their gaps only at the scale they were placed at.
  const keeps =
    previous !== undefined && (previous.layout.scale ?? 1) === scale && (previous.layout.gapScale ?? 1) === gapFactor;
  if (keeps) {
    // Other pane passes ask the same pair too: walk once, or skip where the rows' maker said how many it kept (prefixFlatMap.ts `noteKeptPrefix`).
    start = keptPrefix(previous.rows, rows);
    // A row after the kept ones can change the last drawing kept row's height (footer after a reply, prompt after a footer, past rows that draw nothing): place it again.
    let drawn = start - 1;
    while (drawn >= 0 && drawsNothing(rows[drawn]!)) drawn -= 1;
    if (
      drawn >= 0 &&
      rowEdge(rows[drawn]!, nextDrawnRow(rows, drawn), prevDrawnRow(rows, drawn)) !==
        rowEdge(rows[drawn]!, nextDrawnRow(previous.rows, drawn), prevDrawnRow(previous.rows, drawn))
    )
      start = drawn;
  }
  // Rows before `start` keep the last layout's places. With `buffers`, arrays are reused and only changed entries copied: a delta to the last row writes O(1) and allocates nothing.
  // The rows this layout may take from the transcript's last one unvisited (layoutCarry.ts): at a new
  // width (`near.all`) or in a live resize's frame, each row away from the view that the last layout
  // placed at its one remembered height. The visit below could only answer that height again.
  const carry = buffers?.carry;
  const carryLimit = carry
    ? carry.begin(known, rows, sessionId, `${scale}|${gapFactor}|${pageLooks()}`, disclosureRevision(), drawsNothing)
    : 0;
  const carried = carry?.at;
  const carryWindow = resizing ?? (near?.all ? near : undefined);
  const carryFrom =
    carry !== undefined &&
    carryLimit > 0 &&
    start === 0 &&
    carryWindow !== undefined &&
    carry.layout?.marks !== undefined &&
    (!resizing || (resizing.layout === carry.layout && resizing.rows === carry.rows))
      ? carry.layout
      : undefined;
  const carryRows = carry?.rows;
  if (carried && start > 0) {
    // Kept rows keep their record only from the layout it was made for. The last kept row that draws
    // has its edge checked above; a kept row after it that draws nothing has not.
    if (!(previous !== undefined && previous.layout === carry.layout && previous.rows === carry.rows))
      carried.fill(0, 0, start);
    else if (carryLimit < start) carried.fill(0, drawsNothing(rows[carryLimit]!) ? carryLimit : carryLimit + 1, start);
  }
  // The latest message is known for the layout rows are carried from, by the same rows.
  const messages = new MessagePlacement(rows, carryFrom ?? previous?.layout);
  const { gaps, marks, tops, heights } = buffers
    ? buffers.take(keeps ? previous.layout : undefined, start, rows.length)
    : freshLayoutArrays(keeps ? previous.layout : undefined, start, rows.length);
  let top = start > 0 ? tops[start - 1]! + heights[start - 1]! : 0;
  // Kept rows may hold a remembered height of their own.
  let remembered = start > 0 && previous?.layout.remembered === true;
  let previousContent = start - 1;
  while (previousContent >= 0 && heights[previousContent] === 0) previousContent -= 1;
  let beforeContent = previousContent - 1;
  while (beforeContent >= 0 && heights[beforeContent] === 0) beforeContent -= 1;
  // Hidden bookkeeping can span many rows. Carry the next drawn row through the pass; searching per hidden row makes it quadratic.
  let nextDrawn = start;
  // The drawn row above the current one, carried for the same reason.
  let prevDrawn = prevDrawnRow(rows, start);
  // First row measured whole in a cold open (`roughAbove`); earlier rows are rough.
  let roughBefore = 0;
  let rough = false;
  if (roughAbove !== undefined && start === 0 && !resizing) {
    let below = 0;
    roughBefore = rows.length;
    while (roughBefore > 0 && below < roughAbove) {
      roughBefore -= 1;
      const row = rows[roughBefore]!;
      if (!drawsNothing(row)) below += fallbackRowHeight(row, width);
    }
  }
  // The last two rows with height above the current one in the layout rows are carried from: a carried
  // row's mark holds only under the same two.
  let carryContent = previousContent;
  let carryBefore = beforeContent;
  let carriedRows = 0;
  let afterCarried = false;
  for (let index = start; index < rows.length; index += 1) {
    const row = rows[index]!;
    if (
      carryFrom !== undefined &&
      index < carryLimit &&
      carried![index] !== 0 &&
      (index < carryWindow!.from || index >= carryWindow!.to) &&
      previousContent === carryContent &&
      beforeContent === carryBefore
    ) {
      const height = carryFrom.heights[index]!;
      marks[index] = carryFrom.marks![index]!;
      // At another width than its height's, the row keeps a remembered height (the `away` rows below).
      if (!resizing && carried![index] !== width) remembered = true;
      if (height > 0) {
        if (previousContent >= 0) gaps[index] = transcriptGap(marks[previousContent]!, marks[index]!) * gapScale;
        top += gaps[index]!;
        carryBefore = beforeContent = previousContent;
        carryContent = previousContent = index;
      }
      tops[index] = top;
      heights[index] = height;
      top += height;
      carriedRows += 1;
      afterCarried = true;
      continue;
    }
    if (afterCarried) {
      afterCarried = false;
      prevDrawn = prevDrawnRow(rows, index);
    }
    // The mark is taken against the row the gap comes from (`previousContent`, the last row with height), not the last non-bookkeeping row. Otherwise a 0 px run (a thought, a call the live line names, a run split by a steer) between a steer and "Thinking" marked a live step while the gap came from the steer: turn gap 32 where 24 is due.
    marks[index] = gridMark(
      row,
      previousContent >= 0 ? rows[previousContent] : prevDrawn,
      beforeContent >= 0 ? rows[beforeContent] : undefined,
    );
    messages.visit(
      row,
      index,
      carryFrom ? (index < carryLimit ? carryRows![index] : undefined) : previous?.rows[index],
    );
    if (nextDrawn <= index) {
      nextDrawn = index + 1;
      while (nextDrawn < rows.length && drawsNothing(rows[nextDrawn]!)) nextDrawn += 1;
    }
    const prev = prevDrawn;
    if (!drawsNothing(row)) prevDrawn = row;
    const edge = rowEdge(row, rows[nextDrawn], prev);
    const kept = known?.get(row);
    // The row's open state (rowOpenState.ts), read only when a remembered estimate could place it: an estimate from another open state is redone, from the stores the DOM opens from.
    const open = kept ? rowOpenState(sessionId, row) : undefined;
    const keptOpen = kept !== undefined && (kept.open ?? "") === open;
    const keptHere = heightAt(kept, width, edge, scale);
    let height: number;
    // The row's remembered height once this pass is through with it.
    let entry = keptOpen && kept.edge === edge && (kept.scale ?? 1) === scale ? kept : undefined;
    if (keptOpen && keptHere !== undefined) height = keptHere;
    else if (
      resizing &&
      (resizing.layout.scale ?? 1) === scale &&
      (index < resizing.from || index >= resizing.to) &&
      index < resizing.layout.heights.length &&
      resizing.rows[index] === row
    )
      // Out of view during a live resize: last width's height, never recorded as this width's.
      height = resizing.layout.heights[index]!;
    else {
      const away =
        near !== undefined &&
        kept !== undefined &&
        keptOpen &&
        kept.edge === edge &&
        (kept.scale ?? 1) === scale &&
        (index < near.from || index >= near.to);
      const customHeight = away && near.all ? undefined : measureOverride?.(row, width);
      const custom = customHeight !== undefined && Number.isFinite(customHeight) && customHeight >= 0;
      if (
        !custom &&
        index < roughBefore &&
        !kept &&
        (row.kind === "assistant" || row.kind === "user") &&
        row.text &&
        !row.received &&
        !cache.has(row.id)
      ) {
        // Above a cold open's measured rows: rough height, never recorded as this width's.
        height = fallbackRowHeight(
          row,
          width,
          edge?.startsWith("footer") === true,
          edge?.startsWith("last-turn") === true,
          edge?.endsWith(ACTIONS_EDGE) === true,
          sessionId,
        );
        if (height > 0) height += statusDelta(row, statusEdge(row, rows[nextDrawn], prev));
        rough = true;
        remembered = true;
        entry = undefined;
      } else if (away && (near.all || (!custom && row.text && !cache.has(row.id)))) {
        // Away from the view, at a new width or with prepared text gone (PREPARED_ROWS): its last height, not recorded as this width's. The drawn height replaces it on mount; a layout that measures it records this width's.
        height = kept.height;
        remembered = true;
      } else {
        // A reply measures in the reply's face (`proseFont`).
        measuringPart = row.kind === "assistant" ? "reply" : row.kind === "user" ? "prompt" : null;
        try {
          height = custom
            ? customHeight
            : edge === LIVE_STEP_EDGE
              ? liveStepHeight() * chromeScale
              : measuredRowHeight(
                  row,
                  width,
                  cache,
                  edge?.startsWith("footer") === true,
                  edge?.startsWith("last-turn") === true,
                  sessionId,
                  edge?.startsWith("continuation") === true,
                  edge?.endsWith(ACTIONS_EDGE) === true,
                );
        } finally {
          measuringPart = null;
        }
        // A row drawing nothing stays 0; a custom renderer's height is its own.
        if (!custom && height > 0) height += statusDelta(row, statusEdge(row, rows[nextDrawn], prev));
        entry = known ? withHeight(kept, width, height, edge, scale, open ?? rowOpenState(sessionId, row)) : undefined;
        if (entry) known!.set(row, entry);
      }
    }
    if (carried)
      carried[index] =
        entry !== undefined && entry.height === height && !entry.older?.length && entry.width > 0 ? entry.width : 0;
    if (carryFrom !== undefined && index < carryFrom.heights.length && carryFrom.heights[index]! > 0) {
      carryBefore = carryContent;
      carryContent = index;
    }
    if (height > 0) {
      if (previousContent >= 0) gaps[index] = transcriptGap(marks[previousContent]!, marks[index]!) * gapScale;
      top += gaps[index]!;
      beforeContent = previousContent;
      previousContent = index;
    }
    tops[index] = top;
    heights[index] = height;
    top += height;
  }
  layoutWork.carried += carriedRows;
  layoutWork.walked += rows.length - start - carriedRows;
  const layout = {
    tops,
    heights,
    gaps,
    marks,
    tailGap: tailGap(marks[previousContent] ?? 0, marks[beforeContent] ?? 0, footerAfter(marks, heights)) * scale,
    restBand: restBand(footerAfter(marks, heights)) * scale,
    scale,
    ...(gapFactor !== 1 ? { gapScale: gapFactor } : {}),
    totalHeight: top,
    ...(remembered ? { remembered: true as const } : {}),
    ...(rough ? { rough: true as const } : {}),
  };
  trimPreparedRows(cache);
  messages.finish(rows, layout);
  buffers?.wrote(layout);
  carry?.finish(rows, layout);
  return layout;
}

/// Places rows again over `estimate`, taking heights from `heightAt` when it has one. Nothing is measured: one pass over heights. `kept` leading rows keep their places from `previous`.
export function placeRows(
  estimate: ConversationLayout,
  heightAt: (index: number) => number | undefined,
  previous?: { layout: ConversationLayout; kept: number },
  /// Where the first row starts (ConversationLayout.origin); kept rows keep places only at it.
  origin = 0,
): ConversationLayout {
  const tops = new Float64Array(estimate.heights.length);
  const heights = new Float64Array(estimate.heights.length);
  // Gaps take the current Interface Size, not the estimate's (may predate a change); kept rows keep places only at the scale they were placed at.
  const scale = gridScale();
  const gapFactor = transcriptGapScale();
  const gapScale = scale * gapFactor;
  const kept =
    previous &&
    (previous.layout.scale ?? 1) === scale &&
    (previous.layout.gapScale ?? 1) === gapFactor &&
    (previous.layout.origin ?? 0) === origin
      ? Math.min(previous.kept, previous.layout.heights.length, heights.length)
      : 0;
  if (kept > 0) {
    tops.set(previous!.layout.tops.subarray(0, kept));
    heights.set(previous!.layout.heights.subarray(0, kept));
  }
  let top = kept > 0 ? tops[kept - 1]! + heights[kept - 1]! : origin;
  let previousContent = kept - 1;
  while (previousContent >= 0 && heights[previousContent] === 0) previousContent -= 1;
  let beforeContent = previousContent - 1;
  while (beforeContent >= 0 && heights[beforeContent] === 0) beforeContent -= 1;
  const marks = estimate.marks;
  for (let index = kept; index < heights.length; index += 1) {
    // A drawn 0 is a row drawing nothing (App.tsx drawnHeightOf): no room.
    const known = heightAt(index);
    const height = known !== undefined && known >= 0 ? known : estimate.heights[index];
    if (height > 0) {
      if (previousContent >= 0)
        top += marks ? transcriptGap(marks[previousContent]!, marks[index]!) * gapScale : (estimate.gaps?.[index] ?? 0);
      beforeContent = previousContent;
      previousContent = index;
    }
    tops[index] = top;
    heights[index] = height;
    top += height;
  }
  return {
    tops,
    heights,
    gaps: estimate.gaps,
    marks,
    tailGap: marks
      ? tailGap(marks[previousContent] ?? 0, marks[beforeContent] ?? 0, footerAfter(marks, heights)) * scale
      : estimate.tailGap,
    restBand: marks ? restBand(footerAfter(marks, heights)) * scale : estimate.restBand,
    scale,
    ...(gapFactor !== 1 ? { gapScale: gapFactor } : {}),
    totalHeight: top,
    ...(origin ? { origin } : {}),
  };
}

/// `layout` with its first row at `origin` (ConversationLayout.origin): one pass over tops, run only when room above changes, never per token.
export function withOrigin(layout: ConversationLayout, origin: number): ConversationLayout {
  const by = origin - (layout.origin ?? 0);
  if (by === 0) return layout;
  const tops = new Float64Array(layout.tops.length);
  for (let index = 0; index < tops.length; index += 1) tops[index] = layout.tops[index]! + by;
  const { origin: _, ...rest } = layout;
  return {
    ...rest,
    tops,
    totalHeight: layout.totalHeight + by,
    ...(origin ? { origin } : {}),
  };
}

/// Geometry of either layout kind; O(1), no copy.
export const layoutGeometry = (layout: TranscriptLayout): LayoutGeometry => geometryOf(layout);

/// An unplaced estimate as a PlacedLayout at `origin` (before any row draws). O(1).
export function placedFromEstimate(estimate: ConversationLayout, origin = 0): PlacedLayout {
  const by = origin - (estimate.origin ?? 0);
  const { tops, heights, ...rest } = estimate;
  return {
    ...rest,
    geometry: geometryFromArrays(tops, heights, estimate.totalHeight, by),
    totalHeight: estimate.totalHeight + by,
    origin: origin || undefined,
  };
}

/// `layout` with its first row at `origin` (withOrigin for a placement). O(1).
export function placedWithOrigin(layout: PlacedLayout, origin: number): PlacedLayout {
  const by = origin - (layout.origin ?? 0);
  if (by === 0) return layout;
  const geometry = layout.geometry;
  const indexed = "index" in geometry ? (geometry as IndexedLayoutGeometry) : undefined;
  const moved: LayoutGeometry = indexed
    ? geometryFromIndex(indexed.index, indexed.origin + by)
    : {
        ...geometry,
        totalHeight: geometry.totalHeight + by,
        topAt: (at) => geometry.topAt(at) + by,
        upperBoundTop: (target) => geometry.upperBoundTop(target - by),
        scan: (from, to, visit) => geometry.scan(from, to, (at, top, height) => visit(at, top + by, height)),
      };
  return {
    ...layout,
    geometry: moved,
    totalHeight: layout.totalHeight + by,
    origin: origin || undefined,
  };
}

/// How far a collapsing row looks for drawn rows on either side (bookkeeping rows between are a handful at most).
const COLLAPSE_REACH = 64;

/// A row collapsing to nothing (a read "New since you looked" line shrinking; Leo, 2026-11-17: "in the periods here") is placed so rows under it move with it and nothing steps at 0. Drawn, it sits between drawn rows k above and n below with gaps A and B; gone, k and n are C apart. At `f` (drawn over estimated height, 0 to 1) it is a pass row (placedHeightIndex.ts PASS_MARK: no gap of its own) of height `h + f * (A + B - C)`, so k to n is `f * (A + h0 + B) + (1 - f) * C`: drawn at 1, gone at 0. Any row that marks itself collapsing.
export function collapsingHeight(
  index: number,
  height: number,
  estimate: ConversationLayout,
  marks: Uint8Array,
  drawnAt: (index: number) => number,
  between: (before: number, next: number) => number,
): { height: number; mark: number } {
  const full = estimate.heights[index]!;
  const f = full > 0 ? Math.min(1, Math.max(0, height / full)) : 1;
  let above = -1;
  for (let at = index - 1; at >= 0 && at >= index - COLLAPSE_REACH; at -= 1)
    if (drawnAt(at) > 0) {
      above = at;
      break;
    }
  let below = -1;
  for (let at = index + 1; at < marks.length && at <= index + COLLAPSE_REACH; at += 1)
    if (drawnAt(at) > 0) {
      below = at;
      break;
    }
  const mark = marks[index]!;
  const a = above >= 0 ? between(marks[above]!, mark) : 0;
  const b = below >= 0 ? between(mark, marks[below]!) : 0;
  const c = above >= 0 && below >= 0 ? between(marks[above]!, marks[below]!) : 0;
  return { height: Math.max(0, height + f * (a + b - c)), mark: PASS_MARK };
}

/// What a placement may skip: rows from `kept` up to `from` are the last placement's except `changed` (indices whose height may differ). Rows from `from` on are placed again.
export type PlacedReuse = {
  layout: PlacedLayout;
  kept: number;
  from?: number;
  changed?: readonly number[];
};

/**
 * `placeRows` through the gap-aware index (placedHeightIndex.ts): same results for every input, up to float rounding. A reused placement keeps its index; only `changed` rows and rows from `from` on are read, each O(log rows), so a token or drawn height costs O(log rows + rows placed again).
 * With no reusable `previous` (other scale or origin, no index) every row is read once.
 */
export function placeRowsIndexed(
  estimate: ConversationLayout,
  heightAt: (index: number) => number | undefined,
  previous?: PlacedReuse,
  /// Where the first row starts (ConversationLayout.origin); kept rows keep places only at it.
  origin = 0,
  /// Whether a row with a drawn height is collapsing (VirtualTranscript.tsx: holds `[data-row-collapsing]`): its gaps shrink with it (`collapsingHeight`).
  collapsingAt?: (index: number) => boolean,
): PlacedLayout {
  const count = estimate.heights.length;
  const scale = gridScale();
  const marks = estimate.marks;
  const gapFactor = transcriptGapScale();
  const gapScale = scale * gapFactor;
  const between = (before: number, next: number) => transcriptGap(before, next) * gapScale;
  const drawnAt = (index: number) => {
    // A drawn 0 is a row drawing nothing (App.tsx drawnHeightOf): no room.
    const known = heightAt(index);
    return known !== undefined && known >= 0 ? known : estimate.heights[index]!;
  };
  /// Collapsing rows by index, with their placed height and mark.
  const collapsing = new Map<number, { height: number; mark: number }>();
  const resolve = (index: number) => {
    const height = drawnAt(index);
    if (!marks || !collapsingAt || !(height > 0) || !collapsingAt(index)) return height;
    const placed = collapsingHeight(index, height, estimate, marks, drawnAt, between);
    collapsing.set(index, placed);
    return placed.height;
  };
  const markAt = (index: number) => collapsing.get(index)?.mark ?? marks?.[index];
  /// `marks` from `from` to `to`, with collapsing rows' marks included.
  const marksIn = (from: number, to: number) => {
    if (!marks) return undefined;
    let out: Uint8Array | undefined;
    for (const [at, placed] of collapsing)
      if (at >= from && at < to) (out ??= marks.slice(from, to))[at - from] = placed.mark;
    return out ?? marks.subarray(from, to);
  };
  const prior = previous?.layout.geometry;
  const reusable =
    previous &&
    prior &&
    "index" in prior &&
    (previous.layout.scale ?? 1) === scale &&
    (previous.layout.gapScale ?? 1) === gapFactor &&
    (previous.layout.origin ?? 0) === origin &&
    Boolean(previous.layout.marks) === Boolean(marks)
      ? (prior as IndexedLayoutGeometry).index
      : undefined;
  const kept = reusable ? Math.max(0, Math.min(previous!.kept, reusable.count, count)) : 0;
  let index: PlacedHeightIndex;
  if (!reusable || kept === 0) {
    const heights = new Float64Array(count);
    for (let at = 0; at < count; at += 1) heights[at] = resolve(at);
    index = PlacedHeightIndex.fromRows(heights, marksIn(0, count), marks ? undefined : estimate.gaps, {
      between: marks ? between : undefined,
    });
  } else {
    index = reusable;
    const from = Math.max(kept, Math.min(previous!.from ?? kept, reusable.count, count));
    for (const at of previous!.changed ?? [])
      if (at >= kept && at < from) {
        const height = resolve(at);
        index = index.update(at, height, markAt(at), marks ? undefined : estimate.gaps?.[at]);
      }
    const tail = new Float64Array(count - from);
    for (let at = from; at < count; at += 1) tail[at - from] = resolve(at);
    index = index.splice(from, tail, marksIn(from, count), marks ? undefined : estimate.gaps?.subarray(from, count));
  }
  const geometry = geometryFromIndex(index, origin);
  // A turn footer drawing nothing after the last drawn row (transcriptGrid.ts footerAfter): read only trailing non-drawing rows.
  let footer = false;
  if (marks)
    for (let at = count - 1; at >= 0 && index.heightAt(at) === 0; at -= 1)
      if (index.markAt(at) === MARK_FOOTER) {
        footer = true;
        break;
      }
  const { last, beforeLast } = index.lastMarks;
  return {
    geometry,
    totalHeight: geometry.totalHeight,
    gaps: estimate.gaps,
    marks,
    tailGap: marks ? tailGap(last, beforeLast, footer) * scale : estimate.tailGap,
    restBand: marks ? restBand(footer) * scale : estimate.restBand,
    scale,
    ...(gapFactor !== 1 ? { gapScale: gapFactor } : {}),
    ...(origin ? { origin } : {}),
  };
}

export function visibleLayoutRange(
  layoutModel: TranscriptLayout,
  scrollTop: number,
  viewportHeight: number,
  overscan = 4,
) {
  const geometry = layoutGeometry(layoutModel);
  if (geometry.count === 0) return { first: 0, last: 0 };
  const first = Math.max(0, geometry.upperBoundTop(Math.max(0, scrollTop)) - 1 - overscan);
  const last = Math.min(geometry.count, geometry.upperBoundTop(scrollTop + viewportHeight) + overscan);
  return { first, last };
}

export type RowRange = { first: number; last: number };

/// Sorted, non-overlapping ranges covering all of `ranges`.
export function mergeRowRanges(ranges: RowRange[]): RowRange[] {
  const merged: RowRange[] = [];
  for (const range of [...ranges].filter((each) => each.last > each.first).sort((a, b) => a.first - b.first)) {
    const previous = merged.at(-1);
    if (previous && range.first <= previous.last) previous.last = Math.max(previous.last, range.last);
    else merged.push({ ...range });
  }
  return merged;
}

/// Share of a scroll's last jump by which the next may differ and still be covered by the views `scrollLeadRanges` builds ahead (frame jitter of a paced fling).
export const PREDICTED_JITTER = 0.05;

/// Rows a transcript at `scrollTop` mounts while moving `delta` per scroll: the view plus `steps` scrolls ahead, capped at `maxLead`. Past the cap it also mounts each view the next `steps` frames reach, with a margin for uneven frames; rows between are never shown, so not built (cx-j33s4). A jump (over a view a frame: fling, scrollbar drag) mounts its view alone.
/// A moving scroll within the cap also keeps `trail` px behind the view mounted: dropping just-passed rows made a quick reversal show bare background for a frame (Leo, 2026-11-08: "hard cutoffs where there's no text at all"). A fling past the cap skips it: rows behind a jump were never mounted, and building them costs a frame.
export function scrollLeadRanges(
  layoutModel: TranscriptLayout,
  scrollTop: number,
  delta: number,
  viewportHeight: number,
  steps: number,
  maxLead: number,
  trail = 0,
): RowRange[] {
  const lead = Math.min(Math.abs(delta) * steps, maxLead);
  // A scroll moving over a view a frame never shows the rows between views: a jump, however far the cap reaches. Flings of 1,500 to 3,000 px a frame built up to 4 views of lead, about 3x the rows any frame drew, and the next layout read paid their restyle (Leo, 2026-11-16: "as in i scroll up and it loads the stuff").
  const jumping = Math.abs(delta) > Math.min(maxLead, viewportHeight);
  if (!jumping && Math.abs(delta) * steps <= maxLead) {
    const behind = delta === 0 ? 0 : trail;
    const top = delta < 0 ? scrollTop - lead : scrollTop - behind;
    return [visibleLayoutRange(layoutModel, top, viewportHeight + lead + behind)];
  }
  // A jump lands past the rows between views, so each frame mounts only its view: a fling of tens of viewports a frame (god session) built 5 viewports a frame that none showed. A view it lands short of (drag stops) is mounted by the commit that draws it.
  const contiguous = jumping ? 0 : lead;
  // A jump's frame view is left by the next frame: one row of overscan, not a margin.
  const overscan = jumping ? 1 : undefined;
  const ranges = [
    visibleLayoutRange(
      layoutModel,
      delta < 0 ? scrollTop - contiguous : scrollTop,
      viewportHeight + contiguous,
      overscan,
    ),
  ];
  // A jump builds no view ahead. The next view plus a viewport of margin either side was three views built and measured in a commit showing one; the fling builds its own view in its own commit anyway. In one harness at 3,000 rows, dropping it cut fling React p95 from 57 to 24 ms (Chromium) and 30 to 22 ms (WebKit, 7 pairs), no blank frame either way (2026-11-24).
  if (jumping) return ranges;
  const margin = Math.min(Math.abs(delta) / 4, viewportHeight / 2);
  // Build next views only while the margin holds a frame's unevenness (a few percent of its jump): past that, the next frame lands outside the window as often as in it, and builds its view in its own commit anyway.
  if (margin < Math.abs(delta) * PREDICTED_JITTER) return ranges;
  for (let step = 1; step <= steps; step += 1)
    ranges.push(
      visibleLayoutRange(layoutModel, scrollTop + delta * step - margin, viewportHeight + 2 * margin, overscan),
    );
  return mergeRowRanges(ranges);
}

/// Pane's fallback accessible name and problem-only header status. A retrying handshake (`connecting:`) says nothing here: retries are quiet, and a lasting failure is the line above the composer (HostError.tsx HostUnavailableLine), never a header Reconnecting (Leo, 2026-10-29: "Stop showing nonsense on load"). `hostRecovering`: the pane is re-asking the host after its daemon went away, so a dropped socket is quiet too.
export function paneHeader(
  snapshot: AcpmuxSnapshot,
  t: Translate = translate,
  { hostRecovering = false }: { hostRecovering?: boolean } = {},
): { title: string; status: string; detail?: string } {
  const harness = snapshot.summary?.harness;
  const title = harness
    ? chatAgentName(
        { harness, model: snapshot.summary?.model },
        snapshot.catalog?.find((entry) => entry.id === harness)?.name,
      )
    : t("header.agentChat");
  // Initial connecting, retrying and normal turn events are quiet.
  const connection = snapshot.connection;
  const failed = /^(error|failed)(:|$)/i.test(connection) || connection === "fork failed";
  const status =
    connection === "disconnected" && !hostRecovering ? t("header.disconnected") : failed ? t("header.failed") : "";
  if (!status) return { title, status };
  const reason = connection.includes(":") ? connection.slice(connection.indexOf(":") + 1).trim() : undefined;
  let rowError: string | undefined;
  if (failed && !reason) {
    for (let index = snapshot.rows.length - 1; index >= 0; index--) {
      rowError = snapshot.rows[index]?.error;
      if (rowError) break;
    }
  }
  return { title, status, detail: reason || rowError || status };
}
