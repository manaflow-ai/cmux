import { Plugin } from "@milkdown/kit/prose/state";
import type { EditorView } from "@milkdown/kit/prose/view";
import { FIELD_GROWTH_EVENT, TILE_SHAPE_EVENT, markGrowthPending, type FieldGrowthDetail } from "./fieldGrowthEvent";
import { experimentArm } from "../../../experiments/experiment";
import { SETTLING_SCROLLER_ATTRIBUTE, unmarkScrolling } from "../../../scrollers";
import { MOTION_SPRINGS, springCurve, type SpringParameters } from "../../../files-panel-motion";
import { MOTION_EASE_OUT, MOTION_MS } from "../../../motion/scale.generated";
import { motionMode } from "../../../ui/motion/motionMode";
import { fieldGrowthMotion, type FieldGrowthArm } from "./fieldGrowth.experiment";

// The prompt field's height moves to its text's on one motion, not in a step per line (Leo,
// 2026-11-07: "it's like the composer kind of doesn't grow smoothly. It grows in bursts."). The
// field lays out at its natural height (markdownField.css: auto, up to its cap); when an edit
// changes that height, this draws the field from the height it showed to the new one on the snap
// spring, at rest in 60 ms (fieldGrowth.experiment.ts arms; Leo 2026-11-23: "one good motion and
// feeling nigh instant"). A tile starts in the edit, a line in the field's resize observer.
// The transcript reserves the end height once and derives its offset from the height the
// field actually draws in each layout, with no render per frame (fieldGrowthEvent.ts).
//
// The dock grows up from a fixed bottom edge (composerLocation.css). Keep the last line
// and its caret on that edge as the field opens. Anchoring them to the top instead put the
// new caret outside the field for two frames (composer-caret-frames.browser.test.ts).
// When a line or an attachment goes away, keep the surviving text on the moving top edge.
// Aligning it to the bottom immediately would drop it by the removed height on the first
// frame (composer-geometry-stable.test.ts).
// A growth that reaches the field's cap keeps the caret in view on every frame (caretInView.ts).
//
// A field whose top edge stays put instead (New Tab's, which grows downward from a fixed top:
// `--acpmux-field-grows: down` in newtab/screen.css) holds its text on that top edge (`holdText`), so
// its text never moves on the screen either.
//
// A move to a height the text fits draws no scrollbar thumb (scrollers.ts SETTLING_SCROLLER_ATTRIBUTE):
// mid-move the text is taller than the field, which would show the always-on composer thumb for the
// motion's length although nothing is left to scroll once it lands (Leo 2026-11-08: "stop showing a
// flash of the thumb scrollbar"). A move to the field's cap keeps its thumb: the text overflows.
//
// An edit that places or removes an attachment moves as one motion (composer-attach-no-jump.test.ts,
// Leo's #38155), and so does a tile that changes size with no edit: its header read after the paste,
// its chip dropped before its node goes. A tile's move is a tile's height, so on the snap arm it runs on
// the move spring (`tileArm`), and one told by the tile's own render starts in that commit (`tileDrew`). Only the tiles are watched at rest, not the text: following
// every resize of the text regressed composer-attach-no-jump and composer-shell-alignment (a rewrap
// from the pane's width is not an edit's motion).
//
// An edit that lands while the field moves retargets from the height drawn, keeping the motion's
// end. A value set from outside (a send clearing the prompt, a chat's draft), Reduce Motion and
// motion off change the height in the frame, as before; motion turned off mid-growth lands it at once.
// The one exception: under the compound-motion transaction a send from the latest row claims the
// clear's shrink (FieldGrowthDetail.outside), and the field collapses on the rows' clock instead.
// Nothing runs at rest: the animation, the text's observer and the motion gate's watch exist only
// while the field moves, and all go when it lands or the editor goes.

/** The spring arms' springs; `ease` and `instant` have none. */
const SPRINGS: Partial<Record<FieldGrowthArm, SpringParameters>> = {
  snap: { response: 0.05, dampingFraction: 1 },
  spring: MOTION_SPRINGS.move,
  soft: { response: 0.24, dampingFraction: 1 },
};

