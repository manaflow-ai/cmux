// cmux-web-test-timeout: 300
// Every icon an existing caller draws keeps its markup: per-layer paint (`layerPaint`, app scene
// symbol rendering modes) is opt-in, so an Icon without it, or with a paint that keeps every layer,
// renders exactly what it did before layerPaint existed. The digests in
// iconDefaultMarkup.snapshot.json were taken from the base before #44904 (feat-cmux-next af7caf271c6),
// one per icon over every pack, accent and prop combination callers use (size, selected, row, fit,
// color, title, className, style). A change to an icon's drawing changes its digest on purpose:
// regenerate with `UPDATE_ICON_MARKUP=1 bun test src/agent-session/acpmux/icons/iconDefaultMarkup.test.tsx`
// and say why in the PR.
import { expect, test } from "bun:test";
import fs from "node:fs";
import { fileURLToPath } from "node:url";
import { resolveTestWorkerCount, runBoundedWorkers } from "../../../../test/support/boundedWorkers";
import { computeIconDigestPairs, type IconDigestPair } from "../../../../test/support/iconDefaultMarkupWorker";
import { customIconPack } from "./customIconPack";
import { bundledIconPack } from "./iconPack";

// A deliberate redraw refreshes this snapshot in the same PR (UPDATE_ICON_MARKUP=1). It went stale once,
// when #53245 (cloud) and #53295 (one line weight, 32 icons) redrew without it, and stayed a base red.
const snapshotPath = fileURLToPath(new URL("./iconDefaultMarkup.snapshot.json", import.meta.url));

const names = [...new Set([...Object.keys(bundledIconPack.icons), ...Object.keys(customIconPack.icons)])].sort();

let cachedDigests: Promise<{ base: Record<string, string>; noop: Record<string, string> }> | null = null;

function allDigests(): Promise<{ base: Record<string, string>; noop: Record<string, string> }> {
  if (!cachedDigests) {
    cachedDigests = (async () => {
      const workerCount = resolveTestWorkerCount(names.length, {
        envVar: "CMUX_ICON_MARKUP_WORKERS",
        maxWorkers: 4,
        minItemsPerWorker: 16,
      });
      const pairs = await runBoundedWorkers<string, IconDigestPair>({
        workerUrl: new URL("../../../../test/support/iconDefaultMarkupWorker.tsx", import.meta.url),
        items: names,
        workerCount,
        runSerial: computeIconDigestPairs,
      });
      const base: Record<string, string> = {};
      const noop: Record<string, string> = {};
      for (let index = 0; index < names.length; index += 1) {
        const name = names[index]!;
        const pair = pairs[index]!;
        base[name] = pair.base;
        noop[name] = pair.noop;
      }
      return { base, noop };
    })();
  }
  return cachedDigests;
}

test("every existing icon renders its base markup without layerPaint", async () => {
  const { base: actual } = await allDigests();
  if (process.env.UPDATE_ICON_MARKUP === "1") fs.writeFileSync(snapshotPath, `${JSON.stringify(actual, null, 1)}\n`);
  const base = JSON.parse(fs.readFileSync(snapshotPath, "utf8")) as Record<string, string>;
  expect(names.length).toBeGreaterThan(300);
  const changed = names.filter((name) => base[name] !== undefined && base[name] !== actual[name]);
  expect(changed).toEqual([]);
  // Every icon in the base set is still drawn.
  expect(Object.keys(base).filter((name) => !(name in actual))).toEqual([]);
}, 120_000);

test("a layerPaint that keeps every layer renders the base markup too", async () => {
  const base = JSON.parse(fs.readFileSync(snapshotPath, "utf8")) as Record<string, string>;
  const { noop: actual } = await allDigests();
  expect(names.filter((name) => base[name] !== undefined && base[name] !== actual[name])).toEqual([]);
}, 120_000);
