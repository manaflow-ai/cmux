import { describe, expect, test } from "bun:test";
import {
  aimingAtCard,
  CARD_RESHOW_MS,
  HoverBridge,
  HoverBridgeGroup,
  HOVER_INTENT,
  type HoverClock,
  type Point,
} from "./hoverIntent";

class FakeClock implements HoverClock {
  now = 0;
  private next = 1;
  private timers: Array<{ at: number; id: number; run: () => void }> = [];

  set = (run: () => void, ms: number) => {
    const id = this.next++;
    this.timers.push({ at: this.now + ms, id, run });
    return id;
  };

  clear = (id: unknown) => {
    this.timers = this.timers.filter((timer) => timer.id !== id);
  };

  advance(ms: number) {
    const end = this.now + ms;
    for (;;) {
      const next = this.timers.filter((timer) => timer.at <= end).sort((a, b) => a.at - b.at)[0];
      if (!next) break;
      this.timers = this.timers.filter((timer) => timer !== next);
      this.now = next.at;
      next.run();
    }
    this.now = end;
  }
}

const trigger = { left: 20, top: 20, right: 120, bottom: 44 };
const card = { left: 132, top: 12, right: 360, bottom: 112 };
const point = (x: number, y: number): Point => ({ x, y });

describe("hover trigger/card bridge", () => {
  test("keeps a card open across the gap and closes after leaving the safe union", () => {
    const clock = new FakeClock();
    let opened = 0;
    let closed = 0;
    const bridge = new HoverBridge({
      clock,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (opened += 1),
      close: () => (closed += 1),
    });

    bridge.enter("trigger", trigger, point(60, 30));
    clock.advance(HOVER_INTENT.cardDwell);
    expect(opened).toBe(1);

    bridge.leave("trigger", trigger, point(124, 34));
    bridge.move(point(128, 28));
    clock.advance(HOVER_INTENT.cardGrace + 1);
    expect(closed).toBe(0);

    bridge.enter("card", card, point(132, 28));
    bridge.leave("card", card, point(500, 300));
    clock.advance(HOVER_INTENT.cardGrace - 1);
    expect(closed).toBe(0);
    clock.advance(1);
    expect(closed).toBe(1);
  });

  test("a brief exit and re-entry cancels the single close timer", () => {
    const clock = new FakeClock();
    let opened = 0;
    let closed = 0;
    const bridge = new HoverBridge({
      clock,
      dwell: 0,
      grace: HOVER_INTENT.cardGrace,
      open: () => (opened += 1),
      close: () => (closed += 1),
    });

    bridge.enter("trigger", trigger, point(60, 30), true);
    bridge.leave("trigger", trigger, point(500, 300));
    clock.advance(HOVER_INTENT.cardGrace - 1);
    bridge.enter("trigger", trigger, point(60, 30));
    clock.advance(1);
    expect(opened).toBe(1);
    expect(closed).toBe(0);
  });

  test("a menu hold suppresses the close timer until the menu releases", () => {
    const clock = new FakeClock();
    let closed = 0;
    const bridge = new HoverBridge({
      clock,
      dwell: 0,
      grace: HOVER_INTENT.cardGrace,
      open: () => {},
      close: () => (closed += 1),
    });

    bridge.enter("trigger", trigger, point(60, 30), true);
    bridge.hold();
    bridge.leave("trigger", trigger, point(500, 300));
    clock.advance(HOVER_INTENT.cardGrace + 1);
    expect(closed).toBe(0);
    bridge.release();
    clock.advance(HOVER_INTENT.cardGrace);
    expect(closed).toBe(1);
  });

  test("leaving near the trigger before dwell cancels without opening", () => {
    const clock = new FakeClock();
    let opened = 0;
    const bridge = new HoverBridge({
      clock,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (opened += 1),
      close: () => {},
    });

    bridge.enter("trigger", trigger, point(60, 30));
    bridge.leave("trigger", trigger, point(trigger.right + 4, trigger.bottom / 2));
    clock.advance(HOVER_INTENT.cardDwell + 1);
    expect(opened).toBe(0);
  });

  test("a later hover clears the old card bridge after the first card closes", () => {
    const clock = new FakeClock();
    let opened = 0;
    let closed = 0;
    const bridge = new HoverBridge({
      clock,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (opened += 1),
      close: () => (closed += 1),
    });

    bridge.enter("trigger", trigger, point(60, 30));
    clock.advance(HOVER_INTENT.cardDwell);
    bridge.enter("card", card, point(150, 30));
    bridge.leave("trigger", trigger, point(150, 30));
    bridge.leave("card", card, point(500, 300));
    clock.advance(HOVER_INTENT.cardGrace);
    expect(closed).toBe(1);

    bridge.update({ card: undefined });
    bridge.enter("trigger", trigger, point(60, 30));
    bridge.leave("trigger", trigger, point(trigger.right + 4, trigger.bottom / 2));
    clock.advance(HOVER_INTENT.cardDwell + 1);
    expect(opened).toBe(1);
  });

  test("pointer motion within the trigger does not cancel dwell", () => {
    const clock = new FakeClock();
    let opened = 0;
    const bridge = new HoverBridge({
      clock,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (opened += 1),
      close: () => {},
    });

    bridge.enter("trigger", trigger, point(60, 30));
    bridge.move(point(70, 31));
    clock.advance(HOVER_INTENT.cardDwell);
    expect(opened).toBe(1);
  });

  test("zero-sized JSDOM geometry does not keep a pinned card open", () => {
    const clock = new FakeClock();
    let closed = 0;
    const bridge = new HoverBridge({
      clock,
      dwell: 0,
      grace: HOVER_INTENT.cardGrace,
      open: () => {},
      close: () => (closed += 1),
    });
    const zero = { left: 0, top: 0, right: 0, bottom: 0 };

    // JSDOM's unstyled getBoundingClientRect() is all zeroes. This is the same
    // pointerout sequence ContextCard uses when its pinned card is pressed out.
    bridge.enter("trigger", zero, point(0, 0), true);
    bridge.enter("card", zero, point(0, 0), true);
    bridge.leave("trigger", zero, point(0, 0));
    bridge.leave("card", zero, point(0, 0));
    clock.advance(HOVER_INTENT.cardGrace);

    expect(closed).toBe(1);
  });

  test("entering a portal card while dwell is pending keeps a live dwell timer", () => {
    const clock = new FakeClock();
    let opened = 0;
    const bridge = new HoverBridge({
      clock,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (opened += 1),
      close: () => {},
    });

    bridge.enter("trigger", trigger, point(60, 30));
    bridge.update({ card });
    bridge.leave("trigger", trigger, point(124, 34));
    bridge.enter("card", card, point(132, 28));
    clock.advance(HOVER_INTENT.cardDwell);

    expect(opened).toBe(1);
  });

  test("a card above its trigger stays open across the whole gap, not just a strip at its nearest point", () => {
    const clock = new FakeClock();
    let closed = 0;
    const bridge = new HoverBridge({
      clock,
      dwell: 0,
      grace: HOVER_INTENT.cardGrace,
      open: () => {},
      close: () => (closed += 1),
    });
    const below = { left: 20, top: 200, right: 120, bottom: 224 };
    const above = { left: 20, top: 40, right: 360, bottom: 170 };

    bridge.enter("trigger", below, point(110, 210), true);
    bridge.update({ card: above });
    bridge.leave("trigger", below, point(118, 199));
    // Heading for the card's far right corner, far from the nearest-point strip.
    bridge.move(point(230, 185));
    clock.advance(HOVER_INTENT.cardGrace + 1);
    expect(closed).toBe(0);

    // Past the trigger's own bottom edge is not the gap: the next row below takes over.
    bridge.move(point(110, 250));
    clock.advance(HOVER_INTENT.cardGrace);
    expect(closed).toBe(1);
  });
});

