import { describe, expect, test } from "bun:test";
import { estimateOf, makeRig, makeRows } from "./listTestRig";

// The rig's page: a view 400 px high, rows estimated at 50 px with 8 px between them, 16 px over the
// first row (the thread's padding) and 7 px under the last one (the composer gap).
// 100 rows: the rows end at 100 x 58 - 8 = 5792, the content at 16 + 5792 + 7 = 5815, the end at 5415.
const END = 5415;

describe("a chat opens", () => {
  test("at its end, following, with only the rows near the view mounted", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    expect(rig.scroller.scrollTop).toBe(END);
    expect(rig.engine.following).toBe(true);
    expect(rig.frame.behind).toBe(false);
    // The last row ends 7 px over the view's foot.
    expect(rig.screenY("row-99")).toBe(400 - 7 - 50);
    expect(rig.mountedIds().length).toBeLessThan(30);
    expect(rig.mountedIds()).toContain("row-99");
    expect(rig.mountedIds()).not.toContain("row-0");
  });

  test("a chat with no rows waits for no frame", () => {
    const rig = makeRig({ rows: [] });
    rig.render();
    for (let frame = 0; frame < 3; frame += 1) rig.advance(16);
    expect(rig.pendingFrames).toBe(0);
    expect(rig.frame.window).toEqual({ first: 0, last: 0 });
  });

  test("a chat shorter than the view rests at the top and does not scroll", () => {
    const rig = makeRig({ rows: makeRows(3) });
    rig.render();
    expect(rig.scroller.scrollTop).toBe(0);
    expect(rig.screenY("row-0")).toBe(16);
    expect(rig.screenY("row-1")).toBe(16 + 58);
  });

  test("a short chat with older history to load rests at the view's foot", () => {
    const rig = makeRig({ rows: makeRows(3), loadsOlder: true });
    rig.render();
    // Three rows are 166 px: the last one ends 7 px over the foot.
    expect(rig.screenY("row-2")).toBe(400 - 7 - 50);
    expect(rig.events.nearTop).toEqual([false]);
  });

  test("rows drawn at other heights than estimated are placed by them before the frame paints", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.setHeight("row-99", 120);
    rig.setHeight("row-98", 20);
    rig.render();
    expect(rig.scroller.scrollTop).toBe(END + 70 - 30);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 120);
    expect(rig.screenY("row-98")).toBe(400 - 7 - 120 - 8 - 20);
  });
});

describe("following", () => {
  test("a row that grows at the end keeps the end in view, without a render", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    const renders = rig.renders;
    rig.resize("row-99", 250);
    expect(rig.scroller.scrollTop).toBe(END + 200);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 250);
    expect(rig.renders).toBe(renders);
  });

  test("a row that arrives is followed", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    rig.update({ rows: [...rows, ...makeRows(2, 100)] });
    expect(rig.scroller.scrollTop).toBe(END + 2 * 58);
    expect(rig.screenY("row-101")).toBe(400 - 7 - 50);
  });

  test("the end holds to a fraction of a px: a whole scroll offset and the thread's shift", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.setHeight("row-99", 50.25);
    rig.render();
    expect(rig.scroller.scrollTop).toBe(END + 1);
    expect(rig.scroller.thread.style.top).toBe("0.75px");
    expect(rig.screenY("row-99")).toBe(400 - 7 - 50.25);
  });

  test("a wheel tick up stops following before its scroll event: a row arriving in between pulls nothing", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    rig.scroller.dispatch("wheel", { deltaY: -40 });
    expect(rig.engine.following).toBe(false);
    const before = rig.screenY("row-95");
    rig.update({ rows: [...rows, ...makeRows(1, 100)] });
    expect(rig.screenY("row-95")).toBe(before);
    expect(rig.scroller.scrollTop).toBe(END);
  });

  test("a wheel tick up that scrolls nothing follows again: a scroller inside a row took it", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    rig.scroller.dispatch("wheel", { deltaY: -40, deltaX: 0 });
    expect(rig.engine.following).toBe(false);
    // Two frames with no scroll event.
    rig.advance(16);
    rig.advance(16);
    expect(rig.engine.following).toBe(true);
    rig.update({ rows: [...rows, ...makeRows(1, 100)] });
    expect(rig.scroller.scrollTop).toBe(END + 58);
  });

  test("a wheel tick up whose scroll comes stays stopped", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-40);
    rig.advance(16);
    rig.advance(16);
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).toBe(END - 40);
  });

  test("a sideways swipe keeps following", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroller.dispatch("wheel", { deltaY: -0.5, deltaX: 30 });
    expect(rig.engine.following).toBe(true);
  });

  test("a pane hidden while rows arrive shows again at its end, following", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    rig.show(false);
    rig.update({ rows: [...rows, ...makeRows(5, 100)] });
    // Shown again, the scroller has the offset it was hidden at.
    rig.show(true);
    expect(rig.scroller.scrollTop).toBe(END + 5 * 58);
    expect(rig.engine.following).toBe(true);
    rig.scroll(0, false);
    expect(rig.engine.following).toBe(true);
  });

  test("a pane that hid and showed again with no size report follows again", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    // Hidden for a moment at the same size: the scroll event reads no box, and no size report comes.
    rig.scroller.hidden = true;
    rig.scroll(0, false);
    rig.scroller.hidden = false;
    rig.update({ rows: [...rows, ...makeRows(5, 100)] });
    expect(rig.scroller.scrollTop).toBe(END + 5 * 58);
    expect(rig.engine.following).toBe(true);
  });

  test("a wheel tick down keeps following", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroller.dispatch("wheel", { deltaY: 40 });
    expect(rig.engine.following).toBe(true);
  });
});

