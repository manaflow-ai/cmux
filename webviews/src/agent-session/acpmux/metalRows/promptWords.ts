// A prompt's bubble whose content is words alone, as UserBubble.tsx and PromptText.tsx draw it, for the app's rows.
import { experimentArm } from "../../../experiments/experiment";
import { bubbleText } from "../conversation/bubbleText";
import type { WordOptions } from "../conversation/markdownReads";
import {
  COLLAPSED_PROMPT_LINES,
  HUGE_PROMPT_HEAD_CHARS,
  isHugePrompt,
  promptHead,
  recordedBody,
} from "../conversation/promptCollapse";
import { isPromptMarkdown } from "../conversation/promptMarkdown";
import { sentPasteJoin } from "../conversation/sentPasteJoin.experiment";
import { sentUIPickSegments } from "../conversation/sentUIPickModel";
import { markdownSkillWords, type SkillWords } from "../conversation/skillWords";
import type { Translate } from "../i18n";
import { withoutDataUris } from "../inlineImages";
import type { AcpmuxRow } from "../model";
import { disclosure, TOGGLE, type MetalEnv, type PromptWords, type Press } from "./drawn";
import type { MetalRow } from "./schema";

/** Undefined for one with anything else in its bubble: an attachment, another agent's paste, a pick. */
export function promptWords(row: AcpmuxRow, t: Translate, skills: SkillWords, links: WordOptions): PromptWords | undefined {
  const { text: sent = "", at: messageAt } = row;
  if (row.images?.length || row.retryAttachments?.length) return undefined;
  if (row.inlineParts?.some((part) => part.kind !== "text")) return undefined;
  const body = recordedBody(bubbleText(row, sent, skills), row.pasted ?? [], experimentArm(sentPasteJoin));
  const [only] = body;
  if (body.length !== 1 || only?.kind !== "text" || sentUIPickSegments(only.text)) return undefined;
  const { text: typed } = only;
  // A bubble never draws a picture's bytes: it says "Image" in their place.
  const show = (part: string) => withoutDataUris(part, t("image.viewer"));
  if (isHugePrompt(typed)) return { text: typed, head: () => show(promptHead(typed, HUGE_PROMPT_HEAD_CHARS)) };
  const text = show(typed);
  if (!isPromptMarkdown(typed)) return { text };
  const words = markdownSkillWords(text, skills);
  const options = { ...links, thumbnails: false, skills: words, tools: true, commonmark: true };
  return { text, markdown: { text, streaming: false, messageAt, options } };
}

/** Characters in a line of the narrowest bubble, about. */
const NARROW_LINE = 20;

/** Whether `text` can be taller than a folded prompt somewhere: the app, which lays it out, decides. */
const mayFold = (text: string): boolean => {
  const breaks = text.split("\n", COLLAPSED_PROMPT_LINES).length - 1;
  // A heading or a table's row is taller than a line.
  return text.length / NARROW_LINE + 2 * breaks >= COLLAPSED_PROMPT_LINES;
};

/** Puts the prompt's words on its bubble, folded as the reader left them; its toggle, when it can fold. */
export function drawWords(bubble: MetalRow, row: AcpmuxRow, words: PromptWords, env: MetalEnv): Press | undefined {
  const { text, head } = words;
  bubble.text = text;
  if (!head && !mayFold(text)) return undefined;
  const { open, press } = disclosure(env, row.id, `prompt:${row.id}`, false);
  bubble.fold = { more: env.t("message.more"), less: env.t("message.less") };
  bubble.toggle = TOGGLE;
  if (open) bubble.open = true;
  if (head) bubble.fold.head = true;
  if (head && !open) bubble.text = head();
  return press;
}
