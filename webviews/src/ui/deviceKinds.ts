import { useSyncExternalStore } from "react";
import kinds from "./deviceGlyphKinds.json";

/// What a device is (`mac-mini`, `linux-server`, `iphone`), as acpmux reports it
/// (cmux-tui/crates/cmux-device-kind). `deviceGlyphKinds.json` is that crate's kind-to-glyph table,
/// written and kept current by its test `web_glyph_table_is_current`.
export type DeviceKind = keyof typeof kinds;

export const DEVICE_KINDS = Object.keys(kinds) as DeviceKind[];

/// The SF Symbol each kind draws, the same name the native views draw.
export const DEVICE_SYMBOLS: Readonly<Record<DeviceKind, string>> = kinds;

/// A wire name as a kind; anything else (absent, a newer daemon's kind) is undefined.
export function deviceKindOf(name: unknown): DeviceKind | undefined {
  return typeof name === "string" && Object.hasOwn(kinds, name) ? (name as DeviceKind) : undefined;
}

const WS_URL_RE = /^wss?:\/\//;
const SYMBOL_TO_DEVICE_KIND: Record<string, DeviceKind> = Object.create(null);
for (let i = 0; i < DEVICE_KINDS.length; i += 1) {
  const kind = DEVICE_KINDS[i]!;
  const sym = DEVICE_SYMBOLS[kind];
  if (SYMBOL_TO_DEVICE_KIND[sym] === undefined) SYMBOL_TO_DEVICE_KIND[sym] = kind;
}

/// The kind whose glyph is the SF Symbol `symbol` (each kind has its own; the native records name the
/// symbol); undefined for anything else.
export function deviceKindOfSymbol(symbol: unknown): DeviceKind | undefined {
  return typeof symbol === "string" ? SYMBOL_TO_DEVICE_KIND[symbol] : undefined;
}

/// What the daemon said of each machine: this one (`_acpmux/status` `device`) and each peer
/// (`peers[].health.device`), by peer name. Kept here, as `machineColor` keeps its colors by name,
/// so every view that draws a machine reads it without a prop through every layer.
type Known = { local?: DeviceKind; peers: Readonly<Record<string, DeviceKind>> };
let known: Known = { peers: {} };
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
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

function setPeerKind(peers: Record<string, DeviceKind>, name: string, kind: DeviceKind): void {
  if (name === "__proto__") {
    Object.defineProperty(peers, name, { value: kind, enumerable: true, configurable: true, writable: true });
  } else {
    peers[name] = kind;
  }
}

/// The kinds in an `_acpmux/status` reply.
export function deviceKindsFromStatus(status: unknown): Known {
  if (!status || typeof status !== "object") return { peers: {} };
  const reply = status as { device?: unknown; peers?: unknown };
  const peers: Record<string, DeviceKind> = {};
  if (Array.isArray(reply.peers)) {
    for (let i = 0; i < reply.peers.length; i += 1) {
      const peer = reply.peers[i];
      if (!peer || typeof peer !== "object") continue;
      const row = peer as { name?: unknown; transport?: unknown; url?: unknown; health?: { device?: unknown } };
      // A `ws://`/`wss://` peer is a Cloud machine by its source (as `cmux device list` and the
      // native sidebar decide): it stays the cloud, whatever its VM reports.
      const cloud =
        row.transport === "ws" || row.transport === "wss" || (typeof row.url === "string" && WS_URL_RE.test(row.url));
      const kind = cloud ? "cloud" : deviceKindOf(row.health?.device);
      if (typeof row.name === "string" && row.name && kind) setPeerKind(peers, row.name, kind);
    }
  }
  const local = deviceKindOf(reply.device);
  return local ? { local, peers } : { peers };
}

/// Records a status read's kinds. A reply without a kind keeps what an earlier one said: a peer
/// whose health is not read yet stays the device it was.
export function noteDeviceKinds(status: unknown): void {
  const next = deviceKindsFromStatus(status);
  const nextLocal = next.local ?? known.local;
  let peersChanged = false;
  for (const key in next.peers) {
    if (!Object.hasOwn(next.peers, key)) continue;
    if (!Object.hasOwn(known.peers, key) || known.peers[key] !== next.peers[key]) {
      peersChanged = true;
      break;
    }
  }
  if (nextLocal === known.local && !peersChanged) return;
  known = {
    local: nextLocal,
    peers: peersChanged ? { ...known.peers, ...next.peers } : known.peers,
  };
  notifyListeners();
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

/// The kind of this machine (`machine` absent) or of the peer `machine` names, once the daemon said.
export function knownDeviceKind(machine?: string): DeviceKind | undefined {
  return machine === undefined ? known.local : Object.hasOwn(known.peers, machine) ? known.peers[machine] : undefined;
}

/// [`knownDeviceKind`], re-rendering when a status read changes it.
export function useDeviceKind(machine?: string): DeviceKind | undefined {
  return useSyncExternalStore(
    subscribe,
    () => knownDeviceKind(machine),
    () => knownDeviceKind(machine),
  );
}

/// Tests and gallery states: forget every kind.
export function resetDeviceKinds(next: Known = { peers: {} }): void {
  known = next;
  notifyListeners();
}
