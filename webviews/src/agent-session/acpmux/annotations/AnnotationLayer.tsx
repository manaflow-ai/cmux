// The transcript's annotation layer (annotationModel.ts): the selection toolbar over selected reply
// text, a numbered marker on each annotation in the draft, and the comment editor. Mounted once per
// pane (App.tsx), drawn on the document's body. It reads the DOM only on a selection's end, and,
// while the draft holds annotations, when the transcript scrolls or a row changes size.
import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import { createPortal } from "react-dom";
import { Button } from "../../../ui/Button";
import { Surface } from "../../../ui/surface/Surface";
import { useT } from "../i18n";
import { Icon } from "../icons/Icon";
import { ArrowUpIcon } from "../icons/arrowUpIcon";
import { focusRoute } from "../../../ui/focusRoute";
import { transcriptClip, transcriptRoot } from "../conversation/selectionReplyModel";
import {
  addAnnotation,
  annotationComposer,
  focusAnnotationEditor,
  openAnnotationEditor,
  removeAnnotation,
  setAnnotationComment,
  useAnnotationDraft,
  type AnnotationDraft,
  type ResponseAnnotation,
} from "./annotationModel";
import { selectionCandidate, sourceRange, unionOf, visibleRects, type SelectionCandidate } from "./textAnchor";
import "./annotations.css";

const MARKER = 25;
const HALF = MARKER / 2;
const EDITOR_WIDTH = 294;
const FIELD_INSET = 16;
let canvas: HTMLCanvasElement | undefined;
const measureCanvas = () => (canvas ??= document.createElement("canvas"));
const EDITOR_COLLAPSED = 44;
const EDITOR_EXPANDED = 120;
/** Edit mode: the text row is 36 tall, the Delete, Cancel and Save row 52 (88 in all, as Codex's). */
const EDITOR_FOOTER = 44;
const GAP = 8;
const HIGHLIGHT = "cmux-response-annotation";
const isMac = typeof navigator !== "undefined" && /Mac/.test(navigator.platform);

type Placed = { id: string; number: number; x: number; y: number; selection: DOMRect; range: Range };

/** Each annotation's marker point and its text's box, for the ones the transcript shows. */
function placeMarkers(doc: Document, annotations: readonly ResponseAnnotation[]): Placed[] {
  const view = doc.defaultView;
  const width = view?.innerWidth ?? 0;
  const out: Placed[] = [];
  annotations.forEach((annotation, index) => {
    const range = sourceRange(doc, annotation.source);
    if (!range) return;
    const rects = visibleRects(range);
    if (!rects.length) return;
    const clip = transcriptClip(doc, range.startContainer);
    const shown = rects.filter((rect) => rect.bottom > clip.top && rect.top < clip.bottom);
    if (!shown.length) return;
    const x = Math.min(width - HALF, Math.max(...rects.map((rect) => rect.right)));
    const y = Math.max(HALF, Math.min(...rects.map((rect) => rect.top)) - HALF);
    if (y < clip.top || y > clip.bottom) return;
    out.push({ id: annotation.id, number: index + 1, x, y, selection: unionOf(rects), range });
  });
  // Markers on the same spot spread sideways in half-marker steps.
  const taken = new Map<string, number>();
  for (const marker of out) {
    const key = `${Math.round(marker.x)}:${Math.round(marker.y)}`;
    const count = taken.get(key) ?? 0;
    taken.set(key, count + 1);
    if (count) marker.x = Math.min(width - 28.5, Math.max(28.5, marker.x + count * HALF));
  }
  return out;
}

