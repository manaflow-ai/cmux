// A prompt's bubble whose words are written in Markdown, as PromptText.tsx draws it, for the app's rows.
import { parseAnnotatedPrompt } from "../annotations/annotationModel";
import { bubbleText } from "../conversation/bubbleText";
import type { DrawnMarkdown, WordOptions } from "../conversation/markdownReads";
import { isHugePrompt } from "../conversation/promptCollapse";
import { isPromptMarkdown } from "../conversation/promptMarkdown";
import { sentUIPickSegments } from "../conversation/sentUIPickModel";
import { markdownSkillWords, type SkillWords } from "../conversation/skillWords";
import type { AcpmuxRow } from "../model";

/** Undefined for one drawn as it was typed, and for one with attachments or pastes in it, which has cards of its own. */
export function promptMarkdown(
  row: AcpmuxRow,
  skills: SkillWords,
  { started, helpers }: WordOptions,
): Omit<DrawnMarkdown, "place"> | undefined {
  const { text: sent = "", at: messageAt } = row;
  if (row.pasted?.length || row.images?.length || row.retryAttachments?.length) return undefined;
  if (row.inlineParts?.some((part) => part.kind !== "text") || isHugePrompt(sent)) return undefined;
  const text = bubbleText(row, sent, skills);
  if (!isPromptMarkdown(text) || sentUIPickSegments(text) || parseAnnotatedPrompt(sent)) return undefined;
  const words = markdownSkillWords(text, skills);
  return {
    text,
    streaming: false,
    messageAt,
    options: { started, helpers, thumbnails: false, skills: words, tools: true, commonmark: true },
  };
}
