// One chat through both halves of the Metal transcript's differential check (sim/metal/README.md): React's entries
// after every record (react.ts), the Metal side's items and geometry faults after the same record from the Swift
// side's replay, compared step by step into classes of difference. Each class keeps its first sighting: the step,
// the record it took, and the first entry that differs.
import type { EventRecord } from "../../eventRecord";
import { compare, type Difference, type Entry, type Marks, type MetalItem, metalEntries, show } from "./compare";
import { reactRun } from "./react";

/** A layout the Swift side replays at: its size, and a resize to `resizeWidth` before step `resizeAt`. */
export type Layout = { name: string; width: number; height: number; resizeAt?: number; resizeWidth?: number };

export const layoutsFor = (steps: number): Layout[] => [
  { name: "wide", width: 900, height: 700 },
  { name: "narrow", width: 320, height: 700 },
  { name: "resized", width: 900, height: 700, resizeAt: Math.max(1, Math.floor(steps / 2)), resizeWidth: 320 },
];

/** The Swift side's answer to a replay (AgentPaneMetalDiffTests `replay`). */
export type Fault = {
  step: number;
  what: string;
  item: string;
  itemIndex: number;
  block: number;
  width: number;
  detail: string;
};
export type Answer = {
  layouts: { steps: { keep: number; items: MetalItem[]; count: number }[]; faults: Fault[]; width: number }[];
};
export type Replay = (request: {
  steps: string[][];
  layouts: Layout[];
  session: string;
  harness: string;
}) => Promise<Answer>;

/** A class's first sighting in one chat. */
export type Sighting = { cls: string; step: number; record: string; layout: string; message: string };

export const frame = (record: EventRecord) =>
  JSON.stringify({ jsonrpc: "2.0", method: "_acpmux/event", params: record });
export const page = (records: readonly EventRecord[]) =>
  JSON.stringify({ id: 1, jsonrpc: "2.0", result: { events: records } });

export const recordName = (record: EventRecord | undefined) => {
  if (!record) return "(none)";
  const update = (record.msg as { params?: { update?: { sessionUpdate?: string } } } | undefined)?.params?.update
    ?.sessionUpdate;
  return `seq ${record.seq} ${record.kind}${update && update !== record.kind ? ` (${update})` : ""}`;
};

const describe = (entries: readonly Entry[], d: Difference) =>
  `first differing item #${d.at}: React ${show(d.react)} / Metal ${show(d.metal)}` +
  `\n      React rows: ${entries
    .slice(Math.max(0, d.at - 2), d.at + 3)
    .map(show)
    .join(" | ")}`;

/** Every class of difference `records` shows, each at its first step, at the layouts in `only` (all by default). */
export async function check(
  records: readonly EventRecord[],
  sessionId: string,
  family: string,
  replay: Replay,
  marks: Marks,
  only?: (layout: Layout) => boolean,
  cold = true,
): Promise<Sighting[] & { lags: number }> {
  const react = await reactRun(records, sessionId, family);
  const found = new Map<string, Sighting>();
  let lags = 0;
  const see = (sighting: Sighting) => {
    if (!found.has(sighting.cls)) found.set(sighting.cls, sighting);
  };
  for (const error of react.errors)
    see({ cls: "react render-error", step: -1, record: "", layout: "", message: error });
  const layouts = layoutsFor(records.length).filter((layout) => !only || only(layout));
  if (layouts.length > 0) {
    const answer = await replay({
      steps: records.map((record) => [frame(record)]),
      layouts,
      session: sessionId,
      harness: family,
    });
    const items: MetalItem[] = [];
    const kinds = new Map<string, string>();
    const steps = answer.layouts[0]?.steps ?? [];
    const differences = steps.map((step, index) => {
      items.splice(step.keep, items.length - step.keep, ...step.items);
      items.length = step.count;
      const metal = items.flatMap((item) => metalEntries(item, marks));
      for (const entry of metal) if (entry.id) kinds.set(entry.id, entry.k);
      return compare(react.steps[index] ?? [], metal);
    });
    // A difference counts when it outlives its record: still there after the next one, or at the chat's end. One
    // that the next record settles is one half drawing a record's change a record later (a footer at turn_end or
    // at turn_result), counted apart.
    const name = (d: Difference) => `${d.cls}|${d.react?.id ?? ""}|${d.metal?.id ?? ""}`;
    differences.forEach((list, index) => {
      const next = new Set((differences[index + 1] ?? []).map(name));
      for (const d of list) {
        if (index < differences.length - 1 && !next.has(name(d))) {
          lags += 1;
          continue;
        }
        see({
          cls: d.cls,
          step: index,
          record: recordName(records[index]),
          layout: layouts[0]!.name,
          message: describe(react.steps[index] ?? [], d),
        });
      }
    });
    answer.layouts.forEach((laid, at) => {
      for (const fault of laid.faults) {
        const kind = kinds.get(fault.item) ?? fault.item.replace(/[\d.]+$/, "");
        see({
          cls: `geometry ${fault.what} ${kind}`,
          step: fault.step,
          record: recordName(records[fault.step]),
          layout: layouts[at]!.name,
          message: `${fault.what} at width ${fault.width}: item ${fault.item} (#${fault.itemIndex}) block ${fault.block}: ${fault.detail}`,
        });
      }
    });
  }
  // Cold: the same records as one page, as a relaunch reads the kept tail, against React's last rows.
  if (cold && (!only || only({ name: "cold", width: 900, height: 700 }))) {
    const answer = await replay({
      steps: [[page(records)]],
      layouts: [{ name: "cold", width: 900, height: 700 }],
      session: sessionId,
      harness: family,
    });
    const metal = (answer.layouts[0]?.steps[0]?.items ?? []).flatMap((item) => metalEntries(item, marks));
    const last = react.steps.at(-1) ?? [];
    for (const d of compare(last, metal)) {
      see({
        cls: `cold ${d.cls}`,
        step: records.length - 1,
        record: "one _acpmux/events page",
        layout: "cold",
        message: describe(last, d),
      });
    }
    for (const fault of answer.layouts[0]?.faults ?? []) {
      see({
        cls: `cold geometry ${fault.what}`,
        step: 0,
        record: "one _acpmux/events page",
        layout: "cold",
        message: `${fault.what}: item ${fault.item} block ${fault.block}: ${fault.detail}`,
      });
    }
  }
  return Object.assign([...found.values()], { lags });
}

/** The layouts a class needs to show again: a geometry class at the layout it showed at, the rest at the first. */
export const layoutOf = (sighting: Sighting) => (layout: Layout) =>
  sighting.layout === "cold" ? layout.name === "cold" : layout.name === sighting.layout;
