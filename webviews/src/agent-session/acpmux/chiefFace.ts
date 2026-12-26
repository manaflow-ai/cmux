// A Chief as an agent chat draws it (manaflow-ai/cmux#27914): a message a Chief's turn sent this
// chat names the Chief by its participant id (acpmux `fromChief`), and its line shows the name and
// avatar the sidebar and Home show for that Chief, never the turn's session name
// (`optchat-<home>-<n>`) with a robot. The host answers `chief.face {chief}` with `name`, and `src`
// (a small data URL) or `text` (a text avatar: letters or an emoji) (HomeService.agentPageFace).
// An answer is kept for the page; a failed or empty one (an older host, the page not yet connected,
// Home not read yet) is not.
import { useEffect, useSyncExternalStore } from "react";
import { useTranscriptReadOnly } from "./conversation/readOnly";
import { postNative } from "./native";

type Call = (method: string, params: Record<string, unknown>) => Promise<unknown>;
let call: Call = postNative;

/// What the page draws for a Chief: its name, and its picture or its text avatar.
export type ChiefFace = { name?: string; src?: string; text?: string };

export const MAX_CHIEF_FACES = 128;
const faces = new Map<string, ChiefFace>();
const pending = new Map<string, Promise<ChiefFace | undefined>>();
const listeners = new Set<() => void>();
/// How many mounted components currently draw each Chief: protects displayed Chiefs from LRU eviction.
const drawn = new Map<string, number>();

/// Tests replace the host; replacing it forgets every answer.
export function setChiefFaceHost(next: Call | undefined): void {
  call = next ?? postNative;
  faces.clear();
  pending.clear();
  drawn.clear();
}

function trimFaces(keep?: string): void {
  if (faces.size <= MAX_CHIEF_FACES) return;
  for (const key of faces.keys()) {
    if (faces.size <= MAX_CHIEF_FACES) break;
    if (key === keep || drawn.has(key) || pending.has(key)) continue;
    faces.delete(key);
  }
}

/// Marks Chief `chief` as currently drawn until the returned cleanup runs (exported for tests).
export function drawChiefFace(chief: string): () => void {
  drawn.set(chief, (drawn.get(chief) ?? 0) + 1);
  return () => {
    const left = (drawn.get(chief) ?? 1) - 1;
    if (left > 0) drawn.set(chief, left);
    else {
      drawn.delete(chief);
      trimFaces();
    }
  };
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => {
    listeners.delete(listener);
  };
}

function face(reply: unknown): ChiefFace {
  const value = (reply ?? {}) as Record<string, unknown>;
  const text = (key: string) => (typeof value[key] === "string" && (value[key] as string).trim()) || undefined;
  const src = text("src");
  return {
    ...(text("name") && { name: text("name") }),
    ...(src?.startsWith("data:image/") && { src }),
    ...(text("text") && { text: text("text") }),
  };
}

/// Asks the host for Chief `chief`'s face once at a time (exported for tests).
export function loadChiefFace(chief: string): Promise<ChiefFace | undefined> {
  const started = pending.get(chief);
  if (started) return started;
  const request = Promise.resolve()
    .then(() => call("chief.face", { chief }))
    .then(
      (reply) => {
        const value = face(reply);
        // An empty answer (Home not read yet, a Chief this Mac does not know) is not kept: the next
        // line that draws the Chief asks again.
        if (Object.keys(value).length === 0) return undefined;
        faces.delete(chief);
        faces.set(chief, value);
        trimFaces(chief);
        for (const listener of listeners) listener();
        return value;
      },
      () => undefined,
    )
    .finally(() => {
      if (pending.get(chief) === request) pending.delete(chief);
      trimFaces();
    });
  pending.set(chief, request);
  return request;
}

/// Chief `chief`'s face once the host answers; undefined before then, and for no Chief.
/// A read-only transcript (a shared chat's guest) asks the host nothing: the line keeps its plain name.
export function useChiefFace(chief: string | undefined): ChiefFace | undefined {
  const readOnly = useTranscriptReadOnly();
  const value = useSyncExternalStore(subscribe, () => (chief && !readOnly ? faces.get(chief) : undefined));
  useEffect(() => (chief && !readOnly ? drawChiefFace(chief) : undefined), [chief, readOnly]);
  useEffect(() => {
    if (chief && !readOnly && !faces.has(chief)) void loadChiefFace(chief);
  }, [chief, readOnly]);
  return value;
}
