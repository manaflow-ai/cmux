import { expect, test } from "bun:test";
import type { AcpmuxRow } from "../model";
import { AGENT_MESSAGE_GROUP } from "../model";
import { foldAgentMessageRows, newAgentMessageFoldCache } from "./agentMessageFolding";

const received = (id: string): AcpmuxRow => ({
  id,
  version: 1,
  at: 0,
  kind: "user",
  text: id,
  incoming: { kind: "message", message: { name: `lane-${id}`, text: id, raw: id } },
});
const prompt = (id: string): AcpmuxRow => ({ id, version: 1, at: 0, kind: "user", text: id });

test("folds only runs of three or more received messages and keeps the original rows", () => {
  const rows = [
    received("a"),
    received("b"),
    received("c"),
    prompt("you"),
    received("d"),
    received("e"),
  ];
  const folded = foldAgentMessageRows(rows, new Set(), newAgentMessageFoldCache());
  expect(folded.map((row) => row.id)).toEqual(["agent-message-group:a", "you", "d", "e"]);
  expect(folded[0]?.kind).toBe(AGENT_MESSAGE_GROUP);
  expect(folded[0]?.agentMessageGroup?.rows).toEqual(rows.slice(0, 3));
});

test("opening a group restores its one-line child rows and closing it returns one row", () => {
  const rows = [received("a"), received("b"), received("c")];
  const cache = newAgentMessageFoldCache();
  const closed = foldAgentMessageRows(rows, new Set(), cache);
  const open = foldAgentMessageRows(rows, new Set([closed[0]!.id]), cache);
  expect(open.map((row) => row.id)).toEqual([closed[0]!.id, "a", "b", "c"]);
  expect(open[0]?.agentMessageGroup?.expanded).toBe(true);
});

test("a streaming tail updates in place without reading or copying a 100k-row prefix", () => {
  const prefix = Array.from({ length: 100_000 }, (_, index) => prompt(`p-${index}`));
  const first = [...prefix, received("a")];
  const cache = newAgentMessageFoldCache();
  const expanded = new Set<string>();
  const before = foldAgentMessageRows(first, expanded, cache);
  let reads = 0;
  const updated = new Proxy([...prefix, { ...received("a"), version: 2 }], {
    get(target, property, receiver) {
      if (typeof property === "string" && /^\d+$/.test(property)) reads += 1;
      return Reflect.get(target, property, receiver);
    },
  });
  const after = foldAgentMessageRows(updated, expanded, cache, updated.length - 1);
  expect(after.length).toBe(before.length);
  expect(after).toBe(before);
  expect(after.at(-1)?.version).toBe(2);
  expect(reads).toBeLessThan(8);
});

test("a missing change boundary invalidates the whole projection when an earlier row changed", () => {
  const rows = [received("a"), prompt("you"), received("b")];
  const cache = newAgentMessageFoldCache();
  foldAgentMessageRows(rows, new Set(), cache);
  const updated = [{ ...rows[0]!, version: 2 }, rows[1]!, { ...rows[2]!, version: 2 }];
  const folded = foldAgentMessageRows(updated, new Set(), cache);
  expect(folded.map((row) => row.version)).toEqual([2, 1, 2]);
});

test("an explicit earlier boundary updates one row without rebuilding the stable prefix", () => {
  const rows = Array.from({ length: 100_000 }, (_, index) => prompt(`p-${index}`));
  const cache = newAgentMessageFoldCache();
  const expanded = new Set<string>();
  const before = foldAgentMessageRows(rows, expanded, cache);
  const updated = rows.slice();
  updated[42] = { ...updated[42]!, version: 2 };
  const after = foldAgentMessageRows(updated, expanded, cache, 42);
  expect(after).toBe(before);
  expect(after[42]?.version).toBe(2);
});

test("a streamed child in a closed group updates its preview without regrouping", () => {
  const rows = [received("a"), received("b"), received("c")];
  const cache = newAgentMessageFoldCache();
  const expanded = new Set<string>();
  const before = foldAgentMessageRows(rows, expanded, cache);
  const incoming = rows[2]!.incoming!;
  if (incoming.kind !== "message") throw new Error("test fixture is not a message");
  const updated = [
    ...rows.slice(0, 2),
    { ...rows[2]!, version: 2, text: "c2", incoming: { ...incoming, message: { ...incoming.message, text: "c2" } } },
  ];
  const after = foldAgentMessageRows(updated, expanded, cache, 2);
  expect(after).toBe(before);
  expect(after[0]?.text).toBe("c2");
  expect(after[0]?.agentMessageGroup?.rows[2]?.version).toBe(2);
});
