import { useCallback, useInsertionEffect, useRef } from "react";
import { getMediaQuery, REDUCED_MOTION_QUERY } from "../../../ui/mediaQuery";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { entranceAllowed } from "../../shared/pageReveal";
import { cssTimeMs, FOLD_DROP_MS, foldMotion } from "../conversation/fold";

/// The card's class while it enters, and its kept copy's while it leaves (subagents.css).
export const TRAY_ENTER_ATTR = "data-tray-enter";
export const TRAY_GHOST = "acpmux-running-tray--ghost";
/// The card's laid-out height as it starts to enter: its entrance grows from 0 to it (subagents.css
/// `acpmux-tray-settle-in`), so the rows over the stack follow it frame by frame.
export const TRAY_ENTER_HEIGHT = "--acpmux-tray-enter-height";
/// The card's laid-out height as it starts to leave: crownHat.css uses it to slide the crown down
/// behind the composer without clamping its top corner radius below --acpmux-tray-radius.
export const TRAY_LEAVE_HEIGHT = "--acpmux-tray-leave-height";

const NOOP = () => {};
const MOVING_SELECTOR =
  "[data-enter], .acpmux-tick__in, .acpmux-tick__out, .acpmux-tick__roll-in, .acpmux-tick__roll-out";
const FOLD_SELECTOR = ".acpmux-running-tray__fold";
const SUBTREE_ANIMATION_OPTIONS = { subtree: true } as const;

function stripAttrs(node: HTMLElement): void {
  node.removeAttribute("id");
  node.removeAttribute("tabindex");
  node.removeAttribute("aria-controls");
}

function copyScrollOffsets(src: Element, dst: Element): void {
  let srcChild = src.firstElementChild;
  let dstChild = dst.firstElementChild;
  while (srcChild && dstChild) {
    if (srcChild.scrollTop !== 0 || srcChild.scrollLeft !== 0) {
      dstChild.scrollTop = srcChild.scrollTop;
      dstChild.scrollLeft = srcChild.scrollLeft;
    }
    if (srcChild.firstElementChild && dstChild.firstElementChild) {
      copyScrollOffsets(srcChild, dstChild);
    }
    srcChild = srcChild.nextElementSibling;
    dstChild = dstChild.nextElementSibling;
  }
}

/// Whether a change may move now: the page shows, the host lets it move, and Reduce Motion is off.
export function motionAllowed(node: Element): boolean {
  return typeof node.animate === "function" && entranceAllowed(node.ownerDocument) && !foldMotion.reducedMotion();
}

/// The longest CSS animation set on `node` (its own, not its children's), in ms.
function animationMs(node: HTMLElement): number {
  const style = node.ownerDocument.defaultView?.getComputedStyle(node);
  if (!style || !style.animationName || style.animationName === "none") return 0;
  const raw = style.animationDuration;
  let longest = 0;
  let start = 0;
  while (start <= raw.length) {
    const comma = raw.indexOf(",", start);
    const ms = cssTimeMs(comma === -1 ? raw.slice(start) : raw.slice(start, comma)) ?? 0;
    if (ms > longest) longest = ms;
    if (comma === -1) break;
    start = comma + 1;
  }
  return longest;
}

/// The copies still playing (each lives one exit, the settle, or until settled), so a card that
/// comes back, or another chat showing, drops them at once.
const leaving = new Map<HTMLElement, { host: HTMLElement; done: () => void }>();

/// Drops the copy of a card that left `host` (or every copy, with none), if one still plays.
export function settleTrayExit(host?: HTMLElement | null): void {
  for (const entry of leaving.values()) if (host === undefined || entry.host === host) entry.done();
}

