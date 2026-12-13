// l10n-allow-file: test fixtures.
// A disposed fed client (AcpmuxDirectClient.fed: `warmRows`, `retainedSnapshot`, the guest page) leaves nothing
// behind. Its constructor adds its row store's host to the document's chat-rows receiver; a dispose that left it
// there kept every warmed chat's client, rows and records alive for the page's life, so a New Tab page or warm spare
// beside busy chats grew without bound (each chat that ran on is warmed again).
import { expect, test } from "bun:test";
import type { EventRecord } from "../src/agent-session/acpmux/direct";
import { importWithDom } from "./support/importWithDom";

const { AcpmuxDirectClient } = await importWithDom(() => import("../src/agent-session/acpmux/direct"));

const say = (seq: number, text: string): EventRecord => ({
  sessionId: "warm-chat",
  seq,
  at: 1_000 + seq,
  dir: "in",
  kind: "agent_message_chunk",
  msg: {
    method: "session/update",
    params: { update: { sessionUpdate: "agent_message_chunk", content: { type: "text", text } } },
  },
});
const prompt = (seq: number, text: string): EventRecord => ({
  sessionId: "warm-chat",
  seq,
  at: 1_000 + seq,
  dir: "mux",
  kind: "user_message",
  msg: { text },
});

function foldAndDispose(): WeakRef<object> {
  const client = AcpmuxDirectClient.fed("warm-chat", () => undefined);
  const records: EventRecord[] = [];
  for (let turn = 0; turn < 20; turn++)
    records.push(prompt(turn * 2 + 1, `Ask ${turn}`), say(turn * 2 + 2, `Reply ${turn}`));
  client.feed(records, "snapshot");
  client.dispose();
  return new WeakRef(client);
}

test("a disposed fed client is collected, its rows with it", async () => {
  const refs: WeakRef<object>[] = [];
  for (let index = 0; index < 40; index++) refs.push(foldAndDispose());
  // Let the clients' own microtasks run out, then collect.
  for (let round = 0; round < 3; round++) {
    // fixed-wait: Bun GC needs a macrotask between collections.
    await new Promise((resolve) => setTimeout(resolve, 10));
    Bun.gc(true);
  }
  const alive = refs.filter((ref) => ref.deref() !== undefined).length;
  // A conservative stack scan may pin the newest one or two; every one of the forty stayed before the fix.
  expect(alive).toBeLessThanOrEqual(2);
});
