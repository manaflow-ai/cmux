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
import { useCallback, useEffect, useLayoutEffect, useRef, useState, memo } from "react";
import { createPortal } from "react-dom";
import { useT } from "../i18n";
import { Button } from "../../../ui/Button";
import { focusRoute } from "../../../ui/focusRoute";
import { Quote } from "./icons";
import { Icon } from "../icons/Icon";
import { addAnnotation } from "./annotations";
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
function watchTranscriptRows(view: Window & typeof globalThis, root: Element, place: () => void): () => void {
  const sizes = new view.ResizeObserver(place);
  const watched = new WeakSet<Element>();
  const watchRows = () => {
    for (const element of [root, ...Array.from(root.querySelectorAll("[data-row-id]"))]) {
      if (watched.has(element)) continue;
      watched.add(element);
      sizes.observe(element);
    }
  };
  watchRows();
  const mounts = view.MutationObserver ? new view.MutationObserver(watchRows) : undefined;
  mounts?.observe(root.querySelector(".acpmux-thread") ?? root, { childList: true });
  return () => {
    sizes.disconnect();
    mounts?.disconnect();
  };
}

function SelectionReplyChipView({ doc = document }: { doc?: Document }) {
  const t = useT();
  const current = useSelectionReplyLook();
  const enabled = current === "chip" || current === "icon";
  const [target, setTarget] = useState<SelectionReplyTarget>();
  const shown = useRef(false);
  shown.current = target !== undefined;
  // While a comment is typed the selection leaves the transcript (focus is in the field): the
  // target stays until Add or Esc.
  const commentingNow = useRef(false);
  const chip = useRef<HTMLButtonElement>(null);
  // Undefined while the chip is measured; null where no spot takes it (it hides).
  const [placed, setPlaced] = useState<SelectionReplyPlace | null>();

  useEffect(() => {
    if (!enabled) {
      setTarget(undefined);
      return;
    }
    const view = doc.defaultView;
    // A selection's end shows the chip: the pointer let go, or a Shift-arrow key came up.
    const ended = () => {
      if (!commentingNow.current) setTarget(selectionReplyTarget(doc));
    };
    const keyUp = (event: KeyboardEvent) => {
      if (event.shiftKey || event.key === "Shift" || ((event.metaKey || event.ctrlKey) && event.key === "a")) ended();
    };
    // While shown, a collapsed or changed selection hides it now; it never shows mid-drag.
    const changed = () => {
      if (!shown.current || commentingNow.current) return;
      const next = selectionReplyTarget(doc);
      if (!next) setTarget(undefined);
    };
    const scrolled = () => {
      if (shown.current && !commentingNow.current) setTarget(selectionReplyTarget(doc));
    };
    doc.addEventListener("pointerup", ended);
    doc.addEventListener("keyup", keyUp);
    doc.addEventListener("selectionchange", changed);
    view?.addEventListener("scroll", scrolled, true);
    view?.addEventListener("resize", scrolled);
    return () => {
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
  useEffect(() => {
    if (!enabled || !showing) return;
    const view = doc.defaultView as (Window & typeof globalThis) | null;
    const selection = doc.getSelection();
    const range = selection?.rangeCount ? selection.getRangeAt(0) : undefined;
    const root = transcriptRoot(doc, range?.endContainer ?? null);
    if (!view?.ResizeObserver || !root || commentingNow.current) return;
    const place = () =>
      setTarget((previous) => {
        const next = selectionReplyTarget(doc);
        return previous && next && sameReplyTarget(previous, next) ? previous : next;
      });
    return watchTranscriptRows(view, root, place);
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

  // Comment (annotations.ts): the chip turns into a small field for a comment on the selected words;
  // Add (or Return) keeps it in the composer's annotations card, Esc or a click away drops it.
  const [commenting, setCommenting] = useState<string>();
  const [comment, setComment] = useState("");
  commentingNow.current = commenting !== undefined;
  const startComment = useCallback(() => {
    if (!target) return;
    setCommenting(target.text);
    setComment("");
  }, [target]);
  const saveComment = () => {
    if (commenting !== undefined) addAnnotation(commenting, comment);
    setCommenting(undefined);
    setComment("");
    doc.getSelection()?.removeAllRanges();
    setTarget(undefined);
  };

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
  const where = placed
    ? { left: placed.left, top: placed.top }
    : { visibility: "hidden" as const, pointerEvents: "none" as const, left: 0, top: 0 };
  if (commenting !== undefined)
    return createPortal(
      <form
        className="cv-annotation-form ui-glass"
        // Kept inside the window: a selection near the right edge opens the field leftward.
        style={
          placed
            ? {
                ...where,
                left: Math.max(8, Math.min(placed.left, (doc.defaultView?.innerWidth ?? 0) - 328)),
              }
            : where
        }
        onSubmit={(event) => {
          event.preventDefault();
          saveComment();
        }}
      >
        <textarea
          ref={(field) => focusRoute(field, "person", "opened an annotation comment field", { preventScroll: true })}
          rows={2}
          value={comment}
          placeholder={t("annotations.placeholder")}
          aria-label={t("annotations.placeholder")}
          onChange={(event) => setComment(event.target.value)}
          onKeyDown={(event) => {
            if (event.key === "Enter" && !event.shiftKey) {
              event.preventDefault();
              saveComment();
            } else if (event.key === "Escape") {
              event.preventDefault();
              setCommenting(undefined);
              setTarget(undefined);
            }
          }}
        />
        <Button bare type="submit" className="cv-annotation-add" disabled={!comment.trim()}>
          {t("annotations.add")}
        </Button>
      </form>,
      doc.body,
    );
  return createPortal(
    <>
      <button
        ref={chip}
        style={where}
        type="button"
        className="cv-selection-reply ui-glass"
        data-look={current}
        data-hidden={hidden ? "true" : undefined}
        aria-hidden={hidden ? true : undefined}
        aria-label={label}
        // tooltip-allow: only the icon look has a tooltip; the chip look shows its words and has none.
        title={current === "icon" ? label : undefined}
        // Pressing the chip keeps the selection it quotes.
        onPointerDown={(event) => event.preventDefault()}
        onMouseDown={(event) => event.preventDefault()}
        onClick={quote}
      >
        <Quote size={14} />
        {current === "chip" && <span>{label}</span>}
      </button>
      <Button
        bare
        className="cv-selection-comment ui-glass"
        data-look={current}
        data-hidden={hidden ? "true" : undefined}
        // Beside Reply, at its right edge (the chip's own width, measured with it).
        style={
          placed
            ? { left: placed.left + (chip.current?.offsetWidth ?? 0) + 4, top: placed.top }
            : { visibility: "hidden", pointerEvents: "none", left: 0, top: 0 }
        }
        aria-label={t("annotations.comment")}
        onPointerDown={(event) => event.preventDefault()}
        onMouseDown={(event) => event.preventDefault()}
        onClick={startComment}
      >
        <Icon name="agent.chat" size={14} />
        {current === "chip" && <span>{t("annotations.comment")}</span>}
      </Button>
    </>,
    doc.body,
  );
}

// The pane draws again on every streamed token (its snapshot is new each time); these take no props that change
// with it, so they draw only when their own props or state do (bench/transcript-scroll-roundtrip.bench.ts, STREAM=1).
export const SelectionReplyChip = memo(SelectionReplyChipView);
