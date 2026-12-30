// Initial geometry of PermissionCard and QuestionCard, before TanStack Virtual's ResizeObserver reports.
// Keep the frame on the shared grid; interactive expansion is measured natively by the transcript.
import typeScale from "../../../../../schemas/type-scale/type-scale.json";
import { chatDensityTextScale, drawnFontSize, chatDisplay, chatMetrics } from "../chatDisplay";
import { chatUiFontVariables, chatUiMeasureStack, chatUiTracking } from "../chatUiFont";
import type { AcpmuxPermission } from "../model";
import { currentLanguage, translate } from "../i18n";
import { plainText } from "../question/inlineText";
import { consentChoice, hasPreviews, itemAnswerText, type AgentQuestion } from "../question/model";
import { HTML_PREVIEW_MIN_HEIGHT } from "../question/htmlPreviewModel";
import { questionPreviewLayout } from "../question/previewLayout.experiment";
import { previewText, shownPreview } from "../question/questionCardModel";
import { experimentArm } from "../../../experiments/experiment";
import type { NextStepAsk } from "../conversation/nextStepAsk";
import { gridLength } from "../transcriptGrid";
import {
  optionButtonLabel,
  permissionAnswers,
  permissionCommand,
  permissionDetail,
  permissionOptionKind,
} from "./prompt";

const step = (name: string) => typeScale.steps.find((entry) => entry.name === name)!;
const STEP_BY_SIZE = new Map<number, string>();
for (let i = 0; i < typeScale.steps.length; i += 1) {
  const entry = typeScale.steps[i]!;
  if (!STEP_BY_SIZE.has(entry.size)) STEP_BY_SIZE.set(entry.size, entry.name);
}
const body = step("body");
const detail = step("detail");
const caption = step("caption");
const padding = gridLength("cards-padding");

/// The face the card is drawn in, `--font-ui`: the chat's Interface Font (chatUiFont.ts) as the
/// canvas can measure it, the macOS system stack by default. A canvas can't read CSS variables.
export function cardFont(): string {
  const display = chatDisplay();
  return chatUiMeasureStack(display.uiFont, display.uiFamily);
}

/// The letter-spacing the card's text at `size` px is drawn with, in px: its type-scale step's
/// `--text-STEP--letter-spacing`, which the Interface Font sets (System UI, tight and cmux Inter
/// track; the stacks they share with System UI and Inter don't tell them apart). `step` names the
/// token when it isn't the size's own: the buttons draw body-size labels with detail's tracking.
export function cardLetterSpacing(size: number, step?: string): number {
  const name = step ?? STEP_BY_SIZE.get(size);
  const display = chatDisplay();
  // A font pack's family draws at its designed spacing (chatUiFontVariables).
  return name && !display.uiFamily ? chatUiTracking(display.uiFont, name) * size : 0;
}

// Pure-math line height estimate without OffscreenCanvas; real DOM height is measured by ResizeObserver.
function textHeight(
  text: string,
  width: number,
  size: number,
  line: number,
  mono = false,
  _weight = 400,
  typography?: { font: string; letterSpacing: number; preserveWhitespace: boolean },
): number {
  const room = Math.max(1, width);
  if (!mono && !typography?.preserveWhitespace) text = text.replace(WS_RUN_RE, " ");
  const charW = Math.max(4, size * (mono ? 0.6 : 0.54) + (typography?.letterSpacing ?? 0));
  const columns = Math.max(1, Math.floor(room / charW));
  let lines = 0;
  let start = 0;
  while (true) {
    const nl = text.indexOf("\n", start);
    const len = nl === -1 ? text.length - start : nl - start;
    lines += Math.max(1, Math.ceil(len / columns));
    if (nl === -1) break;
    start = nl + 1;
  }
  return lines * line;
}

function textWidth(text: string, size: number, weight = 400, step?: string): number {
  const tracking = cardLetterSpacing(size, step);
  const weightFactor = weight >= 600 ? 0.58 : 0.54;
  return text.length * (size * weightFactor + tracking);
}