/** The arm an attachment's move runs on: a tile placed, removed or reshaped (its picture's shape read)
 *  moves the field by a tile's height (about 100 px), not a line's. The snap spring puts 62% of a move
 *  in its first 60 Hz frame: a new line's 20 px is nigh instant (Leo, 2026-11-23), a tile's 101 px is
 *  a 62 px jump in one frame (composer-geometry-stable.test.ts: "deleting attachments make the
 *  composer AND the text jump in a layout shift instead of a smooth motion", Leo 2026-11-22). A tile
 *  moves on the move spring instead (15% in the first frame, at rest by 180 ms); other arms keep theirs. */
function tileArm(arm: FieldGrowthArm): FieldGrowthArm {
  return arm === "snap" ? "spring" : arm;
}

type Motion = {
  animation: Animation;
  /** The height it lands on (px). */
  to: number;
  /** When it lands (performance.now). */
  end: number;
  /** The caret stays in view on each frame (caretInView); else the text keeps its end on the bottom edge. */
  reveal: boolean;
  /** An attachment's move (`tileArm`); a retarget keeps its curve. */
  tile: boolean;
  /** The text's own size changes while it moves (a rewrap): retarget. */
  observer: ResizeObserver | undefined;
  /** Stops watching the motion gate (`watchMotionGate`). */
  unwatch: () => void;
  /** Stops holding the text on its edge (`holdText`); nothing for a reveal. */
  release: () => void;
  /** Another clock plays it (a send's collapse claimed by the transcript): a same-end call leaves it. */
  ridden?: boolean;
};

/** The field's height is the only animation. While the draft fits its destination, clip it to
 *  the moving field and let layout pin it to the fixed edge. A second animation on the editor,
 *  even given the same startTime, could start a frame late in WebKit. Clipping also prevents the
 *  browser's caret reveal from scrolling the shorter box between frames. */
function holdText(field: HTMLElement, top: boolean): () => void {
  const reset = () => {
    if (field.scrollTop) field.scrollTop = 0;
  };
  reset();
  field.addEventListener("scroll", reset);
  field.setAttribute("data-growth-edge", top ? "top" : "bottom");
  return () => {
    field.removeEventListener("scroll", reset);
    field.removeAttribute("data-growth-edge");
  };
}

/** Calls `still` when the motion gate of `field`'s page leaves full motion while a growth runs: the
 *  app's switch (`data-cmux-motion`), the pane's (`data-agent-motion`, its zero tokens on the root's
 *  style) and Reduce Motion (ui/motion/motionMode.ts). Only while the field moves. */
function watchMotionGate(field: HTMLElement, still: () => void): () => void {
  const doc = field.ownerDocument;
  const check = () => {
    if (motionMode(doc) !== "full") still();
  };
  const observer = typeof MutationObserver === "function" ? new MutationObserver(check) : undefined;
  observer?.observe(doc.documentElement, {
    attributes: true,
    attributeFilter: ["data-cmux-motion", "data-agent-motion", "style"],
  });
  const media = doc.defaultView?.matchMedia?.("(prefers-reduced-motion: reduce)");
  media?.addEventListener?.("change", check);
  return () => {
    observer?.disconnect();
    media?.removeEventListener?.("change", check);
  };
}

/** The motion running on each field (`.acpmux-md-field`), read by caretInView. */
const moving = new WeakMap<HTMLElement, Motion>();

/** Whether layout holds the text on an edge of `scroller`: the caret's own reveal waits for
 *  it to land (the text is already where it lands). */
export function growthHoldsText(scroller: HTMLElement): boolean {
  const motion = moving.get(scroller);
  return motion !== undefined && !motion.reveal;
}

/** Puts back the effect `follow` took off `animation` to read the field's natural height, on the clock
 *  it ran on. An animation with no effect is finished: it holds its current time and drops its start
 *  time, so given its effect back it played on from a new start resolved a frame later. Each same-end
 *  call mid-move (a tile's render, a key on the same line) drew one still frame: the composer rose
 *  15.9 px, held a frame, then rose 85 px more (oneMotion.ts `restart`, composer-moves-as-one). */
function reattach(animation: Animation, effect: AnimationEffect | null, startTime: CSSNumberish | null): void {
  animation.effect = effect;
  if (startTime !== null && animation.startTime !== startTime) animation.startTime = startTime;
}

