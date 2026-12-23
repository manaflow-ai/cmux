// l10n-allow-file: test fixtures.
import { readFileSync } from "node:fs";
import { act } from "react";
import { afterEach, expect, test } from "bun:test";
import {
  drawnShape,
  drawnWords,
  metalRowsHarness,
  openAll,
  type MetalRowsHarness,
  type HarnessOptions,
} from "../../../../test/support/metalRowsHarness";
import { call, diff, says } from "../../../../test/support/metalCalls";
import { answersAlone, workshop, threeFiles } from "../../../../test/support/metalRowsPosts";
import { RunInBackgroundContext } from "../conversation/runInBackground";
import { translate } from "../i18n";
import type { MetalRow, MetalBatch } from "./schema";
import { SCENARIOS } from "../sim/scenarios";
import { SimBuilder, type SimScenario } from "../sim/script";
import { JUMP_LATEST, JUMP_LATEST_SHOWN } from "../transcriptSelectors";

let open: MetalRowsHarness | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});
const chat = async (scenario: SimScenario, options?: HarnessOptions) =>
  (open = await metalRowsHarness(scenario, options));

const lastStep = (scenario: SimScenario) => scenario.steps.length - 1;
const stepOf = (scenario: SimScenario, label: string, nth = 0) =>
  scenario.steps.flatMap((step, at) => (step.label.startsWith(label) ? [at] : []))[nth]!;

/** A turn that ran three commands and runs a fourth. */
const busyTurn = () =>
  new SimBuilder("busy", "a running turn's finished calls")
    .prompt("Tidy the garden shed list.")
    .say("I'll look at the list first.")
    .tool("cat shed.txt", { ms: 400 })
    .tool("sort shed.txt", { ms: 400 })
    .tool("uniq shed.txt", { ms: 400 })
    .tool("wc -l shed.txt", { open: true });

test("a running turn shows its time and the live call, its finished calls folded under it", async () => {
  const scenario = busyTurn().build();
  const pane = await chat(scenario);
  const rows = await pane.at(lastStep(scenario));
  expect(drawnWords(rows)).toEqual([
    "prompt: Tidy the garden shed list.",
    "head: Working for …",
    "text: I'll look at the list first.",
    expect.stringMatching(/^live: wc -l shed\.txt/),
  ]);
  // The app ticks the time itself, from the turn's start.
  const started = scenario.events.find((event) => event.kind === "turn_started")!;
  expect(rows[1]!.clock?.base).toBe(started.at);

  const opened = drawnWords(await pane.press(rows[1]!.id));
  expect(opened[1]).toStartWith("head open: Working for");
  for (const file of ["cat shed.txt", "sort shed.txt", "uniq shed.txt"]) expect(opened).toContain(`line: ${file}`);
  expect(drawnWords(await pane.press(rows[1]!.id))).toHaveLength(4);
});

test("a running command's line says the command, without the hint that shows under the pointer", async () => {
  const scenario = busyTurn().build();
  const pane = await chat(scenario, {
    around: (transcript) => (
      <RunInBackgroundContext.Provider value={() => {}}>{transcript}</RunInBackgroundContext.Provider>
    ),
  });
  const live = (await pane.at(lastStep(scenario))).filter((row) => row.k === "live");
  expect(drawnWords(live)).toEqual([expect.stringMatching(/^live: wc -l shed\.txt( …)?$/)]);
});

test("a message sent into a streaming reply leaves no gap before the rest of it", async () => {
  const b = new SimBuilder("steered", "a steer between two chunks of one reply").prompt("Name the garden's trees.");
  b.say("The oak by the gate.", { chunks: 1, messageId: "m-1" });
  b.steer("and the ones by the pond", { readMs: false });
  b.say("\n\n   Two willows by the pond.", { chunks: 1, messageId: "m-1" });
  const scenario = b.build();
  const pane = await chat(scenario);
  const texts = (await pane.at(lastStep(scenario))).filter((row) => row.k === "text").map((row) => row.text);
  expect(texts.length).toBeGreaterThan(0);
  for (const text of texts) expect(text).toBe(text!.trimStart());
  expect(texts.join("|")).toContain("Two willows by the pond.");
});

test("a turn's end turns its running header into its time and adds its buttons", async () => {
  const b = busyTurn();
  b.toolEnd("call-4").say("Twelve things, sorted.").turnEnd();
  const scenario = b.build();
  const pane = await chat(scenario);
  const running = await pane.at(stepOf(scenario, "turn_end") - 1);
  const head = running.find((row) => row.k === "head")!;
  const ended = await pane.at(lastStep(scenario));
  const drawn = ended.find((row) => row.id === head.id)!;
  expect(drawn.clock).toBeUndefined();
  expect(drawnWords([drawn])[0]).toMatch(/^head: Worked for \d+s$/);
  expect(ended.some((row) => row.k === "live")).toBe(false);
  expect(ended.at(-1)!.k).toBe("end");
  expect(ended.at(-2)!.buttons?.map((button) => button.id)).toEqual(["copy", "timeline"]);
  expect(ended.at(-2)!.shown).toBe(true);
});

test("a streamed chunk sends what it added, never the list again", async () => {
  const b = new SimBuilder("long", "a long chat, then a streamed reply");
  for (let turn = 0; turn < 60; turn += 1)
    b.prompt(`Question ${turn}`).tool(`look ${turn}`).say(`Answer ${turn}.`).turnEnd();
  b.prompt("And the last one?").say("One word after another, for as long as it takes to say it all.", { chunks: 12 });
  const scenario = b.build();
  const pane = await chat(scenario);
  const first = stepOf(
    scenario,
    "text delta",
    scenario.steps.filter((step) => step.label === "text delta").length - 10,
  );
  await pane.at(first > 0 ? first : lastStep(scenario) - 9);
  expect(pane.app.rows.length).toBeGreaterThan(200);
  const before = pane.app.batches.length;
  await pane.at(lastStep(scenario) - 1);
  await pane.at(lastStep(scenario));
  const sent = pane.app.batches.slice(before).flatMap((batch) => batch.ops);
  expect(sent.length).toBeGreaterThan(0);
  expect(JSON.stringify(sent).length).toBeLessThan(1_000);
  expect(sent.some((op) => op.op === "text" && op.add.length > 0)).toBe(true);
});