function wrappedRows(widths: number[], room: number, gap: number): number {
  let rows = widths.length ? 1 : 0;
  let used = 0;
  for (const width of widths) {
    if (used && used + gap + width > room) {
      rows++;
      used = 0;
    }
    used += (used ? gap : 0) + width;
  }
  return rows;
}

const FIRST_OPTION_INDEX = [0];
const FLEX_SPLIT = [220, 2, 280, 3] as const;
const FLEX_EVEN = [260, 1, 280, 1] as const;
const estimates = new WeakMap<AcpmuxPermission, { key: string; height: number }>();

export function permissionCardHeight(permission: AcpmuxPermission | undefined, width: number, scale = 1): number {
  if (!permission) return 2 * padding * scale + body.lineHeight * scale;
  // Immutable permission snapshots retain their estimate while unrelated reply tokens stream.
  // Keep only the current width per ask; old asks are released with their snapshot.
  // The font's stack and its name: two fonts that share a stack track differently.
  const display = chatDisplay();
  const key = `${width}/${scale}/${currentLanguage()}/${chatUiMeasureStack(display.uiFont, display.uiFamily)}/${display.uiFont}/${display.font}/${drawnFontSize(display)}/${display.lineHeight}`;
  const cached = estimates.get(permission);
  if (cached?.key === key) return cached.height;
  const height = estimatePermission(permission, width, scale);
  estimates.set(permission, { key, height });
  return height;
}

// PermissionCard's frame (a Surface role="ask", ui/surface, Unified C2's padding in styles.css): 12px
// over and under, 14px at the sides, the header row, the body, the command's and the edits' wells and the
// answers as siblings 8px apart; the body's lines 4px apart; the answers rows of 28px buttons, 8px apart.
const EDGE = 12;
const SIDE = 14;
const GAP = 8;
/// The wells' heights (permissions/AskCard.tsx, styles.css `.acpmux-ask-well-scroll`): a command at most
/// 136px, its lines 18px in 8px by 10px of padding; a diff at most 204px.
const CODE_WELL = 136;
const DIFF_WELL = 204;
/// The space between a question card's option rows and a next-step card's answers (questionCard.css
/// .acpmux-question-rows, NextStepCard.css .acpmux-next-step__answers).
const ROW_GAP = 4;
const CONTROL_ROW = 28;
/// The width of the chevron segment a plan's Approve plan is joined to (styles.css `.acpmux-plan-build-chevron`).
const PLAN_BUILD_CHEVRON = 26;

