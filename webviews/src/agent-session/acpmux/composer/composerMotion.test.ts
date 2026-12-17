import { beforeEach, describe, expect, test } from "bun:test";
import { composerMotionArm, composerMotionPolish, isHeroDockArm, isPillMorphArm } from "./composerMotion.experiment";
import { captureHeroComposerRect, clearHeroComposerRect, consumeHeroComposerRect } from "./composerHeroBridge";
import { PILL_MORPH_COLLAPSE_SPRING, PILL_MORPH_EXPAND_SPRING } from "./useComposerPillMorph";
import { springVisibleEnd } from "../../../files-panel-motion";
import { MOTION_MS } from "../../../motion/scale.generated";

describe("composerMotionPolish experiment", () => {
  test("defaults to off so shipped behavior stays untouched until chosen", () => {
    expect(composerMotionPolish.defaultArm).toBe("off");
    expect(composerMotionArm()).toBe("off");
  });

  test("classifies pill-morph and hero-dock arms cleanly", () => {
    expect(isPillMorphArm("off")).toBe(false);
    expect(isPillMorphArm("crisp-spring")).toBe(false);
    expect(isPillMorphArm("pill-morph")).toBe(true);
    expect(isPillMorphArm("hero-dock")).toBe(true);
    expect(isHeroDockArm("pill-morph")).toBe(false);
    expect(isHeroDockArm("hero-dock")).toBe(true);
  });

  test("pill morph springs are critically damped (zero bounce) and settle in ~195–225 ms", () => {
    expect(PILL_MORPH_EXPAND_SPRING.dampingFraction).toBe(1);
    expect(PILL_MORPH_COLLAPSE_SPRING.dampingFraction).toBe(1);
    const expandMs = Math.round(springVisibleEnd(PILL_MORPH_EXPAND_SPRING) * 1000);
    const collapseMs = Math.round(springVisibleEnd(PILL_MORPH_COLLAPSE_SPRING) * 1000);
    expect(expandMs).toBeGreaterThanOrEqual(190);
    expect(expandMs).toBeLessThanOrEqual(MOTION_MS.large);
    expect(collapseMs).toBeGreaterThanOrEqual(170);
    expect(collapseMs).toBeLessThanOrEqual(220);
  });
});

describe("composerHeroBridge", () => {
  beforeEach(() => {
    clearHeroComposerRect();
  });

  test("captures and consumes a fresh hero composer rect exactly once", () => {
    const fakeEl = {
      getBoundingClientRect: () => ({
        top: 320,
        left: 240,
        width: 680,
        height: 52,
        right: 920,
        bottom: 372,
        x: 240,
        y: 320,
        toJSON: () => ({}),
      }),
      ownerDocument: null,
    } as unknown as HTMLElement;

    const captured = captureHeroComposerRect(fakeEl, 10_000);
    expect(captured).not.toBeNull();
    expect(captured?.top).toBe(320);
    expect(captured?.width).toBe(680);

    const first = consumeHeroComposerRect(10_200);
    expect(first?.top).toBe(320);
    expect(first?.height).toBe(52);

    // Single-consume invariant: second read returns null.
    expect(consumeHeroComposerRect(10_210)).toBeNull();
  });

  test("discards stale hero rects past the 1500 ms TTL", () => {
    const fakeEl = {
      getBoundingClientRect: () => ({
        top: 300,
        left: 200,
        width: 640,
        height: 52,
        right: 840,
        bottom: 352,
        x: 200,
        y: 300,
        toJSON: () => ({}),
      }),
      ownerDocument: null,
    } as unknown as HTMLElement;

    captureHeroComposerRect(fakeEl, 1_000);
    expect(consumeHeroComposerRect(3_000)).toBeNull();
  });
});
