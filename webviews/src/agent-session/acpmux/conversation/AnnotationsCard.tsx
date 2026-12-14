// The composer's annotations (annotations.ts): an "N annotations" chip in the prompt box and, while
// it is open, a numbered card over the prompt with each selected text and its comment, a pencil
// that edits the comment in place and a trash can that deletes it (as the Codex app draws them).
import { useState } from "react";
import { useT } from "../i18n";
import { Button } from "../../../ui/Button";
import { focusRoute } from "../../../ui/focusRoute";
import { Icon } from "../icons/Icon";
import { Pencil } from "./icons";
import { editAnnotation, removeAnnotation, useAnnotations, type Annotation } from "./annotations";

function AnnotationRow({ chat, one, index }: { chat: string; one: Annotation; index: number }) {
  const t = useT();
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState(one.comment);
  const save = () => {
    editAnnotation(chat, one.id, draft);
    setEditing(false);
  };
  return (
    <li className="cv-annotation" data-annotation={one.id}>
      <span className="cv-annotation-index">{index + 1}.</span>
      <div className="cv-annotation-body">
        <div className="cv-annotation-label">{t("annotations.selectedText")}</div>
        <div className="cv-annotation-text">{one.text}</div>
        <div className="cv-annotation-label">{t("annotations.userComment")}</div>
        {editing ? (
          <textarea
            className="cv-annotation-edit"
            aria-label={t("annotations.edit")}
            ref={(field) => focusRoute(field, "person", "opened an annotation editor", { preventScroll: true })}
            value={draft}
            rows={2}
            onChange={(event) => setDraft(event.target.value)}
            onBlur={save}
            onKeyDown={(event) => {
              if (event.key === "Enter" && !event.shiftKey) {
                event.preventDefault();
                save();
              } else if (event.key === "Escape") {
                event.preventDefault();
                setDraft(one.comment);
                setEditing(false);
              }
            }}
          />
        ) : (
          <div className="cv-annotation-comment">{one.comment}</div>
        )}
      </div>
      <div className="cv-annotation-actions">
        <Button
          bare
          className="cv-iconbtn cv-iconbtn--compact"
          aria-label={t("annotations.edit")}
          onClick={() => {
            setDraft(one.comment);
            setEditing(true);
          }}
        >
          <Pencil size={14} />
        </Button>
        <Button
          bare
          className="cv-iconbtn cv-iconbtn--compact"
          aria-label={t("annotations.delete")}
          onClick={() => removeAnnotation(chat, one.id)}
        >
          <Icon name="action.delete" size={14} />
        </Button>
      </div>
    </li>
  );
}

/// The card and its chip, over the prompt; nothing while the chat has no annotation.
export function AnnotationsCard({ chat }: { chat: string }) {
  const t = useT();
  const list = useAnnotations(chat);
  const [open, setOpen] = useState(true);
  if (!list.length) return null;
  return (
    <div className="cv-annotations" data-open={open ? "true" : undefined}>
      {open && (
        <ol className="cv-annotations-list ui-glass" aria-label={t("annotations.count", { count: list.length })}>
          {list.map((one, index) => (
            <AnnotationRow key={one.id} chat={chat} one={one} index={index} />
          ))}
        </ol>
      )}
      <Button bare className="cv-annotations-chip" aria-expanded={open} onClick={() => setOpen((was) => !was)}>
        <Icon name="agent.chat" size={14} />
        <span>{t("annotations.count", { count: list.length })}</span>
      </Button>
    </div>
  );
}
