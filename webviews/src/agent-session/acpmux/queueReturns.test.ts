import { expect, test } from "bun:test";
import { QueueReturns } from "./composerRestore";

test("late removals wait for their chat and return exactly once in order", () => {
  const returns = new QueueReturns();
  const other: string[] = [];
  const here: string[] = [];
  const chip = { id: "img", kind: "image" as const, name: "a.png", size: 4, mimeType: "image/png", data: "abcd" };
  const items = [
    { text: "one", attachments: [chip] },
    { text: "one", attachments: [] },
  ];
  returns.show("other", (rows) => other.push(...rows.map((row) => row.text)));
  returns.put("chat", items);
  expect(other).toEqual([]);
  expect(returns.pending).toBe(true);
  returns.detach();
  returns.put("chat", [{ text: "two", attachments: [] }]);
  returns.show("chat", (rows) => {
    expect(rows[0]?.attachments).toEqual([chip]);
    here.push(...rows.map((row) => row.text));
  });
  expect(returns.pending).toBe(false);
  returns.detach();
  returns.show("chat", (rows) => here.push(...rows.map((row) => row.text)));
  returns.put("chat", [{ text: "three", attachments: [] }]);
  expect(here).toEqual(["one", "one", "two", "three"]);
});

test("a separate pane with the same chat ID cannot consume a pending return", () => {
  const first = new QueueReturns();
  const second = new QueueReturns();
  first.put("chat", [{ text: "waiting", attachments: [] }]);
  const seen: string[] = [];
  second.show("chat", (rows) => seen.push(...rows.map((row) => row.text)));
  expect(seen).toEqual([]);
  expect(first.pending).toBe(true);
});
