import { describe, expect, test } from "bun:test";
import { type LayoutGeometry } from "../conversationGeometry";
import type { AcpmuxRow } from "../model";
import { makeRig, makeRows } from "./listTestRig";
import { TAIL_ROOM_QUIET_MS, tailRoomFor } from "./listTailRoom";

// The rig's page (listEngine.test.ts): a view 400 px high, rows 50 px with 8 px between them, 16 px
// over the first row and 7 px under the last one. 100 rows end the content at 5815: the end is at 5415.
const END = 5415;

const reply = (index: number): AcpmuxRow =>
  ({ id: `row-${index}`, kind: "assistant", version: 1, text: "text" }) as AcpmuxRow;
/// 100 rows whose newest prompt is row `prompt`: the rows after it are its turn's reply.
const turn = (prompt: number, count = 100) => [
  ...makeRows(prompt + 1),
  ...Array.from({ length: count - prompt - 1 }, (_, at) => reply(prompt + 1 + at)),
];

/// A followed chat with a turn running, at rest (the rows around the view are mounted and read): its
/// prompt, row 96, is in view.
const running = (prompt = 96) => {
  const rows = turn(prompt);
  const rig = makeRig({ rows, running: true });
  rig.render();
  for (let frame = 0; frame < 20; frame += 1) rig.advance(16);
  return { rig, rows };
};
/// Where each of `ids` is drawn in the view.
const places = (rig: ReturnType<typeof makeRig>, ids: string[]) => ids.map((id) => rig.screenY(id));
const IN_VIEW = ["row-94", "row-95", "row-96", "row-97", "row-98", "row-99"];

