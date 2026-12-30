// A message's text cut between whole lines past `lines` of them, with Show more / Show less under it
// (ExpandRow.tsx): a sent message's opened card (MessageCard.tsx) and an inbox thread's newest
// message (InboxNoticeCard.tsx). The cut is measured where the text wraps (lineCut.ts), never in
// the middle of a line, a chip or a code block, and again whenever the pane's width changes it.
// The caller owns whether it is open, so a virtualized row keeps it.
import { observeElementsResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { useId, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { flushSync } from "react-dom";
import { useT } from "../i18n";
import { ExpandRow } from "./ExpandRow";
import { CLAMPED_LINES, wholeLineCut } from "./lineCut";

export function ClampedText({
  expanded,
  onExpand,
  watch,
  className,
  lines = CLAMPED_LINES,
  children,
}: {
  expanded: boolean;
  onExpand(next: boolean): void;
  /// What the cut is measured again for when it changes (the text).
  watch: unknown;
  className: string;
  lines?: number;
  children: ReactNode;
}) {
  const t = useT();
  const id = useId();
  const ref = useRef<HTMLDivElement>(null);
  const [cutAt, setCutAt] = useState<number>();
  useLayoutEffect(() => {
    void watch;
    const node = ref.current;
    if (!node) return;
    const doc = node.ownerDocument;
    const readCut = () => {
      const limit = lines * parseFloat(doc.defaultView!.getComputedStyle(node).lineHeight);
      return node.scrollHeight > limit + 1 ? wholeLineCut(node, limit) : undefined;
    };
    let pending = isPageHidden(doc);
    let measured = !pending;
    let lastCut: number | undefined;
    if (!pending) {
      lastCut = readCut();
      setCutAt(lastCut);
    }
    const flushVisibleCut = () => {
      if (!pending || isPageHidden(doc)) return;
      pending = false;
      if (node.clientWidth <= 0 && node.clientHeight <= 0) return;
      const next = readCut();
      if (measured && next === lastCut) return;
      measured = true;
      lastCut = next;
      setCutAt(next);
    };
    // The pane's width decides the wrap and therefore the safe cut.
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (!hidden) flushVisibleCut();
    }, doc);
    if (pending && !isPageHidden(doc)) flushVisibleCut();
    const stopResize = observeElementsResize([node, node.firstElementChild], () => {
      if (isPageHidden(doc)) {
        pending = true;
        return;
      }
      if (node.clientWidth <= 0 && node.clientHeight <= 0) return;
      const next = readCut();
      if (measured && next === lastCut) return;
      measured = true;
      lastCut = next;
      return () => {
        // row-motion-ok: pre-paint ResizeObserver clamp commit in Phase 2 (not row self-motion)
        flushSync(() => setCutAt(next));
      };
    });
    return () => {
      stopVisibility();
      stopResize();
    };
  }, [watch, lines]);
  const cut = !expanded && cutAt !== undefined;
  return (
    <>
      <div
        id={id}
        ref={ref}
        className={`${className}${cut ? " is-cut" : ""}`}
        style={cut ? { maxHeight: cutAt } : undefined}
        onFocusCapture={cut ? () => onExpand(true) : undefined}
      >
        {children}
      </div>
      {cutAt !== undefined && (
        <ExpandRow
          className="cv-user__more cv-message__more"
          open={expanded}
          controls={id}
          onToggle={() => onExpand(!expanded)}
          label={t(expanded ? "message.less" : "message.more")}
        />
      )}
    </>
  );
}
