import { describe, expect, test } from "bun:test";
import { transcriptColumn } from "../../../chat/transcript/model";
import { SESSION_INFO_WIDTH } from "../../../chat/transcript/session-info/sessionInfoState";
import {
  FLOAT_MARGIN,
  POPOVER_BELOW_HEIGHT,
  pushedRoom,
  pushedWidth,
  sessionInfoPopover,
  sessionInfoPushes,
  sessionInfoStage,
} from "../../../chat/transcript/session-info/sessionInfoModel";

// Pushed, the column keeps its whole-pane width, centered unrounded in the chat, never nearer its sides
// than the page edge (sessionInfo.css --acpmux-session-info-column).
const pinnedEnd = (paneWidth: number, chat: number) =>
  chat - Math.max(transcriptColumn(0).inset, (chat - transcriptColumn(paneWidth).width) / 2);
const pinnedFits = (paneWidth: number, chat: number) =>
  chat >= transcriptColumn(paneWidth).width + 2 * transcriptColumn(0).inset;

describe("sessionInfoPopover", () => {
  test("only over the chat in a short pane", () => {
    expect(sessionInfoPopover(POPOVER_BELOW_HEIGHT - 1, true)).toBe(true);
    expect(sessionInfoPopover(POPOVER_BELOW_HEIGHT, true)).toBe(false);
    expect(sessionInfoPopover(400, false)).toBe(false);
    // Unmeasured: never a popover.
    expect(sessionInfoPopover(0, true)).toBe(false);
  });

  // cmuxterm-hq#6137: a narrow, tall pane never makes it a popover. Where pushing would leave the chat
  // under 440px it lies over the chat above the composer (Leo, 2026-11-03: "but you should still be able
  // to have it be an overlay"); with room it pushes; Push always pushes wherever the column keeps its width.
  test("a narrow, tall pane lies over the chat, not as a popover", () => {
    expect(sessionInfoPopover(960, true)).toBe(false);
    expect(sessionInfoStage("overlay", { width: 370, height: 960 }, 320)).toBe("overlay");
    expect(sessionInfoStage("overlay", { width: 600, height: 960 }, 320)).toBe("overlay");
    // Pushing at 740px or 1100px would narrow Chat Text Width's 800px column, so it lies over the chat
    // (Leo, 2026-11-03: "if it would need to be then session info should be an overlay"); at 1200px the
    // push keeps the column's width.
    expect(sessionInfoStage("overlay", { width: 740, height: 960 }, 320)).toBe("overlay");
    expect(sessionInfoStage("overlay", { width: 1100, height: 960 }, 320)).toBe("overlay");
    expect(sessionInfoStage("overlay", { width: 1200, height: 960 }, 320)).toBe("push");
    expect(sessionInfoPushes("push", { width: 370, height: 960 }, 320)).toBe(false);
    expect(sessionInfoPushes("push", { width: 1800, height: 960 }, 320)).toBe(true);
  });

  // Dragging the panel's left edge resizes it (setSessionInfoWidth on every move), and the chat
  // makes room by moving left instead of lying under it (Leo, 2026-11-02: "THIS IS NOT F***ING HARD TO
  // UNDERSTAND"), never narrowing the transcript's column (Leo, 2026-11-03: "if it would need to be
  // then session info should be an overlay", #33037). So each width a drag passes through only moves
  // the stage on from float to push to overlay, and while it pushes, the pinned column (its whole-pane
  // width) fits in the chat and ends left of the panel. A push takes only the least room that clears
  // the panel (Leo, 2026-11-09: "You only push when you don't have any space left").
  // Odd panel widths and content past the column take an odd room at the snap to the whole room: the
  // stage still only moves on, one pixel of drag at a time.
  test("no pixel of a drag moves the stage back, at any overflow", () => {
    const order = ["float", "push", "overlay"];
    for (const overflow of [0, 3, 5, 40]) {
      for (const paneWidth of [900, 1017, 1021, 1100, 1401]) {
        let lastStage = 0;
        for (let width = SESSION_INFO_WIDTH.min; width <= SESSION_INFO_WIDTH.max; width++) {
          const stage = order.indexOf(
            sessionInfoStage("overlay", { width: paneWidth, height: 960 }, width, undefined, false, overflow),
          );
          expect(stage).toBeGreaterThanOrEqual(lastStage);
          lastStage = stage;
        }
      }
    }
  });

  test("dragging the edge wider pushes the chat left by only what the gutter lacks", () => {
    const order = ["float", "push", "overlay"];
    for (const paneWidth of [760, 900, 1100, 1200, 1400, 1600, 2000]) {
      const pane = { width: paneWidth, height: 960 };
      let lastStage = 0;
      let lastRoom = 0;
      for (let width = SESSION_INFO_WIDTH.min; width <= SESSION_INFO_WIDTH.max; width += 2) {
        const stage = order.indexOf(sessionInfoStage("overlay", pane, width));
        expect(stage).toBeGreaterThanOrEqual(lastStage);
        lastStage = stage;
        if (order[stage] !== "push") continue;
        const panel = pushedWidth(paneWidth, width);
        const room = pushedRoom(paneWidth, panel);
        const chat = paneWidth - room;
        expect(pinnedFits(paneWidth, chat)).toBe(true);
        expect(pinnedEnd(paneWidth, chat)).toBeLessThanOrEqual(paneWidth - panel - 2 * FLOAT_MARGIN);
        // A wider panel never gives the chat back room it took.
        expect(room).toBeGreaterThanOrEqual(lastRoom);
        lastRoom = room;
      }
    }
    // Where the gutter stops holding the panel, the drag really moves the chat.
    const pane = { width: 1400, height: 960 };
    const pushing = Array.from({ length: 151 }, (_, i) => SESSION_INFO_WIDTH.min + 2 * i).filter(
      (width) => sessionInfoStage("overlay", pane, width) === "push",
    );
    expect(pushing.length).toBeGreaterThan(1);
    const roomAt = (width: number) => pushedRoom(1400, pushedWidth(1400, width));
    expect(roomAt(pushing[pushing.length - 1])).toBeGreaterThan(roomAt(pushing[0]));
  });

  // The stage at each pane width the browser suites open (thread-minimap-left-rail-stays,
  // session-info-overlay-toggle), at the panel's default width in a tall pane: by default it floats where
  // the gutter holds it (1600px), pushes where the gutter lacks room and the pinned column still fits
  // beside it (1200px), and lies over the chat elsewhere, at 1100px and 1084px too. Push always pushes at
  // 1600px and 1200px.
  test("pins the stage at each width the browser suites open", () => {
    const widths = [1600, 1200, 1100, 1084, 800, 780, 760];
    const stages = (placement: "overlay" | "push") =>
      widths.map((width) => sessionInfoStage(placement, { width, height: 900 }, SESSION_INFO_WIDTH.fallback));
    expect(stages("overlay")).toEqual(["float", "push", "overlay", "overlay", "overlay", "overlay", "overlay"]);
    expect(stages("push")).toEqual(["push", "push", "overlay", "overlay", "overlay", "overlay", "overlay"]);
  });
});
