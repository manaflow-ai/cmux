import type { AcpmuxSnapshot } from "./model";
import type { Translate } from "./i18n";
import { withoutSkillDollars, type SkillCatalog } from "./slashCommands";
import { answerPreview } from "./conversation/nextStepAsk";
import { parseAnnotatedPrompt, withoutAnnotationsBlock } from "./annotations/annotationModel";
import { annotationChipLabel } from "./annotations/annotationChipLayout";
import { withoutAttachedFileNotes } from "./attachments";

export type QueuedEntry = AcpmuxSnapshot["queue"][number];

/// The text a row shows, whole: the prompt, or for acpmux's resume of a subagent its label, name and
/// error. Never the resume's raw prompt, which names the agent id and tells the agent how to resume it.
export function shownText(entry: QueuedEntry, t: Translate, skills?: SkillCatalog): string {
  const retry = entry.retry;
  if (!retry) {
    // An answer to an ask reads as the answer, then the question it answers (nextStepAsk.ts).
    // A response annotations block (annotationModel.ts) draws as its chip and reads as its count.
    const annotated = parseAnnotatedPrompt(entry.prompt);
    const prompt = withoutAttachedFileNotes(withoutAnnotationsBlock(entry.prompt));
    const answered = answerPreview(prompt);
    const words = answered
      ? `${withoutSkillDollars(answered.answer, skills)}\n${answered.question}`
      : withoutSkillDollars(prompt, skills);
    if (!annotated?.annotations.length) return words;
    // The composer chip's own words ("Annotation 3", "Annotations 2–4"): cmux#81446 retired the count keys.
    const label = annotationChipLabel(t, annotated.annotations);
    return words.trim() ? `${label}\n${words}` : label;
  }
  return [`${t("composer.queuedSubagentRetry")} ${retry.name ?? retry.agentId ?? ""}`.trim(), retry.error]
    .filter(Boolean)
    .join("\n");
}

/// Why a held prompt waits, by what the person can do about it (RFD 0026, machine 2's `Held`).
/// `trust` needs them: the folder's trust question is theirs to answer. `wait` needs nothing: the
/// Cloud machine is waking (cloudWake.ts) and the prompt goes once the chat is back; a host that is
/// still starting would join it, being the same "nothing to do" row (no data source names it yet).
/// Undefined: not held, the row is an ordinary queued prompt.
export type HeldReason = "trust" | "wait";

export function heldReason(entry: Pick<QueuedEntry, "held" | "waking">): HeldReason | undefined {
  if (!entry.held) return undefined;
  return entry.waking ? "wait" : "trust";
}

/// Each queued prompt once, in order: a second entry under an id already seen is dropped, so a
/// prompt acpmux listed twice (a replayed or restored record) never draws twice.
export function uniqueById<T extends { id: string }>(entries: readonly T[]): T[] {
  const seen = new Set<string>();
  return entries.filter((entry) => !seen.has(entry.id) && seen.add(entry.id));
}
