// The iPhone app's host (cmux-next-ios chat engine E, CmuxMobileAgentChat/Engines/E): the app shows this
// page's transcript in a WKWebView and keeps its own native header, composer, asks, jump button and
// keyboard. The app marks the document `data-cmux-host="phone"` before the page runs (a user script at
// document start, with the first theme and insets in `__cmuxPhoneHost`); on any other host nothing here
// runs and the stylesheet's rules match nothing, so the Mac's pane is unchanged.
//
// Native to page: `window.cmuxPhoneHost` (theme, insets, text scale, jump to latest, bench scroll).
// Page to native: the `cmuxPhone` message handler (where the reader is, the drawn rows for the bench).
import "./phoneHost.css";
import { useSyncExternalStore } from "react";
import { applyPaneTheme } from "./paneTheme";

/** The `data-cmux-host` value the iPhone app sets on the document element. */
export const PHONE_HOST = "phone";

type PhoneSeed = {
  theme?: Record<string, unknown>;
  top?: number;
  dock?: number;
  textScale?: number;
  bench?: boolean;
};

type PhonePost = { postMessage(body: unknown): void };

/** Whether the iPhone app hosts this page. */
export function isPhoneHost(): boolean {
  return typeof document !== "undefined" && document.documentElement.dataset.cmuxHost === PHONE_HOST;
}

let topInset = 0;
const topListeners = new Set<() => void>();

function subscribeTop(listener: () => void): () => void {
  topListeners.add(listener);
  return () => topListeners.delete(listener);
}

/** CSS px the app's header (and a raised keyboard) covers at the transcript's top; 0 on every other host. */
export function usePhoneTopInset(): number {
  return useSyncExternalStore(
    subscribeTop,
    () => topInset,
    () => 0,
  );
}

function setTop(value: number): void {
  const next = Number.isFinite(value) ? Math.max(0, Math.round(value)) : 0;
  if (next === topInset) return;
  topInset = next;
  for (const listener of topListeners) listener();
}

function setDock(value: number): void {
  const px = Number.isFinite(value) ? Math.max(0, Math.round(value)) : 0;
  document.documentElement.style.setProperty("--cmux-phone-dock", `${px}px`);
}

function setTextScale(value: number): void {
  // The chat's own text scale (chatDisplay.ts reads `--cmux-chat-text-scale` off the root): the phone's
  // Dynamic Type size, as a factor of its default.
  if (!Number.isFinite(value) || value <= 0) return;
  document.documentElement.style.setProperty("--cmux-chat-text-scale", String(Math.round(value * 1000) / 1000));
  // chatDisplay.ts read the scale when it loaded (before this ran) and reads it again on the host's scale event.
  window.dispatchEvent(new Event("cmux-ui-scale-change"));
}

function native(): PhonePost | undefined {
  const handler = (window as { webkit?: { messageHandlers?: Record<string, PhonePost | undefined> } }).webkit
    ?.messageHandlers?.cmuxPhone;
  return typeof handler?.postMessage === "function" ? handler : undefined;
}

function scroller(): HTMLElement | null {
  return document.querySelector<HTMLElement>(".acpmux-main .acpmux-scroll");
}

/// The reader's place, sent once a frame while it changes: at the newest row or not, how far from it
/// (the native jump button's own rule), and how far down the loaded rows the view is (0 the oldest, 1 the bottom).
let sent: { scrollTop: number; range: number } | undefined;
let placeQueued = false;

function reportPlace(): void {
  placeQueued = false;
  const node = scroller();
  if (!node) return;
  const range = Math.max(0, node.scrollHeight - node.clientHeight);
  const scrollTop = node.scrollTop;
  if (sent && Math.abs(sent.scrollTop - scrollTop) < 1 && Math.abs(sent.range - range) < 1) return;
  sent = { scrollTop, range };
  const atLatest = range - scrollTop <= 24;
  const position = range < 1 ? 1 : Math.min(1, Math.max(0, scrollTop / range));
  native()?.postMessage({ kind: "place", atLatest, position, scrollTop, range });
}

