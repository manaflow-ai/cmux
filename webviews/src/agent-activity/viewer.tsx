// The Agent Activity frame viewer: every screenshot the helper kept for a session, in order, one at
// a time. Previous and Next (and Left / Right, Home / End) step through them; the bar names the step
// that made the frame, its time and the position ("4 of 12"); the filmstrip under it shows every
// frame and opens one on a click. The split layout shows it inline; the timeline and grid open it
// over the page (FrameDialog). Frames load lazily through the host and stay bounded: the viewer
// keeps the shown frame and its two neighbours, the filmstrip only the thumbnails in view. A frame
// whose full size is still on its way shows its thumbnail in the same place, so the stage is never
// blank. Dragging across the frame or the filmstrip scrubs through the frames, and Full Screen (F)
// fills the page with the viewer until Escape or the button again.
import { hasIntersectionObserver, observeElementIntersection } from "../ui/sharedIntersectionObserver";
import {
  createContext,
  memo,
  use,
  useCallback,
  useEffect,
  useRef,
  useState,
  type CSSProperties,
  type PointerEvent,
  type RefObject,
} from "react";
import { Dialog } from "../ui/Dialog";
import { watchPress } from "../ui/pressRelease";
import { keyedIconProps } from "../ui/DialogButton";
import {
  displayFrame,
  frameEvents,
  frameIndex,
  frameWindow,
  positionText,
  selectedEvents,
  stepLabel,
  type ActivityEvent,
  type ActivityFrame,
  type ActivityFrameSize,
  type ActivitySession,
  type ActivityState,
} from "./model";
import { intl } from "../ui/intl";

/** Reads one frame from the host as an image URL (`cmux.agentActivity.frame`). */
export type FrameLoader = (frame: ActivityFrame, size: ActivityFrameSize, session: string) => Promise<string>;

const FrameLoaderContext = createContext<FrameLoader>(() => Promise.reject(new Error("no frame loader")));
export const FrameLoaderProvider = FrameLoaderContext.Provider;

/** The frame step a key asks for: Left / Right one frame, Home / End the first or last; undefined for
 * any other key or a chord (those belong to the host). */
export function frameKeyStep(
  event: Pick<KeyboardEvent, "key" | "metaKey" | "ctrlKey" | "altKey"> & {
    shiftKey?: boolean;
    defaultPrevented?: boolean;
    isComposing?: boolean;
    keyCode?: number;
  },
) {
  if (event.defaultPrevented || event.isComposing || event.keyCode === 229) return undefined;
  if (event.metaKey || event.ctrlKey || event.altKey || event.shiftKey) return undefined;
  if (event.key === "ArrowLeft") return -1;
  if (event.key === "ArrowRight") return 1;
  if (event.key === "Home") return -Infinity;
  if (event.key === "End") return Infinity;
  return undefined;
}

/** A key typed into a field, or one a control uses to move inside itself, is not a frame step. */
function ownsArrows(target: EventTarget | null): boolean {
  if (!(target instanceof Element)) return false;
  if (target instanceof HTMLElement && target.isContentEditable) return true;
  return (
    target.closest("input, textarea, select, [role=toolbar], [role=radiogroup], [role=listbox], [role=menu]") !== null
  );
}

const timeFormat = intl.DateTimeFormat(undefined, { hour: "numeric", minute: "2-digit", second: "2-digit" });
export const frameTime = (event: ActivityEvent) => timeFormat.format(event.time);

/** Whether `element` is in view of its scroller (always, where IntersectionObserver is missing). */
function useInView(): [(element: Element | null) => void, boolean] {
  const [element, setElement] = useState<Element | null>(null);
  const [inView, setInView] = useState(typeof IntersectionObserver === "undefined");
  useEffect(() => {
    if (!element || !hasIntersectionObserver(element)) return;
    // A margin past each edge, so a thumbnail is there by the time a scroll shows it.
    return observeElementIntersection(element, (entry) => setInView(entry.isIntersecting), {
      rootMargin: "200px",
    });
  }, [element]);
  return [setElement, inView];
}

/** Left / Right (Home / End) step the shown frames wherever focus is not in a field or a control that
 * moves with the arrows: in the split layout and in the dialog over the timeline or grid alike (only
 * one viewer is ever shown). F turns Full Screen on or off and Escape leaves it. A chord stays the
 * host's. */
