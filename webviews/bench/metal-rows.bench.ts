// l10n-allow-file: bench output.
// What keeping the app's Metal rows costs the page (src/agent-session/acpmux/metalRows): a chat of about
// 1,000 and 10,000 rows, then a reply streamed into it. `bun bench/metal-rows.bench.ts`.
import { AcpmuxDirectClient } from "../src/agent-session/acpmux/direct";
import { turnViewFrom } from "../src/agent-session/acpmux/conversation/turns";
import { skillWords } from "../src/agent-session/acpmux/conversation/skillWords";
import { translatorFor } from "../src/agent-session/acpmux/i18n";
import type { Capture, MetalEnv } from "../src/agent-session/acpmux/metalRows/drawn";
import { Cards } from "../src/agent-session/acpmux/metalRows/cards";
import { Charts } from "../src/agent-session/acpmux/metalRows/charts";
import { Clips } from "../src/agent-session/acpmux/metalRows/clips";
import { Pictures } from "../src/agent-session/acpmux/metalRows/pictures";
import { promptWords } from "../src/agent-session/acpmux/metalRows/promptWords";
import { RowSource } from "../src/agent-session/acpmux/metalRows/RowSource";
import type { AcpmuxSnapshot } from "../src/agent-session/acpmux/model";
import { gardenChunk, gardenRun } from "../test/support/metalBenchChat";

const CHUNKS = 300;
const base: MetalEnv = {
  t: translatorFor("en"),
  language: "en",
  sessionId: "bench",
  view: "normal",
  keepThoughts: false,
  cwd: "/garden",
  clockOffset: 0,
  readOnly: false,
  countsWork: false,
  turn: {
    forks: "any",
    messages: false,
    sendsAgain: true,
    interrupted: false,
    capacityTurn: undefined,
    workingLabels: "",
    renders: undefined,
  },
  wraps: { file: () => false, output: () => true },
  folds: undefined,
  turnOpen: () => false,
  toggleTurn: () => {},
  fork: undefined,
  lay: () => {},
  unread: undefined,
  previews: undefined,
  actions: {
    turns: { edits: undefined, turns: new Map(), forks: "any" },
    marks: undefined,
    reading: undefined,
    times: true,
    editing: undefined,
    chief: { id: "chief", face: undefined },
  },
  recordOf: () => undefined,
  now: Date.now,
  markdown: undefined,
  references: () => undefined,
  scopeAt: () => null,
  repositoryAt: () => "example-org/garden",
};
/** What a reply's Markdown is drawn with: a chat with no helpers and nothing named. */
const markdown: MetalEnv["markdown"] = {
  env: {
    t: base.t,
    readOnly: false,
    subsessions: null,
    sessions: undefined,
    opensPanel: true,
    fileIcon: "typed",
    pictures: new Pictures(
      { later: (work) => void setTimeout(work), clock: () => performance.now() },
      () => {},
      () => {},
    ),
    clips: new Clips(
      () => {},
      () => {},
    ),
    charts: new Charts(
      { later: (work) => void setTimeout(work), clock: () => performance.now() },
      () => {},
      () => {},
      () => {},
    ),
    cards: new Cards(() => {}),
  },
  reply: {},
  prompt: (row) =>
    promptWords(row, {
      t: base.t,
      language: base.language,
      added: undefined,
      skills: skillWords(undefined),
      links: {},
      view: "inline",
    }),
};

