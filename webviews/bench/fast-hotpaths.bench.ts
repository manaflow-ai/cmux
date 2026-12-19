// Ultra-fast repeatable faster-than-real-time micro-suite covering the main-thread hot paths that
// fire on every fleet update, search keystroke, and live coordinator record:
//   1. hover.remove.n3000        SessionHoverStore.set removing a chat from 3,000 fleet chats
//   2. subsessions_remove.n3000  SubsessionStore.set removing a chat from 3,000 fleet chats
//   3. model_picker.5k           ModelSearchIndex typing "opus 5.5 high" over 5,108 models (10 harnesses)
//   4. search_engine.10k         SearchIndex build, filterWithHolds, and search over 10,000 items
//   5. live_turn.2k              turnViewFrom + subagentRowsFrom + layoutConversation on a 2,000-row live turn
//   6. visible_message.scan      isVisiblyEmptyText + isBareAgentText over 5,000 transcript replies
//
// Pure Bun, zero browser/Playwright, deterministic fixtures, runs in ~1-3s and reports both wall
// latency (p50/p95) and process CPU ms (`process.cpuUsage()`, immune to shared-host scheduling).
//   cd webviews && bun bench/fast-hotpaths.bench.ts
/// <reference types="bun" />
import { fleetListedSession } from "../src/agent-session/acpmux/mockFixture";
import { sessionEntry } from "../src/agent-session/acpmux/sessionList";
import { SessionHoverStore } from "../src/agent-session/acpmux/started/sessionHover";
import { SubsessionStore } from "../src/agent-session/acpmux/subagents/subsessions";
import { ModelSearchIndex } from "../src/agent-session/acpmux/modelSearch";
import { effortWords, parseQuery } from "../src/agent-session/acpmux/modelQuery";
import { SearchIndex } from "../src/search/engine";
import {
  layoutConversation,
  type AcpmuxRow,
  type ConversationLayout,
  type RowHeights,
} from "../src/agent-session/acpmux/model";
import { turnViewFrom, type TurnView } from "../src/agent-session/acpmux/conversation/turns";
import { subagentRowsFrom, type SubagentRows } from "../src/agent-session/acpmux/subagents/subagentRows";
import { isBareAgentText, isVisiblyEmptyText } from "../src/agent-session/acpmux/conversation/visibleMessage";
import { activity, assistant, tool, user } from "../src/gallery/fixtures/acpmux";
import { perfRow, TARGET_MS } from "./perfRow";

const suiteStart = performance.now();
const suiteCpuStart = process.cpuUsage();

const quantile = (sorted: readonly number[], q: number) =>
  sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))]!;

function cpuMsSince(start: NodeJS.CpuUsage): number {
  const delta = process.cpuUsage(start);
  return (delta.user + delta.system) / 1000;
}

function summarize(name: string, samples: number[], cpuMs: number, target?: number) {
  const sorted = [...samples].sort((a, b) => a - b);
  const p50 = quantile(sorted, 0.5);
  const p95 = quantile(sorted, 0.95);
  console.log(
    `${name.padEnd(32)} p50=${p50.toFixed(4)} ms  p95=${p95.toFixed(4)} ms  cpu=${cpuMs.toFixed(1)} ms  n=${samples.length}`,
  );
  perfRow({ name: `fast_hotpaths.${name}`, p50, p95, ...(target !== undefined ? { target } : {}) });
  return { p50, p95, cpuMs };
}

// 1. SessionHoverStore.set removal from 3,000 fleet chats
function benchHoverRemove() {
  const SIZE = 3000;
  const ROUNDS = 120;
  const now = Date.UTC(2026, 10, 22, 8, 0);
  const row = (index: number) => sessionEntry(fleetListedSession(index, now) as never);
  const store = new SessionHoverStore();
  store.subscribe(() => {});
  let list = Array.from({ length: SIZE }, (_, index) => row(index));
  store.set(list);
  const times: number[] = [];
  const cpu0 = process.cpuUsage();
  for (let round = 0; round < ROUNDS; round += 1) {
    list = list.filter((_, at) => at !== (round * 7919) % list.length);
    const t0 = performance.now();
    store.set(list);
    times.push(performance.now() - t0);
  }
  return summarize("hover_remove.n3000", times, cpuMsSince(cpu0), 1);
}