describe("the room a running turn's rows give back", () => {
  test("a row at the end that draws shorter moves no row: what it gave stays as room under the last row", () => {
    const { rig } = running();
    const before = places(rig, IN_VIEW);
    rig.resize("row-99", 20);
    expect(rig.scroller.scrollTop).toBe(END);
    expect(places(rig, IN_VIEW)).toEqual(before);
    // The last row ends 30 px further over the foot than its own gap.
    expect(rig.screenY("row-99")).toBe(400 - 7 - 30 - 20);
    // The next render draws the same: the room is part of its frame.
    rig.render();
    expect(rig.frame.tail).toEqual({ prompt: "row-96", hold: 30 });
    expect(places(rig, IN_VIEW)).toEqual(before);
  });

  test("a row over a shorter one stays, and the rows under it come up into the room", () => {
    const { rig } = running();
    const before = places(rig, IN_VIEW);
    rig.resize("row-97", 10);
    expect(places(rig, ["row-94", "row-95", "row-96", "row-97"])).toEqual(before.slice(0, 4));
    expect(rig.screenY("row-98")).toBe(before[4]! - 40);
    expect(rig.screenY("row-99")).toBe(before[5]! - 40);
  });

  test("rows that grow fill the room before anything moves, then the view follows them", () => {
    const { rig } = running();
    rig.resize("row-99", 20);
    const before = places(rig, IN_VIEW);
    rig.resize("row-99", 40);
    expect(places(rig, IN_VIEW)).toEqual(before);
    expect(rig.scroller.scrollTop).toBe(END);
    // 20 px more than the room holds: the view follows by the rest.
    rig.resize("row-99", 70);
    expect(rig.scroller.scrollTop).toBe(END + 20);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 70);
  });

  test("a row that arrives fills the room too, and a row that leaves gives its height", () => {
    const { rig, rows } = running();
    const before = places(rig, IN_VIEW);
    // A line that came at the end leaves again: 58 px with its gap.
    rig.update({ rows: [...rows, reply(100)] });
    expect(rig.scroller.scrollTop).toBe(END + 58);
    const followed = places(rig, IN_VIEW);
    rig.update({ rows });
    expect(places(rig, IN_VIEW)).toEqual(followed);
    expect(rig.scroller.scrollTop).toBe(END + 58);
    // The next one comes into the room it left: nothing moves.
    rig.update({ rows: [...rows, reply(101)] });
    expect(places(rig, IN_VIEW)).toEqual(followed);
    expect(followed).not.toEqual(before);
  });

  test("the room goes once the view is still, and the watchers hear how far the rows came down", () => {
    const { rig } = running();
    const dropped: number[] = [];
    rig.engine.watchRoom((by) => dropped.push(by));
    rig.resize("row-99", 20);
    const before = rig.screenY("row-96")!;
    rig.advance(TAIL_ROOM_QUIET_MS - 1);
    expect(rig.screenY("row-96")).toBe(before);
    expect(dropped).toEqual([]);
    rig.advance(1);
    expect(rig.scroller.scrollTop).toBe(END - 30);
    expect(rig.screenY("row-96")).toBe(before + 30);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 20);
    expect(dropped).toEqual([30]);
    rig.render();
    expect(rig.frame.tail?.hold).toBe(0);
  });

  test("each change of the rows starts the wait anew, and a render that changes nothing does not", () => {
    const { rig } = running();
    rig.resize("row-99", 20);
    rig.advance(TAIL_ROOM_QUIET_MS - 100);
    rig.resize("row-98", 45);
    rig.advance(TAIL_ROOM_QUIET_MS - 100);
    // The engine's own render (React's props brought level) ran meanwhile: the room is still held.
    expect(rig.scroller.scrollTop).toBe(END);
    rig.render();
    rig.advance(100);
    expect(rig.scroller.scrollTop).toBe(END - 35);
  });

  // Leo, 2026-12-12: "this thing sometimes has a gap for no reason and then it goes back down". A
  // failed turn's error card that went (its turn auto-retried, its × closed it) or a recap that left
  // was held as room under the last row, then came down a second time once the view was still.
  test("a box that goes gives no room to hold: its place closes in one move", () => {
    const failed = { id: "row-98", kind: "turnSummary", status: "failed", version: 1 } as AcpmuxRow;
    const rows = turn(96).map((row) => (row.id === "row-98" ? failed : row));
    const rig = makeRig({ rows, running: true });
    rig.render();
    for (let frame = 0; frame < 20; frame += 1) rig.advance(16);
    const before = rig.screenY("row-96")!;
    rig.resize("row-98", 20);
    // At once, with no room under the last row: the rows over the card came down 30 px.
    expect(rig.scroller.scrollTop).toBe(END - 30);
    expect(rig.screenY("row-96")).toBe(before + 30);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 50);
    rig.render();
    expect(rig.frame.tail?.hold ?? 0).toBe(0);
    // Nothing more moves once the view is still.
    rig.advance(TAIL_ROOM_QUIET_MS + 1);
    expect(rig.screenY("row-96")).toBe(before + 30);
  });

  test("a recap that leaves gives no room to hold, and a reply that shrinks with it still does", () => {
    const recap = { id: "row-97", kind: "recap", version: 1 } as AcpmuxRow;
    const rows = turn(96).map((row) => (row.id === "row-97" ? recap : row));
    const rig = makeRig({ rows, running: true });
    rig.render();
    for (let frame = 0; frame < 20; frame += 1) rig.advance(16);
    rig.update({ rows: rows.filter((row) => row.id !== "row-97") });
    // The recap's 50 px and its 8 px gap went at once: nothing is held for them.
    expect(rig.scroller.scrollTop).toBe(END - 58);
    rig.render();
    expect(rig.frame.tail?.hold ?? 0).toBe(0);
    // A reply drawing shorter is still held as room, as before.
    rig.resize("row-99", 20);
    expect(rig.scroller.scrollTop).toBe(END - 58);
    rig.render();
    expect(rig.frame.tail?.hold).toBe(30);
  });

  test("a box that goes while a reply grows: the reply fills the room held first, the box closes at once", () => {
    const failed = { id: "row-97", kind: "turnSummary", status: "failed", version: 1 } as AcpmuxRow;
    const rows = turn(96).map((row) => (row.id === "row-97" ? failed : row));
    const rig = makeRig({ rows, running: true });
    rig.render();
    for (let frame = 0; frame < 20; frame += 1) rig.advance(16);
    // A reply draws 30 px shorter: held as room.
    rig.resize("row-99", 20);
    rig.render();
    expect(rig.frame.tail?.hold).toBe(30);
    // The card goes (50 to 10) as the reply grows back 20 px: the reply takes 20 of the room held.
    rig.resize("row-97", 10);
    rig.resize("row-99", 40);
    rig.render();
    expect(rig.frame.tail?.hold).toBe(10);
  });

  test("with no turn running a shorter row brings the rows down, as a view at its end does", () => {
    const rows = turn(96);
    const rig = makeRig({ rows });
    rig.render();
    const before = rig.screenY("row-96")!;
    rig.resize("row-99", 20);
    expect(rig.scroller.scrollTop).toBe(END - 30);
    expect(rig.screenY("row-96")).toBe(before + 30);
  });

  test("the turn's end keeps the room held, and gives none for what gets shorter after it", () => {
    const { rig } = running();
    rig.resize("row-99", 20);
    const before = places(rig, IN_VIEW);
    rig.update({ running: false });
    expect(places(rig, IN_VIEW)).toEqual(before);
    rig.resize("row-98", 30);
    expect(rig.scroller.scrollTop).toBe(END - 20);
    rig.render();
    expect(rig.frame.tail?.hold).toBe(30);
  });

  test("a row measured shorter over the view holds nothing: no row in view moves for it", () => {
    // The prompt lies far over the view, and so does row 88, a mounted row of its turn.
    const { rig } = running(60);
    expect(rig.mountedIds()).toContain("row-88");
    expect(rig.screenY("row-88")!).toBeLessThan(-50);
    const before = places(rig, IN_VIEW);
    rig.resize("row-88", 20);
    expect(places(rig, IN_VIEW)).toEqual(before);
    expect(rig.scroller.scrollTop).toBe(END - 30);
    rig.render();
    expect(rig.frame.tail?.hold).toBe(0);
    // A row in view of the same turn still gives its room.
    rig.resize("row-98", 20);
    expect(places(rig, ["row-94", "row-95", "row-96", "row-97", "row-98"])).toEqual(before.slice(0, 5));
    expect(rig.scroller.scrollTop).toBe(END - 30);
  });

  test("a row over the prompt holds nothing", () => {
    const { rig } = running();
    rig.resize("row-95", 20);
    expect(rig.scroller.scrollTop).toBe(END - 30);
    rig.render();
    expect(rig.frame.tail?.hold).toBe(0);
  });

  test("Jump to latest takes the room at once", () => {
    const { rig } = running();
    rig.resize("row-99", 20);
    rig.engine.pin();
    rig.render();
    expect(rig.scroller.scrollTop).toBe(END - 30);
    expect(rig.screenY("row-99")).toBe(400 - 7 - 20);
  });

  test("the next prompt starts with no room held", () => {
    const { rig, rows } = running();
    rig.resize("row-99", 20);
    rig.update({ rows: [...rows, ...makeRows(1, 100)] });
    // The content is 30 px shorter and one row of 58 px longer.
    expect(rig.scroller.scrollTop).toBe(END - 30 + 58);
    expect(rig.frame.tail).toEqual({ prompt: "row-100", hold: 0 });
  });

  test("a reader who scrolled up keeps the room: the content does not get shorter under their view", () => {
    // The reader's hand on the view is timed on the page's clock (conversation/userScroll.ts): the test moves it on.
    const clock = performance.now.bind(performance);
    let skew = 0;
    performance.now = () => clock() + skew;
    try {
      const { rig } = running();
      rig.resize("row-99", 20);
      rig.scroll(-10);
      expect(rig.engine.following).toBe(false);
      const before = places(rig, IN_VIEW);
      rig.advance(TAIL_ROOM_QUIET_MS + 50);
      expect(places(rig, IN_VIEW)).toEqual(before);
      expect(rig.scroller.scrollTop).toBe(END - 10);
      // Back at the end, the room waits while the reader's hand is on the view, and goes once it is still.
      rig.scroll(10);
      expect(rig.engine.following).toBe(true);
      rig.advance(TAIL_ROOM_QUIET_MS);
      expect(rig.scroller.scrollTop).toBe(END);
      skew += 10_000;
      rig.advance(TAIL_ROOM_QUIET_MS);
      expect(rig.scroller.scrollTop).toBe(END - 30);
    } finally {
      performance.now = clock;
    }
  });

  test("a short chat seated at the view's foot keeps its seat", () => {
    const rows = turn(1, 3);
    const rig = makeRig({ rows, running: true, loadsOlder: true });
    rig.render();
    expect(rig.screenY("row-2")).toBe(400 - 7 - 50);
    const before = places(rig, ["row-0", "row-1", "row-2"]);
    rig.resize("row-2", 20);
    expect(places(rig, ["row-0", "row-1", "row-2"])).toEqual(before);
    rig.resize("row-2", 50);
    expect(places(rig, ["row-0", "row-1", "row-2"])).toEqual(before);
    rig.resize("row-2", 20);
    rig.advance(TAIL_ROOM_QUIET_MS);
    expect(rig.screenY("row-2")).toBe(400 - 7 - 20);
  });

  test("another chat starts with none of the last chat's room", () => {
    const { rig } = running();
    rig.resize("row-99", 20);
    // The other chat's last row is 20 px too (the rig's page keeps a height per id): it rests at its own gap.
    rig.update({ rows: turn(96), sessionId: "other" });
    expect(rig.screenY("row-99")).toBe(400 - 7 - 20);
    expect(rig.frame.tail?.hold ?? 0).toBe(0);
  });

  test("rows let go give no room: no reader sees what changes in them", () => {
    const { rig, rows } = running();
    rig.update({ released: true });
    rig.update({ rows: rows.slice(0, 99) });
    rig.update({ released: false });
    expect(rig.frame.tail?.hold ?? 0).toBe(0);
    expect(rig.screenY("row-98")).toBe(400 - 7 - 50);
  });
});

