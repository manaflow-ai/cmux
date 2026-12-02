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
///
/// That storage ends with the launch (agent pages run in an in-memory profile), so each pick also goes to
/// the app (`newTab.remember` `newChatPlace`, AgentPaneLastPicks `newChatPlace`), whose copy seeds the page
/// again after a relaunch or an update (`seedNewChatPlace`): Cmd-N after one came back on This Mac.
import { postNative } from "./native";
import type { RunLocation } from "./runLocationDefault";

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

function placeOf(value: unknown): PickedPlace | undefined {
  if (!value || typeof value !== "object" || !("kind" in value)) return undefined;
  if (value.kind === "local" || value.kind === "cloud" || value.kind === "auto") return { kind: value.kind };
  if (value.kind === "machine" && "peer" in value && typeof value.peer === "string" && value.peer)
    return { kind: "machine", peer: value.peer };
  return undefined;
}

/// The place last picked, or undefined (none yet, no storage, or a value this build can't read).
export function lastNewChatPlace(store: PlaceStore | undefined = pageStore()): PickedPlace | undefined {
  try {
    return placeOf(JSON.parse(store?.getItem(KEY) ?? "null"));
  } catch {
    // A value written by hand or by another build: as if nothing was picked.
    return undefined;
  }
}

/// Tells the app about a pick, so it outlives the page's storage.
function postToApp(place: PickedPlace): void {
  const params = { newChatPlace: place };
  try {
    const direct = globalThis.window?.cmuxAcpmuxActions?.["newTab.remember"];
    void Promise.resolve(direct ? direct(params) : postNative("newTab.remember", params)).catch(() => undefined);
  } catch {
    // No bridge (a test page): this page still keeps it.
  }
}

export function rememberNewChatPlace(place: PickedPlace, store: PlaceStore | undefined = pageStore()): void {
  try {
    store?.setItem(KEY, JSON.stringify(place));
  } catch {
    // A full or refused store: the pick still holds on this page, only not on the next.
  }
  postToApp(place);
}

/// The app's copy (`lastPicks.newChatPlace` in the New Tab context, `newChatPlace` in a chat page's
/// `newTab.cloudPick` reply) seeds this launch's pages; a pick this launch's pages made wins.
export function seedNewChatPlace(value: unknown, store: PlaceStore | undefined = pageStore()): void {
  const place = placeOf(value);
  if (!place || lastNewChatPlace(store)) return;
  try {
    store?.setItem(KEY, JSON.stringify(place));
  } catch {
    // A full or refused store: this page starts where it would have.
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

/// The machine a new New Tab page starts on by the last pick: only while acpmux lists it and does not
/// say it is disconnected, and never when the new chat runs on Cloud anyway (Settings' Start New
/// Chats In says Cloud), so the page never names a machine a send would not go to.
export function pickedStartMachine(
  place: PickedPlace | undefined,
  runDefault: RunLocation | undefined,
  peers: readonly string[] | undefined,
  peerConnected?: Readonly<Record<string, boolean>>,
): string | undefined {
  if (place?.kind !== "machine" || runDefault === "cloud") return undefined;
  if (!peers?.includes(place.peer) || peerConnected?.[place.peer] === false) return undefined;
  return place.peer;
}
