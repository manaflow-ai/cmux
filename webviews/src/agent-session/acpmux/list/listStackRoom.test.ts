// The bottom stack's part of the room under the anchored list's last row (listStackRoom.ts): what of
// the stack lies over the rows' foot, and what room stays under them for a part that left.
import { describe, expect, test } from "bun:test";
import type { LayoutGeometry } from "../conversationGeometry";
import type { AcpmuxRow } from "../model";
import {
  SEND_WINDOW_MS,
  SENT_ROOM_MS,
  type StackBase,
  type StackParts,
  type StackPass,
  WITHDRAWN_ROOM_MS,
  grewInView,
  promptCame,
  stackBlankGiven,
  stackRoomFor,
  stackTaken,
  stackToggled,
  stackTrayGiven,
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

  test("scrolled up the room stays as the last pass left it, whatever the stack does", () => {
    const base = stackRoomFor(undefined, parts({ tray: 64, card: 88 }), pass());
    const up = { follows: false };
    const shrank = stackRoomFor(base, parts({ space: 168, tray: 32, card: 88 }), pass(up));
    expect([shrank.tray, shrank.reach, shrank.over, shrank.blank]).toEqual([32, 200, -32, 0]);
    // What the reader opens in the tray lies over the foot there: it is room once the view follows again.
    const opened = stackRoomFor(stackToggled(base, true), parts({ space: 320, tray: 184, card: 88 }), pass(up));
    expect([opened.tray, opened.reach, opened.over, opened.opened, opened.toggled]).toEqual([184, 200, 120, 0, false]);
    // The composer grows a line and gives it back: no room moves, so no scrollbar does.
    const line = stackRoomFor(base, parts({ space: 222, tray: 64, card: 110 }), pass(up));
    expect([line.reach, line.over]).toEqual([200, 22]);
    expect(stackRoomFor(line, parts({ tray: 64, card: 88 }), pass(up)).reach).toBe(200);
    const notice = stackRoomFor(base, parts({ space: 224, tray: 64, notice: 24, card: 88 }), pass(up));
    expect([notice.notice, notice.reach]).toEqual([0, 200]);
  });

  test("back at the end, room the stack no longer reaches stays until rows grow into it", () => {
    const base = stackRoomFor(undefined, parts({ card: 120 }), pass());
    const shrunk = parts({ space: 168, card: 88 });
    const up = stackRoomFor(base, shrunk, pass({ follows: false }));
    const back = stackRoomFor(up, shrunk, pass());
    expect([back.kept, back.over, back.blank, back.left]).toEqual([32, -32, 0, false]);
    // The still view's timer leaves it: the reader came back to it.
    expect(stackBlankGiven(back, shrunk)).toBe(back);
    const some = stackRoomFor(back, shrunk, pass({ rowsGrew: 10 }));
    expect([some.kept, some.over]).toEqual([22, -22]);
    // A stack that reaches further again comes into it: the content's end stays.
    const grew = stackRoomFor(some, parts({ space: 180, card: 100 }), pass());
    expect([grew.kept, grew.over]).toEqual([10, -10]);
    const all = stackRoomFor(grew, parts({ space: 180, card: 100 }), pass({ rowsGrew: 40 }));
    expect([all.kept, all.over]).toEqual([0, 0]);
    // Jump to latest takes it at once.
    expect(stackRoomFor(stackTaken(back, shrunk), shrunk, pass()).over).toBe(0);
  });

  test("back at the end over a stack that grew meanwhile, the room is the stack's again", () => {
    const base = stackRoomFor(undefined, parts(), pass());
    const up = stackRoomFor(base, parts({ space: 260 }), pass({ follows: false }));
    expect(up.over).toBe(60);
    const back = stackRoomFor(up, parts({ space: 260 }), pass());
    expect([back.kept, back.over, back.reach]).toEqual([0, 0, 260]);
  });

  test("a view that stops following over a tray the reader opened takes it when told to", () => {
    const opened = then(parts({ tray: 32 }), parts({ space: 320, tray: 152 }), {}, (base) => stackToggled(base, true));
    expect(opened.over).toBe(120);
    const given = stackRoomFor(
      stackTrayGiven(opened, parts({ space: 320, tray: 152 })),
      parts({ space: 320, tray: 152 }),
      pass({ follows: false }),
    );
    expect([given.tray, given.over, given.reach]).toEqual([152, 0, 320]);
  });
});

