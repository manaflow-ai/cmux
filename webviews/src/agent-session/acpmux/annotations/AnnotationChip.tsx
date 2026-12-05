// One chip for all of a draft's annotations ("3 annotations"), in the composer's attachment strip
// and, read-only, over a sent message. Hovering it lists them; a click goes to the only one, or opens
// the list when there are more. The composer's × drops them all.
import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import { createPortal } from "react-dom";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { Button } from "../../../ui/Button";
import { Surface } from "../../../ui/surface/Surface";
import { removeAnnotation, clearAnnotations, annotationHeading, type ResponseAnnotation } from "./annotationModel";
import { editAnnotation, flashAnnotation, revealAnnotation } from "./annotationActions";
import "../../../annotations/annotations.css";

const POPOVER_WIDTH = 384;
const CLOSE_DELAY_MS = 100;
const SIDE_OFFSET = 6;
const EDGE = 8;

export function AnnotationChip({
  annotations,
  sessionId,
  readOnly = false,
}: {
  annotations: readonly ResponseAnnotation[];
  /** The chat whose draft the chip edits; unset with `readOnly`. */
  sessionId?: string;
  readOnly?: boolean;
}) {
  const t = useT();
  const [chip, setChip] = useState<HTMLDivElement | null>(null);
  const [open, setOpen] = useState(false);
  const closeTimer = useRef<ReturnType<typeof setTimeout>>(undefined);
  const editable = !readOnly && sessionId !== undefined;
  const count = annotations.length;
  const label = t(count === 1 ? "annotation.count.one" : "annotation.count.other", { count });

  const show = () => {
    clearTimeout(closeTimer.current);
    setOpen(true);
  };
  const hideSoon = () => {
    clearTimeout(closeTimer.current);
    closeTimer.current = setTimeout(() => setOpen(false), CLOSE_DELAY_MS);
  };
  useEffect(() => () => clearTimeout(closeTimer.current), []);
  useEffect(() => {
    if (!count) setOpen(false);
  }, [count]);

  const go = (annotation: ResponseAnnotation) => {
    setOpen(false);
    if (editable) editAnnotation(sessionId!, annotation);
    else if (revealAnnotation(annotation)) flashAnnotation(annotation);
  };

  if (!count) return null;
  return (
    <>
      <div
        ref={setChip}
        className="cv-annotation-chip"
        data-read-only={readOnly ? "" : undefined}
        onPointerEnter={show}
        onPointerLeave={hideSoon}
      >
        <Button
          bare
          className="cv-annotation-chip__main"
          aria-expanded={open}
          onClick={() => (count === 1 ? go(annotations[0]!) : setOpen((current) => !current))}
        >
          <Icon name="agent.chat" size={14} className="cv-annotation-chip__icon" />
          <span className="cv-annotation-chip__label">{label}</span>
        </Button>
        {editable ? (
          <Button
            bare
            className="cv-annotation-chip__remove"
            aria-label={t("annotation.removeAll")}
            title={t("annotation.removeAll")}
            onClick={() => {
              setOpen(false);
              clearAnnotations(sessionId!);
            }}
          >
            <Icon name="action.close" size={12} />
          </Button>
        ) : null}
      </div>
      {open && chip ? (
        <AnnotationList
          anchor={chip}
          annotations={annotations}
          editable={editable}
          onEnter={show}
          onLeave={hideSoon}
          onGo={go}
          onEdit={(annotation) => {
            setOpen(false);
            editAnnotation(sessionId!, annotation);
          }}
          onDelete={(annotation) => removeAnnotation(sessionId!, annotation.id)}
        />
      ) : null}
    </>
  );
}

