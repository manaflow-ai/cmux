// An opened run of calls (ToolRun.tsx, ToolGroupRow.tsx) as Codex draws it: a 224px
// scroll box, faded at the top and bottom where more is hidden
// (runScroll.experiment.ts; Lucas, 2026-11-11). A short run draws as before: no fade, nothing to scroll.
import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { useCallback, useContext, useLayoutEffect, useRef, type ReactNode } from "react";
import { experimentArm } from "../../../experiments/experiment";
import { FindReveal } from "./chatFind";
import { runScroll } from "./runScroll.experiment";
import { ShimmerEnabledContext } from "./shimmerEnabledContext";

/// The fades say where more is hidden: `data-fade-top` once scrolled down, `data-fade-bottom` while
/// more is under the box. Written on the box itself, so a scroll draws the run again never.
/// `follow`: while a call runs, a box at its end stays at its end as lines arrive.
function useScrollFades(follow: boolean) {
  const box = useRef<HTMLDivElement>(null);
  const content = useRef<HTMLDivElement>(null);
  const atEnd = useRef(true);
  const following = useRef(follow);
  useLayoutEffect(() => {
    following.current = follow;
  }, [follow]);
  const scrollFrame = useRef(0);
  const mark = useCallback(() => {
    const node = box.current;
    if (!node) return;
    const top = node.scrollTop;
    const end = node.scrollHeight - node.clientHeight;
    const fadeTop = top > 1;
    const fadeBottom = top < end - 1;
    if (node.hasAttribute("data-fade-top") !== fadeTop) node.toggleAttribute("data-fade-top", fadeTop);
    if (node.hasAttribute("data-fade-bottom") !== fadeBottom) node.toggleAttribute("data-fade-bottom", fadeBottom);
    atEnd.current = top >= end - 1;
  }, []);
  const scheduleMark = useCallback(() => {
    if (scrollFrame.current) return;
    const win = box.current?.ownerDocument.defaultView;
    if (win?.requestAnimationFrame) {
      scrollFrame.current = win.requestAnimationFrame(() => {
        scrollFrame.current = 0;
        mark();
      });
    } else {
      mark();
    }
  }, [mark]);
  // Lines arrive, or one inside opens, without a scroll: the content's size says so.
  useLayoutEffect(() => {
    const node = box.current;
    const inner = content.current;
    if (!node || !inner) return;
    const stopResize = observeElementResize(inner, () => {
      const scrollHeight = node.scrollHeight;
      const end = scrollHeight - node.clientHeight;
      if (following.current && atEnd.current) {
        const nextTop = Math.max(0, end);
        atEnd.current = true;
        return () => {
          node.scrollTop = scrollHeight;
          const fadeTop = nextTop > 1;
          if (node.hasAttribute("data-fade-top") !== fadeTop) node.toggleAttribute("data-fade-top", fadeTop);
          if (node.hasAttribute("data-fade-bottom")) node.toggleAttribute("data-fade-bottom", false);
        };
      }
      const top = node.scrollTop;
      atEnd.current = top >= end - 1;
      return () => {
        const fadeTop = top > 1;
        const fadeBottom = top < end - 1;
        if (node.hasAttribute("data-fade-top") !== fadeTop) node.toggleAttribute("data-fade-top", fadeTop);
        if (node.hasAttribute("data-fade-bottom") !== fadeBottom) node.toggleAttribute("data-fade-bottom", fadeBottom);
      };
    });
    return () => {
      stopResize();
      if (scrollFrame.current) {
        node.ownerDocument.defaultView?.cancelAnimationFrame?.(scrollFrame.current);
        scrollFrame.current = 0;
      }
    };
  }, []);
  // A click inside (a call or its output opened) is the reader at work there: the box stops following
  // the end, so the line they opened stays in sight, until they scroll back to the end (`mark`).
  const hold = useCallback(() => {
    atEnd.current = false;
  }, []);
  // The running line's count names a call (FindReveal `toolId`, WorkingFor.tsx): the transcript
  // scrolls its row in, and the box scrolls the call in, a third down, as Find does a match. A text
  // match scrolls itself in through the boxes around it (VirtualTranscript.tsx `scrollRangeInBoxes`).
  const toolId = useContext(FindReveal)?.toolId;
  useLayoutEffect(() => {
    const node = box.current;
    if (!node || toolId === undefined) return;
    // Every call's step carries its id (`data-step-call`, ToolRunSteps.tsx, ToolGroupRow.tsx), an MCP
    // or edit call's too, whose own line has no `data-tool-id`.
    const call = [...node.querySelectorAll<HTMLElement>("[data-step-call], [data-tool-id]")].find(
      (element) => (element.dataset.stepCall ?? element.dataset.toolId) === toolId,
    );
    if (!call) return;
    const top = call.getBoundingClientRect().top - node.getBoundingClientRect().top + node.scrollTop;
    node.scrollTop = Math.max(0, top - node.clientHeight / 3);
    mark();
  }, [mark, toolId]);
  return { box, content, scheduleMark, hold };
}

export function RunScroll({ running = false, children }: { running?: boolean; children: ReactNode }) {
  const { box, content, scheduleMark, hold } = useScrollFades(running);
  if (experimentArm(runScroll) !== "box")
    return <ShimmerEnabledContext value={false}>{children}</ShimmerEnabledContext>;
  return (
    <div ref={box} className="cv-run-scroll" onScroll={scheduleMark} onClickCapture={hold}>
      <div ref={content}>
        <ShimmerEnabledContext value={false}>{children}</ShimmerEnabledContext>
      </div>
    </div>
  );
}