/** Calls `measure` (once a frame at most) when the transcript scrolls, resizes or mounts rows. */
function useTranscriptChanges(doc: Document, active: boolean, measure: () => void) {
  const latest = useRef(measure);
  useLayoutEffect(() => {
    latest.current = measure;
  });
  useEffect(() => {
    if (!active) return;
    const view = doc.defaultView as (Window & typeof globalThis) | null;
    if (!view) return;
    let frame = 0;
    const schedule = () => {
      if (frame) return;
      frame = view.requestAnimationFrame(() => {
        frame = 0;
        latest.current();
      });
    };
    view.addEventListener("scroll", schedule, true);
    view.addEventListener("resize", schedule);
    const root = transcriptRoot(doc, doc.querySelector(".acpmux-row")) ?? doc.querySelector(".acpmux-scroll");
    const sizes = view.ResizeObserver ? new view.ResizeObserver(schedule) : undefined;
    const watched = new Set<Element>();
    const watchRows = (records?: MutationRecord[]) => {
      if (!root || !sizes) return;
      // A row the list let go of is no longer watched (nor held).
      for (const record of records ?? [])
        for (const node of Array.from(record.removedNodes)) {
          if (!(node instanceof view.Element)) continue;
          for (const element of [node, ...Array.from(node.querySelectorAll("[data-row-id]"))]) {
            if (!watched.delete(element)) continue;
            sizes.unobserve(element);
          }
        }
      for (const element of [root, ...Array.from(root.querySelectorAll("[data-row-id]"))]) {
        if (watched.has(element)) continue;
        watched.add(element);
        sizes.observe(element);
      }
      schedule();
    };
    watchRows();
    const mounts = root && view.MutationObserver ? new view.MutationObserver(watchRows) : undefined;
    if (root) mounts?.observe(root.querySelector(".acpmux-thread") ?? root, { childList: true });
    schedule();
    return () => {
      if (frame) view.cancelAnimationFrame(frame);
      view.removeEventListener("scroll", schedule, true);
      view.removeEventListener("resize", schedule);
      sizes?.disconnect();
      mounts?.disconnect();
    };
  }, [doc, active]);
}

/** The selection toolbar's candidate: set when a selection ends in one reply, cleared on a press. */
function useSelectionCandidate(doc: Document, enabled: boolean): [SelectionCandidate | undefined, () => void] {
  const [candidate, setCandidate] = useState<SelectionCandidate>();
  useEffect(() => {
    if (!enabled) {
      setCandidate(undefined);
      return;
    }
    const view = doc.defaultView;
    if (!view) return;
    let down = false;
    let frame = 0;
    const update = () => {
      frame = 0;
      if (!down) setCandidate(selectionCandidate(doc));
    };
    const schedule = () => {
      if (!frame) frame = view.requestAnimationFrame(update);
    };
    const pointerDown = (event: PointerEvent) => {
      // A right-click (or ⌃-click on a Mac) keeps the toolbar: it opens the selection's menu.
      if (event.button !== 0 || (isMac && event.ctrlKey)) return;
      if (event.target instanceof Element && event.target.closest(".cv-annotation-toolbar")) return;
      down = true;
      setCandidate(undefined);
    };
    const pointerUp = () => {
      down = false;
      schedule();
    };
    doc.addEventListener("pointerdown", pointerDown, true);
    doc.addEventListener("pointerup", pointerUp, true);
    doc.addEventListener("keyup", schedule);
    doc.addEventListener("dblclick", schedule);
    doc.addEventListener("selectionchange", schedule);
    view.addEventListener("resize", schedule);
    view.addEventListener("scroll", schedule, true);
    return () => {
      if (frame) view.cancelAnimationFrame(frame);
      doc.removeEventListener("pointerdown", pointerDown, true);
      doc.removeEventListener("pointerup", pointerUp, true);
      doc.removeEventListener("keyup", schedule);
      doc.removeEventListener("dblclick", schedule);
      doc.removeEventListener("selectionchange", schedule);
      view.removeEventListener("resize", schedule);
      view.removeEventListener("scroll", schedule, true);
    };
  }, [doc, enabled]);
  return [candidate, () => setCandidate(undefined)];
}

/** The open editor's text, marked as the browser marks a find (CSS Custom Highlight API). */
function useHighlight(range: Range | undefined) {
  useEffect(() => {
    const registry = (globalThis.CSS as unknown as { highlights?: Map<string, unknown> } | undefined)?.highlights;
    const Highlight = (globalThis as unknown as { Highlight?: new (...ranges: Range[]) => unknown }).Highlight;
    if (!registry || !Highlight || !range) return;
    registry.set(HIGHLIGHT, new Highlight(range));
    return () => void registry.delete(HIGHLIGHT);
  }, [range]);
}

/** A marker's comment on hover (Lucas, 2026-12-04, with a reference: "this is how we should handle the hover
 *  state"): centred on the marker at its own width, measured before it paints, 12 px above it (below it at the
 *  top), moved in only as far as an edge needs. */
function CommentPreview({
  marker,
  width,
  comment,
}: {
  marker: { x: number; y: number };
  width: number;
  comment: string;
}) {
  const ref = useRef<HTMLDivElement>(null);
  const [shown, setShown] = useState<number | undefined>(undefined);
  useLayoutEffect(() => {
    const own = ref.current?.offsetWidth;
    if (own !== undefined && own !== shown) setShown(own);
  }, [comment, width, shown]);
  const maxWidth = Math.max(0, Math.min(EDITOR_WIDTH, width - 32));
  const own = Math.min(shown ?? 0, maxWidth);
  const above = marker.y - 12.5 - 12 - 32;
  const top = above >= 16 ? above : marker.y + 12.5 + 12;
  const left = Math.max(16, Math.min(width - 16 - own, marker.x - own / 2));
  return (
    <Surface
      ref={ref}
      role="tooltip"
      className="cv-annotation-preview"
      style={{ left, top, maxWidth, visibility: shown === undefined ? "hidden" : undefined }}
    >
      {comment}
    </Surface>
  );
}

