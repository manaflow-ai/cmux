// The transcript's annotation layer (annotationModel.ts): the shared overlay (annotations/
// AnnotationOverlay.tsx) on the agent's replies, with the chat's draft as its store. Mounted once per
// pane (App.tsx). Annotations from a viewer (a file) are in the same draft: the transcript draws no
// marker for them, since their words are not in it.
import { useT, type StringKey } from "../i18n";
import type { DroppedKind } from "../attachments";
import { prepareAnnotationAttachments } from "./annotationAttachments";
import { ATTACHMENT_LABELS } from "../composer/attachmentIntakeModel";
import { transcriptClip, transcriptRoot } from "../conversation/selectionReplyModel";
import { useEffect, useState } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import type {
  AnnotationLabels,
  AnnotationOverlayStore,
  AnnotationSurface,
} from "../../../annotations/AnnotationOverlay";
import { loadAnnotationOverlay, loadedAnnotationOverlay } from "../lazyAgentPaneChunks";
import {
  addAnnotation,
  addAnnotationAttachments,
  removeAnnotationAttachment,
  annotationComposer,
  annotationDraft,
  annotationFilesReading,
  annotationReadsSettled,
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
  // Anchor inside .acpmux-thread (not just .acpmux-scroll) so markers, toolbar, and editor ride
  // both native scrolling and VirtualTranscript's compositor `translate` animations (composer
  // newlines, composer hat/dock resizes, send glides) without detaching from their words.
  scroller: (doc, node) => {
    const root = transcriptRoot(doc, node);
    return root?.querySelector(".acpmux-thread") ?? root;
  },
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
      void sendAnnotation(session, annotation, comment);
    },
    closed: () => annotationComposer(session)?.focusPrompt(),
    // Files on a comment are prepared as the composer prepares its own (images, videos via localPaths /
    // upload, PDF and text), then kept within the draft's caps (Leo, 2026-12-12: "i also think
    // attachment support for the annotations should be doable").
    attach: (id, files, kind = "choose") => readAnnotationFiles(session, id, files, kind, t),
    detach: (id, attachmentId) => removeAnnotationAttachment(session, id, attachmentId),
  };
  const [overlayMod, setOverlayMod] = useState(loadedAnnotationOverlay);
  const needsOverlay =
    Boolean(sessionId) && (numberedDraft.annotations.length > 0 || numberedDraft.editing !== undefined);
  useEffect(() => {
    if (overlayMod || !sessionId) return;
    let live = true;
    const loadNow = () => {
      void loadAnnotationOverlay().then(
        (loaded) => {
          if (live) setOverlayMod(() => loaded);
        },
        () => undefined,
      );
    };
    if (needsOverlay) {
      loadNow();
      return () => {
        live = false;
      };
    }
    let bound = false;
    let triggered = false;
    let stopVisibility: (() => void) | undefined;
    const unbindSelection = () => {
      if (!bound) return;
      doc.removeEventListener("selectionchange", onSelectionChange);
      bound = false;
    };
    const onSelectionChange = () => {
      if (triggered || !live) return;
      const sel = doc.getSelection?.();
      if (sel && !sel.isCollapsed) {
        triggered = true;
        unbindSelection();
        stopVisibility?.();
        stopVisibility = undefined;
        loadNow();
      }
    };
    const syncVisibility = () => {
      if (triggered || !live) return;
      if (isPageHidden(doc)) {
        unbindSelection();
        return;
      }
      if (!bound) {
        doc.addEventListener("selectionchange", onSelectionChange);
        bound = true;
      }
      onSelectionChange();
    };
    stopVisibility = onPageVisibilityChange(syncVisibility, doc);
    syncVisibility();
    return () => {
      live = false;
      stopVisibility?.();
      stopVisibility = undefined;
      unbindSelection();
    };
  }, [overlayMod, sessionId, needsOverlay, doc]);
  if (!overlayMod) return null;
  const AnnotationOverlay = overlayMod.AnnotationOverlay;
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

const ATTACHMENT_REFUSAL_WHY: Record<AttachmentRefusal, StringKey> = {
  limit: "annotation.fileLimit",
  duplicate: "annotation.fileDuplicate",
  gone: "annotation.fileGone",
  size: ATTACHMENT_LABELS.tooLarge,
  unsupported: ATTACHMENT_LABELS.unsupported,
};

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
    const notes: string[] = [];
    for (let i = 0; i < errors.length; i += 1) {
      const error = errors[i]!;
      notes.push(t(ATTACHMENT_LABELS[error.reason], { name: error.name }));
    }
    for (let i = 0; i < intakeNotes.length; i += 1) notes.push(intakeNotes[i]!);
    for (let i = 0; i < refused.length; i += 1) {
      notes.push(
        t(ATTACHMENT_REFUSAL_WHY[reasons[i] ?? "size"], { name: refused[i]!, count: MAX_ANNOTATION_ATTACHMENTS }),
      );
    }
    // Past what storage holds the files stay for this page only: said as they are added, not after a reload.
    if (added && !saved) notes.push(t("annotation.fileNotSaved"));
    return notes.length ? notes.join(" · ") : undefined;
  } finally {
    done();
  }
}
