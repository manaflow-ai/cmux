// l10n-allow-file: test fixtures.
// What stands at the end of a call's line in the app: the page it serves, a result not seen yet, and that the reader
// approved it (conversation/PreviewChip.tsx, ReactionMark.tsx, ApprovedMark.tsx).
import { afterEach, expect, test } from "bun:test";
import { metalRowsHarness, type MetalRowsHarness } from "../../../../test/support/metalRowsHarness";
import { PreviewChipsContext, type PreviewChips } from "../conversation/previewChipModel";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import type { ProcessPreview } from "../session-info/processes";
import { SimBuilder } from "../sim/script";

let open: MetalRowsHarness | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});

type Tool = NonNullable<AcpmuxActivity["tool"]>;

const row = (id: string, fields: Partial<Tool>): AcpmuxRow => {
  const tool: Tool = {
    id,
    title: "water beds",
    kind: "execute",
    status: "completed",
    command: "water beds",
    ...fields,
  };
  return { id: `row-${id}`, kind: "activity", version: 1, at: 0, items: [{ kind: "tool", text: "water beds", tool }] };
};

const scenario = new SimBuilder("marks", "calls with marks at their lines' ends").prompt("Water the beds.").build();
const last = scenario.steps.length - 1;
const page: ProcessPreview = { url: "http://localhost:5173/pond/", port: 5173 };
const marks = async () => (await open!.at(last)).filter(({ k }) => k === "line").map((line) => line.marks);

test("a call's line says that the reader approved it and that its result is new", async () => {
  const rows = [
    row("plain", {}),
    row("asked", { approved: true }),
    row("ended", {
      background: { state: "completed" },
      reaction: { turn: "t1", weight: "result", fresh: true },
      approved: true,
    }),
    row("seen", { background: { state: "completed" }, reaction: { turn: "t1", weight: "result" } }),
  ];
  open = await metalRowsHarness(scenario, { rows: () => rows });
  expect(await marks()).toEqual([
    undefined,
    { approved: "Approved" },
    { fresh: "New result", approved: "Approved" },
    undefined,
  ]);
});

test("the page a running command serves comes to its line and leaves it, and a press on it opens that, not the line", async () => {
  const opened: ProcessPreview[] = [];
  const serving: PreviewChips = {
    byTool: new Map([["serve", page]]),
    latest: page,
    open: (preview) => void opened.push(preview),
  };
  let chips: PreviewChips | undefined;
  const rows = [row("other", {}), row("serve", { background: { state: "running" } })];
  open = await metalRowsHarness(scenario, {
    rows: () => rows,
    around: (transcript) => <PreviewChipsContext.Provider value={chips}>{transcript}</PreviewChipsContext.Provider>,
  });
  expect(await marks()).toEqual([undefined, undefined]);

  chips = serving;
  const sent = open.app.batches.length;
  const [, served] = await marks();
  expect(served).toEqual({ page: { label: "Open http://localhost:5173/pond/", words: "localhost:5173/pond" } });
  // Only that line is sent again.
  const again = open.app.batches.slice(sent).flatMap(({ ops }) => ops);
  expect(again.map((op) => op.op === "splice" && [op.remove, op.rows.length])).toEqual([[1, 1]]);

  const line = open.app.rows.find((shown) => shown.marks)!;
  const after = await open.press(line.id, "page");
  expect(opened).toEqual([page]);
  expect(after.find(({ id }) => id === line.id)).not.toHaveProperty("open");
  expect((await open.press(line.id, line.toggle)).find(({ id }) => id === line.id)).toMatchObject({ open: true });

  chips = undefined;
  expect(await marks()).toEqual([undefined, undefined]);
});
