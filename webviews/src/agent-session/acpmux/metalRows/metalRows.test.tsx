// l10n-allow-file: test fixtures.
import { afterEach, expect, test } from "bun:test";
import { drawnWords, metalRowsHarness, type MetalRowsHarness } from "../../../../test/support/metalRowsHarness";
import { answersAlone } from "../../../../test/support/metalRowsPosts";
import type { MetalRow } from "./schema";
import { SCENARIOS } from "../sim/scenarios";
import { SimBuilder, type SimScenario } from "../sim/script";

let open: MetalRowsHarness | undefined;
afterEach(async () => {
  await open?.close();
  open = undefined;
});
const chat = async (scenario: SimScenario) => (open = await metalRowsHarness(scenario));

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

test("a page the app does not ask sends nothing, and one it asks sends the whole list", async () => {
  const scenario = busyTurn().build();
  const pane = await chat(scenario);
  await pane.ask(false);
  await pane.at(lastStep(scenario));
  expect(pane.app.batches).toHaveLength(0);
  await pane.ask(true);
  expect(pane.app.rows.filter((row) => row.k === "prompt")).toHaveLength(1);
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

/** One call as the harness reports it, whole: what it is, then how it ended. */
const call = (b: SimBuilder, id: string, first: Record<string, unknown>, end: Record<string, unknown>) => {
  const update = (sessionUpdate: string, fields: Record<string, unknown>) => ({
    jsonrpc: "2.0",
    method: "session/update",
    params: { sessionId: "agent-1", update: { sessionUpdate, toolCallId: id, ...fields } },
  });
  b.record("in", "tool_call", update("tool_call", { status: "in_progress", ...first }), 200);
  b.record("in", "tool_call_update", update("tool_call_update", { status: "completed", ...end }), 900);
};
const says = (text: string) => ({ content: [{ type: "content", content: { type: "text", text } }] });
const diff = (path: string, oldText: string | null, newText: string) => ({ type: "diff", path, oldText, newText });

/** A turn of every common kind of call: read, written, edited, searched, fetched, failed, an MCP server's. */
const workshop = (ends = true) => {
  const b = new SimBuilder("workshop", "every common kind of call in one turn").prompt("Put up the bird boxes.");
  const file = (name: string) => ({
    rawInput: { file_path: `/garden/${name}` },
    locations: [{ path: `/garden/${name}` }],
  });
  b.say("Reading the plans first.");
  call(b, "read-1", { title: "Read plans.md", kind: "read", ...file("plans.md") }, says("# Boxes\n\nFour of them."));
  call(b, "find-1", { title: 'grep "oak"', kind: "search", rawInput: { pattern: "oak" } }, says("plans.md:3: oak"));
  call(
    b,
    "run-1",
    { title: "ls -la boxes", kind: "execute", rawInput: { command: "ls -la boxes" } },
    says("box-1\nbox-2"),
  );
  b.think("The south wall is too warm. I'll use the oak.\n\nThe oak has two forks at the right height.");
  call(
    b,
    "run-2",
    {
      title: "measure",
      kind: "execute",
      rawInput: { command: "measure oak | tail -3", description: "Measure the oak" },
    },
    says("4.2 m"),
  );
  call(
    b,
    "run-3",
    { title: "nail box-1", kind: "execute", rawInput: { command: "nail box-1 --to oak" } },
    { status: "failed", ...says("Exit code 2\nnail: box-1: no such nail") },
  );
  b.say("One nail short. Changing the list.");
  call(
    b,
    "edit-1",
    { title: "Edit list.md", kind: "edit", ...file("list.md") },
    { content: [diff("/garden/list.md", "nails: 3\nboxes: 4\n", "nails: 12\nboxes: 4\nladder: 1\n")] },
  );
  call(
    b,
    "edit-2",
    { title: "Write map.md", kind: "edit", ...file("map.md") },
    { content: [diff("/garden/map.md", null, "oak: box-1, box-2\n")] },
  );
  call(
    b,
    "web-1",
    { title: "Fetch https://example.com/birds", kind: "fetch", rawInput: { url: "https://example.com/birds" } },
    says("Blue tits nest in April."),
  );
  call(
    b,
    "mcp-1",
    {
      title: "mcp__weather__forecast",
      kind: "other",
      rawInput: { place: "garden" },
      _meta: { claude: { tool: "mcp__weather__forecast" } },
    },
    says("Dry until Friday"),
  );
  if (!ends) return b.build();
  b.say("The boxes are up: two in the oak, two by the pond.");
  return b.turnEnd().build();
};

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
    const lines = (rows: string[]) =>
      rows.filter((line) => /^(line|head)/.test(line)).map((line) => line.split("\n")[0]);
    for (let round = 0; round < 40; round += 1) {
      const shut = pane.app.rows.find((row) => (row.k === "head" || row.k === "line") && row.toggle && !row.open);
      const app = lines(drawnWords(pane.app.rows.map((row) => ({ ...row, text: undefined }))));
      const components = lines(await pane.drawn());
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
