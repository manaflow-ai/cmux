// The preview window: a floating panel inside the agent pane that shows the chat's newest frame
// live. Drag it by its header, resize it from the corner, collapse it to a pill, expand it to
// fill the pane, hide it. Its place, size and state persist per pane (dockState.ts). It appears
// only once the chat has a frame, and polls for the newest one only while a turn runs and the
// window is on screen. Pure CSS and pointer events.
// Leo, 2026-11-24: "we can also drag and shrink and expand and hide the preview window".
// Off by default (Settings > Agent Chat > Floating Turn Preview, `agentPane.display.framesPreview`, the
// person's alone): it used to open by itself over the chat as soon as acpmux kept a frame, a picture
// of the cmux window in a turn that customized the app (issue 73995). Off, nothing draws and the chat
// never asks acpmux for a frame.
import { observeElementResize } from "../../../ui/sharedResizeObserver";
import { isPageHidden, onPageVisibilityChange, startVisibleInterval } from "../../../ui/visibleInterval";
import {
  useCallback,
  useEffect,
  useLayoutEffect,
  useReducer,
  useRef,
  useState,
  type PointerEvent as ReactPointerEvent,
  memo,
} from "react";
import { flushSync } from "react-dom";
import { useT } from "../i18n";
import { useFramesPreviewOn } from "../chatDisplay";
import {
  dockReducer,
  initialDock,
  loadDock,
  saveDock,
  shownSize,
  type Bounds,
  type DockMode,
  type DockState,
} from "./dockState";
import type { TurnFrame } from "./turnFrames";
import "./liveFrames.css";

export type LatestFrame = (sinceSeq: number) => Promise<{ frame?: TurnFrame; seq: number }>;
const POLL_MS = 1500;

type FramesDockProps = {
  /// Names this pane's saved place.
  pane: string;
  /// The newest frame since a seq; absent where acpmux has no frames (nothing draws).
  latest: LatestFrame | undefined;
  /// A turn is running: the only time the window polls.
  working: boolean;
  onOpen?: (src: string, alt: string) => void;
};

/// The setting's gate: off (the default), no window, no read of acpmux's frames.
function FramesDockView(props: FramesDockProps) {
  return useFramesPreviewOn() ? <FramesDockWindow {...props} /> : null;
}

