// Long prompts on centered New Tab templates (Minimal, Composer) lift the composer upward once its
// bottom approaches the viewport's bottom reserve, keeping comfortable room below the card so the
// suggestions popover stays anchored underneath instead of flipping over the composer.
//
// Short and medium prompts stay untouched at their resting position (zero shift on load, typing,
// images, or notices). When the prompt field grows or shrinks on its spring (composer/fieldGrowth.ts),
// this rides `FIELD_GROWTH_EVENT` on the exact same curve, duration and startTime so the top lift,
// field height, below-composer siblings and portaled suggestions popover move as one rigid motion
// with zero overshoot, zero bottom bounce on single-line wraps, and zero ResizeObserver loops.
import { useCallback, useLayoutEffect, useMemo, useRef } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";
import { declareMove } from "../../../layout/motionContract";
import { MOTION_SPRINGS, springCurve } from "../../../files-panel-motion";
import { motionMode } from "../../../ui/motion/motionMode";
import { FIELD_GROWTH_EVENT, type FieldGrowthEvent, growthPendingIn } from "../composer/fieldGrowthEvent";

/** Minimum breathing room kept under the composer box at 1x zoom (fits gap + suggestions + air). */
export const COMPOSER_LIFT_MIN_RESERVE_PX = 108;
/** Maximum bottom reserve on tall panes at 1x zoom. */
export const COMPOSER_LIFT_MAX_RESERVE_PX = 220;
/** Share of viewport height reserved below a tall composer between the min and max floors. */
export const COMPOSER_LIFT_RESERVE_RATIO = 0.22;
/** Minimum top padding kept on `.nt-screen` when lifting (matches screen.css `max(32px, ...)`). */
export const COMPOSER_LIFT_MIN_PAD_TOP_PX = 32;

const DEFAULT_LINE_PX = 21;
const LIFT_EPSILON_PX = 0.5;

export type ComposerLiftInput = {
  screenHeight: number;
  restPadTop: number;
  minPadTop: number;
  restRoomHeight: number;
  restComposerTop: number;
  composerHeight: number;
  zoom: number;
};

export type ComposerLiftResult = {
  padLift: number;
  roomLift: number;
  totalLift: number;
};

const roundPx = (value: number) => Math.round(value * 100) / 100;

/**
 * Pure geometry for the centered New Tab composer lift: returns how many pixels to reclaim from
 * `.nt-screen`'s top padding and (only after padding hits its 32 px floor) from the empty
 * `.nt-composer-room` spacer. Returns all zeros until the unlifted composer encroaches on the
 * bottom reserve.
 */
export function computeComposerLift(input: ComposerLiftInput): ComposerLiftResult {
  const { screenHeight, restPadTop, minPadTop, restRoomHeight, restComposerTop, composerHeight, zoom } = input;
  if (!(screenHeight > 0) || !(composerHeight > 0)) {
    return { padLift: 0, roomLift: 0, totalLift: 0 };
  }
  const scale = Number.isFinite(zoom) && zoom > 0 ? zoom : 1;
  const reserve = Math.max(
    COMPOSER_LIFT_MIN_RESERVE_PX * scale,
    Math.min(COMPOSER_LIFT_MAX_RESERVE_PX * scale, screenHeight * COMPOSER_LIFT_RESERVE_RATIO),
  );
  const restBottomSpace = screenHeight - (restComposerTop + composerHeight);
  const wanted = Math.max(0, reserve - restBottomSpace);
  if (wanted <= LIFT_EPSILON_PX) {
    return { padLift: 0, roomLift: 0, totalLift: 0 };
  }
  const maxPadLift = Math.max(0, restPadTop - minPadTop);
  const maxRoomLift = Math.max(0, restRoomHeight);
  const totalLift = Math.min(wanted, maxPadLift + maxRoomLift);
  const padLift = Math.min(totalLift, maxPadLift);
  const roomLift = Math.max(0, totalLift - padLift);
  return {
    padLift: roundPx(padLift),
    roomLift: roundPx(roomLift),
    totalLift: roundPx(totalLift),
  };
}

