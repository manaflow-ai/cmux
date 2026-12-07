// The full-height thread minimap (the `thread-minimap-layout` experiment's `full` arm): the rail
// spans the transcript's viewport and maps the whole scroll height onto it. Each prompt is a longer,
// brighter tick and a tab stop; each reply a shorter, dimmer one set in a little; a bar shows what
// is on screen and follows the scroll on its own frame without a render. Hovering grows the marks
// near the pointer and, at once (CARD_DELAY), previews the nearest message beside it. A click on a
// mark jumps to it (a prompt as the compact rail's click does); a click on the track jumps there;
// dragging anywhere scrubs the transcript. Geometry is the transcript's layout (mapGeometry.ts).
import React, { memo, useEffect, useId, useLayoutEffect, useMemo, useRef, useState } from "react";
import { layoutGeometry, type AcpmuxRow, type TranscriptLayout } from "../model";
import { useT } from "../i18n";
import { layoutScrollTop, physicalScrollTop } from "../conversation/scrollCoordinates";
import { MinimapTick } from "../../../ui/MinimapTick";
import { useHoverIntent } from "../../../ui/hoverIntent";
import { useEscapeCloses } from "../../../ui/escapeDismiss";
import { animateScroll, reducedMotion, stopScroll } from "./scrollMotion";
import { PreviewCard } from "./PreviewCard";
import { hideOnReaderWheel, ReaderQuiet } from "./readerWheel";
import { focusCameFromKey } from "../../../ui/focusModality";
import { RAIL_ACCESSIBILITY_ID, railEdge, useRailSide } from "./railSide";
import { ContextMenu } from "../../../ui/ContextMenu";
import { watchPress } from "../../../ui/pressRelease";
import type { usePromptMarks } from "./promptMarks";
import type { TranscriptMover } from "./transcriptMover";
import {
  CARD_DELAY,
  JUMP_CURVE,
  LANDING_OFFSET,
  replyPreview,
  ROW_WIDTH,
  THREAD_PADDING_TOP,
  TICK_BOX,
  type MinimapTurn,
  replyMore,
  type RowsChange,
} from "./model";
import { writeScrollTop } from "../conversation/scrollController";
import { useCountedRender } from "../perfRender";
import { focusRoute } from "../../../ui/focusRoute";
import {
  MAP_MARGIN,
  MAP_MIN_PROMPTS,
  mapMarks,
  mapProgress,
  mapThumb,
  markAt,
  marksIn,
  scrollTopAt,
  type MapMark,
  mapY,
  MAP_HIT,
  mapRows,
  type MapRows,
  promptAt,
} from "./mapGeometry";

/// A pointer that moves this far after pressing scrubs instead of clicking.
const SCRUB_SLOP = 3;
/// How far the full-height map may lie over the transcript text, as the compact rail could on base.
const MAP_MAX_OVERLAP = 8;
/// The drawn lengths, at rest and fully grown: a prompt's tick, and a reply's.
const USER_LENGTH = [11, TICK_BOX] as const;
const AGENT_LENGTH = [5, 15] as const;

type PromptMarks = ReturnType<typeof usePromptMarks>;
/// `target` is the pressed mark, which a press on a prompt its band does not draw names.
type Press = { pointer: number; y: number; moved: boolean; mark?: string; target?: MapMark };

const within = (element: Element | null, to: EventTarget | null) =>
  !!element && !!to && "nodeType" in to && element.contains(to as Node);

