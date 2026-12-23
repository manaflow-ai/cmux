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