// 2. SubsessionStore.set removal from 3,000 fleet chats
function benchSubsessionsRemove() {
  const SIZE = 3000;
  const ROUNDS = 120;
  const now = Date.UTC(2026, 10, 22, 8, 0);
  const row = (index: number) => sessionEntry(fleetListedSession(index, now) as never);
  const store = new SubsessionStore();
  store.subscribe(() => {});
  let list = Array.from({ length: SIZE }, (_, index) => row(index));
  store.set(list);
  const times: number[] = [];
  const cpu0 = process.cpuUsage();
  for (let round = 0; round < ROUNDS; round += 1) {
    list = list.filter((_, at) => at !== (round * 7919) % list.length);
    const t0 = performance.now();
    store.set(list);
    times.push(performance.now() - t0);
  }
  return summarize("subsessions_remove.n3000", times, cpuMsSince(cpu0), 1);
}

// 2. ModelSearchIndex typing "opus 5.5 high" over 5,108 models
function benchModelPicker() {
  type Model = { id: string; name: string; efforts?: string[] };
  type Entry = { name: string; models: Model[] };
  const fam = ["claude-opus", "claude-sonnet", "gpt", "gemini", "llama", "qwen", "deepseek", "mistral", "grok", "kimi"];
  const entries: Entry[] = [];
  for (let h = 0; h < 9; h += 1)
    entries.push({
      name: `Harness ${h}`,
      models: Array.from({ length: 12 }, (_, i) => ({
        id: `${fam[(h + i) % 10]}-${i}-${h}`,
        name: `${fam[(h + i) % 10]} ${i}.${h}`,
        efforts: ["low", "medium", "high"],
      })),
    });
  entries.push({
    name: "OpenRouter",
    models: Array.from({ length: 5000 }, (_, i) => ({
      id: `${fam[i % 10]}/model-${i}`,
      name: `${fam[i % 10]} model ${i} v${i % 7}`,
    })),
  });
  const efforts = effortWords(entries.flatMap((e) => e.models) as never);
  const typed = "opus 5.5 high";
  const runs = 10;
  const times: number[] = [];
  const seqTimes: number[] = [];
  const cpu0 = process.cpuUsage();
  for (let r = 0; r < runs; r += 1) {
    const index = new ModelSearchIndex(
      entries as never[],
      (e: Entry) => e.models as never[],
      (e: Entry) => e.name,
    );
    const seq0 = performance.now();
    for (let i = 1; i <= typed.length; i += 1) {
      const q = parseQuery(typed.slice(0, i), efforts);
      const t0 = performance.now();
      index.find(q);
      times.push(performance.now() - t0);
    }
    seqTimes.push(performance.now() - seq0);
  }
  const cpuMs = cpuMsSince(cpu0);
  summarize("model_picker.key_5k", times, cpuMs, 2);
  return summarize("model_picker.seq_5k", seqTimes, cpuMs, TARGET_MS.response);
}

// 3. SearchIndex build + filterWithHolds + search over 10,000 items
function benchSearchEngine() {
  const N = 10_000;
  const verbs = ["fix", "refactor", "optimize", "investigate", "review", "ship", "audit", "profile"];
  const areas = ["transcript", "sidebar", "composer", "hover", "subagent", "search", "terminal", "browser"];
  const items = Array.from({ length: N }, (_, i) => ({
    id: `item-${i}`,
    title: `${verbs[i % verbs.length]} ${areas[(i * 3) % areas.length]} latency ${i}`,
    group: i % 5 === 0 ? "OpenRouter" : `project-${i % 20}`,
  }));
  const config = {
    key: (item: (typeof items)[number]) => item.id,
    fields: (item: (typeof items)[number]) => [item.title, item.id, item.group],
    weights: [1, 0.7, 0.5],
  };
  const cpu0 = process.cpuUsage();
  const b0 = performance.now();
  const index = SearchIndex.build(items, config);
  const buildMs = performance.now() - b0;
  const queries = ["o", "op", "opt", "opti", "optim", "optimize", "optimize t", "optimize tr", "optimize trans"];
  const filterTimes: number[] = [];
  const searchTimes: number[] = [];
  for (let round = 0; round < 5; round += 1) {
    const fresh = SearchIndex.build(items, config, index);
    for (const q of queries) {
      const t0 = performance.now();
      fresh.filterWithHolds(q, false);
      filterTimes.push(performance.now() - t0);
    }
    const fresh2 = SearchIndex.build(items, config, index);
    for (const q of queries) {
      const t0 = performance.now();
      fresh2.search(q);
      searchTimes.push(performance.now() - t0);
    }
  }
  const cpuMs = cpuMsSince(cpu0);
  console.log(`search_engine.build.10k          ms=${buildMs.toFixed(2)}`);
  summarize("search_engine.filter_10k", filterTimes, cpuMs, TARGET_MS.frameWork);
  return summarize("search_engine.search_10k", searchTimes, cpuMs, TARGET_MS.frameWork);
}

