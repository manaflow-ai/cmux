// l10n-allow-file: benchmark output, not shipped UI.
// Which JS callers paid for a native self-time site in a run's Chromium CPU profile (querySelectorAll,
// getBoundingClientRect, matches, getAnimations, ...): the profile's top self sites name the DOM call, not who
// made it. Prints each site's self time by its nearest three source-mapped JS frames.
//
//   bun bench/metal-baseline/callers.ts PANE_DIR RUN/raw/FIXTURE-chromium/fling.cpuprofile querySelectorAll ...
import fs from "node:fs";
import { sourceMapper } from "../sourceMapper";

type Node = { id: number; children?: number[]; callFrame: { functionName: string; url: string; lineNumber: number; columnNumber: number } };
const [pane, file, ...names] = process.argv.slice(2);
if (!pane || !file || !names.length) {
  console.error("usage: bun bench/metal-baseline/callers.ts PANE_DIR PROFILE.cpuprofile NAME...");
  process.exit(2);
}
const cpu = JSON.parse(fs.readFileSync(file, "utf8")) as { nodes: Node[]; samples: number[]; timeDeltas: number[] };
const map = sourceMapper(pane);
const byId = new Map(cpu.nodes.map((node) => [node.id, node]));
const parent = new Map<number, number>();
for (const node of cpu.nodes) for (const child of node.children ?? []) parent.set(child, node.id);
const site = (node: Node) => {
  const frame = node.callFrame;
  const where = frame.url ? map(frame.url.split("/").pop() ?? "", frame.lineNumber, frame.columnNumber) : "";
  return `${frame.functionName || "(anonymous)"} ${where}`.trim();
};
for (const name of names) {
  const byChain = new Map<string, number>();
  let total = 0;
  for (let i = 0; i < cpu.samples.length; i++) {
    const node = byId.get(cpu.samples[i]!);
    if (!node || node.callFrame.functionName !== name) continue;
    const ms = (cpu.timeDeltas[i + 1] ?? 0) / 1000;
    total += ms;
    const chain: string[] = [];
    for (let up = parent.get(node.id); up !== undefined && chain.length < 3; up = parent.get(up)) {
      const caller = byId.get(up)!;
      if (caller.callFrame.url) chain.push(site(caller));
    }
    const key = chain.join("  <-  ") || "(no JS caller)";
    byChain.set(key, (byChain.get(key) ?? 0) + ms);
  }
  console.log(`${name}: ${Math.round(total)} ms self`);
  for (const [chain, ms] of [...byChain].sort((a, b) => b[1] - a[1]).slice(0, 6)) console.log(`  ${Math.round(ms)} ms  ${chain}`);
}
