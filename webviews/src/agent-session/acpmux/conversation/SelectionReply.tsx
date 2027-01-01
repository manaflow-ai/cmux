// Reply to a part of a message: selecting transcript text shows a small Reply chip above the
// selection's end; where that spot holds text (the line before, a "Sent to" line over the reply, the
// selection's own words) it takes the nearest spot above or below the selection that covers no text
// (selectionReplyPlace). It never floats in the
// margin past the column or leaves the visible transcript; clicking it quotes the selection into the composer,
// the same Quote in Reply the selection's right-click menu runs (AgentPaneContextMenu.swift
// `quote`, App.tsx `chat.quoteReply`). Leo, 2026-11-03: "would it make sense to have a direct
// reply button? or would you mostly just re-read your own thing anyways? what makes sense here?"
//
// The chip shows when a selection ends (pointer or key up), with no fade-in, and goes as soon as
// the selection collapses or leaves the transcript. It never shows for text in the composer (any
// editable field), in a code block (selected to copy) or in a read-only transcript. It does no
// work per token: it reads the DOM only on a selection's end and while it is shown.
//
// How it looks is a trial the theme can carry (`theme.selectionReply`, the gallery's
// agent-pane.selection-reply): `chip` (the default: quote glyph and "Reply"), `icon` (glyph only),
// `none` (the right-click menu alone) and `row` (a Reply button on every message's action row,
// kept to show why the chip won).
import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useCallback, useEffect, useLayoutEffect, useRef, useState, memo } from "react";
import { createPortal, flushSync } from "react-dom";
import { useT } from "../i18n";
import { Quote } from "./icons";
import {
  quoteInReply,
  sameReplyTarget,
  selectionReplyPlace,
  selectionReplyTarget,
  transcriptClip,
  transcriptRoot,
  transcriptTextProbe,
  useSelectionReplyLook,
  type SelectionReplyPlace,
  type SelectionReplyTarget,
} from "./selectionReplyModel";

/// A Reply button for a message's action row (`row` look only), its glyph the row's 16 px
/// (MessageActions.tsx ROW_ICON).
export function RowReplyButton({ text }: { text: string }) {
  const t = useT();
  if (useSelectionReplyLook() !== "row" || !text) return null;
  const label = t("message.quoteReply");
  return (
    <button
      type="button"
      className="cv-iconbtn cv-iconbtn--compact"
      aria-label={label}
      title={label}
      onClick={() => quoteInReply(text)}
    >
      <Quote size={16} />
    </button>
  );
}

/// The chip over the selection's end. Mounted once per pane (App.tsx), on the document's body.
/// Calls `place` whenever the transcript under `root` or one of its rows changes size, rows the
/// transcript mounts later included; the returned function stops watching.
function watchTranscriptRows(
  view: Window & typeof globalThis,
  root: Element,
  place: () => (() => void) | void,
): () => void {
  const stops = new Map<Element, () => void>();
  const watchRows = () => {
    const current = new Set<Element>([root, ...Array.from(root.querySelectorAll("[data-row-id]"))]);
    for (const [element, stop] of stops) {
      if (!current.has(element)) {
        stop();
        stops.delete(element);
      }
    }
    for (const element of current) {
      if (stops.has(element)) continue;
      stops.set(element, observeElementResize(element, place));
    }
  };
  watchRows();
  const mounts = view.MutationObserver ? new view.MutationObserver(watchRows) : undefined;
  mounts?.observe(root.querySelector(".acpmux-thread") ?? root, { childList: true });
  return () => {
    for (const stop of stops.values()) stop();
    stops.clear();
    mounts?.disconnect();
  };
}

