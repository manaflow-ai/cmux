// How each chat on this Mac was started (Austin, 2026-12-03: "maybe we can make a hybrid mode that allows you to move to
// cloud and the other modes don't allow you to do that ... it would just be a local session that u can later send to the
// cloud and back"). A Hybrid chat starts here on Cloud's agent and model (the Cloud picker), so the Cloud machine runs
// the same setup and the chat can go up and come back. A This Mac chat starts on this Mac's own picker, whose agent or
// model the Cloud machine may not carry: Move to Cloud says Hybrid chats only instead of failing halfway.
//
// Kept in this origin's localStorage, which every agent page shares (lastNewChatPlace.ts), so Session Info and the
// composer of every pane read the same word. A chat with no record (started before this, or on Cloud) moves as before.
import { useSyncExternalStore } from "react";
import type { OffloadReasons } from "../environments";
import type { Translate } from "../i18n";

/// Hybrid's landing code on Auto's decision (App.tsx `decideAutoSend`): it went here without asking, and its arrival
/// line says nothing.
export const HYBRID_LANDING = "hybrid";

/// Where the chat started: This Mac's own picker, Hybrid (this Mac on Cloud's picker), or Auto (Cloud's picker too).
export type ChatStartMode = "local" | "hybrid" | "auto";

export type StartModeStore = {
  getItem(name: string): string | null;
  setItem(name: string, value: string): void;
};

const KEY = "cmux.agentPane.chatStartModes";
/// The newest records kept: a chat this old has long had its first move or none.
const LIMIT = 400;

function pageStore(): StartModeStore | undefined {
  try {
    return typeof localStorage === "undefined" ? undefined : localStorage;
  } catch {
    return undefined;
  }
}

type Records = [session: string, mode: ChatStartMode][];

function read(store: StartModeStore | undefined): Records {
  try {
    const value: unknown = JSON.parse(store?.getItem(KEY) ?? "[]");
    if (!Array.isArray(value)) return [];
    return value.filter(
      (entry): entry is [string, ChatStartMode] =>
        Array.isArray(entry) &&
        typeof entry[0] === "string" &&
        (entry[1] === "local" || entry[1] === "hybrid" || entry[1] === "auto"),
    );
  } catch {
    return [];
  }
}

const listeners = new Set<() => void>();
let version = 0;

/// Records how `session` started; the newest record wins and the oldest go past `LIMIT`.
export function rememberChatStart(
  session: string,
  mode: ChatStartMode,
  store: StartModeStore | undefined = pageStore(),
): void {
  if (!session) return;
  const records = read(store).filter(([id]) => id !== session);
  records.push([session, mode]);
  try {
    store?.setItem(KEY, JSON.stringify(records.slice(-LIMIT)));
  } catch {
    // A full or refused store: the chat moves as an unrecorded one does.
  }
  version += 1;
  for (const listener of listeners) listener();
}

/// How `session` started, or undefined when nothing recorded it.
export function chatStartMode(
  session: string | undefined,
  store: StartModeStore | undefined = pageStore(),
): ChatStartMode | undefined {
  if (!session) return undefined;
  for (const [id, mode] of read(store)) if (id === session) return mode;
  return undefined;
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  // Another page's write (Session Info, another pane) arrives as a storage event.
  const onStorage = (event: StorageEvent) => {
    if (event.key !== KEY) return;
    version += 1;
    listener();
  };
  if (typeof window !== "undefined") window.addEventListener("storage", onStorage);
  return () => {
    listeners.delete(listener);
    if (typeof window !== "undefined") window.removeEventListener("storage", onStorage);
  };
}

/// `session`'s start mode, read again when any page records one.
export function useChatStartMode(session: string | undefined): ChatStartMode | undefined {
  const readVersion = () => version;
  // Read again on each recorded start (`version`), on the server too (Session Info's static render).
  useSyncExternalStore(subscribe, readVersion, readVersion);
  return chatStartMode(session);
}

/// Whether Move to Cloud is closed to a chat that started this way: only a This Mac chat's is.
export function moveToCloudClosed(mode: ChatStartMode | undefined): boolean {
  return mode === "local";
}

/// The moves' reasons with Hybrid's gate: a This Mac chat's Move to Cloud says Hybrid chats only (unless the app already
/// refuses it for its own reason, which stays).
export function withHybridGate(reasons: OffloadReasons, mode: ChatStartMode | undefined, t: Translate): OffloadReasons {
  if (!moveToCloudClosed(mode) || reasons.move) return reasons;
  return { ...reasons, move: t("machineChip.hybridOnly") };
}
