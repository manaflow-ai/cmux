// A menu row's list opening to the side, like a macOS submenu (Leo, 2026-12-10: "i think it should just open up to
// the side of this? and it shuoldn't stretch the base menu after opening"): Other devices beside the Where list,
// Agent machines beside Other devices. The list it opens from never changes size or place; this file holds what
// the picker needs to keep it that way: when a pointer on its way to the side list may cross other rows, and the
// row order an open list keeps while machine statuses land ("there's a few weird layout shifts taht jitter it").
import { useCallback, type RefObject, useEffect, useRef, useState } from "react";
import { focusRoute } from "../../ui/focusRoute";

/// How long the pointer may rest on another row of the list a side list opened from before it closes.
export const SUBMENU_LEAVE_MS = 250;
/// While the pointer still heads into the side list, its close waits this much longer each time, up to
/// SUBMENU_AIM_MAX_MS in all (a slow slanted path still gets there; a pointer parked on a row does not keep it).
export const SUBMENU_AIM_RECHECK_MS = 80; // motion-allow: pointer-aim timing, not an animation
export const SUBMENU_AIM_MAX_MS = 900;
/// A pointer move older than this is no aim: the pointer stopped.
export const SUBMENU_AIM_STALE_MS = 120; // motion-allow: pointer-aim timing, not an animation

export type Point = { readonly x: number; readonly y: number };
export type Box = { readonly left: number; readonly top: number; readonly right: number; readonly bottom: number };

/// Whether a pointer that moved from `from` to `to` is heading into `box` (the side list): `to` lies inside the
/// triangle from `from` to the near edge's two corners, and it moved toward that edge. The near edge is the one
/// facing `from`, so a list opening to the left (right-to-left text) works the same.
export function aimsAt(from: Point, to: Point, box: Box): boolean {
  if (from.x === to.x && from.y === to.y) return false;
  const edge = from.x <= box.left ? box.left : from.x >= box.right ? box.right : undefined;
  // Already over the side list's column: any move counts as on the way in.
  if (edge === undefined) return to.y >= box.top && to.y <= box.bottom;
  if (Math.abs(edge - to.x) >= Math.abs(edge - from.x)) return false;
  return inTriangle(to, from, { x: edge, y: box.top }, { x: edge, y: box.bottom });
}

function inTriangle(p: Point, a: Point, b: Point, c: Point): boolean {
  const side = (u: Point, v: Point, w: Point) => (u.x - w.x) * (v.y - w.y) - (v.x - w.x) * (u.y - w.y);
  const d1 = side(p, a, b);
  const d2 = side(p, b, c);
  const d3 = side(p, c, a);
  const negative = d1 < 0 || d2 < 0 || d3 < 0;
  const positive = d1 > 0 || d2 > 0 || d3 > 0;
  return !(negative && positive);
}

/// The rows an open list shows after an update: rows it already showed keep their order, so a machine whose
/// status changed (ready first, readyFirst) never jumps; a new row goes after the row it follows in `next`
/// (first when none does); a row `next` dropped goes. Returns `previous` itself when nothing changed.
export function keepOrder(previous: readonly string[], next: readonly string[]): readonly string[] {
  const present = new Set(next);
  const out = previous.filter((value) => present.has(value));
  const placed = new Set(out);
  next.forEach((value, index) => {
    if (placed.has(value)) return;
    let at = 0;
    for (let before = index - 1; before >= 0; before--) {
      const found = out.indexOf(next[before]!);
      if (found >= 0) {
        at = found + 1;
        break;
      }
    }
    out.splice(at, 0, value);
    placed.add(value);
  });
  return out.length === previous.length && out.every((value, index) => value === previous[index]) ? previous : out;
}

