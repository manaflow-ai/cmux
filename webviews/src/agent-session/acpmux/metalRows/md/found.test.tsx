// l10n-allow-file: test fixtures.
import { afterEach, expect, test } from "bun:test";
import { allNear, FOUND, foundChat, markdownPane, type MarkdownPane } from "../../../../../test/support/metalMarkdown";
import { foundWords, openAll } from "../../../../../test/support/metalRowsHarness";

let open: MarkdownPane | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});

/** A chat of `calls` at its end, every line of it open. */
async function chat(...calls: Parameters<typeof foundChat>[0]): Promise<MarkdownPane> {
  const scenario = foundChat(calls);
  open = await markdownPane(scenario);
  await open.at(scenario.steps.length - 1);
  await openAll(open);
  return open;
}
const cards = (pane: MarkdownPane) => pane.app.rows.filter((row) => row.k === "found");

test("what a read and each kind of search found is listed in the app as its card lists it", async () => {
  // Its lines are drawn by a part the page loads at the first one.
  await import("../../conversation/HighlightedLines");
  const pane = await chat(...Object.values(FOUND));
  await allNear(pane);
  const said = cards(pane).map(foundWords);
  await pane.drawn();
  expect(said).toEqual(pane.found());
  expect(said[0]).toEqual([
    expect.stringContaining("3"),
    "> beds/north.md",
    "> 3 oak, by the gate",
    "> 12 oak",
    // The host has no such file.
    "gone.txt",
    "1 oak and elm",
  ]);
  expect(said.at(-1)).toEqual([
    expect.stringMatching(/^> beds\.ts .*11.*13/),
    "11 const beds = 4;",
    "12 ",
    "13 export { beds };",
  ]);
});

test("a file of a search opens from the app, at the line pressed, once the host found it", async () => {
  const pane = await chat(FOUND["a search"]!, FOUND["a read"]!);
  const [search, read] = cards(pane);
  expect(search!.asks).toBe(true);
  expect(pane.answers.asked).toEqual([]);
  expect(search!.md).toMatchObject([
    { b: "hits", t: "beds/north.md" },
    { b: "hits", t: "gone.txt" },
  ]);
  expect(JSON.stringify(search!.md)).not.toContain("opens");
  const from = pane.app.batches.length;
  await allNear(pane);
  // Only the files that open are sent again.
  const again = pane.app.batches.slice(from).flatMap((batch) => batch.ops);
  expect(again.filter((op) => op.op !== "splice" && op.id === search!.id)).toEqual([
    expect.objectContaining({
      op: "md",
      from: 0,
      to: 1,
      md: [expect.objectContaining({ t: "beds/north.md", opens: true })],
    }),
  ]);
  await pane.press(search!.id, "block:0:open");
  await pane.press(search!.id, "block:0:open:1");
  await pane.press(read!.id, "block:0:open");
  const file = "/garden/beds/north.md";
  expect(pane.answers.opened).toEqual([
    { path: file },
    { path: file, line: 12 },
    { path: "/garden/beds.ts", line: 11 },
  ]);
  await pane.press(read!.id, "block:0:copy");
  expect(pane.copied).toEqual(["const beds = 4;\n\nexport { beds };"]);
});
