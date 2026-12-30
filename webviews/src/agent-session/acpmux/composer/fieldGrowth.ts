import { getMediaQuery, REDUCED_MOTION_QUERY } from "../../../ui/mediaQuery";
import { motionToken } from "../../../ui/motion/motionTokens";
import {
  createSharedResizeBatchObserver,
  createSharedResizeObserver,
  hasDeliveredInitialResize,
  type SharedResizeObserverHandle,
} from "../../../ui/sharedResizeObserver";
import { observeRootAttributes } from "../../../ui/rootAttributeObserver";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import type { Fragment, Node as ProseNode, Slice } from "@milkdown/kit/prose/model";
import { Plugin, PluginKey, type Transaction } from "@milkdown/kit/prose/state";
import { ReplaceAroundStep, ReplaceStep } from "@milkdown/kit/prose/transform";
import type { EditorView } from "@milkdown/kit/prose/view";
import { FIELD_GROWTH_EVENT, TILE_SHAPE_EVENT, markGrowthPending, type FieldGrowthDetail } from "./fieldGrowthEvent";
import {
  applyInlineAttachmentPresence,
  initInlineAttachmentPresence,
  type InlineAttachmentPresence,
} from "./inlineAttachmentTrack";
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
// feeling nigh instant"). It starts in the edit's own task, before the frame's layout and
// observers, so the first frame still draws the old height, and tells the transcript
// (fieldGrowthEvent.ts): it takes the end height into its room in one render and moves its rows
// home on the same curve and clock, on the compositor, with no render per frame.
//
// Where the text rides: on the field's bottom edge, which never moves (the dock grows upward from it,
// and the controls stand on it: composerLocation.css). Every line, the caret's and each attachment's
// tile is drawn at its final place on the screen from the move's first frame, and only the top edge
// glides, uncovering the top line as it rises or covering it as it falls (Leo 2026-11-22: "the caret
// gets shot down past the composer as it goes" and "deleting attachments make the composer
// AND the text jump in a layout shift instead of a smooth motion"). A growth holds the text's
// end on the bottom edge by its scroll (`holdBottom`). Its top used to ride the moving top edge
// instead: the new line, and the caret on it, came in below the field's bottom for the spring's
// length (11 px out for two frames in Chromium, composer-caret-frames.browser.test.ts). A shrink
// rides the top edge: what is left of the text sits above what went (a deleted line, a removed
// attachment), so it moves with the top edge on the spring, and the field never shows less than
// its text meanwhile. Padding the shrink's top to hold the bottom edge instead drew all of the
// text that is left one removed height down in the first frame (25 px for an attachment,
// composer-geometry-stable.test.ts).
// A growth that reaches the field's cap keeps the caret in view on every frame (caretInView.ts).
//
// A field whose top edge stays put instead (New Tab's, which grows downward from a fixed top:
// `--acpmux-field-grows: down` in newtab/screen.css) holds its text on that top edge (`holdTop`), so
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
  /** The running animation; replaced, at the same time on the same curve, when an edit keeps its end. */
  animation: Animation;
  keyframes: Keyframe[];
  timing: KeyframeAnimationOptions;
  /** The height it lands on (px). */
  to: number;
  /** When it lands (performance.now). */
  end: number;
  /** The caret stays in view on each frame (caretInView); else the text keeps its end on the bottom edge. */
  reveal: boolean;
  /** The text holds the field's top edge (a shrink, New Tab's growth), else its bottom. */
  holdsTop: boolean;
  /** An attachment's move (`tileArm`); a retarget keeps its curve. */
  tile: boolean;
  /** The text's own size changes while it moves (a rewrap): retarget. */
  observer: SharedResizeObserverHandle | undefined;
  /** Stops watching the motion gate (`watchMotionGate`). */
  unwatch: () => void;
  /** Stops holding the text on its edge (`holdBottom`, `holdTop`); nothing for a reveal. */
  release: () => void;
  /** Another clock plays it (a send's collapse claimed by the transcript): a same-end call leaves it. */
  ridden?: boolean;
};

