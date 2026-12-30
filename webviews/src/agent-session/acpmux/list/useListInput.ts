// The reader's page-level input on the anchored list: what the shipped list installs on the scroller,
// the thread and the page around them (VirtualTranscript.tsx `TranscriptView`), with every move of the
// view made by the engine.
// - The wheel over Jump to latest and over the bottom stack's empty room scrolls the list
//   (wheelPassThrough.ts), and the wheel over the stack's own parts scrolls nothing.
// - A drag from the side gutters or the empty spacing selects text (conversation/gutterSelect.ts):
//   the selection's two end rows stay mounted (`ListEngine.keep`), and a drag past the view's edge
//   scrolls it as the reader's own scroll (`ListEngine.moveBy`).
// - A notched wheel eases its distance (wheelGlide.ts) on the engine's glide.
// - The Summary card and Session Info hold still while the reader scrolls (summary/heldWhileScrolling.ts).
// - End or Cmd-Down with the page focused goes to the latest message.
// - Tab lands on a row in view, a motion that starts out of view draws at its end, the scrollbar
//   fades with the scroll, Read aloud stops with its chat, and a send's motion tokens are read ahead.
// The fling's momentum after a jump is the engine's own (listEngine.ts `holdFling`).

import { useEffect, useLayoutEffect, useRef } from "react";
import { experimentArm } from "../../../experiments/experiment";
import { followShownScrollerFade, SHOWN_INK_PROPERTIES } from "../../../scrollers";
import { bezierAt } from "../../../ui/cubicBezier";
import { warmMotionTokens } from "../../../ui/motion/motionTokens";
import { keepTabOnScreen } from "../../../ui/tabReach";
import { onPageVisibilityChange } from "../../../ui/visibleInterval";
import { installGutterSelect } from "../conversation/gutterSelect";
import { endOffscreenMotion } from "../conversation/offscreenMotion";
import { stopReadingAloud } from "../conversation/readAloud";
import { thumbMotion } from "../conversation/thumbMotion.experiment";
import { userScrollIntent } from "../conversation/userScroll";
import { editableTarget } from "../conversation/wheelChain";
import { noteReaderScroll } from "../summary/heldWhileScrolling";
import { toLatestKey } from "../transcript/rowKeys";
import { type WheelMover, installWheelGlide } from "../wheelGlide";
import { installDockWheelHold, installWheelPassThrough } from "../wheelPassThrough";
import type { ListGlide } from "./listEngine";

/// The engine as this file reads it.
type InputView = {
  moveBy(delta: number, glide?: ListGlide): number;
  keep(ids: readonly string[]): void;
  watchReader(listener: () => void): () => void;
};

/// Tokens a send's commit reads on the scroller and the thread, and the motion gate's on the root
/// (VirtualTranscript.tsx `SEND_MOTION_TOKENS`).
const SEND_TOKENS = ["--agent-motion-send", "--agent-motion-move", "--agent-motion-in"] as const;
const GATE_TOKENS = ["--agent-motion-in", "--cmux-motion-stream"] as const;
/// The inputs besides the wheel that end a notch's glide where it is: the engine stops its glide at
/// each (`ListEngine.heard`), and the distance left of it goes with it.
const GLIDE_ENDS = ["pointerdown", "touchstart", "keydown"] as const;
const EMPTY_IDS: readonly string[] = [];

/// A notch's glide on the engine (wheelGlide.ts `WheelMover`). The engine ends its glide at every
/// input of the reader's, the next notch included, so the way left of a ride is kept on the ride's own
/// clock here: the next notch adds to it.
function engineMover(engine: InputView): WheelMover & { end(): void } {
  let ride: { finished: () => void; timer: ReturnType<typeof setTimeout> | undefined } | undefined;
  const end = () => {
    const over = ride;
    ride = undefined;
    if (!over) return;
    clearTimeout(over.timer);
    over.finished();
  };
  return {
    by(distance, duration, curve, _toEnd, finished) {
      end();
      const start = performance.now();
      const mine = { finished, timer: undefined as ReturnType<typeof setTimeout> | undefined };
      mine.timer = setTimeout(() => ride === mine && end(), duration);
      ride = mine;
      // The whole distance is glided: a notch is never further than the rows drawn around the view.
      engine.moveBy(distance, { viewports: Infinity, ms: () => duration, curve });
      return {
        remaining: () =>
          ride === mine
            ? distance * (1 - bezierAt(curve, Math.min(1, Math.max(0, (performance.now() - start) / duration))))
            : 0,
      };
    },
    // The engine's glide is over by now: the input that asked for the stop ended it.
    stop: end,
    end,
  };
}

export type ListInputProps = {
  sessionId: string | undefined;
  /// The bottom stack over the view's foot.
  dock: HTMLElement | null | undefined;
  /// End and Cmd-Down's move: Jump to latest's ride.
  toLatest: (path?: string) => void;
};

