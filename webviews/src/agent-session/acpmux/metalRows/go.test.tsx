// l10n-allow-file: test fixtures.
import { afterEach, expect, test } from "bun:test";
import {
  metalRowsHarness,
  type HarnessOptions,
  type MetalRowsHarness,
} from "../../../../test/support/metalRowsHarness";
import { noteUnreadCount, noteUnreadNews, resetUnreadForTest } from "../conversation/unreadState";
import { SINCE_DIVIDER, type AcpmuxRow } from "../model";
import { SimBuilder } from "../sim/script";

let open: MetalRowsHarness | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
  resetUnreadForTest();
});

const row = (id: string, kind: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: 1_000,
  ...fields,
});
const prompt = (id: string) => row(id, "user", { text: "Water the beds." });
const reply = (id: string) => row(id, "assistant", { text: "The beds are wet." });

/** A turn that ran two commands, over; its calls are folded into its header. */
async function chat(options?: HarnessOptions) {
  const b = new SimBuilder("go", "a chat to go to a row of").prompt("Water the ferns.");
  b.tool("fill can", { output: "full" }).tool("pour can", { output: "empty" }).say("The ferns are wet.");
  const scenario = b.turnEnd().build();
  open = await metalRowsHarness(scenario, options);
  const rows = () => open!.at(scenario.steps.length - 1);
  return { rows, head: (await rows()).find(({ k }) => k === "head")! };
}

test("a row the page brings into view is named once, with the rows that its fold hid", async () => {
  const { rows, head } = await chat();
  await open!.press(head.id);
  const { id } = open!.rows().find(({ kind }) => kind === "activity")!;
  await open!.press(head.id);
  const drawn = () => open!.app.rows.filter((one) => (one.row ?? one.id) === id);
  expect(drawn()).toEqual([]);

  const [went] = await open!.reveal(id, { fold: head.id });
  expect(went!.go).toEqual({ row: id });
  expect(went!.rows.filter((one) => (one.row ?? one.id) === id)).toEqual(drawn());
  expect(drawn().length).toBeGreaterThan(0);

  // The chat goes on, the page lets go of it, and another list starts.
  await rows();
  await open!.reveal(undefined);
  expect(open!.app.went).toHaveLength(1);
  // One that is not in the chat, let go of before it came.
  await open!.reveal("not-here");
  await open!.reveal(undefined);
  expect(open!.app.went).toHaveLength(1);
});

test("the row is named again to an app that lost the list it was in", async () => {
  const { head } = await chat();
  let lost = 0;
  open!.app.reads = (batch) => (batch.go && lost++ === 0 ? "lost" : undefined);
  const went = await open!.reveal(head.id);
  expect(went.map(({ go }) => go)).toEqual([{ row: head.id }]);
  expect(lost).toBe(2);
});

test("a busy page names the row once the whole chat is there", async () => {
  const { rows, head } = await chat({ busy: true });
  await open!.reveal(head.id);
  while (!open!.app.went.length) await rows();
  const { go, rows: had } = open!.app.went[0]!;
  expect(go).toEqual({ row: head.id });
  expect(had.map(({ id }) => id)).toEqual(open!.app.rows.map(({ id }) => id));
});

test("a chat opened with news goes to the line over them, or the header it is in", async () => {
  let rows: AcpmuxRow[] = [];
  const line = row("since", SINCE_DIVIDER, { since: { key: "left-1", seq: 1, turns: 1 } });
  const head = row("worked-1", "worked", { durationMs: 5_000, foldOpen: false });
  const scenario = new SimBuilder("news", "a chat that went on").prompt("Water the beds.").build();
  open = await metalRowsHarness(scenario, { markdown: true, rows: () => rows });
  noteUnreadNews("left-1", true);
  noteUnreadCount("left-1", 3);
  const lands = async (...next: AcpmuxRow[]) => {
    rows = next;
    await open!.reveal(undefined);
    const went = await open!.reveal("since", { land: true });
    const { go, rows: had } = went.at(-1)!;
    return [go, had.find(({ id }) => "row" in go && id === go.row)];
  };
  expect(await lands(prompt("p1"), reply("a1"), line, reply("a2"))).toEqual([
    { row: "since:new", land: true },
    expect.objectContaining({ look: "new" }),
  ]);
  expect(await lands(prompt("p1"), reply("a1"), line, head, reply("a2"))).toEqual([
    { row: "worked-1", land: true },
    expect.objectContaining({ k: "head", news: { label: "3 new messages", word: "New" } }),
  ]);
});
