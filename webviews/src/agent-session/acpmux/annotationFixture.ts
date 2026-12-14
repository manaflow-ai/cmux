// Deterministic response-annotation rows for the capture scenes registered by
// CaptureSceneRegistry.swift. These rows use the same prompt encoding and
// citation directives as a live chat, so the transcript exercises the real
// chip, hover card and reply-marker paths.
import {
  annotationsBlock,
  markAnnotationAnswered,
  rememberSentAnnotations,
  resetAnnotationStore,
  trackSentAnnotations,
  withAnnotations,
  type ResponseAnnotation,
} from "./annotations/annotationModel";
import type { AcpmuxRow } from "./model";

const SESSION = "annotation-capture";

function source(messageId: string, text: string) {
  return { messageId, startOffset: 0, endOffset: text.length };
}

function annotation(id: string, messageId: string, text: string): ResponseAnnotation {
  return { id, text, source: source(messageId, text) };
}

function userRow(id: string, at: number, item: ResponseAnnotation, session: string, words: string): AcpmuxRow {
  return {
    id,
    version: 1,
    at,
    kind: "user",
    text: withAnnotations(words, [item], session),
  };
}

function replyRow(at: number, items: readonly ResponseAnnotation[]): AcpmuxRow {
  const citations = items.map((item, index) => `:cmux-annotation{index="${index + 1}" id="${item.id}"}`).join(" ");
  return {
    id: "annotation-reset-reply",
    version: 1,
    at,
    kind: "assistant",
    text: `I addressed each annotation ${citations}`,
  };
}

/** Rows for a named annotation capture scene. */
export function annotationRows(fixture: string, at: number, sessionId?: string): AcpmuxRow[] {
  const session = sessionId || SESSION;
  resetAnnotationStore();

  if (fixture === "annotations-numbered") {
    return [1, 2, 3].map((number) => {
      const id = `annotation-numbered-${number}`;
      const item = annotation(id, `annotation-numbered-user-${number}`, `selected text ${number}`);
      const row = userRow(item.source.messageId, at + (number - 1) * 4_000, item, session, `Review item ${number}`);
      trackSentAnnotations(session, [item]);
      return row;
    });
  }

  const items = [1, 2, 3].map((number) =>
    annotation(`annotation-reset-${number}`, `annotation-reset-user-${number}`, `selected text ${number}`),
  );
  const initial = items.map((item, index) => {
    const row = userRow(item.source.messageId, at + index * 4_000, item, session, `Review item ${index + 1}`);
    trackSentAnnotations(session, [item]);
    return row;
  });

  if (fixture === "annotation-single-hover") {
    return [initial[0]!];
  }

  // Build the new prompt while the cited sequence is empty, so the agent sees
  // its index reset to one. Restore the sent sequence afterward so the real
  // reply markers can resolve and remove the cited items when they render.
  items.forEach((item, index) => markAnnotationAnswered(index + 1, item.id));
  const next = annotation("annotation-reset-next", "annotation-reset-next-user", "new selected text");
  const nextRow = userRow(next.source.messageId, at + 16_000, next, session, "Review the next item");
  rememberSentAnnotations(items);
  trackSentAnnotations(session, [next]);

  return [...initial, replyRow(at + 12_000, items), nextRow];
}

/** The single-annotation block is useful to fixtures that inspect the prompt encoding. */
export function singleAnnotationBlock(sessionId?: string): string {
  const session = sessionId || SESSION;
  const item = annotation("annotation-single", "annotation-single-user", "one selected sentence");
  return annotationsBlock([item], session);
}