test("a busy page sends a long chat in parts, each row once, while a reply streams at its end", async () => {
  const b = new SimBuilder("parts", "a long chat opened while a reply streams");
  for (let turn = 0; turn < 120; turn += 1)
    b.prompt(`Question ${turn}`).tool(`look ${turn}`).say(`Answer ${turn}.`).turnEnd();
  b.prompt("And the last one?").say("One word after another, for as long as it takes to say it all.", { chunks: 12 });
  b.turnEnd();
  const scenario = b.build();
  const calm = await chat(scenario);
  const whole = drawnWords(await calm.at(lastStep(scenario)));
  await calm.close();

  const pane = await chat(scenario, { busy: true });
  // A chunk every twenty rows of it, all while older ones are still on their way.
  for (let step = lastStep(scenario) - 14; step <= lastStep(scenario); step += 1) await pane.at(step, 20);
  expect(pane.app.batches.at(-1)!.part).toBe(true);
  while (pane.app.batches.at(-1)!.part) await pane.settle(20);
  expect(drawnWords(pane.app.rows)).toEqual(whole);
  const sent = pane.app.batches.flatMap((batch) => batch.ops.map((op) => (op.op === "splice" ? op.rows.length : 0)));
  expect(sent.reduce((rows, more) => rows + more, 0)).toBeLessThan(1.1 * pane.app.rows.length);
});

test("a page the app does not ask sends nothing, and one it asks sends the whole list", async () => {
  const scenario = busyTurn().build();
  const pane = await chat(scenario);
  await pane.ask(false);
  await pane.at(lastStep(scenario));
  expect(pane.app.batches).toHaveLength(0);
  await pane.ask(true);
  expect(pane.app.rows.filter((row) => row.k === "prompt")).toHaveLength(1);
});

/** A chat that goes on streaming, a step a chunk at its end. */
const goesOn = () =>
  new SimBuilder("goes on", "a reply that streams under a whole turn")
    .prompt("Which beds are dry?")
    .tool("look north")
    .say("The north one.")
    .turnEnd()
    .prompt("And the others?")
    .say("None of the others: they are all wet down to the roots since the rain of last night.", { chunks: 16 })
    .build();
const lists = (pane: MetalRowsHarness) => pane.app.batches.filter(({ n }) => n === 0).length;

test("a list the app lost its place in goes whole once more, then only what changes", async () => {
  const scenario = goesOn();
  const pane = await chat(scenario);
  let step = lastStep(scenario) - 14;
  await pane.at(step);
  for (const list of [2, 3]) {
    pane.app.reads = () => {
      pane.app.reads = undefined;
      return "lost";
    };
    for (let chunk = 0; chunk < 6; chunk += 1) await pane.at((step += 1));
    expect(lists(pane)).toBe(list);
    expect(spoken(drawnWords(pane.app.rows))).toEqual(spoken(await pane.drawn()));
  }
  expect(pane.app.gaveUp).toBe(0);
});

test("an app that can read none of a chat's rows is sent them twice, told so, and no more until it asks anew", async () => {
  const scenario = goesOn();
  const lost = () => "lost" as const;
  const unread = ({ n }: MetalBatch) => (n === 0 ? ("unread" as const) : undefined);
  for (const reads of [lost, unread]) {
    const pane = await chat(scenario);
    pane.app.reads = reads;
    for (let step = lastStep(scenario) - 14; step < lastStep(scenario) - 4; step += 1) await pane.at(step);
    expect([lists(pane), pane.app.gaveUp]).toEqual([2, 1]);
    const sent = pane.app.batches.length;
    await pane.at(lastStep(scenario));
    expect([pane.app.batches.length, pane.app.gaveUp]).toEqual([sent, 1]);
    pane.app.reads = undefined;
    await pane.ask(false);
    await pane.ask(true);
    expect(spoken(drawnWords(pane.app.rows))).toEqual(spoken(await pane.drawn()));
    await pane.close();
    open = undefined;
  }
});

test("a failed turn's card comes with its words, and its Details opens from the app", async () => {
  const b = new SimBuilder("failed", "a turn that failed").prompt("Water the ferns.").tool("fill can");
  b.record("mux", "turn_end", { stopReason: "error" }, 200);
  b.record("mux", "turn_result", { status: "failed", error: "The tap answered 503: dry well" }, 20);
  b.record("mux", "status", { status: "ready" }, 10);
  const scenario = b.build();
  const pane = await chat(scenario);
  const rows = await pane.at(lastStep(scenario));
  const card = rows.find((row) => row.k === "error")!;
  expect(card.label!.length).toBeGreaterThan(10);
  expect(card.text).toContain("dry well");
  expect(card.open).toBeUndefined();
  const opened = await pane.press(card.id, card.toggle);
  expect(opened.find((row) => row.id === card.id)!.open).toBe(true);
});

