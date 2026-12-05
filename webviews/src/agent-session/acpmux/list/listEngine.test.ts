import { describe, expect, jest, test } from "bun:test";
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

  // test/support/transcriptScrolledUpStays.ts, "then a layout change to the end": a press on text, a
  // sideways wheel, a wheel a scroller inside a row takes and a key up hold the reader's input, and
  // none of them scrolls the list down.
  test("an offset that lands at the end with no input of the reader's that scrolls down leaves them where they are", () => {
    for (const input of [
      { deltaY: 0, deltaX: 60 },
      { deltaY: -1, deltaX: 0 },
    ]) {
      const { rig } = scrolledUp();
      rig.scroller.dispatch("wheel", input);
      // A layout change moves the offset to the end: no wheel down came before it.
      rig.scroll(1000, false);
      expect(rig.scroller.scrollTop).toBe(END);
      expect(rig.engine.following).toBe(false);
      // The reply grows under the reader, and they stay.
      rig.resize("row-99", 90);
      expect(rig.scroller.scrollTop).toBe(END);
      // Their own wheel down there follows again.
      rig.scroll(1000);
      expect(rig.engine.following).toBe(true);
    }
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

  test("at rest the window grows to five viewports over the view and a viewport and a half under it, then renders no more", () => {
    const { rig } = scrolledUp();
    for (let frame = 0; frame < 40; frame += 1) rig.advance(16);
    // The view is [4415, 4815): the history and the margin are [2415, 5415), to row 93, and rows
    // mounted on the way here stay within a viewport more (from row 37).
    expect(rig.frame.window).toEqual({ first: 37, last: 94 });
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
    // The flick up is over: its speed reaches no further than the fixed distance now.
    rig.advance(200);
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

  test("a read of older history that drew no row is followed by the next ask at once, when it moved the oldest record held", async () => {
    const rig = makeRig({ rows: makeRows(100), loadsOlder: true, heldFrom: 900 });
    rig.older.read = () => Promise.resolve();
    rig.render();
    rig.scroll(-(END - 2000));
    expect(rig.events.nearTop.length).toBe(1);
    // The page comes before its read settles: records that draw nothing.
    rig.update({ heldFrom: 700 });
    expect(rig.events.nearTop.length).toBe(1);
    await Promise.resolve();
    await Promise.resolve();
    expect(rig.events.nearTop.length).toBe(2);
    // The page comes after its read settled.
    await Promise.resolve();
    await Promise.resolve();
    expect(rig.events.nearTop.length).toBe(2);
    rig.update({ heldFrom: 500 });
    expect(rig.events.nearTop.length).toBe(3);
  });

  test("an open whose rows fill the view asks for older history after its first frame, not in its commit", () => {
    const rig = makeRig({ rows: makeRows(10), loadsOlder: true });
    rig.render();
    expect(rig.events.nearTop.length).toBe(0);
    // The frame, then the task after its paint.
    rig.advance(16);
    expect(rig.events.nearTop.length).toBe(0);
    rig.advance(1);
    expect(rig.events.nearTop).toEqual([false]);
  });

  test("an open whose rows do not reach the view's top asks at once", () => {
    const rig = makeRig({ rows: makeRows(3), loadsOlder: true });
    rig.render();
    expect(rig.events.nearTop.length).toBe(1);
  });

  test("the reader's move before the open's first frame asks at once, and the frame asks nothing more", () => {
    const rig = makeRig({ rows: makeRows(10), loadsOlder: true });
    rig.render();
    rig.scroll(-50);
    expect(rig.events.nearTop.length).toBe(1);
    rig.advance(16);
    rig.advance(1);
    expect(rig.events.nearTop.length).toBe(1);
  });

  test("an ask the open held back is not made in another chat", () => {
    const rig = makeRig({ rows: makeRows(10), loadsOlder: true });
    rig.render();
    // The first chat's frame came, its task has not: the next chat opens.
    rig.advance(16);
    rig.update({ sessionId: "other", rows: makeRows(10, 500), loadsOlder: true });
    rig.advance(1);
    expect(rig.events.nearTop.length).toBe(0);
    // The next chat's own first frame has painted.
    rig.advance(1);
    expect(rig.events.nearTop.length).toBe(1);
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

  test("a flick up asks as far ahead as it goes while a page is read, a reading scroll within the fixed distance", () => {
    // 250 rows: the end at 16 + 250 x 58 - 8 + 7 - 400 = 14115.
    const rig = makeRig({ rows: makeRows(250), loadsOlder: true });
    rig.render();
    // 40 px a frame (a drag of the scrollbar's thumb): 2.5 px/ms goes 2000 px in two reads of a page,
    // under the fixed six viewports (2400 px).
    for (let frame = 0; frame < 20; frame += 1) {
      rig.advance(16);
      rig.scroll(-40, false);
    }
    expect(rig.events.nearTop).toEqual([]);
    // 500 px a frame: the page is asked for from far over the fixed distance.
    rig.advance(16);
    rig.scroll(-500, false);
    expect(rig.events.nearTop).toEqual([true]);
    expect(rig.scroller.scrollTop).toBeGreaterThan(12_000);
  });

  test("a wheel up at the top of the loaded rows, which scrolls nothing, asks again; a wheel down does not", async () => {
    const rig = makeRig({ rows: makeRows(100), loadsOlder: true });
    rig.older.read = () => Promise.resolve();
    rig.render();
    rig.scroll(-END);
    expect(rig.scroller.scrollTop).toBe(0);
    expect(rig.events.nearTop.length).toBe(1);
    // The read brought no page.
    await Promise.resolve();
    await Promise.resolve();
    rig.scroller.dispatch("wheel", { deltaY: 120, deltaX: 0 });
    expect(rig.events.nearTop.length).toBe(1);
    rig.scroller.dispatch("wheel", { deltaY: -120, deltaX: 0 });
    expect(rig.events.nearTop.length).toBe(2);
    // While that read is out, a wheel up asks nothing more.
    rig.scroller.dispatch("wheel", { deltaY: -120, deltaX: 0 });
    expect(rig.events.nearTop.length).toBe(2);
  });

  test("an owner to ask that went and is back is asked at once, and the read out before tells nothing", async () => {
    const rig = makeRig({ rows: makeRows(100), loadsOlder: true });
    let asked = 0;
    let settle = () => {};
    const nearTop = () => {
      asked += 1;
      return new Promise<void>((done) => (settle = done));
    };
    rig.engine.listen({ nearTop });
    rig.render();
    rig.scroll(-END);
    expect(asked).toBe(1);
    // The chat lost its client while the page was out, and that read ends with nothing.
    rig.engine.listen({});
    settle();
    await Promise.resolve();
    await Promise.resolve();
    rig.advance(600);
    expect(asked).toBe(1);
    rig.engine.listen({ nearTop });
    expect(asked).toBe(2);
    // The read that ended set off no ask of its own.
    rig.advance(600);
    expect(asked).toBe(2);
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

  test("a chat opened at the place it was left tells the owner when the reader is back at the end", () => {
    const rig = makeRig({ rows: makeRows(100), openAt: { rowId: "row-40", offset: 30 } });
    const places: unknown[] = [];
    rig.engine.listen({ rested: (place) => places.push(place) });
    rig.render();
    // The owner gave that place: it is told nothing of it.
    rig.advance(450);
    expect(places).toEqual([]);
    // Back at the end: the place is forgotten, so the next open is at the latest row.
    rig.scroll(END);
    rig.advance(450);
    expect(rig.engine.following).toBe(true);
    expect(places).toEqual([null]);
  });

  test("a chat that drew no row at first opens at the place it was left once its rows come", () => {
    const rig = makeRig({ rows: [], openAt: { rowId: "row-40", offset: 12 } });
    rig.render();
    rig.update({ rows: makeRows(100) });
    expect(rig.engine.following).toBe(false);
    expect(rig.screenY("row-40")).toBe(16 - 12);
    expect(rig.engine.place()).toEqual({ rowId: "row-40", offset: 12 });
    // Only once: rows that come later open nothing again.
    rig.engine.pin();
    rig.update({ rows: makeRows(101) });
    expect(rig.engine.following).toBe(true);
  });

  test("a chat whose kept row is not loaded opens at its end", () => {
    const rig = makeRig({ rows: makeRows(100), openAt: { rowId: "gone", offset: 30 } });
    rig.render();
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END);
  });
});

describe("a short chat's seat", () => {
  test("history with no older turn in it starts at the top, and is still asked for", () => {
    const rig = makeRig({ rows: makeRows(3), loadsOlder: true, restsAtFoot: false });
    rig.render();
    expect(rig.screenY("row-0")).toBe(16);
    // After the open's first frame: the rows reach the view's top.
    rig.advance(16);
    rig.advance(1);
    expect(rig.events.nearTop).toEqual([false]);
  });

  test("rows drawn at the view's foot stay there once nothing older is left", () => {
    const rig = makeRig({ rows: makeRows(3), loadsOlder: true });
    rig.render();
    expect(rig.screenY("row-2")).toBe(400 - 7 - 50);
    rig.update({ loadsOlder: false });
    expect(rig.screenY("row-2")).toBe(400 - 7 - 50);
  });

  test("another chat does not take the last chat's seat", () => {
    const rig = makeRig({ rows: makeRows(3), loadsOlder: true });
    rig.render();
    rig.update({ rows: makeRows(3, 500), sessionId: "other", loadsOlder: false });
    expect(rig.screenY("row-500")).toBe(16);
  });
});

describe("a window of a chat that goes on past its last row", () => {
  // The reader is far up in 100 rows, and the client lets the newest 40 go.
  const windowed = () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    rig.scroll(-4000);
    for (let frame = 0; frame < 30; frame += 1) rig.advance(16);
    return { rig, rows };
  };

  test("rows that leave under the view keep the content's height and the reader's place", () => {
    const { rig, rows } = windowed();
    const top = rig.scroller.scrollTop;
    const height = rig.scroller.scrollHeight;
    const first = rig.mountedIds()[0]!;
    const y = rig.screenY(first);
    rig.update({ rows: rows.slice(0, 60), loadsNewer: true });
    expect(rig.scroller.scrollHeight).toBe(height);
    expect(rig.scroller.scrollTop).toBe(top);
    expect(rig.screenY(first)).toBe(y);
    // 40 rows of 58 px left.
    expect(rig.frame.newer.room).toBe(40 * 58);
  });

  test("a page read forward takes its height out of the room", () => {
    const { rig, rows } = windowed();
    const height = rig.scroller.scrollHeight;
    rig.update({ rows: rows.slice(0, 60), loadsNewer: true });
    rig.update({ rows: rows.slice(0, 80), loadsNewer: true });
    expect(rig.scroller.scrollHeight).toBe(height);
    expect(rig.frame.newer.room).toBe(20 * 58);
    rig.update({ rows, loadsNewer: false });
    expect(rig.scroller.scrollHeight).toBe(height);
    expect(rig.frame.newer.room).toBe(0);
  });

  test("far from the last held row no newer history is asked for", () => {
    const { rig, rows } = windowed();
    rig.update({ rows: rows.slice(0, 90), loadsNewer: true });
    // The view's foot is at 1415 + 400, the rows end at 16 + 90 x 58 - 8: more than six views under it.
    expect(rig.events.nearEnd).toBe(0);
  });

  test("near the last held row newer history is asked for once per page", () => {
    const { rig, rows } = windowed();
    rig.update({ rows: rows.slice(0, 60), loadsNewer: true });
    expect(rig.events.nearEnd).toBe(1);
    rig.scroll(40);
    rig.scroll(40);
    expect(rig.events.nearEnd).toBe(1);
    rig.update({ rows: rows.slice(0, 70), loadsNewer: true });
    expect(rig.events.nearEnd).toBe(2);
  });

  test("a read of newer history that brought no page is asked for again while the view stays near", async () => {
    const { rig, rows } = windowed();
    rig.newer.read = () => Promise.resolve();
    rig.update({ rows: rows.slice(0, 60), loadsNewer: true });
    expect(rig.events.nearEnd).toBe(1);
    await Promise.resolve();
    await Promise.resolve();
    rig.advance(499);
    expect(rig.events.nearEnd).toBe(1);
    rig.advance(1);
    expect(rig.events.nearEnd).toBe(2);
  });

  test("a read of newer history that drew no row is followed by the next ask at once, when it moved the newest record held", async () => {
    const { rig, rows } = windowed();
    rig.newer.read = () => Promise.resolve();
    rig.update({ rows: rows.slice(0, 60), loadsNewer: true, heldThrough: 100 });
    expect(rig.events.nearEnd).toBe(1);
    await Promise.resolve();
    await Promise.resolve();
    expect(rig.events.nearEnd).toBe(1);
    rig.update({ heldThrough: 200 });
    expect(rig.events.nearEnd).toBe(2);
  });

  test("newer records the client let go of are not asked for again until the reader moves toward them", () => {
    const { rig, rows } = windowed();
    rig.update({ rows: rows.slice(0, 90), loadsNewer: true, heldFrom: 1, heldThrough: 900 });
    expect(rig.events.nearEnd).toBe(0);
    // A page that landed at the other end made the client let go of the newest 30 rows: the rows now end
    // under six views past the view's foot. Asked for again, they came back and the other end went, with no end.
    rig.update({ rows: rows.slice(0, 60), heldThrough: 600 });
    expect(rig.events.nearEnd).toBe(0);
    for (let frame = 0; frame < 30; frame += 1) rig.advance(16);
    expect(rig.events.nearEnd).toBe(0);
    // On the way up they are behind the reader: read back, the next older page made the client let go of them again.
    rig.scroll(-40);
    expect(rig.events.nearEnd).toBe(0);
    rig.scroll(40);
    expect(rig.events.nearEnd).toBe(1);
  });

  test("newer records the client let go of are asked for at once when the rows end in the view", () => {
    const { rig, rows } = windowed();
    rig.update({ rows: rows.slice(0, 90), loadsNewer: true, heldFrom: 1, heldThrough: 900 });
    // The view's foot is at 1415 + 400: 28 rows end at 16 + 28 x 58 - 8, over it.
    rig.update({ rows: rows.slice(0, 28), heldThrough: 280 });
    expect(rig.events.nearEnd).toBe(1);
  });

  test("older records the client let go of are not asked for again until the reader moves toward them", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows, loadsOlder: true, heldFrom: 100 });
    rig.render();
    // A slow read up (a scrollbar's thumb) to 3,015 px under the first row: over six views of 400 px.
    for (let step = 0; step < 120; step += 1) {
      rig.scroll(-20, false);
      rig.advance(200);
    }
    for (let frame = 0; frame < 30; frame += 1) rig.advance(16);
    expect(rig.events.nearTop.length).toBe(0);
    // A page that landed at the other end made the client let go of the oldest 20 rows, 1,160 px.
    rig.update({ rows: rows.slice(20), heldFrom: 300 });
    for (let frame = 0; frame < 30; frame += 1) rig.advance(16);
    expect(rig.events.nearTop.length).toBe(0);
    rig.scroll(40);
    expect(rig.events.nearTop.length).toBe(0);
    rig.scroll(-40);
    expect(rig.events.nearTop.length).toBe(1);
  });

  test("a wheel the page eases toward the newer records the client let go of asks for them", () => {
    const { rig, rows } = windowed();
    rig.update({ rows: rows.slice(0, 90), loadsNewer: true, heldFrom: 1, heldThrough: 900 });
    rig.update({ rows: rows.slice(0, 60), heldThrough: 600 });
    expect(rig.events.nearEnd).toBe(0);
    rig.engine.moveBy(-40);
    expect(rig.events.nearEnd).toBe(0);
    rig.engine.moveBy(40);
    expect(rig.events.nearEnd).toBe(1);
  });

  test("a view at the foot of a window does not read back the oldest records the client let go of", () => {
    const rows = makeRows(30);
    const rig = makeRig({ rows, loadsOlder: true, loadsNewer: true, heldFrom: 100, heldThrough: 400 });
    rig.render();
    for (let frame = 0; frame < 30; frame += 1) rig.advance(16);
    expect(rig.engine.following).toBe(true);
    const asked = rig.events.nearTop.length;
    // A newer page landed, and the client let go of the oldest 10 rows for it.
    rig.update({ rows: rows.slice(10), heldFrom: 200 });
    for (let frame = 0; frame < 30; frame += 1) rig.advance(16);
    expect(rig.events.nearTop.length).toBe(asked);
  });

  test("a jump after the client let go of older records reads ahead of its place again", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows, loadsOlder: true, heldFrom: 100 });
    rig.render();
    for (let step = 0; step < 120; step += 1) {
      rig.scroll(-20, false);
      rig.advance(200);
    }
    for (let frame = 0; frame < 30; frame += 1) rig.advance(16);
    rig.update({ rows: rows.slice(20), heldFrom: 300 });
    expect(rig.events.nearTop.length).toBe(0);
    expect(rig.engine.scrollToRow("row-40")).toBe(true);
    rig.render();
    expect(rig.events.nearTop.length).toBe(1);
  });

  test("a chat whose rows reach its end asks for none", () => {
    const { rig } = windowed();
    rig.scroll(4000);
    expect(rig.engine.following).toBe(true);
    expect(rig.events.nearEnd).toBe(0);
  });

  test("the end of a window is its room's end: the reader who scrolls there follows", () => {
    const { rig, rows } = windowed();
    const height = rig.scroller.scrollHeight;
    rig.update({ rows: rows.slice(0, 60), loadsNewer: true });
    rig.scroll(10_000);
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(height - 400);
  });
});

