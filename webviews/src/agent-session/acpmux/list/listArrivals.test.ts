// Which rows of the anchored list arrive with a motion: the decision of VirtualTranscript's
// TranscriptView, from the rows of each render alone (listArrivals.ts). No page here: what the page
// itself decides (hidden, motion off, the send pop) is in listMotion.test.tsx, for both lists.
import { describe, expect, test } from "bun:test";
import { ChatDrawn, drawnKey, openChat } from "../conversation/openBreakpoint";
import { type AcpmuxRow, rowFrameKey } from "../model";
import { type Arrival, ListArrivals } from "./listArrivals";

/// One chat, opened now, and what its transcript's renders bring.
function chat(given: Partial<Arrival> = {}) {
  const arrivals = new ListArrivals(() => null);
  const opened = openChat("chat", new ChatDrawn());
  const asked = { moving: 0, atLoadedTop: 0 };
  let view: Omit<Arrival, "rows"> = {
    switched: false,
    opened,
    loading: false,
    sends: 0,
    coldOpen: undefined,
    clockOffset: 0,
    moving: () => false,
    atLoadedTop: () => false,
    foldOpening: () => false,
    ...given,
  };
  let n = 0;
  const row = (kind: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => {
    n += 1;
    return { id: `${kind}-${n}`, kind, version: 1, text: kind, at: opened.at + n, ...fields };
  };
  return {
    arrivals,
    opened,
    asked,
    /// A row that happened after the open.
    row,
    /// A row the chat held before the open.
    old: (kind: string, fields: Partial<AcpmuxRow> = {}) => row(kind, { at: opened.at - 3_600_000, ...fields }),
    /// A render of `rows`, with what changed in the view.
    draw(rows: readonly AcpmuxRow[], change: Partial<Arrival> = {}) {
      view = { ...view, ...change };
      arrivals.take({
        ...view,
        rows,
        moving: () => {
          asked.moving += 1;
          return view.moving();
        },
        atLoadedTop: () => {
          asked.atLoadedTop += 1;
          return view.atLoadedTop();
        },
      });
    },
    enters: (row: AcpmuxRow) => arrivals.entering.has(rowFrameKey(row)),
    fades: (row: AcpmuxRow) => arrivals.loadFade.fades(row.id),
    older: (row: AcpmuxRow) => arrivals.older.has(row.id),
  };
}

describe("rows that arrive live", () => {
  test("the rows of the first render enter nothing", () => {
    const view = chat();
    const rows = [view.row("user"), view.row("assistant")];
    view.draw(rows);
    expect(rows.map(view.enters)).toEqual([false, false]);
  });

  test("a reply, a tool call and a prompt that arrive after the open enter", () => {
    const view = chat();
    const first = [view.old("user"), view.old("assistant")];
    view.draw(first);
    const prompt = view.row("user");
    view.draw([...first, prompt]);
    expect(view.enters(prompt)).toBe(true);
    const tool = view.row("tool");
    const reply = view.row("assistant");
    view.draw([...first, prompt, tool, reply]);
    expect([tool, reply].map(view.enters)).toEqual([true, true]);
    expect(first.map(view.enters)).toEqual([false, false]);
  });

  test("a render of the same rows asks nothing of the view", () => {
    const view = chat();
    const rows = [view.row("user")];
    view.draw(rows);
    view.draw(rows);
    expect(view.asked).toEqual({ moving: 0, atLoadedTop: 0 });
  });

  test("more rows than a live update brings are a load: only its lines and the live line enter", () => {
    const view = chat();
    const first = [view.old("user")];
    view.draw(first);
    const prompt = view.row("user");
    const notice = view.row("user", { incoming: { kind: "notice", text: "Forked from another chat" } });
    const calls = [view.row("tool"), view.row("tool"), view.row("assistant")];
    const line = view.row("thinking", { id: "liveThinking", below: true });
    view.draw([...first, prompt, notice, ...calls, line]);
    expect(calls.map(view.enters)).toEqual([false, false, false]);
    expect([notice, line].map(view.enters)).toEqual([true, true]);
    // The send pop is off here: a prompt in a load draws in place.
    expect(view.enters(prompt)).toBe(false);
  });

  test("history the chat held before it was opened draws in place", () => {
    const view = chat();
    const first = [view.old("user"), view.old("assistant")];
    view.draw(first);
    const behind = [view.old("user"), view.old("assistant")];
    view.draw([...first, ...behind]);
    expect(behind.map(view.enters)).toEqual([false, false]);
  });

  test("a host whose clock runs behind does not hold back a row that came after the open", () => {
    const view = chat({ clockOffset: 300_000 });
    const first = [view.old("user")];
    view.draw(first);
    const late = view.row("assistant", { at: view.opened.at - 300_000 + 10 });
    view.draw([...first, late]);
    expect(view.enters(late)).toBe(true);
  });

  test("a row this page drew for the chat, under another frame now, draws in place", () => {
    const view = chat();
    const prompt = view.row("user", { frame: "prompt@1" });
    const reply = view.row("assistant", { frame: "reply@1" });
    view.draw([prompt, reply]);
    for (const row of [prompt, reply]) view.opened.drawn.add(drawnKey(row));
    // A reconnect's replay: the same rows under new frames.
    const replay = [prompt, reply].map((row) => ({ ...row, version: 2, frame: `${row.id}@2` }));
    view.draw(replay);
    expect(replay.map(view.enters)).toEqual([false, false]);
  });

  test("rows that arrive under the reader's scroll draw in place", () => {
    const view = chat({ moving: () => true });
    const first = [view.old("user")];
    view.draw(first);
    const reply = view.row("assistant");
    view.draw([...first, reply]);
    expect(view.enters(reply)).toBe(false);
    // The scroll rests: the next row enters, and the one drawn under it does not enter late.
    const next = view.row("assistant");
    view.draw([...first, reply, next], { moving: () => false });
    expect([reply, next].map(view.enters)).toEqual([false, true]);
  });

  test("rows a reader-opened Worked for reveals take no entrance: they fade in with its fold", () => {
    const view = chat({ foldOpening: () => true });
    const first = [view.old("user")];
    view.draw(first);
    const revealed = [view.row("tool"), view.row("tool")];
    view.draw([...first, ...revealed]);
    expect(revealed.map(view.enters)).toEqual([false, false]);
  });

  test("another chat's rows are a load, and its next row enters", () => {
    const view = chat();
    view.draw([view.row("user")]);
    const other = [view.row("user"), view.row("assistant")];
    view.draw(other, { switched: true });
    expect(other.map(view.enters)).toEqual([false, false]);
    const reply = view.row("assistant");
    view.draw([...other, reply], { switched: false });
    expect(view.enters(reply)).toBe(true);
  });
});

describe("the running turn's live line", () => {
  test("enters with each turn, though it keeps one id", () => {
    const view = chat();
    const line = (at: number) => view.row("thinking", { id: "liveThinking", below: true, at });
    const prompt = view.row("user");
    const first = line(view.opened.at + 10);
    view.draw([prompt]);
    view.draw([prompt, first]);
    expect(view.enters(first)).toBe(true);
    view.arrivals.entering.delete(rowFrameKey(first));
    // The same turn's line again (a token): no second entrance.
    const again = { ...first, version: 2 };
    view.draw([prompt, again]);
    expect(view.enters(again)).toBe(false);
    // The turn ends, the next one starts: its line is new.
    const reply = view.row("assistant");
    view.draw([prompt, reply]);
    const next = view.row("user");
    const second = line(view.opened.at + 50);
    view.draw([prompt, reply, next, second]);
    expect(view.enters(second)).toBe(true);
  });
});

describe("an empty chat's first send", () => {
  const sent = (given: Partial<Arrival> = {}, fields: Partial<AcpmuxRow> = {}) => {
    const view = chat({ sends: 1, ...given });
    const rows = [
      view.row("user", { at: Date.now(), ...fields }),
      view.row("thinking", { id: "liveThinking", below: true }),
    ];
    view.draw(rows);
    return rows.map(view.enters);
  };

  test("the transcript mounts with the prompt just sent: it and its thinking line enter", () => {
    expect(sent()).toEqual([true, true]);
  });

  test("a prompt drawn while its chat still starts is this pane's send, before the send counts", () => {
    expect(sent({ sends: 0 }, { pending: true, queued: "switch-1" })).toEqual([true, true]);
    expect(sent({ sends: 0 })).toEqual([false, false]);
  });

  test("a chat read cold, an old prompt, or a chat this page drew before mounts in place", () => {
    expect(sent({ coldOpen: 1 })).toEqual([false, false]);
    expect(sent({}, { at: Date.now() - 5000 })).toEqual([false, false]);
    const page = new ChatDrawn();
    page.open("chat").add("seen");
    expect(sent({ opened: openChat("chat", page) })).toEqual([false, false]);
  });

  test("another chat's rows shown in the same transcript are no first send", () => {
    const view = chat({ sends: 1 });
    view.draw([]);
    const rows = [view.row("user", { at: Date.now() })];
    view.draw(rows, { switched: true });
    expect(view.enters(rows[0]!)).toBe(false);
  });
});

describe("rows that arrive while the chat loads", () => {
  test("fade in once, and take no live entrance", () => {
    const view = chat({ loading: true });
    view.draw([]);
    const rows = [view.row("user"), view.row("assistant")];
    view.draw(rows);
    expect(rows.map(view.fades)).toEqual([true, true]);
    expect(rows.map(view.enters)).toEqual([false, false]);
    // The read lands: what it adds right after fades too.
    const more = [view.row("user")];
    view.draw([...rows, ...more], { loading: false });
    expect(more.map(view.fades)).toEqual([true]);
  });

  test("a chat that never loaded keeps the live entrance", () => {
    const view = chat();
    view.draw([]);
    const prompt = view.row("user");
    view.draw([prompt]);
    expect(view.fades(prompt)).toBe(false);
    expect(view.enters(prompt)).toBe(true);
  });

  test("a cold open's rows fade with the whole transcript, not row by row", () => {
    const view = chat({ loading: true, coldOpen: 1 });
    view.draw([]);
    const rows = [view.row("user"), view.row("assistant")];
    view.draw(rows);
    expect(rows.map(view.fades)).toEqual([false, false]);
  });

  test("under the reader's scroll they draw settled", () => {
    const view = chat({ loading: true, moving: () => true });
    view.draw([]);
    const rows = [view.row("user")];
    view.draw(rows);
    expect(rows.map(view.fades)).toEqual([false]);
  });

  test("another chat drops the rows that waited to fade", () => {
    const view = chat({ loading: true });
    view.draw([]);
    const rows = [view.row("user")];
    view.draw(rows);
    view.arrivals.older.add("old");
    view.draw([view.row("user")], { switched: true, loading: false });
    expect(view.fades(rows[0]!)).toBe(false);
    expect(view.arrivals.older.has("old")).toBe(false);
  });
});

describe("a page of older history", () => {
  const paged = (given: Partial<Arrival>) => {
    const view = chat();
    const first = [view.old("user"), view.old("assistant")];
    view.draw(first);
    // Live rows by their time: only their place above the known rows makes them a page.
    const page = [view.row("user"), view.row("assistant")];
    view.draw([...page, ...first], given);
    return { view, page };
  };

  test("that lands late, with the reader at rest at the top of the loaded rows, fades in", () => {
    const { view, page } = paged({ atLoadedTop: () => true });
    expect(page.map(view.older)).toEqual([true, true]);
    expect(page.map(view.enters)).toEqual([false, false]);
    expect(page.map(view.fades)).toEqual([false, false]);
    // The view is asked once for the page, not per row.
    expect(view.asked.atLoadedTop).toBe(1);
  });

  test("that lands under a scroll draws in full ink", () => {
    const { view, page } = paged({ atLoadedTop: () => true, moving: () => true });
    expect(page.map(view.older)).toEqual([false, false]);
    expect(page.map(view.enters)).toEqual([false, false]);
    expect(view.asked.atLoadedTop).toBe(0);
  });

  test("that lands far above the view draws in place", () => {
    const { view, page } = paged({ atLoadedTop: () => false });
    expect(page.map(view.older)).toEqual([false, false]);
    expect(page.map(view.enters)).toEqual([false, false]);
    expect(page.map(view.fades)).toEqual([false, false]);
  });

  test("that lands far above the view while the chat loads takes the load fade", () => {
    const view = chat({ loading: true });
    const first = [view.old("user")];
    view.draw(first);
    const page = [view.old("user"), view.old("assistant")];
    view.draw([...page, ...first]);
    expect(page.map(view.fades)).toEqual([true, true]);
    expect(page.map(view.older)).toEqual([false, false]);
  });
});

describe("where the rows first differ from the last render's (the minimaps' `rowsChange`)", () => {
  test("is found once per new rows, as VirtualTranscript sets it: the last rows, these rows, the first changed index", () => {
    const view = chat();
    const first = [view.old("user"), view.old("assistant")];
    view.draw(first);
    // The first render has no step to tell.
    expect(view.arrivals.rowsChange.current).toBeUndefined();
    // A streamed token: the reply is a new object, the prompt the same one.
    const streamed = [first[0]!, { ...first[1]!, version: 2 }];
    view.draw(streamed);
    expect(view.arrivals.rowsChange.current).toEqual({ base: first, rows: streamed, from: 1 });
    expect(view.arrivals.rowsChange.current!.base).toBe(first);
    expect(view.arrivals.rowsChange.current!.rows).toBe(streamed);
    // A row that arrives at the end.
    const longer = [...streamed, view.row("user")];
    view.draw(longer);
    expect(view.arrivals.rowsChange.current).toEqual({ base: streamed, rows: longer, from: 2 });
    // A page of older history lands above: every index moved.
    const paged = [view.old("user"), ...longer];
    view.draw(paged);
    expect(view.arrivals.rowsChange.current).toEqual({ base: longer, rows: paged, from: 0 });
  });

  test("a render of the same rows (a scroll, a new window) keeps the last step, and another chat sets none", () => {
    const view = chat();
    const first = [view.old("user")];
    view.draw(first);
    const next = [...first, view.row("assistant")];
    view.draw(next);
    const step = view.arrivals.rowsChange.current;
    view.draw(next);
    expect(view.arrivals.rowsChange.current).toBe(step);
    // Another chat's first rows are no step from this chat's: a reader checks `base` and `rows`.
    const other = [view.old("user")];
    view.draw(other, { switched: true });
    expect(view.arrivals.rowsChange.current).toBe(step);
    const more = [...other, view.row("assistant")];
    view.draw(more, { switched: false });
    expect(view.arrivals.rowsChange.current).toEqual({ base: other, rows: more, from: 1 });
  });
});
