// The engine's side of the bottom stack's room (listStackRoom.ts): what takes the room back, and when.
// Where the rows rest for each part of the stack is in stackRoom.test.tsx, on both lists.
import { describe, expect, test } from "bun:test";
import { makeRig, makeRows } from "./listTestRig";
import { TAIL_ROOM_QUIET_MS } from "./listTailRoom";

const VIEW = 400;
/// How far the content goes on under the view.
const under = (rig: ReturnType<typeof makeRig>) => rig.scroller.scrollHeight - VIEW - rig.scroller.scrollTop;

describe("the tray the reader opened over the rows' foot", () => {
  const opened = () => {
    const rig = makeRig({ rows: makeRows(100), dockSpace: 120, dockTray: 32, running: true });
    rig.render();
    const end = rig.scroller.scrollTop;
    rig.engine.trayToggled(true);
    rig.update({ dockSpace: 240, dockTray: 152 });
    return { rig, end };
  };

  test("lies over the foot: the view's end stays", () => {
    const { rig, end } = opened();
    expect(rig.scroller.scrollTop).toBe(end);
    expect(rig.frame.stack.opened).toBe(120);
    expect(under(rig)).toBe(0);
  });

  test("the same growth with no toggle is room at once", () => {
    const rig = makeRig({ rows: makeRows(100), dockSpace: 120, dockTray: 32, running: true });
    rig.render();
    const end = rig.scroller.scrollTop;
    rig.update({ dockSpace: 240, dockTray: 152 });
    expect(rig.scroller.scrollTop).toBe(end + 120);
  });

  test("a click that changed no height is no toggle: the next growth is the tray's own", () => {
    const rig = makeRig({ rows: makeRows(100), dockSpace: 120, dockTray: 32, running: true });
    rig.render();
    const end = rig.scroller.scrollTop;
    rig.engine.trayToggled(true);
    rig.engine.trayToggled(false);
    rig.update({ dockSpace: 240, dockTray: 152 });
    expect(rig.scroller.scrollTop).toBe(end + 120);
  });

  test("a toggle the room still holds something of is not taken back", () => {
    const { rig, end } = opened();
    rig.engine.trayToggled(false);
    rig.update({ dockSpace: 250, dockTray: 162 });
    expect(rig.scroller.scrollTop).toBe(end);
  });

  test("the wheel past the end: the room takes the list under the view, and the wheel scrolls into it", () => {
    const { rig, end } = opened();
    const row = rig.screenY("row-99");
    rig.scroll(40);
    expect(rig.screenY("row-99")).toBe(row! - 40);
    expect(rig.engine.following).toBe(false);
    expect(under(rig)).toBe(80);
    rig.scroll(80);
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(end + 120);
  });

  test("a wheel past the end that scrolls nothing follows again, at the end the room now has", () => {
    const { rig, end } = opened();
    rig.scroller.dispatch("wheel", { deltaY: 40, deltaX: 0 });
    expect(rig.engine.following).toBe(false);
    expect(rig.scroller.scrollTop).toBe(end);
    expect(under(rig)).toBe(120);
    // Two frames with no scroll event: a scroller inside a row took the tick.
    rig.advance(16);
    rig.advance(16);
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollTop).toBe(end + 120);
  });

  test("a wheel down with nothing opened keeps following", () => {
    const rig = makeRig({ rows: makeRows(100), dockSpace: 120, dockTray: 32 });
    rig.render();
    rig.scroller.dispatch("wheel", { deltaY: 40, deltaX: 0 });
    expect(rig.engine.following).toBe(true);
  });
});

