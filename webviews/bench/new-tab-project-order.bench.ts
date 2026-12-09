// RFD 0199 area 2. One harness compares the existing full sort with keyed places while
// project answers and chat recency arrive for the same visible New Tab.
import { byRecentUse } from "../src/agent-session/acpmux/projectRepos";
import { ProjectOrder } from "../src/agent-session/acpmux/newtab/projectOrder";

const sizes = (process.argv[2] ?? "1000,10000").split(",").map(Number);
const arrivals = Number(process.argv[3] ?? 50);
const visible = 12;
const project = (i: number) => ({ cwd: `/project-${i}`, label: `Project ${i}` });

for (const size of sizes) {
  const projects = Array.from({ length: size }, (_, i) => project(i));
  const initialRecent = projects.map((row) => row.cwd);
  let baselineRows = byRecentUse(projects, initialRecent);
  let baselineMoves = 0;
  let baselineMs = 0;
  for (let arrival = 0; arrival < arrivals; arrival += 1) {
    const picked = (arrival * 7919) % size;
    const recent = [projects[picked]!.cwd, ...initialRecent.slice(0, picked), ...initialRecent.slice(picked + 1)];
    const started = performance.now();
    const next = byRecentUse(projects, recent);
    baselineMs += performance.now() - started;
    for (let index = 0; index < visible; index += 1)
      if (baselineRows[index]?.cwd !== next[index]?.cwd) baselineMoves += 1;
    baselineRows = next;
  }

  const stable = new ProjectOrder<(typeof projects)[number]>();
  let stableRows = stable.order(projects, initialRecent, 0);
  let stableMoves = 0;
  let stableMs = 0;
  for (let arrival = 0; arrival < arrivals; arrival += 1) {
    const picked = (arrival * 7919) % size;
    const recent = [projects[picked]!.cwd, ...initialRecent.slice(0, picked), ...initialRecent.slice(picked + 1)];
    const started = performance.now();
    const next = stable.order(projects, recent, 0);
    stableMs += performance.now() - started;
    for (let index = 0; index < visible; index += 1) if (stableRows[index]?.cwd !== next[index]?.cwd) stableMoves += 1;
    stableRows = next;
  }

  console.log(
    JSON.stringify({
      size,
      arrivals,
      visible,
      baseline: { slotMoves: baselineMoves, sortMs: +baselineMs.toFixed(2) },
      stable: {
        slotMoves: stableMoves,
        orderMs: +stableMs.toFixed(2),
        sorts: stable.stats.sorts,
        sortedItems: stable.stats.sortedItems,
      },
    }),
  );
}
