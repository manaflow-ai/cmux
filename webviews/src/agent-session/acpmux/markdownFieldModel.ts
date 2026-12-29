/// The soft band at a long draft's scrolled edges (markdownField.css reads it as
/// `--acpmux-md-fade-band`). The caret reveal keeps the caret this far from the field's edge, so the
/// caret's line never sits in the fade. The attachment row above the prompt fades its scrolled sides
/// by the same band (composer/attachmentIntake.tsx).
export const FADE_BAND_PX = 18;

type ProseDomObserver = {
  flushingSoon?: number;
  queue?: readonly unknown[];
  currentSelection?: { eq(sel: unknown): boolean };
  forceFlush?(): void;
  flush?(): void;
};

/** Brings a browser-moved selection into ProseMirror state before keydown without forcing a redundant
 *  DOMObserver flush when no flush or queued mutation is pending and the DOM selection already matches `currentSelection`. */
export function readDomSelection(view: unknown): void {
  const observer = (view as { domObserver?: ProseDomObserver } | null | undefined)?.domObserver;
  if (!observer) return;
  if (observer.flushingSoon !== undefined && observer.flushingSoon > -1) {
    observer.forceFlush?.();
    return;
  }
  const range = (view as { domSelectionRange?: () => unknown }).domSelectionRange?.();
  if (range && observer.currentSelection && observer.currentSelection.eq(range) && !observer.queue?.length) return;
  observer.flush?.();
}

/// Fixed-capacity O(1) circular ring for controlled-value echo tracking in `MarkdownField` (0 shift/splice).
export const ECHO_RING_CAPACITY = 64;

export type EchoRing = {
  items: string[];
  head: number;
  count: number;
};

export function createEchoRing(): EchoRing {
  return { items: [], head: 0, count: 0 };
}

export function pushEcho(ring: EchoRing, value: string): void {
  const { items } = ring;
  if (ring.count < ECHO_RING_CAPACITY) {
    items[(ring.head + ring.count) % ECHO_RING_CAPACITY] = value;
    ring.count += 1;
    return;
  }
  items[ring.head] = value;
  ring.head = (ring.head + 1) % ECHO_RING_CAPACITY;
}

export function consumeEcho(ring: EchoRing, value: string): boolean {
  const { items, count } = ring;
  for (let i = 0; i < count; i += 1) {
    if (items[(ring.head + i) % ECHO_RING_CAPACITY] === value) {
      for (let j = 0; j <= i; j += 1) {
        items[(ring.head + j) % ECHO_RING_CAPACITY] = "";
      }
      ring.head = (ring.head + i + 1) % ECHO_RING_CAPACITY;
      ring.count = count - i - 1;
      if (ring.count === 0) ring.head = 0;
      return true;
    }
  }
  return false;
}

export function clearEchoes(ring: EchoRing): void {
  const { items, head, count } = ring;
  for (let i = 0; i < count; i += 1) {
    items[(head + i) % ECHO_RING_CAPACITY] = "";
  }
  ring.head = 0;
  ring.count = 0;
}
