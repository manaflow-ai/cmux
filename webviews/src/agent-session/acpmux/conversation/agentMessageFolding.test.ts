import { expect, test } from "bun:test";
import { AGENT_MESSAGE_GROUP, type AcpmuxRow } from "../model";
import { foldAgentMessageRows, newAgentMessageFoldCache } from "./agentMessageFolding";
import { noteRowsChange, rowsChangeFrom } from "./rowChanges";
const received = (id: string, version = 1): AcpmuxRow => ({
  id,
  version,
  at: 0,
  kind: "user",
  text: id,
  incoming: { kind: "message", message: { name: `lane-${id}`, text: `${id}-${version}`, raw: id } },
});
const prompt = (id: string): AcpmuxRow => ({ id, version: 1, at: 0, kind: "user", text: id });
const sent = (id: string, count = 1): AcpmuxRow => ({
  id,
  version: 1,
  at: 0,
  kind: "activity",
  items: Array.from({ length: count }, (_, index) => ({
    kind: "tool",
    text: "",
    tool: {
      id: `${id}-${index}`,
      title: "SendMessage",
      kind: "other",
      status: "completed",
      inputSummary: JSON.stringify({ to: `lane-${index}`, message: id }),
    },
  })),
});
const expanded = new Set<string>();

test("folds received and sent runs of 3+, ends at a user turn, and keeps original children", () => {
  const rows = [received("a"), received("b"), received("c"), prompt("you"), received("d"), received("e"), sent("s", 3)];
  const cache = newAgentMessageFoldCache();
  const folded = foldAgentMessageRows(rows, expanded, cache);
  expect(folded.map((row) => row.id)).toEqual(["agent-message-group:a", "you", "d", "e", "agent-message-group:s"]);
  expect(folded[0]?.kind).toBe(AGENT_MESSAGE_GROUP);
  expect(folded[0]?.agentMessageGroup).toMatchObject({
    count: 3,
    names: ["lane-a", "lane-b", "lane-c"],
    direction: "received",
  });
  expect(folded.at(-1)?.agentMessageGroup).toMatchObject({ count: 3, direction: "sent" });
  const open = foldAgentMessageRows(rows, new Set([folded[0]!.id, folded.at(-1)!.id]), cache);
  expect(open.slice(1, 4)).toEqual(rows.slice(0, 3));
  expect(open.at(-1)).toBe(rows.at(-1));
});

test("100k stable rows plus a streaming row never read or copy the prefix, and retain the previous snapshot", () => {
  const cache = newAgentMessageFoldCache();
  let source: AcpmuxRow[] = [...Array.from({ length: 100_000 }, (_, index) => prompt(`p-${index}`)), received("tail")];
  let previous = foldAgentMessageRows(source, expanded, cache);
  for (let version = 2; version < 12; version += 1) {
    const tail = received("tail", version);
    let reads = 0;
    const next = new Proxy(
      Array.from({ length: source.length }, () => tail),
      {
        get(target, key, receiver) {
          if (typeof key === "string" && /^\d+$/.test(key)) {
            reads += 1;
            if (+key < 100_000) throw new Error("stable prefix read");
            return tail;
          }
          if (key === "slice" || key === Symbol.iterator) throw new Error("full prefix copy");
          return Reflect.get(target, key, receiver);
        },
      },
    );
    noteRowsChange(source, next, 100_000);
    const folded = foldAgentMessageRows(next, expanded, cache);
    expect(folded).not.toBe(previous);
    expect(previous.at(-1)?.version).toBe(version - 1);
    expect(folded.at(-1)).toBe(tail);
    expect(rowsChangeFrom(folded, previous)).toBe(100_000);
    expect(reads).toBeLessThan(20);
    previous = folded;
    source = next;
  }
});

test("an earlier edit plus a tail edit updates both, with or without a supplied boundary", () => {
  for (const supplied of [true, false]) {
    const source = [received("a"), received("b"), received("c"), prompt("you"), received("tail")];
    const cache = newAgentMessageFoldCache();
    const previous = foldAgentMessageRows(source, expanded, cache);
    const next = [received("a", 2), ...source.slice(1, -1), received("tail", 2)];
    if (supplied) noteRowsChange(source, next, 0);
    const folded = foldAgentMessageRows(next, expanded, cache);
    expect(folded[0]?.version).toBeGreaterThan(previous[0]!.version);
    expect(folded.at(-1)?.version).toBe(2);
    expect(previous.at(-1)?.version).toBe(1);
    const open = foldAgentMessageRows(next, new Set([folded[0]!.id]), cache);
    expect(open[1]).toBe(next[0]);
  }
});

test("structural changes, skipped boundaries and new senders invalidate membership", () => {
  const cache = newAgentMessageFoldCache();
  const rows = [received("a"), received("b"), received("c")];
  foldAgentMessageRows(rows, expanded, cache);
  const next = [rows[0]!, prompt("user"), rows[2]!];
  noteRowsChange(rows, next, 1);
  expect(foldAgentMessageRows(next, expanded, cache)).toEqual(next);
  const arrived = [...rows, received("d")];
  expect(foldAgentMessageRows(arrived, expanded, cache)[0]?.agentMessageGroup?.count).toBe(4);
});

test("producer boundaries include coalesced earlier edits and invalidate reordered history", async () => {
  const { OrderedRows } = await import("../direct");
  const rows = new OrderedRows();
  for (let index = 0; index < 8; index += 1) {
    rows.current = index + 1;
    rows.set(`p${index}`, prompt(`p${index}`));
  }
  const first = rows.sorted();
  rows.set("p6", { ...first[6]!, version: 2 });
  rows.set("p2", { ...first[2]!, version: 2 });
  const second = rows.sorted();
  expect(rowsChangeFrom(second, first)).toBe(2);
  rows.current = 0;
  rows.set("older", prompt("older"));
  const older = rows.sorted();
  expect(rowsChangeFrom(older, second)).toBe(0);
  expect(older[0]?.id).toBe("older");
});

test("turn projection publishes a safe output boundary for token and earlier-row revisions", async () => {
  const { turnViewFrom } = await import("./turns");
  const source = [prompt("u1"), received("a"), prompt("u2"), received("b"), prompt("u3"), received("c")];
  const before = turnViewFrom(source, expanded);
  for (const index of [source.length - 1, 1]) {
    const next = source.slice();
    next[index] = { ...next[index]!, version: 2 };
    noteRowsChange(source, next, index);
    const after = turnViewFrom(next, expanded, {}, before);
    const from = rowsChangeFrom(after.rows, before.rows)!;
    expect(from).toBeGreaterThanOrEqual(0);
    expect(after.rows.slice(0, from)).toEqual(before.rows.slice(0, from));
    expect(after.rows.some((row) => row.id === next[index]!.id && row.version === 2)).toBe(true);
  }
});