test("a failed turn that gave no answer has no line of buttons under it once a later turn went well", async () => {
  const b = new SimBuilder("past", "a turn that failed, then one that did not").prompt("Water the ferns.");
  b.tool("fill can").fail("The tap answered 503: dry well").prompt("Try the pond instead.").say("The ferns are wet.");
  const scenario = b.turnEnd().build();
  const pane = await chat(scenario);
  const rows = await pane.at(lastStep(scenario));
  expect(rows.some((row) => row.k === "error")).toBe(false);
  // Its own come under the pointer only.
  const feet = rows.filter((row) => row.k === "footer");
  expect(feet.map(({ quiet, above }) => ({ quiet, above }))).toEqual([
    { quiet: true, above: undefined },
    { quiet: undefined, above: expect.any(Number) },
  ]);
  expect(feet[1]!.buttons!.length).toBeGreaterThan(0);
});

/** The lines without what only one side writes: Markdown's marks, and the live line's words, which its
 * component changes by the wall clock, not the chat's. */
const spoken = (lines: string[]) =>
  lines.map((line) => {
    if (line.startsWith("live")) return "live";
    return /^(text|prompt|body)/.test(line)
      ? line
          .replace(/[^\p{L}\p{N}:]+/gu, " ")
          .trim()
          .slice(0, 160)
      : line;
  });

/** The rows of a chat by kind, a reply's or bubble's by its words: the order on screen. */
const order = (rows: readonly MetalRow[]) =>
  drawnWords(rows).map((line) => (/^(prompt|text|note)/.test(line) ? line : line.split(":")[0]!));

test("a message sent while a reply streams waits under the whole reply, and both replies stand whole once it is read", async () => {
  const b = new SimBuilder("mid-text", "a message sent while the reply's text streams");
  b.prompt("Write the garden guide.");
  b.say("The guide has two parts. The first covers the ", { chunks: 1, messageId: "m-1", segment: "s-1" });
  b.steer("Also add the pond", { readMs: false });
  b.say("beds and the paths between them.", { chunks: 2, messageId: "m-1", segment: "s-1" });
  const waiting = b.build();
  let pane = await chat(waiting);
  const during = await pane.at(lastStep(waiting));
  expect(order(during)).toEqual([
    "prompt: Write the garden guide.",
    "head",
    "text: The guide has two parts. The first covers the beds and the paths between them.",
    "prompt: Also add the pond",
    "note: Send now",
    "live",
  ]);
  expect(during.find((row) => row.label === "Send now")!.trailing).toBe(true);
  // Until the page knows better the app's list and the transcript's own components agree.
  expect(spoken(drawnWords(during))).toEqual(spoken(await pane.drawn()));
  await pane.close();

  const promptId = waiting.events.find((event) => event.kind === "user_message" && event.msg?.steer)!.msg!.promptId;
  b.record("mux", "steer_read", { promptId, turnId: b.current().turnId }, 200, "steer_read");
  b.say("The pond: keep it shaded.", { chunks: 2, messageId: "m-2", segment: "s-2" }).turnEnd();
  const done = b.build();
  pane = await chat(done);
  const ended = await pane.at(lastStep(done));
  const texts = ended.filter((row) => row.k === "text").map((row) => row.text);
  expect(texts).toEqual([
    "The guide has two parts. The first covers the beds and the paths between them.",
    "The pond: keep it shaded.",
  ]);
  expect(ended.filter((row) => row.k === "prompt")).toHaveLength(2);
  expect(ended.filter((row) => row.k === "head")).toHaveLength(0);
  expect(ended.at(-2)!.k).toBe("footer");
  expect(spoken(drawnWords(ended))).toEqual(spoken(await pane.drawn()));
});

test("a turn stopped while its text streams keeps its words and adds no header", async () => {
  const b = new SimBuilder("stopped", "a stop while the reply streams").prompt("Write the garden guide.");
  b.say("The guide has two parts. The first covers the", { chunks: 3, messageId: "m-1" }).stop();
  const scenario = b.build();
  const pane = await chat(scenario);
  const rows = await pane.at(lastStep(scenario));
  expect(order(rows)).toEqual([
    "prompt: Write the garden guide.",
    "text: The guide has two parts. The first covers the",
    "footer",
  ]);
  expect(spoken(drawnWords(rows))).toEqual(spoken(await pane.drawn()));
});

test("a reply the agent sends on its own has a footer of its own", async () => {
  const b = new SimBuilder("alone", "a background command ends after the turn and the agent says so on its own");
  b.prompt("Count the seeds in the shed.")
    .background("count seeds", { ms: 4_000 })
    .say("Counting them in the background.")
    .turnEnd();
  answersAlone(b.backgroundEnds(), "There are forty seeds.");
  const scenario = b.build();
  const pane = await chat(scenario);
  const rows = await pane.at(lastStep(scenario));
  const last = rows.findIndex((row) => row.text === "There are forty seeds.");
  expect(last).toBeGreaterThan(0);
  expect(rows.slice(last + 1).map((row) => row.k)).toEqual(["footer", "end"]);
  expect(rows[last + 1]!.buttons!.length).toBeGreaterThan(0);
  expect(rows.slice(0, last).filter((row) => row.k === "footer")).toHaveLength(1);
  expect(spoken(drawnWords(rows))).toEqual(spoken(await pane.drawn()));
});

test("a streamed reply has no row while the page draws none of it, and one from its first words on", async () => {
  const b = new SimBuilder("held", "a reply that starts with a heading's mark").prompt("Name the beds.");
  const scenario = b.say("## North bed", { split: [2] }).build();
  const pane = await chat(scenario, { markdown: true });
  const texts = async (step: number) =>
    (await pane.at(step)).filter(({ k }) => k === "text").map(({ id, md }) => [id, md]);
  expect(await texts(lastStep(scenario) - 1)).toEqual([]);
  // The page has its row all the same, with nothing in it.
  const { id, text } = pane.rows().find(({ kind }) => kind === "assistant")!;
  expect(text).toBe("##");
  expect(await texts(lastStep(scenario))).toEqual([[id, [{ b: "h", n: 2, i: "North bed" }]]]);
});