describe("the room kept for a sent prompt's row", () => {
  const queued = (ids: string[], space: number) => parts({ space, queued: ids });

  test("a card that leaves for a prompt on its way keeps the room the stack gave up", () => {
    const left = then(queued(["q1"], 122), queued([], 88), { running: false });
    // Not blank room the still view's timer takes: it has a wait of its own.
    expect([left.sent, left.over, left.blank, left.until]).toEqual([34, -34, 0, SENT_ROOM_MS]);
    expect(stackBlankGiven(left, queued([], 88))).toBe(left);
    // The prompt's row fills it.
    const landed = stackRoomFor(left, queued([], 88), pass({ running: false, rowsGrew: 60 }));
    expect([landed.sent, landed.over, landed.until]).toEqual([0, 0, undefined]);
  });

  test("the wait for the prompt's row is one wait: passes do not renew it, and its end gives the room back", () => {
    const left = then(queued(["q1"], 122), queued([], 88), { running: false });
    const later = stackRoomFor(left, queued([], 88), pass({ running: false, now: SENT_ROOM_MS - 1 }));
    expect([later.sent, later.until]).toEqual([34, SENT_ROOM_MS]);
    const over = stackRoomFor(later, queued([], 88), pass({ running: false, now: SENT_ROOM_MS }));
    expect([over.sent, over.over, over.until]).toEqual([0, 0, undefined]);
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

  test("while a turn runs a withdrawn card's room stays too: a short wait its rows renew, and the turn's end ends", () => {
    const gone = { running: true, withdrawn: () => true };
    const left = then(queued(["q1"], 122), queued([], 88), gone);
    expect([left.sent, left.sentFor, left.until]).toEqual([34, false, WITHDRAWN_ROOM_MS]);
    // A pass that changes no row leaves the wait as it is.
    expect(stackRoomFor(left, queued([], 88), pass({ ...gone, now: 100 })).until).toBe(WITHDRAWN_ROOM_MS);
    // The turn's rows change (a row that swaps for a shorter one): the wait starts anew.
    const next = stackRoomFor(left, queued([], 88), pass({ ...gone, now: 200, rowsGrew: -4 }));
    expect([next.sent, next.until]).toEqual([34, 200 + WITHDRAWN_ROOM_MS]);
    // No pass until the wait ends: the room goes.
    expect(stackRoomFor(next, queued([], 88), pass({ ...gone, now: 200 + WITHDRAWN_ROOM_MS })).sent).toBe(0);
    // The turn ends: nothing is left to fill it.
    expect(stackRoomFor(next, queued([], 88), pass({ ...gone, running: false, now: 210 })).sent).toBe(0);
  });

  // acpmux's queue update can come before its `queue_removed` record (agent-pane-stream-jitter,
  // "queue first"): the card left as one on its way, then the record says no row comes.
  test("a card whose prompt is withdrawn after it left: with no turn running the room goes in that pass", () => {
    const left = then(queued(["q1"], 122), queued([], 88), { running: false });
    expect([left.sent, left.sentIds, left.sentFor]).toEqual([34, ["q1"], true]);
    const heard = stackRoomFor(left, queued([], 88), pass({ running: false, now: 40, withdrawn: () => true }));
    expect([heard.sent, heard.over, heard.until]).toEqual([0, 0, undefined]);
    // Another prompt's record changes nothing.
    const other = stackRoomFor(left, queued([], 88), pass({ running: false, now: 40, withdrawn: (id) => id === "q2" }));
    expect([other.sent, other.until]).toEqual([34, SENT_ROOM_MS]);
  });

  test("a card whose prompt is withdrawn after it left, under a running turn: the short wait from that pass", () => {
    const left = then(queued(["q1"], 122), queued([], 88), {});
    expect([left.sent, left.sentFor, left.until]).toEqual([34, true, SENT_ROOM_MS]);
    const heard = stackRoomFor(left, queued([], 88), pass({ now: 40, withdrawn: () => true }));
    expect([heard.sent, heard.sentFor, heard.until]).toEqual([34, false, 40 + WITHDRAWN_ROOM_MS]);
    expect(stackRoomFor(heard, queued([], 88), pass({ now: 40 + WITHDRAWN_ROOM_MS, withdrawn: () => true })).sent).toBe(
      0,
    );
  });

  test("a second card that leaves joins the first one's room and its wait", () => {
    const one = then(queued(["q1", "q2"], 156), queued(["q2"], 122), { running: false });
    const two = stackRoomFor(one, queued([], 88), pass({ running: false, now: 300 }));
    expect([two.sent, two.sentIds, two.until]).toEqual([68, ["q1", "q2"], SENT_ROOM_MS]);
    // The first one withdrawn: the second is still on its way.
    const heard = stackRoomFor(two, queued([], 88), pass({ running: false, now: 320, withdrawn: (id) => id === "q1" }));
    expect([heard.sent, heard.sentFor]).toEqual([68, true]);
  });

  test("scrolled up no room is given, and room held stays", () => {
    expect(then(queued(["q1"], 122), queued([], 88), { follows: false }).sent).toBe(0);
    const left = then(queued(["q1"], 122), queued([], 88), { running: false });
    expect(stackRoomFor(left, queued([], 88), pass({ follows: false })).sent).toBe(34);
  });
});

describe("the room kept for a send's cleared composer card", () => {
  const tall = parts({ space: 201, card: 201 });
  const cleared = parts({ space: 88, card: 88 });
  /// A chat at rest over a six-line draft, then the pass that hears of the send, at `at` ms.
  const sent = (at = 100) =>
    stackRoomFor(
      stackRoomFor(undefined, tall, pass({ running: false })),
      tall,
      pass({ running: false, sends: 1, now: at }),
    );
  const idle = (over: Partial<StackPass> = {}) => pass({ running: false, sends: 1, now: 150, ...over });

  test("within the send's window the lines the card gives back stay under the rows, then drain via quiet-view blank once idle", () => {
    const base = sent();
    expect([base.sendUntil, base.cleared, base.over]).toEqual([100 + SEND_WINDOW_MS, 0, 0]);
    const held = stackRoomFor(base, cleared, idle());
    // During the send window, blank is 0 and until schedules a wake at sendUntil; an early tray blank
    // timer leaves cleared untouched while inside the send window or while running.
    expect([held.cleared, held.over, held.blank, held.until]).toEqual([113, -113, 0, 100 + SEND_WINDOW_MS]);
    expect(stackBlankGiven(held, cleared, { now: 150, running: false })).toBe(held);
    expect(stackBlankGiven(held, cleared, { now: 60_000, running: true })).toBe(held);
    // Once idle past sendUntil, leftover cleared room surfaces in blank so the quiet-view timer drains it.
    const expired = stackRoomFor(held, cleared, idle({ now: 100 + SEND_WINDOW_MS }));
    expect([expired.cleared, expired.blank, expired.until]).toEqual([113, 113, undefined]);
    const drained = stackRoomFor(
      stackBlankGiven(expired, cleared, { now: 100 + SEND_WINDOW_MS, running: false }),
      cleared,
      idle({ now: 100 + SEND_WINDOW_MS }),
    );
    expect([drained.cleared, drained.over, drained.blank]).toEqual([0, 0, 0]);
  });

  test("short reply or stopped turn drains leftover cleared room via quiet-view blank after sendUntil without dropping on promptCame", () => {
    const held = stackRoomFor(sent(), cleared, idle());
    // Prompt lands shorter than collapsed composer (60 < 113) and turn starts running: no drop on promptCame, no quiet drain while running.
    const came = stackRoomFor(held, cleared, idle({ running: true, rowsGrew: 60, promptCame: true, now: 200 }));
    expect([came.cleared, came.over, came.blank, came.until]).toEqual([53, -53, 0, undefined]);
    // Short reply grows 25px while running, leaving 28px; still no blank drain while running.
    const replied = stackRoomFor(came, cleared, idle({ running: true, rowsGrew: 25, now: 1500 }));
    expect([replied.cleared, replied.over, replied.blank, replied.until]).toEqual([28, -28, 0, undefined]);
    // Turn stops/finishes (running: false) past sendUntil: leftover 28px becomes quiet-view blank and drains cleanly.
    const stopped = stackRoomFor(replied, cleared, idle({ running: false, rowsGrew: 0, now: 1600 }));
    expect([stopped.cleared, stopped.over, stopped.blank, stopped.until]).toEqual([28, -28, 28, undefined]);
    const given = stackRoomFor(
      stackBlankGiven(stopped, cleared, { now: 1600 + 2500, running: false }),
      cleared,
      idle({ running: false, now: 1600 + 2500 }),
    );
    expect([given.cleared, given.over, given.blank]).toEqual([0, 0, 0]);
  });

  test("rows that grow fill it smoothly even when the landed prompt bubble is shorter than the collapsed composer", () => {
    const held = stackRoomFor(sent(), cleared, idle());
    const some = stackRoomFor(held, cleared, idle({ rowsGrew: 20 }));
    expect([some.cleared, some.over]).toEqual([93, -93]);
    // A one-line prompt's row shorter than the collapsed composer absorbs only its own growth so
    // the transcript never drops down after send; subsequent reply/row growth absorbs the rest.
    const came = stackRoomFor(held, cleared, idle({ rowsGrew: 60, promptCame: true }));
    expect([came.cleared, came.over]).toEqual([53, -53]);
    const settled = stackRoomFor(came, cleared, idle({ rowsGrew: 53 }));
    expect([settled.cleared, settled.over]).toEqual([0, 0]);
  });

  test("the card cleared in the pass that brings the prompt's row: the row comes into the room", () => {
    const one = stackRoomFor(sent(), cleared, idle({ rowsGrew: 150, promptCame: true }));
    expect([one.cleared, one.over]).toEqual([0, 0]);
    const short = stackRoomFor(sent(), cleared, idle({ rowsGrew: 60, promptCame: true }));
    expect(short.cleared).toBe(53);
  });

  test("a card that shrinks outside a send's window, or another chat's first frame, keeps nothing", () => {
    expect(stackRoomFor(sent(), cleared, idle({ now: 100 + SEND_WINDOW_MS })).cleared).toBe(0);
    const never = stackRoomFor(undefined, tall, pass({ running: false, sends: 4 }));
    expect([
      never.sendUntil,
      stackRoomFor(never, cleared, pass({ running: false, sends: 4, now: 10 })).cleared,
    ]).toEqual([0, 0]);
  });

  test("a send that goes to the queue: the card's lines stay, less the queue card that came", () => {
    const queuedNow = parts({ space: 122, card: 88, queued: ["q1"] });
    const held = stackRoomFor(sent(), queuedNow, idle({ running: true }));
    expect([held.cleared, held.sent, held.over]).toEqual([79, 0, -79]);
  });

  test("a composer that grows again comes into the room first, and each px is filled once", () => {
    const held = stackRoomFor(sent(), cleared, idle());
    const typed = stackRoomFor(held, parts({ space: 110, card: 110 }), idle());
    expect([typed.cleared, typed.over]).toEqual([91, -91]);
    // With a sent prompt's room under the same rows, growth fills the cleared card's first.
    const kept = { ...held, sent: 34, sentIds: ["q1"], sentFor: true, sentUntil: 5000 };
    const both = stackRoomFor(kept, cleared, idle({ rowsGrew: 120 }));
    expect([both.cleared, both.sent]).toEqual([0, 27]);
  });

  test("scrolled up nothing is kept apart: the room stays whole there", () => {
    const up = stackRoomFor(sent(), cleared, idle({ follows: false }));
    expect([up.cleared, up.reach, up.over]).toEqual([0, 201, -113]);
  });

  test("Jump to latest takes it", () => {
    const held = stackRoomFor(sent(), cleared, idle());
    expect(stackRoomFor(stackTaken(held, cleared), cleared, idle()).over).toBe(0);
  });
});

describe("a prompt's row that came at the rows' end", () => {
  const rows = (...kinds: string[]) => kinds.map((kind, index) => ({ kind, id: `${kind}-${index}` }));

  test("is a row of the reader's where the last pass had another row or none", () => {
    const before = rows("user", "assistant", "user", "assistant");
    expect(promptCame(before, [...before, { kind: "user", id: "new" }])).toBe(true);
    // Before the live line, which the last pass drew last.
    const live = [...before, { kind: "thinking", id: "live" }];
    expect(promptCame(live, [...before, { kind: "user", id: "new" }, { kind: "thinking", id: "live" }])).toBe(true);
  });

  test("is not the reply's rows, nor the same rows again", () => {
    const before = rows("user", "assistant", "user");
    expect(promptCame(before, before)).toBe(false);
    expect(promptCame(before, [...before, { kind: "assistant", id: "reply" }])).toBe(false);
  });
});

describe("the growth of the rows the reader sees", () => {
  /// Rows of the given heights, one under the other.
  const placed = (heights: Record<string, number>) => {
    const ids = Object.keys(heights);
    const tops: number[] = [];
    let end = 0;
    for (const id of ids) {
      tops.push(end);
      end += heights[id]!;
    }
    const geometry = {
      count: ids.length,
      topAt: (index: number) => tops[index]!,
      heightAt: (index: number) => heights[ids[index]!]!,
      upperBoundTop: (top: number) => tops.filter((each) => each <= top).length,
    } as unknown as LayoutGeometry;
    return { rows: ids.map((id) => ({ id })) as unknown as AcpmuxRow[], geometry, end };
  };
  const before = { ...placed({ a: 100, b: 100, c: 100, d: 100 }), viewTop: 250 };

  test("a row in view or under it that grows is growth", () => {
    expect(grewInView(before, placed({ a: 100, b: 100, c: 100, d: 130 }))).toBe(30);
    expect(grewInView(before, placed({ a: 100, b: 100, c: 100, d: 100, e: 40 }))).toBe(40);
    expect(grewInView(before, placed({ a: 100, b: 100, c: 80, d: 100 }))).toBe(-20);
  });

  test("a page of older rows over the view, or a row measured there, is none", () => {
    expect(grewInView(before, placed({ x: 500, y: 500, a: 100, b: 100, c: 100, d: 100 }))).toBe(0);
    expect(grewInView(before, placed({ a: 160, b: 100, c: 100, d: 100 }))).toBe(0);
  });

  test("the first row in view left: the next one that stayed is read from", () => {
    expect(grewInView(before, placed({ a: 100, b: 100, d: 100, e: 50 }))).toBe(50);
  });

  test("no row of the view is left: the change of the whole height", () => {
    expect(grewInView(before, placed({ x: 100, y: 100 }))).toBe(-200);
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
