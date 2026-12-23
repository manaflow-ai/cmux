// The page's editor of a prompt, and a turn's Timeline, over the app's transcript (useEditing.ts).
import { useContext, useState } from "react";
import { useComposerSettings, type AttachmentView } from "../composerSettings";
import { bubbleContent } from "../conversation/bubbleContent";
import { SkillWordsContext } from "../conversation/skillWords";
import { TurnWaterfall } from "../conversation/TurnWaterfall";
import { PromptEdit } from "../conversation/UserBubble";
import { liftInlineImages } from "../inlineImages";
import type { AcpmuxRow } from "../model";
import type { SkillCatalog } from "../slashCommands";
import { AppBox } from "./AppBox";
import type { Editing } from "./useEditing";

/** What the bubble's own editor opens with. */
function wordsOf(row: AcpmuxRow, skills: SkillCatalog, view: AttachmentView): string {
  const { row: shown, text } = bubbleContent(row, row.text ?? "", skills, view);
  return liftInlineImages(shown.text ?? text).text;
}

/** Of the column, as the bubble's own editor is (conversation.css `.cv-user__edit`). */
const SHARE = 0.7;

export function AppEdit({ row, id, h, draft, typed, tall, done }: Editing) {
  const skills = useContext(SkillWordsContext);
  const view = useComposerSettings().attachmentView;
  const [words] = useState(() => draft ?? wordsOf(row, skills, view));
  return (
    <AppBox id={id} h={h} share={SHARE} tall={tall}>
      <PromptEdit rowId={row.id} sent={row.text ?? ""} initial={words} onChange={typed} onDone={done} />
    </AppBox>
  );
}

export function AppTimeline({ row, id, h, tall }: Editing) {
  return (
    <AppBox id={id} h={h} tall={tall}>
      <TurnWaterfall row={row} work={row.turnWork ?? []} />
    </AppBox>
  );
}
