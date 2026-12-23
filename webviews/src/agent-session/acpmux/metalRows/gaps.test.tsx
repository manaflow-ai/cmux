// l10n-allow-file: test fixtures.
import { afterEach, expect, test } from "bun:test";
import type { ReactNode } from "react";
import { metalRowsHarness, type MetalRowsHarness } from "../../../../test/support/metalRowsHarness";
import { TurnActionsContext } from "../conversation/turnActions";
import { layoutConversation, type AcpmuxRow } from "../model";
import { SimBuilder } from "../sim/script";
import type { MetalRow } from "./schema";

let open: MetalRowsHarness | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});

const row = (id: string, kind: string, fields: Partial<AcpmuxRow> = {}): AcpmuxRow => ({
  id,
  kind,
  version: 1,
  at: 0,
  ...fields,
});
const prompt = (id: string) => row(id, "user", { text: "Water the beds." });
const reply = (id: string) => row(id, "assistant", { text: "The beds are wet." });
const footer = (id: string, fields: Partial<AcpmuxRow> = {}) =>
  row(id, "turnSummary", { status: "completed", durationMs: 5_000, ...fields });
const buttons = { text: "The beds are wet." };
const worked = (id: string) => row(`worked-${id}`, "worked", { durationMs: 5_000, foldOpen: false });
const run = (id: string, fields: Partial<AcpmuxRow> = {}) => {
  const tool = { id: `call-${id}`, title: "ls beds", kind: "execute", status: "completed" };
  return row(id, "activity", { items: [{ kind: "tool", text: "ls beds", tool }], ...fields } as Partial<AcpmuxRow>);
};
const edits = (id: string) => {
  const tool = { id: `call-${id}`, title: "Edit beds.txt", kind: "edit", status: "completed" };
  const changed = {
    ...tool,
    content: [{ type: "diff", path: "/garden/beds.txt", oldText: "dry\n", newText: "wet\n" }],
  };
  return row(id, "activity", { items: [{ kind: "tool", text: "Edit", tool: changed }] } as Partial<AcpmuxRow>);
};
const notice = (id: string) =>
  row(id, "user", { text: "The pump stopped", incoming: { kind: "notice", text: "The pump stopped" } });
const message = (id: string) => {
  const words = { name: "shed", text: "The pump is off.", raw: "The pump is off." };
  return row(id, "user", { text: words.text, incoming: { kind: "message", message: words } });
};
const hidden = (id: string) => row(id, "user", { incoming: { kind: "hidden" } });

const EXPIRED: Partial<AcpmuxRow> = {
  status: "failed",
  error: "The tap is shut.",
  recovered: true,
  toolCount: 0,
};

const CHAT: AcpmuxRow[] = [
  prompt("p1"),
  worked("p1"),
  run("r1"),
  reply("a1"),
  footer("f1", buttons),
  notice("n1"),
  reply("a2"),
  footer("f2", buttons),
  prompt("p2"),
  worked("p2"),
  run("r2"),
  edits("e2"),
  reply("a3"),
  footer("f3"),
  run("r3", { inBackground: "pump" }),
  reply("a4"),
  footer("f4", buttons),
  hidden("h1"),
  worked("h1"),
  message("m1"),
  worked("m1"),
  message("m2"),
  run("r4"),
  footer("f5", { status: "failed", error: "The tap is shut." }),
  prompt("p3"),
  worked("p3"),
  footer("f6", EXPIRED),
  prompt("p4"),
  worked("p4"),
  // Its card is gone and its Retry is not: it has a line, which the transcript is laid out without.
  footer("f7", { ...EXPIRED, retryable: true, retryRowId: "p4" }),
  worked("p5"),
  run("r5"),
  row("live", "thinking", { below: true }),
];
/// Past the rows a change can move.
const FAR: AcpmuxRow[] = [prompt("q1"), reply("b1"), footer("g1", buttons), prompt("q2"), run("s1"), reply("b2")];

/// The gap over each row, and the room under the last: what the app was sent, and what the transcript is laid out with.
const sent = (rows: readonly AcpmuxRow[], app: readonly MetalRow[]) => [
  ...rows.map(({ id }) => [id, app.find((one) => (one.row ?? one.id) === id)?.above]),
  ["end", app.at(-1)?.above],
];
function laid(rows: readonly AcpmuxRow[]) {
  const { gaps, heights, tailGap } = layoutConversation(rows, 720);
  const first = heights.findIndex((height) => height > 0);
  return [...rows.map(({ id }, at) => [id, heights[at]! > 0 && at > first ? gaps![at] : undefined]), ["end", tailGap]];
}