/// A node in a row, drawn `top` px under the viewport's top (the rig's rows all read 0 there).
const lineAt = (top: number) => {
  const line = { top, isConnected: true, getBoundingClientRect: () => ({ top: line.top }) };
  return line;
};
const asNode = (line: unknown) => line as HTMLElement;

describe("a line the reader toggles in a row", () => {
  test("stays where it is when the body over it closes, and the row's top moves instead", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.setHeight("row-50", 250);
    rig.render();
    rig.scroll(-2500);
    const before = rig.screenY("row-50")!;
    // The control is the row's last 50 px: 200 px of body lie over it.
    const line = lineAt(200);
    rig.engine.holdRow("row-50", asNode(line));
    line.top = 0;
    rig.resize("row-50", 50);
    expect(rig.screenY("row-50")).toBe(before + 200);
    // And back as the body opens again in the same hold.
    line.top = 200;
    rig.resize("row-50", 250);
    expect(rig.screenY("row-50")).toBe(before);
  });

  test("a hold with no line keeps the row's top", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.setHeight("row-50", 250);
    rig.render();
    rig.scroll(-2500);
    const before = rig.screenY("row-50")!;
    rig.engine.holdRow("row-50");
    rig.resize("row-50", 50);
    expect(rig.screenY("row-50")).toBe(before);
  });

  test("goes to the place it is given before the frame paints, and holds there", async () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-2500);
    const before = rig.screenY("row-50")!;
    // The line is drawn 300 px under the viewport's top and belongs 100 px under it.
    rig.engine.holdRow("row-50", asNode(lineAt(300)), 100);
    await Promise.resolve();
    expect(rig.screenY("row-50")).toBe(before - 200);
    rig.resize("row-49", 90);
    expect(rig.screenY("row-50")).toBe(before - 200);
  });

  test("a place it is drawn at already moves nothing", async () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-2500);
    const before = rig.screenY("row-50")!;
    const writes = rig.scroller.writes;
    rig.engine.holdRow("row-50", asNode(lineAt(300)), 300);
    await Promise.resolve();
    expect(rig.screenY("row-50")).toBe(before);
    expect(rig.scroller.writes).toBe(writes);
  });
});

describe("what the engine tells of the view", () => {
  test("holding: a row is held until its motion is over, or the reader scrolls", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    expect(rig.engine.holding).toBe(false);
    rig.engine.holdRow("row-97");
    expect(rig.engine.holding).toBe(true);
    rig.advance(500);
    expect(rig.engine.holding).toBe(false);
    rig.engine.holdRow("row-97");
    rig.scroll(-100);
    expect(rig.engine.holding).toBe(false);
  });

  test("movedWithin: the reader's scroll, not the engine's own writes", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    expect(rig.engine.movedWithin(250)).toBe(false);
    // A reply grows at the end: the engine writes the offset, the reader moved nothing.
    rig.resize("row-99", 300);
    rig.engine.scrolled();
    expect(rig.engine.movedWithin(250)).toBe(false);
    // A scroll with no input heard first (a drag of the scrollbar's thumb).
    rig.scroll(-100, false);
    expect(rig.engine.movedWithin(250)).toBe(true);
    rig.advance(200);
    expect(rig.engine.movedWithin(250)).toBe(true);
    rig.advance(100);
    expect(rig.engine.movedWithin(250)).toBe(false);
  });

  test("movedWithin: a wheel that moves nothing is the reader's hand on the view too", () => {
    // A chat shorter than the view: nothing scrolls.
    const rig = makeRig({ rows: makeRows(3), loadsOlder: true });
    rig.render();
    rig.scroller.dispatch("wheel", { deltaY: -18, deltaX: 0 });
    expect(rig.engine.movedWithin(250)).toBe(true);
    rig.advance(300);
    expect(rig.engine.movedWithin(250)).toBe(false);
  });

  test("movedWithin: another chat starts with no scroll", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-100);
    rig.update({ rows: makeRows(100), sessionId: "other" });
    expect(rig.engine.movedWithin(250)).toBe(false);
  });

  test("nearFirstRow: within a view of the first loaded row", () => {
    const rig = makeRig({ rows: makeRows(100) });
    expect(rig.engine.nearFirstRow()).toBe(false);
    rig.render();
    expect(rig.engine.nearFirstRow()).toBe(false);
    rig.scroll(-(END - 399));
    expect(rig.engine.nearFirstRow()).toBe(true);
    rig.scroll(10);
    expect(rig.engine.nearFirstRow()).toBe(false);
    expect(rig.engine.nearFirstRow(2)).toBe(true);
  });

  test("nearFirstRow: a short chat seated at the view's foot is near its first row", () => {
    const rig = makeRig({ rows: makeRows(3), loadsOlder: true });
    rig.render();
    expect(rig.engine.nearFirstRow()).toBe(true);
  });

  test("nearFirstRow: a hidden pane has no view", () => {
    const rig = makeRig({ rows: makeRows(3) });
    rig.render();
    expect(rig.engine.nearFirstRow()).toBe(true);
    rig.show(false);
    expect(rig.engine.nearFirstRow()).toBe(false);
  });

  test("placed: the rows as the last pass placed them, ahead of React's frame", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    expect(rig.engine.placed()).toBeUndefined();
    rig.render();
    const frame = rig.frame;
    rig.resize("row-98", 90);
    // No render yet: React's frame still has the row at 50 px.
    expect(rig.frame).toBe(frame);
    expect(frame.layout.geometry.heightAt(98)).toBe(50);
    const placed = rig.engine.placed()!;
    expect(placed.rows).toBe(rows);
    expect(placed.geometry.heightAt(98)).toBe(90);
    expect(placed.geometry.topAt(99)).toBe(frame.layout.geometry.topAt(99) + 40);
  });
});

describe("the rows' look changes (density, text size, fonts, zoom)", () => {
  const COMFORT = { density: "comfortable" };
  const COMPACT = { density: "compact" };

  /// A chat of rows drawn at 80 px, read up through and left again: `seen` was in view up there, so
  /// its height is kept, and it is mounted no more.
  const readAndLeft = () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows, look: COMFORT });
    for (const row of rows) rig.setHeight(row.id, 80);
    rig.render();
    rig.scroll(-3000);
    for (let frame = 0; frame < 20; frame += 1) rig.advance(16);
    const seen = rig.mountedIds().find((id) => rig.screenY(id)! >= 0)!;
    rig.engine.pin();
    rig.render();
    for (let frame = 0; frame < 20; frame += 1) rig.advance(16);
    expect(rig.mountedIds()).not.toContain(seen);
    const index = rows.findIndex((row) => row.id === seen);
    expect(rig.engine.placed()!.geometry.heightAt(index)).toBe(80);
    return { rig, rows, index };
  };

  test("a row not mounted takes the new estimate, not the height drawn in the last look", () => {
    const { rig, rows, index } = readAndLeft();
    // The same width at another density: the rows draw at 40 px now.
    for (const row of rows) rig.redraw(row.id, 40);
    rig.update({ look: COMPACT, estimate: estimateOf(rows, 30) });
    expect(rig.engine.placed()!.geometry.heightAt(index)).toBe(30);
    // The very look it was read in is back: the height read in it places the row again.
    rig.update({ look: COMFORT, estimate: estimateOf(rows, 35) });
    expect(rig.engine.placed()!.geometry.heightAt(index)).toBe(80);
  });

  test("a pass between the new look's render and its commit keeps none of the last look's places", () => {
    const { rig, rows, index } = readAndLeft();
    for (const row of rows) rig.redraw(row.id, 40);
    // A row's observer reports while React renders: the frame it rendered is behind the engine's.
    rig.update({ look: COMPACT, estimate: estimateOf(rows, 30) }, () => rig.resize("row-99", 41));
    expect(rig.engine.placed()!.geometry.heightAt(index)).toBe(30);
    expect(rig.engine.placed()!.geometry.heightAt(99)).toBe(41);
  });

  test("a row read again in the new look keeps that height when it is mounted no more", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows, look: COMFORT });
    rig.render();
    for (const id of rig.mountedIds()) rig.redraw(id, 40);
    rig.update({ look: COMPACT, estimate: estimateOf(rows, 30) });
    rig.scroll(-3000);
    for (let frame = 0; frame < 20; frame += 1) rig.advance(16);
    expect(rig.mountedIds()).not.toContain("row-99");
    expect(rig.engine.placed()!.geometry.heightAt(99)).toBe(40);
  });

  test("the same look keeps a kept height through a new estimate", () => {
    const { rig, rows, index } = readAndLeft();
    rig.update({ look: COMFORT, estimate: estimateOf(rows, 30) });
    expect(rig.engine.placed()!.geometry.heightAt(index)).toBe(80);
  });

  test("the mounted rows are read again in the commit, with no report from their observer", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows, look: COMFORT });
    rig.render();
    for (const id of rig.mountedIds()) rig.redraw(id, 40);
    rig.update({ look: COMPACT });
    expect(rig.engine.placed()!.geometry.heightAt(99)).toBe(40);
    expect(rig.engine.placed()!.geometry.heightAt(98)).toBe(40);
    // Following: the last row still ends 7 px over the view's foot.
    expect(rig.screenY("row-99")).toBe(400 - 7 - 40);
    expect(rig.screenY("row-98")).toBe(400 - 7 - 40 - 8 - 40);
  });

  test("a reader scrolled up keeps the row at the view's top through the change", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows, look: COMFORT });
    rig.render();
    rig.scroll(-2500);
    for (let frame = 0; frame < 20; frame += 1) rig.advance(16);
    const top = rig.mountedIds().find((id) => rig.screenY(id)! >= 0)!;
    const before = rig.screenY(top);
    for (const id of rig.mountedIds()) rig.redraw(id, 40);
    rig.update({ look: COMPACT, estimate: estimateOf(rows, 40) });
    expect(rig.screenY(top)).toBe(before);
  });
});

describe("a new chat takes its session", () => {
  test("rows that stay mounted across it are read again", () => {
    const rows = makeRows(3);
    const rig = makeRig({ rows, sessionId: undefined });
    rig.setHeight("row-0", 90);
    rig.render();
    expect(rig.screenY("row-1")).toBe(16 + 90 + 8);
    // The same rows under the chat's own id: React keeps their nodes, and none reports again.
    rig.update({ sessionId: "chat-1" });
    expect(rig.engine.placed()!.geometry.heightAt(0)).toBe(90);
    expect(rig.screenY("row-1")).toBe(16 + 90 + 8);
  });
});

describe("a DOM without layout, where the content reads no height", () => {
  test("the reader's scroll up from the end is a place to keep, not the end", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.scroller.layoutless = true;
    rig.render();
    expect(rig.scroller.scrollTop).toBe(END);
    rig.scroll(-1000);
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).toBe(END - 1000);
    // A row that comes in at the end moves nothing on screen.
    const y = rig.screenY("row-80");
    rig.update({ rows: makeRows(101) });
    expect(rig.scroller.scrollTop).toBe(END - 1000);
    expect(rig.screenY("row-80")).toBe(y);
  });

  test("the reader's scroll back to the end follows again", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.scroller.layoutless = true;
    rig.render();
    rig.scroll(-1000);
    rig.scroll(1000);
    expect(rig.engine.following).toBe(true);
  });
});

// A glide a test can count: one viewport at most, 200 ms, on a straight line.
const GLIDE = { viewports: 1, ms: () => 200, curve: [0, 0, 1, 1] as const };

