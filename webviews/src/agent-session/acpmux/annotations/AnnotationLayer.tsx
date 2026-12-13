// The transcript's annotation layer (annotationModel.ts): the shared overlay (annotations/
// AnnotationOverlay.tsx) on the agent's replies, with the chat's draft as its store. Mounted once per
// pane (App.tsx). Annotations from a viewer (a file) are in the same draft: the transcript draws no
// marker for them, since their words are not in it.
import { useT } from "../i18n";
import { transcriptClip, transcriptRoot } from "../conversation/selectionReplyModel";
import {
  AnnotationOverlay,
  type AnnotationLabels,
  type AnnotationOverlayStore,
  type AnnotationSurface,
} from "../../../annotations/AnnotationOverlay";
import {
  addAnnotation,
  annotationComposer,
  focusAnnotationEditor,
  openAnnotationEditor,
  removeAnnotation,
  setAnnotationComment,
  useAnnotationDraft,
  type ResponseAnnotation,
} from "./annotationModel";
import { selectionCandidate, sourceRange, type SelectionCandidate } from "./textAnchor";
import { useViewerAnnotationBridge } from "./viewerAnnotationBridge";

/** The agent's replies, as the overlay reads them. */
const transcriptSurface: AnnotationSurface<ResponseAnnotation, SelectionCandidate> = {
  candidate: selectionCandidate,
  range: (doc, annotation) => (annotation.where ? undefined : sourceRange(doc, annotation.source)),
  clip: (doc, node) => transcriptClip(doc, node),
  bounds: (doc, node) => {
    const box = transcriptRoot(doc, node)?.getBoundingClientRect();
    return { left: box?.left ?? 0, right: box?.right ?? doc.defaultView?.innerWidth ?? 0 };
  },
  watched: (doc) => {
    const root = transcriptRoot(doc, doc.querySelector(".acpmux-row")) ?? doc.querySelector(".acpmux-scroll");
    return { root, rows: "[data-row-id]", mounts: root?.querySelector(".acpmux-thread") ?? root };
  },
  keeps: (target) => Boolean(target.closest(".acpmux-composer-box, .acpmux-dock, .acpmux-row.acpmux-assistant")),
  scroller: (doc, node) => transcriptRoot(doc, node),
};

export function AnnotationLayer({ sessionId, doc = document }: { sessionId?: string; doc?: Document }) {
  const t = useT();
  const draft = useAnnotationDraft(sessionId);
  useViewerAnnotationBridge(sessionId, draft);
  const labels: AnnotationLabels = {
    addToChat: t("annotation.addToChat"),
    marker: (number) => t("annotation.markerLabel", { number }),
    note: t("annotation.noteLabel"),
    placeholder: t("annotation.placeholder"),
    send: t("annotation.send"),
    comment: t("annotation.comment"),
    add: t("annotation.add"),
    delete: t("annotation.delete"),
    cancel: t("annotation.cancel"),
    save: t("annotation.save"),
  };
  const session = sessionId ?? "";
  const store: AnnotationOverlayStore<ResponseAnnotation, SelectionCandidate> = {
    draft,
    add: (candidate) => void addAnnotation(session, candidate.text, candidate.source),
    setComment: (id, comment) => setAnnotationComment(session, id, comment),
    remove: (id) => removeAnnotation(session, id),
    open: (editing) => openAnnotationEditor(session, editing),
    focus: () => focusAnnotationEditor(session),
    send: (annotation, comment) => {
      const { annotation: _, ...rest } = annotation;
      const one = comment ? { ...rest, annotation: comment } : rest;
      // Dropped from the draft once the chat takes it; a refusal keeps it.
      annotationComposer(session)?.send([one], () => removeAnnotation(session, annotation.id));
    },
    closed: () => annotationComposer(session)?.focusPrompt(),
  };
  return (
    <AnnotationOverlay
      doc={doc}
      enabled={Boolean(sessionId)}
      surface={transcriptSurface}
      store={store}
      labels={labels}
    />
  );
}