describe("the reader scrolled up", () => {
  const scrolledUp = () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    rig.scroll(-1000);
    return { rig, rows };
  };

  test("stops following and shows Jump to latest", () => {
    const { rig } = scrolledUp();
    expect(rig.engine.following).toBe(false);
    expect(rig.frame.pinned).toBe(false);
    expect(rig.frame.behind).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END - 1000);
  });

  test("rows that arrive or grow under the view move nothing in it", () => {
    const { rig, rows } = scrolledUp();
    const writes = rig.scroller.writes;
    const visible = rig.mountedIds().filter((id) => {
      const y = rig.screenY(id)!;
      return y > -50 && y < 400;
    });
    const before = visible.map((id) => rig.screenY(id));
    rig.update({ rows: [...rows, ...makeRows(3, 100)] });
    // A mounted row under the view's foot.
    const under = rig.mountedIds().find((id) => rig.screenY(id)! > 400)!;
    expect(under).toBeDefined();
    rig.resize(under, 300);
    expect(visible.map((id) => rig.screenY(id))).toEqual(before);
    expect(rig.scroller.writes).toBe(writes);
  });

  test("a row that changes height above the view moves nothing in it: the offset takes the change", () => {
    const { rig } = scrolledUp();
    // The view's top is at 4415: row 75 starts at 16 + 75 x 58 = 4366 and ends at 4416, row 76 is the first whole row in view.
    const above = rig.mountedIds().find((id) => rig.screenY(id)! + 50 < 0)!;
    const before = rig.screenY("row-78");
    const top = rig.scroller.scrollTop;
    rig.resize(above, 130);
    expect(rig.screenY("row-78")).toBe(before);
    expect(rig.scroller.scrollTop).toBe(top + 80);
    rig.resize(above, 10);
    expect(rig.screenY("row-78")).toBe(before);
    expect(rig.scroller.scrollTop).toBe(top - 40);
  });

  test("rows mounted above the view at other heights than estimated move nothing in it", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    for (let index = 0; index < 90; index += 1) rig.setHeight(`row-${index}`, 50 + (index % 7) * 9);
    rig.render();
    for (let step = 0; step < 40; step += 1) {
      const visible = rig.mountedIds().filter((id) => rig.screenY(id)! > 100 && rig.screenY(id)! < 300);
      const before = visible.map((id) => rig.screenY(id)!);
      rig.scroll(-90);
      expect(visible.map((id) => Math.round((rig.screenY(id)! - 90) * 100) / 100)).toEqual(before);
    }
  });

  test("a page of older rows above keeps the reader's place", () => {
    const { rig, rows } = scrolledUp();
    const before = rig.screenY("row-78");
    rig.update({ rows: [...makeRows(40, 1000), ...rows] });
    expect(rig.screenY("row-78")).toBe(before);
    expect(rig.scroller.scrollTop).toBe(END - 1000 + 40 * 58);
  });

  test("rows that leave above the view keep the reader's place, though the browser clamps the offset first", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    rig.scroll(-150);
    expect(rig.engine.following).toBe(false);
    const before = rig.screenY("row-97");
    // Ten rows above the view leave. React's commit shortens the content by 580 px, so the browser
    // clamps the offset to the new end (4835) before the engine's pass reads it.
    rig.update({ rows: [...rows.slice(0, 60), ...rows.slice(70)] });
    expect(rig.engine.following).toBe(false);
    expect(rig.screenY("row-97")).toBe(before);
    expect(rig.scroller.scrollTop).toBe(END - 150 - 580);
  });

  test("the row that held the reader's place leaves: the view stays, and holds as rows above change", () => {
    const { rig, rows } = scrolledUp();
    // The view's top is in row 75, which holds the place.
    const before = rig.screenY("row-78");
    rig.update({ rows: rows.filter((row) => row.id !== "row-75") });
    expect(rig.screenY("row-78")).toBe(before);
    const above = rig.mountedIds().find((id) => rig.screenY(id)! + 50 < -60)!;
    rig.resize(above, 300);
    expect(rig.screenY("row-78")).toBe(before);
  });

  test("after a fling up, Jump to latest mounts the rows near the end only", () => {
    const { rig } = scrolledUp();
    for (let step = 0; step < 20; step += 1) rig.scroll(-120);
    rig.engine.pin();
    rig.render();
    // The view and a viewport and a half above it: 1,000 px of 58 px rows.
    expect(rig.mountedIds().length).toBeLessThan(22);
  });

  test("Jump to latest goes back to the end and follows", () => {
    const { rig } = scrolledUp();
    rig.engine.pin();
    rig.render();
    expect(rig.scroller.scrollTop).toBe(END);
    expect(rig.engine.following).toBe(true);
    expect(rig.frame.behind).toBe(false);
  });

  test("scrolling back to the end follows again", () => {
    const { rig } = scrolledUp();
    rig.scroll(1000);
    expect(rig.engine.following).toBe(true);
    rig.resize("row-99", 90);
    expect(rig.scroller.scrollTop).toBe(END + 40);
  });

  test("a scroll mounts a few rows a frame, and every row in view is mounted in its frame", () => {
    const { rig } = scrolledUp();
    for (let frame = 0; frame < 30; frame += 1) rig.advance(16);
    let most = 0;
    for (let step = 0; step < 60; step += 1) {
      const before = new Set(rig.mountedIds());
      rig.scroll(-60);
      rig.advance(16);
      most = Math.max(most, rig.mountedIds().filter((id) => !before.has(id)).length);
      const shown = rig.engine.onScreen()!;
      for (let index = shown.first; index < shown.last; index += 1)
        expect(rig.screenY(shown.rows[index]!.id)).toBeDefined();
    }
    // 60 px a frame is about one row: the step is a few rows, never a viewport of them.
    expect(most).toBeLessThanOrEqual(4);
  });

  test("a far move (a thumb drag) mounts the rows in view, then a few rows a frame", () => {
    const rig = makeRig({ rows: makeRows(400) });
    rig.render();
    for (let frame = 0; frame < 30; frame += 1) rig.advance(16);
    rig.scroll(-15000, false);
    const landed = rig.mountedIds().length;
    const shown = rig.engine.onScreen()!;
    for (let index = shown.first; index < shown.last; index += 1)
      expect(rig.screenY(shown.rows[index]!.id)).toBeDefined();
    // The view and half a viewport each side is 14 rows; a step is at most half a viewport of rows, 4 a side.
    expect(landed).toBeLessThanOrEqual(14 + 2 * 4);
    let most = 0;
    for (let frame = 0; frame < 30; frame += 1) {
      const before = rig.mountedIds().length;
      rig.advance(16);
      most = Math.max(most, rig.mountedIds().length - before);
    }
    expect(most).toBeLessThanOrEqual(2 * 4);
    // The window still reaches its margin: a viewport and a half each side of [7815, 8215).
    expect(rig.frame.window.first).toBeLessThanOrEqual(124);
    expect(rig.frame.window.last).toBeGreaterThanOrEqual(152);
  });

  test("at rest the window grows to a viewport and a half each side, then renders no more", () => {
    const { rig } = scrolledUp();
    for (let frame = 0; frame < 40; frame += 1) rig.advance(16);
    // The view is [4415, 4815): the margin [3815, 5415) holds rows 65 to 93, and rows mounted on the
    // way here stay within a viewport more (from row 58).
    expect(rig.frame.window).toEqual({ first: 58, last: 94 });
    const renders = rig.renders;
    for (let frame = 0; frame < 10; frame += 1) rig.advance(16);
    rig.scroll(-30);
    expect(rig.renders).toBe(renders);
  });

  test("near the first loaded row, older history is asked for once per page", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows, loadsOlder: true });
    rig.render();
    expect(rig.events.nearTop).toEqual([]);
    rig.scroll(-(END - 2000));
    expect(rig.events.nearTop).toEqual([true]);
    rig.scroll(-100);
    expect(rig.events.nearTop).toEqual([true]);
    rig.update({ rows: [...makeRows(10, 1000), ...rows] });
    rig.scroll(-100);
    expect(rig.events.nearTop.length).toBe(2);
  });

  test("older history is asked for again on the next visit to the top", () => {
    const rig = makeRig({ rows: makeRows(100), loadsOlder: true });
    rig.render();
    rig.scroll(-(END - 2000));
    expect(rig.events.nearTop.length).toBe(1);
    rig.scroll(1000);
    rig.scroll(-1000);
    expect(rig.events.nearTop.length).toBe(2);
  });

  test("a read of older history that brought no page is asked for again while the view stays near the top", async () => {
    const rig = makeRig({ rows: makeRows(100), loadsOlder: true });
    rig.older.read = () => Promise.resolve();
    rig.render();
    rig.scroll(-(END - 2000));
    expect(rig.events.nearTop.length).toBe(1);
    // While the read is out, nothing asks again.
    rig.scroll(-100);
    expect(rig.events.nearTop.length).toBe(1);
    await Promise.resolve();
    await Promise.resolve();
    rig.advance(400);
    expect(rig.events.nearTop.length).toBe(1);
    rig.advance(200);
    expect(rig.events.nearTop.length).toBe(2);
  });

  test("a page that lands is followed by the ask for the next one, with no scroll", async () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows, loadsOlder: true });
    let settle = () => {};
    rig.older.read = () => new Promise<void>((done) => (settle = done));
    rig.render();
    rig.scroll(-(END - 500));
    expect(rig.events.nearTop.length).toBe(1);
    rig.update({ rows: [...makeRows(10, 1000), ...rows] });
    expect(rig.events.nearTop.length).toBe(1);
    settle();
    await Promise.resolve();
    await Promise.resolve();
    expect(rig.events.nearTop.length).toBe(2);
  });
});

