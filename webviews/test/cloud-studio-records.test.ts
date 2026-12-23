// l10n-allow-file: test fixtures.
// The Cloud chat draws with the local chat's client and transcript, over its log as acpmux records.
import { expect, test } from "bun:test";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { CloudRecords, diffFiles, extendsLog } from "../src/pages/cloud-studio/cloudRecords";
import { EMPTY, mergeState, shownRows, type StudioRow } from "../src/pages/cloud-studio/state";
import { importWithDom } from "./support/importWithDom";

const { AcpmuxDirectClient } = await importWithDom(() => import("../src/agent-session/acpmux/direct"));

const row = (seq: number, kind: string, fields: Partial<StudioRow> = {}): StudioRow => ({
  seq,
  at: 1_000 * seq,
  kind,
  turn: "t1",
  id: "",
  label: "",
  text: "",
  choices: [],
  ...fields,
});

const updates = (rows: StudioRow[]) =>
  new CloudRecords()
    .take(rows)
    .map((record) => record.msg.params?.update ?? { sessionUpdate: record.kind, ...record.msg });

test("a turn folds into the local chat's own rows", () => {
  let shown: AcpmuxSnapshot | undefined;
  const client = AcpmuxDirectClient.fed("cloud-chat", (snapshot) => (shown = snapshot));
  const records = new CloudRecords();
  client.feed(
    records.take([
      row(1, "user", { id: "t1", text: "Fix the parser" }),
      row(2, "started"),
      row(3, "text", { text: "One " }),
    ]),
    "snapshot",
  );
  expect(shown?.isWorking).toBe(true);
  client.feed(records.take([row(4, "text", { text: "**fix**." }), row(5, "completed")]), "live");
  const words = (shown?.rows ?? []).map((item) => item.text ?? "").join("|");
  expect(words).toContain("Fix the parser");
  expect(words).toContain("One **fix**.");
  expect(shown?.isWorking).toBe(false);
  client.dispose();
});

test("a result ends its turn's open tool, and its command is the tool's", () => {
  const [start, end] = updates([
    row(1, "tool", { label: "Terminal", text: "ls" }),
    row(2, "result", { label: "Terminal", text: "a.ts" }),
  ]);
  expect(start).toMatchObject({
    kind: "execute",
    status: "in_progress",
    rawInput: { command: "ls" },
  });
  expect(end).toMatchObject({ toolCallId: start.toolCallId, status: "completed" });
});

test("a tool that logs no result never outlives its turn", () => {
  const all = updates([row(1, "tool", { label: "Editing files" }), row(2, "failed", { text: "Out of memory" })]);
  expect(all.map((item) => item.status)).toEqual(["in_progress", "completed", "failed"]);
  expect(all[2]).toMatchObject({ sessionUpdate: "turn_result", errorText: "Out of memory" });
});

test("a diff shows both sides, and a turn's closing review of the same edits is not drawn again", () => {
  const hunk = "@@ -1,2 +1,2 @@\n-old\n+new\n same\n";
  expect(diffFiles("a.ts", hunk)).toEqual([
    { type: "diff", path: "a.ts", oldText: "old\nsame\n", newText: "new\nsame\n" },
  ]);
  const review = `diff --git a/a.ts b/a.ts\n--- a/a.ts\n+++ b/a.ts\n${hunk}`;
  expect(diffFiles("Review changes", review)[0]).toMatchObject({
    path: "a.ts",
    newText: "new\nsame\n",
  });
  expect(
    updates([row(1, "diff", { label: "a.ts", text: hunk }), row(2, "diff", { label: "Review changes", text: review })]),
  ).toHaveLength(1);
  expect(updates([row(1, "diff", { label: "Review changes", text: review })])).toHaveLength(1);
});

test("a message on its way is drawn once, and gives its place to the log's row", () => {
  const sending = shownRows({ rows: [row(1, "text")], pending: { id: "p", text: "Next" } });
  expect(sending.map((item) => item.text)).toEqual(["", "Next"]);
  const logged = [row(1, "text"), row(2, "user", { id: "p", text: "Next" })];
  expect(shownRows({ rows: logged, pending: { id: "p", text: "Next" } })).toBe(logged);
  expect(extendsLog(sending, logged)).toBe(true);
  // Another row took the seq the drawn message held: the log is folded again.
  expect(extendsLog(sending, [row(1, "text"), row(2, "notice"), row(3, "user", { id: "p" })])).toBe(false);
});

test("a publish of only new rows joins the log the page holds", () => {
  const held = { ...EMPTY, rows: [row(1, "user"), row(2, "text")] };
  expect(
    mergeState(held, { ...EMPTY, after: 1, rows: [row(2, "text"), row(3, "text")] }).rows.map((item) => item.seq),
  ).toEqual([1, 2, 3]);
  expect(mergeState(held, { ...EMPTY, rows: [row(9, "user")] }).rows.map((item) => item.seq)).toEqual([9]);
});
