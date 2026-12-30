// The runtime half of the layout-motion detector: in every build but Release, the page judges what moves
// against the contract (schemas/layout-motion/contract.json) while it runs, and records each undeclared move
// (its surface, how far, what was declared then) where a person's report can be matched to it: the flicker
// ring as `layout-undeclared`, and the console on a dev page. Leo, 2026-11-18: "the things that move we only
// expect at certain times".
//
// It costs nothing at rest: a DOM change, a resize, a scroll or a browser layout-shift entry arms a burst that
// samples the tracked boxes every frame until they hold still for `QUIET_FRAMES` (or `CAP_MS` pass), then
// judges the burst (motionJudge.ts) and disarms. A person's own acts declare their moves as they happen: a
// wheel or a scroll key is a user scroll, a window resize a resize, a press, a key, a drop or a paste opens
// what it targets (and a menu, and the composer's growth). Everything else must be declared by the code that
// moves it (`declareMove`) - including a scroll the layout writes itself, which fires the same native `scroll`
// event as the reader's and is only `user-scroll` when the reader's own input just caused it.
import { observeRootAttributes } from "../ui/rootAttributeObserver";
import { PAGE_HIDDEN_ATTRIBUTE } from "../ui/spinnerClock";
import { isPageHidden } from "../ui/visibleInterval";
import { MEDIA_SELECTOR, sampleBoxes } from "./boxSample";
import { declareMove, openDeclarations, type MotionEvent } from "./motionContract";
import { judgeMotion, type JudgeFrame, type UndeclaredMove } from "./motionJudge";

/** Frames the boxes must hold still before a burst ends. */
const QUIET_FRAMES = 10;
/** The longest burst: a page that never holds still is judged in slices. */
const CAP_MS = 3000;
/** How long a person's act declares its moves after it happens. */
const ACT_MS = 500;
/** How long after a reader's own input the scroll it caused is still that input's. A wheel, a key, a
 *  press on a jump button or a drag of the scrollbar moves the offset in the frames that follow it,
 *  and a fling keeps sending input while it runs; past this, nothing the reader did is still moving
 *  the view. */
const INPUT_MS = 500;
/** Undeclared moves kept for `report()`. */
const KEEP = 50;
const ACTS_CAP = 32;
const PASSIVE_ONLY: AddEventListenerOptions = { passive: true };
const CAPTURE_PASSIVE: AddEventListenerOptions = { capture: true, passive: true };
const CAPTURE_ONLY: EventListenerOptions = { capture: true };
const MUTATION_OPTS: MutationObserverInit = { subtree: true, childList: true, attributes: true, characterData: true };
const LAYOUT_SHIFT_OPTS: PerformanceObserverInit = { type: "layout-shift", buffered: false };
const HIDDEN_ATTRS = [PAGE_HIDDEN_ATTRIBUTE];
const EMPTY_ELEMENTS: Element[] = [];

export type MotionAudit = { stop(): void; report(): UndeclaredMove[] };

