// What Find in Chat looks for now, for the app's transcript (find.ts): told by ChatFindScope.tsx, which the row source does
// not stand under. Nothing is worked out here, so a page the app asks nothing of pays one assignment.
import type { ChatFind } from "../conversation/chatFind";

let now: ChatFind | undefined;
const listeners = new Set<() => void>();

export const findNow = (): ChatFind | undefined => now;

export function setFindNow(find: ChatFind | undefined): void {
  if (find === now) return;
  now = find;
  for (const listener of listeners) listener();
}

export function subscribeFindNow(listener: () => void): () => void {
  listeners.add(listener);
  return () => listeners.delete(listener);
}
