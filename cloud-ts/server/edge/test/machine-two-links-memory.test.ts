import { expect, test } from "bun:test";
import { until } from "../../../test/control-suite.ts";
import { api, count, holder, instance, lastLink, links, passAs, printsOnLost, reset, settled, stack, times } from "./two-links.ts";

// Two links of one machine (two-links.ts), when the control plane's memory was dropped or its answer comes late.

stack();

// First in this file: only this chat's machine is linked then, and nothing else keeps the object in memory.
test("a message on a link lost after the control plane's memory was dropped is answered, once", async () => {
  reset([]);
  const t = await api.startThread({ prompt: "Reply with exactly: one" });
  const link = links.findLast((l) => l.open)!;
  const before = await instance();
  await Bun.sleep(13_000); // the platform drops an idle object's memory after 10 s
  link.lost = "toAgent";
  await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: two" });
  expect(await instance()).not.toBe(before);
  link.socket.destroy();
  await until(async () => (await count(t.id, "turn_end")) === 2, 15_000);
  await settled(t.id, 2, "onetwo");
}, 60_000);

test("a link kept though its hello had no answer, whose answer then comes late: what an earlier link lost comes first, and once", async () => {
  const { live, open } = await holder();
  const t = open("late-answer");
  t.type("echo one-$((1+1))\n");
  await until(() => t.out().includes("one-2"), 15_000);
  const link = lastLink;
  link.lost = "toPlane";
  // The first goes with that link; the second waits in the agent for one that answers.
  await printsOnLost(t, "late", "two-$((2+2))", "; sleep 3; echo three-$((3+3))");
  passAs({ lateMs: 8_000 }); // longer than the agent waits for the last of its tries
  link.socket.destroy();
  await until(() => t.out().includes("three-6"), 45_000);
  await Bun.sleep(9_000); // the late answer, and what the agent makes of it
  expect(t.out().indexOf("two-4")).toBeLessThan(t.out().indexOf("three-6"));
  expect(times(t.out(), ["one-2", "two-4", "three-6"])).toEqual([["one-2", 1], ["two-4", 1], ["three-6", 1]]);
  passAs("pass");
  live.close();
}, 90_000);