describe("a row the reader opens something in", () => {
  test("stays where it is, also at the end, and the view stops following what it no longer shows", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    const before = rig.screenY("row-97");
    rig.engine.holdRow("row-97");
    rig.resize("row-97", 400);
    expect(rig.screenY("row-97")).toBe(before);
    expect(rig.scroller.scrollTop).toBe(END);
    // The fold's motion is over: the end is now under the view.
    rig.advance(500);
    rig.resize("row-99", 60);
    expect(rig.engine.following).toBe(false);
    expect(rig.screenY("row-97")).toBe(before);
  });

  test("shows Jump to latest when its motion is over, with nothing else to run a pass", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.holdRow("row-97");
    rig.resize("row-97", 2000);
    expect(rig.frame.behind).toBe(false);
    rig.advance(500);
    expect(rig.engine.following).toBe(false);
    expect(rig.frame.behind).toBe(true);
  });

  test("goes on following a reply that grows under it, when what it opened changed no height", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.holdRow("row-97");
    rig.resize("row-99", 90);
    expect(rig.scroller.scrollTop).toBe(END + 40);
    rig.advance(500);
    expect(rig.engine.following).toBe(true);
    rig.resize("row-99", 130);
    expect(rig.scroller.scrollTop).toBe(END + 80);
  });

  test("a reply that grew under it first: the row then holds from where it is", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.holdRow("row-97");
    rig.resize("row-99", 90);
    const before = rig.screenY("row-97");
    rig.resize("row-97", 400);
    expect(rig.screenY("row-97")).toBe(before);
  });

  test("a second toggle while a row is held keeps the view where it is", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.holdRow("row-97");
    rig.resize("row-97", 400);
    const before = rig.screenY("row-96");
    // The end is 350 px under the view now: this hold follows nothing.
    rig.engine.holdRow("row-96");
    rig.resize("row-99", 60);
    expect(rig.screenY("row-96")).toBe(before);
  });

  test("goes on following when what it opened changed no height", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.holdRow("row-97");
    rig.advance(500);
    rig.resize("row-99", 90);
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END + 40);
  });
});

