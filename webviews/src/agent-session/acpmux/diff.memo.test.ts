// A live turn's edited files are read again on every record that lands in the turn (EditedFilesCard,
// App's last edited turn). Each edit is diffed once while its change is the same object, not once per
// tool call: a 50-call burst with 13 edits spent 43 ms in myers before (bench/tool-call-burst.bench.ts).
import { expect, spyOn, test } from "bun:test";
import type { AcpmuxActivity } from "./model";
import { toolFiles } from "./diff";

type Tool = NonNullable<AcpmuxActivity["tool"]>;

const edit = (id: string, path: string, oldText: string, newText: string) =>
  ({
    id,
    kind: "edit",
    status: "completed",
    title: `Edit ${path}`,
    diffs: [{ path, oldText, newText }],
  }) as unknown as Tool;

test("an unchanged edit is diffed once, however often its turn is read", () => {
  const first = edit("t1", "/p/a.ts", "a\nb\nc\n", "a\nB\nc\n");
  const second = edit("t2", "/p/b.ts", "x\n", "y\n");
  const before = toolFiles([first]);
  const after = toolFiles([first, second]);
  // The same change: the same edit object, its hunks not built again.
  expect(after.find((file) => file.path === "/p/a.ts")!.edits[0]).toBe(before[0]!.edits[0]!);
  expect(after.find((file) => file.path === "/p/a.ts")!.additions).toBe(1);
  expect(after.find((file) => file.path === "/p/a.ts")!.deletions).toBe(1);
  // A record that changes a call builds a new change, which is diffed anew.
  const changed = edit("t1", "/p/a.ts", "a\nb\nc\n", "a\nB\nC\n");
  const again = toolFiles([changed]);
  expect(again[0]!.edits[0]).not.toBe(before[0]!.edits[0]!);
  expect(again[0]!.additions).toBe(2);
});

test("large insertions and deletions keep context and counts without copying a diff trace", () => {
  const block = Array.from({ length: 1000 }, (_, i) => `line ${i}\r\n`).join("");
  const short = "before\nafter\n";
  const long = `before\n${block}after\n`;
  const tools = [edit("a", "/p/add.ts", short, long), edit("b", "/p/remove.ts", long, short)];

  // Count copied search frontiers instead of timing the test on a shared runner.
  const copies = spyOn(Int32Array.prototype, "slice");
  try {
    const files = toolFiles(tools);
    expect(files.map(({ additions, deletions }) => [additions, deletions])).toEqual([
      [1000, 0],
      [0, 1000],
    ]);
    const added = files[0]!.edits[0]!.hunks[0]!.lines;
    const removed = files[1]!.edits[0]!.hunks[0]!.lines;
    expect(added[1]).toEqual({ type: "add", text: "line 0", newLine: 2 });
    expect(removed[1000]).toEqual({ type: "del", text: "line 999", oldLine: 1001 });
    expect(added.at(-1)).toEqual({ type: "context", text: "after", oldLine: 2, newLine: 1002 });
    expect(removed.at(-1)).toEqual({ type: "context", text: "after", oldLine: 1002, newLine: 2 });
    expect(copies.mock.calls.length).toBe(0);
  } finally {
    copies.mockRestore();
  }
});