describe("a glide", () => {
  test("to a far row skips to one viewport from it, then eases the rest and tells the owner once", () => {
    const rig = makeRig({ rows: makeRows(100) });
    const places: unknown[] = [];
    rig.engine.listen({ rested: (place) => places.push(place) });
    rig.render();
    // Row 10 starts at 580: the glide starts 400 px (one view) under it, not at the end.
    expect(rig.engine.scrollToRow("row-10", 0, 0, GLIDE)).toBe(true);
    rig.render();
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).toBe(980);
    expect(rig.mountedIds()).toContain("row-17");
    const tops: number[] = [];
    for (let frame = 0; frame < 4; frame += 1) {
      expect(places).toEqual([]);
      rig.advance(50);
      tops.push(rig.scroller.scrollTop);
    }
    expect(tops).toEqual([880, 780, 680, 580]);
    expect(rig.screenY("row-10")).toBe(16);
    expect(places).toEqual([{ rowId: "row-10", offset: 0 }]);
    // Landed: no frame is left to run, and a later pass moves nothing.
    rig.advance(50);
    expect(rig.scroller.scrollTop).toBe(580);
  });

  test("a cut to a far row draws the rows around the view: the history over it comes after the landing's frames", () => {
    const rig = makeRig({ rows: makeRows(400) });
    rig.render();
    expect(rig.engine.scrollToRow("row-200")).toBe(true);
    rig.render();
    expect(rig.screenY("row-200")).toBe(16);
    const landed = rig.mountedIds().length;
    for (let frame = 0; frame < 4; frame += 1) rig.advance(16);
    expect(rig.mountedIds().length).toBe(landed);
    for (let frame = 0; frame < 12; frame += 1) rig.advance(16);
    expect(rig.mountedIds().length).toBeGreaterThan(landed);
    expect(rig.screenY("row-200")).toBe(16);
  });

  test("in flight it goes by whole px: no frame of it moves the thread or the spacer's end", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.scrollToRow("row-10", 0, 0, GLIDE);
    rig.render();
    const thread = rig.scroller.thread.style.top;
    const spacer = rig.scroller.spacer.style.height;
    const tops: number[] = [];
    // 2 px a ms on a straight line: a frame of 7.3 ms asks for a part of a px.
    for (let frame = 0; frame < 20; frame += 1) {
      rig.advance(7.3);
      tops.push(rig.scroller.scrollTop);
      expect(rig.scroller.thread.style.top).toBe(thread);
      expect(rig.scroller.spacer.style.height).toBe(spacer);
    }
    expect(new Set(tops).size).toBe(20);
    expect(tops.every((top) => Number.isInteger(top))).toBe(true);
    for (let frame = 0; frame < 10; frame += 1) rig.advance(7.3);
    expect(rig.scroller.scrollTop).toBe(580);
    expect(rig.screenY("row-10")).toBe(16);
  });

  test("lands on its row though rows above it measure on the way", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.setHeight("row-8", 150);
    rig.render();
    rig.engine.scrollToRow("row-10", 0, 0, GLIDE);
    rig.render();
    for (let frame = 0; frame < 5; frame += 1) rig.advance(50);
    expect(rig.mountedIds()).toContain("row-8");
    expect(rig.screenY("row-10")).toBe(16);
    expect(rig.scroller.scrollTop).toBe(680);
  });

  test("a near row is glided to from where the view is", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    // Row 95 starts at 5510, 95 px over the end.
    rig.engine.scrollToRow("row-95", 300, 0, GLIDE);
    expect(rig.scroller.scrollTop).toBe(END);
    rig.advance(100);
    expect(rig.scroller.scrollTop).toBe(END - 102.5 + 0.5);
    rig.advance(100);
    expect(rig.scroller.scrollTop).toBe(5510 - 300);
  });

  test("with no glide given the view cuts there (Reduce Motion)", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.scrollToRow("row-10", 0, 0, undefined);
    expect(rig.scroller.scrollTop).toBe(580);
    rig.engine.pin({ ...GLIDE, ms: () => 0 });
    expect(rig.scroller.scrollTop).toBe(END);
  });

  test("the reader's input ends it where it is, and the view is theirs", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.scrollToRow("row-10", 0, 0, GLIDE);
    rig.render();
    rig.advance(50);
    expect(rig.scroller.scrollTop).toBe(880);
    rig.scroller.dispatch("pointerdown", { clientX: 10, clientY: 10 });
    rig.advance(50);
    rig.advance(50);
    expect(rig.scroller.scrollTop).toBe(880);
    expect(rig.engine.following).toBe(false);
    // The place the glide stopped at holds as rows above it change.
    const before = rig.screenY("row-16");
    rig.resize("row-12", 90);
    expect(rig.screenY("row-16")).toBe(before);
  });

  test("the reader's scroll on the way takes the view, also one no input was heard for (the scrollbar)", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.scrollToRow("row-10", 0, 0, GLIDE);
    rig.render();
    rig.advance(50);
    rig.scroll(40, false);
    rig.advance(50);
    expect(rig.scroller.scrollTop).toBe(920);
  });

  test("to the end follows at once, and a reply that grows on the way moves the landing", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    rig.scroll(-2000);
    expect(rig.frame.behind).toBe(true);
    expect(rig.engine.pin(GLIDE)).toBe(true);
    rig.render();
    expect(rig.engine.following).toBe(true);
    expect(rig.frame.behind).toBe(false);
    expect(rig.scroller.scrollTop).toBe(END - 400);
    rig.advance(100);
    expect(rig.scroller.scrollTop).toBe(END - 200);
    rig.update({ rows: [...rows, ...makeRows(1, 100)] });
    expect(rig.scroller.scrollTop).toBe(END + 58 - 200);
    rig.advance(100);
    expect(rig.scroller.scrollTop).toBe(END + 58);
    expect(rig.engine.place()).toBeNull();
  });

  test("the row it goes to leaves on the way: the view stays where the glide is", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    rig.engine.scrollToRow("row-10", 0, 0, GLIDE);
    rig.render();
    rig.advance(50);
    const before = rig.screenY("row-16");
    rig.update({ rows: rows.filter((row) => row.id !== "row-10") });
    rig.advance(50);
    rig.advance(50);
    expect(rig.screenY("row-16")).toBe(before);
  });

  test("a row the reader opens something in on the way holds from where the glide is", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.scrollToRow("row-10", 0, 0, GLIDE);
    rig.render();
    rig.advance(50);
    const before = rig.screenY("row-16");
    rig.engine.holdRow("row-16");
    rig.advance(50);
    expect(rig.screenY("row-16")).toBe(before);
  });
});

describe("a part of a row (a Find match)", () => {
  const scrolledUp = () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-2000);
    for (let frame = 0; frame < 12; frame += 1) rig.advance(16);
    return rig;
  };

  test("out of view goes a given way down the view, and the view stays there", () => {
    const rig = scrolledUp();
    // The view shows 3415 to 3815 of the content. Row 70 starts at 16 + 70 x 58 = 4076.
    expect(rig.engine.showPart(rig.part("row-70", 10), 100)).toBe(4086);
    expect(rig.scroller.scrollTop).toBe(3986);
    rig.render();
    expect(rig.screenY("row-70")).toBe(90);
    expect(rig.engine.following).toBe(false);
  });

  test("whole in view moves nothing", () => {
    const rig = scrolledUp();
    // Row 60 starts at 3496.
    expect(rig.engine.showPart(rig.part("row-60", 10), 100)).toBe(3506);
    expect(rig.scroller.scrollTop).toBe(3415);
  });

  test("under the bottom stack is out of view", () => {
    const rig = scrolledUp();
    rig.update({ dockSpace: 88 });
    // Row 65 starts at 3786: its part ends at 3816, under the stack's top at 3727.
    rig.engine.showPart(rig.part("row-65", 10), 100);
    expect(rig.scroller.scrollTop).toBe(3786 + 10 - 100);
  });

  test("with no height yet moves nothing, and a part of no mounted row has no place", () => {
    const rig = scrolledUp();
    expect(rig.engine.showPart(rig.part("row-70", 10, 0), 100)).toBe(4086);
    expect(rig.scroller.scrollTop).toBe(3415);
    expect(
      rig.engine.showPart({ getBoundingClientRect: () => ({ top: 0, bottom: 0, height: 20 }) as DOMRect }, 100),
    ).toBe(undefined);
  });
});

describe("what a feature asks of the view", () => {
  test("whether a point of a row is in sight, under the tab row and over the bottom stack", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-2000);
    // The view shows 3415 to 3815. Rows 60 and 65 start at 3496 and 3786.
    expect(rig.engine.showsPoint("row-60")).toBe(true);
    expect(rig.engine.showsPoint("row-10")).toBe(false);
    expect(rig.engine.showsPoint("row-65", 0, 65)).toBe(true);
    expect(rig.engine.showsPoint("row-65", 40)).toBe(false);
    expect(rig.engine.showsPoint("no-such-row")).toBe(undefined);
    rig.update({ dockSpace: 88 });
    expect(rig.engine.showsPoint("row-65")).toBe(false);
    // Under a tab row 100 px high: a row's top is in sight from 100 px under the view's top.
    rig.update({ dockSpace: 0, topInset: 100 });
    const drawn = rig.mountedIds().map((id) => [id, rig.screenY(id)!] as const);
    expect(drawn.some(([, y]) => y >= 0 && y < 100)).toBe(true);
    for (const [id, y] of drawn) expect(rig.engine.showsPoint(id)).toBe(y >= 100 && y <= 400);
  });

  test("the row a way down the view, also while the view follows the end", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    expect(rig.engine.place()).toBeNull();
    // The end is 5415: 133 px under it is 5548, 38 px into row 95 (5510 in the rows' own offsets).
    expect(rig.engine.placeUnder(133)).toEqual({ rowId: "row-95", offset: 38 });
    rig.scroll(-2000);
    expect(rig.engine.placeUnder(0)).toEqual(rig.engine.place()!);
    expect(rig.engine.placeUnder(133)).toEqual({ rowId: "row-61", offset: 10 });
  });

  test("a check that holds until the reader's next input", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    const wanted = rig.engine.untilInput();
    rig.engine.scrollToRow("row-10");
    rig.update({ rows: [...makeRows(100), ...makeRows(1, 100)] });
    expect(wanted()).toBe(true);
    rig.scroller.dispatch("wheel", { deltaY: 10, deltaX: 0 });
    expect(wanted()).toBe(false);
  });

  test("each placed view is told to a watcher, with whether the reader scrolled it by hand", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    const told: boolean[] = [];
    const release = rig.engine.watch((byHand) => told.push(byHand));
    // The view's own moves and rows that arrive are not the reader's.
    rig.update({ rows: [...rows, ...makeRows(1, 100)] });
    rig.engine.scrollToRow("row-50");
    expect(told.length).toBeGreaterThan(1);
    expect(told).not.toContain(true);
    told.length = 0;
    rig.scroll(-300);
    expect(told[0]).toBe(true);
    // Told once: the next pass has no new scroll of the reader's.
    told.length = 0;
    rig.resize("row-50", 80);
    expect(told).toEqual([false]);
    release();
    rig.scroll(-300);
    expect(told).toEqual([false]);
  });

  test("a view that moved inside a press, with no input that scrolls, was not scrolled by hand", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    const told: boolean[] = [];
    rig.engine.watch((byHand) => told.push(byHand));
    rig.scroller.dispatch("pointerdown", { clientX: 10, clientY: 10, target: { closest: () => null } });
    rig.scroll(-300, false);
    expect(told.length).toBeGreaterThan(0);
    expect(told).not.toContain(true);
  });
});

describe("the reader's move that the page makes for them (moveBy)", () => {
  test("moves the view by the engine's own write, stops following, and is told as scrolled by hand", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    const told: boolean[] = [];
    rig.engine.watch((byHand) => told.push(byHand));
    const writes = rig.scroller.writes;
    expect(rig.engine.moveBy(-300)).toBe(-300);
    expect(rig.scroller.scrollTop).toBe(END - 300);
    expect(rig.scroller.writes).toBe(writes + 1);
    expect(rig.engine.following).toBe(false);
    expect(told).toContain(true);
    expect(rig.engine.movedWithin(250)).toBe(true);
    // The place is the reader's: a row that arrives pulls nothing.
    rig.update({ rows: [...makeRows(100), ...makeRows(1, 100)] });
    expect(rig.scroller.scrollTop).toBe(END - 300);
  });

  test("back to the end follows again, and a move past either end stops there", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.moveBy(-300);
    expect(rig.engine.moveBy(1000)).toBe(300);
    expect(rig.engine.following).toBe(true);
    expect(rig.engine.moveBy(50)).toBe(0);
    expect(rig.engine.moveBy(-10_000)).toBe(-END);
    expect(rig.scroller.scrollTop).toBe(0);
    expect(rig.engine.moveBy(-50)).toBe(0);
  });

  test("with a glide the distance is eased, and the view rests where it lands", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    expect(rig.engine.moveBy(-200, { ...GLIDE, viewports: Infinity })).toBe(-200);
    rig.render();
    expect(rig.scroller.scrollTop).toBe(END);
    expect(rig.engine.following).toBe(false);
    const tops: number[] = [];
    for (let frame = 0; frame < 4; frame += 1) {
      rig.advance(50);
      tops.push(rig.scroller.scrollTop);
    }
    expect(tops).toEqual([END - 50, END - 100, END - 150, END - 200]);
    rig.advance(50);
    expect(rig.scroller.scrollTop).toBe(END - 200);
  });

  test("a glide's next step adds to what is left of the last one", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    const glide = { ...GLIDE, viewports: Infinity };
    rig.engine.moveBy(-200, glide);
    rig.advance(100);
    expect(rig.scroller.scrollTop).toBe(END - 100);
    // The next notch: the 100 px left and its own 200.
    rig.engine.moveBy(-300, glide);
    for (let frame = 0; frame < 5; frame += 1) rig.advance(50);
    expect(rig.scroller.scrollTop).toBe(END - 400);
  });

  test("a glide that outruns the rows drawn renders the rows at the view in each of its frames", () => {
    const rig = makeRig({ rows: makeRows(2000) });
    rig.render();
    const glide = { ...GLIDE, viewports: Infinity };
    for (let frame = 0; frame < 6; frame += 1) {
      // A wheel spun fast: a notch of 25 views before each frame. It starts the glide anew, so the
      // glide's step runs after the frame's other callbacks: the window's growth, which renders.
      rig.engine.moveBy(-10_000, glide);
      rig.render();
      rig.advance(50, true);
      // The view (400 px high) is full of rows (50 px each, 8 px between them: at most 56 px of gaps).
      // Left to the next frame's render, the step painted the rows the growth drew for the place
      // before it, views away.
      let covered = 0;
      for (const id of rig.mountedIds()) {
        const y = rig.screenY(id);
        if (y !== undefined) covered += Math.max(0, Math.min(400, y + 50) - Math.max(0, y));
      }
      expect(covered).toBeGreaterThanOrEqual(344);
    }
  });

  test("a glide's frame renders once, also when its step leaves the rows drawn", () => {
    const rig = makeRig({ rows: makeRows(2000) });
    rig.render();
    const glide = { ...GLIDE, viewports: Infinity };
    const renders: number[] = [];
    for (let frame = 0; frame < 6; frame += 1) {
      rig.engine.moveBy(-10_000, glide);
      rig.render();
      const before = rig.renders;
      rig.advance(50, true);
      renders.push(rig.renders - before);
    }
    // The window's growth joins the glide's step. Apart, the growth rendered the place before the
    // step, and the step rendered the frame again.
    expect(renders).toEqual([1, 1, 1, 1, 1, 1]);
    // The glide goes on and lands, and the window grows on to its margins: a render a frame at most,
    // until no frame is asked for.
    const mounted = rig.mountedIds().length;
    for (let frame = 0; frame < 16; frame += 1) {
      const before = rig.renders;
      rig.advance(50, true);
      expect(rig.renders - before).toBeLessThanOrEqual(1);
    }
    expect(rig.mountedIds().length).toBeGreaterThan(mounted);
    expect(rig.pendingFrames).toBe(0);
  });

  test("a wheel heard before it (a wheel over Jump to latest, sent on) leaves the view where the move puts it", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroller.dispatch("wheel", { deltaY: -120, deltaX: 0 });
    rig.engine.moveBy(-120);
    // The frames a heard wheel waits for its scroll pass: the view does not follow again.
    rig.advance(16);
    rig.advance(16);
    rig.advance(16);
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).toBe(END - 120);
  });

  test("a hidden pane, or a chat with no view, moves nothing", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.show(false);
    expect(rig.engine.moveBy(-100)).toBe(0);
  });
});