/// Installs the reader's page-level input. Call it after the engine took the scroller (`attach`).
export function useListInput(
  engine: InputView,
  parts: { scroller: React.RefObject<HTMLElement | null>; thread: React.RefObject<HTMLElement | null> },
  props: ListInputProps,
) {
  const { scroller, thread } = parts;
  const { sessionId, dock } = props;
  const now = useRef(props);
  useLayoutEffect(() => {
    now.current = props;
  });

  // Wheel over the stack's parts scrolls nothing (wheelPassThrough.ts installDockWheelHold).
  useEffect(() => (dock ? installDockWheelHold(dock) : undefined), [dock]);

  /// Ends a margin drag and lets its held rows go (gutterSelect.ts `release`).
  const gutterRelease = useRef<(() => void) | undefined>(undefined);
  useEffect(() => {
    const node = scroller.current;
    if (!node) return;
    const scrollBy = (delta: number) => void engine.moveBy(delta);
    // The chat's own transcript only (a replay has its own screen).
    const main = node.closest(".acpmux-stage")?.parentElement?.closest<HTMLElement>(".acpmux-main") ?? null;
    const removeWheel = main ? installWheelPassThrough(node, main, scrollBy) : undefined;
    const rows = thread.current;
    const gutter = rows
      ? installGutterSelect(
          node,
          rows,
          // The drag's scroll is the reader's input too: what waits on it lets go (`ListEngine.untilInput`).
          () => userScrollIntent(node).mark(),
          (held) => engine.keep(held ? held.map((row) => row.id) : EMPTY_IDS),
          main,
          scrollBy,
        )
      : undefined;
    gutterRelease.current = gutter?.release;
    const mover = engineMover(engine);
    const glide = installWheelGlide(node, mover);
    const page = node.ownerDocument;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) mover.end();
    }, page);
    for (let i = 0; i < GLIDE_ENDS.length; i += 1) {
      page.addEventListener(GLIDE_ENDS[i]!, mover.end, { capture: true, passive: true });
    }
    // End or Cmd-Down with the page focused scrolls nothing in the browser: go to the latest message,
    // as a row's End does (useListKeys.ts). Fields keep their keys.
    const endKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented || !toLatestKey(event) || event.target !== node.ownerDocument.body) return;
      if (editableTarget(event.target)) return;
      event.preventDefault();
      now.current.toLatest("end-key");
    };
    page.addEventListener("keydown", endKey);
    return () => {
      stopVisibility();
      page.removeEventListener("keydown", endKey);
      for (let i = 0; i < GLIDE_ENDS.length; i += 1) {
        page.removeEventListener(GLIDE_ENDS[i]!, mover.end, { capture: true });
      }
      glide.remove();
      mover.end();
      gutterRelease.current = undefined;
      gutter?.remove();
      engine.keep(EMPTY_IDS);
      removeWheel?.();
    };
  }, [engine, scroller, thread]);
  // A margin drag, or its selection, belongs to the chat it was made in.
  useEffect(() => () => gutterRelease.current?.(), [sessionId]);

  // The right-hand card holds what it shows until the reader's scroll settles (summary/heldWhileScrolling.ts).
  useEffect(() => engine.watchReader(noteReaderScroll), [engine]);

  // Tab into the rows lands on one in view, never one mounted past the edge (ui/tabReach.ts, #38090).
  useLayoutEffect(() => (scroller.current ? keepTabOnScreen(scroller.current) : undefined), [scroller]);
  // A CSS motion that starts out of view draws at its end (conversation/offscreenMotion.ts).
  useLayoutEffect(() => endOffscreenMotion(scroller.current), [scroller]);
  // The scrollbar fades with the scrolling marks, and to its near look as the pointer reaches it (scrollers.ts).
  useEffect(
    () =>
      scroller.current
        ? followShownScrollerFade(scroller.current, SHOWN_INK_PROPERTIES, experimentArm(thumbMotion))
        : undefined,
    [scroller],
  );
  // Read aloud speaks one of this chat's answers: another chat, or the list closing, stops it.
  useEffect(() => () => stopReadingAloud(), [sessionId]);
  // The send's motion tokens, read ahead of the send: read in its commit, each one recalculated the
  // page's style (ui/motion/motionTokens.ts keeps them per page and theme).
  useEffect(() => {
    const stops: (() => void)[] = [];
    const scrollerNode = scroller.current;
    const threadNode = thread.current;
    if (scrollerNode) stops.push(warmMotionTokens(scrollerNode, SEND_TOKENS));
    if (threadNode) stops.push(warmMotionTokens(threadNode, SEND_TOKENS));
    const root = scrollerNode?.ownerDocument.documentElement;
    if (root) stops.push(warmMotionTokens(root, GATE_TOKENS));
    return () => {
      for (let i = 0; i < stops.length; i += 1) stops[i]!();
    };
  }, [scroller, thread]);
}