/// Plays the exit of `card`, which React is about to remove: a copy of it takes its place in the
/// stack and folds its height away as it fades, on the arm's exit, then goes. Called while the card is still
/// laid out (its ref's cleanup). Its one timer is a fallback for an `animationend` that never comes
/// (an animation the page settled, a style changed under it); it, `animationend` and `animationcancel`
/// (the host turning motion off) remove the copy, and a card that comes back to the same host, or
/// another chat showing (App.tsx), removes it at once (`settleTrayExit`).
export function playTrayExit(card: HTMLElement): void {
  const host = card.offsetParent instanceof HTMLElement ? card.offsetParent : null;
  if (!host || !motionAllowed(card)) return;
  const rect = card.getBoundingClientRect();
  const box = host.getBoundingClientRect();
  if (rect.height <= 0 || box.height <= 0) return;
  settleTrayExit(host);
  const ghost = card.cloneNode(true) as HTMLElement;
  stripAttrs(ghost);
  const flagged = ghost.querySelectorAll<HTMLElement>("[id], [tabindex], [aria-controls]");
  for (let i = 0; i < flagged.length; i += 1) stripAttrs(flagged[i]!);
  // A card still entering leaves from where it is drawn, not from its end: the copy takes its drawn
  // opacity and transform, over its laid-out box (its offsets, which no transform moves), so the
  // transform is applied once.
  const view = card.ownerDocument.defaultView;
  const drawn = view?.getComputedStyle(card);
  const entering = card.hasAttribute(TRAY_ENTER_ATTR) && drawn !== undefined;
  if (entering) {
    ghost.style.opacity = drawn.opacity;
    if (drawn.translate && drawn.translate !== "none") ghost.style.translate = drawn.translate;
    if (drawn.scale && drawn.scale !== "none") ghost.style.scale = drawn.scale;
  }
  ghost.removeAttribute(TRAY_ENTER_ATTR);
  // Only the copy's own exit runs: a line still rising in, or words still ticking, hold where they are
  // drawn (the stylesheet stops every animation inside the copy). A handful at most: what animates.
  const live = card.querySelectorAll<HTMLElement>(MOVING_SELECTOR);
  if (live.length > 0 && view) {
    const copies = ghost.querySelectorAll<HTMLElement>(MOVING_SELECTOR);
    for (let index = 0; index < live.length; index += 1) {
      const copy = copies[index];
      if (!copy) continue;
      // oxlint-disable-next-line cmux-perf/layout-thrash-in-loop -- the writes go to a detached copy, which lays out nothing
      const style = view.getComputedStyle(live[index]!);
      copy.style.opacity = style.opacity;
      if (style.translate && style.translate !== "none") copy.style.translate = style.translate;
    }
  }
  // A fold still opening or closing (useFold clips it while it plays) leaves at its drawn height and
  // fade: the fold's own animation is cancelled as the card goes, and the copy would show it whole.
  const fold = card.querySelector<HTMLElement>(FOLD_SELECTOR);
  if (fold && fold.style.overflow === "hidden") {
    const foldCopy = ghost.querySelector<HTMLElement>(FOLD_SELECTOR);
    if (foldCopy) {
      foldCopy.style.height = `${fold.offsetHeight}px`;
      foldCopy.style.overflow = "hidden";
      const faded = view?.getComputedStyle(fold).opacity;
      if (faded) foldCopy.style.opacity = faded;
    }
  }
  ghost.classList.add(TRAY_GHOST);
  ghost.setAttribute("aria-hidden", "true");
  ghost.setAttribute("inert", "");
  // In the card's own place, in flow: the copy folds its height to 0 as it fades, on the house
  // settle (subagents.css `acpmux-tray-leave`), so what stands under and around it (the composer, the
  // transcript over the stack) moves once, continuously, as the hat goes, never a jump of its height
  // (Leo, 2026-11-08: "the hat auto removing/auto hiding stuff that's super done is maybe a bit
  // jarring?"). React removes the card right after this; the copy stays where it was.
  // A crown caught mid-entrance holds its pocket (a negative bottom margin) inside its height: leave from
  // the height it shows, so a tuck then never jumps by the pocket.
  // Reuse `drawn` computed above so we do not query getComputedStyle(card) twice.
  const pocket = Math.min(0, parseFloat(drawn?.marginBottom ?? "") || 0);
  const cardHeight = card.offsetHeight;
  ghost.style.setProperty(TRAY_LEAVE_HEIGHT, `${cardHeight + pocket}px`);
  ghost.style.height = `${cardHeight}px`;
  ghost.style.minHeight = "0";
  ghost.style.maxHeight = "none";
  ghost.style.boxSizing = "border-box";
  ghost.style.overflow = "hidden";
  ghost.style.flexShrink = "0";
  ghost.style.pointerEvents = "none";
  card.after(ghost);
  // A clone keeps no scroll offsets: the copy's scrolled parts (the list, a command's output) are put
  // back where the card had them, before the frame paints. Walk in lockstep without allocating NodeLists.
  if (card.scrollTop !== 0 || card.scrollLeft !== 0) {
    ghost.scrollTop = card.scrollTop;
    ghost.scrollLeft = card.scrollLeft;
  }
  copyScrollOffsets(card, ghost);
  // A tray that only moved within this host (another placement mounts it in the same commit) did not
  // leave: its copy goes before the frame paints. Only this host counts: another chat's tray, shown
  // or hidden, never cancels this exit.
  queueMicrotask(() => {
    if (host.querySelector(`.acpmux-running-tray:not(.${TRAY_GHOST})`)) leaving.get(ghost)?.done();
  });
  const ms = animationMs(ghost);
  if (ms <= 0) {
    ghost.remove();
    return;
  }
  let cancelFirstFrames: (() => void) | undefined;
  const done = () => {
    clearTimeout(timer);
    cancelFirstFrames?.();
    cancelFirstFrames = undefined;
    ghost.removeEventListener("animationend", ended);
    ghost.removeEventListener("animationcancel", ended);
    ghost.remove();
    leaving.delete(ghost);
  };
  const ended = (event: AnimationEvent) => {
    if (event.target === ghost) done();
  };
  ghost.addEventListener("animationend", ended);
  ghost.addEventListener("animationcancel", ended);
  let timer = setTimeout(done, ms + 50);
  leaving.set(ghost, { host, done });
  // A restart on the first frames (below) moves the end: the fallback moves with it.
  cancelFirstFrames = startOnFirstFrames(ghost, view, ms, () => {
    clearTimeout(timer);
    timer = setTimeout(done, ms + 50);
  });
}