test("each row comes with the gap React has over it, and again when a row over it goes, comes or changes", async () => {
  let rows = [...CHAT, ...FAR];
  const scenario = new SimBuilder("gaps", "a chat of every kind of row").prompt("Water the beds.").build();
  const retryFailed = () => Promise.resolve(undefined);
  const around = (transcript: ReactNode) => (
    <TurnActionsContext.Provider value={{ retryFailed }}>{transcript}</TurnActionsContext.Provider>
  );
  open = await metalRowsHarness(scenario, { rows: () => rows, markdown: true, around });
  const change = async (next: AcpmuxRow[]) => {
    rows = next;
    const app = await open!.at(scenario.steps.length - 1, 12);
    expect(sent(rows, app)).toEqual(laid(rows));
    return app;
  };
  const app = await change(rows);
  // The rows a transcript row makes after its first have none.
  for (const one of app) if (one.row && one.above !== undefined) expect(app.find((up) => up.row === one.row)).toBe(one);
  expect(new Set(app.map(({ above }) => above)).size).toBeGreaterThan(5);
  expect(app.find(({ id }) => id === "f7")).toMatchObject({ k: "footer", buttons: [{}] });

  const without = (...gone: string[]) => rows.filter(({ id }) => !gone.includes(id));
  const far = () => open!.app.rows.filter(({ id }) => FAR.some((one) => one.id === id)).map(({ v }) => v);
  const versions = far();
  // The rows under one that went: a reply where its footer was, a message where a closed turn was.
  await change(without("f1", "worked-m1", "n1"));
  // One that draws nothing at rest now, and one that does.
  const now = { f2: footer("f2"), f3: footer("f3", buttons) } as Record<string, AcpmuxRow>;
  await change(rows.map((one) => now[one.id] ?? one));
  // New ones in the middle.
  const at = rows.findIndex(({ id }) => id === "p3");
  const added = [message("m3"), run("r6"), reply("a5"), edits("e3")];
  await change([...rows.slice(0, at), ...added, ...rows.slice(at)]);
  expect(far()).toEqual(versions);

  // The last rows went: the room under the chat is another, and the first row has no gap.
  await change(without(...FAR.map(({ id }) => id)));
  await change(rows.slice(2, -1));
});

test("the empty line at the head of a turn that the agent starts by itself keeps its room, over the line under it", async () => {
  const head = [prompt("p1"), reply("a1"), footer("f1", buttons), row("typing", "typing")];
  let rows = head;
  const scenario = new SimBuilder("starts-alone", "a turn with no prompt").prompt("Water the beds.").build();
  open = await metalRowsHarness(scenario, { rows: () => rows, markdown: true });
  for (const under of [undefined, row("live", "thinking", { below: true })]) {
    rows = under ? [...head, under] : head;
    const app = await open.at(scenario.steps.length - 1, 12);
    const { gaps, heights, tailGap } = layoutConversation(rows, 720);
    const typing = gaps![3]! + heights[3]!;
    expect(typing).toBeGreaterThan(0);
    const [last, end] = app.slice(-2);
    expect(end).toMatchObject({ k: "end", above: under ? tailGap : typing + tailGap! });
    if (under) expect(last).toMatchObject({ id: "live", above: typing + gaps![4]! });
  }
});

test("a row of a chat that streams keeps its gap, and the words that come cost it nothing", async () => {
  const b = new SimBuilder("gaps-stream", "a reply that streams").prompt("Water the beds.");
  const scenario = b.say("One two three four five six seven eight.", { chunks: 4 }).turnEnd().build();
  open = await metalRowsHarness(scenario, { markdown: true });
  for (let step = 0; step < scenario.steps.length; step += 1) {
    const had = open.app.batches.length;
    const app = await open.at(step);
    if (!open.rows().length) continue;
    expect(sent(open.rows(), app)).toEqual(laid(open.rows()));
    const ops = open.app.batches.slice(had).flatMap((batch) => batch.ops);
    if (ops.some(({ op }) => op === "md")) expect(ops.filter(({ op }) => op === "splice")).toEqual([]);
  }
});

