// The drop overlay's state (Lawrence 2026-10-21: "make sure dropping files/photos has super beautiful
// well designed responsive indicator too"; Leo 2026-10-23: "i think we could do claude + themed
// ring?"). A drag with files over the agent pane rings the composer's box in the accent
// (composer/DropOverlay.tsx, dropOverlay.css): faint over the pane, full over the chat, the danger
// color with its reason when the chat cannot take what is dragged; on a drop it fades as the files
// become chips. The state comes from the one document-level drop contract (attachments.ts
// installFileDropLifecycle), so the overlay and the intake never disagree about a drag.
import { isPageHidden } from "../../../ui/visibleInterval";
import { dragHasFiles } from "../attachments";

/// What the dragged files are, for the overlay's hint.
export type DragKind = "photos" | "pdfs" | "files";

/// What a drag holds, as far as the engine shows it before the drop: during a drag the page sees
/// each item's kind and MIME type, never its name or bytes. `count` 0: the engine shows no items
/// (the hint is left out).
export type DragSummary = {
  count: number;
  kind: DragKind;
  /// The chat cannot take any of it (images to an agent without image input): the drop is refused.
  refused: boolean;
};

/// The overlay's phase. `armed`: a file drag is over the pane but not over the chat itself (the
/// header, the session list); `over`: over the chat, where a drop attaches; `refused`: over the
/// chat with nothing it can take; `landing`: the drop happened and the ring fades, then hides.
export type DropPhase = "hidden" | "armed" | "over" | "refused" | "landing";

export type DropOverlayState = { phase: "hidden" } | { phase: Exclude<DropPhase, "hidden">; summary: DragSummary };

export const HIDDEN_DROP: DropOverlayState = { phase: "hidden" };
const VISIBILITY_CHECK_OPTIONS = { visibilityProperty: true } as const;

type ItemLike = { kind: string; type: string };
type TransferLike = { types: readonly string[] | DOMStringList; items?: ArrayLike<ItemLike> | null };

/// The files of a drag, summarized; undefined when it carries no files (dragged text or a link,
/// which the overlay leaves to the field under the pointer).
export function summarizeDrag(transfer: TransferLike | null, allowImages: boolean): DragSummary | undefined {
  if (!dragHasFiles(transfer as DataTransfer | null)) return undefined;
  const list = transfer?.items;
  let count = 0;
  let allKnown = true;
  let allPhotos = true;
  let allPdfs = true;
  if (list) {
    for (let i = 0; i < list.length; i += 1) {
      const item = list[i]!;
      if (item.kind !== "file") continue;
      count += 1;
      const rawType = item.type;
      if (!rawType) {
        allKnown = false;
        allPhotos = false;
        allPdfs = false;
      } else if (allKnown) {
        const lower = rawType.toLowerCase();
        if (allPhotos && !lower.startsWith("image/")) allPhotos = false;
        if (allPdfs && lower !== "application/pdf") allPdfs = false;
      }
    }
  }
  const kind: DragKind = count > 0 && allKnown ? (allPhotos ? "photos" : allPdfs ? "pdfs" : "files") : "files";
  return { count, kind, refused: !allowImages && kind === "photos" };
}

/// The overlay's state for a drag at a point: `summary` of what it holds, `inside` whether the
/// pointer is over the chat.
export function dragOverlayState(summary: DragSummary | undefined, inside: boolean): DropOverlayState {
  if (!summary) return HIDDEN_DROP;
  if (!inside) return { phase: "armed", summary };
  return { phase: summary.refused ? "refused" : "over", summary };
}

/// Two states draw the same: the overlay re-renders only when one of these changes, not on every
/// `dragover` (about 20 a second while the pointer moves).
export function sameDropState(a: DropOverlayState, b: DropOverlayState): boolean {
  if (a.phase !== b.phase) return false;
  if (a.phase === "hidden" || b.phase === "hidden") return true;
  return (
    a.summary.count === b.summary.count && a.summary.kind === b.summary.kind && a.summary.refused === b.summary.refused
  );
}

/// Whether a point is over `zone`'s box (the chat column), in client coordinates.
export function pointInside(zone: Element | null | undefined, x: number, y: number): boolean {
  if (!zone) return true;
  if (isPageHidden(zone.ownerDocument)) return false;
  return insideBox(zone.getBoundingClientRect(), x, y);
}

function insideBox(box: DOMRect, x: number, y: number): boolean {
  if (box.width === 0 && box.height === 0) return true;
  return x >= box.left && x <= box.right && y >= box.top && y <= box.bottom;
}

/// Whether `box` (the composer's box a drop lands in) is one the person can see and drop on: in the
/// page, under no `inert`, and drawn (no `display: none`, no `visibility: hidden` on it or above it).
/// A drag highlights only the box that will take the drop: New Tab keeps the chat view built and
/// parked under it (`visibility: hidden`, `inert`; App.tsx `parked`), and that parked composer's
/// intake hears the same document drag, so without this its ring drew over the empty, unseen chat
/// area beside New Tab's own box (cmux#66531). No box: nothing here takes a drop.
export function shownForDrop(box: Element | null | undefined): boolean {
  if (!box?.isConnected || isPageHidden(box.ownerDocument)) return false;
  if (box.closest("[inert]")) return false;
  const check = (box as Element & { checkVisibility?(options?: { visibilityProperty?: boolean }): boolean })
    .checkVisibility;
  if (typeof check === "function") return check.call(box, VISIBILITY_CHECK_OPTIONS);
  const view = box.ownerDocument.defaultView;
  if (!view) return true;
  for (let node: Element | null = box; node; node = node.parentElement) {
    const style = view.getComputedStyle(node);
    if (style.display === "none" || style.visibility === "hidden" || style.visibility === "collapse") return false;
  }
  return true;
}