test("a row names the transcript row and the record its place is kept by", async () => {
  const scenario = busyTurn().build();
  const pane = await chat(scenario);
  const rows = await pane.press((await pane.at(lastStep(scenario))).find((row) => row.k === "head")!.id);
  const ids = new Set(pane.rows().map((row) => row.id));
  for (const row of rows.slice(0, -1)) expect(ids.has(row.row ?? row.id)).toBe(true);
  const calls = rows.filter((row) => row.k === "line");
  expect(calls.length).toBeGreaterThanOrEqual(3);
  for (const call of calls) expect(call.seq).toBeNumber();
});

/** Opens every line that opens, and what is under it. */
test("a card wraps by the reader's one choice for its kind, and a press in the app changes it for them all", async () => {
  const b = new SimBuilder("wraps", "prose, code, a line of output and a table").prompt("Plan the beds.");
  call(b, "edit-1", { title: "Edit notes.md", kind: "edit" }, { content: [diff("/garden/notes.md", "a\n", "b\n")] });
  call(b, "edit-2", { title: "Edit beds.ts", kind: "edit" }, { content: [diff("/garden/beds.ts", "a\n", "b\n")] });
  const table = "bed    row    seeds\nnorth  1      40\nsouth  2      12";
  call(b, "run-1", { title: "dig", kind: "execute", rawInput: { command: "dig north" } }, says("dug"));
  call(b, "run-2", { title: "count", kind: "execute", rawInput: { command: "count seeds" } }, says(table));
  const scenario = b.build();
  const pane = await chat(scenario);
  await pane.at(lastStep(scenario));
  await openAll(pane);
  const card = (words: string) => pane.app.rows.find((row) => row.label === words || row.cmd === words)!;
  const names = ["notes.md", "beds.ts", "dig north", "count seeds"];
  const wraps = async () => {
    await pane.drawn();
    expect(drawnShape(pane.app.rows)).toBe(pane.shape());
    return names.map((name) => card(name).wrap);
  };
  expect(await wraps()).toEqual([true, false, true, false]);
  await pane.press(card("beds.ts").id, "wrap");
  expect(await wraps()).toEqual([true, true, true, false]);
  await pane.press(card("count seeds").id, "wrap");
  expect(await wraps()).toEqual([true, true, true, true]);
  await pane.press(card("dig north").id, "wrap");
  expect(await wraps()).toEqual([true, true, false, false]);
  // A card opened after the choice follows it too.
  await pane.press(card("dig north").id);
  await pane.press(card("notes.md").id, "wrap");
  await openAll(pane);
  expect(await wraps()).toEqual([false, true, false, false]);
});

test("a file a turn edited twice is one card row with both changes, and a new file has no removed lines", async () => {
  const b = new SimBuilder("twice", "two edits to one file").prompt("Move the beds.");
  const beds = (from: string, to: string) => ({ content: [diff("/garden/beds.ts", from, to)] });
  call(b, "edit-1", { title: "Edit beds.ts", kind: "edit" }, beds("north: 2\n", "north: 3\n"));
  call(b, "edit-2", { title: "Edit beds.ts", kind: "edit" }, beds("south: 1\neast: 5\n", "south: 4\neast: 6\n"));
  b.say("The beds are moved.").turnEnd();
  b.prompt("And draw the map.");
  const map = Array.from({ length: 12 }, (_, at) => `row ${at + 1}\n`).join("");
  call(b, "write-1", { title: "Write map.ts", kind: "edit" }, { content: [diff("/garden/map.ts", null, map)] });
  b.say("The map is drawn.").turnEnd();
  const scenario = b.build();
  const pane = await chat(scenario);
  await pane.at(lastStep(scenario));
  const cards = pane.app.rows.filter((row) => row.k === "edit");
  expect(cards.map((row) => row.counts)).toEqual([
    ["+3", "-3"],
    ["+12", "-0"],
  ]);
  for (const { id, toggle } of cards) await pane.press(id, toggle);
  await openAll(pane);
  const files = pane.app.rows.filter((row) => row.k === "diff" && row.joins);
  expect(files.map((row) => row.counts)).toEqual(cards.map((row) => row.counts));
  for (const file of files) expect(file.wrap).toBe(false);
  await pane.press(files[1]!.id, "wrap");
  for (const file of pane.app.rows.filter((row) => row.k === "diff")) expect(file.wrap).toBe(true);
});

test("an opened card of edited files has them in one box right under it", async () => {
  const scenario = threeFiles();
  const pane = await chat(scenario);
  const card = (await pane.at(lastStep(scenario))).find((row) => row.k === "edit")!;
  const rows = await pane.press(card.id, card.toggle);
  const at = rows.findIndex((row) => row.id === card.id);
  expect(rows[at]!.run).toBeUndefined();
  const files = rows.slice(at + 1, at + 4);
  expect(files.map((row) => row.label)).toEqual(["/garden/beds.ts", "/garden/paths.ts", "/garden/map.ts"]);
  for (const file of files) expect(file).toMatchObject({ k: "diff", joins: true, run: [card.id] });
  expect(rows.filter((row) => row.run?.includes(card.id))).toHaveLength(3);
});