function queuePlace(): void {
  if (placeQueued) return;
  placeQueued = true;
  requestAnimationFrame(reportPlace);
}

/// The bench's drawn rows (ChatBenchProbe): every frame while the bench records, each visible row's id and
/// rect in CSS px of the page's viewport, stamped with the frame's time and the scroller's offset, so the
/// app can move them by the scroll the UI process applied since.
let benchOn = false;
let benchFrame = 0;

function benchTick(time: number): void {
  if (!benchOn) return;
  benchFrame = requestAnimationFrame(benchTick);
  const node = scroller();
  if (!node) return;
  const view = node.getBoundingClientRect();
  const rows: Array<[string, number, number, number, number]> = [];
  for (const row of node.querySelectorAll<HTMLElement>(".acpmux-row[data-row-id]")) {
    const rect = row.getBoundingClientRect();
    if (rect.bottom <= view.top || rect.top >= view.bottom || rect.height <= 0) continue;
    rows.push([row.dataset.rowId ?? "", rect.left, rect.top, rect.width, rect.height]);
  }
  native()?.postMessage({ kind: "rows", time, scrollTop: node.scrollTop, rows });
}

function setBench(on: boolean): void {
  if (on === benchOn) return;
  benchOn = on;
  if (on) benchFrame = requestAnimationFrame(benchTick);
  else cancelAnimationFrame(benchFrame);
}

/// Jump to latest the way the page's own disc does (it re-pins the transcript to the newest row); the
/// disc is hidden here, so it is clicked for the app's native button. With no disc drawn the reader is at
/// the newest row already, or nearly: the scroller goes to its end.
function scrollToLatest(animated: boolean): void {
  const disc = document.querySelector<HTMLElement>(".acpmux-jump-latest:not(.acpmux-jump-up)");
  if (disc) {
    disc.click();
    return;
  }
  const node = scroller();
  node?.scrollTo({ top: node.scrollHeight, behavior: animated ? "smooth" : "auto" });
}

/// The top of the loaded rows (the app's scroll-to-top: a tap on the status bar).
function scrollToTop(animated: boolean): void {
  scroller()?.scrollTo({ top: 0, behavior: animated ? "smooth" : "auto" });
}

/// The bench's steady scroll with no finger: content px toward the newer rows (negative: older); returns how
/// far the scroller moved.
function scrollBy(dy: number): number {
  const node = scroller();
  if (!node) return 0;
  const before = node.scrollTop;
  node.scrollTop = before + dy;
  return node.scrollTop - before;
}

/** Installs the iPhone app's host hooks; does nothing on any other host. Runs before the pane mounts. */
export function installPhoneHost(): void {
  if (!isPhoneHost()) return;
  const seed = (window as { __cmuxPhoneHost?: PhoneSeed }).__cmuxPhoneHost ?? {};
  if (seed.theme) applyPaneTheme(seed.theme);
  setTop(seed.top ?? 0);
  setDock(seed.dock ?? 0);
  if (seed.textScale) setTextScale(seed.textScale);
  setBench(seed.bench === true);
  document.addEventListener("scroll", queuePlace, { capture: true, passive: true });
  new ResizeObserver(queuePlace).observe(document.documentElement);
  (window as { cmuxPhoneHost?: unknown }).cmuxPhoneHost = {
    theme(theme: Record<string, unknown>) {
      applyPaneTheme(theme);
    },
    insets(insets: { top?: number; dock?: number }) {
      if (typeof insets.top === "number") setTop(insets.top);
      if (typeof insets.dock === "number") setDock(insets.dock);
      queuePlace();
    },
    textScale: setTextScale,
    scrollToLatest,
    scrollToTop,
    scrollBy,
    bench: setBench,
    place() {
      sent = undefined;
      queuePlace();
    },
  };
}
