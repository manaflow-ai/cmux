// The chat's draft as the store of a comment overlay, and the overlay's words in the pane's language: for the layer on the
// page's transcript (AnnotationLayer.tsx) and for the comments on the app's (metalRows/AppNotes.tsx).
import type { AnnotationLabels, AnnotationOverlayStore } from "../../../annotations/AnnotationOverlay";
import type { DroppedKind } from "../attachments";
import { ATTACHMENT_LABELS } from "../composer/attachmentIntakeModel";
import { useT, type StringKey } from "../i18n";
import { prepareAnnotationAttachments } from "./annotationAttachments";
import {
  addAnnotation,
  addAnnotationAttachments,
  annotationComposer,
  annotationDraft,
  annotationFilesReading,
  annotationReadsSettled,
  beginAnnotationRead,
  focusAnnotationEditor,
  MAX_ANNOTATION_ATTACHMENTS,
  numberedAnnotations,
  openAnnotationEditor,
  removeAnnotation,
  removeAnnotationAttachment,
  setAnnotationComment,
  useAnnotationDraft,
  useAnnotationNumberVersion,
  type AttachmentRefusal,
  type ResponseAnnotation,
} from "./annotationModel";
import type { SelectionCandidate } from "./textAnchor";

export type NumberedAnnotation = ReturnType<typeof numberedAnnotations>[number];

export function useAnnotationStore(sessionId: string | undefined): {
  store: AnnotationOverlayStore<NumberedAnnotation, SelectionCandidate>;
  labels: AnnotationLabels;
} {
  const t = useT();
  const draft = useAnnotationDraft(sessionId);
  useAnnotationNumberVersion();
  const numberedDraft = { ...draft, annotations: numberedAnnotations(draft.annotations, sessionId) };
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
  const store: AnnotationOverlayStore<NumberedAnnotation, SelectionCandidate> = {
    draft: numberedDraft,
    add: (candidate) => void addAnnotation(session, candidate.text, candidate.source),
    setComment: (id, comment) => setAnnotationComment(session, id, comment),
    remove: (id) => removeAnnotation(session, id),
    open: (editing) => openAnnotationEditor(session, editing),
    focus: () => focusAnnotationEditor(session),
    send: (annotation, comment) => {
      void sendAnnotation(session, annotation, comment);
    },
    closed: () => annotationComposer(session)?.focusPrompt(),
    // Files on a comment are prepared as the composer prepares its own (images, videos via localPaths /
    // upload, PDF and text), then kept within the draft's caps (Leo, 2026-12-12: "i also think
    // attachment support for the annotations should be doable").
    attach: (id, files, kind = "choose") => readAnnotationFiles(session, id, files, kind, t),
    detach: (id, attachmentId) => removeAnnotationAttachment(session, id, attachmentId),
  };
  return { store, labels };
}

async function sendAnnotation(session: string, annotation: ResponseAnnotation, comment: string) {
  let latest = annotation;
  if (annotationFilesReading(session) > 0) {
    await annotationReadsSettled(session);
    latest = annotationDraft(session).annotations.find((item) => item.id === annotation.id) ?? annotation;
  }
  const { annotation: _, ...rest } = latest;
  const one = comment ? { ...rest, annotation: comment } : rest;
  // Dropped from the draft once the chat takes it; a refusal keeps it.
  annotationComposer(session)?.send([one], () => removeAnnotation(session, latest.id));
}

// Outside the component: the React Compiler skips a component holding a try with no catch.
async function readAnnotationFiles(
  session: string,
  id: string,
  files: File[],
  kind: DroppedKind,
  t: ReturnType<typeof useT>,
): Promise<string | undefined> {
  // The composer's send waits for this read: a send in between would go without the files.
  const done = beginAnnotationRead(session);
  try {
    const composer = annotationComposer(session);
    const {
      attachments,
      errors,
      notes: intakeNotes,
    } = await prepareAnnotationAttachments(files, {
      kind,
      takesImages: composer?.takesImages?.() ?? true,
      localPaths: composer?.localPaths,
      upload: composer?.upload,
      gestureAt: Date.now(),
    });
    const { added, refused, reasons, saved } = addAnnotationAttachments(session, id, attachments);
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
      ...intakeNotes,
      ...refused.map((name, index) => t(why[reasons[index] ?? "size"], { name, count: MAX_ANNOTATION_ATTACHMENTS })),
    ];
    // Past what storage holds the files stay for this page only: said as they are added, not after a reload.
    if (added && !saved) notes.push(t("annotation.fileNotSaved"));
    return notes.length ? notes.join(" · ") : undefined;
  } finally {
    done();
  }
}