test("a thought's line says it is a title, that a blank line parts it from its text, and how long it took", async () => {
  const b = new SimBuilder("thoughts", "a titled thought and a plain one").prompt("Plan the beds.");
  b.think("**Weigh the soil**\n\nHeavy beds drain late.", { chunks: 4, chunkMs: 1_500 }).tool("cat soil.txt");
  b.think("Sand drains.\nClay holds.", { chunks: 2, chunkMs: 2_000 })
    .tool("cat beds.txt")
    .say("Two beds, both raised.")
    .turnEnd();
  const scenario = b.build();
  const pane = await chat(scenario);
  await pane.at(lastStep(scenario));
  await openAll(pane);
  const thoughts = pane.app.rows.filter((row) => row.icon === "tool.thought");
  expect(thoughts.map(({ label, heading, gap, took, text }) => ({ label, heading, gap, took, text }))).toEqual([
    {
      label: "Weigh the soil",
      heading: true,
      gap: true,
      took: expect.stringMatching(/^\d+s$/),
      text: "Heavy beds drain late.",
    },
    {
      label: "Sand drains.",
      heading: undefined,
      gap: undefined,
      took: expect.stringMatching(/^\d+s$/),
      text: "Clay holds.",
    },
  ]);
});

test("an opened call has a card of its arguments and one of what came back, whoever draws its line", async () => {
  const b = new SimBuilder("asks", "a call with arguments, one with no answer and an MCP server's").prompt(
    "Will it rain?",
  );
  const rawInput = { bed: "north", days: 3, tools: ["rake", "hose"], range: { from: "Monday", to: "Friday" } };
  call(b, "ask-1", { title: "forecast", kind: "other", rawInput }, says("Dry until Friday.\nThen rain."));
  call(b, "ask-2", { title: "remind", kind: "other", rawInput: { note: "Cover the **beds**" } }, {});
  const _meta = { claude: { tool: "mcp__weather__forecast" } };
  call(b, "ask-3", { title: "mcp__weather__forecast", kind: "other", rawInput, _meta }, says("Dry until Friday."));
  const scenario = b.say("Rain on Friday.").turnEnd().build();
  const copied: string[] = [];
  for (const markdown of [false, true]) {
    const pane = await chat(scenario, { markdown });
    const clipboard = { writeText: async (text: string) => void copied.push(text) };
    Object.defineProperty(pane.dom.window.navigator, "clipboard", { value: clipboard });
    await pane.at(lastStep(scenario));
    await openAll(pane);
    const cards = pane.app.rows.filter((row) => row.k === "field" || row.k === "result");
    const under = (id: string) =>
      cards.flatMap(({ id: own, head, label, text, md, look, joins, more }) =>
        own.startsWith(`${id}:`) ? [{ k: own.slice(id.length), head, label, text, md, look, joins, more }] : [],
      );
    const asked = [
      { k: ":in:bed", head: "Input", label: "bed", text: "north", look: "prose", joins: undefined, more: true },
      { k: ":in:days", head: undefined, label: "days", text: "3", look: "value", joins: true, more: true },
      { k: ":in:tools", head: undefined, label: "tools", text: "rake, hose", look: "prose", joins: true, more: true },
      {
        k: ":in:range",
        head: undefined,
        label: "range",
        text: '{\n  "from": "Monday",\n  "to": "Friday"\n}',
        look: "tree",
        joins: true,
        more: undefined,
      },
    ];
    const lines = pane.app.rows.filter((row) => cards.some((card) => card.id.startsWith(`${row.id}:in:`)));
    const [first, second, third] = lines.map(({ id }) => id);
    expect(under(first!)).toMatchObject([
      ...asked,
      { k: ":out", head: "Output", text: "Dry until Friday.\nThen rain." },
    ]);
    expect(under(third!)).toMatchObject([...asked, { k: ":out", head: "Output", text: "Dry until Friday." }]);
    const note = "Cover the **beds**";
    expect(under(second!)).toMatchObject([
      markdown
        ? { k: ":in:note", text: undefined, md: [{ b: "p", i: ["Cover the ", { t: "beds", f: 1 }] }] }
        : { k: ":in:note", text: note, md: undefined, look: "markdown" },
    ]);
    for (const { id, buttons } of cards.filter((row) => row.k === "result")) await pane.press(id, buttons![0]!.id);
    await pane.close();
    open = undefined;
  }
  expect(copied).toEqual([1, 2].flatMap(() => ["Dry until Friday.\nThen rain.", "Dry until Friday."]));
});

test("the lines at an opened server call's cards say which they are, and Raw opens to the call as it came", async () => {
  const b = new SimBuilder("served", "a server's call").prompt("Will it rain?");
  const tool = "mcp__weather__forecast";
  const first = { title: tool, kind: "other", rawInput: { bed: "north" }, _meta: { claude: { tool } } };
  call(b, "ask", first, says("Dry until Friday."));
  const scenario = b.say("Rain on Friday.").turnEnd().build();
  for (const markdown of [false, true]) {
    const pane = await chat(scenario, { markdown });
    await pane.at(lastStep(scenario));
    await openAll(pane);
    const cards = () => {
      const { rows } = pane.app;
      const reply = rows.filter((row) => row.k === "text").at(-1)!;
      const name = rows.findIndex((row) => row.look === "name");
      return rows.slice(name, rows.indexOf(reply));
    };
    const kinds = () => cards().map((row) => row.k);
    expect(kinds()).toEqual(["note", "field", "result", "note"]);
    const [name, , , raw] = cards();
    expect(name).toMatchObject({ k: "note", label: tool });
    expect(name!.toggle).toBeUndefined();
    expect(raw).toMatchObject({ look: "raw", icon: "code", label: translate("subsession.raw") });
    expect(raw!.open).toBeUndefined();
    await pane.press(raw!.id, raw!.toggle);
    expect(kinds()).toEqual(["note", "field", "result", "note", "note", "result", "result"]);
    expect(cards()[3]).toMatchObject({ id: raw!.id, look: "raw", open: true });
    const request = { head: translate("tools.mcp.request"), look: "json", text: '{\n  "bed": "north"\n}' };
    expect(cards().slice(4)).toMatchObject([
      { look: "name", label: tool },
      request,
      { head: translate("tools.mcp.response"), text: "Dry until Friday.", fold: { more: translate("shell.showAll") } },
    ]);
    await pane.press(raw!.id, raw!.toggle);
    expect(kinds()).toEqual(["note", "field", "result", "note"]);
    expect(cards()[3]!.open).toBeUndefined();
    await pane.close();
    open = undefined;
  }
});

