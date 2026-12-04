// The bottom stack's part of the room under the anchored list's last row (listStackRoom.ts): what of
// the stack lies over the rows' foot, and what room stays under them for a part that left.
import { describe, expect, test } from "bun:test";
import {
  type StackBase,
  type StackParts,
  type StackPass,
  stackBlankGiven,
  stackRoomFor,
  stackTaken,
  stackToggled,
} from "./listStackRoom";

const REST = 56;
const parts = (over: Partial<StackParts> = {}): StackParts => ({ space: 200, tray: 0, notice: 0, copy: 0, ...over });
const pass = (over: Partial<StackPass> = {}): StackPass => ({
  follows: true,
  running: true,
  lineLast: false,
  rowsGrew: 0,
  restExtra: REST,
  ...over,
});
/// The room after one frame with `first`, then one with `next`.
const then = (
  first: StackParts,
  next: StackParts,
  over: Partial<StackPass> = {},
  base?: (b: StackBase) => StackBase,
) => {
  const before = stackRoomFor(undefined, first, pass());
  return stackRoomFor(base ? base(before) : before, next, pass(over));
};

describe("the stack's part of the room", () => {
  test("a stack in the page's flow, or none, holds nothing", () => {
    const none = stackRoomFor(undefined, parts({ space: 0, tray: 40, notice: 20 }), pass());
    expect([none.over, none.blank, none.opened]).toEqual([0, 0, 0]);
  });

  test("a chat's first frame: the tray is room, a notice lies over the rows' foot", () => {
    const first = stackRoomFor(undefined, parts({ tray: 40, notice: 24 }), pass());
    expect([first.tray, first.notice, first.over, first.blank]).toEqual([40, 0, 24, 0]);
  });

  test("a frame that changes nothing keeps its object", () => {
    const first = stackRoomFor(undefined, parts({ tray: 40 }), pass());
    expect(stackRoomFor(first, parts({ tray: 40 }), pass())).toBe(first);
  });

  test("the tray's own shrink while a turn runs keeps its room; the next line comes back into it", () => {
    const left = then(parts({ space: 200, tray: 64 }), parts({ space: 168, tray: 32 }));
    expect([left.tray, left.over, left.blank]).toEqual([64, -32, 32]);
    const back = stackRoomFor(left, parts({ space: 200, tray: 64 }), pass());
    expect([back.tray, back.over, back.blank]).toEqual([64, 0, 0]);
    // A taller one takes its room at once.
    const more = stackRoomFor(back, parts({ space: 232, tray: 96 }), pass());
    expect([more.tray, more.over]).toEqual([96, 0]);
  });

  test("with no turn running, the tray's shrink is given back at once", () => {
    const left = then(parts({ tray: 64 }), parts({ space: 168, tray: 32 }), { running: false });
    expect([left.tray, left.over, left.blank]).toEqual([32, 0, 0]);
  });

  test("rows that grow fill the room a tray line left, as far as they grew", () => {
    const left = then(parts({ tray: 64 }), parts({ space: 168, tray: 32 }));
    const some = stackRoomFor(left, parts({ space: 168, tray: 32 }), pass({ rowsGrew: 10 }));
    expect([some.over, some.blank]).toEqual([-22, 22]);
    const all = stackRoomFor(some, parts({ space: 168, tray: 32 }), pass({ rowsGrew: 40 }));
    expect([all.tray, all.over, all.blank]).toEqual([32, 0, 0]);
  });

  test("what the reader opens in the tray lies over the rows' foot until rows grow", () => {
    const opened = then(parts({ tray: 32 }), parts({ space: 320, tray: 152 }), {}, (base) => stackToggled(base, true));
    expect([opened.tray, opened.over, opened.opened, opened.toggled]).toEqual([32, 120, 120, true]);
    const moved = stackRoomFor(opened, parts({ space: 320, tray: 152 }), pass({ rowsGrew: 4 }));
    expect([moved.tray, moved.over, moved.opened, moved.toggled]).toEqual([152, 0, 0, false]);
  });

  test("the same growth with no toggle is the tray's own: room at once", () => {
    const grew = then(parts({ tray: 32 }), parts({ space: 320, tray: 152 }));
    expect([grew.tray, grew.over]).toEqual([152, 0]);
  });

  test("what the reader folds comes down with the fold: no room is kept under the rows", () => {
    const folded = then(parts({ space: 320, tray: 152 }), parts({ space: 200, tray: 32 }), { running: false }, (base) =>
      stackToggled(base, true),
    );
    expect([folded.tray, folded.over, folded.blank]).toEqual([32, 0, 0]);
  });

  test("over the running turn's live line the opened tray covers half the rest gap at most", () => {
    const opened = then(parts({ tray: 32 }), parts({ space: 320, tray: 152 }), { lineLast: true }, (base) =>
      stackToggled(base, true),
    );
    expect(opened.over).toBe(REST / 2);
  });

  test("a notice that comes lies over the rows' foot; one that goes untaken leaves nothing", () => {
    const came = then(parts(), parts({ space: 224, notice: 24 }));
    expect([came.notice, came.over, came.blank]).toEqual([0, 24, 0]);
    // Rows that grow do not take it: it stays over the foot while it shows.
    expect(stackRoomFor(came, parts({ space: 224, notice: 24 }), pass({ rowsGrew: 30 })).over).toBe(24);
    const went = stackRoomFor(came, parts(), pass());
    expect([went.notice, went.over, went.blank]).toEqual([0, 0, 0]);
  });

  test("a notice the room took keeps its room when it goes, until rows grow", () => {
    const came = then(parts(), parts({ space: 224, notice: 24 }));
    const taken = stackRoomFor(
      stackTaken(came, parts({ space: 224, notice: 24 })),
      parts({ space: 224, notice: 24 }),
      pass(),
    );
    expect([taken.notice, taken.over]).toEqual([24, 0]);
    const went = stackRoomFor(taken, parts(), pass());
    expect([went.notice, went.over, went.blank]).toEqual([24, -24, 24]);
    const moved = stackRoomFor(went, parts(), pass({ rowsGrew: 2 }));
    expect([moved.notice, moved.over, moved.blank]).toEqual([0, 0, 0]);
  });

  test("the saved copy's stack keeps the room the live one lacks", () => {
    const first = stackRoomFor(undefined, parts({ space: 88, copy: 122 }), pass({ running: false }));
    expect(first.over).toBe(-34);
    // Not blank room the still view's timer takes: it waits for the stack's state.
    expect(first.blank).toBe(0);
    const whole = stackRoomFor(first, parts({ space: 122, copy: 122 }), pass({ running: false }));
    expect(whole.over).toBe(0);
    expect(stackRoomFor(whole, parts({ space: 122 }), pass({ running: false })).over).toBe(0);
  });

  test("scrolled up: what the tray grew by is room, what left keeps its room, a notice waits", () => {
    const base = stackRoomFor(undefined, parts({ tray: 64 }), pass());
    const up = { follows: false };
    const shrank = stackRoomFor(base, parts({ space: 168, tray: 32 }), pass(up));
    expect([shrank.tray, shrank.over, shrank.blank]).toEqual([64, -32, 32]);
    const opened = stackRoomFor(stackToggled(base, true), parts({ space: 320, tray: 184 }), pass(up));
    expect([opened.tray, opened.over, opened.opened, opened.toggled]).toEqual([184, 0, 0, false]);
    const notice = stackRoomFor(base, parts({ space: 224, tray: 64, notice: 24 }), pass(up));
    expect([notice.notice, notice.over]).toEqual([0, 24]);
  });
});

