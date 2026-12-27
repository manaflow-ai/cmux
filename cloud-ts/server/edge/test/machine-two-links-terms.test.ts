import { expect, test } from "bun:test";
import { until } from "../../../test/control-suite.ts";
import { api, holder, instance, lastLink, printsOnLost, secondDial, stack, times } from "./two-links.ts";

// Two links of one machine (two-links.ts): what the cmux app's terminals printed on the one that was lost.

stack();

for (const dropped of [true, false])
  test(`what a terminal printed on a lost link arrives, once${dropped ? ", after the control plane's memory was dropped" : ""}`, async () => {
    const { live, open } = await holder();
    const t = open(`lost-${dropped}`);
    t.type("echo one-$((1+1))\n");
    await until(() => t.out().includes("one-2"), 15_000);
    // A busy computer takes longer to leave the object idle: until its memory was dropped, not one wait and hope.
    const before = await instance();
    if (dropped) do await Bun.sleep(13_000);
    while ((await instance()) === before);
    const link = lastLink;
    link.lost = "toPlane";
    await printsOnLost(t, `lost-${dropped}`, "two-$((2+2))");
    link.socket.destroy();
    // Without a word more from either side: what is typed on a link that has not answered yet is another matter.
    await until(() => t.out().includes("two-4"), 15_000);
    t.type("echo three-$((3+3))\n");
    await until(() => t.out().includes("three-6"), 15_000);
    expect(times(t.out(), ["one-2", "two-4", "three-6"])).toEqual([["one-2", 1], ["two-4", 1], ["three-6", 1]]);
    live.close();
  }, 60_000);

// A second dial of the agent can come after its first one was answered, and be given up by it: the control plane has closed
// the first link by then. The order is fixed here: closed, typed, and only then does the agent hear of it and dial again.
for (const numbered of [false, true])
  test(`what is typed after a second dial ended the link, and before the next one says hello, arrives, once${numbered ? ", from a client that numbers it" : ""}`, async () => {
    const { live, open, openNumbered } = await holder();
    const t = numbered ? openNumbered("between-numbered") : open("between");
    t.type("echo one-$((1+1))\n");
    await until(() => t.out().includes("one-2"), 15_000);
    const link = lastLink;
    link.lost = "toAgent";
    const second = secondDial();
    await new Promise((res, rej) => ((second.onopen = res), (second.onerror = rej)));
    t.type("echo three-$((3+3))\n");
    // Its answer comes after what was typed before it was taken.
    live.send({ op: "sub", threadId: "none" });
    await until(() => live.got.some((m) => m.op === "error" && m.message === "no thread none"));
    link.socket.destroy();
    await until(() => lastLink !== link);
    // Typed after it, until it is here: what is missing of "three" then is lost, not late.
    await until(async () => {
      t.type("echo four-$((4+4))\n");
      await Bun.sleep(200);
      return t.out().includes("four-8");
    }, 20_000);
    if (numbered) await until(() => t.out().includes("three-6"));
    expect(times(t.out(), ["one-2", "three-6"])).toEqual([["one-2", 1], ["three-6", 1]]);
    second.close();
    live.close();
  }, 60_000);

test("a client with too many terminals to remember how far each came: it stays connected and gets nothing twice after the memory was dropped", async () => {
  const { live, open } = await holder();
  const t = open("many-terminals-first");
  const some = (from: number, to: number) =>
    Array.from({ length: to - from }, (_, i) => {
      const o = open(`many-terminals-${from + i}`);
      o.type("echo up-$((4+4))\n");
      return o;
    });
  t.type("echo one-$((1+1))\n");
  const others = some(10, 29);
  await until(() => t.out().includes("one-2") && others.every((o) => o.out().includes("up-8")), 30_000);
  await Bun.sleep(600); // how far each came is kept by now, and leaves no room for the next ones
  others.push(...some(29, 35));
  await until(() => others.every((o) => o.out().includes("up-8")), 30_000);
  t.type("echo two-$((2+2))\n");
  await until(() => t.out().includes("two-4"), 15_000);
  const before = await instance();
  await Bun.sleep(13_000);
  const link = lastLink;
  await api.call("GET", "/v1/threads"); // the object is there again, with what it kept
  expect(await instance()).not.toBe(before);
  link.socket.destroy();
  await until(() => lastLink !== link, 10_000);
  await Bun.sleep(1_500);
  t.type("echo three-$((3+3))\n");
  await until(() => t.out().includes("three-6"), 15_000);
  expect(times(t.out(), ["one-2", "two-4", "three-6"])).toEqual([["one-2", 1], ["two-4", 1], ["three-6", 1]]);
  expect(others.map((o) => times(o.out(), ["up-8"])[0]![1])).toEqual(others.map(() => 1));
  live.close();
}, 90_000);