describe("rows kept mounted (keep)", () => {
  test("a kept row stays mounted and placed far from the view, until it is let go", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.keep(["row-98"]);
    rig.render();
    rig.scroll(-4000);
    for (let frame = 0; frame < 40; frame += 1) rig.advance(16);
    expect(rig.mountedIds()).toContain("row-98");
    expect(rig.mountedIds()).not.toContain("row-90");
    // It is placed with the rest: 98 x 58 + 16 = 5700 px down the content.
    expect(rig.screenY("row-98")).toBe(5700 - rig.scroller.scrollTop);
    expect(rig.frame.ranges.map((range) => [range.first, range.last])).toEqual([
      [rig.frame.window.first, rig.frame.window.last],
      [98, 99],
    ]);
    rig.engine.keep([]);
    rig.render();
    expect(rig.mountedIds()).not.toContain("row-98");
    expect(rig.frame.ranges).toHaveLength(1);
  });

  test("a kept row's height is read where it is, and rows under it are placed by it", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-4000);
    for (let frame = 0; frame < 40; frame += 1) rig.advance(16);
    rig.engine.keep(["row-10", "row-98"]);
    rig.render();
    expect(rig.mountedIds()).toContain("row-10");
    const before = rig.screenY("row-98")!;
    const view = rig.scroller.scrollTop;
    // The row above the view grows: the view keeps its place, and the kept row under it moves down.
    rig.resize("row-10", 150);
    expect(rig.scroller.scrollTop).toBe(view + 100);
    expect(rig.screenY("row-98")).toBe(before);
    rig.resize("row-98", 90);
    expect(rig.frame.layout.geometry.heightAt(98)).toBe(50);
    rig.advance(200);
    expect(rig.frame.layout.geometry.heightAt(98)).toBe(90);
  });

  test("a kept row inside the window adds no range, a row that left the chat none, and the same rows no render", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.keep(["row-99", "gone"]);
    rig.render();
    expect(rig.frame.ranges).toHaveLength(1);
    const renders = rig.renders;
    const ranges = rig.frame.ranges;
    rig.engine.keep(["row-99", "gone"]);
    rig.render();
    expect(rig.frame.ranges).toBe(ranges);
    expect(rig.renders).toBe(renders + 1);
  });

  test("another chat keeps none of the last chat's rows", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.keep(["row-2"]);
    rig.render();
    expect(rig.mountedIds()).toContain("row-2");
    rig.update({ rows: makeRows(100), sessionId: "other" });
    expect(rig.mountedIds()).not.toContain("row-2");
  });
});

describe("a hold that waits for the reader's change to be drawn", () => {
  test("lasts its own time from the pass that has the change, however late it comes", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-2500);
    const before = rig.screenY("row-50")!;
    let drawn = false;
    rig.engine.holdRow("row-50", undefined, undefined, { ms: 400, drawn: () => drawn });
    // Two seconds with nothing drawn: the engine's fixed 450 ms would be long over.
    rig.advance(2000);
    expect(rig.engine.holding).toBe(true);
    // The change draws: the row above the view's anchor is not the held one, so only the hold keeps it.
    drawn = true;
    rig.resize("row-49", 150);
    expect(rig.screenY("row-50")).toBe(before);
    rig.advance(390);
    expect(rig.engine.holding).toBe(true);
    rig.advance(20);
    expect(rig.engine.holding).toBe(false);
  });

  test("reads the held row in the pass that asks, with no report from its observer", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-2500);
    let drawn = false;
    rig.engine.holdRow("row-50", undefined, undefined, { ms: 400, drawn: () => drawn });
    // The row is drawn taller and its observer has not reported: another row's report runs the pass.
    rig.redraw("row-50", 250);
    drawn = true;
    rig.resize("row-60", 51);
    expect(rig.frame.layout.geometry.heightAt(50)).toBe(50);
    rig.advance(200);
    expect(rig.frame.layout.geometry.heightAt(50)).toBe(250);
  });

  test("a change that never draws is let go after five seconds", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.holdRow("row-97", undefined, undefined, { ms: 400, drawn: () => false });
    rig.advance(4900);
    expect(rig.engine.holding).toBe(true);
    rig.advance(200);
    expect(rig.engine.holding).toBe(false);
  });

  test("a hold with a time and nothing to wait for lasts that time", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.holdRow("row-97", undefined, undefined, { ms: 700 });
    rig.advance(600);
    expect(rig.engine.holding).toBe(true);
    rig.advance(200);
    expect(rig.engine.holding).toBe(false);
  });

  test("a held line React drew anew is found again and stays where it was", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.setHeight("row-50", 250);
    rig.render();
    rig.scroll(-2500);
    const before = rig.screenY("row-50")!;
    const line = lineAt(200);
    const again = lineAt(0);
    rig.engine.holdRow("row-50", asNode(line), undefined, { find: () => asNode(again) });
    // The body over the line closes, and the line is another node now.
    line.isConnected = false;
    rig.resize("row-50", 50);
    expect(rig.screenY("row-50")).toBe(before + 200);
  });
});

describe("what the engine tells of the reader", () => {
  test("watchReader: the reader's scrolls and a wheel that moves nothing, never the engine's own writes", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.render();
    let told = 0;
    const release = rig.engine.watchReader(() => {
      told += 1;
    });
    // A reply grows and a row arrives while the view follows; a jump from code; a held row.
    rig.resize("row-99", 300);
    rig.update({ rows: [...rows, ...makeRows(1, 100)] });
    rig.engine.scrollToRow("row-50");
    rig.engine.pin();
    rig.engine.holdRow("row-97");
    expect(told).toBe(0);
    rig.scroll(-300);
    expect(told).toBeGreaterThan(0);
    // At the top of the loaded rows a wheel up moves nothing, and is the reader's scroll all the same.
    rig.scroll(-10_000);
    told = 0;
    rig.scroller.dispatch("wheel", { deltaY: -40, deltaX: 0 });
    expect(told).toBe(1);
    // A press on the rows scrolls nothing.
    rig.advance(1500);
    told = 0;
    rig.scroller.dispatch("pointerdown", { clientX: 10, clientY: 10, target: { closest: () => null } });
    expect(told).toBe(0);
    // The page's move for the reader is theirs.
    rig.engine.moveBy(200);
    expect(told).toBe(1);
    release();
    rig.scroll(100);
    expect(told).toBe(1);
  });

  test("atLatest: at the end of the chat's rows, with no glide on its way there and no row held away from it", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    expect(rig.engine.atLatest).toBe(true);
    rig.scroll(-300);
    expect(rig.engine.atLatest).toBe(false);
    // Jump to latest's ride: following already, not there yet.
    rig.engine.pin(GLIDE);
    expect(rig.engine.following).toBe(true);
    expect(rig.engine.atLatest).toBe(false);
    for (let frame = 0; frame < 5; frame += 1) rig.advance(50);
    expect(rig.engine.atLatest).toBe(true);
    // A row the reader opened something in, which took the end out of view.
    rig.engine.holdRow("row-97");
    rig.resize("row-97", 600);
    expect(rig.engine.atLatest).toBe(false);
  });

  test("atLatest: a chat with no rows, or rows that end before the latest message, has no latest row", () => {
    expect(makeRig({ rows: [] }).engine.atLatest).toBe(false);
    const empty = makeRig({ rows: [] });
    empty.render();
    expect(empty.engine.atLatest).toBe(false);
    const windowed = makeRig({ rows: makeRows(100), loadsNewer: true });
    windowed.render();
    expect(windowed.engine.following).toBe(true);
    expect(windowed.engine.atLatest).toBe(false);
  });
});

describe("the reader's row goes from the rows with every row near it", () => {
  /// A reader up in a chat with older history to load, at row-20's top less 7 px.
  const scrolledUp = () => {
    const rig = makeRig({ rows: makeRows(100), loadsOlder: true });
    rig.render();
    rig.scroll(-(END - 20 * 58 - 7));
    expect(rig.engine.following).toBe(false);
    return { rig, at: rig.screenY("row-20")! };
  };

  test("a reconnect that draws the newest tail: the view rests at its oldest row, and the row that is back takes the reader's place", () => {
    const { rig, at } = scrolledUp();
    /// A place as px from the first row's top: rows are 58 px apart.
    const placed = () => {
      const place = rig.engine.place()!;
      return Number(place.rowId.slice("row-".length)) * 58 + place.offset;
    };
    const place = placed();
    rig.update({ rows: makeRows(20, 80) });
    expect(rig.engine.following).toBe(false);
    // The place a reload would open at is still the reader's.
    expect(placed()).toBeCloseTo(place, 3);
    // The oldest row at the view's top, never the end: older history is asked for from here.
    expect(rig.screenY("row-80")).toBeCloseTo(0, 3);
    // A page that does not hold the row yet: the view goes to its oldest row.
    rig.update({ rows: makeRows(40, 60) });
    expect(rig.screenY("row-60")).toBeCloseTo(0, 3);
    rig.update({ rows: makeRows(100) });
    expect(rig.screenY("row-20")).toBeCloseTo(at, 3);
    expect(rig.engine.following).toBe(false);
    // The place is taken once: rows that change later move it no more.
    rig.update({ rows: makeRows(101) });
    expect(rig.screenY("row-20")).toBeCloseTo(at, 3);
  });

  test("a rebuild that draws no row for a commit, then all of them, keeps the reader's place", () => {
    const { rig, at } = scrolledUp();
    rig.update({ rows: [] });
    rig.update({ rows: makeRows(100) });
    expect(rig.screenY("row-20")).toBeCloseTo(at, 3);
    expect(rig.engine.following).toBe(false);
  });

  test("a last step of one px is part of the reader's place: the row comes back where it was drawn", () => {
    const { rig, at } = scrolledUp();
    // A wheel's eased scroll ends on steps of one px.
    rig.scroll(-1);
    expect(rig.screenY("row-20")).toBeCloseTo(at + 1, 3);
    rig.update({ rows: makeRows(20, 80) });
    rig.update({ rows: makeRows(100) });
    expect(rig.screenY("row-20")).toBeCloseTo(at + 1, 3);
    rig.update({ rows: [] });
    rig.update({ rows: makeRows(100) });
    expect(rig.screenY("row-20")).toBeCloseTo(at + 1, 3);
  });

  test("the reader's own scroll in the tail is their place: the row that is back takes nothing", () => {
    const { rig } = scrolledUp();
    rig.update({ rows: makeRows(20, 80) });
    rig.scroll(120);
    const at = rig.screenY("row-84")!;
    rig.update({ rows: makeRows(100) });
    expect(rig.screenY("row-84")).toBeCloseTo(at, 3);
  });

  test("history that is whole cannot bring the row back: the view stays at the oldest row", () => {
    const { rig } = scrolledUp();
    rig.update({ rows: makeRows(20, 80), loadsOlder: false });
    expect(rig.screenY("row-80")).toBeCloseTo(0, 3);
    rig.update({ rows: makeRows(21, 80), loadsOlder: false });
    rig.update({ rows: makeRows(100), loadsOlder: false });
    // Held by row-80 now, as any view the reader left is.
    expect(rig.screenY("row-80")).toBeCloseTo(0, 3);
  });

  test("a view that follows has no place to keep: it follows the tail", () => {
    const rig = makeRig({ rows: makeRows(100), loadsOlder: true });
    rig.render();
    rig.update({ rows: makeRows(20, 80) });
    expect(rig.engine.following).toBe(true);
    rig.update({ rows: makeRows(100) });
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END);
  });
});

describe("a scroll of one px", () => {
  test("is the reader's step while their input holds: a page that lands above keeps the row where it is drawn", () => {
    const rig = makeRig({ rows: makeRows(100, 100), loadsOlder: true });
    rig.render();
    rig.scroll(-2000);
    const row = rig.mountedIds().find((id) => (rig.screenY(id) ?? -1) >= 0)!;
    const y = rig.screenY(row)!;
    for (const step of [-1, -1, -1, 1, -1]) rig.scroll(step);
    expect(rig.screenY(row)).toBe(y + 3);
    // Fifty rows land above: the engine writes the offset, from the place the reader's last px left.
    const writes = rig.scroller.writes;
    rig.update({ rows: makeRows(150, 50) });
    expect(rig.scroller.writes).toBe(writes + 1);
    expect(rig.screenY(row)).toBe(y + 3);
  });

  test("with no input of the reader's it is the engine's own write, as the scroller keeps it", () => {
    const rig = makeRig({ rows: makeRows(100, 100), loadsOlder: true });
    rig.render();
    rig.scroll(-2000, false);
    const row = rig.mountedIds().find((id) => (rig.screenY(id) ?? -1) >= 0)!;
    const y = rig.screenY(row)!;
    // The offset reads a px off with no wheel, key or press behind it: the reader's place is as it was.
    rig.scroll(-1, false);
    rig.update({ rows: makeRows(150, 50) });
    expect(rig.screenY(row)).toBe(y);
  });

  test("a px short of the write at the scroller's end is the browser's clamp, not a step", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    expect(rig.scroller.scrollTop).toBe(END);
    // The reader's input holds (a wheel down at the end), and the scroller ends a px short of the write.
    rig.scroller.dispatch("wheel", { deltaY: 40, deltaX: 0 });
    rig.scroller.spacer.style.height = `${END + 400 - 1}px`;
    expect(rig.scroller.scrollTop).toBe(END - 1);
    const writes = rig.scroller.writes;
    const renders = rig.renders;
    rig.engine.scrolled();
    expect(rig.scroller.writes).toBe(writes);
    expect(rig.renders).toBe(renders);
    expect(rig.engine.following).toBe(true);
  });

  test("in a chat too tall for the scroller to hold each px it is the write's own: a glide to the end lands", () => {
    // 150,000 rows of 58 px: over 2^23 px, where a browser's scroller holds every second px.
    const rig = makeRig({ rows: makeRows(150_000) });
    rig.render();
    rig.scroller.coarse = 2;
    const end = rig.scroller.scrollTop;
    // The reader's wheel holds their input for the second the glide runs in.
    rig.scroll(-2000);
    expect(rig.engine.pin(GLIDE)).toBe(true);
    rig.render();
    const seen: number[] = [];
    // A straight line of 2 px a ms: each frame of 12.5 ms asks for an odd offset or an even one.
    for (let frame = 0; frame < 20; frame += 1) {
      rig.advance(12.5);
      rig.engine.scrolled();
      seen.push(rig.scroller.scrollTop);
    }
    expect(seen.some((top) => top < end - 2)).toBe(true);
    expect(rig.engine.following).toBe(true);
    expect(Math.abs(rig.scroller.scrollTop - end)).toBeLessThanOrEqual(1);
    expect(rig.frame.behind).toBe(false);
  });

  test("up from the end it is the reader's nudge: the view rests there, and goes back once their hand is still", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-1);
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END - 1);
    rig.advance(1100);
    expect(rig.scroller.scrollTop).toBe(END);
    expect(rig.engine.following).toBe(true);
  });
});

