// l10n-allow-file: test fixtures.
import { afterEach, expect, test } from "bun:test";
import { call, says } from "../../../../test/support/metalCalls";
import { blockWords } from "../../../../test/support/metalMarkdown";
import { metalRowsHarness, openAll, type MetalRowsHarness } from "../../../../test/support/metalRowsHarness";
import { translate } from "../i18n";
import { SimBuilder } from "../sim/script";

let open: MetalRowsHarness | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});

const asked = { kind: "other", rawInput: { side: "north" } };
/** Each way an output that is no command's is drawn: under its line, and in a card of its own with its input over it. */
const CALLS = {
  plain: { title: "list_beds", kind: "other" },
  asked: { title: "list_beds", ...asked },
  served: { title: "mcp__garden__beds", ...asked, _meta: { claude: { tool: "mcp__garden__beds" } } },
};

/** A chat whose calls all answered `text`, every one open. */
async function chat(text: string, calls: Record<string, Record<string, unknown>>): Promise<MetalRowsHarness> {
  const b = new SimBuilder("outputs", "a call for each way an output is drawn").prompt("How are the beds?");
  for (const [id, first] of Object.entries(calls)) call(b, id, first, says(text));
  const scenario = b.say("All dry.").turnEnd().build();
  open = await metalRowsHarness(scenario, { markdown: true });
  await open.at(scenario.steps.length - 1);
  await openAll(open);
  return open;
}
const outputs = (pane: MetalRowsHarness) => pane.app.rows.filter((row) => row.fold && row.k !== "prompt");
const fold = { more: translate("shell.showAll"), less: translate("shell.showLess"), tail: [400, 40_000] as const };

test("an opened call's output is whole, with how much of its end is drawn while it is closed", async () => {
  const text = Array.from({ length: 450 }, (_, bed) => `Bed ${bed + 1} is dry`).join("\n");
  const shell = { title: "cat beds.txt", kind: "execute", rawInput: { command: "cat beds.txt" } };
  const pane = await chat(text, { shell, ...CALLS });
  expect(outputs(pane).map((row) => [row.k, row.fold, row.text])).toEqual([
    ["line", fold, text],
    ["line", fold, text],
    ["result", fold, text],
    ["result", fold, text],
  ]);
});

test("an output that is Markdown has the blocks the page draws, and its source for its Raw", async () => {
  const text = "# Beds\n\nWater **both**:\n\n- north\n- south";
  const pane = await chat(text, CALLS);
  const rows = outputs(pane);
  expect(rows).toHaveLength(3);
  for (const row of rows) {
    expect(row).toMatchObject({ text, fold, look: "markdown", raw: translate("subsession.raw"), wrap: true });
    expect(row.md).toEqual([
      { b: "h", n: 1, i: "Beds" },
      { b: "p", i: ["Water ", { t: "both", f: 1 }, ":"] },
      { b: "l", items: [{ i: "north" }, { i: "south" }] },
    ]);
  }
});

test("a long output that is Markdown starts at the first whole block of its end until its Show all is pressed", async () => {
  const text = Array.from({ length: 250 }, (_, bed) => `Bed ${bed + 1} is **dry**.`).join("\n\n");
  const pane = await chat(text, CALLS);
  await pane.drawn();
  const letters = (said: string) => said.replace(/\s+/g, "");
  const drawn = () => outputs(pane).map((row) => letters(blockWords(row.md!).join("")));
  const ends = pane.rendered().map(letters);
  expect(ends).toHaveLength(3);
  expect(drawn()).toEqual(ends);
  for (const row of outputs(pane)) {
    expect(row.fold).toEqual({ ...fold, press: expect.any(String) });
    await pane.press(row.id, row.fold!.press);
  }
  expect(outputs(pane).map((row) => [row.md!.length, row.fold!.open, row.text])).toEqual(
    [1, 2, 3].map(() => [250, true, text]),
  );
  for (const row of outputs(pane)) await pane.press(row.id, row.fold!.press);
  expect(drawn()).toEqual(ends);
  expect(outputs(pane).map((row) => row.fold!.open)).toEqual([undefined, undefined, undefined]);
});
