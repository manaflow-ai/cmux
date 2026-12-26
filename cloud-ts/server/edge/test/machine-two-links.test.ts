import { expect, test } from "bun:test";
import { textOf, until } from "../../../test/control-suite.ts";
import { api, count, links, nextModes, openLink, reset, settled, stack, words } from "./two-links.ts";

// Two links of one machine (two-links.ts): each message of the chat, and what a person did in it, arrives once.

stack();

test("a slow first connection that opens after the second: one link stays, and each message arrives once", async () => {
  reset([{ slowMs: 900 }]);
  const said = words(30);
  const t = await api.startThread({ prompt: `Reply with exactly: ${said}` });
  expect(links.length).toBeGreaterThanOrEqual(2);
  await settled(t.id, 1, said);
}, 60_000);

test("a path where every connection is slower than the first gap still links", async () => {
  reset([], { slowMs: 700 });
  const said = words(5);
  const t = await api.startThread({ prompt: `Reply with exactly: ${said}` });
  await settled(t.id, 1, said);
}, 60_000);

// A machine that wakes may dial twice in a moment: a message that went out on the first link reached nobody. `toPlane`:
// the message arrived and only the agent's word for it was lost, so what is sent again must not run a second turn.
for (const lost of ["toAgent", "toPlane"] as const)
  test(`a message sent on a link that is then replaced is answered, once (lost: ${lost})`, async () => {
    reset([]);
    const t = await api.startThread({ prompt: "Reply with exactly: one" });
    const link = await openLink();
    link.lost = lost;
    await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: two" });
    await Bun.sleep(200); // it is on the link
    link.socket.destroy();
    await until(async () => (await count(t.id, "turn_end")) === 2, 15_000);
    await settled(t.id, 2, "onetwo");
  }, 60_000);

// Stop, an answer and a steer are lost the same way, and are sent again the same way.
const told = async (id: string) => (await api.events(id)).map((e) => e.ev);
/** What is sent from here on reaches nobody; `replace` ends that link, and the agent dials the next. */
const losing = async (lost: "toAgent" | "toPlane" = "toAgent") => {
  const link = await openLink();
  link.lost = lost;
  return { replace: async () => (await Bun.sleep(200), link.socket.destroy()) };
};

test("a lost message that was then stopped does not start on the next link, and the next message does", async () => {
  reset([]);
  const t = await api.startThread({ prompt: "Reply with exactly: one" });
  const l = await losing();
  await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: two" });
  await api.call("POST", `/v1/threads/${t.id}/cancel`);
  await l.replace();
  await settled(t.id, 1, "one");
  await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: three" });
  await until(async () => (await count(t.id, "turn_end")) === 2, 15_000);
  await settled(t.id, 2, "onethree");
}, 60_000);

test("a message stopped while its machine has no link does not start once it links", async () => {
  reset([]);
  const t = await api.startThread({ prompt: "Reply with exactly: one" });
  nextModes(["dead"]); // the next connection opens and carries nothing: no link until the one after it
  (await openLink()).socket.destroy();
  await until(() => links.length >= 2, 10_000);
  const sent = api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: two" });
  await Bun.sleep(200);
  expect(await count(t.id, "user")).toBe(1); // it still waits for the machine
  await api.call("POST", `/v1/threads/${t.id}/cancel`);
  await sent;
  await settled(t.id, 1, "one");
  expect(await count(t.id, "user")).toBe(2); // the person's words stay in the chat
}, 60_000);

test("a lost Stop still ends the turn", async () => {
  reset([]);
  const t = await api.createThread({ prompt: `Reply with exactly: ${words(400)}` });
  await until(async () => textOf(await api.events(t.id)).length > 40, 30_000);
  const l = await losing();
  await api.call("POST", `/v1/threads/${t.id}/cancel`);
  await l.replace();
  await until(async () => (await count(t.id, "turn_end")) === 1, 30_000);
  expect((await told(t.id)).find((e) => e.t === "turn_end")).toMatchObject({ stop: "cancelled" });
}, 60_000);