test("an opened edit is a card a file, which says where it has no line numbers and where nothing changed", async () => {
  const b = new SimBuilder("edits", "one call that changes three files").prompt("Move the beds.");
  const edits = [
    diff("/garden/beds.md", "north: 2\n", "north: 3\n"),
    diff("/garden/beds.md", "south: 1\n", "south: 1\n"),
    diff("/garden/ponds.md", null, "one, by the oak\n"),
  ];
  call(b, "edit-1", { title: "Edit beds.md", kind: "edit" }, { content: edits });
  const scenario = b.build();
  const pane = await chat(scenario);
  await pane.at(lastStep(scenario));
  await openAll(pane);
  const files = pane.app.rows.filter((row) => row.k === "diff");
  expect(files.map((row) => [row.label, row.inset])).toEqual([
    ["beds.md", true],
    ["ponds.md", true],
  ]);
  const [beds, ponds] = files;
  expect(beds!.bare).toEqual([0, 1]);
  expect(beds!.none).toBeString();
  expect(beds!.text!.match(/^diff --git /gm)).toHaveLength(2);
  expect([ponds!.bare, ponds!.none]).toEqual([undefined, undefined]);
  await pane.drawn();
  expect(drawnShape(pane.app.rows)).toBe(pane.shape());
});

test("a list kept up change by change is the one a new ask is sent whole", async () => {
  for (const make of [workshop, ...Object.values(SCENARIOS)]) {
    const scenario = make();
    const pane = await chat(scenario);
    const end = lastStep(scenario);
    for (let at = 0; at < end; at += Math.max(1, Math.floor(end / 40))) await pane.at(at);
    await pane.at(end);
    for (const id of pane.app.rows.filter((row) => row.k === "head" && row.toggle).map((row) => row.id))
      await pane.press(id);
    const said = () => [...spoken(drawnWords(pane.app.rows)), drawnShape(pane.app.rows)].join("\n");
    const kept = said();
    await pane.ask(false);
    await pane.ask(true);
    expect(said(), scenario.name).toBe(kept);
    await pane.close();
    open = undefined;
  }
}, 120_000);

/** Runs `check` where the chat of each scenario is part way through and at its end, folds shut and open. */
async function everyChat(check: (pane: MetalRowsHarness, rows: MetalRow[], where: string) => Promise<void> | void) {
  for (const [name, make] of Object.entries(SCENARIOS)) {
    const scenario = make();
    const pane = await chat(scenario);
    const end = lastStep(scenario);
    for (const at of [Math.floor(end / 4), Math.floor(end / 2), Math.floor((3 * end) / 4), end])
      await check(pane, await pane.at(at), `${name} step ${at}`);
    for (const id of pane.app.rows.filter((row) => row.k === "head" && row.toggle && !row.open).map((row) => row.id))
      await pane.press(id);
    await check(pane, pane.app.rows, `${name} open`);
    await pane.close();
    open = undefined;
  }
}

test("the app's rows say what the transcript's own components draw, in their order", async () => {
  const wrong: string[] = [];
  await everyChat(async (pane, rows, where) => {
    const components = spoken(await pane.drawn());
    const app = spoken(drawnWords(rows));
    if (app.join("\n") !== components.join("\n"))
      wrong.push(
        `== ${where}`,
        ...app.filter((line) => !components.includes(line)).map((line) => `+ ${line.slice(0, 300)}`),
        ...components.filter((line) => !app.includes(line)).map((line) => `- ${line.slice(0, 300)}`),
      );
  });
  expect(wrong.join("\n")).toBe("");
}, 120_000);

test("an opened call, run or thought opens in the app as it does in the transcript", async () => {
  const wrong: string[] = [];
  for (const scenario of [workshop(), workshop(false), SCENARIOS.churn!(), SCENARIOS["background-task"]!()]) {
    const pane = await chat(scenario);
    await pane.at(lastStep(scenario));
    // A shell call's card whole: its command, output, folder, time and exit code.
    const lines = (rows: string[]) =>
      rows
        .filter((line) => /^(line|head)/.test(line))
        .map((line) => (line.includes("\n$ ") ? line : line.split("\n")[0]));
    for (let round = 0; round < 40; round += 1) {
      const shut = pane.app.rows.find((row) => (row.k === "head" || row.k === "line") && row.toggle && !row.open);
      const app = [...lines(drawnWords(pane.app.rows)), drawnShape(pane.app.rows)];
      const components = [...lines(await pane.drawn()), pane.shape()];
      if (app.join("\n") !== components.join("\n"))
        wrong.push(
          `== ${scenario.name} ${round}`,
          ...app.map((line) => `+ ${line}`),
          ...components.map((line) => `- ${line}`),
        );
      if (!shut) break;
      await pane.press(shut.id, shut.toggle);
    }
    await pane.close();
    open = undefined;
  }
  expect(wrong.join("\n")).toBe("");
}, 120_000);

