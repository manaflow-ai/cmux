// The chat's side of viewer annotations: a viewer (the markdown page) makes an annotation, the app
// hands it to the chat that opened the file as the `annotations` host event, and it joins this chat's
// draft. Each time the draft's viewer annotations change (added, edited, removed, sent), the chat
// tells the app (`annotations.changed`), which shows them in every viewer of their file. The draft
// stays the one store.
import { useEffect, useRef } from "react";
import { postNative } from "../native";
import {
  annotationDraft,
  applyViewerAnnotation,
  viewerAnnotationChange,
  viewerAnnotations,
  type AnnotationDraft,
} from "./annotationModel";
import { sameJson } from "../../../sameJson";

let shownSession: string | undefined;

/** Tells the app `session`'s viewer annotations (`annotations.changed`). */
function report(session: string, list: ReturnType<typeof viewerAnnotations>) {
  void postNative("annotations.changed", { sessionId: session, annotations: list }).catch(() => undefined);
}

/** A host `annotations` event: applied to the draft of the chat it names (else the shown one), and
 *  reported back at once: a hidden chat page shows no session, so no layer would report it. */
export function receiveViewerAnnotation(value: unknown) {
  const named = (value as { sessionId?: unknown } | null)?.sessionId;
  const session = typeof named === "string" && named ? named : shownSession;
  const change = viewerAnnotationChange(value);
  if (!session || !change) return;
  applyViewerAnnotation(session, change);
  report(session, viewerAnnotations(annotationDraft(session), session));
}

/** Takes viewer annotations for `session` while it is shown, and reports its viewer annotations. */
export function useViewerAnnotationBridge(session: string | undefined, draft: AnnotationDraft) {
  useEffect(() => {
    if (!session) return;
    shownSession = session;
    return () => {
      if (shownSession === session) shownSession = undefined;
    };
  }, [session]);
  // What this layer last reported, per session: a layer that moves to another chat starts again.
  const reported = useRef<{ session: string; list: ReturnType<typeof viewerAnnotations> }>(undefined);
  useEffect(() => {
    if (!session) return;
    const list = viewerAnnotations(draft, session);
    const last = reported.current?.session === session ? reported.current.list : undefined;
    if (last !== undefined && ((list.length === 0 && last.length === 0) || sameJson(list, last))) return;
    // A chat with none never had any to report: it says nothing until it has one.
    if (last === undefined && !list.length) return;
    reported.current = { session, list };
    report(session, list);
  }, [session, draft]);
}