test("a lost answer to a permission card still reaches the agent", async () => {
  reset([]);
  const t = await api.createThread({ prompt: "Ask permission: write a file" });
  const card = await until(async () => (await told(t.id)).find((e) => e.t === "permission") as { id: string } | undefined, 30_000);
  const live = await api.live();
  const l = await losing();
  live.send({ op: "permission", threadId: t.id, requestId: card.id, optionId: "allow" });
  await l.replace();
  await until(async () => (await count(t.id, "turn_end")) === 1, 15_000);
  live.close();
  await settled(t.id, 1, "allowed");
}, 60_000);

test("a lost steer still goes into the running turn, once", async () => {
  reset([]);
  const t = await api.createThread({ prompt: `Reply with exactly: ${words(400)}` });
  await until(async () => textOf(await api.events(t.id)).length > 40, 30_000);
  const l = await losing();
  await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: steered", steer: true });
  await l.replace();
  await until(async () => (await count(t.id, "turn_end")) === 2, 30_000);
  const text = textOf(await api.events(t.id));
  expect(text.endsWith("steered")).toBe(true);
  expect(text.split("steered").length).toBe(2);
  expect((await told(t.id)).filter((e) => e.t === "turn_end").map((e) => (e as { stop: string }).stop)).toEqual(["cancelled", "end_turn"]);
}, 60_000);

// The rest of what a person does, lost on its way there (it must still arrive) and with only the agent's word for it lost
// (it is sent again, and must not count twice): each arrival is one event of the chat.
for (const lost of ["toAgent", "toPlane"] as const) {
  test(`an answer to a question arrives, once (lost: ${lost})`, async () => {
    reset([]);
    const t = await api.createThread({ prompt: "Ask question: which color" });
    const card = await until(async () => (await told(t.id)).find((e) => e.t === "question") as { id: string } | undefined, 30_000);
    const l = await losing(lost);
    await api.call("POST", `/v1/threads/${t.id}/answer`, { requestId: card.id, action: "accept", content: { text: "blue" } });
    await l.replace();
    await until(async () => (await count(t.id, "turn_end")) === 1, 15_000);
    await settled(t.id, 1, "blue");
    expect(await count(t.id, "resolved")).toBe(1);
  }, 60_000);

  test(`a changed setting arrives, once (lost: ${lost})`, async () => {
    reset([]);
    const t = await api.startThread({ prompt: "Reply with exactly: one" });
    const l = await losing(lost);
    await api.call("POST", `/v1/threads/${t.id}/config`, { model: "other" });
    await l.replace();
    await until(async () => (await count(t.id, "config")) >= 1, 15_000);
    await settled(t.id, 1, "one");
    expect((await told(t.id)).filter((e) => e.t === "config")).toEqual([{ t: "config", options: { model: "other" } }]);
  }, 60_000);

  test(`a message taken out of the queue does not run (lost: ${lost})`, async () => {
    reset([]);
    const said = words(200);
    const t = await api.createThread({ prompt: `Reply with exactly: ${said}` });
    await until(async () => textOf(await api.events(t.id)).length > 40, 30_000);
    await api.call("POST", `/v1/threads/${t.id}/prompt`, { text: "Reply with exactly: two" });
    const queues = async () => (await told(t.id)).filter((e) => e.t === "queue") as { items: { id: string }[] }[];
    const waiting = await until(async () => (await queues()).at(-1)?.items[0], 10_000);
    const l = await losing(lost);
    await api.call("POST", `/v1/threads/${t.id}/unqueue`, { promptId: waiting.id });
    await l.replace();
    await until(async () => (await count(t.id, "turn_end")) >= 1, 30_000);
    await settled(t.id, 1, said);
    expect((await queues()).map((q) => q.items.length)).toEqual([1, 0]);
  }, 60_000);
}

test("a link lost in the middle of a turn, then one that opens and carries nothing: no message is lost or doubled", async () => {
  reset([]);
  const said = words(150);
  const t = await api.createThread({ prompt: `Reply with exactly: ${said}` });
  await until(async () => textOf(await api.events(t.id)).length > 40, 30_000);
  nextModes(["dead"]);
  const before = links.length;
  for (const l of links) l.socket.destroy();
  await until(() => links.length >= before + 2, 20_000); // the dead one, and the one after it
  await until(async () => (await api.thread(t.id)).marks.turn_end !== undefined, 30_000);
  await settled(t.id, 1, said);
}, 90_000);
