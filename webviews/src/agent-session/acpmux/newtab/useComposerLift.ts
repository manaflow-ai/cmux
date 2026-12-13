// Long prompts on centered New Tab templates (Minimal, Composer) lift the composer upward once its
// bottom approaches the viewport's bottom reserve, keeping comfortable room below the card so the
// suggestions popover stays anchored underneath instead of flipping over the composer.
//
// Short and medium prompts stay untouched at their resting position (zero shift on load, typing,
// images, or notices). The lift is a pure function of the composer's height (`computeComposerLift`),
// so it has no motion of its own (layout/motionOwner.ts: one owner, one clock). When the prompt field
// grows or shrinks on its spring (composer/fieldGrowth.ts), the composer's ResizeObserver runs after
// each frame's layout and before its paint, reads the height the field draws and writes the lift for
// it: the card's top, the room above it and the siblings under it move by layout in that same frame,
// and the box's bottom holds still once lifted. The FLIP animations this replaced, timed to the field's
// startTime, were second clocks: a new line split into two motions, the siblings under the card
// reversed against the box, and a retarget restarted the lift (Leo, 2026-12-12: "there are many more
// cases like this, esp with the "new" line break thing and centered timestamps that we nede to catch").
import { useCallback, useLayoutEffect, useMemo, useRef } from "react";
import { declareMove } from "../../../layout/motionContract";
import { followDrawn, type DrawnFollower } from "../../../layout/motionOwner";
import { FIELD_GROWTH_EVENT, type FieldGrowthEvent, growthPendingIn } from "../composer/fieldGrowthEvent";

/** Minimum breathing room kept under the composer box at 1x zoom (fits gap + suggestions + air). */
export const COMPOSER_LIFT_MIN_RESERVE_PX = 108;
/** Maximum bottom reserve on tall panes at 1x zoom. */
export const COMPOSER_LIFT_MAX_RESERVE_PX = 220;
/** Share of viewport height reserved below a tall composer between the min and max floors. */
export const COMPOSER_LIFT_RESERVE_RATIO = 0.22;
/** Minimum top padding kept on `.nt-screen` when lifting (matches screen.css `max(32px, ...)`). */
export const COMPOSER_LIFT_MIN_PAD_TOP_PX = 32;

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

/** Where the composer's lift stands now and where it lands for a composer `extraHeight` px taller. */
function measureLift(
  screen: HTMLElement,
  composer: HTMLElement,
  view: View,
  priorRoomLift: number,
  extraHeight = 0,
): { now: number; next: ComposerLiftResult; screenHeight: number; composerHeight: number } {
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
    restRoomHeight = Number.isFinite(rawRestRoom) && rawRestRoom > 0 ? rawRestRoom : currentRoomHeight + priorRoomLift;
    actualRoomLift = Math.max(0, restRoomHeight - currentRoomHeight);
  }
  const restComposerTop = composerRect.top - screenRect.top + screen.scrollTop + actualPadLift + actualRoomLift;
  const composerHeight = Math.max(0, composerRect.height + extraHeight);
  const next = computeComposerLift({
    screenHeight,
    restPadTop,
    minPadTop: COMPOSER_LIFT_MIN_PAD_TOP_PX,
    restRoomHeight,
    restComposerTop,
    composerHeight,
    zoom,
  });
  return { now: actualPadLift + actualRoomLift, next, screenHeight, composerHeight };
}

/** A field growth in flight: what the lift and the popover follow until its animation lands. */
type Growth = {
  field: HTMLElement;
  to: number;
  animation: Animation;
  popover?: DrawnFollower;
  endDeclaration?: () => void;
};

export type ComposerLiftController = {
  /** Ensures `--nt-composer-lift` matches the current DOM before anchor measurement. */
  sync(): void;
  /** How far the composer's top has yet to rise during a field growth, in viewport px (0 at rest). */
  liveOffsetY(): number;
  /** Remaining height `.nt-field` has yet to grow during an active fieldGrowth spring (0 at rest). */
  remainingGrowthY(): number;
  /** Lets a newly mounted `.nt-popover` follow the box's bottom during a field growth. */
  attachPopover(popover: HTMLElement | null): void;
};

