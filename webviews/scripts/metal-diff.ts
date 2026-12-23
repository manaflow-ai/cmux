// The Metal transcript's differential check, its driver (src/agent-session/acpmux/sim/metal/README.md). The Swift
// test AgentPaneMetalDiffTests runs it through scripts/cmux-next/metal-transcript-diff.sh and answers its replays:
// this process makes the chats, folds each through React, asks the Swift side what the Metal side draws for the same
// records, compares, shrinks each class of difference to its smallest chat and exits 1 naming them.
//
//   --seeds A..<B          seeded adversarial chats A to B-1 (streams.ts `generate`)
//   --fixtures --shard I/N the fixed chats (fixtures.ts), every Nth from the Ith
//   --budget SECONDS       stop starting chats (and shrinking) after this long (default 150)
//   --owner I/N            this shard's share of the shrinking (default: seeds A..<B as A/20 of 16, else --shard)
//
// Two arms run on every chat. The records arm: React's rows against the Metal half's own reading of the records
// (AgentPaneMetalFeed). The page arm (test/support/metalDiffPage.ts): the page's row source on the same records, its list
// held against its own components (`rows ...` classes, the page's to answer for), then its posts replayed into a pane whose
// Metal half draws them (`metal ...` classes, the Metal half's).
//
// Protocol: one JSON object a line. Stdin: the Swift side's hello ({op:"hello", marks}), then one answer a replay.
// Stdout: lines starting "\u0001MD " are requests ({op:"replay", id, ...}) and the end ({op:"done", report}); any
// other line is the log. A minimal chat is printed as `METALDIFF-MIN <class> <chat JSON>` (a step's artifacts come
// back only when it passes, so the log carries them).
import { createInterface } from "node:readline";
import type { EventRecord } from "../src/agent-session/acpmux/eventRecord";
import {
  type Answer,
  check,
  type Fault,
  type Layout,
  layoutOf,
  recordName,
  type Replay,
  type Sighting,
} from "../src/agent-session/acpmux/sim/metal/check";
import { compareDrawn, type DrawnRow } from "../src/agent-session/acpmux/sim/metal/pageCompare";
import { pageRun } from "../test/support/metalDiffPage";
import type { Marks } from "../src/agent-session/acpmux/sim/metal/compare";
import { type Fixture, fixtures } from "../src/agent-session/acpmux/sim/metal/fixtures";
import { installDom } from "../src/agent-session/acpmux/sim/metal/react";
import {
  type Chat,
  generate,
  type PageAction,
  pageActions,
  records,
  shrinks,
} from "../src/agent-session/acpmux/sim/metal/streams";

const args = process.argv.slice(2);
const option = (name: string) => {
  const at = args.indexOf(name);
  return at >= 0 ? args[at + 1] : undefined;
};
const budget = Number(option("--budget") ?? 150) * 1000;
const started = Date.now();
const elapsed = () => Date.now() - started;

const lines = createInterface({ input: process.stdin })[Symbol.asyncIterator]();
const readLine = async () => {
  const next = await lines.next();
  if (next.done) throw new Error("the Swift side closed its end");
  return JSON.parse(next.value) as Record<string, unknown>;
};
// Every write resolves once the pipe took it: process.exit drops what a pipe has not taken yet.
const write = (text: string) => new Promise<void>((done) => process.stdout.write(text, () => done()));
const send = (object: unknown) => write(`\u0001MD ${JSON.stringify(object)}\n`);
const log = (line: string) => write(`${line.replaceAll("\u0001", "")}\n`);

const hello = await readLine();
const marks = hello.marks as Marks;
await installDom();

let ids = 0;
const replay: Replay = async (request) => {
  ids += 1;
  await send({ op: "replay", id: ids, ...request });
  return (await readLine()) as unknown as Answer;
};

/** The Swift side's answer to a replay of the page's posts (AgentPaneMetalDiffTests `replayPosts`). */
type PostsAnswer = {
  layouts: {
    steps: { keep: number; rows: DrawnRow[]; count: number }[];
    faults: Fault[];
    lost: { step: number; post: number }[];
    width: number;
  }[];
};
const replayPosts = async (request: { steps: string[][]; layouts: Layout[]; session: string; harness: string }) => {
  ids += 1;
  await send({ op: "replay", kind: "posts", id: ids, ...request });
  return (await readLine()) as unknown as PostsAnswer;
};

