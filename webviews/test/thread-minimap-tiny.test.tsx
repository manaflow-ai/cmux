// cmux-web-test-timeout: 300
// The thread minimap in a very short pane (under 350 px: a stacked split or a short window) with a
// scrollable chat. Every lit tick draws whole inside the rail's list and clear of the list's own edge fades
// (they give way to the band in a short rail), and, where the pane has room, clear of the transcript's
// faded edges.
import { beforeAll, expect, setDefaultTimeout, test } from "bun:test";
import { resolveTestWorkerCount, runBoundedWorkers } from "./support/boundedWorkers";
import { runTinyMinimapHeights, TINY_MINIMAP_HEIGHTS } from "./support/threadMinimapTinyWorker";

setDefaultTimeout(300_000);

let allResults: Promise<Map<number, string[]>> | null = null;

function getHeightResults(): Promise<Map<number, string[]>> {
  if (!allResults) {
    allResults = (async () => {
      const workerCount = resolveTestWorkerCount(TINY_MINIMAP_HEIGHTS.length, {
        envVar: "CMUX_THREAD_MINIMAP_WORKERS",
        maxWorkers: 8,
      });
      const clippedPerHeight = await runBoundedWorkers<number, string[]>({
        workerUrl: new URL("./support/threadMinimapTinyWorker.tsx", import.meta.url),
        items: TINY_MINIMAP_HEIGHTS,
        workerCount,
        runSerial: runTinyMinimapHeights,
      });
      return new Map(TINY_MINIMAP_HEIGHTS.map((height, index) => [height, clippedPerHeight[index]!]));
    })();
  }
  return allResults;
}

beforeAll(async () => {
  await getHeightResults();
});

for (const height of TINY_MINIMAP_HEIGHTS)
  test(`a ${height} px pane: every lit tick draws whole in the rail, at every offset`, async () => {
    const results = await getHeightResults();
    expect(results.get(height)).toEqual([]);
  });
