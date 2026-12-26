import { expect, test } from "bun:test";
import type { TypedAt, TypedFrom } from "@cloud-ts/protocol";
import { TypedOnce } from "../apps/machine/src/typed.ts";
import { KEPT_MAX, TYPING_NOTES, Typing, stillTyped } from "../packages/client/src/typing.ts";

// What a viewer keeps of what was typed until the machine has it (client/typing.ts), against the machine's own count
// (apps/machine/src/typed.ts), over a connection and a clock that are the test's.

const enc = new TextEncoder();
const dec = new TextDecoder();

/** A viewer and a terminal. `wire`: what is on its way to the machine; `words`: the machine's answers on theirs. */
function pair() {
  const p = {
    now: 1_000,
    up: true,
    screen: "",
    notes: [] as string[],
    wire: [] as ({ open: TypedFrom } | { data: Uint8Array; typed: TypedAt })[],
    words: [] as { w: string; at: number | null; open: boolean }[],
    terminal: new TypedOnce(),
    typing: null as unknown as Typing,
    type: (s: string) => p.typing.type(enc.encode(s)),
    open() {
      if (p.up) p.wire.push({ open: p.typing.from });
    },
    /** The machine takes the first of what is on its way. */
    arrive() {
      const m = p.wire.shift()!;
      if ("open" in m) return void p.words.push({ w: m.open.w, at: p.terminal.open(m.open), open: true });
      const { type, at } = p.terminal.take(m.typed.w, m.typed.at, m.data);
      if (type) p.screen += dec.decode(type);
      p.words.push({ w: m.typed.w, at, open: false });
    },
    hear() {
      const { w, at, open } = p.words.shift()!;
      if (open && w === p.typing.from.w) p.typing.opened(at);
      else p.typing.typed(at, w);
    },
    settle() {
      while (p.wire.length || p.words.length) p.wire.length ? p.arrive() : p.hear();
    },
    later(ms: number) {
      for (let t = 0; t < ms; t += 500) {
        p.now += 500;
        p.typing.tick();
      }
    },
    /** The connection dies with what is on it; the next one opens the terminal again. */
    drop() {
      p.wire = [];
      p.words = [];
      p.open();
    },
  };
  p.typing = new Typing(
    {
      send: (data, typed) => p.up && p.wire.push({ data, typed }) > 0,
      reopen: () => p.open(),
      note: (t) => void p.notes.push(t),
    },
    () => p.now,
  );
  p.open();
  p.settle();
  return p;
}

test("a connection that loses, repeats and dies at random: every byte is typed once and in order", () => {
  let seed = 7;
  const random = () => (seed = (seed * 48271) % 2147483647) / 2147483647;
  for (let round = 0; round < 200; round++) {
    const p = pair();
    let all = "";
    for (let i = 0; i < 60; i++) {
      const r = random();
      if (r < 0.45) {
        const s = `${round}.${i};`;
        all += s;
        p.type(s);
      } else if (r < 0.6 && p.wire.length) p.wire.splice(Math.floor(random() * p.wire.length), 1);
      else if (r < 0.65 && p.wire.length) p.wire.push(p.wire[0]!);
      else if (r < 0.7) p.drop();
      else if (r < 0.75 && p.words.length) p.words.shift();
      else if (r < 0.85 && p.words.length) p.hear();
      else if (p.wire.length) p.arrive();
    }
    // The connection is well again.
    for (let i = 0; i < 40 && p.typing.unconfirmed; i++) {
      p.settle();
      p.later(1_000);
    }
    expect({ round, screen: p.screen, notes: p.notes, left: p.typing.unconfirmed }).toEqual({ round, screen: all, notes: [], left: 0 });
  }
});

test("nothing confirmed for a minute: it is not sent any more, the person is told once, and a late piece of it is not typed", () => {
  const p = pair();
  p.type("make deploy\n");
  const late = p.wire.splice(0);
  p.up = false;
  p.later(59_000);
  expect(p.notes).toEqual([]);
  p.later(3_000);
  expect(p.notes).toEqual([TYPING_NOTES.lost]);
  p.up = true;
  p.open();
  p.type("ls\n");
  p.settle();
  p.wire.push(...late);
  p.settle();
  expect(p.screen).toBe("ls\n");
  p.later(120_000);
  p.settle();
  expect(p.screen).toBe("ls\n");
  expect(p.notes).toHaveLength(1);
});