describe("the view", () => {
  test("a taller view at the end shows more above and keeps the last row over the foot", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroller.clientHeight = 600;
    rig.update({ viewHeight: 600 });
    expect(rig.engine.following).toBe(true);
    expect(rig.screenY("row-99")).toBe(600 - 7 - 50);
  });

  test("a bottom stack over the view's foot takes room under the last row", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.update({ dockSpace: 88 });
    // The stack's reach, the rest gap and the band under the last row.
    expect(rig.screenY("row-99")).toBe(400 - 88 - 56 - 3 - 50);
  });

  test("another chat starts at its own end with none of the last chat's heights", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.setHeight("row-99", 300);
    rig.render();
    rig.scroll(-2000);
    rig.setHeight("row-99", 50);
    rig.update({ rows: makeRows(100), sessionId: "other" });
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END);
  });

  test("a row that draws nothing asks for one render, so its gaps go too", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    const renders = rig.renders;
    rig.resize("row-98", 0);
    rig.advance(16);
    expect(rig.renders).toBe(renders + 1);
  });

  test("passes that rendered nothing are followed by one render that brings React's props level", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    const renders = rig.renders;
    rig.resize("row-99", 70);
    rig.resize("row-99", 90);
    expect(rig.renders).toBe(renders);
    rig.advance(200);
    expect(rig.renders).toBe(renders + 1);
    expect(rig.frame.layout.totalHeight).toBe(5815 + 40);
  });

  test("a new estimate object for the same rows keeps the drawn heights", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.setHeight("row-99", 120);
    rig.render();
    rig.update({ estimate: estimateOf(rows) });
    expect(rig.screenY("row-99")).toBe(400 - 7 - 120);
  });
});

