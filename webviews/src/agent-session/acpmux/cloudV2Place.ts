/// Cloud v2 (cloudV2.ts) as a chat's place: what Session Info's machine row reads and runs when the bridge, not the
/// app, moves chats. The app's `pane.tabState` `place` knows nothing of a bridge chat (to the app it is a chat of a
/// local harness), so with Cloud v2 on the row's state is drawn from the bridge's word (`_meta["cmux.cloud"]`
/// `moved`) and the move the page runs (cloudV2Moves.ts `cloudV2Offload`), and its picks go to the bridge.
/// A move shows here and nowhere else, as the app's own does (cmux#74299): no toast, no card over the composer.
/// Off (no mover set, or its `on` false) every reader gets the app's state back unchanged.

import { useSyncExternalStore } from "react";
import type { CloudV2Meta } from "./cloudV2Moves";
import type { OffloadKind } from "./environments";
import type { MoveView, PlaceMode, PlaceState } from "./place/placeModel";

/// A move the page runs for a chat, or its failed end (kept until the next move of that chat).
export type CloudV2MoveNow = {
  kind: OffloadKind;
  state: "moving" | "failed";
  startedMs: number;
  /// The bridge's refusal: its code (`conflict`, `busy`, ...), its words and the files a conflict names.
  code?: string;
  message?: string;
  files?: readonly string[];
};

/// What the page knows of a chat for its place: whether it is the bridge's, whether it runs on a remote/SSH/Cloud
/// machine outside the bridge, and the bridge's word of a moved chat.
export type CloudV2Chat = {
  onBridge: boolean;
  /// True when the chat runs on a remote/Cloud/SSH machine rather than this computer. A non-bridge remote chat
  /// must never be overwritten to `{ mode: "local", at: "local" }` by Cloud v2's local-chat fallback.
  remote?: boolean | undefined;
  moved?: { place: "local" | "cloud"; policy: "here" | "auto" | "cloud" } | undefined;
};

/// The moves the page can run (App.tsx sets it).
export type CloudV2Mover = {
  /// Cloud v2 is on.
  on(): boolean;
  /// Move to Cloud or Bring Back for `session`; false when the move is not Cloud v2's (the app's runs then).
  move(kind: OffloadKind, session: string): Promise<boolean>;
  /// AutoCloud for a moved chat: `auto`, or back to a fixed place.
  policy(session: string, policy: "here" | "auto" | "cloud"): Promise<CloudV2Meta | undefined>;
};

/// Maximum sessions retained in `chats` and `moves` (LRU) so long-lived sessions stay bounded.
export const MAX_CLOUD_V2_SESSIONS = 256;
const moves = new Map<string, CloudV2MoveNow>();
const chats = new Map<string, CloudV2Chat>();
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
let mover: CloudV2Mover | undefined;
let version = 0;

function changed() {
  version += 1;
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = [...listeners];
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
}

export function setCloudV2Mover(next: CloudV2Mover | undefined): void {
  if (mover === next) return;
  mover = next;
  changed();
}

/// The mover while Cloud v2 is on; none otherwise.
export function cloudV2Mover(): CloudV2Mover | undefined {
  return mover?.on() ? mover : undefined;
}

export function setCloudV2Move(session: string, move: CloudV2MoveNow | undefined): void {
  if (move) {
    moves.delete(session);
    moves.set(session, move);
    if (moves.size > MAX_CLOUD_V2_SESSIONS) {
      // Never evict an active in-flight move; evict oldest settled/failed entries first.
      for (const [key, entry] of moves) {
        if (moves.size <= MAX_CLOUD_V2_SESSIONS) break;
        if (entry.state !== "moving") moves.delete(key);
      }
    }
  } else if (!moves.delete(session)) return;
  changed();
}

export function cloudV2MoveOf(session: string): CloudV2MoveNow | undefined {
  const entry = moves.get(session);
  if (!entry) return undefined;
  moves.delete(session);
  moves.set(session, entry);
  return entry;
}

