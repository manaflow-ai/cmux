// The transcript's annotation layer (annotationModel.ts): the shared overlay (annotations/
// AnnotationOverlay.tsx) on the agent's replies, with the chat's draft as its store. Mounted once per
// pane (App.tsx). Annotations from a viewer (a file) are in the same draft: the transcript draws no
// marker for them, since their words are not in it. While the app alone draws the transcript, its comments are
// there (metalRows/AppNotes.tsx), and this layer draws nothing.
import { AnnotationOverlay, type AnnotationSurface } from "../../../annotations/AnnotationOverlay";
import { transcriptClip, transcriptRoot } from "../conversation/selectionReplyModel";
import { useMetalOnly } from "../metalRows/overTranscript";
import { useAnnotationDraft, type ResponseAnnotation } from "./annotationModel";
import { selectionCandidate, sourceRange, type SelectionCandidate } from "./textAnchor";
import { useAnnotationStore } from "./useAnnotationStore";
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
  const { store, labels } = useAnnotationStore(sessionId);
  useViewerAnnotationBridge(sessionId, useAnnotationDraft(sessionId));
  if (useMetalOnly()) return null;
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