const growing = (growth: Growth | null): growth is Growth =>
  growth !== null && growth.field.isConnected && growth.animation.playState === "running";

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
  const growthRef = useRef<Growth | null>(null);
  const stateRef = useRef({
    initialized: false,
    padLift: 0,
    roomLift: 0,
    lastScreenHeight: 0,
    lastComposerHeight: 0,
  });

  const syncRef = useRef<() => void>(() => undefined);
  const attachRef = useRef<(popover: HTMLElement | null) => void>(() => undefined);

  useLayoutEffect(() => {
    const release = (growth: Growth | null) => {
      growth?.popover?.cancel();
      growth?.endDeclaration?.();
    };
    if (!screen || !composer || !enabled) {
      release(growthRef.current);
      growthRef.current = null;
      if (screen) {
        screen.style.removeProperty("--nt-composer-lift");
        screen.style.removeProperty("--nt-room-lift");
      }
      stateRef.current = {
        initialized: false,
        padLift: 0,
        roomLift: 0,
        lastScreenHeight: 0,
        lastComposerHeight: 0,
      };
      syncRef.current = () => undefined;
      attachRef.current = () => undefined;
      return;
    }

    const view = screen.ownerDocument.defaultView;
    if (!view) return;

    let disposed = false;
    const box = () => composer.querySelector<HTMLElement>(":scope > .nt-box") ?? composer;

    const writeLift = (padLift: number, roomLift: number) => {
      if (padLift > 0) screen.style.setProperty("--nt-composer-lift", `${padLift}px`);
      else screen.style.removeProperty("--nt-composer-lift");
      if (roomLift > 0) screen.style.setProperty("--nt-room-lift", `${roomLift}px`);
      else screen.style.removeProperty("--nt-room-lift");
    };

    /** The popover is anchored where the box's bottom lands (suggestionsAnchor.ts); until then it is drawn
     *  at the bottom the box draws, a pure function of it, so it has no clock of its own either. */
    const followPopover = (growth: Growth, popover: HTMLElement | null) => {
      growth.popover?.cancel();
      growth.popover = undefined;
      if (!popover || !growing(growth)) return;
      const remaining = growth.to - growth.field.getBoundingClientRect().height;
      const lift = measureLift(screen, composer, view, stateRef.current.roomLift, remaining);
      const fromBottom = box().getBoundingClientRect().bottom;
      const toBottom = fromBottom - (lift.next.totalLift - lift.now) + remaining;
      if (Math.abs(toBottom - fromBottom) < LIFT_EPSILON_PX) return;
      const zoom = readZoom(composer);
      growth.popover = followDrawn(
        popover,
        () => box().getBoundingClientRect().bottom,
        fromBottom,
        toBottom,
        (fromBottom - toBottom) / zoom,
        0,
      );
    };

    /** Lands the lift for the composer's drawn height: from ResizeObserver (each frame of a field growth,
     *  a notice, a window resize) or anchor sync. */
    const applyLift = (fromSync: boolean) => {
      const screenHeight = screen.clientHeight;
      const composerHeight = composer.getBoundingClientRect().height;
      if (!(screenHeight > 0) || !(composerHeight > 0)) return;

      const growth = growthRef.current;
      const moving = growing(growth);
      // An edit whose growth has yet to start (fieldGrowth.ts' deferred path): the field reads its
      // natural height in this observer round and draws its start height in the frame, so the lift
      // waits for the growth (or, when it never starts, lands just after this round).
      if (!moving && growthPendingIn(composer)) {
        if (!fromSync) {
          queueMicrotask(() => {
            if (!disposed && !growthPendingIn(composer) && !growing(growthRef.current)) applyLift(true);
          });
        }
        return;
      }

      const prev = stateRef.current;
      const resized = prev.initialized && Math.abs(screenHeight - prev.lastScreenHeight) >= 0.5;
      if (prev.initialized && !resized && Math.abs(composerHeight - prev.lastComposerHeight) < 0.25) return;

      // Ultra-cheap fast path when unlifted and well clear of the bottom reserve (keeps live
      // window resize ResizeObserver work near zero).
      if (prev.padLift === 0 && prev.roomLift === 0) {
        const screenRect = screen.getBoundingClientRect();
        const zoom = readZoom(composer);
        const bottom = composer.getBoundingClientRect().bottom;
        const restBottomSpace = screenHeight - (bottom - screenRect.top + screen.scrollTop);
        if (restBottomSpace > Math.max(150 * zoom, screenHeight * 0.25)) {
          prev.lastScreenHeight = screenHeight;
          prev.lastComposerHeight = composerHeight;
          prev.initialized = true;
          return;
        }
      }

      const { next } = measureLift(screen, composer, view, prev.roomLift);
      const changed =
        Math.abs(next.padLift - prev.padLift) >= LIFT_EPSILON_PX ||
        Math.abs(next.roomLift - prev.roomLift) >= LIFT_EPSILON_PX;
      const initialized = prev.initialized;
      prev.lastScreenHeight = screenHeight;
      prev.lastComposerHeight = composerHeight;
      prev.initialized = true;
      if (!changed) return;

      const aboveRoom = screen.querySelector<HTMLElement>(":scope > .nt-above-room");
      const aboveTop = aboveRoom?.getBoundingClientRect().top;
      const top = composer.getBoundingClientRect().top;
      writeLift(next.padLift, next.roomLift);
      prev.padLift = next.padLift;
      prev.roomLift = next.roomLift;
      // Mount and live window resize land with no declared move; a growth declared its own.
      if (!initialized || resized || moving) return;
      // The composer's own height changed at once (a notice, the attachment strip): its top lands with it,
      // in the same frame, the box's bottom held where it was.
      if (Math.abs(top - composer.getBoundingClientRect().top) < LIFT_EPSILON_PX) return;
      const targets: HTMLElement[] = [composer];
      if (
        aboveRoom &&
        aboveTop !== undefined &&
        Math.abs(aboveTop - aboveRoom.getBoundingClientRect().top) >= LIFT_EPSILON_PX
      ) {
        targets.push(aboveRoom);
      }
      declareMove({ event: "composer-growth", scope: "targets", targets, by: "newtab-composer-lift" }, { ms: 50 });
    };

    const applyFromLayout = (fromSync: boolean) => {
      if (disposed) return;
      applyLift(fromSync);
      const growth = growthRef.current;
      if (growing(growth)) growth.popover?.update();
    };

    /** A field growth starts or retargets: the lift and the popover follow its drawn height until it lands. */
    const onFieldGrowth = (event: Event) => {
      if (disposed) return;
      const { detail, target } = event as FieldGrowthEvent;
      if (!(target instanceof view.HTMLElement)) return;
      // Outside value changes (e.g. send clear) land immediately unless claimed; the observer handles them.
      if (detail.outside) return;

      const previous = growthRef.current;
      const growth: Growth = { field: target, to: detail.to, animation: detail.animation };
      growthRef.current = growth;
      release(previous);

      const remaining = detail.to - target.getBoundingClientRect().height;
      const lift = measureLift(screen, composer, view, stateRef.current.roomLift, remaining);
      if (Math.abs(lift.next.totalLift - lift.now) >= LIFT_EPSILON_PX) {
        const aboveRoom = screen.querySelector<HTMLElement>(":scope > .nt-above-room");
        const end = detail.animation.effect?.getComputedTiming().endTime;
        growth.endDeclaration = declareMove(
          {
            event: "composer-growth",
            scope: "targets",
            targets: [composer, ...(aboveRoom ? [aboveRoom] : []), ...collectVisibleSiblings(composer, view)],
            by: "newtab-composer-lift",
          },
          { ms: (typeof end === "number" ? end : 600) + 60 },
        );
      }
      followPopover(growth, popoverRef.current);

      const landed = () => {
        if (growthRef.current !== growth) return;
        growthRef.current = null;
        release(growth);
        if (!disposed) applyLift(true);
      };
      detail.animation.addEventListener("finish", landed, { once: true });
      detail.animation.addEventListener("cancel", landed, { once: true });
    };

    syncRef.current = () => applyFromLayout(true);
    attachRef.current = (popover) => {
      const growth = growthRef.current;
      if (growth) followPopover(growth, popover);
    };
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
      composer.removeEventListener(FIELD_GROWTH_EVENT, onFieldGrowth);
      observer?.disconnect();
      release(growthRef.current);
      growthRef.current = null;
      syncRef.current = () => undefined;
      attachRef.current = () => undefined;
    };
  }, [screen, composer, enabled]);

  const sync = useCallback(() => {
    syncRef.current();
  }, []);

  const liveOffsetY = useCallback(() => {
    if (!enabled || !screen || !composer) return 0;
    const growth = growthRef.current;
    const moving = growing(growth);
    // While a growth is pending or in flight, report how far the lift has yet to go so Floating UI
    // anchors at the lifted destination and never flips above or shifts onto the composer.
    if (!moving && !growthPendingIn(composer)) return 0;
    const view = screen.ownerDocument.defaultView;
    if (!view) return 0;
    const remaining = moving ? growth.to - growth.field.getBoundingClientRect().height : 0;
    const lift = measureLift(screen, composer, view, stateRef.current.roomLift, remaining);
    return lift.next.totalLift - lift.now;
  }, [enabled, screen, composer]);

  const remainingGrowthY = useCallback(() => {
    if (!enabled) return 0;
    const growth = growthRef.current;
    if (!growing(growth)) return 0;
    return growth.to - growth.field.getBoundingClientRect().height;
  }, [enabled]);

  const attachPopover = useCallback((popover: HTMLElement | null) => {
    popoverRef.current = popover;
    attachRef.current(popover);
  }, []);

  return useMemo(
    () => ({ sync, liveOffsetY, remainingGrowthY, attachPopover }),
    [sync, liveOffsetY, remainingGrowthY, attachPopover],
  );
}