test("what stands under a message says how far under it, and whether the row under it makes room for it", async () => {
  const text = "Water the beds.";
  const waiting = { steer: "waiting", steerPromptId: "s-1" } as const;
  const from = { promptId: "s", harness: "claude", label: "Shed desk", sessionId: "s-1", confirmed: false };
  let rows = [
    row("cli", "user", { text, viaCli: "gate", agentText: { from: "Fern" }, status: "Starting" }),
    row("desk", "user", { text, viaCli: "gate", sentFrom: from, status: "Starting" } as Partial<AcpmuxRow>),
    row("refused", "user", { text, failed: true, error: "The tap is shut.", viaCli: "gate" }),
    row("waits", "user", { text, ...waiting, viaCli: "gate" }),
    row("picture", "user", { ...waiting, images: [{ id: "bed-1", width: 20, height: 20 }] } as Partial<AcpmuxRow>),
  ];
  const scenario = new SimBuilder("under", "messages with notes").prompt(text).build();
  open = await metalRowsHarness(scenario, { rows: () => rows, markdown: true });
  const app = await open.at(scenario.steps.length - 1, 12);
  const under = (id: string) =>
    app
      .filter((one) => one.row === id)
      .map(({ k, label, above, quiet, trailing }) => [`${k}${trailing ? "" : "!"}: ${label}`, above, quiet]);
  const cli = "note: you · via CLI on gate";
  expect(under("cli")).toEqual([
    [cli, 4, undefined],
    ["note: Part of this reads as Fern's message, pasted in", 4, undefined],
    ["note: Starting", 4, undefined],
  ]);
  expect(under("desk")).toEqual([
    ["note: Shed desk gate self-reported", 4, undefined],
    ["note: Starting", 4, undefined],
  ]);
  expect(under("refused")).toEqual([
    ["error: The tap is shut.", 4, undefined],
    [cli, 4, undefined],
  ]);
  expect(under("waits")).toEqual([
    [cli, 4, undefined],
    ["note: Send now", 8, true],
  ]);
  // A picture alone has no bubble, and its buttons a line of their own.
  expect(under("picture")).toEqual([["note: Send now", 6, undefined]]);
  // A note keeps its name once its message is read.
  const [note] = app.filter((one) => one.row === "waits");
  rows = rows.map((one) => (one.id === "waits" ? { ...one, version: 2, steer: undefined } : one));
  const read = await open.at(scenario.steps.length - 1, 12);
  expect(read.filter((one) => one.row === "waits").map(({ id }) => id)).toEqual([note!.id]);
});

test("a date with no message of the person's under it is in the middle of its gap, whatever comes over or under it", async () => {
  const day = row("day", "date", { at: 1_700_000_000_000 });
  const all = [prompt("p1"), reply("a1"), footer("f1", buttons), day, message("m1"), reply("a2"), prompt("p2")];
  let rows = all;
  const scenario = new SimBuilder("days", "a chat over two days").prompt("Water the beds.").build();
  open = await metalRowsHarness(scenario, { rows: () => rows, markdown: true });
  const gap = async (next: AcpmuxRow[]) => {
    rows = next;
    const app = await open!.at(scenario.steps.length - 1, 12);
    const at = app.findIndex(({ id }) => id === "day");
    const { quiet, above } = app[at]!;
    expect({ quiet, above }).toEqual({ quiet: true, above: app[at + 1]!.above! / 2 - 8 });
    return app[at + 1]!.above!;
  };
  const under = await gap(all);
  // The rows around it change, it does not.
  expect(await gap(all.filter(({ id }) => id !== "f1"))).not.toBe(under);
  expect(await gap(all)).toBe(under);
  const over = async (one: AcpmuxRow) => await gap(all.map((was) => (was.id === "m1" ? one : was)));
  expect(await over(run("r1"))).not.toBe(await over(reply("a3")));
});

test("a message that waits over the line of the turn it starts has its buttons in that gap", async () => {
  const waits = row("p1", "user", { text: "Water the beds.", steer: "waiting", steerPromptId: "s-1" });
  let rows = [prompt("p0"), reply("a0"), waits];
  const scenario = new SimBuilder("starts", "a message on its way").prompt("Water the beds.").build();
  open = await metalRowsHarness(scenario, { rows: () => rows, markdown: true });
  const note = async () => {
    const app = await open!.at(scenario.steps.length - 1, 12);
    const { quiet, above } = app.find(({ label }) => label === "Send now")!;
    return [quiet, above, app[app.length - 2]!.above];
  };
  expect(await note()).toEqual([true, 8, 8]);
  const over = async (...next: AcpmuxRow[]) => {
    rows = [prompt("p0"), reply("a0"), waits, ...next];
    return await note();
  };
  // The live line and a running turn's header have the buttons 2 px higher, each with a gap of its own.
  expect(await over(row("live", "thinking"))).toEqual([true, 4, 24]);
  expect(await over(row("worked-p1", "working"))).toEqual([true, 4, 32]);
  expect(await over(worked("p1"))).toEqual([true, 8, 32]);
  await over(row("live", "thinking"));
  expect(await over()).toEqual([true, 8, 8]);
});
