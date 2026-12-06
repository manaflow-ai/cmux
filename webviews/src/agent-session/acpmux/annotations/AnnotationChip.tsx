// One chip for all of a draft's annotations ("3 annotations"), in the composer's attachment strip
// and, read-only, over a sent message. Hovering it lists them (a click or keyboard press shows the list
// too, never opening an annotation). The composer's × drops them all.
// The list is Codex's (Lucas, 2026-12-06: "match codex more, we should be able to select text inside
// the menu"): each row's pin number, crop and tag, edit and delete, and the comment under them. A
// pointer down in the list keeps it open, so its text can be selected; a click outside or Escape
// closes it.
import { useCallback, useEffect, useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import { createPortal } from "react-dom";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { Button } from "../../../ui/Button";
import { Surface } from "../../../ui/surface/Surface";
import { RemoveGlyph } from "../composer/RemoveGlyph";
import { removeAnnotation, clearAnnotations, annotationTag, type ResponseAnnotation } from "./annotationModel";
import { editAnnotation, flashAnnotation, revealAnnotation } from "./annotationActions";
import "../../../annotations/annotations.css";

const POPOVER_WIDTH = 384;
const CLOSE_DELAY_MS = 100;
const SIDE_OFFSET = 6;
const EDGE = 8;

/** A hover card that a pointer down inside keeps open: `hideSoon` then waits for a pointer down
 *  outside `anchor` and the card, or Escape (Lucas, 2026-12-06: "currently clicking on annotations
 *  there closes the popover"). */
export function useKeptHover(anchor: HTMLElement | null) {
  const [open, setOpen] = useState(false);
  const kept = useRef(false);
  const card = useRef<HTMLElement | null>(null);
  const timer = useRef<ReturnType<typeof setTimeout>>(undefined);
  const close = useCallback(() => {
    clearTimeout(timer.current);
    kept.current = false;
    setOpen(false);
  }, []);
  const show = useCallback(() => {
    clearTimeout(timer.current);
    setOpen(true);
  }, []);
  const hideSoon = useCallback(() => {
    clearTimeout(timer.current);
    if (kept.current) return;
    timer.current = setTimeout(() => {
      if (!kept.current) setOpen(false);
    }, CLOSE_DELAY_MS);
  }, []);
  const keep = useCallback(() => {
    clearTimeout(timer.current);
    kept.current = true;
  }, []);
  useEffect(() => () => clearTimeout(timer.current), []);
  useEffect(() => {
    if (!open || !anchor) return;
    const doc = anchor.ownerDocument;
    const outside = (event: PointerEvent) => {
      const target = event.target as Node | null;
      if (!kept.current || !target || anchor.contains(target) || card.current?.contains(target)) return;
      close();
    };
    const escape = (event: KeyboardEvent) => {
      if (event.key !== "Escape") return;
      event.stopPropagation();
      close();
    };
    doc.addEventListener("pointerdown", outside, true);
    doc.addEventListener("keydown", escape, true);
    return () => {
      doc.removeEventListener("pointerdown", outside, true);
      doc.removeEventListener("keydown", escape, true);
    };
  }, [open, anchor, close]);
  return { open, setOpen, show, hideSoon, keep, close, card };
}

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
  const { open, show, hideSoon, keep, close, card } = useKeptHover(chip);
  const editable = !readOnly && sessionId !== undefined;
  const count = annotations.length;
  const label = t(count === 1 ? "annotation.count.one" : "annotation.count.other", { count });

  useEffect(() => {
    if (!count) close();
  }, [count, close]);

  const go = (annotation: ResponseAnnotation) => {
    close();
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
          // Hover shows the list; a click only shows it too, it never opens an annotation (Lucas,
          // 2026-12-06: "it should simply just be a hover state to show the annotations").
          onClick={show}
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
              close();
              clearAnnotations(sessionId!);
            }}
          >
            <RemoveGlyph />
          </Button>
        ) : null}
      </div>
      {open && chip ? (
        <AnnotationList
          anchor={chip}
          cardRef={card}
          annotations={annotations}
          editable={editable}
          onEnter={show}
          onLeave={hideSoon}
          onKeep={keep}
          onGo={go}
          onEdit={(annotation) => {
            close();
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
  cardRef,
  annotations,
  start = 1,
  below = false,
  editable,
  onEnter,
  onLeave,
  onKeep,
  onGo,
  onEdit,
  onDelete,
}: {
  anchor: HTMLElement;
  /** Set to the card, so a pointer down in it does not count as outside. */
  cardRef?: { current: HTMLElement | null };
  annotations: readonly ResponseAnnotation[];
  /** The first row's number (a reply's "Annotation 3" lists only the third). */
  start?: number;
  /** Under the anchor (a reply's marker), not over it (the composer's chip). */
  below?: boolean;
  editable: boolean;
  onEnter(): void;
  onLeave(): void;
  /** A pointer down in the card: keep it open until a click outside or Escape. */
  onKeep?(): void;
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

  // The tag and a crop go to the annotation; a click that ends a text selection selects instead.
  const goUnlessSelecting = (annotation: ResponseAnnotation) => {
    if (doc.getSelection()?.isCollapsed === false) return;
    onGo(annotation);
  };

  return createPortal(
    <Surface
      ref={(element: HTMLElement | null) => {
        if (cardRef) cardRef.current = element;
      }}
      role="hoverCard"
      className="cv-annotation-list"
      style={style}
      onPointerEnter={onEnter}
      onPointerLeave={onLeave}
      onPointerDown={onKeep}
    >
      <ol className="cv-annotation-list__items">
        {annotations.map((annotation, index) => {
          const number = index + start;
          const tag = annotationTag(annotation);
          // With no crop or tag, the quote takes the number's line (Lucas, 2026-12-06: "align our (1) with the quote").
          const inline = !tag && !annotation.image;
          const quote = <blockquote className="cv-annotation-list__quote">{annotation.text}</blockquote>;
          return (
            <li key={annotation.id} className="cv-annotation-list__row">
              <div className="cv-annotation-list__head" data-inline={inline ? "" : undefined}>
                <span className="cv-annotation-list__lead">
                  <Button
                    bare
                    className="cv-annotation-list__number"
                    aria-label={t("annotation.markerLabel", { number })}
                    onClick={() => onGo(annotation)}
                  >
                    {number}
                  </Button>
                </span>
                {inline ? quote : null}
                {annotation.image ? (
                  <img
                    className="cv-annotation-list__shot"
                    alt=""
                    src={`data:${annotation.image.mimeType};base64,${annotation.image.data}`}
                    onClick={() => goUnlessSelecting(annotation)}
                  />
                ) : null}
                {tag ? (
                  <span className="cv-annotation-list__tag" title={tag} onClick={() => goUnlessSelecting(annotation)}>
                    {tag}
                  </span>
                ) : null}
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
              </div>
              {annotation.image || inline ? null : quote}
              {annotation.annotation ? <p className="cv-annotation-list__comment">{annotation.annotation}</p> : null}
            </li>
          );
        })}
      </ol>
    </Surface>,
    doc.body,
  );
}
