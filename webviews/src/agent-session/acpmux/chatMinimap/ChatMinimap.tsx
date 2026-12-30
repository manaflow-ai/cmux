// The VS Code Minimap (Leo, 2026-10-25: "minimap? i dont see any command for the vscode minimap"): a
// small picture of the whole chat at its right edge, off by default (agentPane.display.vscodeMinimap).
// One <canvas> (paint.ts), never a node per row; a scroll only moves the view box, by transform. It
// draws when the rows change (at most every REDRAW_MS, once a scroll rests), on a new size or theme,
// in a task posted after a frame. While a reply streams it is frozen (Leo, 2026-10-26: "Just don't have
// it do anything when a reply is streaming"): the rows above the reply draw once, the reply's place is
// a placeholder with a shimmer (chatMinimap.css), and it draws once when the reply ends. The box then
// moves only for the person's own scrolling, never for the transcript following the reply. Every listener, observer and timer goes on unmount.
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { observeRootAttributes } from "../../../ui/rootAttributeObserver";
import React, { memo, useEffect, useId, useLayoutEffect, useRef, useState } from "react";
import { layoutGeometry, transcriptColumn, type AcpmuxRow, type TranscriptLayout } from "../model";
import { useT } from "../i18n";
import { clearScrollOrigin, layoutScrollTop, physicalScrollTop } from "../conversation/scrollCoordinates";
import { useChatDisplay, useChatMinimap } from "../chatDisplay";
import { chatColumnOf, useChatSizing } from "../chatWidth";
import type { RowsChange } from "../threadMinimap/model";
import { stopScroll } from "../threadMinimap/scrollMotion";
import { watchPress } from "../../../ui/pressRelease";
import { THREAD_PADDING_TOP } from "../threadMinimap/model";

import {
  firstChangedRow,
  MINIMAP_BOTTOM,
  MINIMAP_EDGE,
  MINIMAP_TOP,
  minimapScale,
  minimapView,
  minimapWidth,
  paintMinimap,
  streamingRow,
  type MinimapColors,
} from "./paint";
import "./chatMinimap.css";
import { REDRAW_MS, placeholderLook } from "./chatMinimapModel";
import { writeScrollTop } from "../conversation/scrollController";
/// A scroll rests this long before rows measured while it moved draw (at most SCROLL_MAX_WAIT_MS late).
const SCROLL_REST_MS = 150;
const SCROLL_MAX_WAIT_MS = 1000;
/// The transcript follows the reply when it sits this close to its end (App.tsx keeps 4 px).
const LATEST_PX = 8;
/// The placeholder is never thinner than this, so a reply that just started still shows.
const MIN_PLACEHOLDER = 12;
const KEY_STEP = 40;
const PAGE_OVERLAP = 40;
/// A view too short for a useful map (a tiny pane) draws none.
const MIN_TRACK = 64;

type Props = {
  rows: readonly AcpmuxRow[];
  layout: TranscriptLayout;
  scroller: React.RefObject<HTMLElement | null>;
  /// The transcript's view height (above the room under the last row).
  viewportHeight: number;
  /// Where the transcript's mask ends the view (the composer's top).
  foot: number;
  /// The pane's width, for the right gutter.
  width: number;
  /// The room the column keeps at its right (VirtualTranscript's endReserve): the minimap's own while it
  /// is on (paint.ts MINIMAP_RESERVE), or the computer use preview's.
  endReserve?: number;
  scrolls: boolean;
  /// Where these rows first differ from the last render's (App.tsx rowsChange), if the transcript knows.
  change?: RowsChange;
};
type Source = { rows: readonly AcpmuxRow[]; layout: TranscriptLayout };

/// Draws nothing, and reads no row, unless the setting is on; the rows are tracked only then.
export function ChatMinimap(props: Props) {
  return useChatMinimap() ? <ChatMinimapOn {...props} /> : null;
}

/// The setting is on: draws when the right gutter has room for it.
function ChatMinimapOn(props: Props) {
  const track = Math.floor(props.foot - MINIMAP_TOP - MINIMAP_BOTTOM);
  // The right gutter of the column the chat really draws (Text Width, Full Width): none, no minimap.
  const sizing = useChatSizing();
  const column = chatColumnOf(useChatDisplay(), sizing.scale);
  const width = minimapWidth(transcriptColumn(props.width, column, props.endReserve).insetEnd);
  if (!width || !props.scrolls || track < MIN_TRACK) return null;
  return <VisibleChatMinimap props={props} track={track} width={width} />;
}

