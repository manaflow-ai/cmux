export type CmuxLinkPlace = {
  /// `ws_…`, `pane_…` or `tab_…`.
  id: string;
  kind: "workspace" | "pane" | "tab";
  title: string;
  /// The machine it runs on, when not this Mac.
  host?: string;
  /// A tab's or pane's workspace, by its title.
  workspace?: string;
};
/// Longest title a pushed field keeps.
const MAX_TEXT = 256;
/// The most places one push keeps: past it the rest stay plain links.
export const MAX_PLACES = 4096;
const ID = /^(?:ws|pane|tab)_[0-9a-f]{32}$/;

let places = new Map<string, CmuxLinkPlace>();
let version = 0;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  if (listeners.size === 0) return;
  if (listenersSnapshot === null) {
    listenersSnapshot = Array.from(listeners);
  }
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

const text = (value: unknown) => (typeof value === "string" ? value.trim().slice(0, MAX_TEXT) : "");

function parseLinkPlace(raw: unknown): CmuxLinkPlace | undefined {
  if (!raw || typeof raw !== "object") return undefined;
  const entry = raw as Record<string, unknown>;
  const id = typeof entry.id === "string" ? entry.id : "";
  const kind = entry.kind;
  if (kind !== "workspace" && kind !== "pane" && kind !== "tab") return undefined;
  const prefix = kind === "workspace" ? "ws_" : kind === "pane" ? "pane_" : "tab_";
  if (!id.startsWith(prefix) || !ID.test(id)) return undefined;
  const title = text(entry.title);
  if (!title) return undefined;
  const place: CmuxLinkPlace = { id, kind, title };
  const host = text(entry.host);
  if (host) place.host = host;
  const workspace = text(entry.workspace);
  if (workspace) place.workspace = workspace;
  return place;
}

/// The pushed list's well-formed entries, by id; anything malformed is dropped.
export function parseLinkPlaces(value: unknown): Map<string, CmuxLinkPlace> {
  const out = new Map<string, CmuxLinkPlace>();
  if (!Array.isArray(value)) return out;
  for (let i = 0; i < value.length; i += 1) {
    if (out.size >= MAX_PLACES) break;
    const place = parseLinkPlace(value[i]);
    if (place) out.set(place.id, place);
  }
  return out;
}

/// Replaces the places from a host push.
export function setLinkPlaces(value: unknown): void {
  places = parseLinkPlaces(value);
  version += 1;
  notifyListeners();
}

/// Takes the renamed places of a `linkPlacesChanged` push: each place the list holds gets its new
/// name, in place, in O(renamed). One the list does not hold (past `MAX_PLACES`, or come since the last
/// whole push, which the host sends whole) is left out. Listeners hear it only when a place changed.
export function updateLinkPlaces(value: unknown): void {
  if (!Array.isArray(value) || value.length === 0) return;
  if (value.length === 1) {
    const place = parseLinkPlace(value[0]);
    if (!place) return;
    const held = places.get(place.id);
    if (!held || samePlace(held, place)) return;
    places.set(place.id, place);
    version += 1;
    notifyListeners();
    return;
  }
  let changed = false;
  for (const place of parseLinkPlaces(value).values()) {
    const held = places.get(place.id);
    if (!held || samePlace(held, place)) continue;
    places.set(place.id, place);
    changed = true;
  }
  if (!changed) return;
  version += 1;
  notifyListeners();
}

const samePlace = (a: CmuxLinkPlace, b: CmuxLinkPlace) =>
  a.kind === b.kind && a.title === b.title && a.host === b.host && a.workspace === b.workspace;

/// The place `id` names, or undefined.
export function linkPlace(id: string): CmuxLinkPlace | undefined {
  return places.get(id);
}

/// Rises with every push (the composer redraws its chips on it).
export function linkPlacesVersion(): number {
  return version;
}

export function subscribeLinkPlaces(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    listeners.delete(listener);
    listenersSnapshot = null;
  };
}