function SelectionReplyChipView({ doc = document }: { doc?: Document }) {
  const t = useT();
  const current = useSelectionReplyLook();
  const enabled = current === "chip" || current === "icon";
  const [target, setTarget] = useState<SelectionReplyTarget>();
  const shown = useRef(false);
  const latestTarget = useRef<SelectionReplyTarget | undefined>(undefined);
  useLayoutEffect(() => {
    shown.current = target !== undefined;
    latestTarget.current = target;
  });
  const chip = useRef<HTMLButtonElement>(null);
  // Undefined while the chip is measured; null where no spot takes it (it hides).
  const [placed, setPlaced] = useState<SelectionReplyPlace | null>();
  if (!enabled && target !== undefined) setTarget(undefined);

  useEffect(() => {
    if (!enabled) return;
    const view = doc.defaultView;
    let scrollFrame = 0;
    let pendingScroll = false;
    let pendingSelection = false;
    const refreshTarget = () => {
      setTarget((previous) => {
        const next = selectionReplyTarget(doc);
        return previous && next && sameReplyTarget(previous, next) ? previous : next;
      });
    };
    // A selection's end shows the chip: the pointer let go, or a Shift-arrow key came up.
    const ended = () => {
      if (isPageHidden(doc)) {
        pendingSelection = true;
        return;
      }
      setTarget(selectionReplyTarget(doc));
    };
    const keyUp = (event: KeyboardEvent) => {
      if (event.shiftKey || event.key === "Shift" || ((event.metaKey || event.ctrlKey) && event.key === "a")) ended();
    };
    // While shown, a collapsed or changed selection hides it now; it never shows mid-drag.
    const changed = () => {
      if (!shown.current) return;
      if (isPageHidden(doc)) {
        pendingSelection = true;
        return;
      }
      const next = selectionReplyTarget(doc);
      if (!next) setTarget(undefined);
    };
    const syncScroll = () => {
      scrollFrame = 0;
      if (!shown.current) return;
      if (isPageHidden(doc)) {
        pendingScroll = true;
        return;
      }
      refreshTarget();
    };
    const scrolled = () => {
      if (!shown.current) return;
      if (isPageHidden(doc)) {
        pendingScroll = true;
        return;
      }
      if (scrollFrame) return;
      if (view?.requestAnimationFrame) {
        scrollFrame = view.requestAnimationFrame(syncScroll);
      } else {
        syncScroll();
      }
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (scrollFrame && view?.cancelAnimationFrame) {
          view.cancelAnimationFrame(scrollFrame);
          scrollFrame = 0;
          pendingScroll = true;
        }
      } else if (pendingSelection || pendingScroll) {
        const shouldRefreshSelection = pendingSelection;
        const shouldRefreshScroll = pendingScroll;
        pendingSelection = false;
        pendingScroll = false;
        if (shouldRefreshSelection) {
          refreshTarget();
        } else if (shouldRefreshScroll) {
          scrolled();
        }
      }
    }, doc);
    doc.addEventListener("pointerup", ended);
    doc.addEventListener("keyup", keyUp);
    doc.addEventListener("selectionchange", changed);
    view?.addEventListener("scroll", scrolled, { capture: true, passive: true });
    view?.addEventListener("resize", scrolled, { passive: true });
    return () => {
      stopVisibility();
      if (scrollFrame && view?.cancelAnimationFrame) view.cancelAnimationFrame(scrollFrame);
      doc.removeEventListener("pointerup", ended);
      doc.removeEventListener("keyup", keyUp);
      doc.removeEventListener("selectionchange", changed);
      view?.removeEventListener("scroll", scrolled, true);
      view?.removeEventListener("resize", scrolled);
    };
  }, [doc, enabled]);

  // While the chip shows, a row of the transcript changing size (a row opening or closing above the
  // selection, a reply streaming in) moves the selected words, so the chip is placed again and
  // follows them: placed once on pointerup, it stayed while the click that followed opened a row
  // and the words moved under it (Leo's 2026-11-21 05:30Z video). The rows themselves are watched,
  // not the scroller's spacer, which keeps its size in a short chat or a fold kept at the end;
  // rows the transcript mounts later are watched as they come. Nothing is observed while no chip
  // shows; the chip itself is on the body, outside what is observed.
  const showing = target !== undefined;
  useLayoutEffect(() => {
    if (!enabled || !showing) return;
    const view = doc.defaultView as (Window & typeof globalThis) | null;
    const selection = doc.getSelection();
    const range = selection?.rangeCount ? selection.getRangeAt(0) : undefined;
    const root = transcriptRoot(doc, range?.endContainer ?? null);
    if (!view?.ResizeObserver || !root) return;
    let observing = false;
    let pendingHidden = false;
    const initialRootRect = root.getBoundingClientRect();
    let sawVisibleRoot =
      initialRootRect.width > 0 || initialRootRect.height > 0 || root.clientWidth > 0 || root.clientHeight > 0;
    const readTarget = (): SelectionReplyTarget | undefined | null => {
      if (isPageHidden(doc)) {
        pendingHidden = true;
        return null;
      }
      const rootRect = root.getBoundingClientRect();
      const hasRootSize = rootRect.width > 0 || rootRect.height > 0 || root.clientWidth > 0 || root.clientHeight > 0;
      if (hasRootSize) {
        sawVisibleRoot = true;
      } else if (sawVisibleRoot) {
        // Ignore hidden-tab 0x0 collapse so the floating Reply chip survives tab switches while selected.
        pendingHidden = true;
        return null;
      }
      return selectionReplyTarget(doc);
    };
    const commitTarget = (next: SelectionReplyTarget | undefined, sync: boolean) => {
      const apply = () =>
        setTarget((previous) => (previous && next && sameReplyTarget(previous, next) ? previous : next));
      if (sync) {
        // row-motion-ok: pre-paint ResizeObserver floating Reply chip placement in Phase 2 (overlay on body, not row self-motion)
        flushSync(apply);
      } else {
        apply();
      }
    };
    const place = (): (() => void) | void => {
      const next = readTarget();
      if (next === null) return;
      const prev = latestTarget.current;
      if (prev && next && sameReplyTarget(prev, next)) return;
      if (prev === undefined && next === undefined) return;
      const useSync = observing;
      return () => commitTarget(next, useSync);
    };
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden && pendingHidden) {
        pendingHidden = false;
        const next = readTarget();
        if (next !== null) commitTarget(next, false);
      }
    }, doc);
    const stopWatch = watchTranscriptRows(view, root, place);
    observing = true;
    return () => {
      stopVisibility();
      stopWatch();
    };
  }, [doc, enabled, showing]);

  // Where no transcript text is under it (selectionReplyPlace), read once per shown selection.
  useLayoutEffect(() => {
    if (!target) return setPlaced(undefined);
    const size = { width: chip.current?.offsetWidth ?? 0, height: chip.current?.offsetHeight ?? 0 };
    const selection = doc.getSelection();
    const range = selection?.rangeCount ? selection.getRangeAt(0) : undefined;
    if (!range) return setPlaced(undefined);
    const clip = transcriptClip(doc, range.endContainer);
    const pane = {
      width: doc.documentElement.clientWidth || doc.defaultView?.innerWidth || 0,
      height: clip.bottom,
      top: clip.top,
    };
    setPlaced(selectionReplyPlace(target, size, pane, transcriptTextProbe(doc)) ?? null);
  }, [doc, target]);

  const quote = useCallback(() => {
    if (!target) return;
    // Clear the transcript selection first: quoting focuses the composer with its caret under the
    // quote, and clearing after would take that caret too. A quote that fails gets its range back.
    const selection = doc.getSelection();
    const range = selection?.rangeCount ? selection.getRangeAt(0) : undefined;
    selection?.removeAllRanges();
    if (!quoteInReply(target.text) && range) selection?.addRange(range);
    setTarget(undefined);
  }, [doc, target]);

  if (!enabled || !target) return null;
  const label = t("message.quoteReply");
  const hidden = placed === null;
  return createPortal(
    <button
      ref={chip}
      type="button"
      className="cv-selection-reply ui-glass"
      data-look={current}
      data-hidden={hidden ? "true" : undefined}
      aria-hidden={hidden ? true : undefined}
      aria-label={label}
      // tooltip-allow: only the icon look has a tooltip; the chip look shows its words and has none.
      title={current === "icon" ? label : undefined}
      style={
        placed
          ? { left: placed.left, top: placed.top }
          : { visibility: "hidden", pointerEvents: "none", left: 0, top: 0 }
      }
      // Pressing the chip keeps the selection it quotes.
      onPointerDown={(event) => event.preventDefault()}
      onMouseDown={(event) => event.preventDefault()}
      onClick={quote}
    >
      <Quote size={14} />
      {current === "chip" && <span>{label}</span>}
    </button>,
    doc.body,
  );
}

// The pane draws again on every streamed token (its snapshot is new each time); these take no props that change
// with it, so they draw only when their own props or state do (bench/transcript-scroll-roundtrip.bench.ts, STREAM=1).
export const SelectionReplyChip = memo(SelectionReplyChipView);