/** While a growth holds the text's end on the field's bottom edge, keeps the field scrolled to its
 *  end. As the field grows the engine clamps its scroll by as much, so the text's end stays put; the
 *  engine's own caret reveal at each key typed while the field still moves (ProseMirror's
 *  handleScrollToSelection is held off, the engine's is not) cannot scroll it elsewhere: a scroll
 *  event runs in the frame's steps before paint, so the reset lands in the frame it would have
 *  drawn. Mid-move the text fits the height it lands on, so the person's own scroll has nowhere to
 *  go. */
function holdBottom(field: HTMLElement): () => void {
  const hold = () => {
    const end = field.scrollHeight - field.clientHeight;
    if (Math.abs(field.scrollTop - end) > 0.5) field.scrollTop = end;
  };
  hold();
  field.addEventListener("scroll", hold, { passive: true });
  return () => field.removeEventListener("scroll", hold);
}

/** While a growth on a field that grows downward holds its text on the fixed top edge, keeps the
 *  field scrolled to its top (the engine's caret reveal in the shorter box would scroll it). */
function holdTop(field: HTMLElement): () => void {
  const hold = () => {
    if (field.scrollTop !== 0) field.scrollTop = 0;
  };
  hold();
  field.addEventListener("scroll", hold, { passive: true });
  return () => field.removeEventListener("scroll", hold);
}

/** Calls `still` when the motion gate of `field`'s page leaves full motion while a growth runs: the
 *  app's switch (`data-cmux-motion`), the pane's (`data-agent-motion`, its zero tokens on the root's
 *  style) and Reduce Motion (ui/motion/motionMode.ts). Only while the field moves. */
function watchMotionGate(field: HTMLElement, still: () => void): () => void {
  const doc = field.ownerDocument;
  const check = () => {
    if (motionMode(doc) !== "full") still();
  };
  const stopRoot = observeRootAttributes(doc, ["data-cmux-motion", "data-agent-motion", "style"], check);
  const media = getMediaQuery(REDUCED_MOTION_QUERY, doc.defaultView);
  media?.addEventListener?.("change", check);
  return () => {
    stopRoot();
    media?.removeEventListener?.("change", check);
  };
}

/** The motion running on each field (`.acpmux-md-field`), read by caretInView. */
const moving = new WeakMap<HTMLElement, Motion>();

/** Whether `scroller`'s move holds its text on the bottom edge now: the caret's own reveal waits for
 *  it to land (the text is already where it lands). */
export function growthHoldsText(scroller: HTMLElement): boolean {
  const motion = moving.get(scroller);
  return motion !== undefined && !motion.reveal;
}