test("a long prompt folds as the transcript folds it, and opens from the app", async () => {
  const list = Array.from({ length: 24 }, (_, at) => `Row ${at + 1}: tulips, then a path`).join("\n");
  const log = "seed counted, tray turned\n".repeat(9_000).trimEnd();
  const b = new SimBuilder("long", "a short prompt, a long one, and one past what is ever drawn at once");
  for (const words of ["Water the ferns.", list, log]) b.prompt(words).say("Done.").turnEnd();
  const scenario = b.build();
  const pane = await chat(scenario, { markdown: true });
  const prompts = () => pane.app.rows.filter((row) => row.k === "prompt");
  await pane.at(lastStep(scenario));
  const words = { more: "Show more", less: "Show less" };
  expect(prompts().map(({ fold, open: shown }) => [fold, shown])).toEqual([
    [undefined, undefined],
    [words, undefined],
    [{ ...words, head: true }, undefined],
  ]);
  // Only the start of the longest is sent, as the page draws it.
  expect(prompts()[2]!.text!.length).toBeLessThan(5_000);
  // One of 9,000 lines as its ends and its length.
  const ends = (line: string) => (line.length < 1_000 ? line : [line.slice(0, 60), line.length, line.slice(-60)]);
  const ofPrompts = (lines: string[]) => lines.filter((line) => line.startsWith("prompt")).map(ends);
  const said = () => ofPrompts(drawnWords(pane.app.rows));
  const onPage = async () => ofPrompts(await pane.drawn());
  expect(said()).toEqual(await onPage());

  for (const { id, toggle } of prompts().slice(1)) await pane.press(id, toggle);
  expect(prompts().map((row) => row.open)).toEqual([undefined, true, true]);
  expect(prompts()[2]!.text).toBe(log);
  expect(said()).toEqual(await onPage());
  await pane.press(prompts()[1]!.id, prompts()[1]!.toggle);
  expect(prompts().map((row) => row.open)).toEqual([undefined, undefined, true]);
});

test("a prompt the reader sends takes the app to the chat's end at once, and only then", async () => {
  const scenario = busyTurn().build();
  const pane = await chat(scenario);
  await pane.at(lastStep(scenario));
  expect(pane.app.batches.some((batch) => batch.sent)).toBe(false);
  const before = pane.app.batches.length;
  await pane.send();
  expect(pane.app.batches.slice(before).map(({ sent, ops }) => ({ sent, ops }))).toEqual([{ sent: true, ops: [] }]);
  await pane.press(pane.app.rows[1]!.id);
  expect(pane.app.batches.slice(before + 1).some((batch) => batch.sent)).toBe(false);
});

test("the app knows whether its list ends where the chat does", async () => {
  const scenario = busyTurn().build();
  const pane = await chat(scenario);
  await pane.at(lastStep(scenario) - 1);
  expect(pane.app.goesOn).toBe(false);
  await pane.endsEarly(true);
  expect(pane.app.goesOn).toBe(true);
  // Said once, and with every new list.
  const before = pane.app.batches.length;
  await pane.at(lastStep(scenario));
  expect(pane.app.batches.slice(before).some((batch) => batch.goesOn !== undefined)).toBe(false);
  let lost = false;
  pane.app.reads = () => {
    if (lost) return undefined;
    lost = true;
    return "lost";
  };
  await pane.press(pane.app.rows[1]!.id);
  expect([lost, pane.app.goesOn]).toEqual([true, true]);
  await pane.endsEarly(false);
  expect(pane.app.goesOn).toBe(false);
});

test("Jump to latest shows by where the app's reader is while the app draws the transcript, and a press goes to it", async () => {
  const { AppJump } = await import("./AppJump");
  const { JumpToLatest } = await import("../transcript/JumpButtons");
  const scenario = busyTurn().build();
  let own = 0;
  const pane = await chat(scenario, {
    around: (transcript) => (
      <>
        <AppJump button={JumpToLatest} shown={false} working={false} lift={0} onJump={() => (own += 1)} />
        {transcript}
      </>
    ),
  });
  await pane.at(lastStep(scenario));
  const { document: page } = pane.dom.window;
  const shown = () => page.querySelector<HTMLElement>(JUMP_LATEST_SHOWN);
  // Side by side, the page's own transcript is there, and its own place.
  await pane.following(false);
  expect(shown()).toBeNull();
  expect(page.querySelector(JUMP_LATEST)).not.toBeNull();

  await act(async () => void (page.documentElement.dataset.metalTranscript = "solo"));
  await pane.settle();
  expect(shown()).not.toBeNull();
  await act(async () => shown()!.click());
  expect([pane.app.jumps, own]).toEqual([1, 1]);
  await pane.following(true);
  expect(shown()).toBeNull();
});

test("while the app draws over the transcript, it is told where the page's find bar and menus are", async () => {
  const scenario = busyTurn().build();
  const pane = await chat(scenario);
  await pane.at(lastStep(scenario));
  const { document: page } = pane.dom.window;
  const show = (className: string, box: { left: number; top: number; right: number; bottom: number }) => {
    const element = page.createElement("div");
    element.className = className;
    element.getBoundingClientRect = () =>
      ({ ...box, width: box.right - box.left, height: box.bottom - box.top }) as DOMRect;
    return element;
  };
  // The page's own rules for its unseen transcript, whose scroller Find's bar stands in.
  const css = readFileSync(new URL("../conversation/conversation.css", import.meta.url), "utf8");
  const style = page.createElement("style");
  style.textContent = css.match(/^:root\[data-metal-transcript="solo"\][^{]*\{[^}]*\}/gm)!.join("\n");
  page.head.append(style);
  const scroller = page.createElement("div");
  scroller.className = "acpmux-scroll";
  scroller.innerHTML = '<div class="acpmux-find"></div><p>Rake the beds.</p>';
  page.body.append(scroller);
  const until = async (count: number) =>
    (await pane.over(count)).map(({ left, top, right, bottom }) => [left, top, right, bottom]);
  const find = show("acpmux-find__bar", { left: 500, top: 10, right: 790, bottom: 44 });
  scroller.firstElementChild!.append(find);
  // Side by side, the page's own transcript is there: nothing is over the app's.
  await pane.settle();
  expect(pane.app.over).toBeUndefined();

  page.documentElement.dataset.metalTranscript = "solo";
  expect(await until(1)).toEqual([[500, 10, 790, 44]]);
  const { getComputedStyle: styleOf } = pane.dom.window;
  const drawn = [find, scroller.lastElementChild!].map((node) => {
    let at: Element | null = node;
    while (at && styleOf(at).opacity !== "0") at = at.parentElement;
    return !at && styleOf(node).visibility !== "hidden";
  });
  expect(drawn).toEqual([true, false]);
  page.body.append(show("ui-popup", { left: 20, top: 300, right: 260, bottom: 480 }));
  expect(await until(2)).toEqual([
    [500, 10, 790, 44],
    [20, 300, 260, 480],
  ]);
  find.remove();
  expect(await until(1)).toEqual([[20, 300, 260, 480]]);
  page.documentElement.dataset.metalTranscript = "split";
  expect(await until(0)).toEqual([]);
});