export function ScrollMap({
  rows,
  turns,
  layout,
  scroller,
  viewportHeight,
  scrolls,
  placement,
  marks: bookmarks,
  jump,
  mover,
  change,
}: {
  rows: readonly AcpmuxRow[];
  turns: readonly MinimapTurn[];
  layout: TranscriptLayout;
  scroller: React.RefObject<HTMLElement | null>;
  viewportHeight: number;
  scrolls: boolean;
  /// The compact rail's pane-edge placement (useRailPlacement), measured against the actual text.
  placement: { left: number; width: number; overlapsText: boolean; gutter: number; reserve: number };
  marks: PromptMarks;
  /// The compact rail's jump to a prompt (ThreadMinimap), so a click lands and flashes the same.
  jump: (turn: number, how: "click" | "scrub") => number | undefined;
  /// The transcript's own mover (ThreadMinimap `mover`): a click on a reply's mark asks it.
  mover?: TranscriptMover;
  /// Where `rows` first differs from the last snapshot (VirtualTranscript), so the marks' rows index
  /// reads only the rows from there (mapGeometry.ts mapRows).
  change?: RowsChange;
}) {
  const t = useT();
  const height = Math.max(0, Math.floor(viewportHeight - 2 * MAP_MARGIN));
  /// The rows that draw a mark, as of the last commit: the next snapshot extends it.
  const lastIndex = useRef<MapRows | undefined>(undefined);
  const index = useMemo(() => mapRows(rows, lastIndex.current, change), [rows, change]);
  useLayoutEffect(() => {
    lastIndex.current = index;
  }, [index]);
  const keyOfRow = (row: number) => rows[row]?.id ?? `#${row}`;
  const keyOf = (mark: MapMark | undefined) => (mark ? keyOfRow(mark.row) : undefined);
  /// The pointer's place on the rail (for the fisheye), and the row id of the mark it is on.
  const [pointerY, setPointerY] = useState<number | undefined>(undefined);
  const [hovered, setHovered] = useState<string | undefined>(undefined);
  const [focused, setFocused] = useState<string | undefined>(undefined);
  const [cardMark, setCardMark] = useState<string | undefined>(undefined);
  /// The prompt the arrows (or Home, End) moved to while its band drew another's: it draws so it
  /// can take focus, and then its focus keeps it drawn.
  const [reveal, setReveal] = useState<string | undefined>(undefined);
  const [cardFocus, setCardFocus] = useState(false);
  const [scrubbing, setScrubbing] = useState(false);
  const [reduce, setReduce] = useState(false);
  const preview = useHoverIntent<"map">({ delay: CARD_DELAY });
  /// The row each id the state names was last at (-1: not in the rows): a mark a band merges away
  /// while it is focused or previewed still draws, so focus and the card's aria stay on it. Only an
  /// id whose row moved (earlier turns arrived, a change that reads the rows from the first anyway)
  /// is looked for, once.
  const rowOfKey = useRef(new Map<string, number>());
  const rowOf = (key: string | undefined) => {
    if (key === undefined) return undefined;
    const was = rowOfKey.current.get(key);
    const row =
      was !== undefined && (was < 0 || keyOfRow(was) === key) ? was : rows.findIndex((each) => each.id === key);
    return row < 0 ? undefined : row;
  };
  const [keptFocus, cardRowAt, keptReveal, keptHover] = [focused, cardMark, reveal, hovered].map(rowOf);
  rowOfKey.current = new Map();
  for (const [key, row] of [
    [focused, keptFocus],
    [cardMark, cardRowAt],
    [reveal, keptReveal],
    [hovered, keptHover],
  ] as const)
    if (key !== undefined) rowOfKey.current.set(key, row ?? -1);
  // The previewed mark draws while its card shows; the pointed-at prompt draws, lit, while pointed at.
  const keptCard = preview.shown !== null ? cardRowAt : undefined;
  const marks = useMemo(
    () => mapMarks(rows, turns, layout, height, index, [keptFocus, keptCard, keptReveal, keptHover]),
    [rows, turns, layout, height, index, keptFocus, keptCard, keptReveal, keptHover],
  );
  /// Each mark's place in `marks`, by its row's id. The state names row ids, not places: which
  /// marks a band draws moves as a reply streams, and older turns arriving renumber every row.
  const byKey = useMemo(
    () => new Map(marks.map((mark, at) => [rows[mark.row]?.id ?? `#${mark.row}`, at])),
    [marks, rows],
  );
  /// `key`, its mark's row noted for the state that names it.
  const note = (key: string | undefined) => {
    const at = key === undefined ? undefined : marks[byKey.get(key) ?? -1];
    if (key !== undefined && at) rowOfKey.current.set(key, at.row);
    return key;
  };
  const intend = preview.hover;
  const dismiss = preview.dismiss;
  const rail = useRef<HTMLElement>(null);
  const thumb = useRef<HTMLDivElement>(null);
  const card = useRef<HTMLDivElement>(null);
  const cardId = useId();
  const press = useRef<Press | undefined>(undefined);
  /// Stops following the press (watchPress); the map gone mid-press leaves no listener behind.
  const stopPress = useRef<() => void>(undefined);
  useEffect(() => () => stopPress.current?.(), []);
  // The full-height map keeps its 36 px box and has no reveal strip, so it shows only where that box
  // overlaps the text by at most MAP_MAX_OVERLAP: past that its click and drag handlers would take
  // text selection and links (the compact rail compresses and reveals itself instead).
  // Its edge (railSide.ts), mirrored as the compact rail is.
  const { side, menu } = useRailSide();
  const shown =
    turns.length >= MAP_MIN_PROMPTS &&
    scrolls &&
    height > 4 * MAP_MARGIN &&
    !placement.overlapsText &&
    placement.width >= ROW_WIDTH - MAP_MAX_OVERLAP;

  /// The marks the view bar covers (first and last place in `marks`), for their "current" tone.
  /// The bar moves by style on each scroll frame; this renders only when the covered marks change.
  const [inView, setInView] = useState<{ first: number; last: number } | undefined>(undefined);
  const live = useRef({ height, total: layout.totalHeight, viewportHeight, marks });
  live.current = { height, total: layout.totalHeight, viewportHeight, marks };
  // The bar follows the scroll on the scroll's own frame, by style alone.
  const [placeThumb] = useState(() => () => {
    const node = scroller.current;
    const bar = thumb.current;
    if (!node || !bar) return;
    const { height: rail, total, viewportHeight: view, marks: all } = live.current;
    const at = mapThumb(layoutScrollTop(node), view, total, rail);
    bar.style.transform = `translateY(${at.top}px)`;
    bar.style.height = `${at.height}px`;
    const covered = marksIn(all, at.top, at.top + at.height);
    setInView((was) => (was?.first === covered?.first && was?.last === covered?.last ? was : covered));
  });
  useLayoutEffect(placeThumb);
  useEffect(() => {
    const node = scroller.current;
    if (!node) return;
    node.addEventListener("scroll", placeThumb, { passive: true });
    return () => node.removeEventListener("scroll", placeThumb);
  }, [scroller, placeThumb]);

  const markOf = (key: string | undefined) => (key === undefined ? undefined : marks[byKey.get(key) ?? -1]);
  const cardAt = markOf(cardMark);
  const showCard = preview.shown !== null && cardAt !== undefined;
  // The reader wheeling the transcript puts the card away, and only a real move on the map brings it
  // back (readerWheel.ts; Leo: "bro the text getting overly hidden bug is here again"). Keyboard
  // focus keeps its card.
  const cardShown = useRef(false);
  cardShown.current = showCard;
  const [readerQuiet] = useState(() => new ReaderQuiet());
  useEffect(() => {
    const node = scroller.current;
    if (!node) return;
    return hideOnReaderWheel(node, (at) => {
      if (press.current?.moved || !cardShown.current) return;
      const active = node.ownerDocument.activeElement;
      if (
        active instanceof HTMLElement &&
        (rail.current?.contains(active) || card.current?.contains(active)) &&
        focusCameFromKey(active)
      )
        return;
      readerQuiet.hold(at);
      setHovered(undefined);
      dismiss();
    });
  }, [scroller, readerQuiet, dismiss]);
  if (!showCard && cardFocus) setCardFocus(false);
  useEscapeCloses(showCard && cardFocus, dismiss);
  const cardRow = cardAt ? rows[cardAt.row] : undefined;
  const agentReply = useMemo(
    () => (cardAt?.kind === "agent" && cardRow?.text ? replyPreview(cardRow.text) : []),
    [cardAt?.kind, cardRow],
  );

  // What the marks' handlers do: one stable object for the memoized marks, reading this render.
  const handlers = useRef<MarkActions | undefined>(undefined);
  const [actions] = useState<MarkActions>(() => ({
    focus: (row) => handlers.current?.focus(row),
    blur: (row) => handlers.current?.blur(row),
    key: (event, turn) => handlers.current?.key(event, turn),
    activate: (row) => handlers.current?.activate(row),
  }));

  // A prompt drawn for the arrows takes focus once it is in the DOM.
  useLayoutEffect(() => {
    if (reveal === undefined) return;
    const turn = marks[byKey.get(reveal) ?? -1]?.turn;
    if (turn !== undefined)
      focusRoute(
        rail.current?.querySelector<HTMLButtonElement>(`[data-tick="${turn}"]`),
        "person",
        "the arrows reached a prompt its band did not draw: that prompt, once drawn",
      );
    setReveal(undefined);
  }, [reveal, marks, byKey]);

  if (!shown) return null;

  const railY = (clientY: number) => clientY - (rail.current?.getBoundingClientRect().top ?? 0);
  /// Scrolls to `key`'s message: a prompt as the compact rail's click, a reply to its top.
  const activate = (key: string, pressed?: MapMark) => {
    const mark = markOf(key) ?? pressed;
    const node = scroller.current;
    if (!mark || !node) return;
    if (mark.kind === "user" && mark.turn >= 0) {
      jump(mark.turn, "click");
      return;
    }
    // The list's own mover puts the reply's row at the landing itself, at once.
    const reply = rows[mark.row];
    if (mover && reply) {
      mover.toRow(reply.id, LANDING_OFFSET);
      return;
    }
    const target = () =>
      physicalScrollTop(
        node,
        Math.min(
          Math.max(0, THREAD_PADDING_TOP + rowTop(layoutGeometry(layout), mark.row) - LANDING_OFFSET),
          Math.max(0, layout.totalHeight - node.clientHeight),
        ),
      );
    // A click lands at once, as the compact rail's does (ThreadMinimap.tsx `jump`). An explicit
    // request: it runs inside the hold that follows the reader's last input (userScroll.ts).
    animateScroll(node, target, 0, JUMP_CURVE, undefined, undefined, { explicit: true });
  };
  /// Centers the view on rail point `y`, at once: a click on the track as a scrub does.
  const seek = (y: number) => {
    const node = scroller.current;
    if (!node) return;
    stopScroll(node);
    writeScrollTop(
      node,
      physicalScrollTop(node, scrollTopAt(y, height, layout.totalHeight, node.clientHeight)),
      "minimap",
    );
  };
  /// The mark rail point `y` is on: the nearest mark within MAP_HIT, and on a prompt's mark the
  /// prompt nearest the point among those its band draws for (promptAt), so a pointer lands where
  /// it did when each prompt drew its own mark. A prompt wins a tie with a reply.
  const pointed = (y: number): MapMark | undefined => {
    const drawn = marks[markAt(marks, y) ?? -1];
    const prompt = promptAt(index, turns, layout, height, y);
    if (
      prompt &&
      prompt.distance <= MAP_HIT &&
      (!drawn || drawn.kind === "user" || prompt.distance <= Math.abs(drawn.y - y))
    )
      return { kind: "user", row: prompt.row, turn: prompt.turn, y: prompt.y };
    return drawn;
  };
  const point = (y: number) => {
    const target = pointed(y);
    const at = keyOf(target);
    setPointerY(Math.round(y));
    setHovered(at);
    // A scrub moves the transcript, not the card: it opens again once the drag ends.
    if (at === undefined || press.current?.moved) return;
    rowOfKey.current.set(at, target!.row);
    setCardMark(at);
    intend("map");
  };
  /// Ends the press `state` on the rail `node`. Only a pointerup on the rail (`release`) that never
  /// moved picks its mark or seeks; a release off the rail, a cancel, or one the page never heard
  /// (watchPress) only ends it.
  const endPress = (state: Press, node: HTMLElement, release?: { clientY: number }) => {
    stopPress.current = undefined;
    if (press.current !== state) return;
    press.current = undefined;
    if (state.moved) {
      setScrubbing(false);
      if (node.hasPointerCapture?.(state.pointer)) node.releasePointerCapture(state.pointer);
      return;
    }
    if (!release) return;
    if (state.mark !== undefined) activate(state.mark, state.target);
    else seek(railY(release.clientY));
  };
  // The previewed message stays lit while the pointer is on its card.
  const active = hovered ?? focused ?? (showCard ? cardMark : undefined);
  const focusTick = (turn: number) => {
    const to = Math.max(0, Math.min(turns.length - 1, turn));
    const node = rail.current?.querySelector<HTMLButtonElement>(`[data-tick="${to}"]`);
    if (node) return void focusRoute(node, "person", "the arrows, Home or End: the prompt they reach");
    // Its band draws another prompt: draw it, then focus it (the effect above).
    const row = turns[to]?.index;
    if (row === undefined || row < 0) return;
    rowOfKey.current.set(keyOfRow(row), row);
    setReveal(keyOfRow(row));
  };
  handlers.current = {
    focus(key) {
      if (press.current) return;
      setReduce(reducedMotion());
      setFocused(note(key));
      setCardMark(key);
      intend("map", 0);
    },
    blur(key) {
      setFocused((current) => (current === key ? undefined : current));
    },
    key(event, turn) {
      if (event.key === "Escape") dismiss();
      const to =
        event.key === "ArrowUp"
          ? turn - 1
          : event.key === "ArrowDown"
            ? turn + 1
            : event.key === "Home"
              ? 0
              : event.key === "End"
                ? turns.length - 1
                : undefined;
      if (to !== undefined) focusTick(to);
    },
    activate,
  };
  const cardTurn = cardAt?.kind === "user" ? turns[cardAt.turn] : undefined;
  const cardMarked = cardTurn ? bookmarks.has(cardTurn) : false;
  return (
    <div
      className="acpmux-minimap"
      // The scroller's mask reads the side from here, its own child (conversation.css): a `:has()`
      // that looked deeper would be checked again for every node a streamed chunk inserts.
      data-side={side}
      style={{ "--acpmux-rail-left": `${placement.left}px` } as React.CSSProperties}
    >
      <ContextMenu items={menu}>
        <nav
          ref={rail}
          className="acpmux-minimap__rail acpmux-scrollmap"
          id={RAIL_ACCESSIBILITY_ID}
          aria-label={t("minimap.label")}
          data-side={side}
          style={{ ...railEdge(side, placement.reserve + placement.left), top: MAP_MARGIN, width: ROW_WIDTH, height }}
          data-hovering={pointerY !== undefined || undefined}
          data-scrubbing={scrubbing || undefined}
          data-reduce={reduce || undefined}
          onPointerEnter={() => setReduce(reducedMotion())}
          onPointerMove={(event) => {
            if (!press.current && !readerQuiet.moved(event.clientX, event.clientY)) return;
            const y = railY(event.clientY);
            const state = press.current;
            if (state && !state.moved && Math.abs(event.clientY - state.y) >= SCRUB_SLOP) {
              state.moved = true;
              setScrubbing(true);
              dismiss();
              try {
                event.currentTarget.setPointerCapture?.(state.pointer);
              } catch {}
            }
            if (state?.moved) seek(y);
            point(y);
          }}
          onPointerLeave={(event) => {
            if (press.current?.moved) return;
            readerQuiet.clear();
            setPointerY(undefined);
            setHovered(undefined);
            if (!within(card.current, event.relatedTarget)) intend(null);
          }}
          onPointerDown={(event) => {
            if (event.button !== 0 || event.pointerType === "touch") return;
            const y = railY(event.clientY);
            const target = pointed(y);
            const state: Press = {
              pointer: event.pointerId,
              y: event.clientY,
              moved: false,
              mark: keyOf(target),
              target,
            };
            press.current = state;
            // The press ends wherever it is released, also off the rail or where the page never
            // hears it (over another window, or after the window lost focus): a later hover cannot scrub.
            const node = event.currentTarget;
            stopPress.current?.();
            stopPress.current = watchPress(node.ownerDocument, {
              pointerId: event.pointerId,
              end: (how, last) =>
                endPress(state, node, how === "up" && last && node.contains(last.target as Node) ? last : undefined),
            });
          }}
          onBlur={(event) => {
            const next = event.relatedTarget as Node | null;
            if (event.currentTarget.contains(next) || card.current?.contains(next)) return;
            if (hovered === undefined) intend(null);
          }}
        >
          <div ref={thumb} className="acpmux-scrollmap__view" aria-hidden />
          {/* The prompts drawn, each naming its place among all of them (Mark), as the compact rail's
              rows do: a band draws one prompt for several, and the arrows reach each. */}
          <ol className="acpmux-scrollmap__marks">
            {marks.map((mark, index) => {
              const turn = mark.kind === "user" ? turns[mark.turn] : undefined;
              const key = keyOf(mark)!;
              return (
                <Mark
                  key={key}
                  id={key}
                  mark={mark}
                  progress={pointerY !== undefined ? mapProgress(mark.y - pointerY) : key === focused ? 1 : 0}
                  active={key === active}
                  current={inView !== undefined && index >= inView.first && index <= inView.last}
                  bookmarked={!!turn && bookmarks.has(turn)}
                  describedBy={showCard && cardMark === key ? cardId : undefined}
                  prompt={turn?.prompt}
                  count={turns.length}
                  actions={actions}
                />
              );
            })}
          </ol>
        </nav>
      </ContextMenu>
      {showCard && cardAt && (
        <PreviewCard
          ref={card}
          id={cardId}
          side={side}
          x={placement.reserve + placement.left + ROW_WIDTH}
          railLeft={placement.left}
          center={MAP_MARGIN + cardAt.y}
          viewportHeight={viewportHeight}
          // Out of the scroller: its edge mask would keep the card's blur from the rows (PreviewCard.tsx).
          scroller={scroller.current}
          prompt={cardTurn?.prompt}
          reply={cardTurn ? cardTurn.reply : agentReply}
          more={cardTurn ? () => replyMore(cardTurn) : undefined}
          metadata={cardTurn?.metadata}
          bookmark={
            cardTurn && bookmarks.can(cardTurn)
              ? { marked: cardMarked, toggle: () => bookmarks.toggle(cardTurn) }
              : undefined
          }
          onPointerLeave={(event) => {
            if (!within(rail.current, event.relatedTarget)) intend(null);
          }}
          onFocus={() => setCardFocus(true)}
          onBlur={(event) => {
            const next = event.relatedTarget;
            if (within(event.currentTarget, next)) return;
            setCardFocus(false);
            if (within(rail.current, next)) return;
            if (hovered === undefined) intend(null);
          }}
        />
      )}
    </div>
  );
}