describe("blank room held for a part of the stack that left", () => {
  /// A running chat that follows, its first rows mounted and measured: the view is still.
  const still = () => {
    const rig = makeRig({ rows: makeRows(100), dockSpace: 120, dockTray: 64, running: true });
    rig.render();
    for (let frame = 0; frame < 8; frame += 1) rig.advance(16);
    return rig;
  };

  test("goes once the view is still, and the watchers hear how far the rows came down", () => {
    const rig = still();
    const dropped: number[] = [];
    rig.engine.watchRoom((by) => dropped.push(by));
    const row = rig.screenY("row-99")!;
    rig.update({ dockSpace: 88, dockTray: 32 });
    expect(rig.screenY("row-99")).toBe(row);
    expect(rig.frame.stack.blank).toBe(32);
    rig.advance(TAIL_ROOM_QUIET_MS - 1);
    expect(rig.screenY("row-99")).toBe(row);
    rig.advance(1);
    expect(rig.screenY("row-99")).toBe(row + 32);
    expect(dropped).toEqual([32]);
    expect(under(rig)).toBe(0);
  });

  test("a stack that changes again starts the wait anew", () => {
    const rig = still();
    const row = rig.screenY("row-99")!;
    rig.update({ dockSpace: 100, dockTray: 44 });
    rig.advance(TAIL_ROOM_QUIET_MS - 100);
    rig.update({ dockSpace: 88, dockTray: 32 });
    rig.advance(TAIL_ROOM_QUIET_MS - 100);
    expect(rig.screenY("row-99")).toBe(row);
    rig.advance(100);
    expect(rig.screenY("row-99")).toBe(row + 32);
  });

  test("stays while the reader is scrolled up", () => {
    const rig = makeRig({ rows: makeRows(100), dockSpace: 120, dockTray: 64, running: true });
    rig.render();
    rig.update({ dockSpace: 88, dockTray: 32 });
    rig.scroll(-200);
    const height = rig.scroller.scrollHeight;
    rig.advance(TAIL_ROOM_QUIET_MS * 2);
    expect(rig.scroller.scrollHeight).toBe(height);
  });

  test("Jump to latest takes it at once, and gives a notice over the rows' foot its room", () => {
    const rig = makeRig({ rows: makeRows(100), dockSpace: 120, dockTray: 64, running: true });
    rig.render();
    const end = rig.scroller.scrollTop;
    rig.update({ dockSpace: 128, dockTray: 32, dockNotice: 40 });
    // The tray line's room stays (32 px), and the notice lies over the foot (40 px).
    expect(rig.scroller.scrollTop).toBe(end);
    rig.engine.pin();
    expect(rig.scroller.scrollTop).toBe(end + 8);
    expect([rig.frame.stack.blank, rig.frame.stack.over]).toEqual([32, -32 + 40]);
    rig.render();
    expect([rig.frame.stack.blank, rig.frame.stack.over]).toEqual([0, 0]);
  });

  test("room taken between a render and its commit is not given back by that commit's frame", () => {
    const rig = makeRig({ rows: makeRows(100), dockSpace: 120 });
    rig.render();
    const end = rig.scroller.scrollTop;
    rig.update({ dockSpace: 160, dockNotice: 40 });
    expect(rig.scroller.scrollTop).toBe(end);
    // The frame is planned with the notice over the rows' foot; Jump to latest comes before its commit.
    rig.update({ viewHeight: VIEW }, () => rig.engine.pin());
    expect(rig.scroller.scrollTop).toBe(end + 40);
    expect(rig.frame.stack.over).toBe(40);
    rig.render();
    expect(rig.scroller.scrollTop).toBe(end + 40);
  });
});

describe("a stack first measured after the chat's first frame", () => {
  test("is no room the running turn's rows gave back: nothing is held under them", () => {
    const rig = makeRig({ rows: makeRows(100), running: true });
    rig.render();
    rig.update({ dockSpace: 120 });
    expect(rig.frame.tail?.hold ?? 0).toBe(0);
    expect(under(rig)).toBe(0);
    // And back into the page's flow.
    rig.update({ dockSpace: 0 });
    expect(rig.frame.tail?.hold ?? 0).toBe(0);
  });
});

describe("another chat", () => {
  test("starts with nothing taken: its notice lies over the rows' foot, its tray is room", () => {
    const rig = makeRig({ rows: makeRows(100), dockSpace: 160, dockTray: 32, dockNotice: 40 });
    rig.render();
    rig.engine.pin();
    rig.render();
    expect(rig.frame.stack.over).toBe(0);
    rig.update({ sessionId: "other", rows: makeRows(100, 1000) });
    expect([rig.frame.stack.tray, rig.frame.stack.notice, rig.frame.stack.over]).toEqual([32, 0, 40]);
  });
});