/** Keyframes and timing of a move from `from` to `to` px on `arm`, over at most `remaining` ms. */
function growthFrames(arm: FieldGrowthArm, from: number, to: number, remaining?: number) {
  const frame = (height: number): Keyframe => ({ height: `${height}px` });
  const spring = SPRINGS[arm];
  if (spring) {
    // The spring sampled as height keyframes (linearly interpolated), so every engine runs it the
    // same, with no `linear()` easing (WebKit before Safari 17.2 has none).
    const { durationMs, progress } = springCurve(spring);
    // Do not leave a subpixel tail between two painted frames. WebKit can sample the last spring
    // segment just before its final keyframe, paint a still frame, then paint the remaining tail as
    // a second move. Holding the target for the final fifth of the sampled curve keeps the last
    // visible step part of the same motion while preserving the spring's settled endpoint.
    const settled = progress.map((value, index) => (index >= progress.length - 5 ? 1 : value));
    return {
      progress: settled,
      keyframes: settled.map((value) => frame(from + (to - from) * value)),
      // A retarget keeps the motion's end, but never runs longer than the arm's own move.
      duration: remaining === undefined ? durationMs : Math.max(remaining, Math.min(MOTION_MS.quick, durationMs)),
      easing: "linear",
    };
  }
  return {
    keyframes: [frame(from), frame(to)],
    duration: remaining === undefined ? MOTION_MS.standard : Math.max(remaining, MOTION_MS.quick),
    easing: MOTION_EASE_OUT,
  };
}