/// `rows` in the order this list first showed them while `active` and `key` (its search) hold (keepOrder);
/// a new search, or the list closing, takes `rows` as they are.
export function useStableOrder(rows: readonly string[], active: boolean, key: string): readonly string[] {
  // React's state derived in render (no ref read while rendering): it settles in one extra pass, since keepOrder
  // returns the kept rows themselves when nothing changed.
  const [kept, setKept] = useState<{ key: string; rows: readonly string[] } | undefined>(undefined);
  const result = active && kept !== undefined && kept.key === key ? keepOrder(kept.rows, rows) : rows;
  if (active ? kept?.rows !== result || kept.key !== key : kept !== undefined)
    setKept(active ? { key, rows: result } : undefined);
  return result;
}

/// Where the pointer was, its last move: read when a side list's close timer fires (aimsAt).
export type PointerTrail = { from: Point; to: Point; at: number };

/// Whether a side list's close, due now, waits longer: the pointer's last move was recent and headed into the list,
/// and the close has not already waited SUBMENU_AIM_MAX_MS since the pointer first rested on another row.
export function keepsWaiting(now: number, started: number, moved: PointerTrail | undefined, box: Box | undefined) {
  return (
    moved !== undefined &&
    box !== undefined &&
    now - started < SUBMENU_AIM_MAX_MS &&
    now - moved.at < SUBMENU_AIM_STALE_MS &&
    aimsAt(moved.from, moved.to, box)
  );
}

/// Follows the pointer while `active` (a side list is open), for aimsAt.
export function usePointerTrail(active: boolean): RefObject<PointerTrail | undefined> {
  const trail = useRef<PointerTrail | undefined>(undefined);
  useEffect(() => {
    if (!active) return;
    const onMove = (event: PointerEvent) => {
      const to = { x: event.clientX, y: event.clientY };
      trail.current = { from: trail.current?.to ?? to, to, at: performance.now() };
    };
    // ui-allow: a submenu's close waits while the pointer heads into it, as a macOS menu's does.
    window.addEventListener("pointermove", onMove, { capture: true, passive: true });
    return () => {
      window.removeEventListener("pointermove", onMove, true);
      trail.current = undefined;
    };
  }, [active]);
  return trail;
}

/// One side list's state: open (with whether its search took the keys), its search, the row it opens from, its
/// field and body, and its close timer.
export function useSubmenu(reason: string) {
  const [state, setState] = useState<{ focus: boolean } | undefined>(undefined);
  // The latest state, for handlers that may run before a render (a close timer, Escape).
  const live = useRef(state);
  const [query, setQuery] = useState("");
  const [rowEl, setRowEl] = useState<HTMLElement | null>(null);
  const setRow = useCallback((el: HTMLElement | null) => {
    setRowEl((prev) => (prev === el ? prev : el));
  }, []);
  const input = useRef<HTMLInputElement>(null);
  const body = useRef<HTMLDivElement>(null);
  const leave = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const set = (next: { focus: boolean } | undefined) => {
    live.current = next;
    setState(next);
  };
  const keep = () => {
    if (leave.current !== undefined) clearTimeout(leave.current);
    leave.current = undefined;
  };
  const open = (focus: boolean) => {
    keep();
    if (!live.current) setQuery("");
    set({ focus: focus || live.current?.focus === true });
    if (focus) requestAnimationFrame(() => focusRoute(input.current, "person", reason));
  };
  const close = () => {
    keep();
    if (!live.current) return;
    set(undefined);
    setQuery("");
  };
  /// The pointer rests on another row of the parent list: `onLeave` runs after SUBMENU_LEAVE_MS, later while the
  /// pointer still heads into this list (aimsAt), never once it reaches it (`keep`).
  const leaveSoon = (trail: RefObject<PointerTrail | undefined>, onLeave: () => void) => {
    if (leave.current !== undefined || !live.current) return;
    const started = performance.now();
    const check = () => {
      if (keepsWaiting(performance.now(), started, trail.current, body.current?.getBoundingClientRect())) {
        leave.current = setTimeout(check, SUBMENU_AIM_RECHECK_MS);
        return;
      }
      leave.current = undefined;
      onLeave();
    };
    leave.current = setTimeout(check, SUBMENU_LEAVE_MS);
  };
  useEffect(() => keep, []);
  return { state, live, query, setQuery, rowEl, setRow, input, body, open, close, keep, leaveSoon };
}