export function AnnotationList({
  anchor,
  annotations,
  start = 1,
  below = false,
  editable,
  onEnter,
  onLeave,
  onGo,
  onEdit,
  onDelete,
}: {
  anchor: HTMLElement;
  annotations: readonly ResponseAnnotation[];
  /** The first row's number (a reply's "Annotation 3" lists only the third). */
  start?: number;
  /** Under the anchor (a reply's marker), not over it (the composer's chip). */
  below?: boolean;
  editable: boolean;
  onEnter(): void;
  onLeave(): void;
  onGo(annotation: ResponseAnnotation): void;
  onEdit(annotation: ResponseAnnotation): void;
  onDelete(annotation: ResponseAnnotation): void;
}) {
  const t = useT();
  const doc = anchor.ownerDocument;
  const view = doc.defaultView;
  const [style, setStyle] = useState<CSSProperties>({ visibility: "hidden" });
  // Pinned by the edge that faces the anchor (its bottom over the chip, its top under a reply's
  // marker), so its own height never moves it onto the anchor, whatever its rows wrap to.
  useLayoutEffect(() => {
    const box = anchor.getBoundingClientRect();
    const innerWidth = view?.innerWidth ?? POPOVER_WIDTH;
    const innerHeight = view?.innerHeight ?? 0;
    const width = Math.min(POPOVER_WIDTH, innerWidth - 2 * EDGE);
    const left = Math.max(EDGE, Math.min(box.left, innerWidth - EDGE - width));
    const room = below ? innerHeight - box.bottom - SIDE_OFFSET - EDGE : box.top - SIDE_OFFSET - EDGE;
    const maxHeight = Math.min(320, Math.max(room, 0), innerHeight - 16);
    setStyle(
      below
        ? { left, top: box.bottom + SIDE_OFFSET, width, maxHeight }
        : { left, bottom: innerHeight - box.top + SIDE_OFFSET, width, maxHeight },
    );
  }, [anchor, view, annotations, below]);

  return createPortal(
    <Surface
      role="hoverCard"
      className="cv-annotation-list"
      style={style}
      onPointerEnter={onEnter}
      onPointerLeave={onLeave}
    >
      <ol className="cv-annotation-list__items">
        {annotations.map((annotation, index) => {
          const number = index + start;
          return (
            <li key={annotation.id} className="cv-annotation-list__row">
              <Button
                bare
                className="cv-annotation-list__go"
                aria-label={t("annotation.markerLabel", { number })}
                onClick={() => {
                  // A click that ends a text selection in the row selects; it does not go.
                  if (!doc.getSelection()?.isCollapsed) return;
                  onGo(annotation);
                }}
              />
              <span className="cv-annotation-list__number">{t("annotation.number", { number })}</span>
              <span className="cv-annotation-list__content">
                <span className="cv-annotation-list__heading">{t(annotationHeading(annotation))}</span>
                <span className="cv-annotation-list__value">{annotation.text}</span>
                {annotation.image ? (
                  <img
                    className="cv-annotation-list__shot"
                    alt=""
                    src={`data:${annotation.image.mimeType};base64,${annotation.image.data}`}
                  />
                ) : null}
                {annotation.annotation ? (
                  <>
                    <span className="cv-annotation-list__heading cv-annotation-list__heading--comment">
                      {t("annotation.userComment")}
                    </span>
                    <span className="cv-annotation-list__value">{annotation.annotation}</span>
                  </>
                ) : null}
              </span>
              {editable ? (
                <span className="cv-annotation-list__actions">
                  <Button
                    bare
                    className="cv-annotation-list__action"
                    aria-label={t("annotation.editNumber", { number })}
                    title={t("annotation.editNumber", { number })}
                    onClick={() => onEdit(annotation)}
                  >
                    <Icon name="action.edit" size={16} />
                  </Button>
                  <Button
                    bare
                    className="cv-annotation-list__action"
                    aria-label={t("annotation.deleteNumber", { number })}
                    title={t("annotation.deleteNumber", { number })}
                    onClick={() => onDelete(annotation)}
                  >
                    <Icon name="action.delete" size={16} />
                  </Button>
                </span>
              ) : null}
            </li>
          );
        })}
      </ol>
    </Surface>,
    doc.body,
  );
}