export function useFrameKeys(
  step: (delta: number) => void,
  full: boolean,
  setFull: ((on: boolean) => void) | undefined,
) {
  const latest = useRef({ step, full, setFull });
  latest.current = { step, full, setFull };
  useEffect(() => {
    const onKey = (event: KeyboardEvent) => {
      if (event.defaultPrevented || event.isComposing || event.keyCode === 229 || ownsArrows(event.target)) return;
      const chord = event.metaKey || event.ctrlKey || event.altKey;
      const { setFull } = latest.current;
      if (!chord && setFull && (event.key === "f" || event.key === "F")) {
        event.preventDefault();
        setFull(!latest.current.full);
        return;
      }
      if (!chord && !event.shiftKey && event.key === "Escape" && latest.current.full) {
        event.preventDefault();
        setFull?.(false);
        return;
      }
      const delta = frameKeyStep(event);
      if (delta === undefined) return;
      event.preventDefault();
      latest.current.step(delta);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, []);
}

/** A frame's image while `enabled`; dropped again when it is not (out of view). */
function useFrameImage(frame: ActivityFrame | undefined, size: ActivityFrameSize, session: string, enabled: boolean) {
  const load = use(FrameLoaderContext);
  const [image, setImage] = useState<{ key: string; src: string }>();
  const key = frame && !frame.expired && enabled ? `${session}|${size}|${frame.blob}` : undefined;
  useEffect(() => {
    if (!key || !frame) return;
    let live = true;
    load(frame, size, session).then(
      (src) => live && setImage({ key, src }),
      () => undefined,
    );
    return () => {
      live = false;
      setImage(undefined);
    };
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- `key` names the frame, its size and its session.
  }, [key, load]);
  return image?.key === key ? image?.src : undefined;
}

const EMPTY_IDS = new Set<string>();

/** The full frames of the window around `index` (frameWindow), by `session|blob`: each asked for once
 * while it is wanted (a quick run of steps does not ask again for a frame on its way), and dropped
 * when the viewer moves away from it. */
function useFrameWindow(frames: readonly ActivityEvent[], index: number, session: string): Map<string, string> {
  const load = use(FrameLoaderContext);
  const [images, setImages] = useState<Map<string, string>>(() => new Map());
  const wanted = frameWindow(frames, index).map((frame) => ({ frame, id: `${session}|${frame.blob}` }));
  const key = wanted.map((entry) => entry.id).join("\n");
  const wantedIDs = useRef<Set<string>>(EMPTY_IDS);
  const pending = useRef<Set<string>>(new Set());
  useEffect(() => {
    if (wanted.length === 0) {
      wantedIDs.current = EMPTY_IDS;
      setImages((current) => (current.size === 0 ? current : new Map()));
      return;
    }
    const ids = new Set(wanted.map((entry) => entry.id));
    wantedIDs.current = ids;
    setImages((current) => {
      const kept = new Map([...current].filter(([id]) => ids.has(id)));
      return kept.size === current.size ? current : kept;
    });
    for (const { frame, id } of wanted) {
      if (images.has(id) || pending.current.has(id)) continue;
      pending.current.add(id);
      load(frame, "full", session).then(
        (src) => {
          pending.current.delete(id);
          if (!wantedIDs.current.has(id)) return;
          setImages((current) => (current.get(id) === src ? current : new Map(current).set(id, src)));
        },
        () => pending.current.delete(id),
      );
    }
    // oxlint-disable-next-line react-hooks/exhaustive-deps -- `key` names every wanted frame and its session.
  }, [key, load]);
  return images;
}

function Chevron({ back }: { back?: boolean }) {
  return (
    <svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true">
      <path d={back ? "M9.75 4.25 6 8l3.75 3.75" : "M6.25 4.25 10 8l-3.75 3.75"} />
    </svg>
  );
}

function FullGlyph({ exit }: { exit?: boolean }) {
  return (
    <svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true">
      <path d={exit ? "M6.5 2.5v4h-4m7-4v4h4m-7 7v-4h-4m7 4v-4h4" : "M2.5 6.5v-4h4m3 0h4v4m-11 3v4h4m3 0h4v-4"} />
    </svg>
  );
}

/** Dragging across the frame scrubs through the frames: right goes later, left earlier, a frame per
 * step of the stage's width over the frame count (at least 12 px, at most 80 px). */
function useDragScrub(count: number, index: number, goTo: (index: number) => void) {
  const drag = useRef<{ x: number; from: number; perFrame: number } | undefined>(undefined);
  // The scrub ends on its pointerup or pointercancel, and also where the page never hears one: the
  // window's blur, or a move with no button down (pressRelease.ts).
  const stopPress = useRef<() => void>(undefined);
  useEffect(() => () => stopPress.current?.(), []);
  return {
    onPointerDown(event: PointerEvent<HTMLElement>) {
      if (event.button !== 0 || count < 2) return;
      const width = event.currentTarget.clientWidth || 0;
      drag.current = { x: event.clientX, from: index, perFrame: Math.min(Math.max(width / count, 12), 80) };
      event.currentTarget.setPointerCapture?.(event.pointerId);
      stopPress.current?.();
      stopPress.current = watchPress(event.currentTarget.ownerDocument, {
        pointerId: event.pointerId,
        end: () => {
          stopPress.current = undefined;
          drag.current = undefined;
        },
      });
    },
    onPointerMove(event: PointerEvent<HTMLElement>) {
      const start = drag.current;
      if (start) goTo(start.from + Math.round((event.clientX - start.x) / start.perFrame));
    },
  };
}

function CloseGlyph() {
  return (
    <svg viewBox="0 0 16 16" width="16" height="16" aria-hidden="true">
      <path d="m4.5 4.5 7 7m0-7-7 7" />
    </svg>
  );
}

/** A frame's thumbnail, loaded while it is in view. The caller supplies the button around it. */
export const FrameThumb = memo(function FrameThumb({ event, session }: { event: ActivityEvent; session: string }) {
  const frame = displayFrame(event);
  const [ref, inView] = useInView();
  const src = useFrameImage(frame, "thumb", session, inView);
  const ratio = frame && frame.width > 0 && frame.height > 0 ? `${frame.width} / ${frame.height}` : undefined;
  return (
    <span ref={ref} className="thumb" style={{ aspectRatio: ratio }}>
      {src ? <img src={src} alt="" draggable={false} /> : null}
    </span>
  );
});

const FilmstripItem = memo(function FilmstripItem({
  event,
  at,
  current,
  currentRef,
  session,
  strings,
  onPick,
}: {
  event: ActivityEvent;
  at: number;
  current: boolean;
  currentRef: RefObject<HTMLButtonElement | null> | undefined;
  session: string;
  strings: ActivityState["strings"];
  onPick(index: number): void;
}) {
  const label = stepLabel(event, strings);
  const time = frameTime(event);
  return (
    <button
      type="button"
      data-at={at}
      ref={currentRef}
      className={`film ${event.ok ? "" : "bad"}`}
      aria-current={current || undefined}
      aria-label={`${label}, ${time}`}
      title={`${label} · ${time}`}
      onClick={() => onPick(at)}
    >
      <FrameThumb event={event} session={session} />
    </button>
  );
});

const Filmstrip = memo(function Filmstrip({
  frames,
  index,
  session,
  strings,
  onPick,
}: {
  frames: readonly ActivityEvent[];
  index: number;
  session: string;
  strings: ActivityState["strings"];
  onPick(index: number): void;
}) {
  const current = useRef<HTMLButtonElement | null>(null);
  useEffect(() => {
    current.current?.scrollIntoView?.({ block: "nearest", inline: "nearest" });
  }, [index]);
  // A press dragged along the strip shows each frame it passes over.
  const scrub = (event: PointerEvent<HTMLElement>) => {
    if (!(event.buttons & 1) || !(event.target instanceof Element)) return;
    const film = event.target.closest<HTMLElement>("[data-at]");
    if (film) onPick(Number(film.dataset.at));
  };
  return (
    <div className="filmstrip" onPointerMove={scrub}>
      {frames.map((event, at) => (
        <FilmstripItem
          key={event.seq}
          event={event}
          at={at}
          current={at === index}
          currentRef={at === index ? current : undefined}
          session={session}
          strings={strings}
          onPick={onPick}
        />
      ))}
    </div>
  );
});

/** The viewer over the selected session: the frame, its bar, and the filmstrip. */
export function FrameViewer({
  state,
  dispatch,
  session,
  onClose,
}: {
  state: ActivityState;
  dispatch: (action: any) => void;
  session: ActivitySession;
  /** Shown over the page: a Close button in the bar (the dialog owns the keys). */
  onClose?: () => void;
}) {
  const frames = frameEvents(selectedEvents(state));
  const index = frameIndex(state);
  return (
    <FrameViewerInner
      frames={frames}
      index={index}
      full={state.fullFrame === true}
      session={session}
      strings={state.strings}
      dispatch={dispatch}
      onClose={onClose}
    />
  );
}

const FrameViewerInner = memo(function FrameViewerInner({
  frames,
  index,
  full,
  session,
  strings,
  dispatch,
  onClose,
}: {
  frames: readonly ActivityEvent[];
  index: number;
  full: boolean;
  session: ActivitySession;
  strings: ActivityState["strings"];
  dispatch: (action: any) => void;
  onClose?: () => void;
}) {
  const event = frames[index];
  const frame = event && displayFrame(event);
  const images = useFrameWindow(frames, index, session.id);
  const src = frame && images.get(`${session.id}|${frame.blob}`);
  // The thumbnail stands in only while the full frame is on its way.
  const thumb = useFrameImage(frame, "thumb", session.id, !src);
  const setFull = (on: boolean) => {
    if (event || !on) dispatch({ type: "full", on });
  };
  const navRef = useRef({ frames, eventSeq: event?.seq, dispatch });
  navRef.current = { frames, eventSeq: event?.seq, dispatch };
  const goTo = useCallback((target: number) => {
    const { frames: currentFrames, eventSeq, dispatch: send } = navRef.current;
    const next = currentFrames[Math.min(Math.max(target, 0), currentFrames.length - 1)];
    if (next && next.seq !== eventSeq) send({ type: "scrub", seq: next.seq });
  }, []);
  const step = (delta: number) => goTo(index + delta);
  // With no frame there is nothing to fill the page with, so F stays a plain key (unless it is on).
  useFrameKeys(step, full, event || full ? setFull : undefined);
  const drag = useDragScrub(frames.length, index, goTo);
  const shownSrc = src ?? thumb;
  // The frame's own shape, fitted in the stage at no more than its own width: the thumbnail and the
  // full frame fill the same box, so nothing moves when the full one arrives.
  const box: CSSProperties | undefined =
    frame && frame.width > 0 && frame.height > 0
      ? ({ "--frame-ratio": frame.width / frame.height, "--frame-width": `${frame.width}px` } as CSSProperties)
      : undefined;
  const image = event && shownSrc && (
    <img src={shownSrc} alt={stepLabel(event, strings)} draggable={false} data-placeholder={!src || undefined} />
  );
  return (
    <div className="viewer" data-inline={!onClose || undefined} data-full={full || undefined}>
      <div className="viewer-stage" data-scrubs={frames.length > 1 || undefined} {...drag}>
        {!event ? (
          <span className="viewer-empty">{strings.noFrames}</span>
        ) : frame?.expired ? (
          <span className="viewer-empty">{strings.noFrame}</span>
        ) : image && box ? (
          <span className="viewer-frame" style={box}>
            {image}
          </span>
        ) : image ? (
          image
        ) : (
          <span className="viewer-loading" aria-busy="true" />
        )}
      </div>
      {(event || onClose) && (
        <div className="viewer-bar">
          <button
            type="button"
            className="viewer-button"
            disabled={index <= 0}
            {...keyedIconProps(strings.previous, "left")}
            onClick={() => step(-1)}
          >
            <Chevron back />
          </button>
          <button
            type="button"
            className="viewer-button"
            disabled={index < 0 || index >= frames.length - 1}
            {...keyedIconProps(strings.next, "right")}
            onClick={() => step(1)}
          >
            <Chevron />
          </button>
          {event && (
            <span className={`viewer-step ${event.ok ? "" : "bad"}`}>
              <b>{stepLabel(event, strings)}</b>
              {event.target ? <span>{event.target}</span> : null}
              <time dateTime={new Date(event.time).toISOString()}>{frameTime(event)}</time>
            </span>
          )}
          {frames.length > 0 && (
            <span className="viewer-position" aria-live="polite">
              {positionText(index, frames.length, strings)}
            </span>
          )}
          {event && (
            <button
              type="button"
              className="viewer-button"
              aria-pressed={full}
              aria-label={full ? strings.exitFullScreen : strings.fullScreen}
              aria-keyshortcuts="F"
              title={`${full ? strings.exitFullScreen : strings.fullScreen} F`}
              onClick={() => setFull(!full)}
            >
              <FullGlyph exit={full} />
            </button>
          )}
          {onClose && (
            <button
              type="button"
              className="viewer-button"
              {...keyedIconProps(strings.close, "escape")}
              onClick={onClose}
            >
              <CloseGlyph />
            </button>
          )}
        </div>
      )}
      {frames.length > 1 && (
        <Filmstrip frames={frames} index={index} session={session.id} strings={strings} onPick={goTo} />
      )}
    </div>
  );
});

/** The viewer over the timeline or grid: a frame clicked there opens here; Escape or Close ends it. */
export function FrameDialog({
  state,
  dispatch,
  session,
}: {
  state: ActivityState;
  dispatch: (action: any) => void;
  session: ActivitySession;
}) {
  const close = useCallback(() => dispatch({ type: "close" }), [dispatch]);
  return (
    <Dialog
      open
      onOpenChange={(open) => {
        // Escape leaves Full Screen first; the next one closes the viewer.
        if (!open) dispatch(state.fullFrame ? { type: "full", on: false } : { type: "close" });
      }}
      label={`${session.agentName} · ${session.label}`}
      className="ui-glass ui-glass-floats activity-viewer-dialog"
    >
      <header className="activity-viewer-title">
        <span className="dot" style={{ background: session.colorHex }} />
        <strong>{session.agentName}</strong>
        <span>{session.label}</span>
      </header>
      <FrameViewer state={state} dispatch={dispatch} session={session} onClose={close} />
    </Dialog>
  );
}
