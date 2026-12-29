// A question an agent asks in its own words at the end of a turn, tagged the way Leo's sessions tag
// the asks only a person can answer (`[taste]`, `[outward]`, `[irreversible]`, `[physical]`,
// `[for you]`), read out of the turn's final answer so the transcript can draw it as a card with
// its answers as buttons (NextStepCard.tsx). Leo, 2026-11-03, on Claude desktop's next-step box:
// "sometimes i guess there's a bunch of ad-hoc [outward] or [for you] type things that the
// coordinator or other sessions do and i feel like for multiple choice things like that we can just
// render something pretty and usable". He also worried it "might be more tiresome than otherwise",
// so the reading is strict: a card only where the agent really asked one tagged question with
// answers to click, and never for ordinary prose.

import type { CustomizeRun } from "./customizeRun";
import { quoteMarkdown } from "./selectionReplyModel";

/// One answer button: what it sends as the person's reply, and the pane's own words for it when the
/// card made the answer up (Yes and Not now for a yes-or-no question), which it draws instead.
/// An answer the agent's wrap-up gave as `{label, run}` carries its `run`: a click runs
/// `cmux customize` (customizeRun.ts) instead of sending the label.
export type NextStepOption = {
  label: string;
  key?: "recap.yes" | "recap.notNow";
  run?: CustomizeRun;
  /// The target the button shares instead of answering (Share, after Try it on: customizeRun.ts `shareTarget`).
  share?: string;
};

export type NextStepAsk = {
  /// The tag the line carried, lowercased ("outward"), or `wrap_up` for the agent's own wrap-up
  /// call (wrapUp.ts).
  tag: string;
  /// A wrap-up question's own leading bracket word, lowercased ("trust" from "[trust] Trust ~/fun?"),
  /// which the card draws as a quiet chip before the question instead of as raw text (wrapUp.ts).
  /// A tagged ask's tag is `tag` itself.
  label?: string;
  /// The question, through its last question mark, without the tag or a "For Leo:" lead. Empty
  /// for a wrap-up with nothing to decide, which draws nothing (NextStepCard.tsx).
  question: string;
  /// What the line said after the question ("My pick: yes."), muted under it; absent when nothing.
  detail?: string;
  /// Two to four answers; the first is the primary (⌘↩). A wrap-up's may hold one, or none with
  /// no question.
  options: NextStepOption[];
  /// The answer's text without the ask's lines (the tagged line and its option list), which the
  /// card draws instead. Blank lines the removal leaves at the end are trimmed.
  rest: string;
};

