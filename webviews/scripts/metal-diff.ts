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
// Protocol: one JSON object a line. Stdin: the Swift side's hello ({op:"hello", marks}), then one answer a replay.
// Stdout: lines starting "\u0001MD " are requests ({op:"replay", id, ...}) and the end ({op:"done", report}); any
// other line is the log. A minimal chat is printed as `METALDIFF-MIN <class> <chat JSON>` (a step's artifacts come
// back only when it passes, so the log carries them).
import { createInterface } from "node:readline";
import { type Answer, check, layoutOf, type Replay, type Sighting } from "../src/agent-session/acpmux/sim/metal/check";
import type { Marks } from "../src/agent-session/acpmux/sim/metal/compare";
import { type Fixture, fixtures } from "../src/agent-session/acpmux/sim/metal/fixtures";
import { installDom } from "../src/agent-session/acpmux/sim/metal/react";
import { type Chat, generate, records, shrinks } from "../src/agent-session/acpmux/sim/metal/streams";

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
const log = (line: string) => write(`${line.replace(/\u0001/g, "")}\n`);

const hello = await readLine();
const marks = hello.marks as Marks;
await installDom();

let ids = 0;
const replay: Replay = async (request) => {
  ids += 1;
  await send({ op: "replay", id: ids, ...request });
  return (await readLine()) as unknown as Answer;
};

let chats: Fixture[];
const seeds = option("--seeds");
if (seeds) {
  const [from, to] = seeds.split("..<").map(Number) as [number, number];
  chats = Array.from({ length: to - from }, (_, index) => {
    const chat = generate(from + index);
    return { name: chat.name, family: chat.family, sessionId: records(chat)[0]?.sessionId ?? "", records: records(chat), chat };
  });
} else {
  const [shard, of] = (option("--shard") ?? "0/1").split("/").map(Number) as [number, number];
  chats = fixtures().filter((_, index) => index % of === shard);
}

type Found = Sighting & { chat: string; chats: string[]; source?: Chat };
const classes = new Map<string, Found>();
let checked = 0;
for (const fixture of chats) {
  if (elapsed() > budget * 0.6) break;
  const sightings = await check(fixture.records, fixture.sessionId, fixture.family, replay, marks);
  checked += 1;
  for (const sighting of sightings) {
    const known = classes.get(sighting.cls);
    if (known) known.chats.push(fixture.name);
    else classes.set(sighting.cls, { ...sighting, chat: fixture.name, chats: [fixture.name], source: fixture.chat });
  }
  await log(`metal-diff: ${fixture.name}: ${fixture.records.length} records, ${sightings.length} class(es), ${sightings.lags} one-record lag(s)`);
  for (const s of sightings) await log(`metal-diff:   ${s.cls} @ step ${s.step} (${s.record}) ${s.layout}: ${s.message.split("\n")[0]}`);
}

/** The smallest chat that still shows `found`'s class by `deadline` (ms into the run): the first smaller chat that
 *  does, again, until none does. */
async function shrink(found: Found, deadline: number): Promise<{ chat: Chat; sighting: Sighting; tries: number } | undefined> {
  if (!found.source) return undefined;
  let chat = found.source, sighting: Sighting = found, tries = 0;
  for (let progress = true; progress && elapsed() < deadline; ) {
    progress = false;
    for (const smaller of shrinks(chat)) {
      if (elapsed() > deadline) break;
      tries += 1;
      const list = records(smaller);
      const seen = (await check(list, list[0]?.sessionId ?? "", smaller.family, replay, marks, layoutOf(found), found.layout === "cold"))
        .find((s) => s.cls === found.cls);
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
const [owner, owners] = (option("--owner") ?? (seeds ? `${Math.floor(Number(seeds.split("..<")[0]) / 20)}/16` : option("--shard") ?? "0/1"))
  .split("/").map(Number) as [number, number];
const hash = (text: string) => [...text].reduce((sum, char) => (sum * 31 + char.codePointAt(0)!) >>> 0, 7);
const mine = [...classes.values()].filter((found) => found.chats.length <= 2 || hash(found.cls) % owners === owner);
const report: string[] = [];
let left = mine.length;
for (const found of classes.values()) {
  report.push(`DIVERGENCE ${found.cls}: in ${found.chats.length} chat(s) (${found.chats.slice(0, 6).join(", ")}${found.chats.length > 6 ? ", ..." : ""})`);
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
    report.push(`  minimal (${small.tries} tries): ${small.chat.turns.length} turn(s), ${records(small.chat).length} records, step ${small.sighting.step} (${small.sighting.record}) at ${small.sighting.layout}`);
    report.push(`    ${small.sighting.message}`);
    await log(`METALDIFF-MIN ${found.cls} ${JSON.stringify({ chat: { ...small.chat, name: found.cls } })}`);
  }
}
const skipped = chats.length - checked;
report.unshift(`metal-diff: ${checked} of ${chats.length} chat(s) checked${skipped ? ` (${skipped} left past the ${budget / 1000} s budget)` : ""}, ${classes.size} class(es) of difference`);
for (const line of report) await log(line);
await send({ op: "done", report: report.join("\n") });
process.exit(classes.size > 0 ? 1 : 0);
