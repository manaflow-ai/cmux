// The transcript's annotation layer (annotationModel.ts): the shared overlay (annotations/
// AnnotationOverlay.tsx) on the agent's replies, with the chat's draft as its store. Mounted once per
// pane (App.tsx). Annotations from a viewer (a file) are in the same draft: the transcript draws no
// marker for them, since their words are not in it.
import { useT, type StringKey } from "../i18n";
import { readAttachments } from "../attachments";
import { videoLinks } from "./annotationVideos";
import { ATTACHMENT_LABELS } from "../composer/attachmentIntakeModel";
import { transcriptClip, transcriptRoot } from "../conversation/selectionReplyModel";
import {
  AnnotationOverlay,
  type AnnotationLabels,
  type AnnotationOverlayStore,
  type AnnotationSurface,
} from "../../../annotations/AnnotationOverlay";
import {
  addAnnotation,
  addAnnotationAttachments,
  removeAnnotationAttachment,
  annotationComposer,
  focusAnnotationEditor,
  openAnnotationEditor,
  removeAnnotation,
  setAnnotationComment,
  useAnnotationDraft,
  MAX_ANNOTATION_ATTACHMENTS,
  beginAnnotationRead,
  type AttachmentRefusal,
  type ResponseAnnotation,
  numberedAnnotations,
  useAnnotationNumberVersion,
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
  useAnnotationNumberVersion();
  const numberedDraft = { ...draft, annotations: numberedAnnotations(draft.annotations, sessionId) };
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
    attach: t("composer.attach"),
    removeAttachment: (name) => t(ATTACHMENT_LABELS.removeAttachment, { name }),
    reading: t("annotation.fileReading"),
    stillReading: t("annotation.stillReading"),
  };
  const session = sessionId ?? "";
  const store: AnnotationOverlayStore<ResponseAnnotation, SelectionCandidate> = {
    draft: numberedDraft,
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
    // Files on a comment are read as the composer reads its own (attachments.ts: its size and type
    // rules, images metadata-free), then kept within the draft's caps (Leo, 2026-12-12: "i also think
    // attachment support for the annotations should be doable").
    attach: (id, files) => readAnnotationFiles(session, id, files, t),
    detach: (id, attachmentId) => removeAnnotationAttachment(session, id, attachmentId),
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

// Outside the component: the React Compiler skips a component holding a try with no catch.
async function readAnnotationFiles(
  session: string,
  id: string,
  files: File[],
  t: ReturnType<typeof useT>,
): Promise<string | undefined> {
  // The composer's send waits for this read: a send in between would go without the files.
  const done = beginAnnotationRead(session);
  try {
    const composer = annotationComposer(session);
    // Videos are kept by their path, as in the composer; everything else is read as the composer reads it.
    const { links, rest } = await videoLinks(files, composer?.localPaths);
    const read = await readAttachments(rest, composer?.takesImages?.() ?? true);
    const errors = read.errors;
    const { added, refused, reasons, saved } = addAnnotationAttachments(session, id, [...links, ...read.attachments]);
    // Each cause says itself: the ten-file limit, the same file twice, the annotation deleted while the
    // file was read, a file too large for the draft's cap, a kind a comment does not keep.
    const why: Record<AttachmentRefusal, StringKey> = {
      limit: "annotation.fileLimit",
      duplicate: "annotation.fileDuplicate",
      gone: "annotation.fileGone",
      size: ATTACHMENT_LABELS.tooLarge,
      unsupported: ATTACHMENT_LABELS.unsupported,
    };
    const notes = [
      ...errors.map((error) => t(ATTACHMENT_LABELS[error.reason], { name: error.name })),
      ...refused.map((name, index) => t(why[reasons[index] ?? "size"], { name, count: MAX_ANNOTATION_ATTACHMENTS })),
    ];
    // Past what storage holds the files stay for this page only: said as they are added, not after a reload.
    if (added && !saved) notes.push(t("annotation.fileNotSaved"));
    return notes.length ? notes.join(" · ") : undefined;
  } finally {
    done();
  }
}