/// Only the visible map owns the row projection and its retained history.
type HoldBox = { top: number; height: number };

class StreamingRowTracker {
  private last: { rows: readonly AcpmuxRow[]; index: number } | undefined;
  private held: { streaming: number; track: number; box: HoldBox } | undefined;

  read(rows: readonly AcpmuxRow[], change: Props["change"]): number {
    const index = streamingRow(rows, this.last, change);
    this.last = { rows, index };
    return index;
  }

  /// Computes the streaming placeholder's box once from the current commit's layout when a reply
  /// starts streaming (or track height changes), returning a stable object reference on subsequent
  /// streaming tokens so memoized `Minimap` does not re-render per token.
  holdFor(streaming: number, track: number, layout: Props["layout"]): HoldBox | undefined {
    if (streaming < 0) {
      this.held = undefined;
      return undefined;
    }
    if (this.held && this.held.streaming === streaming && this.held.track === track) {
      return this.held.box;
    }
    const scale = minimapScale(layout.totalHeight, track);
    const geometry = layoutGeometry(layout);
    const from = streaming < geometry.count ? geometry.topAt(streaming) : layout.totalHeight;
    const top = Math.min(track - MIN_PLACEHOLDER, (from + THREAD_PADDING_TOP) * scale);
    const height = Math.min(track - top, Math.max(MIN_PLACEHOLDER, geometry.heightAt(streaming) * scale));
    const box = { top, height };
    this.held = { streaming, track, box };
    return box;
  }
}

function VisibleChatMinimap({ props, track, width }: { props: Props; track: number; width: number }) {
  // The rows reach the map through a ref: a token renders nothing in it.
  const { rows, layout } = props;
  const source = useRef<Source>({ rows, layout });
  const changed = useRef<(() => void) | undefined>(undefined);
  useLayoutEffect(() => {
    source.current = { rows, layout };
  }, [rows, layout]);
  useEffect(() => changed.current?.(), [rows, layout]);
  const [streamingTracker] = useState(() => new StreamingRowTracker());
  const streaming = streamingTracker.read(rows, props.change);
  const hold = streamingTracker.holdFor(streaming, track, layout);
  return (
    <Minimap
      source={source}
      changed={changed}
      streaming={streaming}
      hold={hold}
      scroller={props.scroller}
      viewportHeight={props.viewportHeight}
      track={track}
      width={width}
    />
  );
}

/// The theme's inks: the canvas's computed colors, which chatMinimap.css maps to the chat's tokens.
function readColors(canvas: HTMLCanvasElement): MinimapColors {
  const style = getComputedStyle(canvas);
  return { reply: style.color, prompt: style.borderTopColor, tool: style.borderBottomColor }; // prettier-ignore
}

