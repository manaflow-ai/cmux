// l10n-allow-file: benchmark output, not shipped UI.
// What one New Tab keystroke costs with short-text completion and the predicted agent (Lawrence 2026-12-05):
// `screenRows` (with 200 visited sites), the ghost suffix and the agent prediction, the pure passes the field
// runs on every key. The same file runs on a tree without them (it loads them when present), so one run per
// tree gives before and after. Fixture at the hosts' caps: 40 tabs and workspaces, 40 pages, 2,000 actions,
// 200 sites, a routing model trained on 400 prompts. Each query is typed a letter at a time.
//   bun bench/new-tab-prediction-keystroke.bench.ts [--rounds 200] [--json FILE]
/// <reference types="bun" />
import fs from "node:fs";
import { EMPTY_OMNIBAR, type OmnibarContext } from "../src/agent-session/acpmux/omnibar";
import { screenRows, type ScreenRow } from "../src/agent-session/acpmux/newtab/screenModel";

const argv = process.argv.slice(2);
const flag = (name: string) => {
  const at = argv.indexOf(name);
  return at >= 0 ? argv[at + 1] : undefined;
};
const ROUNDS = Number(flag("--rounds") ?? 200);
const JSON_OUT = flag("--json");

type Model = { picks: number; weights: Record<string, Record<string, number>> };
type Routing = {
  learnHarness(model: Model, text: string, harness: string, agents: string[], context: object): Model;
  predictHarness(model: Model, text: string, agents: string[], context: object): unknown;
  EMPTY_ROUTING: Model;
};
type ScreenModel = { ghostSuffix?: (text: string, rows: readonly ScreenRow[]) => string };
const routing = (await import("../src/agent-session/acpmux/newtab/harnessRouting").catch(() => undefined)) as
  | Routing
  | undefined;
const model = (await import("../src/agent-session/acpmux/newtab/screenModel")) as ScreenModel;

const words = ["cmux", "omnibar", "sidebar", "release", "fix", "perf", "terminal", "browser", "notes", "site"];
const pick = (index: number) => words[index % words.length]!;
const now = Date.UTC(2026, 11, 5, 20);
const omnibar: OmnibarContext & { sites?: unknown[] } = {
  ...EMPTY_OMNIBAR,
  tabs: Array.from({ length: 40 }, (_, i) => ({
    id: `t${i}`,
    kind: i % 3 === 0 ? ("browser" as const) : ("terminal" as const),
    title: i % 3 === 0 ? `${pick(i)} docs - Site` : `${pick(i)} ${i}`,
    detail: i % 3 === 0 ? `https://${pick(i)}.example.com/page/${i}` : `~/fun/${pick(i)}`,
    workspace: `ws-${pick(i + 1)}`,
  })),
  workspaces: Array.from({ length: 40 }, (_, i) => ({
    id: `w${i}`,
    name: `${pick(i)}-${i}`,
    detail: `~/fun/${pick(i)}`,
  })),
  history: Array.from({ length: 40 }, (_, i) => ({
    url: `https://www.${pick(i)}${i}.com/a/b`,
    title: `${pick(i)} page ${i}`,
  })),
  actions: Array.from({ length: 2000 }, (_, i) => ({
    id: `a${i}`,
    title: `${pick(i)} action ${i}`,
    detail: "Section",
    keywords: [pick(i + 3), `kw${i}`],
  })),
  sites: [
    { host: "gmail.com", typed: 40, visits: 60, last: now - 86_400_000 },
    { host: "google.com", typed: 25, visits: 300, last: now - 86_400_000 },
    ...Array.from({ length: 198 }, (_, i) => ({
      host: `${pick(i)}${i}.com`,
      typed: i % 5,
      visits: i,
      last: now - i * 3_600_000,
    })),
  ],
};
const context = {
  omnibar,
  home: "/Users/me",
  ask: { harness: "claude", agent: "Claude Code" },
  create: ["terminal", "browser", "chat"] as const,
  now,
};
const agents = ["claude", "codex", "opencode"];
let trained: Model | undefined = routing?.EMPTY_ROUTING;
if (routing && trained)
  for (let i = 0; i < 400; i += 1)
    trained = routing.learnHarness(
      trained,
      `${pick(i)} ${pick(i + 1)} the ${pick(i + 2)} ${i}`,
      agents[i % 3]!,
      agents,
      {
        cwd: `/Users/me/fun/${pick(i)}`,
        last: agents[(i + 1) % 3],
        now,
      },
    );
const queries = [
  "gm",
  "go",
  "gmail",
  "fix the swift build on the fleet",
  "write release notes for the new tab",
  "cmux.com",
];

const key = (text: string) => {
  const rows = screenRows(text, context);
  model.ghostSuffix?.(text, rows);
  if (routing && trained)
    routing.predictHarness(trained, text, agents, { cwd: "/Users/me/fun/cmux", last: "claude", now });
  return rows.length;
};
for (let round = 0; round < 20; round += 1)
  for (const query of queries) for (let end = 1; end <= query.length; end += 1) key(query.slice(0, end));

const samples: number[] = [];
for (let round = 0; round < ROUNDS; round += 1)
  for (const query of queries)
    for (let end = 1; end <= query.length; end += 1) {
      const start = Bun.nanoseconds();
      key(query.slice(0, end));
      samples.push((Bun.nanoseconds() - start) / 1000);
    }
samples.sort((a, b) => a - b);
const at = (q: number) => samples[Math.min(samples.length - 1, Math.floor(q * samples.length))]!;
const report = {
  bench: "new-tab-prediction-keystroke",
  prediction: Boolean(routing),
  keys: samples.length,
  us: {
    p50: +at(0.5).toFixed(1),
    p95: +at(0.95).toFixed(1),
    p99: +at(0.99).toFixed(1),
    max: +samples.at(-1)!.toFixed(1),
  },
};
console.log(JSON.stringify(report));
if (JSON_OUT) fs.writeFileSync(JSON_OUT, `${JSON.stringify(report, null, 2)}\n`);