const pageLayouts = (steps: number): Layout[] => [
  { name: "page-wide", width: 900, height: 700 },
  { name: "page-resized", width: 900, height: 700, resizeAt: Math.max(1, Math.floor(steps / 2)), resizeWidth: 320 },
];
/** Records after which the page's list is held against its components even in a long chat (it draws every row again). */
const ENDS = new Set(["turn_end", "turn_result", "turn_error", "stopping", "status", "user_message", "steer_read"]);

/** The page arm on one chat: the classes it shows, at the layouts in `only` (all by default; none: the page's own alone). */
async function pageCheck(
  list: readonly EventRecord[],
  sessionId: string,
  family: string,
  actions: readonly PageAction[],
  only?: (layout: string) => boolean,
): Promise<Sighting[]> {
  const found = new Map<string, Sighting>();
  const see = (sighting: Sighting) => {
    if (!found.has(sighting.cls)) found.set(sighting.cls, sighting);
  };
  const checks = (index: number) =>
    list.length <= 150 || index % 4 === 0 || index === list.length - 1 || ENDS.has(list[index]!.kind);
  const run = await pageRun(list, sessionId, family, actions, checks);
  for (const fault of run.faults)
    see({
      cls: `rows ${fault.cls}`,
      step: fault.step,
      record: recordName(list[fault.step]),
      layout: "page",
      message: fault.detail,
    });
  const layouts = pageLayouts(list.length).filter((layout) => !only || only(layout.name));
  if (!layouts.length || !run.steps.length) return [...found.values()];
  const kinds = new Map(run.steps.flatMap((step) => step.rows.map((row) => [row.id, row.k] as const)));
  const answer = await replayPosts({
    steps: run.steps.map((step) => step.posts),
    layouts,
    session: sessionId,
    harness: family,
  });
  answer.layouts.forEach((laid, at) => {
    const layout = layouts[at]!.name;
    const drawn: DrawnRow[] = [];
    laid.steps.forEach((step, index) => {
      drawn.splice(step.keep, drawn.length - step.keep, ...step.rows);
      drawn.length = step.count;
      for (const d of compareDrawn(drawn, run.steps[index]?.rows ?? []))
        see({ cls: `metal ${d.cls}`, step: index, record: recordName(list[index]), layout, message: d.detail });
    });
    for (const fault of laid.faults)
      see({
        cls: `metal geometry ${fault.what} ${kinds.get(fault.item) ?? "?"}`,
        step: fault.step,
        record: recordName(list[fault.step]),
        layout,
        message: `${fault.what} at width ${fault.width}: row ${fault.item} (#${fault.itemIndex}) block ${fault.block}: ${fault.detail}`,
      });
    for (const lost of laid.lost)
      see({
        cls: "metal lost the list",
        step: lost.step,
        record: recordName(list[lost.step]),
        layout,
        message: `the app answered post ${lost.post} of step ${lost.step} with a resync`,
      });
  });
  return [...found.values()];
}

type Chatted = Fixture & { actions: readonly PageAction[] };
let chats: Chatted[];
const seeds = option("--seeds");
if (seeds) {
  const [from, to] = seeds.split("..<").map(Number) as [number, number];
  chats = Array.from({ length: to - from }, (_, index) => {
    const chat = generate(from + index);
    const list = records(chat);
    return {
      name: chat.name,
      family: chat.family,
      sessionId: list[0]?.sessionId ?? "",
      records: list,
      chat,
      actions: pageActions(chat),
    };
  });
} else {
  const [shard, of] = (option("--shard") ?? "0/1").split("/").map(Number) as [number, number];
  chats = fixtures()
    .filter((_, index) => index % of === shard)
    .map((fixture) => ({ ...fixture, actions: fixture.chat ? pageActions(fixture.chat) : [] }));
}