const TAGS = ["taste", "outward", "irreversible", "physical", "check-in", "for you"];
// A line that starts with the tag, after an optional list marker or bold: `- **[outward]** ...`.
const HAS_TAG = new RegExp(String.raw`\[(?:${TAGS.join("|")})\]`, "i");
const TAGGED = new RegExp(
  String.raw`^\s{0,3}(?:[-*+]\s+|\d{1,2}[.)]\s+)?(?:\*\*|__)?\[(${TAGS.join("|")})\](?:\*\*|__)?:?\s+(.+?)\s*$`,
  "i",
);
// "For Leo:", "For you:", "Leo:" before the question.
const LEAD = /^(?:(?:\*\*)?for\s+(?:leo|you)(?:\*\*)?\s*:\s*|leo\s*:\s*)/i;
const LIST_ITEM = /^\s{0,3}(?:[-*+]|\d{1,2}[.)])\s+(.+?)\s*$/;
const FENCE = /^\s{0,3}(```|~~~)/;
// A yes-or-no question opens with an auxiliary or modal verb ("Should I remove ...?").
const YES_NO =
  /^(?:should|shall|may|can|could|do|does|did|is|are|was|were|will|would|want|ok|okay|go ahead|proceed|merge|land|approve)\b/i;

/// The longest answer a button takes; a longer list item is prose, not an answer.
const MAX_LABEL = 80;
const MAX_OPTIONS = 4;

const BOLD_WRAP_RE = /^(?:\*\*|__)(.+)(?:\*\*|__)$/;
const CODE_WRAP_RE = /^`(.+)`$/;
const QUOTE_START_RE = /^\s{0,3}>/;
const INLINE_CODE_RE = /`[^`]*`/g;
const QUESTION_MARK_RE = /\?/g;
const TRAILING_WS_RE = /\s+$/;
const QUOTE_STRIP_RE = /^\s{0,3}> ?/;

const plainLabel = (text: string) => text.replace(BOLD_WRAP_RE, "$1").replace(CODE_WRAP_RE, "$1").trim();

/// The tagged ask at the end of `text`, or undefined when there is none or it is not clear enough
/// to draw: exactly one tagged line that asks a question (a question mark outside code), not in a
/// code block or a quote, followed by a list of two to four short answers, or with no list when it
/// is a yes-or-no question (then Yes and Not now). Several tagged questions in one answer draw none: the
/// buttons could not say which one they answer.
export function nextStepAsk(text: string | undefined): NextStepAsk | undefined {
  if (!text || !text.includes("[") || !text.includes("?") || !HAS_TAG.test(text)) return undefined;
  const lines = text.split("\n");
  const hasFences = text.includes("```") || text.includes("~~~");
  let fenced = false;
  const found: { at: number; tag: string; body: string }[] = [];
  for (let at = 0; at < lines.length; at += 1) {
    const line = lines[at]!;
    if (hasFences && (line.includes("```") || line.includes("~~~")) && FENCE.test(line)) {
      fenced = !fenced;
      continue;
    }
    if (fenced || !line.includes("?") || !line.includes("[") || QUOTE_START_RE.test(line)) continue;
    const match = TAGGED.exec(line);
    if (!match) continue;
    const rawBody = match[2]!;
    const body = rawBody.includes("`")
      ? rawBody.replace(INLINE_CODE_RE, (code) => code.replace(QUESTION_MARK_RE, "\u0000"))
      : rawBody;
    if (!body.includes("?")) continue;
    found.push({ at, tag: match[1]!.toLowerCase(), body: rawBody });
  }
  if (found.length !== 1) return undefined;
  const { at, tag, body } = found[0]!;
  const lead = body.replace(LEAD, "");
  // The question runs through its last question mark outside inline code.
  let end = -1;
  let inCode = false;
  for (let index = 0; index < lead.length; index += 1) {
    if (lead[index] === "`") inCode = !inCode;
    else if (lead[index] === "?" && !inCode) end = index;
  }
  if (end < 0) return undefined;
  const asked = lead.slice(0, end + 1).trim();
  // "For Leo: which ...?" reads as a sentence once its lead goes.
  const question = asked.charAt(0).toUpperCase() + asked.slice(1);
  const detail = lead.slice(end + 1).trim() || undefined;
  // The answers: a list right under the line, a blank line between allowed.
  let next = at + 1;
  if (next < lines.length && lines[next]!.trim() === "" && LIST_ITEM.test(lines[next + 1] ?? "")) next += 1;
  const items: string[] = [];
  let stop = next;
  while (stop < lines.length) {
    const item = LIST_ITEM.exec(lines[stop]!);
    if (!item) break;
    items.push(plainLabel(item[1]!));
    stop += 1;
  }
  let options: NextStepOption[];
  let last = at;
  if (items.length) {
    if (items.length < 2 || items.length > MAX_OPTIONS) return undefined;
    options = [];
    for (let i = 0; i < items.length; i += 1) {
      const label = items[i]!;
      if (!label || label.length > MAX_LABEL) return undefined;
      options.push({ label });
    }
    last = stop - 1;
  } else if (YES_NO.test(asked)) {
    // Claude desktop's pair (Leo's reference): Yes, and Not now. The reply goes to the agent in
    // English; the buttons draw the pane's words (recap.yes, recap.notNow).
    options = [
      { label: "Yes", key: "recap.yes" }, // l10n-allow: a prompt to the agent, not UI
      { label: "Not now", key: "recap.notNow" }, // l10n-allow: a prompt to the agent, not UI
    ];
  } else return undefined;
  // One blank line stays where the ask's lines were between two paragraphs.
  let afterStart = last + 1;
  if (at > 0 && lines[at - 1]!.trim() === "" && afterStart < lines.length && lines[afterStart]!.trim() === "") {
    afterStart += 1;
  }
  let joined = "";
  for (let i = 0; i < at; i += 1) joined = i === 0 ? lines[i]! : `${joined}\n${lines[i]!}`;
  for (let i = afterStart; i < lines.length; i += 1) {
    joined = i === afterStart && at === 0 ? lines[i]! : `${joined}\n${lines[i]!}`;
  }
  const rest = joined.replace(TRAILING_WS_RE, "");
  const ask: NextStepAsk = { tag, question, options, rest };
  if (detail) ask.detail = detail;
  return ask;
}

/// The decision id an answer carries at its end, as Leo's decision list writes its buttons
/// ("Approve the grant · d-7ba2b722d3", leo-workspace tools/tbd_leo.py `wrap_up`).
const DECISION_SUFFIX = /\s+·\s+(d-[0-9a-f]{6,})\s*$/i;
/// Every decision id a prompt names.
const DECISION_IDS = /\bd-[0-9a-f]{6,}\b/gi;

/// The decision an ask's answers name (`DECISION_SUFFIX`), lowercased; undefined when none does.
export function decisionOf(ask: NextStepAsk): string | undefined {
  for (const option of ask.options) {
    const id = DECISION_SUFFIX.exec(option.label)?.[1];
    if (id) return id.toLowerCase();
  }
  return undefined;
}

/// The decision ids `text` names, lowercased.
export function decisionIds(text: string): string[] {
  if (!text.includes("d-") && !text.includes("D-")) return [];
  const out: string[] = [];
  DECISION_IDS.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = DECISION_IDS.exec(text)) !== null) out.push(match[0].toLowerCase());
  return out;
}

