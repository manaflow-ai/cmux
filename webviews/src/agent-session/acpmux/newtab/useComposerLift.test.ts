import { describe, expect, test } from "bun:test";
import { COMPOSER_LIFT_MIN_PAD_TOP_PX, computeComposerLift } from "./useComposerLift";

describe("computeComposerLift", () => {
  test("returns zero lift for short and medium drafts with ample bottom space", () => {
    expect(
      computeComposerLift({
        screenHeight: 800,
        restPadTop: 250,
        minPadTop: COMPOSER_LIFT_MIN_PAD_TOP_PX,
        restRoomHeight: 34,
        restComposerTop: 296,
        composerHeight: 118,
        zoom: 1,
      }),
    ).toEqual({ padLift: 0, roomLift: 0, totalLift: 0 });

    // Medium draft (e.g., new-tab-composer-still.test.ts at 900 px height) stays completely still.
    expect(
      computeComposerLift({
        screenHeight: 900,
        restPadTop: 348,
        minPadTop: COMPOSER_LIFT_MIN_PAD_TOP_PX,
        restRoomHeight: 0,
        restComposerTop: 348,
        composerHeight: 301,
        zoom: 1,
      }),
    ).toEqual({ padLift: 0, roomLift: 0, totalLift: 0 });
  });

  test("lifts an extremely long prompt on an 800 px pane to keep bottom reserve", () => {
    const result = computeComposerLift({
      screenHeight: 800,
      restPadTop: 250,
      minPadTop: COMPOSER_LIFT_MIN_PAD_TOP_PX,
      restRoomHeight: 34,
      restComposerTop: 296,
      composerHeight: 458,
      zoom: 1,
    });
    // Reserve at 800 px is 0.22 * 800 = 176 px; unlifted bottom space is 800 - 754 = 46 px.
    expect(result).toEqual({ padLift: 130, roomLift: 0, totalLift: 130 });
  });

  test("reclaims empty room spacer only after top padding reaches the 32 px floor", () => {
    const result = computeComposerLift({
      screenHeight: 500,
      restPadTop: 100,
      minPadTop: COMPOSER_LIFT_MIN_PAD_TOP_PX,
      restRoomHeight: 34,
      restComposerTop: 146,
      composerHeight: 324,
      zoom: 1,
    });
    // Reserve at 500 px is 110 px; unlifted bottom space is 30 px -> wants 80 px.
    // Top padding gives 68 px (100 -> 32); room spacer gives the remaining 12 px.
    expect(result).toEqual({ padLift: 68, roomLift: 12, totalLift: 80 });
  });

  test("caps total lift at available top padding and room spacer on tiny panes", () => {
    const result = computeComposerLift({
      screenHeight: 340,
      restPadTop: 32,
      minPadTop: COMPOSER_LIFT_MIN_PAD_TOP_PX,
      restRoomHeight: 34,
      restComposerTop: 78,
      composerHeight: 244,
      zoom: 1,
    });
    expect(result).toEqual({ padLift: 0, roomLift: 34, totalLift: 34 });
  });

  test("does not lift on tall panes where unlifted bottom space already clears max reserve", () => {
    const result = computeComposerLift({
      screenHeight: 1200,
      restPadTop: 450,
      minPadTop: COMPOSER_LIFT_MIN_PAD_TOP_PX,
      restRoomHeight: 34,
      restComposerTop: 496,
      composerHeight: 458,
      zoom: 1,
    });
    // Unlifted bottom space = 246 px > 220 px max reserve.
    expect(result).toEqual({ padLift: 0, roomLift: 0, totalLift: 0 });
  });

  test("scales reserve floor with composer zoom", () => {
    const result = computeComposerLift({
      screenHeight: 500,
      restPadTop: 100,
      minPadTop: COMPOSER_LIFT_MIN_PAD_TOP_PX,
      restRoomHeight: 34,
      restComposerTop: 146,
      composerHeight: 360,
      zoom: 1.15,
    });
    // Reserve = max(108 * 1.15 = 124.2, min(253, 110)) = 124.2; unlifted bottom = -6 -> wants 130.2,
    // capped at maxPadLift (68) + maxRoomLift (34) = 102.
    expect(result).toEqual({ padLift: 68, roomLift: 34, totalLift: 102 });
  });
});
