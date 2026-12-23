import type { ReactNode } from "react";
import { useChiefFace } from "../chiefFace";
import { useT } from "../i18n";
import { useTranscriptChief } from "./sentFrom";
import type { ChiefEnvelope } from "./chiefEnvelope";
import { chiefContextKey, chiefName, isLongPrompt, promptFoldKey } from "./chiefPromptBubbleModel";
import { CopyButton } from "./CopyButton";
import { ExpandRow } from "./ExpandRow";
import { ChevronRight } from "./icons";
import { useTranscriptDisclosure } from "./transcriptDisclosureModel";

/// The line over a prompt the Chief sent on the person's behalf, as ChatGPT marks a message its
/// agent sent: the Chief's existing avatar (chiefFace.ts) and a muted "Sent from <Chief>",
/// right-aligned with the bubble (Leo, 2026-11-02: "this is what the chatgpt dot does").
export function ChiefSentFrom() {
  const t = useT();
  const face = useChiefFace(useTranscriptChief());
  return (
    <div className="cv-user__from">
      {face?.src ? (
        <img className="cv-agent-avatar cv-user__from-avatar" src={face.src} alt="" width={14} height={14} />
      ) : face?.text ? (
        <span className="cv-chief-text-avatar cv-user__from-avatar" aria-hidden="true">
          {face.text}
        </span>
      ) : null}
      <span className="cv-user__from-label">{t("transcript.sentFrom", { name: chiefName(face) })}</span>
    </div>
  );
}

/// What the Chief showed a subagent with its first message, as one collapsed line over the task.
export function ChiefContext({ rowId, envelope }: { rowId: string; envelope: ChiefEnvelope }) {
  const t = useT();
  const [open, setOpen] = useTranscriptDisclosure(chiefContextKey(rowId));
  return (
    // The view's Copy sits outside the disclosure, over the space the summary keeps free at
    // its trailing end, so it never covers the label; a long label ends in an ellipsis.
    <div className="cv-user__context">
      <details open={open} onToggle={({ currentTarget }) => currentTarget.open !== open && setOpen(currentTarget.open)}>
        <summary>
          <ChevronRight size={12} className="cv-user__context-chevron" />
          <span className="cv-user__context-label">{t("transcript.chiefContext", { count: envelope.lines })}</span>
        </summary>
        <pre className="cv-user__context-text selectable">{envelope.context}</pre>
      </details>
      <CopyButton
        text={envelope.context}
        label={t("turn.copy")}
        className="cv-iconbtn cv-iconbtn--compact cv-user__context-copy"
      />
    </div>
  );
}

/// A prompt the Chief sent a subagent (its task, a tell, a restart message): marked "Sent from
/// <Chief>" (`ChiefSentFrom`) so it does not read as the person's own, and a long task shows its first
/// lines with Show more inside the bubble, as its whole bottom row, the way a long prompt's Show more
/// is (PromptText.tsx; Lawrence and Lucas, 2026-11-11 standup: "Show All here is ugly", "that should
/// be inside of the chat box"). The session keeps the whole text; copy and select still take all of
/// it when open. `actions` is the prompt's action row (copy, retry), under the bubble.
export function ChiefPromptBubble({ rowId, text, actions }: { rowId: string; text: string; actions?: ReactNode }) {
  const t = useT();
  const long = isLongPrompt(text);
  const [open, setOpen] = useTranscriptDisclosure(promptFoldKey(rowId));
  const collapsed = long && !open;
  return (
    <>
      <ChiefSentFrom />
      <div
        className={
          collapsed
            ? "ui-glass cv-user__bubble cv-user__bubble--collapsed selectable"
            : "ui-glass cv-user__bubble selectable"
        }
      >
        {/* The clamp is on this inner box, not the bubble: clamped on the bubble, its bottom
            padding showed half of the next line (Leo 2026-10-31). */}
        {collapsed ? <div className="cv-user__clamp">{text}</div> : text}
        {long && (
          <ExpandRow
            open={open}
            label={t(open ? "message.less" : "message.more")}
            onToggle={() => setOpen(!open)}
            className="cv-user__more"
          />
        )}
      </div>
      {actions}
    </>
  );
}