export function setCloudV2Chat(session: string, chat: CloudV2Chat): void {
  const was = chats.get(session);
  if (
    was &&
    was.onBridge === chat.onBridge &&
    was.moved?.place === chat.moved?.place &&
    was.moved?.policy === chat.moved?.policy
  ) {
    chats.delete(session);
    chats.set(session, was);
    return;
  }
  chats.delete(session);
  chats.set(session, chat);
  while (chats.size > MAX_CLOUD_V2_SESSIONS) {
    const oldest = chats.keys().next().value;
    if (oldest === undefined) break;
    chats.delete(oldest);
  }
  changed();
}

/// Tests only.
export function resetCloudV2Place(): void {
  moves.clear();
  chats.clear();
  mover = undefined;
  changed();
}

/// Tests only: current bounded cache sizes.
export const cloudV2PlaceCacheSizesForTests = (): { moves: number; chats: number } => ({
  moves: moves.size,
  chats: chats.size,
});

const POLICY_MODE = { here: "local", cloud: "cloud", auto: "auto" } as const satisfies Record<string, PlaceMode>;

/// A conflict's files as a person reads them: the first few by name, then how many more.
export const CONFLICT_FILES_SHOWN = 5;

/// The failed move's reason in one line: the bridge's words, then the files a conflict names, the first few by
/// name and the rest as a count (`a.txt, b.txt +3`: a number, so it needs no translation).
type Mutable<T> = { -readonly [K in keyof T]: T[K] };
const TRAILING_PUNCT_RE = /[.:]$/;

export function cloudV2MoveReason(move: Pick<CloudV2MoveNow, "message" | "files">): string | undefined {
  const files = move.files;
  let list = "";
  if (files && files.length > 0) {
    const end = files.length < CONFLICT_FILES_SHOWN ? files.length : CONFLICT_FILES_SHOWN;
    let shown = files[0]!;
    for (let i = 1; i < end; i += 1) shown += `, ${files[i]!}`;
    const rest = files.length - CONFLICT_FILES_SHOWN;
    list = rest > 0 ? `${shown} +${rest}` : shown;
  }
  const message = move.message ? move.message.trim().replace(TRAILING_PUNCT_RE, "") : "";
  if (message && list) return `${message}: ${list}`;
  if (message) return message;
  return list || undefined;
}

/// The page's move as the app's `MoveView`, so the machine row draws it with the rows it has: Moving while it runs,
/// the reason and Retry once it failed. It has no steps and no Cancel (the bridge's move cannot be stopped).
export function cloudV2MoveView(
  session: string,
  move: CloudV2MoveNow,
  reason: string | undefined,
  now: number,
): MoveView {
  const toCloud = move.kind === "move";
  const out: Mutable<MoveView> = {
    session,
    direction: toCloud ? "toCloud" : "toLocal",
    trigger: "person",
    from: "",
    to: "",
    state: move.state,
    step: "sync",
    stepIndex: 0,
    stepCount: 0,
    startedMs: move.startedMs,
    elapsedMs: Math.max(0, now - move.startedMs),
    budgetMs: 0,
    overBudget: false,
    canCancel: false,
    finishing: false,
    runsAt: toCloud ? "local" : "cloud",
    carries: [],
    interruptsTurn: false,
    canRetry: move.state === "failed",
  };
  if (reason) out.reason = reason;
  return out;
}