describe("the reader's place", () => {
  test("is the row at the view's top and the offset into it, or null at the end", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    expect(rig.engine.place()).toBeNull();
    expect(rig.engine.inView()).toBeNull();
    rig.scroll(-1000);
    // The offset is 4415: row 76 starts at 76 x 58 = 4408 in the rows' own offsets.
    expect(rig.engine.place()).toEqual({ rowId: "row-76", offset: 7 });
    expect(rig.engine.inView()).toEqual([
      "row-75",
      "row-76",
      "row-77",
      "row-78",
      "row-79",
      "row-80",
      "row-81",
      "row-82",
    ]);
  });

  test("is told to the owner once the scroll rests, and at once after a jump", () => {
    const rig = makeRig({ rows: makeRows(100) });
    const places: unknown[] = [];
    rig.engine.listen({ rested: (place) => places.push(place) });
    rig.render();
    rig.scroll(-500);
    rig.scroll(-500);
    expect(places).toEqual([]);
    rig.advance(450);
    expect(places).toEqual([{ rowId: "row-76", offset: 7 }]);
    rig.engine.pin();
    expect(places).toEqual([{ rowId: "row-76", offset: 7 }, null]);
    expect(rig.engine.scrollToRow("row-10")).toBe(true);
    expect(places.at(-1)).toEqual({ rowId: "row-10", offset: 0 });
    expect(rig.engine.scrollToRow("no-such-row")).toBe(false);
  });

  test("a chat opens at the place it was left, and that place holds as rows above are measured", () => {
    const rig = makeRig({ rows: makeRows(100), openAt: { rowId: "row-40", offset: 30 } });
    for (let index = 0; index < 40; index += 1) rig.setHeight(`row-${index}`, 80);
    rig.render();
    expect(rig.engine.following).toBe(false);
    // The view's top lies 30 px under the row's top in the rows' offsets: 16 px of that is the thread's padding.
    expect(rig.screenY("row-40")).toBe(16 - 30);
    expect(rig.engine.place()).toEqual({ rowId: "row-40", offset: 30 });
    rig.scroll(-300);
    rig.scroll(300);
    expect(rig.screenY("row-40")).toBe(16 - 30);
  });

  test("a chat whose kept row is not loaded opens at its end", () => {
    const rig = makeRig({ rows: makeRows(100), openAt: { rowId: "gone", offset: 30 } });
    rig.render();
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END);
  });
});
