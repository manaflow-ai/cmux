import type { NativeRowMenuItem, RowToolBinding } from "./nativeRowTools";

/// What a native tab-row button opens, drawn by this page (RFD 0207: page-owned rows, keys and focus are the page's;
/// the button is the host's). Leo 2026-12-09: "can you have the swift buttons then the display is in react? the
/// popover/react?", then: "just make sure we get the best of both worlds aka current react popover and then yeah the
/// swift buttons".
///
/// The host sends `tabRowToolInvoked {id, popup: {x, y, width, height}}` (the button's frame in this page's CSS
/// pixels, above the page's top when the strip sits over it) after it makes this web view first responder, and
/// `{id, popup: null}` when the same button is pressed again. The page answers `pane.tabRowTools.popupClosed
/// {id, reason}` when the popup closes, so the host gives the keyboard back to the button after Escape.

export interface NativeRowPopupRect {
  x: number;
  y: number;
  width: number;
  height: number;
}

export type NativeRowPopupCloseReason = "escape" | "pick" | "outside" | "toggle" | "replaced";

export interface NativeRowPopupRequest {
  id: string;
  rect: NativeRowPopupRect;
  /// Bumps on every open, so the same button opening twice opens again.
  seq: number;
  /// The rows as they were sent to the host for this button; picking one runs it as the host's menu did.
  menu: readonly NativeRowMenuItem[];
  /// The tools a narrow row folded into this popup (the chat's "..."), in the row's order; it lists them first.
  folded: readonly string[];
  bindings: () => readonly RowToolBinding[];
  callNative?: (method: string, params: Record<string, unknown>) => Promise<unknown>;
}

type Listener = () => void;
let current: NativeRowPopupRequest | null = null;
let seq = 0;
const NOOP = () => undefined;
const listeners = new Set<Listener>();
let listenersSnapshot: Listener[] | null = null;

function emit() {
  if (listeners.size === 0) return;
  if (listeners.size === 1) {
    listeners.values().next().value!();
    return;
  }
  if (listenersSnapshot === null) listenersSnapshot = Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

export function subscribeNativeRowPopup(listener: Listener): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

export function nativeRowPopupSnapshot(): NativeRowPopupRequest | null {
  return current;
}

function finite(value: unknown): number | undefined {
  return typeof value === "number" && Number.isFinite(value) ? value : undefined;
}

const MAX_FOLDED = 16;

/// The host's `folded` ids: strings only, at most a row's worth.
export function parseNativeRowPopupFolded(value: unknown): string[] {
  if (!Array.isArray(value) || value.length === 0) return [];
  const out: string[] = [];
  for (let i = 0; i < value.length && out.length < MAX_FOLDED; i += 1) {
    const id = value[i];
    if (typeof id === "string" && id.length > 0) out.push(id);
  }
  return out;
}

export function parseNativeRowPopupRect(value: unknown): NativeRowPopupRect | undefined {
  if (!value || typeof value !== "object") return;
  const raw = value as Record<string, unknown>;
  const x = finite(raw.x),
    y = finite(raw.y),
    width = finite(raw.width),
    height = finite(raw.height);
  if (x === undefined || y === undefined || width === undefined || height === undefined) return;
  if (width <= 0 || height <= 0) return;
  return { x, y, width, height };
}

/// Handles a host invocation that opens or closes a popup; false for any other invocation (a press, a menu row).
export function receiveNativeRowPopup(
  value: unknown,
  bindings: () => readonly RowToolBinding[],
  callNative?: NativeRowPopupRequest["callNative"],
): boolean {
  if (!value || typeof value !== "object" || !("popup" in value)) return false;
  const event = value as { id?: unknown; popup?: unknown; folded?: unknown };
  if (typeof event.id !== "string") return true;
  if (event.popup === null) {
    if (current?.id === event.id) closeNativeRowPopup("toggle");
    return true;
  }
  const rect = parseNativeRowPopupRect(event.popup);
  if (!rect) return true;
  const list = bindings();
  let binding: RowToolBinding | undefined;
  for (let i = 0; i < list.length; i += 1) {
    const candidate = list[i]!;
    if (candidate.tool.id === event.id) {
      binding = candidate;
      break;
    }
  }
  if (!binding?.tool.enabled || !binding.tool.menu?.length) return true;
  if (current && current.id !== event.id) notifyClosed(current, "replaced");
  const folded = parseNativeRowPopupFolded(event.folded);
  current = { id: event.id, rect, seq: ++seq, menu: binding.tool.menu, folded, bindings, callNative };
  emit();
  return true;
}

function notifyClosed(request: NativeRowPopupRequest, reason: NativeRowPopupCloseReason) {
  void request.callNative?.("pane.tabRowTools.popupClosed", { id: request.id, reason }).catch(NOOP);
}

/// Closes the open popup and tells the host why (its button's lit state and, after Escape, the keyboard).
export function closeNativeRowPopup(reason: NativeRowPopupCloseReason): void {
  const closing = current;
  if (!closing) return;
  current = null;
  // A toggle came from the host: it already knows.
  if (reason !== "toggle") notifyClosed(closing, reason);
  emit();
}

/// For tests: forget the open popup without telling anyone.
export function resetNativeRowPopupForTests(): void {
  current = null;
  emit();
}