/// One frame at 60 Hz.
const FRAME_MS = 1000 / 60;

/// The copy's fold starts on the frames the page paints. Its clock started when the copy was made,
/// inside the commit that removed the card, and the settle moves most of the way in its first
/// quarter. So a stall early in the fold (a slow commit, a slow first paint) drew its next frame most
/// of the way down, one jump: a headless WebKit drew one frame, then nothing for about 200 ms, then
/// the hat gone. On its first frame, and after a gap of `FOLD_DROP_MS` or more while the fold is in
/// its first half, the clock is held to one frame past what the page last painted, so the frame after
/// the stall goes on from the height the person last saw and the whole fold plays. The hold never
/// moves the clock back: a hold to one frame in, whatever was painted, drew a hat that was 95% folded
/// (75 ms in) at its first frame's height again, and the fold played a second time. At most `RESTARTS`
/// holds after the first frame, so a page that keeps stalling still ends; the frame loop stops then,
/// past the first half, or once the copy is gone. `restarted` re-arms the fallback.
function startOnFirstFrames(
  ghost: HTMLElement,
  view: Window | null | undefined,
  ms: number,
  restarted: () => void,
): (() => void) | undefined {
  const doc = ghost.ownerDocument;
  if (!view?.requestAnimationFrame || typeof ghost.getAnimations !== "function" || isPageHidden(doc)) return undefined;
  /// Holds the copy's clock to `to` ms where it has run past that.
  const hold = (animations: readonly Animation[], to: number) => {
    let moved = false;
    for (let i = 0; i < animations.length; i += 1) {
      const animation = animations[i]!;
      const at = animation.currentTime;
      if (typeof at !== "number" || at <= to) continue;
      animation.currentTime = to;
      moved = true;
    }
    if (moved) restarted();
  };
  /// How far the copy's fold has played, in ms (0 while it is still pending).
  const played = (animations: readonly Animation[]) => {
    let max = 0;
    for (let i = 0; i < animations.length; i += 1) {
      const t = Number(animations[i]!.currentTime ?? 0) || 0;
      if (t > max) max = t;
    }
    return max;
  };
  let last: number | undefined;
  /// The clock of the last frame the page painted (0 before the first: the copy at its full height).
  let painted = 0;
  let restarts = 0;
  let frameId: number | undefined;
  let stopped = false;
  const cancelFrame = () => {
    if (frameId !== undefined) {
      view.cancelAnimationFrame?.(frameId);
      frameId = undefined;
    }
  };
  let stopVisibility: (() => void) | undefined;
  const stop = () => {
    if (stopped) return;
    stopped = true;
    cancelFrame();
    stopVisibility?.();
    stopVisibility = undefined;
  };
  if (doc && typeof doc.addEventListener === "function") {
    stopVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) stop();
    }, doc);
  }
  const step = (now: number) => {
    frameId = undefined;
    if (stopped || !leaving.has(ghost) || isPageHidden(doc)) {
      stop();
      return;
    }
    const animations = ghost.getAnimations();
    if (last === undefined) hold(animations, painted + FRAME_MS);
    else if (now - last >= FOLD_DROP_MS) {
      hold(animations, painted + FRAME_MS);
      restarts += 1;
    }
    last = now;
    painted = played(animations);
    if (restarts < RESTARTS && painted < ms / 2) frameId = view.requestAnimationFrame(step);
    else stop();
  };
  frameId = view.requestAnimationFrame(step);
  return stop;
}