/// The chat's place with Cloud v2 on. A bridge chat is in Cloud unless the bridge says it came back; it offers Local
/// and Cloud only when it has a face on this computer (a chat started in Cloud stays there), and AutoCloud for a moved
/// chat. A chat of this computer offers Local and Cloud: picking Cloud is the move. The app's plan gate, Keep
/// Running and hybrid start are the app's Cloud's and are not carried.
export function cloudV2PlaceState(
  place: PlaceState | undefined,
  session: string,
  chat: CloudV2Chat | undefined,
  move: CloudV2MoveNow | undefined,
  options: { lab: boolean; now?: number },
): PlaceState | undefined {
  const view = move ? cloudV2MoveView(session, move, cloudV2MoveReason(move), options.now ?? Date.now()) : undefined;
  if (chat?.onBridge) {
    const moved = chat.moved;
    // `lab` remains in the options shape for older callers. AutoCloud is now a normal Cloud placement choice.
    const modes: PlaceMode[] = moved ? ["local", "cloud", "auto"] : [];
    const policy = moved ? POLICY_MODE[moved.policy] : "cloud";
    const out: Mutable<PlaceState> = {
      mode: policy,
      at: moved?.place ?? "cloud",
      modes,
    };
    if (view) out.move = view;
    return out;
  }
  // A chat of this computer: the app's own state without its Cloud's gate, and never its AutoCloud (the bridge
  // has none for a chat it has not moved).
  const out: Mutable<PlaceState> = {
    mode: "local",
    at: "local",
    modes: ["local", "cloud"],
  };
  if (place?.cloudName) out.cloudName = place.cloudName;
  if (view) out.move = view;
  return out;
}

function subscribe(listener: () => void) {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

const getVersion = () => version;

/// The chat's place for Session Info: the app's while Cloud v2 is off, the bridge's while it is on.
export function useCloudV2Place(
  place: PlaceState | undefined,
  session: string | undefined,
  lab: boolean,
  own?: CloudV2Chat,
): PlaceState | undefined {
  useSyncExternalStore(subscribe, getVersion, getVersion);
  return cloudV2PlaceOf(place, session, lab, own);
}

/// `own`: what the caller itself reads of the chat on screen (its summary's harness and the bridge's `moved`). A
/// chat the caller knows is the bridge's is drawn as one whatever this module was told: the row once read the
/// app's place for such a chat (Local checked, "Pauses when this Mac sleeps") while it ran in Cloud.
export function cloudV2PlaceOf(
  place: PlaceState | undefined,
  session: string | undefined,
  lab: boolean,
  own?: CloudV2Chat,
): PlaceState | undefined {
  if (!session) return place;
  if (own?.remote && !own.onBridge) return place;
  if (!cloudV2Mover() && !own?.onBridge) return place;
  const chat = own?.onBridge ? own : (chats.get(session) ?? own);
  if (chat?.remote && !chat.onBridge) return place;
  return cloudV2PlaceState(place, session, chat, moves.get(session), { lab });
}

/// A place pick as the bridge's: Local brings the chat back, Cloud moves it, Auto is the moved chat's AutoCloud.
/// False when Cloud v2 is off or the move is not its own; the caller then asks the app.
export async function cloudV2SetMode(session: string, mode: PlaceMode): Promise<boolean> {
  const v2 = cloudV2Mover();
  if (!v2) return false;
  if (mode === "auto") {
    if (!chats.get(session)?.onBridge) return false;
    return (await v2.policy(session, "auto")) !== undefined;
  }
  const chat = chats.get(session);
  // Leaving AutoCloud for a fixed place is the policy's; the bridge brings the chat back itself when it must.
  if (chat?.onBridge && chat.moved?.policy === "auto") {
    const policy = await v2.policy(session, mode === "local" ? "here" : "cloud");
    if (policy !== undefined && (mode === "local" || chat.moved.place === "cloud")) return true;
  }
  return v2.move(mode === "cloud" ? "move" : "bringBack", session);
}

/// Retry of the page's failed move; false when there is none (the app's Retry runs then).
export async function cloudV2Retry(session: string): Promise<boolean> {
  const v2 = cloudV2Mover();
  const move = moves.get(session);
  if (!v2 || move?.state !== "failed") return false;
  return v2.move(move.kind, session);
}