function readZoom(composer: HTMLElement): number {
  const raw = Number.parseFloat(getComputedStyle(composer).getPropertyValue("--cmux-composer-zoom"));
  return Number.isFinite(raw) && raw > 0 ? raw : 1;
}

function readLineHeightPx(composer: HTMLElement, zoom: number): number {
  const field = composer.querySelector<HTMLElement>(".nt-field");
  if (!field) return DEFAULT_LINE_PX * zoom;
  const lh = Number.parseFloat(getComputedStyle(field).lineHeight);
  return Number.isFinite(lh) && lh > 0 ? lh * zoom : DEFAULT_LINE_PX * zoom;
}

function liftKeyframes(progress: readonly number[] | undefined, cssDelta: number): Keyframe[] {
  const steps = progress ?? [0, 1];
  return steps.map((value) => ({ transform: `translateY(${cssDelta * (1 - value)}px)` }));
}

/// `view` is the screen's own window (`ownerDocument.defaultView`), whose `HTMLElement` its nodes are made from.
type View = Window & typeof globalThis;

function readActualPadLift(screen: HTMLElement, composer: HTMLElement, zoom: number, view: View): number {
  const firstChild = screen.firstElementChild instanceof view.HTMLElement ? screen.firstElementChild : null;
  if (!firstChild) return 0;
  const rawMarginTop = Number.parseFloat(view.getComputedStyle(firstChild).marginTop) || 0;
  // When `.nt-composer` itself is `:first-child` (template="composer" without `props.above`), its
  // computed `margin-top` is in zoomed CSS pixels, so convert back to screen pixels.
  const childScale = firstChild === composer ? zoom : 1;
  return Math.max(0, -rawMarginTop * childScale);
}

function collectVisibleSiblings(composer: HTMLElement, view: View): HTMLElement[] {
  const found: HTMLElement[] = [];
  for (let sibling = composer.nextElementSibling; sibling; sibling = sibling.nextElementSibling) {
    if (!(sibling instanceof view.HTMLElement)) continue;
    // Wrappers like `.nt-player-host` use `display: contents` and have a 0 px box; collect their
    // visible children so they glide with the composer too.
    if (view.getComputedStyle(sibling).display === "contents") {
      for (const child of sibling.children) {
        if (child instanceof view.HTMLElement && child.getBoundingClientRect().height > 0) {
          found.push(child);
        }
      }
    } else if (sibling.getBoundingClientRect().height > 0) {
      found.push(sibling);
    }
  }
  return found;
}

type PendingFieldGrowth = {
  field: HTMLElement;
  to: number;
  animation: Animation;
};

type ActiveLift = {
  /** The composer's own FLIP animation (or the field's growth animation when composer top didn't move). */
  clock: Animation;
  composerAnimation?: Animation;
  fieldAnimation?: Animation;
  animations: Animation[];
  popoverAnimation?: Animation;
  /** The prompt field whose height is animating, and its end height in screen px (when riding fieldGrowth). */
  field?: HTMLElement;
  fieldTo?: number;
  deltaBottomScreenPx: number;
  layoutOffsetInScreen: number;
  progress: readonly number[] | undefined;
  duration: number;
  easing: string;
  startTime: CSSNumberish | null;
  zoom: number;
  endDeclaration: () => void;
};

export type ComposerLiftController = {
  /** Ensures `--nt-composer-lift` matches the current DOM before anchor measurement. */
  sync(): void;
  /** Current transient FLIP vertical offset of `.nt-composer` in viewport CSS px (0 at rest). */
  liveOffsetY(): number;
  /** Remaining height `.nt-field` has yet to grow during an active fieldGrowth spring (0 at rest). */
  remainingGrowthY(): number;
  /** Syncs a newly mounted `.nt-popover` to any in-flight lift animation. */
  attachPopover(popover: HTMLElement | null): void;
};

/**
 * Manages the upward lift of `.nt-composer` on centered New Tab screens (`minimal`, `composer`)
 * when a prompt grows near the bottom of the viewport.
 */