/// A reply's words without the quote it opens with, whatever that quote is: a typed answer that
/// quotes another asking of the same question (the agent reworded it, or asked it again in a later
/// turn) is still an answer.
const QUOTE_PREFIX_RE = /^[^\S\n]{0,3}>/;

function unquoted(reply: string): string {
  if (!QUOTE_PREFIX_RE.test(reply)) return reply;
  let pos = 0;
  const len = reply.length;
  while (pos < len) {
    const nl = reply.indexOf("\n", pos);
    const lineEnd = nl < 0 ? len : nl;
    const line = reply.slice(pos, lineEnd);
    if (!QUOTE_PREFIX_RE.test(line)) return pos === 0 ? reply : reply.slice(pos).trim();
    if (nl < 0) return "";
    pos = nl + 1;
  }
  return "";
}

/// A reply's words for `question`: without its quote of the ask (`answerOf`), else without any
/// quote it opens with (`unquoted`).
function replyTo(question: string, reply: string): string {
  const said = answerOf(question, reply);
  return said === reply ? unquoted(reply) || reply : said;
}

/// The option a prompt picked (case and outer space aside, its quote of the ask or of another
/// asking, and the answer's decision id): what a click on the card sends, or the same words typed.
/// Undefined for any other prompt, which leaves the card answerable.
export function pickedAnswer(ask: NextStepAsk, reply: string): string | undefined {
  const said = replyTo(ask.question, reply).trim().toLowerCase();
  if (!said) return undefined;
  const bare = said.replace(DECISION_SUFFIX, "").trim();
  return ask.options.find((option) => {
    const label = option.label.toLowerCase();
    return label === said || label.replace(DECISION_SUFFIX, "").trim() === bare;
  })?.label;
}

/// The answer the person gave: the option their prompt chose, else that prompt's first line, so a
/// typed answer reads too.
export function chosenAnswer(ask: NextStepAsk, reply: string): string {
  const picked = pickedAnswer(ask, reply);
  if (picked) return picked;
  const trimmed = replyTo(ask.question, reply).trim();
  const nl = trimmed.indexOf("\n");
  const first = (nl === -1 ? trimmed : trimmed.slice(0, nl)).trim();
  return first.length > 120 ? `${first.slice(0, 119)}…` : first;
}

