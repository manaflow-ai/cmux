import { describe, expect, test } from "bun:test";
import { estimateOf, makeRig, makeRows } from "./listTestRig";

// The rig's page (listEngine.test.ts): a view 400 px high, rows 50 px with 8 px between them, 16 px
// over the first row and 7 px under the last one. 100 rows end the content at 5815: the end is at 5415.
const END = 5415;

describe("the heights the engine places rows by", () => {
  test("a row mounted again at the height kept for it is placed by it, though that height held no more while it was away", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.setHeight("row-99", 120);
    rig.render();
    expect(rig.engine.placed()!.geometry.heightAt(99)).toBe(120);
    // The reader goes far up: the last rows are mounted no more.
    rig.scroll(-3000);
    for (let frame = 0; frame < 20; frame += 1) rig.advance(16);
    expect(rig.mountedIds()).not.toContain("row-99");
    // The row's next version comes while it is away: the height read for the last one places it no more.
    const next = rows.map((row) => (row.id === "row-99" ? { ...row, version: 2 } : row));
    rig.update({ rows: next, estimate: estimateOf(next) });
    expect(rig.engine.placed()!.geometry.heightAt(99)).toBe(50);
    // Back at the end the row is drawn as high as before: its read is the height already kept, and it
    // still places the row and the rows around it.
    rig.engine.pin();
    rig.render();
    expect(rig.mountedIds()).toContain("row-99");
    expect(rig.engine.placed()!.geometry.heightAt(99)).toBe(120);
    expect(rig.scroller.scrollTop).toBe(END + 70);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 120);
    expect(rig.screenY("row-98")).toBe(400 - 7 - 120 - 8 - 50);
  });

  test("a frame React planned and never committed leaves no mark: the next commit places by the page", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    rig.resize("row-98", 150);
    const top = rig.screenY("row-99");
    // A render React sets aside (a transition that suspends): other rows, another estimate, never drawn.
    const fewer = rows.slice(0, 98);
    const planned = rig.engine.plan({ ...rig.frame.input, rows: fewer, estimate: estimateOf(fewer, 20) });
    expect(planned.input.rows.length).toBe(98);
    expect(rig.screenY("row-99")).toBe(top);
    // An urgent commit of one more row: the row over it is placed by the height the page drew it at.
    rig.update({ rows: [...rows, ...makeRows(1, 100)] });
    expect(rig.engine.placed()!.geometry.heightAt(98)).toBe(150);
    expect(rig.screenY("row-100")).toBe(400 - 7 - 50);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 50 - 8 - 50);
    expect(rig.screenY("row-98")).toBe(400 - 7 - 50 - 8 - 50 - 8 - 150);
  });

  test("a row's size report places the rows under it in the same pass, with no render and whatever input waits", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    for (let frame = 0; frame < 20; frame += 1) rig.advance(16);
    // Chromium's input-pending signal: the engine's pass is no render, so it has nothing to put off.
    const scope = globalThis as { navigator?: { scheduling?: unknown } };
    const had = scope.navigator;
    Object.defineProperty(globalThis, "navigator", {
      configurable: true,
      value: { ...had, scheduling: { isInputPending: () => true } },
    });
    try {
      const renders = rig.renders;
      const top = rig.screenY("row-97")!;
      rig.resize("row-98", 150);
      expect(rig.renders).toBe(renders);
      // The view follows: the rows over the taller one go up by what it grew.
      expect(rig.screenY("row-97")).toBe(top - 100);
      expect(rig.screenY("row-99")).toBe(400 - 7 - 50);
      expect(rig.screenY("row-98")).toBe(400 - 7 - 50 - 8 - 150);
    } finally {
      Object.defineProperty(globalThis, "navigator", { configurable: true, value: had });
    }
  });
});