/** Keyframes and timing of a move from `from` to `to` px on `arm`, over at most `remaining` ms. */
function growthFrames(arm: FieldGrowthArm, from: number, to: number, remaining?: number) {
  const frame = (height: number): Keyframe => ({ height: `${height}px` });
  const spring = SPRINGS[arm];
  if (spring) {
    // The spring sampled as height keyframes (linearly interpolated), so every engine runs it the
    // same, with no `linear()` easing (WebKit before Safari 17.2 has none).
    const { durationMs, progress } = springCurve(spring);
    return {
      progress,
      keyframes: progress.map((value) => frame(from + (to - from) * value)),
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

type FieldGrowthState = {
  readonly presence: InlineAttachmentPresence;
  readonly lineBreak: boolean;
};

function fragmentHasLineBreak(content: Fragment): boolean {
  let found = false;
  content.descendants((node) => {
    if (found) return false;
    if (node.isText) {
      if (node.text?.includes("\n")) found = true;
      return false;
    }
    if (node.type.name === "hardbreak" || node.type.name === "hard_break" || node.isBlock) {
      found = true;
      return false;
    }
    return !node.isLeaf;
  });
  return found;
}

/** Whether `tr` structurally inserted or removed a line break (paragraph split/merge, list split,
 *  hard break, or code-block newline). These edits are guaranteed to change line count, so running
 *  the growth synchronously before layout avoids ResizeObserver post-layout lag and WebKit 1-frame
 *  snap-back under the composer hat while ordinary single-line typing keeps zero layout reads. */
function sliceHasLineBreak(slice: Slice): boolean {
  if (slice.openStart !== slice.openEnd) return true;
  let content = slice.content;
  let depth = slice.openStart;
  while (depth > 0 && content.childCount === 1) {
    content = content.firstChild!.content;
    depth -= 1;
  }
  return depth > 0 || fragmentHasLineBreak(content);
}

function transactionChangedLineBreak(tr: Transaction, oldDoc: ProseNode, nextDoc: ProseNode): boolean {
  if (!tr.docChanged) return false;
  if (nextDoc.childCount !== oldDoc.childCount) return true;
  for (let i = 0; i < tr.steps.length; i += 1) {
    const step = tr.steps[i]!;
    if (step instanceof ReplaceStep || step instanceof ReplaceAroundStep) {
      if (sliceHasLineBreak(step.slice)) return true;
      const before = tr.docs[i];
      if (step.from < step.to && before && sliceHasLineBreak(before.slice(step.from, step.to))) {
        return true;
      }
    }
  }
  return false;
}

/** The plugin. `external` is true while the field applies a value set from outside it. */
const fieldGrowthKey = new PluginKey<FieldGrowthState>("acpmux-field-growth");

export function fieldGrowth(external: () => boolean): Plugin {
  return new Plugin({
    key: fieldGrowthKey,
    state: {
      init: (_config, state) => ({
        presence: initInlineAttachmentPresence(state.doc),
        lineBreak: false,
      }),
      apply: (tr, prev, oldState, nextState) => ({
        presence: applyInlineAttachmentPresence(tr, prev.presence, nextState),
        lineBreak: transactionChangedLineBreak(tr, oldState.doc, nextState.doc),
      }),
    },
    view(view: EditorView) {
      // The arm is read once per editor.
      const arm = experimentArm(fieldGrowthMotion);
      let scroller: HTMLElement | null = null;
      // An edit at rest waits for the field's observer instead of reading layout in its task. The
      // observer delivers in the frame after the edit (after that frame's rAF callbacks), so the wait
      // ends in the rAF of the frame after it: a later resize (a window rewrap) is not an edit's growth.
      let editWaitingForResize = false;
      let editTimeline: number | undefined;
      let editWait = 0;
      const endEditWait = () => {
        editWaitingForResize = false;
        editTimeline = undefined;
        if (scroller) markGrowthPending(scroller, false);
        if (editWait) cancelAnimationFrame(editWait);
        editWait = 0;
      };
      // The height the field last drew at rest, kept as it changes for any reason (a rewrap, the
      // window's cap) by the field's own observer, which delivers after the edit that changes it.
      let shown = -1;
      // Shares the per-window ResizeObserver hub across tiles and field; tile entries are always
      // processed before the field entry in the same delivery so `shown` still holds pre-change height.
      let attachObserver: SharedResizeObserverHandle | undefined;
      const watchedTiles = new Set<Element>();
      // The tiles the text held at its last edit, so an edit that drops one is told apart from typing.
      let tileCount = 0;
      const tileSizes = new WeakMap<Element, { width: number; height: number }>();
      // A tile's own render (its draft's shape read, its picture's size on load, its loading tile turned
      // into its chip) changes its DOM with no edit and no render of the attachments' list to tell it.
      // Its mutations are delivered in a microtask after that commit, before the frame lays out, so the
      // move starts there from its first frame. The tiles' resize observer only sees it after layout,
      // when the frame already draws the end height. Watched only while the text holds a tile.
      const TILE_MUTATION_OPTIONS: MutationObserverInit = { subtree: true, childList: true, attributes: true };
      let tileMutations: MutationObserver | undefined;
      let stopVisibleSync: (() => void) | null = null;
      const clearVisibleSync = () => {
        if (!stopVisibleSync) return;
        stopVisibleSync();
        stopVisibleSync = null;
      };
      const deferVisibleSync = (field: HTMLElement) => {
        if (stopVisibleSync) return;
        stopVisibleSync = onPageVisibilityChange((hidden) => {
          if (hidden) return;
          const stop = stopVisibleSync;
          stopVisibleSync = null;
          stop?.();
          if (!field.isConnected || isPageHidden(field.ownerDocument)) return;
          const h = field.getBoundingClientRect().height;
          if (h > 0) shown = h;
          for (const tile of watchedTiles) {
            if (!tile.isConnected) continue;
            const { width, height } = tile.getBoundingClientRect();
            if (width > 0 || height > 0) tileSizes.set(tile, { width, height });
          }
        }, field.ownerDocument);
      };
      const tileDrew = () => {
        const ownerDoc = scroller?.ownerDocument ?? view.dom.ownerDocument;
        if (isPageHidden(ownerDoc)) {
          if (scroller) deferVisibleSync(scroller);
          return;
        }
        let changed = false;
        for (const tile of watchedTiles) {
          if (!tile.isConnected) continue;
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
        growsDown = motionToken(scroller, "--acpmux-field-grows", scroller.ownerDocument) === "down";
        if (isPageHidden(scroller.ownerDocument)) {
          shown = 0;
          deferVisibleSync(scroller);
        } else {
          shown = scroller.getBoundingClientRect().height;
        }
        const field = scroller;
        // Process tile entries before the field entry in every shared delivery batch so `shown` is
        // still the height drawn before the tile changed and the move starts from it in that frame.
        attachObserver = createSharedResizeBatchObserver((entries) => {
          if (isPageHidden(field.ownerDocument)) {
            endEditWait();
            deferVisibleSync(field);
            return;
          }
          clearVisibleSync();
          let changed = false;
          let fieldResized = false;
          for (const entry of entries) {
            if (entry.target === field) {
              fieldResized = true;
              continue;
            }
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
          if (!fieldResized || moving.has(field)) return;
          const measured = field.getBoundingClientRect().height;
          if (editWaitingForResize) {
            const startedAt = editTimeline;
            endEditWait();
            follow(measured, false, false, startedAt);
          } else {
            shown = measured;
          }
        });
        observeTiles();
        attachObserver.observe(field);
      };
      /** Watches the tiles the text holds now (observe is a no-op for one already watched). */
      const observeTiles = () => {
        if (!attachObserver) return;
        const tiles = view.dom.querySelectorAll("[data-inline-attachment]");
        const live = new Set<Element>(tiles);
        let removedAny = false;
        for (const prev of watchedTiles) {
          if (!live.has(prev)) {
            attachObserver.unobserve(prev);
            watchedTiles.delete(prev);
            removedAny = true;
          }
        }
        const added: Element[] = [];
        for (const tile of live) {
          if (watchedTiles.has(tile)) continue;
          // Its size when the text took it, read in the edit's own layout (follow read it just now): the
          // observer's first report comes a frame later, maybe after the tile already took its size.
          if (!tileSizes.has(tile)) {
            if (isPageHidden(scroller?.ownerDocument ?? view.dom.ownerDocument)) {
              if (scroller) deferVisibleSync(scroller);
            } else {
              const { width, height } = tile.getBoundingClientRect();
              tileSizes.set(tile, { width, height });
            }
          }
          watchedTiles.add(tile);
          attachObserver.observe(tile);
          added.push(tile);
        }
        // Scope the MutationObserver to the individual tile elements instead of `view.dom` so
        // ordinary typing mutations outside a tile never wake `tileDrew`.
        if (!watchedTiles.size) {
          if (tileMutations) {
            tileMutations.disconnect();
            tileMutations = undefined;
          }
        } else if (typeof MutationObserver === "function") {
          if (!tileMutations) {
            tileMutations = new MutationObserver(tileDrew);
            for (const tile of watchedTiles) tileMutations.observe(tile, TILE_MUTATION_OPTIONS);
          } else if (removedAny) {
            tileMutations.disconnect();
            for (const tile of watchedTiles) tileMutations.observe(tile, TILE_MUTATION_OPTIONS);
          } else {
            for (const tile of added) tileMutations.observe(tile, TILE_MUTATION_OPTIONS);
          }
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
        moving.delete(field);
        unsettle(field);
        motion.observer?.disconnect();
        motion.unwatch();
        motion.release();
        motion.animation.cancel();
      };
      /** Runs `motion` as `animation`, and lets the field rest when it ends. */
      const run = (field: HTMLElement, motion: Motion, animation: Animation) => {
        motion.animation = animation;
        const done = () => {
          if (moving.get(field) !== motion || motion.animation !== animation) return;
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
      let held: { field: HTMLElement; height: string; frame: number } | undefined;
      /** Drops the one-frame hold now, unless something else set the field's height since. */
      const dropHold = () => {
        const hold = held;
        if (!hold) return;
        held = undefined;
        cancelAnimationFrame(hold.frame);
        if (hold.field.style.height === hold.height) hold.field.style.removeProperty("height");
      };
      const holdFirstFrame = (field: HTMLElement, height: number) => {
        dropHold();
        field.style.height = `${height}px`;
        held = { field, height: field.style.height, frame: requestAnimationFrame(dropHold) };
      };
      const follow = (measuredTo?: number, tile = false, afterLayout = false, startOverride?: number) => {
        const field = scroller;
        if (!field) return;
        if (isPageHidden(field.ownerDocument)) {
          dropHold();
          land(field);
          deferVisibleSync(field);
          return;
        }
        clearVisibleSync();
        const running = moving.get(field);
        // Where the field is drawn now: mid-motion, the motion's height this frame.
        const from = running ? field.getBoundingClientRect().height : shown;
        // A hold from an earlier call is drawn in `from`; every read of the field's natural height below
        // must not see it (it read as the end height, and a clear landed on the tall one).
        dropHold();
        // Its natural height, with no motion on it. Taller for that read, the field would clamp its
        // scroll to the taller box's end: the scroll it draws with is kept.
        if (running?.ridden) {
          // A collapse the transcript plays on the send's clock: a call that ends where it lands (a second
          // transaction of the clear) leaves it riding. Replayed on its own clock it drew the tall field
          // again during the rows' glide and collapsed after them. Read with its effect off, kept paused.
          const effect = running.animation.effect;
          running.animation.effect = null;
          const natural = measuredTo ?? field.getBoundingClientRect().height;
          running.animation.effect = effect;
          if (Math.abs(natural - running.to) < 0.5) return;
        }
        const started = running?.animation.startTime ?? null;
        const scrolled = field.scrollTop;
        running?.animation.cancel();
        const to = measuredTo ?? field.getBoundingClientRect().height;
        shown = to;
        const readScale = () => {
          const computed = field.ownerDocument?.defaultView?.getComputedStyle?.(field);
          const cssHeight = computed ? Number.parseFloat(computed.height) : 0;
          return cssHeight > 0 && to > 0 ? to / cssHeight : 1;
        };
        const outside = external();
        const full = arm !== "instant" && motionMode(field.ownerDocument) === "full";
        const moves = full && !outside;
        if (running && moves && Math.abs(to - running.to) < 0.5) {
          const scale = afterLayout ? readScale() : 1;
          const again = field.animate(running.keyframes, running.timing);
          if (started !== null) again.startTime = started;
          field.scrollTop = running.reveal ? scrolled : running.holdsTop ? 0 : field.scrollHeight - field.clientHeight;
          run(field, running, again);
          if (afterLayout) holdFirstFrame(field, from / scale);
          return;
        }
        if (running) land(field);
        if (from < 0 || Math.abs(to - from) < 0.5) return;
        if (!moves && !(full && outside && to < from)) return;
        const scale = readScale();
        const capped = field.scrollHeight > field.clientHeight + 1;
        const reveal = capped || (running?.reveal ?? false);
        const holdsTop = growsDown || to < from;
        const tileMove = tile || (running?.tile ?? false);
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
        // Started now on the document's clock, not left pending: WebKit holds a pending animation a
        // few frames, which the rows' move (VirtualTranscript) would run ahead of. A retarget moves
        // on in the next frame from where the field is drawn.
        const timeline = field.ownerDocument.timeline?.currentTime;
        if (typeof timeline === "number") {
          const start =
            startOverride !== undefined && startOverride <= timeline && timeline - startOverride <= 20
              ? startOverride
              : timeline;
          animation.startTime = start;
        }
        if (running && reveal) field.scrollTop = scrolled;
        // The text rewrapped meanwhile (the actions beside it changed width): move to its height. Its
        // first call is the observation starting, with nothing changed.
        let observed = hasDeliveredInitialResize(view.dom);
        const observer =
          typeof ResizeObserver === "function"
            ? createSharedResizeObserver(() => {
                if (isPageHidden(field.ownerDocument)) return;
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
          keyframes,
          timing,
          to,
          end: now + duration,
          reveal,
          holdsTop,
          tile: tileMove,
          observer,
          unwatch: watchMotionGate(field, () => land(field)),
          // The text fits the height it lands on: a growth holds its end on the bottom edge by the scroll,
          // which reaches 0 as the field lands; a shrink (and New Tab's growth) holds it on the top.
          release: reveal ? () => {} : holdsTop ? holdTop(field) : holdBottom(field),
        };
        moving.set(field, motion);
        // Read at the end height above: the text fits the field it lands on, so no thumb meanwhile.
        field.toggleAttribute(SETTLING_SCROLLER_ATTRIBUTE, !capped);
        // A mark the edit's own frame left (the draft a line over the motion's height, composerScrollLane.ts
        // flashThumbOnLength, told before this) is the motion's too: the draft fits where it lands.
        if (!capped) unmarkScrolling(field);
        run(field, motion, animation);
        if (afterLayout) holdFirstFrame(field, from / scale);
        observer?.observe(view.dom);
        // The transcript takes the end height into its room now and moves its rows on this curve.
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
          const pluginState = fieldGrowthKey.getState(next.state);
          const presence = pluginState?.presence;
          const lineBreakEdit = pluginState?.lineBreak === true;
          let tileChanged = false;
          if (!presence?.active || presence.dirty || presence.hasInline || tileCount > 0) {
            const tiles = view.dom.querySelectorAll("[data-inline-attachment]");
            tileChanged = tiles.length !== tileCount;
            for (const tile of tiles) if (!tileSizes.has(tile)) tileChanged = true;
            tileCount = tiles.length;
          }
          const newTile = attachObserver !== undefined && tileChanged;
          // Structural newline edits (Shift+Enter, block/list split, hard break, Backspace merging
          // lines) always change line count; start their motion synchronously before layout so WebKit
          // never paints a post-layout snap-back or holds the composer hat behind the moved text.
          // Keep the synchronous path for engines without ResizeObserver; ordinary single-line edits
          // still defer to the observer so stable-height typing performs zero layout reads.
          const immediate =
            newTile ||
            lineBreakEdit ||
            external() ||
            moving.has(scroller!) ||
            attachObserver === undefined ||
            typeof requestAnimationFrame !== "function";
          if (immediate) {
            endEditWait();
            follow(undefined, newTile);
            observeTiles();
            return;
          }
          // A stable-height key must not synchronously read layout. If this edit wraps or unwraps
          // the field, its observer delivers the measured end height before paint and starts the
          // same growth motion from `shown`.
          // A timeout here would run before the frame's observers in a busy event loop and drop the
          // growth's motion; the wait is counted in frames instead.
          endEditWait();
          if (isPageHidden(scroller!.ownerDocument)) {
            deferVisibleSync(scroller!);
            return;
          }
          const editNow = scroller!.ownerDocument.timeline?.currentTime;
          editTimeline = typeof editNow === "number" ? editNow : undefined;
          editWaitingForResize = true;
          markGrowthPending(scroller!, true);
          editWait = requestAnimationFrame(() => {
            editWait = requestAnimationFrame(endEditWait);
          });
        },
        destroy() {
          view.dom.removeEventListener(TILE_SHAPE_EVENT, shaped);
          clearVisibleSync();
          attachObserver?.disconnect();
          watchedTiles.clear();
          tileMutations?.disconnect();
          endEditWait();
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
