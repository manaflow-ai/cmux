// The engine's side of the bottom stack's room (listStackRoom.ts): what takes the room back, and when.
// Where the rows rest for each part of the stack is in stackRoom.test.tsx, on both lists.
import { describe, expect, test } from "bun:test";
import { SEND_WINDOW_MS, SENT_ROOM_MS, WITHDRAWN_ROOM_MS } from "./listStackRoom";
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
    // The mounted rows grow to the history over the view (five viewports), a few rows a frame, and
    // the frame guard reads on for 250 ms after the last of them.
    for (let frame = 0; frame < 48; frame += 1) rig.advance(16);
    expect(rig.pendingFrames).toBe(0);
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

describe("rows that land or are measured over the view", () => {
  test("are no growth: the room held for a tray line stays", () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows, dockSpace: 120, dockTray: 64, running: true });
    rig.render();
    for (let frame = 0; frame < 8; frame += 1) rig.advance(16);
    rig.update({ dockSpace: 88, dockTray: 32 });
    const row = rig.screenY("row-99")!;
    // A page of older rows lands over the view.
    rig.update({ rows: [...makeRows(40, 1000), ...rows] });
    expect(rig.frame.stack.blank).toBe(32);
    expect(rig.screenY("row-99")).toBe(row);
    // A row in view that grows is growth: it comes into the room.
    rig.resize("row-99", 60);
    rig.render();
    expect(rig.frame.stack.blank).toBe(22);
  });
});

describe("the composer's card that a send clears", () => {
  /// A chat that follows, at rest over a six-line draft.
  const drafted = () => {
    const rows = makeRows(100);
    const rig = makeRig({ rows, dockSpace: 201, dockCard: 201, sends: 0 });
    rig.render();
    for (let frame = 0; frame < 8; frame += 1) rig.advance(16);
    return { rig, rows, row: rig.screenY("row-99")! };
  };
  const cleared = { dockSpace: 88, dockCard: 88 };

  test("gives its lines back to the room under the rows during the send window, then drains once idle past quiet wait", () => {
    const { rig, row } = drafted();
    rig.update({ sends: 1 });
    rig.update(cleared);
    expect(rig.screenY("row-99")).toBe(row);
    expect(rig.frame.stack.cleared).toBe(113);
    // Inside the send window no row drops.
    rig.advance(SEND_WINDOW_MS - 50);
    expect(rig.screenY("row-99")).toBe(row);
    // Once idle past sendUntil + TAIL_ROOM_QUIET_MS with no prompt/reply, leftover cleared room drains smoothly.
    rig.advance(50);
    rig.advance(TAIL_ROOM_QUIET_MS);
    rig.render();
    expect(rig.frame.stack.cleared).toBe(0);
  });

  test("the prompt's row then moves the rows once, up by its height less the lines", () => {
    const { rig, rows, row } = drafted();
    rig.update({ sends: 1 });
    rig.update(cleared);
    rig.setHeight("row-100", 150);
    rig.update({ rows: [...rows, ...makeRows(1, 100)] });
    // The row is 150 px under an 8 px gap; adopt() measures it and drains the cleared room.
    expect(rig.screenY("row-99")).toBe(row - (158 - 113));
    expect(under(rig)).toBe(0);
    rig.render();
    expect(rig.frame.stack.cleared).toBe(0);
  });

  test("the prompt's row first, the cleared card after: nothing moves a second time", () => {
    const { rig, rows } = drafted();
    rig.setHeight("row-100", 150);
    rig.update({ sends: 1, rows: [...rows, ...makeRows(1, 100)] });
    const row = rig.screenY("row-100")!;
    rig.update(cleared);
    expect(rig.screenY("row-100")).toBe(row);
    // The reply fills the room as it grows: the rows over it stay.
    rig.resize("row-100", 180);
    rig.render();
    expect([rig.screenY("row-100"), rig.frame.stack.cleared]).toEqual([row, 83]);
  });

  test("a card that shrinks with no send, or after the send's window, brings the rows down at once", () => {
    const plain = drafted();
    plain.rig.update(cleared);
    expect(plain.rig.screenY("row-99")).toBe(plain.row + 113);
    const late = drafted();
    late.rig.update({ sends: 1 });
    late.rig.advance(SEND_WINDOW_MS);
    late.rig.update(cleared);
    expect(late.rig.screenY("row-99")).toBe(late.row + 113);
  });
});

