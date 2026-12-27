// A sent prompt's text with its inspector picks drawn as the composer's chip (composer/UIPickChip.tsx)
// in the message's one body: the element and a snippet of its text, opening the whole report in place
// with Collapse to fold it back (sentUIPickModel.ts). The text around each pick draws as `typed` does
// (PromptText.tsx PromptTyped). Its own file, so the bubble's renderer changes by one line.
import { Fragment, useContext, useLayoutEffect, type ReactNode, useRef } from "react";
import { BrowserPickChip } from "../composer/BrowserPickChip";
import { isBrowserPick } from "../composer/browserPickModel";
import { UIPickChip } from "../composer/UIPickChip";
import { FindReveal, foldFind } from "./chatFind";
import type { SentPromptSegment } from "./sentUIPickModel";
import { useTranscriptDisclosure } from "./transcriptDisclosureModel";
import { SentPromptFoldContext } from "./sentPromptFoldContext";

/// A pick's chip in a sent message, as the text file's chip it took the place of behaved
/// (InlinePromptContent.tsx PromptTextFile): its open state is the row's disclosure
/// (`prompt:<row>:<slot>`), so it outlives the row's mount and a restored message; opening it opens
/// the prompt's fold first, so the report never opens behind the clamp; and Find's current match in
/// its report opens the chip and the fold, and repaints, so the match is drawn.
export function SentUIPickChip({ slot, name, text }: { slot: string; name: string; text: string }) {
  const fold = useContext(SentPromptFoldContext);
  const [open, setOpen] = useTranscriptDisclosure(`prompt:${fold?.rowId ?? ""}:${slot}`);
  const reveal = useContext(FindReveal);
  const needle = fold && reveal && reveal.rowId === fold.rowId ? reveal.needle : "";
  const hit = Boolean(needle && foldFind(text).includes(needle));
  const openStateRef = useRef({ open, fold, setOpen });
  useLayoutEffect(() => {
    openStateRef.current = { open, fold, setOpen };
  });
  useLayoutEffect(() => {
    const state = openStateRef.current;
    if (!hit || (state.open && !state.fold?.collapsed)) return;
    if (state.fold?.collapsed) state.fold.open();
    state.setOpen(true);
    reveal?.repaint();
  }, [hit, reveal]);
  // A browser pick draws as the composer drew it: its number and comment (BrowserPickChip.tsx).
  const Chip = isBrowserPick({ text }) ? BrowserPickChip : UIPickChip;
  return (
    <Chip
      host="sent"
      name={name}
      text={text}
      open={open}
      onOpenChange={(next) => {
        if (next) fold?.open();
        setOpen(next);
      }}
    />
  );
}

export function SentUIPicks({
  segments,
  typed,
  slot,
}: {
  segments: SentPromptSegment[];
  /// `index`: the segment's place in `segments`.
  typed: (text: string, index: number) => ReactNode;
  /// Where the segments are in the prompt (its typed part), keying each pick's disclosure.
  slot: string;
}) {
  return (
    <>
      {segments.map((segment, index) => (
        <Fragment key={index}>
          {segment.kind === "text" ? (
            typed(segment.text, index)
          ) : (
            <SentUIPickChip slot={`${slot}:pick:${index}`} name={segment.name} text={segment.text} />
          )}
        </Fragment>
      ))}
    </>
  );
}
