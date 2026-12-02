// RFD 0199 §1: what the scroll rail's turn heads cost at 1k and 10k turns, in one harness.
// `bun scripts/measure/scroll-rail-turn-heads.ts` (from webviews/). Prints µs per op and how many older turns
// outside the held window the card can preview.
import { PromptHeads, type PromptHead } from "../../src/agent-session/acpmux/promptHeads";
import { indexedTurn } from "../../src/agent-session/acpmux/threadMinimap/railRows";

const heads = (count: number): PromptHead[] =>
  Array.from({ length: count }, (_, index) => ({
    seq: index * 4 + 1,
    at: index,
    text: `Question ${index}`,
    promptId: `p-${index}`,
    reply: `Answer ${index}.\n\nA second paragraph.`,
  }));

function timed(runs: number, body: (run: number) => void): number {
  for (let run = 0; run < Math.min(runs, 50); run += 1) body(run);
  const start = performance.now();
  for (let run = 0; run < runs; run += 1) body(run);
  return ((performance.now() - start) * 1000) / runs;
}

for (const count of [1_000, 10_000]) {
  const all = heads(count);
  const shed = all.slice(count - 30);
  const index = PromptHeads.of(all.slice(0, count - 30).map(({ reply: _, ...head }) => head));
  const merged = PromptHeads.merged(index, shed);
  // A fresh columns' miss each run, as a hover on a new snapshot's tick: the first lookup builds the map.
  const lookups = 2_000;
  const cold = timed(20, () => PromptHeads.indexOfPromptId(PromptHeads.of(all.slice(0, 1)), "p-0"));
  const warm = timed(lookups, (run) => PromptHeads.indexOfPromptId(merged, `p-${(run * 7919) % count}`));
  const mergeUs = timed(50, () => PromptHeads.merged(index, shed));
  let previews = 0;
  for (let at = count - 30; at < count; at += 1) if (indexedTurn(merged, "m", at).reply.length > 0) previews += 1;
  console.log(
    JSON.stringify({
      turns: count,
      promptIdLookupUs: Number(warm.toFixed(3)),
      tinyColumnsColdUs: Number(cold.toFixed(3)),
      shedMergeUs: Number(mergeUs.toFixed(1)),
      shedTurnsPreviewed: `${previews}/30`,
    }),
  );
}