describe("the room kept for a sent prompt's row", () => {
  const queued = (more: Partial<Parameters<typeof makeRig>[0]> = {}) => {
    const rig = makeRig({ rows: makeRows(100), dockSpace: 122, queued: ["q1"], ...more });
    rig.render();
    for (let frame = 0; frame < 8; frame += 1) rig.advance(16);
    const dropped: number[] = [];
    rig.engine.watchRoom((by) => dropped.push(by));
    return { rig, dropped, row: rig.screenY("row-99")! };
  };

  test("waits for the row once, past the still view's wait, then the rows come down", () => {
    const { rig, dropped, row } = queued();
    rig.update({ dockSpace: 88, queued: [] });
    expect([rig.screenY("row-99"), rig.frame.stack.sent]).toEqual([row, 34]);
    rig.advance(TAIL_ROOM_QUIET_MS);
    rig.advance(SENT_ROOM_MS - TAIL_ROOM_QUIET_MS - 1);
    expect(rig.screenY("row-99")).toBe(row);
    rig.advance(1);
    expect(rig.screenY("row-99")).toBe(row + 34);
    expect(dropped).toEqual([34]);
  });

  test("the prompt's row comes into it, and no wait is left", () => {
    const { rig, dropped, row } = queued();
    const rows = makeRows(100);
    rig.update({ dockSpace: 88, queued: [] });
    rig.update({ rows: [...rows, ...makeRows(1, 100)] });
    // The row is 50 px under an 8 px gap: 34 px of it lie in the room.
    expect(rig.screenY("row-99")).toBe(row - 24);
    rig.advance(SENT_ROOM_MS);
    expect(rig.screenY("row-99")).toBe(row - 24);
    expect(dropped).toEqual([]);
  });

  test("a withdrawn prompt's room under a running turn goes a moment after the turn's last pass", () => {
    const { rig, dropped, row } = queued({ running: true });
    rig.update({ dockSpace: 88, queued: [], queueWithdrawn: ["q1"] });
    expect(rig.screenY("row-99")).toBe(row);
    // A render that changes no row leaves the wait as it is.
    rig.advance(100);
    rig.render();
    rig.advance(WITHDRAWN_ROOM_MS - 101);
    expect(rig.screenY("row-99")).toBe(row);
    rig.advance(1);
    expect(rig.screenY("row-99")).toBe(row + 34);
    expect(dropped).toEqual([34]);
  });
});

describe("scrolled up", () => {
  const up = (by: number) => {
    const rig = makeRig({ rows: makeRows(100), dockSpace: 120, dockCard: 88 });
    rig.render();
    for (let frame = 0; frame < 8; frame += 1) rig.advance(16);
    rig.scroll(-by);
    return { rig, top: rig.scroller.scrollTop, height: rig.scroller.scrollHeight, row: rig.screenY("row-99") };
  };
  const place = (rig: ReturnType<typeof makeRig>) => [rig.scroller.scrollTop, rig.scroller.scrollHeight];

  test("a composer that grows or shrinks a line moves no row and no scrollbar", () => {
    const { rig, top, height } = up(300);
    rig.update({ dockSpace: 142, dockCard: 110 });
    expect(place(rig)).toEqual([top, height]);
    rig.update({ dockSpace: 164, dockCard: 132 });
    expect(place(rig)).toEqual([top, height]);
    rig.update({ dockSpace: 120, dockCard: 88 });
    expect(place(rig)).toEqual([top, height]);
  });

  test("near the end, a composer that shrinks does not bring the view down", () => {
    const { rig, top, height, row } = up(10);
    expect(rig.engine.following).toBe(false);
    rig.update({ dockSpace: 60, dockCard: 28 });
    expect(place(rig)).toEqual([top, height]);
    expect(rig.screenY("row-99")).toBe(row);
  });

  test("back at the end, the room the stack gave up stays until rows grow into it or Jump to latest", () => {
    const { rig, height } = up(300);
    rig.update({ dockSpace: 98, dockCard: 66 });
    rig.scroll(300);
    expect(rig.engine.following).toBe(true);
    const row = rig.screenY("row-99")!;
    expect([rig.scroller.scrollHeight, rig.frame.stack.kept]).toEqual([height, 22]);
    rig.advance(TAIL_ROOM_QUIET_MS * 2);
    expect(rig.screenY("row-99")).toBe(row);
    rig.resize("row-99", 60);
    rig.render();
    expect([rig.screenY("row-99"), rig.frame.stack.kept]).toEqual([row, 12]);
    rig.engine.pin();
    rig.render();
    expect([rig.screenY("row-99"), rig.frame.stack.kept]).toEqual([row + 12, 0]);
  });

  test("back at the end over a composer that grew meanwhile, the last row rests over it", () => {
    const { rig, height } = up(300);
    rig.update({ dockSpace: 164, dockCard: 132 });
    rig.scroll(300);
    expect(rig.engine.following).toBe(true);
    expect(rig.scroller.scrollHeight).toBe(height + 44);
    expect(under(rig)).toBe(0);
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
