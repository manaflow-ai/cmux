import { expect, test } from "bun:test";
import { until } from "../../../test/control-suite.ts";
import { api, holder, instance, lastLink, printsOnLost, stack, times } from "./two-links.ts";

// Two links of one machine (two-links.ts): what the cmux app's terminals printed on the one that was lost.

stack();

for (const dropped of [true, false])
  test(`what a terminal printed on a lost link arrives, once${dropped ? ", after the control plane's memory was dropped" : ""}`, async () => {
    const { live, open } = await holder();
    const t = open(`lost-${dropped}`);
    t.type("echo one-$((1+1))\n");
    await until(() => t.out().includes("one-2"), 15_000);
    const before = await instance();
    if (dropped) await Bun.sleep(13_000);
    const link = lastLink;
    link.lost = "toPlane";
    await printsOnLost(t, `lost-${dropped}`, "two-$((2+2))");
    link.socket.destroy();
    // Without a word more from either side: what is typed on a link that has not answered yet is another matter.
    await until(() => t.out().includes("two-4"), 15_000);
    t.type("echo three-$((3+3))\n");
    await until(() => t.out().includes("three-6"), 15_000);
    if (dropped) expect(await instance()).not.toBe(before);
    expect(times(t.out(), ["one-2", "two-4", "three-6"])).toEqual([["one-2", 1], ["two-4", 1], ["three-6", 1]]);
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
