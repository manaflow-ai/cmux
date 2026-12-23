// The posts the page sends for a few invented chats, as the app's tests replay them
// (CmuxNextAgentPaneTests `AgentPaneMetalPageRowsTests`): one fixture a chat, its steps in order, each
// with the chat's records up to it, the posts the page made of them and, for a press in the app, the
// press it answers.
import { act } from "react";
import { call, diff } from "./metalCalls";
import { metalRowsHarness } from "./metalRowsHarness";
import type { ChiefFace } from "../../src/agent-session/acpmux/chiefFace";
import type { MetalBatch, MetalRow } from "../../src/agent-session/acpmux/metalRows/schema";
import { SimBuilder, type SimScenario } from "../../src/agent-session/acpmux/sim/script";

type Step = {
  label: string;
  press?: { id: string; action: string };
  /** The pictures the app asked for. */
  pics?: string[];
  records: SimScenario["events"];
  posts: MetalBatch[];
};
export type PostsFixture = { session: string; steps: Step[] };

/** What to do next: go to the last step of a longer build of the same chat, press a row, ask for pictures, or
 * have the Chief known by another `face`. */
type Go = {
  label: string;
  to?: number;
  press?: (rows: readonly MetalRow[]) => MetalRow | undefined;
  pics?: (rows: readonly MetalRow[]) => string[];
  face?: ChiefFace;
};

const last = (scenario: SimScenario) => scenario.steps.length - 1;
const head = (rows: readonly MetalRow[]) => rows.find((row) => row.k === "head")!;

/** A turn the agent starts on its own, with no message before it, to say `words`. */
export function answersAlone(b: SimBuilder, words: string): void {
  const turn = (state: string) => ({ id: "bgturn-1", state, trigger: "task_notification" });
  b.record("mux", "background_turn", turn("started"), 200).record("mux", "status", { status: "running" }, 10);
  b.say(words);
  b.record("mux", "background_turn", turn("ended"), 200).record("mux", "status", { status: "ready" }, 10);
}

const running = (): [SimScenario, Go[]] => {
  const b = new SimBuilder("running", "finished calls fold while the turn runs").prompt("Tidy the garden shed list.");
  b.say("I'll look at the list first.");
  for (const command of ["cat shed.txt", "sort shed.txt", "uniq shed.txt"]) b.tool(command, { ms: 400 });
  b.tool("wc -l shed.txt", { open: true });
  const live = last(b.build());
  b.toolEnd("call-4").say("Twelve things, sorted.").turnEnd();
  return [
    b.build(),
    [
      { label: "running", to: live },
      { label: "opened", press: head },
      { label: "closed", press: head },
      { label: "ended", to: last(b.build()) },
    ],
  ];
};

const midText = (): [SimScenario, Go[]] => {
  const b = new SimBuilder("mid-text", "a message sent while the reply's text streams").prompt(
    "Write the garden guide.",
  );
  b.say("The guide has two parts. The first covers the ", { chunks: 1, messageId: "m-1", segment: "s-1" });
  const before = last(b.build());
  b.steer("Also add the pond", { readMs: false });
  const sent = last(b.build());
  const { promptId } = b.build().events.at(-1)!.msg!;
  b.say("beds and the paths between them.", { chunks: 2, messageId: "m-1", segment: "s-1" });
  const during = last(b.build());
  b.record("mux", "steer_read", { promptId, turnId: b.current().turnId }, 200, "steer_read");
  b.say("The pond: keep it shaded.", { chunks: 2, messageId: "m-2", segment: "s-2" }).turnEnd();
  return [
    b.build(),
    [
      { label: "streaming", to: before },
      { label: "sent", to: sent },
      { label: "during", to: during },
      { label: "ended", to: last(b.build()) },
    ],
  ];
};

const stopped = (): [SimScenario, Go[]] => {
  const b = new SimBuilder("stopped", "a stop while the reply's text streams").prompt("Write the garden guide.");
  b.say("The guide has two parts. The first covers the", { chunks: 3, messageId: "m-1" });
  const before = last(b.build());
  b.stop();
  return [
    b.build(),
    [
      { label: "streaming", to: before },
      { label: "stopped", to: last(b.build()) },
    ],
  ];
};

const alone = (): [SimScenario, Go[]] => {
  const b = new SimBuilder("alone", "a background command ends after the turn, and the agent says so on its own");
  b.prompt("Count the seeds in the shed.").background("count seeds", { ms: 4_000 });
  b.say("Counting them in the background.").turnEnd();
  const first = last(b.build());
  answersAlone(b.backgroundEnds(), "There are forty seeds.");
  return [
    b.build(),
    [
      { label: "ended", to: first },
      { label: "answered", to: last(b.build()) },
    ],
  ];
};