export function AnnotationLayer({ sessionId, doc = document }: { sessionId?: string; doc?: Document }) {
  const t = useT();
  const draft = useAnnotationDraft(sessionId);
  const [candidate, dismissToolbar] = useSelectionCandidate(doc, Boolean(sessionId));
  const [placed, setPlaced] = useState<Placed[]>([]);
  const [hovered, setHovered] = useState<string>();
  const [lastPlace, setLastPlace] = useState<Placed>();
  const annotations = draft.annotations;
  useTranscriptChanges(doc, annotations.length > 0, () => setPlaced(placeMarkers(doc, annotations)));
  useLayoutEffect(() => {
    if (!annotations.length) setPlaced([]);
    else setPlaced(placeMarkers(doc, annotations));
  }, [doc, annotations]);
  const editing = draft.editing;
  // The editor stays mounted (its words kept) while its text scrolls out of the transcript's view:
  // hidden at its last place until the text shows again.
  const shownPlace = editing ? placed.find((marker) => marker.id === editing.id) : undefined;
  useLayoutEffect(() => {
    if (shownPlace) setLastPlace(shownPlace);
  }, [shownPlace]);

  if (!sessionId) return null;
  const view = doc.defaultView;
  const width = view?.innerWidth ?? 0;
  const keptPlace = lastPlace !== undefined && editing !== undefined && lastPlace.id === editing.id;
  const editingPlaced = shownPlace ?? (keptPlace ? lastPlace : undefined);
  const editingAnnotation = editing ? annotations.find((item) => item.id === editing.id) : undefined;

  const add = () => {
    if (!candidate) return;
    addAnnotation(sessionId, candidate.text, candidate.source);
    doc.getSelection()?.removeAllRanges();
    dismissToolbar();
  };

  const toolbar = candidate
    ? (() => {
        const left = candidate.rect.left + candidate.rect.width / 2;
        const top = candidate.rect.top - GAP;
        const style: CSSProperties = {
          left,
          top,
          maxWidth: width - 16,
          transform: `translateX(clamp(${GAP - left}px, -50%, calc(${width - GAP - left}px - 100%))) translateY(-100%)`,
        };
        return (
          <div className="cv-annotation-toolbar-anchor" style={style}>
            {/* The press keeps the selection: the toolbar reads it on click. */}
            <Surface role="popover" className="cv-annotation-toolbar" onMouseDown={(event) => event.preventDefault()}>
              <Button bare className="cv-annotation-toolbar__button" onClick={add}>
                {t("annotation.addToChat")}
              </Button>
            </Surface>
          </div>
        );
      })()
    : null;

  return createPortal(
    <div className="cv-annotation-layer">
      <div className="cv-annotation-markers">
        {placed.map((marker) => {
          const annotation = annotations.find((item) => item.id === marker.id);
          const selected = editing?.id === marker.id || hovered === marker.id;
          return (
            <Button
              bare
              key={marker.id}
              className="cv-annotation-marker"
              data-selected={selected ? "" : undefined}
              aria-label={t("annotation.markerLabel", { number: marker.number })}
              style={{ left: marker.x, top: marker.y }}
              onPointerEnter={() => setHovered(marker.id)}
              onPointerLeave={() => setHovered((current) => (current === marker.id ? undefined : current))}
              onMouseDown={(event) => event.preventDefault()}
              onClick={() => {
                if (editing?.id === marker.id) focusAnnotationEditor(sessionId);
                else if (annotation) openAnnotationEditor(sessionId, { id: marker.id, mode: "edit" });
              }}
            >
              <span className="cv-annotation-marker__bubble">{marker.number}</span>
            </Button>
          );
        })}
        {hovered && hovered !== editing?.id
          ? (() => {
              const marker = placed.find((item) => item.id === hovered);
              const comment = annotations.find((item) => item.id === hovered)?.annotation;
              if (!marker || !comment) return null;
              return <CommentPreview key={marker.id} marker={marker} width={width} comment={comment} />;
            })()
          : null}
      </div>
      {editing && editingAnnotation && editingPlaced ? (
        <AnnotationEditor
          key={editing.id}
          sessionId={sessionId}
          draft={draft}
          annotation={editingAnnotation}
          mode={editing.mode}
          marker={editingPlaced}
          hidden={!shownPlace}
          doc={doc}
        />
      ) : null}
      {toolbar}
    </div>,
    doc.body,
  );
}

