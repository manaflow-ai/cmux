// l10n-allow-file: test fixtures.
import { afterEach, expect, test } from "bun:test";
import { metalRowsHarness, type MetalRowsHarness } from "../../../../test/support/metalRowsHarness";
import { noteUnreadCount, noteUnreadNews, readUnread, resetUnreadForTest } from "../conversation/unreadState";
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
const day = row("day", "date", { at: 1_700_000_000_000 });
const line = (fields: Partial<NonNullable<AcpmuxRow["since"]>> = {}) =>
  row("since", SINCE_DIVIDER, { since: { key: "left-1", seq: 1, turns: 1, ...fields } });

/** The app's rows of any chat it is given, once the transcript found `count` new messages in it. */
async function chat() {
  let rows: AcpmuxRow[] = [prompt("p1"), reply("a1"), line(), reply("a2")];
  const scenario = new SimBuilder("news", "a chat that went on").prompt("Water the beds.").build();
  open = await metalRowsHarness(scenario, { markdown: true, rows: () => rows });
  noteUnreadNews("left-1", true);
  noteUnreadCount("left-1", 3);
  return async (...next: AcpmuxRow[]) => {
    if (next.length) rows = next;
    const app = await open!.at(scenario.steps.length - 1);
    const at = app.findIndex(({ look }) => look === "new");
    return { app, note: app[at], under: app[at + 1] };
  };
}

test("the line over what is new stands in its gap, under a message of the person's as a part of it", async () => {
  const shown = await chat();
  const { note, under } = await shown();
  const said = { k: "note", look: "new", quiet: true, label: "3 new messages", word: "New" };
  expect(note).toMatchObject({ ...said, above: under!.above! / 2 - 8 });
  expect(note).not.toHaveProperty("trailing");
  expect((await shown(prompt("p1"), line(), reply("a1"))).note).toMatchObject({ ...said, trailing: true });

  // A date shares the gap with it: each has its half.
  const both = await shown(reply("a1"), day, line(), reply("a2"));
  const gap = both.under!.above!;
  expect(both.note!.above).toBe((gap * 3) / 4 - 8);
  expect(both.app.find(({ id }) => id === "day")!.above).toBe(gap / 4 - 8);
  // And has it alone once the line went.
  const alone = await shown(reply("a1"), day, reply("a2"));
  expect([alone.note, alone.app.find(({ id }) => id === "day")!.above]).toEqual([undefined, gap / 2 - 8]);
});

test("over a turn's header it is the header's own rule and words, and over a recap it is over its card", async () => {
  const shown = await chat();
  const head = row("worked-1", "worked", { durationMs: 5_000, foldOpen: false });
  const news = { label: "3 new messages", word: "New" };
  for (const over of [[line()], [line(), day]]) {
    const { app, note } = await shown(reply("a1"), ...over, head, reply("a2"));
    expect(note).toBeUndefined();
    expect(app.find(({ k }) => k === "head")).toMatchObject({ id: "worked-1", news });
  }
  const recap = { key: "recap-1", text: "- The beds are wet.\n- The moss is not." } as NonNullable<
    AcpmuxRow["since"]
  >["recap"];
  const { note, under, app } = await shown(reply("a1"), line({ recap }), head, reply("a2"));
  expect(app.find(({ k }) => k === "head")).not.toHaveProperty("news");
  expect(under).toMatchObject({ k: "note", label: "The beds are wet." });
  expect(note!.above).toBe(under!.above! - 20);
});

test("it goes once it was on the app's screen and the reader went to the chat's end", async () => {
  const shown = await chat();
  document.documentElement.dataset.metalTranscript = "solo";
  await open!.following(false);
  await open!.following(true);
  // Never seen.
  expect((await shown()).note).toBeDefined();
  await open!.following(false);
  await open!.say({ unread: "in" });
  expect(readUnread()).toMatchObject({ mark: "left-1", side: "in", seen: true, read: false });
  await open!.say({ unread: "above" });
  await open!.following(true);
  expect((await shown()).note).toBeUndefined();
});

test("one over rows that were on screen all along is not shown before the app says where it is", async () => {
  const shown = await chat();
  expect((await shown(reply("a1"), line({ inPlace: true }), reply("a2"))).note).toBeUndefined();
  await open!.say({ unread: "above" });
  expect((await shown()).note).toMatchObject({ look: "new" });
});