describe("a pressed drag at the end", () => {
  const press = { clientX: 10, clientY: 300, target: { closest: () => null } };
  const drags = [
    ["the mouse dragged up", "pointerdown", "pointermove", { clientY: 297, buttons: 1, pointerType: "mouse" }],
    ["a touch pointer drawn down", "pointerdown", "pointermove", { clientY: 303, buttons: 1, pointerType: "touch" }],
    ["a finger drawn down", "touchstart", "touchmove", { touches: [{ clientX: 10, clientY: 303 }] }],
  ] as const;

  test.each(drags)(
    "%s leaves the end at its first move: a row that comes before its scroll event takes the view nowhere",
    (_name, down, move, to) => {
      const rig = makeRig({ rows: makeRows(100) });
      rig.render();
      rig.scroller.dispatch(
        down,
        down === "touchstart" ? { ...press, touches: [{ clientX: 10, clientY: 300 }] } : press,
      );
      expect(rig.engine.following).toBe(true);
      const page = move === "pointermove" ? rig.scroller.ownerDocument : rig.scroller;
      page.dispatch(move, { target: rig.scroller, ...to });
      expect(rig.engine.following).toBe(false);
      // The browser moved the view 3 px, inside the end's dead band, and its scroll event is still to come.
      rig.scroller.readerScroll(-3);
      rig.update({ rows: makeRows(101) });
      expect(rig.engine.following).toBe(false);
      expect(rig.scroller.scrollTop).toBe(END - 3);
    },
  );

  test("a drag the other way, and a move with no press before it, keep following", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroller.ownerDocument.dispatch("pointermove", { target: rig.scroller, clientY: 200, buttons: 1 });
    expect(rig.engine.following).toBe(true);
    rig.scroller.dispatch("pointerdown", press);
    rig.scroller.ownerDocument.dispatch("pointermove", {
      target: rig.scroller,
      clientY: 303,
      buttons: 1,
      pointerType: "mouse",
    });
    expect(rig.engine.following).toBe(true);
    // The press holds the followed view still (listPress.ts): the row that arrives moves nothing.
    rig.update({ rows: makeRows(101) });
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END);
  });

  test("a drag up that scrolls nothing (a selection of text) leaves the end for good", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroller.dispatch("pointerdown", press);
    rig.scroller.ownerDocument.dispatch("pointermove", {
      target: rig.scroller,
      clientY: 280,
      buttons: 1,
      pointerType: "mouse",
    });
    expect(rig.engine.following).toBe(false);
    // No scroll comes: the view does not follow again, during the drag or after its release.
    for (let frame = 0; frame < 3; frame += 1) rig.advance(16);
    expect(rig.engine.following).toBe(false);
    const y = rig.screenY("row-99");
    rig.update({ rows: makeRows(101) });
    rig.scroller.ownerDocument.dispatch("pointerup", { target: rig.scroller });
    for (let frame = 0; frame < 3; frame += 1) rig.advance(16);
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).toBe(END);
    expect(rig.screenY("row-99")).toBe(y);
    expect(rig.frame.behind).toBe(false);
    // The reader's own scroll down to the end follows again.
    rig.scroll(58);
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END + 58);
  });

  test("a wheel up that scrolls nothing still follows again", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroller.dispatch("wheel", { deltaY: -40, deltaX: 0 });
    expect(rig.engine.following).toBe(false);
    for (let frame = 0; frame < 3; frame += 1) rig.advance(16);
    expect(rig.engine.following).toBe(true);
  });
});

describe("room above the loaded rows for older history", () => {
  // Rows 100 to 199 of a chat of 200 prompts: 100 x 58 - 8 = 5792 px of rows, 57.92 px a prompt, so the
  // 100 prompts not loaded are estimated at round(100 x 57.92 x 1.02) = 5908 px (olderReserve.ts).
  const ROOM = 5908;
  const TOTAL = 16 + ROOM + 5792 + 7;
  const loaded = () => {
    const rig = makeRig({ rows: makeRows(100, 100), loadsOlder: true, promptCount: 200 });
    rig.render();
    return rig;
  };

  test("is as high as the history not loaded is estimated, and a page that lands takes its height out of it", () => {
    const rig = loaded();
    expect(rig.frame.older.room).toBe(ROOM);
    expect(rig.scroller.scrollHeight).toBe(TOTAL);
    expect(rig.scroller.scrollTop).toBe(TOTAL - 400);
    expect(rig.engine.following).toBe(true);
    rig.scroll(-2000);
    const top = rig.scroller.scrollTop;
    const row = rig.mountedIds()[3]!;
    const y = rig.screenY(row);
    const writes = rig.scroller.writes;
    // Fifty rows land above: 2900 px, taken from the room. The content, the offset and the rows stay.
    rig.update({ rows: makeRows(150, 50) });
    expect(rig.frame.older.room).toBe(ROOM - 2900);
    expect(rig.scroller.scrollHeight).toBe(TOTAL);
    expect(rig.scroller.scrollTop).toBe(top);
    expect(rig.scroller.writes).toBe(writes);
    expect(rig.screenY(row)).toBe(y);
    // The last page: no history is left, and no room.
    rig.update({ rows: makeRows(200), loadsOlder: false });
    expect(rig.frame.older.room).toBe(0);
    expect(rig.screenY(row)).toBe(y);
  });

  test("a chat with no count of its prompts holds none", () => {
    const rig = makeRig({ rows: makeRows(100, 100), loadsOlder: true });
    rig.render();
    expect(rig.frame.older.room).toBe(0);
    expect(rig.scroller.scrollTop).toBe(END);
  });

  test("the reader's scroll stops at the first loaded row, and stays there when the page lands", () => {
    const rig = loaded();
    rig.scroll(-20_000);
    expect(rig.scroller.scrollTop).toBe(ROOM);
    expect(rig.screenY("row-100")).toBe(16);
    expect(rig.events.nearTop.length).toBeGreaterThan(0);
    // The step into the room is given back for good: the page does not replay it.
    rig.update({ rows: makeRows(150, 50) });
    expect(rig.scroller.scrollTop).toBe(ROOM);
    expect(rig.screenY("row-100")).toBe(16);
    expect(rig.scroller.scrollHeight).toBe(TOTAL);
  });

  test("the scrollbar's thumb in the reader's hand keeps its range, and the engine writes no offset", () => {
    const rig = loaded();
    Object.assign(rig.scroller, { offsetWidth: 612, clientWidth: 600, clientLeft: 0 });
    rig.scroller.getBoundingClientRect = () => ({ height: 400, top: 0, bottom: 400, left: 0, width: 612 });
    rig.scroller.dispatch("pointerdown", { clientX: 606, clientY: 300, pointerType: "mouse" });
    // The thumb is the reader's: the view follows no more.
    expect(rig.engine.following).toBe(false);
    // Dragged into the room, 20 px over the first loaded row: the offset is the thumb's.
    rig.scroller.readerScroll(ROOM - 20 - rig.scroller.scrollTop);
    rig.engine.scrolled();
    expect(rig.scroller.scrollTop).toBe(ROOM - 20);
    const writes = rig.scroller.writes;
    rig.update({ rows: makeRows(150, 50) });
    expect(rig.scroller.scrollTop).toBe(ROOM - 20);
    expect(rig.scroller.scrollHeight).toBe(TOTAL);
    expect(rig.screenY("row-100")).toBe(36);
    // Pages past the room: the content keeps the height the drag began on, and the offset stays the thumb's.
    rig.update({ rows: makeRows(400, -200), promptCount: 400 });
    expect(rig.scroller.scrollHeight).toBe(TOTAL);
    expect(rig.scroller.scrollTop).toBe(ROOM - 20);
    expect(rig.scroller.writes).toBe(writes);
    // Let go: the content is as high as its rows, and the view keeps the row it shows.
    const shown = rig.mountedIds().find((id) => (rig.screenY(id) ?? -1) >= 0)!;
    const y = rig.screenY(shown);
    rig.scroller.ownerDocument.dispatch("pointerup", { target: rig.scroller });
    expect(rig.scroller.scrollHeight).toBeGreaterThan(TOTAL);
    expect(rig.screenY(shown)).toBe(y);
  });

  test("short rows give the room up once the view is within a view of their top, until a page lands", () => {
    // Ten rows, 595 px with their room: under three views, and the end is 195 px under their top.
    const rig = makeRig({ rows: makeRows(10, 190), loadsOlder: true, promptCount: 200 });
    rig.render();
    expect(rig.frame.older.room).toBe(0);
    expect(rig.scroller.scrollHeight).toBe(595);
    expect(rig.scroller.scrollTop).toBe(195);
    // A page lands: the rows are over three views now, and the room is estimated from them.
    rig.update({ rows: makeRows(60, 140) });
    expect(rig.frame.older.room).toBeGreaterThan(0);
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(rig.scroller.scrollHeight - 400);
  });

  test("short rows keep the room while the view is far under their top, and give it up as the reader nears it", () => {
    // Twenty rows, 1175 px with their room: the end is 775 px under their top.
    const rig = makeRig({ rows: makeRows(20, 180), loadsOlder: true, promptCount: 200 });
    rig.render();
    const room = rig.frame.older.room;
    expect(room).toBeGreaterThan(0);
    expect(rig.scroller.scrollHeight).toBe(1175 + room);
    rig.scroll(-500);
    const row = rig.mountedIds().find((id) => (rig.screenY(id) ?? -1) >= 0)!;
    expect(rig.scroller.scrollHeight).toBe(1175);
    expect(rig.scroller.scrollTop).toBe(275);
    expect(rig.screenY(row)).toBeGreaterThanOrEqual(0);
  });

  test("room a page showed short is added as the reader scrolls up, once their input is quiet", () => {
    jest.useFakeTimers();
    try {
      const rig = loaded();
      rig.scroll(-3000);
      // The page's rows draw at 80 px, not 50: the 50 prompts still not loaded are estimated higher
      // than the room left for them.
      const rows = makeRows(150, 50);
      const estimate = estimateOf(rows);
      estimate.heights.fill(80, 0, 50);
      for (let index = 50; index < 100; index += 1) rig.setHeight(`row-${index}`, 80);
      rig.update({ rows, estimate });
      const room = rig.frame.older.room;
      expect(room).toBe(ROOM - 50 * 88);
      const height = rig.scroller.scrollHeight;
      rig.scroll(-200);
      const row = rig.mountedIds().find((id) => (rig.screenY(id) ?? -1) >= 0)!;
      const y = rig.screenY(row);
      expect(rig.scroller.scrollHeight).toBe(height);
      jest.advanceTimersByTime(1000);
      // Three quarters of the 200 px risen: the content grows above the rows, which stay in the view.
      expect(rig.scroller.scrollHeight).toBe(height + 150);
      expect(rig.screenY(row)).toBe(y);
    } finally {
      jest.useRealTimers();
    }
  });

  test("each step into the room is given back, also one that mounts no other row", () => {
    const rig = loaded();
    rig.scroll(-20_000);
    expect(rig.scroller.scrollTop).toBe(ROOM);
    // The first loaded rows are mounted already: a step from there draws nothing new.
    const renders = rig.renders;
    rig.scroll(-100);
    expect(rig.renders).toBe(renders);
    expect(rig.scroller.scrollTop).toBe(ROOM);
    expect(rig.screenY("row-100")).toBe(16);
    // A drag's step (no wheel) and a far one are given back the same.
    rig.scroll(-300, false);
    expect(rig.scroller.scrollTop).toBe(ROOM);
    rig.scroll(-3000);
    expect(rig.scroller.scrollTop).toBe(ROOM);
    expect(rig.screenY("row-100")).toBe(16);
  });

  test("a step into the room that a frame callback made is given back before that frame paints", () => {
    const rig = loaded();
    // A scroll with no input the list hears (the rig's own): only the frame guard reads between events.
    rig.scroll(-20_000, false);
    expect(rig.scroller.scrollTop).toBe(ROOM);
    // The rows at the loaded top are mounted to their margins: no other frame is asked for.
    for (let frame = 0; frame < 8; frame += 1) rig.advance(16);
    expect(rig.pendingFrames).toBe(1);
    for (const step of [-3000, -2400, -100]) {
      // The step moves the offset, and its scroll event is a frame away.
      rig.scroller.readerScroll(step);
      expect(rig.scroller.scrollTop).toBe(ROOM + step);
      rig.advance(16);
      expect(rig.scroller.scrollTop).toBe(ROOM);
      expect(rig.screenY("row-100")).toBe(16);
    }
  });

  test("a view left at the loaded top keeps the guard through a pause: the next step is given back before its frame paints", () => {
    const rig = loaded();
    rig.scroll(-20_000, false);
    expect(rig.scroller.scrollTop).toBe(ROOM);
    // A pause longer than the guard's idle time (250 ms), with no input and no row that changes.
    for (let frame = 0; frame < 20; frame += 1) rig.advance(16);
    rig.scroller.readerScroll(-2400);
    rig.advance(16);
    expect(rig.scroller.scrollTop).toBe(ROOM);
    expect(rig.screenY("row-100")).toBe(16);
    // A view nobody moves asks for no frame in the end.
    for (let frame = 0; frame < 200; frame += 1) rig.advance(16);
    expect(rig.pendingFrames).toBe(0);
  });

  test("frames longer than the guard's idle time do not end it for a view left at the loaded top", () => {
    const rig = loaded();
    rig.scroll(-20_000, false);
    expect(rig.scroller.scrollTop).toBe(ROOM);
    // Two frames of 300 ms each (a page of history that lands on a slow machine), then the step.
    rig.advance(300);
    rig.advance(300);
    rig.scroller.readerScroll(-2400);
    rig.advance(16);
    expect(rig.scroller.scrollTop).toBe(ROOM);
    expect(rig.screenY("row-100")).toBe(16);
  });
});