async function run(turns: number, open: boolean, blocks: boolean) {
  const env = blocks ? { ...base, markdown } : base;
  const scenario = gardenRun(turns);
  let seq = scenario.events.at(-1)!.seq;
  let at = scenario.events.at(-1)!.at + 1_000;
  const steps: number[] = [];
  const record = (dir: string, kind: string, msg: Record<string, unknown>) => {
    seq += 1;
    at += 50;
    scenario.events.push({ sessionId: scenario.sessionId, seq, at, dir, kind, msg });
    return seq;
  };
  record("mux", "user_message", { text: "One more, at length.", promptId: "p-last", turnId: "t-last", client: "pane" });
  record("mux", "turn_started", { turnId: "t-last", promptId: "p-last" });
  for (let chunk = 0; chunk < CHUNKS; chunk += 1)
    steps.push(
      record("in", "agent_message_chunk", {
        jsonrpc: "2.0",
        method: "session/update",
        params: {
          sessionId: "agent-1",
          update: {
            sessionUpdate: "agent_message_chunk",
            messageId: "m-last",
            content: { type: "text", text: gardenChunk(chunk) },
          },
        },
      }),
    );
  let snapshot: AcpmuxSnapshot | undefined;
  const client = AcpmuxDirectClient.replay(scenario.sessionId, scenario.events, (next) => (snapshot = next));
  client.seekReplay(steps[0]! - 1);
  let last: ReturnType<typeof turnViewFrom> | undefined;
  const rowIds = new Set<string>();
  const folds = { has: (id: string) => (open ? !id.includes("p-last") : rowIds.has(id)) } as ReadonlySet<string>;
  const view = () => {
    last = turnViewFrom(snapshot!.rows, folds, { now: at, working: true }, last);
    return last.rows;
  };
  const slices: number[] = [];
  let posts = 0;
  let bytes = 0;
  const waiting: (() => void)[] = [];
  let mounted: readonly Capture[] = [];
  const timed = (work: () => void) => {
    const from = performance.now();
    work();
    slices.push(performance.now() - from);
  };
  const source = new RowSource(
    "bench",
    {
      post: (batch) => {
        posts += 1;
        bytes += JSON.stringify({ batch: JSON.stringify(batch) }).length;
        return Promise.resolve({});
      },
      later: (work) => waiting.push(work),
      clock: () => performance.now(),
      gaveUp: () => {},
      // As CapturedRow.tsx reads: each once as it is mounted, not those that stay.
      capture: (wanted) => {
        const fresh = wanted.filter((one) => !mounted.includes(one));
        mounted = wanted;
        if (fresh.length)
          waiting.push(() =>
            fresh.forEach((one) => source.captured(one, [{ id: one.row.id, v: 0, k: "note", label: "card" }], [])),
          );
      },
    },
    1,
  );
  const settle = async () => {
    for (;;) {
      await new Promise((done) => setTimeout(done, 0));
      const work = waiting.shift();
      if (!work) break;
      timed(work);
    }
  };
  const rows = view();
  timed(() => source.update(rows, env));
  await settle();
  const first = {
    slices: slices.length,
    longest: Math.max(...slices),
    worst: slices
      .map((ms, n) => `#${n} ${ms.toFixed(1)}`)
      .filter((one) => Number(one.split(" ")[1]) > 3.2)
      .join(", "),
    total: slices.reduce((a, b) => a + b, 0),
    posts,
    bytes,
  };
  slices.length = 0;
  posts = 0;
  bytes = 0;
  const perChunk: number[] = [];
  for (const step of steps) {
    client.seekReplay(step);
    const next = view();
    const from = performance.now();
    source.update(next, env);
    let spent = performance.now() - from;
    // The post and its diff run in the microtask after it.
    const posting = performance.now();
    await Promise.resolve();
    spent += performance.now() - posting;
    perChunk.push(spent);
    await settle();
  }
  const slowest = perChunk
    .map((ms, chunk) => ({ ms, chunk }))
    .sort((a, b) => b.ms - a.ms)
    .slice(0, 3)
    .map(({ ms, chunk }) => `#${chunk} ${ms.toFixed(1)}`);
  perChunk.sort((a, b) => a - b);
  const at2 = (q: number) => perChunk[Math.min(perChunk.length - 1, Math.floor(perChunk.length * q))]!.toFixed(3);
  console.log(
    `${rows.length} transcript rows (${open ? "every turn open" : "turns folded"}, ${blocks ? "blocks" : "source"}): first list ${first.total.toFixed(1)} ms in ${first.slices} slices, longest ${first.longest.toFixed(2)} ms (over 3.2: ${first.worst || "none"}), ${first.posts} posts, ${(first.bytes / 1024).toFixed(0)} KB; ` +
      `chunk p50 ${at2(0.5)} ms, p95 ${at2(0.95)} ms, max ${at2(1)} ms (${slowest.join(", ")}); ${(bytes / steps.length).toFixed(0)} bytes a chunk`,
  );
}

for (const turns of [160, 1600])
  for (const open of [false, true]) for (const blocks of [false, true]) await run(turns, open, blocks);
