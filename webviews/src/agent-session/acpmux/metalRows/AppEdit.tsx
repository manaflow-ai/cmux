// The page's editor of a prompt, that of an answer, and a turn's Timeline, over the app's transcript (useEditing.ts).
import { useContext, useEffectEvent, useLayoutEffect, useRef, useState } from "react";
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

/// The editor of an answer, which its message's component draws in `host` and takes away once it is sent or given up.
export function AppReply({ id, h, host, tall, done }: Editing) {
  const at = useRef<HTMLDivElement>(null);
  const closed = useEffectEvent(done);
  useLayoutEffect(() => {
    if (!host) return;
    at.current?.append(host);
    let had = host.hasChildNodes();
    const changes = new MutationObserver(() => {
      if (had && !host.hasChildNodes()) closed();
      had = host.hasChildNodes();
    });
    changes.observe(host, { childList: true });
    return () => changes.disconnect();
  }, [host]);
  return (
    <AppBox id={id} h={h} tall={tall}>
      <div ref={at} />
    </AppBox>
  );
}