function estimatePermission(permission: AcpmuxPermission, width: number, scale: number): number {
  // The prompt bubble's padding in the card's unscaled units: drawn at the density text scale (conversation.css).
  if (permission.question)
    return questionHeight(permission.question, width / scale, chatDensityTextScale() / scale) * scale;
  const room = Math.max(1, width / scale - 2 * SIDE);
  const external = permission.externalAccess;
  const plan = permission.plan;
  let height = 2 * EDGE + body.lineHeight;
  const description = external ? translate("permission.external.detail") : permissionDetail(permission);
  // The body slot is drawn only with a line or a plan in it; its lines are 4px apart.
  let bodyLines = 0;
  let bodySum = 0;
  if (description) {
    bodySum += textHeight(description, room, body.size, body.lineHeight);
    bodyLines += 1;
  }
  // The plan's Markdown, inset 8 by 12 and scrolled past 320px.
  if (plan) {
    bodySum += Math.min(320, 16 + textHeight(plan, room - 24, detail.size, detail.size * 1.5));
    bodyLines += 1;
  }
  if (bodyLines > 0) height += GAP + bodySum + 4 * (bodyLines - 1);
  const { allowOnce, allowAlways, deny, others } = permissionAnswers(permission.options);
  const command = permissionCommand(permission);
  if (command) {
    const full = textHeight(command, room - 20, detail.size, detail.size * 1.5, true);
    height += GAP + Math.min(CODE_WELL, 16 + full);
  }
  // A proposed edit's well: most diffs fill it; ResizeObserver reports a short one.
  if (permission.diffs?.length) height += GAP + DIFF_WELL;
  const taken = new Set<string>();
  const widths: number[] = [];
  // Buttons are 12px either side of their label, which tracks as the detail step (styles.css); a
  // plan's Approve plan carries its build menu's chevron segment (PermissionCard `PlanBuildSplit`).
  const button = (label: string, weight = 400) => textWidth(label, body.size, weight, "detail");
  const addStandard = (label: string, primary: boolean) => {
    taken.add(label);
    widths.push(button(label, primary ? 600 : 400) + 24 + (plan && primary ? PLAN_BUILD_CHEVRON : 0));
  };
  if (allowOnce) addStandard(translate(plan ? "permission.plan.approve" : "permission.allow"), true);
  if (allowAlways) {
    addStandard(
      translate(permissionOptionKind(allowAlways) === "allow_chat" ? "permission.allowChat" : "permission.alwaysAllow"),
      false,
    );
  }
  if (deny) {
    addStandard(
      translate(plan ? "permission.plan.keepPlanning" : external ? "permission.external.skip" : "permission.deny"),
      false,
    );
  }
  if (external) addStandard(translate("permission.external.openSettings"), false);
  for (const option of others) {
    const label = optionButtonLabel(option, translate, taken);
    taken.add(label);
    // Custom action labels are ellipsized at 14ch; transcript cards omit keyboard shortcuts.
    widths.push(Math.min(button(label), 14 * button("0")) + 24);
  }
  const rows = wrappedRows(widths, room, GAP);
  height += GAP + rows * CONTROL_ROW + Math.max(0, rows - 1) * GAP;
  return height * scale;
}