describe("tailRoomFor", () => {
  /// Rows 50 px high, 8 px apart, with `end` 7 px under the last one. `short`: a row drawn at 20 px.
  const placed = (rows: readonly AcpmuxRow[], short?: number) => {
    const tops: number[] = [];
    let top = 0;
    rows.forEach((_, index) => {
      tops.push(top);
      top += (index === short ? 20 : 50) + 8;
    });
    const geometry = {
      count: rows.length,
      topAt: (index: number) => tops[index] ?? top - 8,
      heightAt: (index: number) => (index === short ? 20 : 50),
      upperBoundTop: (target: number) => {
        const at = tops.findIndex((each) => each > target);
        return at < 0 ? rows.length : at;
      },
    } as unknown as LayoutGeometry;
    return { rows, geometry, end: top - 8 + 7 };
  };
  const rows = turn(6, 10);
  const viewTop = placed(rows).geometry.topAt(5);
  const base = { prompt: "row-6", hold: 0 };

  test("no prompt among the rows: no room", () => {
    const none = Array.from({ length: 4 }, (_, index) => reply(index));
    expect(tailRoomFor(base, undefined, { ...placed(none), follows: true, running: true })).toBeUndefined();
  });

  test("with nothing held before, or another prompt, the turn starts with none", () => {
    const now = { ...placed(rows, 9), follows: true, running: true };
    expect(tailRoomFor(undefined, { ...placed(rows), viewTop }, now)).toEqual({ prompt: "row-6", hold: 0 });
    expect(tailRoomFor({ prompt: "row-2", hold: 40 }, { ...placed(rows), viewTop }, now)).toEqual(base);
    expect(tailRoomFor(base, undefined, now)).toEqual(base);
  });

  test("what the rows from the prompt on gave is held only while the turn runs and the view follows", () => {
    const before = { ...placed(rows), viewTop };
    const shorter = placed(rows, 9);
    expect(tailRoomFor(base, before, { ...shorter, follows: true, running: true })).toEqual({
      prompt: "row-6",
      hold: 30,
    });
    expect(tailRoomFor(base, before, { ...shorter, follows: true, running: false })).toBe(base);
    expect(tailRoomFor(base, before, { ...shorter, follows: false, running: true })).toBe(base);
  });

  test("rows that grow fill the room, down to none, whoever follows", () => {
    const held = { prompt: "row-6", hold: 20 };
    const before = { ...placed(rows, 9), viewTop };
    expect(tailRoomFor(held, before, { ...placed(rows), follows: false, running: false })).toEqual(base);
    const one = [...rows, reply(10)];
    expect(tailRoomFor(held, before, { ...placed(one, 9), follows: true, running: true })).toEqual(base);
  });

  test("a page of older rows over the prompt changes nothing", () => {
    const held = { prompt: "row-6", hold: 20 };
    const older = [...Array.from({ length: 30 }, (_, index) => reply(-1 - index)), ...rows];
    const now = { ...placed(older), follows: true, running: true };
    expect(tailRoomFor(held, { ...placed(rows), viewTop }, now)).toBe(held);
  });
});