type Found = Sighting & { chat: string; chats: string[]; source?: Chat };
/** Whether a class is the page arm's, and so shrunk by it. */
const paged = (found: Sighting) => found.layout.startsWith("page");
const classes = new Map<string, Found>();
let checked = 0;
/** Chats that differed, in all and by arm. */
const differed = { any: 0, records: 0, rows: 0, metal: 0 };
for (const fixture of chats) {
  if (elapsed() > budget * 0.6) break;
  const own = await check(fixture.records, fixture.sessionId, fixture.family, replay, marks);
  const page = await pageCheck(fixture.records, fixture.sessionId, fixture.family, fixture.actions);
  const sightings = Object.assign([...own, ...page], { lags: own.lags });
  checked += 1;
  const rows = page.filter((s) => s.cls.startsWith("rows ")).length;
  differed.any += sightings.length > 0 ? 1 : 0;
  differed.records += own.length > 0 ? 1 : 0;
  differed.rows += rows > 0 ? 1 : 0;
  differed.metal += page.length - rows > 0 ? 1 : 0;
  for (const sighting of sightings) {
    const known = classes.get(sighting.cls);
    if (known) known.chats.push(fixture.name);
    else classes.set(sighting.cls, { ...sighting, chat: fixture.name, chats: [fixture.name], source: fixture.chat });
  }
  await log(
    `metal-diff: ${fixture.name}: ${fixture.records.length} records, ${fixture.actions.length} page action(s), ` +
      `${own.length} records-arm class(es), ${rows} page-rows, ${page.length - rows} page-metal, ${sightings.lags} one-record lag(s)`,
  );
  for (const s of sightings)
    await log(`metal-diff:   ${s.cls} @ step ${s.step} (${s.record}) ${s.layout}: ${s.message.split("\n")[0]}`);
}

/** The smallest chat that still shows `found`'s class by `deadline` (ms into the run): the first smaller chat that
 *  does, again, until none does. */
async function shrink(
  found: Found,
  deadline: number,
): Promise<{ chat: Chat; sighting: Sighting; tries: number } | undefined> {
  if (!found.source) return undefined;
  let chat = found.source,
    sighting: Sighting = found,
    tries = 0;
  for (let progress = true; progress && elapsed() < deadline;) {
    progress = false;
    for (const smaller of shrinks(chat)) {
      if (elapsed() > deadline) break;
      tries += 1;
      const list = records(smaller);
      const sid = list[0]?.sessionId ?? "";
      const seen = (
        paged(found)
          ? await pageCheck(list, sid, smaller.family, pageActions(smaller), (layout) => layout === found.layout)
          : await check(list, sid, smaller.family, replay, marks, layoutOf(found), found.layout === "cold")
      ).find((s) => s.cls === found.cls);
      if (seen) {
        chat = smaller;
        sighting = seen;
        progress = true;
        break;
      }
    }
  }
  return { chat, sighting, tries };
}

// Every run of a check is split over shards (owner I of N): a class seen in many chats here is shrunk by the shard
// that owns it (a hash of its name), so the shards share the shrinking; one seen once or twice is shrunk here too.
const [owner, owners] = (
  option("--owner") ?? (seeds ? `${Math.floor(Number(seeds.split("..<")[0]) / 20)}/16` : (option("--shard") ?? "0/1"))
)
  .split("/")
  .map(Number) as [number, number];
const hash = (text: string) => Array.from(text).reduce((sum, char) => (sum * 31 + char.codePointAt(0)!) >>> 0, 7);
const mine = [...classes.values()].filter((found) => found.chats.length <= 2 || hash(found.cls) % owners === owner);
const report: string[] = [];
let left = mine.length;
for (const found of classes.values()) {
  report.push(
    `DIVERGENCE ${found.cls}: in ${found.chats.length} chat(s) (${found.chats.slice(0, 6).join(", ")}${found.chats.length > 6 ? ", ..." : ""})`,
  );
  report.push(`  first: ${found.chat} step ${found.step} (${found.record}) at ${found.layout}`);
  report.push(`    ${found.message}`);
  if (!mine.includes(found)) {
    report.push(`  minimal: shrunk by shard ${hash(found.cls) % owners} of ${owners}`);
    continue;
  }
  // Each class it shrinks gets an equal share of what is left of the budget.
  const small = await shrink(found, elapsed() + Math.max(0, budget - elapsed()) / Math.max(1, left));
  left -= 1;
  if (small) {
    report.push(
      `  minimal (${small.tries} tries): ${small.chat.turns.length} turn(s), ${records(small.chat).length} records, step ${small.sighting.step} (${small.sighting.record}) at ${small.sighting.layout}`,
    );
    report.push(`    ${small.sighting.message}`);
    await log(`METALDIFF-MIN ${found.cls} ${JSON.stringify({ chat: { ...small.chat, name: found.cls } })}`);
  }
}
const skipped = chats.length - checked;
report.unshift(
  `metal-diff: ${checked} of ${chats.length} chat(s) checked${skipped ? ` (${skipped} left past the ${budget / 1000} s budget)` : ""}, ` +
    `${differed.any} differed (records arm ${differed.records}, page rows ${differed.rows}, page metal ${differed.metal}), ` +
    `${classes.size} class(es) of difference`,
);
for (const line of report) await log(line);
await send({ op: "done", report: report.join("\n") });
process.exit(classes.size > 0 ? 1 : 0);
