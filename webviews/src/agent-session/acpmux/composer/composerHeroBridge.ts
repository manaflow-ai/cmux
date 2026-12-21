import { MOTION_SPRINGS, springCurve } from "../../../files-panel-motion";
import { motionMode } from "../../../ui/motion/motionMode";

/**
 * Pure client-side shared-element FLIP bridge for Variant C (`hero-dock`).
 *
 * When the user submits a prompt from New Tab, the departing `.nt-box` records its viewport
 * geometry here without touching backend start/handoff logic. When the docked Agent Chat
 * `.acpmux-composer-box` mounts within `HERO_BRIDGE_TTL_MS`, it consumes that rect once and
 * glides smoothly from the hero position down into the docked position on the compositor.
 */
export type HeroComposerRect = {
  top: number;
  left: number;
  width: number;
  height: number;
  borderRadius: string;
  at: number;
};

const HERO_BRIDGE_STORAGE_KEY = "cmux.composer.heroBridgeRect";
/** Maximum age for a captured New Tab composer rect before it is discarded as stale. */
const HERO_BRIDGE_TTL_MS = 1_500;
/** Minimum vertical travel required to play a hero-to-dock glide. */
const MIN_GLIDE_DELTA_PX = 16;

let memoryRect: HeroComposerRect | null = null;

function readStoredRect(): HeroComposerRect | null {
  try {
    const raw = globalThis.sessionStorage?.getItem(HERO_BRIDGE_STORAGE_KEY);
    if (!raw) return null;
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== "object") return null;
    const candidate = parsed as Partial<HeroComposerRect>;
    if (
      typeof candidate.top !== "number" ||
      typeof candidate.left !== "number" ||
      typeof candidate.width !== "number" ||
      typeof candidate.height !== "number" ||
      typeof candidate.at !== "number"
    ) {
      return null;
    }
    return {
      top: candidate.top,
      left: candidate.left,
      width: candidate.width,
      height: candidate.height,
      borderRadius: typeof candidate.borderRadius === "string" ? candidate.borderRadius : "",
      at: candidate.at,
    };
  } catch {
    return null;
  }
}

function writeStoredRect(rect: HeroComposerRect | null): void {
  try {
    if (!globalThis.sessionStorage) return;
    if (rect === null) globalThis.sessionStorage.removeItem(HERO_BRIDGE_STORAGE_KEY);
    else globalThis.sessionStorage.setItem(HERO_BRIDGE_STORAGE_KEY, JSON.stringify(rect));
  } catch {
    // Sandboxed frames or disabled storage keep the in-memory copy only.
  }
}

/** Snapshots the departing New Tab composer box geometry right before handing off to a chat. */
export function captureHeroComposerRect(element: HTMLElement | null, now = Date.now()): HeroComposerRect | null {
  if (!element) return null;
  const bounds = element.getBoundingClientRect();
  if (!(bounds.width > 0) || !(bounds.height > 0)) return null;
  const view = element.ownerDocument?.defaultView;
  const borderRadius = view ? view.getComputedStyle(element).borderRadius : "";
  const rect: HeroComposerRect = {
    top: bounds.top,
    left: bounds.left,
    width: bounds.width,
    height: bounds.height,
    borderRadius,
    at: now,
  };
  memoryRect = rect;
  writeStoredRect(rect);
  return rect;
}

/** Consumes the most recent New Tab composer rect once if it is still within the handoff TTL. */
export function consumeHeroComposerRect(now = Date.now()): HeroComposerRect | null {
  const rect = memoryRect ?? readStoredRect();
  memoryRect = null;
  writeStoredRect(null);
  if (!rect) return null;
  if (now - rect.at > HERO_BRIDGE_TTL_MS || now < rect.at - HERO_BRIDGE_TTL_MS) return null;
  return rect;
}

/** Clears any unconsumed hero bridge snapshot (for tests or cancelled starts). */
export function clearHeroComposerRect(): void {
  memoryRect = null;
  writeStoredRect(null);
}

/**
 * Plays a single GPU-composited FLIP spring glide from `from` (the New Tab hero rect) into `box`
 * (the newly mounted docked Agent Chat composer). Returns a cancel function, or `undefined` when
 * motion is off/reduced or the delta is negligible.
 */
export function playHeroToDockGlide(box: HTMLElement, from: HeroComposerRect): (() => void) | undefined {
  if (typeof box.animate !== "function") return undefined;
  if (motionMode(box.ownerDocument) !== "full") return undefined;
  const to = box.getBoundingClientRect();
  if (!(to.width > 0) || !(to.height > 0)) return undefined;
  const dx = from.left + from.width / 2 - (to.left + to.width / 2);
  const dy = from.top - to.top;
  if (Math.abs(dy) < MIN_GLIDE_DELTA_PX && Math.abs(dx) < MIN_GLIDE_DELTA_PX) return undefined;
  const sx = Math.max(0.85, Math.min(1.15, from.width / to.width));
  const { durationMs, progress } = springCurve(MOTION_SPRINGS.move);
  const keyframes: Keyframe[] = progress.map((value, index) => {
    const remain = 1 - value;
    const tx = Math.round(dx * remain * 100) / 100;
    const ty = Math.round(dy * remain * 100) / 100;
    const scaleX = Math.round((1 + (sx - 1) * remain) * 10_000) / 10_000;
    return {
      offset: index / (progress.length - 1),
      transform: `translate3d(${tx}px, ${ty}px, 0) scaleX(${scaleX})`,
    };
  });
  box.setAttribute("data-hero-gliding", "true");
  const animation = box.animate(keyframes, {
    duration: durationMs,
    easing: "linear",
  });
  const timeline = box.ownerDocument.timeline?.currentTime;
  if (typeof timeline === "number") animation.startTime = timeline;
  const cleanup = () => {
    box.removeAttribute("data-hero-gliding");
  };
  animation.addEventListener("finish", cleanup, { once: true });
  animation.addEventListener("cancel", cleanup, { once: true });
  return () => {
    try {
      animation.cancel();
    } catch {
      // Already settled.
    }
    cleanup();
  };
}
