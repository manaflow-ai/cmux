// Annotations: comments on parts of the agent's replies, as the ChatGPT and Codex apps draw them
// (Lawrence, 2026-12-01: "we need annotations reply like how chatgpt/codex app does it", CMUX-1143).
// Selecting transcript text offers Comment beside Reply (SelectionReply.tsx); the comment is kept
// here, per chat, until the next send. The composer shows them as a numbered card over the prompt
// with an "N annotations" chip (AnnotationsCard.tsx), each editable and deletable, and the send puts
// them before the prompt as quoted context (annotationsPrompt), then clears them.
import { useSyncExternalStore } from "react";

export type Annotation = { id: string; text: string; comment: string };

const EMPTY: readonly Annotation[] = [];
const byChat = new Map<string, readonly Annotation[]>();
const listeners = new Set<() => void>();
let nextId = 1;

/// The chat new annotations go to: the pane's open chat (App.tsx), "" before one is open.
let activeChat = "";
export function setAnnotationChat(chat: string): void {
  activeChat = chat;
}

function emit() {
  for (const listener of listeners) listener();
}

function put(chat: string, list: readonly Annotation[]) {
  if (list.length) byChat.set(chat, list);
  else byChat.delete(chat);
  emit();
}

export function annotationsOf(chat: string): readonly Annotation[] {
  return byChat.get(chat) ?? EMPTY;
}

/// Adds a comment on `text` to the open chat; an empty selection or comment adds nothing.
export function addAnnotation(text: string, comment: string, chat = activeChat): Annotation | undefined {
  const quoted = text.trim();
  const said = comment.trim();
  if (!quoted || !said) return undefined;
  const made = { id: `a${nextId++}`, text: quoted, comment: said };
  put(chat, [...annotationsOf(chat), made]);
  return made;
}

export function editAnnotation(chat: string, id: string, comment: string): void {
  const said = comment.trim();
  if (!said) return removeAnnotation(chat, id);
  put(
    chat,
    annotationsOf(chat).map((one) => (one.id === id ? { ...one, comment: said } : one)),
  );
}

export function removeAnnotation(chat: string, id: string): void {
  put(
    chat,
    annotationsOf(chat).filter((one) => one.id !== id),
  );
}

export function clearAnnotations(chat: string): void {
  if (byChat.has(chat)) put(chat, EMPTY);
}

const subscribe = (listener: () => void) => {
  listeners.add(listener);
  return () => listeners.delete(listener);
};

export function useAnnotations(chat: string): readonly Annotation[] {
  return useSyncExternalStore(
    subscribe,
    () => annotationsOf(chat),
    () => annotationsOf(chat),
  );
}

/// The prompt as sent with its annotations: each a quote of the selected text and the comment on
/// it, numbered, before what the person typed. No annotations: the prompt as it is.
export function annotationsPrompt(prompt: string, list: readonly Annotation[]): string {
  if (!list.length) return prompt;
  const notes = list
    .map((one, index) => {
      const quote = one.text
        .split("\n")
        .map((line) => `> ${line}`)
        .join("\n");
      return `${index + 1}. On this part of your reply:\n${quote}\n\n${one.comment}`;
    })
    .join("\n\n");
  const head = `Comments on your reply:\n\n${notes}`;
  return prompt.trim() ? `${head}\n\n${prompt}` : head;
}