describe("HoverBridgeGroup handover and warm reshow", () => {
  const linkA = { left: 20, top: 200, right: 110, bottom: 222 };
  const linkB = { left: 116, top: 200, right: 206, bottom: 222 }; // only 6px from linkA (inside HOVER_BRIDGE_PADDING)
  const cardA = { left: 20, top: 40, right: 360, bottom: 180 };
  const cardB = { left: 116, top: 40, right: 456, bottom: 180 };

  test("moving directly from link A to adjacent link B closes A at 0ms and opens B at 0ms", () => {
    const clock = new FakeClock();
    const group = new HoverBridgeGroup(CARD_RESHOW_MS, clock);
    let openA = false;
    let openB = false;
    const bridgeA = new HoverBridge({
      group,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (openA = true),
      close: () => (openA = false),
    });
    const bridgeB = new HoverBridge({
      group,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (openB = true),
      close: () => (openB = false),
    });

    bridgeA.enter("trigger", linkA, point(60, 210));
    clock.advance(HOVER_INTENT.cardDwell);
    expect(openA).toBe(true);
    bridgeA.update({ card: cardA });

    // Move horizontally into adjacent link B (even though link B lies inside link A's 10px padding!).
    bridgeA.leave("trigger", linkA, point(112, 210));
    bridgeB.enter("trigger", linkB, point(124, 210));
    expect(openA).toBe(false);
    expect(openB).toBe(true);
  });

  test("leaving card A into empty space keeps the group warm for CARD_RESHOW_MS, then cools", () => {
    const clock = new FakeClock();
    const group = new HoverBridgeGroup(CARD_RESHOW_MS, clock);
    let openA = false;
    let openB = false;
    const bridgeA = new HoverBridge({
      group,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (openA = true),
      close: () => (openA = false),
    });
    const bridgeB = new HoverBridge({
      group,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (openB = true),
      close: () => (openB = false),
    });

    bridgeA.enter("trigger", linkA, point(60, 210));
    clock.advance(HOVER_INTENT.cardDwell);
    bridgeA.update({ card: cardA });
    bridgeA.leave("trigger", linkA, point(500, 300));
    clock.advance(HOVER_INTENT.cardGrace);
    expect(openA).toBe(false);
    expect(group.warm).toBe(true);

    // Within CARD_RESHOW_MS: link B opens immediately (0ms).
    clock.advance(CARD_RESHOW_MS - 1);
    bridgeB.enter("trigger", linkB, point(150, 210));
    expect(openB).toBe(true);
    bridgeB.update({ card: cardB });

    // Leave B and wait past grace + CARD_RESHOW_MS: group cools -> cold dwell required again.
    bridgeB.leave("trigger", linkB, point(500, 300));
    clock.advance(HOVER_INTENT.cardGrace + CARD_RESHOW_MS);
    expect(openB).toBe(false);
    expect(group.warm).toBe(false);

    bridgeA.enter("trigger", linkA, point(60, 210));
    expect(openA).toBe(false);
    clock.advance(HOVER_INTENT.cardDwell - 1);
    expect(openA).toBe(false);
    clock.advance(1);
    expect(openA).toBe(true);
  });

  test("crossing an intervening link while heading straight into card A preserves card A, then switches after cardAim if paused", () => {
    const clock = new FakeClock();
    const group = new HoverBridgeGroup(CARD_RESHOW_MS, clock);
    const lowerLink = { left: 20, top: 220, right: 120, bottom: 242 };
    const middleLink = { left: 20, top: 190, right: 120, bottom: 212 };
    const upperCard = { left: 20, top: 40, right: 360, bottom: 180 };
    let openA = false;
    let openB = false;
    const bridgeA = new HoverBridge({
      group,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (openA = true),
      close: () => (openA = false),
    });
    const bridgeB = new HoverBridge({
      group,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (openB = true),
      close: () => (openB = false),
    });

    bridgeA.enter("trigger", lowerLink, point(60, 230));
    clock.advance(HOVER_INTENT.cardDwell);
    bridgeA.update({ card: upperCard });
    expect(openA).toBe(true);

    // Move straight up from lowerLink across middleLink heading toward upperCard.
    bridgeA.leave("trigger", lowerLink, point(60, 218));
    bridgeB.enter("trigger", middleLink, point(60, 200));
    expect(openA).toBe(true);
    expect(openB).toBe(false);

    // If the pointer continues into upperCard and leaves middleLink, card A stays uninterrupted.
    bridgeB.leave("trigger", middleLink, point(60, 175));
    bridgeA.enter("card", upperCard, point(60, 175));
    clock.advance(HOVER_INTENT.cardAim + 10);
    expect(openA).toBe(true);
    expect(openB).toBe(false);

    // Leaving upperCard down onto middleLink is leaving (not aiming), so it swaps at 0ms.
    bridgeA.leave("card", upperCard, point(60, 170));
    bridgeB.enter("trigger", middleLink, point(60, 200));
    expect(openA).toBe(false);
    expect(openB).toBe(true);

    // Now test actually pausing on an intervening link while heading straight up toward upperCard.
    bridgeB.stop();
    bridgeA.enter("trigger", lowerLink, point(60, 230), true);
    bridgeA.update({ card: upperCard });
    bridgeA.leave("trigger", lowerLink, point(60, 218));
    bridgeB.enter("trigger", middleLink, point(60, 200));
    expect(openA).toBe(true);
    expect(openB).toBe(false);
    clock.advance(HOVER_INTENT.cardAim - 1);
    expect(openA).toBe(true);
    expect(openB).toBe(false);
    clock.advance(1);
    expect(openA).toBe(false);
    expect(openB).toBe(true);
  });

  test("an active menu hold prevents passive hover takeover; explicit stop cools the group", () => {
    const clock = new FakeClock();
    const group = new HoverBridgeGroup(CARD_RESHOW_MS, clock);
    let openA = false;
    let openB = false;
    const bridgeA = new HoverBridge({
      group,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (openA = true),
      close: () => (openA = false),
    });
    const bridgeB = new HoverBridge({
      group,
      dwell: HOVER_INTENT.cardDwell,
      grace: HOVER_INTENT.cardGrace,
      open: () => (openB = true),
      close: () => (openB = false),
    });

    bridgeA.enter("trigger", linkA, point(60, 210), true);
    bridgeA.hold();
    bridgeB.enter("trigger", linkB, point(150, 210));
    expect(openA).toBe(true);
    expect(openB).toBe(false);

    bridgeA.release();
    bridgeA.stop();
    expect(openA).toBe(false);
    expect(group.warm).toBe(false);

    // After explicit dismissal, next hover starts cold.
    bridgeB.enter("trigger", linkB, point(150, 210));
    expect(openB).toBe(false);
    clock.advance(HOVER_INTENT.cardDwell);
    expect(openB).toBe(true);
  });

  test("aimingAtCard rejects horizontal sweeps and moves starting inside the card", () => {
    const cardAbove = { left: 20, top: 40, right: 360, bottom: 180 };
    expect(aimingAtCard(point(60, 210), point(150, 210), cardAbove)).toBe(false);
    expect(aimingAtCard(point(60, 210), point(150, 205), cardAbove)).toBe(false);
    expect(aimingAtCard(point(60, 210), point(60, 190), cardAbove)).toBe(true);
    // Starting inside the card is leaving, not aiming.
    expect(aimingAtCard(point(100, 100), point(100, 20), cardAbove)).toBe(false);
    expect(aimingAtCard(point(100, 100), point(100, 210), cardAbove)).toBe(false);
  });
});
