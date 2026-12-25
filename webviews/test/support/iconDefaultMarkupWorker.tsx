// Worker/shared runner for src/agent-session/acpmux/icons/iconDefaultMarkup.test.tsx.
// Renders each icon in its own isolated renderToStaticMarkup call so React useId() outputs
// stay 100% identical to iconDefaultMarkup.snapshot.json.
import { createHash } from "node:crypto";
import { isMainThread, parentPort, workerData } from "node:worker_threads";
import { renderToStaticMarkup } from "react-dom/server";
import { Icon } from "../../src/agent-session/acpmux/icons/Icon";
import { IconsProvider } from "../../src/agent-session/acpmux/icons/IconsContext";
import { customIconPack } from "../../src/agent-session/acpmux/icons/customIconPack";
import { bundledIconPack } from "../../src/agent-session/acpmux/icons/iconPack";
import type { IconAccent, IconPack } from "../../src/agent-session/acpmux/icons/types";
import type { IndexedEntry, IndexedResult } from "./boundedWorkers";

const contexts: [string, IconPack, IconAccent][] = [
  ["bundled", bundledIconPack, "none"],
  ["bundled", bundledIconPack, "cat"],
  ["custom", customIconPack, "none"],
  ["custom", customIconPack, "cat"],
];
const shapes: Array<[Record<string, unknown>, string]> = [{}, { row: true }, { row: true, fit: true }].map((shape) => [
  shape,
  JSON.stringify(shape),
]);
const sizes = [12, 14, 16, 20];
const dressings = [{}, { color: "#ff3b30", title: "Label", className: "cv-icon", style: { opacity: 0.5 } }];
const noopLayerPaint = () => undefined;

type Extra = Record<string, unknown>;

export type IconDigestPair = {
  base: string;
  noop: string;
};

function iconMarkup(name: string, extra: Extra): string {
  const parts: string[] = [];
  for (const [packName, pack, accent] of contexts)
    for (const selected of [false, true])
      for (const [shape, shapeKey] of shapes)
        for (const size of sizes)
          for (const dressing of dressings) {
            const props = { name, selected, size, ...shape, ...dressing, ...extra };
            const html = renderToStaticMarkup(
              <IconsProvider pack={pack} accent={accent}>
                <Icon {...(props as Parameters<typeof Icon>[0])} />
              </IconsProvider>,
            );
            parts.push(`${packName}/${accent}/${selected}/${shapeKey}/${size}/${dressing === dressings[0]}:${html}`);
          }
  return parts.join("\n");
}

const digest = (text: string) => createHash("sha256").update(text).digest("hex").slice(0, 20);

export function computeIconDigestPairs(names: readonly string[]): IconDigestPair[] {
  return names.map((name) => ({
    base: digest(iconMarkup(name, {})),
    noop: digest(iconMarkup(name, { layerPaint: noopLayerPaint })),
  }));
}

if (!isMainThread && parentPort) {
  const { entries } = workerData as { entries: Array<IndexedEntry<string>> };
  const pairs = computeIconDigestPairs(entries.map((entry) => entry.item));
  const payload: Array<IndexedResult<IconDigestPair>> = entries.map((entry, idx) => ({
    index: entry.index,
    result: pairs[idx]!,
  }));
  parentPort.postMessage(payload);
}