export function useComposerLift(
  screen: HTMLElement | null,
  composer: HTMLElement | null,
  enabled: boolean,
): ComposerLiftController {
  const popoverRef = useRef<HTMLElement | null>(null);
  const activeRef = useRef<ActiveLift | null>(null);
  const pendingGrowthRef = useRef<PendingFieldGrowth | null>(null);
  const stateRef = useRef({
    initialized: false,
    padLift: 0,
    roomLift: 0,
    lastScreenWidth: 0,
    lastScreenHeight: 0,
    lastComposerHeight: 0,
  });

  const cancelActive = useCallback(() => {
    const active = activeRef.current;
    if (!active) return;
    activeRef.current = null;
    for (const anim of active.animations) {
      try {
        anim.cancel();
      } catch {
        // Animation already finished or element disconnected.
      }
    }
    if (active.popoverAnimation) {
      try {
        active.popoverAnimation.cancel();
      } catch {
        // Popover already disconnected.
      }
    }
    active.endDeclaration();
  }, []);

  const syncPopoverToActive = useCallback((popover: HTMLElement | null) => {
    const active = activeRef.current;
    if (!popover || !active || active.clock.playState !== "running") return;
    if (Math.abs(active.deltaBottomScreenPx) < LIFT_EPSILON_PX) return;
    if (typeof popover.animate !== "function") return;
    if (active.popoverAnimation) {
      try {
        active.popoverAnimation.cancel();
      } catch {
        // Ignore already-finished animation.
      }
    }
    const cssDelta = active.deltaBottomScreenPx / active.zoom;
    const anim = popover.animate(liftKeyframes(active.progress, cssDelta), {
      duration: active.duration,
      easing: active.easing,
    });
    if (active.startTime !== null) {
      anim.startTime = active.startTime;
    } else if (active.clock.currentTime !== null) {
      anim.currentTime = active.clock.currentTime;
    }
    active.popoverAnimation = anim;
  }, []);

  const syncRef = useRef<() => void>(() => undefined);

  useLayoutEffect(() => {
    if (!screen || !composer || !enabled) {
      pendingGrowthRef.current = null;
      cancelActive();
      if (screen) {
        screen.style.removeProperty("--nt-composer-lift");
        screen.style.removeProperty("--nt-room-lift");
      }
      stateRef.current = {
        initialized: false,
        padLift: 0,
        roomLift: 0,
        lastScreenWidth: 0,
        lastScreenHeight: 0,
        lastComposerHeight: 0,
      };
      syncRef.current = () => undefined;
      return;
    }

    const view = screen.ownerDocument.defaultView;
    if (!view) return;

    let disposed = false;
    let growthSeq = 0;
    let growthQueued = false;
    let skippedResize = false;

    const readGeometry = (remainingFieldGrowth = 0) => {
      const screenHeight = screen.clientHeight;
      const screenRect = screen.getBoundingClientRect();
      const composerRect = composer.getBoundingClientRect();
      const box = composer.querySelector<HTMLElement>(":scope > .nt-box") ?? composer;
      const boxRect = box.getBoundingClientRect();
      const prevVisualTop = composerRect.top;
      const prevVisualBottom = boxRect.bottom;
      const active = activeRef.current;
      const liveOffset =
        active?.composerAnimation && active.composerAnimation.playState === "running"
          ? prevVisualTop - (screenRect.top - screen.scrollTop + active.layoutOffsetInScreen)
          : 0;

      const zoom = readZoom(composer);
      const screenStyle = view.getComputedStyle(screen);
      const restPadTop = Number.parseFloat(screenStyle.paddingTop) || 0;
      const actualPadLift = readActualPadLift(screen, composer, zoom, view);

      const room = screen.querySelector<HTMLElement>(":scope > .nt-composer-room");
      let restRoomHeight = 0;
      let actualRoomLift = 0;
      if (room) {
        const roomStyle = view.getComputedStyle(room);
        const currentRoomHeight = room.getBoundingClientRect().height;
        const rawRestRoom = Number.parseFloat(roomStyle.getPropertyValue("--nt-rest-room"));
        restRoomHeight =
          Number.isFinite(rawRestRoom) && rawRestRoom > 0 ? rawRestRoom : currentRoomHeight + stateRef.current.roomLift;
        actualRoomLift = Math.max(0, restRoomHeight - currentRoomHeight);
      }

      const currentLayoutTopInScreen = prevVisualTop - liveOffset - screenRect.top + screen.scrollTop;
      const restComposerTop = currentLayoutTopInScreen + actualPadLift + actualRoomLift;
      const targetComposerHeight = Math.max(0, composerRect.height + remainingFieldGrowth);

      return {
        screenHeight,
        screenRect,
        box,
        prevVisualTop,
        prevVisualBottom,
        restPadTop,
        restRoomHeight,
        restComposerTop,
        targetComposerHeight,
        zoom,
      };
    };

    const writeLift = (padLift: number, roomLift: number) => {
      if (padLift > 0) screen.style.setProperty("--nt-composer-lift", `${padLift}px`);
      else screen.style.removeProperty("--nt-composer-lift");
      if (roomLift > 0) screen.style.setProperty("--nt-room-lift", `${roomLift}px`);
      else screen.style.removeProperty("--nt-room-lift");
    };

    const startLiftMotion = (options: {
      prevVisualTop: number;
      prevVisualBottom: number;
      prevAboveTop: number | undefined;
      aboveRoom: HTMLElement | null;
      box: HTMLElement;
      zoom: number;
      remainingFieldGrowth: number;
      field?: HTMLElement;
      fieldTo?: number;
      fieldAnimation?: Animation;
      progress?: readonly number[];
      duration: number;
      easing: string;
      startTime: CSSNumberish | null;
    }) => {
      const nextScreenRect = screen.getBoundingClientRect();
      const nextComposerTop = composer.getBoundingClientRect().top;
      const nextBoxBottom = options.box.getBoundingClientRect().bottom + options.remainingFieldGrowth;
      const deltaTop = options.prevVisualTop - nextComposerTop;
      const deltaBottom = options.prevVisualBottom - nextBoxBottom;

      const hasTopMove = Math.abs(deltaTop) >= LIFT_EPSILON_PX;
      const hasBottomMove = Math.abs(deltaBottom) >= LIFT_EPSILON_PX;
      if (!hasTopMove && !options.fieldAnimation) return;
      if (!hasTopMove && !hasBottomMove) return;

      const targets: HTMLElement[] = [];
      if (hasTopMove) {
        targets.push(composer);
        if (options.aboveRoom && options.prevAboveTop !== undefined) {
          const aboveDelta = options.prevAboveTop - options.aboveRoom.getBoundingClientRect().top;
          if (Math.abs(aboveDelta) >= LIFT_EPSILON_PX) targets.push(options.aboveRoom);
        }
        targets.push(...collectVisibleSiblings(composer, view));
      }

      const endDeclaration = declareMove(
        {
          event: "composer-growth",
          scope: "targets",
          targets: targets.length ? targets : [composer],
          by: "newtab-composer-lift",
        },
        { ms: options.duration + 60 },
      );

      const animations: Animation[] = [];
      let composerAnimation: Animation | undefined;
      if (hasTopMove && typeof composer.animate === "function") {
        for (const target of targets) {
          const targetZoom = target === composer ? options.zoom : 1;
          const targetDelta =
            target === options.aboveRoom && options.prevAboveTop !== undefined
              ? options.prevAboveTop - target.getBoundingClientRect().top
              : deltaTop;
          const anim = target.animate(liftKeyframes(options.progress, targetDelta / targetZoom), {
            duration: options.duration,
            easing: options.easing,
          });
          if (options.startTime !== null) anim.startTime = options.startTime;
          animations.push(anim);
          if (target === composer) composerAnimation = anim;
        }
      }

      const clock = composerAnimation ?? options.fieldAnimation;
      if (!clock) {
        endDeclaration();
        return;
      }

      const entry: ActiveLift = {
        clock,
        ...(composerAnimation ? { composerAnimation } : {}),
        ...(options.fieldAnimation ? { fieldAnimation: options.fieldAnimation } : {}),
        animations,
        ...(options.field ? { field: options.field, fieldTo: options.fieldTo } : {}),
        deltaBottomScreenPx: deltaBottom,
        layoutOffsetInScreen: nextComposerTop - nextScreenRect.top + screen.scrollTop,
        progress: options.progress,
        duration: options.duration,
        easing: options.easing,
        startTime: options.startTime ?? clock.startTime,
        zoom: options.zoom,
        endDeclaration,
      };
      activeRef.current = entry;

      syncPopoverToActive(popoverRef.current);

      const cleanup = () => {
        if (activeRef.current !== entry) return;
        activeRef.current = null;
        entry.endDeclaration();
        if (!disposed && skippedResize) {
          skippedResize = false;
          applyFromLayout(true);
        }
      };
      clock.addEventListener("finish", cleanup, { once: true });
      clock.addEventListener("cancel", cleanup, { once: true });

      // If `fieldGrowth` cancels mid-motion (outside clear, motion-gate off), cancel our lift
      // immediately and reconcile with the field's landed height so lift never sticks.
      if (options.fieldAnimation && options.fieldAnimation !== clock) {
        const onFieldCancel = () => {
          if (activeRef.current !== entry || disposed) return;
          cancelActive();
          skippedResize = false;
          applyFromLayout(true);
        };
        options.fieldAnimation.addEventListener("cancel", onFieldCancel, { once: true });
      }
    };

    let stopVisibleSync: (() => void) | null = null;
    const deferUntilVisible = () => {
      if (disposed || stopVisibleSync) return;
      stopVisibleSync = onPageVisibilityChange((hidden) => {
        if (hidden || disposed) return;
        const stop = stopVisibleSync;
        stopVisibleSync = null;
        stop?.();
        applyFromLayout(true);
      }, screen.ownerDocument);
    };
    const clearVisibleSync = () => {
      if (!stopVisibleSync) return;
      stopVisibleSync();
      stopVisibleSync = null;
    };

    /** Handles `FIELD_GROWTH_EVENT` so the upward lift rides the field's exact spring and clock. */
    const onFieldGrowth = (event: Event) => {
      if (disposed) return;
      if (isPageHidden(screen.ownerDocument)) {
        deferUntilVisible();
        return;
      }
      const { detail, target } = event as FieldGrowthEvent;
      if (!(target instanceof view.HTMLElement)) return;
      // Outside value changes (e.g. send clear) land immediately unless claimed; resize observer handles them.
      if (detail.outside) return;

      // Publish pending growth synchronously so Floating UI's ResizeObserver (running before the
      // microtask below) still receives the destination rect and never flips or misplaces the popover.
      const pending: PendingFieldGrowth = { field: target, to: detail.to, animation: detail.animation };
      pendingGrowthRef.current = pending;
      growthQueued = true;
      growthSeq = growthSeq + 1;
      const seq = growthSeq;

      // Run after the field's ResizeObserver/edit task finishes (before paint in the same frame),
      // matching listDockMotion.ts so layout writes never retrigger ResizeObserver in the same round.
      queueMicrotask(() => {
        if (seq === growthSeq) growthQueued = false;
        if (pendingGrowthRef.current === pending) pendingGrowthRef.current = null;
        if (disposed || seq !== growthSeq || !target.isConnected || !composer.isConnected) return;
        if (isPageHidden(screen.ownerDocument)) {
          deferUntilVisible();
          return;
        }

        const currentFieldHeight = target.getBoundingClientRect().height;
        const remainingFieldGrowth = detail.to - currentFieldHeight;
        const g = readGeometry(remainingFieldGrowth);
        if (!(g.screenHeight > 0) || !(g.targetComposerHeight > 0)) return;

        const next = computeComposerLift({
          screenHeight: g.screenHeight,
          restPadTop: g.restPadTop,
          minPadTop: COMPOSER_LIFT_MIN_PAD_TOP_PX,
          restRoomHeight: g.restRoomHeight,
          restComposerTop: g.restComposerTop,
          composerHeight: g.targetComposerHeight,
          zoom: g.zoom,
        });

        const prev = stateRef.current;
        const padChanged = Math.abs(next.padLift - prev.padLift) >= LIFT_EPSILON_PX;
        const roomChanged = Math.abs(next.roomLift - prev.roomLift) >= LIFT_EPSILON_PX;
        const hadActive = activeRef.current !== null && activeRef.current.clock.playState === "running";

        prev.lastScreenWidth = screen.clientWidth;
        prev.lastScreenHeight = g.screenHeight;
        prev.lastComposerHeight = g.targetComposerHeight;
        prev.initialized = true;

        if (!padChanged && !roomChanged && !hadActive) return;

        const aboveRoom = screen.querySelector<HTMLElement>(":scope > .nt-above-room");
        const prevAboveTop = aboveRoom ? aboveRoom.getBoundingClientRect().top : undefined;

        cancelActive();
        writeLift(next.padLift, next.roomLift);
        prev.padLift = next.padLift;
        prev.roomLift = next.roomLift;

        startLiftMotion({
          prevVisualTop: g.prevVisualTop,
          prevVisualBottom: g.prevVisualBottom,
          prevAboveTop,
          aboveRoom,
          box: g.box,
          zoom: g.zoom,
          remainingFieldGrowth,
          field: target,
          fieldTo: detail.to,
          fieldAnimation: detail.animation,
          ...(detail.progress ? { progress: detail.progress } : {}),
          duration: detail.duration,
          easing: detail.progress ? "linear" : detail.easing,
          startTime: detail.animation.startTime,
        });
      });
    };

    /** Applies lift from ResizeObserver or anchor sync (mount, window resize, reduced motion, non-field edits). */
    const applyFromLayout = (fromSync = false) => {
      if (disposed) return;
      if (isPageHidden(screen.ownerDocument)) {
        deferUntilVisible();
        return;
      }
      clearVisibleSync();
      const screenWidth = screen.clientWidth;
      const screenHeight = screen.clientHeight;
      const composerRect = composer.getBoundingClientRect();
      const composerHeight = composerRect.height;
      if (!(screenHeight > 0) || !(composerHeight > 0)) return;

      const prev = stateRef.current;
      const resized =
        prev.initialized &&
        (Math.abs(screenHeight - prev.lastScreenHeight) >= 0.5 || Math.abs(screenWidth - prev.lastScreenWidth) >= 0.5);
      const active = activeRef.current;
      const fieldMoving = active?.fieldAnimation !== undefined && active.fieldAnimation.playState === "running";

      // While `fieldGrowth` is animating the field height (and the viewport didn't resize), the final
      // lift is already applied and riding its spring — note any resize so cleanup reconciles if a
      // non-field height change (attachment strip, banner) landed mid-motion.
      if (!resized && fieldMoving) {
        if (!fromSync) skippedResize = true;
        return;
      }

      // When a field edit's growth hasn't finished dispatching/running its microtask yet, yield to
      // it (and fall back in a microtask before paint if reduced motion / instant skips the event).
      if (!resized && (growthQueued || growthPendingIn(composer))) {
        if (!fromSync) {
          queueMicrotask(() => {
            if (disposed || growthQueued || growthPendingIn(composer)) return;
            const live = activeRef.current;
            if (!(live?.fieldAnimation && live.fieldAnimation.playState === "running")) {
              applyFromLayout(true);
            }
          });
        }
        return;
      }

      if (prev.initialized && !resized && Math.abs(composerHeight - prev.lastComposerHeight) < 0.25) {
        return;
      }

      // Ultra-cheap fast path when unlifted and well clear of the bottom reserve (keeps live
      // window resize ResizeObserver work near zero).
      if (prev.padLift === 0 && prev.roomLift === 0 && !active) {
        const screenRect = screen.getBoundingClientRect();
        const zoom = readZoom(composer);
        const restBottomSpace = screenHeight - (composerRect.bottom - screenRect.top + screen.scrollTop);
        if (restBottomSpace > Math.max(150 * zoom, screenHeight * 0.25)) {
          prev.lastScreenWidth = screenWidth;
          prev.lastScreenHeight = screenHeight;
          prev.lastComposerHeight = composerHeight;
          prev.initialized = true;
          return;
        }
      }

      const g = readGeometry(0);
      const next = computeComposerLift({
        screenHeight: g.screenHeight,
        restPadTop: g.restPadTop,
        minPadTop: COMPOSER_LIFT_MIN_PAD_TOP_PX,
        restRoomHeight: g.restRoomHeight,
        restComposerTop: g.restComposerTop,
        composerHeight: g.targetComposerHeight,
        zoom: g.zoom,
      });

      const padChanged = Math.abs(next.padLift - prev.padLift) >= LIFT_EPSILON_PX;
      const roomChanged = Math.abs(next.roomLift - prev.roomLift) >= LIFT_EPSILON_PX;
      prev.lastScreenWidth = screenWidth;
      prev.lastScreenHeight = g.screenHeight;
      prev.lastComposerHeight = g.targetComposerHeight;

      if (!padChanged && !roomChanged) {
        prev.initialized = true;
        return;
      }

      const aboveRoom = screen.querySelector<HTMLElement>(":scope > .nt-above-room");
      const prevAboveTop = aboveRoom ? aboveRoom.getBoundingClientRect().top : undefined;
      const hadActive = active !== null && active.clock.playState === "running";

      cancelActive();
      writeLift(next.padLift, next.roomLift);
      prev.padLift = next.padLift;
      prev.roomLift = next.roomLift;

      // Initial mount and live window resize land immediately with zero animation.
      if (!prev.initialized || resized) {
        prev.initialized = true;
        return;
      }
      prev.initialized = true;

      const deltaTop = g.prevVisualTop - composer.getBoundingClientRect().top;
      if (Math.abs(deltaTop) < LIFT_EPSILON_PX) return;

      const singleLineThreshold = readLineHeightPx(composer, g.zoom) * 1.5;
      if (
        (!hadActive && Math.abs(deltaTop) <= singleLineThreshold) ||
        motionMode(screen.ownerDocument) !== "full" ||
        typeof composer.animate !== "function"
      ) {
        const instantTargets: HTMLElement[] = [composer];
        if (
          aboveRoom &&
          prevAboveTop !== undefined &&
          Math.abs(prevAboveTop - aboveRoom.getBoundingClientRect().top) >= LIFT_EPSILON_PX
        ) {
          instantTargets.push(aboveRoom);
        }
        declareMove(
          { event: "composer-growth", scope: "targets", targets: instantTargets, by: "newtab-composer-lift" },
          { ms: 50 },
        );
        return;
      }

      const { durationMs, progress } = springCurve(MOTION_SPRINGS.move);
      const timeline = screen.ownerDocument.timeline?.currentTime;
      startLiftMotion({
        prevVisualTop: g.prevVisualTop,
        prevVisualBottom: g.prevVisualBottom,
        prevAboveTop,
        aboveRoom,
        box: g.box,
        zoom: g.zoom,
        remainingFieldGrowth: 0,
        progress,
        duration: durationMs,
        easing: "linear",
        startTime: typeof timeline === "number" ? timeline : null,
      });
    };

    syncRef.current = () => applyFromLayout(true);
    applyFromLayout(true);

    composer.addEventListener(FIELD_GROWTH_EVENT, onFieldGrowth);

    const observer =
      typeof view.ResizeObserver === "function"
        ? new view.ResizeObserver(() => {
            applyFromLayout(false);
          })
        : undefined;
    // Observe `border-box` so inner padding/content changes never retrigger the observer.
    observer?.observe(screen, { box: "border-box" });
    observer?.observe(composer, { box: "border-box" });

    return () => {
      disposed = true;
      clearVisibleSync();
      growthQueued = false;
      pendingGrowthRef.current = null;
      composer.removeEventListener(FIELD_GROWTH_EVENT, onFieldGrowth);
      observer?.disconnect();
      cancelActive();
      syncRef.current = () => undefined;
    };
  }, [screen, composer, enabled, cancelActive, syncPopoverToActive]);

  const sync = useCallback(() => {
    syncRef.current();
  }, []);

  const liveOffsetY = useCallback(() => {
    if (!enabled || !screen || !composer) return 0;
    const active = activeRef.current;
    if (active?.composerAnimation && active.composerAnimation.playState === "running") {
      const screenRect = screen.getBoundingClientRect();
      const composerTop = composer.getBoundingClientRect().top;
      return composerTop - (screenRect.top - screen.scrollTop + active.layoutOffsetInScreen);
    }
    // While `fieldGrowth` is pending (before its ResizeObserver fires or before `onFieldGrowth`'s
    // microtask runs), report the destination lift delta so Floating UI anchors at the lifted
    // destination and never flips above or shifts onto the composer on frame 0.
    const pending = pendingGrowthRef.current;
    if (pending || growthPendingIn(composer)) {
      const view = screen.ownerDocument.defaultView;
      if (!view) return 0;
      const screenHeight = screen.clientHeight;
      const screenRect = screen.getBoundingClientRect();
      const composerRect = composer.getBoundingClientRect();
      const zoom = readZoom(composer);
      const restPadTop = Number.parseFloat(view.getComputedStyle(screen).paddingTop) || 0;
      const actualPadLift = readActualPadLift(screen, composer, zoom, view);
      const room = screen.querySelector<HTMLElement>(":scope > .nt-composer-room");
      let restRoomHeight = 0;
      let actualRoomLift = 0;
      if (room) {
        const currentRoomHeight = room.getBoundingClientRect().height;
        const rawRestRoom = Number.parseFloat(view.getComputedStyle(room).getPropertyValue("--nt-rest-room"));
        restRoomHeight =
          Number.isFinite(rawRestRoom) && rawRestRoom > 0 ? rawRestRoom : currentRoomHeight + stateRef.current.roomLift;
        actualRoomLift = Math.max(0, restRoomHeight - currentRoomHeight);
      }
      const remainingField =
        pending && pending.field.isConnected ? pending.to - pending.field.getBoundingClientRect().height : 0;
      const restComposerTop = composerRect.top - screenRect.top + screen.scrollTop + actualPadLift + actualRoomLift;
      const next = computeComposerLift({
        screenHeight,
        restPadTop,
        minPadTop: COMPOSER_LIFT_MIN_PAD_TOP_PX,
        restRoomHeight,
        restComposerTop,
        composerHeight: Math.max(0, composerRect.height + remainingField),
        zoom,
      });
      return next.totalLift - (actualPadLift + actualRoomLift);
    }
    return 0;
  }, [enabled, screen, composer]);

  const remainingGrowthY = useCallback(() => {
    if (!enabled) return 0;
    const pending = pendingGrowthRef.current;
    if (pending && pending.field.isConnected && pending.animation.playState === "running") {
      return pending.to - pending.field.getBoundingClientRect().height;
    }
    const active = activeRef.current;
    if (!active?.field || active.fieldTo === undefined || active.clock.playState !== "running") return 0;
    if (!active.field.isConnected) return 0;
    return active.fieldTo - active.field.getBoundingClientRect().height;
  }, [enabled]);

  const attachPopover = useCallback(
    (popover: HTMLElement | null) => {
      popoverRef.current = popover;
      if (popover) syncPopoverToActive(popover);
    },
    [syncPopoverToActive],
  );

  return useMemo(
    () => ({ sync, liveOffsetY, remainingGrowthY, attachPopover }),
    [sync, liveOffsetY, remainingGrowthY, attachPopover],
  );
}