/// One message's mark: a prompt's is a button (a tab stop, Return or Space jumps); a reply's is
/// drawn only, reached by pointer.
type MarkActions = {
  focus(key: string): void;
  blur(key: string): void;
  key(event: React.KeyboardEvent<HTMLButtonElement>, turn: number): void;
  activate(key: string): void;
};

type MarkProps = {
  /// The mark's row id, which the rail's state names.
  id: string;
  mark: MapMark;
  progress: number;
  active: boolean;
  /// Under the view bar: on screen.
  current: boolean;
  bookmarked: boolean;
  describedBy?: string;
  /// A prompt's mark: its prompt, for the label.
  prompt?: string;
  count: number;
  actions: MarkActions;
};

const Mark = memo(function Mark({
  id,
  mark,
  progress,
  active,
  current,
  bookmarked,
  describedBy,
  prompt,
  count,
  actions,
}: MarkProps) {
  useCountedRender("ScrollMap.Mark");
  const t = useT();
  const [rest, grown] = mark.kind === "user" ? USER_LENGTH : AGENT_LENGTH;
  const length = rest + (grown - rest) * progress;
  const style = { transform: `translateY(${mark.y - 5}px)` };
  const tone = active ? "active" : current ? "current" : "rest";
  const label =
    prompt === undefined
      ? ""
      : t(bookmarked ? "minimap.tickBookmarked" : "minimap.tick", { index: mark.turn + 1, count, prompt });
  const bar = <span className="acpmux-minimap__bar" style={{ transform: `scaleX(${length / TICK_BOX})` }} />;
  if (mark.kind === "agent")
    return (
      // Drawn only: an item of the list a reader does not hear.
      <li className="acpmux-scrollmap__entry" aria-hidden>
        <span className="acpmux-minimap__tick acpmux-scrollmap__mark" data-kind="agent" data-tone={tone} style={style}>
          {bar}
        </span>
      </li>
    );
  // A list item that names its place among every prompt, drawn or not; it draws no box (the mark is
  // placed on the rail itself).
  return (
    <li className="acpmux-scrollmap__entry" aria-posinset={mark.turn + 1} aria-setsize={count}>
      <MinimapTick
        type="button"
        index={mark.turn}
        last={count - 1}
        active
        data-tick={mark.turn}
        data-kind="user"
        className="acpmux-minimap__tick acpmux-scrollmap__mark"
        data-tone={tone}
        data-bookmarked={bookmarked || undefined}
        aria-label={label}
        aria-describedby={describedBy}
        style={style}
        onFocus={() => actions.focus(id)}
        onBlur={() => actions.blur(id)}
        // The rail's pointer handlers take presses; a click with no pointer (Return, Space) jumps here.
        onClick={(event) => {
          if (event.detail === 0) actions.activate(id);
        }}
        keyboard={(event) => actions.key(event, mark.turn)}
      >
        {bar}
        <span className="acpmux-minimap__dot" style={{ transform: `translateX(${length}px)` }} />
      </MinimapTick>
    </li>
  );
}, markPropsEqual);

/// A mark renders only when what it draws changes: the map builds its marks again on every layout,
/// and a mark the same as before (same row, turn and px) is the same mark.
function markPropsEqual(a: MarkProps, b: MarkProps): boolean {
  for (const key in b) {
    if (key === "mark") continue;
    if (a[key as keyof MarkProps] !== b[key as keyof MarkProps]) return false;
  }
  const was = a.mark;
  const mark = b.mark;
  return (
    Object.keys(a).length === Object.keys(b).length &&
    was.kind === mark.kind &&
    was.row === mark.row &&
    was.turn === mark.turn &&
    was.y === mark.y
  );
}

/// A row's layout top, 0 past the placed rows (as an unplaced row's `tops[index] ?? 0`).
const rowTop = (geometry: ReturnType<typeof layoutGeometry>, index: number) =>
  index >= 0 && index < geometry.count ? geometry.topAt(index) : 0;