function questionHeight(question: AgentQuestion, width: number, bubbleScale = 1): number {
  const room = Math.max(1, width - 2 * padding - 1);
  const text = (value: string, available = room, line = body.lineHeight, size = body.size, weight = 400) =>
    textHeight(plainText(value), available, size, line, false, weight);
  if (question.state.kind === "cancelled") {
    let sum = 0;
    for (let i = 0; i < question.items.length; i += 1) sum += text(question.items[i]!.prompt) + 2;
    return 16 + 1 + sum + body.lineHeight;
  }
  if (question.state.kind === "answered") {
    const answer = question.state.answer;
    const by = answer.respondent;
    const display = chatDisplay();
    const fontSize = drawnFontSize(display);
    const metrics = chatMetrics(display);
    const tracking = chatUiFontVariables(display.uiFont, display.uiFamily)["--cv-tracking"];
    let letterSpacing = tracking ? Number.parseFloat(tracking) : 0;
    if (tracking?.endsWith("em")) letterSpacing *= fontSize;
    // The bubble's 16 px sides and 10 px block padding (conversation.css .cv-user__bubble).
    const bubbleRoom = Math.max(1, width * 0.7 - 32 * bubbleScale);
    const bubbleTypography = { font: metrics.measureFont, letterSpacing, preserveWhitespace: true };
    let sum = -8;
    for (let i = 0; i < question.items.length; i += 1) {
      const q = question.items[i]!;
      sum +=
        textHeight(plainText(q.prompt), bubbleRoom, fontSize, metrics.lineHeight, false, 400, bubbleTypography) +
        2 +
        textHeight(
          plainText(itemAnswerText(q, answer)),
          bubbleRoom,
          fontSize,
          metrics.lineHeight,
          false,
          400,
          bubbleTypography,
        ) +
        8;
    }
    return 20 * bubbleScale + sum + (by && (by.displayName || by.device || by.isRemote) ? 8 + detail.lineHeight : 0);
  }
  const item = question.items[0];
  if (!item) return 24;
  // Every pending ask is one card on an 8 px inset (question/questionCard.css): the card's padding,
  // the "Needs your input" line, the question as a 14/20 title, 36 px rows, then a 36 px last row.
  const contentSize = drawnFontSize(chatDisplay());
  const titleLine = contentSize * (20 / 14);
  const inner = Math.max(1, width - 32);
  const consent = consentChoice(question);
  if (consent) {
    // No header line: the title, its scope line, and Deny and Allow (28 px buttons).
    let height = 16 + 8 + text(item.prompt, inner, titleLine, contentSize) + 8;
    const scope = item.options[consent.accept]?.detail;
    if (scope) height += 2 + text(scope, inner, body.lineHeight, body.size);
    return height + 28;
  }
  // An ask of several questions is as tall on every page (QuestionCard `RowsSizer`): its title takes
  // the tallest question's lines and its body the tallest question's rows and preview.
  let title = -Infinity;
  let hasAnyOptions = false;
  let anyAllowsOther = false;
  for (let i = 0; i < question.items.length; i += 1) {
    const each = question.items[i]!;
    const h = text(each.prompt, inner, titleLine, contentSize);
    if (h > title) title = h;
    if (each.options.length > 0) hasAnyOptions = true;
    if (each.allowsOther) anyAllowsOther = true;
  }
  let height = 16 + 28 + 2 + title + 8;
  // The rows and the preview share the body, inside the card's 8 px padding (questionCard.css). The
  // preview a page opens with is its first row's, else the first one (QuestionCard `shownPreview`).
  const box = width - 16;
  const bodyHeight = (each: (typeof question.items)[number]) => {
    const preview = hasPreviews(each) ? shownPreview(each.options, FIRST_OPTION_INDEX) : undefined;
    const layout = preview ? experimentArm(questionPreviewLayout) : undefined;
    // Split and even put the preview beside the rows, by their flex basis and grow (styles.css), 8 px
    // apart, until the body is too narrow for both bases and the preview wraps under the rows.
    const flex = layout === "split" ? FLEX_SPLIT : layout === "even" ? FLEX_EVEN : undefined;
    const beside = flex !== undefined && box >= flex[0] + 8 + flex[2];
    const rowsWidth = beside ? flex[0] + ((box - flex[0] - 8 - flex[2]) * flex[1]) / (flex[1] + flex[3]) : box;
    // A row's label: the row's 8 px padding each side, the 20 px mark and its 10 px gap. Rows sit
    // 4 px apart (questionCard.css .acpmux-question-rows).
    const rowRoom = Math.max(1, rowsWidth - 46);
    let rows = 0;
    for (let index = 0; index < each.options.length; index += 1) {
      const option = each.options[index]!;
      rows +=
        (index ? ROW_GAP : 0) +
        Math.max(
          36,
          16 +
            text(option.label, rowRoom, body.lineHeight, body.size) +
            (option.detail ? text(option.detail, rowRoom, detail.lineHeight, detail.size) : 0),
        );
    }
    if (preview) {
      // Inline opens under its row, a row gap below it, past the mark; beside, the taller column sets the
      // height; under the rows, 8 px below them, the body's width.
      if (layout === "inline") rows += ROW_GAP + previewHeight(preview, rowsWidth - 38);
      else if (beside) rows = Math.max(rows, previewHeight(preview, box - rowsWidth - 8));
      else rows += 8 + previewHeight(preview, box);
    }
    return rows;
  };
  let maxBody = -Infinity;
  for (let i = 0; i < question.items.length; i += 1) {
    const h = bodyHeight(question.items[i]!);
    if (h > maxBody) maxBody = h;
  }
  height += maxBody;
  // The last row (8 px gap with its hairline, unless no question has options); a narrow card wraps
  // Skip and Send under the typed answer, on every page when any question takes one.
  height += (hasAnyOptions ? 8 : 0) + 36 + (anyAllowsOther && inner < 320 ? 28 : 0);
  return height;
}

type QuestionOption = AgentQuestion["items"][number]["options"][number];

// An option's preview box (QuestionCard `OptionPreview`, questionCard.css): 8 px above, 12 px beside
// and below, its label 2 px down, then 8 px to the picture: a monospace block that keeps its lines
// (it scrolls sideways, never wraps), or an HTML frame at its least height until it reports one.
function previewHeight(option: QuestionOption, width: number): number {
  const label = translate("question.preview", { option: plainText(option.label) });
  const picture =
    option.preview?.format === "html"
      ? HTML_PREVIEW_MIN_HEIGHT
      : countLines(previewText(option.preview?.text ?? "")) * detail.size * 1.45;
  return 8 + 2 + textHeight(label, width - 24, caption.size, caption.lineHeight) + 8 + picture + 12;
}

