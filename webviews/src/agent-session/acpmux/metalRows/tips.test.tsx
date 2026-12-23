// l10n-allow-file: test fixtures.
import { afterEach, expect, test } from "bun:test";
import { metalRowsHarness, type MetalRowsHarness } from "../../../../test/support/metalRowsHarness";
import { call, diff } from "../../../../test/support/metalCalls";
import { threeFiles } from "../../../../test/support/metalRowsPosts";
import type { IncomingMessage } from "../conversation/incomingMessage";
import type { AcpmuxRow } from "../model";
import { SimBuilder, type SimScenario } from "../sim/script";

let open: MetalRowsHarness | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});

const last = (scenario: SimScenario) => scenario.steps.length - 1;

test("a closed card of edited files says what a press does in its counts' place, and one of a single file its path", async () => {
  const b = new SimBuilder("one-file", "an edit to one file").prompt("Move the beds.");
  const content = [diff("/garden/beds.ts", "north: 2\n", "north: 3\n")];
  call(b, "edit-1", { title: "Edit beds.ts", kind: "edit" }, { content });
  const one = b.say("The beds are moved.").turnEnd().build();
  open = await metalRowsHarness(one);
  const card = (await open.at(last(one))).find(({ k }) => k === "edit")!;
  expect(card).toMatchObject({ tip: "/garden/beds.ts", view: "View changes" });
  const opened = (await open.press(card.id, card.toggle)).find(({ id }) => id === card.id)!;
  expect(opened).toMatchObject({ open: true, tip: "/garden/beds.ts" });
  expect(opened).not.toHaveProperty("view");
  await open.close();

  const three = threeFiles();
  open = await metalRowsHarness(three);
  const many = (await open.at(last(three))).find(({ k }) => k === "edit")!;
  expect(many).toHaveProperty("view");
  expect(many).not.toHaveProperty("tip");
});

test("the line of a turn whose model cannot be reached says why under the pointer, and no other does", async () => {
  const b = new SimBuilder("again", "a request that is tried again").prompt("Water the ferns.");
  const scenario = b.retry().say("The ferns are wet.").build();
  open = await metalRowsHarness(scenario);
  const steps = scenario.steps.map(({ label }) => label);
  const live = async (step: string) => (await open!.at(steps.indexOf(step))).filter(({ k }) => k === "live");
  expect((await live("turn_retrying 2"))[0]!.tip).toMatch(/2.*overloaded/);
  for (const row of await live("turn_heard")) expect(row).not.toHaveProperty("tip");
});

test("a message from another chat says what wrote it", async () => {
  const from = (fields: Partial<IncomingMessage>): AcpmuxRow => {
    const message = { name: "shed", text: "The pump is off.", raw: "The pump is off.", ...fields } as IncomingMessage;
    return { id: "m1", kind: "user", version: 1, at: 0, text: message.text, incoming: { kind: "message", message } };
  };
  const scenario = new SimBuilder("said", "a chat another one writes to").prompt("Water the beds.").build();
  for (const [fields, tip] of [
    [{ harness: "claude" }, "Claude"],
    [{}, undefined],
  ] as const) {
    open = await metalRowsHarness(scenario, { rows: () => [from(fields)] });
    const [row] = await open.at(last(scenario));
    expect([row!.k, row!.tip]).toEqual(["received", tip]);
    await open.close();
  }
});
