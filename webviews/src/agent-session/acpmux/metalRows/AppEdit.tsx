// The page's editor of a prompt over the app's transcript (useEditing.ts): in the box the app left for it, and no part of it
// outside the transcript while that is scrolled half out.
import { useContext, useEffect, useEffectEvent, useLayoutEffect, useRef, useState } from "react";
import { createPortal } from "react-dom";
import { useComposerSettings, type AttachmentView } from "../composerSettings";
import { bubbleContent } from "../conversation/bubbleContent";
import { transcriptClip } from "../conversation/selectionReplyModel";
import { SkillWordsContext } from "../conversation/skillWords";
import { PromptEdit } from "../conversation/UserBubble";
import { liftInlineImages } from "../inlineImages";
import type { AcpmuxRow } from "../model";
import type { SkillCatalog } from "../slashCommands";
import { onMetalEditing, type EditingAt } from "./asked";
import type { Editing } from "./useEditing";
import "./AppEdit.css";

/** What the bubble's own editor opens with. */
function wordsOf(row: AcpmuxRow, skills: SkillCatalog, view: AttachmentView): string {
  const { row: shown, text } = bubbleContent(row, row.text ?? "", skills, view);
  return liftInlineImages(shown.text ?? text).text;
}

const scroller = () => document.querySelector(".acpmux-scroll");

/** Of the column, as the bubble's own editor is (conversation.css `.cv-user__edit`). */
const SHARE = 0.7;
const widthOf = (shell: Element) =>
  (scroller()?.querySelector("[data-row-id]") ?? scroller() ?? shell).getBoundingClientRect().width * SHARE;

/** Where the pane is in the window, and from where to where its transcript shows. */
function roomIn(shell: Element) {
  const { left, top } = shell.getBoundingClientRect();
  const { top: from, bottom: to } = transcriptClip(document, scroller());
  return { left, top, from, to };
}

export function AppEdit({ row, h = 0, draft, typed, tall, done }: Editing) {
  const skills = useContext(SkillWordsContext);
  const view = useComposerSettings().attachmentView;
  const [words] = useState(() => draft ?? wordsOf(row, skills, view));
  const [shell] = useState(() => document.querySelector<HTMLElement>(".acpmux-shell") ?? document.body);
  const [width] = useState(() => widthOf(shell));
  const [room, setRoom] = useState(() => roomIn(shell));
  const [at, setAt] = useState<EditingAt>();
  const editor = useRef<HTMLDivElement>(null);
  const place = useEffectEvent((next: EditingAt | undefined) => {
    if (next && next.id !== row.id) return;
    setAt(next);
    setRoom(roomIn(shell));
  });
  useEffect(() => onMetalEditing((next) => place(next)), []);
  const measure = useEffectEvent(() => {
    tall(Math.round((editor.current?.getBoundingClientRect().height ?? 0) * 100) / 100);
    setRoom(roomIn(shell));
  });
  useLayoutEffect(() => {
    measure();
    if (typeof ResizeObserver !== "function") return;
    const sizes = new ResizeObserver(() => measure());
    for (const node of [editor.current, scroller(), document.querySelector(".acpmux-dock")])
      if (node) sizes.observe(node);
    return () => sizes.disconnect();
  }, []);

  const top = Math.max(at?.y ?? 0, room.from);
  const height = Math.min((at?.y ?? 0) + h, room.to) - top;
  const shown = at !== undefined && height > 0;
  return createPortal(
    <div
      className="metal-edit"
      data-shown={shown ? "" : undefined}
      style={
        shown
          ? { left: at.x - room.left, top: top - room.top, width: at.w, height }
          : { width: at?.w ?? width, visibility: "hidden" }
      }
    >
      <div ref={editor} style={shown ? { marginTop: at.y - top } : undefined}>
        <PromptEdit rowId={row.id} sent={row.text ?? ""} initial={words} onChange={typed} onDone={done} />
      </div>
    </div>,
    shell,
  );
}
