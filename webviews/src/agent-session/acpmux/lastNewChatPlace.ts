/// Where the person last picked to start a new chat (cmux#46019): This Mac, Cloud, or another
/// machine acpmux lists. A new workspace (Cmd-N) opens a new New Tab page, whose run mode and machine
/// start empty; this is what makes the pick hold for the next one instead of going back to This Mac.
///
/// Kept in this origin's localStorage, which every agent page shares (newtab/settledCache.ts), so a
/// pick on one workspace's page reaches the next workspace's page. Only the person's own picks are
/// written (the composer's Where menu, the New Tab page's location row, New Cloud Chat); a default
/// from a folder's history or an automation's run mode never is. Sandboxed is a one-off run, never
/// a place, so it leaves what is kept as it was. Auto (autoWhereModel.ts) is kept as itself: the next
/// new chat is Auto too, and its Send asks where.
import { runLocationPeer, type RunLocation } from "./runLocationDefault";

export type PickedPlace = { kind: "local" } | { kind: "cloud" } | { kind: "auto" } | { kind: "machine"; peer: string };

export type PlaceStore = {
  getItem(name: string): string | null;
  setItem(name: string, value: string): void;
};

const KEY = "cmux.agentPane.lastNewChatPlace";

function pageStore(): PlaceStore | undefined {
  try {
    return typeof localStorage === "undefined" ? undefined : localStorage;
  } catch {
    return undefined;
  }
}

const placeCache = new WeakMap<PlaceStore, { raw: string | null; place: PickedPlace | undefined }>();

function parsePlace(value: unknown): PickedPlace | undefined {
  if (!value || typeof value !== "object" || !("kind" in value)) return undefined;
  if (value.kind === "local" || value.kind === "cloud" || value.kind === "auto") return { kind: value.kind };
  if (value.kind === "machine" && "peer" in value && typeof value.peer === "string" && value.peer)
    return { kind: "machine", peer: value.peer };
  return undefined;
}

/// The place last picked, or undefined (none yet, no storage, or a value this build can't read).
export function lastNewChatPlace(store: PlaceStore | undefined = pageStore()): PickedPlace | undefined {
  if (!store) return undefined;
  try {
    const raw = store.getItem(KEY);
    const cached = placeCache.get(store);
    if (cached && cached.raw === raw) return cached.place ? { ...cached.place } : undefined;
    const place = parsePlace(raw ? JSON.parse(raw) : null);
    placeCache.set(store, { raw, place });
    return place ? { ...place } : undefined;
  } catch {
    // A value written by hand or by another build: as if nothing was picked.
  }
  return undefined;
}

export function rememberNewChatPlace(place: PickedPlace, store: PlaceStore | undefined = pageStore()): void {
  if (!store) return;
  try {
    const raw = JSON.stringify(place);
    if (store.getItem(KEY) !== raw) store.setItem(KEY, raw);
    placeCache.set(store, { raw, place: parsePlace(place) });
  } catch {
    // A full or refused store: the pick still holds on this page, only not on the next.
  }
}

/// The run mode a pick names (sandboxRun.ts RunMode): Cloud, or This Mac for This Mac and any other
/// machine (its chat runs persistently there). Sandboxed names no place.
export function placeOfRunMode(mode: "persistent" | "cloud" | "sandboxed"): PickedPlace | undefined {
  return mode === "cloud" ? { kind: "cloud" } : mode === "persistent" ? { kind: "local" } : undefined;
}

/// Where a new chat runs by the last pick (runLocationDefault.ts newChatRunLocation): Cloud for
/// Cloud; This Mac for This Mac and for another machine, whose chat is not a Cloud start. Auto names
/// no run location: the daemon picks on Send, and until then the folder's default holds.
export function pickedRunLocation(place: PickedPlace | undefined): RunLocation | undefined {
  if (!place || place.kind === "auto") return undefined;
  return place.kind === "cloud" ? "cloud" : "local";
}

const RESERVED_DEFAULT_MACHINES = new Set(["local", "auto", "auto-build"]);

function defaultMachinePlace(
  defaultMachine: string | null | undefined,
  peers: readonly string[] | undefined,
): PickedPlace | undefined {
  if (typeof defaultMachine !== "string" || !peers) return undefined;
  const trimmed = defaultMachine.trim();
  const lower = trimmed.toLowerCase();
  if (!trimmed || RESERVED_DEFAULT_MACHINES.has(lower)) return undefined;
  const exact = peers.find((peer) => peer === trimmed);
  if (exact) return { kind: "machine", peer: exact };
  const matches = peers.filter((peer) => peer.toLowerCase() === lower);
  return matches.length === 1 ? { kind: "machine", peer: matches[0]! } : undefined;
}

/// The machine a new New Tab page starts on by the last pick (falling back to the daemon's
/// `defaultMachine` when nothing was picked yet): only while acpmux lists it and does not say it is
/// disconnected, and never when the new chat runs on Cloud anyway (Settings' Start New Chats In
/// says Cloud), so the page never names a machine a send would not go to.
export function pickedStartMachine(
  place: PickedPlace | undefined,
  runDefault: RunLocation | undefined,
  peers: readonly string[] | undefined,
  peerConnected?: Readonly<Record<string, boolean>>,
  defaultMachine?: string | null,
): string | undefined {
  const folderPeer = runLocationPeer(runDefault);
  const effective =
    place ?? (folderPeer ? { kind: "machine" as const, peer: folderPeer } : defaultMachinePlace(defaultMachine, peers));
  if (effective?.kind !== "machine" || runDefault === "cloud") return undefined;
  if (
    !peers?.includes(effective.peer) ||
    (peerConnected !== undefined &&
      Object.hasOwn(peerConnected, effective.peer) &&
      peerConnected[effective.peer] === false)
  )
    return undefined;
  return effective.peer;
}
