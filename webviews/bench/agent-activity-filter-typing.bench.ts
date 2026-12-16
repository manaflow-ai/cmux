// Typing into the Agent Activity filter field. The page filters its own list at once; the host keeps the
// value too, and every value it hears notifies its model, which pushes the whole Activity state back
// (AgentActivityPageProvider `schedulePush`): every session and every event, which the page parses and folds
// (reduceActivity "snapshot") and projects again (groups). The bench types "claude" at 80 ms a key, a fast
// typist, with a stand-in host that answers each filter request with one such push, and counts the
// page's work on those pushes for the burst:
//   per-key:  each keystroke's value goes to the host (before);
//   debounce: the values go through hostFilterSender (hostFilter.ts), which sends the last one after
//             FILTER_SEND_QUIET_MS of quiet (after).
//   bun bench/agent-activity-filter-typing.bench.ts [rounds=5] [sessions=2000] [events=40]
import { hostFilterSender } from "../src/agent-activity/hostFilter";
import { groups, initialActivityState, reduceActivity, type ActivitySession } from "../src/agent-activity/model";
import { perfRow, TARGET_MS } from "./perfRow";

const ROUNDS = Number(process.argv[2] ?? 5);
const SESSIONS = Number(process.argv[3] ?? 2000);
const EVENTS = Number(process.argv[4] ?? 40);
const MACHINES = 5;
const KEY_GAP_MS = 80;
const TYPED = "claude";

const session = (index: number): ActivitySession => ({
  id: `s${index}`,
  machine: `m${index % MACHINES}`,
  machineName: `Machine ${index % MACHINES}`,
  label: `Session ${index}`,
  agentKind: index % 2 ? "claude" : "codex",
  agentName: index % 2 ? "Claude" : "Codex",
  attribution: "",
  colorHex: "#000000",
  targetApps: ["Safari"],
  status: index % 3 ? "active" : "idle",
  startedAt: 0,
  lastActionAt: (index * 7919) % 10007,
  acts: 0,
  observes: 0,
  errors: 0,
  foregroundOnly: false,
});

// The host's whole state, as it serializes it for every push.
const sessionsByMachine: Record<string, ActivitySession[]> = {};
const eventsBySession: Record<string, unknown[]> = {};
for (let i = 0; i < SESSIONS; i += 1) {
  const s = session(i);
  (sessionsByMachine[s.machine] ??= []).push(s);
  eventsBySession[s.id] = Array.from({ length: EVENTS }, (_, seq) => ({
    seq,
    sessionID: s.id,
    kind: seq % 4 ? "act" : "observe",
    at: seq * 1000,
    summary: `Clicked button ${seq} in Safari`,
  }));
}
const hostWire = JSON.stringify({ sessionsByMachine, eventsBySession, filter: "" });

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));
const median = (values: number[]) => [...values].sort((a, b) => a - b)[Math.floor(values.length / 2)]!;

async function burst(arm: "per-key" | "debounce") {
  let state = reduceActivity(initialActivityState(), { type: "snapshot", state: JSON.parse(hostWire) });
  let pushes = 0;
  let pageMs = 0;
  // The stand-in host: one whole-state push per filter it hears, handled by the page as main.tsx does.
  const hostHears = (_value: string) => {
    pushes += 1;
    const started = performance.now();
    state = reduceActivity(state, { type: "snapshot", state: JSON.parse(hostWire) });
    if (groups(state).length < 0) throw new Error("unreachable");
    pageMs += performance.now() - started;
  };
  const sender = hostFilterSender(hostHears);
  for (let i = 1; i <= TYPED.length; i += 1) {
    const value = TYPED.slice(0, i);
    state = reduceActivity(state, { type: "filter", value });
    if (arm === "per-key") hostHears(value);
    else sender.update(value);
    await sleep(KEY_GAP_MS);
  }
  await sleep(300);
  return { pushes, pageMs };
}

console.log(
  `typing "${TYPED}" at ${KEY_GAP_MS} ms/key, ${SESSIONS} sessions x ${EVENTS} events (${(hostWire.length / 1e6).toFixed(1)} MB a push)`,
);
const results = { "per-key": [] as number[], debounce: [] as number[] };
const pushes = { "per-key": 0, debounce: 0 };
await burst("per-key");
for (let round = 0; round < ROUNDS; round += 1) {
  // Interleaved arms, one harness.
  for (const arm of ["per-key", "debounce"] as const) {
    const r = await burst(arm);
    results[arm].push(r.pageMs);
    pushes[arm] = r.pushes;
    console.log(`round ${round + 1} ${arm}: ${r.pushes} pushes, ${r.pageMs.toFixed(1)} ms page work`);
  }
}
for (const arm of ["per-key", "debounce"] as const) {
  console.log(`${arm}: p50 ${median(results[arm]).toFixed(1)} ms page work a burst, ${pushes[arm]} pushes`);
  perfRow({
    name: `agent_activity.filter_typing.${arm}`,
    p50: median(results[arm]),
    p95: median(results[arm]),
    target: TARGET_MS.frameWork,
  });
}
// l10n-allow-file: benchmark output, not shipped UI.
