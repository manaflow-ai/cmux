// Comments on a reply's words where the app alone draws the transcript: it draws their marks and the bar over selected words,
// and tells the page what is done with them; the draft, the numbers and the editor of a comment are the page's
// (annotations/AnnotationLayer.tsx, which draws nothing then).
import { useEffect, useEffectEvent, useLayoutEffect, useState } from "react";
import { createPortal } from "react-dom";
import { AnnotationEditor, type AnnotationLabels, type Placed } from "../../../annotations/AnnotationOverlay";
import { showAnnotationsWith } from "../annotations/annotationActions";
import { addAnnotation } from "../annotations/annotationModel";
import { useAnnotationStore } from "../annotations/useAnnotationStore";
import { useTranscriptReadOnly } from "../conversation/readOnly";
import { onMetalAnnotate, onMetalNote, onMetalNoteAside, onMetalNoted, type NoteAt } from "./asked";
import { toPage } from "./md/offsets";
import type { Noted } from "./notes";
import { useMetalOnly } from "./overTranscript";
import type { RowSource } from "./RowSource";
import "./AppNotes.css";

type Store = ReturnType<typeof useAnnotationStore>["store"];
type Annotation = Store["draft"]["annotations"][number];

/** The draft as the app is told of it. A file's comments are in its viewer. */
const notedOf = ({ draft }: Store, labels: AnnotationLabels, offers: boolean): Noted => ({
  add: offers ? labels.addToChat : "",
  list: draft.annotations.flatMap(({ id, number, where, source, text, annotation }) =>
    where
      ? []
      : [
          {
            id,
            n: `${number}`,
            label: labels.marker(number),
            source,
            words: text,
            ...(annotation && { text: annotation }),
            ...(draft.editing?.id === id && { open: true as const }),
          },
        ],
  ),
});

export function AppNotes({ source, sessionId }: { source: RowSource; sessionId: string | undefined }) {
  const only = useMetalOnly() && sessionId !== undefined;
  const readOnly = useTranscriptReadOnly();
  const { store, labels } = useAnnotationStore(sessionId);
  const { annotations, editing, focusTick } = store.draft;
  useLayoutEffect(() => source.note(only ? notedOf(store, labels, !readOnly) : undefined));
  useEffect(
    () =>
      only
        ? showAnnotationsWith(({ source: at, text }, flash) => source.show({ source: at, words: text, flash }))
        : undefined,
    [source, only],
  );
  const add = useEffectEvent((id: string, from: number, to: number, text: string) => {
    const messageId = id.replace(/:fold$/, "");
    const md = source.reply(messageId)?.md;
    const at = md && toPage(md, from, to);
    if (only && at) addAnnotation(sessionId, text, { messageId, ...at });
  });
  const press = useEffectEvent((id: string) => {
    if (!only) return;
    // focus-route: the open editor takes the keyboard itself when it is asked to.
    if (editing?.id === id) store.focus();
    else if (annotations.some((one) => one.id === id)) store.open({ id, mode: "edit" });
  });
  useEffect(() => onMetalAnnotate(({ id, from, to, text }) => add(id, from, to, text)), []);
  useEffect(() => onMetalNote((id) => press(id)), []);
  const annotation = only && editing ? annotations.find(({ id }) => id === editing.id) : undefined;
  if (!annotation || !editing || annotation.where) return null;
  return (
    <AppNote
      key={editing.id}
      store={store}
      labels={labels}
      annotation={annotation}
      mode={editing.mode}
      focusTick={focusTick}
    />
  );
}

/** Before the app has said where the words are. */
const NOWHERE: Omit<NoteAt, "id"> = {
  sel: [0, 0, 0, 0],
  mark: [0, 0],
  lines: [],
  band: [0, 0],
  side: [0, 0],
  origin: 0,
};
const boxOf = ([x, y, width, height]: NoteAt["sel"]) => new DOMRect(x, y, width, height);

/** What the editor asks of the transcript, where the app says it is. */
const surfaceOf = ({ band: [top, bottom], side: [left, right] }: Pick<NoteAt, "band" | "side">) => ({
  bounds: () => ({ left, right }),
  clip: () => ({ top, bottom }),
  keeps: (target: Element) => Boolean(target.closest(".acpmux-composer-box, .acpmux-dock")),
  presses: (run: (press: { marker?: string; keeps?: boolean }) => void) =>
    onMetalNoteAside(({ on, id = "" }) => run(on === "mark" ? { marker: id } : { keeps: on === "reply" })),
});

function AppNote({
  store,
  labels,
  annotation,
  mode,
  focusTick,
}: {
  store: Store;
  labels: AnnotationLabels;
  annotation: Annotation;
  mode: "create" | "edit";
  focusTick: number | undefined;
}) {
  const { id, number } = annotation;
  const [words] = useState(() => document.createRange());
  // Where they are, or were before they went out of sight: the editor stays as it is, with what was typed.
  const [{ at, shown }, setPlace] = useState<{ at?: NoteAt; shown: boolean }>({ shown: false });
  useEffect(
    () =>
      onMetalNoted((next) => {
        if (next && next.id !== id) return;
        setPlace((last) => ({ at: next ?? last.at, shown: next !== undefined }));
      }),
    [id],
  );
  const { sel, mark, lines, band, side, origin } = at ?? { id, ...NOWHERE };
  const placed: Placed = {
    id,
    number,
    x: mark[0],
    y: mark[1],
    selection: boxOf(sel),
    range: words,
    shown,
    near: lines.map(boxOf),
  };
  return createPortal(
    <div
      className="cv-annotation-layer metal-note"
      data-shown={shown ? "" : undefined}
      style={{ top: band[0], height: band[1] - band[0] }}
    >
      <div className="metal-note__words" style={{ top: origin - band[0] }}>
        <AnnotationEditor
          store={store}
          surface={surfaceOf({ band, side })}
          focusTick={focusTick}
          annotation={annotation}
          mode={mode}
          marker={placed}
          hidden={!shown}
          origin={at && { x: 0, y: origin }}
          doc={document}
          labels={labels}
        />
      </div>
    </div>,
    document.body,
  );
}