const says = (text: string) => ({ content: [{ type: "content", content: { type: "text", text } }] });
/** A turn of every common kind of call: read, written, edited, searched, fetched, failed, an MCP server's. */
export const workshop = (ends = true): SimScenario => {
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
      rawInput: { command: "cd /garden/shed && measure oak | tail -3", description: "Measure the oak" },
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
    says("Robins nest in April."),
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

/** The first line that opens and is shut. */
const shut = (rows: readonly MetalRow[]) =>
  rows.find((row) => (row.k === "head" || row.k === "line") && row.toggle && !row.open);

/** The first of any kind that opens and is shut. */
const closed = (rows: readonly MetalRow[]) =>
  rows.find((row) => (row.k === "head" || row.k === "line" || row.k === "note") && row.toggle && !row.open);

/** Every kind of call, then each line of it opened, one press after another. */
const opened = (): [SimScenario, Go[]] => {
  const scenario = workshop();
  const presses = Array.from({ length: 16 }, (_, at): Go => ({ label: `opened ${at + 1}`, press: shut }));
  return [scenario, [{ label: "ended", to: last(scenario) }, ...presses]];
};

/** Calls of two servers, opened to their Raw: one with arguments, one with none that answers in Markdown, and a script. */
const calls = (): [SimScenario, Go[]] => {
  const b = new SimBuilder("calls", "calls of two servers, opened").prompt("Plan the beds.");
  const ask = (id: string, tool: string, rawInput: Record<string, unknown> | undefined, answer: string) =>
    call(
      b,
      id,
      { title: tool, kind: "other", ...(rawInput && { rawInput }), _meta: { claude: { tool } } },
      says(answer),
    );
  ask("mcp-1", "mcp__garden__plan_beds", { bed: "north", days: 3 }, "Dry until Friday");
  ask("mcp-2", "mcp__garden__list_beds", undefined, "# Beds\n\n- **north**: dry\n- south: wet\n\nTwo in all.");
  const script = "const beds = await garden.list();\nreturn { beds: beds.length };";
  const answer = { calls: 2, call_log: [{ name: "garden_list", ok: true }], logs: ["counting"], result: { beds: 2 } };
  ask("mcp-3", "mcp__cmux__cmux_exec", { script }, JSON.stringify(answer));
  const scenario = b.say("Two beds, one dry.").turnEnd().build();
  const presses = Array.from({ length: 12 }, (_, at): Go => ({ label: `opened ${at + 1}`, press: closed }));
  return [scenario, [{ label: "ended", to: last(scenario) }, ...presses]];
};

/** Three messages to other chats: from a shell, one whose words are in a file, and by the server's tool. */
export const sentMessages = (): SimScenario => {
  const b = new SimBuilder("messages", "messages to other chats").prompt("Tell the others.");
  const run = (id: string, command: string) =>
    call(b, id, { title: command, kind: "execute", rawInput: { command } }, says("Sent."));
  run("send-1", "acpmux send shed 'The pump is **off** until noon.'");
  run("send-2", 'acpmux send gate "$(cat note.md)"');
  const tool = "mcp__acpmux__send";
  const rawInput = { to: "pond", text: "The fish are fed.\n\nNothing else today." };
  call(b, "send-3", { title: tool, kind: "other", rawInput, _meta: { claude: { tool } } }, says("Sent to pond."));
  return b.build();
};
const messages = (): [SimScenario, Go[]] => {
  const scenario = sentMessages();
  const presses = Array.from({ length: 12 }, (_, at): Go => ({ label: `opened ${at + 1}`, press: closed }));
  return [scenario, [{ label: "sent", to: last(scenario) }, ...presses]];
};

/** A turn that changed three files, its card opened. */
export const threeFiles = (): SimScenario => {
  const b = new SimBuilder("files", "a turn that changed three files").prompt("Move the beds.");
  const edit = (id: string, name: string, from: string | null, to: string) =>
    call(b, id, { title: `Edit ${name}`, kind: "edit" }, { content: [diff(`/garden/${name}`, from, to)] });
  edit("edit-1", "beds.ts", "north: 2\nsouth: 1\n", "north: 3\nsouth: 1\n");
  edit("edit-2", "paths.ts", "gravel\n", "bark\ngravel\n");
  edit("edit-3", "map.ts", null, "north, south, pond\n");
  return b.say("The beds are moved.").turnEnd().build();
};
const files = (): [SimScenario, Go[]] => {
  const scenario = threeFiles();
  const card = (rows: readonly MetalRow[]) => rows.find((row) => row.k === "edit");
  return [
    scenario,
    [
      { label: "ended", to: last(scenario) },
      { label: "opened", press: card },
    ],
  ];
};

/** The Chief by its name and its picture, one grey pixel, and by letters. */
const SCOUT = {
  name: "Scout",
  src: "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAAAAAA6fptVAAAACklEQVR4nGNoAAAAggCBd81ytgAAAABJRU5ErkJggg==",
};
const LETTERS = { name: "Scout", text: "SC" };

/** A chat the Chief began: what it saw and a short task, then what it saw, opened, and one of nine lines, opened and shut, a
 * message with neither, and one of the person's. */
const chief = (): [SimScenario, Go[]] => {
  const b = new SimBuilder("chief", "prompts the Chief sent");
  const saw =
    "<chat>\nfern: the shed is dry, and the can is by the door\nmoss: the pond is low\n</chat>\n\nYour task:\n\n";
  const sent = (words: string, id: string) => b.prompt(words, 1_000, { promptId: `optchat-${id}` });
  const beds = Array.from({ length: 9 }, (_, at) => `${at + 1}. Turn bed ${at + 1}.`).join("\n");
  sent(`${saw}Fill the pond.`, "task:1").say("The pond is full.").turnEnd();
  sent(`${saw}${beds}`, "task:2").say("All turned.").turnEnd();
  sent("Now rest.", "tell:3").say("Resting.").turnEnd();
  b.prompt("Water the ferns.").say("Done.").turnEnd();
  const scenario = b.build();
  const long = (rows: readonly MetalRow[]) => rows.find((row) => row.k === "prompt" && row.fold);
  const pics = (rows: readonly MetalRow[]) => [...new Set(rows.flatMap(({ from }) => from?.pic ?? []))];
  return [
    scenario,
    [
      { label: "ended", to: last(scenario) },
      { label: "picture", pics },
      { label: "context opened", press: (rows) => rows.filter(({ look }) => look === "context").at(-1) },
      { label: "opened", press: long },
      { label: "closed", press: long },
      { label: "letters", face: LETTERS },
    ],
  ];
};

export const POSTS = { running, "mid-text": midText, stopped, alone, workshop: opened, files, calls, messages, chief };
/** Those an app that draws Markdown asks for. */
const DRAWN: readonly (keyof typeof POSTS)[] = ["calls", "messages", "chief"];

/** `posts` of a list as a fixture has them: numbered from 1, and without the theme's colours and the chat's look, which a page
 * with no stylesheet does not know (test/metal-colors.browser.test.ts records those). */
export const numbered = (posts: readonly MetalBatch[], first: number): MetalBatch[] =>
  posts.map(({ colors: _colors, look: _look, ...post }) => ({ ...post, g: post.g - first + 1 }));

/** The page forgets who the Chief is and asks its host. */
async function askAgain(): Promise<void> {
  const { loadChiefFace, setChiefFaceHost } = await import("../../src/agent-session/acpmux/chiefFace");
  const { DEFAULT_CHIEF } = await import("../../src/agent-session/acpmux/managedBy");
  setChiefFaceHost(undefined);
  await act(async () => void (await loadChiefFace(DEFAULT_CHIEF)));
}

/** Records fixture `name`: the page's own posts. */
export async function recordPosts(name: keyof typeof POSTS): Promise<PostsFixture> {
  const [scenario, goes] = POSTS[name]();
  let face: ChiefFace = SCOUT;
  const host = (method: string) => (method === "chief.face" ? face : undefined);
  const pane = await metalRowsHarness(scenario, { markdown: DRAWN.includes(name), host });
  try {
    const steps: Step[] = [];
    let seen = 0;
    for (const go of goes) {
      const from = pane.app.batches.length;
      const row = go.press?.(pane.app.rows);
      if (go.press && !row) continue;
      const pics = go.pics?.(pane.app.rows);
      if (row) await pane.press(row.id, row.toggle);
      else if (pics) await pane.pictures(pics);
      else if (go.face) {
        face = go.face;
        await askAgain();
        await pane.settle();
      } else await pane.at(go.to!);
      const at = scenario.steps[go.to ?? 0];
      const seq = at?.type === "event" ? at.seq : 0;
      const records =
        go.to === undefined ? [] : scenario.events.filter((event) => event.seq > seen && event.seq <= seq);
      seen = Math.max(seen, seq);
      const press = row && { press: { id: row.id, action: row.toggle! } };
      steps.push({ label: go.label, ...press, ...(pics && { pics }), records, posts: pane.app.batches.slice(from) });
    }
    const first = pane.app.batches[0]!.g;
    for (const step of steps) step.posts = numbered(step.posts, first);
    return { session: scenario.sessionId, steps };
  } finally {
    await pane.close();
  }
}
