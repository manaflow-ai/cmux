// The transcript's annotation layer (annotationModel.ts): the shared overlay (annotations/
// AnnotationOverlay.tsx) on the agent's replies, with the chat's draft as its store. Mounted once per
// pane (App.tsx). Annotations from a viewer (a file) are in the same draft: the transcript draws no
// marker for them, since their words are not in it.
import { useEffect, useState } from "react";
import { lazyChunk } from "../../../lazyChunk";
import { useT } from "../i18n";
import { readAttachments } from "../attachments";
import { ATTACHMENT_LABELS } from "../composer/attachmentIntakeModel";
import { COMPOSER_LABELS } from "../composerModel";
import { transcriptClip, transcriptRoot } from "../conversation/selectionReplyModel";
import type {
  AnnotationLabels,
  AnnotationOverlayStore,
  AnnotationSurface,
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
  numberedAnnotations,
  useAnnotationNumberVersion,
  useAnnotationDraft,
  type ResponseAnnotation,
} from "./annotationModel";
import { selectionCandidate, sourceRange, type SelectionCandidate } from "./textAnchor";
import { useViewerAnnotationBridge } from "./viewerAnnotationBridge";

type AnnotationOverlayModule = typeof import("../../../annotations/AnnotationOverlay");
let overlayModule: AnnotationOverlayModule | undefined;
let overlayLoad: Promise<AnnotationOverlayModule> | undefined;

/** Fetches the response annotation overlay chunk once; resolves to it. */
export const loadAnnotationOverlay = lazyChunk((): Promise<AnnotationOverlayModule> => {
  overlayLoad ??= import("../../../annotations/AnnotationOverlay").then(
    (module) => (overlayModule = module),
    (error: unknown) => {
      overlayLoad = undefined;
      throw error;
    },
  );
  return overlayLoad;
});

let overlayIdleLoad: Promise<AnnotationOverlayModule> | undefined;
function loadAnnotationOverlayWhenIdle(): Promise<AnnotationOverlayModule> {
  overlayIdleLoad ??= new Promise<void>((resolve) => {
    if (typeof requestIdleCallback === "function") requestIdleCallback(() => resolve(), { timeout: 2000 });
    else setTimeout(resolve, 0);
  })
    .then(loadAnnotationOverlay)
    .catch((error: unknown) => {
      overlayIdleLoad = undefined;
      throw error;
    });
  return overlayIdleLoad;
}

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
  const [overlay, setOverlay] = useState(overlayModule);
  const wanted = Boolean(sessionId) && (draft.annotations.length > 0 || draft.editing !== undefined);
  useEffect(() => {
    if (overlay || !sessionId) return;
    let live = true;
    const loadNow = () => {
      void loadAnnotationOverlay().then(
        (loaded) => live && setOverlay(() => loaded),
        () => undefined,
      );
    };
    if (wanted) {
      loadNow();
    } else {
      void loadAnnotationOverlayWhenIdle().then(
        (loaded) => live && setOverlay(() => loaded),
        () => undefined,
      );
      doc.addEventListener("pointerup", loadNow, { once: true, passive: true });
      doc.addEventListener("selectionchange", loadNow, { once: true });
    }
    return () => {
      live = false;
      doc.removeEventListener("pointerup", loadNow);
      doc.removeEventListener("selectionchange", loadNow);
    };
  }, [doc, overlay, sessionId, wanted]);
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
    attach: t(COMPOSER_LABELS.attachFiles),
    removeAttachment: (name) => t(ATTACHMENT_LABELS.removeAttachment, { name }),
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
    attach: async (id, files) => {
      const { attachments, errors } = await readAttachments(
        files,
        annotationComposer(session)?.takesImages?.() ?? true,
      );
      const { refused } = addAnnotationAttachments(session, id, attachments);
      const notes = [
        ...errors.map((error) => t(ATTACHMENT_LABELS[error.reason], { name: error.name })),
        ...refused.map((name) => t(ATTACHMENT_LABELS.tooLarge, { name })),
      ];
      return notes.length ? notes.join(" · ") : undefined;
    },
    detach: (id, attachmentId) => removeAnnotationAttachment(session, id, attachmentId),
  };
  const Overlay = overlay?.AnnotationOverlay;
  if (!Overlay) return null;
  return <Overlay doc={doc} enabled={Boolean(sessionId)} surface={transcriptSurface} store={store} labels={labels} />;
}