/** The plugin. `external` is true while the field applies a value set from outside it. */
export function fieldGrowth(external: () => boolean): Plugin {
  return new Plugin({
    view(view: EditorView) {
      // The arm is read once per editor.
      const arm = experimentArm(fieldGrowthMotion);
      let scroller: HTMLElement | null = null;
      // An edit at rest waits for the field's observer instead of reading layout in its task. The
      // observer delivers in the frame after the edit (after that frame's rAF callbacks), so the wait
      // ends in the rAF of the frame after it: a later resize (a window rewrap) is not an edit's growth.
      let editWaitingForResize = false;
      let editWait = 0;
      // Backspace can produce several ProseMirror transactions while the field is still moving.
      // Defer only shrinking retargets until one quiet frame. Inserts stay synchronous because a
      // growing field must keep the caret and transcript on the current motion immediately.
      let deletingRetargetWait = 0;
      let deletingRetargetGeneration = 0;
      const endEditWait = () => {
        editWaitingForResize = false;
        if (scroller) markGrowthPending(scroller, false);
        if (editWait) cancelAnimationFrame(editWait);
        editWait = 0;
      };
      const deferDeletingRetarget = () => {
        const seen = ++deletingRetargetGeneration;
        if (deletingRetargetWait || typeof requestAnimationFrame !== "function") return;
        deletingRetargetWait = requestAnimationFrame(() => {
          deletingRetargetWait = 0;
          if (seen !== deletingRetargetGeneration) {
            deferDeletingRetarget();
            return;
          }
          const field = scroller;
          // The old move may have landed before this frame. The delete was observed while it was
          // running, so the rest observer intentionally ignored it. Re-read once even when the
          // animation has just gone away so the final shrink cannot be lost.
          if (field) follow(undefined, false);
        });
      };
      // The height the field last drew at rest, kept as it changes for any reason (a rewrap, the
      // window's cap) by the field's own observer, which delivers after the edit that changes it.
      let shown = -1;
      let restObserver: ResizeObserver | undefined;
      // Each attachment tile's own size: a tile changes size with no edit (its header read, its
      // picture arriving, its chip dropped before its node goes), which moves the field at rest.
      let tileObserver: ResizeObserver | undefined;
      // The tiles the text held at its last edit, so an edit that drops one is told apart from typing.
      let tileCount = 0;
      const tileSizes = new WeakMap<Element, { width: number; height: number }>();
      // A tile's own render (its draft's shape read, its picture's size on load, its loading tile turned
      // into its chip) changes its DOM with no edit and no render of the attachments' list to tell it.
      // Its mutations are delivered in a microtask after that commit, before the frame lays out, so the
      // move starts there from its first frame. The tiles' resize observer only sees it after layout,
      // when the frame already draws the end height. Watched only while the text holds a tile.
      let tileMutations: MutationObserver | undefined;
      const inTile = (node: Node) =>
        !!(node.nodeType === 1 ? (node as Element) : node.parentElement)?.closest?.("[data-inline-attachment]");
      const tileDrew = (records: MutationRecord[]) => {
        if (!records.some((record) => inTile(record.target))) return;
        let changed = false;
        for (const tile of view.dom.querySelectorAll("[data-inline-attachment]")) {
          const { width, height } = tile.getBoundingClientRect();
          const before = tileSizes.get(tile);
          tileSizes.set(tile, { width, height });
          if (before && (Math.abs(before.width - width) > 0.5 || Math.abs(before.height - height) > 0.5))
            changed = true;
        }
        // Read here, the tiles' resize observer finds them unchanged and does not follow again.
        if (changed) follow(undefined, true);
      };
      // The field's fixed edge, read once: the bottom (the dock grows upward) unless its CSS says
      // it grows downward from a fixed top (New Tab).
      let growsDown = false;
      const attach = () => {
        scroller = view.dom.closest<HTMLElement>(".acpmux-md-field");
        if (!scroller || typeof ResizeObserver !== "function") return;
        growsDown = getComputedStyle(scroller).getPropertyValue("--acpmux-field-grows").trim() === "down";
        shown = scroller.getBoundingClientRect().height;
        const field = scroller;
        // Made before the field's observer, so it is told first in a frame both see: `shown` is still
        // the height drawn before the tile changed, and the move starts from it in that frame.
        tileObserver = new ResizeObserver((entries) => {
          let changed = false;
          for (const entry of entries) {
            // Only the tiles it watches: a resize of the field itself is the rest observer's.
            if (!entry.target.hasAttribute?.("data-inline-attachment")) continue;
            const { width, height } = entry.target.getBoundingClientRect();
            const before = tileSizes.get(entry.target);
            tileSizes.set(entry.target, { width, height });
            if (before && (Math.abs(before.width - width) > 0.5 || Math.abs(before.height - height) > 0.5))
              changed = true;
          }
          // A move already running (the tile's commit started it) is left alone: restarted here, after
          // the frame's layout, its animation would apply only from the next frame, and this one would
          // paint the end height (29 px at once, composer-geometry-stable.test.ts). Its own observer
          // of the text retargets it.
          if (changed && !moving.has(field)) follow(undefined, true, true);
        });
        observeTiles();
        restObserver = new ResizeObserver((entries) => {
          if (moving.has(field)) return;
          const entry = entries[0];
          const measured = entry?.target === field ? field.getBoundingClientRect().height : undefined;
          if (editWaitingForResize && measured !== undefined) {
            endEditWait();
            follow(measured, false, true);
          } else if (measured !== undefined) {
            shown = measured;
          }
        });
        restObserver.observe(field);
      };
      /** Watches the tiles the text holds now (observe is a no-op for one already watched). */
      const observeTiles = () => {
        if (!tileObserver) return;
        const tiles = view.dom.querySelectorAll("[data-inline-attachment]");
        if (tiles.length && !tileMutations && typeof MutationObserver === "function") {
          tileMutations = new MutationObserver(tileDrew);
          tileMutations.observe(view.dom, { subtree: true, childList: true, attributes: true });
        } else if (!tiles.length && tileMutations) {
          tileMutations.disconnect();
          tileMutations = undefined;
        }
        for (const tile of tiles) {
          if (tileSizes.has(tile)) continue;
          // Its size when the text took it, read in the edit's own layout (follow read it just now): the
          // observer's first report comes a frame later, maybe after the tile already took its size.
          const { width, height } = tile.getBoundingClientRect();
          tileSizes.set(tile, { width, height });
          tileObserver.observe(tile);
        }
      };
      // A landed box drops its held scroll as it takes the height its text fits: that scroll is told in the
      // next frame's scroll steps, after the finish (told before this frame's rAF). The field stays settling
      // until the frame after, so its last scroll is the motion's too. Cleared at once, every Shift-Return's
      // landing read as the reader's scroll (the key was aimed inside the field) and marked the field
      // scrolling (Leo, 2026-12-08: "the scroll thumb flickers intermittently").
      const unsettle = (field: HTMLElement) => {
        if (typeof requestAnimationFrame !== "function") {
          field.removeAttribute(SETTLING_SCROLLER_ATTRIBUTE);
          return;
        }
        requestAnimationFrame(() =>
          requestAnimationFrame(() => {
            if (!moving.has(field)) field.removeAttribute(SETTLING_SCROLLER_ATTRIBUTE);
          }),
        );
      };
      const land = (field: HTMLElement) => {
        const motion = moving.get(field);
        if (!motion) return;
        dropHold();
        moving.delete(field);
        unsettle(field);
        motion.observer?.disconnect();
        motion.unwatch();
        motion.release();
        motion.animation.cancel();
      };
      const run = (field: HTMLElement, motion: Motion) => {
        const { animation } = motion;
        const done = () => {
          if (moving.get(field) !== motion) return;
          dropHold();
          moving.delete(field);
          unsettle(field);
          motion.observer?.disconnect();
          motion.unwatch();
          motion.release();
        };
        animation.addEventListener("finish", done, { once: true });
        animation.addEventListener("cancel", done, { once: true });
      };
      // perf-hot: growth edits read layout only when the observer reports a changed height (or a tile
      // moves); retargeting a running motion still reads the animated height so its curve stays continuous.
      // A move started after this frame's layout (a tile's resize report: a picture that took its size
      // with no render to tell it) applies from the next frame in WebKit, so this frame painted the end
      // height: 70.8 -> 172 px at once (composer-geometry-stable.test.ts, WebKit attachment add). The
      // field holds its start height inline for that one frame (a resize observer's style change is laid
      // out again before paint); the running animation covers it from the next frame, then it is dropped.
      // The hold is told apart by what the style reads back, not by the string written: the engine
      // serializes a length to six significant digits ("237.3828125px" reads "237.383px"), so a string
      // compare never matched a mid-motion height and the field kept it for good, tall and empty after a
      // long paste was cleared (cmux#75373).
      let held: { field: HTMLElement; height: string; prior: string; frame: number } | undefined;
      /** Drops the one-frame hold now, unless something else set the field's height since. */
      const dropHold = () => {
        const hold = held;
        if (!hold) return;
        held = undefined;
        cancelAnimationFrame(hold.frame);
        if (hold.field.style.height === hold.height) hold.field.style.height = hold.prior;
      };
      const holdFirstFrame = (field: HTMLElement, height: number) => {
        dropHold();
        const prior = field.style.height;
        field.style.height = `${height}px`;
        held = { field, prior, height: field.style.height, frame: requestAnimationFrame(dropHold) };
      };
      /**
       * Reads the field's natural box height without taking the running effect off it. The scroll
       * height is independent of the animated client height, and the max-height clamp is the only
       * other limit on this box. This is used to recognize an unchanged target before the precise
       * detach-and-measure path. Detaching an unchanged effect can leave WebKit or Chromium with a
       * still painted frame when it is reattached, which is a second motion to the one-motion judge.
       */
      const naturalHeight = (field: HTMLElement): number => {
        const maxHeight = Number.parseFloat(getComputedStyle(field).maxHeight);
        const contentHeight = field.scrollHeight;
        return Number.isFinite(maxHeight) ? Math.min(contentHeight, maxHeight) : contentHeight;
      };
      const follow = (measuredTo?: number, tile = false, afterLayout = false) => {
        const field = scroller;
        if (!field) return;
        const running = moving.get(field);
        // A retarget replaces the running effect before the next paint. Holding the field's
        // current height here would add a visible still frame between the old and new effects
        // (the attachment path's second shape read), which the one-motion judge correctly sees
        // as a restart. The hold remains for a move first started by a post-layout observer.
        const retargeting = running !== undefined;
        // Where the field is drawn now: mid-motion, the motion's height this frame.
        const from = running ? field.getBoundingClientRect().height : shown;
        // A hold from an earlier call is drawn in `from`; every read of the field's natural height below
        // must not see it (it read as the end height, and a clear landed on the tall one).
        dropHold();
        // Its natural height, with no motion on it. Taller for that read, the field would clamp its
        // scroll to the taller box's end: the scroll it draws with is kept.
        const scrolled = field.scrollTop;
        const outside = external();
        const full = arm !== "instant" && motionMode(field.ownerDocument) === "full";
        const moves = full && !outside;
        // A running animation already owns this target. Keep its effect attached when the independent
        // scroll-height read agrees, since removing and restoring the effect can cost one painted
        // frame even when no retarget is needed. The precise read below is reserved for a changed
        // target, where a new animation must start from the height drawn on this frame.
        if (running && measuredTo === undefined) {
          const target = naturalHeight(field);
          if ((running.ridden || moves) && Math.abs(target - running.to) < 0.5) {
            shown = target;
            field.scrollTop = running.reveal ? scrolled : 0;
            return;
          }
        }
        // Measure with the effect detached. A second keystroke on the same line must leave the
        // original Animation intact, including its listeners and the transcript following it.
        const effect = running?.animation.effect;
        const startTime = running?.animation.startTime ?? null;
        if (running) running.animation.effect = null;
        const to = measuredTo ?? field.getBoundingClientRect().height;
        if (running?.ridden && Math.abs(to - running.to) < 0.5) {
          reattach(running.animation, effect ?? null, startTime);
          return;
        }
        shown = to;
        // The rects include the composer's density zoom; line height and keyframes are in its CSS pixels. Unscaled, a
        // zoomed composer (every density but Default) animated toward the wrong height and jumped at the end.
        const cssHeight = Number.parseFloat(getComputedStyle(field).height);
        const scale = cssHeight > 0 && to > 0 ? to / cssHeight : 1;
        // Read before the same-end path: an edit after motion went off (or a value set from outside)
        // lands a running growth instead of playing it on.
        if (running && moves && Math.abs(to - running.to) < 0.5) {
          reattach(running.animation, effect ?? null, startTime);
          field.scrollTop = running.reveal ? scrolled : 0;
          if (afterLayout && !retargeting) holdFirstFrame(field, from / scale);
          return;
        }
        if (running) land(field);
        if (from < 0 || Math.abs(to - from) < 0.5) return;
        // A value set from outside that shrinks the field (a send clearing it) is offered to the
        // transcript below, which may take it into the send's one motion; else it lands at once.
        if (!moves && !(full && outside && to < from)) return;
        const capped = field.scrollHeight > field.clientHeight + 1;
        const reveal = capped || (running?.reveal ?? false);
        // A tile that took its size after the edit grows like an edit's: the tile is drawn in its final
        // slot from the first frame (composer-attach-no-jump.test.ts), the line over it covered by the
        // top edge and uncovered as it rises. Riding the top edge instead slid the new tile up 37 px.
        const holdsTop = growsDown || to < from;
        const tileMove = tile || (running?.tile ?? false);
        // The text's own height as it starts (layout is clean: only reads since `to`), so the text's
        // observer tells a change that came before its first report from the observation starting.
        const textHeight = view.dom.getBoundingClientRect().height;
        const now = performance.now();
        const { keyframes, duration, easing, progress } = growthFrames(
          tileMove ? tileArm(arm) : arm,
          from / scale,
          to / scale,
          // A line's move a tile retargets (its shape read while the paste's edit still moved) takes the
          // tile's whole curve: kept to the line's end, 101 px ran in 80 ms, 46% in one frame.
          running && (running.tile || !tileMove) ? running.end - now : undefined,
        );
        const timing = { duration, easing };
        const animation = field.animate(keyframes, timing);
        // Retarget from the drawn height on this frame of the document timeline.
        const timeline = field.ownerDocument.timeline?.currentTime;
        if (typeof timeline === "number") animation.startTime = timeline;
        if (running && reveal) field.scrollTop = scrolled;
        // The text rewrapped meanwhile (the actions beside it changed width): move to its height. Its
        // first call is the observation starting, with nothing changed.
        let observed = false;
        const observer =
          typeof ResizeObserver === "function"
            ? new ResizeObserver(() => {
                if (!observed) {
                  observed = true;
                  // Its first report is the observation starting, unless the text already took another
                  // height (a tile's picture shape read in the frames since): that one is a change too,
                  // and dropped the move landed on the old height and stepped to the new one.
                  if (Math.abs(view.dom.getBoundingClientRect().height - textHeight) < 0.5) return;
                }
                // A collapse the transcript plays on the send's clock (`ridden`) is left riding: the
                // cleared text's resize ends where it lands, and replayed on its own clock it drew the
                // tall field again during the rows' glide and collapsed after them.
                // Told after this frame's layout, like a tile's resize: the restarted move holds its start
                // height for this frame (WebKit painted the end height, 70.8 -> 172 px, 1 run in 3).
                if (moving.get(field) === motion && !motion.ridden) follow(undefined, false, true);
              })
            : undefined;
        const motion: Motion = {
          animation,
          to,
          end: now + duration,
          reveal,
          tile: tileMove,
          observer,
          unwatch: watchMotionGate(field, () => land(field)),
          release: reveal ? () => {} : holdText(field, holdsTop),
        };
        moving.set(field, motion);
        // Read at the end height above: the text fits the field it lands on, so no thumb meanwhile.
        field.toggleAttribute(SETTLING_SCROLLER_ATTRIBUTE, !capped);
        // A mark the edit's own frame left (the draft a line over the motion's height, composerScrollLane.ts
        // flashThumbOnLength, told before this) is the motion's too: the draft fits where it lands.
        if (!capped) unmarkScrolling(field);
        run(field, motion);
        if (afterLayout && !retargeting) holdFirstFrame(field, from / scale);
        observer?.observe(view.dom);
        // Give the dock both endpoints and the identity of the animation it follows.
        let claimed = !outside;
        if (outside) motion.ridden = true;
        const detail: FieldGrowthDetail = {
          from,
          to,
          easing,
          duration,
          animation,
          ...(progress ? { progress } : {}),
          ...(outside ? { outside: { claim: () => (claimed = true) } } : {}),
        };
        field.dispatchEvent(new CustomEvent(FIELD_GROWTH_EVENT, { bubbles: true, detail }));
        if (!claimed) land(field);
      };
      attach();
      // A tile's new shape, told in its render's commit: the move starts before this frame's layout.
      // The tiles' observer above is the fallback for a change no render tells (a picture decoding).
      const shaped = () => {
        observeTiles();
        follow(undefined, true);
      };
      view.dom.addEventListener(TILE_SHAPE_EVENT, shaped);
      return {
        update(next, previous) {
          if (!scroller) attach();
          if (next.state.doc.eq(previous.doc)) return;
          // A tile the text took or dropped just now moves the field in this edit, from its first frame:
          // a deferred move drew the box one frame at its end height (a removed tile's 29 px,
          // composer-geometry-stable.test.ts). Typing keeps the deferred path: its tiles are the same.
          const tiles = view.dom.querySelectorAll("[data-inline-attachment]");
          let tileChanged = tiles.length !== tileCount;
          for (const tile of tiles) if (!tileSizes.has(tile)) tileChanged = true;
          tileCount = tiles.length;
          const newTile = tileObserver !== undefined && tileChanged;
          // Attachment shape transactions can also shrink the ProseMirror document while keeping
          // the same tile. Use visible text length so those tile changes stay on their synchronous
          // path and only actual backspace runs are coalesced.
          const deleting = next.state.doc.textContent.length < previous.doc.textContent.length;
          // Keep the synchronous path for engines without ResizeObserver; the observer is the
          // signal that makes the deferred path safe on supported engines.
          const immediate =
            newTile ||
            external() ||
            (moving.has(scroller!) && !deleting) ||
            restObserver === undefined ||
            typeof requestAnimationFrame !== "function";
          if (immediate) {
            endEditWait();
            follow(undefined, newTile);
            observeTiles();
            return;
          }
          if (deleting && moving.has(scroller!)) {
            endEditWait();
            deferDeletingRetarget();
            observeTiles();
            return;
          }
          // A stable-height key must not synchronously read layout. If this edit wraps or unwraps
          // the field, its observer delivers the measured end height before paint and starts the
          // same growth motion from `shown`.
          // A timeout here would run before the frame's observers in a busy event loop and drop the
          // growth's motion; the wait is counted in frames instead.
          endEditWait();
          editWaitingForResize = true;
          markGrowthPending(scroller!, true);
          editWait = requestAnimationFrame(() => {
            editWait = requestAnimationFrame(endEditWait);
          });
        },
        destroy() {
          view.dom.removeEventListener(TILE_SHAPE_EVENT, shaped);
          tileObserver?.disconnect();
          tileMutations?.disconnect();
          if (deletingRetargetWait) cancelAnimationFrame(deletingRetargetWait);
          deletingRetargetWait = 0;
          deletingRetargetGeneration++;
          endEditWait();
          restObserver?.disconnect();
          dropHold();
          if (scroller) land(scroller);
        },
      };
    },
    props: {
      // ProseMirror's reveal after the edit, against the height the field still draws: while the
      // text rides the bottom edge it is already where it lands, the caret's line with it.
      handleScrollToSelection(view) {
        const field = view.dom.closest<HTMLElement>(".acpmux-md-field");
        return field ? growthHoldsText(field) : false;
      },
    },
  });
}