test("a machine back at an older state after a power cut: no endless sending, the person is told, and what is typed next arrives", () => {
  const p = pair();
  p.type("first\n");
  p.settle();
  p.type("second\n");
  p.settle();
  p.type("third\n");
  // The state of a moment after "first": it never had "second", which its viewer threw away as confirmed.
  p.terminal = new TypedOnce();
  p.terminal.open({ w: p.typing.from.w, from: 0 });
  p.terminal.take(p.typing.from.w, 0, enc.encode("first\n"));
  p.screen = "first\n";
  p.drop();
  p.settle();
  p.later(5_000);
  expect(p.wire).toEqual([]);
  expect(p.typing.unconfirmed).toBe(0);
  expect(p.notes).toEqual([TYPING_NOTES.lost]);
  p.type("fourth\n");
  p.settle();
  expect(p.screen).toBe("first\nfourth\n");
});

test("a new shell gets nothing that was typed into the old one", () => {
  const p = pair();
  p.type("exit\n");
  p.settle();
  p.type("for the old shell\n");
  p.terminal = new TypedOnce();
  p.screen = "";
  p.drop();
  p.settle();
  p.type("ls\n");
  p.settle();
  expect(p.screen).toBe("ls\n");
  expect(p.notes).toEqual([TYPING_NOTES.lost]);
  // With nothing on its way there is nothing to tell.
  p.terminal = new TypedOnce();
  p.drop();
  p.settle();
  expect(p.notes).toHaveLength(1);
});

test("the open under a new name is lost as well: said again, and what is typed next arrives", () => {
  const p = pair();
  p.up = false;
  p.type("old\n");
  p.later(61_000);
  expect(p.notes).toEqual([TYPING_NOTES.lost]);
  p.up = true;
  p.type("a");
  p.type("b");
  p.settle();
  p.later(3_000);
  p.settle();
  expect(p.screen).toBe("ab");
  expect(p.notes).toHaveLength(1);
  expect(p.typing.unconfirmed).toBe(0);
});

test("given up twice, and the machine heard of neither: a late piece of the first name is not typed", () => {
  const p = pair();
  p.type("a");
  p.settle();
  p.type("first\n");
  const late = p.wire.splice(0);
  p.up = false;
  p.later(61_000);
  p.type("second\n");
  p.later(61_000);
  p.up = true;
  p.open();
  p.settle();
  p.wire.push(...late);
  p.settle();
  p.type("b");
  p.settle();
  expect(p.screen).toBe("ab");
  // Once the machine has answered there is nothing more to say about them.
  expect(p.typing.from).toEqual({ w: p.typing.from.w, from: p.typing.from.from, known: true });
});

test("a paste of just under a megabyte arrives whole; beyond that the person is told, and what follows is taken once the rest is there", () => {
  const p = pair();
  const paste = "0123456789abcdef".repeat((KEPT_MAX - 64) / 16);
  p.type(paste);
  // Only a little of it is on its way at a time.
  expect(p.wire.reduce((n, m) => n + ("data" in m ? m.data.length : 0), 0)).toBeLessThanOrEqual(64 * 1024 + 16 * 1024);
  p.type("x".repeat(100));
  p.type("y");
  expect(p.notes).toEqual([TYPING_NOTES.full]);
  p.settle();
  expect(p.screen === paste).toBe(true);
  p.type("z");
  p.settle();
  expect(p.screen.slice(-2)).toBe("fz");
  expect(p.notes).toHaveLength(1);
});

test("only what was sent before is marked as a repeat", () => {
  const p = pair();
  const sent = () => p.wire.flatMap((m) => ("data" in m ? [[dec.decode(m.data), m.typed.again === true]] : []));
  p.type("a");
  p.up = false;
  p.type("b");
  expect(sent()).toEqual([["a", false]]);
  p.up = true;
  p.drop();
  p.arrive();
  p.hear();
  expect(sent()).toEqual([["a", true], ["b", false]]);
});

test("what is said about lost input never has any of it", () => {
  const p = pair();
  p.up = false;
  p.type("hunter2\n");
  p.later(70_000);
  p.type("x".repeat(KEPT_MAX + 1));
  expect(p.notes).toEqual([TYPING_NOTES.lost, TYPING_NOTES.full]);
  expect(JSON.stringify(p.notes)).not.toContain("hunter2");
});

test("typed before the terminal is there: all of it for a minute, then none", () => {
  const early = [{ data: enc.encode("a"), typed: 0 }, { data: enc.encode("b"), typed: 50_000 }];
  expect(stillTyped(early, 60_000)).toEqual(early);
  expect(stillTyped(early, 60_001)).toEqual([]);
});
