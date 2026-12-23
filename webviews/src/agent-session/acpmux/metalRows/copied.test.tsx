// l10n-allow-file: test fixtures.
import { afterEach, expect, test } from "bun:test";
import { call, says } from "../../../../test/support/metalCalls";
import { metalRowsHarness, openAll, type MetalRowsHarness } from "../../../../test/support/metalRowsHarness";
import { SimBuilder } from "../sim/script";
import type { MetalRow } from "./schema";

let open: MetalRowsHarness | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});

const TABLE = "| Bed | Wet |\n| --- | --- |\n| north | yes |";

test("a press that copies is answered once the clipboard took the words, and not when it did not", async () => {
  const b = new SimBuilder("copies", "a chat to copy from").prompt("Is the *north* bed wet?");
  // The first is drawn from its row, the second read from its component.
  call(b, "ask-1", { title: "forecast", kind: "other", rawInput: { bed: "north" } }, says("Dry until Friday."));
  const _meta = { claude: { tool: "mcp__weather__forecast" } };
  const server = { title: "mcp__weather__forecast", kind: "other", rawInput: { bed: "south" }, _meta };
  call(b, "ask-2", server, says("Rain on Friday."));
  const scenario = b.say(`${TABLE}\n\n\`\`\`sh\nfill can\n\`\`\``).turnEnd().build();
  open = await metalRowsHarness(scenario, { markdown: true });
  const took: string[] = [];
  let full = false;
  const writeText = async (text: string) => {
    if (full) throw new Error("the clipboard is taken");
    took.push(text);
  };
  Object.defineProperty(open.dom.window.navigator, "clipboard", { value: { writeText } });
  await open.at(scenario.steps.length - 1);
  await openAll(open);

  const { rows } = open.app;
  const of = (kind: MetalRow["k"]) => rows.filter(({ k }) => k === kind);
  const reply = of("text").at(-1)!;
  const place = (kind: string) => reply.md!.findIndex(({ b: one }) => one === kind);
  const own = ({ id, buttons }: MetalRow) => [id, buttons!.find(({ label }) => label.startsWith("Copy"))!.id] as const;
  const presses = [
    own(of("prompt")[0]!),
    ...of("result").map(own),
    [reply.id, `block:${place("t")}:copy`],
    [reply.id, `block:${place("c")}:copy`],
  ] as const;
  expect(presses).toHaveLength(5);
  for (const [id, action] of presses) await open.press(id, action);
  expect(took).toEqual([
    "Is the *north* bed wet?",
    "Dry until Friday.",
    "Rain on Friday.",
    expect.any(String),
    "fill can",
  ]);
  expect(took[3]).toContain("north");
  expect(open.app.copied).toEqual(presses.map(([id, action]) => ({ id, action, word: "Copied" })));
  // The app says it on the button by itself: the page sends no row again for it.
  expect(open.app.rows).toBe(rows);

  full = true;
  for (const [id, action] of presses) await open.press(id, action);
  await open.press(reply.id, "block:0:panel");
  expect(open.app.copied).toHaveLength(5);
});