function FramesDockWindow({ pane, latest, working, onOpen }: FramesDockProps) {
  const t = useT();
  const layer = useRef<HTMLDivElement>(null);
  const [frame, setFrame] = useState<TurnFrame>();
  const hasFrame = frame !== undefined;
  const seq = useRef(0);
  const bounds = (): Bounds => {
    const box = layer.current?.getBoundingClientRect();
    return { width: box?.width || 600, height: box?.height || 400 };
  };
  const [dock, dispatch] = useReducer(
    dockReducer,
    undefined,
    (): DockState => loadDock(pane) ?? initialDock({ width: 600, height: 700 }),
  );
  const loaded = useRef(false);
  // The first measure: a place never saved is the pane's corner; a saved one is fitted to the pane.
  useLayoutEffect(() => {
    if (loaded.current || !frame) return;
    const box = layer.current?.getBoundingClientRect();
    if (box && (box.width <= 0 || box.height <= 0)) return;
    loaded.current = true;
    dispatch({ type: "fit", pane: box ? { width: box.width, height: box.height } : bounds() });
  }, [frame]);
  useEffect(() => {
    saveDock(pane, dock);
  }, [pane, dock]);
  useLayoutEffect(() => {
    const element = layer.current;
    if (!element) return;
    const doc = element.ownerDocument;
    const visibilityDoc = doc && typeof doc.addEventListener === "function" ? doc : undefined;
    let active = true;
    let lastW = 0;
    let lastH = 0;
    let pendingFit = false;
    if (isPageHidden(visibilityDoc)) {
      pendingFit = true;
    } else {
      const initial = element.getBoundingClientRect();
      if (initial.width > 0 && initial.height > 0) {
        lastW = initial.width;
        lastH = initial.height;
      }
    }
    let observing = false;
    const stopResize = observeElementResize(element, () => {
      if (isPageHidden(visibilityDoc)) {
        pendingFit = true;
        return;
      }
      pendingFit = false;
      const box = element.getBoundingClientRect();
      if (box.width <= 0 || box.height <= 0) return;
      if (loaded.current && box.width === lastW && box.height === lastH) return;
      lastW = box.width;
      lastH = box.height;
      loaded.current = true;
      const next = { width: box.width, height: box.height };
      const apply = () => {
        if (active) dispatch({ type: "fit", pane: next });
      };
      return observing ? () => flushSync(apply) : apply;
    });
    observing = true;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden || !pendingFit || !active) return;
      pendingFit = false;
      const box = element.getBoundingClientRect();
      if (box.width <= 0 || box.height <= 0) return;
      if (loaded.current && box.width === lastW && box.height === lastH) return;
      lastW = box.width;
      lastH = box.height;
      loaded.current = true;
      const next = { width: box.width, height: box.height };
      flushSync(() => dispatch({ type: "fit", pane: next }));
    }, visibilityDoc);
    return () => {
      active = false;
      stopVisibility();
      stopResize();
    };
  }, [hasFrame]);

  // A new chat starts from its own frames synchronously on frame 0.
  const [trackedFeed, setTrackedFeed] = useState(() => ({ pane, latest }));
  if (trackedFeed.pane !== pane || trackedFeed.latest !== latest) {
    setTrackedFeed({ pane, latest });
    if (frame !== undefined) setFrame(undefined);
  }
  useLayoutEffect(() => {
    seq.current = 0;
  }, [pane, latest]);
  const pull = useCallback(async () => {
    if (!latest) return;
    try {
      const next = await latest(seq.current);
      seq.current = next.seq;
      if (next.frame) setFrame(next.frame);
    } catch {
      // The next tick asks again.
    }
  }, [latest]);
  // One read to learn whether the chat has any frame at all (the window appears only then).
  useEffect(() => {
    void pull();
  }, [pull]);
  // A turn starting brings a hidden window back as its pill.
  const wasWorking = useRef(false);
  useEffect(() => {
    if (working && !wasWorking.current && dock.mode === "hidden") {
      dispatch({ type: "mode", mode: "pill", pane: bounds() });
    }
    wasWorking.current = working;
  }, [working, dock.mode]);
  const visible = frame !== undefined && dock.mode !== "hidden";
  // Live: poll only while a turn runs, the window shows, and the page is visible.
  useEffect(() => {
    if (!working || !visible) return;
    return startVisibleInterval(() => void pull(), POLL_MS, { immediate: true });
  }, [working, visible, pull]);

  const drag = useRef<{ x: number; y: number; kind: "move" | "resize" }>(null);
  const begin = (kind: "move" | "resize") => (event: ReactPointerEvent<HTMLElement>) => {
    if (event.button !== 0 || dock.mode === "full") return;
    if (kind === "move" && (event.target as HTMLElement).closest("button")) return;
    drag.current = { x: event.clientX, y: event.clientY, kind };
    event.currentTarget.setPointerCapture(event.pointerId);
    event.preventDefault();
  };
  const track = (event: ReactPointerEvent<HTMLElement>) => {
    const from = drag.current;
    if (!from) return;
    const dx = event.clientX - from.x;
    const dy = event.clientY - from.y;
    drag.current = { ...from, x: event.clientX, y: event.clientY };
    dispatch(
      from.kind === "move"
        ? { type: "move", dx, dy, pane: bounds() }
        : { type: "resize", dw: dx, dh: dy, pane: bounds() },
    );
  };
  const end = (event: ReactPointerEvent<HTMLElement>) => {
    drag.current = null;
    if (event.currentTarget.hasPointerCapture(event.pointerId))
      event.currentTarget.releasePointerCapture(event.pointerId);
  };
  const mode = (next: DockMode) => () => dispatch({ type: "mode", mode: next, pane: bounds() });

  if (!latest || !frame || dock.mode === "hidden") return null;
  const title = t("header.preview");
  const size = shownSize(dock);
  const full = dock.mode === "full";
  const style = full
    ? undefined
    : { transform: `translate(${dock.x}px, ${dock.y}px)`, width: size.width, height: size.height };
  return (
    <div ref={layer} className="acpmux-frames-dock-layer">
      <section className="acpmux-frames-dock ui-glass" data-mode={dock.mode} style={style} aria-label={title}>
        <header
          className="acpmux-frames-dock__head"
          onPointerDown={begin("move")}
          onPointerMove={track}
          onPointerUp={end}
          onPointerCancel={end}
          onDoubleClick={mode(dock.mode === "pill" ? "open" : "pill")}
        >
          <span className="acpmux-frames-dock__title">{title}</span>
          <button
            type="button"
            className="acpmux-frames-dock__button"
            aria-label={t(dock.mode === "pill" ? "render.expand" : "render.collapse")}
            title={t(dock.mode === "pill" ? "render.expand" : "render.collapse")}
            onClick={mode(dock.mode === "pill" ? "open" : "pill")}
          >
            {dock.mode === "pill" ? "▢" : "–"}
          </button>
          {dock.mode !== "pill" && (
            <button
              type="button"
              className="acpmux-frames-dock__button"
              aria-label={t(full ? "render.collapse" : "render.expand")}
              title={t(full ? "render.collapse" : "render.expand")}
              onClick={mode(full ? "open" : "full")}
            >
              {full ? "⤡" : "⤢"}
            </button>
          )}
          <button
            type="button"
            className="acpmux-frames-dock__button"
            aria-label={t("managed.hide")}
            title={t("managed.hide")}
            onClick={mode("hidden")}
          >
            ×
          </button>
        </header>
        {dock.mode !== "pill" && (
          <button
            type="button"
            className="acpmux-frames-dock__body"
            onClick={() => onOpen?.(frame.full, title)}
            disabled={!onOpen}
          >
            <img src={frame.full} alt={title} draggable={false} />
          </button>
        )}
        {dock.mode === "open" && (
          <hr
            className="acpmux-frames-dock__grip"
            aria-label={t("turnFrames.resize")}
            onPointerDown={begin("resize")}
            onPointerMove={track}
            onPointerUp={end}
            onPointerCancel={end}
          />
        )}
      </section>
    </div>
  );
}

// The pane draws again on every streamed token (its snapshot is new each time); these take no props that change
// with it, so they draw only when their own props or state do (bench/transcript-scroll-roundtrip.bench.ts, STREAM=1).
export const FramesDock = memo(FramesDockView);