describe("the offset read before each frame paints (the frame guard)", () => {
  /// Whether rows are drawn over the whole 400 px view.
  const covered = (rig: ReturnType<typeof makeRig>) => {
    const tops = rig
      .mountedIds()
      .map((id) => rig.screenY(id)!)
      .filter((y) => y + 50 > 0 && y < 400);
    return tops.length > 0 && Math.min(...tops) <= 16 && Math.max(...tops) + 58 >= 400;
  };

  /// A chat of 400 rows whose reader scrolled up with no input the list hears (the rig's own scroll),
  /// with the mounted rows grown to their margins: from here only the frame guard asks for a frame.
  const scrolledUp = () => {
    const rig = makeRig({ rows: makeRows(400) });
    rig.render();
    for (let frame = 0; frame < 4; frame += 1) rig.advance(16);
    rig.scroll(-200, false);
    for (let frame = 0; frame < 8; frame += 1) rig.advance(16);
    expect(rig.pendingFrames).toBe(1);
    expect(covered(rig)).toBe(true);
    return rig;
  };

  test("a step a frame callback made is drawn in that frame, before its scroll event", () => {
    const rig = scrolledUp();
    // A fling's or a drag's steps: each moves the offset, and its scroll event is a frame away.
    for (const step of [-2400, -4800, -3600, 3000]) {
      rig.scroller.readerScroll(step);
      expect(covered(rig)).toBe(false);
      rig.advance(16);
      expect(covered(rig)).toBe(true);
    }
    // The scroll event of a step read already places nothing again.
    const renders = rig.renders;
    const writes = rig.scroller.writes;
    rig.engine.scrolled();
    expect(rig.renders).toBe(renders);
    expect(rig.scroller.writes).toBe(writes);
    expect(rig.engine.following).toBe(false);
  });

  test("on a page with a ResizeObserver its read is a report of the rows' own observer, taken before the rows' reports", () => {
    // Two observers report in an order that is the browser's. Where the rows' report came first
    // (WebKit), its pass read the reader's step and left the render to the next frame: a fling of
    // five viewports a frame painted most frames with no row (test/transcript-fling.test.ts).
    const scope = globalThis as { ResizeObserver?: unknown };
    const had = scope.ResizeObserver;
    const made: ((entries: { target: unknown }[]) => void)[] = [];
    const watched: unknown[] = [];
    scope.ResizeObserver = class {
      constructor(report: (entries: { target: unknown }[]) => void) {
        made.push(report);
      }
      observe(target: unknown) {
        watched.push(target);
      }
      unobserve() {}
      disconnect() {}
    };
    try {
      const rig = scrolledUp();
      // One observer: the guard made none of its own.
      expect(made.length).toBe(1);
      for (const step of [-2400, -4800, 3000]) {
        rig.scroller.readerScroll(step);
        watched.length = 0;
        const renders = rig.renders;
        // The frame's callbacks: the guard observes the spacer anew, and reads nothing yet.
        rig.advance(16);
        expect(watched).toEqual([rig.scroller.spacer]);
        expect(covered(rig)).toBe(false);
        expect(rig.renders).toBe(renders);
        // The observer's one report of the frame, a row's size first in it: the step is read before
        // the rows' pass, and the render it needs is asked for now, not for the next frame.
        const revision = rig.engine.getRevision();
        made[0]!([{ target: {} }, { target: rig.scroller.spacer }]);
        expect(rig.engine.getRevision()).not.toBe(revision);
        rig.render();
        expect(covered(rig)).toBe(true);
        // The rows mounted for this view grow to their margins: after that only the guard asks for a frame.
        for (let frame = 0; frame < 14 && rig.pendingFrames > 1; frame += 1) rig.advance(16);
        expect(rig.pendingFrames).toBe(1);
      }
      // The guard's report alone runs no pass over the rows.
      const writes = rig.scroller.writes;
      const revision = rig.engine.getRevision();
      made[0]!([{ target: rig.scroller.spacer }]);
      expect(rig.engine.getRevision()).toBe(revision);
      expect(rig.scroller.writes).toBe(writes);
    } finally {
      if (had === undefined) delete scope.ResizeObserver;
      else scope.ResizeObserver = had;
    }
  });

  test("at rest it asks for no frame: a first step of three viewports up lands on the history the window holds", () => {
    const rig = makeRig({ rows: makeRows(400) });
    rig.render();
    for (let frame = 0; frame < 48; frame += 1) rig.advance(16);
    expect(rig.pendingFrames).toBe(0);
    const renders = rig.renders;
    // A thumb dragged after a pause: no input comes before its first step, and no scroll event yet.
    rig.scroller.readerScroll(-1200);
    expect(covered(rig)).toBe(true);
    expect(rig.renders).toBe(renders);
  });

  test("the reader's input starts it before any scroll event", () => {
    const rig = makeRig({ rows: makeRows(400) });
    rig.render();
    for (let frame = 0; frame < 48; frame += 1) rig.advance(16);
    expect(rig.pendingFrames).toBe(0);
    // A press on the scrollbar, then the thumb's first step in a frame callback.
    rig.scroller.dispatch("pointerdown", { clientX: 10, clientY: 300, pointerType: "mouse" });
    expect(rig.pendingFrames).toBe(1);
    rig.scroller.readerScroll(-2400);
    rig.advance(16);
    expect(covered(rig)).toBe(true);
  });

  test("while the window still grows to its history, the offset is read before each frame paints", () => {
    const rig = makeRig({ rows: makeRows(400) });
    rig.render();
    rig.advance(16);
    // The window's next step and the guard's read, with no input and no scroll event: a step that
    // comes now (a thumb moved on after a pause) is drawn with its own rows.
    expect(rig.pendingFrames).toBe(2);
    // Grown and still: it asks for no frame.
    for (let frame = 0; frame < 60; frame += 1) rig.advance(16);
    expect(rig.pendingFrames).toBe(0);
  });

  test("it ends once the offset has stood still, and the next scroll event starts it again", () => {
    const rig = scrolledUp();
    // Still for longer than the guard reads: no frame is asked for, and a step is left to its event.
    for (let frame = 0; frame < 40; frame += 1) rig.advance(16);
    expect(rig.pendingFrames).toBe(0);
    rig.scroller.readerScroll(-2400);
    rig.advance(16);
    expect(covered(rig)).toBe(false);
    rig.engine.scrolled();
    expect(rig.pendingFrames).toBeGreaterThan(0);
  });

  test("a hidden scroller is not read", () => {
    // A wheel up at the end waits two frames for its scroll (`heard`); the guard would read for 250 ms.
    const framesAfterWheel = (shown: boolean) => {
      const rig = makeRig({ rows: makeRows(400) });
      rig.render();
      // The window grows to its history, then the guard reads on for 250 ms.
      for (let frame = 0; frame < 48; frame += 1) rig.advance(16);
      if (!shown) rig.show(false);
      for (let frame = 0; frame < 4; frame += 1) rig.advance(16);
      expect(rig.pendingFrames).toBe(0);
      rig.scroller.dispatch("wheel", { deltaY: -40, deltaX: 0 });
      rig.engine.scrolled();
      for (let frame = 0; frame < 4; frame += 1) rig.advance(16);
      return rig.pendingFrames;
    };
    expect(framesAfterWheel(true)).toBe(1);
    expect(framesAfterWheel(false)).toBe(0);
  });
});

describe("a press on a followed view", () => {
  const press = { clientX: 10, clientY: 300, target: { closest: () => null } };
  const pressed = () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroller.dispatch("pointerdown", press);
    return rig;
  };

  test("holds the view where it is while rows arrive and grow, and the view still follows", () => {
    const rig = pressed();
    const y = rig.screenY("row-99");
    rig.update({ rows: makeRows(101) });
    expect(rig.scroller.scrollTop).toBe(END);
    expect(rig.screenY("row-99")).toBe(y);
    rig.resize("row-100", 250);
    expect(rig.scroller.scrollTop).toBe(END);
    expect(rig.engine.following).toBe(true);
    expect(rig.frame.behind).toBe(false);
    // The release holds as long as an input does: the view is still where the press found it.
    rig.scroller.ownerDocument.dispatch("pointerup", { target: rig.scroller });
    rig.update({ rows: makeRows(102) });
    expect(rig.scroller.scrollTop).toBe(END);
  });

  test("ends once the reader's input has been quiet for as long as an input holds: the view goes to the end", () => {
    jest.useFakeTimers();
    try {
      const rig = pressed();
      rig.update({ rows: makeRows(102) });
      rig.scroller.ownerDocument.dispatch("pointerup", { target: rig.scroller });
      jest.advanceTimersByTime(999);
      expect(rig.scroller.scrollTop).toBe(END);
      jest.advanceTimersByTime(1);
      expect(rig.scroller.scrollTop).toBe(END + 2 * 58);
      expect(rig.engine.following).toBe(true);
      // No hold is left: the next row is followed in its commit.
      rig.update({ rows: makeRows(103) });
      expect(rig.scroller.scrollTop).toBe(END + 3 * 58);
    } finally {
      jest.useRealTimers();
    }
  });

  test("a wheel down and Jump to latest follow through it", () => {
    const rig = pressed();
    rig.update({ rows: makeRows(101) });
    rig.scroller.ownerDocument.dispatch("pointerup", { target: rig.scroller });
    expect(rig.scroller.scrollTop).toBe(END);
    // The wheel down scrolls nothing a browser would report: it alone takes the view to the end.
    rig.scroller.dispatch("wheel", { deltaY: 40, deltaX: 0 });
    expect(rig.scroller.scrollTop).toBe(END + 58);
    rig.update({ rows: makeRows(102) });
    expect(rig.scroller.scrollTop).toBe(END + 2 * 58);
    // A press after it holds again, and Jump to latest goes through that one.
    rig.scroller.dispatch("pointerdown", press);
    rig.update({ rows: makeRows(103) });
    expect(rig.scroller.scrollTop).toBe(END + 2 * 58);
    rig.engine.pin();
    expect(rig.scroller.scrollTop).toBe(END + 3 * 58);
    rig.update({ rows: makeRows(104) });
    expect(rig.scroller.scrollTop).toBe(END + 4 * 58);
  });

  test("a move down in the held view is no leave, and a move up leaves", () => {
    const rig = pressed();
    rig.update({ rows: makeRows(103) });
    expect(rig.scroller.scrollTop).toBe(END);
    // A selection drawn past the view's foot scrolls the view down, short of the end.
    rig.scroll(20, false);
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END + 20);
    rig.update({ rows: makeRows(104) });
    expect(rig.scroller.scrollTop).toBe(END + 20);
    // Up from there, away from the end: the view is the reader's.
    rig.scroll(-10, false);
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).toBe(END + 10);
  });

  test("a press on a control is a click and holds nothing", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroller.dispatch("pointerdown", { ...press, target: { closest: () => ({}) } });
    rig.update({ rows: makeRows(101) });
    expect(rig.scroller.scrollTop).toBe(END + 58);
  });
});

describe("the reader starts up from the end slowly", () => {
  test("steps of a few px each leave the end and are not pulled back", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-3);
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).toBe(END - 3);
    rig.scroll(-1);
    expect(rig.scroller.scrollTop).toBe(END - 4);
    // A row that comes in at the end moves nothing.
    const y = rig.screenY("row-99");
    rig.update({ rows: makeRows(101) });
    expect(rig.screenY("row-99")).toBe(y);
    expect(rig.engine.following).toBe(false);
  });

  test("a drift of two px keeps following where the reader left it, and one gesture's steps add up", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-2);
    expect(rig.engine.following).toBe(true);
    // Not written back to the end: the next step up starts from here.
    expect(rig.scroller.scrollTop).toBe(END - 2);
    rig.scroll(-2);
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).toBe(END - 4);
  });

  test("slow steps with a pause between them add up and leave the end: none is pulled back", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    for (let step = 1; step <= 3; step += 1) {
      rig.scroll(-2);
      expect(rig.scroller.scrollTop).toBe(END - 2 * step);
      rig.advance(220);
    }
    expect(rig.engine.following).toBe(false);
  });

  test("a drift the reader's hand rested on goes back to the end, and the count starts anew", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-2);
    rig.advance(900);
    expect(rig.scroller.scrollTop).toBe(END - 2);
    rig.advance(200);
    expect(rig.scroller.scrollTop).toBe(END);
    rig.scroll(-2);
    expect(rig.engine.following).toBe(true);
  });

  test("a row that arrives under a drifted view is followed to the end", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-2);
    rig.update({ rows: makeRows(101) });
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END + 58);
  });

  test("a trackpad's settle that goes both ways keeps following: a wheel down ends the travel up", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    for (const step of [-2, 2, -1, 3, -1, 1]) {
      rig.scroll(step);
      expect(rig.engine.following).toBe(true);
    }
    expect(rig.frame.pinned).toBe(true);
  });

  test("a move down inside the end's dead band follows again", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-3);
    expect(rig.engine.following).toBe(false);
    rig.scroll(2);
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END);
  });

  test("a move the page makes for the reader counts the same way", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    expect(rig.engine.moveBy(-1)).toBe(0);
    expect(rig.engine.following).toBe(true);
    expect(rig.engine.moveBy(-3)).toBe(-3);
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).toBe(END - 3);
  });
});