/// The overlay's step for one drag event (the drop contract's `onActiveChange`): the next state,
/// and the event's `dropEffect`: `copy` for a drag the chat takes, so the pointer carries the system's
/// copy + (Leo 2026-10-23: "claude has blue ring and the apple +"), `none` for a refused one, so the
/// pointer shows no drop and the drop never fires. `zone` is the chat column; a point outside it arms the overlay only.
export function stepDropOverlay(
  current: DropOverlayState,
  active: boolean,
  event: DragEvent | undefined,
  allowImages: boolean,
  zone: Element | null | undefined,
  memo?: DragMemo,
): DropOverlayState {
  if (!active) {
    memo?.clear();
    return current.phase === "landing" ? current : HIDDEN_DROP;
  }
  const summary = memo
    ? memo.summary(event?.dataTransfer ?? null, allowImages)
    : summarizeDrag(event?.dataTransfer ?? null, allowImages);
  // A dragenter's point is where the drag came in; a dragover's is the pointer.
  const inside = event
    ? memo
      ? memo.inside(zone, event.clientX, event.clientY)
      : pointInside(zone, event.clientX, event.clientY)
    : true;
  const next = dragOverlayState(summary, inside);
  if (event?.dataTransfer) event.dataTransfer.dropEffect = next.phase === "refused" ? "none" : "copy";
  return sameDropState(current, next) ? current : next;
}

/// What one drag's `dragover`s share (Leo 2026-11-29: "i wonder if similar things happen with drag and
/// drop attachments. i feel like they do."). A drag fires a `dragover` about 20 times a second, and
/// every composer on the page (a chat parked under New Tab too) hears each one: before, each one read
/// the drag's items again, the chat column's box (`getBoundingClientRect`, a forced layout when the
/// page is dirty) and whether the composer's box is shown (`checkVisibility`, a style pass). None of
/// those change while the pointer moves, so each is read once per drag and per composer; `clear` (the
/// drag left, dropped or ended) forgets them, so the next drag reads them fresh.
export class DragMemo {
  private summarized: { allowImages: boolean; value: DragSummary | undefined } | undefined;
  private zoneBox: { zone: Element; box: DOMRect } | undefined;
  private shownBox: { box: Element | null | undefined; shown: boolean } | undefined;

  summary(transfer: TransferLike | null, allowImages: boolean): DragSummary | undefined {
    if (this.summarized?.allowImages !== allowImages) {
      this.summarized = { allowImages, value: summarizeDrag(transfer, allowImages) };
    }
    return this.summarized.value;
  }

  inside(zone: Element | null | undefined, x: number, y: number): boolean {
    if (!zone) return true;
    if (isPageHidden(zone.ownerDocument)) return false;
    if (this.zoneBox?.zone !== zone) this.zoneBox = { zone, box: zone.getBoundingClientRect() };
    return insideBox(this.zoneBox.box, x, y);
  }

  shown(box: Element | null | undefined): boolean {
    if (!box || isPageHidden(box.ownerDocument)) return false;
    if (!this.shownBox || this.shownBox.box !== box) this.shownBox = { box, shown: shownForDrop(box) };
    return this.shownBox.shown;
  }

  clear(): void {
    this.summarized = undefined;
    this.zoneBox = undefined;
    this.shownBox = undefined;
  }
}

/// The state after a drop: the ring fades as the files land, carrying what the drag showed.
export function landDropOverlay(current: DropOverlayState, files: readonly File[]): DropOverlayState {
  const summary =
    current.phase === "hidden"
      ? summarizeFiles(files)
      : { ...current.summary, count: files.length || current.summary.count };
  return { phase: "landing", summary };
}

function summarizeFiles(files: readonly File[]): DragSummary {
  const len = files.length;
  if (len === 0) return { count: 0, kind: "files", refused: false };
  let allPhotos = true;
  let allPdfs = true;
  for (let i = 0; i < len; i += 1) {
    const type = files[i]!.type.toLowerCase();
    if (allPhotos && !type.startsWith("image/")) allPhotos = false;
    if (allPdfs && type !== "application/pdf") allPdfs = false;
    if (!allPhotos && !allPdfs) break;
  }
  const kind: DragKind = allPhotos ? "photos" : allPdfs ? "pdfs" : "files";
  return { count: len, kind, refused: false };
}

/// How long a landing may wait for its fade's animationend before it ends anyway: the fade's
/// `animation-duration` and a margin. A fade that never ends (cancelled, or held by a webview too
/// busy or hidden to run it) would hold the ring up until the next drag (Leo, 2026-11-29: "due to
/// lag this composer light bar thing with attachments or whatever got super broken it's just
/// staying now"). `null`: no animation runs, so the landing ends now.
export function landingDeadlineMs(animationName: string, animationDuration: string): number | null {
  if (!animationName || animationName === "none") return null;
  let longest = 0;
  let start = 0;
  while (start <= animationDuration.length) {
    const comma = animationDuration.indexOf(",", start);
    const ms = durationMs(comma === -1 ? animationDuration.slice(start) : animationDuration.slice(start, comma));
    if (ms > longest) longest = ms;
    if (comma === -1) break;
    start = comma + 1;
  }
  return Math.min(LANDING_DEADLINE_CAP_MS, longest + LANDING_DEADLINE_MARGIN_MS);
}
const LANDING_DEADLINE_MARGIN_MS = 250;
const LANDING_DEADLINE_CAP_MS = 2000;

function durationMs(value: string): number {
  const text = value.trim();
  const amount = Number.parseFloat(text);
  if (!Number.isFinite(amount)) return 0;
  return text.endsWith("ms") ? amount : amount * 1000;
}