// 4. Live turn shaping + layout on a 2,000-record running coordinator turn
function benchLiveTurn() {
  const RECORDS = 2000;
  const EVENTS = 100;
  const WIDTH = 720;
  const START = 1_000_000;
  const record = (index: number): AcpmuxRow => {
    const at = START + index * 1_000;
    if (index % 10 === 9) {
      const text = `Lane ${index} merged, CI green on the head.`;
      return user(text, 0, {
        id: `incoming-${index}`,
        at,
        incoming: {
          kind: "message",
          message: { name: `lane-${index}`, text, raw: `lane-${index} -> coordinator: ${text}` },
        },
        continues: true,
      });
    }
    if (index % 4 === 3)
      return assistant(`Lane ${index} is green; next is the review pass.`, 0, { id: `reply-${index}`, at });
    return activity(
      [
        tool(`gh pr checks ${index}`, "execute", "completed", {
          command: `gh pr checks ${index}`,
          output: "all green",
        }),
      ],
      0,
      { id: `call-${index}`, at },
    );
  };
  const prompt = user("Coordinate the lanes until they all land.", 0, { id: "live-user", at: START - 1_000 });
  const options = { working: true, turnStartedAtMs: START - 1_000, now: START + (RECORDS + EVENTS) * 1_000 };
  let rows: AcpmuxRow[] = [prompt];
  for (let i = 0; i < RECORDS; i += 1) rows.push(record(i));
  const open = new Set<string>();
  let turns: TurnView | undefined = turnViewFrom(rows, open, options);
  let subagents: SubagentRows | undefined = subagentRowsFrom(turns.rows, open);
  const known: RowHeights = new WeakMap();
  let drawn = subagents.rows;
  let layout: ConversationLayout = layoutConversation(drawn, WIDTH, new Map(), undefined, known);
  const times: number[] = [];
  const cpu0 = process.cpuUsage();
  for (let event = 0; event < EVENTS; event += 1) {
    rows = [...rows, record(RECORDS + event)];
    const t0 = performance.now();
    turns = turnViewFrom(rows, open, options, turns);
    subagents = subagentRowsFrom(turns.rows, open, subagents);
    const next = subagents.rows;
    const nextLayout = layoutConversation(next, WIDTH, new Map(), undefined, known, { rows: drawn, layout });
    times.push(performance.now() - t0);
    drawn = next;
    layout = nextLayout;
  }
  return summarize("live_turn.2k_record", times, cpuMsSince(cpu0), TARGET_MS.frameWork);
}

// 5. Visible message text fast path over 5,000 messages
function benchVisibleMessage() {
  const texts = Array.from({ length: 5000 }, (_, i) => {
    if (i % 50 === 0) return "";
    if (i % 50 === 1) return "   \u200B  ";
    if (i % 50 === 2) return ".";
    if (i % 50 === 3) return "  .  ";
    return `Assistant response ${i}: completed checks and updated hot path cleanly.`;
  });
  const times: number[] = [];
  const cpu0 = process.cpuUsage();
  let emptyCount = 0;
  for (let round = 0; round < 40; round += 1) {
    const t0 = performance.now();
    for (let i = 0; i < texts.length; i += 1) {
      if (isVisiblyEmptyText(texts[i])) emptyCount += 1;
      if (isBareAgentText(texts[i])) emptyCount += 1;
    }
    times.push(performance.now() - t0);
  }
  if (emptyCount === 0) throw new Error("unreachable");
  return summarize("visible_message.5k_scan", times, cpuMsSince(cpu0), 1);
}

const heapBefore = process.memoryUsage().heapUsed;
benchHoverRemove();
benchSubsessionsRemove();
benchModelPicker();
benchSearchEngine();
benchLiveTurn();
benchVisibleMessage();
const heapDeltaKb = Math.round((process.memoryUsage().heapUsed - heapBefore) / 1024);
const wallSeconds = (performance.now() - suiteStart) / 1000;
const totalCpuMs = cpuMsSince(suiteCpuStart);
console.log(
  `fast_hotpaths_summary wall_s=${wallSeconds.toFixed(3)} cpu_ms=${totalCpuMs.toFixed(1)} heap_delta_kb=${heapDeltaKb}`,
);