// A hidden page's chat lets its rows go (transcript/useHiddenRelease.ts): a frame planned with
// `released` mounts none, and the first frame without it brings back the rows its view needs.
describe("a view at the scroller's end that does not follow", () => {
  /// A Find match found at the end: the view is the reader's there.
  const stayed = () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.engine.stay();
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).toBe(END);
    return rig;
  };

  test("a wheel down, which scrolls nothing there, follows again, and a row that arrives is followed", () => {
    const rig = stayed();
    rig.scroller.dispatch("wheel", { deltaY: 40, deltaX: 0 });
    expect(rig.engine.following).toBe(true);
    expect(rig.frame.pinned).toBe(true);
    rig.update({ rows: makeRows(101) });
    expect(rig.scroller.scrollTop).toBe(END + 58);
  });

  test("a wheel up or sideways does not, nor a wheel down away from the end", () => {
    const rig = stayed();
    rig.scroller.dispatch("wheel", { deltaY: -1, deltaX: 0 });
    rig.scroller.dispatch("wheel", { deltaY: 10, deltaX: 40 });
    expect(rig.engine.following).toBe(false);
    const up = makeRig({ rows: makeRows(100) });
    up.render();
    up.scroll(-300);
    up.scroller.dispatch("wheel", { deltaY: 40, deltaX: 0 });
    expect(up.engine.following).toBe(false);
  });

  test("a key down on the list follows again, a key held with Shift (a selection) does not", () => {
    const rig = stayed();
    rig.scroller.ownerDocument.dispatch("keydown", { key: "ArrowDown", shiftKey: true, target: rig.scroller });
    expect(rig.engine.following).toBe(false);
    rig.scroller.ownerDocument.dispatch("keydown", { key: "ArrowUp", target: rig.scroller });
    expect(rig.engine.following).toBe(false);
    rig.scroller.ownerDocument.dispatch("keydown", { key: "PageDown", target: rig.scroller });
    expect(rig.engine.following).toBe(true);
  });

  test("a step up inside the end's dead band is left by a wheel down with no scroll", () => {
    const rig = makeRig({ rows: makeRows(100) });
    rig.render();
    rig.scroll(-3);
    expect(rig.engine.following).toBe(false);
    rig.scroller.dispatch("wheel", { deltaY: 40, deltaX: 0 });
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(END);
  });
});

describe("a hidden page's rows are let go (released)", () => {
  const settle = (rig: ReturnType<typeof makeRig>, frames = 60) => {
    for (let frame = 0; frame < frames; frame += 1) rig.advance(16);
  };
  /// A chat at its end, following, with rows 97 to 99 drawn taller than estimated.
  const following = () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    for (const id of ["row-97", "row-98", "row-99"]) rig.setHeight(id, 120);
    rig.render();
    settle(rig);
    return { rig, rows };
  };
  /// A reader 1000 px up from the end, with row 80 (over the view) and row 82 (in it) drawn taller.
  const scrolledUp = () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    rig.setHeight("row-80", 90);
    rig.setHeight("row-82", 130);
    rig.render();
    rig.scroll(-1000);
    settle(rig);
    return { rig, rows };
  };
  /// The row at the view's top and where it is drawn.
  const topRow = (rig: ReturnType<typeof makeRig>) => {
    const shown = rig.engine.onScreen()!;
    const id = shown.rows[shown.first]!.id;
    return { id, y: rig.screenY(id) };
  };
  const spacer = (rig: ReturnType<typeof makeRig>) => rig.scroller.spacer.style.height;

  test("no row is mounted, the content keeps its height and the scroller its offset, and nothing is written", () => {
    const { rig } = following();
    const before = { top: rig.scroller.scrollTop, height: spacer(rig), total: rig.frame.layout.totalHeight };
    const writes = rig.scroller.writes;
    rig.update({ released: true });
    expect(rig.mountedIds()).toEqual([]);
    expect(rig.frame.window).toEqual({ first: 0, last: 0 });
    expect(rig.frame.ranges.every((range) => range.last === range.first)).toBe(true);
    // The drawn heights outlive the rows: the layout is the one the rows were drawn in.
    expect(rig.frame.layout.totalHeight).toBe(before.total);
    expect(spacer(rig)).toBe(before.height);
    expect(rig.scroller.scrollTop).toBe(before.top);
    expect(rig.scroller.writes).toBe(writes);
    expect(rig.engine.following).toBe(true);
    settle(rig, 5);
    expect(rig.mountedIds()).toEqual([]);
    expect(rig.pendingFrames).toBe(0);
  });

  test("following: the first frame back draws only the rows near the view, at the same place", () => {
    const { rig } = following();
    const before = { ids: rig.mountedIds(), top: rig.scroller.scrollTop, y: rig.screenY("row-99") };
    rig.update({ released: true });
    rig.update({ released: false });
    expect(rig.scroller.scrollTop).toBe(before.top);
    expect(rig.screenY("row-99")).toBe(before.y);
    expect(rig.engine.following).toBe(true);
    // The view [5625, 6025) and half a viewport over it: rows from 93 on, of the rows mounted before.
    const first = rig.mountedIds();
    expect(first.length).toBeLessThan(before.ids.length);
    expect(first).toEqual(["row-93", "row-94", "row-95", "row-96", "row-97", "row-98", "row-99"]);
    // That frame paints as it is, with no pass of its own: the window grows from the frame after it.
    const placed = rig.events.placed.length;
    rig.advance(16);
    expect(rig.mountedIds()).toEqual(first);
    expect(rig.events.placed.length).toBe(placed);
    let most = 0;
    for (let frame = 0; frame < 30; frame += 1) {
      const had = rig.mountedIds().length;
      rig.advance(16);
      most = Math.max(most, rig.mountedIds().length - had);
    }
    expect(most).toBeLessThanOrEqual(2);
    // The rows mounted before the page hid are mounted again, and the view did not move.
    expect(rig.mountedIds().sort()).toEqual([...before.ids].sort());
    expect(rig.scroller.scrollTop).toBe(before.top);
    expect(rig.screenY("row-99")).toBe(before.y);
  });

  test("scrolled up: the first frame back has the same top row at the same offset, and the same scroll offset", () => {
    const { rig } = scrolledUp();
    const before = {
      ids: rig.mountedIds(),
      window: rig.frame.window,
      top: rig.scroller.scrollTop,
      row: topRow(rig),
      place: rig.engine.place(),
    };
    expect(before.place).not.toBeNull();
    const writes = rig.scroller.writes;
    rig.update({ released: true });
    expect(rig.mountedIds()).toEqual([]);
    expect(rig.scroller.scrollTop).toBe(before.top);
    expect(rig.scroller.writes).toBe(writes);
    expect(rig.engine.place()).toEqual(before.place);
    rig.update({ released: false });
    expect(rig.scroller.scrollTop).toBe(before.top);
    expect(topRow(rig)).toEqual(before.row);
    expect(rig.engine.place()).toEqual(before.place);
    expect(rig.engine.following).toBe(false);
    expect(rig.frame.behind).toBe(true);
    expect(rig.mountedIds().length).toBeLessThan(before.ids.length);
    const shown = rig.engine.onScreen()!;
    for (let index = shown.first; index < shown.last; index += 1)
      expect(rig.screenY(shown.rows[index]!.id)).toBeDefined();
    settle(rig);
    // Also the rows the scroll here had left mounted past the margin: the window is the one from before.
    expect(rig.frame.window).toEqual(before.window);
    expect(rig.mountedIds().sort()).toEqual([...before.ids].sort());
    expect(rig.scroller.scrollTop).toBe(before.top);
    expect(topRow(rig)).toEqual(before.row);
    const renders = rig.renders;
    settle(rig, 10);
    expect(rig.renders).toBe(renders);
  });

  test("rows that arrive while they are let go: a view that follows shows the end in its first frame back", () => {
    const { rig, rows } = following();
    const writes = rig.scroller.writes;
    rig.update({ released: true });
    const longer = [...rows, ...makeRows(5, 100)];
    rig.update({ rows: longer, released: true });
    expect(rig.mountedIds()).toEqual([]);
    expect(rig.scroller.writes).toBe(writes);
    // The view is kept at the end for what the owner reads of it: the last row is in it.
    expect(rig.engine.onScreen()!.last).toBe(105);
    expect(rig.engine.following).toBe(true);
    rig.update({ released: false });
    // Rows 97 to 99 keep their 120 px: the end lies 3 x 70 px under the one of 105 estimated rows.
    expect(rig.scroller.scrollTop).toBe(END + 5 * 58 + 3 * 70);
    expect(rig.screenY("row-104")).toBe(400 - 7 - 50);
    expect(rig.engine.following).toBe(true);
    expect(rig.frame.behind).toBe(false);
  });

  test("rows that arrive while they are let go: a reader's place stays", () => {
    const { rig, rows } = scrolledUp();
    const before = { top: rig.scroller.scrollTop, row: topRow(rig), place: rig.engine.place() };
    rig.update({ released: true });
    rig.update({ rows: [...rows, ...makeRows(5, 100)], released: true });
    expect(rig.engine.place()).toEqual(before.place);
    rig.update({ released: false });
    expect(rig.scroller.scrollTop).toBe(before.top);
    expect(topRow(rig)).toEqual(before.row);
    expect(rig.engine.place()).toEqual(before.place);
    expect(rig.engine.following).toBe(false);
  });

  test("a view that went elsewhere while they were let go starts its window anew", () => {
    const { rig, rows } = following();
    rig.update({ released: true });
    // 60 rows arrive: the end is far under the rows that were mounted.
    rig.update({ rows: [...rows, ...makeRows(60, 100)], released: true });
    rig.update({ released: false });
    settle(rig);
    expect(rig.mountedIds()).toContain("row-159");
    expect(rig.mountedIds()).not.toContain("row-99");
  });

  test("the reader's scroll after the return ends the growth back: the window is the view's own", () => {
    const { rig } = scrolledUp();
    const before = rig.frame.window;
    rig.update({ released: true });
    rig.update({ released: false });
    rig.scroll(-30);
    settle(rig);
    // The margin of the view, with none of the rows the first scroll had left mounted past it.
    expect(rig.frame.window.first).toBeGreaterThan(before.first);
  });

  test("a jump after the return ends the growth back too", () => {
    const { rig } = scrolledUp();
    rig.update({ released: true });
    rig.update({ released: false });
    rig.engine.scrollToRow("row-40");
    rig.render();
    settle(rig);
    expect(rig.mountedIds()).toContain("row-40");
    // Rows 88 to 93 were mounted before the page hid, 48 rows under this view.
    expect(rig.mountedIds()).not.toContain("row-90");
  });

  test("rows that arrive after the return end the growth back: the view that follows them lets go as ever", () => {
    const { rig, rows } = following();
    const before = rig.frame.window;
    rig.update({ released: true });
    rig.update({ released: false });
    settle(rig);
    expect(rig.frame.window).toEqual(before);
    rig.update({ rows: [...rows, ...makeRows(40, 100)] });
    settle(rig);
    expect(rig.mountedIds()).toContain("row-139");
    expect(rig.mountedIds()).not.toContain(rows[before.first]!.id);
  });

  test("the owner is told nothing and asked for nothing, and is asked again on the return", () => {
    const rows = makeRows(20);
    const rig = makeRig({ rows, loadsOlder: true });
    rig.render();
    // The open's ask for older history waits for its first frame: the page hides before it.
    expect(rig.events.nearTop).toEqual([]);
    const placed = rig.events.placed.length;
    rig.update({ released: true });
    rig.update({ rows: [...rows, ...makeRows(2, 20)], released: true });
    settle(rig, 5);
    rig.advance(600);
    expect(rig.events.nearTop).toEqual([]);
    expect(rig.events.placed.length).toBe(placed);
    expect(rig.engine.nearFirstRow(100)).toBe(false);
    rig.update({ released: false });
    expect(rig.events.nearTop).toHaveLength(1);
    expect(rig.events.placed.length).toBeGreaterThan(placed);
    expect(rig.engine.nearFirstRow(100)).toBe(true);
  });

  test("a read of older history that ends while they are let go is asked again on the return, not before", async () => {
    const rows = makeRows(20);
    const rig = makeRig({ rows, loadsOlder: true });
    let landed!: () => void;
    rig.older.read = () => new Promise<void>((resolve) => (landed = resolve));
    rig.render();
    settle(rig, 3);
    expect(rig.events.nearTop).toHaveLength(1);
    rig.update({ released: true });
    // The read brought no page: its next ask waits for the rows.
    landed();
    await Promise.resolve();
    await Promise.resolve();
    rig.advance(600);
    rig.advance(600);
    expect(rig.events.nearTop).toHaveLength(1);
    rig.update({ released: false });
    expect(rig.events.nearTop).toHaveLength(2);
  });

  test("newer history is not asked for while they are let go, nor is a read that ends then asked again", async () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows });
    let landed!: () => void;
    rig.newer.read = () => new Promise<void>((resolve) => (landed = resolve));
    rig.render();
    rig.scroll(-4000);
    settle(rig, 30);
    // The client lets the newest 40 rows go: the view is near the last held row, and its read is out.
    rig.update({ rows: rows.slice(0, 60), loadsNewer: true });
    expect(rig.events.nearEnd).toBe(1);
    rig.update({ released: true });
    landed();
    await Promise.resolve();
    await Promise.resolve();
    rig.advance(600);
    rig.advance(600);
    expect(rig.events.nearEnd).toBe(1);
    rig.update({ released: false });
    expect(rig.events.nearEnd).toBe(2);
  });

  test("a row kept mounted outside the window is let go too, and is back with the rows", () => {
    const { rig } = following();
    rig.engine.keep(["row-10"]);
    rig.render();
    expect(rig.mountedIds()).toContain("row-10");
    rig.update({ released: true });
    expect(rig.mountedIds()).toEqual([]);
    rig.update({ released: false });
    expect(rig.mountedIds()).toContain("row-10");
  });

  test("a held row is held no more, and a jump cuts: the view is where the mode puts it on the return", () => {
    const { rig } = scrolledUp();
    // A hold that waits for the reader's change to be drawn asks the page in every pass.
    let asked = 0;
    rig.engine.holdRow("row-84", undefined, undefined, { drawn: () => (asked += 1) < 0 });
    rig.update({ released: true });
    expect(rig.engine.holding).toBe(false);
    expect(asked).toBe(0);
    expect(rig.engine.moveBy(-100)).toBe(0);
    // Jump to latest with its glide: no frame paints one.
    const writes = rig.scroller.writes;
    rig.engine.pin({ viewports: 1, ms: () => 200, curve: [0.2, 0, 0, 1] });
    expect(rig.pendingFrames).toBe(0);
    expect(rig.scroller.writes).toBe(writes);
    expect(rig.engine.following).toBe(true);
    rig.update({ released: false });
    expect(rig.scroller.scrollTop).toBe(rig.frame.layout.totalHeight - 400);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 50);
  });

  test("a pane with no box while its rows are let go keeps the place through both", () => {
    const { rig } = scrolledUp();
    const before = { top: rig.scroller.scrollTop, row: topRow(rig) };
    rig.update({ released: true });
    rig.show(false);
    // The rows come back before the box does: nothing can be placed yet.
    rig.update({ released: false });
    rig.show(true);
    expect(rig.scroller.scrollTop).toBe(before.top);
    expect(topRow(rig)).toEqual(before.row);
    expect(rig.engine.following).toBe(false);
  });

  test("a pane that lost its box first, and has it again before the rows are back, keeps the place", () => {
    const { rig, rows } = following();
    rig.show(false);
    rig.update({ released: true });
    rig.update({ rows: [...rows, ...makeRows(5, 100)], released: true });
    rig.show(true);
    expect(rig.mountedIds()).toEqual([]);
    rig.update({ released: false });
    expect(rig.scroller.scrollTop).toBe(END + 5 * 58 + 3 * 70);
    expect(rig.screenY("row-104")).toBe(400 - 7 - 50);
    expect(rig.engine.following).toBe(true);
  });

  test("another chat while they are let go mounts none, and opens at its own end on the return", () => {
    const { rig } = scrolledUp();
    const before = rig.frame.window;
    rig.update({ released: true });
    // Its rows have the ids of the last chat's (row ids are a chat's own).
    rig.update({ rows: makeRows(100), sessionId: "other", released: true });
    expect(rig.mountedIds()).toEqual([]);
    rig.update({ released: false });
    expect(rig.engine.following).toBe(true);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 50);
    settle(rig);
    // None of the last chat's window is grown back to.
    expect(rig.frame.window.first).toBeGreaterThan(before.first);
  });

  test("hidden in the middle of a scroll: the view rests, and the rows mounted then are back with no lead", () => {
    const rows = makeRows(200);
    const rig = makeRig({ rows });
    rig.render();
    settle(rig);
    rig.scroll(-3000);
    // Three frames into the scroll's growth, before the view counts as resting.
    for (let frame = 0; frame < 3; frame += 1) rig.advance(16);
    const before = { window: rig.frame.window, top: rig.scroller.scrollTop };
    rig.update({ released: true });
    rig.update({ released: false });
    settle(rig);
    // The rows mounted then are back. Over them the window grows to the history of a view at rest
    // (five viewports, from row 106), not to the scroll's lead (from row 103).
    expect(before.window.first).toBe(121);
    expect(rig.frame.window).toEqual({ first: 106, last: before.window.last });
    expect(rig.scroller.scrollTop).toBe(before.top);
  });

  test("hidden in the middle of a glide to the end: the view is at the end on the return", () => {
    const { rig } = scrolledUp();
    rig.engine.pin({ viewports: 4, ms: () => 200, curve: [0.2, 0, 0, 1] });
    rig.render();
    rig.advance(16);
    expect(rig.scroller.scrollTop).toBeLessThan(rig.frame.layout.totalHeight - 400);
    rig.update({ released: true });
    rig.update({ released: false });
    expect(rig.scroller.scrollTop).toBe(rig.frame.layout.totalHeight - 400);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 50);
    const top = rig.scroller.scrollTop;
    settle(rig, 5);
    expect(rig.scroller.scrollTop).toBe(top);
  });
});

