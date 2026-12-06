// The dev build cards' live state (DevBuildCard.tsx). The app watches each build through the dev build opener and
// pushes every change (`devBuilds`, CmuxNextAgentPane AgentPaneDevBuilds): nothing here polls. The cards on the page
// say which builds they show (`devBuild.watch {tags}`), once per change of that set, newest card first; the answer
// carries the state now.
import { useSyncExternalStore } from "react";
import { callChipHost } from "../chips/host";
import { type DevBuildState, parseDevBuilds } from "./devBuildCardModel";

/** Most tags one watch names (the app keeps as many, AgentPaneDevBuilds.maximumTags). */
const MAX_TAGS = 16;

let builds = new Map<string, DevBuildState>();
const listeners = new Set<() => void>();

/** Applies a push or a watch answer: `{tag: state | null}`. Other tags keep their state. */
export function setDevBuilds(value: unknown): void {
  const changes = parseDevBuilds(value);
  if (!changes.size) return;
  const next = new Map(builds);
  for (const [tag, state] of changes) {
    if (state) next.set(tag, state);
    else next.delete(tag);
  }
  builds = next;
  for (const listener of listeners) listener();
}

export function devBuild(tag: string): DevBuildState | undefined {
  return builds.get(tag);
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}

/** One build's state; re-renders only when that build's state object changes. */
export function useDevBuild(tag: string): DevBuildState | undefined {
  const read = () => builds.get(tag);
  return useSyncExternalStore(subscribe, read, read);
}

// Mounted cards by tag, in the order first mounted (a Map keeps it); the newest is asked for first.
const shown = new Map<string, number>();
let queued = false;
let sent = "";

function flush(): void {
  queued = false;
  const tags = [...shown.keys()].reverse().slice(0, MAX_TAGS);
  const key = tags.join("\n");
  if (key === sent) return;
  sent = key;
  void callChipHost("devBuild.watch", { tags }).then((reply) => {
    const answered = reply && typeof reply === "object" ? (reply as { builds?: unknown }).builds : undefined;
    if (answered && typeof answered === "object") return setDevBuilds(answered);
    // No answer (the app was not ready, or refused): the next mount or release asks again.
    if (sent === key) sent = "";
  });
}

function schedule(): void {
  if (queued) return;
  queued = true;
  // Every card mounted in one render asks once.
  queueMicrotask(flush);
}

/** A card shows `tag` until the returned release runs. */
export function watchDevBuild(tag: string): () => void {
  const count = shown.get(tag) ?? 0;
  if (count === 0) {
    shown.set(tag, 1);
    schedule();
  } else {
    shown.set(tag, count + 1);
  }
  let released = false;
  return () => {
    if (released) return;
    released = true;
    const left = (shown.get(tag) ?? 1) - 1;
    if (left > 0) return void shown.set(tag, left);
    shown.delete(tag);
    schedule();
  };
}

/** Tests: no state, no cards, nothing asked. */
export function resetDevBuilds(): void {
  builds = new Map();
  shown.clear();
  queued = false;
  sent = "";
  for (const listener of listeners) listener();
}
