// Annotations in the markdown viewer (Lucas, 2026-12-03: every surface behaves and looks as a reply's
// annotations do): select words, "Add to chat", comment. The page keeps them until they are sent
// (Lucas, 2026-12-06: "for markdown we don't show them in the chat, we only send them"): the send dock,
// which spawns under the first one, or one annotation's Send hands them to a pane as one message. The
// shared overlay (annotations/AnnotationOverlay.tsx) draws it all.
import { useState } from "react";
import { AnnotationOverlay, type AnnotationLabels } from "../../annotations/AnnotationOverlay";
import type { Strings } from "../shared/i18n";
import { newViewerAnnotationId, useViewerOverlayStore } from "../../annotations/viewerAnnotationStore";
import { ViewerSendDock } from "../../annotations/ViewerSendDock";
import { useViewerSend } from "../../annotations/useViewerSend";
import { type FileAnnotation, fileAnnotations } from "./fileAnnotationStore";
import {
  markdownSurface,
  type MarkdownAnnotationCandidate,
  type MarkdownAnnotationHost,
} from "./markdownAnnotationSurface";
import { L } from "./strings";
import "../../annotations/viewerAnnotations.css";

export type { MarkdownAnnotationHost };

export function MarkdownAnnotations({ host, strings }: { host: MarkdownAnnotationHost; strings: Strings }) {
  // One surface for the page's life: the overlay places markers again when it changes.
  const [surface] = useState(() => markdownSurface(host));
  const store = useViewerOverlayStore<FileAnnotation, MarkdownAnnotationCandidate, string>(
    fileAnnotations,
    host.annotate,
    (candidate) => {
      const path = host.path();
      if (!path) return undefined;
      const lines = host.lines();
      return {
        id: newViewerAnnotationId(),
        text: candidate.text,
        source: { messageId: `file:${path}`, startOffset: candidate.startOffset, endOffset: candidate.endOffset },
        where: {
          kind: "file",
          path,
          ...(lines?.startLine ? { startLine: lines.startLine } : {}),
          ...(lines?.endLine ? { endLine: lines.endLine } : {}),
        },
      };
    },
  );

  const labels: AnnotationLabels = {
    addToChat: strings.t(L.annotationAddToChat),
    marker: (number) => strings.format(L.annotationMarker, String(number)),
    note: strings.t(L.annotationNote),
    placeholder: strings.t(L.annotationPlaceholder),
    send: strings.t(L.annotationSend),
    comment: strings.t(L.annotationComment),
    add: strings.t(L.annotationAdd),
    delete: strings.t(L.annotationDelete),
    cancel: strings.t(L.annotationCancel),
    save: strings.t(L.annotationSave),
  };
  const { overlayStore, dock } = useViewerSend({ store, surface, scroller: host.scroller, sendAll: host.sendAll });
  return (
    <>
      <AnnotationOverlay enabled surface={surface} store={overlayStore} labels={labels} />
      <ViewerSendDock
        {...dock}
        labels={{
          send: strings.t(L.annotationSend),
          sendTo: strings.t(L.annotationSendTo),
          count: (count) => strings.format(L.annotationCount, String(count)),
          move: strings.t(L.annotationMove),
          failed: strings.t(L.annotationSendFailed),
        }}
        loadTargets={host.sendTargets}
      />
    </>
  );
}