function AnnotationEditor({
  sessionId,
  draft,
  annotation,
  mode,
  marker,
  hidden,
  doc,
}: {
  sessionId: string;
  draft: AnnotationDraft;
  annotation: ResponseAnnotation;
  mode: "create" | "edit";
  marker: Placed;
  hidden: boolean;
  doc: Document;
}) {
  const t = useT();
  const [value, setValue] = useState(annotation.annotation ?? "");
  const [commandHeld, setCommandHeld] = useState(false);
  const [multiline, setMultiline] = useState(false);
  const field = useRef<HTMLTextAreaElement>(null);
  const frame = useRef<HTMLDivElement>(null);
  // The words as typed, for handlers bound before the next draw.
  const valueRef = useRef(value);
  useHighlight(hidden ? undefined : marker.range);

  const height = (multiline ? EDITOR_EXPANDED : EDITOR_COLLAPSED) + (mode === "edit" ? EDITOR_FOOTER : 0);

  // Place: 8 px above the selection (and above its marker when the editor would cover it), flipped
  // below when there is no room, inside the transcript's box.
  const scroller = transcriptRoot(doc, marker.range.startContainer);
  const bounds = scroller?.getBoundingClientRect();
  const clip = transcriptClip(doc, marker.range.startContainer);
  const boundLeft = bounds?.left ?? 0;
  const boundRight = bounds?.right ?? doc.defaultView?.innerWidth ?? 0;
  // The comment's words start where the selected words start (the field's 16 px inset), as Codex lines them up.
  const left = Math.min(
    Math.max(marker.selection.left - FIELD_INSET, boundLeft + GAP),
    boundRight - GAP - EDITOR_WIDTH,
  );
  const coversMarker = marker.x + HALF > left && marker.x - HALF < left + EDITOR_WIDTH;
  const spanTop = coversMarker ? Math.min(marker.selection.top, marker.y - HALF) : marker.selection.top;
  const spanBottom = marker.selection.bottom;
  let top = spanTop - GAP - height;
  if (top < clip.top + GAP && spanBottom + GAP + height <= clip.bottom - GAP) top = spanBottom + GAP;
  top = Math.max(clip.top + GAP, Math.min(top, clip.bottom - GAP - height));

  const close = () => {
    openAnnotationEditor(sessionId, undefined);
    annotationComposer(sessionId)?.focusPrompt();
  };
  const focusField = () => focusRoute(field.current, "person", "annotation editor: open or refocused by the person");
  const save = () => {
    setAnnotationComment(sessionId, annotation.id, valueRef.current);
    close();
  };
  const sendNow = () => {
    setAnnotationComment(sessionId, annotation.id, valueRef.current);
    const comment = valueRef.current.trim();
    const { annotation: _, ...rest } = annotation;
    const one = comment ? { ...rest, annotation: comment } : rest;
    // Dropped from the draft once the chat takes it; a refusal keeps it.
    annotationComposer(sessionId)?.send([one], () => removeAnnotation(sessionId, annotation.id));
    close();
  };
  const discard = () => {
    removeAnnotation(sessionId, annotation.id);
    annotationComposer(sessionId)?.focusPrompt();
  };
  const shake = () => {
    const node = frame.current;
    if (!node) return;
    node.removeAttribute("data-shake");
    void node.offsetWidth;
    node.setAttribute("data-shake", "");
    focusField();
  };

  useLayoutEffect(() => {
    focusField();
    const end = field.current?.value.length ?? 0;
    field.current?.setSelectionRange(end, end);
  }, [draft.focusTick]);

  // One line until the words pass the field's width (measured in its own font) or hold a break.
  useLayoutEffect(() => {
    const node = field.current;
    if (!node) return;
    if (value.includes("\n")) return setMultiline(true);
    const context = measureCanvas().getContext("2d");
    if (!context) return setMultiline(false);
    context.font = getComputedStyle(node).font;
    setMultiline(context.measureText(value).width > node.clientWidth);
  }, [value]);

  // Escape anywhere (no menu or dialog open) acts as it does in the field; a press outside keeps or
  // drops a new annotation by where it lands, and closes an opened one.
  useEffect(() => {
    const keyDown = (event: KeyboardEvent) => {
      if (event.key !== "Escape" || event.defaultPrevented || event.isComposing) return;
      if (doc.querySelector('[role="dialog"], [role="menu"], [role="listbox"]')) return;
      event.preventDefault();
      if (mode === "create") discard();
      else close();
    };
    const pointerDown = (event: PointerEvent) => {
      const target = event.target instanceof Element ? event.target : null;
      if (!target || frame.current?.contains(target)) return;
      // Another marker opens its own editor: an opened one just hands over, a new one with a comment
      // typed holds (its comment lives only here).
      const onMarker = target.closest(".cv-annotation-marker");
      if (mode === "edit") return onMarker ? undefined : close();
      if (valueRef.current.trim()) {
        // The press does nothing else: no click follows it (Send would take the annotation without
        // its unsaved comment).
        event.preventDefault();
        const swallow = (click: MouseEvent) => {
          click.preventDefault();
          click.stopPropagation();
        };
        doc.addEventListener("click", swallow, { capture: true, once: true });
        doc.defaultView?.setTimeout(() => doc.removeEventListener("click", swallow, true), 600);
        shake();
        return;
      }
      if (onMarker) return;
      const keeps = target.closest(".acpmux-composer-box, .acpmux-dock, .ui-popup, .acpmux-row.acpmux-assistant");
      if (keeps) openAnnotationEditor(sessionId, undefined);
      else removeAnnotation(sessionId, annotation.id);
    };
    doc.addEventListener("keydown", keyDown, true);
    doc.addEventListener("pointerdown", pointerDown, true);
    return () => {
      doc.removeEventListener("keydown", keyDown, true);
      doc.removeEventListener("pointerdown", pointerDown, true);
    };
  });

  const modifier = isMac ? "⌘" : "Ctrl+";
  const sending = commandHeld;
  return (
    <Surface
      role="card"
      ref={frame}
      className="cv-annotation-editor"
      data-mode={mode}
      style={{ left, top, width: EDITOR_WIDTH, height, visibility: hidden ? "hidden" : undefined }}
      // The entrance plays once: marked done, a shake after it never plays it again.
      onAnimationEnd={(event) => {
        if (event.animationName === "cv-annotation-editor-enter") event.currentTarget.setAttribute("data-entered", "");
        if (event.animationName === "cv-annotation-shake") event.currentTarget.removeAttribute("data-shake");
      }}
    >
      <div className="cv-annotation-editor__body" style={{ height: height - (mode === "edit" ? EDITOR_FOOTER : 0) }}>
        <textarea
          ref={field}
          className="cv-annotation-editor__field"
          data-multiline={multiline ? "" : undefined}
          data-mode={mode}
          value={value}
          rows={1}
          aria-label={t("annotation.noteLabel")}
          placeholder={t("annotation.placeholder")}
          onChange={(event) => {
            valueRef.current = event.target.value;
            setValue(event.target.value);
          }}
          onBlur={() => setCommandHeld(false)}
          onKeyUp={(event) => setCommandHeld(isMac ? event.metaKey : event.ctrlKey)}
          onKeyDown={(event) => {
            setCommandHeld(isMac ? event.metaKey : event.ctrlKey);
            if (event.nativeEvent.isComposing) return;
            if (event.key === "Enter" && !event.shiftKey) {
              event.preventDefault();
              if ((isMac ? event.metaKey : event.ctrlKey) && mode === "create") sendNow();
              else save();
            }
          }}
        />
        {mode === "create" ? (
          <Button
            bare
            className="cv-annotation-editor__submit"
            aria-label={sending ? t("annotation.send") : t("annotation.comment")}
            title={`${t("annotation.add")} ⏎  ·  ${t("annotation.send")} ${modifier}⏎`}
            onMouseDown={(event) => event.preventDefault()}
            onClick={() => (sending ? sendNow() : save())}
          >
            {sending ? <ArrowUpIcon /> : <Icon name="action.confirm" size={16} />}
          </Button>
        ) : null}
      </div>
      {mode === "edit" ? (
        <div className="cv-annotation-editor__footer">
          <Button
            bare
            className="cv-annotation-editor__delete"
            aria-label={t("annotation.delete")}
            title={t("annotation.delete")}
            onMouseDown={(event) => event.preventDefault()}
            onClick={discard}
          >
            <Icon name="action.delete" size={16} />
          </Button>
          <span className="cv-annotation-editor__spacer" />
          <Button
            bare
            className="cv-annotation-editor__cancel"
            onMouseDown={(event) => event.preventDefault()}
            onClick={close}
          >
            {t("annotation.cancel")}
          </Button>
          <Button
            bare
            className="cv-annotation-editor__save"
            onMouseDown={(event) => event.preventDefault()}
            onClick={save}
          >
            {t("annotation.save")}
          </Button>
        </div>
      ) : null}
    </Surface>
  );
}
