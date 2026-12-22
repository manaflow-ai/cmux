// The posts the page sends for a few invented chats, as the app's tests replay them
// (CmuxNextAgentPaneTests `AgentPaneMetalPageRowsTests`): one fixture a chat, its steps in order, each
// with the chat's records up to it, the posts the page made of them and, for a press in the app, the
// press it answers.
import { metalRowsHarness } from "./metalRowsHarness";
import type { MetalBatch, MetalRow } from "../../src/agent-session/acpmux/metalRows/schema";
import { SimBuilder, type SimScenario } from "../../src/agent-session/acpmux/sim/script";

type Step = {
  label: string;
  press?: { id: string; action: string };
  records: SimScenario["events"];
  posts: MetalBatch[];
};
export type PostsFixture = { session: string; steps: Step[] };

/** What to do next: go to the last step of a longer build of the same chat, or press a row. */
type Go = { label: string; to?: number; press?: (rows: readonly MetalRow[]) => MetalRow };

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

export const POSTS = { running, "mid-text": midText, stopped, alone };

/** Records fixture `name`: the page's own posts, its list numbered from 1. */
export async function recordPosts(name: keyof typeof POSTS): Promise<PostsFixture> {
  const [scenario, goes] = POSTS[name]();
  const pane = await metalRowsHarness(scenario);
  try {
    const steps: Step[] = [];
    let seen = 0;
    for (const go of goes) {
      const from = pane.app.batches.length;
      const row = go.press?.(pane.app.rows);
      if (row) await pane.press(row.id, row.toggle);
      else await pane.at(go.to!);
      const at = scenario.steps[go.to ?? 0];
      const seq = at?.type === "event" ? at.seq : 0;
      const records = row ? [] : scenario.events.filter((event) => event.seq > seen && event.seq <= seq);
      seen = Math.max(seen, seq);
      const press = row && { press: { id: row.id, action: row.toggle! } };
      steps.push({ label: go.label, ...press, records, posts: pane.app.batches.slice(from) });
    }
    const first = pane.app.batches[0]!.g;
    for (const step of steps) step.posts = step.posts.map((post) => ({ ...post, g: post.g - first + 1 }));
    return { session: scenario.sessionId, steps };
  } finally {
    await pane.close();
  }
}