/// What a reply to an ask quotes: who asked and the question, as one line ("Claude Code: Should I
/// open a PR?"). Leo, 2026-11-08, on a bare "Not now" bubble: "wait this thing should've shown that
/// it was a reply to an ask from you". `asker` is the chat's agent; without one the question alone.
export function askQuote(question: string, asker?: string): string {
  const who = asker?.trim();
  return who ? `${who}: ${question}` : question;
}

/// The prompt an answer to an ask sends: the ask quoted as Quote in Reply quotes a selection
/// (selectionReplyModel.ts `quoteMarkdown`: `> ` lines, then a blank line), then the answer. The
/// bubble draws it as every quoted reply draws (a muted bar over the reply), the agent reads which
/// ask it answers, and every surface that shows the prompt shows the quote with it.
export function answerPrompt(question: string, answer: string, asker?: string): string {
  return question.trim() ? `${quoteMarkdown(askQuote(question, asker))}${answer}` : answer;
}

/// A prompt's reply without its quote of `question` (`answerPrompt`): the words the person gave,
/// whoever the quote names as asking. A prompt that quotes nothing, or something else, is itself.
export function answerOf(question: string, reply: string): string {
  if (!question || !QUOTE_PREFIX_RE.test(reply)) return reply;
  let pos = 0;
  const len = reply.length;
  let quoted = "";
  let quoteLines = 0;
  let bodyStart = len;
  while (pos < len) {
    const nl = reply.indexOf("\n", pos);
    const lineEnd = nl < 0 ? len : nl;
    const line = reply.slice(pos, lineEnd);
    if (!QUOTE_PREFIX_RE.test(line)) {
      bodyStart = pos;
      break;
    }
    const stripped = line.replace(QUOTE_STRIP_RE, "");
    quoted = quoteLines === 0 ? stripped : `${quoted}\n${stripped}`;
    quoteLines += 1;
    if (nl < 0) break;
    pos = nl + 1;
  }
  if (quoteLines === 0) return reply;
  quoted = quoted.trim();
  const asked = question.trim();
  if (quoted !== asked && !quoted.endsWith(`: ${asked}`)) return reply;
  return bodyStart >= len ? "" : reply.slice(bodyStart).trim();
}

/// What a one-line preview of a prompt shows when the prompt answers an ask (`answerPrompt`: the
/// ask quoted, "> Claude Code: <question>", then the answer): the answer, and the question it
/// answers for a muted second line where the preview has room. Leo, 2026-11-19, on a queued row that
/// read "> Claude Code: [trust] Let our pool's results count for …" ("odd looking"): a preview
/// never draws the raw quote, and never the question in the answer's place. Undefined for a prompt
/// that does not open with a quote, or quotes with no answer under it: that previews as itself.
/// The full bubble keeps the whole text (it renders the quote as a blockquote, PromptText.tsx).
export function answerPreview(text: string): { answer: string; question: string } | undefined {
  if (!QUOTE_PREFIX_RE.test(text)) return undefined;
  let pos = 0;
  const len = text.length;
  let question = "";
  let bodyStart = len;
  while (pos < len) {
    const nl = text.indexOf("\n", pos);
    const lineEnd = nl < 0 ? len : nl;
    const line = text.slice(pos, lineEnd);
    if (!QUOTE_PREFIX_RE.test(line)) {
      bodyStart = pos;
      break;
    }
    const part = line.replace(QUOTE_STRIP_RE, "").trim();
    if (part) question = question ? `${question} ${part}` : part;
    if (nl < 0) break;
    pos = nl + 1;
  }
  const answer = bodyStart >= len ? "" : text.slice(bodyStart).trim();
  return answer && question ? { answer, question } : undefined;
}

/// A prompt's text as a one-line preview reads it: the answer of a quoted answer (`answerPreview`),
/// else the prompt itself.
export function promptPreview(text: string): string {
  return answerPreview(text)?.answer ?? text;
}