export function startMotionAudit(win: Window, record: (move: UndeclaredMove) => void): MotionAudit {
  const doc = win.document;
  const keptRing: (UndeclaredMove | undefined)[] = [];
  let keptHead = 0;
  let keptCount = 0;
  let frames: JudgeFrame[] = [];
  let handle = 0;
  let started = 0;
  let quiet = 0;
  let stopped = false;
  const actsRing: ((() => void) | undefined)[] = [];
  let actsHead = 0;
  let actsCount = 0;

  const act = (event: MotionEvent, targets?: Element[]) => {
    const end = declareMove(
      targets ? { event, scope: "targets", targets, by: "person" } : { event, scope: "all", by: "person" },
      { ms: ACT_MS },
    );
    const evicted = actsCount >= ACTS_CAP ? actsRing[actsHead] : undefined;
    actsRing[actsHead] = end;
    actsHead = (actsHead + 1) % ACTS_CAP;
    if (actsCount < ACTS_CAP) actsCount += 1;
    evicted?.();
  };

  const read = () => {
    const open = openDeclarations();
    const targets: Element[] = [];
    const declared: JudgeFrame["declared"][number][] = [];
    for (let i = 0; i < open.length; i += 1) {
      const declaration = open[i]!;
      const declTargets = declaration.targets;
      if (declTargets) {
        for (let t = 0; t < declTargets.length; t += 1) targets.push(declTargets[t]!);
      }
      declared.push({
        key: declaration.key,
        event: declaration.event,
        scope: declaration.scope,
        once: declaration.once,
        strict: declaration.strict,
        by: declaration.by,
      });
    }
    const mediaNodes = doc.querySelectorAll(MEDIA_SELECTOR);
    const media = mediaNodes.length > 0 ? Array.from(mediaNodes) : EMPTY_ELEMENTS;
    const samples = sampleBoxes(doc, targets, media);
    frames.push({ samples, declared });
  };

  const still = (a: JudgeFrame | undefined, b: JudgeFrame | undefined) => {
    if (!a || !b || a.samples.size !== b.samples.size) return false;
    for (const [id, sample] of b.samples) {
      const was = a.samples.get(id);
      if (!was) return false;
      if (
        Math.abs(was.box.x - sample.box.x) > 0.5 ||
        Math.abs(was.box.y - sample.box.y) > 0.5 ||
        Math.abs(was.box.width - sample.box.width) > 0.5 ||
        Math.abs(was.box.height - sample.box.height) > 0.5
      )
        return false;
    }
    return true;
  };

  // Each frame is read once it has drawn (after its layout and ResizeObserver passes): a read in the
  // frame callback itself saw a resized page's rows rewrapped but not yet placed, which no frame paints. A
  // resize that lands between the frame and its read shows that same unplaced state: the read waits a frame.
  const drawn = new MessageChannel();
  let drewAt = "";
  const viewportNow = () => `${win.innerWidth}x${win.innerHeight}`;
  const tick = () => {
    drewAt = viewportNow();
    handle = -1;
    drawn.port2.postMessage(0);
  };
  drawn.port1.onmessage = () => {
    handle = 0;
    if (stopped) return;
    if (viewportNow() !== drewAt) {
      handle = win.requestAnimationFrame(tick);
      return;
    }
    read();
    quiet = frames.length >= 2 && still(frames[frames.length - 2], frames[frames.length - 1]) ? quiet + 1 : 0;
    if (quiet >= QUIET_FRAMES || win.performance.now() - started > CAP_MS) {
      const verdict = judgeMotion(frames);
      for (let i = 0; i < verdict.moves.length; i += 1) {
        const move = verdict.moves[i]!;
        record(move);
        keptRing[keptHead] = move;
        keptHead = (keptHead + 1) % KEEP;
        if (keptCount < KEEP) keptCount += 1;
      }
      // The next burst starts from where this one ended: its last frames have rested.
      frames = frames.slice(-3);
      return;
    }
    handle = win.requestAnimationFrame(tick);
  };

  const arm = () => {
    if (stopped || handle || isPageHidden(doc)) return;
    started = win.performance.now();
    quiet = 0;
    handle = win.requestAnimationFrame(tick);
  };

  const mutations = new MutationObserver(arm);
  mutations.observe(doc.documentElement, MUTATION_OPTS);
  const onResize = () => {
    act("resize");
    arm();
  };
  // A native `scroll` event says the offset changed, not who changed it: every programmatic write
  // (VirtualTranscript's follow settle `settleFollowBottomAt`, a jump, Find, a link to a row) fires the
  // same event as a wheel. `user-scroll` is the contract's event for *the person* scrolling, and its
  // `scope: "all"` covers every box in the scroller, so opening it for a scroll the layout itself wrote
  // excused every row of the transcript for `ACT_MS` - including a fold's upward jump, the move this
  // audit exists to catch (Leo, ask-2447b44f40: "mathematically, all of these should be flaggable").
  // So only a scroll the reader's own input just caused is `user-scroll`; a layout-driven one must be
  // declared by the code that moved the view, like any other move it means.
  let inputAt = Number.NEGATIVE_INFINITY;
  const noteInput = () => {
    inputAt = win.performance.now();
  };
  const onScroll = () => {
    if (win.performance.now() - inputAt <= INPUT_MS) act("user-scroll");
    arm();
  };
  const onInput = () => {
    noteInput();
    onScroll();
  };
  // A drag of the scrollbar (or a touch drag) keeps the offset moving with no further press: its moves
  // are the reader's while a button or a finger is down.
  const onDrag = (event: Event) => {
    if (!("buttons" in event) || (event as PointerEvent).buttons !== 0) noteInput();
  };
  const onPress = (event: Event) => {
    noteInput();
    const target = event.target instanceof Element ? event.target : undefined;
    if (target) act("expand", [target]);
    act("menu");
    act("composer-growth");
    arm();
  };
  const onVisible = () => {
    // A page that comes back may be laid out again at its new size: the frames before it hid say nothing.
    frames = [];
    arm();
  };
  win.addEventListener("resize", onResize, PASSIVE_ONLY);
  win.addEventListener("wheel", onInput, CAPTURE_PASSIVE);
  win.addEventListener("scroll", onScroll, CAPTURE_PASSIVE);
  win.addEventListener("pointermove", onDrag, CAPTURE_PASSIVE);
  win.addEventListener("touchmove", onDrag, CAPTURE_PASSIVE);
  win.addEventListener("pointerdown", onPress, CAPTURE_PASSIVE);
  win.addEventListener("keydown", onPress, CAPTURE_PASSIVE);
  // A drop or a paste is the person's act too: what it adds (an attachment's chip) grows the composer.
  win.addEventListener("drop", onPress, CAPTURE_PASSIVE);
  win.addEventListener("paste", onPress, CAPTURE_PASSIVE);
  doc.addEventListener("visibilitychange", onVisible);
  const stopHidden = observeRootAttributes(doc, HIDDEN_ATTRS, onVisible);
  let shifts: PerformanceObserver | undefined;
  try {
    if (
      typeof PerformanceObserver !== "undefined" &&
      PerformanceObserver.supportedEntryTypes?.includes("layout-shift")
    ) {
      const observer = new PerformanceObserver(arm);
      observer.observe(LAYOUT_SHIFT_OPTS);
      shifts = observer;
    }
  } catch {
    shifts = undefined;
  }
  // The page at rest as the audit starts; after that only frames that drew are read (a read inside a
  // resize or mutation sees its layout before the page placed it).
  read();
  arm();

  return {
    stop() {
      stopped = true;
      if (handle > 0) win.cancelAnimationFrame(handle);
      drawn.port1.close();
      mutations.disconnect();
      shifts?.disconnect();
      const actStart = (actsHead - actsCount + ACTS_CAP) % ACTS_CAP;
      for (let i = 0; i < actsCount; i += 1) {
        const idx = (actStart + i) % ACTS_CAP;
        const end = actsRing[idx];
        actsRing[idx] = undefined;
        end?.();
      }
      actsHead = 0;
      actsCount = 0;
      win.removeEventListener("resize", onResize);
      win.removeEventListener("wheel", onInput, CAPTURE_ONLY);
      win.removeEventListener("scroll", onScroll, CAPTURE_ONLY);
      win.removeEventListener("pointermove", onDrag, CAPTURE_ONLY);
      win.removeEventListener("touchmove", onDrag, CAPTURE_ONLY);
      win.removeEventListener("pointerdown", onPress, CAPTURE_ONLY);
      win.removeEventListener("keydown", onPress, CAPTURE_ONLY);
      win.removeEventListener("drop", onPress, CAPTURE_ONLY);
      win.removeEventListener("paste", onPress, CAPTURE_ONLY);
      stopHidden();
      doc.removeEventListener("visibilitychange", onVisible);
    },
    report: () => {
      if (keptCount === 0) return [];
      const out: UndeclaredMove[] = [];
      const start = (keptHead - keptCount + KEEP) % KEEP;
      for (let i = 0; i < keptCount; i += 1) {
        out.push(keptRing[(start + i) % KEEP]!);
      }
      return out;
    },
  };
}