/// The most restarts after the first frame (`startOnFirstFrames`).
const RESTARTS = 2;

/// Calls `reduced` when the system's Reduce Motion turns on; returns the stop (none without matchMedia).
function watchReducedMotion(node: Element, reduced: () => void): () => void {
  const query = getMediaQuery(REDUCED_MOTION_QUERY, node.ownerDocument.defaultView);
  if (!query || typeof query.addEventListener !== "function") return NOOP;
  const changed = (event: MediaQueryListEvent) => {
    if (event.matches) reduced();
  };
  query.addEventListener("change", changed);
  return () => query.removeEventListener("change", changed);
}

/// Finishes the finite animations on `node` and inside it (an entrance, a tick, a line rising in);
/// spinners keep turning.
function finishAnimations(node: Element): void {
  const all = (node as Element & { getAnimations?: (options?: { subtree?: boolean }) => Animation[] }).getAnimations?.(
    SUBTREE_ANIMATION_OPTIONS,
  );
  if (!all || all.length === 0) return;
  for (let i = 0; i < all.length; i += 1) {
    const animation = all[i]!;
    const end = animation.effect?.getComputedTiming?.().endTime;
    if (end === undefined || !Number.isFinite(Number(end))) continue;
    try {
      animation.finish();
    } catch {
      // One that cannot finish keeps running.
    }
  }
}

/// The tray card's ref: marks its entrance when it appears in a chat that `shown` already showed
/// without it, and plays its exit when it goes while that chat still shows. `shown` is the chat on
/// screen as of the render that unmounts the card (App.tsx sets it while rendering); `enters` says
/// the card appears in a chat that showed without one. The ref is stable: the card's node attaches
/// once, and its cleanup runs once, when the card goes.
export function useTrayMotion(
  shown: { readonly current: string | undefined } | undefined,
  enters: boolean,
  exits = true,
): (node: HTMLElement | null) => (() => void) | undefined {
  // Read at attach and detach, so a change of either never makes a new ref (which would detach and
  // reattach the card, playing its exit while it stays).
  const entersRef = useRef(enters);
  const exitsRef = useRef(exits);
  useInsertionEffect(() => {
    entersRef.current = enters;
    exitsRef.current = exits;
  }, [enters, exits]);
  return useCallback(
    (node: HTMLElement | null) => {
      if (!node || !shown) return undefined;
      const chat = shown.current;
      settleTrayExit(node.offsetParent instanceof HTMLElement ? node.offsetParent : null);
      // The entrance's mark goes when it ends or is cancelled (motion turned off), so it never
      // replays; its listeners go with it, or with the card.
      const settle = () => {
        node.removeAttribute(TRAY_ENTER_ATTR);
        node.style.removeProperty(TRAY_ENTER_HEIGHT);
        node.removeEventListener("animationend", ended);
        node.removeEventListener("animationcancel", ended);
      };
      const ended = (event: AnimationEvent) => {
        if (event.target === node) settle();
      };
      if (entersRef.current && motionAllowed(node)) {
        // Read before the mark, while the card stands at its whole height: one layout per entrance.
        node.style.setProperty(TRAY_ENTER_HEIGHT, `${node.offsetHeight}px`);
        node.setAttribute(TRAY_ENTER_ATTR, "");
        node.addEventListener("animationend", ended);
        node.addEventListener("animationcancel", ended);
      }
      // Reduce Motion turned on while the card shows: its entrance, its words' ticks and any copy of
      // it still leaving finish now. One listener per card, removed with it.
      const unwatch = watchReducedMotion(node, () => {
        finishAnimations(node);
        settle();
        settleTrayExit(node.offsetParent instanceof HTMLElement ? node.offsetParent : null);
      });
      return () => {
        unwatch();
        // The copy is taken first, so a card leaving mid-entrance fades from where it is drawn.
        if (exitsRef.current && shown.current === chat) playTrayExit(node);
        settle();
      };
    },
    [shown],
  );
}

/// Whether two texts differ only in their numbers ("9 subagents · 13 commands", "10 subagents · 14
/// commands"): the tray header's counts ticking over.
const DIGITS_RE = /\d+/g;

export function sameWords(a: string, b: string): boolean {
  return a.replace(DIGITS_RE, "#") === b.replace(DIGITS_RE, "#");
}
