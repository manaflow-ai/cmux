import { describe, expect, test } from "bun:test";
import { withHeldRow } from "./listHeldRow";
import { makeRig, makeRows } from "./listTestRig";

// The rig's page: a view 400 px high, rows estimated at 50 px with 8 px between them, and 16 px over
// the first row (the thread's padding). A row's top lies at 16 + 58 x its index in the content.

describe("the row that holds the view", () => {
  test("is kept with the kept rows until the page drew it once", () => {
    const kept = [{ id: "a", index: 0 }];
    expect(withHeldRow(kept, undefined, () => false)).toBe(kept);
    expect(withHeldRow(kept, { id: "b", index: 4 }, () => true)).toBe(kept);
    expect(withHeldRow(kept, { id: "a", index: 0 }, () => false)).toBe(kept);
    expect(withHeldRow(kept, { id: "b", index: 4 }, () => false)).toEqual([...kept, { id: "b", index: 4 }]);
  });

  test("a chat opens deep in a row drawn far taller than its estimate, at that row and pixel", () => {
    // The reader left the chat 2500 px into row 40, which is 3000 px high. Its estimate is 50 px, so
    // the place lies 42 rows later by the estimates, and row 40 is not among the rows around it.
    const rig = makeRig({ rows: makeRows(200), openAt: { rowId: "row-40", offset: 2500 } });
    rig.setHeight("row-40", 3000);
    rig.render();
    for (let frame = 0; frame < 4; frame += 1) rig.advance(16);
    expect(rig.engine.following).toBe(false);
    // The offset counts from the row's place in the rows: the thread's 16 px lie over it.
    expect(rig.screenY("row-40")).toBe(16 - 2500);
    expect(rig.scroller.scrollTop).toBe(40 * 58 + 2500);
    // The row after it starts under the view: nothing of a later row is at the view's top.
    expect(rig.screenY("row-41")).toBe(16 - 2500 + 3000 + 8);
  });

  test("the opened view tells no new place, and the place it holds is the one it opened at", () => {
    const rig = makeRig({ rows: makeRows(200), openAt: { rowId: "row-40", offset: 2500 } });
    rig.setHeight("row-40", 3000);
    const told: unknown[] = [];
    rig.engine.listen({ rested: (place) => told.push(place) });
    rig.render();
    for (let frame = 0; frame < 4; frame += 1) rig.advance(16);
    rig.advance(1000);
    expect(told).toEqual([]);
    expect(rig.engine.place()).toEqual({ rowId: "row-40", offset: 2500 });
  });

  test("a row read once is let go with the window: the view rests where its drawn height puts it", () => {
    // The place is deeper than the row is drawn (it was told at another width): the view lies past
    // the row, and the row is mounted only until its height is read.
    const rig = makeRig({ rows: makeRows(200), openAt: { rowId: "row-40", offset: 2500 } });
    rig.render();
    for (let frame = 0; frame < 4; frame += 1) rig.advance(16);
    expect(rig.scroller.scrollTop).toBe(40 * 58 + 2500);
    expect(rig.mountedIds()).not.toContain("row-40");
    expect(rig.mountedIds().length).toBeLessThan(40);
  });

  test("a jump deep into a row not read yet lands at that pixel, and a reconnect keeps the place", () => {
    const rows = makeRows(200);
    const rig = makeRig({ rows, loadsOlder: true });
    rig.setHeight("row-40", 3000);
    rig.render();
    // The view goes from the chat's end to row 40, its offset 2500 px under the row's place: 42 rows
    // later by the estimates.
    rig.engine.scrollToRow("row-40", 0, 2500);
    for (let frame = 0; frame < 4; frame += 1) rig.advance(16);
    expect(rig.screenY("row-40")).toBe(16 - 2500);
    // A reconnect draws the newest tail: the row and every row near it leave, and the view waits at
    // the oldest row.
    rig.update({ rows: rows.slice(150) });
    expect(rig.screenY("row-150")).toBe(0);
    // Pages read again bring the row back.
    rig.update({ rows });
    for (let frame = 0; frame < 4; frame += 1) rig.advance(16);
    expect(rig.screenY("row-40")).toBe(16 - 2500);
  });
});