describe("the room kept for a sent prompt's row", () => {
  const queued = (ids: string[], space: number) => parts({ space, queued: ids });

  test("a card that leaves for a prompt on its way keeps the room the stack gave up", () => {
    const left = then(queued(["q1"], 122), queued([], 88), { running: false });
    expect([left.sent, left.over, left.blank]).toEqual([34, -34, 34]);
    // The prompt's row fills it.
    const landed = stackRoomFor(left, queued([], 88), pass({ running: false, rowsGrew: 60 }));
    expect([landed.sent, landed.over, landed.blank]).toEqual([0, 0, 0]);
  });

  test("a stack that grows again comes into the room first", () => {
    const left = then(queued(["q1"], 122), queued([], 88), { running: false });
    const grew = stackRoomFor(left, queued([], 110), pass({ running: false }));
    expect(grew.sent).toBe(12);
  });

  test("no room for a withdrawn prompt, a prompt whose row is there, or a card the fold hides", () => {
    const idle = { running: false };
    expect(then(queued(["q1"], 122), queued([], 88), { ...idle, withdrawn: () => true }).sent).toBe(0);
    expect(then(queued(["q1"], 122), queued([], 88), { ...idle, landed: () => true }).sent).toBe(0);
    // Still queued, with no card: the queue's fold closed over it.
    expect(then(queued(["q1"], 122), queued(["q1"], 88), idle).sent).toBe(0);
    // The stack shrank for another reason.
    expect(then(queued([], 122), queued([], 88), idle).sent).toBe(0);
  });

  test("while a turn runs a withdrawn card's room stays too: the reply fills it", () => {
    expect(then(queued(["q1"], 122), queued([], 88), { running: true, withdrawn: () => true }).sent).toBe(34);
  });

  test("scrolled up no room is given, and room held stays", () => {
    expect(then(queued(["q1"], 122), queued([], 88), { follows: false }).sent).toBe(0);
    const left = then(queued(["q1"], 122), queued([], 88), { running: false });
    expect(stackRoomFor(left, queued([], 88), pass({ follows: false })).sent).toBe(34);
  });
});

describe("what takes the room back", () => {
  const first = stackRoomFor(undefined, parts({ tray: 64, notice: 24 }), pass());
  const shrunk = parts({ space: 168, tray: 32, notice: 24 });

  test("Jump to latest: the room takes all of the stack", () => {
    const left = stackRoomFor(first, shrunk, pass());
    expect([left.over, left.blank]).toEqual([-32 + 24, 32]);
    const taken = stackRoomFor(stackTaken(left, shrunk), shrunk, pass());
    expect([taken.tray, taken.notice, taken.over, taken.blank]).toEqual([32, 24, 0, 0]);
    expect(stackTaken(taken, shrunk)).toBe(taken);
  });

  test("the still view's timer: blank room goes, what lies over the rows' foot stays", () => {
    const left = stackRoomFor(first, shrunk, pass());
    const given = stackRoomFor(stackBlankGiven(left, shrunk), shrunk, pass());
    expect([given.tray, given.notice, given.over, given.blank]).toEqual([32, 0, 24, 0]);
    expect(stackBlankGiven(given, shrunk)).toBe(given);
  });
});