/** What the app marks as the current match: the words Find reads of the rows its match is in, joined, from the match on. */
function matched({ rows, find }: MetalRowsHarness["app"]): string | undefined {
  const at = (id: string | undefined) => rows.findIndex((row) => row.id === id);
  if (!find?.rows) return undefined;
  const drawn = rows.slice(at(find.rows[0]), at(find.rows[1]) + 1).flatMap((row) => {
    const said = row.find && row.label?.slice(...row.find);
    return [said, row.cmd, row.text].filter((words) => words !== undefined);
  });
  const all = drawn.flatMap((words) =>
    [...words.matchAll(new RegExp(find.q, "gi"))].map((match) => words.slice(match.index, match.index + 24)),
  );
  return all[Math.min(find.nth ?? 0, all.length - 1)];
}

test("Find names the match its reader is on by the rows it is drawn in, and a new one at each step", async () => {
  const b = new SimBuilder("found", "matches in prompts, replies and calls").prompt("Where is the oak?");
  b.tool("grep oak trees.txt", { ms: 400 }).say("The oak by the gate, and one oak more.").turnEnd();
  const scenario = b.prompt("Any elms?").say("Not one.").turnEnd().build();
  const pane = await chat(scenario);
  await pane.at(lastStep(scenario));
  expect(pane.app.find).toBeUndefined();

  const last = await pane.find((find) => find.show("OAK"));
  expect(last).toMatchObject({ q: "OAK", nth: 1 });
  expect(matched(pane.app)).toBe("oak more.");
  const steps = [last!.step];
  // The call is in the turn's closed fold, which Find opens.
  expect(drawnWords(pane.app.rows).join("\n")).not.toContain("grep oak");
  for (const said of ["oak by the gate, and one", "oak trees.txt", "oak?"]) {
    steps.push((await pane.find((find) => find.previous()))!.step);
    // The transcript opens the lines inside it (FindReveal), which no transcript here does.
    await openAll(pane);
    expect(matched(pane.app)).toBe(said);
  }
  expect(new Set(steps).size).toBe(4);
  // What the app has no change to hear of is not said again; a new list has it all.
  const before = pane.app.batches.length;
  await pane.settle();
  expect(pane.app.batches.slice(before)).toEqual([]);
  const now = pane.app.find;
  await pane.ask(false);
  await pane.ask(true);
  expect(pane.app.find).toEqual(now!);
  expect(await pane.find((find) => find.hide())).toEqual({ q: "" });
});

test("Find reads of a call's line what it reads in the page, and nothing of a line that sums up others", async () => {
  const b = new SimBuilder("labels", "commands, one described, and a call").prompt("Tidy the garden.");
  const run = (id: string, command: string, description?: string) =>
    call(b, id, { title: command, kind: "execute", rawInput: { command, ...(description && { description }) } }, {});
  run("run-1", "prune roses");
  run("run-2", "cd /garden && prune hedges");
  run("run-3", "prune shed", "Tidy the shed");
  call(b, "ask-1", { title: "forecast", kind: "other" }, {});
  const scenario = b.say("All tidy.").turnEnd().build();
  const pane = await chat(scenario);
  await pane.at(lastStep(scenario));
  for (const kind of ["head", "line"])
    await pane.press(pane.app.rows.find((row) => row.k === kind && row.toggle && !row.open)!.id);
  const read = () =>
    pane.app.rows.flatMap((row) =>
      row.k === "line" ? [`${row.label} | ${row.find ? row.label!.slice(...row.find) : ""}`] : [],
    );
  const [, ...calls] = read();
  expect(calls).toEqual([
    "Ran prune roses | prune roses",
    "Ran prune hedges | prune hedges",
    // Its command is in its card, which Find opens.
    "Tidy the shed | ",
    expect.stringMatching(/^(.*forecast) \| \1$/),
  ]);
  expect(read()[0]).toEndWith(" | ");
  await pane.press(pane.app.rows.find((row) => row.label === "Ran prune roses")!.id);
  expect(read()[1]).toBe("Ran prune roses | ");
});

test("Find starts at the app's reader while the app alone draws the transcript", async () => {
  const b = new SimBuilder("three", "one match a turn");
  for (const place of ["gate", "pond", "wall"])
    b.prompt(`What is by the ${place}?`).say(`An oak, by the ${place}.`).turnEnd();
  const scenario = b.build();
  const pane = await chat(scenario);
  await pane.at(lastStep(scenario));
  const { dataset } = pane.dom.window.document.documentElement;
  dataset.metalTranscript = "solo";
  const [first] = pane.rows().filter((row) => row.kind === "assistant");
  await pane.following(false, first!.id);
  await pane.find((find) => find.show("oak"));
  expect(matched(pane.app)).toBe("oak, by the gate.");
  await pane.find((find) => find.hide());
  await pane.following(true);
  await pane.find((find) => find.show("oak"));
  expect(matched(pane.app)).toBe("oak, by the wall.");
});