const Minimap = memo(function Minimap({
  source,
  changed,
  streaming,
  hold,
  scroller,
  viewportHeight,
  track,
  width,
}: {
  source: React.RefObject<Source>;
  changed: React.RefObject<(() => void) | undefined>;
  streaming: number;
  hold: HoldBox | undefined;
  scroller: React.RefObject<HTMLElement | null>;
  viewportHeight: number;
  track: number;
  /// The strip's width in CSS px (paint.ts minimapWidth).
  width: number;
}) {
  const t = useT();
  const canvas = useRef<HTMLCanvasElement>(null);
  const view = useRef<HTMLDivElement>(null);
  const control = useRef<HTMLDivElement>(null);
  // The scrollbar controls the transcript: its id, given here when it has none.
  const ownId = useId();
  const [controls, setControls] = useState<string | undefined>(undefined);
  // A passive effect: the scroller is this component's parent, whose ref is attached after this
  // child's layout effects run.
  useEffect(() => {
    const node = scroller.current;
    if (!node) return;
    const { id, cleanup } = ensureScrollerId(node, ownId);
    setControls(id);
    return cleanup;
  }, [scroller, ownId]);
  const [dragging, setDragging] = useState(false);
  /// The placeholder over the streaming reply: its place on the map, set once per stream.
  const [look] = useState(placeholderLook);
  const live = useRef({ viewportHeight, track, streaming, width });
  useLayoutEffect(() => {
    live.current = { viewportHeight, track, streaming, width };
  }, [viewportHeight, track, streaming, width]);
  // What is drawn; `atLatest`: while a reply streams, whether the view box was last put at the end.
  // prettier-ignore
  const drawn = useRef({
    scale: 0, draws: 0, at: -Infinity, colors: undefined as MinimapColors | undefined,
    painted: undefined as Source | undefined, boxHeight: "", transform: "", ariaValueNow: "0", scrolledAt: -Infinity, atLatest: false, box: { top: 0, height: 0 }, boxScrolled: false,
  });
  type Timer = ReturnType<typeof setTimeout> | 0;
  const pending = useRef({ frame: 0, timer: 0 as Timer, post: 0 as Timer, sized: false, deferred: false });

  // The view box follows the scroll by transform alone, written only when its rounded value changes.
  /// The control's value: the share of the scroller's own range scrolled, written when it changes.
  const [placeValue] = useState(() => (scrollTop?: number) => {
    const node = scroller.current;
    const owner = control.current;
    if (!node || !owner) return;
    const range = node.scrollHeight - node.clientHeight;
    const top = scrollTop ?? layoutScrollTop(node);
    const now = String(range > 0 ? Math.round((100 * Math.min(range, Math.max(0, top))) / range) : 0);
    if (drawn.current.ariaValueNow !== now) {
      drawn.current.ariaValueNow = now;
      owner.setAttribute("aria-valuenow", now);
    }
  });
  const [placeView] = useState(() => () => {
    const node = scroller.current;
    const box = view.current;
    if (!node || !box) return;
    const { viewportHeight: height, track: rail } = live.current;
    const top = layoutScrollTop(node);
    const at = minimapView(top, height, drawn.current.scale, rail);
    // Where the box is drawn, which a press hit-tests against (it stays put while a reply streams).
    drawn.current.box = { top: Math.round(at.top * 4) / 4, height: Math.round(at.height * 4) / 4 };
    const transform = `translateY(${drawn.current.box.top}px)`;
    if (drawn.current.transform !== transform) box.style.transform = drawn.current.transform = transform;
    const boxHeight = `${drawn.current.box.height}px`;
    if (drawn.current.boxHeight !== boxHeight) box.style.height = drawn.current.boxHeight = boxHeight;
    placeValue(top);
  });
  /// While a reply streams, the rows' changes move nothing on the map, but the range grows under the
  /// reader: the value follows in the box's own frame (set by the scroll effect below).
  const valueFrame = useRef<() => void>(() => {});

  const [schedule] = useState(() => {
    const draw = () => {
      const state = pending.current;
      state.post = 0;
      const node = canvas.current;
      if (!node) return;
      if (isPageHidden(node.ownerDocument)) {
        state.deferred = true;
        return;
      }
      const record = drawn.current;
      const now = performance.now();
      const resting = now - record.scrolledAt;
      if (!state.sized && resting < SCROLL_REST_MS && now - record.at < SCROLL_MAX_WAIT_MS) {
        if (!state.timer) {
          state.timer = setTimeout(() => {
            state.timer = 0;
            frameThenDraw();
          }, SCROLL_REST_MS - resting);
        }
        return;
      }
      let whole = state.sized || !record.colors || !record.painted;
      state.sized = false;
      const { track: height, width } = live.current;
      const dpr = window.devicePixelRatio || 1;
      const pixelWidth = Math.round(width * dpr);
      const pixelHeight = Math.round(height * dpr);
      // Resizing the backing store clears it: only when the size or the screen's scale changed.
      if (node.width !== pixelWidth || node.height !== pixelHeight) {
        node.width = pixelWidth;
        node.height = pixelHeight;
        whole = true;
      }
      // While a reply streams, the picture stops above it: the rows before it (one draw when it starts,
      // or a resize or new theme), never the reply as it grows.
      const frozen = live.current.streaming;
      const all = frozen >= 0 ? source.current.rows.slice(0, frozen) : source.current.rows;
      const placed = source.current.layout;
      const scale = minimapScale(placed.totalHeight, height);
      const before = record.painted;
      // Nothing changed: no paint.
      const same = !whole && before && scale === record.scale && all.length === before.rows.length;
      if (same && firstChangedRow(all, placed, before) >= all.length) return;
      if (!record.colors) record.colors = readColors(node);
      record.at = performance.now();
      record.draws += 1;
      const ctx = node.getContext("2d");
      if (ctx)
        paintMinimap(ctx, all, placed, {
          width,
          height,
          dpr,
          scale,
          colors: record.colors,
        });
      record.scale = scale;
      record.painted = { rows: all, layout: placed };
      // The draws so far (tests, bench/thread-minimap-frame-cost.bench.ts).
      node.dataset.draws = String(record.draws);
      placeView();
    };
    /// The draw, after the next frame's rendering: a task posted from its requestAnimationFrame.
    const frameThenDraw = () => {
      const state = pending.current;
      if (state.frame || state.post) return;
      state.frame = requestAnimationFrame(() => {
        state.frame = 0;
        state.post = setTimeout(draw, 0);
      });
    };
    /// Draws after the next frame; `soon` (rows or colors changed) waits until REDRAW_MS after the last draw.
    return (soon: boolean) => {
      const state = pending.current;
      if (!soon) state.sized = true;
      const doc = canvas.current?.ownerDocument ?? scroller.current?.ownerDocument;
      if (isPageHidden(doc)) {
        state.deferred = true;
        return;
      }
      state.deferred = false;
      if (state.frame || state.post) return;
      const wait = soon ? drawn.current.at + REDRAW_MS - performance.now() : 0;
      if (wait > 0) {
        if (!state.timer) {
          state.timer = setTimeout(() => {
            state.timer = 0;
            frameThenDraw();
          }, wait);
        }
        return;
      }
      if (state.timer) clearTimeout(state.timer);
      state.timer = 0;
      frameThenDraw();
    };
  });

  // The rows changed (ChatMinimap's effect): a coalesced draw, unless a reply streams.
  useEffect(
    () =>
      bindChangedCallback(changed, () => {
        if (live.current.streaming < 0) schedule(true);
        else valueFrame.current();
      }),
    [changed, schedule],
  );
  // A new size: the next frame. The view box's height follows at once.
  useLayoutEffect(() => {
    placeView();
    schedule(false);
  }, [track, viewportHeight, width, placeView, schedule]);
  // A reply starts streaming: everything above it (the prompt that started it too) draws once as it
  // stands, and the reply's place on the map is the placeholder, sized now. It ends: one draw.
  useLayoutEffect(() => {
    schedule(false);
  }, [streaming, track, schedule]);

  // A reply starts streaming: the box freezes where the view is now, after the transcript has placed
  // itself (a passive effect runs after its layout effects), so its own follow never moves the box.
  useEffect(() => {
    const node = scroller.current;
    if (streaming < 0 || !node) return;
    const doc = node.ownerDocument;
    const sync = () => {
      if (isPageHidden(doc) || !node.isConnected) return;
      drawn.current.atLatest = node.scrollHeight - node.clientHeight - node.scrollTop <= LATEST_PX;
      placeView();
    };
    if (!isPageHidden(doc)) {
      sync();
      return;
    }
    let done = false;
    let stop = () => {};
    const replay = () => {
      if (done || isPageHidden(doc)) return;
      done = true;
      stop();
      sync();
    };
    stop = onPageVisibilityChange((hidden) => {
      if (!hidden) replay();
    }, doc);
    if (!isPageHidden(doc)) replay();
    return () => {
      done = true;
      stop();
    };
  }, [streaming, scroller, placeView]);

  useEffect(() => {
    const node = scroller.current;
    const state = pending.current;
    const recolor = () => {
      drawn.current.colors = undefined;
      schedule(true);
    };
    const resize = () => schedule(false);
    // A scroll only asks for one frame: the scroller is read and the view box written there, once a
    // frame however many scroll events came, and never inside the scroll event (no layout read there).
    const follow = () => {
      boxFrame = 0;
      const record = drawn.current;
      const scrolled = record.boxScrolled;
      record.boxScrolled = false;
      // Only the rows changed while a reply streams: the value alone.
      if (!scrolled) return placeValue();
      // While a reply streams, the transcript following it (its end, as the reply grows) leaves the box
      // where it was put when it reached the end; a scroll away from the end is the person's own, as
      // the transcript scrolls by itself only while it follows.
      if (live.current.streaming >= 0 && node) {
        const atLatest = node.scrollHeight - node.clientHeight - node.scrollTop <= LATEST_PX;
        if (atLatest && record.atLatest) return;
        record.atLatest = atLatest;
      } else record.atLatest = false;
      placeView();
    };
    const doc = node?.ownerDocument ?? canvas.current?.ownerDocument ?? document;
    let boxFrame = 0;
    let pendingFollow = false;
    const queueFollow = () => {
      if (isPageHidden(doc)) {
        pendingFollow = true;
        return;
      }
      if (!boxFrame) boxFrame = requestAnimationFrame(follow);
    };
    const scrolled = () => {
      drawn.current.scrolledAt = performance.now();
      drawn.current.boxScrolled = true;
      queueFollow();
    };
    valueFrame.current = queueFollow;
    const stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (state.frame) {
          cancelAnimationFrame(state.frame);
          state.frame = 0;
          state.deferred = true;
        }
        if (state.post) {
          clearTimeout(state.post);
          state.post = 0;
          state.deferred = true;
        }
        if (state.timer) {
          clearTimeout(state.timer);
          state.timer = 0;
          state.deferred = true;
        }
        if (boxFrame) {
          cancelAnimationFrame(boxFrame);
          boxFrame = 0;
          pendingFollow = true;
        }
        return;
      }
      if (state.deferred) {
        state.deferred = false;
        schedule(!state.sized);
      }
      if (pendingFollow) {
        pendingFollow = false;
        queueFollow();
      }
    }, doc);
    const stopTheme = observeRootAttributes(doc, ["class", "style", "data-theme"], recolor);
    window.addEventListener("resize", resize, { passive: true });
    node?.addEventListener("scroll", scrolled, { passive: true });
    return () => {
      stopVisibility();
      stopTheme();
      window.removeEventListener("resize", resize);
      node?.removeEventListener("scroll", scrolled);
      if (state.frame) cancelAnimationFrame(state.frame);
      if (boxFrame) cancelAnimationFrame(boxFrame);
      valueFrame.current = () => {};
      if (state.timer) clearTimeout(state.timer);
      if (state.post) clearTimeout(state.post);
      state.frame = 0;
      state.timer = 0;
      state.post = 0;
      state.deferred = false;
    };
  }, [scroller, placeView, placeValue, schedule]);

  /// Scrolls so map point `y` is at the view's middle, at once (VS Code's minimap jumps, then drags).
  const seek = (y: number, grab?: number) => {
    const node = scroller.current;
    const scale = drawn.current.scale;
    if (!node || scale <= 0) return;
    const offset = grab ?? live.current.viewportHeight / 2;
    stopScroll(node);
    writeScrollTop(node, physicalScrollTop(node, Math.max(0, y / scale - offset)), "minimap");
  };
  const press = useRef<{ pointer: number; grab: number; trackTop: number } | undefined>(undefined);
  const pendingSeek = useRef({ frame: 0, y: 0, grab: 0, dirty: false });
  // Stops following the press (watchPress); the map gone mid-drag leaves no listener behind.
  const stopPress = useRef<() => void>(undefined);
  useEffect(() => {
    const seekState = pendingSeek.current;
    return () => {
      if (seekState.frame) {
        cancelAnimationFrame(seekState.frame);
        seekState.frame = 0;
      }
      seekState.dirty = false;
      stopPress.current?.();
    };
  }, []);
  const flushSeek = () => {
    const seekState = pendingSeek.current;
    seekState.frame = 0;
    if (!seekState.dirty) return;
    seekState.dirty = false;
    seek(seekState.y, seekState.grab);
  };
  const release = () => {
    const seekState = pendingSeek.current;
    if (seekState.frame) {
      cancelAnimationFrame(seekState.frame);
      seekState.frame = 0;
    }
    if (seekState.dirty) flushSeek();
    stopPress.current = undefined;
    press.current = undefined;
    setDragging(false);
  };

  return (
    <div className="acpmux-chat-minimap">
      <div
        ref={control}
        className="acpmux-chat-minimap__track"
        role="scrollbar"
        tabIndex={0}
        aria-label={t("chatMinimap.label")}
        aria-orientation="vertical"
        aria-valuemin={0}
        aria-valuemax={100}
        // The share scrolled, as the view box shows it: written on focus and while focused (placeView).
        aria-valuenow={0}
        aria-controls={controls}
        onFocus={() => placeView()}
        data-dragging={dragging || undefined}
        style={{
          top: MINIMAP_TOP,
          right: MINIMAP_EDGE,
          width,
          height: track,
        }}
        onPointerDown={(event) => {
          if (event.button !== 0) return;
          const node = scroller.current;
          const scale = drawn.current.scale;
          if (!node || scale <= 0) return;
          const seekState = pendingSeek.current;
          if (seekState.frame) {
            cancelAnimationFrame(seekState.frame);
            seekState.frame = 0;
          }
          seekState.dirty = false;
          const trackTop = event.currentTarget.getBoundingClientRect().top;
          const y = event.clientY - trackTop;
          const at = drawn.current.box;
          // On the box as drawn: drag it from where it was grabbed. Off it: jump there, then drag.
          const inside = y >= at.top && y <= at.top + at.height;
          const grab = inside ? (y - at.top) / scale : live.current.viewportHeight / 2;
          if (!inside) seek(y);
          press.current = { pointer: event.pointerId, grab, trackTop };
          setDragging(true);
          // The drag ends on its release, also one the page never hears (over another window, or
          // after the window lost focus mid-drag).
          stopPress.current?.();
          stopPress.current = watchPress(event.currentTarget.ownerDocument, {
            pointerId: event.pointerId,
            end: release,
          });
          capturePointer(event.currentTarget, event.pointerId);
          event.preventDefault();
        }}
        onPointerMove={(event) => {
          const state = press.current;
          if (!state || state.pointer !== event.pointerId) return;
          const seekState = pendingSeek.current;
          seekState.y = event.clientY - state.trackTop;
          seekState.grab = state.grab;
          seekState.dirty = true;
          if (typeof requestAnimationFrame !== "function") {
            flushSeek();
            return;
          }
          if (!seekState.frame) seekState.frame = requestAnimationFrame(flushSeek);
        }}
        onKeyDown={(event) => {
          if (
            event.defaultPrevented ||
            event.nativeEvent.isComposing ||
            event.keyCode === 229 ||
            event.metaKey ||
            event.ctrlKey ||
            event.altKey ||
            event.shiftKey
          )
            return;
          const node = scroller.current;
          if (!node) return;
          const page = Math.max(KEY_STEP, live.current.viewportHeight - PAGE_OVERLAP);
          const by: Record<string, number> = {
            ArrowUp: -KEY_STEP,
            ArrowDown: KEY_STEP,
            PageUp: -page,
            PageDown: page,
          };
          const delta =
            event.key === "Home" ? -node.scrollTop : event.key === "End" ? node.scrollHeight : by[event.key];
          if (delta === undefined) return;
          event.preventDefault();
          stopScroll(node);
          // Absolute navigation owns a new end point; relative keys keep the row-coordinate origin.
          if (event.key === "Home" || event.key === "End") clearScrollOrigin(node);
          writeScrollTop(node, Math.max(0, node.scrollTop + delta), "keys");
        }}
      >
        <canvas ref={canvas} className="acpmux-chat-minimap__canvas" style={{ width, height: track }} aria-hidden />
        {hold && (
          <div
            className="acpmux-chat-minimap__placeholder"
            data-look={look}
            style={{ top: hold.top, height: hold.height }}
            aria-hidden
          />
        )}
        <div ref={view} className="acpmux-chat-minimap__view" aria-hidden />
      </div>
    </div>
  );
});

function ensureScrollerId(node: HTMLElement, ownId: string): { id: string; cleanup: () => void } {
  const given = !node.id;
  if (given) node.id = ownId;
  return {
    id: node.id,
    cleanup: () => {
      if (given && node.id === ownId) node.removeAttribute("id");
    },
  };
}

function bindChangedCallback(slot: React.RefObject<(() => void) | undefined>, cb: () => void): () => void {
  slot.current = cb;
  return () => {
    slot.current = undefined;
  };
}

function capturePointer(node: Element, pointerId: number): void {
  try {
    node.setPointerCapture?.(pointerId);
  } catch {}
}