/// A tagged ask's card (conversation/NextStepCard.tsx, NextStepCard.css), the same in every pane: a
/// pane that cannot send draws the same rows read only and its reason in the typed answer's row.
/// Waiting: the 8 px inset, the 28 px "Needs your input" line, a wrap-up's recap (2 px over it, 8 under),
/// the question as a 14/20 title (8 lines at most) and its muted line (4 at most) in 8 px of side
/// padding, Show more under them when either is cut, then each answer's row, 4 px apart: 36 px, or its
/// label's lines when it wraps beside the number and the arrow; then the last row's 36 px under its 8 px
/// gap. Answered or superseded: 12 px over and under, the recap and 8 + 8 px under it, the question
/// and, 2 px under it, the answer, in 16 px of side padding. A recap alone: its box, 12 px over and
/// under, 16 px and the hairline at the sides.
export function nextStepCardHeight(
  ask: NextStepAsk,
  width: number,
  settled?: { answer?: string; superseded?: boolean },
  /// The chat's text scale, which the transcript's body and caption steps follow
  /// (conversation.css `.acpmux-scroll` `--cv-text-scale`). The card's spacing tokens are fixed px in
  /// the pane (desktop.css), at every Interface Size and density.
  textScale = chatDensityTextScale(),
): number {
  const bodySize = body.size * textScale;
  const bodyLine = body.lineHeight * textScale;
  const room = Math.max(1, width - 32);
  const prose = (value: string, available = room) => textHeight(plainText(value), available, bodySize, bodyLine);
  if (!ask.question) return 0;
  if (settled && (settled.answer !== undefined || settled.superseded)) {
    let made: NextStepAsk["options"][number]["key"];
    for (let i = 0; i < ask.options.length; i += 1) {
      const option = ask.options[i]!;
      if (option.key && option.label === settled.answer) {
        made = option.key;
        break;
      }
    }
    return (
      24 + prose(ask.question) + (settled.answer !== undefined ? 2 + prose(made ? translate(made) : settled.answer) : 0)
    );
  }
  const contentSize = drawnFontSize(chatDisplay());
  const titleLine = contentSize * (20 / 14);
  const question = textHeight(plainText(ask.question), room, contentSize, titleLine);
  const detailLines = ask.detail ? prose(ask.detail) : 0;
  let height = 16 + 28;
  height += 2 + Math.min(8 * titleLine, question) + (ask.detail ? 2 + Math.min(4 * bodyLine, detailLines) : 0) + 8;
  // Show more: its caption line, 4 px tucked under the text and 8 px over the answers.
  if (question > 8 * titleLine + 0.5 || detailLines > 4 * bodyLine + 0.5)
    height += -4 + 8 + caption.lineHeight * textScale;
  // A row's label: the row's 8 px padding each side, the 20 px number, the 12 px arrow, 10 px apart
  // (a read-only row keeps the arrow's room, hidden, so its label wraps where a live row's does).
  const labelRoom = Math.max(1, width - (16 + 16 + 20 + 12 + 2 * 10));
  for (let index = 0; index < ask.options.length; index += 1) {
    const option = ask.options[index]!;
    const label = option.key ? translate(option.key) : plainText(option.label);
    height += (index ? ROW_GAP : 0) + Math.max(36, 16 + textHeight(label, labelRoom, bodySize, bodyLine));
  }
  return height + (ask.options.length ? 8 + 36 : 0);
}

const WS_RUN_RE = /\s+/g;

function countLines(text: string): number {
  let count = 1;
  let pos = 0;
  while (true) {
    const nl = text.indexOf("\n", pos);
    if (nl === -1) return count;
    count += 1;
    pos = nl + 1;
  }
}