describe("a jump renders its rows in the task that asked for it", () => {
  test("a cut to rows that are not mounted asks for the render at once, and waits for no frame", () => {
    const rig = makeRig({ rows: makeRows(200) });
    rig.render();
    expect(rig.mountedIds()).not.toContain("row-20");
    const revision = rig.engine.getRevision();
    const frames = rig.pendingFrames;
    expect(rig.engine.scrollToRow("row-20", 19)).toBe(true);
    // The render is asked for now: the click's own task draws the rows, before the next frame begins.
    expect(rig.engine.getRevision()).toBeGreaterThan(revision);
    expect(rig.pendingFrames).toBeLessThanOrEqual(frames);
    rig.render();
    expect(rig.screenY("row-20")).toBe(35);
  });

  test("a jump back to the end does too", () => {
    const rig = makeRig({ rows: makeRows(200) });
    rig.render();
    rig.engine.scrollToRow("row-20", 19);
    rig.render();
    expect(rig.mountedIds()).not.toContain("row-199");
    const revision = rig.engine.getRevision();
    expect(rig.engine.pin()).toBe(true);
    expect(rig.engine.getRevision()).toBeGreaterThan(revision);
  });
});

describe("a jump to a row its commit draws (a rail jump to history just read)", () => {
  // The landing the prompt rail asks for: the row's top 35 px under the view's top, 19 px under the
  // thread's padding (16 px).
  const UNDER = 19;

  test("lands on the row in the commit that draws it, and the row stays there as older rows land", () => {
    const rig = makeRig({ rows: makeRows(40, 60) });
    const places: unknown[] = [];
    rig.engine.listen({ rested: (place) => places.push(place) });
    rig.render();
    expect(rig.engine.following).toBe(true);
    // The row is not held yet: `scrollToRow` moves nothing, and the aim waits for its commit.
    expect(rig.engine.scrollToRow("row-30", UNDER)).toBe(false);
    const before = rig.scroller.scrollTop;
    rig.update({ rows: makeRows(80, 20) }, () => expect(rig.engine.aimRow("row-30", UNDER)).toBe(true));
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).not.toBe(before);
    expect(rig.screenY("row-30")).toBe(35);
    // Row 30 is the eleventh of the rows: 10 x 58 = 580, and the view's top lies 19 px over it.
    expect(places).toEqual([{ rowId: "row-29", offset: 39 }]);
    // A page of older rows lands above, at other heights than estimated: the row does not move.
    for (let index = 0; index < 20; index += 1) rig.setHeight(`row-${index}`, 90);
    rig.update({ rows: makeRows(100) });
    expect(rig.screenY("row-30")).toBe(35);
    // Taken once: rows that come later go nowhere.
    rig.engine.pin();
    rig.update({ rows: makeRows(101) });
    expect(rig.engine.following).toBe(true);
  });

  test("the landing draws the rows around the view: the history over it comes after the landing's frames", () => {
    const rig = makeRig({ rows: makeRows(40, 360) });
    rig.render();
    rig.update({ rows: makeRows(400) }, () => expect(rig.engine.aimRow("row-200", UNDER)).toBe(true));
    expect(rig.screenY("row-200")).toBe(35);
    const landed = rig.mountedIds().length;
    for (let frame = 0; frame < 4; frame += 1) rig.advance(16);
    expect(rig.mountedIds().length).toBe(landed);
    for (let frame = 0; frame < 12; frame += 1) rig.advance(16);
    expect(rig.mountedIds().length).toBeGreaterThan(landed);
    expect(rig.screenY("row-200")).toBe(35);
  });

  test("asked for before the page lands, it holds over commits that do not draw the row", () => {
    const rows = makeRows(40, 60);
    const rig = makeRig({ rows });
    rig.render();
    rig.engine.aimRow("row-30", UNDER);
    rig.update({ rows: [...rows, ...makeRows(1, 100)] });
    expect(rig.engine.following).toBe(true);
    rig.update({ rows: makeRows(81, 20) });
    expect(rig.engine.following).toBe(false);
    expect(rig.screenY("row-30")).toBe(35);
  });

  test("a window that ends before the chat's latest row: the row lands, with the room under it kept", () => {
    const rig = makeRig({ rows: makeRows(100, 1000), loadsOlder: true });
    rig.render();
    const height = rig.scroller.scrollHeight;
    // The client holds the prompt's page alone now (direct.ts `jumpWindow`): no row of before is left.
    rig.update({ rows: makeRows(12, 400), loadsNewer: true }, () => rig.engine.aimRow("row-402", UNDER));
    expect(rig.engine.following).toBe(false);
    expect(rig.screenY("row-402")).toBe(35);
    expect(rig.mountedIds()).toContain("row-402");
    // The content keeps its height: the rows that left are room under the window.
    expect(rig.scroller.scrollHeight).toBe(height);
    expect(rig.frame.newer.room).toBe(88 * 58);
    // The view is near both ends of the window: a page is asked for each way, and neither moves the row.
    expect(rig.events.nearTop.length).toBeGreaterThan(0);
    expect(rig.events.nearEnd).toBeGreaterThan(0);
    rig.update({ rows: makeRows(42, 370) });
    expect(rig.screenY("row-402")).toBe(35);
    rig.update({ rows: makeRows(72, 370) });
    expect(rig.screenY("row-402")).toBe(35);
    for (let frame = 0; frame < 10; frame += 1) rig.advance(16);
    expect(rig.screenY("row-402")).toBe(35);
    expect(rig.engine.following).toBe(false);
  });

  test("the first row of the rows rests at the content's top, and stays there when older rows land", () => {
    const rig = makeRig({ rows: makeRows(100, 1000), loadsOlder: true });
    rig.render();
    rig.update({ rows: makeRows(30, 400), loadsNewer: true }, () => rig.engine.aimRow("row-400", UNDER));
    expect(rig.scroller.scrollTop).toBe(0);
    expect(rig.screenY("row-400")).toBe(16);
    rig.update({ rows: makeRows(60, 370) });
    expect(rig.screenY("row-400")).toBe(16);
    expect(rig.scroller.scrollTop).toBe(30 * 58);
  });

  describe("a landing on the first loaded row, with room held above it for older history", () => {
    // Rows 100 to 199 of a chat of 200 prompts: the room above them is for the hundred before.
    // A row draws 16 px under its top, so one asked UNDER px under the view's top is drawn LANDS px down.
    const LANDS = UNDER + 16;
    const landed = () => {
      const rig = makeRig({ rows: makeRows(100, 100), loadsOlder: true, promptCount: 200 });
      rig.render();
      const room = rig.frame.older.room;
      expect(room).toBeGreaterThan(UNDER);
      rig.engine.scrollToRow("row-100", UNDER, 0, undefined, true);
      rig.render();
      return { rig, room };
    };

    test("the row lands at its place at once, the view that far into the room, and stays when older rows land", () => {
      const { rig, room } = landed();
      // The other 19 px of the landing are the room's.
      expect(rig.screenY("row-100")).toBe(LANDS);
      expect(rig.scroller.scrollTop).toBe(room - UNDER);
      for (let frame = 0; frame < 10; frame += 1) rig.advance(16);
      expect(rig.screenY("row-100")).toBe(LANDS);
      rig.update({ rows: makeRows(130, 70) });
      expect(rig.screenY("row-100")).toBe(LANDS);
      // The rows' top is the floor again: a scroll up stops at the first loaded row.
      rig.scroll(-30 * 58 - 400);
      expect(rig.screenY("row-70")).toBe(16);
    });

    test("an aimed jump lands there too, in the commit that brings the row", () => {
      const rig = makeRig({ rows: makeRows(100, 1000), loadsOlder: true, promptCount: 1100 });
      rig.render();
      rig.update({ rows: makeRows(100, 400), loadsNewer: true }, () => rig.engine.aimRow("row-400", UNDER));
      expect(rig.frame.older.room).toBeGreaterThan(UNDER);
      expect(rig.screenY("row-400")).toBe(LANDS);
      rig.update({ rows: makeRows(130, 370) });
      expect(rig.screenY("row-400")).toBe(LANDS);
    });

    test("the reader's wheel up there moves nothing, and a move down gives the room back px by px", () => {
      const { rig, room } = landed();
      rig.scroll(-40);
      expect(rig.screenY("row-100")).toBe(LANDS);
      // 5 px down: the view is 14 px in the room, and a wheel up stops there, not 19 px in.
      rig.scroll(5);
      expect(rig.screenY("row-100")).toBe(LANDS - 5);
      rig.scroll(-40);
      expect(rig.screenY("row-100")).toBe(LANDS - 5);
      // Down among the rows and back up: the first loaded row is where the scroll stops.
      rig.scroll(300);
      rig.scroll(-900);
      expect(rig.scroller.scrollTop).toBe(room);
      expect(rig.screenY("row-100")).toBe(16);
    });

    test("a glide from there starts where the view is: no step to the rows' top first", () => {
      const { rig, room } = landed();
      const from = rig.scroller.scrollTop;
      expect(from).toBe(room - UNDER);
      rig.engine.scrollToRow("row-103", UNDER, 0, GLIDE);
      rig.render();
      const tops: number[] = [];
      for (let frame = 0; frame < 6; frame += 1) {
        rig.advance(16, true);
        tops.push(rig.scroller.scrollTop);
      }
      // Each frame goes on from the one before: the first is not a 19 px step to the rows' top with
      // frames that stand still after it.
      expect(tops[0]!).toBeLessThan(room);
      for (let frame = 1; frame < tops.length; frame += 1) expect(tops[frame]!).toBeGreaterThan(tops[frame - 1]!);
      for (let frame = 0; frame < 60; frame += 1) rig.advance(16, true);
      expect(rig.screenY("row-103")).toBe(LANDS);
      // The glide left the room: its edge is the floor again.
      rig.scroll(-900);
      expect(rig.scroller.scrollTop).toBe(room);
    });

    test("a jump that is no landing cuts to the rows' top, as before", () => {
      const { rig, room } = landed();
      rig.engine.scrollToRow("row-100", UNDER);
      rig.render();
      expect(rig.scroller.scrollTop).toBe(room);
      expect(rig.screenY("row-100")).toBe(16);
    });
  });

  test("a jump to a held row at the content's top stays there too, when asked to", () => {
    const rig = makeRig({ rows: makeRows(100, 400), loadsOlder: true });
    rig.render();
    rig.engine.scrollToRow("row-400", UNDER, 0, undefined, true);
    rig.render();
    expect(rig.screenY("row-400")).toBe(16);
    rig.update({ rows: makeRows(130, 370) });
    expect(rig.screenY("row-400")).toBe(16);
    // Not asked to: the row goes on to its place once the content lets it.
    rig.engine.scrollToRow("row-370", UNDER);
    rig.render();
    expect(rig.screenY("row-370")).toBe(16);
    rig.update({ rows: makeRows(160, 340) });
    expect(rig.screenY("row-370")).toBe(35);
  });

  test("the reader's input before the row comes drops it, and so does another jump", () => {
    const rows = makeRows(40, 60);
    const rig = makeRig({ rows });
    rig.render();
    rig.engine.aimRow("row-30", UNDER);
    rig.scroller.dispatch("wheel", { deltaY: 10, deltaX: 0 });
    rig.update({ rows: makeRows(80, 20) });
    expect(rig.engine.following).toBe(true);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 50);
    rig.engine.aimRow("row-10", UNDER);
    rig.engine.scrollToRow("row-90");
    rig.update({ rows: makeRows(100) });
    expect(rig.screenY("row-90")).toBe(16);
  });

  test("the reader's scroll that no input was heard for (the scrollbar) drops it too", () => {
    const rig = makeRig({ rows: makeRows(40, 60) });
    rig.render();
    rig.engine.aimRow("row-30", UNDER);
    rig.scroll(-600, false);
    const place = rig.engine.place();
    rig.update({ rows: makeRows(80, 20) });
    expect(rig.engine.place()).toEqual(place!);
    expect(rig.mountedIds()).not.toContain("row-30");
  });

  test("another chat takes none of it, and a hidden view takes no aim", () => {
    const rig = makeRig({ rows: makeRows(40, 60) });
    rig.render();
    rig.engine.aimRow("row-30", UNDER);
    rig.update({ rows: makeRows(80, 20), sessionId: "other" });
    expect(rig.engine.following).toBe(true);
    rig.show(false);
    rig.update({ viewHeight: 0 });
    expect(rig.engine.aimRow("row-30", UNDER)).toBe(false);
  });
});
