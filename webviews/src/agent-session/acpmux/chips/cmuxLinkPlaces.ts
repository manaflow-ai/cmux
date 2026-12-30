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

let places = new Map<string, CmuxLinkPlace>();
let version = 0;
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  if (listenersSnapshot === null) {
    listenersSnapshot = Array.from(listeners);
  }
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

function text(value: unknown): string {
  if (typeof value !== "string") return "";
  const len = value.length;
  if (len === 0) return "";
  const first = value.charCodeAt(0);
  const last = value.charCodeAt(len - 1);
  if (first > 0x20 && first < 0x7f && last > 0x20 && last < 0x7f) {
    return len <= MAX_TEXT ? value : value.slice(0, MAX_TEXT);
  }
  const trimmed = value.trim();
  return trimmed.length <= MAX_TEXT ? trimmed : trimmed.slice(0, MAX_TEXT);
}

function isValidKindId(kind: unknown, id: string): kind is CmuxLinkPlace["kind"] {
  let hexStart: number;
  if (kind === "workspace") {
    if (id.length !== 35 || id.charCodeAt(0) !== 119 || id.charCodeAt(1) !== 115 || id.charCodeAt(2) !== 95)
      return false;
    hexStart = 3;
  } else if (kind === "pane") {
    if (
      id.length !== 37 ||
      id.charCodeAt(0) !== 112 ||
      id.charCodeAt(1) !== 97 ||
      id.charCodeAt(2) !== 110 ||
      id.charCodeAt(3) !== 101 ||
      id.charCodeAt(4) !== 95
    )
      return false;
    hexStart = 5;
  } else if (kind === "tab") {
    if (
      id.length !== 36 ||
      id.charCodeAt(0) !== 116 ||
      id.charCodeAt(1) !== 97 ||
      id.charCodeAt(2) !== 98 ||
      id.charCodeAt(3) !== 95
    )
      return false;
    hexStart = 4;
  } else {
    return false;
  }
  for (let i = hexStart; i < id.length; i += 1) {
    const c = id.charCodeAt(i);
    if ((c - 48) >>> 0 > 9 && (c - 97) >>> 0 > 5) return false;
  }
  return true;
}

/// The pushed list's well-formed entries, by id; anything malformed is dropped.
export function parseLinkPlaces(value: unknown): Map<string, CmuxLinkPlace> {
  const out = new Map<string, CmuxLinkPlace>();
  if (!Array.isArray(value)) return out;
  for (let i = 0; i < value.length; i += 1) {
    if (out.size >= MAX_PLACES) break;
    const raw = value[i];
    if (!raw || typeof raw !== "object") continue;
    const entry = raw as Record<string, unknown>;
    const id = entry.id;
    if (typeof id !== "string") continue;
    const kind = entry.kind;
    if (!isValidKindId(kind, id)) continue;
    const title = text(entry.title);
    if (!title) continue;
    const host = text(entry.host);
    const workspace = text(entry.workspace);
    const place: CmuxLinkPlace = { id, kind, title };
    if (host) place.host = host;
    if (workspace) place.workspace = workspace;
    out.set(id, place);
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
  if (!Array.isArray(value) || value.length === 0 || places.size === 0) return;
  let changed = false;
  if (value.length === 1) {
    const raw = value[0];
    if (!raw || typeof raw !== "object") return;
    const entry = raw as Record<string, unknown>;
    const id = entry.id;
    if (typeof id !== "string") return;
    const held = places.get(id);
    if (!held) return;
    const kind = entry.kind;
    if (!isValidKindId(kind, id)) return;
    const title = text(entry.title);
    if (!title) return;
    const host = text(entry.host);
    const workspace = text(entry.workspace);
    const hostVal = host || undefined;
    const workspaceVal = workspace || undefined;
    if (held.kind === kind && held.title === title && held.host === hostVal && held.workspace === workspaceVal) return;
    const place: CmuxLinkPlace = { id, kind, title };
    if (hostVal) place.host = hostVal;
    if (workspaceVal) place.workspace = workspaceVal;
    places.set(id, place);
    changed = true;
  } else if (value.length <= MAX_PLACES) {
    let pending: Map<string, CmuxLinkPlace> | undefined;
    for (let i = 0; i < value.length; i += 1) {
      const raw = value[i];
      if (!raw || typeof raw !== "object") continue;
      const entry = raw as Record<string, unknown>;
      const id = entry.id;
      if (typeof id !== "string") continue;
      const held = places.get(id);
      if (!held) continue;
      const kind = entry.kind;
      if (!isValidKindId(kind, id)) continue;
      const title = text(entry.title);
      if (!title) continue;
      const host = text(entry.host);
      const workspace = text(entry.workspace);
      const hostVal = host || undefined;
      const workspaceVal = workspace || undefined;
      if (
        pending === undefined &&
        held.kind === kind &&
        held.title === title &&
        held.host === hostVal &&
        held.workspace === workspaceVal
      )
        continue;
      const place: CmuxLinkPlace = { id, kind, title };
      if (hostVal) place.host = hostVal;
      if (workspaceVal) place.workspace = workspaceVal;
      if (pending === undefined) pending = new Map();
      pending.set(id, place);
    }
    if (pending) {
      for (const [id, place] of pending) {
        const held = places.get(id);
        if (!held || samePlace(held, place)) continue;
        places.set(id, place);
        changed = true;
      }
    }
  } else {
    for (const place of parseLinkPlaces(value).values()) {
      const held = places.get(place.id);
      if (!held || samePlace(held, place)) continue;
      places.set(place.id, place);
      changed = true;
    }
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
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}
